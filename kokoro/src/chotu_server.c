/* chotu_server.c -- Chotu-TTS v0.3 as a persistent synthesis server.
 *
 * Speaks the same line protocol as snt_server, so the plugin's queue, FIFO
 * piping and word-timing reader all apply unchanged:
 *
 *   stdin:  {"input": "text", "output": "/path/out.wav"}   one per line
 *   stdout: the output path, one line, after the WAV is complete
 *   stderr: {"error": "..."} lines
 *
 * Plus the pq8/f32 timing sidecar ("<wav>.timing"), which is what lets the
 * read-along highlight use the model's own durations instead of an estimate.
 * The predictor emits exactly one duration per phoneme, so the word spans are
 * exact rather than interpolated.
 *
 * Usage:
 *   chotu_server --model <model.bin> --voice <voice.bin> [--chunk N]
 */
#define _POSIX_C_SOURCE 200809L
#include <math.h>
#include <pthread.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>
#include <unistd.h>

#include "chotu_meta.h"
#include "chotu_pred.h"
#include "chotu_voc.h"
#include "kok_vocab.h"
#include "nano_lex_g2p.h"

#define MAX_IDS 8192
#define MAX_WORDS 4096
#define MAX_CLAUSES 64
#define MAX_CLAUSE_CHARS 4096

/* ---- WAV sink ---------------------------------------------------------- */
typedef struct { FILE *fh; long n; } wav_sink;

static void put_u32(FILE *fh, uint32_t v) { fwrite(&v, 4, 1, fh); }
static void put_u16(FILE *fh, uint16_t v) { fwrite(&v, 2, 1, fh); }

static void write_header(FILE *fh, uint32_t data_bytes, uint32_t rate) {
    uint32_t chunk = 36 + data_bytes, byte_rate = rate * 2;
    fwrite("RIFF", 1, 4, fh); put_u32(fh, chunk); fwrite("WAVE", 1, 4, fh);
    fwrite("fmt ", 1, 4, fh); put_u32(fh, 16);
    put_u16(fh, 1); put_u16(fh, 1); put_u32(fh, rate); put_u32(fh, byte_rate);
    put_u16(fh, 2); put_u16(fh, 16);
    fwrite("data", 1, 4, fh); put_u32(fh, data_bytes);
}

static void write_samples(wav_sink *s, const float *pcm, long n) {
    for (long i = 0; i < n; i++) {
        float v = pcm[i];
        /* NaN survives both clamps and reaches the cast; silence is safe. */
        if (!isfinite(v)) v = 0.0f;
        else if (v > 1.0f) v = 1.0f;
        else if (v < -1.0f) v = -1.0f;
        int16_t q = (int16_t)lrintf(v * 32767.0f);
        fwrite(&q, 2, 1, s->fh);
        s->n++;
    }
}

/* ---- JSON line --------------------------------------------------------- */
static int json_fields(char *line, char **input, char **output) {
    *input = NULL; *output = NULL;
    char *cursor = line;
    while ((cursor = strchr(cursor, '"')) != NULL) {
        char *key = cursor + 1;
        char *kend = strchr(key, '"');
        if (!kend) break;
        *kend = 0;
        char *rest = kend + 1;
        while (*rest == ' ' || *rest == ':') rest++;
        if (*rest != '"') { cursor = rest; continue; }
        rest++;
        char *out = rest, *r = rest;
        while (*r && *r != '"') {
            if (*r == '\\' && r[1]) {
                r++;
                switch (*r) {
                case 'n': *out++ = '\n'; break;
                case 't': *out++ = '\t'; break;
                case 'r': *out++ = '\r'; break;
                default: *out++ = *r;
                }
                r++;
            } else *out++ = *r++;
        }
        if (*r != '"') { cursor = kend + 1; continue; }
        *out = 0;
        if ((!strcmp(key, "input") || !strcmp(key, "text")) && !*input) *input = rest;
        else if ((!strcmp(key, "output") || !strcmp(key, "output_file")) && !*output) *output = rest;
        cursor = r + 1;
        if (*input && *output) return 0;
    }
    return (*input && *output) ? 0 : -1;
}

