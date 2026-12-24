// For tests/passkeys.py only: stands in for Windows' webauthn.dll, with keys (ES256) that live as long as the program
// and no dialog. Only cidertest.exe can load it. The folder in CIDER_STANDIN tells it what "the user" does (the file
// mode: ok, late, cancel, wait, nohello, or an HRESULT in hex) and gets a line for each question (the file asked).
// CIDER_STANDIN_API: how old this "Windows" is.
#define WIN32_LEAN_AND_MEAN
#include <windows.h>
#include <bcrypt.h>
#include <stdio.h>
#include <atomic>
#include <map>
#include <mutex>
#include <string>
#include <vector>
#include <webauthn.h>
#define EXPORT(name) __pragma(comment(linker, "/export:WebAuthN" #name)) // webauthn.h has declared them already
EXPORT(GetApiVersionNumber)
EXPORT(IsUserVerifyingPlatformAuthenticatorAvailable)
EXPORT(GetCancellationId)
EXPORT(CancelCurrentOperation)
EXPORT(GetErrorName)
EXPORT(FreeCredentialAttestation)
EXPORT(FreeAssertion)
EXPORT(AuthenticatorMakeCredential)
EXPORT(AuthenticatorGetAssertion) typedef std::string Bytes;

struct Key {
    std::wstring site;
    Bytes id, user, secret, blob;
    bool found_by_itself;
    DWORD count = 0;
    BCRYPT_KEY_HANDLE key;
};

static std::vector<Key> keys;
static std::mutex lock;
static std::atomic<bool> ended;
static GUID current;

static std::wstring folder() {
    wchar_t f[MAX_PATH] = L".";
    GetEnvironmentVariableW(L"CIDER_STANDIN", f, MAX_PATH);
    return f;
}

static std::string mode() {
    char b[64] = "ok";
    if (FILE *f = _wfopen((folder() + L"\\mode").c_str(), L"r")) {
        if (!fgets(b, 64, f)) strcpy_s(b, "ok");
        fclose(f);
    }
    return b;
}

static Bytes hex(const void *p, DWORD n) {
    Bytes r;
    char b[3];
    for (DWORD i = 0; i < n; i++) {
        sprintf_s(b, "%02x", ((BYTE *)p)[i]);
        r += b;
    }
    return r;
}

static Bytes utf8(const wchar_t *w) {
    if (!w) return "";
    char b[1000];
    b[0] = 0;
    WideCharToMultiByte(CP_UTF8, 0, w, -1, b, sizeof b, 0, 0);
    return b;
}

static void note(const Bytes &line) {
    if (FILE *f = _wfopen((folder() + L"\\asked").c_str(), L"ab")) {
        fwrite(line.data(), 1, line.size(), f);
        fputc('\n', f);
        fclose(f);
    }
}

static Bytes number(const char *name, long long v) { return Bytes(",\"") + name + "\":" + std::to_string(v); }

static Bytes words(const char *name, const Bytes &v) { return Bytes(",\"") + name + "\":\"" + v + "\""; }

static Bytes list(const char *name, const WEBAUTHN_CREDENTIAL_LIST *l) {
    Bytes r = Bytes(",\"") + name + "\":[";
    for (DWORD i = 0; l && i < l->cCredentials; i++) {
        r += (i ? "," : "") + ("[\"" + hex(l->ppCredentials[i]->pbId, l->ppCredentials[i]->cbId)) + "\"," +
             std::to_string(l->ppCredentials[i]->dwTransports) + "]";
    }
    return r + "]";
}

static Bytes window(HWND h) {
    DWORD p = 0;
    GetWindowThreadProcessId(h, &p);
    wchar_t c[64] = L"";
    GetClassNameW(h, c, 64);
    return number("own", p == GetCurrentProcessId()) + words("window", utf8(c));
}

