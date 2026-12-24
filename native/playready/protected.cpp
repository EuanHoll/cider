// See protected.h.
#include "protected.h"
#include <initguid.h>
#include <propkeydef.h>
#include <propvarutil.h>
#include <roapi.h>
#include <audiosessiontypes.h>
#include <windows.media.protection.h>
#include <wrl/wrappers/corewrappers.h>
#pragma comment(lib, "mfplat")
#pragma comment(lib, "mfuuid")
#pragma comment(lib, "ole32")
#pragma comment(lib, "oleaut32")
#pragma comment(lib, "propsys")
#pragma comment(lib, "d3d11")
#pragma comment(lib, "runtimeobject")
using namespace Microsoft::WRL;
using namespace ABI::Windows::Media::Protection;
namespace col = ABI::Windows::Foundation::Collections;
#define TRY(e)                     \
    do {                           \
        HRESULT r_ = (e);          \
        if (FAILED(r_)) return r_; \
    } while (0)
#define STEP(e)    \
    do {           \
        step = #e; \
        TRY(e);    \
    } while (0)

// Windows' name for "for which site"; not in the header files, the same value in Firefox and Chromium.
DEFINE_PROPERTYKEY(CDM_ORIGIN, 0x1218a3e2, 0xcfb0, 0x4c98, 0x90, 0xe5, 0x5f, 0x58, 0x18, 0xd4, 0xb6, 0x7e,
                   PID_FIRST_USABLE);

namespace film {
namespace {
// PlayReady asks for its parts by name; the protected process only makes objects by class id. This passes one on as
// the other.
struct Host : RuntimeClass<RuntimeClassFlags<ClassicCom>, IMFPMPHostApp, FtmBase> {
    ComPtr<IMFPMPHost> host;

    IFACEMETHODIMP LockProcess() override { return host->LockProcess(); }

    IFACEMETHODIMP UnlockProcess() override { return host->UnlockProcess(); }

    IFACEMETHODIMP ActivateClassById(LPCWSTR id, IStream *stream, REFIID iid, void **out) override {
        ComPtr<IMFAttributes> a;
        ComPtr<IStream> s;
        ComPtr<IMFActivate> activate;
        TRY(MFCreateAttributes(&a, 2));
        TRY(a->SetString(MF_ENCRYPTEDMEDIAEXTENSIONS_ACTIVATABLE_CLASS_ID, id));
        if (stream) {
            STATSTG st;
            TRY(stream->Stat(&st, STATFLAG_NONAME));
            if (st.cbSize.HighPart) return E_INVALIDARG;
            Bytes b(st.cbSize.LowPart);
            ULONG n = 0;
            if (!b.empty()) {
                TRY(stream->Read(b.data(), (ULONG)b.size(), &n));
                TRY(a->SetBlob(OBJECT_STREAM, b.data(), n));
            }
        }
        TRY(CreateStreamOnHGlobal(nullptr, TRUE, &s));
        TRY(MFSerializeAttributesToStream(a.Get(), 0, s.Get()));
        TRY(s->Seek({}, STREAM_SEEK_SET, nullptr));
        TRY(host->CreateObjectByCLSID(MF_ENCRYPTEDMEDIAEXTENSIONS_ACTIVATE, s.Get(), IID_PPV_ARGS(&activate)));
        return activate->ActivateObject(iid, out);
    }

    static constexpr GUID OBJECT_STREAM = {
        0x3e73735c, 0xe6c0, 0x481d, {0x82, 0x60, 0xee, 0x5d, 0xb1, 0x34, 0x3b, 0x5f}};
};

struct Calls : RuntimeClass<RuntimeClassFlags<ClassicCom>, IMFContentDecryptionModuleSessionCallbacks, FtmBase> {
    Session *owner;
    std::mutex lock;

    IFACEMETHODIMP KeyMessage(MF_MEDIAKEYSESSION_MESSAGETYPE kind, const BYTE *p, DWORD n, LPCWSTR url) override {
        std::lock_guard<std::mutex> l(lock);
        if (owner && owner->on_message) owner->on_message(kind, Bytes(p, p + n), url ? url : L"");
        return S_OK;
    }

