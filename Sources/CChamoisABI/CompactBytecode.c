/*
 * Compact .chbc v4 bytecode encoder and decoder.
 *
 * Encodes canonical 32-bit Chamois bytecode instructions into a tight variable-width byte stream
 * (typically ~45% smaller than raw uint32_t words) while preserving bit-exact 1:1 decoding back
 * to the original uint32_t[] word array on first function execution.
 */

#include "DispatchABI.h"
#include <string.h>

/* Compact stream tag bytes (>= CH_OP_COUNT = 68). */
#define CBC_LOAD_IMM_RUN     0x80u /* [tag, startA, (immKind<<5)|(run-1)] for 2..32 consecutive LOAD_IMM */
#define CBC_LOAD_IMM_BASE    0x81u /* 0x81..0x87: [tag, a] for single LOAD_IMM with immKind 0..6 */
#define CBC_MOVE_4           0x88u /* [tag, (a<<4)|b] */
#define CBC_MOVE_8           0x89u /* [tag, a, b] */
#define CBC_JMP_8            0x8Au /* [tag, int8 sbx] */
#define CBC_JMP_16           0x8Bu /* [tag, lo, hi] */
#define CBC_LOAD_INT_8       0x8Cu /* [tag, a, int8 sbx] */
#define CBC_JMP_FALSE_8      0x8Du /* [tag, a, int8 sbx] */
#define CBC_JMP_TRUE_8       0x8Eu /* [tag, a, int8 sbx] */
#define CBC_CALL_4           0x8Fu /* [tag, (a<<4)|c, b] */

/* Two-word IC instructions with sequential icIdx elided (reconstructed as nextIc++). */
#define CBC_GET_PROP_BASE    0x90u /* +0: ab4+at8, +1: ab8+at8, +2: ab4+at16, +3: ab8+at16 */
#define CBC_SET_PROP_BASE    0x94u /* c=0; +0..+3 same layout */
#define CBC_SET_PROP_DEF     0x98u /* c=1; +0..+3 same layout */
#define CBC_GET_GLOBAL_8     0x9Cu /* [tag, a, at8] */
#define CBC_GET_GLOBAL_16    0x9Du /* [tag, a, atLo, atHi] */
#define CBC_SET_GLOBAL_8     0x9Eu /* [tag, a, at8] */
#define CBC_SET_GLOBAL_16    0x9Fu /* [tag, a, atLo, atHi] */
#define CBC_CALL_METHOD_4_8  0xA0u /* [tag, (a<<4)|c, b, at8] */
#define CBC_CALL_METHOD_8    0xA1u /* [tag, a, b, c, at8] */
#define CBC_CALL_METHOD_16   0xA2u /* [tag, a, b, c, atLo, atHi] */

/* ABx instructions with bx < 256. */
#define CBC_LOAD_STR_8       0xA3u /* [tag, a, bx8] */
#define CBC_LOAD_CONST_8     0xA4u /* [tag, a, bx8] */
#define CBC_NEW_CLOSURE_8    0xA5u /* [tag, a, bx8] */
#define CBC_NEW_OBJ_BUF_8    0xA6u /* [tag, a, bx8] */
#define CBC_NEW_ARR_BUF_8    0xA7u /* [tag, a, bx8] */

#define CBC_NEW_ARRAY_4      0xA8u /* [tag, a, (b<<4)|c] */
#define CBC_SET_CL_UPVAL_4   0xA9u /* [tag, (a<<4)|b, c] */
#define CBC_INC_REG_1        0xAAu /* [tag, a] (b==0, c==0) */
#define CBC_DEC_REG_1        0xABu /* [tag, a] (b==0, c==0) */
#define CBC_NOP_MARKER       0xACu /* [tag, a] (a!=0, bx==0) */

/* 12 common 2-register (a, b, c==0) opcodes: 0xB0..0xBB = nibble (2B), 0xC0..0xCB = byte (3B). */
#define CBC_AB4_BASE         0xB0u
#define CBC_AB8_BASE         0xC0u
#define CBC_AB_COUNT         12u

/* Lossless raw escape: [0xFF, raw word 0 .. raw word (wc-1)] using ch_insn_word_count(w0). */
#define CBC_RAW              0xFFu

