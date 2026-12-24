// The part of EGL that Darling's OpenGL.framework uses, for cider's src/gl.cpp. One display, one configuration.
#include "gl.h"
#include <dlfcn.h>
#include <elfcalls.h>
#include <pthread.h>
#include <stdint.h>
#include <string.h>
extern const struct elf_calls *_elfcalls;
typedef uint64_t u64;
typedef void *P;
static u64 (*gl_call)(u64 what, const u64 *a, u64 n);
static P gl;

static void find(void) {
    P lib = _elfcalls ? _elfcalls->dlopen("cider-gl") : 0;
    if (lib) gl_call = _elfcalls->dlsym(lib, "gl_call");
    gl = dlopen("/usr/lib/native/libGL.dylib", RTLD_NOW | RTLD_LOCAL);
}

static u64 call(u64 what, u64 a, u64 b, u64 c, u64 d) {
    static pthread_once_t once = PTHREAD_ONCE_INIT;
    pthread_once(&once, find);
    u64 s[4] = {a, b, c, d};
    return gl_call ? gl_call(what, s, 4) : 0;
}

static int attribute(const int *a, int name, int otherwise) {
    for (; a && *a != EGL_NONE; a += 2)
        if (*a == name) return a[1];
    return otherwise;
}

P eglGetDisplay(P native) { return (P)1; }

P eglGetPlatformDisplay(int platform, P native, const intptr_t *a) { return (P)1; }

int eglInitialize(P d, int *major, int *minor) {
    if (!call(EGL_START, 0, 0, 0, 0)) return 0;
    if (major) *major = 1;
    if (minor) *minor = 5;
    return 1;
}

int eglBindAPI(int api) { return api == EGL_OPENGL_API; }

int eglGetConfigAttrib(P d, P config, int name, int *value) {
    switch (name) {
    case EGL_BUFFER_SIZE: *value = 32; break;
    case EGL_ALPHA_SIZE:
    case EGL_BLUE_SIZE:
    case EGL_GREEN_SIZE:
    case EGL_RED_SIZE: *value = 8; break;
    case EGL_DEPTH_SIZE: *value = 24; break;
    case EGL_STENCIL_SIZE: *value = 8; break;
    case EGL_CONFIG_ID: *value = 1; break;
    case EGL_SURFACE_TYPE: *value = EGL_PBUFFER_BIT | EGL_WINDOW_BIT; break;
    case EGL_MAX_SWAP_INTERVAL: *value = 1; break;
    case EGL_RENDERABLE_TYPE: *value = EGL_OPENGL_BIT; break;
    default: *value = 0;
    }
    return 1;
}

int eglChooseConfig(P d, const int *a, P *configs, int room, int *n) {
    int ok = attribute(a, EGL_DEPTH_SIZE, 0) <= 24 && attribute(a, EGL_STENCIL_SIZE, 0) <= 8 &&
             attribute(a, EGL_SAMPLES, 0) <= 0;
    for (int i = EGL_ALPHA_SIZE; i <= EGL_RED_SIZE; i++)
        ok &= attribute(a, i, 0) <= 8;
    if (configs && room > 0 && ok) configs[0] = (P)1;
    *n = ok;
    return 1;
}

P eglCreateContext(P d, P config, P share, const int *a) { return (P)call(EGL_CONTEXT, (u64)share, (u64)a, 0, 0); }

int eglDestroyContext(P d, P c) { return call(EGL_CONTEXT_FREE, (u64)c, 0, 0, 0); }

P eglCreatePbufferSurface(P d, P config, const int *a) {
    return (P)call(EGL_DRAWABLE, 0, attribute(a, EGL_WIDTH, 1), attribute(a, EGL_HEIGHT, 1), 0);
}

P eglCreateWindowSurface(P d, P config, P window, const int *a) {
    return window ? (P)call(EGL_DRAWABLE, (u64)window, 1, 1, attribute(a, EGL_PRESENT_OPAQUE, 0)) : 0;
}

int eglDestroySurface(P d, P s) { return s && call(EGL_DRAWABLE_FREE, (u64)s, 0, 0, 0); }

int eglMakeCurrent(P d, P draw, P read, P context) { return call(EGL_CURRENT, (u64)draw, (u64)context, 0, 0); }

int eglQuerySurface(P d, P s, int name, int *value) {
    *value = name == EGL_WIDTH || name == EGL_HEIGHT ? (int)call(EGL_SIZE, (u64)s, name == EGL_HEIGHT, 0, 0)
             : name == EGL_RENDER_BUFFER             ? EGL_BACK_BUFFER
                                                     : 0;
    return 1;
}

int eglSwapBuffers(P d, P s) { return call(EGL_SWAP, (u64)s, 0, 0, 0); }

int eglSwapInterval(P d, int n) { return call(EGL_INTERVAL, n, 0, 0, 0); }

const char *eglQueryString(P d, int name) {
    return d ? name == EGL_VERSION ? "1.5" : name == EGL_EXTENSIONS ? "" : "cider" : 0;
}

P eglGetProcAddress(const char *name) {
    return !strncmp(name, "gl", 2) && call(GL_FIND, (u64)name, 0, 0, 0) ? dlsym(gl, name) : 0;
}
