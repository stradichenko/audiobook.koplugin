/* chotu_arm_probe.c -- is Chotu-TTS v0.3 affordable on an ARMv7 e-reader?
 *
 * The port's whole case rests on one number: the wall time the model needs per
 * second of audio once it runs as C on the device. The reference ONNX cannot
 * answer it (no onnxruntime for ARMv7), so this probe reproduces the model's
 * arithmetic at the exact shapes the released config uses and times it with
 * the kernel style the port will ship: per-output-channel int8 weights with a
 * dynamically quantised activation row, plus an fp32 path for comparison.
 *
 * It measures four groups separately, because they are what the port can
 * optimise independently:
 *
 *   encoder  phoneme block, dim 96,   window 60,  4 loops, ~13 phonemes/s
 *   decoder  80 Hz block,   dim 160,  window 122, 4 loops, 80 frames/s
 *   head     out_head 160 -> 88 per frame
 *   vocoder  ConvNeXt stack plus the 512-point analysis/synthesis pair
 *
 * Numbers are arithmetic only: no sample I/O, no G2P, no scheduling. The
 * printed RTF estimate is (encoder + decoder + head + vocoder) per second of
 * audio, which is the figure the port has to beat or abandon.
 *
 * Build (cross):  nix-build cross-build-chotu-probe.nix --no-out-link
 * Build (host):   cc -O2 -std=c99 -o probe chotu_arm_probe.c -lm
 * Run:            ./probe [seconds] [frames_per_chunk] [phonemes_per_second]
 */
#define _POSIX_C_SOURCE 200809L
#include <math.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>

#ifdef __ARM_NEON
#include <arm_neon.h>
#endif

/* ---- model constants (chotu_tts/models/v03, config.json) ---------------- */
#define ENC_DIM 96
#define ENC_HEADS 4
#define ENC_HEAD_DIM 24
#define ENC_WINDOW 60
#define ENC_SINKS 2
#define ENC_LOOPS 4
#define ENC_FFN 192

#define DEC_DIM 160
#define DEC_HEADS 4
#define DEC_HEAD_DIM 40
#define DEC_WINDOW 122
#define DEC_SINKS 2
#define DEC_LOOPS 4
#define DEC_FFN 320

#define OUT_DIM 88
#define FRAME_HZ 80
#define SR 24000
#define HOP 300
#define WIN_OUT 512
#define N_BINS 257
#define N_MCEP 48
#define N_BAP 5
#define N_LATENT 32
#define VOC_DIM 120
#define VOC_MID 240
#define VOC_HEAD_MID 48
#define VOC_IN 88
#define VOC_BLOCKS 4
#define VOC_KERNEL 7
#define OLA_TAIL 212

static double now_s(void) {
    struct timespec t;
    clock_gettime(CLOCK_MONOTONIC, &t);
    return (double)t.tv_sec + 1e-9 * (double)t.tv_nsec;
}

static void *xalloc(size_t n) {
    void *p = malloc(n);
    if (!p) { fprintf(stderr, "oom\n"); exit(1); }
    memset(p, 0, n);
    return p;
}

static float frand(void) {
    static uint32_t s = 12345u;
    s = s * 1664525u + 1013904223u;
    return (float)((int32_t)(s >> 8) % 2001 - 1000) / 1000.0f * 0.05f;
}

/* ---- int8 dot products -------------------------------------------------- */
static inline int32_t dot_i8_scalar(const int8_t *a, const int8_t *b, int n) {
    int32_t s = 0;
    for (int i = 0; i < n; i++) s += (int32_t)a[i] * (int32_t)b[i];
    return s;
}

