// Putting Cider and the user's Safari on the disk, and taking them away again.
#pragma once
#include "read.h"

struct MadeFor { std::string package, version, darling, link; std::string release() const; };      // the Safari that the stub libraries were made for; link: where Apple has it
struct Safari {                                         // the user's download, opened and checked
    std::unique_ptr<Package> package; std::string id, version, release; Bytes licence;      // release: "259"
    explicit Safari(const std::wstring &path);
};
struct Places {
    std::wstring target, files, desktop, start, key; bool ours = false, profile = false;     // ours: Cider is installed there; profile: of a Safari used before
    explicit Places(const std::wstring &folder, const std::wstring &test);     // test: a folder that stands in for the desktop, the start menu and the registry
    std::wstring at(const wchar_t *name) const { return target + L"\\" + name; }
};
using Progress = std::function<void(double, const wchar_t *)>;
std::wstring own_folder();
MadeFor made_for(const std::wstring &file);
bool exists(const std::wstring &path);
bool running(const std::wstring &folder);               // a program from this folder is running
void install(const Places &p, Safari &s, const Progress &progress);
void uninstall(const Places &p, bool keep_profile, const Progress &progress);
void remove_self(const std::wstring &folder);           // the running program and its folder, a moment after it has ended

// The parts that a test calls by themselves
std::wstring safe_path(const std::string &name, bool strict = false);        // a relative Windows path; throws if the name leads out of the folder
bool safe_link(const std::string &path, const std::string &target);
struct Tree { std::wstring root; std::string only; bool apple; size_t files = 0; Bytes info; bool runs = false; };
void unpack_tree(Stream &s, Tree &t);
Bytes icon(const Bytes &icns);                          // a Windows icon from a Mac one
void delete_tree(const std::wstring &path);
