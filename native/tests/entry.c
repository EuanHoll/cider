// A file's shared mapping handed on as a Mach memory entry, as WebKit's network cache gives pages their data: the
// same bytes must be there, for each of several files.
#include <fcntl.h>
#include <mach/mach.h>
#include <mach/mach_vm.h>
#include <stdio.h>
#include <string.h>
#include <sys/mman.h>
#include <unistd.h>

int main(void) {
    int bad = 0;

    enum { N = 5, SIZE = 150000 };

    static char want[N][SIZE];
    void *file[N];
    mach_port_t entry[N];
    for (int i = 0; i < N; i++) {
        char name[60];
        snprintf(name, sizeof name, "/private/tmp/entry-%d-%d", getpid(), i);
        int f = open(name, O_CREAT | O_RDWR | O_TRUNC, 0600);
        for (int k = 0; k < SIZE; k++)
            want[i][k] = (char)(k * 7 + i * 31 + k / 4096);
        write(f, want[i], SIZE);
        int r = open(name, O_RDONLY);
        file[i] = mmap(0, SIZE, PROT_READ, MAP_SHARED, i & 1 ? r : f, 0);
        close(f);
        close(r);
        unlink(name);
        if (file[i] == MAP_FAILED || memcmp(file[i], want[i], SIZE)) {
            printf("file %d is not mapped\n", i);
            return 1;
        }
        memory_object_size_t size = (SIZE + 4095) & ~4095;
        kern_return_t e =
            mach_make_memory_entry_64(mach_task_self(), &size, (vm_offset_t)file[i], VM_PROT_READ, &entry[i], 0);
        if (e) {
            printf("entry %d: %s\n", i, mach_error_string(e));
            return 1;
        }
    }
    for (int i = 0; i < N; i++) {
        mach_vm_address_t a = 0;
        kern_return_t e = mach_vm_map(mach_task_self(), &a, SIZE, 0, VM_FLAGS_ANYWHERE | VM_FLAGS_RETURN_DATA_ADDR,
                                      entry[i], 0, FALSE, VM_PROT_READ, VM_PROT_READ, VM_INHERIT_NONE);
        if (e) {
            printf("map %d: %s\n", i, mach_error_string(e));
            bad = 1;
            continue;
        }
        if (memcmp((void *)a, want[i], SIZE)) {
            printf("file %d has other contents\n", i);
            bad = 1;
        }
        munmap(file[i], SIZE);
        if (memcmp((void *)a, want[i], SIZE)) {
            printf("file %d changed when the first mapping went\n", i);
            bad = 1;
        }
        mach_vm_deallocate(mach_task_self(), a, SIZE);
        mach_port_deallocate(mach_task_self(), entry[i]);
    }
    puts(bad ? "FAILED" : "entry: all good");
    return bad;
}
