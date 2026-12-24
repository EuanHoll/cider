// Launch Services' version type is a 32-byte struct. WebKit only turns the current system's into a string.
struct LSVersion {
    unsigned long field[4];
};

extern void *CFRetain(const void *);

PROVIDE_C(struct LSVersion, currentSystemVersion, "__LSVersionNumberGetCurrentSystemVersion", (void)) {
    struct LSVersion v = {{26, 4, 0, 0}};
    return v;
}

PROVIDE_C(const void *, versionString, "__LSVersionNumberCopyStringRepresentation", (struct LSVersion v)) {
    return CFRetain(@"26.4");
}
