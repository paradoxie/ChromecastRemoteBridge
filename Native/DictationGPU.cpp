#include "DictationGPU.h"
#include <mlx/mlx.h>
#include <mlx/backend/metal/metal.h>
#include <algorithm>
#include <array>
#include <cmath>
#include <cstring>
#include <stdexcept>
#include <unordered_map>
#include <vector>

namespace mx = mlx::core;
using mx::array;
namespace {
constexpr int blocks = 28, hidden = 2048, head = 128, vocab = 151936;

struct Decoder {
    std::unordered_map<std::string, array> weights;
    std::array<std::optional<array>, blocks> keys, values;
    std::optional<array> logits;
    const uint32_t *embeddingCodes = nullptr;
    const uint16_t *embeddingScales = nullptr, *embeddingBiases = nullptr;

    const array &get(const std::string &name) const { return weights.at(name); }
    array linear(const std::string &name, const array &x) const {
        return mx::quantized_matmul(x, get(name + ".weight"), get(name + ".scales"),
                                    get(name + ".biases"), true, 64, 4);
    }
    explicit Decoder(const std::string &directory) {
        auto loaded = mx::load_safetensors(directory + "/model.safetensors");
        std::vector<array> resident;
        for (auto &[name, tensor] : loaded.first) {
            if (name.rfind("model.", 0) != 0)
                continue;
            auto key = name.substr(6);
            resident.push_back(tensor);
            weights.emplace(std::move(key), tensor);
        }
        if (get("embed_tokens.weight").shape() != mx::Shape{vocab, hidden / 8} ||
            get("embed_tokens.scales").shape() != mx::Shape{vocab, hidden / 64} ||
            get("embed_tokens.biases").shape() != mx::Shape{vocab, hidden / 64} ||
            get("embed_tokens.weight").dtype() != mx::uint32 ||
            get("embed_tokens.scales").dtype() != mx::bfloat16 ||
            get("embed_tokens.biases").dtype() != mx::bfloat16)
            throw std::runtime_error("unsupported ASR checkpoint");
        mx::eval(resident);
        embeddingCodes = get("embed_tokens.weight").data<uint32_t>();
        embeddingScales =
            reinterpret_cast<const uint16_t *>(get("embed_tokens.scales").data<mx::bfloat16_t>());
        embeddingBiases =
            reinterpret_cast<const uint16_t *>(get("embed_tokens.biases").data<mx::bfloat16_t>());
    }
    static float widen(uint16_t b) {
        uint32_t bits = uint32_t(b) << 16;
        float f;
        std::memcpy(&f, &bits, sizeof(f));
        return f;
    }
    void embedding(float *out, int token) const {
        for (int g = 0; g < hidden / 64; ++g) {
            size_t idx = size_t(token) * (hidden / 64) + g;
            float scale = widen(embeddingScales[idx]), bias = widen(embeddingBiases[idx]);
            for (int j = 0; j < 8; ++j) {
                uint32_t bits = embeddingCodes[idx * 8 + j];
                for (int k = 0; k < 8; ++k, bits >>= 4) {
                    float f = float(bits & 15) * scale + bias;
                    uint32_t raw;
                    std::memcpy(&raw, &f, sizeof(raw));
                    out[g * 64 + j * 8 + k] = widen((raw + 0x7fff + ((raw >> 16) & 1)) >> 16);
                }
            }
        }
    }
    int forward(const float *input, int n, int pos, int predict, int *choices = nullptr) {
        auto x = array(input, {1, n, hidden});
        for (int i = 0; i < blocks; ++i) {
            const std::string layer = "layers." + std::to_string(i) + ".";
            const auto attn = layer + "self_attn.";
            auto z = mx::fast::rms_norm(x, get(layer + "input_layernorm.weight"), 1e-6f);
            auto proj = [&](const char *name, int heads) {
                return mx::transpose(mx::reshape(linear(attn + name, z), {1, n, heads, head}),
                                     {0, 2, 1, 3});
            };
            auto rotate = [&](array a, const char *name) {
                auto norm = mx::fast::rms_norm(a, get(attn + name), 1e-6f);
                return mx::fast::rope(norm, head, false, 1e6f, 1.f, pos);
            };
            auto q = rotate(proj("q_proj", 16), "q_norm.weight");
            auto k = rotate(proj("k_proj", 8), "k_norm.weight");
            auto v = proj("v_proj", 8);
            if (pos) {
                // Vocabulary lookahead can roll the cursor back into an already evaluated cache.
                auto append = [&](const std::optional<array> &previous, array next) {
                    if (!previous || previous->shape(2) < pos)
                        throw std::runtime_error("invalid ASR cache position");
                    auto prefix = previous->shape(2) == pos
                                      ? *previous
                                      : mx::slice(*previous, {0, 0, 0, 0}, {1, 8, pos, head});
                    return mx::concatenate({prefix, next}, 2);
                };
                k = append(keys[i], k);
                v = append(values[i], v);
            }
            keys[i] = k;
            values[i] = v;
            auto a = mx::fast::scaled_dot_product_attention(q, k, v, 1.f / std::sqrt(float(head)),
                                                            n > 1 ? "causal" : "");
            a = mx::reshape(mx::transpose(a, {0, 2, 1, 3}), {1, n, hidden});
            x = mx::add(x, linear(attn + "o_proj", a));
            z = mx::fast::rms_norm(x, get(layer + "post_attention_layernorm.weight"), 1e-6f);
            auto mlp = layer + "mlp.";
            auto gate = linear(mlp + "gate_proj", z);
            auto gated = mx::multiply(mx::multiply(gate, mx::sigmoid(gate)), linear(mlp + "up_proj", z));
            x = mx::add(x, linear(mlp + "down_proj", gated));
        }
        if (!predict) {
            std::vector<array> cache;
            for (int i = 0; i < blocks; ++i) {
                cache.push_back(*keys[i]);
                cache.push_back(*values[i]);
            }
            mx::eval(cache);
            return 0;
        }
        if (predict < n)
            x = mx::slice(x, {0, n - predict, 0}, {1, n, hidden});
        logits = linear("embed_tokens", mx::fast::rms_norm(x, get("norm.weight"), 1e-6f));
        auto best = mx::argmax(*logits, 2);
        if (!choices)
            return int(best.item<uint32_t>());
        mx::eval(best);
        auto ids = best.data<uint32_t>();
        for (int i = 0; i < predict; ++i)
            choices[i] = int(ids[i]);
        return 0;
    }
};
void *openModel(const char *path) {
    try {
        if (!mx::metal::is_available())
            return nullptr;
        mx::set_cache_limit(32u << 20);
        return new Decoder(path);
    } catch (...) {
        try {
            mx::clear_cache();
        } catch (...) {
        }
        return nullptr;
    }
}
void closeModel(void *model) {
    delete static_cast<Decoder *>(model);
    try {
        mx::clear_cache();
    } catch (...) {
    }
}
void embedding(void *model, float *out, int token) {
    static_cast<Decoder *>(model)->embedding(out, token);
}
int forward(void *model, const float *x, int n, int pos, int predict) {
    try {
        return static_cast<Decoder *>(model)->forward(x, n, pos, predict);
    } catch (...) {
        return -1;
    }
}
const float *scores(void *model) { return static_cast<Decoder *>(model)->logits->data<float>(); }
int verify(void *model, const float *input, int n, const int *draft, int count, int *choices) {
    try {
        auto *decoder = static_cast<Decoder *>(model);
        if (!count)
            return decoder->forward(input, n, 0, 1, choices);
        std::vector<float> sequence(size_t(n + count) * hidden);
        std::copy_n(input, size_t(n) * hidden, sequence.data());
        for (int i = 0; i < count; i++)
            decoder->embedding(sequence.data() + size_t(n + i) * hidden, draft[i]);
        return decoder->forward(sequence.data(), n + count, 0, count + 1, choices);
    } catch (...) {
        return -1;
    }
}
}
extern "C" const bridge_gpu_api *bridge_mlx_api_v1() {
    static const bridge_gpu_api api = {openModel, closeModel, embedding, forward, scores, verify};
    return &api;
}
