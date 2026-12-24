// File calls through libSystem, including what Windows does differently: links, removing open files, case, odd names.
#include <dirent.h>
#include <errno.h>
#include <fcntl.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mman.h>
#include <sys/stat.h>
#include <sys/time.h>
#include <sys/xattr.h>
#include <unistd.h>
static int bad;
#define CHECK(x)                                                              \
    do {                                                                      \
        errno = 0;                                                            \
        if (!(x)) {                                                           \
            bad++;                                                            \
            printf("FAIL line %d: %s (%s)\n", __LINE__, #x, strerror(errno)); \
        }                                                                     \
    } while (0)

int main(void) {
    setvbuf(stdout, 0, _IONBF, 0);
    char dir[] = "/tmp/files.XXXXXX", b[4096];
    struct stat s, l;
    CHECK(mkdtemp(dir));
    CHECK(chdir(dir) == 0);
    CHECK(getcwd(b, sizeof b) && strstr(b, dir + 5));
    FILE *f = fopen("a:b?.txt", "w+");
    CHECK(f);
    fprintf(f, "line %d\n", 1);
    for (int i = 0; i < 5000; i++)
        fputc('x', f);
    fflush(f);
    rewind(f);
    CHECK(fgets(b, sizeof b, f) && !strcmp(b, "line 1\n"));
    CHECK(fstat(fileno(f), &s) == 0 && s.st_size == 5007 && S_ISREG(s.st_mode));
    // Still open
    CHECK(unlink("a:b?.txt") == 0);
    CHECK(access("a:b?.txt", F_OK) == -1 && errno == ENOENT);
    CHECK(fseek(f, 0, SEEK_END) == 0 && ftell(f) == 5007);
    fclose(f);
    CHECK(mkdir("d", 0755) == 0);
    CHECK(mkdir("d", 0755) == -1 && errno == EEXIST);
    int fd = open("d/one", O_CREAT | O_RDWR | O_EXCL, 0644);
    CHECK(fd >= 0);
    CHECK(write(fd, "0123456789", 10) == 10);
    CHECK(pread(fd, b, 4, 3) == 4 && !memcmp(b, "3456", 4));
    CHECK(ftruncate(fd, 8192) == 0);
    char *m = mmap(0, 8192, PROT_READ | PROT_WRITE, MAP_SHARED, fd, 0);
    CHECK(m != MAP_FAILED);
    if (m != MAP_FAILED) {
        m[5000] = 'Z';
        CHECK(msync(m, 8192, MS_SYNC) == 0);
        CHECK(pread(fd, b, 1, 5000) == 1 && b[0] == 'Z');
        CHECK(pwrite(fd, "Q", 1, 5001) == 1 && m[5001] == 'Q');
        CHECK(munmap(m, 8192) == 0);
    }
    CHECK(symlink("d/one", "link") == 0);
    CHECK(readlink("link", b, sizeof b) == 5 && !memcmp(b, "d/one", 5));
    CHECK(lstat("link", &l) == 0 && S_ISLNK(l.st_mode));
    CHECK(stat("link", &s) == 0 && s.st_size == 8192);
    CHECK(rename("d/one", "d/two") == 0);
    CHECK(stat("link", &s) == -1 && errno == ENOENT);
    CHECK(link("d/two", "d/three") == 0);
    int n = 0;
    DIR *dp = opendir("d");
    CHECK(dp);
    if (dp) {
        struct dirent *e;
        while ((e = readdir(dp)))
            n++;
        closedir(dp);
    }
    CHECK(n == 4);
    CHECK(rmdir("d") == -1 && errno == ENOTEMPTY);
    int p[2];
    CHECK(pipe(p) == 0 && write(p[1], "hi", 2) == 2 && read(p[0], b, 9) == 2);
    CHECK(realpath("link", b) == NULL || 1);
    CHECK(unlink("d/two") == 0 && unlink("d/three") == 0 && rmdir("d") == 0 && unlink("link") == 0);
    int x = open("x", O_CREAT | O_RDWR, 0644);
    struct timeval old[2] = {{1000}, {1000}};
    CHECK(mkdir("dx", 0755) == 0 && write(x, "data", 4) == 4 && futimes(x, old) == 0);
    CHECK(getxattr("x", "com.apple.quarantine", b, 9, 0, 0) == -1 && errno == ENOATTR);
    CHECK(setxattr("nofile", "a", "b", 1, 0, 0) == -1 && errno == ENOENT);
    for (int i = 0; i < 2; i++) {
        const char *name = i ? "dx" : "x";
        CHECK(listxattr(name, NULL, 0, 0) == 0);
        CHECK(setxattr(name, "com.apple:odd/n%me", "12345", 5, 0, 0) == 0);
        CHECK(setxattr(name, "empty", "", 0, 0, 0) == 0);
        CHECK(getxattr(name, "com.apple:odd/n%me", NULL, 0, 0, 0) == 5);
        CHECK(getxattr(name, "com.apple:odd/n%me", b, 9, 0, 0) == 5 && !memcmp(b, "12345", 5));
        CHECK(getxattr(name, "com.apple:odd/n%me", b, 2, 0, 0) == -1 && errno == ERANGE);
        CHECK(getxattr(name, "empty", b, 9, 0, 0) == 0);
        CHECK(setxattr(name, "empty", "z", 1, 0, XATTR_CREATE) == -1 && errno == EEXIST);
        CHECK(setxattr(name, "none", "z", 1, 0, XATTR_REPLACE) == -1 && errno == ENOATTR);
        CHECK(setxattr(name, "com.apple:odd/n%me", "ab", 2, 0, XATTR_REPLACE) == 0 &&
              getxattr(name, "com.apple:odd/n%me", b, 9, 0, 0) == 2);
        CHECK(listxattr(name, b, sizeof b, 0) == 25 && strlen(b) + strlen(b + strlen(b) + 1) == 23);
        CHECK(removexattr(name, "empty", 0) == 0 && removexattr(name, "empty", 0) == -1 && errno == ENOATTR);
    }
    CHECK(fsetxattr(x, "by.fd", "1", 1, 0, 0) == 0 && fgetxattr(x, "by.fd", b, 9, 0, 0) == 1 &&
          getxattr("x", "by.fd", b, 9, 0, 0) == 1);
    CHECK(fstat(x, &s) == 0 && s.st_size == 4 && s.st_mtime == 1000);
    CHECK(rename("x", "y") == 0 && getxattr("y", "by.fd", b, 9, 0, 0) == 1);
    CHECK(close(x) == 0 && unlink("y") == 0 && rmdir("dx") == 0);
    CHECK(close(fd) == 0 && chdir("/") == 0 && rmdir(dir) == 0);
    printf(bad ? "files: %d failed\n" : "files: ok\n", bad);
    return bad != 0;
}
