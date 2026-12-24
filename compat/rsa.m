// RSA for web pages (crypto.subtle). In Darling's core library almost all of RSA is a stub that fails, so a page
// could neither read a key, make one, sign, check nor encrypt: Netflix's player ended there, and so does much that
// encrypts in the page. The same calls of CommonCrypto are answered here by LibreSSL, which Darling brings along.
#include "interpose.h"
#import <Foundation/Foundation.h>
#include <dlfcn.h>
// 0: public, 1: private
typedef struct key *Key;

struct key {
    uint32_t private;
    void *rsa;
};

enum {
    OK = 0,
    PARAM = -4300,
    SMALL = -4301,
    MEMORY = -4302,
    DECODE = -4304,
    PKCS1 = 1001,
    OAEP = 1002,
    PSS = 1005,
    LONGEST = 16384
};

typedef void BN, RSA_, MD, CTX;
// LibreSSL's functions, by their own names. Asked for when the first key is used: most processes never do.
// clang-format off
#define CALLS(X) \
    X(RSA_ *, RSA_new, (void)) \
    X(void, RSA_free, (RSA_ *)) \
    X(int, RSA_size, (const RSA_ *)) \
    X(int, RSA_up_ref, (RSA_ *)) \
    X(int, RSA_generate_key_ex, (RSA_ *, int, BN *, void *)) \
    X(int, RSA_set0_key, (RSA_ *, BN *, BN *, BN *)) \
    X( int, RSA_set0_factors, (RSA_ *, BN *, BN *)) \
    X(int, RSA_set0_crt_params, (RSA_ *, BN *, BN *, BN *)) \
    X(void, RSA_get0_key, (const RSA_ *, const BN **, const BN **, const BN **)) \
    X( void, RSA_get0_factors, (const RSA_ *, const BN **, const BN **)) \
    X(void, RSA_get0_crt_params, (const RSA_ *, const BN **, const BN **, const BN **)) \
    X( RSA_ *, RSAPublicKey_dup, (RSA_ *)) \
    X(int, RSA_public_encrypt, (int, const uint8_t *, uint8_t *, RSA_ *, int)) \
    X(int, RSA_private_encrypt, (int, const uint8_t *, uint8_t *, RSA_ *, int)) \
    X( int, RSA_public_decrypt, (int, const uint8_t *, uint8_t *, RSA_ *, int)) \
    X(int, RSA_private_decrypt, (int, const uint8_t *, uint8_t *, RSA_ *, int)) \
    X( int, RSA_sign, (int, const uint8_t *, unsigned, uint8_t *, unsigned *, RSA_ *)) \
    X(int, RSA_verify, (int, const uint8_t *, unsigned, const uint8_t *, unsigned, RSA_ *)) \
    X( int, RSA_padding_add_PKCS1_PSS_mgf1, (RSA_ *, uint8_t *, const uint8_t *, const MD *, const MD *, int)) \
    X(int, RSA_verify_PKCS1_PSS_mgf1, (RSA_ *, const uint8_t *, const MD *, const MD *, const uint8_t *, int)) \
    X(int, RSA_padding_add_PKCS1_OAEP_mgf1, (uint8_t *, int, const uint8_t *, int, const uint8_t *, int, const MD *, const MD *)) \
    X(int, RSA_padding_check_PKCS1_OAEP_mgf1, (uint8_t *, int, const uint8_t *, int, int, const uint8_t *, int, const MD *, const MD *)) \
    X(RSA_ *, d2i_RSAPrivateKey, (RSA_ **, const uint8_t **, long)) \
    X(RSA_ *, d2i_RSAPublicKey, (RSA_ **, const uint8_t **, long)) \
    X( RSA_ *, d2i_RSA_PUBKEY, (RSA_ **, const uint8_t **, long)) \
    X(int, i2d_RSAPrivateKey, (const RSA_ *, uint8_t **)) \
    X( int, i2d_RSAPublicKey, (const RSA_ *, uint8_t **)) \
    X(MD *, EVP_sha1, (void)) \
    X(MD *, EVP_sha224, (void)) \
    X( MD *, EVP_sha256, (void)) \
    X(MD *, EVP_sha384, (void)) \
    X(MD *, EVP_sha512, (void)) \
    X(int, EVP_MD_type, (const MD *)) \
    X(int, EVP_MD_size, (const MD *)) \
    X(BN *, BN_new, (void)) \
    X( void, BN_clear_free, (BN *)) \
    X(BN *, BN_bin2bn, (const uint8_t *, int, BN *)) \
    X(int, BN_bn2bin, (const BN *, uint8_t *)) \
    X( int, BN_num_bits, (const BN *)) \
    X(int, BN_set_word, (BN *, unsigned long)) \
    X(int, BN_cmp, (const BN *, const BN *)) \
    X( const BN *, BN_value_one, (void)) \
    X(int, BN_sub, (BN *, const BN *, const BN *)) \
    X(int, BN_mul, (BN *, const BN *, const BN *, CTX *)) \
    X(int, BN_gcd, (BN *, const BN *, const BN *, CTX *)) \
    X(int, BN_div, (BN *, BN *, const BN *, const BN *, CTX *)) \
    X(BN *, BN_mod_inverse, (BN *, const BN *, const BN *, CTX *)) \
    X(CTX *, BN_CTX_new, (void)) \
    X(void, BN_CTX_free, (CTX *))
