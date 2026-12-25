/* chotu_pred.c -- Chotu-TTS v0.3 streaming predictor. See chotu_pred.h.
 *
 * Semantics follow the released export exactly (training/export_onnx.py,
 * _looped_block_forward_step and StreamingChotuV03TTS.forward): RoPE on the
 * chunk queries and keys, a key/value cache holding the last `window` committed
 * positions, two pinned sink slots ahead of the cache, a causal mask that
 * admits the chunk's own lookahead, XSA on the chunk's own value vector, and
 * the committed-only cache shift.
 */
#define _POSIX_C_SOURCE 200809L
#include <math.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>

#include "chotu_pred.h"
#include "chotu_kernels.h"

#define NEG_INF (-1e9f)
#define LN_EPS 1e-5f
#define ROPE_BASE 10000.0f

/* ---- optional stage profile ------------------------------------------ *
 * CHOTU_PROFILE=1 accumulates wall time for the three parts of a block:
 * projections, attention and everything else. Reported once at exit by
 * chotu_prof_report(). */
double chotu_prof_gemm, chotu_prof_attn, chotu_prof_misc;

static int prof_on(void) {
    static int on = -1;
    if (on < 0) on = getenv("CHOTU_PROFILE") ? 1 : 0;
    return on;
}

static double prof_now(void) {
    struct timespec t;
    clock_gettime(CLOCK_MONOTONIC, &t);
    return (double)t.tv_sec + 1e-9 * (double)t.tv_nsec;
}

void chotu_prof_report(void) {
    if (!prof_on()) return;
    fprintf(stderr, "{\"prof_gemm\": %.4f, \"prof_attn\": %.4f, \"prof_misc\": %.4f}\n",
            chotu_prof_gemm, chotu_prof_attn, chotu_prof_misc);
}

/* ---- small numeric helpers ------------------------------------------- */
static void layernorm(float *x, const float *g, const float *b, int T, int C) {
    for (int t = 0; t < T; t++) {
        float *row = x + (size_t)t * C;
        float mean = 0.0f, var = 0.0f;
        for (int c = 0; c < C; c++) mean += row[c];
        mean /= (float)C;
        for (int c = 0; c < C; c++) { float d = row[c] - mean; var += d * d; }
        var = 1.0f / sqrtf(var / (float)C + LN_EPS);
        for (int c = 0; c < C; c++) row[c] = (row[c] - mean) * var * g[c] + b[c];
    }
}

static float silu(float v) { return v / (1.0f + expf(-v)); }

static void softmax(float *x, int n) {
    float mx = x[0];
    for (int i = 1; i < n; i++) if (x[i] > mx) mx = x[i];
    float sum = 0.0f;
    for (int i = 0; i < n; i++) { x[i] = expf(x[i] - mx); sum += x[i]; }
    float inv = 1.0f / sum;
    for (int i = 0; i < n; i++) x[i] *= inv;
}

/* ---- projections ------------------------------------------------------ */
static void quantise_rows(const float *x, int T, int C, int8_t *xq, float *sx) {
    for (int t = 0; t < T; t++) {
        const float *row = x + (size_t)t * C;
        float amax = 0.0f;
        for (int c = 0; c < C; c++) { float a = fabsf(row[c]); if (a > amax) amax = a; }
        float s = amax > 0 ? amax / 127.0f : 1.0f;
        sx[t] = s;
        int8_t *dst = xq + (size_t)t * C;
        for (int c = 0; c < C; c++) dst[c] = (int8_t)lrintf(row[c] / s);
    }
}

static void lin_apply(const chotu_lin *L, const float *x, int T, float *y, int8_t *xq, float *sx) {
    const int out = L->out, in = L->in;
    if (!L->w_i8) {
        chotu_gemm_f32(y, x, L->w_f32, L->bias, T, in, out);
        return;
    }
    for (int t = 0; t < T; t++) {
        const float *row = x + (size_t)t * in;
        float amax = 0.0f;
        for (int c = 0; c < in; c++) { float a = fabsf(row[c]); if (a > amax) amax = a; }
        float s = amax > 0 ? amax / 127.0f : 1.0f;
        sx[t] = s;
        int8_t *dst = xq + (size_t)t * in;
        for (int c = 0; c < in; c++) dst[c] = (int8_t)lrintf(row[c] / s);
    }
    for (int t = 0; t < T; t++) {
        const int8_t *qrow = xq + (size_t)t * in;
        float s = sx[t];
        float *dst = y + (size_t)t * out;
        for (int r = 0; r < out; r++) {
            const int8_t *w = L->w_i8 + (size_t)r * in;
            int32_t acc = 0;
            for (int c = 0; c < in; c++) acc += (int32_t)qrow[c] * (int32_t)w[c];
            dst[r] = (float)acc * s * L->scales[r] + L->bias[r];
        }
    }
}

