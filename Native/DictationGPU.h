#pragma once

#ifdef __cplusplus
extern "C" {
#endif

typedef struct {
    void *(*open)(const char *directory);
    void (*close)(void *model);
    void (*embedding)(void *model, float *out, int token);
    int (*forward)(void *model, const float *input, int count, int position, int predict);
    const float *(*scores)(void *model);
    int (*verify)(void *model, const float *input, int count, const int *draft, int length, int *choices);
} bridge_gpu_api;

const bridge_gpu_api *bridge_gpu_library(void);

#ifdef __cplusplus
}
#endif