static Bytes sha(const Bytes &b, const Bytes &key = "") {
    Bytes r(32, 0);
    BCryptHash(key.empty() ? BCRYPT_SHA256_ALG_HANDLE : BCRYPT_HMAC_SHA256_ALG_HANDLE,
               key.empty() ? nullptr : (PUCHAR)key.data(), (ULONG)key.size(), (PUCHAR)b.data(), (ULONG)b.size(),
               (PUCHAR)r.data(), 32);
    return r;
}

static Bytes any(DWORD n) {
    Bytes r(n, 0);
    BCryptGenRandom(0, (PUCHAR)r.data(), n, BCRYPT_USE_SYSTEM_PREFERRED_RNG);
    return r;
}

static Bytes big(DWORD v) { return {(char)(v >> 24), (char)(v >> 16), (char)(v >> 8), (char)v}; }

static Bytes integer(Bytes b) {
    while (b.size() > 1 && !b[0] && !(b[1] & 0x80))
        b.erase(0, 1);
    if (b[0] & 0x80) b.insert(0, 1, 0);
    return Bytes("\x02") + (char)b.size() + b;
}

static Bytes sign(Key &k, const Bytes &what) {
    Bytes h = sha(what), s(64, 0);
    ULONG n;
    BCryptSignHash(k.key, 0, (PUCHAR)h.data(), 32, (PUCHAR)s.data(), 64, &n, 0);
    Bytes r = integer(s.substr(0, 32)) + integer(s.substr(32));
    return Bytes("\x30") + (char)r.size() + r;
}

static BYTE *copy(const Bytes &b) {
    BYTE *p = new BYTE[b.size() + 1];
    memcpy(p, b.data(), b.size());
    return p;
}

static WEBAUTHN_HMAC_SECRET_SALT *secrets(Key &k, const WEBAUTHN_HMAC_SECRET_SALT *s) {
    auto one = [&](const BYTE *p, DWORD n) {
        return sha(sha(Bytes("WebAuthn PRF\0", 13) + Bytes((char *)p, n)), k.secret);
    };
    return new WEBAUTHN_HMAC_SECRET_SALT{32, copy(one(s->pbFirst, s->cbFirst)), s->cbSecond ? 32u : 0,
                                         s->cbSecond ? copy(one(s->pbSecond, s->cbSecond)) : nullptr};
}

// What the user does
static HRESULT user(const GUID *id) {
    {
        std::lock_guard g(lock);
        if (id) current = *id;
        ended = false;
    }
    std::string m = mode();
    if (m == "ok" || m == "nohello") return S_OK;
    if (m == "late" || m == "wait") {
        for (int i = 0; i < (m == "late" ? 30 : 300) && !ended; i++)
            Sleep(50);
        note(ended ? "{\"op\":\"ended\"}" : "{\"op\":\"over\"}");
        return !ended && m == "late" ? S_OK : NTE_USER_CANCELLED;
    }
    return m == "cancel" ? NTE_USER_CANCELLED : (HRESULT)strtoul(m.c_str(), 0, 16);
}

static DWORD version() {
    char b[8] = "";
    GetEnvironmentVariableA("CIDER_STANDIN_API", b, 8);
    return b[0] ? atoi(b) : 9;
}

DWORD WINAPI WebAuthNGetApiVersionNumber() { return version(); }

HRESULT WINAPI WebAuthNIsUserVerifyingPlatformAuthenticatorAvailable(BOOL *b) {
    *b = mode() != "nohello";
    return S_OK;
}

HRESULT WINAPI WebAuthNGetCancellationId(GUID *id) {
    return BCryptGenRandom(0, (PUCHAR)id, sizeof *id, BCRYPT_USE_SYSTEM_PREFERRED_RNG);
}

HRESULT WINAPI WebAuthNCancelCurrentOperation(const GUID *id) {
    std::lock_guard g(lock);
    if (!memcmp(id, &current, sizeof current)) ended = true;
    return S_OK;
}