static const uint8_t cbc_ab_ops[CBC_AB_COUNT] = {
    CH_OP_NEG,
    CH_OP_NOT,
    CH_OP_BIT_NOT,
    CH_OP_TYPEOF,
    CH_OP_GET_LENGTH,
    CH_OP_ARRAY_PUSH,
    CH_OP_NEW_OBJECT,
    CH_OP_NEW_CELL,
    CH_OP_LOAD_CELL,
    CH_OP_STORE_CELL,
    CH_OP_GET_UPVAL,
    CH_OP_SET_PROTO
};

static inline int cbc_ab_index(uint32_t op) {
    switch (op) {
        case CH_OP_NEG:        return 0;
        case CH_OP_NOT:        return 1;
        case CH_OP_BIT_NOT:    return 2;
        case CH_OP_TYPEOF:     return 3;
        case CH_OP_GET_LENGTH: return 4;
        case CH_OP_ARRAY_PUSH: return 5;
        case CH_OP_NEW_OBJECT: return 6;
        case CH_OP_NEW_CELL:   return 7;
        case CH_OP_LOAD_CELL:  return 8;
        case CH_OP_STORE_CELL: return 9;
        case CH_OP_GET_UPVAL:  return 10;
        case CH_OP_SET_PROTO:  return 11;
        default:               return -1;
    }
}

static inline void cbc_put_u32_le(uint8_t *dst, uint32_t v) {
    dst[0] = (uint8_t)(v & 0xFFu);
    dst[1] = (uint8_t)((v >> 8) & 0xFFu);
    dst[2] = (uint8_t)((v >> 16) & 0xFFu);
    dst[3] = (uint8_t)((v >> 24) & 0xFFu);
}

static inline uint32_t cbc_get_u32_le(const uint8_t *src) {
    return (uint32_t)src[0] |
           ((uint32_t)src[1] << 8) |
           ((uint32_t)src[2] << 16) |
           ((uint32_t)src[3] << 24);
}

