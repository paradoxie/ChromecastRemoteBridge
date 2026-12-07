/* Build with: xcrun clang -O2 Tests/Native/QwenMemoryTests.c -o /tmp/qwen-memory-tests
 * Run with the path to the bundled libQwenASR.dylib as the only argument. */
#include <assert.h>
#include <dlfcn.h>
#include <stdint.h>
#include <stdlib.h>
#include <string.h>

int main(int argc, char **argv) {
    assert(argc == 2);
    void *lib = dlopen(argv[1], RTLD_NOW | RTLD_LOCAL);
    assert(lib);
    void (*threads)(int) = dlsym(lib, "qwen_set_threads");
    void (*widen)(float *, const void *, size_t) = dlsym(lib, "bridge_bf16_to_f32");
    void (*release)(void) = dlsym(lib, "bridge_release_bf16_buffers");
    int (*reserve)(size_t) = dlsym(lib, "bridge_reserve_workspace");
    void (*linear)(float *, const float *, const float *, const float *, int, int, int) = dlsym(lib, "qwen_linear");
    void (*mapped)(float *, const float *, const uint8_t *, const float *, int, int, int) = dlsym(lib, "bridge_linear_mapped");
    assert(threads && widen && reserve && release && linear && mapped);

    enum { count = 65536, rows = 19, cols = 67, tokens = 5 };
    uint8_t *bytes = malloc(1 + count * sizeof(uint16_t));
    float *expanded = malloc(count * sizeof(float));
    assert(bytes && expanded);
    for (int workers = 1; workers <= 4; workers += 3) {
        threads(workers);
        for (size_t i = 0; i < count; i++) {
            uint16_t bits = (uint16_t)i;
            memcpy(bytes + 1 + 2 * i, &bits, sizeof(bits));
        }
        widen(expanded, bytes + 1, count);
        for (size_t i = 0; i < count; i++) {
            uint32_t bits;
            memcpy(&bits, expanded + i, sizeof(bits));
            assert(bits == (uint32_t)i << 16);
        }

        /* The compact checkpoint can start on an odd byte. A short final vector also needs to survive reload. */
        for (int i = 0; i < rows * cols; i++) {
            uint16_t bits = (uint16_t)(0x3c00 + i % 1024);
            memcpy(bytes + 1 + 2 * i, &bits, sizeof(bits));
        }
        widen(expanded, bytes + 1, rows * cols);
        float x[tokens * cols], bias[rows], expected[tokens * rows], result[tokens * rows];
        for (int i = 0; i < tokens * cols; i++) x[i] = (i % 31 - 15) / 13.0f;
        for (int i = 0; i < rows; i++) bias[i] = i / 7.0f;
        for (int pass = 0; pass < 2; pass++) {
            assert(reserve(rows * cols));
            const float *b = pass ? bias : NULL;
            linear(expected, x, expanded, b, tokens, cols, rows);
            mapped(result, x, bytes + 1, b, tokens, cols, rows);
            assert(memcmp(expected, result, sizeof(result)) == 0);
            release();
            release();
        }
    }
    threads(1);
    free(bytes);
    free(expanded);
    dlclose(lib);
    return 0;
}
