#include <stdint.h>
#include <stdlib.h>
#include <string.h>
#include <stdatomic.h>
#include <unistd.h>

static int accurate, fast, prompted;
static atomic_int started, interrupted, fallback_count;
static int (*cancelled)(const void *);
static const void *token;

int test_started(void) { return atomic_load(&started); }
int test_interrupted(void) { return atomic_load(&interrupted); }
int test_fallback_count(void) { return atomic_load(&fallback_count); }
void qwen_set_threads(int32_t n) {}
void *qwen_load(const char *path) { return strstr(path, "/accurate") ? &accurate : &fast; }
void qwen_free(void *ctx) {}
int qwen_set_prompt(void *ctx, const char *prompt) { prompted = prompt != NULL; return 0; }
void bridge_set_preview_check(void *ctx, int (*check)(const void *), const void *state) {
    cancelled = check;
    token = state;
}
char *qwen_transcribe_audio(void *ctx, const float *samples, int32_t n) {
    if (ctx == &accurate) return NULL;
    atomic_fetch_add(&fallback_count, 1);
    if (prompted) {
        atomic_store(&started, 1);
        for (int i = 0; i < 200; i++) {
            if (cancelled && cancelled(token)) {
                atomic_store(&interrupted, 1);
                return NULL;
            }
            usleep(10000);
        }
    }
    return strdup("备用模型可用");
}
