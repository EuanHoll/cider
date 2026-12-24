// The text in a picture, read by Windows itself (Windows.Media.Ocr, with the languages the user has installed); the
// picture stays on this computer. For compat/livetext.m. The caller waits, so it asks from a thread that may.
#include "host.h"
#include "window.h"
#include <algorithm>
#include <cmath>
#include <thread>
#include <MemoryBuffer.h>
#include <winrt/Windows.Foundation.h>
#include <winrt/Windows.Foundation.Collections.h>
#include <winrt/Windows.Globalization.h>
#include <winrt/Windows.Graphics.Imaging.h>
#include <winrt/Windows.Media.Ocr.h>
#pragma comment(lib, "runtimeobject")
#pragma comment(lib, "oleaut32")
using namespace winrt::Windows::Media::Ocr;
using namespace winrt::Windows::Graphics::Imaging;

struct Box {
    double l, t, r, b;

    void add(const Box &o) {
        l = std::min(l, o.l);
        t = std::min(t, o.t);
        r = std::max(r, o.r);
        b = std::max(b, o.b);
    }

    double height() const { return b - t; }
};

struct Word {
    std::wstring text;
    Box box;
};

struct Line {
    std::wstring text;
    Box box;
    std::vector<Word> words;
    bool wraps = false;
};

// Small letters are read better at twice their size; very large pictures would only take memory. In grey: that is all
// the reader looks at.
static SoftwareBitmap grey(const win_read &q, double &scale) {
    int64_t w = q.width, h = q.height;
    double area = double(w) * h, most = OcrEngine::MaxImageDimension();
    scale = area <= 1.2e6 ? 2 : area > 24e6 ? sqrt(24e6 / area) : 1;
    scale = std::min({scale, most / w, most / h});
    int W = std::max(1, int(w * scale)), H = std::max(1, int(h * scale));
    const u8 *from = (const u8 *)q.pixels;
    // Behind the clear parts: what the letters stand out from. Premultiplied, so clear pixels add nothing to the sum.
    double light = 0, solid = 0;
    for (int64_t y = 0, step = std::max<int64_t>(1, h / 200); y < h; y += step) {
        for (int64_t x = 0, s = std::max<int64_t>(1, w / 200); x < w; x += s) {
            const u8 *p = from + y * q.row + x * 4;
            light += p[0] * .11 + p[1] * .59 + p[2] * .3;
            solid += p[3];
        }
    }
    int back = light > solid / 2 ? 0 : 255;
    auto at = [&](int64_t x, int64_t y) {
        const u8 *p = from + std::clamp<int64_t>(y, 0, h - 1) * q.row + std::clamp<int64_t>(x, 0, w - 1) * 4;
        return (p[0] * 29 + p[1] * 150 + p[2] * 77 + back * (255 - p[3])) >> 8;
    };
    SoftwareBitmap b(BitmapPixelFormat::Gray8, W, H);
    auto lock = b.LockBuffer(BitmapBufferAccessMode::Write);
    auto all = lock.CreateReference();
    BYTE *to;
    UINT32 size;
    winrt::check_hresult(all.as<::Windows::Foundation::IMemoryBufferByteAccess>()->GetBuffer(&to, &size));
    auto plane = lock.GetPlaneDescription(0);
    std::vector<int64_t> X(W + 1);
    for (int x = 0; x <= W; x++)
        X[x] = int64_t(x / scale);
    for (int y = 0; y < H; y++) {
        BYTE *o = to + plane.StartIndex + int64_t(y) * plane.Stride;
        if (scale == 1) {
            for (int x = 0; x < W; x++)
                o[x] = at(x, y);
        } else if (scale > 1) {
            double v = (y + .5) / scale - .5;
            int64_t a = int64_t(floor(v));
            int f = int((v - a) * 256);
            for (int x = 0; x < W; x++) {
                double u = (x + .5) / scale - .5;
                int64_t c = int64_t(floor(u));
                int g = int((u - c) * 256);
                o[x] = ((at(c, a) * (256 - g) + at(c + 1, a) * g) * (256 - f) +
                        (at(c, a + 1) * (256 - g) + at(c + 1, a + 1) * g) * f) >>
                       16;
            }
        } else {
            int64_t a = int64_t(y / scale), e = std::max(a + 1, std::min(h, int64_t((y + 1) / scale)));
            for (int x = 0; x < W; x++) {
                int n = 0, sum = 0;
                for (int64_t j = a; j < e; j++) {
                    for (int64_t i = X[x]; i < std::max(X[x] + 1, std::min(w, X[x + 1])); i++) {
                        sum += at(i, j);
                        n++;
                    }
                }
                o[x] = sum / n;
            }
        }
    }
    return b;
}

