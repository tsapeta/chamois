/*
 * Chamois Pure C11 DEFLATE / Zlib / Gzip / CRC-32 Implementation (Zlib.c)
 *
 * Implements:
 * - IEEE 802.3 CRC-32 and RFC 1950 Adler-32
 * - RFC 1951 DEFLATE decompression (stored, fixed Huffman, dynamic Huffman)
 * - RFC 1951 DEFLATE compression (levels 0..9, LZ77 hash chains, lazy matching,
 *   length-limited canonical dynamic Huffman, fixed Huffman, and stored fallback)
 * - RFC 1950 zlib wrapper (CMF/FLG + Adler-32)
 * - RFC 1952 gzip wrapper (header flags + CRC-32 + ISIZE + concatenated members)
 */

#include "ChamoisZlib.h"

#include <stdlib.h>
#include <string.h>

/* -------------------------------------------------------------------------
 * CRC-32 (IEEE 802.3, read-only table, thread-safe) & Adler-32
 * ------------------------------------------------------------------------- */

static const uint32_t CH_CRC32_TABLE[256] = {
    0x00000000u, 0x77073096u, 0xEE0E612Cu, 0x990951BAu, 0x076DC419u, 0x706AF48Fu, 0xE963A535u, 0x9E6495A3u,
    0x0EDB8832u, 0x79DCB8A4u, 0xE0D5E91Eu, 0x97D2D988u, 0x09B64C2Bu, 0x7EB17CBDu, 0xE7B82D07u, 0x90BF1D91u,
    0x1DB71064u, 0x6AB020F2u, 0xF3B97148u, 0x84BE41DEu, 0x1ADAD47Du, 0x6DDDE4EBu, 0xF4D4B551u, 0x83D385C7u,
    0x136C9856u, 0x646BA8C0u, 0xFD62F97Au, 0x8A65C9ECu, 0x14015C4Fu, 0x63066CD9u, 0xFA0F3D63u, 0x8D080DF5u,
    0x3B6E20C8u, 0x4C69105Eu, 0xD56041E4u, 0xA2677172u, 0x3C03E4D1u, 0x4B04D447u, 0xD20D85FDu, 0xA50AB56Bu,
    0x35B5A8FAu, 0x42B2986Cu, 0xDBBBC9D6u, 0xACBCF940u, 0x32D86CE3u, 0x45DF5C75u, 0xDCD60DCFu, 0xABD13D59u,
    0x26D930ACu, 0x51DE003Au, 0xC8D75180u, 0xBFD06116u, 0x21B4F4B5u, 0x56B3C423u, 0xCFBA9599u, 0xB8BDA50Fu,
    0x2802B89Eu, 0x5F058808u, 0xC60CD9B2u, 0xB10BE924u, 0x2F6F7C87u, 0x58684C11u, 0xC1611DABu, 0xB6662D3Du,
    0x76DC4190u, 0x01DB7106u, 0x98D220BCu, 0xEFD5102Au, 0x71B18589u, 0x06B6B51Fu, 0x9FBFE4A5u, 0xE8B8D433u,
    0x7807C9A2u, 0x0F00F934u, 0x9609A88Eu, 0xE10E9818u, 0x7F6A0DBBu, 0x086D3D2Du, 0x91646C97u, 0xE6635C01u,
    0x6B6B51F4u, 0x1C6C6162u, 0x856530D8u, 0xF262004Eu, 0x6C0695EDu, 0x1B01A57Bu, 0x8208F4C1u, 0xF50FC457u,
    0x65B0D9C6u, 0x12B7E950u, 0x8BBEB8EAu, 0xFCB9887Cu, 0x62DD1DDFu, 0x15DA2D49u, 0x8CD37CF3u, 0xFBD44C65u,
    0x4DB26158u, 0x3AB551CEu, 0xA3BC0074u, 0xD4BB30E2u, 0x4ADFA541u, 0x3DD895D7u, 0xA4D1C46Du, 0xD3D6F4FBu,
    0x4369E96Au, 0x346ED9FCu, 0xAD678846u, 0xDA60B8D0u, 0x44042D73u, 0x33031DE5u, 0xAA0A4C5Fu, 0xDD0D7CC9u,
    0x5005713Cu, 0x270241AAu, 0xBE0B1010u, 0xC90C2086u, 0x5768B525u, 0x206F85B3u, 0xB966D409u, 0xCE61E49Fu,
    0x5EDEF90Eu, 0x29D9C998u, 0xB0D09822u, 0xC7D7A8B4u, 0x59B33D17u, 0x2EB40D81u, 0xB7BD5C3Bu, 0xC0BA6CADu,
    0xEDB88320u, 0x9ABFB3B6u, 0x03B6E20Cu, 0x74B1D29Au, 0xEAD54739u, 0x9DD277AFu, 0x04DB2615u, 0x73DC1683u,
    0xE3630B12u, 0x94643B84u, 0x0D6D6A3Eu, 0x7A6A5AA8u, 0xE40ECF0Bu, 0x9309FF9Du, 0x0A00AE27u, 0x7D079EB1u,
    0xF00F9344u, 0x8708A3D2u, 0x1E01F268u, 0x6906C2FEu, 0xF762575Du, 0x806567CBu, 0x196C3671u, 0x6E6B06E7u,
    0xFED41B76u, 0x89D32BE0u, 0x10DA7A5Au, 0x67DD4ACCu, 0xF9B9DF6Fu, 0x8EBEEFF9u, 0x17B7BE43u, 0x60B08ED5u,
    0xD6D6A3E8u, 0xA1D1937Eu, 0x38D8C2C4u, 0x4FDFF252u, 0xD1BB67F1u, 0xA6BC5767u, 0x3FB506DDu, 0x48B2364Bu,
    0xD80D2BDAu, 0xAF0A1B4Cu, 0x36034AF6u, 0x41047A60u, 0xDF60EFC3u, 0xA867DF55u, 0x316E8EEFu, 0x4669BE79u,
    0xCB61B38Cu, 0xBC66831Au, 0x256FD2A0u, 0x5268E236u, 0xCC0C7795u, 0xBB0B4703u, 0x220216B9u, 0x5505262Fu,
    0xC5BA3BBEu, 0xB2BD0B28u, 0x2BB45A92u, 0x5CB36A04u, 0xC2D7FFA7u, 0xB5D0CF31u, 0x2CD99E8Bu, 0x5BDEAE1Du,
    0x9B64C2B0u, 0xEC63F226u, 0x756AA39Cu, 0x026D930Au, 0x9C0906A9u, 0xEB0E363Fu, 0x72076785u, 0x05005713u,
    0x95BF4A82u, 0xE2B87A14u, 0x7BB12BAEu, 0x0CB61B38u, 0x92D28E9Bu, 0xE5D5BE0Du, 0x7CDCEFB7u, 0x0BDBDF21u,
    0x86D3D2D4u, 0xF1D4E242u, 0x68DDB3F8u, 0x1FDA836Eu, 0x81BE16CDu, 0xF6B9265Bu, 0x6FB077E1u, 0x18B74777u,
    0x88085AE6u, 0xFF0F6A70u, 0x66063BCAu, 0x11010B5Cu, 0x8F659EFFu, 0xF862AE69u, 0x616BFFD3u, 0x166CCF45u,
    0xA00AE278u, 0xD70DD2EEu, 0x4E048354u, 0x3903B3C2u, 0xA7672661u, 0xD06016F7u, 0x4969474Du, 0x3E6E77DBu,
    0xAED16A4Au, 0xD9D65ADCu, 0x40DF0B66u, 0x37D83BF0u, 0xA9BCAE53u, 0xDEBB9EC5u, 0x47B2CF7Fu, 0x30B5FFE9u,
    0xBDBDF21Cu, 0xCABAC28Au, 0x53B39330u, 0x24B4A3A6u, 0xBAD03605u, 0xCDD70693u, 0x54DE5729u, 0x23D967BFu,
    0xB3667A2Eu, 0xC4614AB8u, 0x5D681B02u, 0x2A6F2B94u, 0xB40BBE37u, 0xC30C8EA1u, 0x5A05DF1Bu, 0x2D02EF8Du
};

uint32_t ch_zlib_crc32(uint32_t initialCrc, const uint8_t *data, size_t len) {
    if (!data || len == 0) return initialCrc;
    uint32_t crc = ~initialCrc;
    for (size_t i = 0; i < len; i++) {
        crc = CH_CRC32_TABLE[(crc ^ data[i]) & 0xFFu] ^ (crc >> 8);
    }
    return ~crc;
}

uint32_t ch_zlib_adler32(uint32_t initialAdler, const uint8_t *data, size_t len) {
    uint32_t s1 = initialAdler & 0xFFFFu;
    uint32_t s2 = (initialAdler >> 16) & 0xFFFFu;
    if (!data || len == 0) return (s2 << 16) | s1;
    const size_t nmax = 5552u;
    size_t pos = 0;
    while (pos < len) {
        size_t chunk = len - pos;
        if (chunk > nmax) chunk = nmax;
        for (size_t i = 0; i < chunk; i++) {
            s1 += data[pos + i];
            s2 += s1;
        }
        s1 %= 65521u;
        s2 %= 65521u;
        pos += chunk;
    }
    return (s2 << 16) | s1;
}

void ch_zlib_free(void *ptr) {
    free(ptr);
}

/* -------------------------------------------------------------------------
 * Shared RFC 1951 Tables & Dynamic Byte Buffer
 * ------------------------------------------------------------------------- */

static const uint16_t CH_LEN_BASE[29] = {
    3, 4, 5, 6, 7, 8, 9, 10, 11, 13, 15, 17, 19, 23, 27, 31,
    35, 43, 51, 59, 67, 83, 99, 115, 131, 163, 195, 227, 258
};
static const uint8_t CH_LEN_EXTRA[29] = {
    0, 0, 0, 0, 0, 0, 0, 0, 1, 1, 1, 1, 2, 2, 2, 2,
    3, 3, 3, 3, 4, 4, 4, 4, 5, 5, 5, 5, 0
};
static const uint16_t CH_DIST_BASE[30] = {
    1, 2, 3, 4, 5, 7, 9, 13, 17, 25, 33, 49, 65, 97, 129, 193,
    257, 385, 513, 769, 1025, 1537, 2049, 3073, 4097, 6145,
    8193, 12289, 16385, 24577
};
static const uint8_t CH_DIST_EXTRA[30] = {
    0, 0, 0, 0, 1, 1, 2, 2, 3, 3, 4, 4, 5, 5, 6, 6,
    7, 7, 8, 8, 9, 9, 10, 10, 11, 11, 12, 12, 13, 13
};
static const uint8_t CH_CL_ORDER[19] = {
    16, 17, 18, 0, 8, 7, 9, 6, 10, 5, 11, 4, 12, 3, 13, 2, 14, 1, 15
};