static int lin_apply_auto(const chotu_lin *L, const float *x, int T, float *y,
                          int8_t *xq, float *sx) {
    double t0 = prof_on() ? prof_now() : 0.0;
    if (L->w_i8) quantise_rows(x, T, L->in, xq, sx);
    lin_apply(L, x, T, y, L->w_i8 ? xq : NULL, sx);
    if (t0) chotu_prof_gemm += prof_now() - t0;
    return 0;
}

/* ---- RoPE -------------------------------------------------------------- */
static void rope(float *v, int T, int heads, int hd, int pos0) {
    const int half = hd / 2;
    for (int t = 0; t < T; t++) {
        float p = (float)(pos0 + t);
        for (int h = 0; h < heads; h++) {
            float *x = v + ((size_t)t * heads + h) * hd;
            for (int i = 0; i < half; i++) {
                float freq = powf(ROPE_BASE, -(float)(2 * i) / (float)hd);
                float th = p * freq;
                float c = cosf(th), s = sinf(th);
                float a = x[i], b = x[i + half];
                x[i] = a * c - b * s;
                x[i + half] = a * s + b * c;
            }
        }
    }
}

/* ---- optional stage dumps for gate debugging --------------------------- */
static int g_dump_on;

static void dump_stage(const char *tag, const char *stage, const float *p, long n, int loop) {
    const char *dir = getenv("CHOTU_DUMP_DIR");
    if (!dir || loop > 3 || !g_dump_on) return;
    char path[512];
    snprintf(path, sizeof path, "%s/%s_l%d_%s.bin", dir, tag, loop, stage);
    FILE *f = fopen(path, "wb");
    if (!f) return;
    fwrite(p, sizeof(float), (size_t)n, f);
    fclose(f);
}

/* ---- one looped XSA-SWA block ----------------------------------------- */
typedef struct {
    float *h_in, *qkv, *z, *proj, *gate, *mid, *scores, *y, *v;
} block_scratch;

