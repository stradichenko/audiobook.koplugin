/* chotu_pred.h -- Chotu-TTS v0.3 streaming predictor in C.
 *
 * The predictor is the model's whole cost centre (about 73 percent of the
 * device's time, measured in dev/chotu-probe). It is a weight-tied looped
 * transformer applied twice: once over phonemes at the input rate, then over
 * 80 Hz frames. Both halves use the same block: sliding-window attention
 * (window + lookahead, two pinned sink slots), RoPE on queries and keys,
 * layer norm, SwiGLU feed-forward, and per-loop FiLM from the voice vector on
 * the frame half.
 *
 * The port is validated against kokoro/goldens/chotu-v03, which stores every
 * stage of three sentences call by call.
 *
 * All state is explicit: the caller passes the KV caches and positions, so a
 * sentence can be synthesised in any number of chunks and the device can stop
 * and resume between them.
 */
#ifndef CHOTU_PRED_H
#define CHOTU_PRED_H

#include <stddef.h>
#include <stdint.h>

#include "chotu_meta.h"

/* dims indices, mirroring DIMS in tools/export_chotu_blobs.py */
enum {
    CH_D_VOCAB, CH_D_SR, CH_D_FRAME_HZ, CH_D_HOP, CH_D_WIN_OUT, CH_D_OLA,
    CH_D_BINS, CH_D_N_MCEP, CH_D_N_BAP, CH_D_N_LATENT, CH_D_VOICE,
    CH_D_ENC_DIM, CH_D_ENC_HEADS, CH_D_ENC_LOOPS, CH_D_ENC_WINDOW,
    CH_D_ENC_SINKS, CH_D_ENC_LA, CH_D_ENC_FFN,
    CH_D_DEC_DIM, CH_D_DEC_HEADS, CH_D_DEC_LOOPS, CH_D_DEC_WINDOW,
    CH_D_DEC_SINKS, CH_D_DEC_LA, CH_D_DEC_FFN, CH_D_FILM_HIDDEN,
    CH_D_VOC_DIM, CH_D_VOC_MID, CH_D_VOC_HEAD, CH_D_VOC_BLOCKS, CH_D_VOC_KERNEL,
    CH_D_DIL0, CH_D_DIL1, CH_D_DIL2, CH_D_DIL3,
    CH_D_COUNT
};

/* One projection. Weights are [out, in]; int8 carries per-row scales. */
typedef struct {
    int out, in;
    const float *w_f32;
    const int8_t *w_i8;
    const float *scales;
    const float *bias;
} chotu_lin;

typedef struct {
    int dim, heads, head_dim, loops, window, sinks, lookahead, ffn;
    chotu_lin qkv, out_proj, gate_up, down;
    const float *norm1_w, *norm1_b, *norm2_w, *norm2_b;
    const float *loop_emb[8];    /* [dim] each */
    const float *sink_k[8];      /* [heads][sinks][head_dim] */
    const float *sink_v[8];
} chotu_block;

typedef struct {
    int max_chunk;
    int vocab, enc_dim, dec_dim, voice_dim, n_mcep, n_bap, n_latent;
    float lf0_mean, lf0_std;
    const float *mcep_mean, *mcep_std;
    const float *emb;            /* [vocab][enc_dim] */
    chotu_block enc, dec;
    chotu_lin dur0, dur2, dec_in, spk_proj, out_head, film0, film2;
    float *arena;
    size_t arena_floats;
    size_t arena_used;
} chotu_pred;

typedef struct {
    float *enc_kv;               /* [loops][2][heads][window][head_dim] */
    float *dec_kv;
    int enc_pos, dec_pos;
} chotu_pred_state;

typedef struct {
    int chunk, commit;
    int t_all, t_commit;
    const float *enc_out;        /* [chunk][enc_dim] */
    const float *dur_log;        /* [chunk] */
    const float *dec_in;         /* [t_all][dec_dim] */
    const float *pred;           /* [t_all][88] */
    const int *dur_frames;       /* [chunk] whole 80 Hz frames per phoneme */
} chotu_pred_result;

/* Resolves weights from the blob. max_chunk bounds the per-call scratch (the
 * streaming pipeline commits 2 to 8 phonemes per call). Returns 0 or -1. */
int chotu_pred_init(chotu_pred *m, const chotu_blob *b, int max_chunk);
void chotu_pred_free(chotu_pred *m);

int chotu_pred_state_init(const chotu_pred *m, chotu_pred_state *s);
void chotu_pred_state_free(chotu_pred_state *s);

/* One streaming step. ids[chunk] is the phoneme window (commit + lookahead),
 * voice[voice_dim] is the 224-wide voice vector. Outputs are valid until the
 * next call. */
int chotu_pred_step(chotu_pred *m, const int32_t *ids, int chunk, int commit,
                    const float *voice, chotu_pred_state *s, chotu_pred_result *out);

/* CHOTU_PROFILE=1: print the block's projection, attention and misc seconds. */
void chotu_prof_report(void);

#endif
