/* chotu_kernels.h -- shared inner loops for the Chotu-TTS runtime.
 *
 * The model's arithmetic is dominated by one shape: a chunk of frames against
 * the block weights, 80 times per second of audio. On the device this is
 * bound by weight traffic, not by arithmetic: the decoder's four tied blocks
 * are about 1 MB of fp32 weights, and a per-frame loop order re-reads all of
 * it once per frame. Walking one weight row against four frames keeps the row
 * in registers and the frame block in L1, which turns megabytes per frame into
 * megabytes per chunk.
 *
 * NEON on ARMv7 has no horizontal add, so the reduction is vpadd-based. The
 * summation order differs from a scalar dot (four partial sums), which is why
 * stage gates use correlations rather than byte equality.
 */
#ifndef CHOTU_KERNELS_H
#define CHOTU_KERNELS_H

#include <stddef.h>
#include <stdint.h>

#ifdef __ARM_NEON
#include <arm_neon.h>

static inline float chotu_hsum_f32(float32x4_t v) {
    float32x2_t h = vadd_f32(vget_low_f32(v), vget_high_f32(v));
    h = vpadd_f32(h, h);
    return vget_lane_f32(h, 0);
}
#endif

/* a . b over n elements. ARMv7 has no horizontal add, so the NEON path keeps
 * one vector accumulator and reduces once. The scalar path is the reference
 * used by host builds and by the stage gates. */
static inline float chotu_dot_f32(const float *a, const float *b, int n) {
    int i = 0;
    float s = 0.0f;
#ifdef __ARM_NEON
    float32x4_t acc = vdupq_n_f32(0.0f);
    for (; i + 4 <= n; i += 4)
        acc = vmlaq_f32(acc, vld1q_f32(a + i), vld1q_f32(b + i));
    s = chotu_hsum_f32(acc);
#endif
    for (; i < n; i++) s += a[i] * b[i];
    return s;
}

/* y[i] += g * x[i], for i in [0, n). */
static inline void chotu_axpy_f32(float *y, const float *x, float g, int n) {
    int i = 0;
#ifdef __ARM_NEON
    float32x4_t gv = vdupq_n_f32(g);
    for (; i + 4 <= n; i += 4) {
        float32x4_t yv = vld1q_f32(y + i);
        yv = vmlaq_f32(yv, gv, vld1q_f32(x + i));
        vst1q_f32(y + i, yv);
    }
#endif
    for (; i < n; i++) y[i] += g * x[i];
}

/* y[t][r] = x[t][.] . w[r][.] + bias[r], for t in [0, T), r in [0, out).
 * One pass over the weights per call, eight frames in registers. Each frame
 * keeps its own accumulator over the whole input row, so the result is the
 * same as the four-frame path. */