    IFACEMETHODIMP KeyStatusChanged() override {
        std::lock_guard<std::mutex> l(lock);
        MFMediaKeyStatus *s = nullptr;
        UINT n = 0;
        std::vector<std::pair<GUID, int>> keys;
        if (owner && owner->session && SUCCEEDED(owner->session->GetKeyStatuses(&s, &n))) {
            for (UINT i = 0; i < n; i++) {
                if (s[i].cbKeyId == sizeof(GUID)) keys.push_back({*(GUID *)s[i].pbKeyId, s[i].eMediaKeyStatus});
                CoTaskMemFree(s[i].pbKeyId);
            }
            CoTaskMemFree(s);
            if (owner->on_keys) owner->on_keys(keys);
        }
        return S_OK;
    }
};

// ---- the film's pieces, for Windows' player ----
struct Source;
const DWORD EMPTY = 16; // an empty film has its own guards, so that its end does not touch the real one's

struct Stream : RuntimeClass<RuntimeClassFlags<ClassicCom>, IMFMediaStream, IMFMediaEventGenerator, FtmBase> {
    std::shared_ptr<Track> track;
    DWORD id = 0;
    ComPtr<IMFStreamDescriptor> about;
    ComPtr<IMFMediaEventQueue> events;
    Source *source = nullptr;
    std::mutex lock;
    bool selected = false, going = false, ended = false;
    std::queue<ComPtr<IUnknown>> asked;

    HRESULT make(std::shared_ptr<Track> t, DWORD n, Source *s) {
        track = t;
        id = n;
        source = s;
        TRY(MFCreateEventQueue(&events));
        IMFMediaType *types[] = {t->type.Get()};
        TRY(MFCreateStreamDescriptor(n, 1, types, &about));
        ComPtr<IMFMediaTypeHandler> h;
        TRY(about->GetMediaTypeHandler(&h));
        TRY(h->SetCurrentMediaType(types[0]));
        return t->encrypted ? about->SetUINT32(MF_SD_PROTECTED, 1) : S_OK;
    }

    void seek(LONGLONG t) {
        {
            std::lock_guard<std::mutex> l(lock);
            ended = false;
        }
        track->seek(t);
    }

    void give();
    IFACEMETHODIMP GetMediaSource(IMFMediaSource **out) override;

    IFACEMETHODIMP GetStreamDescriptor(IMFStreamDescriptor **out) override { return about.CopyTo(out); }

    IFACEMETHODIMP RequestSample(IUnknown *token) override {
        if (!source) return MF_E_SHUTDOWN;
        {
            std::lock_guard<std::mutex> l(lock);
            asked.push(token);
        }
        give();
        return S_OK;
    }

    IFACEMETHODIMP GetEvent(DWORD f, IMFMediaEvent **e) override { return events->GetEvent(f, e); }

    IFACEMETHODIMP BeginGetEvent(IMFAsyncCallback *c, IUnknown *s) override { return events->BeginGetEvent(c, s); }

    IFACEMETHODIMP EndGetEvent(IMFAsyncResult *r, IMFMediaEvent **e) override { return events->EndGetEvent(r, e); }

