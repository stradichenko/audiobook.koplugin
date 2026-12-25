/* chotu_voc.c -- Chotu-TTS v0.3 streaming vocoder. See chotu_voc.h.
 *
 * Mirrors _vocoder_stream in the released export: the same feature stack, the
 * same stem gather, the same per-block buffer bookkeeping, and the same
 * harmonic source with a phase that carries across calls. The analysis and
 * synthesis transforms are the runtime's radix-2 FFT rather than the graph's
 * radix-16x32 tables; both compute the same DFT to float precision.
 */
#include <math.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#include "chotu_voc.h"
#include "chotu_kernels.h"
#include "kok_fft.h"

#define SQ2 0.7071067811865476f
#define TWO_PI 6.283185307179586f

static float gelu_erf(float x) { return 0.5f * x * (1.0f + erff(x * SQ2)); }
static float sigmoidf(float x) { return 1.0f / (1.0f + expf(-x)); }
static float silu_(float x) { return x / (1.0f + expf(-x)); }

/* Layer norm over the channel axis of a [T][C] block. */
static void channel_norm(float *x, const float *g, const float *b, int T, int C) {
    for (int t = 0; t < T; t++) {
        float *row = x + (size_t)t * C;
        float m = 0.0f, v = 0.0f;
        for (int c = 0; c < C; c++) m += row[c];
        m /= (float)C;
        for (int c = 0; c < C; c++) { float d = row[c] - m; v += d * d; }
        v = 1.0f / sqrtf(v / (float)C + 1e-5f);
        for (int c = 0; c < C; c++) row[c] = (row[c] - m) * v * g[c] + b[c];
    }
}

