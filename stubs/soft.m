// libFontRegistry: WebKit asks for fonts the user installed, to tell its page processes. They look fonts up themselves here.
extern const void *CFArrayCreate(const void *, const void **, long, const void *);
PROVIDE_C(const void *, fontProperties, "_XTCopyPropertiesForAllFontsWithOptions", (const void *keys, unsigned scope, unsigned options)) { return CFArrayCreate(0, 0, 0, 0); }
