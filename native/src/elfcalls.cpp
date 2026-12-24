// The table of functions ("elf_calls") that Darling's libsystem_kernel calls in its loader, with POSIX semaphores and
// shared memory, and Cider's own at its end.
#include "threads_state.h"
#include "window.h"

u64 main_stack_top;

// AF_UNIX; any address is our server
u8 socket_address[110] = {1, 0};

// POSIX shared memory is a file in a folder of the instance. A named semaphore is a Windows one; a file there gives
// its real name and first value, so that sem_unlink() can take the name away while others still use the semaphore.
static const std::string ipc_folder = "/private/var/tmp/.posix-ipc";
static thread_local int elf_errno;

static FileP ipc_file(const char *kind, const char *name, int flags, int mode) {
    int err = 0;
    FileP f = open_mac(ipc_folder + "/" + kind + (name + 1), flags, mode, err);
    if (!f && err == E_NOENT && flags & 0100) {
        win_folder(to_windows(ipc_folder));
        f = open_mac(ipc_folder + "/" + kind + (name + 1), flags, mode, err);
    }
    elf_errno = err;
    return f;
}

static u64 ipc_unlink(const char *kind, const char *name) {
    if (win_remove(to_windows(ipc_folder + "/" + kind + (name + 1)), false)) return 0;
    elf_errno = errno_of(GetLastError());
    return (u64)-1;
}

// Darling's IOSurface takes a pictures' memory from shm_open() and removes the name at once. As a file it was on the
// disk: Windows wrote WebGL's and the tiles' pixels there, and made a file for each.
static bool nameless(const char *name) {
    static const bool never = GetEnvironmentVariableA("CIDER_SURFACE_FILES", 0, 0) != 0;
    return !never && !strncmp(name, "/IOSurface.", 11);
}

struct Semaphore {
    int unused;
    HANDLE h;
};

static u64 sem_open_(const char *name, int flags, int mode, u32 value) {
    struct {
        u32 value;
        wchar_t name[60];
    } what = {value};

    bool made = false;
    FileP f = ipc_file("sem", name, 2, 0);
    if (f && (flags & 0300) == 0300) {
        elf_errno = E_EXIST;
        return 0;
    }
    if (!f && elf_errno == E_NOENT && flags & 0100) {
        f = ipc_file("sem", name, 0302, mode);
        made = f != nullptr;
        if (!f && elf_errno == E_EXIST) f = ipc_file("sem", name, 2, 0);
    }
    if (!f) return 0;
    if (made) {
        LARGE_INTEGER c;
        QueryPerformanceCounter(&c);
        swprintf(what.name, 60, L"Local\\cider-sem-%d-%llx-%llx", my_pid, GetTickCount64(), c.QuadPart);
        DWORD n;
        OVERLAPPED at = {};
        WriteFile(f->h, &what, sizeof what, &n, &at);
    } else {
        for (int i = 0; file_read(*f, &what, sizeof what, 0) != sizeof what; i++) {
            if (i > 1000) {
                elf_errno = E_INVAL;
                return 0;
            }
            Sleep(1);
        } // its maker is about to write it
    }
    HANDLE h = CreateSemaphoreW(0, what.value, 0x7fffffff, what.name);
    if (!h) {
        elf_errno = errno_of(GetLastError());
        return 0;
    }
    return (u64) new Semaphore{0, h};
}

static u64 sem_wait_(Thread *t, HANDLE h, bool block) {
    for (;;) {
        HANDLE w[2] = {h, t->wake};
        DWORD r = WaitForMultipleObjects(block ? 2 : 1, w, FALSE, block ? INFINITE : 0);
        if (r == WAIT_OBJECT_0) return 0;
        if (!block || r == WAIT_FAILED) {
            elf_errno = block ? E_INVAL : E_AGAIN;
            return (u64)-1;
        }
        if (interrupted(t)) {
            elf_errno = E_INTR;
            return (u64)-1;
        }
    }
}

static u64 elf_calls;

