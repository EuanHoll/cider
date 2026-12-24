// The monitors, and between their pixels and the Mac's points.
#include "window_state.h"

namespace ui {

// ---- monitors: points and pixels ----
void read_monitors() {
    std::vector<Monitor> found, placed;
    EnumDisplayMonitors(
        0, 0,
        [](HMONITOR h, HDC, RECT *, LPARAM p) -> BOOL {
            MONITORINFOEXW i;
            i.cbSize = sizeof i;
            if (!GetMonitorInfoW(h, &i)) return TRUE;
            Monitor m{h, i.rcMonitor, i.rcWork, 0, 0, 1, 0, 0, {}};
            HMODULE shcore = LoadLibraryW(L"shcore.dll");
            UINT x = 96, y = 96;
            if (auto f = (HRESULT(WINAPI *)(HMONITOR, int, UINT *, UINT *))GetProcAddress(shcore, "GetDpiForMonitor"))
                f(h, 0, &x, &y);
            m.scale = x / 96.0;
            m.id = wcstoul(i.szDevice + wcscspn(i.szDevice, L"0123456789"), 0, 10);
            DEVMODEW mode{};
            mode.dmSize = sizeof mode;
            if (EnumDisplaySettingsW(i.szDevice, ENUM_CURRENT_SETTINGS, &mode)) m.hz = mode.dmDisplayFrequency;
            DISPLAY_DEVICEW d{sizeof d};
            if (EnumDisplayDevicesW(i.szDevice, 0, &d, 0)) wcsncpy(m.name, d.DeviceString, 63);
            auto &v = *(std::vector<Monitor> *)p;
            v.insert(i.dwFlags & MONITORINFOF_PRIMARY ? v.begin() : v.end(), m);
            return TRUE;
        },
        (LPARAM)&found);
    // For tests on a computer with ordinary monitors
    wchar_t test[16];
    if (GetEnvironmentVariableW(L"CIDER_SCALE", test, 16)) {
        for (auto &m : found)
            m.scale = _wtof(test);
    }
    // The main one is at 0, 0. The others keep their place next to a neighbour, whose scale says how far along its
    // edge they are.
    while (!found.empty()) {
        size_t pick = 0;
        bool ok = placed.empty();
        for (size_t i = 0; !ok && i < found.size(); i++) {
            for (auto &q : placed) {
                auto &m = found[i];
                RECT a = m.px, b = q.px;
                double w = (a.right - a.left) / m.scale, h = (a.bottom - a.top) / m.scale;
                bool beside = a.top < b.bottom && b.top < a.bottom, over = a.left < b.right && b.left < a.right;
                if (beside && (a.left == b.right || a.right == b.left)) {
                    m.x = a.left == b.right ? q.x + (b.right - b.left) / q.scale : q.x - w;
                    m.y = q.y + (a.top - b.top) / q.scale;
                    ok = true;
                } else if (over && (a.top == b.bottom || a.bottom == b.top)) {
                    m.y = a.top == b.bottom ? q.y + (b.bottom - b.top) / q.scale : q.y - h;
                    m.x = q.x + (a.left - b.left) / q.scale;
                    ok = true;
                }
                if (ok) {
                    pick = i;
                    break;
                }
            }
        }
        // It only touches a corner
        if (!ok) {
            auto &m = found[0];
            m.x = m.px.left / placed[0].scale;
            m.y = m.px.top / placed[0].scale;
        }
        placed.push_back(found[pick]);
        found.erase(found.begin() + pick);
    }
    monitors = placed;
}

const Monitor &monitor(HMONITOR h) {
    for (auto &m : monitors)
        if (m.h == h) return m;
    return monitors[0];
}

win_rect to_points(const Monitor &m, RECT r) {
    return {m.x + (r.left - m.px.left) / m.scale, m.y + (r.top - m.px.top) / m.scale, (r.right - r.left) / m.scale,
            (r.bottom - r.top) / m.scale};
}

win_rect to_points(POINT p) {
    return to_points(monitor(MonitorFromPoint(p, MONITOR_DEFAULTTONEAREST)), {p.x, p.y, p.x, p.y});
}

// The one that shows most of it, or the nearest
const Monitor &monitor_of(win_rect r) {
    const Monitor *best = &monitors[0];
    double most = -1e30;
    for (auto &m : monitors) {
        double mw = (m.px.right - m.px.left) / m.scale, mh = (m.px.bottom - m.px.top) / m.scale;
        double w = std::min(r.x + r.w, m.x + mw) - std::max(r.x, m.x),
               h = std::min(r.y + r.h, m.y + mh) - std::max(r.y, m.y),
               v = w > 0 && h > 0 ? w * h : std::min(w, 0.0) + std::min(h, 0.0);
        if (v > most) {
            most = v;
            best = &m;
        }
    }
    return *best;
}

POINT to_pixels(double x, double y) {
    auto &m = monitor_of({x, y, .01, .01});
    return {m.px.left + lround((x - m.x) * m.scale), m.px.top + lround((y - m.y) * m.scale)};
}

} // namespace ui
