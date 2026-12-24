// Where the computer is, from Windows' location service, which asks its own privacy settings first. Only called after
// Safari's question was answered with Allow.
#include "host.h"
#include <atomic>
#include <locationapi.h>
#include <mutex>
#include <thread>

// state: 0: not yet, 1: found, 2: Windows does not say
static std::mutex lock;
static double found[3];
static int state;
static bool looking;

static int look(double *to) {
    ILocation *l = 0;
    int r = 2;
    if (FAILED(CoCreateInstance(__uuidof(Location), 0, CLSCTX_INPROC_SERVER, __uuidof(ILocation), (void **)&l)))
        return 2;
    IID kinds[] = {__uuidof(ILatLongReport)};
    l->RequestPermissions(0, kinds, 1, TRUE);
    for (int i = 0; i < 60 && r != 1; i++) { // it says "initializing" for some seconds the first time
        LOCATION_REPORT_STATUS s = REPORT_NOT_SUPPORTED;
        if (FAILED(l->GetReportStatus(kinds[0], &s)) || s == REPORT_ACCESS_DENIED || s == REPORT_NOT_SUPPORTED) break;
        ILocationReport *any = 0;
        ILatLongReport *p = 0;
        if (s == REPORT_RUNNING && SUCCEEDED(l->GetReport(kinds[0], &any)) && SUCCEEDED(any->QueryInterface(&p)) &&
            SUCCEEDED(p->GetLatitude(to)) && SUCCEEDED(p->GetLongitude(to + 1)) && SUCCEEDED(p->GetErrorRadius(to + 2)))
            r = 1;
        if (p) p->Release();
        if (any) any->Release();
        if (r != 1) Sleep(250);
    }
    l->Release();
    return r;
}

// again: starts looking if nobody is. to: latitude, longitude, metres. A test gets CIDER_PLACE ("51.5 -0.1 20") or no
// place, never the real one.
i64 place(double *to, bool again, bool background) {
    std::lock_guard hold(lock);
    if (again && !looking) {
        if (background) {
            const char *e = getenv("CIDER_PLACE");
            state = e && sscanf(e, "%lf %lf %lf", found, found + 1, found + 2) == 3 ? 1 : 2;
        } else {
            looking = true;
            state = 0;
            std::thread([] {
                bool com = SUCCEEDED(CoInitializeEx(0, COINIT_MULTITHREADED));
                double p[3];
                int s = look(p);
                if (com) CoUninitialize();
                std::lock_guard hold(lock);
                if (s == 1) memcpy(found, p, sizeof p);
                state = s;
                looking = false;
            }).detach();
        }
    }
    if (state == 1) memcpy(to, found, sizeof found);
    return state;
}
