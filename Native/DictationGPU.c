#include "DictationGPU.h"
#include <dlfcn.h>
#include <pthread.h>

static const bridge_gpu_api *api;
static pthread_once_t once = PTHREAD_ONCE_INIT;

static void load_gpu(void) {
    void *library = dlopen("@loader_path/libDictationGPU.dylib", RTLD_NOW | RTLD_LOCAL);
    if (!library) return;
    const bridge_gpu_api *(*entry)(void) = dlsym(library, "bridge_mlx_api_v1");
    if (entry) api = entry();
    if (!api) dlclose(library);
}

const bridge_gpu_api *bridge_gpu_library(void) {
    pthread_once(&once, load_gpu);
    return api;
}
