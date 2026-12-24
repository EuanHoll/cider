// Changes to Darling's libraries as they are mapped: some of their functions come to cider.exe instead.
#include "client_state.h"

// Makes sys_posix_spawn() in Darling's libsystem_kernel, just mapped at `at`, come to spawn(). With SETEXEC
// spawn() sends it back: `original_spawn` holds the first instructions that the jump to us replaces.
static u64 original_spawn;

u64 spawn_original() { return original_spawn; }

// push rbp; mov rbp, rsp; push r15
static const u8 usual_start[6] = {0x55, 0x48, 0x89, 0xe5, 0x41, 0x57};

enum { LC_SYMTAB_ = 2 };

static u64 symbol_in(File &f, u64 at, u64 slice, const char *name) {
    struct Symbol {
        u32 name;
        u8 type, sect;
        u16 desc;
        u64 value;
    };

    u32 *h = (u32 *)at, *c = (u32 *)(at + 32);
    if (h[0] != MACHO_64) return 0;
    for (u32 i = 0; i < h[4]; i++, c = (u32 *)((u8 *)c + c[1])) {
        if (c[0] == LC_SYMTAB_) {
            std::vector<Symbol> syms(c[3]);
            std::string names(c[5], 0);
            file_read(f, syms.data(), syms.size() * 16, slice + c[2]);
            file_read(f, names.data(), names.size(), slice + c[4]);
            for (auto &s : syms)
                if (s.name < names.size() && !strcmp(&names[s.name], name)) return at + s.value;
        }
    }
    return 0;
}

// vchroot_expand() in libsystem_kernel or dyld asks path_expand() first, and goes on by itself if that says so.
void hook_paths(File &f, u64 at, u64 slice) {
    u64 found = symbol_in(f, at, slice, "_vchroot_expand");
    if (!found || memcmp((void *)found, usual_start, 6)) {
        fprintf(stderr, "cider: vchroot_expand() was not found in %s: files are found slowly\n", f.path.c_str());
        return;
    }
    std::vector<u8> s = {0x57, 0x49, 0xbb}; // push rdi; mov r11, path_expand
    for (int i = 0; i < 8; i++)
        s.push_back((u8)(((u64 *)elf_calls_table())[ELF_PATH_EXPAND] >> i * 8));
    // call r11; pop rdi; cmp eax, "yourself"; je +1; ret
    s.insert(s.end(), {0x41, 0xff, 0xd3, 0x5f, 0x3d, 0xff, 0xff, 0xff, 0x7f, 0x74, 0x01, 0xc3});
    // Its first instructions, then the rest of it
    s.insert(s.end(), usual_start, usual_start + 6);
    jump_to(s, found + 6);
    u32 to = (u32)(u64)stub_alloc(s);
    DWORD old;
    if (!VirtualProtect((void *)found, 6, PAGE_EXECUTE_WRITECOPY, &old) &&
        !VirtualProtect((void *)found, 6, PAGE_EXECUTE_READWRITE, &old))
        return;
    // push <stub>; ret
    u8 *p = (u8 *)found;
    p[0] = 0x68;
    memcpy(p + 1, &to, 4);
    p[5] = 0xc3;
    VirtualProtect((void *)found, 6, old, &old);
}

void hook_libsystem_kernel(File &f, u64 at, u64 slice) {
    u64 found = symbol_in(f, at, slice, "_sys_posix_spawn");
    if (*(u32 *)at != MACHO_64) return;
    hook_paths(f, at, slice);
    if (!found || memcmp((void *)found, usual_start, 6)) {
        fprintf(stderr, "cider: sys_posix_spawn() was not found: programs cannot be started\n");
        return;
    }
    std::vector<u8> go = {0x4c, 0x89, 0xd1}; // mov rcx, r10
    go.insert(go.end(), usual_start, usual_start + 6);
    jump_to(go, found + 6);
    std::vector<u8> stub = {0x49, 0x89, 0xca, 0x59, 0xb8, 0, 0, 0, 0x7d}; // mov r10, rcx; pop rcx; mov eax, NR_SPAWN
    jump_to(stub, (u64)host_entry);
    // push <stub>; ret
    original_spawn = (u64)stub_alloc(go);
    u32 to = (u32)(u64)stub_alloc(stub);
    u8 *p = (u8 *)found;
    p[0] = 0x68;
    memcpy(p + 1, &to, 4);
    p[5] = 0xc3;
}