static int block_forward(const chotu_block *blk, float *x, int T, const float *film,
                         float *kv, int pos, int commit, block_scratch *s,
                         int8_t *xq, float *sx, const char *tag) {
    const int dim = blk->dim, heads = blk->heads, hd = blk->head_dim;
    const int W = blk->window, sinks = blk->sinks, ffn = blk->ffn;
    const float scale = 1.0f / sqrtf((float)hd);
    if (T > 512) return -1;

    for (int l = 0; l < blk->loops; l++) {
        /* h_in = LN(x + loop_emb), then FiLM */
        for (int t = 0; t < T; t++)
            for (int c = 0; c < dim; c++)
                s->h_in[(size_t)t * dim + c] = x[(size_t)t * dim + c] + blk->loop_emb[l][c];
        layernorm(s->h_in, blk->norm1_w, blk->norm1_b, T, dim);
        if (film) {
            const float *sc = film + ((size_t)l * 2) * dim;
            const float *sh = sc + dim;
            for (int t = 0; t < T; t++)
                for (int c = 0; c < dim; c++) {
                    float *p = &s->h_in[(size_t)t * dim + c];
                    *p = *p * (1.0f + sc[c]) + sh[c];
                }
        }

        dump_stage(tag, "hin", s->h_in, (long)T * dim, l);
        lin_apply_auto(&blk->qkv, s->h_in, T, s->qkv, xq, sx);
        dump_stage(tag, "qkv", s->qkv, (long)T * 3 * dim, l);
        /* qkv layout per token: [3][heads][hd] */
        for (int t = 0; t < T; t++) {
            float *base = s->qkv + (size_t)t * 3 * dim;
            for (int h = 0; h < heads; h++) {
                memmove(s->z + ((size_t)t * heads + h) * hd, base + h * hd, sizeof(float) * hd);
                memmove(s->z + ((size_t)T * heads + (size_t)t * heads + h) * hd,
                        base + dim + h * hd, sizeof(float) * hd);
                memmove(s->v + ((size_t)t * heads + h) * hd,
                        base + 2 * dim + h * hd, sizeof(float) * hd);
            }
        }
        float *q = s->z;                    /* [T][heads][hd] */
        float *k = s->z + (size_t)T * dim;  /* reuse: T*dim floats */
        float *v = s->v;

        rope(q, T, heads, hd, pos);
        rope(k, T, heads, hd, pos);

        /* attention per query position */
        double at0 = prof_on() ? prof_now() : 0.0;
        const float *sinkk = blk->sink_k[l];
        const float *sinkv = blk->sink_v[l];
        for (int t = 0; t < T; t++) {
            const int qpos = pos + t;
            for (int h = 0; h < heads; h++) {
                const float *qh = q + ((size_t)t * heads + h) * hd;
                int n = 0;
                /* sinks */
                for (int sk = 0; sk < sinks; sk++) {
                    const float *kh = sinkk + ((size_t)h * sinks + sk) * hd;
                    s->scores[n++] = chotu_dot_f32(qh, kh, hd) * scale;
                }
                /* cache: slot i holds a key at position (pos - W + i) */
                for (int i = 0; i < W; i++) {
                    int kpos = pos - W + i;
                    int valid = kpos >= 0 && kpos >= qpos - W + 1 && kpos <= qpos + blk->lookahead;
                    if (!valid) { s->scores[n++] = NEG_INF; continue; }
                    /* ring slot for position kpos; the window spans exactly W
                     * positions, so each slot is visited once per query. */
                    const float *kh = kv + (((size_t)l * 2 + 0) * heads + h) * W * hd +
                                      (size_t)(kpos % W) * hd;
                    s->scores[n++] = chotu_dot_f32(qh, kh, hd) * scale;
                }
                /* chunk keys */
                for (int j = 0; j < T; j++) {
                    int kpos = pos + j;
                    int valid = kpos >= qpos - W + 1 && kpos <= qpos + blk->lookahead;
                    if (!valid) { s->scores[n++] = NEG_INF; continue; }
                    const float *kh = k + ((size_t)j * heads + h) * hd;
                    s->scores[n++] = chotu_dot_f32(qh, kh, hd) * scale;
                }
                softmax(s->scores, n);

                float *oh = s->proj + ((size_t)t * heads + h) * hd;
                memset(oh, 0, sizeof(float) * (size_t)hd);
                n = 0;
                for (int sk = 0; sk < sinks; sk++) {
                    float g = s->scores[n++];
                    const float *vh = sinkv + ((size_t)h * sinks + sk) * hd;
                    chotu_axpy_f32(oh, vh, g, hd);
                }
                for (int i = 0; i < W; i++) {
                    float g = s->scores[n++];
                    if (g == 0.0f) continue;
                    int kpos = pos - W + i;
                    if (kpos < 0) continue;
                    const float *vh = kv + (((size_t)l * 2 + 1) * heads + h) * W * hd +
                                      (size_t)(kpos % W) * hd;
                    chotu_axpy_f32(oh, vh, g, hd);
                }
                for (int j = 0; j < T; j++) {
                    float g = s->scores[n++];
                    if (g == 0.0f) continue;
                    const float *vh = v + ((size_t)j * heads + h) * hd;
                    chotu_axpy_f32(oh, vh, g, hd);
                }
                /* XSA: subtract the self-value direction */
                const float *vt = v + ((size_t)t * heads + h) * hd;
                float dot = chotu_dot_f32(oh, vt, hd);
                float norm = chotu_dot_f32(vt, vt, hd);
                float c = dot / (norm + 1e-6f);
                chotu_axpy_f32(oh, vt, -c, hd);
            }
        }
        /* z = heads concat per token */
        if (at0) chotu_prof_attn += prof_now() - at0;
        double mt0 = prof_on() ? prof_now() : 0.0;
        for (int t = 0; t < T; t++)
            for (int h = 0; h < heads; h++)
                memmove(s->y + ((size_t)t * dim) + (size_t)h * hd,
                        s->proj + ((size_t)t * heads + h) * hd, sizeof(float) * hd);
        dump_stage(tag, "z", s->y, (long)T * dim, l);
        lin_apply_auto(&blk->out_proj, s->y, T, s->proj, xq, sx);
        dump_stage(tag, "oproj", s->proj, (long)T * dim, l);
        for (int i = 0; i < T * dim; i++) x[i] += s->proj[i];

        /* norm2 feeds only the FFN; the residual stream must stay intact */
        memcpy(s->h_in, x, sizeof(float) * (size_t)T * dim);
        layernorm(s->h_in, blk->norm2_w, blk->norm2_b, T, dim);
        lin_apply_auto(&blk->gate_up, s->h_in, T, s->gate, xq, sx);
        for (int t = 0; t < T; t++) {
            const float *g0 = s->gate + (size_t)t * 2 * ffn;
            for (int i = 0; i < ffn; i++)
                s->mid[(size_t)t * ffn + i] = silu(g0[i]) * g0[ffn + i];
        }
        lin_apply_auto(&blk->down, s->mid, T, s->proj, xq, sx);
        dump_stage(tag, "ffn", s->proj, (long)T * dim, l);
        for (int i = 0; i < T * dim; i++) x[i] += s->proj[i];

        /* cache update: append the committed keys/values, keep the last W */
        for (int h = 0; h < heads; h++) {
            float *kc = kv + (((size_t)l * 2 + 0) * heads + h) * W * hd;
            float *vc = kv + (((size_t)l * 2 + 1) * heads + h) * W * hd;
            for (int j = 0; j < commit; j++) {
                const float *kn = k + ((size_t)j * heads + h) * hd;
                const float *vn = v + ((size_t)j * heads + h) * hd;
                int slot = (pos + j) % W;
                memcpy(kc + (size_t)slot * hd, kn, sizeof(float) * hd);
                memcpy(vc + (size_t)slot * hd, vn, sizeof(float) * hd);
            }
        }
        if (mt0) chotu_prof_misc += prof_now() - mt0;
    }
    return 0;
}

