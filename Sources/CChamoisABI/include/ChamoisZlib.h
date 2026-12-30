/*
 * Chamois Pure C11 DEFLATE / Zlib / Gzip / CRC-32 Implementation (ChamoisZlib.h)
 *
 * Self-contained RFC 1951 (DEFLATE), RFC 1950 (zlib), and RFC 1952 (gzip)
 * compression and decompression with zero external library dependencies across
 * macOS, iOS, Linux, and Windows.
 */

#ifndef CHAMOIS_ZLIB_H
#define CHAMOIS_ZLIB_H

#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

typedef enum ChZlibFormat {
    CH_ZLIB_RAW  = 0, /* RFC 1951 raw DEFLATE */
    CH_ZLIB_ZLIB = 1, /* RFC 1950 zlib (2-byte header + Adler-32 trailer) */
    CH_ZLIB_GZIP = 2, /* RFC 1952 gzip (10+ byte header + CRC-32 + ISIZE) */
    CH_ZLIB_AUTO = 3  /* Decompress only: auto-detect gzip (1F 8B) or zlib */
} ChZlibFormat;

typedef enum ChZlibStatus {
    CH_ZLIB_OK        = 0,
    CH_ZLIB_ERR_DATA  = -1, /* Corrupt or invalid compressed data */
    CH_ZLIB_ERR_MEM   = -2, /* Memory allocation failed */
    CH_ZLIB_ERR_LIMIT = -3, /* Output exceeded maxOutputLen */
    CH_ZLIB_ERR_PARAM = -4, /* Invalid argument */
    CH_ZLIB_ERR_UNSUP = -5  /* Unsupported feature (e.g. preset dictionary) */
} ChZlibStatus;

/* IEEE 802.3 CRC-32 (supports incremental initialCrc, matching Node.js zlib.crc32). */
uint32_t ch_zlib_crc32(uint32_t initialCrc, const uint8_t *data, size_t len);

/* RFC 1950 Adler-32 checksum. */
uint32_t ch_zlib_adler32(uint32_t initialAdler, const uint8_t *data, size_t len);

/* Compress `src[0..srcLen)` in `format` (RAW / ZLIB / GZIP) at `level` (-1 = default 6, or 0..9).
 * On CH_ZLIB_OK, writes a malloc'd buffer to `*outBuf` (caller frees with `ch_zlib_free`).
 * `maxOutputLen == 0` disables the output size cap. */
int32_t ch_zlib_compress(
    int32_t format,
    int32_t level,
    const uint8_t *src,
    size_t srcLen,
    uint8_t **outBuf,
    size_t *outLen,
    size_t maxOutputLen
);

/* Decompress `src[0..srcLen)` in `format` (RAW / ZLIB / GZIP / AUTO).
 * Supports multi-member concatenated gzip streams.
 * On CH_ZLIB_OK, writes a malloc'd buffer to `*outBuf` (caller frees with `ch_zlib_free`).
 * `maxOutputLen == 0` disables the output size cap. */
int32_t ch_zlib_decompress(
    int32_t format,
    const uint8_t *src,
    size_t srcLen,
    uint8_t **outBuf,
    size_t *outLen,
    size_t maxOutputLen
);

void ch_zlib_free(void *ptr);

/* Streams. The state is a block of `ch_..._stream_size()` bytes without pointers that the caller owns: a
 * copy of the block is a copy of the stream. The output is a new buffer (`ch_zlib_free`). */
size_t ch_deflate_stream_size(void);
size_t ch_inflate_stream_size(void);
void ch_deflate_stream_init(void *state, int32_t format, int32_t level);
void ch_inflate_stream_init(void *state, int32_t format);

/* Compresses `src`. The output is often empty: the stream keeps the text until it has 64 KiB of it. The call
 * with `isLast` writes the rest and the trailer. */
int32_t ch_deflate_stream_push(void *state, const uint8_t *src, size_t len, int32_t isLast, uint8_t **outBuf, size_t *outLen);

/* Decompresses `src` until all of it is used, or until the output has about `maxOutput` bytes. `consumed` is the
 * number of used bytes. A call with an output of `maxOutput` bytes or more must be repeated with the rest. */
int32_t ch_inflate_stream_push(
    void *state,
    const uint8_t *src,
    size_t len,
    size_t maxOutput,
    size_t *consumed,
    uint8_t **outBuf,
    size_t *outLen
);

/* 1 when the compressed data has its end, with the correct checksum. */
int32_t ch_inflate_stream_is_complete(const void *state);

#ifdef __cplusplus
}
#endif

#endif /* CHAMOIS_ZLIB_H */