/* ---- text front end ---------------------------------------------------- */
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

static int is_terminator(char c) { return c == '.' || c == '!' || c == '?' || c == ';' || c == ':'; }

/* ---- server ------------------------------------------------------------ */
typedef struct {
    chotu_blob blob;
    chotu_pred pred;
    chotu_voc voc;
    float voice[256];
    int chunk;
    int pipeline;
    float *audio;
    long audio_cap;
} server;

/* Splits at sentence punctuation, keeping the terminator with its clause.
 * Returns the number of clauses; char_start/char_end index into text. */
static int split_clauses(const char *text, char clauses[][MAX_CLAUSE_CHARS],
                         int *char_start, int *char_end, char *punct) {
    int n = 0, len = (int)strlen(text), start = 0;
    for (int i = 0; i < len && n < MAX_CLAUSES; i++) {
        if (is_terminator(text[i])) {
            int end = i + 1;
            while (end < len && text[end] == text[i]) end++;   /* "..." */
            int clen = end - start;
            if (clen >= MAX_CLAUSE_CHARS) clen = MAX_CLAUSE_CHARS - 1;
            memcpy(clauses[n], text + start, (size_t)clen);
            clauses[n][clen] = 0;
            char_start[n] = start;
            char_end[n] = end;
            punct[n] = text[i];
            n++;
            start = end;
            i = end - 1;
        }
    }
    if (start < len && n < MAX_CLAUSES) {
        int clen = len - start;
        if (clen >= MAX_CLAUSE_CHARS) clen = MAX_CLAUSE_CHARS - 1;
        memcpy(clauses[n], text + start, (size_t)clen);
        clauses[n][clen] = 0;
        char_start[n] = start;
        char_end[n] = len;
        punct[n] = 0;
        n++;
    }
    for (int j = 0; j + 1 < n; j++) char_end[j] = char_start[j + 1];
    if (n > 0) char_end[n - 1] = len;
    return n;
}

/* One spoken word's sample span within its clause. */
typedef struct { long start, end; } word_span;

/* Space is id 16 in the shared Kokoro-family vocabulary. */
#define CHOTU_WORD_SEP 16

/* Walks the fitted ids in step with their frame durations and cuts word
 * spans at the space id, exactly like snt_server's word_spans_from_ids.
 *
 * The framing pad at both ends is folded into the first and last word, and
 * the separator's own frames stay an inter-word gap, so the spans cover the
 * clause without double counting. n_durs must match n_ids: the caller
 * accumulates one duration per fitted phoneme. */
static int spans_from_ids(const int32_t *ids, const int *durs, int n_ids,
                          word_span *out, int max_out) {
    int n = 0, open = 0;
    long cur = 0;
    for (int i = 0; i < n_ids; i++) {
        if (i == 0 || i == n_ids - 1) { cur += durs[i]; continue; }
        if (ids[i] == CHOTU_WORD_SEP) {
            if (open) { out[n - 1].end = cur; open = 0; }
            cur += durs[i];
            continue;
        }
        if (!open) {
            if (n >= max_out) return n;
            out[n].start = cur;
            out[n].end = cur;
            n++;
            open = 1;
        }
        cur += durs[i];
        out[n - 1].end = cur;
    }
    if (n > 0) { out[0].start = 0; out[n - 1].end = cur; }
    return n;
}

/* ---- predictor/vocoder pipeline --------------------------------------- *
 * The predictor is about three times the vocoder's cost. Two slots let the
 * next chunk predict while the previous one renders. The predictor writes a
 * copy of its per-call output, because the result pointers alias its arena and
 * are invalid on the next call. The worker owns the vocoder, the audio buffer
 * and the sink, so the only shared state is the slot ring. The audio order is
 * the chunk order, unchanged.
 *
 * Falls back to the sequential path when the flag is off, when only one CPU is
 * available, or when the thread cannot be created. */

#define PIPE_SLOTS 2

static double now_s(void) {
    struct timespec t;
    clock_gettime(CLOCK_MONOTONIC, &t);
    return (double)t.tv_sec + 1e-9 * (double)t.tv_nsec;
}

