#include "LlamaShim.h"
#include "llama.h"

#include <stdlib.h>
#include <string.h>
#include <stdio.h>
#include <stdbool.h>
#include <stdarg.h>
#include <stdatomic.h>
#include <time.h>

#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"

typedef struct LcEngine {
    struct llama_model * model;
    struct llama_context * ctx;
    const struct llama_vocab * vocab;
    uint32_t n_ctx;
    int32_t n_batch;
    llama_token stop_ids[8];
    int n_stop;
    atomic_int cancel;
} LcEngine;

static void set_err(char * err, int32_t err_len, const char * fmt, ...) {
    if (!err || err_len <= 0) return;
    va_list ap;
    va_start(ap, fmt);
    vsnprintf(err, (size_t)err_len, fmt, ap);
    va_end(ap);
    err[err_len - 1] = '\0';
}

static bool lc_abort_cb(void * data) {
    atomic_int * c = (atomic_int *)data;
    return c && atomic_load(c) != 0;
}

static bool lc_is_stop(LcEngine * e, llama_token tok) {
    for (int i = 0; i < e->n_stop; i++) {
        if (e->stop_ids[i] >= 0 && e->stop_ids[i] == tok) return true;
    }
    return e->vocab ? llama_vocab_is_eog(e->vocab, tok) : false;
}

void * lc_load(const char * path, int32_t n_ctx, int32_t n_gpu_layers, int32_t n_threads,
               int32_t * out_n_ctx, char * err, int32_t err_len) {
    if (out_n_ctx) *out_n_ctx = 0;
    if (!path || !*path) {
        set_err(err, err_len, "模型路径为空");
        return NULL;
    }
    static int backend_ready = 0;
    if (!backend_ready) {
        llama_backend_init();
        backend_ready = 1;
    }

    struct llama_model_params mp = llama_model_default_params();
    mp.n_gpu_layers = n_gpu_layers;
    mp.load_mode = LLAMA_LOAD_MODE_MMAP;
    struct llama_model * model = llama_model_load_from_file(path, mp);
    if (!model) {
        set_err(err, err_len, "llama_model_load_from_file 返回空（文件损坏/格式不支持/内存不足）");
        return NULL;
    }
    if (llama_model_has_encoder(model)) {
        llama_model_free(model);
        set_err(err, err_len, "这个 GGUF 需要 encoder，本机只支持普通对话模型");
        return NULL;
    }

    struct llama_context_params cp = llama_context_default_params();
    cp.n_ctx = (uint32_t)(n_ctx > 0 ? n_ctx : 2048);
    cp.n_batch = 512;
    cp.n_ubatch = 512;
    cp.n_threads = n_threads > 0 ? n_threads : 4;
    cp.n_threads_batch = cp.n_threads;
    cp.flash_attn_type = LLAMA_FLASH_ATTN_TYPE_AUTO;

    struct llama_context * ctx = llama_init_from_model(model, cp);
    if (!ctx) {
        llama_model_free(model);
        set_err(err, err_len, "llama_init_from_model 返回空（上下文分配失败，内存不足？可把上下文调到 2048 或换更小模型）");
        return NULL;
    }

    LcEngine * e = (LcEngine *)calloc(1, sizeof(LcEngine));
    if (!e) {
        llama_free(ctx);
        llama_model_free(model);
        set_err(err, err_len, "内存分配失败");
        return NULL;
    }
    e->model = model;
    e->ctx = ctx;
    e->vocab = llama_model_get_vocab(model);
    e->n_ctx = llama_n_ctx(ctx);
    int32_t nb = (int32_t)llama_n_batch(ctx);
    e->n_batch = nb > 0 ? nb : 512;
    atomic_init(&e->cancel, 0);
    e->n_stop = 0;

    llama_token eos = llama_vocab_eos(e->vocab);
    if (eos >= 0 && e->n_stop < 8) e->stop_ids[e->n_stop++] = eos;
    llama_token eot = llama_vocab_eot(e->vocab);
    if (eot >= 0 && eot != eos && e->n_stop < 8) e->stop_ids[e->n_stop++] = eot;

    const char * extras[2] = { "<|im_end|>", "<|endoftext|>" };
    for (int k = 0; k < 2; k++) {
        llama_token tmp[4];
        int32_t n = llama_tokenize(e->vocab, extras[k], (int32_t)strlen(extras[k]), tmp, 4, false, true);
        if (n == 1 && tmp[0] >= 0) {
            bool dup = false;
            for (int j = 0; j < e->n_stop; j++) {
                if (e->stop_ids[j] == tmp[0]) dup = true;
            }
            if (!dup && e->n_stop < 8) e->stop_ids[e->n_stop++] = tmp[0];
        }
    }

    if (out_n_ctx) *out_n_ctx = (int32_t)e->n_ctx;
    return (void *)e;
}

