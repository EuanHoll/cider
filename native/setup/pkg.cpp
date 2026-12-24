// Apple's installer package: a xar archive whose table of contents holds a checksum of every file, and whose
// signature covers the table. Accepted is only what Apple's own "Software Update" certificate signed, up to Apple's
// root certificate, which is named here by its hash.
#include "read.h"
#include <bcrypt.h>
#include <wincrypt.h>
#pragma comment(lib, "bcrypt")
#pragma comment(lib, "crypt32")

// Apple Root CA, https://www.apple.com/certificateauthority/ (valid until 2035)
static const char *APPLE_ROOT = "b0b1730ecbc7ff4505142c49f1295e6eda6bcaed7e2c68c5be91b5a11001f024",
                  *SOFTWARE_UPDATE = "1.2.840.113635.100.4.1";

struct Digest {
    BCRYPT_ALG_HANDLE a = 0;
    BCRYPT_HASH_HANDLE h = 0;
    Bytes out;

    explicit Digest(const wchar_t *name) {
        DWORD n, got;
        if (BCryptOpenAlgorithmProvider(&a, name, 0, 0) ||
            BCryptGetProperty(a, BCRYPT_HASH_LENGTH, (PUCHAR)&n, sizeof n, &got, 0) ||
            BCryptCreateHash(a, &h, 0, 0, 0, 0, 0))
            throw Error{Error::Other, L"Windows cannot compute checksums."};
        out.resize(n);
    }

    ~Digest() {
        if (h) BCryptDestroyHash(h);
        if (a) BCryptCloseAlgorithmProvider(a, 0);
    }

    void add(const u8 *p, size_t n) { BCryptHashData(h, (PUCHAR)p, (ULONG)n, 0); }

    Bytes end() {
        BCryptFinishHash(h, out.data(), (ULONG)out.size(), 0);
        return out;
    }
};

Bytes digest(const wchar_t *algorithm, View v) {
    Digest d(algorithm);
    d.add(v.p, v.n);
    return d.end();
}

static std::string hex(const Bytes &b) {
    std::string s;
    char t[3];
    for (u8 c : b) {
        snprintf(t, 3, "%02x", c);
        s += t;
    }
    return s;
}

static const wchar_t *algorithm(const std::string &style) {
    if (style == "sha1") return BCRYPT_SHA1_ALGORITHM;
    if (style == "sha256") return BCRYPT_SHA256_ALGORITHM;
    if (style == "sha512") return BCRYPT_SHA512_ALGORITHM;
    damaged("a checksum of an unknown kind");
}

static u64 number(const Xml *x) {
    if (!x || x->text.empty() || x->text.size() > 15 || x->text.find_first_not_of("0123456789") != x->text.npos)
        damaged("a number in the package");
    return _strtoui64(x->text.c_str(), 0, 10);
}

struct Cert {
    PCCERT_CONTEXT c = 0;

    Cert(PCCERT_CONTEXT c = 0) : c(c) {}

    Cert(const Cert &o) : c(CertDuplicateCertificateContext(o.c)) {}

    Cert &operator=(Cert o) {
        std::swap(c, o.c);
        return *this;
    }

    ~Cert() {
        if (c) CertFreeCertificateContext(c);
    }
};

// Is it the certificate of an authority?
static bool may_sign(PCCERT_CONTEXT c) {
    auto e = CertFindExtension(szOID_BASIC_CONSTRAINTS2, c->pCertInfo->cExtension, c->pCertInfo->rgExtension);
    CERT_BASIC_CONSTRAINTS2_INFO i{};
    DWORD n = sizeof i;
    return e &&
           CryptDecodeObject(X509_ASN_ENCODING, X509_BASIC_CONSTRAINTS2, e->Value.pbData, e->Value.cbData, 0, &i, &n) &&
           i.fCA;
}

