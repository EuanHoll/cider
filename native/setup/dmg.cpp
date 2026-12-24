// Apple's disk image: the compressed container (UDIF), then the file system in it (APFS, or HFS+ in older ones), then
// the package.
#include "read.h"
#include <algorithm>
#include <list>
#include <mutex>
#include <bzlib.h>
#include <lzfse.h>
#include <lzma.h>

std::atomic<bool> cancelled;

std::wstring wide(const std::string &s) {
    std::wstring w(MultiByteToWideChar(CP_UTF8, 0, s.data(), (int)s.size(), 0, 0), 0);
    MultiByteToWideChar(CP_UTF8, 0, s.data(), (int)s.size(), w.data(), (int)w.size());
    return w;
}

std::string narrow(const std::wstring &w) {
    std::string s(WideCharToMultiByte(CP_UTF8, 0, w.data(), (int)w.size(), 0, 0, 0, 0), 0);
    WideCharToMultiByte(CP_UTF8, 0, w.data(), (int)w.size(), s.data(), (int)s.size(), 0, 0);
    return s;
}

void damaged(const char *what) {
    throw Error{Error::Damaged,
                L"The download is damaged or incomplete (" + wide(what) + L"). Download it again from Apple."};
}

void windows_error(const std::wstring &doing, DWORD e) {
    if (e == ERROR_DISK_FULL || e == ERROR_HANDLE_DISK_FULL || e == ERROR_DISK_QUOTA_EXCEEDED)
        throw Error{Error::Full, L"The disk is full. Safari needs about 2 GB. Free some space and try again."};
    wchar_t *m = nullptr;
    FormatMessageW(FORMAT_MESSAGE_ALLOCATE_BUFFER | FORMAT_MESSAGE_FROM_SYSTEM | FORMAT_MESSAGE_IGNORE_INSERTS, 0, e, 0,
                   (wchar_t *)&m, 0, 0);
    std::wstring s = doing + L" did not work.\n" + (m ? m : L"Windows error " + std::to_wstring(e));
    LocalFree(m);
    throw Error{Error::Other, s};
}

struct File : Source {
    HANDLE h;

    explicit File(HANDLE h) : h(h) {
        LARGE_INTEGER n;
        if (GetFileSizeEx(h, &n)) size = n.QuadPart;
    }

    ~File() { CloseHandle(h); }

    void get(u64 at, u8 *to, size_t n) override {
        while (n) {
            OVERLAPPED o{};
            o.Offset = (DWORD)at;
            o.OffsetHigh = (DWORD)(at >> 32);
            DWORD got = 0;
            if (!ReadFile(h, to, (DWORD)std::min<size_t>(n, 1 << 24), &got, &o)) windows_error(L"Reading the download");
            if (!got) damaged("it ends too early");
            at += got;
            to += got;
            n -= got;
        }
    }
};

// Nobody can change it while it is open
SourceP open_file(const std::wstring &path) {
    HANDLE h = CreateFileW(path.c_str(), GENERIC_READ, FILE_SHARE_READ, 0, OPEN_EXISTING, 0, 0);
    if (h == INVALID_HANDLE_VALUE) windows_error(L"Opening " + path);
    return std::make_shared<File>(h);
}

struct Pieces : Source {
    SourceP below;
    std::vector<Piece> list;

    void get(u64 at, u8 *to, size_t n) override {
        auto i = std::upper_bound(list.begin(), list.end(), at, [](u64 a, const Piece &p) { return a < p.at; });
        while (n) {
            if (i == list.begin()) damaged("a gap in a file");
            auto &p = i[-1];
            u64 skip = at - p.at;
            if (skip >= p.n) damaged("a gap in a file");
            size_t m = (size_t)std::min<u64>(n, p.n - skip);
            below->read(p.from + skip, to, m);
            at += m;
            to += m;
            n -= m;
            ++i;
            if (n && (i - 1) == list.end()) damaged("a gap in a file");
        }
    }
};

SourceP pieces(SourceP below, std::vector<Piece> list, u64 size) {
    auto s = std::make_shared<Pieces>();
    u64 end = 0;
    for (auto &p : list) {
        if (p.at != end || !inside(p.from, p.n, below->size)) damaged("a file with a wrong place on the disk");
        end += p.n;
    }
    if (end < size) damaged("a file that is shorter than it says");
    s->below = below;
    s->list = std::move(list);
    s->size = size;
    return s;
}