static uint16_t ch_bitrev(uint16_t v, int bits) {
    uint16_t r = 0;
    for (int i = 0; i < bits; i++) {
        r = (uint16_t)((r << 1) | (v & 1u));
        v >>= 1;
    }
    return r;
}

typedef struct ChByteBuf {
    uint8_t *data;
    size_t len;
    size_t cap;
    size_t maxLen;
} ChByteBuf;

static int32_t ch_buf_reserve(ChByteBuf *b, size_t add) {
    if (add > SIZE_MAX - b->len) return CH_ZLIB_ERR_MEM;
    size_t need = b->len + add;
    if (b->maxLen > 0 && need > b->maxLen) return CH_ZLIB_ERR_LIMIT;
    if (need <= b->cap) return CH_ZLIB_OK;
    size_t nextCap = b->cap ? b->cap : 256u;
    while (nextCap < need) {
        if (nextCap > SIZE_MAX / 2u) {
            nextCap = need;
            break;
        }
        nextCap *= 2u;
    }
    if (b->maxLen > 0 && nextCap > b->maxLen) nextCap = b->maxLen;
    uint8_t *p = (uint8_t *)realloc(b->data, nextCap);
    if (!p) return CH_ZLIB_ERR_MEM;
    b->data = p;
    b->cap = nextCap;
    return CH_ZLIB_OK;
}

static int32_t ch_buf_push_byte(ChByteBuf *b, uint8_t v) {
    if (b->len == b->cap) {
        int32_t st = ch_buf_reserve(b, 1u);
        if (st != CH_ZLIB_OK) return st;
    }
    b->data[b->len++] = v;
    return CH_ZLIB_OK;
}

static int32_t ch_buf_push_bytes(ChByteBuf *b, const uint8_t *src, size_t n) {
    if (n == 0) return CH_ZLIB_OK;
    int32_t st = ch_buf_reserve(b, n);
    if (st != CH_ZLIB_OK) return st;
    memcpy(b->data + b->len, src, n);
    b->len += n;
    return CH_ZLIB_OK;
}

/* -------------------------------------------------------------------------
 * RFC 1951 Inflate (Decompressor)
 * ------------------------------------------------------------------------- */

#define CH_INF_MAX_BITS 15
#define CH_INF_FAST_BITS 9
#define CH_INF_FAST_SIZE (1 << CH_INF_FAST_BITS)
#define CH_INF_FAST_MASK (CH_INF_FAST_SIZE - 1)

typedef struct ChInfTree {
    uint16_t fast[CH_INF_FAST_SIZE]; /* (sym << 4) | len, or 0 if slow/invalid */
    uint16_t count[CH_INF_MAX_BITS + 1];
    uint16_t firstCode[CH_INF_MAX_BITS + 1];
    uint16_t firstSym[CH_INF_MAX_BITS + 1];
    uint16_t symbols[288];
    int maxBits;
    int numSyms;
} ChInfTree;

static int32_t ch_inf_build_tree(ChInfTree *t, const uint8_t *lengths, int n, int allowEmptyOrSingle) {
    memset(t->fast, 0, sizeof(t->fast));
    memset(t->count, 0, sizeof(t->count));
    t->maxBits = 0;
    t->numSyms = 0;

    int nonZero = 0;
    for (int i = 0; i < n; i++) {
        uint8_t l = lengths[i];
        if (l > CH_INF_MAX_BITS) return CH_ZLIB_ERR_DATA;
        if (l > 0) {
            t->count[l]++;
            if ((int)l > t->maxBits) t->maxBits = (int)l;
            nonZero++;
        }
    }
    t->numSyms = nonZero;

    if (nonZero == 0) {
        return allowEmptyOrSingle ? CH_ZLIB_OK : CH_ZLIB_ERR_DATA;
    }

    int left = 1;
    uint16_t offsets[CH_INF_MAX_BITS + 1];
    uint16_t code = 0;
    uint16_t symOff = 0;
    for (int bits = 1; bits <= CH_INF_MAX_BITS; bits++) {
        left <<= 1;
        left -= (int)t->count[bits];
        if (left < 0) return CH_ZLIB_ERR_DATA; /* oversubscribed */
        t->firstCode[bits] = code;
        t->firstSym[bits] = symOff;
        offsets[bits] = symOff;
        code = (uint16_t)((code + t->count[bits]) << 1);
        symOff = (uint16_t)(symOff + t->count[bits]);
    }
    if (left > 0) {
        /* Per RFC 1951, an incomplete tree is valid only for 1-symbol trees of length 1. */
        if (!(allowEmptyOrSingle && nonZero == 1 && t->count[1] == 1)) {
            return CH_ZLIB_ERR_DATA;
        }
    }

    for (int i = 0; i < n; i++) {
        uint8_t l = lengths[i];
        if (l > 0) {
            t->symbols[offsets[l]++] = (uint16_t)i;
        }
    }

    /* Populate fast 9-bit lookup table */
    for (int bits = 1; bits <= CH_INF_FAST_BITS && bits <= t->maxBits; bits++) {
        uint16_t c = t->firstCode[bits];
        uint16_t sIdx = t->firstSym[bits];
        uint16_t cnt = t->count[bits];
        uint16_t step = (uint16_t)(1u << bits);
        for (uint16_t j = 0; j < cnt; j++) {
            uint16_t sym = t->symbols[sIdx + j];
            uint16_t rev = ch_bitrev((uint16_t)(c + j), bits);
            uint16_t entry = (uint16_t)((sym << 4) | (uint16_t)bits);
            for (uint16_t idx = rev; idx < CH_INF_FAST_SIZE; idx = (uint16_t)(idx + step)) {
                t->fast[idx] = entry;
            }
        }
    }
    return CH_ZLIB_OK;
}

typedef struct ChBitReader {
    const uint8_t *in;
    const uint8_t *inEnd;
    uint64_t bitbuf;
    int bitcnt;
} ChBitReader;

static inline void ch_br_refill(ChBitReader *br) {
    while (br->bitcnt <= 56 && br->in < br->inEnd) {
        br->bitbuf |= (uint64_t)(*br->in++) << br->bitcnt;
        br->bitcnt += 8;
    }
}

static inline int ch_br_read_bits(ChBitReader *br, int n, uint32_t *out) {
    if (br->bitcnt < n) ch_br_refill(br);
    if (br->bitcnt < n) return 0;
    *out = (uint32_t)(br->bitbuf & ((1ULL << n) - 1ULL));
    br->bitbuf >>= n;
    br->bitcnt -= n;
    return 1;
}

static inline void ch_br_align_byte(ChBitReader *br) {
    int skip = br->bitcnt & 7;
    br->bitbuf >>= skip;
    br->bitcnt -= skip;
}

static inline void ch_br_rewind_unused_bytes(ChBitReader *br) {
    ch_br_align_byte(br);
    size_t unusedBytes = (size_t)(br->bitcnt >> 3);
    br->in -= unusedBytes;
    br->bitbuf = 0;
    br->bitcnt = 0;
}

static int ch_inf_decode_sym(ChBitReader *br, const ChInfTree *t, uint16_t *outSym) {
    if (t->numSyms == 0) return 0;
    if (br->bitcnt < CH_INF_MAX_BITS) ch_br_refill(br);
    uint16_t fastEntry = t->fast[br->bitbuf & CH_INF_FAST_MASK];
    if (fastEntry != 0) {
        int len = (int)(fastEntry & 0x0Fu);
        if (br->bitcnt < len) return 0;
        br->bitbuf >>= len;
        br->bitcnt -= len;
        *outSym = (uint16_t)(fastEntry >> 4);
        return 1;
    }
    uint32_t code = 0;
    for (int bits = 1; bits <= t->maxBits; bits++) {
        if (br->bitcnt < 1) {
            ch_br_refill(br);
            if (br->bitcnt < 1) return 0;
        }
        code = (code << 1) | (uint32_t)(br->bitbuf & 1u);
        br->bitbuf >>= 1;
        br->bitcnt -= 1;
        uint32_t first = t->firstCode[bits];
        uint32_t cnt = t->count[bits];
        if (code >= first && (code - first) < cnt) {
            *outSym = t->symbols[t->firstSym[bits] + (code - first)];
            return 1;
        }
    }
    return 0;
}

