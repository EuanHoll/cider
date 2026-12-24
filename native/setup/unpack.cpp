// Compressed streams, cpio archives, XML and property lists.
#include "read.h"
#include <algorithm>
#include <bzlib.h>
#include <lzma.h>
#include <zlib.h>

struct Input {
    SourceP s;
    u64 at = 0;
    Bytes b;

    explicit Input(SourceP s) : s(s) {}

    bool more() {
        size_t n = (size_t)std::min<u64>(1 << 20, s->size - at);
        if (n) {
            b = s->bytes(at, n);
            at += n;
        }
        return n != 0;
    }
};

struct Plain : Stream {
    Input i;
    size_t at = 0;

    explicit Plain(SourceP s) : i(s) {}

    size_t read(u8 *to, size_t n) override {
        if (at == i.b.size()) {
            at = 0;
            if (!i.more()) return 0;
        }
        n = std::min(n, i.b.size() - at);
        memcpy(to, &i.b[at], n);
        at += n;
        return n;
    }
};

struct Gzip : Stream {
    // all: also what follows the first file
    Input i;
    z_stream z{};
    bool end = false, all;

    explicit Gzip(SourceP s, bool all = false) : i(s), all(all) {
        if (inflateInit2(&z, 31) != Z_OK) throw std::bad_alloc();
    }

    ~Gzip() { inflateEnd(&z); }

    size_t read(u8 *to, size_t n) override {
        z.next_out = to;
        z.avail_out = (uInt)n;
        while (z.avail_out == n && !end) {
            if (!z.avail_in) {
                if (!i.more()) damaged("a compressed file that ends too early");
                z.next_in = i.b.data();
                z.avail_in = (uInt)i.b.size();
            }
            int r = inflate(&z, Z_NO_FLUSH);
            if (r == Z_STREAM_END) {
                if (all && (z.avail_in || i.at < i.s->size))
                    inflateReset(&z);
                else
                    end = true;
            } else if (r != Z_OK && r != Z_BUF_ERROR) {
                damaged("a compressed file");
            }
        }
        return n - z.avail_out;
    }
};

struct Bzip2 : Stream {
    Input i;
    bz_stream z{};
    bool end = false;

    explicit Bzip2(SourceP s) : i(s) {
        if (BZ2_bzDecompressInit(&z, 0, 0) != BZ_OK) throw std::bad_alloc();
    }

    ~Bzip2() { BZ2_bzDecompressEnd(&z); }

    size_t read(u8 *to, size_t n) override {
        z.next_out = (char *)to;
        z.avail_out = (unsigned)n;
        while (z.avail_out == n && !end) {
            if (!z.avail_in) {
                if (!i.more()) damaged("a compressed file that ends too early");
                z.next_in = (char *)i.b.data();
                z.avail_in = (unsigned)i.b.size();
            }
            int r = BZ2_bzDecompress(&z);
            if (r == BZ_STREAM_END)
                end = true;
            else if (r != BZ_OK)
                damaged("a compressed file");
        }
        return n - z.avail_out;
    }
};

struct Xz : Stream { // with several threads, which our own package is made for
    Input i;
    lzma_stream z = LZMA_STREAM_INIT;
    bool end = false, last = false;

    explicit Xz(SourceP s) : i(s) {
        lzma_mt m{};
        m.threads = std::clamp<u32>(lzma_cputhreads(), 1, 4);
        m.memlimit_threading = 512 << 20;
        m.memlimit_stop = 1 << 30;
        if (lzma_stream_decoder_mt(&z, &m) != LZMA_OK) throw std::bad_alloc();
    }

    ~Xz() { lzma_end(&z); }

    size_t read(u8 *to, size_t n) override {
        z.next_out = to;
        z.avail_out = n;
        while (z.avail_out == n && !end) {
            if (!z.avail_in && !last) {
                if (i.more()) {
                    z.next_in = i.b.data();
                    z.avail_in = i.b.size();
                } else {
                    last = true;
                }
            }
            check_cancel();
            auto r = lzma_code(&z, last ? LZMA_FINISH : LZMA_RUN);
            if (r == LZMA_STREAM_END)
                end = true;
            else if (r != LZMA_OK)
                damaged("a compressed file");
        }
        return n - z.avail_out;
    }
};

