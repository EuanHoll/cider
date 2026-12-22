// The part of a host name (a C string) that is a public suffix, such as "org" or "co.uk". Safari takes typed text for an
// address if it has one, so a last label that is not on the list ("readme.txt") must give none.
typedef const void *CFTypeRef;
extern signed char _CFHostIsDomainTopLevel(CFTypeRef name);
extern CFTypeRef CFStringCreateWithCString(CFTypeRef allocator, const char *s, unsigned encoding); extern void CFRelease(CFTypeRef);
extern char *strchr(const char *, int); extern int snprintf(char *, unsigned long, const char *, ...);
static int isSuffix(const char *s) { CFTypeRef n = CFStringCreateWithCString(0, s, 0x08000100); int r = n && _CFHostIsDomainTopLevel(n); if (n) CFRelease(n); return r; }
PROVIDE_C(const char *, topLevelDomain, "__CFHostGetTopLevelDomain", (const char *host)) {
    for (const char *s = host; s; s = strchr(s, '.') ? strchr(s, '.') + 1 : 0) if (isSuffix(s)) return s;
    return 0;
}

// "program/version CFNetwork/version Darwin/version", as macOS 26.4 has it.
extern CFTypeRef CFStringCreateWithFormat(CFTypeRef allocator, CFTypeRef options, CFTypeRef format, ...); extern const char *getprogname(void);
PROVIDE_C(CFTypeRef, defaultUserAgent, "__CFNetworkCopyDefaultUserAgentString", (void)) { return CFStringCreateWithFormat(0, 0, @"%s/1 CFNetwork/3860.500.1 Darwin/25.4.0", getprogname()); }
