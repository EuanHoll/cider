// The one call between the Mac side's OpenGL (libGL.dylib, libEGL.dylib) and the graphics driver (src/gl.cpp):
// gl_call(what, arguments, their number), with every argument in 8 bytes. `what` is one of these or a driver's
// function.
#pragma once

enum {
    GL_FIND = 1,     // name -> the driver's function or 0
    GL_SET_VIEWPORT, // glViewport, which is also where a window's drawable gets the window's new size
    EGL_START,       // -> 1 when there is OpenGL
    EGL_CONTEXT,     // a context to share with or 0, EGL's attributes -> a context
    EGL_CONTEXT_FREE,
    EGL_DRAWABLE, // a surface in a window (window.h) or 0 for one off screen, width, height, opaque -> a drawable
    EGL_DRAWABLE_FREE,
    EGL_CURRENT,  // drawable or 0, context or 0
    EGL_SIZE,     // drawable, 0: width, 1: height
    EGL_SWAP,     // drawable
    EGL_INTERVAL, // 0: show at once, others: wait for the screen
    // A protected film shows in the current drawable's next picture (film.cpp): process, film, its place x, y, width,
    // height from the lower left corner, the part that shows in the same way
    EGL_FILM,
    EGL_LAST = 64
};

// EGL's own numbers, as far as they are used here
enum {
    EGL_BUFFER_SIZE = 0x3020,
    EGL_ALPHA_SIZE,
    EGL_BLUE_SIZE,
    EGL_GREEN_SIZE,
    EGL_RED_SIZE,
    EGL_DEPTH_SIZE,
    EGL_STENCIL_SIZE,
    EGL_CONFIG_ID = 0x3028,
    EGL_SAMPLES = 0x3031,
    EGL_SURFACE_TYPE = 0x3033,
    EGL_NONE = 0x3038,
    EGL_MAX_SWAP_INTERVAL = 0x303c,
    EGL_RENDERABLE_TYPE = 0x3040,
    EGL_VERSION = 0x3054,
    EGL_EXTENSIONS,
    EGL_HEIGHT,
    EGL_WIDTH,
    EGL_BACK_BUFFER = 0x3084,
    EGL_RENDER_BUFFER = 0x3086,
    EGL_CONTEXT_MAJOR_VERSION = 0x3098,
    EGL_CONTEXT_MINOR_VERSION = 0x30fb,
    EGL_CONTEXT_FLAGS = 0x30fc,
    EGL_CONTEXT_OPENGL_PROFILE_MASK = 0x30fd,
    EGL_OPENGL_API = 0x30a2,
    EGL_PRESENT_OPAQUE = 0x31df
};

enum { EGL_PBUFFER_BIT = 1, EGL_WINDOW_BIT = 4, EGL_OPENGL_BIT = 8 };