    IFACEMETHODIMP QueueEvent(MediaEventType t, REFGUID g, HRESULT h, const PROPVARIANT *v) override {
        return events->QueueEventParamVar(t, g, h, v);
    }
};

HRESULT wrap(const Sample &s, IUnknown *token, IMFSample **out) {
    ComPtr<IMFSample> o;
    ComPtr<IMFMediaBuffer> b;
    BYTE *p;
    TRY(MFCreateSample(&o));
    TRY(MFCreateMemoryBuffer((DWORD)s.data.size(), &b));
    TRY(b->Lock(&p, 0, 0));
    memcpy(p, s.data.data(), s.data.size());
    b->Unlock();
    b->SetCurrentLength((DWORD)s.data.size());
    TRY(o->AddBuffer(b.Get()));
    o->SetSampleTime(s.time);
    o->SetSampleDuration(s.duration);
    if (s.key) o->SetUINT32(MFSampleExtension_CleanPoint, 1);
    if (s.encrypted) {
        TRY(o->SetUINT32(MFSampleExtension_Encryption_ProtectionScheme,
                         s.cbc ? MF_SAMPLE_ENCRYPTION_PROTECTION_SCHEME_AES_CBC
                               : MF_SAMPLE_ENCRYPTION_PROTECTION_SCHEME_AES_CTR));
        if (s.cbc && s.crypt && s.skip) {
            TRY(o->SetUINT32(MFSampleExtension_Encryption_CryptByteBlock, s.crypt));
            TRY(o->SetUINT32(MFSampleExtension_Encryption_SkipByteBlock, s.skip));
        }
        TRY(o->SetGUID(MFSampleExtension_Content_KeyID, s.kid));
        TRY(o->SetBlob(MFSampleExtension_Encryption_SampleID, s.iv.data(), (UINT32)s.iv.size()));
        if (!s.parts.empty()) {
            TRY(o->SetBlob(MFSampleExtension_Encryption_SubSample_Mapping, (const UINT8 *)s.parts.data(),
                           (UINT32)(s.parts.size() * 8)));
        }
    }
    if (token) TRY(o->SetUnknown(MFSampleExtension_Token, token));
    *out = o.Detach();
    return S_OK;
}

struct Source : RuntimeClass<RuntimeClassFlags<ClassicCom>, IMFMediaSource, IMFMediaEventGenerator, IMFTrustedInput,
                             IMFGetService, IMFRateSupport, IMFRateControl, FtmBase> {
    std::vector<ComPtr<Stream>> streams;
    ComPtr<IMFMediaEventQueue> events;
    Cdm *cdm = nullptr;
    float speed = 1;
    DWORD first = 0;
    std::mutex lock;
    std::function<void(const char *)> say;

    void tell(const char *what) {
        if (say) say(what);
    }

    enum { NEW, STARTED, PAUSED, STOPPED, SHUT } state = NEW;

    HRESULT make(const std::vector<std::shared_ptr<Track>> &tracks, Cdm *c) {
        cdm = c;
        TRY(MFCreateEventQueue(&events));
        for (auto &t : tracks) {
            auto s = Make<Stream>();
            TRY(s->make(t, (DWORD)streams.size(), this));
            streams.push_back(s);
        }
        return S_OK;
    }

    void ended() {
        for (auto &s : streams)
            if (s->selected && !s->ended) return;
        events->QueueEventParamVar(MEEndOfPresentation, GUID_NULL, S_OK, nullptr);
    }

    IFACEMETHODIMP GetCharacteristics(DWORD *c) override {
        if (state == SHUT) return MF_E_SHUTDOWN;
        *c = MFMEDIASOURCE_CAN_SEEK | MFMEDIASOURCE_CAN_PAUSE;
        return S_OK;
    }

    IFACEMETHODIMP CreatePresentationDescriptor(IMFPresentationDescriptor **out) override {
        if (state == SHUT) return MF_E_SHUTDOWN;
        tell("what is in it");
        std::vector<IMFStreamDescriptor *> d;
        for (auto &s : streams)
            d.push_back(s->about.Get());
        ComPtr<IMFPresentationDescriptor> p;
        TRY(MFCreatePresentationDescriptor((DWORD)d.size(), d.data(), &p));
        for (DWORD i = 0; i < d.size(); i++)
            TRY(p->SelectStream(i));
        // Safari knows how long it is; with none given the player cannot jump
        p->SetUINT64(MF_PD_DURATION, 100 * 3600 * 10000000ull);
        *out = p.Detach();
        return S_OK;
    }

    IFACEMETHODIMP Start(IMFPresentationDescriptor *p, const GUID *, const PROPVARIANT *from) override {
        if (state == SHUT) return MF_E_SHUTDOWN;
        tell("start");
        bool jump = (state == STARTED || state == PAUSED) && from->vt == VT_I8;
        DWORD n = 0;
        TRY(p->GetStreamDescriptorCount(&n));
        std::vector<Stream *> on;
        for (DWORD i = 0; i < n; i++) {
            ComPtr<IMFStreamDescriptor> d;
            BOOL sel;
            DWORD id;
            TRY(p->GetStreamDescriptorByIndex(i, &sel, &d));
            TRY(d->GetStreamIdentifier(&id));
            if (id >= streams.size()) continue;
            Stream *s = streams[id].Get();
            bool before = s->selected;
            s->selected = sel;
            if (!sel) continue;
            if (from->vt == VT_I8) s->seek(from->hVal.QuadPart);
            TRY(events->QueueEventParamUnk(before ? MEUpdatedStream : MENewStream, GUID_NULL, S_OK,
                                           static_cast<IMFMediaStream *>(s)));
            on.push_back(s);
        }
        TRY(events->QueueEventParamVar(jump ? MESourceSeeked : MESourceStarted, GUID_NULL, S_OK, from));
        state = STARTED;
        for (Stream *s : on) {
            s->going = true;
            s->events->QueueEventParamVar(jump ? MEStreamSeeked : MEStreamStarted, GUID_NULL, S_OK, from);
            s->give();
        }
        return S_OK;
    }

    HRESULT rest(MediaEventType self, MediaEventType each) {
        TRY(events->QueueEventParamVar(self, GUID_NULL, S_OK, nullptr));
        for (auto &s : streams) {
            if (s->selected) {
                s->going = false;
                s->events->QueueEventParamVar(each, GUID_NULL, S_OK, nullptr);
            }
        }
        return S_OK;
    }

    IFACEMETHODIMP Stop() override {
        if (state == SHUT) return MF_E_SHUTDOWN;
        state = STOPPED;
        for (auto &s : streams) {
            std::lock_guard<std::mutex> l(s->lock);
            s->asked = {};
        }
        return rest(MESourceStopped, MEStreamStopped);
    }

    IFACEMETHODIMP Pause() override {
        if (state != STARTED) return state == SHUT ? MF_E_SHUTDOWN : MF_E_INVALID_STATE_TRANSITION;
        state = PAUSED;
        return rest(MESourcePaused, MEStreamPaused);
    }

    IFACEMETHODIMP Shutdown() override {
        state = SHUT;
        for (auto &s : streams) {
            s->source = nullptr;
            s->events->Shutdown();
        }
        events->Shutdown();
        return S_OK;
    }

    IFACEMETHODIMP GetEvent(DWORD f, IMFMediaEvent **e) override { return events->GetEvent(f, e); }

    IFACEMETHODIMP BeginGetEvent(IMFAsyncCallback *c, IUnknown *s) override { return events->BeginGetEvent(c, s); }

    IFACEMETHODIMP EndGetEvent(IMFAsyncResult *r, IMFMediaEvent **e) override { return events->EndGetEvent(r, e); }

    IFACEMETHODIMP QueueEvent(MediaEventType t, REFGUID g, HRESULT h, const PROPVARIANT *v) override {
        return events->QueueEventParamVar(t, g, h, v);
    }

    IFACEMETHODIMP GetInputTrustAuthority(DWORD id, REFIID iid, IUnknown **out) override {
        if (state == SHUT) return MF_E_SHUTDOWN;
        if (id >= streams.size()) return E_INVALIDARG;
        tell("trust");
        return cdm && streams[id]->track->encrypted ? cdm->trust(first + id, iid, out) : MF_E_NOT_PROTECTED;
    }

    IFACEMETHODIMP GetService(REFGUID g, REFIID iid, LPVOID *out) override {
        return g == MF_RATE_CONTROL_SERVICE ? QueryInterface(iid, out) : MF_E_UNSUPPORTED_SERVICE;
    }

    IFACEMETHODIMP GetSlowestRate(MFRATE_DIRECTION d, BOOL, float *r) override {
        *r = 0;
        return d == MFRATE_REVERSE ? MF_E_REVERSE_UNSUPPORTED : S_OK;
    }

    IFACEMETHODIMP GetFastestRate(MFRATE_DIRECTION d, BOOL, float *r) override {
        *r = 8;
        return d == MFRATE_REVERSE ? MF_E_REVERSE_UNSUPPORTED : S_OK;
    }

    IFACEMETHODIMP IsRateSupported(BOOL thin, float r, float *near_) override {
        if (near_) *near_ = r;
        return thin    ? MF_E_THINNING_UNSUPPORTED
               : r < 0 ? MF_E_REVERSE_UNSUPPORTED
               : r > 8 ? MF_E_UNSUPPORTED_RATE
                       : S_OK;
    }

    IFACEMETHODIMP SetRate(BOOL thin, float r) override {
        TRY(IsRateSupported(thin, r, nullptr));
        speed = r;
        PROPVARIANT v;
        v.vt = VT_R4;
        v.fltVal = r;
        return events->QueueEventParamVar(MESourceRateChanged, GUID_NULL, S_OK, &v);
    }

    IFACEMETHODIMP GetRate(BOOL *thin, float *r) override {
        if (thin) *thin = FALSE;
        *r = speed;
        return S_OK;
    }
};

HRESULT Stream::GetMediaSource(IMFMediaSource **out) {
    if (!source) return MF_E_SHUTDOWN;
    *out = source;
    source->AddRef();
    return S_OK;
}

void Stream::give() {
    bool last = false;
    {
        std::lock_guard<std::mutex> l(lock);
        while (going && !ended && !asked.empty()) {
            Sample next;
            {
                std::lock_guard<std::mutex> t(track->lock);
                if (track->over) {
                    ended = last = true;
                } else if (GUID kid; track->held || track->stops(kid)) {
                    break;
                } else if (track->samples.empty()) {
                    if (track->complete) ended = last = true;
                } else {
                    next = track->samples.front();
                    track->past.push_back(std::move(track->samples.front()));
                    track->samples.pop_front();
                    track->used = true;
                    while (track->past.front().time < next.time - 80000000)
                        track->past.pop_front();
                }
            }
            if (last) events->QueueEventParamVar(MEEndOfStream, GUID_NULL, S_OK, nullptr);
            if (next.data.empty()) break;
            ComPtr<IMFSample> s;
            HRESULT r = wrap(next, asked.front().Get(), &s);
            if (FAILED(r)) {
                events->QueueEventParamVar(MEError, GUID_NULL, r, nullptr);
                return;
            }
            asked.pop();
            events->QueueEventParamUnk(MEMediaSample, GUID_NULL, S_OK, s.Get());
        }
    }
    if (last && source) source->ended();
}

// ---- what the player asks from its owner ----
struct Extension : RuntimeClass<RuntimeClassFlags<ClassicCom>, IMFMediaEngineExtension, FtmBase> {
    ComPtr<IMFMediaSource> source;

