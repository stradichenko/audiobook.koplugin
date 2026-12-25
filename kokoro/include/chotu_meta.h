/* chotu_meta.h -- reader for the Chotu-TTS v0.3 weight blob.
 *
 * The blob is written by kokoro/tools/export_chotu_blobs.py. Layout:
 *
 *   u32 magic 'CHTU', u32 version, u32 n_tensors, u32 n_dims, i32 dims[n_dims]
 *   u32 table_bytes, { u32 name_off, u32 name_len, u32 dtype, u32 ndim,
 *                      i32 dims[4], u32 count, u32 data_off, u32 rows,
 *                      f32 scale } * n_tensors
 *   u32 names_bytes, u8 names[]
 *   zero padding to 64, then the tensor data, each tensor padded to 64
 *
 * MatMul weights are stored [out, in]; int8 tensors are followed by `rows`
 * fp32 per-output-channel scales. The reader is bounds-checked against the
 * buffer length and reports the first problem it finds; there is no partial
 * trust of a corrupt file.
 */
#ifndef CHOTU_META_H
#define CHOTU_META_H

#include <stddef.h>
#include <stdint.h>

#define CHOTU_MAGIC 0x55544843u    /* 'CHTU' */
#define CHOTU_VERSION 1u

#define CHOTU_DT_F32 0
#define CHOTU_DT_I8 1

typedef struct {
    int n_dims;
    int32_t dims[48];

    int n_tensors;
    const uint8_t *table;
    const char *names;
    const uint8_t *data;      /* start of the tensor data section */
    size_t data_bytes;
} chotu_blob;

typedef struct {
    const char *name;
    int dtype;
    int ndim;
    int dims[4];
    uint32_t count;           /* elements */
    uint32_t rows;            /* output channels for int8 tensors */
    const void *values;       /* int8 or fp32 payload */
    const float *scales;      /* per-row scales for int8, else NULL */
} chotu_tensor;

/* Parses the header and validates every entry against the buffer. Returns 0
 * on success, -1 on a malformed blob (with a message on stderr). */
int chotu_blob_init(chotu_blob *b, const void *buf, size_t len);

/* Looks a tensor up by name. Returns 0, or -1 when the name is absent. */
int chotu_blob_find(const chotu_blob *b, const char *name, chotu_tensor *out);

/* Convenience: the tensor's element count, or -1 if missing. */
long chotu_blob_count(const chotu_blob *b, const char *name);

#endif
