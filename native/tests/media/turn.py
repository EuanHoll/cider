"""A small relay (TURN, RFC 8656) on this computer, for native/tests/webrtc.py: as much of it as two ends need
that may not talk to each other directly. UDP and TCP on one port, IPv4, one user. Counts what goes through, so
that a test knows it was used.
"""

import hashlib
import hmac
import os
import socket
import struct
import threading

COOKIE = 0x2112A442
USER, WORD, REALM = 'cider', 'pass', 'relay'
KEY = hashlib.md5(f'{USER}:{REALM}:{WORD}'.encode()).digest()


def pad(b):
    return b + b'\0' * (-len(b) % 4)


def address(a):
    p, h = a[1] ^ COOKIE >> 16, struct.unpack('!I', socket.inet_aton(a[0]))[0] ^ COOKIE
    return struct.pack('!BBHI', 0, 1, p, h)


def plain(v):
    _, _, p, h = struct.unpack('!BBHI', v[:8])
    return socket.inet_ntoa(struct.pack('!I', h ^ COOKIE)), p ^ COOKIE >> 16


def pack(kind, tid, attrs, sign=True):
    body = b''.join(struct.pack('!HH', t, len(v)) + pad(v) for t, v in attrs)
    if not sign:
        return struct.pack('!HHI', kind, len(body), COOKIE) + tid + body
    head = struct.pack('!HHI', kind, len(body) + 24, COOKIE) + tid + body
    return head + struct.pack('!HH', 8, 20) + hmac.new(KEY, head, hashlib.sha1).digest()


class Client:  # one 5-tuple; `send` takes a whole message back to it
    def __init__(self, relay, send, peer, kind):
        self.relay, self.send, self.peer, self.kind, self.s, self.may, self.to, self.back = (
            relay,
            send,
            peer,
            kind,
            None,
            set(),
            {},
            {},
        )

    def close(self):
        if self.s:
            self.s.close()
            self.s = None

    def hear(self, s):  # what others send to the address that was lent out
        while True:
            try:
                d, a = s.recvfrom(65536)
            except ConnectionError:
                continue  # Windows tells here that nobody listened to an earlier packet
            except OSError:
                return
            if a[0] not in self.may:
                continue
            self.relay.count[self.kind] += 1
            try:
                self.send(
                    struct.pack('!HH', self.back[a], len(d)) + (pad(d) if self.kind == 'tcp' else d)
                    if a in self.back
                    else pack(0x17, os.urandom(12), [(0x12, address(a)), (0x13, d)], False)
                )
            except OSError:
                return

    def out(self, d, a):
        if self.s and a[0] in self.may:
            self.relay.count[self.kind] += 1
            try:
                self.s.sendto(d, a)
            except OSError:
                pass

    def take(self, m):
        kind, n = struct.unpack('!HH', m[:4])
        if kind & 0xC000 == 0x4000:
            return self.out(m[4 : 4 + n], self.to[kind]) if kind in self.to else None
        tid, attrs, p = m[8:20], {}, 20
        while p + 4 <= 20 + n:
            t, l = struct.unpack('!HH', m[p : p + 4])
            attrs.setdefault(t, (m[p + 4 : p + 4 + l], p))
            p += 4 + l + -l % 4
        if kind == 1:
            return self.send(pack(0x101, tid, [(0x20, address(self.peer))], False))
        if kind == 0x16:
            return self.out(attrs[0x13][0], plain(attrs[0x12][0]))

        def no(code, more=[]):
            return self.send(
                pack(kind | 0x110, tid, [(9, struct.pack('!HBB', 0, code // 100, code % 100) + b'no'), *more], False)
            )

        if 8 not in attrs:
            return no(401, [(0x14, REALM.encode()), (0x15, b'nonce')])
        v, at = attrs[8]
        if not hmac.compare_digest(
            v, hmac.new(KEY, m[:2] + struct.pack('!H', at + 4) + m[4:at], hashlib.sha1).digest()
        ):
            self.relay.count['refused'] += 1
            return no(401, [(0x14, REALM.encode()), (0x15, b'nonce')])
        more = []
        if kind == 3:
            if self.s:
                return no(437)
            self.s = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
            self.s.bind(('127.0.0.1', 0))
            threading.Thread(target=self.hear, args=(self.s,), daemon=True).start()
            more = [(0x16, address(self.s.getsockname())), (0x0D, struct.pack('!I', 600)), (0x20, address(self.peer))]
        elif kind == 4:
            life = struct.unpack('!I', attrs[0xD][0])[0] if 0xD in attrs else 600
            more = [(0x0D, struct.pack('!I', life))]
            if not life:
                self.close()
        elif kind == 8:
            self.may.add(plain(attrs[0x12][0])[0])
        elif kind == 9:
            a, c = plain(attrs[0x12][0]), struct.unpack('!H', attrs[0xC][0][:2])[0]
            self.may.add(a[0])
            self.to[c] = a
            self.back[a] = c
        else:
            return no(400)
        self.send(pack(kind | 0x100, tid, more))


class Relay:
    def __init__(self):
        self.count = {'udp': 0, 'tcp': 0, 'refused': 0}
        self.u = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
        self.u.bind(('127.0.0.1', 0))
        self.port = self.u.getsockname()[1]
        self.t = socket.create_server(('127.0.0.1', self.port))
        for f in (self.udp, self.tcp):
            threading.Thread(target=f, daemon=True).start()

    def udp(self):
        who = {}
        while True:
            try:
                d, a = self.u.recvfrom(65536)
            except ConnectionError:
                continue
            except OSError:
                return
            who.setdefault(a, Client(self, lambda m, a=a: self.u.sendto(m, a), a, 'udp')).take(d)

    def tcp(self):
        while True:
            try:
                s, a = self.t.accept()
            except OSError:
                return
            threading.Thread(target=self.one, args=(s, a), daemon=True).start()

    def one(self, s, a):  # a stream: messages one after the other, each filled up to four bytes
        s.setsockopt(socket.IPPROTO_TCP, socket.TCP_NODELAY, 1)
        f = s.makefile('rb')
        lock = threading.Lock()

        def send(m):
            with lock:
                s.sendall(m)

        c = Client(self, send, a, 'tcp')
        try:
            while len(h := f.read(4)) == 4:
                kind, n = struct.unpack('!HH', h)
                c.take(h + f.read(n + -n % 4 if kind & 0xC000 == 0x4000 else n + 16))
        except OSError:
            pass
        c.close()