// sysconf() of Linux
enum {
    SC_CLOCK_TICKS = 2,
    SC_OPEN_FILES = 4,
    SC_PAGE_SIZE = 30,
    SC_PROCESSORS = 83,
    SC_PROCESSORS_ONLINE = 84,
    SC_PAGES = 85,
    SC_PAGES_FREE = 86
};

u64 elfcall(Thread *t, u32 n, const u64 *a) {
    switch (n) {
    case ELF_GET_ERRNO: return elf_errno;
    case ELF_SEM_OPEN: return sem_open_((char *)a[0], (int)a[1], (int)a[2] & 0777, (u32)a[3]);
    case ELF_SEM_WAIT:
    case ELF_SEM_TRYWAIT: return sem_wait_(t, ((Semaphore *)a[0])->h, n == ELF_SEM_WAIT);
    case ELF_SEM_POST: ReleaseSemaphore(((Semaphore *)a[0])->h, 1, 0); return 0;
    case ELF_SEM_CLOSE:
        CloseHandle(((Semaphore *)a[0])->h);
        delete (Semaphore *)a[0];
        return 0;
    case ELF_SEM_UNLINK: return ipc_unlink("sem", (char *)a[0]);
    case ELF_SHM_OPEN: {
        if (nameless((char *)a[0])) return (u64)fd_put(memory_file((char *)a[0]), true);
        FileP f = ipc_file("shm", (char *)a[0], (int)a[1], (int)a[2] & 0777);
        return f ? (u64)fd_put(f, true) : (u64)-1;
    }
    case ELF_SHM_UNLINK: return nameless((char *)a[0]) ? 0 : ipc_unlink("shm", (char *)a[0]);
    case ELF_DLOPEN:
        return !strcmp((char *)a[0], "linux-vdso.so.1") ? 1
               : !strcmp((char *)a[0], "cider-window")  ? 2
               : !strcmp((char *)a[0], "cider-gl")      ? 3
               : !strcmp((char *)a[0], "cider-media")   ? 4
               : !strcmp((char *)a[0], "cider-sound")   ? 5
               : !strcmp((char *)a[0], "cider-box")     ? 6
               : box_kind == BOX_PAGE                   ? 0
                                                        : library_open((char *)a[0]);
    case ELF_DLSYM:
        if (a[0] == 3) return strcmp((char *)a[1], "gl_call") ? 0 : ((u64 *)elf_calls)[ELF_GL_CALL];
        if (a[0] == 2) return strcmp((char *)a[1], "window_call") ? 0 : ((u64 *)elf_calls)[ELF_WINDOW_CALL];
        if (a[0] == 4) return strcmp((char *)a[1], "media_call") ? 0 : ((u64 *)elf_calls)[ELF_MEDIA_CALL];
        if (a[0] == 5) return strcmp((char *)a[1], "sound_call") ? 0 : ((u64 *)elf_calls)[ELF_SOUND_CALL];
        if (a[0] == 6) return strcmp((char *)a[1], "box_call") ? 0 : ((u64 *)elf_calls)[ELF_BOX_CALL];
        if (a[0] > 6) return library_find(a[0], (char *)a[1]);
        return a[0] == 1 && !strcmp((char *)a[1], "__vdso_clock_gettime") ? (u64)fast_clock_gettime : 0;
    // A page that is shut in could not do these things (Windows refuses it); this only spares it from half trying.
    // The clock of the screen is all it wants
    case ELF_WINDOW_CALL:
        return box_kind == BOX_PAGE && a[0] != WIN_CLOCK && a[0] != WIN_DUE ? a[0] == WIN_LOCK ? -1 : 0
                                                                            : window_call((u32)a[0], a[1]);
    case ELF_GL_CALL: return box_kind == BOX_PAGE ? 0 : gl_call(a[0], (u64 *)a[1], a[2]);
    case ELF_MEDIA_CALL: return box_kind == BOX_PAGE ? 0 : media_call((u32)a[0], a[1]);
    case ELF_SOUND_CALL: return box_kind == BOX_PAGE ? 0 : sound_call((u32)a[0], a[1]);
    case ELF_LIBRARY_CALL: return library_call(t, (u32)t->rax >> 8 & 0xffff, a);
    case ELF_PATH_EXPAND: return path_expand((void *)a[0]);
    case ELF_BOX_CALL: return box_call((u32)a[0], a + 1);
    case ELF_DLERROR: {
        static u64 msg = (u64)stub_alloc(
            {'n', 'o', ' ', 'L', 'i', 'n', 'u', 'x', ' ', 'l', 'i', 'b', 'r', 'a', 'r', 'i', 'e', 's', 0});
        return msg;
    }
    // Some of Darling's libraries insist on a Linux one (libX11, libEGL, ...). They get one whose functions all
    // return 0: no display, no context. Their users know that case, from a Linux without a screen.
    case ELF_DLOPEN_FATAL: trace("      no Linux library %s\n", (char *)a[0]); return 2;
    case ELF_DLCLOSE_FATAL: return 0;
    // Xor eax, eax; xorps xmm0, xmm0; ret
    case ELF_DLSYM_FATAL: {
        static u64 zero = (u64)stub_alloc({0x31, 0xc0, 0x0f, 0x57, 0xc0, 0xc3});
        trace("      no Linux function %s\n", (char *)a[1]);
        return zero;
    }
    case ELF_THREAD_CREATE: return thread_create(t, a);
    case ELF_THREAD_TERMINATE: {
        client_thread_exit(t);
        // The other threads go on
        if (t->tid == my_pid) {
            for (;;) {
                t->sigmask = ~0ull;
                Sleep(INFINITE);
            }
        }
        fd_close(t->rpc_fd);
        t->free_addr = a[0];
        t->free_size = a[1];
        leave_mac(t);
    }
    case ELF_THREAD_GET_STACK: return main_stack_top;
    case ELF_EXIT: process_exit((int)a[0]);
    case ELF_MALLOC: return (u64)malloc(a[0]);
    case ELF_FREE: free((void *)a[0]); return 0;
    case ELF_REALLOC: return (u64)realloc((void *)a[0], a[1]);
    case ELF_SYSCONF:
        switch (a[0]) {
        case SC_PAGE_SIZE: return PAGE;
        case SC_PROCESSORS:
        case SC_PROCESSORS_ONLINE: return GetActiveProcessorCount(ALL_PROCESSOR_GROUPS);
        case SC_OPEN_FILES: return 10240;
        case SC_PAGES:
        case SC_PAGES_FREE: {
            MEMORYSTATUSEX m = {sizeof m};
            GlobalMemoryStatusEx(&m);
            return (a[0] == SC_PAGES ? m.ullTotalPhys : m.ullAvailPhys) / PAGE;
        }
        case SC_CLOCK_TICKS: return 100;
        }
        return (u64)-1;
    case ELF_SERVER_SOCKET_ADDRESS: return (u64)socket_address;
    case ELF_SERVER_SOCKET: return (u32)t->rpc_fd;
    case ELF_SERVER_SOCKET_REFRESH: t->rpc_fd = rpc_socket_new(); return 0;
    case ELF_SERVER_SOCKET_CLOSE: fd_close((int)a[0]); return 0;
    case ELF_LIFETIME_PIPE:
    case ELF_LIFETIME_PIPE_REFRESH: return (u32)-1;
    case ELF_LIFETIME_PIPE_CLOSE:
    case ELF_POSTFORK_CHILD: return 0;
    case ELF_FORK: return (u32)fork_process(t);
    case ELF_NOFILE_LIMIT: return (u32)-1;
    }
    die("loader function %u (elf_calls) is not implemented", n);
}

u64 elf_calls_table() {
    if (elf_calls) return elf_calls;
    u64 *table = (u64 *)stub_alloc(std::vector<u8>(ELF_CALLS * 8));
    elf_calls = (u64)table;
    for (u32 i = 0; i < ELF_CALLS; i++) {
        // mov r10, rcx; pop rcx; mov eax, NR_ELFCALL | i
        std::vector<u8> s = {0x49, 0x89, 0xca, 0x59, 0xb8, (u8)i, 0, 0, 0x7e};
        jump_to(s, (u64)host_entry);
        table[i] = (u64)stub_alloc(s);
    }
    return (u64)table;
}