// Written without spaces: Windows gives such letters as words of their own.
static bool dense(wchar_t c) {
    return c >= 0x2e80 && c <= 0x9fff || c >= 0xf900 && c <= 0xfaff || c >= 0xff00 && c <= 0xffef ||
           c >= 0xd800 && c <= 0xdbff;
}

// Whether b only continues a's sentence because the paragraph was full there: below it, as large, from the same edge,
// and its first word had no room above.
static bool continues(const Line &a, const Line &b, double right) {
    double h = std::max(a.box.height(), b.box.height());
    wchar_t first = b.text[0];
    return a.words.size() > 2 && IsCharLowerW(first) && std::min(a.box.height(), b.box.height()) > h * .6 &&
           b.box.t > a.box.t && b.box.t - a.box.t < h * 2.5 && fabs(a.box.l - b.box.l) < h * 2 &&
           a.box.r + b.words[0].box.r - b.words[0].box.l + h * .3 > right;
}

// Windows often finds a small slant that is not there. In a line that is upright the words share their tops or their
// feet: whether they do so better in the picture as it is.
static bool upright(std::vector<Line> &lines, double turn, double W, double H) {
    double c = cos(turn), s = sin(turn), as_said = 0, as_is = 0;
    auto old = lines;
    auto put = [&](Box &b) {
        double u = (b.l + b.r - W) / 2, v = (b.t + b.b - H) / 2, x = u * c - v * s + W / 2, y = u * s + v * c + H / 2,
               w = (b.r - b.l) / 2, h = (b.b - b.t) / 2;
        b = {x - w, y - h, x + w, y + h};
    };
    auto uneven = [](const Line &l) {
        double n = 0;
        for (size_t i = 1; i < l.words.size(); i++) {
            const Box &a = l.words[i - 1].box, &b = l.words[i].box;
            n += std::min(fabs(a.t - b.t), fabs(a.b - b.b));
        }
        return n;
    };
    for (auto &l : lines) {
        as_said += uneven(l);
        for (auto &w : l.words)
            put(w.box);
        l.box = l.words[0].box;
        for (auto &w : l.words)
            l.box.add(w.box);
        as_is += uneven(l);
    }
    if (as_is <= as_said) return true;
    lines = old;
    return false;
}

