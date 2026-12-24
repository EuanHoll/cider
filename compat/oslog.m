// Debug aid: SOW_LOG=1 prints os_log messages to stderr (services always print theirs). Darling's os_log goes
// nowhere.
#include "interpose.h"
#import <Foundation/Foundation.h>
#include <os/log.h>
#include <stdlib.h>
#include <string.h>

extern void _os_log_impl(void *, os_log_t, uint8_t, const char *, uint8_t *, uint32_t);
extern void _os_log_debug_impl(void *, os_log_t, uint8_t, const char *, uint8_t *, uint32_t);
extern void _os_log_error_impl(void *, os_log_t, uint8_t, const char *, uint8_t *, uint32_t);
extern void _os_log_fault_impl(void *, os_log_t, uint8_t, const char *, uint8_t *, uint32_t);

// The buffer holds a flags byte, a count, and for each argument its kind (high half of a byte), size and value.
static void print(uint8_t type, const char *f, const uint8_t *b, uint32_t size) {
    static int on = -1;
    if (on < 0) on = getenv("SOW_LOG") || getenv("SOW_SERVICE");
    static __thread int busy;
    if (!on || busy || !f) return;
    busy = 1;
    char out[2048];
    out[0] = 0;
    size_t n = 0;
    const uint8_t *end = b + size;
    b += 2;
    long precision = -1;
#define PUT(...)                                                                 \
    do {                                                                         \
        if (n < sizeof out) n += snprintf(out + n, sizeof out - n, __VA_ARGS__); \
    } while (0)
    @autoreleasepool {
        while (*f) {
            // A page may write hundreds of lines a second
            if (*f != '%') {
                size_t l = strcspn(f, "%");
                if (n < sizeof out - 1) {
                    size_t k = MIN(l, sizeof out - 1 - n);
                    memcpy(out + n, f, k);
                    out[n + k] = 0;
                }
                n += l;
                f += l;
                continue;
            }
            if (f[1] == '%') {
                PUT("%%");
                f += 2;
                continue;
            }
            f++;
            if (*f == '{') {
                while (*f && *f != '}')
                    f++;
                if (*f) f++;
            }
            char spec[24] = "%";
            int s = 1;
            while (*f && !strchr("diouxXeEfFgGaAcsSp@Pm", *f)) {
                if (s < 20 && *f != '*' && !strchr("lhqjzt", *f)) spec[s++] = *f;
                f++;
            }
            char c = *f;
            if (c) f++;
            if (c == 'm') {
                PUT("(errno)");
                continue;
            }
            while (b + 2 <= end && ((b[0] >> 4) == 1 || (b[0] >> 4) == 7)) { // a precision, or the name of a mask
                if ((b[0] >> 4) == 1) {
                    precision = 0;
                    memcpy(&precision, b + 2, b[1] > 8 ? 8 : b[1]);
                }
                b += 2 + b[1];
            }
            if (b + 2 > end) {
                PUT("<?>");
                continue;
            }
            uint64_t v = 0;
            memcpy(&v, b + 2, b[1] > 8 ? 8 : b[1]);
            int width = b[1];
            b += 2 + b[1];
            if (spec[s - 1] == '.') s--;
            if (c == 's') {
                if (precision >= 0)
                    PUT("%.*s", (int)precision, v ? (char *)v : "(null)");
                else
                    PUT("%s", v ? (char *)v : "(null)");
            } else if (c == '@') {
                PUT("%s", v ? [[(id)v description] UTF8String] : "(nil)");
            } else if (c == 'P') {
                PUT("<data %ld>", precision);
            } else if (strchr("eEfFgGaA", c)) {
                spec[s++] = c;
                spec[s] = 0;
                double d;
                if (width == 4) {
                    float x;
                    memcpy(&x, &v, 4);
                    d = x;
                } else {
                    memcpy(&d, &v, 8);
                }
                PUT(spec, d);
            } else if (c == 'p') {
                PUT("%#llx", v);
            } else {
                if ((c == 'd' || c == 'i') && width == 4) v = (int64_t)(int32_t)v;
                spec[s++] = 'l';
                spec[s++] = 'l';
                spec[s++] = c == 'c' ? 'd' : c;
                spec[s] = 0;
                PUT(spec, v);
            }
            precision = -1;
        }
    }
    fprintf(stderr, "[os_log%s] %s\n", type == 16 ? " error" : type == 17 ? " fault" : "", out);
    busy = 0;
}

#define LOGGER(name)                                                                               \
    static void sow##name(void *d, os_log_t l, uint8_t t, const char *f, uint8_t *b, uint32_t s) { \
        print(t, f, b, s);                                                                         \
    }                                                                                              \
    INTERPOSE(sow##name, name)
LOGGER(_os_log_impl);
LOGGER(_os_log_error_impl);
LOGGER(_os_log_fault_impl);