static bool is_for(PCCERT_CONTEXT c, const char *purpose) {
    DWORD n = 0;
    if (!CertGetEnhancedKeyUsage(c, CERT_FIND_EXT_ONLY_ENHKEY_USAGE_FLAG, 0, &n)) return false;
    Bytes b(n);
    auto u = (CERT_ENHKEY_USAGE *)b.data();
    if (!CertGetEnhancedKeyUsage(c, CERT_FIND_EXT_ONLY_ENHKEY_USAGE_FLAG, u, &n)) return false;
    for (DWORD i = 0; i < u->cUsageIdentifier; i++)
        if (!strcmp(u->rgpszUsageIdentifier[i], purpose)) return true;
    return false;
}

static void check_signature(const Xml &toc, Source &s, u64 heap, const Bytes &sum) {
    auto no = [](const wchar_t *why) {
        throw Error{Error::Damaged, std::wstring(L"This package is not as Apple signed it (") + why +
                                        L"). Cider does not use it. Download it again from Apple."};
    };
    const Xml *sig = nullptr;
    for (auto &c : toc.children)
        if (c.name == "x-signature" || (c.name == "signature" && !sig)) sig = &c;
    if (!sig) no(L"it has no signature");
    if (sig->attributes.count("style") == 0 || sig->attributes.at("style") != "CMS")
        no(L"an unknown kind of signature");
    u64 size = number(sig->child("size"));
    if (size < 16 || size > 1 << 20) no(L"its signature has an impossible size");
    Bytes b = s.bytes(heap + number(sig->child("offset")), (size_t)size);
    // The rest is padding
    size_t used = b[1] < 128     ? 2 + b[1]
                  : b[1] == 0x82 ? 4 + be16(&b[2])
                  : b[1] == 0x83 ? 5 + (b[2] << 16 | be16(&b[3]))
                                 : 0;
    if (b[0] != 0x30 || !used || used > b.size()) no(L"its signature cannot be read");
    CRYPT_VERIFY_MESSAGE_PARA v{sizeof v};
    v.dwMsgAndCertEncodingType = X509_ASN_ENCODING | PKCS_7_ASN_ENCODING;
    const BYTE *what[] = {sum.data()};
    DWORD n[] = {(DWORD)sum.size()};
    Cert leaf;
    std::vector<Cert> all;
    if (auto k = sig->child("KeyInfo")) {
        if (auto d = k->child("X509Data")) {
            for (auto &c : d->children) {
                if (c.name == "X509Certificate" && all.size() < 10) {
                    Bytes x = base64(c.text);
                    if (auto p = CertCreateCertificateContext(X509_ASN_ENCODING, x.data(), (DWORD)x.size()))
                        all.push_back(p);
                }
            }
        }
    }
    // It is named by its issuer and number, or by its key
    v.pfnGetSignerCertificate = [](void *a, DWORD, PCERT_INFO id, HCERTSTORE) -> PCCERT_CONTEXT {
        HCERTSTORE s = CertOpenStore(CERT_STORE_PROV_MEMORY, 0, 0, 0, 0);
        for (auto &c : *(std::vector<Cert> *)a)
            CertAddCertificateContextToStore(s, c.c, CERT_STORE_ADD_ALWAYS, 0);
        auto found = CertGetSubjectCertificateFromStore(s, X509_ASN_ENCODING | PKCS_7_ASN_ENCODING, id);
        CertCloseStore(s, 0);
        return found;
    };
    v.pvGetArg = &all;
    if (!CryptVerifyDetachedMessageSignature(&v, 0, b.data(), (DWORD)used, 1, what, n, &leaf.c))
        no(L"its signature does not fit its content");
    if (!is_for(leaf.c, SOFTWARE_UPDATE)) no(L"it was signed by somebody else");
    for (int depth = 0; depth < 5; depth++) { // up to the root
        if (hex(digest(BCRYPT_SHA256_ALGORITHM, View(leaf.c->pbCertEncoded, leaf.c->cbCertEncoded))) == APPLE_ROOT)
            return;
        Cert next;
        for (auto &c : all) {
            if (CertCompareCertificateName(X509_ASN_ENCODING, &leaf.c->pCertInfo->Issuer, &c.c->pCertInfo->Subject) &&
                may_sign(c.c) &&
                CryptVerifyCertificateSignatureEx(0, X509_ASN_ENCODING, CRYPT_VERIFY_CERT_SIGN_SUBJECT_CERT,
                                                  (void *)leaf.c, CRYPT_VERIFY_CERT_SIGN_ISSUER_CERT, (void *)c.c, 0,
                                                  0))
                next = c;
        }
        if (!next.c) break;
        leaf = next;
    }
    no(L"its certificate does not come from Apple");
}

