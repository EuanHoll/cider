// Shared memory the way WebKit hands page data to another process: a memory entry of a few bytes, read-only, in all
// variants.
#include <mach/mach.h>
#include <mach/mach_vm.h>
#include <fcntl.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mman.h>
#include <unistd.h>
static int bad;

static void try(const char *name, mach_vm_size_t size, int make, int map_flags, int prot) {
    mach_vm_address_t a = 0, b = 0;
    kern_return_t k1 = mach_vm_allocate(mach_task_self(), &a, mach_vm_round_page(size), VM_FLAGS_ANYWHERE);
    memset((void *)a, 'x', size);
    memory_object_size_t got = size;
    mach_port_t entry = 0;
    kern_return_t k2 = mach_make_memory_entry_64(mach_task_self(), &got, a, make, &entry, 0);
    kern_return_t k3 = k2 ? -1
                          : mach_vm_map(mach_task_self(), &b, size, 0, VM_FLAGS_ANYWHERE | map_flags, entry, 0, FALSE,
                                        prot, prot, VM_INHERIT_NONE);
    int same = !k3 && !memcmp((void *)a, (void *)b, size), shared = 0;
    if (!k3) {
        *(volatile char *)a = 'y';
        shared = *(volatile char *)b == 'y';
    }
    int ok = !k1 && !k2 && !k3 && got >= size && same && shared == !(make & 0x200000);
    bad |= !ok;
    printf("%s %-34s make %x size %llu, map %x, same %d, shared %d\n", ok ? "ok " : "BAD", name, k2, got, k3, same,
           shared);
    if (entry) mach_port_deallocate(mach_task_self(), entry);
    mach_vm_deallocate(mach_task_self(), a, size);
    if (b) mach_vm_deallocate(mach_task_self(), b, size);
}

// WebKit's disk cache maps a file and gives that to the page, also when the file is deleted or closed by then.
static void cached(const char *name, size_t size, int share, int writable, int make) {
    char path[] = "/tmp/shareXXXXXX";
    int fd = mkstemp(path);
    char *b = malloc(size);
    for (size_t i = 0; i < size; i++)
        b[i] = i * 7;
    write(fd, b, size);
    if (!writable) {
        close(fd);
        fd = open(path, O_RDONLY);
    }
    void *a = mmap(0, size, PROT_READ | (writable ? PROT_WRITE : 0), share ? MAP_SHARED : MAP_PRIVATE, fd, 0);
    close(fd);
    mach_vm_address_t m = 0;
    memory_object_size_t got = mach_vm_round_page(size);
    mach_port_t entry = 0;
    kern_return_t k2 = mach_make_memory_entry_64(mach_task_self(), &got, (mach_vm_address_t)a, make, &entry, 0),
                  k3 = k2 ? -1
                          : mach_vm_map(mach_task_self(), &m, mach_vm_round_page(size), 0, VM_FLAGS_ANYWHERE, entry, 0,
                                        FALSE, VM_PROT_READ, VM_PROT_READ, VM_INHERIT_NONE);
    int same = !k3 && !memcmp((void *)m, b, size), ok = a != MAP_FAILED && !k2 && !k3 && same;
    bad |= !ok;
    printf("%s %-34s make %x size %llu of %zu, map %x, same %d\n", ok ? "ok " : "BAD", name, k2, got, size, k3, same);
    unlink(path);
    free(b);
}

int main() {
    setvbuf(stdout, 0, _IONBF, 0);
    int r = VM_PROT_READ, w = VM_PROT_WRITE, mask = VM_PROT_IS_MASK;
    for (int i = 0; i < 2; i++) {
        mach_vm_size_t n = i ? 300000 : 577;
        try("read", n, r, 0, r);
        try("read, mask", n, r | mask, 0, r);
        try("read and write", n, r | w, 0, r | w);
        try("read and write, mask", n, r | w | mask, 0, r | w);
        try("mask, data address", n, r | mask, 0x100000, r);
        try("share", n, r | w | mask | 0x400000, 0x100000, r | w);
        try("copy", n, r | w | mask | 0x200000, 0x100000, r | w);
        try("data address both", n, r | mask | 0x1000000 | 0x400000, 0x100000, r);
    }
    for (int i = 0; i < 3; i++) {
        for (int make = 0; make < 2; make++) {
            size_t n = (size_t[]){577, 16384, 300001}[i];
            int p = make ? VM_PROT_READ | VM_PROT_IS_MASK | 0x400000 : VM_PROT_READ | VM_PROT_IS_MASK;
            cached("file, shared, read only", n, 1, 0, p);
            cached("file, shared", n, 1, 1, p);
            cached("file, private, read only", n, 0, 0, p);
            cached("file, private", n, 0, 1, p);
        }
    }
    return bad;
}