struct Pbzx : Stream { // Apple's row of xz files
    SourceP s;
    u64 at = 12;
    Bytes b;
    size_t used = 0;

    explicit Pbzx(SourceP s) : s(s) {}

    size_t read(u8 *to, size_t n) override {
        while (used == b.size()) {
            if (at == s->size) return 0;
            Bytes h = s->bytes(at, 16);
            u64 size = be64(&h[0]), packed = be64(&h[8]);
            at += 16;
            if (size > 256 << 20 || packed > 256 << 20) damaged("a compressed file");
            Bytes in = s->bytes(at, (size_t)packed);
            at += packed;
            used = 0;
            if (packed == size) {
                b = std::move(in);
                continue;
            }
            b.assign((size_t)size, 0);
            u64 memory = 512 << 20;
            size_t i = 0, o = 0;
            if (lzma_stream_buffer_decode(&memory, 0, nullptr, in.data(), &i, in.size(), b.data(), &o, b.size()) !=
                    LZMA_OK ||
                o != size)
                damaged("a compressed file");
        }
        n = std::min(n, b.size() - used);
        memcpy(to, &b[used], n);
        used += n;
        return n;
    }
};

StreamP unpack(SourceP s) {
    Bytes h = s->bytes(0, (size_t)std::min<u64>(6, s->size));
    h.resize(6);
    if (h[0] == 0x1f && h[1] == 0x8b) return std::make_unique<Gzip>(s);
    if (!memcmp(&h[0], "BZh", 3)) return std::make_unique<Bzip2>(s);
    if (!memcmp(&h[0], "pbzx", 4)) return std::make_unique<Pbzx>(s);
    if (!memcmp(&h[0],
                "\xfd"
                "7zXZ",
                6))
        return std::make_unique<Xz>(s);
    if (!memcmp(&h[0], "0707", 4)) return std::make_unique<Plain>(s);
    throw Error{Error::Unsupported,
                L"Apple packed this Safari in a new way that this Cider does not know. Look for a newer Cider."};
}

Bytes inflate_all(View in, size_t size) {
    Bytes out(size + 1);
    z_stream z{};
    if (inflateInit(&z) != Z_OK) throw std::bad_alloc();
    z.next_in = (Bytef *)in.p;
    z.avail_in = (uInt)in.n;
    z.next_out = out.data();
    z.avail_out = (uInt)out.size();
    int r = inflate(&z, Z_FINISH);
    inflateEnd(&z);
    if (r != Z_STREAM_END || z.total_out != size) damaged("a block that cannot be unpacked");
    out.resize(size);
    return out;
}

