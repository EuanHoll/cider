// Windows' own dialogs for opening and saving files, in place of the Mac's panels (appkit/FilePanels.m). Each has a
// thread of its own, so the program goes on.
#include "host.h"
#include "window.h"
#include <shlobj.h>
#include <thread>
static std::mutex lock;
static std::map<i64, std::string> answers;
static i64 last;

struct Ask {
    i64 flags, choice;
    std::wstring title, button, name, types, choices, folder;
    HWND owner;
};

// Number of the choice \0 path \0 path \0..., or nothing
static std::string ask(const Ask &q) {
    std::string answer;
    IFileDialog *d = nullptr;
    bool save = q.flags & FILES_SAVE;
    if (FAILED(CoCreateInstance(save ? CLSID_FileSaveDialog : CLSID_FileOpenDialog, 0, CLSCTX_INPROC_SERVER,
                                IID_PPV_ARGS(&d))))
        return answer;
    d->SetOptions(FOS_FORCEFILESYSTEM | FOS_NOCHANGEDIR | FOS_PATHMUSTEXIST | FOS_DONTADDTORECENT |
                  (save ? FOS_OVERWRITEPROMPT : FOS_FILEMUSTEXIST) | (q.flags & FILES_MANY ? FOS_ALLOWMULTISELECT : 0) |
                  (q.flags & FILES_FOLDERS ? FOS_PICKFOLDERS : 0));
    if (!q.title.empty()) d->SetTitle(q.title.c_str());
    if (!q.button.empty()) d->SetOkButtonLabel(q.button.c_str());
    if (!q.name.empty()) d->SetFileName(q.name.c_str());
    if (!q.types.empty() && !(q.flags & FILES_FOLDERS)) {
        std::wstring all;
        for (size_t i = 0, j; i < q.types.size(); i = j + 1) {
            j = std::min(q.types.find(L';', i), q.types.size());
            all += (all.empty() ? L"*." : L";*.") + q.types.substr(i, j - i);
        }
        COMDLG_FILTERSPEC f[2] = {{all.c_str(), all.c_str()}, {L"*.*", L"*.*"}};
        d->SetFileTypes(2, f);
        if (save) d->SetDefaultExtension(q.types.substr(0, q.types.find(L';')).c_str());
    }
    IShellItem *at = nullptr;
    if (!q.folder.empty() && SUCCEEDED(SHCreateItemFromParsingName(q.folder.c_str(), 0, IID_PPV_ARGS(&at)))) {
        d->SetFolder(at);
        at->Release();
    }
    IFileDialogCustomize *extra = nullptr;
    if (!q.choices.empty() && SUCCEEDED(d->QueryInterface(&extra))) {
        extra->AddComboBox(1);
        DWORD n = 0;
        for (size_t i = 0, j; i < q.choices.size(); i = j + 1) {
            j = std::min(q.choices.find(L'\n', i), q.choices.size());
            extra->AddControlItem(1, n++, q.choices.substr(i, j - i).c_str());
        }
        extra->SetSelectedControlItem(1, (DWORD)q.choice);
    }
    if (d->Show(IsWindow(q.owner) ? q.owner : 0) == S_OK) {
        DWORD choice = (DWORD)q.choice;
        if (extra) extra->GetSelectedControlItem(1, &choice);
        auto add = [&](IShellItem *i) {
            wchar_t *w = nullptr;
            if (i && SUCCEEDED(i->GetDisplayName(SIGDN_FILESYSPATH, &w))) {
                if (std::string s = from_windows(w); !s.empty()) answer += s + '\0';
                CoTaskMemFree(w);
            }
        };
        IFileOpenDialog *o = nullptr;
        IShellItemArray *many = nullptr;
        IShellItem *one = nullptr;
        DWORD n = 0;
        if (!save && SUCCEEDED(d->QueryInterface(&o)) && SUCCEEDED(o->GetResults(&many))) {
            many->GetCount(&n);
            for (DWORD i = 0; i < n; i++) {
                if (SUCCEEDED(many->GetItemAt(i, &one))) {
                    add(one);
                    one->Release();
                }
            }
            many->Release();
        } else if (SUCCEEDED(d->GetResult(&one))) {
            add(one);
            one->Release();
        }
        if (o) o->Release();
        if (!answer.empty()) answer = std::to_string(choice) + '\0' + answer;
    }
    if (extra) extra->Release();
    d->Release();
    return answer;
}

i64 files_dialog(HWND owner, const win_files &f, bool background) {
    auto text = [](const uint16_t *s) { return std::wstring(s ? (const wchar_t *)s : L""); };
    Ask q = {f.flags,       f.choice,        text(f.title), text(f.button), text(f.name),
             text(f.types), text(f.choices), L"",           owner};
    // A folder that only the program knows says nothing to the user; Windows' own memory of the last one is better.
    if (std::string s = f.folder ? f.folder : ""; !s.empty()) {
        std::wstring w = to_windows(s);
        if (w.compare(0, root.size(), root)) q.folder = w;
    }
    std::lock_guard g(lock);
    i64 id = ++last;
    // A test, which must not bother the user; CIDER_FILES: what it chooses, separated by |; "show" for the real
    // dialog
    if (wchar_t w[4096]; background) {
        DWORD n = GetEnvironmentVariableW(L"CIDER_FILES", w, 4096);
        std::wstring all(w, n < 4096 ? n : 0);
        std::string answer;
        if (all != L"show") {
            for (size_t i = 0, j; i < all.size(); i = j + 1) {
                j = std::min(all.find(L'|', i), all.size());
                answer += from_windows(all.substr(i, j - i)) + '\0';
            }
            fprintf(stderr, "cider: file dialog: flags %lld, name %s, types %s, choices %s, folder %s\n", q.flags,
                    wide_to_utf8(q.name).c_str(), wide_to_utf8(q.types).c_str(), wide_to_utf8(q.choices).c_str(),
                    wide_to_utf8(q.folder).c_str());
            answers[id] = answer.empty() ? "" : std::to_string(q.choice) + '\0' + answer;
            return id;
        }
    }
    std::thread([id, q] {
        bool com = SUCCEEDED(CoInitializeEx(0, COINIT_APARTMENTTHREADED));
        std::string a = com ? ask(q) : "";
        if (com) CoUninitialize();
        std::lock_guard g(lock);
        answers[id] = a;
    }).detach();
    return id;
}

i64 files_answer(i64 id, char *to, i64 room) {
    std::lock_guard g(lock);
    auto i = answers.find(id);
    if (i == answers.end()) return -1;
    i64 n = (i64)i->second.size();
    if (n > room) return n;
    memcpy(to, i->second.data(), n);
    answers.erase(i);
    return n;
}