/* Peak resident set, for the device bench. 0 when /proc is unavailable. */
static long vm_hwm_kb(void) {
    FILE *f = fopen("/proc/self/status", "r");
    if (!f) return 0;
    char line[256];
    long kb = 0;
    while (fgets(line, sizeof line, f)) {
        if (!strncmp(line, "VmHWM:", 6)) { sscanf(line + 6, "%ld", &kb); break; }
    }
    fclose(f);
    return kb;
}

typedef struct {
    float *pred;
    int *dur;
    int t_all, t_commit, commit, pos, state;  /* state: 0 free, 1 filled */
} pipe_slot;

typedef struct {
    pthread_mutex_t mu;
    pthread_cond_t cv;
    pipe_slot slot[PIPE_SLOTS];
    int n_chunks, stop, error;
    chotu_voc *voc;
    chotu_voc_state vs;
    const float *voice;
    float *audio;
    wav_sink *sink;
    int *durs_out;
    long samples;
    double t_voc;
} clause_pipe;

static void *pipe_worker(void *arg) {
    clause_pipe *p = (clause_pipe *)arg;
    for (int k = 0; k < p->n_chunks; k++) {
        pipe_slot *sl = &p->slot[k % PIPE_SLOTS];
        pthread_mutex_lock(&p->mu);
        while (!p->stop && sl->state != 1) pthread_cond_wait(&p->cv, &p->mu);
        if (p->stop && sl->state != 1) { pthread_mutex_unlock(&p->mu); break; }
        int t_all = sl->t_all, t_commit = sl->t_commit, commit = sl->commit, pos = sl->pos;
        float *pred = sl->pred;
        int *dur = sl->dur;
        pthread_mutex_unlock(&p->mu);

        long samples = (long)t_commit * p->voc->hop;
        double tv0 = now_s();
        int rc = chotu_voc_step(p->voc, pred, t_all, t_commit, p->voice, &p->vs, p->audio);
        p->t_voc += now_s() - tv0;
        if (rc == 0) write_samples(p->sink, p->audio, samples);

        pthread_mutex_lock(&p->mu);
        if (rc == 0) {
            for (int j = 0; j < commit; j++) p->durs_out[pos + j] = dur[j];
            p->samples += samples;
        } else {
            p->error = 1;
            p->stop = 1;
        }
        sl->state = 0;
        pthread_cond_broadcast(&p->cv);
        pthread_mutex_unlock(&p->mu);
        if (rc) break;
    }
    return NULL;
}

/* Returns samples emitted, -1 on a synthesis error, -2 when the pipeline
 * cannot start and the caller should use the sequential path. */