PCWSTR WINAPI WebAuthNGetErrorName(HRESULT hr) {
    switch (hr) {
    case S_OK: return L"Success";
    case NTE_EXISTS: return L"InvalidStateError";
    case NTE_NOT_SUPPORTED:
    case NTE_TOKEN_KEYSET_STORAGE_FULL: return L"ConstraintError";
    case NTE_INVALID_PARAMETER: return L"NotSupportedError";
    case NTE_DEVICE_NOT_FOUND:
    case NTE_NOT_FOUND:
    case NTE_USER_CANCELLED: return L"NotAllowedError";
    }
    return L"UnknownError";
}

// So that a use after it is seen; the rest is left to the end of the test
void WINAPI WebAuthNFreeCredentialAttestation(PWEBAUTHN_CREDENTIAL_ATTESTATION a) {
    if (a) memset(a, 0xdd, sizeof *a);
}

void WINAPI WebAuthNFreeAssertion(PWEBAUTHN_ASSERTION a) {
    if (a) memset(a, 0xdd, sizeof *a);
}

HRESULT WINAPI WebAuthNAuthenticatorMakeCredential(HWND h, PCWEBAUTHN_RP_ENTITY_INFORMATION rp,
                                                   PCWEBAUTHN_USER_ENTITY_INFORMATION u,
                                                   PCWEBAUTHN_COSE_CREDENTIAL_PARAMETERS p, PCWEBAUTHN_CLIENT_DATA c,
                                                   PCWEBAUTHN_AUTHENTICATOR_MAKE_CREDENTIAL_OPTIONS o,
                                                   PWEBAUTHN_CREDENTIAL_ATTESTATION *out) {
    bool es = false;
    Bytes kinds = ",\"algorithms\":[";
    for (DWORD i = 0; i < p->cCredentialParameters; i++) {
        es |= p->pCredentialParameters[i].lAlg == -7;
        kinds += (i ? "," : "") + std::to_string(p->pCredentialParameters[i].lAlg);
    }
    DWORD v = o->dwVersion;
    bool prf = v >= 6 ? o->bEnablePrf
                      : o->Extensions.cExtensions && !wcscmp(o->Extensions.pExtensions[0].pwszExtensionIdentifier,
                                                             WEBAUTHN_EXTENSIONS_IDENTIFIER_HMAC_SECRET);
    note("{\"op\":\"create\"" + window(h) + number("version", v) + words("site", utf8(rp->pwszId)) +
         words("name", utf8(u->pwszName)) + words("display", utf8(u->pwszDisplayName)) +
         words("user", hex(u->pbId, u->cbId)) + kinds + "]" + number("timeout", o->dwTimeoutMilliseconds) +
         number("attachment", o->dwAuthenticatorAttachment) + number("resident", o->bRequireResidentKey) +
         number("prefers", v >= 4 && o->bPreferResidentKey) + number("verification", o->dwUserVerificationRequirement) +
         number("attestation", o->dwAttestationConveyancePreference) +
         number("enterprise", v >= 4 ? o->dwEnterpriseAttestation : 0) +
         number("blob", v >= 4 ? o->dwLargeBlobSupport : 0) + number("private", v >= 5 && o->bBrowserInPrivateMode) +
         number("prf", prf) + list("ids", o->pExcludeCredentialList) + "}");
    if (HRESULT r = user(o->pCancellationId)) return r;
    if (!es) return NTE_NOT_SUPPORTED;
    if (v >= 4 && o->dwLargeBlobSupport && !o->bRequireResidentKey) return NTE_INVALID_PARAMETER;
    for (auto &k : keys) {
        for (DWORD i = 0; o->pExcludeCredentialList && i < o->pExcludeCredentialList->cCredentials; i++) {
            if (auto e = o->pExcludeCredentialList->ppCredentials[i];
                k.site == rp->pwszId && k.id == Bytes((char *)e->pbId, e->cbId))
                return NTE_EXISTS;
        }
    }
    Key k{rp->pwszId, any(32), Bytes((char *)u->pbId, u->cbId),
          any(32),    "",      o->bRequireResidentKey || v >= 4 && o->bPreferResidentKey};

    struct {
        BCRYPT_ECCKEY_BLOB head;
        char xy[64];
    } pub;

    ULONG n;
    if (BCryptGenerateKeyPair(BCRYPT_ECDSA_P256_ALG_HANDLE, &k.key, 256, 0) || BCryptFinalizeKeyPair(k.key, 0) ||
        BCryptExportKey(k.key, 0, BCRYPT_ECCPUBLIC_BLOB, (PUCHAR)&pub, sizeof pub, &n, 0))
        return E_FAIL;
    Bytes data =
        sha(utf8(rp->pwszId)) +
        (char)(0x41 | (o->dwUserVerificationRequirement != WEBAUTHN_USER_VERIFICATION_REQUIREMENT_DISCOURAGED) << 2) +
        big(0) + Bytes(16, 0) + Bytes("\0\x20", 2) + k.id + Bytes("\xa5\x01\x02\x03\x26\x20\x01\x21\x58\x20", 10) +
        Bytes(pub.xy, 32) + Bytes("\x22\x58\x20", 3) + Bytes(pub.xy + 32, 32);
    // Like Windows, whether the site wants it or not
    Bytes proof = sign(k, data + sha(Bytes((char *)c->pbClientDataJSON, c->cbClientDataJSON)));
    Bytes object = Bytes("\xa3\x63"
                         "fmt\x66packed\x67"
                         "attStmt\xa2\x63"
                         "alg\x26\x63"
                         "sig\x58",
                         31) +
                   (char)proof.size() + proof +
                   Bytes("\x68"
                         "authData\x58",
                         10) +
                   (char)data.size() + data;
    auto *a = new WEBAUTHN_CREDENTIAL_ATTESTATION{};
    static const DWORD versions[] = {0, 3, 3, 4, 4, 4, 5, 6, 7, 8};
    bool phone = o->dwAuthenticatorAttachment == WEBAUTHN_AUTHENTICATOR_ATTACHMENT_CROSS_PLATFORM;
    a->dwVersion = versions[version()];
    a->pwszFormatType = L"packed";
    a->cbAuthenticatorData = (DWORD)data.size();
    a->pbAuthenticatorData = copy(data);
    a->cbAttestationObject = (DWORD)object.size();
    a->pbAttestationObject = copy(object);
    a->cbCredentialId = 32;
    a->pbCredentialId = copy(k.id);
    a->dwUsedTransport = phone ? WEBAUTHN_CTAP_TRANSPORT_USB : WEBAUTHN_CTAP_TRANSPORT_INTERNAL;
    a->dwTransports =
        phone ? WEBAUTHN_CTAP_TRANSPORT_USB | WEBAUTHN_CTAP_TRANSPORT_NFC : WEBAUTHN_CTAP_TRANSPORT_INTERNAL;
    a->bLargeBlobSupported = v >= 4 && o->dwLargeBlobSupport;
    a->bPrfEnabled = prf;
    if (!v || a->dwVersion < 5) {
        static BOOL yes = TRUE;
        static WEBAUTHN_EXTENSION e = {WEBAUTHN_EXTENSIONS_IDENTIFIER_HMAC_SECRET, sizeof yes, &yes};
        if (prf) a->Extensions = {1, &e};
    }
    if (v >= 8 && o->pPRFGlobalEval) a->pHmacSecret = secrets(k, o->pPRFGlobalEval);
    keys.push_back(k);
    *out = a;
    return S_OK;
}