static int32_t ch_inflate_raw_stream(
    const uint8_t *src,
    size_t srcLen,
    size_t *outConsumed,
    ChByteBuf *out
) {
    ChBitReader br;
    br.in = src;
    br.inEnd = src + srcLen;
    br.bitbuf = 0;
    br.bitcnt = 0;

    ChInfTree litTree;
    ChInfTree distTree;
    ChInfTree clTree;

    uint32_t bfinal = 0;
    do {
        uint32_t btype = 0;
        if (!ch_br_read_bits(&br, 1, &bfinal) || !ch_br_read_bits(&br, 2, &btype)) {
            return CH_ZLIB_ERR_DATA;
        }
        if (btype == 0u) {
            /* Uncompressed (stored) block */
            ch_br_rewind_unused_bytes(&br);
            if ((size_t)(br.inEnd - br.in) < 4u) return CH_ZLIB_ERR_DATA;
            uint16_t len = (uint16_t)((uint16_t)br.in[0] | ((uint16_t)br.in[1] << 8));
            uint16_t nlen = (uint16_t)((uint16_t)br.in[2] | ((uint16_t)br.in[3] << 8));
            br.in += 4;
            if ((uint16_t)(len ^ nlen) != 0xFFFFu) return CH_ZLIB_ERR_DATA;
            if ((size_t)(br.inEnd - br.in) < (size_t)len) return CH_ZLIB_ERR_DATA;
            int32_t st = ch_buf_push_bytes(out, br.in, (size_t)len);
            if (st != CH_ZLIB_OK) return st;
            br.in += len;
        } else if (btype == 1u || btype == 2u) {
            if (btype == 1u) {
                uint8_t fixedLit[288];
                uint8_t fixedDist[32];
                for (int i = 0; i <= 143; i++) fixedLit[i] = 8;
                for (int i = 144; i <= 255; i++) fixedLit[i] = 9;
                for (int i = 256; i <= 279; i++) fixedLit[i] = 7;
                for (int i = 280; i <= 287; i++) fixedLit[i] = 8;
                for (int i = 0; i < 32; i++) fixedDist[i] = 5;
                int32_t st = ch_inf_build_tree(&litTree, fixedLit, 288, 0);
                if (st != CH_ZLIB_OK) return st;
                st = ch_inf_build_tree(&distTree, fixedDist, 32, 0);
                if (st != CH_ZLIB_OK) return st;
            } else {
                uint32_t hlitRaw = 0, hdistRaw = 0, hclenRaw = 0;
                if (!ch_br_read_bits(&br, 5, &hlitRaw) ||
                    !ch_br_read_bits(&br, 5, &hdistRaw) ||
                    !ch_br_read_bits(&br, 4, &hclenRaw)) {
                    return CH_ZLIB_ERR_DATA;
                }
                int hlit = (int)hlitRaw + 257;
                int hdist = (int)hdistRaw + 1;
                int hclen = (int)hclenRaw + 4;
                if (hlit > 286 || hdist > 32) return CH_ZLIB_ERR_DATA;

                uint8_t clLens[19];
                memset(clLens, 0, sizeof(clLens));
                for (int i = 0; i < hclen; i++) {
                    uint32_t v = 0;
                    if (!ch_br_read_bits(&br, 3, &v)) return CH_ZLIB_ERR_DATA;
                    clLens[CH_CL_ORDER[i]] = (uint8_t)v;
                }
                int32_t st = ch_inf_build_tree(&clTree, clLens, 19, 1);
                if (st != CH_ZLIB_OK) return st;

                uint8_t allLens[286 + 32];
                int total = hlit + hdist;
                int idx = 0;
                while (idx < total) {
                    uint16_t sym = 0;
                    if (!ch_inf_decode_sym(&br, &clTree, &sym)) return CH_ZLIB_ERR_DATA;
                    if (sym < 16u) {
                        allLens[idx++] = (uint8_t)sym;
                    } else if (sym == 16u) {
                        if (idx == 0) return CH_ZLIB_ERR_DATA;
                        uint32_t extra = 0;
                        if (!ch_br_read_bits(&br, 2, &extra)) return CH_ZLIB_ERR_DATA;
                        int rep = (int)extra + 3;
                        if (idx + rep > total) return CH_ZLIB_ERR_DATA;
                        uint8_t prev = allLens[idx - 1];
                        for (int r = 0; r < rep; r++) allLens[idx++] = prev;
                    } else if (sym == 17u) {
                        uint32_t extra = 0;
                        if (!ch_br_read_bits(&br, 3, &extra)) return CH_ZLIB_ERR_DATA;
                        int rep = (int)extra + 3;
                        if (idx + rep > total) return CH_ZLIB_ERR_DATA;
                        for (int r = 0; r < rep; r++) allLens[idx++] = 0;
                    } else if (sym == 18u) {
                        uint32_t extra = 0;
                        if (!ch_br_read_bits(&br, 7, &extra)) return CH_ZLIB_ERR_DATA;
                        int rep = (int)extra + 11;
                        if (idx + rep > total) return CH_ZLIB_ERR_DATA;
                        for (int r = 0; r < rep; r++) allLens[idx++] = 0;
                    } else {
                        return CH_ZLIB_ERR_DATA;
                    }
                }
                if (allLens[256] == 0) return CH_ZLIB_ERR_DATA;
                st = ch_inf_build_tree(&litTree, allLens, hlit, 1);
                if (st != CH_ZLIB_OK) return st;
                st = ch_inf_build_tree(&distTree, allLens + hlit, hdist, 1);
                if (st != CH_ZLIB_OK) return st;
            }

            /* Decode literals and LZ77 matches */
            for (;;) {
                uint16_t sym = 0;
                if (!ch_inf_decode_sym(&br, &litTree, &sym)) return CH_ZLIB_ERR_DATA;
                if (sym < 256u) {
                    int32_t st = ch_buf_push_byte(out, (uint8_t)sym);
                    if (st != CH_ZLIB_OK) return st;
                } else if (sym == 256u) {
                    break;
                } else {
                    if (sym > 285u) return CH_ZLIB_ERR_DATA;
                    int lIdx = (int)sym - 257;
                    uint32_t extra = 0;
                    int lExtra = (int)CH_LEN_EXTRA[lIdx];
                    if (lExtra > 0 && !ch_br_read_bits(&br, lExtra, &extra)) return CH_ZLIB_ERR_DATA;
                    size_t matchLen = (size_t)CH_LEN_BASE[lIdx] + (size_t)extra;

                    uint16_t dSym = 0;
                    if (!ch_inf_decode_sym(&br, &distTree, &dSym)) return CH_ZLIB_ERR_DATA;
                    if (dSym >= 30u) return CH_ZLIB_ERR_DATA;
                    uint32_t dExtraVal = 0;
                    int dExtra = (int)CH_DIST_EXTRA[dSym];
                    if (dExtra > 0 && !ch_br_read_bits(&br, dExtra, &dExtraVal)) return CH_ZLIB_ERR_DATA;
                    size_t dist = (size_t)CH_DIST_BASE[dSym] + (size_t)dExtraVal;

                    if (dist == 0 || dist > out->len) return CH_ZLIB_ERR_DATA;
                    int32_t st = ch_buf_reserve(out, matchLen);
                    if (st != CH_ZLIB_OK) return st;

                    uint8_t *dst = out->data + out->len;
                    const uint8_t *copySrc = dst - dist;
                    if (dist >= matchLen) {
                        memcpy(dst, copySrc, matchLen);
                    } else {
                        for (size_t k = 0; k < matchLen; k++) {
                            dst[k] = copySrc[k];
                        }
                    }
                    out->len += matchLen;
                }
            }
        } else {
            return CH_ZLIB_ERR_DATA;
        }
    } while (!bfinal);

    ch_br_rewind_unused_bytes(&br);
    if (outConsumed) *outConsumed = (size_t)(br.in - src);
    return CH_ZLIB_OK;
}

/* -------------------------------------------------------------------------
 * RFC 1951 Deflate (Compressor)
 * ------------------------------------------------------------------------- */

typedef struct ChBitWriter {
    ChByteBuf *out;
    uint64_t bitbuf;
    int bitcnt;
    int32_t status;
} ChBitWriter;

static inline void ch_bw_put(ChBitWriter *bw, uint32_t bits, int count) {
    if (bw->status != CH_ZLIB_OK || count <= 0) return;
    bw->bitbuf |= ((uint64_t)bits) << bw->bitcnt;
    bw->bitcnt += count;
    while (bw->bitcnt >= 8) {
        bw->status = ch_buf_push_byte(bw->out, (uint8_t)(bw->bitbuf & 0xFFu));
        if (bw->status != CH_ZLIB_OK) return;
        bw->bitbuf >>= 8;
        bw->bitcnt -= 8;
    }
}

static inline void ch_bw_flush_byte(ChBitWriter *bw) {
    if (bw->status != CH_ZLIB_OK) return;
    if (bw->bitcnt > 0) {
        bw->status = ch_buf_push_byte(bw->out, (uint8_t)(bw->bitbuf & 0xFFu));
        bw->bitbuf = 0;
        bw->bitcnt = 0;
    }
}

/* Build canonical, length-limited (<= maxBits) Huffman code lengths from symbol frequencies.
 * Guarantees valid Kraft sum (1 << maxBits) whenever >= 2 symbols have non-zero frequency. */
typedef struct ChHuffNode {
    uint32_t freq;
    int16_t sym;   /* >= 0 for leaf, -1 for internal */
    int16_t left;
    int16_t right;
} ChHuffNode;

static void ch_build_huff_lengths(const uint32_t *freqs, int n, int maxBits, uint8_t *outLens) {
    memset(outLens, 0, (size_t)n);

    ChHuffNode nodes[2 * 288];
    int active[288];
    int activeCount = 0;
    int nodeCount = 0;

    for (int i = 0; i < n; i++) {
        if (freqs[i] > 0) {
            nodes[nodeCount].freq = freqs[i];
            nodes[nodeCount].sym = (int16_t)i;
            nodes[nodeCount].left = -1;
            nodes[nodeCount].right = -1;
            active[activeCount++] = nodeCount++;
        }
    }

    if (activeCount == 0) return;
    if (activeCount == 1) {
        outLens[nodes[active[0]].sym] = 1;
        return;
    }

    /* Repeatedly merge the two lowest-frequency nodes (n <= 286, so O(n^2) is ~20 us). */
    while (activeCount > 1) {
        int m1 = 0, m2 = 1;
        if (nodes[active[m2]].freq < nodes[active[m1]].freq) {
            int tmp = m1; m1 = m2; m2 = tmp;
        }
        for (int i = 2; i < activeCount; i++) {
            uint32_t f = nodes[active[i]].freq;
            if (f < nodes[active[m1]].freq) {
                m2 = m1;
                m1 = i;
            } else if (f < nodes[active[m2]].freq) {
                m2 = i;
            }
        }
        int n1 = active[m1];
        int n2 = active[m2];
        int parent = nodeCount++;
        nodes[parent].freq = nodes[n1].freq + nodes[n2].freq;
        nodes[parent].sym = -1;
        nodes[parent].left = (int16_t)n1;
        nodes[parent].right = (int16_t)n2;

        if (m1 < m2) {
            active[m1] = parent;
            active[m2] = active[--activeCount];
        } else {
            active[m2] = parent;
            active[m1] = active[--activeCount];
        }
    }

    /* Compute raw depths via iterative stack traversal */
    int stackNode[2 * 288];
    int stackDepth[2 * 288];
    int sp = 0;
    stackNode[sp] = active[0];
    stackDepth[sp] = 0;
    sp++;

    int needsClamp = 0;
    while (sp > 0) {
        sp--;
        int idx = stackNode[sp];
        int depth = stackDepth[sp];
        if (nodes[idx].sym >= 0) {
            if (depth > maxBits) {
                outLens[nodes[idx].sym] = (uint8_t)maxBits;
                needsClamp = 1;
            } else {
                outLens[nodes[idx].sym] = (uint8_t)(depth > 0 ? depth : 1);
            }
        } else {
            stackNode[sp] = nodes[idx].left;
            stackDepth[sp] = depth + 1;
            sp++;
            stackNode[sp] = nodes[idx].right;
            stackDepth[sp] = depth + 1;
            sp++;
        }
    }

    if (!needsClamp) return;

    /* Enforce exact Kraft sum == (1 << maxBits) after depth clamping */
    int target = 1 << maxBits;
    int kraft = 0;
    for (int i = 0; i < n; i++) {
        if (outLens[i] > 0) kraft += 1 << (maxBits - (int)outLens[i]);
    }
    /* Increase code length of least-frequent symbols with len < maxBits until kraft <= target */
    while (kraft > target) {
        int bestSym = -1;
        uint32_t bestFreq = UINT32_MAX;
        for (int i = 0; i < n; i++) {
            if (outLens[i] > 0 && (int)outLens[i] < maxBits) {
                if (bestSym < 0 || freqs[i] < bestFreq) {
                    bestSym = i;
                    bestFreq = freqs[i];
                }
            }
        }
        if (bestSym < 0) break;
        kraft -= 1 << (maxBits - (int)outLens[bestSym] - 1);
        outLens[bestSym]++;
    }
    /* Decrease code length of most-frequent fitting symbols until kraft == target */
    while (kraft < target) {
        int diff = target - kraft;
        int bestSym = -1;
        uint32_t bestFreq = 0;
        for (int i = 0; i < n; i++) {
            if (outLens[i] > 1) {
                int add = 1 << (maxBits - (int)outLens[i]);
                if (add <= diff && (bestSym < 0 || freqs[i] > bestFreq)) {
                    bestSym = i;
                    bestFreq = freqs[i];
                }
            }
        }
        if (bestSym < 0) break;
        kraft += 1 << (maxBits - (int)outLens[bestSym]);
        outLens[bestSym]--;
    }
}