static int64_t look(const win_read &q, char *to, int64_t room) {
    OcrEngine e = OcrEngine::TryCreateFromUserProfileLanguages();
    if (!e) {
        for (auto l : OcrEngine::AvailableRecognizerLanguages())
            if ((e = OcrEngine::TryCreateFromLanguage(l))) break;
    }
    if (!e) return -1;
    double scale;
    SoftwareBitmap b = grey(q, scale);
    auto job = e.RecognizeAsync(b);
    if (job.wait_for(std::chrono::seconds(20)) != winrt::Windows::Foundation::AsyncStatus::Completed) {
        job.Cancel();
        return -1;
    }
    OcrResult r = job.GetResults();
    b.Close();
    std::vector<Line> lines;
    for (auto l : r.Lines()) {
        Line n;
        for (auto w : l.Words()) {
            std::wstring t(w.Text());
            auto x = w.BoundingRect();
            Box o{x.X, x.Y, x.X + x.Width, x.Y + x.Height};
            if (t.empty() || x.Width <= 0 || x.Height <= 0) continue;
            if (n.words.empty()) {
                n.box = o;
            } else {
                n.box.add(o);
                if (!dense(n.text.back()) || !dense(t[0])) n.text += L' ';
            }
            n.text += t;
            n.words.push_back({t, o});
        }
        if (n.words.size()) lines.push_back(n);
    }
    for (size_t i = 0; i + 1 < lines.size(); i++) {
        double right = 0;
        for (auto &l : lines) {
            if (l.box.l < lines[i].box.r && l.box.r > lines[i].box.l &&
                fabs(l.box.t - lines[i].box.t) < lines[i].box.height() * 12)
                right = std::max(right, l.box.r);
        }
        lines[i + 1].wraps = continues(lines[i], lines[i + 1], right);
    }
    double turn = r.TextAngle() ? r.TextAngle().Value() * 3.14159265358979 / 180 : 0, W = q.width * scale,
           H = q.height * scale;
    if (turn && fabs(turn) < .06 && upright(lines, turn, W, H)) turn = 0;
    // A little room around the letters, or a pull that starts just beside the first one would move the whole picture.
    for (auto &l : lines) {
        double up = l.box.height() * .12, side = l.box.height() * .2;
        l.box = {l.box.l - side, l.box.t - up, l.box.r + side, l.box.b + up};
        l.words.front().box.l -= side;
        l.words.back().box.r += side;
        for (auto &w : l.words) {
            w.box.t = l.box.t;
            w.box.b = l.box.b;
        }
    }
    // The boxes belong to the picture turned upright around its middle. TextAngle, clockwise, turns them back.
    double c = cos(turn), s = sin(turn);
    int64_t used = 0;
    auto put = [&](const std::wstring &t, const Box &o, int kind) {
        win_read_item i = {{}, kind, (int32_t)t.size()};
        int64_t size = sizeof i + (t.size() * 2 + 7 & ~7);
        if (used + size > room) return false;
        double x[] = {o.l, o.r, o.r, o.l}, y[] = {o.t, o.t, o.b, o.b};
        for (int k = 0; k < 4; k++) {
            double u = x[k] - W / 2, v = y[k] - H / 2;
            i.corners[k * 2] = float((u * c - v * s) / W + .5);
            i.corners[k * 2 + 1] = float((u * s + v * c) / H + .5);
        }
        memcpy(to + used, &i, sizeof i);
        memcpy(to + used + sizeof i, t.data(), t.size() * 2);
        used += size;
        return true;
    };
    for (auto &l : lines) {
        if (!put(l.text, l.box, l.wraps ? READ_WRAPPED : READ_LINE)) break;
        for (auto &w : l.words)
            if (!put(w.text, w.box, READ_WORD)) break;
    }
    return used;
}

i64 read_text(const win_read &q) {
    int64_t n = -1;
    if (q.width < 1 || q.height < 1) return n;
    // For good: when the last thread that uses COM ended, Windows took the reader's library out, and the next picture
    // called into nothing (Safari ended, seen on Netflix).
    static CO_MTA_USAGE_COOKIE keep;
    static HRESULT kept = CoIncrementMTAUsage(&keep);
    (void)kept;
    std::thread([&] { // Windows' part gets an ordinary Windows thread
        bool com = SUCCEEDED(CoInitializeEx(0, COINIT_MULTITHREADED));
        try {
            n = look(q, (char *)q.out, q.room);
        } catch (const winrt::hresult_error &e) {
            fprintf(stderr, "cider: reading a picture: %08x\n", (u32)e.code());
        } catch (const std::exception &e) {
            fprintf(stderr, "cider: reading a picture: %s\n", e.what());
        }
        if (com) CoUninitialize();
    })
        .join();
    return n;
}