size_t chamois_chbc_encode_func(
    const uint32_t *words,
    uint32_t wordCount,
    uint8_t *outBuf,
    size_t outCap
) {
    size_t out = 0;
    uint32_t pc = 0;
    uint32_t nextIc = 0;

    while (pc < wordCount) {
        const uint32_t w = words[pc];
        const uint32_t op = w & 0xFFu;
        const uint32_t a = (w >> 8) & 0xFFu;
        const uint32_t b = (w >> 16) & 0xFFu;
        const uint32_t c = (w >> 24) & 0xFFu;
        const uint32_t bx = w >> 16;
        const int32_t sbx = (int32_t)(int16_t)(uint16_t)bx;
        const uint32_t wc = ch_insn_word_count(w);

        /* Truncated multi-word instruction in malformed input: emit raw remaining words. */
        if (__builtin_expect(pc + wc > wordCount, 0)) {
            while (pc < wordCount) {
                if (out + 5u > outCap) return 0;
                outBuf[out++] = CBC_RAW;
                cbc_put_u32_le(outBuf + out, words[pc++]);
                out += 4u;
            }
            break;
        }

        /* 1. Consecutive CH_OP_LOAD_IMM runs (prologue undefined / TDZ clearing). */
        if (op == CH_OP_LOAD_IMM && c == 0u && b < 7u) {
            uint32_t run = 1u;
            while (pc + run < wordCount && run < 32u && a + run < 256u) {
                const uint32_t wn = words[pc + run];
                if (wn == ((uint32_t)CH_OP_LOAD_IMM | ((a + run) << 8) | (b << 16))) {
                    run++;
                } else {
                    break;
                }
            }
            if (run >= 2u) {
                if (out + 3u > outCap) return 0;
                outBuf[out++] = CBC_LOAD_IMM_RUN;
                outBuf[out++] = (uint8_t)a;
                outBuf[out++] = (uint8_t)((b << 5) | (run - 1u));
                pc += run;
                continue;
            }
            if (out + 2u > outCap) return 0;
            outBuf[out++] = (uint8_t)(CBC_LOAD_IMM_BASE + b);
            outBuf[out++] = (uint8_t)a;
            pc += 1u;
            continue;
        }

        /* 2. Two-word IC instructions: elide sequential icIdx. */
        if (wc == 2u) {
            const uint32_t ext = words[pc + 1u];
            const uint32_t atom = ext & 0xFFFFu;
            const uint32_t icIdx = ext >> 16;

            if (icIdx == nextIc) {
                if (op == CH_OP_GET_PROP && c == 0u) {
                    const uint32_t smallAB = (a < 16u && b < 16u) ? 1u : 0u;
                    const uint32_t smallAt = (atom < 256u) ? 1u : 0u;
                    const size_t need = 1u + (smallAB ? 1u : 2u) + (smallAt ? 1u : 2u);
                    if (out + need > outCap) return 0;
                    outBuf[out++] = (uint8_t)(CBC_GET_PROP_BASE + (smallAB ? 0u : 1u) + (smallAt ? 0u : 2u));
                    if (smallAB) outBuf[out++] = (uint8_t)((a << 4) | b);
                    else { outBuf[out++] = (uint8_t)a; outBuf[out++] = (uint8_t)b; }
                    if (smallAt) outBuf[out++] = (uint8_t)atom;
                    else { outBuf[out++] = (uint8_t)(atom & 0xFFu); outBuf[out++] = (uint8_t)(atom >> 8); }
                    nextIc++;
                    pc += 2u;
                    continue;
                }
                if (op == CH_OP_SET_PROP && (c == 0u || c == 1u)) {
                    const uint32_t baseTag = (c == 0u) ? CBC_SET_PROP_BASE : CBC_SET_PROP_DEF;
                    const uint32_t smallAB = (a < 16u && b < 16u) ? 1u : 0u;
                    const uint32_t smallAt = (atom < 256u) ? 1u : 0u;
                    const size_t need = 1u + (smallAB ? 1u : 2u) + (smallAt ? 1u : 2u);
                    if (out + need > outCap) return 0;
                    outBuf[out++] = (uint8_t)(baseTag + (smallAB ? 0u : 1u) + (smallAt ? 0u : 2u));
                    if (smallAB) outBuf[out++] = (uint8_t)((a << 4) | b);
                    else { outBuf[out++] = (uint8_t)a; outBuf[out++] = (uint8_t)b; }
                    if (smallAt) outBuf[out++] = (uint8_t)atom;
                    else { outBuf[out++] = (uint8_t)(atom & 0xFFu); outBuf[out++] = (uint8_t)(atom >> 8); }
                    nextIc++;
                    pc += 2u;
                    continue;
                }
                if ((op == CH_OP_GET_GLOBAL || op == CH_OP_SET_GLOBAL) && bx == 0u) {
                    const uint32_t isGet = (op == CH_OP_GET_GLOBAL) ? 1u : 0u;
                    if (atom < 256u) {
                        if (out + 3u > outCap) return 0;
                        outBuf[out++] = isGet ? CBC_GET_GLOBAL_8 : CBC_SET_GLOBAL_8;
                        outBuf[out++] = (uint8_t)a;
                        outBuf[out++] = (uint8_t)atom;
                    } else {
                        if (out + 4u > outCap) return 0;
                        outBuf[out++] = isGet ? CBC_GET_GLOBAL_16 : CBC_SET_GLOBAL_16;
                        outBuf[out++] = (uint8_t)a;
                        outBuf[out++] = (uint8_t)(atom & 0xFFu);
                        outBuf[out++] = (uint8_t)(atom >> 8);
                    }
                    nextIc++;
                    pc += 2u;
                    continue;
                }
                if (op == CH_OP_CALL_METHOD) {
                    if (atom < 256u && a < 16u && c < 16u) {
                        if (out + 4u > outCap) return 0;
                        outBuf[out++] = CBC_CALL_METHOD_4_8;
                        outBuf[out++] = (uint8_t)((a << 4) | c);
                        outBuf[out++] = (uint8_t)b;
                        outBuf[out++] = (uint8_t)atom;
                    } else if (atom < 256u) {
                        if (out + 5u > outCap) return 0;
                        outBuf[out++] = CBC_CALL_METHOD_8;
                        outBuf[out++] = (uint8_t)a;
                        outBuf[out++] = (uint8_t)b;
                        outBuf[out++] = (uint8_t)c;
                        outBuf[out++] = (uint8_t)atom;
                    } else {
                        if (out + 6u > outCap) return 0;
                        outBuf[out++] = CBC_CALL_METHOD_16;
                        outBuf[out++] = (uint8_t)a;
                        outBuf[out++] = (uint8_t)b;
                        outBuf[out++] = (uint8_t)c;
                        outBuf[out++] = (uint8_t)(atom & 0xFFu);
                        outBuf[out++] = (uint8_t)(atom >> 8);
                    }
                    nextIc++;
                    pc += 2u;
                    continue;
                }
            }
            /* Non-sequential icIdx or unexpected unused fields: raw escape. */
            if (out + 9u > outCap) return 0;
            outBuf[out++] = CBC_RAW;
            cbc_put_u32_le(outBuf + out, w);
            cbc_put_u32_le(outBuf + out + 4u, ext);
            out += 8u;
            pc += 2u;
            continue;
        }

        /* 3. Variable-length switch tables: raw escape. */
        if (wc > 2u || op == CH_OP_SWITCH_INT || op == CH_OP_SWITCH_STR) {
            const size_t need = 1u + (size_t)wc * 4u;
            if (out + need > outCap) return 0;
            outBuf[out++] = CBC_RAW;
            for (uint32_t k = 0u; k < wc; k++) {
                cbc_put_u32_le(outBuf + out, words[pc + k]);
                out += 4u;
            }
            pc += wc;
            continue;
        }

        /* 4. Single-word compact forms. */
        if (op == CH_OP_NOP) {
            if (a == 0u && bx == 0u) {
                if (out + 1u > outCap) return 0;
                outBuf[out++] = (uint8_t)CH_OP_NOP;
            } else if (bx == 0u) {
                if (out + 2u > outCap) return 0;
                outBuf[out++] = CBC_NOP_MARKER;
                outBuf[out++] = (uint8_t)a;
            } else {
                if (out + 5u > outCap) return 0;
                outBuf[out++] = CBC_RAW;
                cbc_put_u32_le(outBuf + out, w);
                out += 4u;
            }
            pc += 1u;
            continue;
        }
        if (op == CH_OP_LEAVE_TRY) {
            if (a == 0u && bx == 0u) {
                if (out + 1u > outCap) return 0;
                outBuf[out++] = (uint8_t)CH_OP_LEAVE_TRY;
            } else {
                if (out + 5u > outCap) return 0;
                outBuf[out++] = CBC_RAW;
                cbc_put_u32_le(outBuf + out, w);
                out += 4u;
            }
            pc += 1u;
            continue;
        }
        if (op == CH_OP_RET || op == CH_OP_THROW || op == CH_OP_LOAD_THIS) {
            if (bx == 0u) {
                if (out + 2u > outCap) return 0;
                outBuf[out++] = (uint8_t)op;
                outBuf[out++] = (uint8_t)a;
            } else {
                if (out + 5u > outCap) return 0;
                outBuf[out++] = CBC_RAW;
                cbc_put_u32_le(outBuf + out, w);
                out += 4u;
            }
            pc += 1u;
            continue;
        }
        if (op == CH_OP_MOVE && c == 0u) {
            if (a < 16u && b < 16u) {
                if (out + 2u > outCap) return 0;
                outBuf[out++] = CBC_MOVE_4;
                outBuf[out++] = (uint8_t)((a << 4) | b);
            } else {
                if (out + 3u > outCap) return 0;
                outBuf[out++] = CBC_MOVE_8;
                outBuf[out++] = (uint8_t)a;
                outBuf[out++] = (uint8_t)b;
            }
            pc += 1u;
            continue;
        }
        if (op == CH_OP_JMP && a == 0u) {
            if (sbx >= -128 && sbx <= 127) {
                if (out + 2u > outCap) return 0;
                outBuf[out++] = CBC_JMP_8;
                outBuf[out++] = (uint8_t)(int8_t)sbx;
            } else {
                if (out + 3u > outCap) return 0;
                outBuf[out++] = CBC_JMP_16;
                outBuf[out++] = (uint8_t)(bx & 0xFFu);
                outBuf[out++] = (uint8_t)(bx >> 8);
            }
            pc += 1u;
            continue;
        }
        if ((op == CH_OP_LOAD_INT || op == CH_OP_JMP_FALSE || op == CH_OP_JMP_TRUE) &&
            sbx >= -128 && sbx <= 127) {
            if (out + 3u > outCap) return 0;
            outBuf[out++] = (op == CH_OP_LOAD_INT) ? CBC_LOAD_INT_8
                          : ((op == CH_OP_JMP_FALSE) ? CBC_JMP_FALSE_8 : CBC_JMP_TRUE_8);
            outBuf[out++] = (uint8_t)a;
            outBuf[out++] = (uint8_t)(int8_t)sbx;
            pc += 1u;
            continue;
        }
        if (op == CH_OP_CALL && a < 16u && c < 16u) {
            if (out + 3u > outCap) return 0;
            outBuf[out++] = CBC_CALL_4;
            outBuf[out++] = (uint8_t)((a << 4) | c);
            outBuf[out++] = (uint8_t)b;
            pc += 1u;
            continue;
        }
        if (bx < 256u) {
            if (op == CH_OP_LOAD_STR || op == CH_OP_LOAD_CONST || op == CH_OP_NEW_CLOSURE ||
                op == CH_OP_NEW_OBJ_BUF || op == CH_OP_NEW_ARR_BUF) {
                if (out + 3u > outCap) return 0;
                uint8_t tag = CBC_LOAD_STR_8;
                if (op == CH_OP_LOAD_CONST) tag = CBC_LOAD_CONST_8;
                else if (op == CH_OP_NEW_CLOSURE) tag = CBC_NEW_CLOSURE_8;
                else if (op == CH_OP_NEW_OBJ_BUF) tag = CBC_NEW_OBJ_BUF_8;
                else if (op == CH_OP_NEW_ARR_BUF) tag = CBC_NEW_ARR_BUF_8;
                outBuf[out++] = tag;
                outBuf[out++] = (uint8_t)a;
                outBuf[out++] = (uint8_t)bx;
                pc += 1u;
                continue;
            }
        }
        if (op == CH_OP_NEW_ARRAY && b < 16u && c < 16u) {
            if (out + 3u > outCap) return 0;
            outBuf[out++] = CBC_NEW_ARRAY_4;
            outBuf[out++] = (uint8_t)a;
            outBuf[out++] = (uint8_t)((b << 4) | c);
            pc += 1u;
            continue;
        }
        if (op == CH_OP_SET_CL_UPVAL && a < 16u && b < 16u) {
            if (out + 3u > outCap) return 0;
            outBuf[out++] = CBC_SET_CL_UPVAL_4;
            outBuf[out++] = (uint8_t)((a << 4) | b);
            outBuf[out++] = (uint8_t)c;
            pc += 1u;
            continue;
        }
        if ((op == CH_OP_INC_REG || op == CH_OP_DEC_REG) && bx == 0u) {
            if (out + 2u > outCap) return 0;
            outBuf[out++] = (op == CH_OP_INC_REG) ? CBC_INC_REG_1 : CBC_DEC_REG_1;
            outBuf[out++] = (uint8_t)a;
            pc += 1u;
            continue;
        }
        if (c == 0u) {
            const int abIdx = cbc_ab_index(op);
            if (abIdx >= 0) {
                if (a < 16u && b < 16u) {
                    if (out + 2u > outCap) return 0;
                    outBuf[out++] = (uint8_t)(CBC_AB4_BASE + (uint32_t)abIdx);
                    outBuf[out++] = (uint8_t)((a << 4) | b);
                } else {
                    if (out + 3u > outCap) return 0;
                    outBuf[out++] = (uint8_t)(CBC_AB8_BASE + (uint32_t)abIdx);
                    outBuf[out++] = (uint8_t)a;
                    outBuf[out++] = (uint8_t)b;
                }
                pc += 1u;
                continue;
            }
        }

        /* 5. Fallback: raw 4-byte canonical 1-word instruction (op < CH_OP_COUNT),
         * or CBC_RAW escape if op >= CH_OP_COUNT in synthetic test bytecode. */
        if (__builtin_expect(op < (uint32_t)CH_OP_COUNT, 1)) {
            if (out + 4u > outCap) return 0;
            cbc_put_u32_le(outBuf + out, w);
            out += 4u;
        } else {
            if (out + 5u > outCap) return 0;
            outBuf[out++] = CBC_RAW;
            cbc_put_u32_le(outBuf + out, w);
            out += 4u;
        }
        pc += 1u;
    }

    return out;
}

