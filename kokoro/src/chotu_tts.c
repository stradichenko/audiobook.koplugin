/* chotu_tts.c -- text to 24 kHz WAV with the Chotu-TTS v0.3 C runtime.
 *
 * The text front end is the plugin's espeak-free misaki lexicon port
 * (sanotts/nano_lex_g2p.c), which produces byte-identical phoneme strings to
 * the G2P the model was trained with. Phonemes map to ids through the shared
 * Kokoro-family vocabulary, which for this model is identical symbol for
 * symbol and id for id.
 *
 * Usage:
 *   chotu_tts <model.bin> <voice.bin> "text" out.wav [phonemes_per_chunk]
 */
#define _POSIX_C_SOURCE 200809L
#include <math.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>

#include "chotu_meta.h"
#include "chotu_pred.h"
#include "chotu_voc.h"
#include "kok_vocab.h"
#include "nano_lex_g2p.h"

static double now_s(void) {
    struct timespec t;
    clock_gettime(CLOCK_MONOTONIC, &t);
    return (double)t.tv_sec + 1e-9 * (double)t.tv_nsec;
}

/* UTF-8 phoneme string to ids, framed with the model's 0 pad at both ends. */
static int phonemes_to_ids(const char *phon, int32_t *ids, int cap) {
    int n = 0;
    ids[n++] = 0;
    for (const unsigned char *q = (const unsigned char *)phon; *q;) {
        int len = 1;
        if ((*q & 0xE0) == 0xC0) len = 2;
        else if ((*q & 0xF0) == 0xE0) len = 3;
        else if ((*q & 0xF8) == 0xF0) len = 4;
        char sym[8];
        if (len > 7) break;
        memcpy(sym, q, (size_t)len);
        sym[len] = 0;
        for (int i = 0; i < KOK_VOCAB_N; i++) {
            if (!strcmp(KOK_VOCAB[i].sym, sym)) {
                if (n >= cap - 1) return -1;
                ids[n++] = KOK_VOCAB[i].id;
                break;
            }
        }
        q += len;
    }
    ids[n++] = 0;
    return n;
}

static int write_wav(const char *path, const float *pcm, long n, int rate) {
    FILE *f = fopen(path, "wb");
    if (!f) return -1;
    uint32_t data = (uint32_t)(n * 2), riff = data + 36, fmtsz = 16;
    uint16_t fmt = 1, chan = 1, align = 2, bits = 16;
    uint32_t byte_rate = (uint32_t)rate * 2;
    fwrite("RIFF", 1, 4, f); fwrite(&riff, 4, 1, f); fwrite("WAVE", 1, 4, f);
    fwrite("fmt ", 1, 4, f); fwrite(&fmtsz, 4, 1, f);
    fwrite(&fmt, 2, 1, f); fwrite(&chan, 2, 1, f);
    fwrite(&rate, 4, 1, f); fwrite(&byte_rate, 4, 1, f);
    fwrite(&align, 2, 1, f); fwrite(&bits, 2, 1, f);
    fwrite("data", 1, 4, f); fwrite(&data, 4, 1, f);
    for (long i = 0; i < n; i++) {
        float v = pcm[i];
        if (v > 1.0f) v = 1.0f;
        if (v < -1.0f) v = -1.0f;
        int16_t s = (int16_t)lrintf(v * 32767.0f);
        fwrite(&s, 2, 1, f);
    }
    fclose(f);
    return 0;
}

int main(int argc, char **argv) {
    if (argc < 5) {
        fprintf(stderr, "usage: %s <model.bin> <voice.bin> \"text\" out.wav [chunk]\n", argv[0]);
        return 2;
    }
    const char *model_path = argv[1], *voice_path = argv[2], *text = argv[3], *out_path = argv[4];
    int C = argc > 5 ? atoi(argv[5]) : 8;
    if (C < 1) C = 8;
    const int lookahead = 2;

    FILE *f = fopen(model_path, "rb");
    if (!f) { fprintf(stderr, "cannot open %s\n", model_path); return 2; }
    fseek(f, 0, SEEK_END);
    long len = ftell(f);
    fseek(f, 0, SEEK_SET);
    void *buf = malloc((size_t)len);
    if (!buf || fread(buf, 1, (size_t)len, f) != (size_t)len) return 2;
    fclose(f);

    chotu_blob blob;
    if (chotu_blob_init(&blob, buf, (size_t)len)) return 2;
    chotu_pred pred;
    int max_chunk = C + lookahead;
    if (max_chunk < 8) max_chunk = 8;
    if (chotu_pred_init(&pred, &blob, max_chunk)) return 2;
    chotu_voc voc;
    if (chotu_voc_init(&voc, &blob, max_chunk * 24 + 8)) return 2;
    chotu_pred_state ps;
    chotu_voc_state vs;
    if (chotu_pred_state_init(&pred, &ps)) return 2;
    chotu_voc_state_init(&voc, &vs);

    float voice[256];
    FILE *vf = fopen(voice_path, "rb");
    if (!vf || fread(voice, sizeof(float), (size_t)pred.voice_dim, vf) != (size_t)pred.voice_dim) {
        fprintf(stderr, "cannot read %s\n", voice_path);
        return 2;
    }
    fclose(vf);

    static char phon[8192];
    if (nano_lex_g2p_text_to_phonemes(text, phon, sizeof phon) < 0) {
        fprintf(stderr, "g2p failed\n");
        return 2;
    }
    static int32_t ids[8192];
    int n_ids = phonemes_to_ids(phon, ids, 8192);
    if (n_ids < 3) { fprintf(stderr, "no phonemes produced\n"); return 2; }

    /* the predictor accepts at most 24 frames per phoneme */
    long cap = (long)n_ids * 24 * voc.hop;
    float *audio = calloc((size_t)cap, sizeof(float));
    if (!audio) return 2;
    long total = 0;

    double t0 = now_s(), t_pred = 0.0, t_voc = 0.0;
    int pos = 0;
    while (pos < n_ids) {
        int window = n_ids - pos < C + lookahead ? n_ids - pos : C + lookahead;
        int commit = n_ids - pos < C ? n_ids - pos : C;
        chotu_pred_result r;
        double ts = now_s();
        if (chotu_pred_step(&pred, ids + pos, window, commit, voice, &ps, &r)) {
            fprintf(stderr, "predictor failed at %d\n", pos);
            return 1;
        }
        t_pred += now_s() - ts;
        ts = now_s();
        long samples = (long)r.t_commit * voc.hop;
        if (chotu_voc_step(&voc, r.pred, r.t_all, r.t_commit, voice, &vs, audio + total)) {
            fprintf(stderr, "vocoder failed at %d\n", pos);
            return 1;
        }
        t_voc += now_s() - ts;
        total += samples;
        pos += commit;
    }
    double dt = now_s() - t0;

    if (write_wav(out_path, audio, total, 24000)) { fprintf(stderr, "write failed\n"); return 1; }
    double secs = (double)total / 24000.0;
    printf("%s: %.2f s audio in %.3f s (RTF %.3f), %d phonemes, %d chunk "
           "[predictor %.3f s, vocoder %.3f s]\n",
           out_path, secs, dt, dt / secs, n_ids - 2, C, t_pred, t_voc);
    chotu_pred_state_free(&ps);
    chotu_pred_free(&pred);
    chotu_voc_free(&voc);
    free(audio);
    free(buf);
    return 0;
}