#ifdef __ARM_NEON
static inline int32_t dot_i8_neon(const int8_t *a, const int8_t *b, int n) {
    int32x4_t acc = vdupq_n_s32(0);
    int i = 0;
    for (; i + 8 <= n; i += 8) {
        int16x8_t p = vmull_s8(vld1_s8(a + i), vld1_s8(b + i));
        acc = vaddq_s32(acc, vmovl_s16(vget_low_s16(p)));
        acc = vaddq_s32(acc, vmovl_s16(vget_high_s16(p)));
    }
    /* ARMv7 has no vaddvq: reduce horizontally with vpadd instead. */
    int32x2_t h = vadd_s32(vget_low_s32(acc), vget_high_s32(acc));
    h = vpadd_s32(h, h);
    int32_t s = vget_lane_s32(h, 0);
    for (; i < n; i++) s += (int32_t)a[i] * (int32_t)b[i];
    return s;
}
#endif

static inline int32_t dot_i8(const int8_t *a, const int8_t *b, int n) {
#ifdef __ARM_NEON
    return dot_i8_neon(a, b, n);
#else
    return dot_i8_scalar(a, b, n);
#endif
}

/* A linear layer: weights [rows x cols] int8, per-row scale. */
typedef struct {
    int rows, cols;
    int8_t *w;
    float *scale;
} qlin;

static void qlin_init(qlin *q, int rows, int cols) {
    q->rows = rows; q->cols = cols;
    q->w = xalloc((size_t)rows * cols);
    q->scale = xalloc(sizeof(float) * (size_t)rows);
    float *tmp = xalloc(sizeof(float) * (size_t)cols);
    for (int r = 0; r < rows; r++) {
        float amax = 0.0f;
        for (int c = 0; c < cols; c++) { tmp[c] = frand(); if (fabsf(tmp[c]) > amax) amax = fabsf(tmp[c]); }
        q->scale[r] = amax > 0 ? amax / 127.0f : 1.0f;
        for (int c = 0; c < cols; c++) q->w[(size_t)r * cols + c] = (int8_t)lrintf(tmp[c] / q->scale[r]);
    }
    free(tmp);
}

/* out[t][r] = dot(quant(x[t]), w[r]) * sx[t] * sw[r] */
static void qlin_forward(const qlin *q, const float *x, int T, float *out) {
    int8_t *xq = xalloc((size_t)T * q->cols);
    float *sx = xalloc(sizeof(float) * (size_t)T);
    for (int t = 0; t < T; t++) {
        const float *row = x + (size_t)t * q->cols;
        float amax = 0.0f;
        for (int c = 0; c < q->cols; c++) if (fabsf(row[c]) > amax) amax = fabsf(row[c]);
        sx[t] = amax > 0 ? amax / 127.0f : 1.0f;
        for (int c = 0; c < q->cols; c++) xq[(size_t)t * q->cols + c] = (int8_t)lrintf(row[c] / sx[t]);
    }
    for (int t = 0; t < T; t++) {
        for (int r = 0; r < q->rows; r++) {
            int32_t acc = dot_i8(xq + (size_t)t * q->cols, q->w + (size_t)r * q->cols, q->cols);
            out[(size_t)t * q->rows + r] = (float)acc * sx[t] * q->scale[r];
        }
    }
    free(xq); free(sx);
}

/* fp32 linear, for the comparison run. */
typedef struct { int rows, cols; float *w; } flin;

static void flin_init(flin *f, int rows, int cols) {
    f->rows = rows; f->cols = cols;
    f->w = xalloc(sizeof(float) * (size_t)rows * cols);
    for (int i = 0; i < rows * cols; i++) f->w[i] = frand();
}

static void flin_forward(const flin *f, const float *x, int T, float *out) {
    for (int t = 0; t < T; t++) {
        const float *row = x + (size_t)t * f->cols;
        for (int r = 0; r < f->rows; r++) {
            const float *w = f->w + (size_t)r * f->cols;
            float acc = 0.0f;
#ifdef __ARM_NEON
            float32x4_t a = vdupq_n_f32(0.0f);
            int c = 0;
            for (; c + 4 <= f->cols; c += 4)
                a = vmlaq_f32(a, vld1q_f32(row + c), vld1q_f32(w + c));
            float32x2_t h = vadd_f32(vget_low_f32(a), vget_high_f32(a));
            h = vpadd_f32(h, h);
            acc = vget_lane_f32(h, 0);
            for (; c < f->cols; c++) acc += row[c] * w[c];
#else
            for (int c = 0; c < f->cols; c++) acc += row[c] * w[c];
#endif
            out[(size_t)t * f->rows + r] = acc;
        }
    }
}