// clang-format on
#define DECLARE(r, n, a) r(*n) a;
#define FIND(r, n, a)                         \
    if (!(c.n = dlsym(l, #n))) {              \
        fprintf(stderr, "[rsa] no %s\n", #n); \
        return;                               \
    }

static struct {
    CALLS(DECLARE)
} c;

static BOOL ready(void) {
    static BOOL ok;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        void *l = dlopen("/usr/lib/libcrypto.46.dylib", RTLD_LAZY | RTLD_LOCAL);
        if (!l) {
            fprintf(stderr, "[rsa] %s\n", dlerror());
            return;
        }
        CALLS(FIND) ok = YES;
    });
    return ok;
}

static Key made(RSA_ *r, BOOL private) {
    Key k = r ? malloc(sizeof *k) : NULL;
    if (k) {
        k->private = private;
        k->rsa = r;
    } else if (r) {
        c.RSA_free(r);
    }
    return k;
}

static int bits(Key k) {
    const BN *n = NULL;
    c.RSA_get0_key(k->rsa, &n, NULL, NULL);
    return n ? c.BN_num_bits(n) : 0;
}

static const MD *digest(uint32_t kind) {
    switch (kind) {
    case 8: return c.EVP_sha1();
    case 9: return c.EVP_sha224();
    case 10: return c.EVP_sha256();
    case 11: return c.EVP_sha384();
    case 12: return c.EVP_sha512();
    }
    return NULL;
}

static int give(const BN *n, uint8_t *to, size_t *room) {
    if (!to && !room) return OK;
    size_t size = n ? (c.BN_num_bits(n) + 7) / 8 : 0;
    if (!n || !to || !room) return PARAM;
    if (*room < size) return MEMORY;
    *room = size;
    c.BN_bn2bin(n, to);
    return OK;
}

static void my_CCRSACryptorRelease(Key k) {
    if (k) {
        c.RSA_free(k->rsa);
        free(k);
    }
}

static uint32_t my_CCRSAGetKeyType(Key k) { return k ? k->private : 99; }

static int my_CCRSAGetKeySize(Key k) { return k ? bits(k) : PARAM; }

static Key my_CCRSACryptorCreatePublicKeyFromPrivateKey(Key k) {
    return k ? made(c.RSAPublicKey_dup(k->rsa), NO) : NULL;
}

static Key my_CCRSACryptorGetPublicKeyFromPrivateKey(Key k) { return my_CCRSACryptorCreatePublicKeyFromPrivateKey(k); }

static int my_CCRSACryptorGeneratePair(size_t size, uint32_t e, Key *public, Key *private) {
    if (!public || !private) return PARAM;
    *public = *private = NULL;
    if (!ready() || size > LONGEST || size < 512) return PARAM;
    RSA_ *r = c.RSA_new();
    BN *b = c.BN_new();
    BOOL ok = r && b && c.BN_set_word(b, e) && c.RSA_generate_key_ex(r, (int)size, b, NULL);
    if (b) c.BN_clear_free(b);
    if (!ok) {
        if (r) c.RSA_free(r);
        return DECODE;
    }
    if (!(*private = made(r, YES))) return MEMORY;
    if (!(*public = my_CCRSACryptorCreatePublicKeyFromPrivateKey(*private))) {
        my_CCRSACryptorRelease(*private);
        *private = NULL;
        return MEMORY;
    }
    return OK;
}

// PKCS#1, or a public key as in certificates
static int my_CCRSACryptorImport(const void *data, size_t size, Key *key) {
    if (!data || !key || !ready()) return PARAM;
    *key = NULL;
    if (size > 1 << 20) return DECODE;
    const uint8_t *p = data;
    RSA_ *r = c.d2i_RSAPrivateKey(NULL, &p, (long)size);
    BOOL private = r != NULL;
    if (!r) {
        p = data;
        r = c.d2i_RSAPublicKey(NULL, &p, (long)size);
    }
    if (!r) {
        p = data;
        r = c.d2i_RSA_PUBKEY(NULL, &p, (long)size);
    }
    if (!r) return DECODE;
    if (!(*key = made(r, private))) return MEMORY;
    if (p != (const uint8_t *)data + size || bits(*key) > LONGEST || !bits(*key)) {
        my_CCRSACryptorRelease(*key);
        *key = NULL;
        return DECODE;
    }
    return OK;
}

static int my_CCRSACryptorExport(Key k, void *out, size_t *size) {
    if (!k || !out || !size) return PARAM;
    int (*write)(const RSA_ *, uint8_t **) = k->private ? c.i2d_RSAPrivateKey : c.i2d_RSAPublicKey;
    int n = write(k->rsa, NULL);
    if (n <= 0) return DECODE;
    size_t room = *size;
    *size = n;
    if (room < (size_t)n) return SMALL;
    uint8_t *p = out;
    write(k->rsa, &p);
    return OK;
}

static int my_CCRSACryptorCreateFromData(uint32_t kind, const uint8_t *n, size_t nn, const uint8_t *e, size_t en,
                                         const uint8_t *p, size_t pn, const uint8_t *q, size_t qn, Key *key) {
    if (!key || !e || !en || en > LONGEST / 8 || kind > 1 || !ready()) return PARAM;
    *key = NULL;
    RSA_ *r = c.RSA_new();
    if (!r) return MEMORY;
    BOOL ok = NO;
    BN *E = c.BN_bin2bn(e, (int)en, NULL);
    if (!kind) {
        BN *N = n && nn && nn <= LONGEST / 8 ? c.BN_bin2bn(n, (int)nn, NULL) : NULL;
        if (!(ok = N && E && c.BN_num_bits(N) && c.RSA_set0_key(r, N, E, NULL))) {
            if (N) c.BN_clear_free(N);
            if (E) c.BN_clear_free(E);
        }
    } else { // the rest of a private key follows from its two primes, the larger one first
        BN *P = p && pn && pn <= LONGEST / 16 ? c.BN_bin2bn(p, (int)pn, NULL) : NULL,
           *Q = q && qn && qn <= LONGEST / 16 ? c.BN_bin2bn(q, (int)qn, NULL) : NULL, *a[9];
        CTX *x = c.BN_CTX_new();
        BOOL room = E && P && Q && x;
        for (int i = 0; i < 9; i++)
            room &= (a[i] = c.BN_new()) != NULL;
        if (room && c.BN_cmp(P, Q) < 0) {
            BN *t = P;
            P = Q;
            Q = t;
        }
        BN *N = a[0], *D = a[1], *p1 = a[2], *q1 = a[3], *all = a[4], *g = a[5], *dp = a[6], *dq = a[7],
           *inverse = a[8];
        const BN *one = c.BN_value_one();
        if (room && c.BN_cmp(Q, one) > 0 && c.BN_mul(N, P, Q, x) && c.BN_sub(p1, P, one) && c.BN_sub(q1, Q, one) &&
            c.BN_mul(all, p1, q1, x) && c.BN_gcd(g, p1, q1, x) && c.BN_div(all, NULL, all, g, x) &&
            c.BN_mod_inverse(D, E, all, x) && c.BN_div(NULL, dp, D, p1, x) && c.BN_div(NULL, dq, D, q1, x) &&
            c.BN_mod_inverse(inverse, Q, P, x)) {
            c.RSA_set0_key(r, N, E, D);
            c.RSA_set0_factors(r, P, Q);
            c.RSA_set0_crt_params(r, dp, dq, inverse);
            ok = YES;
            E = P = Q = a[0] = a[1] = a[6] = a[7] = a[8] = NULL;
        }
        BN *left[] = {E, P, Q};
        for (int i = 0; i < 3; i++)
            if (left[i]) c.BN_clear_free(left[i]);
        for (int i = 0; i < 9; i++)
            if (a[i]) c.BN_clear_free(a[i]);
        if (x) c.BN_CTX_free(x);
    }
    if (!ok) {
        c.RSA_free(r);
        return PARAM;
    }
    return (*key = made(r, kind)) ? OK : MEMORY;
}

static int my_CCRSAGetKeyComponents(Key k, uint8_t *n, size_t *nn, uint8_t *e, size_t *en, uint8_t *p, size_t *pn,
                                    uint8_t *q, size_t *qn) {
    // The exponent of a private key is the private one
    if (!k) return PARAM;
    const BN *N = NULL, *E = NULL, *D = NULL, *P = NULL, *Q = NULL;
    c.RSA_get0_key(k->rsa, &N, &E, &D);
    int r = give(N, n, nn) ?: give(k->private ? D : E, e, en);
    if (r || !k->private) return r;
    c.RSA_get0_factors(k->rsa, &P, &Q);
    return give(P, p, pn) ?: give(Q, q, qn);
}

static int my_CCRSAGetCRTComponentsSizes(Key k, size_t *a, size_t *b, size_t *i) {
    const BN *x[3] = {0};
    if (!k || !k->private || !a || !b || !i) return PARAM;
    c.RSA_get0_crt_params(k->rsa, x, x + 1, x + 2);
    if (!x[0] || !x[1] || !x[2]) return PARAM;
    *a = (c.BN_num_bits(x[0]) + 7) / 8;
    *b = (c.BN_num_bits(x[1]) + 7) / 8;
    *i = (c.BN_num_bits(x[2]) + 7) / 8;
    return OK;
}

static int my_CCRSAGetCRTComponents(Key k, uint8_t *a, size_t an, uint8_t *b, size_t bn, uint8_t *i, size_t in) {
    const BN *x[3] = {0};
    if (!k || !k->private) return PARAM;
    c.RSA_get0_crt_params(k->rsa, x, x + 1, x + 2);
    return give(x[0], a, &an) || give(x[1], b, &bn) || give(x[2], i, &in) ? PARAM : OK;
}

static int my_CCRSACryptorCrypt(Key k, const uint8_t *in, size_t size, uint8_t *out, size_t *room) {
    if (!k || !in || !out || !room) return PARAM;
    int n = c.RSA_size(k->rsa);
    if (size != (size_t)n || *room < (size_t)n) return MEMORY;
    int r = (k->private ? c.RSA_private_encrypt : c.RSA_public_encrypt)(n, in, out, k->rsa, 3);
    if (r != n) return PARAM;
    *room = n;
    return OK;
}

static int my_CCRSACryptorEncrypt(Key k, uint32_t padding, const void *in, size_t size, void *out, size_t *room,
                                  const void *tag, size_t tagSize, uint32_t kind) {
    if (!k || !in || !out || !room || (padding != PKCS1 && padding != OAEP)) return PARAM;
    int n = c.RSA_size(k->rsa);
    if (*room < (size_t)n || size > (size_t)n || tagSize > INT_MAX) return DECODE;
    if (padding == PKCS1) {
        if (c.RSA_public_encrypt((int)size, in, out, k->rsa, 1) != n) return DECODE;
        *room = n;
        return OK;
    }
    const MD *d = digest(kind);
    uint8_t *b = d ? malloc(n) : NULL;
    if (!b) return PARAM;
    BOOL ok = c.RSA_padding_add_PKCS1_OAEP_mgf1(b, n, in, (int)size, tag, (int)tagSize, d, d) == 1 &&
              c.RSA_public_encrypt(n, b, out, k->rsa, 3) == n;
    memset_s(b, n, 0, n);
    free(b);
    if (ok) *room = n;
    return ok ? OK : DECODE;
}

static int my_CCRSACryptorDecrypt(Key k, uint32_t padding, const void *in, size_t size, void *out, size_t *room,
                                  const void *tag, size_t tagSize, uint32_t kind) {
    if (!k || !k->private || !in || !out || !room || (padding != PKCS1 && padding != OAEP)) return PARAM;
    int n = c.RSA_size(k->rsa), got = -1;
    if (size != (size_t)n || tagSize > INT_MAX) return DECODE;
    const MD *d = digest(kind);
    if (padding == OAEP && !d) return PARAM;
    uint8_t *b = malloc(n * 2);
    if (!b) return MEMORY;
    if (padding == PKCS1)
        got = c.RSA_private_decrypt(n, in, b, k->rsa, 1);
    else if (c.RSA_private_decrypt(n, in, b + n, k->rsa, 3) == n)
        got = c.RSA_padding_check_PKCS1_OAEP_mgf1(b, n, b + n, n, n, tag, (int)tagSize, d, d);
    int r = got < 0 || (size_t)got > *room ? DECODE : OK;
    if (!r) {
        memcpy(out, b, got);
        *room = got;
    }
    memset_s(b, n * 2, 0, n * 2);
    free(b);
    return r;
}

static int my_CCRSACryptorSign(Key k, uint32_t padding, const void *hash, size_t size, uint32_t kind, size_t salt,
                               void *out, size_t *room) {
    const MD *d = k ? digest(kind) : NULL;
    if (!d || !k->private || !hash || !out || !room || size != (size_t)c.EVP_MD_size(d) ||
        (padding != PKCS1 && padding != PSS))
        return PARAM;
    int n = c.RSA_size(k->rsa);
    if (*room < (size_t)n) return DECODE;
    if (padding == PKCS1) {
        unsigned got = 0;
        if (c.RSA_sign(c.EVP_MD_type(d), hash, (unsigned)size, out, &got, k->rsa) != 1) return DECODE;
        *room = got;
        return OK;
    }
    uint8_t *b = salt <= (size_t)n ? malloc(n) : NULL;
    if (!b) return DECODE;
    BOOL ok = c.RSA_padding_add_PKCS1_PSS_mgf1(k->rsa, b, hash, d, d, (int)salt) == 1 &&
              c.RSA_private_encrypt(n, b, out, k->rsa, 3) == n;
    free(b);
    if (ok) *room = n;
    return ok ? OK : DECODE;
}

static int my_CCRSACryptorVerify(Key k, uint32_t padding, const void *hash, size_t size, uint32_t kind, size_t salt,
                                 const void *signature, size_t length) {
    const MD *d = k ? digest(kind) : NULL;
    if (!d || !hash || !signature || size != (size_t)c.EVP_MD_size(d) || (padding != PKCS1 && padding != PSS))
        return PARAM;
    int n = c.RSA_size(k->rsa);
    if (length != (size_t)n) return DECODE;
    if (padding == PKCS1) {
        return c.RSA_verify(c.EVP_MD_type(d), hash, (unsigned)size, signature, (unsigned)length, k->rsa) == 1 ? OK
                                                                                                              : DECODE;
    }
    uint8_t *b = salt <= (size_t)n ? malloc(n) : NULL;
    if (!b) return DECODE;
    BOOL ok = c.RSA_public_decrypt(n, signature, b, k->rsa, 3) == n &&
              c.RSA_verify_PKCS1_PSS_mgf1(k->rsa, hash, d, d, b, (int)salt) == 1;
    free(b);
    return ok ? OK : DECODE;
}

#define STAND_IN(name)      \
    extern void name(void); \
    INTERPOSE(my_##name, name)
STAND_IN(CCRSACryptorRelease);
STAND_IN(CCRSAGetKeyType);
STAND_IN(CCRSAGetKeySize);
STAND_IN(CCRSACryptorCreatePublicKeyFromPrivateKey);
STAND_IN(CCRSACryptorGetPublicKeyFromPrivateKey);
STAND_IN(CCRSACryptorGeneratePair);
STAND_IN(CCRSACryptorImport);
STAND_IN(CCRSACryptorExport);
STAND_IN(CCRSACryptorCreateFromData);
STAND_IN(CCRSAGetKeyComponents);
STAND_IN(CCRSAGetCRTComponentsSizes);
STAND_IN(CCRSAGetCRTComponents);
STAND_IN(CCRSACryptorCrypt);
STAND_IN(CCRSACryptorEncrypt);
STAND_IN(CCRSACryptorDecrypt);
STAND_IN(CCRSACryptorSign);
STAND_IN(CCRSACryptorVerify);