Package::Package(SourceP s, bool need_signature) : file(s) {
    Bytes h = s->bytes(0, 28);
    u64 packed = be64(&h[8]), size = be64(&h[16]);
    u16 head = be16(&h[4]);
    if (be32(&h[0]) != 'xar!' || head < 28 || packed > 32 << 20 || size > 64 << 20) damaged("the package's head");
    Bytes z = s->bytes(head, (size_t)packed);
    heap = head + packed;
    Xml x = parse_xml(inflate_all(z, (size_t)size));
    const Xml *toc = x.child("toc"), *sum = toc ? toc->child("checksum") : nullptr;
    if (!sum || !sum->attributes.count("style")) damaged("the package's table of contents");
    Bytes own = digest(algorithm(sum->attributes.at("style")), z);
    if (number(sum->child("size")) != own.size() || s->bytes(heap + number(sum->child("offset")), own.size()) != own)
        damaged("the package's table of contents has a wrong checksum");
    if (need_signature) check_signature(*toc, *s, heap, own);
    std::function<void(const Xml &, const std::string &)> walk = [&](const Xml &d, const std::string &path) {
        for (auto &f : d.children) {
            if (f.name != "file") continue;
            auto n = f.child("name");
            if (!n) damaged("a file without a name in the package");
            std::string p = path + n->text;
            if (auto a = f.child("data")) {
                Item i{number(a->child("offset")), number(a->child("length")), number(a->child("size"))};
                auto e = a->child("encoding"), c = a->child("archived-checksum");
                if (!c || !c->attributes.count("style")) damaged("a file without a checksum in the package");
                i.style = c->attributes.at("style");
                i.sum = c->text;
                i.packed = e && e->attributes.count("style") && e->attributes.at("style") == "application/x-gzip";
                items[p] = i;
            }
            walk(f, p + "/");
        }
    };
    walk(*toc, "");
}

Bytes Package::get(const std::string &name) {
    auto i = items.find(name);
    if (i == items.end()) return {};
    auto &f = i->second;
    if (f.size > 16 << 20 || f.length > 16 << 20) damaged("a file in the package");
    Bytes b = file->bytes(heap + f.offset, (size_t)f.size);
    if (hex(digest(algorithm(f.style), b)) != f.sum) damaged("a file in the package has a wrong checksum");
    return f.packed ? inflate_all(b, (size_t)f.length) : b;
}

StreamP Package::open(const std::string &name, const std::function<void(double)> &progress) {
    auto i = items.find(name);
    if (i == items.end() || i->second.packed || !i->second.size)
        throw Error{Error::Wrong, L"This package has no Safari in it."};
    auto &f = i->second;
    auto s = pieces(file, {{0, heap + f.offset, f.size}}, f.size);
    Digest d(algorithm(f.style));
    for (u64 at = 0; at < f.size;) {
        size_t n = (size_t)std::min<u64>(4 << 20, f.size - at);
        Bytes b = s->bytes(at, n);
        d.add(b.data(), n);
        at += n;
        progress((double)at / f.size);
    }
    if (hex(d.end()) != f.sum) damaged("the package has a wrong checksum");
    return unpack(s);
}
