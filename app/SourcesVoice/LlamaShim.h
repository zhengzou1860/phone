#ifndef LLAMA_SHIM_H
#define LLAMA_SHIM_H

#include <stdint.h>
#include <stddef.h>

#ifdef __cplusplus
extern "C" {
#endif

typedef void (*LcTokenCallback)(void * user_data, const char * bytes, int32_t len);

void * lc_load(const char * model_path, int32_t n_ctx, int32_t n_gpu_layers, int32_t n_threads,
               int32_t * out_n_ctx, char * err, int32_t err_len);
void lc_free(void * engine);
void lc_cancel(void * engine);
int32_t lc_format_chat(void * engine, const char * const * roles, const char * const * contents,
                       int32_t n_msgs, int32_t add_ass, char ** out_buf, int32_t * out_len,
                       char * err, int32_t err_len);
void lc_free_buf(char * p);
int32_t lc_generate(void * engine, const char * prompt, int32_t max_tokens,
                    LcTokenCallback cb, void * user_data,
                    int32_t * out_prompt_tokens, int32_t * out_gen_tokens,
                    char * err, int32_t err_len);

#ifdef __cplusplus
}
#endif

#endif
