// Reading Apple's download: disk image (dmg.cpp) -> package (pkg.cpp) -> files. All of it is untrusted: every size
// and offset is checked before use, and a problem is thrown as an Error whose text is shown to the user.
#pragma once
#define UNICODE
#define NOMINMAX
#include <windows.h>
#include <cstdint>
#include <atomic>
#include <functional>
#include <map>
#include <memory>
#include <string>
#include <vector>
using u8 = uint8_t;
using u16 = uint16_t;
using u32 = uint32_t;
using u64 = uint64_t;
using i64 = int64_t;
using Bytes = std::vector<u8>;

struct Error {
    enum Kind { Wrong, Damaged, Unsupported, Full, Other, Cancelled } kind;

    std::wstring text;
};

[[noreturn]] void damaged(const char *what); // the download is damaged: what was found, for a report
[[noreturn]] void windows_error(const std::wstring &doing, DWORD e = GetLastError());
extern std::atomic<bool> cancelled;

inline void check_cancel() {
    if (cancelled) throw Error{Error::Cancelled};
}

std::wstring wide(const std::string &utf8);
std::string narrow(const std::wstring &w);

inline u16 be16(const u8 *p) { return p[0] << 8 | p[1]; }

inline u32 be32(const u8 *p) { return (u32)be16(p) << 16 | be16(p + 2); }

inline u64 be64(const u8 *p) { return (u64)be32(p) << 32 | be32(p + 4); }

inline u16 le16(const u8 *p) { return p[0] | p[1] << 8; }

inline u32 le32(const u8 *p) { return le16(p) | (u32)le16(p + 2) << 16; }

inline u64 le64(const u8 *p) { return le32(p) | (u64)le32(p + 4) << 32; }

inline bool inside(u64 at, u64 n, u64 size) { return at <= size && n <= size - at; }

struct View { // bytes with a checked way in
    const u8 *p;
    size_t n;

    View(const u8 *p, size_t n) : p(p), n(n) {}

    View(const Bytes &b) : p(b.data()), n(b.size()) {}

    const u8 *at(u64 o, u64 len) const {
        if (!inside(o, len, n)) damaged("a record that ends outside its block");
        return p + o;
    }

    View part(u64 o, u64 len) const { return {at(o, len), (size_t)len}; }
};

struct Source { // something with random access
    u64 size = 0;

    virtual ~Source() {}

    void read(u64 at, void *to, size_t n) {
        if (!inside(at, n, size)) damaged("data that lies outside the file");
        check_cancel();
        if (n) get(at, (u8 *)to, n);
    }

    Bytes bytes(u64 at, size_t n) {
        if (!inside(at, n, size)) damaged("data that lies outside the file");
        Bytes b(n);
        read(at, b.data(), n);
        return b;
    }

protected:
    virtual void get(u64 at, u8 *to, size_t n) = 0;
};

using SourceP = std::shared_ptr<Source>;

struct Memory : Source {
    Bytes b;

    explicit Memory(Bytes x) : b(std::move(x)) { size = b.size(); }

    void get(u64 at, u8 *to, size_t n) override { memcpy(to, &b[at], n); }
};

// n bytes at `at` come from `from` of the source below
struct Piece {
    u64 at, from, n;
};

SourceP pieces(SourceP below, std::vector<Piece> list, u64 size); // in order and without gaps
SourceP open_file(const std::wstring &path);

// The .pkg in a disk image or a web archive (or the file itself, if it is a package)
SourceP package_in(SourceP file);
SourceP package_in_web_archive(SourceP file); // the same for a .warc or .warc.gz only

// 0: the end
struct Stream {
    virtual ~Stream() {}

    virtual size_t read(u8 *to, size_t n) = 0;
};

using StreamP = std::unique_ptr<Stream>;
StreamP unpack(SourceP s);               // gzip, xz, bzip2, pbzx or nothing, by its first bytes
Bytes inflate_all(View in, size_t size); // zlib data that must give `size` bytes

struct Entry {
    std::string name, link;
    u32 mode;
    u64 size;
    Bytes data;

    bool dir() const { return mode >> 12 == 4; }

    bool file() const { return mode >> 12 == 8; }
};

// want: read its data?
void cpio(Stream &s, const std::function<bool(const Entry &)> &want, const std::function<void(Entry &)> &each);

struct Xml {
    std::string name, text;
    std::map<std::string, std::string> attributes;
    std::vector<Xml> children;

    const Xml *child(const char *n) const {
        for (auto &c : children)
            if (c.name == n) return &c;
        return nullptr;
    }
};

Xml parse_xml(View v);
Bytes base64(const std::string &s);

// text: also numbers, as written
struct Value {
    enum Kind { Dict, Array, String, Int, Real, Bool, Data, Date } kind = Dict;

    std::string text;
    std::vector<std::pair<std::string, Value>> items;

    Value *get(const std::string &key) {
        for (auto &i : items)
            if (i.first == key) return &i.second;
        return nullptr;
    }

    Value &dict(const std::string &key) {
        if (auto v = get(key)) return *v;
        items.push_back({key, {}});
        return items.back().second;
    }

    void set(const std::string &key, const std::string &v) { dict(key) = {String, v}; }
};

Value parse_plist(View v);         // XML or binary
Bytes write_plist(const Value &v); // XML, byte for byte as Python's plistlib writes it

struct Package { // a signed xar archive

    struct Item {
        u64 offset, size, length;
        bool packed;
        std::string style, sum;
    };

    SourceP file;
    u64 heap;
    std::map<std::string, Item> items;
    explicit Package(SourceP s, bool need_signature = true);
    Bytes get(const std::string &name); // a small file, checked

    // A big one; checked as a whole first
    StreamP open(const std::string &name, const std::function<void(double)> &progress);
};

Bytes digest(const wchar_t *algorithm, View v);
