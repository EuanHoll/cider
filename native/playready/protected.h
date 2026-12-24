// Protected films with Windows' own PlayReady, through the public interfaces of Media Foundation, the way Firefox and
// Chromium do it:
//   Cdm      Windows' PlayReady for one page
//   Session  takes the film's "pssh", gives out the message for the licence server, takes the licence
//   Source   hands the film's still encrypted pieces to Windows' player, each labelled with key, IV and which bytes
//            are encrypted
//   Player   Windows' player (Media Engine). Decrypting, decoding and drawing happen inside Windows' protected path;
//            no key and no decoded picture ever comes back to this program, only a handle that the window's
//            composition can show.
#pragma once
#ifndef NOMINMAX
#define NOMINMAX
#endif
#include <windows.h>
#include <mfapi.h>
#include <mfidl.h>
#include <mferror.h>
#include <mfmediaengine.h>
#include <mfcontentdecryptionmodule.h>
#include <d3d11_4.h>
#include <wrl.h>
#include <wrl/ftm.h>
#include <deque>
#include <functional>
#include <map>
#include <memory>
#include <mutex>
#include <queue>
#include <string>
#include <vector>

namespace film {
using Microsoft::WRL::ComPtr;
typedef std::vector<BYTE> Bytes;

struct Sample { // times in 100 ns
    LONGLONG time = 0, duration = 0;
    bool key = false;
    Bytes data;

    // clear, encrypted
    bool encrypted = false;
    bool cbc = false;
    UINT32 crypt = 0, skip = 0;
    GUID kid{};
    Bytes iv;
    std::vector<std::pair<DWORD, DWORD>> parts;
};

// The pieces for Windows' player, and those of the last seconds that it has already taken: a jump makes it forget
// them. After clear() it gets none until it has jumped, because what comes in between is for there. Where the owner
// did not clear, a jump finds its pieces among those that are here. The player begins a jump only after the last one
// has ended, and that waits for pieces that nobody will send any more: cut() tells it that there are no more. uncut()
// before the new jump.
struct Track {
    bool video = false, encrypted = false;
    ComPtr<IMFMediaType> type;

    // clear: true if the player has some of the old ones and must jump; seek: it does; release: go on even so; front:
    // a copy of the next one; key: of the first encrypted one, or the one that an open beginning names for later
    void add(Sample &&s);
    void finish();
    bool clear();
    void release();
    void cut();
    void uncut();
    void seek(LONGLONG t);
    bool front(Sample &s);
    bool key(GUID &kid);

    // For the player's stream
    std::mutex lock;
    std::deque<Sample> samples, past;
    bool complete = false, held = false, used = false, over = false;
    std::function<void()> more;

    // may: is there a usable key? A piece without one stays here until wake(); blocked: the next one is such, stops:
    // the same with the lock held
    std::function<bool(const GUID &kid)> may;
    void wake();
    bool blocked(GUID &kid), stops(GUID &kid);
};

struct Session {
    std::function<void(int kind, const Bytes &message, const std::wstring &url)> on_message;
    std::function<void(const std::vector<std::pair<GUID, int>> &keys)> on_keys;

    // kind: "cenc" or "keyids"
    HRESULT request(const wchar_t *kind, const Bytes &init) {
        return session ? session->GenerateRequest(kind, init.data(), (DWORD)init.size()) : E_UNEXPECTED;
    }

    HRESULT update(const Bytes &l) { return session ? session->Update(l.data(), (DWORD)l.size()) : E_UNEXPECTED; }

    void close();
    ComPtr<IMFContentDecryptionModuleSession> session;
    ComPtr<IUnknown> calls;
};

struct Cdm {
    HRESULT open(const wchar_t *system, const wchar_t *origin, const wchar_t *folder, const wchar_t *robustness);
    HRESULT start(Session &s);
    HRESULT trust(DWORD stream, REFIID iid, IUnknown **out);

    // What was tried last, for messages
    ComPtr<IMFContentDecryptionModule> cdm;
    const char *step = "";

private:
    ComPtr<IMFTrustedInput> input;
    std::map<DWORD, ComPtr<IUnknown>> given;
    std::mutex lock;
};

// What Windows says: 1 or 0, -1: it did not answer; it may have to ask the graphics card first
int can_play(const wchar_t *system, const wchar_t *type);

struct Player {
    // on_step: for the log, what Windows' player asks of the source
    std::function<void(DWORD event, DWORD_PTR a, DWORD b)> on_event;
    std::function<void(const char *what)> on_step;

    HRESULT open(Cdm *cdm, std::vector<std::shared_ptr<Track>> tracks, bool muted);

    // Opens a film without pieces. Windows' protected process then checks itself, for up to 10 s when it has not for
    // 80 s, and a film that comes meanwhile waits only for the rest
    HRESULT warm(Cdm *cdm);
    void jump(double seconds);
    void close();
    DWORD trust = 0;
    ComPtr<IMFMediaEngineEx> engine;
    ComPtr<ID3D11Device> device;
    const char *step = "";

private:
    ComPtr<IMFDXGIDeviceManager> manager;
    ComPtr<IMFMediaSource> source;
    std::vector<std::shared_ptr<Track>> tracks;
};
} // namespace film
