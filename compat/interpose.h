// INTERPOSE(ours, theirs): every other library's calls of `theirs` come to `ours`, whose own still reach the original.
// dyld reads these pairs as it loads this library.
#pragma once

#define INTERPOSE(ours, theirs)                                          \
    __attribute__((used, section("__DATA,__interpose"))) static struct { \
        const void *n, *o;                                               \
    } interpose_##ours = {(const void *)(ours), (const void *)(theirs)}