// ---- the container: a table of blocks, each compressed by itself ----
struct Image : Source {
    struct Run {
        u64 at, n, from, length;
        u32 type;
    };

    SourceP file;
    std::vector<Run> runs;
    std::vector<u64> parts;
    std::list<std::pair<size_t, Bytes>> cache;
    std::mutex lock;
    static constexpr u32 ZERO = 0, RAW = 1, IGNORED = 2, ZLIB = 0x80000005, BZIP2 = 0x80000006, LZFSE = 0x80000007,
                         LZMA = 0x80000008, COMMENT = 0x7ffffffe, END = 0xffffffff;

    Bytes unpacked(const Run &r) {
        Bytes in = file->bytes(r.from, (size_t)r.length), out((size_t)r.n);
        size_t got = 0;
        if (r.type == ZLIB) return inflate_all(in, out.size());
        if (r.type == BZIP2) {
            unsigned n = (unsigned)out.size();
            if (BZ2_bzBuffToBuffDecompress((char *)out.data(), &n, (char *)in.data(), (unsigned)in.size(), 0, 0) !=
                BZ_OK)
                damaged("a block that cannot be unpacked");
            got = n;
        }
        if (r.type == LZFSE) got = lzfse_decode_buffer(out.data(), out.size(), in.data(), in.size(), nullptr);
        if (r.type == LZMA) {
            u64 memory = 256 << 20;
            size_t i = 0;
            if (lzma_stream_buffer_decode(&memory, 0, nullptr, in.data(), &i, in.size(), out.data(), &got,
                                          out.size()) != LZMA_OK)
                damaged("a block that cannot be unpacked");
        }
        if (got != out.size()) damaged("a block that cannot be unpacked");
        return out;
    }

    void get(u64 at, u8 *to, size_t n) override {
        std::lock_guard g(lock);
        while (n) {
            auto i = std::upper_bound(runs.begin(), runs.end(), at, [](u64 a, const Run &r) { return a < r.at; });
            if (i == runs.begin()) damaged("a gap in the image");
            const Run &r = *--i;
            u64 skip = at - r.at;
            if (skip >= r.n) damaged("a gap in the image");
            size_t m = (size_t)std::min<u64>(n, r.n - skip);
            if (r.type == ZERO || r.type == IGNORED) {
                memset(to, 0, m);
            } else if (r.type == RAW) {
                file->read(r.from + skip, to, m);
            } else {
                size_t k = i - runs.begin();
                auto c = std::find_if(cache.begin(), cache.end(), [&](auto &x) { return x.first == k; });
                if (c == cache.end()) {
                    cache.push_front({k, unpacked(r)});
                    if (cache.size() > 4) cache.pop_back();
                } else {
                    cache.splice(cache.begin(), cache, c);
                }
                memcpy(to, cache.front().second.data() + skip, m);
            }
            at += m;
            to += m;
            n -= m;
        }
    }