static long synth_ids_pipe(server *s, const int32_t *ids, int n_ids,
                           wav_sink *sink, int *durs_out) {
    int C = s->chunk;
    int N = (n_ids + C - 1) / C;
    int max_frames = (C + 2) * 24 + 8;

    chotu_pred_state ps;
    chotu_voc_state vs;
    if (chotu_pred_state_init(&s->pred, &ps)) return -1;
    chotu_voc_state_init(&s->voc, &vs);

    clause_pipe p;
    memset(&p, 0, sizeof p);
    p.n_chunks = N;
    p.voc = &s->voc;
    p.vs = vs;
    p.voice = s->voice;
    p.audio = s->audio;
    p.sink = sink;
    p.durs_out = durs_out;
    for (int i = 0; i < PIPE_SLOTS; i++) {
        p.slot[i].pred = malloc(sizeof(float) * (size_t)max_frames * 88);
        p.slot[i].dur = malloc(sizeof(int) * (size_t)C);
        if (!p.slot[i].pred || !p.slot[i].dur) {
            for (int j = 0; j <= i; j++) { free(p.slot[j].pred); free(p.slot[j].dur); }
            chotu_pred_state_free(&ps);
            return -1;
        }
        p.slot[i].state = 0;
    }
    pthread_mutex_init(&p.mu, NULL);
    pthread_cond_init(&p.cv, NULL);

    pthread_t th;
    if (pthread_create(&th, NULL, pipe_worker, &p) != 0) {
        for (int i = 0; i < PIPE_SLOTS; i++) { free(p.slot[i].pred); free(p.slot[i].dur); }
        pthread_mutex_destroy(&p.mu);
        pthread_cond_destroy(&p.cv);
        chotu_pred_state_free(&ps);
        return -2;
    }

    int pos = 0, failed = 0;
    double t0 = now_s(), t_pred = 0.0;
    for (int k = 0; k < N; k++) {
        int window = n_ids - pos < C + 2 ? n_ids - pos : C + 2;
        int commit = n_ids - pos < C ? n_ids - pos : C;
        chotu_pred_result r;
        double tp0 = now_s();
        int prc = chotu_pred_step(&s->pred, ids + pos, window, commit, s->voice, &ps, &r);
        t_pred += now_s() - tp0;
        if (prc) {
            failed = 1;
            break;
        }
        pipe_slot *sl = &p.slot[k % PIPE_SLOTS];
        pthread_mutex_lock(&p.mu);
        while (sl->state != 0 && !p.stop) pthread_cond_wait(&p.cv, &p.mu);
        int stopped = p.stop;
        pthread_mutex_unlock(&p.mu);
        if (stopped) { failed = 1; break; }
        memcpy(sl->pred, r.pred, sizeof(float) * (size_t)r.t_all * 88);
        memcpy(sl->dur, r.dur_frames, sizeof(int) * (size_t)commit);
        sl->t_all = r.t_all;
        sl->t_commit = r.t_commit;
        sl->commit = commit;
        sl->pos = pos;
        pthread_mutex_lock(&p.mu);
        sl->state = 1;
        pthread_cond_broadcast(&p.cv);
        pthread_mutex_unlock(&p.mu);
        pos += commit;
    }

    if (failed) {
        pthread_mutex_lock(&p.mu);
        p.stop = 1;
        pthread_cond_broadcast(&p.cv);
        pthread_mutex_unlock(&p.mu);
    }
    pthread_join(th, NULL);

    long total = (failed || p.error) ? -1 : p.samples;
    if (getenv("CHOTU_TIMING")) {
        double wall = now_s() - t0;
        fprintf(stderr, "{\"pipe\": %.4f, \"pred\": %.4f, \"voc\": %.4f, \"audio\": %.3f, \"rtf\": %.4f}\n",
                wall, t_pred, p.t_voc, (double)p.samples / 24000.0,
                p.samples > 0 ? wall / ((double)p.samples / 24000.0) : 0.0);
    }
    for (int i = 0; i < PIPE_SLOTS; i++) { free(p.slot[i].pred); free(p.slot[i].dur); }
    pthread_mutex_destroy(&p.mu);
    pthread_cond_destroy(&p.cv);
    chotu_pred_state_free(&ps);
    return total;
}

/* Synthesises one clause and appends its audio. Returns samples emitted.
 *
 * Each chunk is written as soon as the vocoder produces it: the scratch is
 * sized for one chunk, and a clause can be far longer than that. An earlier
 * version accumulated the whole clause into that scratch and silently
 * stopped at its end, which cut long sentences mid-word. */