static void layer_norm(float *x, int T, int C) {
    for (int t = 0; t < T; t++) {
        float *row = x + (size_t)t * C, m = 0.0f, v = 0.0f;
        for (int c = 0; c < C; c++) m += row[c];
        m /= (float)C;
        for (int c = 0; c < C; c++) { float d = row[c] - m; v += d * d; }
        v = 1.0f / sqrtf(v / (float)C + 1e-5f);
        for (int c = 0; c < C; c++) row[c] = (row[c] - m) * v;
    }
}

static void silu(float *x, int n) {
    for (int i = 0; i < n; i++) x[i] = x[i] / (1.0f + expf(-x[i]));
}

/* Causal sliding-window attention with sink tokens, one block loop.
 * q/k/v are [T x heads x head_dim]; the K/V cache is [heads x window x head_dim]. */
static void swa_attention(const float *q, const float *k, const float *v, float *out,
                          int T, int heads, int head_dim, int window, int sinks) {
    const int keys = sinks + window;
    float *scores = xalloc(sizeof(float) * (size_t)keys);
    for (int t = 0; t < T; t++) {
        for (int h = 0; h < heads; h++) {
            const float *qh = q + ((size_t)t * heads + h) * head_dim;
            for (int s = 0; s < keys; s++) {
                /* cache rows are [h * window + (s - sinks)] for real keys */
                int idx = s - sinks; if (idx < 0) idx = 0;
                const float *kh = k + ((size_t)h * window + (idx % window)) * head_dim;
                float acc = 0.0f;
                for (int d = 0; d < head_dim; d++) acc += qh[d] * kh[d];
                scores[s] = acc * (1.0f / sqrtf((float)head_dim));
            }
            float mx = scores[0];
            for (int s = 1; s < keys; s++) if (scores[s] > mx) mx = scores[s];
            float sum = 0.0f;
            for (int s = 0; s < keys; s++) { scores[s] = expf(scores[s] - mx); sum += scores[s]; }
            float inv = 1.0f / sum;
            float *oh = out + ((size_t)t * heads + h) * head_dim;
            for (int d = 0; d < head_dim; d++) oh[d] = 0.0f;
            for (int s = 0; s < keys; s++) {
                int idx = s - sinks; if (idx < 0) idx = 0;
                const float *vh = v + ((size_t)h * window + (idx % window)) * head_dim;
                float g = scores[s] * inv;
                for (int d = 0; d < head_dim; d++) oh[d] += g * vh[d];
            }
        }
    }
    free(scores);
}

/* ---- one transformer block, int8 projections ---------------------------- */
typedef struct {
    int dim, heads, head_dim, window, sinks, loops, ffn;
    qlin qkv[8], out_proj[8], gate_up[8], down[8];
    flin fqkv[8], fout[8], fgate[8], fdown[8];
} xsa_block;

static void xsa_init(xsa_block *b, int dim, int heads, int window, int sinks, int loops, int ffn) {
    b->dim = dim; b->heads = heads; b->head_dim = dim / heads;
    b->window = window; b->sinks = sinks; b->loops = loops; b->ffn = ffn;
    for (int l = 0; l < loops; l++) {
        qlin_init(&b->qkv[l], 3 * dim, dim);
        qlin_init(&b->out_proj[l], dim, dim);
        qlin_init(&b->gate_up[l], 2 * ffn, dim);
        qlin_init(&b->down[l], dim, ffn);
        flin_init(&b->fqkv[l], 3 * dim, dim);
        flin_init(&b->fout[l], dim, dim);
        flin_init(&b->fgate[l], 2 * ffn, dim);
        flin_init(&b->fdown[l], dim, ffn);
    }
}

