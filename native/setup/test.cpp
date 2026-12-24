// For tests/setup.py: the steps of the setup by themselves, without a window. setup-test <what> <file> [folder]
// [ending]
#include "install.h"
#include <cstdio>
#include <random>
extern const char *package_ending;
extern void (*block_test)(Bytes &);
static std::mt19937 dice(4711);

// Reads changed copies of a file for some seconds. Any end but an Error is a fault; a crash ends the program.
static int fuzz(const std::wstring &kind, const Bytes &good, int seconds) {
    // Every file
    std::mt19937 r(12345);
    int runs = 0, fine = 0;
    ULONGLONG end = GetTickCount64() + seconds * 1000;
    if (kind == L"dmg") package_ending = "";
    if (kind == L"apfs") {
        block_test = [](Bytes &b) {
            if (dice() % 4 == 0) {
                for (int n = 1 + dice() % 3; n--;) {
                    static const u8 nasty[] = {0, 1, 0x7f, 0x80, 0xff};
                    size_t at = dice() % 3 ? 32 + dice() % 300 : dice() % b.size();
                    b[at] = dice() % 2 ? nasty[dice() % 5] : (u8)dice();
                }
            }
        };
    }
    for (; GetTickCount64() < end; runs++) {
        if (kind == L"apfs") {
            try {
                auto p = package_in(open_file(__wargv[3]));
                p->bytes(p->size / 2, 4096);
                fine++;
            } catch (Error &) {
            } catch (std::bad_alloc &) {
                printf("out of memory\n");
                return 1;
            }
            continue;
        }
        Bytes b = good;
        int n = 1 + r() % 6;
        static const u8 nasty[] = {0, 1, 0x7f, 0x80, 0xff};
        if (r() % 12 == 0) b.resize(r() % b.size());
        while (n-- && !b.empty()) {
            size_t at = r() % 3 ? r() % b.size() : b.size() - 1 - r() % std::min<size_t>(b.size(), 512);
            if (r() % 2) {
                b[at] = nasty[r() % 5];
            } else if (r() % 2) {
                b[at] ^= 1 << r() % 8;
            } else {
                for (size_t k = at; k < std::min(at + 4, b.size()); k++)
                    b[k] = nasty[r() % 5];
            }
        }
        try {
            auto read = [](SourceP s) {
                auto p = package_in(s);
                Bytes x = p->bytes(0, (size_t)std::min<u64>(p->size, 1 << 20));
            };
            if (kind == L"dmg" || kind == L"warc") {
                read(std::make_shared<Memory>(b));
            } else if (kind == L"plist") {
                write_plist(parse_plist(b));
            } else if (kind == L"icon") {
                icon(b);
            } else if (kind == L"xar") {
                Package p(std::make_shared<Memory>(b), false);
                for (auto &i : p.items)
                    p.get(i.first);
            } else {
                auto s = unpack(std::make_shared<Memory>(b));
                cpio(
                    *s, [](const Entry &) { return true; },
                    [](Entry &e) {
                        safe_path(e.name);
                        safe_link(e.name, e.link);
                    });
            }
            fine++;
        } catch (Error &) {
        } catch (std::bad_alloc &) {
            printf("out of memory in round %d\n", runs);
            return 1;
        }
    }
    printf("%d changed copies, %d still readable\n", runs, fine);
    return 0;
}

static void out(const Bytes &b, const wchar_t *to) {
    FILE *f = _wfopen(to, L"wb");
    fwrite(b.data(), 1, b.size(), f);
    fclose(f);
}

int wmain(int argc, wchar_t **argv) {
    std::wstring what = argc > 2 ? argv[1] : L"";
    (void)CoInitializeEx(0, COINIT_MULTITHREADED);
    try {
        if (what == L"fuzz") {
            auto f = open_file(argv[3]);
            return fuzz(argv[2], !wcscmp(argv[2], L"apfs") ? Bytes() : f->bytes(0, (size_t)f->size), _wtoi(argv[4]));
        }
        if (what == L"full") windows_error(L"", ERROR_DISK_FULL);
        static std::string ending = argc > 4 ? narrow(argv[4]) : ".pkg";
        package_ending = ending.c_str();
        if (what == L"pkg") {
            auto s = package_in(open_file(argv[2]));
            FILE *f = _wfopen(argv[3], L"wb");
            for (u64 at = 0; at < s->size;) {
                Bytes b = s->bytes(at, (size_t)std::min<u64>(1 << 22, s->size - at));
                fwrite(b.data(), 1, b.size(), f);
                at += b.size();
            }
            fclose(f);
        } else if (what == L"safari") {
            Safari s(argv[2]);
            s.check([](double) {});
            printf("%s %s %s, licence %zu bytes\n", s.id.c_str(), s.release.c_str(), s.version.c_str(),
                   s.licence.size());
        } else if (what == L"tree" || what == L"loose") { // loose: any package, signed or not, or a bare archive
            SourceP file = open_file(argv[2]);
            Tree t{argv[3], "Applications/Safari Technology Preview.app/", true};
            StreamP s;
            Bytes h = file->bytes(0, 4);
            if (what == L"tree")
                s = Safari(argv[2]).payload([](double) {});
            else if (!memcmp(h.data(), "xar!", 4))
                s = Package(file, false).open("SafariPackage.pkg/Payload", [](double) {});
            else
                s = unpack(file);
            unpack_tree(*s, t);
            printf("%zu files%s\n", t.files, t.runs ? ", runs" : "");
        } else if (what == L"plist") {
            out(write_plist(parse_plist(open_file(argv[2])->bytes(0, (size_t)open_file(argv[2])->size))), argv[3]);
        } else if (what == L"icon") {
            out(icon(open_file(argv[2])->bytes(0, (size_t)open_file(argv[2])->size)), argv[3]);
        } else if (what == L"dress") {
            if (!dress(argv[2], icon(open_file(argv[3])->bytes(0, (size_t)open_file(argv[3])->size))))
                throw Error{Error::Other, L"The program did not get its icon."};
        } else {
            return 2;
        }
        printf("ok\n");
        return 0;
    } catch (Error &e) {
        static const char *kinds[] = {"wrong", "damaged", "unsupported", "full", "other", "cancelled"};
        printf("%s: %s\n", kinds[e.kind], narrow(e.text).c_str());
        return 10 + e.kind;
    }
}
