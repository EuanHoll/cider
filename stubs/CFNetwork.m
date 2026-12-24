// The part of a host name (a C string) that is a public suffix, such as "org" or "co.uk". Safari takes typed text for
// an address if it has one, so a last label that is not on the list ("readme.txt") must give none.
typedef const void *CFTypeRef;
extern signed char _CFHostIsDomainTopLevel(CFTypeRef name);
extern CFTypeRef CFStringCreateWithCString(CFTypeRef allocator, const char *s, unsigned encoding);
extern void CFRelease(CFTypeRef);
extern char *strchr(const char *, int);
extern void *memcpy(void *, const void *, unsigned long);
extern int snprintf(char *, unsigned long, const char *, ...);

static int isSuffix(const char *s) {
    CFTypeRef n = CFStringCreateWithCString(0, s, 0x08000100);
    int r = n && _CFHostIsDomainTopLevel(n);
    if (n) CFRelease(n);
    return r;
}

// It need not end in a zero: Safari's own buffer has no room for one when the name has 16 letters
PROVIDE_C(const char *, topLevelDomain, "__CFHostGetTopLevelDomain", (const char *given, unsigned long length)) {
    char host[1024];
    if (!given || length >= sizeof host) return 0;
    memcpy(host, given, length);
    host[length] = 0;
    for (const char *s = host; s; s = strchr(s, '.') ? strchr(s, '.') + 1 : 0)
        if (isSuffix(s)) return given + (s - host);
    return 0;
}

// "program/version CFNetwork/version Darwin/version", as macOS 26.4 has it.
extern CFTypeRef CFStringCreateWithFormat(CFTypeRef allocator, CFTypeRef options, CFTypeRef format, ...);
extern const char *getprogname(void);

PROVIDE_C(CFTypeRef, defaultUserAgent, "__CFNetworkCopyDefaultUserAgentString", (void)) {
    return CFStringCreateWithFormat(0, 0, @"%s/1 CFNetwork/3860.500.1 Darwin/25.4.0", getprogname());
}
