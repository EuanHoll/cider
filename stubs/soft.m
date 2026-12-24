// libFontRegistry: WebKit asks for fonts the user installed, to tell its page processes. They look fonts up
// themselves here.
extern const void *CFArrayCreate(const void *, const void **, long, const void *);

PROVIDE_C(const void *, fontProperties, "_XTCopyPropertiesForAllFontsWithOptions",
          (const void *keys, unsigned scope, unsigned options)) {
    return CFArrayCreate(0, 0, 0, 0);
}

// Accessibility: animated pictures move, also with "reduce motion". 0 would make WebKit stop them all.
PROVIDE_C(BOOL, animatedImages, "_AXAnimatedImagesEnabled", (void)) { return 1; }

PROVIDE_C(BOOL, autoplayImages, "__AXSReduceMotionAutoplayAnimatedImagesEnabled", (void)) { return 1; }

// TextInput: splits text into words, here for the titles of bookmarks. A tokenizer that never reaches the end keeps
// Safari from ever saving a bookmark, tab group or profile.
struct wordRange {
    long location, length;
};

extern void *CFStringTokenizerCreate(const void *, const void *, struct wordRange, unsigned long, const void *),
    CFRelease(const void *);
extern const void *CFStringCreateCopy(const void *, const void *);
extern unsigned long CFStringTokenizerAdvanceToNextToken(void *);
extern struct wordRange CFStringTokenizerGetCurrentTokenRange(void *);

@interface TIWordTokenizer : NSObject {
    void *words;
}
@end

@implementation TIWordTokenizer

- (void)setString:(id)string withSearchRange:(struct wordRange)range {
    if (words) CFRelease(words);
    words = 0;
    if (!string) return;
    const void *copy = CFStringCreateCopy(0, string);
    words = CFStringTokenizerCreate(0, copy, range, 0 /* words */, 0);
    CFRelease(copy);
}

- (struct wordRange)advanceToNextToken {
    return words && CFStringTokenizerAdvanceToNextToken(words) ? CFStringTokenizerGetCurrentTokenRange(words)
                                                               : (struct wordRange){__LONG_MAX__, 0};
}

- (void)dealloc {
    if (words) CFRelease(words);
    [super dealloc];
}

@end

// NetworkExtension: whether an address belongs to a known tracker, asked for the UDP connections of WebRTC. Nothing
// here has Apple's list: 0 is "nothing special".
long NEHelperTrackerGetDisposition(void *app, const void *domains, void *context, long *index) { return 0; }
