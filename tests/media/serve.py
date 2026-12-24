"""Serve a folder on localhost with byte ranges, as films need. serve.py <folder> [port]. "?slow" sends a file
in pieces; "?accept" gives the request's Accept header; every request is logged with what the browser says it
takes.
"""

import http.server
import os
import sys
import time
import urllib.parse

os.chdir(sys.argv[1])
PORT = int(sys.argv[2]) if len(sys.argv) > 2 else 8099


class Handler(http.server.SimpleHTTPRequestHandler):
    protocol_version = 'HTTP/1.1'
    extensions_map = {
        **http.server.SimpleHTTPRequestHandler.extensions_map,
        '.webp': 'image/webp',
        '.avif': 'image/avif',
        '.webm': 'video/webm',
        '.m4a': 'audio/mp4',
        '.mp4': 'video/mp4',
        '.ico': 'image/x-icon',
        '.js': 'text/javascript',
    }

    def log_message(self, f, *a):
        print(f % a, '| Accept:', self.headers.get('Accept'), '| Range:', self.headers.get('Range'), flush=True)

    def do_POST(self):  # a page reports its results
        print('[page]', self.rfile.read(int(self.headers.get('Content-Length', 0))).decode(), flush=True)
        self.answer(204, b'')

    def answer(self, status, body, **headers):
        self.send_response(status)
        self.send_header('Content-Length', str(len(body)))
        self.send_header('Cache-Control', 'no-store')
        for k, v in headers.items():
            self.send_header(k.replace('_', '-'), v)
        self.end_headers()
        return body

    def do_GET(self):
        url = urllib.parse.urlparse(self.path)
        path = urllib.parse.unquote(url.path).lstrip('/')
        # play-<file> plays that file, mse-<file> feeds it through MediaSource
        if path.startswith('play-'):
            path = 'one.html'
        if path.startswith('mse-'):
            path = 'mse.html'
        # src-<file>,<file>: only those
        if path.startswith('src-'):
            path = 'src.html'
        if url.query == 'accept':
            return self.wfile.write(self.answer(200, (self.headers.get('Accept') or '').encode()))
        if os.path.relpath(path or '.').startswith('..') or not os.path.isfile(path):
            return self.wfile.write(self.answer(404, b'no'))
        data, kind, wanted = open(path, 'rb').read(), self.guess_type(path), self.headers.get('Range')
        if wanted and wanted.startswith('bytes='):
            a, b = wanted[6:].split(',')[0].split('-')
            size = len(data)
            first = int(a) if a else size - int(b)
            last = min(int(b) if a and b else size - 1, size - 1)
            body = self.answer(
                206,
                data[first : last + 1],
                Content_Type=kind,
                Accept_Ranges='bytes',
                Content_Range=f'bytes {first}-{last}/{size}',
            )
        else:
            body = self.answer(200, data, Content_Type=kind, Accept_Ranges='bytes')
        if 'slow' not in url.query:
            return self.wfile.write(body)
        for i in range(8):
            self.wfile.write(body[len(body) * i // 8 : len(body) * (i + 1) // 8])
            self.wfile.flush()
            time.sleep(0.6)


http.server.ThreadingHTTPServer.daemon_threads = True
http.server.ThreadingHTTPServer(('127.0.0.1', PORT), Handler).serve_forever()
