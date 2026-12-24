// Passkeys (compat/passkeys.m): Windows' own dialog for them, webauthn.dll: Windows Hello, security keys, a phone.
// Windows keeps the keys; nothing of them is stored or printed here. The caller waits, so it asks from a thread that
// may. Only Safari itself is let in, for one of its own windows (window.cpp).
#include "host.h"
#include "window.h"
#include <map>
#include <set>
#include <thread>
#include <objbase.h>
#include <webauthn.h>

struct Api {
    DWORD version = 0;
    decltype(&WebAuthNGetApiVersionNumber) number;
    decltype(&WebAuthNIsUserVerifyingPlatformAuthenticatorAvailable) able;
    decltype(&WebAuthNAuthenticatorMakeCredential) make;
    decltype(&WebAuthNAuthenticatorGetAssertion) get;
    decltype(&WebAuthNFreeCredentialAttestation) free_made;
    decltype(&WebAuthNFreeAssertion) free_got;
    decltype(&WebAuthNGetCancellationId) id;
    decltype(&WebAuthNCancelCurrentOperation) cancel;
    decltype(&WebAuthNGetErrorName) error;
};

// version 0: this Windows has none (before 10, 1903)
static const Api &api() {
    static Api a = [] {
        Api a{};
// Only in cidertest.exe, which nobody gets: tests/standin.cpp in the place of Windows. cider.exe has no way to it.
#ifdef CIDER_PASSKEY_STANDIN
        wchar_t file[MAX_PATH];
        GetModuleFileNameW(0, file, MAX_PATH);
        wcscpy(wcsrchr(file, L'\\') + 1, L"standin.dll");
        HMODULE m = LoadLibraryW(file);
#else
        HMODULE m = LoadLibraryExW(L"webauthn.dll", 0, LOAD_LIBRARY_SEARCH_SYSTEM32);
#endif
        if (!m) return a;
        bool all = true;
        auto find = [&](auto &f, const char *name) {
            f = (std::remove_reference_t<decltype(f)>)GetProcAddress(m, name);
            all &= f != nullptr;
        };
        find(a.number, "WebAuthNGetApiVersionNumber");
        find(a.able, "WebAuthNIsUserVerifyingPlatformAuthenticatorAvailable");
        find(a.make, "WebAuthNAuthenticatorMakeCredential");
        find(a.get, "WebAuthNAuthenticatorGetAssertion");
        find(a.free_made, "WebAuthNFreeCredentialAttestation");
        find(a.free_got, "WebAuthNFreeAssertion");
        find(a.id, "WebAuthNGetCancellationId");
        find(a.cancel, "WebAuthNCancelCurrentOperation");
        find(a.error, "WebAuthNGetErrorName");
        if (all) a.version = a.number();
        return a;
    }();
    return a;
}

i64 passkeys_able() {
    auto &a = api();
    BOOL b = FALSE;
    return !a.version ? 0 : i64(a.version) << 1 | (SUCCEEDED(a.able(&b)) && b);
}

// early: ended before they began
static std::mutex lock;
static std::map<i64, GUID> running;
static std::set<i64> early;

void passkey_cancel(i64 number) {
    std::lock_guard g(lock);
    if (!running.count(number)) {
        early.insert(number);
        return;
    }
    // Again until it is over: Windows forgets it when the dialog is only just on its way.
    std::thread([number] {
        for (int i = 0; i < 100; i++) {
            GUID id;
            {
                std::lock_guard g(lock);
                auto r = running.find(number);
                if (r == running.end()) return;
                id = r->second;
            }
            api().cancel(&id);
            Sleep(200);
        }
    }).detach();
}

struct Out { // the answers, one behind the other in the caller's memory
    char *at, *end;
    bool full = false;

    win_bytes put(const void *p, i64 n) {
        if (!p || n <= 0) return {};
        if (n > end - at) {
            full = true;
            return {};
        }
        memcpy(at, p, n);
        win_bytes r{at, n};
        at += n;
        return r;
    }
};

// One it does not know: no limit
static DWORD transports(i64 t, DWORD version) {
    return version < WEBAUTHN_API_VERSION_6 && t & WEBAUTHN_CTAP_TRANSPORT_HYBRID ? 0 : DWORD(t);
}

static WEBAUTHN_HMAC_SECRET_SALT salt(const win_bytes (&s)[2]) {
    return {(DWORD)s[0].size, (PBYTE)s[0].data, (DWORD)s[1].size, (PBYTE)s[1].data};
}

