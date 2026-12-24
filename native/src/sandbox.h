// What sandbox.cpp (how Safari's helpers are shut in, and what is done for them) and sandbox_files.cpp share.
#pragma once
#include "server.h"
#include <winternl.h>

extern "C" LONG __stdcall NtSetInformationFile(HANDLE, IO_STATUS_BLOCK *, void *, ULONG, ULONG);

struct Root {
    HANDLE h = 0;
    std::wstring as_given, real;
    HANDLE table = 0;
    Known *known = nullptr;
    std::mutex lock;
};

// see: that it is there, how large and how old
enum : u32 { SEE = 1, READ = 2, WRITE = 4 };

struct Place {
    HANDLE at = 0;
    std::wstring rest;
    bool close = false;

    ~Place() {
        if (close) CloseHandle(at);
    }
};

// sandbox_files.cpp
Root &root_of(Proc &p);
std::wstring canon(Proc &p, HANDLE h);
void offer(std::wstring w);
u32 may(Proc &p, const std::wstring &w);
LONG nt_open(HANDLE at, const std::wstring &name, DWORD access, DWORD how, DWORD options, HANDLE &h);
LONG nt_open_either(HANDLE at, const std::wstring &name, DWORD access, DWORD options, HANDLE &h);
bool locate(Proc &p, std::wstring w, Place &o, bool stream = false);
HANDLE hand_over(Proc &p, HANDLE h, DWORD access = 0);

// sandbox.cpp
std::wstring lower_case(std::wstring w);
