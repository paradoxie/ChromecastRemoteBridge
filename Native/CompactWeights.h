/* MLX affine groups contain 64 weights, packed low nibble first. The pinned
 * checkpoint's tensor payload can begin at an odd byte offset. */
static float bridge_bf16(const uint8_t *bytes) {
    uint16_t bits;
    memcpy(&bits, bytes, sizeof(bits));
    return bf16_to_f32(bits);
}

static float *bridge_audio_f32(const safetensors_file_t *sf, const safetensor_t *t) {
    int64_t n = safetensor_numel(t);
    if (t->dtype != DTYPE_BF16 || n <= 0 || (uint64_t)n > SIZE_MAX / sizeof(float) ||
        (size_t)n * 2 != t->data_size) return NULL;
    const uint8_t *src = safetensors_data(sf, t);
    float *out = malloc((size_t)n * sizeof(float));
    if (!out) return NULL;
    if (t->ndim == 4) {
        int64_t channels = t->shape[3], spatial = t->shape[1] * t->shape[2];
        for (int64_t o = 0; o < t->shape[0]; o++)
            for (int64_t p = 0; p < spatial; p++)
                for (int64_t c = 0; c < channels; c++)
                    out[(o * channels + c) * spatial + p] = bridge_bf16(src + 2 * ((o * spatial + p) * channels + c));
    } else {
        for (int64_t i = 0; i < n; i++) out[i] = bridge_bf16(src + 2 * i);
    }
    return out;
}

uint16_t *bridge_unpack_weight(safetensors_file_t *sf, const safetensor_t *weight) {
    size_t index = weight - sf->tensors;
    if (sf->expanded[index]) return sf->expanded[index];
    if (weight->dtype != DTYPE_U32 || weight->ndim != 2 || weight->shape[0] <= 0 ||
        weight->shape[1] <= 0 || weight->shape[1] % 8 != 0 || weight->data_size > SIZE_MAX / 4 ||
        (uint64_t)weight->shape[1] > SIZE_MAX / 4 / weight->shape[0] ||
        (size_t)weight->shape[0] * weight->shape[1] * 4 != weight->data_size) return NULL;
    const char *suffix = strrchr(weight->name, '.');
    if (!suffix || strcmp(suffix, ".weight") != 0) return NULL;
    const uint8_t *scales = NULL, *biases = NULL;
    size_t prefix = suffix - weight->name;
    for (int i = 0; i < sf->num_tensors; i++) {
        const safetensor_t *t = &sf->tensors[i];
        if (strncmp(t->name, weight->name, prefix) != 0 || t->dtype != DTYPE_BF16 ||
            t->ndim != 2 || t->shape[0] != weight->shape[0] || t->shape[1] != weight->shape[1] / 8 ||
            t->data_size != weight->data_size / 16) continue;
        if (strcmp(t->name + prefix, ".scales") == 0) scales = safetensors_data(sf, t);
        if (strcmp(t->name + prefix, ".biases") == 0) biases = safetensors_data(sf, t);
    }
    if (!scales || !biases) return NULL;
    uint16_t *out = bridge_map_buffer(weight->data_size * 4);
    if (!out) return NULL;
    const uint8_t *src = safetensors_data(sf, weight);
    for (size_t g = 0; g < weight->data_size / 32; g++) {
        float scale = bridge_bf16(scales + 2 * g);
        float bias = bridge_bf16(biases + 2 * g);
        for (int w = 0; w < 8; w++) {
            uint32_t packed;
            memcpy(&packed, src + 32 * g + 4 * w, sizeof(packed));
            for (int j = 0; j < 8; j++, packed >>= 4) {
                float v = (float)(packed & 15) * scale + bias;
                uint32_t bits;
                memcpy(&bits, &v, sizeof(bits));
                out[g * 64 + w * 8 + j] = (uint16_t)((bits + 0x7fff + ((bits >> 16) & 1)) >> 16);
            }
        }
    }
    sf->expanded[index] = out;
    return out;
}

void bridge_release_fused_source(safetensors_file_t *sf, uint16_t *source) {
    for (int i = 0; i < sf->num_tensors; i++) {
        if (sf->expanded[i] == source) {
            bridge_unmap_buffer(source, sf->tensors[i].data_size * 4);
            sf->expanded[i] = NULL;
            return;
        }
    }
}