/* ---- weight resolution ------------------------------------------------ */
static int get_lin(const chotu_blob *b, const char *w, const char *bias, int out, int in,
                   chotu_lin *L) {
    chotu_tensor t;
    memset(L, 0, sizeof *L);
    L->out = out;
    L->in = in;
    if (chotu_blob_find(b, w, &t) != 0) { fprintf(stderr, "chotu_pred: missing %s\n", w); return -1; }
    if (t.count != (long)out * in) {
        fprintf(stderr, "chotu_pred: %s has %u elements, expected %d\n", w, t.count, out * in);
        return -1;
    }
    if (t.dtype == CHOTU_DT_I8) { L->w_i8 = (const int8_t *)t.values; L->scales = t.scales; }
    else L->w_f32 = (const float *)t.values;
    if (!chotu_blob_find(b, bias, &t)) L->bias = (const float *)t.values;
    if (!L->bias) { fprintf(stderr, "chotu_pred: missing %s\n", bias); return -1; }
    return 0;
}

static int get_f32(const chotu_blob *b, const char *name, long count, const float **out) {
    chotu_tensor t;
    if (chotu_blob_find(b, name, &t) != 0) { fprintf(stderr, "chotu_pred: missing %s\n", name); return -1; }
    if (t.dtype != CHOTU_DT_F32 || (long)t.count != count) {
        fprintf(stderr, "chotu_pred: %s wrong type or size\n", name);
        return -1;
    }
    *out = (const float *)t.values;
    return 0;
}