/* Compute bit-reversed canonical codes ready to emit LSB-first via ch_bw_put */
static void ch_build_canonical_codes(const uint8_t *lens, int n, int maxBits, uint16_t *outCodes) {
    uint16_t count[16];
    uint16_t nextCode[16];
    memset(count, 0, sizeof(count));
    memset(outCodes, 0, (size_t)n * sizeof(uint16_t));
    for (int i = 0; i < n; i++) {
        if (lens[i] > 0) count[lens[i]]++;
    }
    uint16_t code = 0;
    for (int bits = 1; bits <= maxBits; bits++) {
        code = (uint16_t)((code + count[bits - 1]) << 1);
        nextCode[bits] = code;
    }
    for (int i = 0; i < n; i++) {
        uint8_t l = lens[i];
        if (l > 0) {
            outCodes[i] = ch_bitrev(nextCode[l]++, (int)l);
        }
    }
}

static inline int ch_len_to_code(int length) {
    if (length == 258) return 28;
    for (int i = 0; i < 28; i++) {
        if (length < (int)CH_LEN_BASE[i + 1]) return i;
    }
    return 27;
}

static inline int ch_dist_to_code(int dist) {
    for (int i = 0; i < 29; i++) {
        if (dist < (int)CH_DIST_BASE[i + 1]) return i;
    }
    return 29;
}

typedef struct ChDefToken {
    uint16_t litOrLen; /* 0..255 literal, or 257..514 (254 + matchLen, matchLen in 3..258) */
    uint16_t dist;     /* 0 for literal, 1..32768 for match */
} ChDefToken;

static int ch_rle_code_lengths(
    const uint8_t *lens,
    int total,
    uint8_t *rleSyms,
    uint8_t *rleExtra,
    uint32_t clFreqs[19]
) {
    memset(clFreqs, 0, 19 * sizeof(uint32_t));
    int outCount = 0;
    int i = 0;
    while (i < total) {
        uint8_t v = lens[i];
        int run = 1;
        while (i + run < total && lens[i + run] == v) run++;
        i += run;
        if (v == 0) {
            while (run > 0) {
                if (run >= 11) {
                    int take = run > 138 ? 138 : run;
                    rleSyms[outCount] = 18;
                    rleExtra[outCount] = (uint8_t)(take - 11);
                    clFreqs[18]++;
                    outCount++;
                    run -= take;
                } else if (run >= 3) {
                    rleSyms[outCount] = 17;
                    rleExtra[outCount] = (uint8_t)(run - 3);
                    clFreqs[17]++;
                    outCount++;
                    run = 0;
                } else {
                    rleSyms[outCount] = 0;
                    rleExtra[outCount] = 0;
                    clFreqs[0]++;
                    outCount++;
                    run--;
                }
            }
        } else {
            rleSyms[outCount] = v;
            rleExtra[outCount] = 0;
            clFreqs[v]++;
            outCount++;
            run--;
            while (run >= 3) {
                int take = run > 6 ? 6 : run;
                rleSyms[outCount] = 16;
                rleExtra[outCount] = (uint8_t)(take - 3);
                clFreqs[16]++;
                outCount++;
                run -= take;
            }
            while (run > 0) {
                rleSyms[outCount] = v;
                rleExtra[outCount] = 0;
                clFreqs[v]++;
                outCount++;
                run--;
            }
        }
    }
    return outCount;
}

static int ch_huff_kraft_valid(const uint8_t *lens, int n, int maxBits, int allowEmptyOrSingle) {
    int nonZero = 0;
    int kraft = 0;
    for (int i = 0; i < n; i++) {
        if (lens[i] > maxBits) return 0;
        if (lens[i] > 0) {
            nonZero++;
            kraft += 1 << (maxBits - (int)lens[i]);
        }
    }
    if (nonZero == 0) return allowEmptyOrSingle;
    if (nonZero == 1) return allowEmptyOrSingle && (kraft == (1 << (maxBits - 1)));
    return kraft == (1 << maxBits);
}

static void ch_emit_stored_blocks(
    ChBitWriter *bw,
    const uint8_t *raw,
    size_t rawLen,
    int isFinalBlock
) {
    size_t pos = 0;
    do {
        size_t chunk = rawLen - pos;
        if (chunk > 65535u) chunk = 65535u;
        int finalChunk = isFinalBlock && (pos + chunk == rawLen);
        ch_bw_put(bw, finalChunk ? 1u : 0u, 1);
        ch_bw_put(bw, 0u, 2); /* BTYPE = 00 */
        ch_bw_flush_byte(bw);
        if (bw->status != CH_ZLIB_OK) return;
        uint16_t len16 = (uint16_t)chunk;
        uint16_t nlen16 = (uint16_t)(~len16);
        uint8_t hdr[4] = {
            (uint8_t)(len16 & 0xFFu), (uint8_t)(len16 >> 8),
            (uint8_t)(nlen16 & 0xFFu), (uint8_t)(nlen16 >> 8)
        };
        bw->status = ch_buf_push_bytes(bw->out, hdr, 4u);
        if (bw->status != CH_ZLIB_OK) return;
        bw->status = ch_buf_push_bytes(bw->out, raw + pos, chunk);
        if (bw->status != CH_ZLIB_OK) return;
        pos += chunk;
    } while (pos < rawLen);
}

static void ch_emit_tokens(
    ChBitWriter *bw,
    const ChDefToken *tokens,
    size_t tokCount,
    const uint16_t *litCodes,
    const uint8_t *litLens,
    const uint16_t *distCodes,
    const uint8_t *distLens
) {
    for (size_t i = 0; i < tokCount; i++) {
        uint16_t d = tokens[i].dist;
        if (d == 0) {
            uint16_t lit = tokens[i].litOrLen;
            ch_bw_put(bw, litCodes[lit], (int)litLens[lit]);
        } else {
            int length = (int)tokens[i].litOrLen - 254;
            int lCode = ch_len_to_code(length);
            int lSym = 257 + lCode;
            ch_bw_put(bw, litCodes[lSym], (int)litLens[lSym]);
            int lExtra = (int)CH_LEN_EXTRA[lCode];
            if (lExtra > 0) {
                ch_bw_put(bw, (uint32_t)(length - (int)CH_LEN_BASE[lCode]), lExtra);
            }
            int dCode = ch_dist_to_code((int)d);
            ch_bw_put(bw, distCodes[dCode], (int)distLens[dCode]);
            int dExtra = (int)CH_DIST_EXTRA[dCode];
            if (dExtra > 0) {
                ch_bw_put(bw, (uint32_t)((int)d - (int)CH_DIST_BASE[dCode]), dExtra);
            }
        }
    }
    ch_bw_put(bw, litCodes[256], (int)litLens[256]); /* End-of-block */
}

static void ch_flush_deflate_block(
    ChBitWriter *bw,
    const ChDefToken *tokens,
    size_t tokCount,
    const uint8_t *rawBlock,
    size_t rawBlockLen,
    int isFinal
) {
    /* 1. Count symbol frequencies */
    uint32_t litFreqs[286];
    uint32_t distFreqs[30];
    memset(litFreqs, 0, sizeof(litFreqs));
    memset(distFreqs, 0, sizeof(distFreqs));
    litFreqs[256] = 1;

    uint64_t extraBitsTotal = 0;
    for (size_t i = 0; i < tokCount; i++) {
        if (tokens[i].dist == 0) {
            litFreqs[tokens[i].litOrLen]++;
        } else {
            int length = (int)tokens[i].litOrLen - 254;
            int lCode = ch_len_to_code(length);
            int dCode = ch_dist_to_code((int)tokens[i].dist);
            litFreqs[257 + lCode]++;
            distFreqs[dCode]++;
            extraBitsTotal += (uint64_t)CH_LEN_EXTRA[lCode] + (uint64_t)CH_DIST_EXTRA[dCode];
        }
    }

    /* 2. Build fixed Huffman tables & measure exact bit cost */
    uint8_t fixedLitLens[288];
    uint8_t fixedDistLens[32];
    for (int i = 0; i <= 143; i++) fixedLitLens[i] = 8;
    for (int i = 144; i <= 255; i++) fixedLitLens[i] = 9;
    for (int i = 256; i <= 279; i++) fixedLitLens[i] = 7;
    for (int i = 280; i <= 287; i++) fixedLitLens[i] = 8;
    for (int i = 0; i < 32; i++) fixedDistLens[i] = 5;

    uint64_t fixedBits = 3u + extraBitsTotal;
    for (int i = 0; i < 286; i++) fixedBits += (uint64_t)litFreqs[i] * (uint64_t)fixedLitLens[i];
    for (int i = 0; i < 30; i++) fixedBits += (uint64_t)distFreqs[i] * (uint64_t)fixedDistLens[i];

    /* 3. Build dynamic Huffman tables & measure exact bit cost */
    uint8_t dynLitLens[286];
    uint8_t dynDistLens[30];
    ch_build_huff_lengths(litFreqs, 286, 15, dynLitLens);
    ch_build_huff_lengths(distFreqs, 30, 15, dynDistLens);

    int hlit = 286;
    while (hlit > 257 && dynLitLens[hlit - 1] == 0) hlit--;
    int hdist = 30;
    while (hdist > 1 && dynDistLens[hdist - 1] == 0) hdist--;

    uint8_t combined[286 + 30];
    memcpy(combined, dynLitLens, (size_t)hlit);
    memcpy(combined + hlit, dynDistLens, (size_t)hdist);

    uint8_t rleSyms[286 + 30];
    uint8_t rleExtra[286 + 30];
    uint32_t clFreqs[19];
    int rleCount = ch_rle_code_lengths(combined, hlit + hdist, rleSyms, rleExtra, clFreqs);

    uint8_t clLens[19];
    ch_build_huff_lengths(clFreqs, 19, 7, clLens);

    int hclen = 19;
    while (hclen > 4 && clLens[CH_CL_ORDER[hclen - 1]] == 0) hclen--;

    uint64_t dynBits = 3u + 5u + 5u + 4u + (uint64_t)hclen * 3u + extraBitsTotal;
    for (int i = 0; i < rleCount; i++) {
        uint8_t s = rleSyms[i];
        dynBits += (uint64_t)clLens[s];
        if (s == 16) dynBits += 2u;
        else if (s == 17) dynBits += 3u;
        else if (s == 18) dynBits += 7u;
    }
    for (int i = 0; i < 286; i++) dynBits += (uint64_t)litFreqs[i] * (uint64_t)dynLitLens[i];
    for (int i = 0; i < 30; i++) dynBits += (uint64_t)distFreqs[i] * (uint64_t)dynDistLens[i];

    /* Verify dynamic trees satisfy strict Kraft equality (compatible with standard zlib) */
    int canUseDynamic =
        dynLitLens[256] > 0 &&
        ch_huff_kraft_valid(dynLitLens, hlit, 15, 0) &&
        ch_huff_kraft_valid(dynDistLens, hdist, 15, 1) &&
        ch_huff_kraft_valid(clLens, 19, 7, 0);

    /* 4. Measure stored block bit cost (exact including alignment) */
    uint64_t padBits = (uint64_t)((8 - ((bw->bitcnt + 3) & 7)) & 7);
    uint64_t numStoredChunks = rawBlockLen == 0 ? 1u : ((rawBlockLen + 65534u) / 65535u);
    uint64_t storedBits = 3u + padBits + numStoredChunks * 32u + (uint64_t)rawBlockLen * 8u;
    if (numStoredChunks > 1u) storedBits += (numStoredChunks - 1u) * 8u;

    uint64_t bestHuffBits = (canUseDynamic && dynBits < fixedBits) ? dynBits : fixedBits;
    if (storedBits <= bestHuffBits) {
        ch_emit_stored_blocks(bw, rawBlock, rawBlockLen, isFinal);
        return;
    }

    if (canUseDynamic && dynBits < fixedBits) {
        uint16_t clCodes[19];
        uint16_t litCodes[286];
        uint16_t distCodes[30];
        ch_build_canonical_codes(clLens, 19, 7, clCodes);
        ch_build_canonical_codes(dynLitLens, hlit, 15, litCodes);
        ch_build_canonical_codes(dynDistLens, hdist, 15, distCodes);

        ch_bw_put(bw, isFinal ? 1u : 0u, 1);
        ch_bw_put(bw, 2u, 2); /* BTYPE = 10 */
        ch_bw_put(bw, (uint32_t)(hlit - 257), 5);
        ch_bw_put(bw, (uint32_t)(hdist - 1), 5);
        ch_bw_put(bw, (uint32_t)(hclen - 4), 4);
        for (int i = 0; i < hclen; i++) {
            ch_bw_put(bw, (uint32_t)clLens[CH_CL_ORDER[i]], 3);
        }
        for (int i = 0; i < rleCount; i++) {
            uint8_t s = rleSyms[i];
            ch_bw_put(bw, clCodes[s], (int)clLens[s]);
            if (s == 16) ch_bw_put(bw, rleExtra[i], 2);
            else if (s == 17) ch_bw_put(bw, rleExtra[i], 3);
            else if (s == 18) ch_bw_put(bw, rleExtra[i], 7);
        }
        ch_emit_tokens(bw, tokens, tokCount, litCodes, dynLitLens, distCodes, dynDistLens);
    } else {
        uint16_t litCodes[288];
        uint16_t distCodes[32];
        ch_build_canonical_codes(fixedLitLens, 288, 15, litCodes);
        ch_build_canonical_codes(fixedDistLens, 32, 15, distCodes);
        ch_bw_put(bw, isFinal ? 1u : 0u, 1);
        ch_bw_put(bw, 1u, 2); /* BTYPE = 01 */
        ch_emit_tokens(bw, tokens, tokCount, litCodes, fixedLitLens, distCodes, fixedDistLens);
    }
}