    explicit Image(SourceP f) : file(f) {
        Bytes k = f->bytes(f->size - 512, 512);
        u64 data = be64(&k[24]), xml = be64(&k[216]), xml_size = be64(&k[224]);
        if (be32(&k[8]) != 512 || xml_size > 64 << 20) damaged("the image's own description");
        Value v = parse_plist(f->bytes(xml, (size_t)xml_size));
        Value *forks = v.get("resource-fork"), *tables = forks ? forks->get("blkx") : nullptr;
        if (!tables) damaged("the image has no table of blocks");
        for (auto &[_, t] : tables->items) {
            Value *d = t.get("Data");
            if (!d || d->kind != Value::Data) continue;
            View b((const u8 *)d->text.data(), d->text.size());
            const u8 *h = b.at(0, 204);
            if (be32(h) != 'mish') damaged("a table of blocks");
            u64 first = be64(h + 8), base = be64(h + 24);
            u32 n = be32(h + 200);
            parts.push_back(first * 512);
            if (first > 1ull << 40) damaged("a table of blocks");
            for (u32 i = 0; i < n; i++) {
                const u8 *r = b.at(204 + 40ull * i, 40);
                u32 type = be32(r);
                if (type == COMMENT || type == END) continue;
                u64 s = be64(r + 8), c = be64(r + 16), from = be64(r + 24), length = be64(r + 32);
                if (!c) continue;
                if (s > 1ull << 40 || c > 1ull << 40 || base > f->size || data > f->size || from > f->size)
                    damaged("a table of blocks");
                Run x{(first + s) * 512, c * 512, data + base + from, length, type};
                bool packed = type >= ZLIB && type <= LZMA, plain = type == RAW, none = type == ZERO || type == IGNORED;
                if (!packed && !plain && !none)
                    throw Error{Error::Unsupported, L"This disk image is packed in a way that Cider does not know."};
                if ((packed && x.n > 64 << 20) || (plain && length < x.n) ||
                    (!none && !inside(x.from, length, f->size)))
                    damaged("a table of blocks");
                runs.push_back(x);
                size = std::max(size, x.at + x.n);
            }
        }
        std::sort(runs.begin(), runs.end(), [](auto &a, auto &b) { return a.at < b.at; });
        for (size_t i = 1; i < runs.size(); i++)
            if (runs[i].at < runs[i - 1].at + runs[i - 1].n) damaged("blocks that overlap");
    }
};

// ---- the file systems: of all files only packages matter, wherever they lie ----
struct Found {
    std::string name;
    SourceP file;
};

const char *package_ending = ".pkg"; // the test looks for other files

static bool is_package(const std::string &n) {
    size_t k = strlen(package_ending);
    return n.size() > k && !_stricmp(n.c_str() + n.size() - k, package_ending);
}

void (*block_test)(Bytes &);           // the test changes blocks here, after their checksum
static constexpr size_t MANY = 200000; // more blocks or records than any image like this has: it runs in circles

struct Apfs {
    // object -> newest version, block
    Source &s;
    u64 base;
    u32 bs = 4096;
    size_t seen = 0;
    std::map<u64, std::pair<u64, u64>> places;

    struct Inode {
        u64 data = 0, size = 0;
    };

    std::map<u64, Inode> inodes;
    std::map<u64, std::string> names;
    std::map<u64, std::vector<Piece>> extents;
    u64 names_flags = 0;

    Bytes block(u64 n) {
        if (++seen > MANY || n > 1ull << 40) damaged("a disk that runs in circles");
        Bytes b = s.bytes(base + n * bs, bs);
        u64 a = 0, c = 0;
        for (u32 i = 8; i < bs; i += 4) {
            a = (a + le32(&b[i])) % 0xffffffff;
            c = (c + a) % 0xffffffff;
        }
        u64 x = 0xffffffff - (a + c) % 0xffffffff, y = 0xffffffff - (a + x) % 0xffffffff;
        if (le64(&b[0]) != (y << 32 | x)) damaged("a block with a wrong checksum");
        if (block_test) block_test(b);
        return b;
    }

    u64 place(u64 object) {
        auto i = places.find(object);
        if (i == places.end()) damaged("a missing part of the disk");
        return i->second.second;
    }

    // Every record of a B-tree, in order
    template <class F> void tree(u64 at, bool fixed_places, F each, int depth = 0) {
        Bytes b = block(at);
        View v(b);
        u16 flags = le16(&b[32]), level = le16(&b[34]);
        u32 n = le32(&b[36]);
        u64 toc = 56 + le16(&b[40]), keys = toc + le16(&b[42]), end = bs - (flags & 1 ? 40 : 0);
        if (depth > 12 || n > bs) damaged("a list on the disk");
        for (u32 i = 0; i < n; i++) {
            u32 k, kn = 16, d, dn = flags & 2 ? 16 : 8; // sizes of an object map's records, which are not stored
            if (flags & 4) {
                const u8 *t = v.at(toc + 4ull * i, 4);
                k = le16(t);
                d = le16(t + 2);
            } else {
                const u8 *t = v.at(toc + 8ull * i, 8);
                k = le16(t);
                kn = le16(t + 2);
                d = le16(t + 4);
                dn = le16(t + 6);
            }
            if (d > end) damaged("a list on the disk");
            View key = v.part(keys + k, kn), value = v.part(end - d, dn);
            if (flags & 2) {
                each(key, value);
            } else {
                if (!level) damaged("a list on the disk");
                u64 child = le64(value.at(0, 8));
                tree(fixed_places ? child : place(child), fixed_places, each, depth + 1);
            }
        }
    }

