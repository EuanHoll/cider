// The way from the Mac side to cider's windows (src/window.cpp), for both backends.
#include "../src/window.h"
#include <stdbool.h>
int64_t win(int op, struct win_call c);
#define W(op, ...) win(op, (struct win_call){__VA_ARGS__})
bool win_available(void);