// ---- web archives ----
// The Internet Archive keeps Apple's update packages as WARC files: a row of records, each with a head, and in an
// answer of a server also the head of HTTP. The first package in it is taken out into memory. Who made the archive
// does not matter: Apple's signature is checked afterwards.
SourceP package_in_web_archive(SourceP s) {
    StreamP z;
    if (be16(s->bytes(0, 2).data()) == 0x1f8b)
        z = std::make_unique<Gzip>(s, true);
    else
        z = std::make_unique<Plain>(s);
    Bytes b(1 << 20);
    size_t at = 0, n = 0;
    u64 before = 0;
    auto more = [&] {
        check_cancel();
        before += n;
        at = 0;
        n = z->read(b.data(), b.size());
        if (before > 4ull << 30) damaged("a web archive of an impossible size");
        return n != 0;
    };
    auto place = [&] { return before + at; };
    bool first = true;
    auto line = [&](std::string &l) {
        for (l.clear();;) {
            if (at == n && !more()) return false;
            char c = b[at++];
            if (c == '\n') {
                if (!l.empty() && l.back() == '\r') l.pop_back();
                return true;
            }
            if (l.size() > 65536) {
                if (first) return true;
                damaged("a web archive");
            }
            l += c;
        }
    };
    auto value = [](const std::string &l, const char *name) {
        size_t k = strlen(name);
        return _strnicmp(l.c_str(), name, k) ? "" : l.c_str() + std::min(l.find_first_not_of(" \t", k), l.size());
    };
    std::string l;
    while (line(l)) {
        if (l.empty()) continue;
        if (l.compare(0, 5, "WARC/")) {
            if (first) break;
            damaged("a web archive");
        }
        first = false;
        u64 left = 0;
        bool answer = false;
        for (;;) {
            if (!line(l)) damaged("a web archive that ends too early");
            if (l.empty()) break;
            if (const char *v = value(l, "Content-Length:"); *v) left = _strtoui64(v, 0, 10);
            if (!_stricmp(value(l, "WARC-Type:"), "response")) answer = true;
        }
        if (left > 2ull << 30) damaged("a web archive with impossible sizes");
        u64 end = place() + left;
        if (answer) {
            while (place() < end && line(l) && !l.empty()) {}
            if (place() > end) damaged("a web archive");
            u8 mark[4]{};
            Bytes out;
            size_t got = 0;
            for (; got < 4 && place() < end; got++) {
                if (at == n && !more()) damaged("a web archive that ends too early");
                mark[got] = b[at++];
            }
            if (got == 4 && be32(mark) == 'xar!') {
                out.reserve((size_t)std::min<u64>(end - place() + 4, 256 << 20));
                out.assign(mark, mark + 4);
                while (place() < end) {
                    if (at == n && !more()) damaged("a web archive that ends too early");
                    size_t k = (size_t)std::min<u64>(n - at, end - place());
                    out.insert(out.end(), &b[at], &b[at] + k);
                    at += k;
                }
                return std::make_shared<Memory>(std::move(out));
            }
        }
        while (place() < end) {
            if (at == n && !more()) damaged("a web archive that ends too early");
            at += (size_t)std::min<u64>(n - at, end - place());
        }
    }
    throw Error{
        Error::Wrong,
        L"There is no Safari Technology Preview in this archive. Choose the file that the first page links to."};
}

// ---- cpio, in the two forms that packages use ----
void cpio(Stream &s, const std::function<bool(const Entry &)> &want, const std::function<void(Entry &)> &each) {
    auto fill = [&](u8 *to, size_t n) {
        while (n) {
            check_cancel();
            size_t got = s.read(to, n);
            if (!got) damaged("a list of files that ends too early");
            to += got;
            n -= got;
        }
    };
    auto skip = [&](u64 n) {
        Bytes b((size_t)std::min<u64>(n, 1 << 20));
        while (n) {
            size_t m = (size_t)std::min<u64>(n, b.size());
            fill(b.data(), m);
            n -= m;
        }
    };
    auto number = [&](const u8 *p, int digits, int base) {
        u64 v = 0;
        for (int i = 0; i < digits; i++) {
            int c = p[i], d = c >= '0' && c <= '9'                 ? c - '0'
                              : (c | 32) >= 'a' && (c | 32) <= 'f' ? (c | 32) - 'a' + 10
                                                                   : 99;
            if (d >= base) damaged("a list of files");
            v = v * base + d;
        }
        return v;
    };
    u64 total = 0;
    for (size_t count = 0;; count++) {
        u8 h[110];
        fill(h, 6);
        bool old = !memcmp(h, "070707", 6);
        if (!old && memcmp(h, "070701", 6) && memcmp(h, "070702", 6)) damaged("a list of files");
        fill(h + 6, old ? 70 : 104);
        Entry e;
        e.mode = (u32)(old ? number(h + 18, 6, 8) : number(h + 14, 8, 16));
        e.size = old ? number(h + 65, 11, 8) : number(h + 54, 8, 16);
        u64 n = old ? number(h + 59, 6, 8) : number(h + 94, 8, 16);
        if (!n || n > 4096 || e.size > 1 << 30 || (total += e.size) > 8ull << 30 || count > 500000)
            damaged("a list of files with impossible sizes");
        e.name.resize((size_t)n);
        fill((u8 *)e.name.data(), (size_t)n);
        if (e.name.back()) damaged("a list of files");
        e.name.pop_back();
        if (!old) skip((4 - (110 + n) % 4) % 4);
        if (e.name == "TRAILER!!!") return;
        if (e.name.find('\0') != e.name.npos) damaged("a file with an impossible name");
        bool link = e.mode >> 12 == 10;
        if (link && (!e.size || e.size > 1024)) damaged("a link");
        if (link || want(e)) {
            e.data.resize((size_t)e.size);
            fill(e.data.data(), (size_t)e.size);
            if (link) {
                e.link.assign((char *)e.data.data(), e.data.size());
                if (e.link.find('\0') != e.link.npos) damaged("a link");
            }
            if (!old) skip((4 - e.size % 4) % 4);
            each(e);
        } else {
            skip(e.size + (old ? 0 : (4 - e.size % 4) % 4));
        }
    }
}