#define CH_DEF_WIN_SIZE 32768u
#define CH_DEF_WIN_MASK (CH_DEF_WIN_SIZE - 1u)
#define CH_DEF_HASH_BITS 15
#define CH_DEF_HASH_SIZE (1u << CH_DEF_HASH_BITS)
#define CH_DEF_HASH_MASK (CH_DEF_HASH_SIZE - 1u)
#define CH_DEF_BLOCK_TOKENS 32768u

static inline uint32_t ch_def_hash3(const uint8_t *p) {
    uint32_t v = (uint32_t)p[0] | ((uint32_t)p[1] << 8) | ((uint32_t)p[2] << 16);
    return (v * 2654435761u) >> (32 - CH_DEF_HASH_BITS);
}

static size_t ch_find_match(
    const uint8_t *src,
    size_t srcLen,
    size_t pos,
    const uint32_t *head,
    const uint32_t *prev,
    int maxChain,
    int niceLen,
    size_t *outDist
) {
    size_t avail = srcLen - pos;
    if (avail < 3u) return 0;
    size_t maxLen = avail < 258u ? avail : 258u;
    uint32_t h = ch_def_hash3(src + pos);
    uint32_t curPlus1 = head[h];
    size_t bestLen = 2u;
    size_t bestDist = 0u;
    int chain = maxChain;

    uint8_t b0 = src[pos];
    uint8_t b1 = src[pos + 1];

    while (curPlus1 != 0u && chain-- > 0) {
        size_t cur = (size_t)(curPlus1 - 1u);
        if (cur >= pos) break;
        size_t dist = pos - cur;
        if (dist == 0 || dist > CH_DEF_WIN_SIZE) break;
        const uint8_t *cand = src + cur;
        if (cand[bestLen] == src[pos + bestLen] && cand[0] == b0 && cand[1] == b1) {
            size_t len = 2u;
            while (len < maxLen && cand[len] == src[pos + len]) len++;
            if (len > bestLen) {
                bestLen = len;
                bestDist = dist;
                if ((int)bestLen >= niceLen || bestLen == maxLen) break;
            }
        }
        uint32_t nextPlus1 = prev[cur & CH_DEF_WIN_MASK];
        if (nextPlus1 >= curPlus1) break;
        curPlus1 = nextPlus1;
    }
    if (bestLen >= 3u) {
        *outDist = bestDist;
        return bestLen;
    }
    return 0;
}

/* Writes the bytes [start, srcLen) of src as blocks. The bytes before start are the history for matches.
 * The last block has the final flag if isLast. */
static int32_t ch_deflate_segment(
    ChBitWriter *bw,
    const uint8_t *src,
    size_t start,
    size_t srcLen,
    int32_t level,
    int isLast
) {
    if (level < 0) level = 6;
    if (level > 9) level = 9;

    if (level == 0 || srcLen == start) {
        ch_emit_stored_blocks(bw, src ? src + start : (const uint8_t *)"", srcLen - start, isLast);
        return bw->status;
    }

    static const int chainTable[10] = { 0, 4, 8, 16, 24, 32, 64, 128, 256, 512 };
    static const int niceTable[10]  = { 0, 8, 16, 32, 48, 64, 128, 192, 258, 258 };
    int maxChain = chainTable[level];
    int niceLen = niceTable[level];
    int useLazy = (level >= 4);

    uint32_t *head = (uint32_t *)calloc(CH_DEF_HASH_SIZE, sizeof(uint32_t));
    uint32_t *prev = (uint32_t *)calloc(CH_DEF_WIN_SIZE, sizeof(uint32_t));
    ChDefToken *tokens = (ChDefToken *)malloc(CH_DEF_BLOCK_TOKENS * sizeof(ChDefToken));
    if (!head || !prev || !tokens) {
        free(head);
        free(prev);
        free(tokens);
        return CH_ZLIB_ERR_MEM;
    }

    size_t tokCount = 0;
    size_t blockStart = start;
    size_t pos = start;
    for (size_t p = start > CH_DEF_WIN_SIZE ? start - CH_DEF_WIN_SIZE : 0u; p < start && p + 2u < srcLen; p++) {
        uint32_t h = ch_def_hash3(src + p);
        prev[p & CH_DEF_WIN_MASK] = head[h];
        head[h] = (uint32_t)(p + 1u);
    }

    while (pos < srcLen) {
        size_t dist = 0;
        size_t matchLen = ch_find_match(src, srcLen, pos, head, prev, maxChain, niceLen, &dist);

        /* Insert current position into hash chain (stored as pos + 1; 0 = empty) */
        if (pos + 2u < srcLen && pos < (size_t)UINT32_MAX) {
            uint32_t h = ch_def_hash3(src + pos);
            prev[pos & CH_DEF_WIN_MASK] = head[h];
            head[h] = (uint32_t)(pos + 1u);
        }

        /* Lazy matching: check if pos + 1 yields a strictly better match */
        if (useLazy && matchLen >= 3u && (int)matchLen < niceLen && pos + 3u < srcLen) {
            size_t nextDist = 0;
            size_t nextLen = ch_find_match(src, srcLen, pos + 1u, head, prev, maxChain >> 1, niceLen, &nextDist);
            if (nextLen > matchLen + 1u) {
                matchLen = 0;
            }
        }

        if (matchLen >= 3u) {
            tokens[tokCount].litOrLen = (uint16_t)(254u + matchLen);
            tokens[tokCount].dist = (uint16_t)dist;
            tokCount++;
            /* Insert skipped positions into hash chain (cap insertions for speed on long runs) */
            size_t insertLimit = (level >= 6) ? matchLen : (matchLen < 8u ? matchLen : 8u);
            for (size_t k = 1u; k < insertLimit && pos + k + 2u < srcLen; k++) {
                size_t p = pos + k;
                if (p >= (size_t)UINT32_MAX) break;
                uint32_t h = ch_def_hash3(src + p);
                prev[p & CH_DEF_WIN_MASK] = head[h];
                head[h] = (uint32_t)(p + 1u);
            }
            pos += matchLen;
        } else {
            tokens[tokCount].litOrLen = (uint16_t)src[pos];
            tokens[tokCount].dist = 0;
            tokCount++;
            pos++;
        }

        if (tokCount >= CH_DEF_BLOCK_TOKENS || pos == srcLen) {
            int isFinal = (isLast && pos == srcLen);
            ch_flush_deflate_block(bw, tokens, tokCount, src + blockStart, pos - blockStart, isFinal);
            if (bw->status != CH_ZLIB_OK) break;
            tokCount = 0;
            blockStart = pos;
        }
    }

    free(head);
    free(prev);
    free(tokens);
    return bw->status;
}

static int32_t ch_deflate_raw_stream(
    const uint8_t *src,
    size_t srcLen,
    int32_t level,
    ChByteBuf *out
) {
    ChBitWriter bw = { out, 0, 0, CH_ZLIB_OK };
    if (ch_deflate_segment(&bw, src, 0u, srcLen, level, 1) == CH_ZLIB_OK) ch_bw_flush_byte(&bw);
    return bw.status;
}

/* -------------------------------------------------------------------------
 * Wrappers: Raw DEFLATE, RFC 1950 Zlib, RFC 1952 Gzip, Auto-Detect
 * ------------------------------------------------------------------------- */