// The passkeys the site names, as Windows wants them
struct Ids {
    std::vector<WEBAUTHN_CREDENTIAL_EX> ids;
    std::vector<WEBAUTHN_CREDENTIAL_EX *> each;
    WEBAUTHN_CREDENTIAL_LIST list;
    std::vector<WEBAUTHN_HMAC_SECRET_SALT> salts;
    std::vector<WEBAUTHN_CRED_WITH_HMAC_SECRET_SALT> salted;

    explicit Ids(const win_passkey &q) : salts(q.id_count) {
        for (i64 i = 0; i < q.id_count; i++) {
            auto &k = q.ids[i];
            ids.push_back({WEBAUTHN_CREDENTIAL_EX_CURRENT_VERSION, (DWORD)k.id.size, (PBYTE)k.id.data,
                           WEBAUTHN_CREDENTIAL_TYPE_PUBLIC_KEY, transports(k.transports, api().version)});
            if (k.salt[0].size) {
                salts[i] = salt(k.salt);
                salted.push_back({(DWORD)k.id.size, (PBYTE)k.id.data, &salts[i]});
            }
        }
        for (auto &i : ids)
            each.push_back(&i);
        list = {(DWORD)each.size(), each.data()};
    }

    Ids(const Ids &) = delete;
};

// The structures have grown with Windows. Each carries the newest number that this Windows knows, and it does not
// look behind the fields of that one.
template <class Options>
static void set_common(Options &o, const DWORD (&versions)[10], const win_passkey &q, GUID &id) {
    o.dwVersion = versions[std::min<DWORD>(api().version, 9)];
    o.dwTimeoutMilliseconds = (DWORD)q.timeout;
    o.pCancellationId = &id;
    o.dwAuthenticatorAttachment = (DWORD)q.attachment;
    o.dwUserVerificationRequirement = (DWORD)q.verification;
}

static const wchar_t *text(const uint16_t *s) { return (const wchar_t *)s; }

// The object that says what made a passkey, with an empty proof, in CBOR: a site that wants none gets none; Windows
// leaves that to the browser.
static std::string without_proof(const BYTE *data, DWORD n) {
    std::string bare("\xa3\x63"
                     "fmt\x64none\x67"
                     "attStmt\xa0\x68"
                     "authData",
                     28);
    bare += n < 256 ? std::string{'\x58', (char)n} : std::string{'\x59', (char)(n >> 8), (char)n};
    return bare.append((char *)data, n);
}

static bool has_prf(const WEBAUTHN_CREDENTIAL_ATTESTATION &r) {
    if (r.dwVersion >= 5) return r.bPrfEnabled;
    for (DWORD i = 0; r.dwVersion >= 2 && i < r.Extensions.cExtensions; i++) {
        if (auto &e = r.Extensions.pExtensions[i];
            e.pwszExtensionIdentifier &&
            !wcscmp(e.pwszExtensionIdentifier, WEBAUTHN_EXTENSIONS_IDENTIFIER_HMAC_SECRET) &&
            e.cbExtension >= sizeof(BOOL) && *(BOOL *)e.pvExtension)
            return true;
    }
    return false;
}

