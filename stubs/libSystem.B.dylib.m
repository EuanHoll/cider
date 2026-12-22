extern int mkdir(const char *, unsigned short);
// A data vault is a folder that System Integrity Protection hides from other apps. Darling has no such protection.
PROVIDE(int, rootless_mkdir_datavault, "_rootless_mkdir_datavault", (const char *path, unsigned short mode, const char *storageClass)) { return mkdir(path, mode); }
// Each sandboxed helper has a container, a home folder of its own.
extern char *getenv(const char *); extern const char *getprogname(void); extern int snprintf(char *, unsigned long, const char *, ...);
PROVIDE(const char *, containerPath, "_container_get_path", (void *container)) {
    static char path[1024]; const char *home = getenv("HOME");
    snprintf(path, sizeof path, "%s/Library/Containers", home && *home ? home : "/var/root"); mkdir(path, 0700);
    snprintf(path, sizeof path, "%s/Library/Containers/%s", home && *home ? home : "/var/root", getprogname()); mkdir(path, 0700); return path;
}