int chamois_chbc_decode_func(
    const uint8_t *inBuf,
    size_t inBytes,
    uint32_t *outWords,
    uint32_t expectedWords
) {
    const uint8_t *p = inBuf;
    const uint8_t *end = inBuf + inBytes;
    uint32_t out = 0u;
    uint32_t nextIc = 0u;

    while (out < expectedWords) {
        if (__builtin_expect(p >= end, 0)) return 0;
        const uint32_t tag = *p++;

        /* 1. Fast path for compact tags (>= 0x80). */
        if (tag >= 0x80u) {
            if (tag <= 0x87u) {
                if (tag == CBC_LOAD_IMM_RUN) {
                    if (__builtin_expect(p + 2 > end, 0)) return 0;
                    const uint32_t startA = p[0];
                    const uint32_t meta = p[1];
                    p += 2;
                    const uint32_t immKind = meta >> 5;
                    const uint32_t run = (meta & 0x1Fu) + 1u;
                    if (__builtin_expect(out + run > expectedWords || startA + run > 256u, 0)) return 0;
                    for (uint32_t k = 0u; k < run; k++) {
                        outWords[out++] = (uint32_t)CH_OP_LOAD_IMM | ((startA + k) << 8) | (immKind << 16);
                    }
                    continue;
                }
                if (__builtin_expect(p >= end, 0)) return 0;
                const uint32_t a = *p++;
                outWords[out++] = (uint32_t)CH_OP_LOAD_IMM | (a << 8) | ((tag - CBC_LOAD_IMM_BASE) << 16);
                continue;
            }
            if (tag <= 0x8Fu) {
                switch (tag) {
                    case CBC_MOVE_4: {
                        if (__builtin_expect(p >= end, 0)) return 0;
                        const uint32_t ab = *p++;
                        outWords[out++] = (uint32_t)CH_OP_MOVE | ((ab >> 4) << 8) | ((ab & 0xFu) << 16);
                        continue;
                    }
                    case CBC_MOVE_8: {
                        if (__builtin_expect(p + 2 > end, 0)) return 0;
                        outWords[out++] = (uint32_t)CH_OP_MOVE | ((uint32_t)p[0] << 8) | ((uint32_t)p[1] << 16);
                        p += 2;
                        continue;
                    }
                    case CBC_JMP_8: {
                        if (__builtin_expect(p >= end, 0)) return 0;
                        const uint16_t sbx = (uint16_t)(int16_t)(int8_t)(*p++);
                        outWords[out++] = (uint32_t)CH_OP_JMP | ((uint32_t)sbx << 16);
                        continue;
                    }
                    case CBC_JMP_16: {
                        if (__builtin_expect(p + 2 > end, 0)) return 0;
                        const uint32_t bx = (uint32_t)p[0] | ((uint32_t)p[1] << 8);
                        p += 2;
                        outWords[out++] = (uint32_t)CH_OP_JMP | (bx << 16);
                        continue;
                    }
                    case CBC_LOAD_INT_8:
                    case CBC_JMP_FALSE_8:
                    case CBC_JMP_TRUE_8: {
                        if (__builtin_expect(p + 2 > end, 0)) return 0;
                        const uint32_t op = (tag == CBC_LOAD_INT_8) ? (uint32_t)CH_OP_LOAD_INT
                                          : ((tag == CBC_JMP_FALSE_8) ? (uint32_t)CH_OP_JMP_FALSE : (uint32_t)CH_OP_JMP_TRUE);
                        const uint32_t a = p[0];
                        const uint16_t sbx = (uint16_t)(int16_t)(int8_t)p[1];
                        p += 2;
                        outWords[out++] = op | (a << 8) | ((uint32_t)sbx << 16);
                        continue;
                    }
                    case CBC_CALL_4: {
                        if (__builtin_expect(p + 2 > end, 0)) return 0;
                        const uint32_t ac = p[0];
                        const uint32_t b = p[1];
                        p += 2;
                        outWords[out++] = (uint32_t)CH_OP_CALL | ((ac >> 4) << 8) | (b << 16) | ((ac & 0xFu) << 24);
                        continue;
                    }
                    default:
                        return 0;
                }
            }
            if (tag <= 0x9Bu) {
                /* GET_PROP (0x90..0x93), SET_PROP c=0 (0x94..0x97), SET_PROP c=1 (0x98..0x9B). */
                if (__builtin_expect(out + 2u > expectedWords, 0)) return 0;
                const uint32_t sub = tag & 3u;
                const uint32_t op = (tag < 0x94u) ? (uint32_t)CH_OP_GET_PROP : (uint32_t)CH_OP_SET_PROP;
                const uint32_t cFlag = (tag >= 0x98u) ? 1u : 0u;
                uint32_t a, b, atom;
                if ((sub & 1u) == 0u) {
                    if (__builtin_expect(p >= end, 0)) return 0;
                    const uint32_t ab = *p++;
                    a = ab >> 4;
                    b = ab & 0xFu;
                } else {
                    if (__builtin_expect(p + 2 > end, 0)) return 0;
                    a = p[0];
                    b = p[1];
                    p += 2;
                }
                if ((sub & 2u) == 0u) {
                    if (__builtin_expect(p >= end, 0)) return 0;
                    atom = *p++;
                } else {
                    if (__builtin_expect(p + 2 > end, 0)) return 0;
                    atom = (uint32_t)p[0] | ((uint32_t)p[1] << 8);
                    p += 2;
                }
                outWords[out++] = op | (a << 8) | (b << 16) | (cFlag << 24);
                outWords[out++] = (nextIc++ << 16) | atom;
                continue;
            }
            if (tag <= 0xA2u) {
                if (__builtin_expect(out + 2u > expectedWords, 0)) return 0;
                if (tag <= 0x9Fu) {
                    const uint32_t op = (tag <= 0x9Du) ? (uint32_t)CH_OP_GET_GLOBAL : (uint32_t)CH_OP_SET_GLOBAL;
                    uint32_t a, atom;
                    if ((tag & 1u) == 0u) {
                        if (__builtin_expect(p + 2 > end, 0)) return 0;
                        a = p[0];
                        atom = p[1];
                        p += 2;
                    } else {
                        if (__builtin_expect(p + 3 > end, 0)) return 0;
                        a = p[0];
                        atom = (uint32_t)p[1] | ((uint32_t)p[2] << 8);
                        p += 3;
                    }
                    outWords[out++] = op | (a << 8);
                    outWords[out++] = (nextIc++ << 16) | atom;
                    continue;
                }
                uint32_t a, b, c, atom;
                if (tag == CBC_CALL_METHOD_4_8) {
                    if (__builtin_expect(p + 3 > end, 0)) return 0;
                    const uint32_t ac = p[0];
                    a = ac >> 4;
                    c = ac & 0xFu;
                    b = p[1];
                    atom = p[2];
                    p += 3;
                } else if (tag == CBC_CALL_METHOD_8) {
                    if (__builtin_expect(p + 4 > end, 0)) return 0;
                    a = p[0]; b = p[1]; c = p[2]; atom = p[3];
                    p += 4;
                } else {
                    if (__builtin_expect(p + 5 > end, 0)) return 0;
                    a = p[0]; b = p[1]; c = p[2];
                    atom = (uint32_t)p[3] | ((uint32_t)p[4] << 8);
                    p += 5;
                }
                outWords[out++] = (uint32_t)CH_OP_CALL_METHOD | (a << 8) | (b << 16) | (c << 24);
                outWords[out++] = (nextIc++ << 16) | atom;
                continue;
            }
            if (tag <= 0xA7u) {
                if (__builtin_expect(p + 2 > end, 0)) return 0;
                static const uint8_t abxOps[5] = {
                    CH_OP_LOAD_STR, CH_OP_LOAD_CONST, CH_OP_NEW_CLOSURE, CH_OP_NEW_OBJ_BUF, CH_OP_NEW_ARR_BUF
                };
                const uint32_t op = abxOps[tag - CBC_LOAD_STR_8];
                outWords[out++] = op | ((uint32_t)p[0] << 8) | ((uint32_t)p[1] << 16);
                p += 2;
                continue;
            }
            if (tag <= 0xACu) {
                switch (tag) {
                    case CBC_NEW_ARRAY_4: {
                        if (__builtin_expect(p + 2 > end, 0)) return 0;
                        const uint32_t a = p[0];
                        const uint32_t bc = p[1];
                        p += 2;
                        outWords[out++] = (uint32_t)CH_OP_NEW_ARRAY | (a << 8) | ((bc >> 4) << 16) | ((bc & 0xFu) << 24);
                        continue;
                    }
                    case CBC_SET_CL_UPVAL_4: {
                        if (__builtin_expect(p + 2 > end, 0)) return 0;
                        const uint32_t ab = p[0];
                        const uint32_t c = p[1];
                        p += 2;
                        outWords[out++] = (uint32_t)CH_OP_SET_CL_UPVAL | ((ab >> 4) << 8) | ((ab & 0xFu) << 16) | (c << 24);
                        continue;
                    }
                    case CBC_INC_REG_1:
                    case CBC_DEC_REG_1: {
                        if (__builtin_expect(p >= end, 0)) return 0;
                        const uint32_t op = (tag == CBC_INC_REG_1) ? (uint32_t)CH_OP_INC_REG : (uint32_t)CH_OP_DEC_REG;
                        outWords[out++] = op | ((uint32_t)(*p++) << 8);
                        continue;
                    }
                    case CBC_NOP_MARKER: {
                        if (__builtin_expect(p >= end, 0)) return 0;
                        outWords[out++] = (uint32_t)CH_OP_NOP | ((uint32_t)(*p++) << 8);
                        continue;
                    }
                    default:
                        return 0;
                }
            }
            if (tag >= CBC_AB4_BASE && tag < CBC_AB4_BASE + CBC_AB_COUNT) {
                if (__builtin_expect(p >= end, 0)) return 0;
                const uint32_t ab = *p++;
                const uint32_t op = cbc_ab_ops[tag - CBC_AB4_BASE];
                outWords[out++] = op | ((ab >> 4) << 8) | ((ab & 0xFu) << 16);
                continue;
            }
            if (tag >= CBC_AB8_BASE && tag < CBC_AB8_BASE + CBC_AB_COUNT) {
                if (__builtin_expect(p + 2 > end, 0)) return 0;
                const uint32_t op = cbc_ab_ops[tag - CBC_AB8_BASE];
                outWords[out++] = op | ((uint32_t)p[0] << 8) | ((uint32_t)p[1] << 16);
                p += 2;
                continue;
            }
            if (tag == CBC_RAW) {
                if (__builtin_expect(p + 4 > end, 0)) return 0;
                const uint32_t w0 = cbc_get_u32_le(p);
                p += 4;
                uint32_t wc = ch_insn_word_count(w0);
                if (out + wc > expectedWords) {
                    /* Support malformed trailing single-word raw entries in negative tests. */
                    if (out + 1u > expectedWords) return 0;
                    outWords[out++] = w0;
                    continue;
                }
                outWords[out++] = w0;
                if (wc > 1u) {
                    const size_t extraBytes = (size_t)(wc - 1u) * 4u;
                    if (__builtin_expect((size_t)(end - p) < extraBytes, 0)) return 0;
                    for (uint32_t k = 1u; k < wc; k++) {
                        outWords[out++] = cbc_get_u32_le(p);
                        p += 4;
                    }
                }
                continue;
            }
            return 0;
        }

        /* 2. Canonical opcode byte (< CH_OP_COUNT). */
        if (tag == CH_OP_NOP || tag == CH_OP_LEAVE_TRY) {
            outWords[out++] = tag;
            continue;
        }
        if (tag == CH_OP_RET || tag == CH_OP_THROW || tag == CH_OP_LOAD_THIS) {
            if (__builtin_expect(p >= end, 0)) return 0;
            outWords[out++] = tag | ((uint32_t)(*p++) << 8);
            continue;
        }
        if (__builtin_expect(tag >= (uint32_t)CH_OP_COUNT || p + 3 > end, 0)) return 0;
        outWords[out++] = tag | ((uint32_t)p[0] << 8) | ((uint32_t)p[1] << 16) | ((uint32_t)p[2] << 24);
        p += 3;
    }

    return 1;
}