// ---- XML ----
Bytes base64(const std::string &s) {
    Bytes b;
    b.reserve(s.size() * 3 / 4);
    u32 v = 0;
    int n = 0;
    for (u8 c : s) {
        int d = c >= 'A' && c <= 'Z'   ? c - 'A'
                : c >= 'a' && c <= 'z' ? c - 'a' + 26
                : c >= '0' && c <= '9' ? c - '0' + 52
                : c == '+'             ? 62
                : c == '/'             ? 63
                                       : -1;
        if (d < 0) {
            if (c == '=' || c <= ' ') continue;
            damaged("base64 text");
        }
        v = v << 6 | d;
        if (++n == 4) {
            b.push_back(v >> 16);
            b.push_back(v >> 8);
            b.push_back(v);
            n = 0;
            v = 0;
        }
    }
    if (n == 3) {
        b.push_back(v >> 10);
        b.push_back(v >> 2);
    }
    if (n == 2) b.push_back(v >> 4);
    return b;
}

struct XmlReader {
    const char *p, *end;
    size_t count = 0;

    bool is(const char *s) const {
        size_t n = strlen(s);
        return (size_t)(end - p) >= n && !memcmp(p, s, n);
    }

    void past(const char *s) {
        size_t n = strlen(s);
        const char *q = std::search(p, end, s, s + n);
        if (q == end) damaged("XML that ends too early");
        p = q + n;
    }

    void space() {
        while (p < end && isspace((u8)*p))
            p++;
    }

    std::string word() {
        const char *a = p;
        while (p < end && !isspace((u8)*p) && !strchr("<>/=\"'", *p))
            p++;
        if (a == p) damaged("XML");
        return {a, p};
    }

    static std::string plain(const char *a, const char *b) {
        std::string s;
        while (a < b) {
            if (*a != '&') {
                s += *a++;
                continue;
            }
            const char *e = std::find(a, std::min(b, a + 12), ';');
            if (e == b || *e != ';') damaged("XML");
            std::string n(a + 1, e);
            a = e + 1;
            if (n == "lt") {
                s += '<';
            } else if (n == "gt") {
                s += '>';
            } else if (n == "amp") {
                s += '&';
            } else if (n == "quot") {
                s += '"';
            } else if (n == "apos") {
                s += '\'';
            } else if (n.size() > 1 && n[0] == '#') {
                u32 c = strtoul(n.c_str() + (n[1] == 'x' ? 2 : 1), 0, n[1] == 'x' ? 16 : 10);
                if (!c || c > 0x10ffff) damaged("XML");
                std::wstring w;
                if (c > 0xffff)
                    w = {(wchar_t)(0xd800 + ((c - 0x10000) >> 10)), (wchar_t)(0xdc00 + (c & 0x3ff))};
                else
                    w = (wchar_t)c;
                s += narrow(w);
            } else {
                damaged("XML");
            }
        }
        return s;
    }

    void misc() {
        for (;;) {
            space();
            if (is("<?"))
                past("?>");
            else if (is("<!--"))
                past("-->");
            else if (is("<!DOCTYPE"))
                past(">");
            else
                return;
        }
    }