static int32_t ch_push_header(ChByteBuf *out, int32_t format, int32_t level) {
    if (format == CH_ZLIB_ZLIB) {
        /* RFC 1950 zlib header: CMF = 0x78 (32K window, deflate), FLG with FLEVEL & FCHECK */
        uint8_t cmf = 0x78u;
        uint8_t flevel = 2u; /* default */
        if (level == 0 || level == 1) flevel = 0u;
        else if (level >= 2 && level <= 5) flevel = 1u;
        else if (level >= 7) flevel = 3u;
        uint8_t flg = (uint8_t)(flevel << 6);
        uint32_t rem = (((uint32_t)cmf << 8) | (uint32_t)flg) % 31u;
        if (rem != 0) flg = (uint8_t)(flg + (31u - rem));
        uint8_t hdr[2] = { cmf, flg };
        return ch_buf_push_bytes(out, hdr, 2u);
    }
    if (format == CH_ZLIB_GZIP) {
        /* RFC 1952 10-byte gzip header */
        uint8_t xfl = 0u;
        if (level == 9) xfl = 2u;
        else if (level == 1) xfl = 4u;
        uint8_t hdr[10] = { 0x1Fu, 0x8Bu, 8u, 0u, 0u, 0u, 0u, 0u, xfl, 255u };
        return ch_buf_push_bytes(out, hdr, 10u);
    }
    return CH_ZLIB_OK;
}

/* checksum: Adler-32 for zlib and CRC-32 for gzip. size: the number of bytes of the text modulo 2^32. */
static int32_t ch_push_trailer(ChByteBuf *out, int32_t format, uint32_t checksum, uint32_t size) {
    uint8_t tr[8];
    if (format == CH_ZLIB_ZLIB) {
        for (int i = 0; i < 4; i++) tr[i] = (uint8_t)((checksum >> (24 - 8 * i)) & 0xFFu);
        return ch_buf_push_bytes(out, tr, 4u);
    }
    if (format == CH_ZLIB_GZIP) {
        for (int i = 0; i < 4; i++) {
            tr[i] = (uint8_t)((checksum >> (8 * i)) & 0xFFu);
            tr[4 + i] = (uint8_t)((size >> (8 * i)) & 0xFFu);
        }
        return ch_buf_push_bytes(out, tr, 8u);
    }
    return CH_ZLIB_OK;
}

int32_t ch_zlib_compress(
    int32_t format,
    int32_t level,
    const uint8_t *src,
    size_t srcLen,
    uint8_t **outBuf,
    size_t *outLen,
    size_t maxOutputLen
) {
    if (!outBuf || !outLen) return CH_ZLIB_ERR_PARAM;
    *outBuf = NULL;
    *outLen = 0;
    if (format != CH_ZLIB_RAW && format != CH_ZLIB_ZLIB && format != CH_ZLIB_GZIP) {
        return CH_ZLIB_ERR_PARAM;
    }
    if (level < -1 || level > 9) return CH_ZLIB_ERR_PARAM;

    ChByteBuf out;
    out.data = NULL;
    out.len = 0;
    out.cap = 0;
    out.maxLen = maxOutputLen;

    int32_t st = ch_push_header(&out, format, level);
    if (st != CH_ZLIB_OK) {
        free(out.data);
        return st;
    }

    st = ch_deflate_raw_stream(src, srcLen, level, &out);
    if (st != CH_ZLIB_OK) {
        free(out.data);
        return st;
    }

    uint32_t checksum = format == CH_ZLIB_ZLIB ? ch_zlib_adler32(1u, src, srcLen)
        : format == CH_ZLIB_GZIP ? ch_zlib_crc32(0u, src, srcLen) : 0u;
    st = ch_push_trailer(&out, format, checksum, (uint32_t)(srcLen & 0xFFFFFFFFu));
    if (st != CH_ZLIB_OK) {
        free(out.data);
        return st;
    }

    *outBuf = out.data;
    *outLen = out.len;
    return CH_ZLIB_OK;
}

static int32_t ch_decompress_zlib_stream(
    const uint8_t *src,
    size_t srcLen,
    ChByteBuf *out
) {
    if (!src || srcLen < 6u) return CH_ZLIB_ERR_DATA;
    uint8_t cmf = src[0];
    uint8_t flg = src[1];
    if ((cmf & 0x0Fu) != 8u) return CH_ZLIB_ERR_DATA;
    if ((cmf >> 4) > 7u) return CH_ZLIB_ERR_DATA;
    if ((((uint32_t)cmf << 8) | (uint32_t)flg) % 31u != 0u) return CH_ZLIB_ERR_DATA;
    if ((flg & 0x20u) != 0u) return CH_ZLIB_ERR_UNSUP; /* FDICT preset dictionary */

    size_t startOut = out->len;
    size_t consumed = 0;
    int32_t st = ch_inflate_raw_stream(src + 2u, srcLen - 2u, &consumed, out);
    if (st != CH_ZLIB_OK) return st;

    size_t trailerOff = 2u + consumed;
    if (trailerOff + 4u > srcLen) return CH_ZLIB_ERR_DATA;
    uint32_t expectedAdler =
        ((uint32_t)src[trailerOff] << 24) |
        ((uint32_t)src[trailerOff + 1u] << 16) |
        ((uint32_t)src[trailerOff + 2u] << 8) |
        (uint32_t)src[trailerOff + 3u];
    size_t outSize = out->len - startOut;
    uint32_t actualAdler = ch_zlib_adler32(1u, outSize > 0 ? out->data + startOut : NULL, outSize);
    if (actualAdler != expectedAdler) return CH_ZLIB_ERR_DATA;
    return CH_ZLIB_OK;
}

static int32_t ch_decompress_gzip_stream(
    const uint8_t *src,
    size_t srcLen,
    ChByteBuf *out
) {
    if (!src || srcLen < 18u) return CH_ZLIB_ERR_DATA;
    size_t pos = 0;
    while (pos < srcLen) {
        if (srcLen - pos < 18u) return CH_ZLIB_ERR_DATA;
        if (src[pos] != 0x1Fu || src[pos + 1u] != 0x8Bu || src[pos + 2u] != 8u) {
            return CH_ZLIB_ERR_DATA;
        }
        uint8_t flg = src[pos + 3u];
        if ((flg & 0xE0u) != 0u) return CH_ZLIB_ERR_DATA; /* reserved flags */
        size_t hdrStart = pos;
        pos += 10u;

        if (flg & 0x04u) { /* FEXTRA */
            if (srcLen - pos < 2u) return CH_ZLIB_ERR_DATA;
            uint16_t xlen = (uint16_t)((uint16_t)src[pos] | ((uint16_t)src[pos + 1u] << 8));
            pos += 2u;
            if (srcLen - pos < (size_t)xlen) return CH_ZLIB_ERR_DATA;
            pos += (size_t)xlen;
        }
        if (flg & 0x08u) { /* FNAME */
            while (pos < srcLen && src[pos] != 0u) pos++;
            if (pos >= srcLen) return CH_ZLIB_ERR_DATA;
            pos++;
        }
        if (flg & 0x10u) { /* FCOMMENT */
            while (pos < srcLen && src[pos] != 0u) pos++;
            if (pos >= srcLen) return CH_ZLIB_ERR_DATA;
            pos++;
        }
        if (flg & 0x02u) { /* FHCRC */
            if (srcLen - pos < 2u) return CH_ZLIB_ERR_DATA;
            uint16_t expectedHcrc = (uint16_t)((uint16_t)src[pos] | ((uint16_t)src[pos + 1u] << 8));
            uint16_t actualHcrc = (uint16_t)(ch_zlib_crc32(0u, src + hdrStart, pos - hdrStart) & 0xFFFFu);
            if (actualHcrc != expectedHcrc) return CH_ZLIB_ERR_DATA;
            pos += 2u;
        }

        size_t memberOutStart = out->len;
        size_t consumed = 0;
        int32_t st = ch_inflate_raw_stream(src + pos, srcLen - pos, &consumed, out);
        if (st != CH_ZLIB_OK) return st;
        pos += consumed;

        if (srcLen - pos < 8u) return CH_ZLIB_ERR_DATA;
        uint32_t expectedCrc =
            (uint32_t)src[pos] |
            ((uint32_t)src[pos + 1u] << 8) |
            ((uint32_t)src[pos + 2u] << 16) |
            ((uint32_t)src[pos + 3u] << 24);
        uint32_t expectedSize =
            (uint32_t)src[pos + 4u] |
            ((uint32_t)src[pos + 5u] << 8) |
            ((uint32_t)src[pos + 6u] << 16) |
            ((uint32_t)src[pos + 7u] << 24);
        pos += 8u;

        size_t memberLen = out->len - memberOutStart;
        uint32_t actualCrc = ch_zlib_crc32(0u, memberLen > 0 ? out->data + memberOutStart : NULL, memberLen);
        if (actualCrc != expectedCrc) return CH_ZLIB_ERR_DATA;
        if ((uint32_t)(memberLen & 0xFFFFFFFFu) != expectedSize) return CH_ZLIB_ERR_DATA;

        /* Stop if remaining trailing bytes do not start another gzip member (matches zlib behavior on padded tails) */
        if (pos < srcLen && !(srcLen - pos >= 2u && src[pos] == 0x1Fu && src[pos + 1u] == 0x8Bu)) {
            break;
        }
    }
    return CH_ZLIB_OK;
}

int32_t ch_zlib_decompress(
    int32_t format,
    const uint8_t *src,
    size_t srcLen,
    uint8_t **outBuf,
    size_t *outLen,
    size_t maxOutputLen
) {
    if (!outBuf || !outLen) return CH_ZLIB_ERR_PARAM;
    *outBuf = NULL;
    *outLen = 0;

    ChByteBuf out;
    out.data = NULL;
    out.len = 0;
    out.cap = 0;
    out.maxLen = maxOutputLen;

    int32_t st = CH_ZLIB_ERR_PARAM;
    if (format == CH_ZLIB_RAW) {
        if (!src && srcLen > 0) return CH_ZLIB_ERR_PARAM;
        if (srcLen == 0) return CH_ZLIB_ERR_DATA;
        st = ch_inflate_raw_stream(src, srcLen, NULL, &out);
    } else if (format == CH_ZLIB_ZLIB) {
        st = ch_decompress_zlib_stream(src, srcLen, &out);
    } else if (format == CH_ZLIB_GZIP) {
        st = ch_decompress_gzip_stream(src, srcLen, &out);
    } else if (format == CH_ZLIB_AUTO) {
        if (src && srcLen >= 2u && src[0] == 0x1Fu && src[1] == 0x8Bu) {
            st = ch_decompress_gzip_stream(src, srcLen, &out);
        } else {
            st = ch_decompress_zlib_stream(src, srcLen, &out);
        }
    }

    if (st != CH_ZLIB_OK) {
        free(out.data);
        return st;
    }

    *outBuf = out.data;
    *outLen = out.len;
    return CH_ZLIB_OK;
}