static void lin_apply(const chotu_lin *L, const float *x, int T, float *y,
                      int8_t *xq, float *sx) {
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

/* ---- weight resolution ------------------------------------------------- */
static int get_lin(const chotu_blob *b, const char *w, const char *bias, int out, int in,
                   chotu_lin *L) {
    chotu_tensor t;
    memset(L, 0, sizeof *L);
    L->out = out;
    L->in = in;
    if (chotu_blob_find(b, w, &t) != 0) { fprintf(stderr, "chotu_voc: missing %s\n", w); return -1; }
    if ((long)t.count != (long)out * in) {
        fprintf(stderr, "chotu_voc: %s has %u, expected %d\n", w, t.count, out * in);
        return -1;
    }
    if (t.dtype == CHOTU_DT_I8) { L->w_i8 = (const int8_t *)t.values; L->scales = t.scales; }
    else L->w_f32 = (const float *)t.values;
    if (chotu_blob_find(b, bias, &t) != 0) { fprintf(stderr, "chotu_voc: missing %s\n", bias); return -1; }
    L->bias = (const float *)t.values;
    return 0;
}

static int get_f32_into(const chotu_blob *b, const char *name, long count, float *out) {
    chotu_tensor t;
    if (chotu_blob_find(b, name, &t) != 0) { fprintf(stderr, "chotu_voc: missing %s\n", name); return -1; }
    if ((long)t.count != count) { fprintf(stderr, "chotu_voc: %s size\n", name); return -1; }
    memcpy(out, t.values, sizeof(float) * (size_t)count);
    return 0;
}

static int get_f32(const chotu_blob *b, const char *name, long count, const float **out) {
    chotu_tensor t;
    if (chotu_blob_find(b, name, &t) != 0) { fprintf(stderr, "chotu_voc: missing %s\n", name); return -1; }
    if ((long)t.count != count) { fprintf(stderr, "chotu_voc: %s size\n", name); return -1; }
    *out = (const float *)t.values;
    return 0;
}

int chotu_voc_init(chotu_voc *v, const chotu_blob *b, int max_frames) {
    memset(v, 0, sizeof *v);
    const int32_t *d = b->dims;
    v->dim = d[CH_D_VOC_DIM];
    v->mid = d[CH_D_VOC_MID];
    v->head_mid = d[CH_D_VOC_HEAD];
    v->n_bins = d[CH_D_BINS];
    v->win = d[CH_D_WIN_OUT];
    v->hop = d[CH_D_HOP];
    v->ola_tail = d[CH_D_OLA];
    v->n_mcep = d[CH_D_N_MCEP];
    v->n_bap = d[CH_D_N_BAP];
    v->n_latent = d[CH_D_N_LATENT];
    v->max_frames = max_frames;

    const int in_dim = 2 + v->n_mcep + v->n_bap + v->n_latent + 1;   /* 88 */
    const int spk_dim = d[CH_D_VOICE] - d[CH_D_ENC_DIM];
    v->spk_offset = d[CH_D_ENC_DIM];

    if (get_lin(b, "voc.stem.w", "voc.stem.b", v->dim, in_dim * 5, &v->stem)) return -1;
    if (get_f32(b, "voc.stem.norm.w", v->dim, &v->stem_norm_w)) return -1;
    if (get_f32(b, "voc.stem.norm.b", v->dim, &v->stem_norm_b)) return -1;
    for (int i = 0; i < CHOTU_VOC_BLOCKS; i++) {
        char wname[64], bname[64];
        snprintf(wname, sizeof wname, "voc.block%d.pw1.w", i);
        snprintf(bname, sizeof bname, "voc.block%d.pw1.b", i);
        if (get_lin(b, wname, bname, v->mid, v->dim, &v->pw1[i])) return -1;
        snprintf(wname, sizeof wname, "voc.block%d.pw2.w", i);
        snprintf(bname, sizeof bname, "voc.block%d.pw2.b", i);
        if (get_lin(b, wname, bname, v->dim, v->mid, &v->pw2[i])) return -1;
        snprintf(wname, sizeof wname, "voc.block%d.dwconv.w", i);
        if (get_f32(b, wname, (long)v->dim * 7, &v->dw_w[i])) return -1;
        snprintf(bname, sizeof wname, "voc.block%d.dwconv.b", i);
        if (get_f32(b, bname, v->dim, &v->dw_b[i])) return -1;
        snprintf(wname, sizeof wname, "voc.block%d.norm.w", i);
        if (get_f32(b, wname, v->dim, &v->blk_norm_w[i])) return -1;
        snprintf(wname, sizeof wname, "voc.block%d.norm.b", i);
        if (get_f32(b, wname, v->dim, &v->blk_norm_b[i])) return -1;
    }
    if (get_f32(b, "voc.out_norm.w", v->dim, &v->out_norm_w)) return -1;
    if (get_f32(b, "voc.out_norm.b", v->dim, &v->out_norm_b)) return -1;
    if (get_lin(b, "voc.film.0.w", "voc.film.0.b", d[CH_D_FILM_HIDDEN], spk_dim, &v->film0)) return -1;
    if (get_lin(b, "voc.film.2.w", "voc.film.2.b",
                CHOTU_VOC_BLOCKS * 2 * v->dim, d[CH_D_FILM_HIDDEN], &v->film2)) return -1;
    if (get_lin(b, "voc.head0.w", "voc.head0.b", v->head_mid, v->dim, &v->head0)) return -1;
    if (get_lin(b, "voc.head2.w", "voc.head2.b", 3 * v->n_bins, v->head_mid, &v->head2)) return -1;
    if (get_lin(b, "voc.tilt.w", "voc.tilt.b", 1, v->dim, &v->tilt)) return -1;
    if (get_lin(b, "voc.creak.w", "voc.creak.b", 1, v->head_mid, &v->creak)) return -1;
    if (get_f32(b, "voc.phi", (long)v->n_mcep * 2 * v->n_bins, &v->phi)) return -1;
    if (get_f32(b, "voc.bap", (long)v->n_bap * v->n_bins, &v->bap_mat)) return -1;
    if (get_f32(b, "voc.w_sqrt", v->win, &v->w_sqrt)) return -1;
    if (get_f32(b, "voc.win_n", v->win, &v->win_n)) return -1;

    chotu_tensor t;
    if (chotu_blob_find(b, "voc.noise_re", &t)) return -1;
    v->noise_frames = (int)t.dims[0];
    v->noise_re = (const float *)t.values;
    if (get_f32(b, "voc.noise_im", (long)v->noise_frames * v->n_bins, &v->noise_im)) return -1;
    if (chotu_blob_find(b, "voc.creak_re", &t)) return -1;
    v->creak_frames = (int)t.dims[0];
    v->creak_re = (const float *)t.values;
    if (get_f32(b, "voc.creak_im", (long)v->creak_frames * v->n_bins, &v->creak_im)) return -1;

    if (chotu_blob_find(b, "voc.min_phase", &t)) return -1;
    v->min_phase_scale = ((const float *)t.values)[0];

    /* output-head de-normalisation, shared with the predictor's split */
    if (chotu_blob_find(b, "lf0_mean", &t)) return -1;
    v->lf0_mean = ((const float *)t.values)[0];
    if (chotu_blob_find(b, "lf0_std", &t)) return -1;
    v->lf0_std = ((const float *)t.values)[0];
    if (get_f32_into(b, "mcep_mean", v->n_mcep, v->mcep_mean)) return -1;
    if (get_f32_into(b, "mcep_std", v->n_mcep, v->mcep_std)) return -1;

    v->fft_mem = (float *)calloc((size_t)kok_fft_mem_floats(v->win), sizeof(float));
    v->fft = calloc(1, sizeof(kok_fft));
    if (!v->fft_mem || !v->fft) return -1;
    if (kok_fft_init((kok_fft *)v->fft, v->win, v->fft_mem)) return -1;

    /* Per-step scratches, sized for the largest chunk the predictor accepts. */
    size_t T = (size_t)max_frames + 8;
    size_t need = 0;
    need += T * (size_t)in_dim;                  /* feat, per frame */
    need += (T + 4) * (size_t)in_dim;            /* s_cat */
    need += T * (size_t)(in_dim * 5);            /* unfold */
    need += T * (size_t)v->dim * 4;              /* h, hnorm, residual, norm scratch */
    need += T * (size_t)v->mid * 2;              /* pw1 out, mid */
    need += T * (size_t)(v->head_mid + 3 * v->n_bins + 2 * v->n_bins + 2);
    need += T * (size_t)(v->win * 4);            /* re, im, frame, yframe */
    need += T * (size_t)(v->n_mcep + v->n_bap + 6);
    need += (T + 48) * (size_t)v->dim;           /* convolution staging */
    need += (size_t)CHOTU_VOC_BLOCKS * 2 * v->dim;
    need += (T * 8 * (size_t)v->dim) / 4 + 64;
    need += T * 8;
    need += 8192;
    v->arena = (float *)calloc(need, sizeof(float));
    if (!v->arena) return -1;
    v->arena_floats = need;
    return 0;
}

void chotu_voc_free(chotu_voc *v) {
    free(v->arena);
    free(v->fft_mem);
    free(v->fft);
    v->arena = NULL; v->fft_mem = NULL; v->fft = NULL;
}

void chotu_voc_state_init(const chotu_voc *v, chotu_voc_state *s) {
    memset(s, 0, sizeof *s);
    (void)v;
}

/* 512-point real FFT: bins 0..256 of the complex transform of a real frame. */
static void rfft512(const kok_fft *f, const float *x, float *re, float *im, int n) {
    memcpy(re, x, sizeof(float) * (size_t)n);
    memset(im, 0, sizeof(float) * (size_t)n);
    kok_fft_forward(f, re, im);
}

/* Inverse from the positive-frequency bins, using conjugate symmetry. */
static void irfft512(const kok_fft *f, const float *re_in, const float *im_in,
                     float *out, int n) {
    const int nb = n / 2 + 1;
    float *re = out, *im = out + n;
    for (int k = 1; k < n; k++) {
        if (k < nb) { re[k] = re_in[k]; im[k] = im_in[k]; }
        else { int src = n - k; re[k] = re_in[src]; im[k] = -im_in[src]; }
    }
    kok_fft_inverse(f, re, im);
}

int chotu_voc_step(chotu_voc *v, const float *pred_raw, int t_all, int t_commit,
                   const float *voice, chotu_voc_state *s, float *out) {
    if (t_commit <= 0 || t_commit > v->max_frames || t_all < t_commit) return -1;
    const kok_fft *fft = (const kok_fft *)v->fft;
    const int C = v->dim, M = v->mid, H = v->head_mid, B = v->n_bins;
    const int in_dim = 2 + v->n_mcep + v->n_bap + v->n_latent + 1;
    const int T = t_commit;
    float *arena = v->arena;
    size_t off = 0;

    float *feat_all = arena + off; off += (size_t)t_all * in_dim;
    float *s_cat = arena + off; off += (size_t)(T + 4) * in_dim;
    float *unfold = arena + off; off += (size_t)T * in_dim * 5;
    float *h = arena + off; off += (size_t)T * C;
    float *hn = arena + off; off += (size_t)T * C;
    float *res = arena + off; off += (size_t)T * C;
    float *nscr = arena + off; off += (size_t)T * C;
    float *mid = arena + off; off += (size_t)T * M;
    float *mid2 = arena + off; off += (size_t)T * M;
    float *h48 = arena + off; off += (size_t)T * H;
    float *raw = arena + off; off += (size_t)T * 3 * B;
    float *re = arena + off; off += (size_t)T * v->win;
    float *im = arena + off; off += (size_t)T * v->win;
    float *frame = arena + off; off += (size_t)T * v->win;
    float *yframe = arena + off; off += (size_t)T * v->win;
    float *lf0 = arena + off; off += (size_t)T;
    float *v_c = arena + off; off += (size_t)T;
    float *p_start = arena + off; off += (size_t)T;
    float *mcep = arena + off; off += (size_t)T * v->n_mcep;
    float *bap = arena + off; off += (size_t)T * v->n_bap;
    float *film = arena + off; off += (size_t)CHOTU_VOC_BLOCKS * 2 * C;
    float *xcat = arena + off; off += (size_t)(T + 48) * C;
    int8_t *xq = (int8_t *)(arena + off); off += ((size_t)T * 8 * C + 3) / 4;
    float *sx = arena + off; off += (size_t)T * 8;
    float *projv = arena + off; off += (size_t)2 * B;
    if (off > v->arena_floats) return -1;

    /* ---- split the head output and build the feature stack ----------- */
    for (int f = 0; f < t_all; f++) {
        const float *p = pred_raw + (size_t)f * 88;
        float l0 = p[0] * v->lf0_std + v->lf0_mean;
        if (l0 < 3.85f) l0 = 3.85f;
        if (l0 > 6.2f) l0 = 6.2f;
        float voi = sigmoidf(p[1]);
        float *ft = feat_all + (size_t)f * in_dim;
        ft[0] = (l0 - 5.2f) * 2.5f;
        ft[1] = voi;
        for (int i = 0; i < v->n_mcep; i++)
            ft[2 + i] = (p[2 + i] * v->mcep_std[i] + v->mcep_mean[i]) * 0.25f;
        for (int i = 0; i < v->n_bap; i++)
            ft[2 + v->n_mcep + i] = 0.03f + 0.97f * sigmoidf(p[2 + v->n_mcep + i]);
        for (int i = 0; i < v->n_latent; i++)
            ft[2 + v->n_mcep + v->n_bap + i] = p[2 + v->n_mcep + v->n_bap + i];
        ft[2 + v->n_mcep + v->n_bap + v->n_latent] = p[87];
    }
    /* committed frames keep the split values for the rest of the chain */
    for (int f = 0; f < T; f++) {
        const float *p = pred_raw + (size_t)f * 88;
        float l0 = p[0] * v->lf0_std + v->lf0_mean;
        if (l0 < 3.85f) l0 = 3.85f;
        if (l0 > 6.2f) l0 = 6.2f;
        lf0[f] = l0;
        v_c[f] = sigmoidf(p[1]);
        if (v_c[f] < 0.0f) v_c[f] = 0.0f;
        if (v_c[f] > 1.0f) v_c[f] = 1.0f;
        for (int i = 0; i < v->n_mcep; i++)
            mcep[(size_t)f * v->n_mcep + i] = p[2 + i] * v->mcep_std[i] + v->mcep_mean[i];
        for (int i = 0; i < v->n_bap; i++)
            bap[(size_t)f * v->n_bap + i] = 0.03f + 0.97f * sigmoidf(p[2 + v->n_mcep + i]);
    }

    memcpy(s_cat, s->stem_buf, sizeof(float) * CHOTU_VOC_STEM_BUF * (size_t)in_dim);
    memcpy(s_cat + CHOTU_VOC_STEM_BUF * in_dim, feat_all, sizeof(float) * (size_t)T * in_dim);
    if (T < t_all)
        memcpy(s_cat + (size_t)(T + 3) * in_dim, feat_all + (size_t)T * in_dim,
               sizeof(float) * (size_t)in_dim);
    else
        memset(s_cat + (size_t)(T + 3) * in_dim, 0, sizeof(float) * (size_t)in_dim);
    memcpy(s->stem_buf, s_cat + (size_t)T * in_dim,
           sizeof(float) * CHOTU_VOC_STEM_BUF * (size_t)in_dim);

    for (int f = 0; f < T; f++)
        for (int k = 0; k < 5; k++)
            memcpy(unfold + ((size_t)f * 5 + (size_t)k) * in_dim,
                   s_cat + (size_t)(f + k) * in_dim, sizeof(float) * (size_t)in_dim);

    {
        const char *dir = (s->noise_pos == 0) ? getenv("CHOTU_DUMP_DIR") : NULL;
        if (dir) {
            char path[512];
            snprintf(path, sizeof path, "%s/voc_s_cat.bin", dir);
            FILE *f = fopen(path, "wb");
            if (f) { fwrite(s_cat, sizeof(float), (size_t)(T + 4) * in_dim, f); fclose(f); }
            snprintf(path, sizeof path, "%s/voc_unfold.bin", dir);
            f = fopen(path, "wb");
            if (f) { fwrite(unfold, sizeof(float), (size_t)T * in_dim * 5, f); fclose(f); }
        }
    }
    lin_apply(&v->stem, unfold, T, h, xq, sx);
    channel_norm(h, v->stem_norm_w, v->stem_norm_b, T, C);
    {
        const char *dir = (s->noise_pos == 0) ? getenv("CHOTU_DUMP_DIR") : NULL;
        if (dir) {
            char path[512];
            snprintf(path, sizeof path, "%s/voc_stem.bin", dir);
            FILE *f = fopen(path, "wb");
            if (f) { fwrite(h, sizeof(float), (size_t)T * C, f); fclose(f); }
        }
    }

    {
        int spk_dim = v->film0.in;
        const float *spk = voice + v->spk_offset;
        float fh[16];
        for (int r = 0; r < v->film0.out; r++) {
            float acc = v->film0.bias[r];
            const float *w = v->film0.w_f32 + (size_t)r * spk_dim;
            for (int c = 0; c < spk_dim; c++) acc += w[c] * spk[c];
            fh[r] = silu_(acc);
        }
        for (int r = 0; r < v->film2.out; r++) {
            float acc = v->film2.bias[r];
            const float *w = v->film2.w_f32 + (size_t)r * v->film0.out;
            for (int c = 0; c < v->film0.out; c++) acc += w[c] * fh[c];
            film[r] = acc;
        }
    }

    /* ---- four causal ConvNeXt blocks ---------------------------------- */
    {
        static const int dil[CHOTU_VOC_BLOCKS] = {1, 2, 4, 8};
        int buf_off = 0;
        for (int bi = 0; bi < CHOTU_VOC_BLOCKS; bi++) {
            const int pad_l = 6 * dil[bi];
            /* x_cat = [conv buffer | h] */
            for (int t = 0; t < pad_l; t++)
                memcpy(xcat + (size_t)t * C, s->conv_buf + (size_t)(buf_off + t) * C,
                       sizeof(float) * C);
            memcpy(xcat + (size_t)pad_l * C, h, sizeof(float) * (size_t)T * C);
            /* new buffer: the last pad_l frames of x_cat */
            memcpy(s->conv_buf + (size_t)buf_off * C,
                   xcat + (size_t)T * C, sizeof(float) * (size_t)pad_l * C);
            /* depthwise, causal: out[t] = sum_k w[c][k] * x_cat[t + k*d] */
            for (int t = 0; t < T; t++)
                for (int c = 0; c < C; c++) {
                    float a = 0.0f;
                    for (int k = 0; k < 7; k++)
                        a += v->dw_w[bi][(size_t)c * 7 + k] * xcat[(size_t)(t + k * dil[bi]) * C + c];
                    nscr[(size_t)t * C + c] = a + v->dw_b[bi][c];
                }
            channel_norm(nscr, v->blk_norm_w[bi], v->blk_norm_b[bi], T, C);
            for (int t = 0; t < T; t++)
                for (int c = 0; c < C; c++) {
                    float sc = film[((size_t)bi * 2 + 0) * C + c];
                    float sh = film[((size_t)bi * 2 + 1) * C + c];
                    nscr[(size_t)t * C + c] = nscr[(size_t)t * C + c] * (1.0f + sc) + sh;
                }
            lin_apply(&v->pw1[bi], nscr, T, mid, xq, sx);
            for (long i = 0; i < (long)T * M; i++) mid[i] = silu_(mid[i]);
            lin_apply(&v->pw2[bi], mid, T, mid2, xq, sx);
            for (long i = 0; i < (long)T * C; i++) h[i] += mid2[i];
            {
                const char *dir = (s->noise_pos == 0) ? getenv("CHOTU_DUMP_DIR") : NULL;
                if (dir) {
                    char path[512];
                    snprintf(path, sizeof path, "%s/voc_block%d.bin", dir, bi);
                    FILE *f = fopen(path, "wb");
                    if (f) { fwrite(h, sizeof(float), (size_t)T * C, f); fclose(f); }
                }
            }
            buf_off += pad_l;
        }
    }

    /* ---- heads -------------------------------------------------------- */
    memcpy(hn, h, sizeof(float) * (size_t)T * C);
    channel_norm(hn, v->out_norm_w, v->out_norm_b, T, C);
    float *tilt = res;   /* reuse T floats */
    lin_apply(&v->tilt, hn, T, tilt, xq, sx);
    lin_apply(&v->head0, hn, T, h48, xq, sx);
    for (long i = 0; i < (long)T * H; i++) h48[i] = gelu_erf(h48[i]);
    lin_apply(&v->head2, h48, T, raw, xq, sx);
    float *creak_raw = res + T;
    lin_apply(&v->creak, h48, T, creak_raw, xq, sx);

    {
        const char *dir = (s->noise_pos == 0) ? getenv("CHOTU_DUMP_DIR") : NULL;
        if (dir) {
            char path[512];
            struct { const char *n; const float *p; long count; } parts[] = {
                {"voc_hn", hn, (long)T * C},
                {"voc_raw", raw, (long)T * 3 * B},
                {"voc_tilt", tilt, T},
                {"voc_creak", creak_raw, T},
            };
            for (size_t i = 0; i < sizeof parts / sizeof parts[0]; i++) {
                snprintf(path, sizeof path, "%s/%s.bin", dir, parts[i].n);
                FILE *f = fopen(path, "wb");
                if (f) { fwrite(parts[i].p, sizeof(float), (size_t)parts[i].count, f); fclose(f); }
            }
        }
    }

    /* ---- harmonic source with continuous phase ------------------------ */
    {
        float phase = s->phase;
        for (int f = 0; f < T; f++) {
            float f0 = expf(lf0[f]);
            float omega = TWO_PI / 24000.0f * f0;
            p_start[f] = phase;
            phase += omega * (float)v->hop;
            phase -= TWO_PI * floorf(phase / TWO_PI);
        }
        s->phase = phase;
    }

    for (int f = 0; f < T; f++) {
        const float f0 = expf(lf0[f]);
        const float omega = TWO_PI / 24000.0f * f0;
        const float kn = fmaxf(1.0f, floorf(0.45f * 24000.0f / f0));
        const float r = 0.55f + 0.435f * sigmoidf(tilt[f] + 1.5f);
        const float r2 = r * r;
        const float rk = powf(r, kn);
        const float vv = v_c[f];
        float *fr = frame + (size_t)f * v->win;
        for (int i = 0; i < v->win; i++) {
            float th = p_start[f] + omega * v->win_n[i];
            float c1 = cosf(th);
            float num = r * c1 - r2 - (rk * r) * cosf((kn + 1.0f) * th) + (rk * r2) * cosf(kn * th);
            float den = 1.0f - 2.0f * r * c1 + r2;
            float rms = sqrtf(0.5f * r2 * (1.0f - rk * rk) / (1.0f - r2) + 1e-8f);
            fr[i] = (num / den) / rms * vv * v->w_sqrt[i];
        }
    }

    {
        const char *dir = (s->noise_pos == 0) ? getenv("CHOTU_DUMP_DIR") : NULL;
        if (dir) {
            char path[512];
            snprintf(path, sizeof path, "%s/voc_frames.bin", dir);
            FILE *f = fopen(path, "wb");
            if (f) { fwrite(frame, sizeof(float), (size_t)T * v->win, f); fclose(f); }
        }
    }

    /* ---- analysis, gains, synthesis ----------------------------------- */
    for (int f = 0; f < T; f++) {
        float *fr = frame + (size_t)f * v->win;
        float *rr = re + (size_t)f * v->win;
        float *ii = im + (size_t)f * v->win;
        rfft512(fft, fr, rr, ii, v->win);
    }
    {
        const char *dir = (s->noise_pos == 0) ? getenv("CHOTU_DUMP_DIR") : NULL;
        if (dir) {
            char path[512];
            snprintf(path, sizeof path, "%s/voc_re.bin", dir);
            FILE *f = fopen(path, "wb");
            if (f) { fwrite(re, sizeof(float), (size_t)T * v->win, f); fclose(f); }
            snprintf(path, sizeof path, "%s/voc_im.bin", dir);
            f = fopen(path, "wb");
            if (f) { fwrite(im, sizeof(float), (size_t)T * v->win, f); fclose(f); }
        }
    }
    for (int f = 0; f < T; f++) {
        int base = (s->noise_pos + f) * 7;
        int idx = ((base % v->noise_frames) + v->noise_frames) % v->noise_frames;
        int cidx = ((base % v->creak_frames) + v->creak_frames) % v->creak_frames;
        float cg = 0.15f * sigmoidf(creak_raw[f]) * v_c[f];
        float *rr = re + (size_t)f * v->win;
        float *ii = im + (size_t)f * v->win;
        const float *nre = v->noise_re + (size_t)idx * B;
        const float *nim = v->noise_im + (size_t)idx * B;
        const float *cre = v->creak_re + (size_t)cidx * B;
        const float *cim = v->creak_im + (size_t)cidx * B;
        for (int b = 0; b < B; b++) { rr[b] += cg * cre[b]; ii[b] += cg * cim[b]; }
        const float *g_re_d = raw + (size_t)f * 3 * B;
        const float *g_im_d = g_re_d + B;
        const float *log_n_d = g_im_d + B;
        const float *mc = mcep + (size_t)f * v->n_mcep;
        for (int b = 0; b < 2 * B; b++) projv[b] = 0.0f;
        for (int i = 0; i < v->n_mcep; i++)
            for (int b = 0; b < 2 * B; b++)
                projv[b] += mc[i] * v->phi[(size_t)i * 2 * B + b];
        float gate = sigmoidf((mc[0] - (-9.0f)) * 1.5f);
        for (int b = 0; b < B; b++) {
            float le = projv[b];
            if (le < -12.0f) le = -12.0f;
            if (le > 6.0f) le = 6.0f;
            float env = expf(le) * gate;
            float pm = projv[B + b] * v->min_phase_scale;
            float cp = cosf(pm), sp = sinf(pm);
            float gr = env * (1.0f + g_re_d[b]);
            float gi = env * g_im_d[b];
            float gr2 = gr * cp - gi * sp;
            float gi2 = gr * sp + gi * cp;
            float ap = 0.0f;
            for (int i = 0; i < v->n_bap; i++)
                ap += bap[(size_t)f * v->n_bap + i] * v->bap_mat[(size_t)i * B + b];
            if (ap < 0.03f) ap = 0.03f;
            if (ap > 1.0f) ap = 1.0f;
            float ln = log_n_d[b];
            if (ln < -4.0f) ln = -4.0f;
            if (ln > 3.0f) ln = 3.0f;
            float nm = env * (1.0f - v_c[f] * (1.0f - ap)) * expf(ln);
            float yr = rr[b] * gr2 - ii[b] * gi2 + nre[b] * nm;
            float yi = rr[b] * gi2 + ii[b] * gr2 + nim[b] * nm;
            rr[b] = yr;
            ii[b] = yi;
        }
        irfft512(fft, rr, ii, yframe + (size_t)f * v->win, v->win);
        for (int i = 0; i < v->win; i++) yframe[(size_t)f * v->win + i] *= v->w_sqrt[i];
    }

    /* ---- overlap-add -------------------------------------------------- */
    for (int f = 0; f < T; f++) {
        const float *yf = yframe + (size_t)f * v->win;
        float *dst = out + (size_t)f * v->hop;
        for (int i = 0; i < v->ola_tail; i++) {
            float tail = (f == 0) ? s->ola_tail[i] : yframe[(size_t)(f - 1) * v->win + v->hop + i];
            float v0 = yf[i] + tail;
            dst[i] = v0 > 0.99f ? 0.99f : (v0 < -0.99f ? -0.99f : v0);
        }
        for (int i = v->ola_tail; i < v->hop; i++) {
            float v0 = yf[i];
            dst[i] = v0 > 0.99f ? 0.99f : (v0 < -0.99f ? -0.99f : v0);
        }
    }
    memcpy(s->ola_tail, yframe + (size_t)(T - 1) * v->win + v->hop,
           sizeof(float) * (size_t)v->ola_tail);
    s->noise_pos += T;
    return 0;
}
