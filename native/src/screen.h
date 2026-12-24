// Windows and screens that the user has picked for sharing (screen.cpp).
#pragma once
#include "host.h"
#include <atomic>
#include <functional>
struct capture_pick;
bool screen_can();
void screen_pick(capture_pick &);                       // shows Windows' list and waits for the user
void screen_unpick();                                   // from another thread: takes it away again
void screen_watch(u32 number, double fps, const std::atomic<bool> &over, HANDLE wakeup, const std::function<void(const u8 *bgra, int stride, int width, int height)> &give);       // returns when it is over, or the window is closed