static int block_init(const chotu_blob *b, const char *half, chotu_block *blk,
                      int dim, int heads, int loops, int window, int sinks,
                      int lookahead, int ffn) {
    char name[64];
    memset(blk, 0, sizeof *blk);
    blk->dim = dim; blk->heads = heads; blk->head_dim = dim / heads;
    blk->loops = loops; blk->window = window; blk->sinks = sinks;
    blk->lookahead = lookahead; blk->ffn = ffn;
    struct { const char *suffix; int out, in; chotu_lin *lin; } parts[] = {
        {"qkv", 3 * dim, dim, &blk->qkv},
        {"out_proj", dim, dim, &blk->out_proj},
        {"gate_up", 2 * ffn, dim, &blk->gate_up},
        {"down", dim, ffn, &blk->down},
    };
    for (size_t i = 0; i < sizeof parts / sizeof parts[0]; i++) {
        char wname[64], bname[64];
        snprintf(wname, sizeof wname, "%s.%s.w", half, parts[i].suffix);
        snprintf(bname, sizeof bname, "%s.%s.b", half, parts[i].suffix);
        if (get_lin(b, wname, bname, parts[i].out, parts[i].in, parts[i].lin)) return -1;
    }
    snprintf(name, sizeof name, "norm.%s.1.w", half);
    if (get_f32(b, name, dim, &blk->norm1_w)) return -1;
    snprintf(name, sizeof name, "norm.%s.1.b", half);
    if (get_f32(b, name, dim, &blk->norm1_b)) return -1;
    snprintf(name, sizeof name, "norm.%s.2.w", half);
    if (get_f32(b, name, dim, &blk->norm2_w)) return -1;
    snprintf(name, sizeof name, "norm.%s.2.b", half);
    if (get_f32(b, name, dim, &blk->norm2_b)) return -1;
    for (int l = 0; l < loops; l++) {
        snprintf(name, sizeof name, "%s.loop%d.emb", half, l);
        if (get_f32(b, name, dim, &blk->loop_emb[l])) return -1;
        snprintf(name, sizeof name, "%s.loop%d.sink_k", half, l);
        if (get_f32(b, name, heads * sinks * blk->head_dim, &blk->sink_k[l])) return -1;
        snprintf(name, sizeof name, "%s.loop%d.sink_v", half, l);
        if (get_f32(b, name, heads * sinks * blk->head_dim, &blk->sink_v[l])) return -1;
    }
    return 0;
}

