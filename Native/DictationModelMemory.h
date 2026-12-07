#ifndef DICTATION_MODEL_MEMORY_H
#define DICTATION_MODEL_MEMORY_H

#include <sys/mman.h>

/* These large, session-owned buffers must give back their pages when dictation goes idle. */
static inline void *bridge_map_buffer(size_t bytes) {
    void *p = mmap(NULL, bytes, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANON, -1, 0);
    return p == MAP_FAILED ? NULL : p;
}

static inline void bridge_unmap_buffer(void *p, size_t bytes) {
    if (p) munmap(p, bytes);
}

#endif