static void xsa_forward(const xsa_block *b, float *x, int T, int use_int8, float *scratch) {
    const int dim = b->dim, ffn = b->ffn;
    float *qkv = scratch;                       /* T x 3dim */
    float *proj = qkv + (size_t)T * 3 * dim;    /* T x dim */
    float *gate = proj + (size_t)T * dim;       /* T x 2ffn */
    float *mid = gate + (size_t)T * 2 * ffn;    /* T x ffn */
    float *attn = mid + (size_t)T * ffn;        /* T x dim */

    for (int l = 0; l < b->loops; l++) {
        layer_norm(x, T, dim);
        if (use_int8) qlin_forward(&b->qkv[l], x, T, qkv);
        else flin_forward(&b->fqkv[l], x, T, qkv);

        /* split q,k,v views; k/v are cached, so only their layout matters here */
        const float *q = qkv;
        const float *k = qkv + dim;
        const float *v = qkv + 2 * dim;
        swa_attention(q, k, v, attn, T, b->heads, b->head_dim, b->window, b->sinks);

        if (use_int8) qlin_forward(&b->out_proj[l], attn, T, proj);
        else flin_forward(&b->fout[l], attn, T, proj);
        for (int i = 0; i < T * dim; i++) x[i] += proj[i];

        layer_norm(x, T, dim);
        if (use_int8) qlin_forward(&b->gate_up[l], x, T, gate);
        else flin_forward(&b->fgate[l], x, T, gate);
        for (int t = 0; t < T; t++)
            for (int i = 0; i < ffn; i++)
                mid[(size_t)t * ffn + i] = gate[(size_t)t * 2 * ffn + i] / (1.0f + expf(-gate[(size_t)t * 2 * ffn + i])) * gate[(size_t)t * 2 * ffn + ffn + i];
        if (use_int8) qlin_forward(&b->down[l], mid, T, proj);
        else flin_forward(&b->fdown[l], mid, T, proj);
        for (int i = 0; i < T * dim; i++) x[i] += proj[i];
    }
}

/* ---- vocoder ------------------------------------------------------------ */
static void fft_radix2(float *re, float *im, int n, int inverse) {
    for (int i = 1, j = 0; i < n; i++) {
        int bit = n >> 1;
        for (; j & bit; bit >>= 1) j ^= bit;
        j ^= bit;
        if (i < j) { float tr = re[i]; re[i] = re[j]; re[j] = tr;
                     float ti = im[i]; im[i] = im[j]; im[j] = ti; }
    }
    for (int len = 2; len <= n; len <<= 1) {
        float ang = (inverse ? 2.0f : -2.0f) * 3.14159265358979f / (float)len;
        float wr = cosf(ang), wi = sinf(ang);
        for (int i = 0; i < n; i += len) {
            float cr = 1.0f, ci = 0.0f;
            for (int k = 0; k < len / 2; k++) {
                int a = i + k, b = a + len / 2;
                float xr = re[b] * cr - im[b] * ci;
                float xi = re[b] * ci + im[b] * cr;
                re[b] = re[a] - xr; im[b] = im[a] - xi;
                re[a] += xr; im[a] += xi;
                float nr = cr * wr - ci * wi;
                ci = cr * wi + ci * wr; cr = nr;
            }
        }
    }
    if (inverse) for (int i = 0; i < n; i++) { re[i] /= (float)n; im[i] /= (float)n; }
}

static void conv_depthwise(const float *x, const float *w, float *out, int C, int T, int K, int dil) {
    for (int c = 0; c < C; c++)
        for (int t = 0; t < T; t++) {
            float acc = 0.0f;
            for (int k = 0; k < K; k++) {
                int s = t - (K - 1 - k) * dil;
                if (s >= 0) acc += x[(size_t)s * C + c] * w[c * K + k];
            }
            out[(size_t)t * C + c] = acc;
        }
}

/* One frame of vocoder work: the four ConvNeXt blocks, the head stack and the
 * analysis/synthesis pair, at the released shapes. Buffers are reused across
 * calls, so this measures steady-state per-frame cost. */