static HRESULT make(HWND owner, win_passkey &q, GUID &id, WEBAUTHN_CLIENT_DATA &client, Ids &ids, Out &out) {
    WEBAUTHN_HMAC_SECRET_SALT everywhere = salt(q.salt);
    static const DWORD versions[] = {0, 3, 3, 4, 5, 5, 6, 7, 8, 9};
    WEBAUTHN_CREDENTIAL_ATTESTATION *r = nullptr;
    WEBAUTHN_AUTHENTICATOR_MAKE_CREDENTIAL_OPTIONS o{};
    WEBAUTHN_RP_ENTITY_INFORMATION site = {WEBAUTHN_RP_ENTITY_INFORMATION_CURRENT_VERSION, text(q.site), text(q.site),
                                           0};
    WEBAUTHN_USER_ENTITY_INFORMATION user = {WEBAUTHN_USER_ENTITY_INFORMATION_CURRENT_VERSION,
                                             (DWORD)q.user.size,
                                             (PBYTE)q.user.data,
                                             text(q.name),
                                             0,
                                             text(q.display)};
    std::vector<WEBAUTHN_COSE_CREDENTIAL_PARAMETER> kinds;
    for (i64 i = 0; i < q.algorithm_count; i++) {
        kinds.push_back(
            {WEBAUTHN_COSE_CREDENTIAL_PARAMETER_CURRENT_VERSION, WEBAUTHN_CREDENTIAL_TYPE_PUBLIC_KEY, q.algorithms[i]});
    }
    WEBAUTHN_COSE_CREDENTIAL_PARAMETERS algorithms = {(DWORD)kinds.size(), kinds.data()};
    BOOL yes = TRUE;
    WEBAUTHN_EXTENSION secret = {WEBAUTHN_EXTENSIONS_IDENTIFIER_HMAC_SECRET, sizeof yes, &yes};
    set_common(o, versions, q, id);
    if (!ids.each.empty()) o.pExcludeCredentialList = &ids.list;
    o.bRequireResidentKey = !!(q.flags & PASSKEY_RESIDENT);
    o.bPreferResidentKey = !!(q.flags & PASSKEY_PREFER_RESIDENT);
    o.bBrowserInPrivateMode = !!(q.flags & PASSKEY_PRIVATE);
    o.dwAttestationConveyancePreference = (DWORD)q.attestation;
    if (q.flags & PASSKEY_ENTERPRISE) o.dwEnterpriseAttestation = WEBAUTHN_ENTERPRISE_ATTESTATION_VENDOR_FACILITATED;
    if (api().version >= WEBAUTHN_API_VERSION_5)
        o.dwLargeBlobSupport = (DWORD)q.blob;
    else if (q.blob == WEBAUTHN_LARGE_BLOB_SUPPORT_REQUIRED)
        return NTE_NOT_SUPPORTED;
    if (q.flags & PASSKEY_PRF) {
        if (api().version < WEBAUTHN_API_VERSION_6) o.Extensions = {1, &secret};
        o.bEnablePrf = TRUE;
        if (everywhere.cbFirst) o.pPRFGlobalEval = &everywhere;
    }
    HRESULT hr = api().make(owner, &site, &user, &algorithms, &client, &o, &r);
    if (FAILED(hr) || !r) return FAILED(hr) ? hr : E_FAIL;
    q.answer = {};
    q.answer.id = out.put(r->pbCredentialId, r->cbCredentialId);
    q.answer.transports = q.answer.used = r->dwVersion >= 3 ? r->dwUsedTransport : 0;
    if (q.attestation == WEBAUTHN_ATTESTATION_CONVEYANCE_PREFERENCE_NONE && r->pbAuthenticatorData &&
        r->cbAuthenticatorData < 65536) {
        std::string bare = without_proof(r->pbAuthenticatorData, r->cbAuthenticatorData);
        q.answer.data = out.put(bare.data(), bare.size());
    } else {
        q.answer.data = out.put(r->pbAttestationObject, r->cbAttestationObject);
    }
    if (r->dwVersion >= 4 && r->bLargeBlobSupported) q.answer.flags |= PASSKEY_HAS_BLOB;
    if (has_prf(*r)) q.answer.flags |= PASSKEY_HAS_PRF;
    if (r->dwVersion >= 7 && r->pHmacSecret) {
        q.answer.secret[0] = out.put(r->pHmacSecret->pbFirst, r->pHmacSecret->cbFirst);
        q.answer.secret[1] = out.put(r->pHmacSecret->pbSecond, r->pHmacSecret->cbSecond);
    }
    if (r->dwVersion >= 8 && r->dwTransports) q.answer.transports = r->dwTransports;
    api().free_made(r);
    return S_OK;
}