void lc_free(void * eng) {
    LcEngine * e = (LcEngine *)eng;
    if (!e) return;
    if (e->ctx) llama_free(e->ctx);
    if (e->model) llama_model_free(e->model);
    free(e);
}

void lc_cancel(void * eng) {
    LcEngine * e = (LcEngine *)eng;
    if (e) atomic_store(&e->cancel, 1);
}

void lc_free_buf(char * p) {
    free(p);
}

int32_t lc_format_chat(void * eng, const char * const * roles, const char * const * contents,
                       int32_t n_msgs, int32_t add_ass, char ** out_buf, int32_t * out_len,
                       char * err, int32_t err_len) {
    if (out_buf) *out_buf = NULL;
    if (out_len) *out_len = 0;
    LcEngine * e = (LcEngine *)eng;
    if (!e || !e->model) {
        set_err(err, err_len, "引擎未就绪");
        return -1;
    }
    if (n_msgs <= 0 || !roles || !contents) {
        set_err(err, err_len, "没有消息");
        return -1;
    }

    struct llama_chat_message * msgs = (struct llama_chat_message *)calloc((size_t)n_msgs, sizeof(struct llama_chat_message));
    if (!msgs) {
        set_err(err, err_len, "内存分配失败");
        return -1;
    }
    size_t total = 0;
    for (int i = 0; i < n_msgs; i++) {
        msgs[i].role = roles[i] ? roles[i] : "user";
        msgs[i].content = contents[i] ? contents[i] : "";
        total += strlen(msgs[i].role) + strlen(msgs[i].content);
    }

    const char * tmpl = llama_model_chat_template(e->model, NULL);
    if (!tmpl || !*tmpl) tmpl = "chatml";
    int32_t cap = (int32_t)(total * 2 + 4096);
    if (cap < 4096) cap = 4096;
    char * buf = (char *)malloc((size_t)cap);
    if (!buf) {
        free(msgs);
        set_err(err, err_len, "内存分配失败");
        return -1;
    }

    int32_t n = llama_chat_apply_template(tmpl, msgs, (size_t)n_msgs, add_ass != 0, buf, cap);
    if (n < 0) {
        n = llama_chat_apply_template("chatml", msgs, (size_t)n_msgs, add_ass != 0, buf, cap);
    }
    if (n >= cap) {
        char * buf2 = (char *)realloc(buf, (size_t)n + 64);
        if (!buf2) {
            free(buf);
            free(msgs);
            set_err(err, err_len, "内存分配失败");
            return -1;
        }
        buf = buf2;
        cap = n + 64;
        n = llama_chat_apply_template(tmpl, msgs, (size_t)n_msgs, add_ass != 0, buf, cap);
        if (n < 0) {
            n = llama_chat_apply_template("chatml", msgs, (size_t)n_msgs, add_ass != 0, buf, cap);
        }
    }
    free(msgs);
    if (n < 0) {
        free(buf);
        set_err(err, err_len, "套用聊天模板失败");
        return -1;
    }
    if (n >= cap) n = cap - 1;
    buf[n] = '\0';
    if (out_buf) {
        *out_buf = buf;
    } else {
        free(buf);
    }
    if (out_len) *out_len = n;
    return n;
}

