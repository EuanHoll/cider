// What inet.cpp (internet sockets) and interfaces.cpp (what a program can know of the network) share.
#pragma once
#include "host.h"
#include "share.h"
#include <ws2tcpip.h>
#include <mstcpip.h>
#include <iphlpapi.h>

// interfaces.cpp
std::string told(u32 what, u64 x = 0, u64 y = 0, u64 z = 0, i64 *error = nullptr);
i64 interface_ioctl(u64 what, u8 *r);