static inline void chotu_gemm_f32(float *y, const float *x, const float *w,
                                  const float *bias, int T, int in, int out) {
    for (int r = 0; r < out; r++) {
        const float *wr = w + (size_t)r * in;
        float b = bias[r];
        int t = 0;
#ifdef __ARM_NEON
        for (; t + 8 <= T; t += 8) {
            const float *x0 = x + (size_t)(t + 0) * in;
            const float *x1 = x + (size_t)(t + 1) * in;
            const float *x2 = x + (size_t)(t + 2) * in;
            const float *x3 = x + (size_t)(t + 3) * in;
            const float *x4 = x + (size_t)(t + 4) * in;
            const float *x5 = x + (size_t)(t + 5) * in;
            const float *x6 = x + (size_t)(t + 6) * in;
            const float *x7 = x + (size_t)(t + 7) * in;
            float32x4_t a0 = vdupq_n_f32(0.0f), a1 = a0, a2 = a0, a3 = a0;
            float32x4_t a4 = a0, a5 = a0, a6 = a0, a7 = a0;
            int c = 0;
            for (; c + 4 <= in; c += 4) {
                /* Cortex-A7 is in-order and the block weights do not fit L2,
                 * so a weight load stalls every iteration. Prefetch well ahead
                 * so the loads overlap the FMAs of earlier c steps. */
                __builtin_prefetch(wr + c + 64, 0, 1);
                float32x4_t wv = vld1q_f32(wr + c);
                a0 = vmlaq_f32(a0, vld1q_f32(x0 + c), wv);
                a1 = vmlaq_f32(a1, vld1q_f32(x1 + c), wv);
                a2 = vmlaq_f32(a2, vld1q_f32(x2 + c), wv);
                a3 = vmlaq_f32(a3, vld1q_f32(x3 + c), wv);
                a4 = vmlaq_f32(a4, vld1q_f32(x4 + c), wv);
                a5 = vmlaq_f32(a5, vld1q_f32(x5 + c), wv);
                a6 = vmlaq_f32(a6, vld1q_f32(x6 + c), wv);
                a7 = vmlaq_f32(a7, vld1q_f32(x7 + c), wv);
            }
            float s0 = chotu_hsum_f32(a0), s1 = chotu_hsum_f32(a1);
            float s2 = chotu_hsum_f32(a2), s3 = chotu_hsum_f32(a3);
            float s4 = chotu_hsum_f32(a4), s5 = chotu_hsum_f32(a5);
            float s6 = chotu_hsum_f32(a6), s7 = chotu_hsum_f32(a7);
            for (; c < in; c++) {
                float wc = wr[c];
                s0 += x0[c] * wc; s1 += x1[c] * wc;
                s2 += x2[c] * wc; s3 += x3[c] * wc;
                s4 += x4[c] * wc; s5 += x5[c] * wc;
                s6 += x6[c] * wc; s7 += x7[c] * wc;
            }
            y[(size_t)(t + 0) * out + r] = s0 + b;
            y[(size_t)(t + 1) * out + r] = s1 + b;
            y[(size_t)(t + 2) * out + r] = s2 + b;
            y[(size_t)(t + 3) * out + r] = s3 + b;
            y[(size_t)(t + 4) * out + r] = s4 + b;
            y[(size_t)(t + 5) * out + r] = s5 + b;
            y[(size_t)(t + 6) * out + r] = s6 + b;
            y[(size_t)(t + 7) * out + r] = s7 + b;
        }
        for (; t + 4 <= T; t += 4) {
            const float *x0 = x + (size_t)(t + 0) * in;
            const float *x1 = x + (size_t)(t + 1) * in;
            const float *x2 = x + (size_t)(t + 2) * in;
            const float *x3 = x + (size_t)(t + 3) * in;
            float32x4_t a0 = vdupq_n_f32(0.0f), a1 = a0, a2 = a0, a3 = a0;
            int c = 0;
            for (; c + 4 <= in; c += 4) {
                float32x4_t wv = vld1q_f32(wr + c);
                a0 = vmlaq_f32(a0, vld1q_f32(x0 + c), wv);
                a1 = vmlaq_f32(a1, vld1q_f32(x1 + c), wv);
                a2 = vmlaq_f32(a2, vld1q_f32(x2 + c), wv);
                a3 = vmlaq_f32(a3, vld1q_f32(x3 + c), wv);
            }
            float s0 = chotu_hsum_f32(a0), s1 = chotu_hsum_f32(a1);
            float s2 = chotu_hsum_f32(a2), s3 = chotu_hsum_f32(a3);
            for (; c < in; c++) {
                float wc = wr[c];
                s0 += x0[c] * wc; s1 += x1[c] * wc;
                s2 += x2[c] * wc; s3 += x3[c] * wc;
            }
            y[(size_t)(t + 0) * out + r] = s0 + b;
            y[(size_t)(t + 1) * out + r] = s1 + b;
            y[(size_t)(t + 2) * out + r] = s2 + b;
            y[(size_t)(t + 3) * out + r] = s3 + b;
        }
#endif
        for (; t < T; t++) {
            const float *xr = x + (size_t)t * in;
            float acc = 0.0f;
            for (int c = 0; c < in; c++) acc += xr[c] * wr[c];
            y[(size_t)t * out + r] = acc + b;
        }
    }
}

#endif
