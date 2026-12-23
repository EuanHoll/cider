// The one call between the Mac side's OpenGL (libGL.dylib, libEGL.dylib) and the graphics driver (src/gl.cpp):
// gl_call(what, arguments, their number), with every argument in 8 bytes. `what` is one of these or a driver's function.
#pragma once
enum {
    GL_FIND = 1,            // name -> the driver's function or 0
    GL_SET_VIEWPORT,        // glViewport, which is also where a window's drawable gets the window's new size
    EGL_START,              // -> 1 when there is OpenGL
    EGL_CONTEXT,            // a context to share with or 0, EGL's attributes -> a context
    EGL_CONTEXT_FREE,
    EGL_DRAWABLE,           // a surface in a window (window.h) or 0 for one off screen, width, height, opaque -> a drawable
    EGL_DRAWABLE_FREE,
    EGL_CURRENT,            // drawable or 0, context or 0
    EGL_SIZE,               // drawable, 0: width, 1: height
    EGL_SWAP,               // drawable
    EGL_INTERVAL,           // 0: show at once, others: wait for the screen
    EGL_FILM,               // a protected film shows in the current drawable's next picture (film.cpp): process, film, its place x, y, width, height from the lower left corner, the part that shows in the same way
    EGL_LAST = 64
};