static HRESULT get(HWND owner, win_passkey &q, GUID &id, WEBAUTHN_CLIENT_DATA &client, Ids &ids, Out &out) {
    WEBAUTHN_HMAC_SECRET_SALT everywhere = salt(q.salt);
    static const DWORD versions[] = {0, 4, 4, 5, 6, 6, 6, 7, 8, 9};
    WEBAUTHN_ASSERTION *r = nullptr;
    WEBAUTHN_AUTHENTICATOR_GET_ASSERTION_OPTIONS o{};
    BOOL old_name = FALSE;
    WEBAUTHN_HMAC_SECRET_SALT_VALUES secrets = {everywhere.cbFirst ? &everywhere : nullptr, (DWORD)ids.salted.size(),
                                                ids.salted.data()};
    set_common(o, versions, q, id);
    if (!ids.each.empty()) o.pAllowCredentialList = &ids.list;
    if (q.appid) {
        o.pwszU2fAppId = text(q.appid);
        o.pbU2fAppId = &old_name;
    }
    o.bBrowserInPrivateMode = !!(q.flags & PASSKEY_PRIVATE);
    if (secrets.pGlobalHmacSalt || !ids.salted.empty()) o.pHmacSecretSaltValues = &secrets;
    if (api().version >= WEBAUTHN_API_VERSION_5 && q.blob) {
        o.dwCredLargeBlobOperation = (DWORD)q.blob;
        if (q.blob == WEBAUTHN_CRED_LARGE_BLOB_OPERATION_SET) {
            o.cbCredLargeBlob = (DWORD)q.blob_data.size;
            o.pbCredLargeBlob = (PBYTE)q.blob_data.data;
        }
    }
    HRESULT hr = api().get(owner, text(q.site), &client, &o, &r);
    if (FAILED(hr) || !r) return FAILED(hr) ? hr : E_FAIL;
    q.answer = {};
    q.answer.id = out.put(r->Credential.pbId, r->Credential.cbId);
    q.answer.data = out.put(r->pbAuthenticatorData, r->cbAuthenticatorData);
    q.answer.signature = out.put(r->pbSignature, r->cbSignature);
    q.answer.user = out.put(r->pbUserId, r->cbUserId);
    if (old_name) q.answer.flags |= PASSKEY_OLD_NAME;
    if (r->dwVersion >= 4) q.answer.used = q.answer.transports = r->dwUsedTransport;
    if (r->dwVersion >= 2 && r->dwCredLargeBlobStatus == WEBAUTHN_CRED_LARGE_BLOB_STATUS_SUCCESS) {
        q.answer.flags |= PASSKEY_HAS_BLOB;
        if (q.blob == WEBAUTHN_CRED_LARGE_BLOB_OPERATION_GET)
            q.answer.blob = out.put(r->pbCredLargeBlob, r->cbCredLargeBlob);
    }
    if (r->dwVersion >= 3 && r->pHmacSecret) {
        q.answer.secret[0] = out.put(r->pHmacSecret->pbFirst, r->pHmacSecret->cbFirst);
        q.answer.secret[1] = out.put(r->pHmacSecret->pbSecond, r->pHmacSecret->cbSecond);
    }
    api().free_got(r);
    return S_OK;
}

static HRESULT ask(HWND owner, win_passkey &q, GUID &id) {
    Out out{(char *)q.out, (char *)q.out + q.room};
    WEBAUTHN_CLIENT_DATA client = {WEBAUTHN_CLIENT_DATA_CURRENT_VERSION, (DWORD)q.client.size, (PBYTE)q.client.data,
                                   WEBAUTHN_HASH_ALGORITHM_SHA_256};
    Ids ids(q);
    HRESULT hr = (q.flags & PASSKEY_CREATE ? make : get)(owner, q, id, client, ids, out);
    return SUCCEEDED(hr) && out.full ? E_OUTOFMEMORY : hr;
}

i64 passkey(HWND owner, i64 number, win_passkey &q, bool background) {
#ifndef CIDER_PASSKEY_STANDIN
    // A test never asks the user for a finger
    if (background) {
        fprintf(stderr, "cider: would show Windows' dialog for a passkey\n");
        std::lock_guard g(lock);
        early.erase(number);
        return PASSKEY_NO;
    }
#endif
    auto &a = api();
    GUID id{};
    if (!a.version) return PASSKEY_UNSUPPORTED;
    if (FAILED(a.id(&id))) return PASSKEY_FAILED;
    {
        std::lock_guard g(lock);
        if (early.erase(number)) return PASSKEY_NO;
        running[number] = id;
    }
    // Windows' part gets an ordinary Windows thread
    HRESULT hr = E_FAIL;
    std::thread([&] {
        bool com = SUCCEEDED(CoInitializeEx(0, COINIT_MULTITHREADED));
        hr = ask(owner, q, id);
        if (com) CoUninitialize();
    }).join();
    {
        std::lock_guard g(lock);
        running.erase(number);
        early.erase(number);
    }
    if (SUCCEEDED(hr)) return PASSKEY_DONE;
    std::wstring e = a.error(hr);
    fprintf(stderr, "cider: passkey: Windows says %08x, %s\n", (u32)hr, wide_to_utf8(e).c_str());
    return e == L"NotAllowedError"     ? PASSKEY_NO
           : e == L"InvalidStateError" ? PASSKEY_EXISTS
           : e == L"ConstraintError"   ? PASSKEY_CONSTRAINT
           : e == L"NotSupportedError" ? PASSKEY_UNSUPPORTED
                                       : PASSKEY_FAILED;
}