int32_t lc_generate(void * eng, const char * prompt, int32_t max_tokens,
                    LcTokenCallback cb, void * user_data,
                    int32_t * out_prompt_tokens, int32_t * out_gen_tokens,
                    char * err, int32_t err_len) {
    if (out_prompt_tokens) *out_prompt_tokens = 0;
    if (out_gen_tokens) *out_gen_tokens = 0;
    LcEngine * e = (LcEngine *)eng;
    if (!e || !e->ctx || !e->vocab) {
        set_err(err, err_len, "引擎未就绪");
        return -1;
    }
    if (!prompt) {
        set_err(err, err_len, "prompt 为空");
        return -1;
    }

    atomic_store(&e->cancel, 0);
    llama_set_abort_callback(e->ctx, lc_abort_cb, &e->cancel);
    llama_memory_clear(llama_get_memory(e->ctx), true);

    int32_t plen = (int32_t)strlen(prompt);
    if (plen <= 0) {
        llama_set_abort_callback(e->ctx, NULL, NULL);
        set_err(err, err_len, "prompt 为空");
        return -1;
    }
    int32_t n_req = llama_tokenize(e->vocab, prompt, plen, NULL, 0, true, true);
    if (n_req == INT32_MIN) {
        llama_set_abort_callback(e->ctx, NULL, NULL);
        set_err(err, err_len, "tokenize 溢出");
        return -1;
    }
    int32_t need = n_req < 0 ? -n_req : n_req;
    if (need <= 0) {
        llama_set_abort_callback(e->ctx, NULL, NULL);
        set_err(err, err_len, "prompt token 数为 0");
        return -1;
    }
    llama_token * tokens = (llama_token *)malloc((size_t)need * sizeof(llama_token));
    if (!tokens) {
        llama_set_abort_callback(e->ctx, NULL, NULL);
        set_err(err, err_len, "内存分配失败");
        return -1;
    }
    int32_t got = llama_tokenize(e->vocab, prompt, plen, tokens, need, true, true);
    if (got < 0) {
        int32_t need2 = -got;
        if (need2 > need) {
            llama_token * t2 = (llama_token *)realloc(tokens, (size_t)need2 * sizeof(llama_token));
            if (!t2) {
                free(tokens);
                llama_set_abort_callback(e->ctx, NULL, NULL);
                set_err(err, err_len, "内存分配失败");
                return -1;
            }
            tokens = t2;
            need = need2;
            got = llama_tokenize(e->vocab, prompt, plen, tokens, need, true, true);
        }
    }
    if (got <= 0) {
        free(tokens);
        llama_set_abort_callback(e->ctx, NULL, NULL);
        set_err(err, err_len, "tokenize 失败");
        return -1;
    }
    int32_t n_tokens = got;
    if (out_prompt_tokens) *out_prompt_tokens = n_tokens;

    int32_t room = (int32_t)e->n_ctx - n_tokens - 8;
    if (room <= 0) {
        free(tokens);
        llama_set_abort_callback(e->ctx, NULL, NULL);
        return 2;
    }
    if (max_tokens <= 0 || max_tokens > room) max_tokens = room;

    int32_t rc = 0;
    for (int32_t off = 0; off < n_tokens; off += e->n_batch) {
        if (atomic_load(&e->cancel)) {
            free(tokens);
            llama_set_abort_callback(e->ctx, NULL, NULL);
            return 1;
        }
        int32_t chunk = n_tokens - off;
        if (chunk > e->n_batch) chunk = e->n_batch;
        struct llama_batch b = llama_batch_get_one(tokens + off, chunk);
        rc = llama_decode(e->ctx, b);
        if (rc != 0) {
            free(tokens);
            if (rc == 2 || atomic_load(&e->cancel)) {
                llama_set_abort_callback(e->ctx, NULL, NULL);
                return 1;
            }
            if (rc == 1) {
                llama_set_abort_callback(e->ctx, NULL, NULL);
                return 2;
            }
            llama_set_abort_callback(e->ctx, NULL, NULL);
            set_err(err, err_len, "llama_decode(prompt) 返回 %d", rc);
            return -1;
        }
    }
    free(tokens);

    struct llama_sampler_chain_params sp = llama_sampler_chain_default_params();
    struct llama_sampler * smpl = llama_sampler_chain_init(sp);
    if (!smpl) {
        llama_set_abort_callback(e->ctx, NULL, NULL);
        set_err(err, err_len, "采样器初始化失败");
        return -1;
    }
    llama_sampler_chain_add(smpl, llama_sampler_init_top_k(40));
    llama_sampler_chain_add(smpl, llama_sampler_init_top_p(0.95f, 1));
    llama_sampler_chain_add(smpl, llama_sampler_init_temp(0.8f));
    llama_sampler_chain_add(smpl, llama_sampler_init_dist(LLAMA_DEFAULT_SEED));

    int32_t gen = 0;
    int32_t ret = 0;
    while (gen < max_tokens) {
        if (atomic_load(&e->cancel)) {
            ret = 1;
            break;
        }
        llama_token tok = llama_sampler_sample(smpl, e->ctx, -1);
        if (tok < 0) {
            ret = 3;
            break;
        }
        llama_sampler_accept(smpl, tok);
        if (llama_vocab_is_eog(e->vocab, tok) || lc_is_stop(e, tok)) {
            ret = 0;
            break;
        }
        char piece[256];
        int32_t len = llama_token_to_piece(e->vocab, tok, piece, (int32_t)sizeof(piece), 0, false);
        if (len < 0) {
            int32_t need_piece = -len;
            if (need_piece > 0 && need_piece < (1 << 20)) {
                char * big = (char *)malloc((size_t)need_piece);
                if (big) {
                    int32_t l2 = llama_token_to_piece(e->vocab, tok, big, need_piece, 0, false);
                    if (l2 > 0 && cb) cb(user_data, big, l2);
                    free(big);
                }
            }
        } else if (len > 0 && cb) {
            cb(user_data, piece, len);
        }
        gen++;
        struct llama_batch b = llama_batch_get_one(&tok, 1);
        int32_t rc2 = llama_decode(e->ctx, b);
        if (rc2 != 0) {
            if (rc2 == 2 || atomic_load(&e->cancel)) {
                ret = 1;
            } else if (rc2 == 1) {
                ret = 3;
            } else {
                set_err(err, err_len, "llama_decode(token) 返回 %d", rc2);
                ret = -1;
            }
            break;
        }
    }

    llama_sampler_free(smpl);
    llama_set_abort_callback(e->ctx, NULL, NULL);
    if (out_gen_tokens) *out_gen_tokens = gen;
    return ret;
}

#pragma clang diagnostic pop
