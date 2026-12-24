// Rewrites Mac code as it is loaded:
//  * gs: prefix -> fs:. macOS keeps thread data at GS, but GS must stay the TEB on Windows. FS is unused
//    by 64-bit Windows; Windows resets it to 0 on a context switch, and the first fs: access after that
//    faults near address 0, where the exception handler in faults.cpp sets it again and retries.
//  * `syscall` -> a jump to host_entry. Only libsystem_kernel, dyld and programs without libSystem have any.
#include "host.h"

PatchCount patched;

// Is this the start of an instruction that accesses gs:[disp32] or gs:[reg*scale+disp32] with a small
// displacement? The match is over 40 bits long, so data or misaligned code practically never fits it: right for all
// 1993 uses in Darling's libraries (tools/check_gs.py). gs:[reg] is too short to be recognised safely, and only
// libsystem_c.dylib has it, five times.
static bool gs_access(const u8 *p, const u8 *end, bool short_form) {
    const u8 *q = p + 1;
    while (q < end && (*q == 0x66 || *q == 0xf0 || *q == 0xf2 || *q == 0xf3))
        q++;
    bool rexw = false;
    if (q < end && (*q & 0xf0) == 0x40) rexw = *q++ & 8;
    if (end - q < 7) return false;
    u8 op = *q++;
    if (op == 0x0f) {
        op = *q++;
        bool ok = (op >= 0x10 && op <= 0x17) || op == 0x28 || op == 0x29 || op == 0x6e || op == 0x6f || op == 0x7e ||
                  op == 0x7f || (op >= 0x40 && op <= 0x4f) || op == 0xb0 || op == 0xb1 || op == 0xb6 || op == 0xb7 ||
                  op == 0xbe || op == 0xbf || op == 0xc0 || op == 0xc1 || op == 0xd6 || op == 0xba || op == 0xa3 ||
                  op == 0xab;
        if (!ok) return false;
    } else {
        bool ok = (op < 0x40 && (op & 7) < 4) || op == 0x63 || (op >= 0x80 && op <= 0x8b) || op == 0x69 || op == 0x6b ||
                  op == 0xc0 || op == 0xc1 || op == 0xc6 || op == 0xc7 || op == 0xd1 || op == 0xd3 || op == 0xf6 ||
                  op == 0xf7 || op == 0xfe || op == 0xff;
        if (!ok) return false;
    }
    u8 modrm = *q++;
    // Not the distance of a jump
    if (short_form && rexw && op == 0x8b && (p[-1] < 0x70 || p[-1] > 0x7f) && p[-1] != 0xeb &&
        ((modrm >> 6 == 0 && (modrm & 7) != 4 && (modrm & 7) != 5) || (modrm >> 6 == 1 && (modrm & 7) == 5 && *q == 0)))
        return true;
    if (modrm >> 6) return false;
    if ((modrm & 7) == 4) {
        if (end - q < 5 || (*q & 7) != 5) return false;
        int disp;
        memcpy(&disp, q + 1, 4);
        return disp > -0x1000 && disp < 0x2000;
    }
    return false;
}

static void put32(std::vector<u8> &v, u32 x) {
    for (int i = 0; i < 4; i++)
        v.push_back((u8)(x >> i * 8));
}

static void put64(std::vector<u8> &v, u64 x) {
    for (int i = 0; i < 8; i++)
        v.push_back((u8)(x >> i * 8));
}

// mov r11, to; jmp r11
void jump_to(std::vector<u8> &v, u64 to) {
    v.insert(v.end(), {0x49, 0xbb});
    put64(v, to);
    v.insert(v.end(), {0x41, 0xff, 0xe3});
}

// mov eax, stub; jmp rax (7 bytes, the stub is below 4 GiB)
static void write_jump(u8 *p, u8 *stub) {
    u32 a = (u32)(u64)stub;
    p[0] = 0xb8;
    memcpy(p + 1, &a, 4);
    p[5] = 0xff;
    p[6] = 0xe0;
}

// Whether patch_code() would find system calls there.
bool patch_calls(const u8 *p, size_t n) {
    if (n >= (4u << 20)) return false;
    for (const u8 *q = p, *end = p + n; (q = (const u8 *)memchr(q, 0x0f, end - q)); q++) {
        if (end - q >= 2 && q[1] == 0x05 &&
            ((q - p >= 5 && q[-5] == 0xb8 && q[-1] == 0) || (q - p >= 3 && !memcmp(q - 3, "\x49\x89\xca", 3))))
            return true;
    }
    return false;
}

PatchCount patch_code(u8 *p, size_t n, bool any_syscall, bool short_gs) {
    PatchCount c;
    u8 *end = p + n;
    bool small_image = n < (4u << 20);
    for (u8 *q = p; (q = (u8 *)memchr(q, 0x65, end - q)); q++) {
        if (gs_access(q, end, short_gs && q > p)) {
            *q = 0x64;
            c.gs++;
        }
    }

    // Darling's one system call function: mov eax,[rsp+8]; mov r10,rcx; syscall; ret
    static const u8 darling_fn[] = {0x8b, 0x44, 0x24, 0x08, 0x49, 0x89, 0xca, 0x0f, 0x05, 0xc3};
    for (u8 *q = p; small_image && (q = (u8 *)memchr(q, 0x0f, end - q)); q++) {
        if (end - q < 2 || q[1] != 0x05) continue;
        if (q - p >= 7 && end - q >= 3 && !memcmp(q - 7, darling_fn, 10)) {
            static u8 *stub = [] {
                // ...; pop rcx (the return address)
                std::vector<u8> s = {0x8b, 0x44, 0x24, 0x08, 0x49, 0x89, 0xca, 0x59};
                jump_to(s, (u64)host_entry);
                return stub_alloc(s);
            }();
            write_jump(q - 7, stub);
        } else if (q - p >= 5 && q[-5] == 0xb8 && q[-1] == 0) { // mov eax, imm32; syscall
            std::vector<u8> s(q - 5, q);
            s.insert(s.end(), {0x48, 0xb9}); // mov rcx, return address
            put64(s, (u64)(q + 2));
            jump_to(s, (u64)host_entry);
            write_jump(q - 5, stub_alloc(s));
        } else if (any_syscall || (q - p >= 3 && !memcmp(q - 3, "\x49\x89\xca", 3))) {
            q[1] = 0x0b; // ud2: the exception handler takes it
        } else {
            continue;
        }
        c.calls++;
    }
    patched.gs += c.gs;
    patched.calls += c.calls;
    return c;
}