/* -------------------------------------------------------------------------
 * Streams (CompressionStream and DecompressionStream)
 *
 * The state is a block of memory without pointers that the caller owns, so a copy of the block is a
 * copy of the stream. The lengths in it are checked at each call, because it can come from a file.
 * ------------------------------------------------------------------------- */

#define CH_ZSTREAM_SEGMENT 65536u

typedef struct ChDeflateStream {
    int32_t format;
    int32_t level;
    uint32_t started;
    uint32_t bitcnt;
    uint64_t bitbuf;
    uint32_t checksum;
    uint32_t total;
    uint32_t historyLen; /* bytes of text before the pending ones */
    uint32_t pendingLen; /* bytes that no block has yet */
    uint8_t text[CH_DEF_WIN_SIZE + CH_ZSTREAM_SEGMENT];
} ChDeflateStream;

enum {
    CH_INF_HEADER = 0, /* fixed part of the header; count = bytes read */
    CH_INF_EXTRA_LENGTH,
    CH_INF_EXTRA,
    CH_INF_NAME,
    CH_INF_COMMENT,
    CH_INF_HEADER_CRC,
    CH_INF_BLOCK, /* the start of a block */
    CH_INF_STORED, /* count = bytes left */
    CH_INF_CODES,
    CH_INF_TRAILER, /* count = bytes read */
    CH_INF_END
};

typedef struct ChInflateStream {
    int32_t format;
    uint32_t phase;
    uint32_t count;
    uint32_t flags; /* FLG of the gzip header */
    uint32_t headerCrc;
    uint32_t isLastBlock;
    uint64_t bitbuf;
    uint32_t bitcnt;
    uint32_t checksum;
    uint32_t total;
    uint32_t pendingLen; /* bytes of input that are not enough for the next step */
    uint32_t windowLen;
    uint16_t litCount;
    uint16_t distCount;
    uint8_t lengths[288 + 32]; /* the code lengths of the current block */
    uint8_t field[8];
    uint8_t pending[1024]; /* more than the longest header of a block */
    uint8_t window[CH_DEF_WIN_SIZE];
} ChInflateStream;

size_t ch_deflate_stream_size(void) { return sizeof(ChDeflateStream); }
size_t ch_inflate_stream_size(void) { return sizeof(ChInflateStream); }

void ch_deflate_stream_init(void *state, int32_t format, int32_t level) {
    ChDeflateStream *s = (ChDeflateStream *)state;
    memset(s, 0, sizeof(*s));
    s->format = format;
    s->level = level;
    s->checksum = format == CH_ZLIB_ZLIB ? 1u : 0u;
}

void ch_inflate_stream_init(void *state, int32_t format) {
    ChInflateStream *s = (ChInflateStream *)state;
    memset(s, 0, sizeof(*s));
    s->format = format;
    s->checksum = format == CH_ZLIB_ZLIB ? 1u : 0u;
    s->phase = format == CH_ZLIB_RAW ? CH_INF_BLOCK : CH_INF_HEADER;
}

int32_t ch_deflate_stream_push(void *state, const uint8_t *src, size_t len, int32_t isLast, uint8_t **outBuf, size_t *outLen) {
    ChDeflateStream *s = (ChDeflateStream *)state;
    *outBuf = NULL;
    *outLen = 0;
    if (s->historyLen > CH_DEF_WIN_SIZE || s->pendingLen > CH_ZSTREAM_SEGMENT || s->bitcnt > 7u) return CH_ZLIB_ERR_PARAM;
    ChByteBuf out = { NULL, 0, 0, 0 };
    int32_t st = CH_ZLIB_OK;
    if (!s->started) {
        s->started = 1u;
        st = ch_push_header(&out, s->format, s->level);
    }
    if (len > 0) {
        if (s->format == CH_ZLIB_ZLIB) s->checksum = ch_zlib_adler32(s->checksum, src, len);
        else if (s->format == CH_ZLIB_GZIP) s->checksum = ch_zlib_crc32(s->checksum, src, len);
        s->total += (uint32_t)(len & 0xFFFFFFFFu);
    }
    ChBitWriter bw = { &out, s->bitbuf, (int)s->bitcnt, st };
    while (bw.status == CH_ZLIB_OK) {
        size_t room = CH_ZSTREAM_SEGMENT - s->pendingLen;
        size_t n = len < room ? len : room;
        if (n > 0) memcpy(s->text + s->historyLen + s->pendingLen, src, n);
        src += n;
        len -= n;
        s->pendingLen += (uint32_t)n;
        int last = isLast && len == 0;
        if (!last && s->pendingLen < CH_ZSTREAM_SEGMENT) break;
        size_t end = (size_t)s->historyLen + s->pendingLen;
        if (last && s->pendingLen == 0) {
            /* An empty block with the fixed codes */
            ch_bw_put(&bw, 1u, 1);
            ch_bw_put(&bw, 1u, 2);
            ch_bw_put(&bw, 0u, 7);
        } else if (ch_deflate_segment(&bw, s->text, s->historyLen, end, s->level, last) != CH_ZLIB_OK) {
            break;
        }
        size_t keep = end < CH_DEF_WIN_SIZE ? end : CH_DEF_WIN_SIZE;
        memmove(s->text, s->text + end - keep, keep);
        s->historyLen = (uint32_t)keep;
        s->pendingLen = 0;
        if (last) {
            ch_bw_flush_byte(&bw);
            if (bw.status == CH_ZLIB_OK) bw.status = ch_push_trailer(&out, s->format, s->checksum, s->total);
            break;
        }
    }
    s->bitbuf = bw.bitbuf;
    s->bitcnt = (uint32_t)bw.bitcnt;
    if (bw.status != CH_ZLIB_OK) {
        free(out.data);
        return bw.status;
    }
    *outBuf = out.data;
    *outLen = out.len;
    return CH_ZLIB_OK;
}

/* Reads the bits of a block header. Returns 1 when it is complete, 0 when more input is necessary, and
 * a negative error. */
static int32_t ch_inf_stream_block(ChInflateStream *s, ChBitReader *br) {
    uint32_t isLast = 0, type = 0;
    if (!ch_br_read_bits(br, 1, &isLast) || !ch_br_read_bits(br, 2, &type)) return 0;
    if (type == 0u) {
        ch_br_align_byte(br);
        uint32_t len = 0, inverse = 0;
        if (!ch_br_read_bits(br, 16, &len) || !ch_br_read_bits(br, 16, &inverse)) return 0;
        if ((len ^ inverse) != 0xFFFFu) return CH_ZLIB_ERR_DATA;
        s->count = len;
        s->phase = CH_INF_STORED;
    } else if (type == 1u) {
        for (int i = 0; i < 288; i++) s->lengths[i] = i <= 143 ? 8 : i <= 255 ? 9 : i <= 279 ? 7 : 8;
        for (int i = 0; i < 32; i++) s->lengths[288 + i] = 5;
        s->litCount = 288;
        s->distCount = 32;
        s->phase = CH_INF_CODES;
    } else if (type == 2u) {
        uint32_t lit = 0, dist = 0, cl = 0;
        if (!ch_br_read_bits(br, 5, &lit) || !ch_br_read_bits(br, 5, &dist) || !ch_br_read_bits(br, 4, &cl)) return 0;
        if (lit + 257u > 286u) return CH_ZLIB_ERR_DATA;
        uint8_t clLens[19] = { 0 };
        for (uint32_t i = 0; i < cl + 4u; i++) {
            uint32_t v = 0;
            if (!ch_br_read_bits(br, 3, &v)) return 0;
            clLens[CH_CL_ORDER[i]] = (uint8_t)v;
        }
        ChInfTree tree;
        if (ch_inf_build_tree(&tree, clLens, 19, 1) != CH_ZLIB_OK) return CH_ZLIB_ERR_DATA;
        uint32_t total = lit + 257u + dist + 1u, index = 0;
        uint8_t lengths[288 + 32];
        while (index < total) {
            ch_br_refill(br);
            int available = br->bitcnt;
            uint16_t sym = 0;
            /* Bits that match no code are an error only when there are enough of them. */
            if (!ch_inf_decode_sym(br, &tree, &sym)) return available < 7 ? 0 : CH_ZLIB_ERR_DATA;
            uint32_t repeat = 1, extra = 0;
            uint8_t value = (uint8_t)sym;
            if (sym >= 16u) {
                if (!ch_br_read_bits(br, sym == 16u ? 2 : sym == 17u ? 3 : 7, &extra)) return 0;
                repeat = extra + (sym == 18u ? 11u : 3u);
                if (sym == 16u && index == 0) return CH_ZLIB_ERR_DATA;
                value = sym == 16u ? lengths[index - 1] : 0;
            }
            if (index + repeat > total) return CH_ZLIB_ERR_DATA;
            while (repeat-- > 0) lengths[index++] = value;
        }
        if (lengths[256] == 0) return CH_ZLIB_ERR_DATA;
        memcpy(s->lengths, lengths, total);
        s->litCount = (uint16_t)(lit + 257u);
        s->distCount = (uint16_t)(dist + 1u);
        s->phase = CH_INF_CODES;
    } else {
        return CH_ZLIB_ERR_DATA;
    }
    s->isLastBlock = isLast;
    return 1;
}

/* Reads symbols until the block ends (1), the input ends (0), or out has limit bytes (0). */
static int32_t ch_inf_stream_codes(ChInflateStream *s, ChBitReader *br, ChByteBuf *out, size_t limit) {
    ChInfTree lit, dist;
    if (s->litCount > 288u || s->distCount > 32u) return CH_ZLIB_ERR_DATA;
    if (ch_inf_build_tree(&lit, s->lengths, s->litCount, 1) != CH_ZLIB_OK) return CH_ZLIB_ERR_DATA;
    if (ch_inf_build_tree(&dist, s->lengths + s->litCount, s->distCount, 1) != CH_ZLIB_OK) return CH_ZLIB_ERR_DATA;
    while (out->len < limit) {
        /* A symbol of a match has at most 48 bits. If they are not complete, the next call starts here. */
        ch_br_refill(br);
        ChBitReader start = *br;
        uint16_t sym = 0, dSym = 0;
        uint32_t extra = 0, dExtra = 0;
        if (!ch_inf_decode_sym(br, &lit, &sym)) {
            if (start.bitcnt >= CH_INF_MAX_BITS) return CH_ZLIB_ERR_DATA;
            *br = start;
            return 0;
        }
        if (sym < 256u) {
            int32_t st = ch_buf_push_byte(out, (uint8_t)sym);
            if (st != CH_ZLIB_OK) return st;
            continue;
        }
        if (sym == 256u) return 1;
        if (sym > 285u) return CH_ZLIB_ERR_DATA;
        int hasBits = ch_br_read_bits(br, CH_LEN_EXTRA[sym - 257u], &extra);
        int available = br->bitcnt;
        if (hasBits && !ch_inf_decode_sym(br, &dist, &dSym)) {
            if (available >= CH_INF_MAX_BITS) return CH_ZLIB_ERR_DATA;
            hasBits = 0;
        }
        if (hasBits && dSym >= 30u) return CH_ZLIB_ERR_DATA;
        if (!hasBits || !ch_br_read_bits(br, CH_DIST_EXTRA[dSym], &dExtra)) {
            *br = start;
            return 0;
        }
        size_t length = (size_t)CH_LEN_BASE[sym - 257u] + extra, distance = (size_t)CH_DIST_BASE[dSym] + dExtra;
        if (distance > out->len) return CH_ZLIB_ERR_DATA;
        int32_t st = ch_buf_reserve(out, length);
        if (st != CH_ZLIB_OK) return st;
        uint8_t *dst = out->data + out->len;
        const uint8_t *from = dst - distance;
        for (size_t k = 0; k < length; k++) dst[k] = from[k];
        out->len += length;
    }
    return 0;
}