    void map(u64 at) {
        places.clear();
        Bytes o = block(at);
        tree(le64(&o[48]), true, [&](View k, View v) {
            u64 id = le64(k.at(0, 16)), x = le64(k.p + 8);
            auto &p = places[id];
            if (x >= p.first) p = {x, le64(v.at(8, 8))};
        });
    }

    Apfs(Source &s, u64 base) : s(s), base(base) {
        Bytes h = s.bytes(base, 4096);
        bs = le32(&h[36]);
        if (bs < 4096 || bs > 65536 || bs & (bs - 1)) damaged("the disk's size of blocks");
        Bytes best = block(0);
        u32 n = le32(&best[104]) & 0x7fffffff;
        u64 area = le64(&best[112]);
        if (n > 4096) damaged("the disk's description");
        for (u32 i = 0; i < n; i++) {
            Bytes b = s.bytes(base + (area + i) * bs, bs);
            if (!memcmp(&b[32], "NXSB", 4) && le64(&b[16]) > le64(&best[16])) {
                try {
                    best = block(area + i);
                } catch (Error &e) {
                    if (e.kind != Error::Damaged) throw;
                }
            }
        }
        map(le64(&best[160]));
        u64 volume = le64(&best[184]);
        Bytes a = block(place(volume));
        if (memcmp(&a[32], "APSB", 4)) damaged("the disk's volume");
        if (!(le64(&a[264]) & 1)) throw Error{Error::Unsupported, L"This disk image is encrypted."};
        names_flags = le64(&a[56]);
        map(le64(&a[128]));
        tree(place(le64(&a[136])), false, [&](View k, View v) {
            u64 h = le64(k.at(0, 8)), id = h & 0x0fffffffffffffff;
            int type = (int)(h >> 60);
            if (names.size() + inodes.size() + extents.size() > MANY) damaged("too many files");
            if (type == 3) {
                v.at(0, 92);
                Inode &i = inodes[id];
                i.data = le64(v.p + 8);
                if (v.n < 96) return;
                u32 n = le16(v.p + 92);
                u64 at = 96 + 4ull * n;
                for (u32 x = 0; x < n; x++) {
                    const u8 *f = v.at(96 + 4ull * x, 4);
                    u32 size = le16(f + 2);
                    if (f[0] == 8) i.size = le64(v.at(at, 8));
                    at += (size + 7) & ~7;
                }
            }
            if (type == 9) {
                bool hashed = names_flags & 9;
                u32 n = hashed ? le32(k.at(8, 4)) & 0x3ff : le16(k.at(8, 2));
                std::string s((const char *)k.at(hashed ? 12 : 10, n), n);
                names[le64(v.at(0, 8))] = s.c_str();
            }
            if (type == 8) {
                u64 n = le64(v.at(0, 16)) & 0xffffffffffffff, b = le64(v.p + 8);
                if (n > 1ull << 40 || b > 1ull << 40) damaged("a file's place on the disk");
                extents[id].push_back({le64(k.at(8, 8)), base + b * bs, n});
            }
        });
    }
};

static void apfs(SourceP s, u64 base, std::vector<Found> &out) {
    Apfs a(*s, base);
    for (auto &[id, name] : a.names) {
        if (is_package(name)) {
            auto i = a.inodes[id];
            out.push_back({name, pieces(s, a.extents[i.data], i.size)});
        }
    }
}

struct Hfs {
    SourceP s;
    u64 base;
    u32 bs;
    Bytes head;

    struct Fork {
        u64 size;
        std::vector<Piece> list;
        u64 end = 0;
    };

    void add(Fork &f, const u8 *e) {
        for (int i = 0; i < 8; i++, e += 8) {
            if (u64 n = (u64)be32(e + 4) * bs) {
                f.list.push_back({f.end, base + (u64)be32(e) * bs, n});
                f.end += n;
            }
        }
    }

    Fork fork(const u8 *p) {
        Fork f{be64(p)};
        add(f, p + 16);
        return f;
    }