/* ---- public API -------------------------------------------------------- */
int chotu_pred_init(chotu_pred *m, const chotu_blob *b, int max_chunk) {
    memset(m, 0, sizeof *m);
    if (b->n_dims < CH_D_COUNT) { fprintf(stderr, "chotu_pred: blob has %d dims\n", b->n_dims); return -1; }
    const int32_t *d = b->dims;
    m->max_chunk = max_chunk;
    m->vocab = d[CH_D_VOCAB];
    m->enc_dim = d[CH_D_ENC_DIM];
    m->dec_dim = d[CH_D_DEC_DIM];
    m->voice_dim = d[CH_D_VOICE];
    m->n_mcep = d[CH_D_N_MCEP];
    m->n_bap = d[CH_D_N_BAP];
    m->n_latent = d[CH_D_N_LATENT];

    if (get_f32(b, "emb", (long)m->vocab * m->enc_dim, &m->emb)) return -1;
    if (block_init(b, "enc", &m->enc, m->enc_dim, d[CH_D_ENC_HEADS], d[CH_D_ENC_LOOPS],
                   d[CH_D_ENC_WINDOW], d[CH_D_ENC_SINKS], d[CH_D_ENC_LA], d[CH_D_ENC_FFN])) return -1;
    if (block_init(b, "dec", &m->dec, m->dec_dim, d[CH_D_DEC_HEADS], d[CH_D_DEC_LOOPS],
                   d[CH_D_DEC_WINDOW], d[CH_D_DEC_SINKS], d[CH_D_DEC_LA], d[CH_D_DEC_FFN])) return -1;

    if (get_lin(b, "dur.0.w", "dur.0.b", 32, m->enc_dim, &m->dur0)) return -1;
    if (get_lin(b, "dur.2.w", "dur.2.b", 1, 32, &m->dur2)) return -1;
    if (get_lin(b, "dec_in.w", "dec_in.b", m->dec_dim, m->enc_dim + 6, &m->dec_in)) return -1;
    if (get_lin(b, "spk_proj.w", "spk_proj.b", m->dec_dim, m->voice_dim - m->enc_dim, &m->spk_proj)) return -1;
    if (get_lin(b, "out_head.w", "out_head.b", 88, m->dec_dim, &m->out_head)) return -1;
    if (get_lin(b, "film.dec.0.w", "film.dec.0.b", d[CH_D_FILM_HIDDEN], m->voice_dim - m->enc_dim, &m->film0)) return -1;
    if (get_lin(b, "film.dec.2.w", "film.dec.2.b",
                d[CH_D_DEC_LOOPS] * 2 * m->dec_dim, d[CH_D_FILM_HIDDEN], &m->film2)) return -1;

    if (get_f32(b, "mcep_mean", m->n_mcep, &m->mcep_mean)) return -1;
    if (get_f32(b, "mcep_std", m->n_mcep, &m->mcep_std)) return -1;
    chotu_tensor t;
    if (chotu_blob_find(b, "lf0_mean", &t)) return -1;
    m->lf0_mean = ((const float *)t.values)[0];
    if (chotu_blob_find(b, "lf0_std", &t)) return -1;
    m->lf0_std = ((const float *)t.values)[0];

    /* Arena: sized exactly for the worst case the step accepts, which is
     * max_chunk phonemes expanding to at most 24 frames each. */
    size_t C = (size_t)max_chunk;
    size_t T = C * 24 + 8;
    size_t need = 0;
    need += C * (size_t)m->enc_dim;            /* x_enc */
    need += C;                                  /* dur */
    need += C * 32;                             /* dur hidden */
    need += C * (size_t)(m->enc_dim + 3 * m->enc_dim + 3 * m->enc_dim + m->enc_dim
                         + 2 * m->enc.ffn + m->enc.ffn + m->enc_dim + m->enc_dim);   /* block scratch */
    need += (size_t)(2 + m->enc.window + max_chunk) + 64;
    need += (C * 8 * m->enc_dim) / 4 + 64;      /* int8 activations */
    need += C * 8;                              /* scales */
    need += C * 2;                              /* ends + dur_frames */
    need += T * (size_t)m->enc_dim;             /* exp_enc */
    need += T * (size_t)m->dec_dim;             /* din */
    need += T * (size_t)(m->enc_dim + 6);       /* featin */
    need += (size_t)m->dec.loops * 2 * m->dec_dim;  /* film */
    need += T * (size_t)(m->dec_dim + 3 * m->dec_dim + 3 * m->dec_dim + m->dec_dim
                         + 2 * m->dec.ffn + m->dec.ffn + m->dec_dim + m->dec_dim);   /* block scratch */
    need += (size_t)(2 + m->dec.window) + 2048;
    need += (T * 8 * m->dec_dim) / 4 + 64;
    need += T * 8;
    need += T * (size_t)m->dec_dim;             /* dec_in copy */
    need += T * 88;                             /* pred */
    need += 4096;
    m->arena = (float *)calloc(need, sizeof(float));
    if (!m->arena) return -1;
    m->arena_floats = need;
    return 0;
}

void chotu_pred_free(chotu_pred *m) { free(m->arena); m->arena = NULL; }

int chotu_pred_state_init(const chotu_pred *m, chotu_pred_state *s) {
    memset(s, 0, sizeof *s);
    size_t enc = (size_t)m->enc.loops * 2 * m->enc.heads * m->enc.window * m->enc.head_dim;
    size_t dec = (size_t)m->dec.loops * 2 * m->dec.heads * m->dec.window * m->dec.head_dim;
    s->enc_kv = (float *)calloc(enc, sizeof(float));
    s->dec_kv = (float *)calloc(dec, sizeof(float));
    return (s->enc_kv && s->dec_kv) ? 0 : -1;
}

void chotu_pred_state_free(chotu_pred_state *s) { free(s->enc_kv); free(s->dec_kv); }

