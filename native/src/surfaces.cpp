// The server's list of IOSurfaces: pictures in shared memory that Mac processes hand to each other (a film's frames,
// WebGL's, a canvas'). The pixels are in a memory object of the process that made them; here is who holds which,
// under what number. Darling's IOSurface framework asks (its server's "IOSurface service"). There are no buffers of a
// graphics driver to share: those questions find nothing.
#include "host.h"
#include "server.h"

namespace {
struct Surface {
    FileP memory;
    bool global;
    std::map<int, u32> holders; // process -> how often
};

// numbers: of a memory object
std::mutex lock;
std::map<u32, Surface> surfaces;
std::map<u64, u32> numbers;
u32 last = 0;

Surface *held(int pid, u32 id) {
    auto i = surfaces.find(id);
    return i != surfaces.end() && i->second.holders.count(pid) ? &i->second : nullptr;
}

void drop(std::map<u32, Surface>::iterator i) {
    numbers.erase(i->second.memory->id);
    surfaces.erase(i);
}
} // namespace

int surface_retain(int pid, FileP memory, u32 hint, bool global, u32 &id) {
    if (!memory || !memory->id) return -E_BADF;
    std::lock_guard g(lock);
    if (auto n = numbers.find(memory->id); n != numbers.end()) {
        id = n->second;
    } else {
        id = hint;
        while (!id || surfaces.count(id))
            id = ++last;
        numbers[memory->id] = id;
        surfaces[id] = {memory, global};
    }
    surfaces[id].holders[pid]++;
    return 0;
}

int surface_release(int pid, u32 id) {
    std::lock_guard g(lock);
    auto i = surfaces.find(id);
    if (i == surfaces.end()) return -E_NOENT;
    auto h = i->second.holders.find(pid);
    if (h == i->second.holders.end()) return -E_NOENT;
    if (!--h->second) {
        i->second.holders.erase(h);
        if (i->second.holders.empty()) drop(i);
    }
    return 0;
}

// memory: also has to be this one
FileP surface_find(int pid, u32 id, FileP memory) {
    std::lock_guard g(lock);
    auto i = surfaces.find(id);
    if (i == surfaces.end() || !(i->second.global && !memory || i->second.holders.count(pid)) ||
        memory && memory->id != i->second.memory->id)
        return nullptr;
    return i->second.memory;
}

bool surface_held(int pid, u32 id) {
    std::lock_guard g(lock);
    return held(pid, id) != nullptr;
}

FileP surface_memory(u64 number) {
    std::lock_guard g(lock);
    auto n = numbers.find(number);
    if (n == numbers.end()) return nullptr;
    return surfaces[n->second].memory;
}

u32 surface_holders(int pid, u32 id, bool &global) {
    std::lock_guard g(lock);
    auto i = surfaces.find(id);
    if (i == surfaces.end()) return 0;
    global = i->second.global;
    return (u32)i->second.holders.size();
}

void surfaces_forget(int pid) {
    std::lock_guard g(lock);
    for (auto i = surfaces.begin(); i != surfaces.end();) {
        auto next = std::next(i);
        if (i->second.holders.erase(pid) && i->second.holders.empty()) drop(i);
        i = next;
    }
}