/* One step of a header of zlib or gzip, or of a trailer, with one byte of input. */
static int32_t ch_inf_stream_byte(ChInflateStream *s, uint8_t byte) {
    if (s->phase != CH_INF_TRAILER && s->phase != CH_INF_HEADER_CRC) s->headerCrc = ch_zlib_crc32(s->headerCrc, &byte, 1u);
    switch (s->phase) {
        case CH_INF_HEADER:
            s->field[s->count++ & 7u] = byte;
            if (s->format == CH_ZLIB_ZLIB) {
                if (s->count < 2u) return CH_ZLIB_OK;
                if ((s->field[0] & 0x0Fu) != 8u || (s->field[0] >> 4) > 7u) return CH_ZLIB_ERR_DATA;
                if ((((uint32_t)s->field[0] << 8) | byte) % 31u != 0u || (byte & 0x20u) != 0u) return CH_ZLIB_ERR_DATA;
                s->phase = CH_INF_BLOCK;
                return CH_ZLIB_OK;
            }
            if (s->count == 4u) {
                if (s->field[0] != 0x1Fu || s->field[1] != 0x8Bu || s->field[2] != 8u || (byte & 0xE0u) != 0u) return CH_ZLIB_ERR_DATA;
                s->flags = byte;
            }
            if (s->count < 10u) return CH_ZLIB_OK;
            break;
        case CH_INF_EXTRA_LENGTH:
            s->field[s->count++ & 7u] = byte;
            if (s->count < 2u) return CH_ZLIB_OK;
            s->count = (uint32_t)s->field[0] | ((uint32_t)byte << 8);
            s->flags &= ~0x04u;
            if (s->count == 0) break;
            s->phase = CH_INF_EXTRA;
            return CH_ZLIB_OK;
        case CH_INF_EXTRA:
            if (--s->count > 0) return CH_ZLIB_OK;
            break;
        case CH_INF_NAME:
        case CH_INF_COMMENT:
            if (byte != 0) return CH_ZLIB_OK;
            s->flags &= s->phase == CH_INF_NAME ? ~0x08u : ~0x10u;
            break;
        case CH_INF_HEADER_CRC:
            s->field[s->count++ & 7u] = byte;
            if (s->count < 2u) return CH_ZLIB_OK;
            if (((uint32_t)s->field[0] | ((uint32_t)byte << 8)) != (s->headerCrc & 0xFFFFu)) return CH_ZLIB_ERR_DATA;
            s->flags &= ~0x02u;
            break;
        default: { /* CH_INF_TRAILER */
            uint32_t size = s->format == CH_ZLIB_ZLIB ? 4u : 8u;
            s->field[s->count++ & 7u] = byte;
            if (s->count < size) return CH_ZLIB_OK;
            uint32_t checksum = 0, total = 0;
            for (uint32_t i = 0; i < 4u; i++) {
                checksum |= (uint32_t)s->field[i] << (size == 4u ? 24u - 8u * i : 8u * i);
                total |= (uint32_t)s->field[4u + i] << (8u * i);
            }
            if (checksum != s->checksum || (size == 8u && total != s->total)) return CH_ZLIB_ERR_DATA;
            s->phase = CH_INF_END;
            return CH_ZLIB_OK;
        }
    }
    /* The next field of the gzip header */
    s->count = 0;
    s->phase = (s->flags & 0x04u) ? CH_INF_EXTRA_LENGTH : (s->flags & 0x08u) ? CH_INF_NAME
        : (s->flags & 0x10u) ? CH_INF_COMMENT : (s->flags & 0x02u) ? CH_INF_HEADER_CRC : CH_INF_BLOCK;
    return CH_ZLIB_OK;
}

/* Adds the output after `counted` to the checksum. */
static size_t ch_inf_stream_count(ChInflateStream *s, const ChByteBuf *out, size_t counted) {
    if (out->len > counted) {
        size_t n = out->len - counted;
        if (s->format == CH_ZLIB_ZLIB) s->checksum = ch_zlib_adler32(s->checksum, out->data + counted, n);
        else if (s->format == CH_ZLIB_GZIP) s->checksum = ch_zlib_crc32(s->checksum, out->data + counted, n);
        s->total += (uint32_t)(n & 0xFFFFFFFFu);
    }
    return out->len;
}

/* The phase after the end of a block. The checksum must be ready before the trailer. */
static size_t ch_inf_stream_end_block(ChInflateStream *s, ChBitReader *br, const ChByteBuf *out, size_t counted) {
    s->count = 0;
    s->phase = CH_INF_BLOCK;
    if (!s->isLastBlock) return counted;
    ch_br_align_byte(br);
    s->phase = s->format == CH_ZLIB_RAW ? CH_INF_END : CH_INF_TRAILER;
    return ch_inf_stream_count(s, out, counted);
}

int32_t ch_inflate_stream_push(
    void *state,
    const uint8_t *src,
    size_t len,
    size_t maxOutput,
    size_t *consumed,
    uint8_t **outBuf,
    size_t *outLen
) {
    ChInflateStream *s = (ChInflateStream *)state;
    *outBuf = NULL;
    *outLen = 0;
    *consumed = 0;
    if (s->windowLen > CH_DEF_WIN_SIZE || s->pendingLen > sizeof(s->pending) || s->bitcnt > 7u) return CH_ZLIB_ERR_PARAM;

    /* The input starts with the bytes that the last call did not use. */
    uint8_t *joined = NULL;
    const uint8_t *in = src;
    size_t inLen = len;
    if (s->pendingLen > 0) {
        inLen = (size_t)s->pendingLen + len;
        joined = (uint8_t *)malloc(inLen);
        if (!joined) return CH_ZLIB_ERR_MEM;
        memcpy(joined, s->pending, s->pendingLen);
        if (len > 0) memcpy(joined + s->pendingLen, src, len);
        in = joined;
    }
    ChBitReader br = { in, in + inLen, s->bitbuf, (int)s->bitcnt };
    ChByteBuf out = { NULL, 0, 0, 0 };
    int32_t st = ch_buf_push_bytes(&out, s->window, s->windowLen);
    size_t base = s->windowLen, counted = base;
    size_t limit = base + maxOutput;

    while (st == CH_ZLIB_OK && out.len < limit) {
        if (s->phase == CH_INF_END) {
            ch_br_rewind_unused_bytes(&br);
            if (br.in == br.inEnd) break;
            /* A gzip file can have more members. All other bytes are an error. */
            if (s->format != CH_ZLIB_GZIP || br.in[0] != 0x1Fu) {
                st = CH_ZLIB_ERR_DATA;
                break;
            }
            s->phase = CH_INF_HEADER;
            s->count = s->flags = s->headerCrc = s->checksum = s->total = 0;
        } else if (s->phase < CH_INF_BLOCK || s->phase == CH_INF_TRAILER) {
            uint32_t byte = 0;
            if (!ch_br_read_bits(&br, 8, &byte)) break;
            st = ch_inf_stream_byte(s, (uint8_t)byte);
        } else if (s->phase == CH_INF_STORED) {
            ch_br_rewind_unused_bytes(&br);
            size_t n = (size_t)(br.inEnd - br.in);
            if (n > s->count) n = s->count;
            if (n > limit - out.len) n = limit - out.len;
            if (n == 0 && s->count > 0) break;
            st = ch_buf_push_bytes(&out, br.in, n);
            br.in += n;
            s->count -= (uint32_t)n;
            if (s->count == 0) counted = ch_inf_stream_end_block(s, &br, &out, counted);
        } else if (s->phase == CH_INF_BLOCK) {
            ChBitReader start = br;
            int32_t result = ch_inf_stream_block(s, &br);
            if (result < 0) st = result;
            if (result == 0) {
                br = start;
                break;
            }
        } else {
            int32_t result = ch_inf_stream_codes(s, &br, &out, limit);
            if (result < 0) st = result;
            if (result == 0) break;
            if (result == 1) counted = ch_inf_stream_end_block(s, &br, &out, counted);
        }
    }

    if (st == CH_ZLIB_OK) ch_inf_stream_count(s, &out, counted);
    /* The reader takes whole bytes in advance. The next call gets them again. */
    br.in -= br.bitcnt >> 3;
    br.bitcnt &= 7;
    br.bitbuf &= (1ULL << br.bitcnt) - 1ULL;
    size_t rest = (size_t)(br.inEnd - br.in);
    if (st == CH_ZLIB_OK) {
        /* With a full output, the caller gives the rest again. Else the rest is the start of a header. */
        int isFull = out.len >= limit;
        if (isFull) {
            size_t taken = inLen - rest;
            if (taken < s->pendingLen) {
                memmove(s->pending, s->pending + taken, s->pendingLen - taken);
                s->pendingLen -= (uint32_t)taken;
            } else {
                *consumed = taken - s->pendingLen;
                s->pendingLen = 0;
            }
        } else if (rest > sizeof(s->pending)) {
            st = CH_ZLIB_ERR_DATA;
        } else {
            if (rest > 0) memcpy(s->pending, br.in, rest);
            s->pendingLen = (uint32_t)rest;
            *consumed = len;
        }
        s->bitbuf = br.bitbuf;
        s->bitcnt = (uint32_t)br.bitcnt;
    }
    free(joined);
    if (st != CH_ZLIB_OK) {
        free(out.data);
        return st;
    }
    size_t keep = out.len < CH_DEF_WIN_SIZE ? out.len : CH_DEF_WIN_SIZE;
    if (keep > 0) memcpy(s->window, out.data + out.len - keep, keep);
    s->windowLen = (uint32_t)keep;
    size_t produced = out.len - base;
    if (produced > 0) memmove(out.data, out.data + base, produced);
    *outBuf = out.data;
    *outLen = produced;
    return CH_ZLIB_OK;
}

int32_t ch_inflate_stream_is_complete(const void *state) {
    const ChInflateStream *s = (const ChInflateStream *)state;
    return s->phase == CH_INF_END && s->pendingLen == 0 ? 1 : 0;
}