    Xml element(int depth) {
        if (p >= end || *p != '<' || depth > 64 || ++count > 1000000) damaged("XML");
        p++;
        Xml x;
        x.name = word();
        for (;;) {
            space();
            if (is("/>")) {
                p += 2;
                return x;
            }
            if (is(">")) {
                p++;
                break;
            }
            std::string n = word();
            space();
            if (!is("=")) damaged("XML");
            p++;
            space();
            if (p >= end || (*p != '"' && *p != '\'')) damaged("XML");
            char q = *p++;
            const char *a = p;
            p = std::find(p, end, q);
            if (p == end) damaged("XML");
            x.attributes[n] = plain(a, p++);
        }
        for (;;) {
            const char *a = p;
            p = std::find(p, end, '<');
            if (p == end) damaged("XML that ends too early");
            x.text += plain(a, p);
            if (is("<!--")) {
                past("-->");
            } else if (is("<![CDATA[")) {
                p += 9;
                a = p;
                past("]]>");
                x.text.append(a, p - 3);
            } else if (is("</")) {
                p += 2;
                if (word() != x.name) damaged("XML");
                space();
                if (!is(">")) damaged("XML");
                p++;
                return x;
            } else {
                x.children.push_back(element(depth + 1));
            }
        }
    }
};

Xml parse_xml(View v) {
    XmlReader r{(const char *)v.p, (const char *)v.p + v.n};
    if (r.is("\xef\xbb\xbf")) r.p += 3;
    r.misc();
    return r.element(0);
}

// ---- property lists ----
static Value plist_of(const Xml &x) {
    Value v;
    v.text = x.text;
    auto &n = x.name;
    if (n == "dict") {
        v.kind = Value::Dict;
        v.text.clear();
        if (x.children.size() % 2) damaged("a property list");
        for (size_t i = 0; i < x.children.size(); i += 2) {
            if (x.children[i].name != "key") damaged("a property list");
            v.items.push_back({x.children[i].text, plist_of(x.children[i + 1])});
        }
    } else if (n == "array") {
        v.kind = Value::Array;
        v.text.clear();
        for (auto &c : x.children)
            v.items.push_back({"", plist_of(c)});
    } else if (n == "string") {
        v.kind = Value::String;
    } else if (n == "integer") {
        v.kind = Value::Int;
    } else if (n == "real") {
        v.kind = Value::Real;
    } else if (n == "date") {
        v.kind = Value::Date;
    } else if (n == "true" || n == "false") {
        v.kind = Value::Bool;
        v.text = n;
    } else if (n == "data") {
        v.kind = Value::Data;
        Bytes b = base64(x.text);
        v.text.assign((char *)b.data(), b.size());
    } else {
        damaged("a property list");
    }
    return v;
}

struct Binary {
    View v;
    u64 count, table;
    u32 offset_size, ref_size;
    size_t made = 0;

    u64 number(u64 at, u32 n) const {
        const u8 *p = v.at(at, n);
        u64 r = 0;
        for (u32 i = 0; i < n; i++)
            r = r << 8 | p[i];
        return r;
    }

    Value object(u64 i, int depth) {
        if (i >= count || depth > 64 || ++made > 200000) damaged("a property list");
        u64 at = number(table + i * offset_size, offset_size);
        u8 m = *v.at(at++, 1);
        u32 type = m >> 4;
        u64 n = m & 15;
        Value r;
        if (type >= 4 && n == 15) {
            u8 k = *v.at(at++, 1);
            if (k >> 4 != 1 || (k & 15) > 3) damaged("a property list");
            u32 s = 1 << (k & 15);
            n = number(at, s);
            at += s;
            if (n > v.n) damaged("a property list");
        }
        switch (type) {
        case 0:
            if (m != 8 && m != 9) damaged("a property list");
            r.kind = Value::Bool;
            r.text = m == 9 ? "true" : "false";
            return r;
        case 1:
            if (n > 3) damaged("a property list");
            r.kind = Value::Int;
            {
                u64 x = number(at, 1 << n);
                r.text = n == 3 ? std::to_string((i64)x) : std::to_string(x);
            }
            return r;
        case 4:
            r.kind = Value::Data;
            r.text.assign((char *)v.at(at, n), (size_t)n);
            return r;
        case 5:
            r.kind = Value::String;
            r.text.assign((char *)v.at(at, n), (size_t)n);
            return r;
        case 6: {
            r.kind = Value::String;
            const u8 *p = v.at(at, n * 2);
            std::wstring w;
            for (u64 k = 0; k < n; k++)
                w += (wchar_t)be16(p + 2 * k);
            r.text = narrow(w);
            return r;
        }
        case 10:
            r.kind = Value::Array;
            for (u64 k = 0; k < n; k++)
                r.items.push_back({"", object(number(at + k * ref_size, ref_size), depth + 1)});
            return r;
        case 13:
            for (u64 k = 0; k < n; k++) {
                Value key = object(number(at + k * ref_size, ref_size), depth + 1);
                if (key.kind != Value::String) damaged("a property list");
                r.items.push_back({key.text, object(number(at + (n + k) * ref_size, ref_size), depth + 1)});
            }
            return r;
        }
        // Real numbers and dates do not occur in the lists read here
        damaged("a property list with something unusual");
    }
};

