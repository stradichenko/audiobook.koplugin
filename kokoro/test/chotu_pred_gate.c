/* chotu_pred_gate.c -- gate the C predictor against the ONNX goldens.
 *
 * Reads the golden directory produced by tools/gen_chotu_goldens.py, replays
 * one sentence call by call through chotu_pred_step, and compares the encoder
 * output, the decoder input and the 88-wide frame features against the values
 * the released ONNX produced for the same inputs and states.
 *
 * Usage:
 *   chotu_pred_gate <model.bin> <goldens dir> <voice.bin> [sentence] [max_chunk]
 *
 * The golden files are .npy; this reads the small subset of the format the
 * tool writes (v1 header, '<f4' / '<i4' / '<i8', C order).
 */
#include <math.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#include "chotu_meta.h"
#include "chotu_pred.h"
#include "chotu_voc.h"

/* ---- minimal .npy reader ---------------------------------------------- */
typedef struct {
    void *data;
    int dtype;      /* 'f' or 'i' */
    int itemsize;
    int ndim;
    long shape[4];
    long count;
} npy;

static int npy_load(const char *path, npy *out) {
    FILE *f = fopen(path, "rb");
    if (!f) return -1;
    unsigned char pre[10];
    if (fread(pre, 1, 10, f) != 10) { fclose(f); return -1; }
    if (memcmp(pre, "\x93NUMPY", 6) != 0) { fclose(f); return -1; }
    int major = pre[6];
    unsigned hlen = pre[8] | (pre[9] << 8);
    if (major >= 2) {
        unsigned char b[4];
        if (fread(b, 1, 4, f) != 4) { fclose(f); return -1; }
        hlen = (unsigned)b[0] | ((unsigned)b[1] << 8) | ((unsigned)b[2] << 16) | ((unsigned)b[3] << 24);
    }
    char *hdr = malloc(hlen + 1);
    if (!hdr || fread(hdr, 1, hlen, f) != hlen) { free(hdr); fclose(f); return -1; }
    hdr[hlen] = 0;
    char *d = strstr(hdr, "'descr'");
    char *s = strstr(hdr, "'shape'");
    if (!d || !s) { free(hdr); fclose(f); return -1; }
    char *q = strchr(d, ':');
    int little = 1;
    int kind = 'f', size = 4;
    if (q) {
        char *p = strchr(q, '\'');
        if (p) {
            p++;
            if (*p == '<') little = 1; else if (*p == '>') little = 0;
            if (*p == '<' || *p == '>' || *p == '=') p++;
            kind = *p++;
            size = atoi(p);
        }
    }
    out->dtype = kind;
    out->itemsize = size;
    out->ndim = 0;
    out->count = 1;
    char *lp = strchr(s, '(');
    char *rp = lp ? strchr(lp, ')') : NULL;
    if (!lp || !rp) { free(hdr); fclose(f); return -1; }
    char *tok = lp + 1;
    while (tok < rp) {
        while (tok < rp && (*tok == ' ' || *tok == ',')) tok++;
        if (tok >= rp) break;
        long v = strtol(tok, &tok, 10);
        if (out->ndim < 4) out->shape[out->ndim] = v;
        out->ndim++;
        out->count *= v;
    }
    (void)little;
    long bytes = out->count * size;
    out->data = malloc((size_t)bytes);
    if (!out->data || fread(out->data, 1, (size_t)bytes, f) != (size_t)bytes) {
        free(out->data); free(hdr); fclose(f); return -1;
    }
    free(hdr);
    fclose(f);
    return 0;
}

static void npy_free(npy *a) { free(a->data); }

static const float *as_f32(const npy *a) { return (const float *)a->data; }