HRESULT WINAPI WebAuthNAuthenticatorGetAssertion(HWND h, LPCWSTR site, PCWEBAUTHN_CLIENT_DATA c,
                                                 PCWEBAUTHN_AUTHENTICATOR_GET_ASSERTION_OPTIONS o,
                                                 PWEBAUTHN_ASSERTION *out) {
    DWORD v = o->dwVersion;
    auto *l = o->pAllowCredentialList;
    note("{\"op\":\"get\"" + window(h) + number("version", v) + words("site", utf8(site)) +
         number("timeout", o->dwTimeoutMilliseconds) + number("attachment", o->dwAuthenticatorAttachment) +
         number("verification", o->dwUserVerificationRequirement) + words("appid", utf8(o->pwszU2fAppId)) +
         number("blob", v >= 5 ? o->dwCredLargeBlobOperation : 0) +
         number("private", v >= 6 && o->bBrowserInPrivateMode) + list("ids", l) + "}");
    if (HRESULT r = user(o->pCancellationId)) return r;
    Key *k = nullptr;
    const WEBAUTHN_HMAC_SECRET_SALT *s = nullptr;
    for (auto &i : keys) {
        if (i.site == site) {
            if (!l && i.found_by_itself) k = &i;
            for (DWORD j = 0; l && j < l->cCredentials; j++)
                if (i.id == Bytes((char *)l->ppCredentials[j]->pbId, l->ppCredentials[j]->cbId)) k = &i;
        }
    }
    if (!k) return NTE_NOT_FOUND;
    Bytes data = sha(utf8(site)) +
                 (char)(0x01 | (o->dwUserVerificationRequirement != WEBAUTHN_USER_VERIFICATION_REQUIREMENT_DISCOURAGED)
                                   << 2) +
                 big(++k->count),
          signature = sign(*k, data + sha(Bytes((char *)c->pbClientDataJSON, c->cbClientDataJSON)));
    if (v >= 6 && o->pHmacSecretSaltValues) {
        s = o->pHmacSecretSaltValues->pGlobalHmacSalt;
        for (DWORD i = 0; i < o->pHmacSecretSaltValues->cCredWithHmacSecretSaltList; i++) {
            if (auto &e = o->pHmacSecretSaltValues->pCredWithHmacSecretSaltList[i];
                k->id == Bytes((char *)e.pbCredID, e.cbCredID))
                s = e.pHmacSecretSalt;
        }
    }
    auto *a = new WEBAUTHN_ASSERTION{};
    static const DWORD versions[] = {0, 1, 1, 2, 3, 3, 4, 5, 5, 6};
    a->dwVersion = versions[version()];
    a->cbAuthenticatorData = (DWORD)data.size();
    a->pbAuthenticatorData = copy(data);
    a->cbSignature = (DWORD)signature.size();
    a->pbSignature = copy(signature);
    a->Credential = {1, 32, copy(k->id), WEBAUTHN_CREDENTIAL_TYPE_PUBLIC_KEY};
    if (k->found_by_itself) {
        a->cbUserId = (DWORD)k->user.size();
        a->pbUserId = copy(k->user);
    }
    a->dwUsedTransport = WEBAUTHN_CTAP_TRANSPORT_INTERNAL;
    if (s) a->pHmacSecret = secrets(*k, s);
    if (v >= 5 && o->dwCredLargeBlobOperation) {
        a->dwCredLargeBlobStatus = WEBAUTHN_CRED_LARGE_BLOB_STATUS_SUCCESS;
        if (o->dwCredLargeBlobOperation == WEBAUTHN_CRED_LARGE_BLOB_OPERATION_SET) {
            k->blob.assign((char *)o->pbCredLargeBlob, o->cbCredLargeBlob);
        } else if (k->blob.empty()) {
            a->dwCredLargeBlobStatus = WEBAUTHN_CRED_LARGE_BLOB_STATUS_NOT_FOUND;
        } else {
            a->cbCredLargeBlob = (DWORD)k->blob.size();
            a->pbCredLargeBlob = copy(k->blob);
        }
    }
    if (o->pbU2fAppId) *o->pbU2fAppId = FALSE;
    *out = a;
    return S_OK;
}
