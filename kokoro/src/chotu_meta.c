/* chotu_meta.c -- reader for the Chotu-TTS v0.3 weight blob.
 * See chotu_meta.h for the layout. */
#include <stdio.h>
#include <string.h>

#include "chotu_meta.h"

#define ENTRY_BYTES 48u

static uint32_t rd_u32(const uint8_t *p) {
    return (uint32_t)p[0] | (uint32_t)p[1] << 8 | (uint32_t)p[2] << 16 | (uint32_t)p[3] << 24;
}

static int32_t rd_i32(const uint8_t *p) { return (int32_t)rd_u32(p); }

static float rd_f32(const uint8_t *p) {
    uint32_t u = rd_u32(p);
    float f;
    memcpy(&f, &u, sizeof f);
    return f;
}

int chotu_blob_init(chotu_blob *b, const void *buf, size_t len) {
    const uint8_t *p = (const uint8_t *)buf;
    if (!b || !buf) return -1;
    memset(b, 0, sizeof *b);
    if (len < 16) { fprintf(stderr, "chotu_meta: short header\n"); return -1; }
    uint32_t magic = rd_u32(p);
    uint32_t version = rd_u32(p + 4);
    uint32_t n_tensors = rd_u32(p + 8);
    uint32_t n_dims = rd_u32(p + 12);
    if (magic != CHOTU_MAGIC) { fprintf(stderr, "chotu_meta: bad magic\n"); return -1; }
    if (version != CHOTU_VERSION) { fprintf(stderr, "chotu_meta: bad version %u\n", version); return -1; }
    if (n_dims > 48 || 16 + 4 * n_dims > len) { fprintf(stderr, "chotu_meta: bad dims\n"); return -1; }
    b->n_dims = (int)n_dims;
    for (uint32_t i = 0; i < n_dims; i++) b->dims[i] = rd_i32(p + 16 + 4 * i);
    size_t pos = 16 + 4 * (size_t)n_dims;
    if (pos + 4 > len) return -1;
    uint32_t table_bytes = rd_u32(p + pos);
    pos += 4;
    if (table_bytes != n_tensors * ENTRY_BYTES || pos + table_bytes > len) {
        fprintf(stderr, "chotu_meta: table size mismatch\n");
        return -1;
    }
    b->table = p + pos;
    b->n_tensors = (int)n_tensors;
    pos += table_bytes;
    if (pos + 4 > len) return -1;
    uint32_t names_bytes = rd_u32(p + pos);
    pos += 4;
    if (pos + names_bytes > len) { fprintf(stderr, "chotu_meta: names overflow\n"); return -1; }
    b->names = (const char *)(p + pos);
    pos += names_bytes;
    pos += (-pos) % 64;
    if (pos > len) return -1;
    b->data = p + pos;
    b->data_bytes = len - pos;

    /* Validate every entry's name and payload bounds up front, so the model
     * code can trust the table it iterates. */
    for (int i = 0; i < b->n_tensors; i++) {
        const uint8_t *e = b->table + ENTRY_BYTES * (size_t)i;
        uint32_t noff = rd_u32(e), nlen = rd_u32(e + 4);
        uint32_t dtype = rd_u32(e + 8), ndim = rd_u32(e + 12);
        uint32_t count = rd_u32(e + 32), off = rd_u32(e + 36), rows = rd_u32(e + 40);
        if ((size_t)noff + nlen > names_bytes) { fprintf(stderr, "chotu_meta: name %d out of range\n", i); return -1; }
        if (ndim > 4) { fprintf(stderr, "chotu_meta: tensor %d rank %u\n", i, ndim); return -1; }
        if (dtype != CHOTU_DT_F32 && dtype != CHOTU_DT_I8) { fprintf(stderr, "chotu_meta: tensor %d dtype %u\n", i, dtype); return -1; }
        size_t bytes = (dtype == CHOTU_DT_I8) ? (size_t)count + 4 * (size_t)rows
                                              : 4 * (size_t)count;
        if ((size_t)off + bytes > b->data_bytes) {
            fprintf(stderr, "chotu_meta: tensor %d payload out of range\n", i);
            return -1;
        }
    }
    return 0;
}

int chotu_blob_find(const chotu_blob *b, const char *name, chotu_tensor *out) {
    if (!b || !name || !out) return -1;
    size_t want = strlen(name);
    for (int i = 0; i < b->n_tensors; i++) {
        const uint8_t *e = b->table + ENTRY_BYTES * (size_t)i;
        uint32_t noff = rd_u32(e), nlen = rd_u32(e + 4);
        if (nlen != want || memcmp(b->names + noff, name, want) != 0) continue;
        out->name = b->names + noff;
        out->dtype = (int)rd_u32(e + 8);
        out->ndim = (int)rd_u32(e + 12);
        for (int d = 0; d < 4; d++) out->dims[d] = rd_i32(e + 16 + 4 * d);
        out->count = rd_u32(e + 32);
        out->rows = rd_u32(e + 40);
        (void)rd_f32(e + 44);
        uint32_t off = rd_u32(e + 36);
        out->values = b->data + off;
        out->scales = (out->dtype == CHOTU_DT_I8)
                          ? (const float *)(b->data + off + out->count)
                          : NULL;
        return 0;
    }
    return -1;
}

long chotu_blob_count(const chotu_blob *b, const char *name) {
    chotu_tensor t;
    if (chotu_blob_find(b, name, &t) != 0) return -1;
    return (long)t.count;
}
