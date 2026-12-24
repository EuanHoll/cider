// Milestone 1: no libSystem, no dyld; BSD system calls made directly.
static long sys(long n, long a, long b, long c) {
    long r;
    __asm__ volatile("syscall" : "=a"(r) : "a"(0x2000000 | n), "D"(a), "S"(b), "d"(c) : "rcx", "r11", "memory");
    return r;
}

__attribute__((naked)) void start(void) {
    __asm__("xor %ebp, %ebp; mov (%rsp), %rdi; lea 8(%rsp), %rsi; and $-16, %rsp; call _cmain");
}

void cmain(long argc, char **argv) {
    static const char hi[] = "hello from a Mach-O program on Windows\n";
    sys(4, 1, (long)hi, sizeof hi - 1);
    for (long i = 1; i < argc; i++) {
        long n = 0;
        while (argv[i][n])
            n++;
        sys(4, 1, (long)argv[i], n);
        sys(4, 1, (long)"\n", 1);
    }
    sys(1, 40 + argc, 0, 0);
}