typedef struct {
    qlin stem, pw1, pw2, head0, head2, phi, bap;
    float *dw;
    float *buf, *tmp, *re, *im;
} vocoder;

static void voc_init(vocoder *v) {
    qlin_init(&v->stem, VOC_DIM, VOC_IN * 5);
    qlin_init(&v->pw1, VOC_MID, VOC_DIM);
    qlin_init(&v->pw2, VOC_DIM, VOC_MID);
    qlin_init(&v->head0, VOC_HEAD_MID, VOC_DIM);
    qlin_init(&v->head2, 3 * N_BINS, VOC_HEAD_MID);
    qlin_init(&v->phi, N_BINS * 2, N_MCEP);
    qlin_init(&v->bap, N_BINS, N_BAP);
    v->dw = xalloc(sizeof(float) * VOC_DIM * VOC_KERNEL * VOC_BLOCKS);
    v->buf = xalloc(sizeof(float) * VOC_DIM);
    v->tmp = xalloc(sizeof(float) * (VOC_DIM + VOC_MID + VOC_DIM));
    v->re = xalloc(sizeof(float) * WIN_OUT);
    v->im = xalloc(sizeof(float) * WIN_OUT);
}

static void voc_frame(vocoder *v, const float *frame, float *audio_out) {
    /* stem: 88 -> 120 over a kernel-5 window */
    float stem_in[VOC_IN * 5];
    memcpy(stem_in, frame, sizeof(float) * VOC_IN * 5);
    qlin_forward(&v->stem, stem_in, 1, v->buf);

    const int dils[VOC_BLOCKS] = {1, 2, 4, 8};
    for (int b = 0; b < VOC_BLOCKS; b++) {
        conv_depthwise(v->buf, v->dw + b * VOC_DIM * VOC_KERNEL, v->tmp, VOC_DIM, 1, VOC_KERNEL, dils[b]);
        qlin_forward(&v->pw1, v->tmp, 1, v->tmp + VOC_DIM);
        silu(v->tmp + VOC_DIM, VOC_MID);
        qlin_forward(&v->pw2, v->tmp + VOC_DIM, 1, v->tmp + VOC_DIM + VOC_MID);
        for (int i = 0; i < VOC_DIM; i++) v->buf[i] += v->tmp[VOC_DIM + VOC_MID + i];
    }

    float h0[VOC_HEAD_MID];
    qlin_forward(&v->head0, v->buf, 1, h0);
    float raw[3 * N_BINS];
    qlin_forward(&v->head2, h0, 1, raw);

    float env[N_BINS * 2];
    qlin_forward(&v->phi, frame, 1, env);
    float aper[N_BINS];
    qlin_forward(&v->bap, frame, 1, aper);

    /* analysis/synthesis pair at n=512, twice per frame in the model */
    for (int i = 0; i < WIN_OUT; i++) { v->re[i] = frame[i % (VOC_IN)]; v->im[i] = 0.0f; }
    fft_radix2(v->re, v->im, WIN_OUT, 0);
    for (int i = 0; i < WIN_OUT; i++) { v->re[i] += raw[i % (3 * N_BINS)]; v->im[i] += env[i % (2 * N_BINS)]; }
    fft_radix2(v->re, v->im, WIN_OUT, 1);
    for (int i = 0; i < HOP; i++) audio_out[i] = v->re[i] + aper[i % N_BINS] + h0[i % VOC_HEAD_MID];
}

