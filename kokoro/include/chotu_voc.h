/* chotu_voc.h -- Chotu-TTS v0.3 streaming vocoder in C.
 *
 * Frames in at 80 Hz, audio out at 24 kHz. The chain is the released one:
 *
 *   head output (88 wide) -> feature stack -> im2col stem with a 3-frame
 *   history and a 1-frame lookahead -> four causal ConvNeXt blocks with
 *   per-block FiLM from the voice -> ChannelNorm and the two heads ->
 *   harmonic glottal source with a continuous phase -> 512-point analysis ->
 *   cepstral envelope and aperiodicity gains -> 512-point synthesis ->
 *   sqrt-window overlap-add with a 212-sample tail.
 *
 * Every piece of history is explicit in chotu_voc_state (stem buffer, per
 * block convolution buffers, phase, overlap-add tail, noise index), so the
 * caller can stop between chunks and resume exactly where it left off.
 */
#ifndef CHOTU_VOC_H
#define CHOTU_VOC_H

#include <stdint.h>

#include "chotu_meta.h"
#include "chotu_pred.h"

#define CHOTU_VOC_BLOCKS 4
#define CHOTU_VOC_CONV_BUF 90     /* sum of 6*dilation for dilations 1,2,4,8 */
#define CHOTU_VOC_STEM_BUF 3

typedef struct {
    int dim, mid, head_mid, n_bins, win, hop, ola_tail, n_mcep, n_bap, n_latent;
    float silence_gate_thresh, silence_gate_slope, min_phase_scale;
    float lf0_mean, lf0_std;
    float mcep_mean[64], mcep_std[64];
    int spk_offset;
    chotu_lin stem, head0, head2, tilt, creak;
    chotu_lin pw1[CHOTU_VOC_BLOCKS], pw2[CHOTU_VOC_BLOCKS];
    const float *stem_norm_w, *stem_norm_b;
    const float *dw_w[CHOTU_VOC_BLOCKS], *dw_b[CHOTU_VOC_BLOCKS];
    const float *blk_norm_w[CHOTU_VOC_BLOCKS], *blk_norm_b[CHOTU_VOC_BLOCKS];
    const float *out_norm_w, *out_norm_b;
    chotu_lin film0, film2;
    const float *phi, *bap_mat;
    const float *noise_re, *noise_im, *creak_re, *creak_im;
    int noise_frames, creak_frames;
    const float *w_sqrt, *win_n;
    float *fft_mem;
    void *fft;
    float *arena;
    size_t arena_floats;
    int max_frames;
} chotu_voc;

typedef struct {
    float stem_buf[CHOTU_VOC_STEM_BUF * 88];
    float conv_buf[CHOTU_VOC_CONV_BUF * 120];
    float phase;
    float ola_tail[212];
    int noise_pos;
} chotu_voc_state;

int chotu_voc_init(chotu_voc *v, const chotu_blob *b, int max_frames);
void chotu_voc_free(chotu_voc *v);
void chotu_voc_state_init(const chotu_voc *v, chotu_voc_state *s);

/* Consumes the predictor's raw 88-wide frames and appends
 * t_commit * hop samples to out. */
int chotu_voc_step(chotu_voc *v, const float *pred_raw, int t_all, int t_commit,
                   const float *voice, chotu_voc_state *s, float *out);

#endif
