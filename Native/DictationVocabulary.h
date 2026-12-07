/* Included in the pinned CPU decoder, where the normalized output state is available. */
static void tok_embed_bf16_to_f32(float *dst, const qwen_decoder_t *decoder, int token, int width);
enum { dictation_max_words = 32, dictation_max_forms = 2 * dictation_max_words };

struct dictation_form { int *tokens, count; };
struct dictation_vocabulary { struct dictation_form forms[dictation_max_forms]; int count; };

static qwen_tokenizer_t *dictation_tokenizer(qwen_ctx_t *ctx) {
    if (!ctx->dictation_tokenizer) {
        char path[sizeof(ctx->model_dir) + sizeof("/vocab.json")];
        snprintf(path, sizeof(path), "%s/vocab.json", ctx->model_dir);
        ctx->dictation_tokenizer = qwen_tokenizer_load(path);
    }
    return ctx->dictation_tokenizer;
}

static float dictation_token_score(const qwen_ctx_t *ctx, int token) {
    if (ctx->decoder.dictation_gpu) return bridge_gpu_library()->scores(ctx->decoder.dictation_gpu)[token];
    int width = ctx->config.dec_hidden;
    const uint16_t *row = ctx->decoder.tok_embeddings_bf16 + (size_t)token * width;
    float score = 0;
    for (int i = 0; i < width; i++) {
        uint32_t bits = (uint32_t)row[i] << 16;
        float weight;
        memcpy(&weight, &bits, sizeof(weight));
        score += ctx->dec_x[i] * weight;
    }
    return score;
}

static int dictation_in_top_five(const qwen_ctx_t *ctx, int token) {
    int size = ctx->config.vocab_size, higher = 0;
    float *heap = NULL;
    const float *logits = ctx->decoder.dictation_gpu ? bridge_gpu_library()->scores(ctx->decoder.dictation_gpu) : NULL;
    if (!logits) {
        heap = malloc((size_t)size * sizeof(float));
        if (!heap) return 0;
        qwen_linear_nobias_bf16(heap, ctx->dec_x, ctx->decoder.tok_embeddings_bf16, 1, ctx->config.dec_hidden, size);
        logits = heap;
    }
    for (int i = 0; i < size && higher < 5; i++) higher += logits[i] > logits[token];
    free(heap);
    return higher < 5;
}

static int dictation_choose_token(qwen_ctx_t *ctx, const qwen_tokenizer_t *tokenizer,
                                  int greedy, const int *history, int used, float *embedding) {
    if (greedy < 0 || greedy >= QWEN_TOKEN_ENDOFTEXT) return greedy;
    const char *piece = qwen_tokenizer_decode(tokenizer, greedy);
    while (*piece == ' ') piece++;
    // Keep spelled-out initials and numbers. A lone G is insufficient evidence for GitHub.
    if ((isalpha((unsigned char)piece[0]) && !piece[1]) ||
        piece[strspn(piece, "0123456789.,!?-:;/()[] ")] == '\0') return greedy;

    int chosen = greedy, positions[dictation_max_forms];
    float best = dictation_token_score(ctx, greedy);
    for (int i = 0; i < ctx->dictation_words->count; i++) {
        const struct dictation_form *form = &ctx->dictation_words->forms[i];
        int prefix = form->count - 1;
        if (prefix > used) prefix = used;
        while (prefix && memcmp(form->tokens, history + used - prefix, prefix * sizeof(int)) != 0) prefix--;
        positions[i] = prefix;
        int next = form->tokens[prefix];
        // A fragment can also begin an unrelated word. Give it less weight than a complete name.
        float score = dictation_token_score(ctx, next) + (form->count == 1 ? 2.8f : 1.0f);
        if (score > best) { best = score; chosen = next; }
    }
    if (chosen == greedy || !dictation_in_top_five(ctx, chosen)) return greedy;
    for (int i = 0; i < ctx->dictation_words->count; i++) {
        const struct dictation_form *form = &ctx->dictation_words->forms[i];
        if (form->tokens[positions[i]] != chosen) positions[i] = -1;
        else if (++positions[i] == form->count) return chosen;
    }

    // Only commit a fragment if ordinary decoding completes the name. The next real step
    // overwrites the speculative cache rows. Long names can still match after a natural prefix.
    int saved_length = ctx->kv_cache_len, next = chosen, complete = 0, pending = 1;
    for (int step = 0; step < 4 && pending && !complete; step++) {
        tok_embed_bf16_to_f32(embedding, &ctx->decoder, next, ctx->config.dec_hidden);
        next = qwen_decoder_forward(ctx, embedding);
        pending = 0;
        for (int i = 0; i < ctx->dictation_words->count; i++) {
            if (positions[i] < 0) continue;
            const struct dictation_form *form = &ctx->dictation_words->forms[i];
            if (form->tokens[positions[i]] != next) positions[i] = -1;
            else if (++positions[i] == form->count) complete = 1;
            else pending = 1;
        }
    }
    ctx->kv_cache_len = saved_length;
    return complete ? chosen : greedy;
}

int bridge_split_vocabulary_words(const char *words, const char **starts, size_t *lengths, int limit) {
    if (!words || !*words || strnlen(words, 4097) > 4096 || limit <= 0) return 0;
    int count = 0;
    while (*words && count < limit) {
        size_t length = strcspn(words, "\n");
        if (length) {
            starts[count] = words;
            lengths[count] = length;
            count++;
        }
        words += length + (words[length] != '\0');
    }
    return count;
}

char *bridge_transcribe_with_vocabulary(qwen_ctx_t *ctx, const float *samples, int count, const char *words) {
    if (!ctx || !samples || count <= 0) return NULL;
    const char *starts[dictation_max_words];
    size_t lengths[dictation_max_words];
    int word_count = bridge_split_vocabulary_words(words, starts, lengths, dictation_max_words);
    if (!word_count) return qwen_transcribe_audio(ctx, samples, count);
    qwen_tokenizer_t *tokenizer = dictation_tokenizer(ctx);
    if (!tokenizer) return NULL;
    struct dictation_vocabulary vocab = {0};
    char spelling[4098] = " ";
    for (int n = 0; n < word_count; n++) {
        size_t length = lengths[n];
        memcpy(spelling + 1, starts[n], length);
        spelling[length + 1] = '\0';
        for (int offset = 0; offset <= 1; offset++) {
            int size = 0, j = 0;
            int *tokens = qwen_tokenizer_encode(tokenizer, spelling + offset, &size);
            while (tokens && j < size && tokens[j] >= 0 && tokens[j] < QWEN_TOKEN_ENDOFTEXT && tokens[j] < ctx->config.vocab_size) j++;
            if (size > 0 && j == size) vocab.forms[vocab.count++] = (struct dictation_form){tokens, size};
            else free(tokens);
        }
    }
    // The context already serializes inference. Borrow the list for this call so retries start clean.
    ctx->dictation_words = vocab.count ? &vocab : NULL;
    char *text = qwen_transcribe_audio(ctx, samples, count);
    ctx->dictation_words = NULL;
    for (int i = 0; i < vocab.count; i++) free(vocab.forms[i].tokens);
    return text;
}
