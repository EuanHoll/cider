// Putting Cider and the user's Safari on the disk, and taking them away again.
#pragma once
#include "read.h"

// The Safari that the stub libraries were made for; link: where Apple has it, and then the Internet Archive
struct MadeFor {
    std::string package, version, darling, link, archive, wayback;
    std::string release() const;
};

struct Safari { // the user's download, opened and checked

    // release: "259"
    std::unique_ptr<Package> package;
    std::string id, version, release;
    Bytes licence;

    std::string folder; // in the package: Apple's download has another package around it, an update has not
    explicit Safari(const std::wstring &path);

    StreamP payload(const std::function<void(double)> &progress) { return package->open(folder + "Payload", progress); }

    // The big part's checksum; and the licence, which an update has only among Safari's files
    void check(const std::function<void(double)> &progress);
};

// What Cider itself brings along: in the folders `files` and `Licences` beside the program, or behind the program in
// the same file (one-file.py)
struct Parts {
    // "files\\cider.exe"; the program without what is behind it
    std::map<std::wstring, SourceP> files;
    SourceP program;

    explicit Parts(const std::wstring &exe);

    // An installed Cider Setup.exe has none
    bool any() const { return files.count(L"files\\mac.cpio.xz") != 0; }
};

Parts &parts(); // of this program

struct Places {
    // ours: Cider is installed there; profile: of a Safari used before
    std::wstring target, desktop, start, key;
    bool ours = false, profile = false;
    bool on_desktop = true, in_start = true;

    // test: a folder that stands in for the desktop, the start menu and the registry
    explicit Places(const std::wstring &folder, const std::wstring &test);

    std::wstring at(const wchar_t *name) const { return target + L"\\" + name; }
};

using Progress = std::function<void(double, const wchar_t *)>;
std::wstring own_folder();
MadeFor made_for(SourceP file);
bool exists(const std::wstring &path);
bool running(const std::wstring &folder); // a program from this folder is running
void install(const Places &p, Safari &s, const Progress &progress);
void uninstall(const Places &p, bool keep_profile, const Progress &progress);
void remove_self(const std::wstring &folder); // the running program and its folder, a moment after it has ended

// The parts that a test calls by themselves
// A relative Windows path; throws if the name leads out of the folder
std::wstring safe_path(const std::string &name, bool strict = false);
bool safe_link(const std::string &path, const std::string &target);

struct Tree {
    std::wstring root;
    std::string only;
    bool apple;
    size_t files = 0;
    Bytes info;
    bool runs = false;
};

void unpack_tree(Stream &s, Tree &t);
Bytes icon(const Bytes &icns);                         // a Windows icon from a Mac one
bool dress(const std::wstring &exe, const Bytes &ico); // gives a program that icon
void delete_tree(const std::wstring &path);