static long synth_clause(server *s, const char *clause, wav_sink *sink,
                         int32_t *ids_out, int *durs_out, int *n_ids_out) {
    static char phon[8192];
    static int32_t ids[MAX_IDS];
    if (nano_lex_g2p_text_to_phonemes(clause, phon, sizeof phon) < 0) return 0;
    int n_ids = phonemes_to_ids(phon, ids, MAX_IDS);
    if (n_ids < 3) return 0;
    for (int i = 0; i < n_ids; i++) { ids_out[i] = ids[i]; durs_out[i] = 0; }
    *n_ids_out = n_ids;

    if (s->pipeline) {
        long piped = synth_ids_pipe(s, ids, n_ids, sink, durs_out);
        if (piped >= 0) return piped;
        if (piped == -1) return 0;   /* synthesis error, no fallback */
        /* -2: the thread could not start, use the sequential path */
    }

    chotu_pred_state ps;
    chotu_voc_state vs;
    if (chotu_pred_state_init(&s->pred, &ps)) return 0;
    chotu_voc_state_init(&s->voc, &vs);

    long total = 0;
    int pos = 0;
    double t0 = now_s(), t_pred = 0.0, t_voc = 0.0;
    while (pos < n_ids) {
        int window = n_ids - pos < s->chunk + 2 ? n_ids - pos : s->chunk + 2;
        int commit = n_ids - pos < s->chunk ? n_ids - pos : s->chunk;
        chotu_pred_result r;
        double tp0 = now_s();
        int prc = chotu_pred_step(&s->pred, ids + pos, window, commit, s->voice, &ps, &r);
        t_pred += now_s() - tp0;
        if (prc) break;
        long samples = (long)r.t_commit * s->voc.hop;
        if (samples > s->audio_cap) break;
        double tv0 = now_s();
        int vrc = chotu_voc_step(&s->voc, r.pred, r.t_all, r.t_commit, s->voice, &vs,
                                 s->audio);
        t_voc += now_s() - tv0;
        if (vrc) break;
        write_samples(sink, s->audio, samples);
        for (int k = 0; k < commit; k++)
            durs_out[pos + k] = r.dur_frames[k];
        total += samples;
        pos += commit;
    }
    if (getenv("CHOTU_TIMING")) {
        double wall = now_s() - t0;
        fprintf(stderr, "{\"pipe\": 0, \"wall\": %.4f, \"pred\": %.4f, \"voc\": %.4f, \"audio\": %.3f, \"rtf\": %.4f}\n",
                wall, t_pred, t_voc, (double)total / 24000.0,
                total > 0 ? wall / ((double)total / 24000.0) : 0.0);
    }
    chotu_pred_state_free(&ps);
    return total;
}

