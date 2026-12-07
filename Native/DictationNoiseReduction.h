#include <Accelerate/Accelerate.h>
#include <float.h>

enum { bridge_fft = 512, bridge_bins = 257, bridge_hop = 160 };
struct bridge_frame_energy { float energy; int index; };

static int bridge_compare_energy(const void *a, const void *b) {
    float x = ((const struct bridge_frame_energy *)a)->energy, y = ((const struct bridge_frame_energy *)b)->energy;
    return (x > y) - (x < y);
}

static void bridge_load_frame(float *frame, const float *audio, int count, int start, const float *window) {
    memset(frame, 0, bridge_fft * sizeof(float));
    int from = start < 0 ? -start : 0, to = count - start < bridge_fft ? count - start : bridge_fft;
    for (int i = from; i < to; i++) frame[i] = audio[start + i] * window[i];
}

static void bridge_fft_frame(FFTSetup fft, DSPSplitComplex *z, const float *audio, int count, int start, const float *window) {
    bridge_load_frame(z->realp, audio, count, start, window);
    memset(z->imagp, 0, bridge_fft * sizeof(float));
    vDSP_fft_zip(fft, z, 1, 9, FFT_FORWARD);
}

/* Broadband noise can produce a short transcript. Require steady energy even
 * in the loudest 20 ms, and a diffuse spectrum, to preserve short words and
 * sustained voiced sounds inside an otherwise quiet recording. */
static int bridge_steady_noise(const float *audio, int count) {
    if (count < 16000) return 0;
    float low = FLT_MAX, high = 0;
    for (int start = 0;;) {
        float energy = 0;
        for (int i = start + 1; i < start + 320; i++) {
            float delta = audio[i] - 0.97f * audio[i - 1];
            energy += delta * delta;
        }
        low = fminf(low, energy);
        high = fmaxf(high, energy);
        if (high > 2.5f * low) return 0;
        if (start == count - 320) break;
        start = count - 320 - start < 320 ? count - 320 : start + 320;
    }
    if (high == 0) return 1;
    FFTSetup fft = vDSP_create_fftsetup(9, kFFTRadix2);
    if (!fft) return 0;
    float window[bridge_fft], re[bridge_fft], im[bridge_fft], spectrum[113] = {0};
    vDSP_hann_window(window, bridge_fft, vDSP_HANN_DENORM);
    DSPSplitComplex z = {re, im};
    for (int start = 0; start <= count - bridge_fft; start += bridge_fft) {
        bridge_fft_frame(fft, &z, audio, count, start, window);
        for (int k = 4; k <= 112; k++) spectrum[k] += re[k] * re[k] + im[k] * im[k];
    }
    vDSP_destroy_fftsetup(fft);
    float sum = 0, logs = 0;
    for (int k = 4; k <= 112; k++) {
        float power = fmaxf(spectrum[k], 1e-20f);
        sum += power;
        logs += logf(power);
    }
    return expf(logs / 109) > 0.45f * (sum / 109);
}

/* A quiet recording needs no spectral filtering. Estimate the floor across the
 * utterance so an immediate first word is never mistaken for a noise sample. */
static float *bridge_reduce_noise(const float *audio, int count) {
    if (count < 16000 || count > INT_MAX - 2048) return NULL;
    int frames = 1 + (count + bridge_fft + bridge_hop) / bridge_hop, valid = frames - 7;
    struct bridge_frame_energy *levels = malloc((size_t)valid * sizeof(*levels));
    if (!levels) return NULL;
    float window[bridge_fft], norm[bridge_hop] = {0}, real[bridge_fft], imag[bridge_fft], noise[bridge_bins] = {0};
    for (int i = 0; i < bridge_fft; i++) {
        window[i] = sinf((float)M_PI * i / bridge_fft);
        norm[i % bridge_hop] += window[i] * window[i];
    }
    for (int i = 0; i < valid; i++) {
        int f = i + 3;
        float energy;
        bridge_load_frame(real, audio, count, f * bridge_hop - bridge_fft, window);
        vDSP_svesq(real, 1, &energy, bridge_fft);
        levels[i] = (struct bridge_frame_energy){energy, f};
    }
    qsort(levels, valid, sizeof(*levels), bridge_compare_energy);
    int quiet = (int)lrintf(valid * 0.16f);
    float floor = 0, speech = levels[(valid - 1) * 4 / 5].energy;
    for (int i = 0; i < quiet; i++) floor += levels[i].energy;
    floor /= quiet;
    if (floor < 1e-8f || speech < 2 * floor || speech > 40 * floor) { free(levels); return NULL; }

    FFTSetup fft = vDSP_create_fftsetup(9, kFFTRadix2);
    float *out = calloc((size_t)count, sizeof(float));
    if (!fft || !out) {
        if (fft) vDSP_destroy_fftsetup(fft);
        free(levels); free(out);
        return NULL;
    }
    DSPSplitComplex z = {real, imag};
    for (int i = 0; i < quiet; i++) {
        bridge_fft_frame(fft, &z, audio, count, levels[i].index * bridge_hop - bridge_fft, window);
        for (int k = 0; k < bridge_bins; k++) noise[k] += real[k] * real[k] + imag[k] * imag[k];
    }
    free(levels);
    for (int k = 0; k < bridge_bins; k++) noise[k] *= 1.2f / quiet;
    for (int f = 0; f < frames; f++) {
        int start = f * bridge_hop - bridge_fft;
        bridge_fft_frame(fft, &z, audio, count, start, window);
        for (int k = 0; k < bridge_bins; k++) {
            float power = real[k] * real[k] + imag[k] * imag[k];
            float gain = sqrtf(fmaxf(0.16f, 1.0f - noise[k] / fmaxf(power, 1e-10f)));
            real[k] *= gain; imag[k] *= gain;
            if (k > 0 && k < bridge_fft / 2) { real[bridge_fft - k] = real[k]; imag[bridge_fft - k] = -imag[k]; }
        }
        vDSP_fft_zip(fft, &z, 1, 9, FFT_INVERSE);
        int from = start < 0 ? -start : 0, to = count - start < bridge_fft ? count - start : bridge_fft;
        for (int i = from; i < to; i++) out[start + i] += real[i] * window[i];
    }
    vDSP_destroy_fftsetup(fft);
    for (int i = 0; i < count; i++) out[i] /= bridge_fft * norm[(i + bridge_fft) % bridge_hop];
    return out;
}