Value parse_plist(View v) {
    if (v.n < 40 || memcmp(v.p, "bplist00", 8)) {
        Xml x = parse_xml(v);
        if (x.name != "plist" || x.children.size() != 1) damaged("a property list");
        return plist_of(x.children[0]);
    }
    const u8 *t = v.p + v.n - 32;
    Binary b{v, be64(t + 8), be64(t + 24), t[6], t[7]};
    if (!b.offset_size || b.offset_size > 8 || !b.ref_size || b.ref_size > 8 || b.count > v.n || b.table > v.n)
        damaged("a property list");
    return b.object(be64(t + 16), 0);
}

static std::string escaped(const std::string &s) {
    std::string r;
    for (size_t i = 0; i < s.size(); i++) {
        char c = s[i];
        if (c == '\r') {
            r += '\n';
            if (i + 1 < s.size() && s[i + 1] == '\n') i++;
        } else if (c == '&') {
            r += "&amp;";
        } else if (c == '<') {
            r += "&lt;";
        } else if (c == '>') {
            r += "&gt;";
        } else {
            r += c;
        }
    }
    return r;
}

static void write_value(const Value &v, std::string &o, int depth) {
    std::string tab(depth, '\t');
    auto line = [&](const char *tag, const std::string &t) {
        o += tab + "<" + tag + ">" + escaped(t) + "</" + tag + ">\n";
    };
    switch (v.kind) {
    case Value::Dict:
        if (v.items.empty()) {
            o += tab + "<dict/>\n";
            break;
        }
        o += tab + "<dict>\n";
        for (auto &[k, x] : v.items) {
            o += tab + "\t<key>" + escaped(k) + "</key>\n";
            write_value(x, o, depth + 1);
        }
        o += tab + "</dict>\n";
        break;
    case Value::Array:
        if (v.items.empty()) {
            o += tab + "<array/>\n";
            break;
        }
        o += tab + "<array>\n";
        for (auto &i : v.items)
            write_value(i.second, o, depth + 1);
        o += tab + "</array>\n";
        break;
    case Value::String: line("string", v.text); break;
    case Value::Int: line("integer", v.text); break;
    case Value::Real: line("real", v.text); break;
    case Value::Date: line("date", v.text); break;
    case Value::Bool: o += tab + "<" + v.text + "/>\n"; break;
    case Value::Data: { // lines of 76 characters less 8 for each tab, but not shorter than 16
        static const char *A = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/";
        size_t row = std::max(16, 76 - 8 * depth) / 4 * 3;
        o += tab + "<data>\n";
        for (size_t i = 0; i < v.text.size(); i += row) {
            o += tab;
            for (size_t k = i; k < std::min(i + row, v.text.size()); k += 3) {
                size_t n = v.text.size() - k;
                u32 x = (u8)v.text[k] << 16 | (n > 1 ? (u8)v.text[k + 1] << 8 : 0) | (n > 2 ? (u8)v.text[k + 2] : 0);
                o += A[x >> 18];
                o += A[x >> 12 & 63];
                o += n > 1 ? A[x >> 6 & 63] : '=';
                o += n > 2 ? A[x & 63] : '=';
            }
            o += "\n";
        }
        o += tab + "</data>\n";
    }
    }
}

Bytes write_plist(const Value &v) {
    std::string o = "<?xml version=\"1.0\" encoding=\"UTF-8\"?>\n<!DOCTYPE plist PUBLIC \"-//Apple//DTD PLIST "
                    "1.0//EN\" \"http://www.apple.com/DTDs/PropertyList-1.0.dtd\">\n<plist version=\"1.0\">\n";
    write_value(v, o, 0);
    o += "</plist>\n";
    return Bytes(o.begin(), o.end());
}