int chotu_pred_step(chotu_pred *m, const int32_t *ids, int chunk, int commit,
                    const float *voice, chotu_pred_state *s, chotu_pred_result *out) {
    if (chunk > m->max_chunk || commit > chunk) return -1;
    g_dump_on = (s->enc_pos == 0 && s->dec_pos == 0);

    float *arena = m->arena;
    size_t off = 0;
    const int dim_e = m->enc_dim, dim_d = m->dec_dim;

    float *x_enc = arena + off; off += (size_t)chunk * dim_e;
    float *dur = arena + off; off += (size_t)chunk;
    float *d0 = arena + off; off += (size_t)chunk * 32;
    /* block scratch, encoder */
    block_scratch se;
    se.h_in = arena + off; off += (size_t)chunk * dim_e;
    se.qkv = arena + off; off += (size_t)chunk * 3 * dim_e;
    se.z = arena + off; off += (size_t)chunk * 3 * dim_e;
    se.proj = arena + off; off += (size_t)chunk * dim_e;
    se.gate = arena + off; off += (size_t)chunk * 2 * m->enc.ffn;
    se.mid = arena + off; off += (size_t)chunk * m->enc.ffn;
    se.scores = arena + off; off += (size_t)(2 + m->enc.window + chunk);
    se.y = arena + off; off += (size_t)chunk * dim_e;
    se.v = arena + off; off += (size_t)chunk * dim_e;
    int8_t *xq_e = (int8_t *)(arena + off); off += ((size_t)chunk * 8 * dim_e + 3) / 4;
    float *sx_e = arena + off; off += (size_t)chunk * 8;

    /* embeddings + encoder */
    for (int t = 0; t < chunk; t++) {
        int id = ids[t];
        if (id < 0 || id >= m->vocab) id = 0;
        const float *e = m->emb + (size_t)id * dim_e;
        for (int c = 0; c < dim_e; c++)
            x_enc[(size_t)t * dim_e + c] = e[c] + voice[c];
    }
    if (block_forward(&m->enc, x_enc, chunk, NULL, s->enc_kv, s->enc_pos, commit, &se, xq_e, sx_e, "enc")) return -1;

    /* durations */
    lin_apply_auto(&m->dur0, x_enc, chunk, d0, xq_e, sx_e);
    for (int t = 0; t < chunk; t++) for (int i = 0; i < 32; i++) d0[(size_t)t * 32 + i] = silu(d0[(size_t)t * 32 + i]);
    float *d1 = se.proj;   /* reuse */
    lin_apply_auto(&m->dur2, d0, chunk, d1, xq_e, sx_e);
    int total = 0;
    int commit_frames = 0;
    int *ends = (int *)(arena + off); off += ((size_t)chunk * sizeof(int) + sizeof(float) - 1) / sizeof(float);
    int *dur_frames = (int *)(arena + off); off += ((size_t)chunk * sizeof(int) + sizeof(float) - 1) / sizeof(float);
    for (int t = 0; t < chunk; t++) {
        float lg = d1[t];
        if (lg < 0.0f) lg = 0.0f;
        if (lg > 4.5f) lg = 4.5f;
        long d = lroundf(expf(lg));
        if (d < 1) d = 1;
        total += (int)d;
        ends[t] = total;
        dur_frames[t] = (int)d;
        if (t == commit - 1) commit_frames = total;
        dur[t] = lg;
    }
    if (total > 24 * chunk + 8) return -1;

    /* expansion and decoder input */
    float *exp_enc = arena + off; off += (size_t)total * dim_e;
    float *din = arena + off; off += (size_t)total * dim_d;
    float *featin = arena + off; off += (size_t)total * (dim_e + 6);
    float *film = arena + off; off += (size_t)m->dec.loops * 2 * dim_d;

    for (int f = 0; f < total; f++) {
        int ph = 0;
        while (ph < chunk && ends[ph] <= f) ph++;
        if (ph >= chunk) ph = chunk - 1;
        int start = ends[ph] - (int)lroundf(expf(dur[ph] < 0 ? 0 : dur[ph] > 4.5f ? 4.5f : dur[ph]));
        float df = (float)lroundf(expf(dur[ph] < 0 ? 0 : dur[ph] > 4.5f ? 4.5f : dur[ph]));
        float j = (float)(f - start);
        float frac = df > 1.0f ? j / (df - 1.0f) : 0.5f;
        float ps = (j > 10.0f ? 10.0f : j) / 10.0f;
        float pe = (df - 1.0f - j > 10.0f ? 10.0f : (df - 1.0f - j)) / 10.0f;
        float ld = logf(df);
        float sp = tanhf(((float)f + (float)s->dec_pos) / 300.0f);
        memcpy(exp_enc + (size_t)f * dim_e, x_enc + (size_t)ph * dim_e, sizeof(float) * dim_e);
        float *fi = featin + (size_t)f * (dim_e + 6);
        memcpy(fi, exp_enc + (size_t)f * dim_e, sizeof(float) * dim_e);
        fi[dim_e + 0] = frac;
        fi[dim_e + 1] = frac * frac;
        fi[dim_e + 2] = ps;
        fi[dim_e + 3] = pe;
        fi[dim_e + 4] = ld;
        fi[dim_e + 5] = sp;
    }
    dump_stage("enc", "feat", featin, (long)total * (dim_e + 6), 0);
    dump_stage("enc", "xenc", x_enc, (long)chunk * dim_e, 0);
    lin_apply_auto(&m->dec_in, featin, total, din, xq_e, sx_e);
    dump_stage("enc", "din0", din, (long)total * dim_d, 0);
    {
        float spk[160];
        const float *dec_spk = voice + dim_e;
        int spk_in = m->voice_dim - dim_e;
        float acc;
        for (int r = 0; r < dim_d; r++) {
            acc = m->spk_proj.bias[r];
            const float *w = m->spk_proj.w_f32 ? m->spk_proj.w_f32 + (size_t)r * spk_in : NULL;
            for (int c = 0; c < spk_in; c++) acc += w[c] * dec_spk[c];
            spk[r] = acc;
        }
        for (int f = 0; f < total; f++)
            for (int c = 0; c < dim_d; c++) din[(size_t)f * dim_d + c] += spk[c];
    }

    /* per-loop FiLM */
    {
        float fh[16];
        int spk_in = m->voice_dim - dim_e;
        const float *dec_spk = voice + dim_e;
        for (int r = 0; r < m->film0.out; r++) {
            float acc = m->film0.bias[r];
            const float *w = m->film0.w_f32 + (size_t)r * spk_in;
            for (int c = 0; c < spk_in; c++) acc += w[c] * dec_spk[c];
            fh[r] = silu(acc);
        }
        for (int r = 0; r < m->film2.out; r++) {
            float acc = m->film2.bias[r];
            const float *w = m->film2.w_f32 + (size_t)r * m->film0.out;
            for (int c = 0; c < m->film0.out; c++) acc += w[c] * fh[c];
            film[r] = acc;
        }
    }

    /* decoder block */
    block_scratch sd;
    sd.h_in = arena + off; off += (size_t)total * dim_d;
    sd.qkv = arena + off; off += (size_t)total * 3 * dim_d;
    sd.z = arena + off; off += (size_t)total * 3 * dim_d;
    sd.proj = arena + off; off += (size_t)total * dim_d;
    sd.gate = arena + off; off += (size_t)total * 2 * m->dec.ffn;
    sd.mid = arena + off; off += (size_t)total * m->dec.ffn;
    sd.scores = arena + off; off += (size_t)(2 + m->dec.window + total);
    sd.y = arena + off; off += (size_t)total * dim_d;
    sd.v = arena + off; off += (size_t)total * dim_d;
    int8_t *xq_d = (int8_t *)(arena + off); off += ((size_t)total * 8 * dim_d + 3) / 4;
    float *sx_d = arena + off; off += (size_t)total * 8;
    if (off > m->arena_floats) return -1;

    float *din_keep = arena + off; off += (size_t)total * dim_d;
    memcpy(din_keep, din, sizeof(float) * (size_t)total * dim_d);
    float *pred = arena + off; off += (size_t)total * 88;
    /* reuse the encoder buffers for the decoder's activation space */
    float *x_dec = din;
    if (block_forward(&m->dec, x_dec, total, film, s->dec_kv, s->dec_pos, commit_frames, &sd, xq_d, sx_d, "dec")) return -1;
    dump_stage("dec", "xout", x_dec, (long)total * dim_d, 0);
    lin_apply_auto(&m->out_head, x_dec, total, pred, xq_d, sx_d);

    /* The 88-wide head output is left raw; _split_outputs (lf0 scale and
     * clamp, voicing sigmoid, mcep scale, bap sigmoid) belongs to the vocoder
     * stage, which is what consumes it. */

    s->enc_pos += commit;
    s->dec_pos += commit_frames;

    out->chunk = chunk;
    out->commit = commit;
    out->t_all = total;
    out->t_commit = commit_frames;
    out->enc_out = x_enc;
    out->dur_log = dur;
    out->dec_in = din_keep;
    out->pred = pred;
    out->dur_frames = dur_frames;
    return 0;
}