int main(int argc, char **argv) {
    const char *model_path = NULL, *voice_path = NULL;
    int chunk = 8, pipeline = 1;
    for (int i = 1; i < argc - 1; i++) {
        if (!strcmp(argv[i], "--model")) model_path = argv[i + 1];
        else if (!strcmp(argv[i], "--voice")) voice_path = argv[i + 1];
        else if (!strcmp(argv[i], "--chunk")) chunk = atoi(argv[i + 1]);
        else if (!strcmp(argv[i], "--no-pipeline")) pipeline = 0;
    }
    if (!model_path || !voice_path) {
        fprintf(stderr, "usage: %s --model <model.bin> --voice <voice.bin> "
                        "[--chunk N] [--no-pipeline]\n", argv[0]);
        return 2;
    }
    if (chunk < 1) chunk = 8;
    const char *penv = getenv("CHOTU_PIPELINE");
    if (penv) pipeline = atoi(penv);
    if (pipeline && sysconf(_SC_NPROCESSORS_ONLN) < 2) pipeline = 0;

    FILE *f = fopen(model_path, "rb");
    if (!f) { fprintf(stderr, "{\"error\": \"cannot open model\"}\n"); return 1; }
    fseek(f, 0, SEEK_END);
    long len = ftell(f);
    fseek(f, 0, SEEK_SET);
    void *buf = malloc((size_t)len);
    if (!buf || fread(buf, 1, (size_t)len, f) != (size_t)len) return 1;
    fclose(f);

    server sv;
    memset(&sv, 0, sizeof sv);
    if (chotu_blob_init(&sv.blob, buf, (size_t)len)) return 1;
    if (chotu_pred_init(&sv.pred, &sv.blob, chunk + 2)) return 1;
    if (chotu_voc_init(&sv.voc, &sv.blob, (chunk + 2) * 24 + 8)) return 1;
    FILE *vf = fopen(voice_path, "rb");
    if (!vf || fread(sv.voice, sizeof(float), (size_t)sv.pred.voice_dim, vf) != (size_t)sv.pred.voice_dim) {
        fprintf(stderr, "{\"error\": \"cannot read voice\"}\n");
        return 1;
    }
    fclose(vf);
    sv.chunk = chunk;
    sv.pipeline = pipeline;
    sv.audio_cap = (long)(chunk + 2) * 24 * sv.voc.hop;
    sv.audio = malloc(sizeof(float) * (size_t)sv.audio_cap);

    static char line[16384];
    static char clauses[MAX_CLAUSES][MAX_CLAUSE_CHARS];
    int char_start[MAX_CLAUSES], char_end[MAX_CLAUSES];
    char punct[MAX_CLAUSES];

    while (fgets(line, sizeof line, stdin)) {
        char *input = NULL, *output = NULL;
        if (json_fields(line, &input, &output) != 0) {
            fprintf(stderr, "{\"error\": \"bad line\"}\n");
            fflush(stderr);
            continue;
        }
        int n = split_clauses(input, clauses, char_start, char_end, punct);
        if (n == 0) {
            fprintf(stderr, "{\"error\": \"empty input\"}\n");
            fflush(stderr);
            continue;
        }
        FILE *out = fopen(output, "wb");
        if (!out) {
            fprintf(stderr, "{\"error\": \"cannot write %s\"}\n", output);
            fflush(stderr);
            continue;
        }
        write_header(out, 0, 24000);
        wav_sink sink = { out, 0 };
        /* Timing sidecar, same format and file name as snt_server's
         * ("<wav>.timing"): the plugin reads it to place the read-along
         * highlight from real spoken spans instead of a character-count
         * estimate. The model predicts one duration per phoneme, so the
         * spans are exact rather than interpolated. */
        int cl_word0[MAX_CLAUSES], cl_nwords[MAX_CLAUSES];
        long cl_sstart[MAX_CLAUSES], cl_send[MAX_CLAUSES];
        static word_span words[MAX_WORDS];
        int n_words = 0;
        int ok = 1;
        for (int ci = 0; ci < n; ci++) {
            static int32_t cids[MAX_IDS];
            static int cdurs[MAX_IDS];
            int n_ids = 0;
            cl_word0[ci] = n_words;
            cl_sstart[ci] = sink.n;
            if (synth_clause(&sv, clauses[ci], &sink, cids, cdurs, &n_ids) <= 0) {
                cl_nwords[ci] = 0;
                cl_send[ci] = sink.n;
                continue;
            }
            int ns = spans_from_ids(cids, cdurs, n_ids, words + n_words,
                                    MAX_WORDS - n_words);
            /* Convert frame counts to samples: one frame is one hop. */
            for (int k = 0; k < ns; k++) {
                words[n_words + k].start *= sv.voc.hop;
                words[n_words + k].end *= sv.voc.hop;
            }
            cl_nwords[ci] = ns;
            n_words += ns;
            cl_send[ci] = sink.n;
        }
        /* Patch the RIFF/data sizes now that the length is known. */
        fseek(out, 0, SEEK_SET);
        write_header(out, (uint32_t)(sink.n * 2), 24000);
        fclose(out);
        if (ok && n_words > 0) {
            char tpath[1100];
            snprintf(tpath, sizeof tpath, "%s.timing", output);
            FILE *tf = fopen(tpath, "w");
            if (tf) {
                fprintf(tf, "sntt 1 %d %d %ld %d %d\n", 24000, sv.voc.hop,
                        sink.n, n, n_words);
                for (int ci = 0; ci < n; ci++)
                    fprintf(tf, "c %d %d %d %d %ld %ld %d %d\n", ci,
                            char_start[ci], char_end[ci], (int)punct[ci],
                            cl_sstart[ci], cl_send[ci], cl_word0[ci],
                            cl_nwords[ci]);
                for (int i = 0; i < n_words; i++)
                    fprintf(tf, "w %d %ld %ld\n", i, words[i].start, words[i].end);
                fclose(tf);
            }
        }
        printf("%s\n", output);
        fflush(stdout);
    }
    if (getenv("CHOTU_TIMING")) {
#ifdef __ARM_NEON
        fprintf(stderr, "{\"simd\": \"neon\"}\n");
#else
        fprintf(stderr, "{\"simd\": \"scalar\"}\n");
#endif
        fprintf(stderr, "{\"vhwm_kb\": %ld}\n", vm_hwm_kb());
    }
    chotu_prof_report();
    chotu_pred_free(&sv.pred);
    chotu_voc_free(&sv.voc);
    free(sv.audio);
    free(buf);
    return 0;
}