    IFACEMETHODIMP CanPlayType(BOOL, BSTR, MF_MEDIA_ENGINE_CANPLAY *a) override {
        *a = MF_MEDIA_ENGINE_CANPLAY_NOT_SUPPORTED;
        return S_OK;
    }

    IFACEMETHODIMP BeginCreateObject(BSTR, IMFByteStream *, MF_OBJECT_TYPE type, IUnknown **cancel, IMFAsyncCallback *c,
                                     IUnknown *state) override {
        if (cancel) *cancel = nullptr;
        if (type != MF_OBJECT_MEDIASOURCE) return MF_E_UNEXPECTED;
        ComPtr<IMFAsyncResult> r;
        TRY(MFCreateAsyncResult(source.Get(), c, state, &r));
        r->SetStatus(S_OK);
        return c->Invoke(r.Get());
    }

    IFACEMETHODIMP CancelObjectCreation(IUnknown *) override { return MF_E_UNEXPECTED; }

    IFACEMETHODIMP EndCreateObject(IMFAsyncResult *r, IUnknown **out) override {
        *out = nullptr;
        TRY(r->GetStatus());
        return r->GetObject(out);
    }
};

struct Notify : RuntimeClass<RuntimeClassFlags<ClassicCom>, IMFMediaEngineNotify, FtmBase> {
    Player *player;

