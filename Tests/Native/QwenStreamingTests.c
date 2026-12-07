/* Run on Apple Silicon: bash scripts/build_qwen_runtime.sh --test-model /path/to/Qwen3-ASR-1.7B-4bit */
#include "qwen_asr.h"
#include "qwen_asr_audio.h"
#include "qwen_asr_kernels.h"
#include <assert.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

typedef struct {
    char text[512];
    size_t used;
    int count;
} tokens_t;

static void collect_token(const char *piece, void *userdata) {
    tokens_t *tokens = userdata;
    if (!piece || !*piece) return;
    size_t len = strlen(piece);
    assert(len < sizeof(tokens->text) - tokens->used);
    memcpy(tokens->text + tokens->used, piece, len + 1);
    tokens->used += len;
    tokens->count++;
}

static void check_text(const char *mode, const char *text) {
    if (!text || !strstr(text, "明天") || !strstr(text, "开会") || !strstr(text, "会议纪要")) {
        fprintf(stderr, "%s: unexpected transcript: %s\n", mode, text ? text : "(null)");
        exit(1);
    }
}

int main(int argc, char **argv) {
    assert(argc == 3);
    qwen_set_threads(4);
    qwen_ctx_t *ctx = qwen_load(argv[1]);
    assert(ctx && ctx->config.dec_hidden == 2048 && ctx->decoder.dictation_gpu && !ctx->decoder.tok_embeddings_bf16);
    int count = 0;
    float *samples = qwen_load_wav(argv[2], &count);
    assert(samples && count > ctx->stream_chunk_sec * QWEN_SAMPLE_RATE);

    char *text = bridge_transcribe_with_vocabulary(ctx, samples, count, "会议纪要");
    check_text("vocabulary", text);
    free(text);

    tokens_t chunks = {0};
    qwen_set_token_callback(ctx, collect_token, &chunks);
    text = qwen_transcribe_stream(ctx, samples, count);
    check_text("chunked", text);
    check_text("chunked callbacks", chunks.text);
    assert(chunks.count > 1);
    free(text);

    tokens_t realtime = {0};
    qwen_set_token_callback(ctx, collect_token, &realtime);
    qwen_live_audio_t *live = qwen_live_audio_start_stdin();
    assert(live);
    text = qwen_transcribe_stream_live(ctx, live);
    qwen_live_audio_free(live);
    check_text("live", text);
    check_text("live callbacks", realtime.text);
    assert(realtime.count > 1);
    free(text);

    qwen_set_token_callback(ctx, NULL, NULL);
    text = qwen_transcribe_audio(ctx, samples, count);
    check_text("ordinary", text);
    assert(ctx->decoder.dictation_gpu && !ctx->decoder.dictation_gpu_failed);
    free(text);
    free(samples);
    qwen_free(ctx);
    printf("Qwen3-ASR-1.7B GPU passed (chunked: %d callbacks, live: %d callbacks)\n", chunks.count, realtime.count);
    return 0;
}
