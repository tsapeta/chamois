// @ref LLP 0006#program-start -- The Swift module `Compression` imports Foundation, so that Swift code must not use it
//
// Brotli with the compression library of the system on Apple platforms (`libcompression`).
#include "ChamoisApple.h"

#if defined(__APPLE__)

#include <compression.h>
#include <stdlib.h>
#include "ChamoisZlib.h"

int32_t ch_apple_brotli(int32_t encodes, const uint8_t *src, size_t length, size_t maxOutput, uint8_t **outBytes, size_t *outLength) {
    static const uint8_t none = 0;
    *outBytes = NULL;
    *outLength = 0;
    compression_stream stream;
    const compression_stream_operation operation = encodes ? COMPRESSION_STREAM_ENCODE : COMPRESSION_STREAM_DECODE;
    if (compression_stream_init(&stream, operation, COMPRESSION_BROTLI) != COMPRESSION_STATUS_OK) return CH_ZLIB_ERR_MEM;
    stream.src_ptr = length > 0 ? src : &none;
    stream.src_size = length;

    uint8_t *bytes = NULL;
    size_t used = 0, capacity = 0;
    int32_t result = CH_ZLIB_OK;
    compression_status status = COMPRESSION_STATUS_OK;
    while (status == COMPRESSION_STATUS_OK) {
        if (capacity - used < 65536) {
            const size_t newCapacity = capacity == 0 ? 65536 : capacity * 2;
            uint8_t *grown = (uint8_t *)realloc(bytes, newCapacity);
            if (!grown) {
                result = CH_ZLIB_ERR_MEM;
                break;
            }
            bytes = grown;
            capacity = newCapacity;
        }
        const size_t space = capacity - used, unread = stream.src_size;
        stream.dst_ptr = bytes + used;
        stream.dst_size = space;
        status = compression_stream_process(&stream, COMPRESSION_STREAM_FINALIZE);
        used += space - stream.dst_size;
        if (maxOutput > 0 && used > maxOutput) {
            result = CH_ZLIB_ERR_LIMIT;
            break;
        }
        // Without progress, the input ends in the middle of the data.
        const int isStuck = status == COMPRESSION_STATUS_OK && stream.dst_size == space && stream.src_size == unread;
        if (status == COMPRESSION_STATUS_ERROR || isStuck) {
            result = CH_ZLIB_ERR_DATA;
            break;
        }
    }
    compression_stream_destroy(&stream);
    if (result != CH_ZLIB_OK) {
        free(bytes);
        return result;
    }
    *outBytes = bytes;
    *outLength = used;
    return CH_ZLIB_OK;
}

#endif