    IFACEMETHODIMP EventNotify(DWORD e, DWORD_PTR a, DWORD b) override {
        if (player->on_event) player->on_event(e, a, b);
        return S_OK;
    }
};

struct Protection : RuntimeClass<RuntimeClassFlags<WinRtClassicComMix | InhibitRoOriginateError>,
                                 IMFContentProtectionManager, IMediaProtectionManager, FtmBase> {
    Cdm *cdm;
    ComPtr<col::IPropertySet> set;

    HRESULT make(Cdm *c) {
        cdm = c;
        ComPtr<IInspectable> i;
        TRY(RoActivateInstance(
            Wrappers::HStringReference(RuntimeClass_Windows_Foundation_Collections_PropertySet).Get(), &i));
        TRY(i.As(&set));
        ComPtr<IMFGetService> g;
        ComPtr<IMediaProtectionPMPServer> server;
        ComPtr<col::IMap<HSTRING, IInspectable *>> map;
        boolean had;
        TRY(cdm->cdm.As(&g));
        TRY(g->GetService(MF_CONTENTDECRYPTIONMODULE_SERVICE, IID_PPV_ARGS(&server)));
        TRY(set.As(&map));
        return map->Insert(Wrappers::HStringReference(L"Windows.Media.Protection.MediaProtectionPMPServer").Get(),
                           server.Get(), &had);
    }

    IFACEMETHODIMP BeginEnableContent(IMFActivate *a, IMFTopology *, IMFAsyncCallback *c, IUnknown *state) override {
        ComPtr<IMFAsyncResult> r;
        ComPtr<IUnknown> u;
        GUID type = GUID_NULL;
        TRY(MFCreateAsyncResult(nullptr, c, state, &r));
        TRY(a->ActivateObject(IID_PPV_ARGS(&u)));
        ComPtr<IMFContentEnabler> e;
        ComPtr<IMediaProtectionServiceRequest> q;
        if (SUCCEEDED(u.As(&e))) {
            TRY(e->GetEnableType(&type));
        } else {
            TRY(u.As(&q));
            TRY(q->get_Type(&type));
        }
        if (type == MFENABLETYPE_MF_RebootRequired) return MF_E_REBOOT_REQUIRED;
        if (type == MFENABLETYPE_MF_UpdateRevocationInformation) return MF_E_GRL_VERSION_TOO_LOW;
        if (type == MFENABLETYPE_MF_UpdateUntrustedComponent) return HRESULT_FROM_WIN32(ERROR_INVALID_IMAGE_HASH);
        if (!e) TRY(u->QueryInterface(IID_PPV_ARGS(&e)));
        return cdm->cdm->SetContentEnabler(e.Get(), r.Get());
    }

    IFACEMETHODIMP EndEnableContent(IMFAsyncResult *) override { return S_OK; }

    IFACEMETHODIMP add_ServiceRequested(IServiceRequestedEventHandler *, EventRegistrationToken *) override {
        return E_NOTIMPL;
    }

    IFACEMETHODIMP remove_ServiceRequested(EventRegistrationToken) override { return E_NOTIMPL; }

    IFACEMETHODIMP add_RebootNeeded(IRebootNeededEventHandler *, EventRegistrationToken *) override {
        return E_NOTIMPL;
    }

    IFACEMETHODIMP remove_RebootNeeded(EventRegistrationToken) override { return E_NOTIMPL; }

    IFACEMETHODIMP add_ComponentLoadFailed(IComponentLoadFailedEventHandler *, EventRegistrationToken *) override {
        return E_NOTIMPL;
    }

    IFACEMETHODIMP remove_ComponentLoadFailed(EventRegistrationToken) override { return E_NOTIMPL; }

    IFACEMETHODIMP get_Properties(col::IPropertySet **p) override { return set.CopyTo(p); }
};

void put(IPropertyStore *s, REFPROPERTYKEY k, const wchar_t *text, bool bstr) {
    PROPVARIANT v;
    PropVariantInit(&v);
    if (bstr) {
        v.vt = VT_BSTR;
        v.bstrVal = SysAllocString(text);
    } else {
        InitPropVariantFromString(text, &v);
    }
    s->SetValue(k, v);
    PropVariantClear(&v);
}

void put(IPropertyStore *s, REFPROPERTYKEY k, UINT32 n) {
    PROPVARIANT v;
    InitPropVariantFromUInt32(n, &v);
    s->SetValue(k, v);
}
} // namespace

void Track::add(Sample &&s) {
    std::function<void()> f;
    {
        std::lock_guard<std::mutex> l(lock);
        samples.push_back(std::move(s));
        f = more;
    }
    if (f) f();
}

void Track::finish() {
    std::function<void()> f;
    {
        std::lock_guard<std::mutex> l(lock);
        complete = true;
        f = more;
    }
    if (f) f();
}

bool Track::clear() {
    std::lock_guard<std::mutex> l(lock);
    samples.clear();
    past.clear();
    complete = false;
    held |= used;
    return held;
}

void Track::release() {
    std::function<void()> f;
    {
        std::lock_guard<std::mutex> l(lock);
        if (!held) return;
        held = false;
        f = more;
    }
    if (f) f();
}

void Track::cut() {
    std::function<void()> f;
    {
        std::lock_guard<std::mutex> l(lock);
        over = true;
        f = more;
    }
    if (f) f();
}

void Track::wake() {
    std::function<void()> f;
    {
        std::lock_guard<std::mutex> l(lock);
        f = more;
    }
    if (f) f();
}

bool Track::stops(GUID &kid) {
    if (samples.empty() || !samples.front().encrypted || !may || may(samples.front().kid)) return false;
    kid = samples.front().kid;
    return true;
}

bool Track::blocked(GUID &kid) {
    std::lock_guard<std::mutex> l(lock);
    return stops(kid);
}

void Track::uncut() {
    std::lock_guard<std::mutex> l(lock);
    over = false;
}

void Track::seek(LONGLONG t) {
    // These are the new ones
    std::lock_guard<std::mutex> l(lock);
    if (over) return;
    used = false;
    if (held) {
        held = false;
        return;
    }
    while (!past.empty()) {
        samples.push_front(std::move(past.back()));
        past.pop_back();
    }
    size_t from = samples.size();
    if (!from || samples.back().time + samples.back().duration <= t) {
        samples.clear();
        return;
    }
    for (size_t i = 0; i < samples.size() && (from == samples.size() || samples[i].time <= t); i++)
        if (samples[i].key && (from == samples.size() || samples[i].time <= t)) from = i;
    samples.erase(samples.begin(), samples.begin() + from);
}

bool Track::front(Sample &s) {
    std::lock_guard<std::mutex> l(lock);
    if (samples.empty()) return false;
    s = samples.front();
    return true;
}

bool Track::key(GUID &kid) {
    std::lock_guard<std::mutex> l(lock);
    for (int open = 0; open < 2; open++) {
        for (auto &s : samples) {
            if (s.encrypted || (open && s.kid != GUID_NULL)) {
                kid = s.kid;
                return true;
            }
        }
    }
    return false;
}

int can_play(const wchar_t *system, const wchar_t *type) {
    ComPtr<IMFExtendedDRMTypeSupport> t;
    if (FAILED(CoCreateInstance(CLSID_MFMediaEngineClassFactory, nullptr, CLSCTX_INPROC_SERVER, IID_PPV_ARGS(&t))))
        return -1;
    BSTR a = SysAllocString(type), b = SysAllocString(system);
    MF_MEDIA_ENGINE_CANPLAY c = MF_MEDIA_ENGINE_CANPLAY_MAYBE;
    // "maybe": it is still finding out
    for (int i = 0; i < 200; i++) {
        if (FAILED(t->IsTypeSupportedEx(a, b, &c))) {
            c = MF_MEDIA_ENGINE_CANPLAY_MAYBE;
            break;
        }
        if (c != MF_MEDIA_ENGINE_CANPLAY_MAYBE) break;
        Sleep(10);
    }
    SysFreeString(a);
    SysFreeString(b);
    return c == MF_MEDIA_ENGINE_CANPLAY_PROBABLY ? 1 : c == MF_MEDIA_ENGINE_CANPLAY_MAYBE ? -1 : 0;
}

void Session::close() {
    if (session) session->Close();
    if (calls) {
        auto c = static_cast<Calls *>(static_cast<IMFContentDecryptionModuleSessionCallbacks *>(calls.Get()));
        std::lock_guard<std::mutex> l(c->lock);
        c->owner = nullptr;
    }
    session.Reset();
}

HRESULT Cdm::open(const wchar_t *system, const wchar_t *origin, const wchar_t *folder, const wchar_t *robustness) {
    ComPtr<IMFMediaEngineClassFactory4> make;
    ComPtr<IMFContentDecryptionModuleFactory> factory;
    ComPtr<IMFContentDecryptionModuleAccess> access;
    ComPtr<IPropertyStore> want, video, own;
    STEP(CoCreateInstance(CLSID_MFMediaEngineClassFactory, nullptr, CLSCTX_INPROC_SERVER, IID_PPV_ARGS(&make)));
    STEP(make->CreateContentDecryptionModuleFactory(system, IID_PPV_ARGS(&factory)));
    step = "IsTypeSupported";
    if (!factory->IsTypeSupported(system, nullptr)) return MF_E_UNSUPPORTED_SERVICE;
    STEP(PSCreateMemoryPropertyStore(IID_PPV_ARGS(&want)));
    STEP(PSCreateMemoryPropertyStore(IID_PPV_ARGS(&video)));
    STEP(PSCreateMemoryPropertyStore(IID_PPV_ARGS(&own)));
    if (robustness && *robustness) put(video.Get(), MF_EME_ROBUSTNESS, robustness, true);
    PROPVARIANT none, list;
    PropVariantInit(&none);
    none.vt = VT_VARIANT | VT_VECTOR;
    none.capropvar = {0, nullptr};
    want->SetValue(MF_EME_AUDIOCAPABILITIES, none);
    PropVariantInit(&list);
    list.vt = VT_VARIANT | VT_VECTOR;
    list.capropvar.cElems = 1;
    list.capropvar.pElems = (PROPVARIANT *)CoTaskMemAlloc(sizeof(PROPVARIANT));
    PropVariantInit(list.capropvar.pElems);
    list.capropvar.pElems->vt = VT_UNKNOWN;
    list.capropvar.pElems->punkVal = video.Get();
    video->AddRef();
    want->SetValue(MF_EME_VIDEOCAPABILITIES, list);
    PropVariantClear(&list);
    put(want.Get(), MF_EME_PERSISTEDSTATE, MF_MEDIAKEYS_REQUIREMENT_REQUIRED);
    put(want.Get(), MF_EME_DISTINCTIVEID, MF_MEDIAKEYS_REQUIREMENT_REQUIRED);
    IPropertyStore *all[] = {want.Get()};
    STEP(factory->CreateContentDecryptionModuleAccess(system, all, 1, &access));
    put(own.Get(), CDM_ORIGIN, origin, false);
    put(own.Get(), MF_CONTENTDECRYPTIONMODULE_STOREPATH, folder, false);
    STEP(access->CreateContentDecryptionModule(own.Get(), &cdm));
    ComPtr<IMFGetService> get;
    auto host = Make<Host>();
    STEP(cdm.As(&get));
    STEP(get->GetService(MF_CONTENTDECRYPTIONMODULE_SERVICE, IID_PPV_ARGS(&host->host)));
    STEP(cdm->SetPMPHostApp(host.Get()));
    return S_OK;
}

HRESULT Cdm::start(Session &s) {
    auto calls = Make<Calls>();
    calls->owner = &s;
    s.calls = static_cast<IMFContentDecryptionModuleSessionCallbacks *>(calls.Get());
    return cdm->CreateSession(MF_MEDIAKEYSESSION_TYPE_TEMPORARY, calls.Get(), &s.session);
}

HRESULT Cdm::trust(DWORD stream, REFIID iid, IUnknown **out) {
    std::lock_guard<std::mutex> l(lock);
    auto &g = given[stream];
    if (!g) {
        if (!input) TRY(cdm->CreateTrustedInput(nullptr, 0, &input));
        TRY(input->GetInputTrustAuthority(stream, iid, &g));
    }
    return g.CopyTo(out);
}

HRESULT Player::open(Cdm *cdm, std::vector<std::shared_ptr<Track>> all, bool muted) {
    tracks = all;
    ComPtr<ID3D11DeviceContext> context;
    ComPtr<ID3D10Multithread> many;
    UINT token = 0;
    ComPtr<IMFMediaEngineClassFactory> factory;
    ComPtr<IMFAttributes> a;
    ComPtr<IMFMediaEngine> plain;
    STEP(D3D11CreateDevice(nullptr, D3D_DRIVER_TYPE_HARDWARE, nullptr,
                           D3D11_CREATE_DEVICE_VIDEO_SUPPORT | D3D11_CREATE_DEVICE_BGRA_SUPPORT, nullptr, 0,
                           D3D11_SDK_VERSION, &device, nullptr, &context));
    if (SUCCEEDED(device.As(&many))) many->SetMultithreadProtected(TRUE);
    STEP(MFCreateDXGIDeviceManager(&token, &manager));
    STEP(manager->ResetDevice(device.Get(), token));
    auto notify = Make<Notify>();
    notify->player = this;
    auto extension = Make<Extension>();
    auto src = Make<Source>();
    STEP(src->make(tracks, cdm));
    src->say = on_step;
    src->first = trust;
    source = src;
    for (auto &s : src->streams) {
        std::lock_guard<std::mutex> l(s->track->lock);
        s->track->more = [s] { s->give(); };
    }
    extension->source = src;
    STEP(MFCreateAttributes(&a, 6));
    a->SetUnknown(MF_MEDIA_ENGINE_CALLBACK, static_cast<IMFMediaEngineNotify *>(notify.Get()));
    a->SetUnknown(MF_MEDIA_ENGINE_EXTENSION, static_cast<IMFMediaEngineExtension *>(extension.Get()));
    a->SetUnknown(MF_MEDIA_ENGINE_DXGI_MANAGER, manager.Get());
    a->SetUINT32(MF_MEDIA_ENGINE_AUDIO_CATEGORY, AudioCategory_Media);
    if (cdm) a->SetUINT32(MF_MEDIA_ENGINE_CONTENT_PROTECTION_FLAGS, MF_MEDIA_ENGINE_ENABLE_PROTECTED_CONTENT);
    STEP(CoCreateInstance(CLSID_MFMediaEngineClassFactory, nullptr, CLSCTX_INPROC_SERVER, IID_PPV_ARGS(&factory)));
    STEP(factory->CreateInstance(0, a.Get(), &plain));
    STEP(plain.As(&engine));
    if (muted) STEP(engine->SetMuted(TRUE));
    if (cdm) {
        ComPtr<IMFMediaEngineProtectedContent> guarded;
        auto p = Make<Protection>();
        STEP(p->make(cdm));
        STEP(engine.As(&guarded));
        STEP(guarded->SetContentProtectionManager(p.Get()));
        engine->SetRealTimeMode(FALSE);
    }
    STEP(engine->EnableWindowlessSwapchainMode(TRUE));
    BSTR name = SysAllocString(L"cider");
    HRESULT r = engine->SetSource(name);
    SysFreeString(name);
    step = "SetSource";
    return r;
}

HRESULT Player::warm(Cdm *cdm) {
    auto t = std::make_shared<Track>();
    t->video = t->encrypted = true;
    TRY(MFCreateMediaType(&t->type));
    t->type->SetGUID(MF_MT_MAJOR_TYPE, MFMediaType_Video);
    t->type->SetGUID(MF_MT_SUBTYPE, MFVideoFormat_H264);
    MFSetAttributeSize(t->type.Get(), MF_MT_FRAME_SIZE, 640, 360);
    trust = EMPTY;
    return open(cdm, {t}, true);
}

// To where it is already, the player says "jumped" without asking the source for its pieces again: soon after, the
// picture freezes. 0.05 s is a real jump
void Player::jump(double t) {
    double is = engine->GetCurrentTime();
    engine->SetCurrentTime(fabs(t - is) > 0.04 ? t : is > 0.05 ? is - 0.05 : is + 0.05);
}

void Player::close() {
    for (auto &t : tracks) {
        std::lock_guard<std::mutex> l(t->lock);
        t->more = nullptr;
    }
    if (engine) engine->Shutdown();
    engine.Reset();
    source.Reset();
}
} // namespace film