    SourceP file(Fork &f) { return pieces(s, f.list, f.size); }

    template <class F> void leaves(SourceP t, F each) {
        Bytes h = t->bytes(0, 512);
        u32 size = be16(&h[32]), node = be32(&h[24]);
        if (size < 512 || size > 32768 || size & (size - 1)) damaged("a list on the disk");
        for (size_t seen = 0; node; seen++) {
            if (seen > MANY) damaged("a disk that runs in circles");
            Bytes b = t->bytes((u64)node * size, size);
            View v(b);
            u32 n = be16(&b[10]);
            if (b[8] != 0xff || n * 2 + 2 > size - 14) damaged("a list on the disk");
            for (u32 i = 0; i < n; i++) {
                u32 a = be16(&b[size - 2 * (i + 1)]), z = be16(&b[size - 2 * (i + 2)]);
                if (z < a) damaged("a list on the disk");
                View r = v.part(a, z - a);
                u32 k = be16(r.at(0, 2));
                u32 d = (2 + k + 1) & ~1;
                each(r.part(2, k), r.part(d, r.n - std::min<size_t>(d, r.n)));
            }
            node = be32(&b[0]);
        }
    }

    Hfs(SourceP s, u64 base) : s(s), base(base), head(s->bytes(base + 1024, 512)) {
        bs = be32(&head[40]);
        if (bs < 512 || bs > 1 << 20 || bs & (bs - 1)) damaged("the disk's size of blocks");
    }

    void find(std::vector<Found> &out) {
        struct P {
            std::string name;
            u32 id;
            Fork f;
        };

        std::vector<P> found;
        Fork catalog = fork(&head[272]);
        leaves(file(catalog), [&](View k, View d) {
            if (be16(d.at(0, 2)) != 2) return;
            u32 n = be16(k.at(4, 2));
            const u8 *p = k.at(6, 2ull * n);
            std::wstring w;
            for (u32 i = 0; i < n; i++)
                w += (wchar_t)be16(p + 2 * i);
            std::string name = narrow(w);
            if (is_package(name) && found.size() < 100) {
                d.at(0, 168);
                found.push_back({name, be32(d.p + 8), fork(d.p + 88)});
            }
        });
        // More than eight places: the rest is in another list, in order
        for (auto &p : found) {
            if (p.f.end < p.f.size) {
                Fork more = fork(&head[192]);
                leaves(file(more), [&](View k, View d) {
                    if (k.at(0, 10)[0] == 0 && be32(k.p + 2) == p.id) {
                        if ((u64)be32(k.p + 6) * bs != p.f.end) damaged("a file's place on the disk");
                        add(p.f, d.at(0, 64));
                    }
                });
            }
        }
        for (auto &p : found)
            out.push_back({p.name, file(p.f)});
    }
};

SourceP package_in(SourceP f) {
    auto wrong = [](const wchar_t *more) {
        throw Error{Error::Wrong,
                    std::wstring(L"This is not the Safari Technology Preview that Apple offers. ") + more};
    };
    if (f->size < 1024) wrong(L"Choose the file SafariTechnologyPreview.dmg.");
    u32 mark = be32(f->bytes(0, 4).data());
    if (mark == 'xar!') return f;
    if (mark >> 16 == 0x1f8b || mark == 'WARC') return package_in_web_archive(f);
    if (be32(f->bytes(f->size - 512, 4).data()) != 'koly')
        wrong(L"Choose the file SafariTechnologyPreview.dmg. If this is that file, it did not download completely.");
    auto image = std::make_shared<Image>(f);
    std::vector<Found> found;
    image->parts.push_back(0);
    for (u64 at : image->parts) {
        if (!inside(at, 4096, image->size)) continue;
        Bytes b = image->bytes(at, 2048);
        if (!memcmp(&b[32], "NXSB", 4))
            apfs(image, at, found);
        else if (be16(&b[1024]) == 0x482b || be16(&b[1024]) == 0x4858)
            Hfs(image, at).find(found);
    }
    if (found.empty()) wrong(L"There is no package in this disk image.");
    return std::max_element(found.begin(), found.end(), [](auto &a, auto &b) { return a.file->size < b.file->size; })
        ->file;
}