/* ---- driver ------------------------------------------------------------- */
int main(int argc, char **argv) {
    int seconds = argc > 1 ? atoi(argv[1]) : 10;
    int F = argc > 2 ? atoi(argv[2]) : 8;          /* decoder frames per chunk */
    int pps = argc > 3 ? atoi(argv[3]) : 13;       /* phonemes per audio second */
    if (seconds <= 0 || F <= 0 || pps <= 0) { fprintf(stderr, "bad args\n"); return 2; }

    const int frames = FRAME_HZ * seconds;
    const int phonemes = pps * seconds;
    const int enc_chunk = 4;
    const int dec_chunks = (frames + F - 1) / F;

    xsa_block enc, dec;
    xsa_init(&enc, ENC_DIM, ENC_HEADS, ENC_WINDOW, ENC_SINKS, ENC_LOOPS, ENC_FFN);
    xsa_init(&dec, DEC_DIM, DEC_HEADS, DEC_WINDOW, DEC_SINKS, DEC_LOOPS, DEC_FFN);
    qlin head;
    qlin_init(&head, OUT_DIM, DEC_DIM);
    vocoder voc;
    voc_init(&voc);

    float *enc_x = xalloc(sizeof(float) * enc_chunk * ENC_DIM);
    float *dec_x = xalloc(sizeof(float) * F * DEC_DIM);
    float *head_out = xalloc(sizeof(float) * F * OUT_DIM);
    float *enc_scratch = xalloc(sizeof(float) * (size_t)enc_chunk * (3 * ENC_DIM + ENC_DIM + 2 * ENC_FFN + ENC_FFN + ENC_DIM) * 4 + 4096);
    float *dec_scratch = xalloc(sizeof(float) * (size_t)F * (3 * DEC_DIM + DEC_DIM + 2 * DEC_FFN + DEC_FFN + DEC_DIM) * 4 + 4096);
    float *frame = xalloc(sizeof(float) * VOC_IN * 5);
    float *audio = xalloc(sizeof(float) * HOP);
    for (int i = 0; i < enc_chunk * ENC_DIM; i++) enc_x[i] = frand();
    for (int i = 0; i < F * DEC_DIM; i++) dec_x[i] = frand();

    double t_enc = 0, t_dec = 0, t_head = 0, t_voc = 0;

    /* warm up once per group so the first-touch page faults stay out */
    xsa_forward(&enc, enc_x, enc_chunk, 1, enc_scratch);
    xsa_forward(&dec, dec_x, F, 1, dec_scratch);
    qlin_forward(&head, dec_x, F, head_out);
    voc_frame(&voc, frame, audio);

    double t0 = now_s();
    for (int c = 0; c < (phonemes + enc_chunk - 1) / enc_chunk; c++)
        xsa_forward(&enc, enc_x, enc_chunk, 1, enc_scratch);
    t_enc = now_s() - t0;

    t0 = now_s();
    for (int c = 0; c < dec_chunks; c++)
        xsa_forward(&dec, dec_x, F, 1, dec_scratch);
    t_dec = now_s() - t0;

    t0 = now_s();
    for (int c = 0; c < dec_chunks; c++) qlin_forward(&head, dec_x, F, head_out);
    t_head = now_s() - t0;

    t0 = now_s();
    for (int f = 0; f < frames; f++) voc_frame(&voc, frame, audio);
    t_voc = now_s() - t0;

    /* fp32 comparison for the decoder group, the dominant one */
    double t_dec_f32 = 0;
    t0 = now_s();
    for (int c = 0; c < dec_chunks; c++) xsa_forward(&dec, dec_x, F, 0, dec_scratch);
    t_dec_f32 = now_s() - t0;

    const double total = t_enc + t_dec + t_head + t_voc;
    printf("chotu probe: %d s of audio, %d frames/chunk, %d phonemes/s\n", seconds, F, pps);
    printf("  encoder  %8.1f ms  (%5.1f%%)\n", t_enc * 1e3, 100.0 * t_enc / total);
    printf("  decoder  %8.1f ms  (%5.1f%%)   fp32 %8.1f ms\n", t_dec * 1e3, 100.0 * t_dec / total, t_dec_f32 * 1e3);
    printf("  head     %8.1f ms  (%5.1f%%)\n", t_head * 1e3, 100.0 * t_head / total);
    printf("  vocoder  %8.1f ms  (%5.1f%%)\n", t_voc * 1e3, 100.0 * t_voc / total);
    printf("  total    %8.1f ms  -> RTF %.3f  (%.1fx realtime)\n", total * 1e3, total / seconds, (double)seconds / total);
    return 0;
}