/* ---- comparison -------------------------------------------------------- */
static double corr(const float *a, const float *b, long n) {
    double ma = 0, mb = 0, sa = 0, sb = 0, sab = 0;
    for (long i = 0; i < n; i++) { ma += a[i]; mb += b[i]; }
    ma /= (double)n; mb /= (double)n;
    for (long i = 0; i < n; i++) {
        double da = a[i] - ma, db = b[i] - mb;
        sa += da * da; sb += db * db; sab += da * db;
    }
    if (sa <= 0 || sb <= 0) return 1.0;
    return sab / sqrt(sa * sb);
}

static int compare(const char *stage, const float *got, const float *ref, long n) {
    double c = corr(got, ref, n);
    float worst = 0.0f;
    long at = 0;
    for (long i = 0; i < n; i++) {
        float d = fabsf(got[i] - ref[i]);
        if (d > worst) { worst = d; at = i; }
    }
    int ok = c > 0.99999 && worst < 1e-3f;
    printf("%-10s n=%6ld corr=%.7f max|d|=%.3g at %ld  %s\n", stage, n, c, worst, at, ok ? "PASS" : "FAIL");
    return ok ? 0 : 1;
}

int main(int argc, char **argv) {
    if (argc < 4) {
        fprintf(stderr, "usage: %s <model.bin> <goldens dir> <voice.bin> [sentence] [max_chunk]\n", argv[0]);
        return 2;
    }
    const char *model_path = argv[1], *dir = argv[2], *voice_path = argv[3];
    int sent = argc > 4 ? atoi(argv[4]) : 0;
    int max_chunk = argc > 5 ? atoi(argv[5]) : 16;

    FILE *f = fopen(model_path, "rb");
    if (!f) { fprintf(stderr, "cannot open %s\n", model_path); return 2; }
    fseek(f, 0, SEEK_END);
    long len = ftell(f);
    fseek(f, 0, SEEK_SET);
    void *buf = malloc((size_t)len);
    if (!buf || fread(buf, 1, (size_t)len, f) != (size_t)len) { fprintf(stderr, "read failed\n"); return 2; }
    fclose(f);

    chotu_blob blob;
    if (chotu_blob_init(&blob, buf, (size_t)len)) return 2;
    chotu_pred m;
    if (chotu_pred_init(&m, &blob, max_chunk)) return 2;
    chotu_pred_state st;
    if (chotu_pred_state_init(&m, &st)) return 2;
    chotu_voc voc;
    if (chotu_voc_init(&voc, &blob, max_chunk * 24 + 8)) return 2;
    chotu_voc_state vs;
    chotu_voc_state_init(&voc, &vs);
    float *audio = calloc((size_t)voc.max_frames * (size_t)voc.hop, sizeof(float));
    if (!audio) return 2;

    float voice[256];
    FILE *vf = fopen(voice_path, "rb");
    if (!vf || fread(voice, sizeof(float), (size_t)m.voice_dim, vf) != (size_t)m.voice_dim) {
        fprintf(stderr, "cannot read voice\n"); return 2;
    }
    fclose(vf);

    int failures = 0;
    char path[512];
    for (int call = 0;; call++) {
        npy chunk, commit, enc, din, pred;
        snprintf(path, sizeof path, "%s/s%d_c%d_chunk.npy", dir, sent, call);
        if (npy_load(path, &chunk)) break;
        snprintf(path, sizeof path, "%s/s%d_c%d_commit.npy", dir, sent, call);
        if (npy_load(path, &commit)) break;
        snprintf(path, sizeof path, "%s/s%d_c%d_enc.npy", dir, sent, call);
        if (npy_load(path, &enc)) break;
        snprintf(path, sizeof path, "%s/s%d_c%d_dec_in.npy", dir, sent, call);
        if (npy_load(path, &din)) break;
        snprintf(path, sizeof path, "%s/s%d_c%d_pred.npy", dir, sent, call);
        if (npy_load(path, &pred)) break;

        int n_chunk = (int)chunk.count;
        int n_commit = (int)((const long long *)commit.data)[0];
        int32_t ids[64];
        for (int i = 0; i < n_chunk && i < 64; i++)
            ids[i] = (chunk.itemsize == 8) ? (int32_t)((const long long *)chunk.data)[i]
                                           : ((const int32_t *)chunk.data)[i];

        npy emb;
        snprintf(path, sizeof path, "%s/s%d_c%d_emb.npy", dir, sent, call);
        if (npy_load(path, &emb) == 0) {
            float got[64 * 96];
            int n = n_chunk < 64 ? n_chunk : 64;
            for (int t = 0; t < n; t++)
                memcpy(got + t * m.enc_dim, m.emb + (size_t)ids[t] * m.enc_dim,
                       sizeof(float) * (size_t)m.enc_dim);
            char tag[32];
            snprintf(tag, sizeof tag, "c%d emb", call);
            failures += compare(tag, got, as_f32(&emb), (long)n * m.enc_dim);
            npy_free(&emb);
        }

        chotu_pred_result r;
        if (chotu_pred_step(&m, ids, n_chunk, n_commit, voice, &st, &r)) {
            printf("call %d: step failed\n", call);
            failures++;
        } else {
            if (call == 0 && getenv("CHOTU_DUMP")) {
                FILE *d = fopen(getenv("CHOTU_DUMP"), "wb");
                if (d) { fwrite(r.enc_out, sizeof(float), (size_t)n_chunk * m.enc_dim, d); fclose(d); }
            }
            char tag[32];
            snprintf(tag, sizeof tag, "c%d enc", call);
            failures += compare(tag, r.enc_out, as_f32(&enc), (long)n_chunk * m.enc_dim);
            snprintf(tag, sizeof tag, "c%d dec_in", call);
            failures += compare(tag, r.dec_in, as_f32(&din), (long)din.count);
            snprintf(tag, sizeof tag, "c%d pred", call);
            failures += compare(tag, r.pred, as_f32(&pred), (long)pred.count);
            if (r.t_all != (int)(pred.count / 88)) {
                printf("call %d: frame count %d, golden %ld\n", call, r.t_all, pred.count / 88);
                failures++;
            }
            npy au;
            snprintf(path, sizeof path, "%s/s%d_c%d_audio.npy", dir, sent, call);
            if (npy_load(path, &au) == 0) {
                int rc = chotu_voc_step(&voc, r.pred, r.t_all, r.t_commit, voice, &vs, audio);
                if (rc) {
                    printf("c%d audio: vocoder failed\n", call); failures++;
                } else {
                    long n = au.count;
                    if (n > (long)r.t_commit * voc.hop) n = (long)r.t_commit * voc.hop;
                    const char *aout = getenv("CHOTU_AUDIO_OUT");
                    if (aout) {
                        FILE *af = fopen(aout, call == 0 ? "wb" : "ab");
                        if (af) { fwrite(audio, sizeof(float), (size_t)n, af); fclose(af); }
                    }
                    char atag[32];
                    snprintf(atag, sizeof atag, "c%d audio", call);
                    double c2 = corr(audio, as_f32(&au), n);
                    float worst = 0.0f;
                    for (long i = 0; i < n; i++) { float d = fabsf(audio[i] - as_f32(&au)[i]); if (d > worst) worst = d; }
                    int ok = c2 > 0.9999 && worst < 1e-2f;
                    printf("%-10s n=%6ld corr=%.7f max|d|=%.3g  %s\n", atag, n, c2, worst, ok ? "PASS" : "FAIL");
                    failures += ok ? 0 : 1;
                }
                npy_free(&au);
            }
        }
        npy_free(&chunk); npy_free(&commit); npy_free(&enc); npy_free(&din); npy_free(&pred);
    }
    printf("%s\n", failures ? "GATE FAILED" : "GATE PASSED");
    chotu_pred_state_free(&st);
    chotu_pred_free(&m);
    chotu_voc_free(&voc);
    free(audio);
    free(buf);
    return failures ? 1 : 0;
}
