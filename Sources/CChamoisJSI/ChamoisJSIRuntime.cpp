#include "ChamoisJSIRuntime.h"

#include <jsi/instrumentation.h>
#include <jsi/jsi.h>

#include <algorithm>
#include <array>
#include <atomic>
#include <cassert>
#include <cmath>
#include <condition_variable>
#include <cstring>
#include <limits>
#include <memory>
#include <mutex>
#if defined(__APPLE__)
#include <os/lock.h>
#include <pthread.h>
#endif
#include <stdexcept>
#include <string>
#include <thread>
#include <unordered_map>
#include <unordered_set>
#include <utility>
#include <vector>

#if defined(__aarch64__)
#include <arm_neon.h>
#endif

namespace chamois::jsi {

namespace fjsi = facebook::jsi;

namespace {

#if defined(__APPLE__)
struct ChJsiLock {
  os_unfair_lock inner = OS_UNFAIR_LOCK_INIT;
  void lock() noexcept { os_unfair_lock_lock(&inner); }
  void unlock() noexcept { os_unfair_lock_unlock(&inner); }
};
#else
struct ChJsiLock {
  std::mutex inner;
  void lock() noexcept { inner.lock(); }
  void unlock() noexcept { inner.unlock(); }
};
#endif

constexpr uint32_t kHandleChunkSize = 256;
constexpr uint32_t kMaxJsErrorDepth = 4;

inline bool isHeapPtrRaw(uint64_t v) noexcept {
  return v >= CH_FIRST_PTR_BITS;
}

#if defined(__aarch64__)
static const uint8_t kUtf8MixCompact[128][16] = {
    {0,1,2,3,4,5,6,7,8,9,10,11,12,13,14,15}, {0,1,4,5,6,7,8,9,10,11,12,13,14,15,255,255},
    {0,1,2,3,6,7,8,9,10,11,12,13,14,15,255,255}, {0,1,6,7,8,9,10,11,12,13,14,15,255,255,255,255},
    {0,1,2,3,4,5,8,9,10,11,12,13,14,15,255,255}, {0,1,4,5,8,9,10,11,12,13,14,15,255,255,255,255},
    {0,1,2,3,8,9,10,11,12,13,14,15,255,255,255,255}, {0,1,8,9,10,11,12,13,14,15,255,255,255,255,255,255},
    {0,1,2,3,4,5,6,7,10,11,12,13,14,15,255,255}, {0,1,4,5,6,7,10,11,12,13,14,15,255,255,255,255},
    {0,1,2,3,6,7,10,11,12,13,14,15,255,255,255,255}, {0,1,6,7,10,11,12,13,14,15,255,255,255,255,255,255},
    {0,1,2,3,4,5,10,11,12,13,14,15,255,255,255,255}, {0,1,4,5,10,11,12,13,14,15,255,255,255,255,255,255},
    {0,1,2,3,10,11,12,13,14,15,255,255,255,255,255,255}, {0,1,10,11,12,13,14,15,255,255,255,255,255,255,255,255},
    {0,1,2,3,4,5,6,7,8,9,12,13,14,15,255,255}, {0,1,4,5,6,7,8,9,12,13,14,15,255,255,255,255},
    {0,1,2,3,6,7,8,9,12,13,14,15,255,255,255,255}, {0,1,6,7,8,9,12,13,14,15,255,255,255,255,255,255},
    {0,1,2,3,4,5,8,9,12,13,14,15,255,255,255,255}, {0,1,4,5,8,9,12,13,14,15,255,255,255,255,255,255},
    {0,1,2,3,8,9,12,13,14,15,255,255,255,255,255,255}, {0,1,8,9,12,13,14,15,255,255,255,255,255,255,255,255},
    {0,1,2,3,4,5,6,7,12,13,14,15,255,255,255,255}, {0,1,4,5,6,7,12,13,14,15,255,255,255,255,255,255},
    {0,1,2,3,6,7,12,13,14,15,255,255,255,255,255,255}, {0,1,6,7,12,13,14,15,255,255,255,255,255,255,255,255},
    {0,1,2,3,4,5,12,13,14,15,255,255,255,255,255,255}, {0,1,4,5,12,13,14,15,255,255,255,255,255,255,255,255},
    {0,1,2,3,12,13,14,15,255,255,255,255,255,255,255,255}, {0,1,12,13,14,15,255,255,255,255,255,255,255,255,255,255},
    {0,1,2,3,4,5,6,7,8,9,10,11,14,15,255,255}, {0,1,4,5,6,7,8,9,10,11,14,15,255,255,255,255},
    {0,1,2,3,6,7,8,9,10,11,14,15,255,255,255,255}, {0,1,6,7,8,9,10,11,14,15,255,255,255,255,255,255},
    {0,1,2,3,4,5,8,9,10,11,14,15,255,255,255,255}, {0,1,4,5,8,9,10,11,14,15,255,255,255,255,255,255},
    {0,1,2,3,8,9,10,11,14,15,255,255,255,255,255,255}, {0,1,8,9,10,11,14,15,255,255,255,255,255,255,255,255},
    {0,1,2,3,4,5,6,7,10,11,14,15,255,255,255,255}, {0,1,4,5,6,7,10,11,14,15,255,255,255,255,255,255},
    {0,1,2,3,6,7,10,11,14,15,255,255,255,255,255,255}, {0,1,6,7,10,11,14,15,255,255,255,255,255,255,255,255},
    {0,1,2,3,4,5,10,11,14,15,255,255,255,255,255,255}, {0,1,4,5,10,11,14,15,255,255,255,255,255,255,255,255},
    {0,1,2,3,10,11,14,15,255,255,255,255,255,255,255,255}, {0,1,10,11,14,15,255,255,255,255,255,255,255,255,255,255},
    {0,1,2,3,4,5,6,7,8,9,14,15,255,255,255,255}, {0,1,4,5,6,7,8,9,14,15,255,255,255,255,255,255},
    {0,1,2,3,6,7,8,9,14,15,255,255,255,255,255,255}, {0,1,6,7,8,9,14,15,255,255,255,255,255,255,255,255},
    {0,1,2,3,4,5,8,9,14,15,255,255,255,255,255,255}, {0,1,4,5,8,9,14,15,255,255,255,255,255,255,255,255},
    {0,1,2,3,8,9,14,15,255,255,255,255,255,255,255,255}, {0,1,8,9,14,15,255,255,255,255,255,255,255,255,255,255},
    {0,1,2,3,4,5,6,7,14,15,255,255,255,255,255,255}, {0,1,4,5,6,7,14,15,255,255,255,255,255,255,255,255},
    {0,1,2,3,6,7,14,15,255,255,255,255,255,255,255,255}, {0,1,6,7,14,15,255,255,255,255,255,255,255,255,255,255},
    {0,1,2,3,4,5,14,15,255,255,255,255,255,255,255,255}, {0,1,4,5,14,15,255,255,255,255,255,255,255,255,255,255},
    {0,1,2,3,14,15,255,255,255,255,255,255,255,255,255,255}, {0,1,14,15,255,255,255,255,255,255,255,255,255,255,255,255},
    {0,1,2,3,4,5,6,7,8,9,10,11,12,13,255,255}, {0,1,4,5,6,7,8,9,10,11,12,13,255,255,255,255},
    {0,1,2,3,6,7,8,9,10,11,12,13,255,255,255,255}, {0,1,6,7,8,9,10,11,12,13,255,255,255,255,255,255},
    {0,1,2,3,4,5,8,9,10,11,12,13,255,255,255,255}, {0,1,4,5,8,9,10,11,12,13,255,255,255,255,255,255},
    {0,1,2,3,8,9,10,11,12,13,255,255,255,255,255,255}, {0,1,8,9,10,11,12,13,255,255,255,255,255,255,255,255},
    {0,1,2,3,4,5,6,7,10,11,12,13,255,255,255,255}, {0,1,4,5,6,7,10,11,12,13,255,255,255,255,255,255},
    {0,1,2,3,6,7,10,11,12,13,255,255,255,255,255,255}, {0,1,6,7,10,11,12,13,255,255,255,255,255,255,255,255},
    {0,1,2,3,4,5,10,11,12,13,255,255,255,255,255,255}, {0,1,4,5,10,11,12,13,255,255,255,255,255,255,255,255},
    {0,1,2,3,10,11,12,13,255,255,255,255,255,255,255,255}, {0,1,10,11,12,13,255,255,255,255,255,255,255,255,255,255},
    {0,1,2,3,4,5,6,7,8,9,12,13,255,255,255,255}, {0,1,4,5,6,7,8,9,12,13,255,255,255,255,255,255},
    {0,1,2,3,6,7,8,9,12,13,255,255,255,255,255,255}, {0,1,6,7,8,9,12,13,255,255,255,255,255,255,255,255},
    {0,1,2,3,4,5,8,9,12,13,255,255,255,255,255,255}, {0,1,4,5,8,9,12,13,255,255,255,255,255,255,255,255},
    {0,1,2,3,8,9,12,13,255,255,255,255,255,255,255,255}, {0,1,8,9,12,13,255,255,255,255,255,255,255,255,255,255},
    {0,1,2,3,4,5,6,7,12,13,255,255,255,255,255,255}, {0,1,4,5,6,7,12,13,255,255,255,255,255,255,255,255},
    {0,1,2,3,6,7,12,13,255,255,255,255,255,255,255,255}, {0,1,6,7,12,13,255,255,255,255,255,255,255,255,255,255},
    {0,1,2,3,4,5,12,13,255,255,255,255,255,255,255,255}, {0,1,4,5,12,13,255,255,255,255,255,255,255,255,255,255},
    {0,1,2,3,12,13,255,255,255,255,255,255,255,255,255,255}, {0,1,12,13,255,255,255,255,255,255,255,255,255,255,255,255},
    {0,1,2,3,4,5,6,7,8,9,10,11,255,255,255,255}, {0,1,4,5,6,7,8,9,10,11,255,255,255,255,255,255},
    {0,1,2,3,6,7,8,9,10,11,255,255,255,255,255,255}, {0,1,6,7,8,9,10,11,255,255,255,255,255,255,255,255},
    {0,1,2,3,4,5,8,9,10,11,255,255,255,255,255,255}, {0,1,4,5,8,9,10,11,255,255,255,255,255,255,255,255},
    {0,1,2,3,8,9,10,11,255,255,255,255,255,255,255,255}, {0,1,8,9,10,11,255,255,255,255,255,255,255,255,255,255},
    {0,1,2,3,4,5,6,7,10,11,255,255,255,255,255,255}, {0,1,4,5,6,7,10,11,255,255,255,255,255,255,255,255},
    {0,1,2,3,6,7,10,11,255,255,255,255,255,255,255,255}, {0,1,6,7,10,11,255,255,255,255,255,255,255,255,255,255},
    {0,1,2,3,4,5,10,11,255,255,255,255,255,255,255,255}, {0,1,4,5,10,11,255,255,255,255,255,255,255,255,255,255},
    {0,1,2,3,10,11,255,255,255,255,255,255,255,255,255,255}, {0,1,10,11,255,255,255,255,255,255,255,255,255,255,255,255},
    {0,1,2,3,4,5,6,7,8,9,255,255,255,255,255,255}, {0,1,4,5,6,7,8,9,255,255,255,255,255,255,255,255},
    {0,1,2,3,6,7,8,9,255,255,255,255,255,255,255,255}, {0,1,6,7,8,9,255,255,255,255,255,255,255,255,255,255},
    {0,1,2,3,4,5,8,9,255,255,255,255,255,255,255,255}, {0,1,4,5,8,9,255,255,255,255,255,255,255,255,255,255},
    {0,1,2,3,8,9,255,255,255,255,255,255,255,255,255,255}, {0,1,8,9,255,255,255,255,255,255,255,255,255,255,255,255},
    {0,1,2,3,4,5,6,7,255,255,255,255,255,255,255,255}, {0,1,4,5,6,7,255,255,255,255,255,255,255,255,255,255},
    {0,1,2,3,6,7,255,255,255,255,255,255,255,255,255,255}, {0,1,6,7,255,255,255,255,255,255,255,255,255,255,255,255},
    {0,1,2,3,4,5,255,255,255,255,255,255,255,255,255,255}, {0,1,4,5,255,255,255,255,255,255,255,255,255,255,255,255},
    {0,1,2,3,255,255,255,255,255,255,255,255,255,255,255,255}, {0,1,255,255,255,255,255,255,255,255,255,255,255,255,255,255},
};

static const uint8_t kUtf16MixPack[16][8] = {
    {0,2,4,6,255,255,255,255}, {0,1,2,4,6,255,255,255},
    {0,2,3,4,6,255,255,255},   {0,1,2,3,4,6,255,255},
    {0,2,4,5,6,255,255,255},   {0,1,2,4,5,6,255,255},
    {0,2,3,4,5,6,255,255},     {0,1,2,3,4,5,6,255},
    {0,2,4,6,7,255,255,255},   {0,1,2,4,6,7,255,255},
    {0,2,3,4,6,7,255,255},     {0,1,2,3,4,6,7,255},
    {0,2,4,5,6,7,255,255},     {0,1,2,4,5,6,7,255},
    {0,2,3,4,5,6,7,255},       {0,1,2,3,4,5,6,7},
};

inline void neonDecodeMixAscii2Byte(
    const uint8_t* data,
    size_t len,
    char16_t* out,
    size_t& i,
    size_t& outLen) noexcept {
  static constexpr uint8_t kBits[16] = {
      1, 2, 4, 8, 16, 32, 64, 128, 1, 2, 4, 8, 16, 32, 64, 128};
  const uint8x16_t vC0 = vdupq_n_u8(0xC0);
  const uint8x16_t v1F = vdupq_n_u8(0x1F);
  const uint8x16_t v3F = vdupq_n_u8(0x3F);
  const int8x16_t vNeg64 = vdupq_n_s8(-64);
  const uint8x16_t vBits = vld1q_u8(kBits);
  const uint8x16_t vZero = vdupq_n_u8(0);
  while (i + 17 <= len) {
    const uint32_t extra = data[i + 15] >= 0xC0 ? 1u : 0u;
    const size_t nextI = i + 16u + extra;
    uint8x16_t v = vld1q_u8(data + i);
    if (vmaxvq_u8(v) >= 0xE0) {
      break;
    }
    if (extra != 0 && (data[i + 16] & 0xC0) != 0x80) {
      break;
    }
    uint8x16_t isLead = vcgeq_u8(v, vC0);
    uint8x16_t isCont = vcltq_s8(vreinterpretq_s8_u8(v), vNeg64);
    uint8x16_t leadBits = vandq_u8(isLead, vBits);
    uint8x16_t contBits = vandq_u8(isCont, vBits);
    uint32_t leadLo = vaddv_u8(vget_low_u8(leadBits));
    uint32_t leadHi = vaddv_u8(vget_high_u8(leadBits));
    uint32_t contLo = vaddv_u8(vget_low_u8(contBits));
    uint32_t contHi = vaddv_u8(vget_high_u8(contBits));
    uint32_t leadMask = leadLo | (leadHi << 8);
    uint32_t contMask = contLo | (contHi << 8);
    if (((leadMask << 1) & 0xFFFFu) != contMask) {
      break;
    }
    uint8x16_t vNext = vld1q_u8(data + i + 1);
    uint8x16_t vMasked = vandq_u8(v, v1F);
    uint8x16_t vNextMasked = vandq_u8(vNext, v3F);
    uint16x8_t loAscii = vmovl_u8(vget_low_u8(v));
    uint16x8_t loTwoB = vorrq_u16(
        vshlq_n_u16(vmovl_u8(vget_low_u8(vMasked)), 6),
        vmovl_u8(vget_low_u8(vNextMasked)));
    uint16x8_t loLead16 =
        vreinterpretq_u16_s16(vmovl_s8(vreinterpret_s8_u8(vget_low_u8(isLead))));
    uint16x8_t loUnits = vbslq_u16(loLead16, loTwoB, loAscii);
    uint16x8_t hiAscii = vmovl_high_u8(v);
    uint16x8_t hiTwoB = vorrq_u16(
        vshlq_n_u16(vmovl_high_u8(vMasked), 6),
        vmovl_high_u8(vNextMasked));
    uint16x8_t hiLead16 =
        vreinterpretq_u16_s16(vmovl_high_s8(vreinterpretq_s8_u8(isLead)));
    uint16x8_t hiUnits = vbslq_u16(hiLead16, hiTwoB, hiAscii);
    uint8x16_t loPacked = vqtbl1q_u8(
        vreinterpretq_u8_u16(loUnits), vld1q_u8(kUtf8MixCompact[contLo >> 1]));
    uint8x16_t hiPacked = vqtbl1q_u8(
        vreinterpretq_u8_u16(hiUnits), vld1q_u8(kUtf8MixCompact[contHi >> 1]));
    if ((contHi & 1u) != 0) {
      hiPacked = vextq_u8(hiPacked, vZero, 2);
    }
    const size_t loCount = 8u - static_cast<size_t>(__builtin_popcount(contLo));
    const size_t hiCount = 8u - static_cast<size_t>(__builtin_popcount(contHi));
    vst1q_u16(
        reinterpret_cast<uint16_t*>(out + outLen),
        vreinterpretq_u16_u8(loPacked));
    vst1q_u16(
        reinterpret_cast<uint16_t*>(out + outLen + loCount),
        vreinterpretq_u16_u8(hiPacked));
    outLen += loCount + hiCount;
    i = nextI;
  }
}
#endif

// Decode WTF-8 bytes into UTF-16 code units (preserving lone surrogates).
// Output buffer must have room for at least `len` char16_t elements.
inline size_t decodeWtf8ToUtf16Buf(
    const uint8_t* data,
    size_t len,
    char16_t* out) noexcept {
  size_t outLen = 0;
  size_t i = 0;
  while (i < len) {
    uint8_t b0 = data[i];
    if (b0 < 0x80) {
#if defined(__aarch64__)
      if (i + 16 <= len) {
        uint8x16_t v = vld1q_u8(data + i);
        if (vmaxvq_u8(v) < 0x80) {
          do {
            uint16x8_t lo = vmovl_u8(vget_low_u8(v));
            uint16x8_t hi = vmovl_high_u8(v);
            vst1q_u16(reinterpret_cast<uint16_t*>(out + outLen), lo);
            vst1q_u16(reinterpret_cast<uint16_t*>(out + outLen + 8), hi);
            i += 16;
            outLen += 16;
            if (i + 16 > len) {
              break;
            }
            v = vld1q_u8(data + i);
          } while (vmaxvq_u8(v) < 0x80);
          continue;
        }
        if (vmaxv_u8(vget_low_u8(v)) < 0x80) {
          vst1q_u16(
              reinterpret_cast<uint16_t*>(out + outLen),
              vmovl_u8(vget_low_u8(v)));
          i += 8;
          outLen += 8;
          continue;
        }
        size_t savedI = i;
        neonDecodeMixAscii2Byte(data, len, out, i, outLen);
        if (i != savedI) {
          continue;
        }
      } else if (i + 8 <= len) {
        uint8x8_t v = vld1_u8(data + i);
        if (vmaxv_u8(v) < 0x80) {
          vst1q_u16(reinterpret_cast<uint16_t*>(out + outLen), vmovl_u8(v));
          i += 8;
          outLen += 8;
          continue;
        }
      }
#endif
      do {
        out[outLen++] = static_cast<char16_t>(b0);
        i += 1;
      } while (i < len && (b0 = data[i]) < 0x80);
    } else if ((b0 & 0xE0) == 0xC0 && i + 1 < len) {
#if defined(__aarch64__)
      if (i + 16 <= len) {
        uint8x8x2_t p = vld2_u8(data + i);
        uint8x8_t bad0 = veor_u8(vand_u8(p.val[0], vdup_n_u8(0xE0)), vdup_n_u8(0xC0));
        uint8x8_t bad1 = veor_u8(vand_u8(p.val[1], vdup_n_u8(0xC0)), vdup_n_u8(0x80));
        if (vmaxv_u8(vorr_u8(bad0, bad1)) == 0) {
          do {
            uint16x8_t hi = vshlq_n_u16(
                vmovl_u8(vand_u8(p.val[0], vdup_n_u8(0x1F))), 6);
            uint16x8_t lo = vmovl_u8(vand_u8(p.val[1], vdup_n_u8(0x3F)));
            vst1q_u16(
                reinterpret_cast<uint16_t*>(out + outLen), vorrq_u16(hi, lo));
            i += 16;
            outLen += 8;
            if (i + 16 > len) {
              break;
            }
            p = vld2_u8(data + i);
            bad0 = veor_u8(vand_u8(p.val[0], vdup_n_u8(0xE0)), vdup_n_u8(0xC0));
            bad1 = veor_u8(vand_u8(p.val[1], vdup_n_u8(0xC0)), vdup_n_u8(0x80));
          } while (vmaxv_u8(vorr_u8(bad0, bad1)) == 0);
          continue;
        }
      }
      if (i + 17 <= len) {
        size_t savedI = i;
        neonDecodeMixAscii2Byte(data, len, out, i, outLen);
        if (i != savedI) {
          continue;
        }
      }
#endif
      do {
        uint32_t cp = (static_cast<uint32_t>(b0 & 0x1F) << 6) |
            static_cast<uint32_t>(data[i + 1] & 0x3F);
        out[outLen++] = static_cast<char16_t>(cp);
        i += 2;
        if (i + 1 >= len) {
          break;
        }
        b0 = data[i];
      } while ((b0 & 0xE0) == 0xC0);
    } else if ((b0 & 0xF0) == 0xE0 && i + 2 < len) {
#if defined(__aarch64__)
      if (i + 24 <= len) {
        uint8x8x3_t p = vld3_u8(data + i);
        uint8x8_t bad0 = veor_u8(vand_u8(p.val[0], vdup_n_u8(0xF0)), vdup_n_u8(0xE0));
        uint8x8_t bad1 = veor_u8(vand_u8(p.val[1], vdup_n_u8(0xC0)), vdup_n_u8(0x80));
        uint8x8_t bad2 = veor_u8(vand_u8(p.val[2], vdup_n_u8(0xC0)), vdup_n_u8(0x80));
        if (vmaxv_u8(vorr_u8(bad0, vorr_u8(bad1, bad2))) == 0) {
          do {
            uint16x8_t h0 = vshlq_n_u16(
                vmovl_u8(vand_u8(p.val[0], vdup_n_u8(0x0F))), 12);
            uint16x8_t h1 = vshlq_n_u16(
                vmovl_u8(vand_u8(p.val[1], vdup_n_u8(0x3F))), 6);
            uint16x8_t h2 = vmovl_u8(vand_u8(p.val[2], vdup_n_u8(0x3F)));
            vst1q_u16(
                reinterpret_cast<uint16_t*>(out + outLen),
                vorrq_u16(vorrq_u16(h0, h1), h2));
            i += 24;
            outLen += 8;
            if (i + 24 > len) {
              break;
            }
            p = vld3_u8(data + i);
            bad0 = veor_u8(vand_u8(p.val[0], vdup_n_u8(0xF0)), vdup_n_u8(0xE0));
            bad1 = veor_u8(vand_u8(p.val[1], vdup_n_u8(0xC0)), vdup_n_u8(0x80));
            bad2 = veor_u8(vand_u8(p.val[2], vdup_n_u8(0xC0)), vdup_n_u8(0x80));
          } while (vmaxv_u8(vorr_u8(bad0, vorr_u8(bad1, bad2))) == 0);
          continue;
        }
      }
#endif
      do {
        uint32_t cp = (static_cast<uint32_t>(b0 & 0x0F) << 12) |
            (static_cast<uint32_t>(data[i + 1] & 0x3F) << 6) |
            static_cast<uint32_t>(data[i + 2] & 0x3F);
        out[outLen++] = static_cast<char16_t>(cp);
        i += 3;
        if (i + 2 >= len) {
          break;
        }
        b0 = data[i];
      } while ((b0 & 0xF0) == 0xE0);
    } else if ((b0 & 0xF8) == 0xF0 && i + 3 < len) {
      do {
        uint32_t cp = (static_cast<uint32_t>(b0 & 0x07) << 18) |
            (static_cast<uint32_t>(data[i + 1] & 0x3F) << 12) |
            (static_cast<uint32_t>(data[i + 2] & 0x3F) << 6) |
            static_cast<uint32_t>(data[i + 3] & 0x3F);
        if (cp >= 0x10000 && cp <= 0x10FFFF) {
          uint32_t v = cp - 0x10000;
          out[outLen++] = static_cast<char16_t>(0xD800 + (v >> 10));
          out[outLen++] = static_cast<char16_t>(0xDC00 + (v & 0x3FF));
        } else {
          out[outLen++] = static_cast<char16_t>(0xFFFD);
        }
        i += 4;
        if (i + 3 >= len) {
          break;
        }
        b0 = data[i];
      } while ((b0 & 0xF8) == 0xF0);
    } else {
      out[outLen++] = static_cast<char16_t>(0xFFFD);
      i += 1;
    }
  }
  return outLen;
}

// Encode UTF-16 code units into WTF-8 (when replaceLoneSurrogates == false) or valid UTF-8
// (replacing lone surrogates with U+FFFD when replaceLoneSurrogates == true).
// Returns cap + 1 if the encoded output would exceed cap.
template <bool ReplaceLoneSurrogates>
inline size_t encodeUtf16Bounded(
    const char16_t* src,
    size_t len,
    uint8_t* dst,
    size_t cap,
    bool& outIsAscii) noexcept {
  size_t i = 0;
  size_t out = 0;
  bool isAscii = true;
  while (i < len) {
#if defined(__aarch64__)
    if (i + 8 <= len && out + 8 <= cap) {
      uint16x8_t v = vld1q_u16(reinterpret_cast<const uint16_t*>(src + i));
      uint16_t vmax = vmaxvq_u16(v);
      if (vmax < 0x80u) {
        do {
          vst1_u8(dst + out, vmovn_u16(v));
          i += 8;
          out += 8;
          if (i + 8 > len || out + 8 > cap) {
            break;
          }
          v = vld1q_u16(reinterpret_cast<const uint16_t*>(src + i));
        } while (vmaxvq_u16(v) < 0x80u);
        continue;
      }
      if (vmax < 0x800u && out + 16 <= cap) {
        isAscii = false;
        if (vminvq_u16(v) >= 0x80u) {
          do {
            uint8x8_t b0 = vorr_u8(vdup_n_u8(0xC0u), vmovn_u16(vshrq_n_u16(v, 6)));
            uint8x8_t b1 = vorr_u8(vdup_n_u8(0x80u), vand_u8(vmovn_u16(v), vdup_n_u8(0x3Fu)));
            uint8x8x2_t pair = { { b0, b1 } };
            vst2_u8(dst + out, pair);
            i += 8;
            out += 16;
            if (i + 8 > len || out + 16 > cap) {
              break;
            }
            v = vld1q_u16(reinterpret_cast<const uint16_t*>(src + i));
          } while (vmaxvq_u16(v) < 0x800u && vminvq_u16(v) >= 0x80u);
          continue;
        }
        static constexpr uint8_t kBits[8] = {1, 2, 4, 8, 16, 32, 64, 128};
        const uint8x8_t vBits = vld1_u8(kBits);
        const uint16x8_t v80 = vdupq_n_u16(0x80u);
        const uint8x8_t vC0 = vdup_n_u8(0xC0u);
        const uint8x8_t v80b = vdup_n_u8(0x80u);
        const uint8x8_t v3F = vdup_n_u8(0x3Fu);
        do {
          uint8x8_t asc = vmovn_u16(v);
          uint8x8_t b0 = vorr_u8(vC0, vmovn_u16(vshrq_n_u16(v, 6)));
          uint8x8_t b1 = vorr_u8(v80b, vand_u8(asc, v3F));
          uint8x8_t is2 = vmovn_u16(vcgeq_u16(v, v80));
          uint8x8_t first = vbsl_u8(is2, b0, asc);
          uint32_t m = vaddv_u8(vand_u8(is2, vBits));
          uint32_t mLo = m & 0xFu;
          uint32_t mHi = m >> 4;
          uint8x8_t loPacked = vtbl1_u8(vzip1_u8(first, b1), vld1_u8(kUtf16MixPack[mLo]));
          uint8x8_t hiPacked = vtbl1_u8(vzip2_u8(first, b1), vld1_u8(kUtf16MixPack[mHi]));
          const size_t loCount = 4u + static_cast<size_t>(__builtin_popcount(mLo));
          const size_t hiCount = 4u + static_cast<size_t>(__builtin_popcount(mHi));
          vst1_u8(dst + out, loPacked);
          vst1_u8(dst + out + loCount, hiPacked);
          out += loCount + hiCount;
          i += 8;
          if (i + 8 > len || out + 16 > cap) {
            break;
          }
          v = vld1q_u16(reinterpret_cast<const uint16_t*>(src + i));
        } while (vmaxvq_u16(v) < 0x800u);
        continue;
      }
      if (vmax < 0xD800u && vminvq_u16(v) >= 0x800u && out + 24 <= cap) {
        isAscii = false;
        do {
          uint8x8_t b0 = vorr_u8(vdup_n_u8(0xE0u), vmovn_u16(vshrq_n_u16(v, 12)));
          uint8x8_t b1 = vorr_u8(vdup_n_u8(0x80u), vand_u8(vmovn_u16(vshrq_n_u16(v, 6)), vdup_n_u8(0x3Fu)));
          uint8x8_t b2 = vorr_u8(vdup_n_u8(0x80u), vand_u8(vmovn_u16(v), vdup_n_u8(0x3Fu)));
          uint8x8x3_t tri = { { b0, b1, b2 } };
          vst3_u8(dst + out, tri);
          i += 8;
          out += 24;
          if (i + 8 > len || out + 24 > cap) {
            break;
          }
          v = vld1q_u16(reinterpret_cast<const uint16_t*>(src + i));
        } while (vmaxvq_u16(v) < 0xD800u && vminvq_u16(v) >= 0x800u);
        continue;
      }
    }
#endif
    uint32_t u = static_cast<uint32_t>(src[i]);
    if (u < 0x80u) {
      if (out + 1 > cap) return cap + 1;
      dst[out++] = static_cast<uint8_t>(u);
      i += 1;
    } else if (u < 0x800u) {
      isAscii = false;
      if (out + 2 > cap) return cap + 1;
      dst[out++] = static_cast<uint8_t>(0xC0u | (u >> 6));
      dst[out++] = static_cast<uint8_t>(0x80u | (u & 0x3Fu));
      i += 1;
    } else if (u >= 0xD800u && u <= 0xDBFFu && i + 1 < len) {
      isAscii = false;
      uint32_t low = static_cast<uint32_t>(src[i + 1]);
      if (low >= 0xDC00u && low <= 0xDFFFu) {
        if (out + 4 > cap) return cap + 1;
        uint32_t cp = 0x10000u + ((u - 0xD800u) << 10) + (low - 0xDC00u);
        dst[out++] = static_cast<uint8_t>(0xF0u | (cp >> 18));
        dst[out++] = static_cast<uint8_t>(0x80u | ((cp >> 12) & 0x3Fu));
        dst[out++] = static_cast<uint8_t>(0x80u | ((cp >> 6) & 0x3Fu));
        dst[out++] = static_cast<uint8_t>(0x80u | (cp & 0x3Fu));
        i += 2;
      } else {
        if (out + 3 > cap) return cap + 1;
        if constexpr (ReplaceLoneSurrogates) {
          dst[out++] = 0xEFu;
          dst[out++] = 0xBFu;
          dst[out++] = 0xBDu;
        } else {
          dst[out++] = static_cast<uint8_t>(0xE0u | (u >> 12));
          dst[out++] = static_cast<uint8_t>(0x80u | ((u >> 6) & 0x3Fu));
          dst[out++] = static_cast<uint8_t>(0x80u | (u & 0x3Fu));
        }
        i += 1;
      }
    } else if (ReplaceLoneSurrogates && u >= 0xD800u && u <= 0xDFFFu) {
      isAscii = false;
      if (out + 3 > cap) return cap + 1;
      dst[out++] = 0xEFu;
      dst[out++] = 0xBFu;
      dst[out++] = 0xBDu;
      i += 1;
    } else {
      isAscii = false;
      if (out + 3 > cap) return cap + 1;
      dst[out++] = static_cast<uint8_t>(0xE0u | (u >> 12));
      dst[out++] = static_cast<uint8_t>(0x80u | ((u >> 6) & 0x3Fu));
      dst[out++] = static_cast<uint8_t>(0x80u | (u & 0x3Fu));
      i += 1;
    }
  }
  outIsAscii = isAscii;
  return out;
}

inline bool wtf8HasLoneSurrogate(const uint8_t* ptr, size_t len) noexcept {
  for (size_t i = 0; i + 2 < len; ++i) {
    if (ptr[i] == 0xEDu && ptr[i + 1] >= 0xA0u) {
      return true;
    }
  }
  return false;
}

inline std::u16string decodeWtf8ToUtf16(const uint8_t* data, size_t len) {
  std::u16string out;
  if (len == 0) {
    return out;
  }
  out.resize(len);
  size_t outLen = decodeWtf8ToUtf16Buf(data, len, out.data());
  out.resize(outLen);
  return out;
}

// Compute UTF-16 code unit count directly from WTF-8 bytes.
inline size_t wtf8Utf16Length(const uint8_t* data, size_t len) noexcept {
  size_t units = 0;
  size_t i = 0;
  while (i < len) {
    uint8_t b0 = data[i];
    if (b0 < 0x80) {
      units += 1;
      i += 1;
    } else if ((b0 & 0xE0) == 0xC0 && i + 1 < len) {
      units += 1;
      i += 2;
    } else if ((b0 & 0xF0) == 0xE0 && i + 2 < len) {
      units += 1;
      i += 3;
    } else if ((b0 & 0xF8) == 0xF0 && i + 3 < len) {
      uint32_t cp = (static_cast<uint32_t>(b0 & 0x07) << 18) |
          (static_cast<uint32_t>(data[i + 1] & 0x3F) << 12) |
          (static_cast<uint32_t>(data[i + 2] & 0x3F) << 6) |
          static_cast<uint32_t>(data[i + 3] & 0x3F);
      units += (cp >= 0x10000 && cp <= 0x10FFFF) ? 2 : 1;
      i += 4;
    } else {
      units += 1;
      i += 1;
    }
  }
  return units;
}

inline bool readStringSpan(
    const uint8_t* cage,
    uint64_t strRaw,
    const uint8_t*& outPtr,
    size_t& outLen,
    bool& outAscii) noexcept {
  if (!ch_is_string(strRaw)) {
    return false;
  }
  uint32_t off = ch_as_ptr(strRaw);
  if (off == 0) {
    return false;
  }
  ChCellHeader hdr;
  std::memcpy(&hdr, cage + off, sizeof(hdr));
  outLen = hdr.extra;
  outAscii = (hdr.flags & CH_FLAG_ASCII) != 0;
  if (hdr.kind == CH_CELL_STRING_INLINE) {
    outPtr = cage + off + sizeof(ChStringInlineCell);
    return true;
  }
  if (hdr.kind == CH_CELL_STRING_EXT) {
    ChStringExternalCell ext;
    std::memcpy(&ext, cage + off, sizeof(ext));
    outPtr = ext.ptr;
    return true;
  }
  return false;
}

enum class HandleKind : uint8_t {
  Free = 0,
  Value = 1,
  PropNameID = 2,
  WeakObject = 3,
  BorrowedValue = 4,
  BorrowedPropNameID = 5,
};

class ChJsiHandlePool;

// Non-null on the JS thread while executing inside an unlocked (mode 0) runtime's JS entry point,
// allowing single-owner handle destructors on the JS thread to recycle straight onto `pool->free_`
// without any atomic RMW or memory barrier.
thread_local ChJsiHandlePool* tlActiveFastPool = nullptr;

// @ref LLP 0008#single-owner-handle-pool-and-teardown -- Single-owner slots, tlActiveFastPool recycle, and lock-free cross-thread released_
struct ChJsiHandle : fjsi::Runtime::PointerValue {
  ChJsiHandlePool* pool = nullptr;
  uint64_t raw = CH_ETAG_UNDEFINED;
  HandleKind kind = HandleKind::Free;
  // 1 while owned by a live jsi::Pointer/jsi::Value, 0 once invalidated. Every pooled handle has
  // a single owner (clone* allocates an independent slot), so invalidate() runs at most once per
  // allocation lifetime and never races with another thread's invalidate().
  std::atomic<uint8_t> alive{0};
  uint16_t chunkIdx = 0;
  // The next slot on ChJsiHandlePool::released_ or ChJsiHandlePool::free_ while this slot is on
  // one of those lists.
  ChJsiHandle* nextFree = nullptr;

  ChJsiHandle() noexcept = default;
  ChJsiHandle(ChJsiHandlePool* p, HandleKind k, uint64_t r) noexcept
      : pool(p), raw(r), kind(k), alive(1) {}

  void invalidate() noexcept override;
};

// @ref LLP 0008#stack-borrowed-handles-and-gc-rooting -- Stack-borrowed handles rooted via borrowedTop_ and promoted on clone
// Stack-allocated non-owning handle for const `thisVal`, `args[]`, and `PropNameID` parameters
// passed into JSI callbacks. Registered on `ChJsiHandlePool::borrowedTop_` for GC rooting while
// the callback is active; any clone* promotes it into a normal pooled ChJsiHandle.
struct ChJsiBorrowedHandle final : ChJsiHandle {
  ChJsiBorrowedHandle(ChJsiHandlePool* p, HandleKind k, uint64_t r) noexcept
      : ChJsiHandle(p, k, r) {}

  void invalidate() noexcept override {}
};

// Handle slots for jsi::Value pointers, PropNameIDs, and WeakObjects. Every pooled slot has a
// single owner (clone* allocates a fresh slot). On the active JS thread in mode 0, invalidate()
// pushes the slot directly onto `free_` with zero atomics or fences; from any other thread (or
// outside an active JS entry), invalidate() pushes onto `released_`, a lock-free list drained
// lazily by allocSlot(). A released slot keeps its kind until allocation reuses it (finishOne),
// so `liveSlots_` counts it until then. Teardown closes `released_` (releasedClosed()), so any
// handle that outlives the runtime takes releaseSlotLocked() and deletes the pool after the last
// slot is released.
class ChJsiHandlePool {
 public:
  struct BorrowedFrame {
    BorrowedFrame* prev = nullptr;
    ChJsiBorrowedHandle* slots = nullptr;
    uint32_t count = 0;
  };

  ChJsiHandlePool(
      const ChJsiBridgeOps* ops,
      void* swiftVm,
      bool lockedAlloc,
      uint32_t nurseryLimit) noexcept
      : ops_(ops),
        swiftVm_(swiftVm),
        lockedAlloc_(lockedAlloc),
        nurseryLimit_(nurseryLimit) {}

  bool lockedAlloc() const noexcept {
    return lockedAlloc_;
  }

  void pushBorrowedFrame(BorrowedFrame* frame) noexcept {
    if (__builtin_expect(lockedAlloc_, 0)) {
      lock_.lock();
      frame->prev = borrowedTop_;
      borrowedTop_ = frame;
      lock_.unlock();
    } else {
      frame->prev = borrowedTop_;
      borrowedTop_ = frame;
    }
  }

  void popBorrowedFrame(BorrowedFrame* frame) noexcept {
    if (__builtin_expect(lockedAlloc_, 0)) {
      lock_.lock();
      borrowedTop_ = frame->prev;
      lock_.unlock();
    } else {
      borrowedTop_ = frame->prev;
    }
  }

  void setShuttingDown(bool v) noexcept {
    lock_.lock();
    shuttingDown_.store(v, std::memory_order_release);
    lock_.unlock();
  }

  void detachRuntimeAndRelease() noexcept {
    bool deleteSelf = false;
    {
      lock_.lock();
      shuttingDown_.store(true, std::memory_order_release);
      ops_ = nullptr;
      swiftVm_ = nullptr;
      runtimeDestroyed_ = true;
      // Close `released_`: this takes every slot released so far, and every later release sees
      // the marker and takes releaseSlotLocked. Then end the released slots on both lists, so
      // liveSlots_ counts only slots that still have references.
      finishList(released_.exchange(releasedClosed(), std::memory_order_acq_rel));
      finishList(free_);
      free_ = nullptr;
      if (liveSlots_ == 0) {
        deleteSelf = true;
      }
      lock_.unlock();
    }
    if (deleteSelf) {
      delete this;
    }
  }

  inline ChJsiHandle* allocValue(uint64_t rawVal) {
    ChJsiHandle* slot = free_;
    if (__builtin_expect(
            !lockedAlloc_ && slot != nullptr &&
                slot->kind == HandleKind::Value &&
                slot->chunkIdx < 65535u &&
                (chunkHasYoung_[slot->chunkIdx] != 0 ||
                 ch_as_ptr(rawVal) >= nurseryLimit_),
            1)) {
      free_ = slot->nextFree;
      slot->raw = rawVal;
      slot->alive.store(1, std::memory_order_relaxed);
      return slot;
    }
    return allocSlotSlow(HandleKind::Value, rawVal);
  }

  inline ChJsiHandle* allocPropNameID(uint32_t atomId) {
    ChJsiHandle* slot = free_;
    if (__builtin_expect(
            !lockedAlloc_ && slot != nullptr &&
                slot->kind == HandleKind::PropNameID,
            1)) {
      free_ = slot->nextFree;
      slot->raw = static_cast<uint64_t>(atomId);
      slot->alive.store(1, std::memory_order_relaxed);
      return slot;
    }
    return allocSlotSlow(HandleKind::PropNameID, static_cast<uint64_t>(atomId));
  }

  ChJsiHandle* allocWeakObject(uint64_t packedHandle) {
    return allocSlotSlow(HandleKind::WeakObject, packedHandle);
  }

  // Fast single-thread recycle onto `free_` (only called when tlActiveFastPool == this).
  void recycleFast(ChJsiHandle* h) noexcept {
    h->nextFree = free_;
    free_ = h;
  }

  // Called once when a handle is invalidated from another thread or outside a fast JS scope.
  void release(ChJsiHandle* h) noexcept {
    ChJsiHandle* head = released_.load(std::memory_order_relaxed);
    while (head != releasedClosed()) {
      h->nextFree = head;
      if (released_.compare_exchange_weak(
              head, h, std::memory_order_release, std::memory_order_relaxed)) {
        return;
      }
    }
    releaseSlotLocked(h);
  }

  static void visitCallback(
      void* poolPtr,
      void* ctx,
      uint8_t isMajor,
      ChJsiRootSlotVisitFn visitSlot) noexcept {
    auto* self = static_cast<ChJsiHandlePool*>(poolPtr);
    self->lock_.lock();
    const uint32_t nurseryLimit = self->nurseryLimit_;
    // Visit stack-borrowed handles from active JSI callback frames.
    for (BorrowedFrame* f = self->borrowedTop_; f != nullptr; f = f->prev) {
      for (uint32_t i = 0; i < f->count; ++i) {
        ChJsiBorrowedHandle& h = f->slots[i];
        if (h.kind == HandleKind::BorrowedValue && isHeapPtrRaw(h.raw) &&
            (isMajor || ch_as_ptr(h.raw) < nurseryLimit)) {
          visitSlot(ctx, &h.raw);
        }
      }
    }
    if (!isMajor) {
      for (uint32_t cIdx : self->youngChunks_) {
        self->chunkHasYoung_[cIdx] = 0;
        Chunk& chunk = *self->chunks_[cIdx];
        for (uint32_t i = 0; i < kHandleChunkSize; ++i) {
          ChJsiHandle& h = chunk[i];
          if (h.kind == HandleKind::Value &&
              h.alive.load(std::memory_order_acquire) != 0 &&
              isHeapPtrRaw(h.raw) && ch_as_ptr(h.raw) < nurseryLimit) {
            visitSlot(ctx, &h.raw);
          }
        }
      }
      self->youngChunks_.clear();
      if (self->overflowChunksHaveYoung_) {
        self->overflowChunksHaveYoung_ = false;
        for (size_t cIdx = 65535; cIdx < self->chunks_.size(); ++cIdx) {
          Chunk& chunk = *self->chunks_[cIdx];
          for (uint32_t i = 0; i < kHandleChunkSize; ++i) {
            ChJsiHandle& h = chunk[i];
            if (h.kind == HandleKind::Value &&
                h.alive.load(std::memory_order_acquire) != 0 &&
                isHeapPtrRaw(h.raw) && ch_as_ptr(h.raw) < nurseryLimit) {
              visitSlot(ctx, &h.raw);
            }
          }
        }
      }
    } else {
      for (uint32_t cIdx : self->youngChunks_) {
        self->chunkHasYoung_[cIdx] = 0;
      }
      self->youngChunks_.clear();
      self->overflowChunksHaveYoung_ = false;
      for (auto& chunk : self->chunks_) {
        for (uint32_t i = 0; i < kHandleChunkSize; ++i) {
          ChJsiHandle& h = (*chunk)[i];
          if (h.kind == HandleKind::Value &&
              h.alive.load(std::memory_order_acquire) != 0 &&
              isHeapPtrRaw(h.raw)) {
            visitSlot(ctx, &h.raw);
          }
        }
      }
    }
    self->lock_.unlock();
  }

 private:
  using Chunk = std::array<ChJsiHandle, kHandleChunkSize>;

  // The `released_` value after teardown (no slot has this address).
  static ChJsiHandle* releasedClosed() noexcept {
    return reinterpret_cast<ChJsiHandle*>(uintptr_t{1});
  }

  // A released slot after teardown: frees it, and deletes the pool after the last one.
  void releaseSlotLocked(ChJsiHandle* h) noexcept {
    bool deleteSelf = false;
    {
      lock_.lock();
      finishOne(h);
      if (liveSlots_ == 0 && runtimeDestroyed_) {
        deleteSelf = true;
      }
      lock_.unlock();
    }
    if (deleteSelf) {
      delete this;
    }
  }

  // Ends the use of a released slot (kind not Free): the Swift WeakObject release, and the
  // `liveSlots_` count. Runs on the allocating thread (or under `lock_`), so the Swift call sees
  // no other runtime call at the same time.
  void finishOne(ChJsiHandle* h) noexcept {
    if (h->kind == HandleKind::WeakObject) {
      releaseWeak(h->raw);
    }
    h->kind = HandleKind::Free;
    h->raw = CH_ETAG_UNDEFINED;
    --liveSlots_;
  }

  void releaseWeak(uint64_t packed) noexcept {
    if (!shuttingDown_.load(std::memory_order_acquire) && ops_ && ops_->releaseWeakObject && swiftVm_) {
      ops_->releaseWeakObject(swiftVm_, packed);
    }
  }

  // Ends every released slot on `list` (teardown).
  void finishList(ChJsiHandle* list) noexcept {
    for (; list != nullptr; list = list->nextFree) {
      if (list->kind != HandleKind::Free) {
        finishOne(list);
      }
    }
  }

  CH_NOINLINE ChJsiHandle* allocSlotSlow(HandleKind kind, uint64_t rawVal) {
    if (__builtin_expect(lockedAlloc_, 0)) {
      lock_.lock();
    }
    if (__builtin_expect(free_ == nullptr, 0)) {
      free_ = released_.exchange(nullptr, std::memory_order_acquire);
    }
    if (__builtin_expect(free_ == nullptr, 0)) {
      auto chunk = std::make_unique<Chunk>();
      uint32_t newChunkIndex = static_cast<uint32_t>(chunks_.size());
      uint16_t encodedChunkIdx =
          newChunkIndex < 65535u ? static_cast<uint16_t>(newChunkIndex) : 65535u;
      for (uint32_t i = kHandleChunkSize; i > 0; --i) {
        ChJsiHandle& slot = (*chunk)[i - 1];
        slot.pool = this;
        slot.raw = CH_ETAG_UNDEFINED;
        slot.alive.store(0, std::memory_order_relaxed);
        slot.kind = HandleKind::Free;
        slot.chunkIdx = encodedChunkIdx;
        slot.nextFree = free_;
        free_ = &slot;
      }
      // visitCallback reads chunks_ under lock_.
      if (lockedAlloc_) {
        chunks_.push_back(std::move(chunk));
        if (newChunkIndex < 65535u) {
          chunkHasYoung_.push_back(0);
        }
      } else {
        lock_.lock();
        chunks_.push_back(std::move(chunk));
        if (newChunkIndex < 65535u) {
          chunkHasYoung_.push_back(0);
        }
        lock_.unlock();
      }
    }
    ChJsiHandle* slot = free_;
    free_ = slot->nextFree;
    // A released slot is still counted in liveSlots_, so only a WeakObject needs work: the Swift
    // release, after the pool lock is dropped (a GC holds the VM lock and then takes the pool lock).
    const bool weakReleased = slot->kind == HandleKind::WeakObject;
    const uint64_t weakPacked = slot->raw;
    if (__builtin_expect(slot->kind == HandleKind::Free, 0)) {
      ++liveSlots_;
    }
    slot->raw = rawVal;
    slot->kind = kind;
    if (kind == HandleKind::Value && isHeapPtrRaw(rawVal) &&
        ch_as_ptr(rawVal) < nurseryLimit_) {
      uint16_t cIdx = slot->chunkIdx;
      if (__builtin_expect(cIdx < 65535u, 1)) {
        if (__builtin_expect(chunkHasYoung_[cIdx] == 0, 0)) {
          chunkHasYoung_[cIdx] = 1;
          youngChunks_.push_back(cIdx);
        }
      } else {
        overflowChunksHaveYoung_ = true;
      }
    }
    slot->alive.store(
        1,
        lockedAlloc_ ? std::memory_order_release : std::memory_order_relaxed);
    if (__builtin_expect(lockedAlloc_, 0)) {
      lock_.unlock();
    }
    if (__builtin_expect(weakReleased, 0)) {
      releaseWeak(weakPacked);
    }
    return slot;
  }

  const ChJsiBridgeOps* ops_;
  void* swiftVm_;
  const bool lockedAlloc_;
  // @ref LLP 0008#single-owner-handle-pool-and-teardown -- The end of the largest nursery, not `vm->nurseryEnd`, which changes
  const uint32_t nurseryLimit_;
  std::atomic<bool> shuttingDown_{false};
  bool runtimeDestroyed_ = false;
  bool overflowChunksHaveYoung_ = false;
  uint32_t liveSlots_ = 0;
  ChJsiLock lock_;
  std::atomic<ChJsiHandle*> released_{nullptr};
  // Slots ready for allocation: new ones (kind Free) and released ones (kind not Free).
  ChJsiHandle* free_ = nullptr;
  // Linked stack of active borrowed-handle frames from JSI trampolines.
  BorrowedFrame* borrowedTop_ = nullptr;
  std::vector<std::unique_ptr<Chunk>> chunks_;
  // Per-chunk dirty flag + list of chunks that received a nursery Value handle since the last GC.
  std::vector<uint8_t> chunkHasYoung_;
  std::vector<uint32_t> youngChunks_;
};

struct FastPoolThreadGuard {
  ChJsiHandlePool* prev;
  explicit FastPoolThreadGuard(ChJsiHandlePool* pool) noexcept
      : prev(tlActiveFastPool) {
    if (__builtin_expect(!pool->lockedAlloc(), 1)) {
      tlActiveFastPool = pool;
    }
  }
  ~FastPoolThreadGuard() noexcept {
    tlActiveFastPool = prev;
  }
};

void ChJsiHandle::invalidate() noexcept {
  if (__builtin_expect(tlActiveFastPool == pool, 1)) {
    alive.store(0, std::memory_order_relaxed);
    pool->recycleFast(this);
    return;
  }
  alive.store(0, std::memory_order_release);
  pool->release(this);
}

class ChamoisPreparedJavaScript final : public fjsi::PreparedJavaScript {
 public:
  ChamoisPreparedJavaScript(
      void* prepared,
      void (*freeFn)(void*)) noexcept
      : prepared_(prepared), freeFn_(freeFn) {}

  ~ChamoisPreparedJavaScript() override {
    if (prepared_ && freeFn_) {
      freeFn_(prepared_);
      prepared_ = nullptr;
    }
  }

  void* prepared() const noexcept {
    return prepared_;
  }

 private:
  void* prepared_;
  void (*freeFn_)(void*);
};

class ChamoisJSIRuntime;

// @ref LLP 0008#background-jsi-finalization -- Lazy batched background finalizer thread for JSI C++ wrappers
// Batched background finalizer queue for JSI HostObject, HostFunction, and NativeState wrappers
// (analogous to Hermes's finalizerExecutor_). During a GC sweep, finalizeCell callbacks run inside
// beginBatch()/endBatch(), staging dead boxes on the GC thread with zero per-object locking. At
// endBatch(), the batch moves into pending_ under a single lock + notify_one() so C++ teardown
// (such as React Native Fabric ShadowNode trees) runs off the JS thread. Releases outside a GC
// batch (such as NativeState overwrites or runtime teardown after shutdown()) destroy synchronously
// and spawn no thread.
class JsiFinalizerQueue {
 public:
  struct Item {
    void* ctx;
    void (*destroy)(void*) noexcept;
  };

  JsiFinalizerQueue() = default;
  ~JsiFinalizerQueue() {
    shutdown();
  }

  JsiFinalizerQueue(const JsiFinalizerQueue&) = delete;
  JsiFinalizerQueue& operator=(const JsiFinalizerQueue&) = delete;

  void beginBatch() noexcept {
    ++batchDepth_;
  }

  void endBatch() noexcept {
    if (batchDepth_ == 0) {
      return;
    }
    --batchDepth_;
    if (batchDepth_ != 0 || staging_.empty()) {
      return;
    }
    flushStaging();
  }

  void enqueue(void* ctx, void (*destroy)(void*) noexcept) noexcept {
    if (!ctx || !destroy) {
      return;
    }
    if (batchDepth_ > 0 && !shuttingDown_.load(std::memory_order_acquire)) {
      staging_.push_back(Item{ctx, destroy});
      return;
    }
    destroy(ctx);
  }

  void drain() noexcept {
    if (!workerStarted_.load(std::memory_order_acquire)) {
      return;
    }
    if (std::this_thread::get_id() == workerId_) {
      return;
    }
    std::unique_lock<std::mutex> lock(mutex_);
    drainedCv_.wait(lock, [this]() {
      return pending_.empty() && !processing_;
    });
  }

  void shutdown() noexcept {
    shuttingDown_.store(true, std::memory_order_release);
    if (!staging_.empty()) {
      std::vector<Item> local;
      local.swap(staging_);
      for (const Item& item : local) {
        item.destroy(item.ctx);
      }
    }
    std::thread toJoin;
    {
      std::lock_guard<std::mutex> lock(mutex_);
      stop_ = true;
      wakeCv_.notify_all();
      drainedCv_.notify_all();
      if (worker_.joinable()) {
        toJoin = std::move(worker_);
      }
    }
    if (toJoin.joinable()) {
      if (std::this_thread::get_id() == toJoin.get_id()) {
        toJoin.detach();
      } else {
        toJoin.join();
      }
    }
    workerStarted_.store(false, std::memory_order_release);
  }

  static void willFinalizeTrampoline(void* ctx) noexcept {
    static_cast<JsiFinalizerQueue*>(ctx)->beginBatch();
  }

  static void didFinalizeTrampoline(void* ctx) noexcept {
    static_cast<JsiFinalizerQueue*>(ctx)->endBatch();
  }

 private:
  static constexpr size_t kBackpressureLimit = 32768;

  void flushStaging() noexcept {
    std::vector<Item> batch;
    batch.swap(staging_);
    if (shuttingDown_.load(std::memory_order_acquire)) {
      for (const Item& item : batch) {
        item.destroy(item.ctx);
      }
      return;
    }
    std::unique_lock<std::mutex> lock(mutex_);
    if (stop_) {
      lock.unlock();
      for (const Item& item : batch) {
        item.destroy(item.ctx);
      }
      return;
    }
    if (!workerStarted_.load(std::memory_order_relaxed)) {
      try {
        worker_ = std::thread([this]() { workerLoop(); });
        workerId_ = worker_.get_id();
        workerStarted_.store(true, std::memory_order_release);
      } catch (...) {
        lock.unlock();
        for (const Item& item : batch) {
          item.destroy(item.ctx);
        }
        return;
      }
    }
    if (pending_.size() >= kBackpressureLimit &&
        std::this_thread::get_id() != workerId_) {
      drainedCv_.wait(lock, [this]() {
        return pending_.size() < kBackpressureLimit / 2 || stop_;
      });
    }
    if (pending_.empty()) {
      pending_.swap(batch);
    } else {
      pending_.insert(pending_.end(), batch.begin(), batch.end());
    }
    wakeCv_.notify_one();
  }

  void workerLoop() noexcept {
#if defined(__APPLE__)
    pthread_setname_np("chamois.finalizer");
#endif
    std::vector<Item> local;
    while (true) {
      {
        std::unique_lock<std::mutex> lock(mutex_);
        wakeCv_.wait(lock, [this]() {
          return !pending_.empty() || stop_;
        });
        if (pending_.empty() && stop_) {
          processing_ = false;
          drainedCv_.notify_all();
          return;
        }
        local.swap(pending_);
        processing_ = true;
      }
      for (const Item& item : local) {
        item.destroy(item.ctx);
      }
      local.clear();
      {
        std::lock_guard<std::mutex> lock(mutex_);
        processing_ = false;
        if (pending_.empty() || pending_.size() < kBackpressureLimit / 2) {
          drainedCv_.notify_all();
        }
      }
    }
  }

  // GC-thread-only staging state (serialized by JSVM).
  uint32_t batchDepth_ = 0;
  std::vector<Item> staging_;

  // Shared synchronization with the lazy worker thread.
  std::atomic<bool> shuttingDown_{false};
  std::atomic<bool> workerStarted_{false};
  std::mutex mutex_;
  std::condition_variable wakeCv_;
  std::condition_variable drainedCv_;
  std::vector<Item> pending_;
  bool processing_ = false;
  bool stop_ = false;
  std::thread worker_;
  std::thread::id workerId_{};
};

struct HostObjectBox {
  ChamoisJSIRuntime* rt;
  std::shared_ptr<fjsi::HostObject> ho;
};

struct HostFunctionBox {
  ChamoisJSIRuntime* rt;
  fjsi::HostFunctionType fn;
};

struct NativeStateBox {
  JsiFinalizerQueue* finalizers;
  std::shared_ptr<fjsi::NativeState> state;
};

struct MutableBufferBox {
  std::shared_ptr<fjsi::MutableBuffer> buffer;
};

class ChamoisInstrumentation final : public fjsi::Instrumentation {
 public:
  ChamoisInstrumentation(
      const ChJsiBridgeOps* ops,
      void* swiftVm,
      JsiFinalizerQueue* finalizers) noexcept
      : ops_(ops), swiftVm_(swiftVm), finalizers_(finalizers) {}

  std::string getRecordedGCStats() override {
    return "";
  }

  std::unordered_map<std::string, int64_t> getHeapInfo(
      bool /*includeExpensive*/) override {
    ChJsiHeapInfo info{};
    if (ops_ && ops_->getHeapInfo && swiftVm_) {
      ops_->getHeapInfo(swiftVm_, &info);
    }
    return {
        {"chamois_nurseryUsedBytes", info.nurseryUsedBytes},
        {"chamois_nurseryCapacityBytes", info.nurseryCapacityBytes},
        {"chamois_oldUsedBytes", info.oldUsedBytes},
        {"chamois_oldCapacityBytes", info.oldCapacityBytes},
        {"chamois_externalBytes", info.externalBytes},
        {"chamois_minorGcCount", info.minorGcCount},
        {"chamois_majorGcCount", info.majorGcCount},
        {"chamois_allocatedBytes", info.nurseryUsedBytes + info.oldUsedBytes},
    };
  }

  void collectGarbage(std::string /*cause*/) override {
    if (ops_ && ops_->collectMajor && swiftVm_) {
      ops_->collectMajor(swiftVm_);
    }
    if (finalizers_) {
      finalizers_->drain();
    }
  }

  void startTrackingHeapObjectStackTraces(
      std::function<void(
          uint64_t,
          std::chrono::microseconds,
          std::vector<HeapStatsUpdate>)>) override {}
  void stopTrackingHeapObjectStackTraces() override {}

  void startHeapSampling(size_t) override {}
  void stopHeapSampling(std::ostream&) override {}

  void createSnapshotToFile(
      const std::string& /*path*/,
      const HeapSnapshotOptions& /*options*/) override {
    throw fjsi::JSINativeException(
        "Chamois instrumentation does not support heap snapshots");
  }

  void createSnapshotToStream(
      std::ostream& /*os*/,
      const HeapSnapshotOptions& /*options*/) override {
    throw fjsi::JSINativeException(
        "Chamois instrumentation does not support heap snapshots");
  }

  std::string flushAndDisableBridgeTrafficTrace() override {
    return "";
  }

  void writeBasicBlockProfileTraceToFile(const std::string&) const override {}
  void dumpOpcodeStats(std::ostream&) const override {}
  void dumpProfilerSymbolsToFile(const std::string&) const override {}

 private:
  const ChJsiBridgeOps* ops_;
  void* swiftVm_;
  JsiFinalizerQueue* finalizers_;
};

class ChamoisJSIRuntime final : public fjsi::Runtime, public IChamoisRuntime {
 public:
  explicit ChamoisJSIRuntime(const ChJsiRuntimeConfig& config)
      : gcStress_(config.gcStress != 0),
        debugStatements_(config.debugStatements != 0),
        inlineFastPath_(config.gcStress == 0 && config.threadSafetyMode == 0),
        threadSafetyMode_(config.threadSafetyMode) {
    chamois_jsi_get_bridge_ops(&ops_);
    swiftVm_ = ops_.vmCreate(&config);
    vmState_ = ops_.vmGetState(swiftVm_);
    pool_ = new ChJsiHandlePool(
        &ops_, swiftVm_, threadSafetyMode_ != 0, ops_.nurseryLimit(swiftVm_));
    finalizers_ = std::make_unique<JsiFinalizerQueue>();
    if (ops_.setFinalizeCallbacks) {
      ops_.setFinalizeCallbacks(
          swiftVm_,
          finalizers_.get(),
          &JsiFinalizerQueue::willFinalizeTrampoline,
          &JsiFinalizerQueue::didFinalizeTrampoline);
    }
    instrumentation_ = std::make_unique<ChamoisInstrumentation>(
        &ops_, swiftVm_, finalizers_.get());

    vmState_->jsiHandlePool = pool_;
    vmState_->visitJsiHandles = &ChJsiHandlePool::visitCallback;
    if (canUseInlineFastPath()) {
      vmState_->jsiHostCallFast = &hostFunctionCallTrampoline;
      vmState_->jsiHostObjGetFast = &hostObjectGetTrampoline;
      vmState_->jsiHostObjSetFast = &hostObjectSetTrampoline;
    }
  }

  ~ChamoisJSIRuntime() override {
    // @ref LLP 0008#single-owner-handle-pool-and-teardown -- 5-step teardown order so destructors and outliving handles stay safe
    // 1. Detach GC handle root, batch finalizer hooks, and direct C++ dispatch callbacks, then
    //    drain and join any lazy background finalizer thread while pool_, runtimeData_, and
    //    swiftVm_ are still alive.
    if (swiftVm_ && ops_.setFinalizeCallbacks) {
      ops_.setFinalizeCallbacks(swiftVm_, nullptr, nullptr, nullptr);
    }
    if (vmState_) {
      vmState_->visitJsiHandles = nullptr;
      vmState_->jsiHandlePool = nullptr;
      vmState_->jsiHostCallFast = nullptr;
      vmState_->jsiHostObjGetFast = nullptr;
      vmState_->jsiHostObjSetFast = nullptr;
    }
    if (finalizers_) {
      finalizers_->shutdown();
    }

    // 2. Release custom runtime data while handlePool_ and swiftVm_ are alive.
    {
      std::unordered_map<
          fjsi::UUID,
          std::pair<const void*, void (*)(const void*)>,
          fjsi::UUID::Hash>
          toDelete;
      {
        std::lock_guard<std::mutex> lock(runtimeDataMutex_);
        toDelete.swap(runtimeData_);
      }
      for (auto& [_, entry] : toDelete) {
        if (entry.second) {
          entry.second(entry.first);
        }
      }
    }

    // 3. Mark pool shutting down so WeakObject destructors inside HostObject
    //    destructors do not re-enter a dying swiftVm_.
    if (pool_) {
      pool_->setShuttingDown(true);
    }

    // 4. Destroy Swift JSVM while handlePool_ and finalizers_ (already shut down, so synchronous)
    //    are STILL alive, so HostObjects, HostFunctions, and NativeStates holding jsi::Value/Object
    //    members can safely invalidate their handles inside their C++ destructors.
    if (swiftVm_) {
      ops_.vmDestroy(swiftVm_);
      swiftVm_ = nullptr;
      vmState_ = nullptr;
    }

    // 5. Destroy instrumentation and finalizer queue, then detach handle pool last.
    //    If any jsi::Value / PropNameID handles outlive this runtime (e.g. Swift -O
    //    releasing a local JavaScriptRuntime before a local ~Copyable JavaScriptValue),
    //    the handle pool stays alive until the last handle invalidates and frees itself.
    instrumentation_.reset();
    finalizers_.reset();
    if (pool_) {
      pool_->detachRuntimeAndRelease();
      pool_ = nullptr;
    }
  }

  // MARK: IChamoisRuntime

  ChVmState* chamoisVmState() noexcept override {
    return vmState_;
  }

  void* chamoisSwiftVm() noexcept override {
    return swiftVm_;
  }

  uint64_t chamoisValueBits(const fjsi::Value& value) noexcept override {
    return rawFromValue(value);
  }

  fjsi::Function makePromiseRejectionTracker() {
    uint64_t outRaw = CH_ETAG_UNDEFINED;
    checkStatus(chamois_jsi_make_promise_rejection_tracker(swiftVm_, &outRaw));
    return valueFromRaw(outRaw).getObject(*this).getFunction(*this);
  }

  struct LazyResolverBox {
    ChamoisJSIRuntime* rt;
    LazyPropertyResolver fn;
  };

  static int32_t lazyResolveTrampoline(
      ChVmState* vm,
      void* ctx,
      uint64_t objRaw,
      uint32_t atomId,
      uint64_t* outVal) noexcept {
    auto* box = static_cast<LazyResolverBox*>(ctx);
    auto* rt = box->rt;
    try {
      ChJsiBorrowedHandle objHandle(rt->pool_, HandleKind::BorrowedValue, objRaw);
      ChJsiBorrowedHandle nameHandle(
          rt->pool_, HandleKind::BorrowedPropNameID, static_cast<uint64_t>(atomId));
      ChJsiHandlePool::BorrowedFrame borrowedFrame{nullptr, &objHandle, 1};
      rt->pool_->pushBorrowedFrame(&borrowedFrame);
      struct BorrowedPopGuard {
        ChJsiHandlePool* pool;
        ChJsiHandlePool::BorrowedFrame* frame;
        ~BorrowedPopGuard() noexcept {
          pool->popBorrowedFrame(frame);
        }
      } popGuard{rt->pool_, &borrowedFrame};
      fjsi::Object obj = make<fjsi::Object>(&objHandle);
      fjsi::PropNameID name = make<fjsi::PropNameID>(&nameHandle);
      fjsi::Value ret = box->fn(*rt, obj, name);
      *outVal = rt->rawFromValue(ret);
      return CH_DISPATCH_OK;
    } catch (const fjsi::JSError& err) {
      vm->exception = rt->rawFromValue(err.value());
      return CH_DISPATCH_THROW;
    } catch (const std::exception& ex) {
      rt->setCppExceptionAsJsError(
          vm,
          CH_JSI_ERR_ERROR,
          std::string("Exception in LazyPropertyResolver: ") + ex.what());
      return CH_DISPATCH_THROW;
    } catch (...) {
      rt->setCppExceptionAsJsError(
          vm, CH_JSI_ERR_ERROR, "Exception in LazyPropertyResolver: <unknown>");
      return CH_DISPATCH_THROW;
    }
  }

  static void lazyReleaseTrampoline(void* ctx) noexcept {
    delete static_cast<LazyResolverBox*>(ctx);
  }

  bool defineLazyProperties(
      const fjsi::Object& object,
      const LazyPropertySpec* specs,
      size_t specCount,
      LazyPropertyResolver resolver) override {
    if (specs == nullptr || specCount == 0 || !resolver) {
      return true;
    }
    std::vector<uint32_t> atoms;
    std::vector<uint8_t> attrs;
    atoms.reserve(specCount);
    attrs.reserve(specCount);
    for (size_t i = 0; i < specCount; ++i) {
      const char* name = specs[i].name ? specs[i].name : "";
      size_t len = specs[i].nameLen;
      atoms.push_back(internAtomUtf8Fast(
          reinterpret_cast<const uint8_t*>(name), len));
      attrs.push_back(specs[i].attrs);
    }
    auto* box = new LazyResolverBox{this, std::move(resolver)};
    uint8_t ok = 0;
    int32_t st = ops_.defineLazyProperties(
        swiftVm_,
        rawOf(object),
        atoms.data(),
        attrs.data(),
        specCount,
        box,
        &lazyResolveTrampoline,
        &lazyReleaseTrampoline,
        &ok);
    checkStatus(st);
    return ok != 0;
  }

  fjsi::Function createClass(
      const fjsi::PropNameID& name,
      fjsi::HostFunctionType constructor,
      const ClassOptions& options) override {
    uint64_t superRaw = CH_ETAG_UNDEFINED;
    if (options.superClass != nullptr) {
      superRaw = rawOf(*options.superClass);
    } else if (options.nullPrototype) {
      superRaw = CH_ETAG_NULL;
    }
    uint32_t flags = options.allowCallWithoutNew
        ? static_cast<uint32_t>(CH_CLASS_ALLOW_CALL)
        : static_cast<uint32_t>(CH_CLASS_DEFAULT);
    auto* box = new HostFunctionBox{this, std::move(constructor)};
    uint64_t outCls = CH_ETAG_UNDEFINED;
    int32_t st = ops_.allocClass(
        swiftVm_,
        atomOf(name),
        options.paramCount,
        superRaw,
        flags,
        box,
        &hostFunctionCallTrampoline,
        &hostFunctionReleaseTrampoline,
        &outCls);
    checkStatus(st);
    return make<fjsi::Function>(pool_->allocValue(outCls));
  }

  // @ref LLP 0008#native-classes-and-batched-property-extensions -- Dedup before box alloc and clear moved std::function for Apple libc++
  size_t prepareBatchSpecs(
      PropertyDescriptor* descriptors,
      size_t count,
      LazyPropertyResolver& lazyResolver,
      ChJsiPropSpec* outSpecs,
      LazyResolverBox*& outLazyBox,
      bool& outHasCallable) {
    outHasCallable = false;
    bool anyLazy = false;
    for (size_t i = 0; i < count; ++i) {
      const auto& d = descriptors[i];
      if (d.kind == PropertyDescriptor::Kind::Lazy) {
        anyLazy = true;
      } else if (d.kind == PropertyDescriptor::Kind::HostFunction && !d.hostFunction) {
        throw fjsi::JSINativeException(
            "HostFunction property descriptor requires a callable hostFunction");
      }
    }
    if (anyLazy && !lazyResolver) {
      throw fjsi::JSINativeException(
          "Lazy property descriptors require a LazyPropertyResolver");
    }

    // Intern all atoms before allocating any C++ boxes so an early throw cannot leak.
    constexpr size_t kInlineAtoms = 32;
    uint32_t stackAtoms[kInlineAtoms];
    std::vector<uint32_t> heapAtoms;
    uint32_t* atoms = stackAtoms;
    if (count > kInlineAtoms) {
      heapAtoms.resize(count);
      atoms = heapAtoms.data();
    }
    for (size_t i = 0; i < count; ++i) {
      const auto& d = descriptors[i];
      const char* name = d.name ? d.name : "";
      atoms[i] = internAtomUtf8Fast(
          reinterpret_cast<const uint8_t*>(name), d.nameLen);
    }

    // Deduplicate preserving first-occurrence key order while applying the last occurrence's
    // descriptor per atomId, releasing superseded callbacks immediately without heap allocation
    // for typical batch sizes (<= 128).
    uint32_t stackSrcIdx[128];
    std::vector<uint32_t> heapSrcIdx;
    uint32_t* outSrcIdx = stackSrcIdx;
    if (count > 128) {
      heapSrcIdx.resize(count);
      outSrcIdx = heapSrcIdx.data();
    }
    size_t outCount = 0;
    auto releaseSuperseded = [&](size_t oldIdx) {
      auto& old = descriptors[oldIdx];
      old.hostFunction = nullptr;
      old.getter = nullptr;
      old.setter = nullptr;
    };
    if (count <= 8) {
      for (size_t i = 0; i < count; ++i) {
        uint32_t a = atoms[i];
        size_t pos = outCount;
        for (size_t p = 0; p < outCount; ++p) {
          if (atoms[outSrcIdx[p]] == a) {
            pos = p;
            break;
          }
        }
        if (pos < outCount) {
          releaseSuperseded(outSrcIdx[pos]);
          outSrcIdx[pos] = static_cast<uint32_t>(i);
        } else {
          outSrcIdx[outCount++] = static_cast<uint32_t>(i);
        }
      }
    } else if (count <= 32) {
      // 64-slot stack open-addressing hash map (0 = empty; atomIds are always >= 1).
      uint32_t seenAtom[64] = {};
      uint8_t seenPos[64];
      for (size_t i = 0; i < count; ++i) {
        uint32_t a = atoms[i];
        uint32_t slot = (a * 2654435761u) & 63u;
        bool found = false;
        while (seenAtom[slot] != 0) {
          if (seenAtom[slot] == a) {
            found = true;
            break;
          }
          slot = (slot + 1u) & 63u;
        }
        if (found) {
          size_t pos = seenPos[slot];
          releaseSuperseded(outSrcIdx[pos]);
          outSrcIdx[pos] = static_cast<uint32_t>(i);
        } else {
          seenAtom[slot] = a;
          seenPos[slot] = static_cast<uint8_t>(outCount);
          outSrcIdx[outCount++] = static_cast<uint32_t>(i);
        }
      }
    } else if (count <= 128) {
      // 256-slot stack open-addressing hash map (0 = empty; atomIds are always >= 1).
      uint32_t seenAtom[256] = {};
      uint8_t seenPos[256];
      for (size_t i = 0; i < count; ++i) {
        uint32_t a = atoms[i];
        uint32_t slot = (a * 2654435761u) & 255u;
        bool found = false;
        while (seenAtom[slot] != 0) {
          if (seenAtom[slot] == a) {
            found = true;
            break;
          }
          slot = (slot + 1u) & 255u;
        }
        if (found) {
          size_t pos = seenPos[slot];
          releaseSuperseded(outSrcIdx[pos]);
          outSrcIdx[pos] = static_cast<uint32_t>(i);
        } else {
          seenAtom[slot] = a;
          seenPos[slot] = static_cast<uint8_t>(outCount);
          outSrcIdx[outCount++] = static_cast<uint32_t>(i);
        }
      }
    } else {
      std::unordered_map<uint32_t, size_t> seenPos;
      seenPos.reserve(count);
      for (size_t i = 0; i < count; ++i) {
        auto [it, inserted] = seenPos.emplace(atoms[i], outCount);
        if (inserted) {
          outSrcIdx[outCount++] = static_cast<uint32_t>(i);
        } else {
          releaseSuperseded(outSrcIdx[it->second]);
          outSrcIdx[it->second] = static_cast<uint32_t>(i);
        }
      }
    }

    bool keptLazy = false;
    for (size_t pos = 0; pos < outCount; ++pos) {
      size_t i = outSrcIdx[pos];
      auto& d = descriptors[i];
      ChJsiPropSpec& sp = outSpecs[pos];
      sp.atomId = atoms[i];
      sp.kind = static_cast<uint8_t>(d.kind);
      sp.attrs = d.attrs;
      sp.reserved = 0;
      sp.paramCount = d.paramCount;
      sp.valueRaw = CH_ETAG_UNDEFINED;
      sp.fnCtx = nullptr;
      sp.setterCtx = nullptr;
      switch (d.kind) {
        case PropertyDescriptor::Kind::Value:
          sp.valueRaw = rawFromValue(d.value);
          break;
        case PropertyDescriptor::Kind::HostFunction:
          outHasCallable = true;
          sp.fnCtx = new HostFunctionBox{this, std::move(d.hostFunction)};
          d.hostFunction = nullptr;
          break;
        case PropertyDescriptor::Kind::Accessor:
          outHasCallable = true;
          if (d.getter) {
            sp.fnCtx = new HostFunctionBox{this, std::move(d.getter)};
            d.getter = nullptr;
          }
          if (d.setter) {
            sp.setterCtx = new HostFunctionBox{this, std::move(d.setter)};
            d.setter = nullptr;
          }
          break;
        case PropertyDescriptor::Kind::Lazy:
          keptLazy = true;
          break;
      }
    }

    if (keptLazy) {
      outLazyBox = new LazyResolverBox{this, std::move(lazyResolver)};
    } else {
      outLazyBox = nullptr;
    }
    lazyResolver = nullptr;
    return outCount;
  }

  bool defineProperties(
      const fjsi::Object& object,
      PropertyDescriptor* descriptors,
      size_t count,
      LazyPropertyResolver lazyResolver) override {
    if (descriptors == nullptr || count == 0) {
      return true;
    }
    constexpr size_t kInlineSpecs = 32;
    ChJsiPropSpec stackSpecs[kInlineSpecs];
    std::vector<ChJsiPropSpec> heapSpecs;
    ChJsiPropSpec* specPtr = stackSpecs;
    if (count > kInlineSpecs) {
      heapSpecs.resize(count);
      specPtr = heapSpecs.data();
    }
    LazyResolverBox* lazyBox = nullptr;
    bool hasCallable = false;
    size_t outCount = prepareBatchSpecs(
        descriptors, count, lazyResolver, specPtr, lazyBox, hasCallable);

    uint8_t ok = 0;
    int32_t st = ops_.defineProperties(
        swiftVm_,
        rawOf(object),
        specPtr,
        outCount,
        hasCallable ? &hostFunctionCallTrampoline : nullptr,
        hasCallable ? &hostFunctionReleaseTrampoline : nullptr,
        lazyBox,
        lazyBox ? &lazyResolveTrampoline : nullptr,
        lazyBox ? &lazyReleaseTrampoline : nullptr,
        &ok);
    checkStatus(st);
    return ok != 0;
  }

  fjsi::Object createObjectWithProperties(
      const fjsi::Value& prototype,
      PropertyDescriptor* descriptors,
      size_t count,
      LazyPropertyResolver lazyResolver) override {
    constexpr size_t kInlineSpecs = 32;
    ChJsiPropSpec stackSpecs[kInlineSpecs];
    std::vector<ChJsiPropSpec> heapSpecs;
    ChJsiPropSpec* specPtr = stackSpecs;
    LazyResolverBox* lazyBox = nullptr;
    bool hasCallable = false;
    size_t outCount = 0;
    if (descriptors != nullptr && count > 0) {
      if (count > kInlineSpecs) {
        heapSpecs.resize(count);
        specPtr = heapSpecs.data();
      }
      outCount = prepareBatchSpecs(
          descriptors, count, lazyResolver, specPtr, lazyBox, hasCallable);
    } else {
      specPtr = nullptr;
    }

    uint64_t outObj = CH_ETAG_UNDEFINED;
    int32_t st = ops_.createObjectWithProperties(
        swiftVm_,
        rawFromValue(prototype),
        specPtr,
        outCount,
        hasCallable ? &hostFunctionCallTrampoline : nullptr,
        hasCallable ? &hostFunctionReleaseTrampoline : nullptr,
        lazyBox,
        lazyBox ? &lazyResolveTrampoline : nullptr,
        lazyBox ? &lazyReleaseTrampoline : nullptr,
        &outObj);
    checkStatus(st);
    return make<fjsi::Object>(pool_->allocValue(outObj));
  }

  fjsi::ICast* castInterface(const fjsi::UUID& interfaceUUID) override {
    if (interfaceUUID == IChamoisRuntime::uuid) {
      return static_cast<IChamoisRuntime*>(this);
    }
    if (interfaceUUID == fjsi::IRuntime::uuid) {
      return static_cast<fjsi::IRuntime*>(this);
    }
    return fjsi::Runtime::castInterface(interfaceUUID);
  }

  // MARK: Evaluation & Microtasks

  struct JsiBufferPin {
    std::shared_ptr<const fjsi::Buffer> buffer;
  };

  static void releaseJsiBufferPin(void* ctx) noexcept {
    delete static_cast<JsiBufferPin*>(ctx);
  }

  static bool isChbcMagic(const uint8_t* data, size_t len) noexcept {
    static constexpr uint8_t kMagic[8] = {
        0x43, 0x48, 0x42, 0x43, 0x00, 0x0D, 0x0A, 0x1A};
    return data != nullptr && len >= 8 && std::memcmp(data, kMagic, 8) == 0;
  }

  fjsi::Value evaluateJavaScript(
      const std::shared_ptr<const fjsi::Buffer>& buffer,
      const std::string& sourceURL) override {
    if (!buffer) {
      return fjsi::Value::undefined();
    }
    FastPoolThreadGuard fastPoolGuard(pool_);
    const uint8_t* data = buffer->data();
    const size_t size = buffer->size();
    void* owner = isChbcMagic(data, size) ? new JsiBufferPin{buffer} : nullptr;
    ChJsiReleaseFn releaseFn = owner ? &releaseJsiBufferPin : nullptr;
    uint64_t outRaw = CH_ETAG_UNDEFINED;
    int32_t st = ops_.evalScript(
        swiftVm_,
        data,
        size,
        sourceURL.data(),
        sourceURL.size(),
        owner,
        releaseFn,
        &outRaw);
    checkStatus(st);
    return valueFromRaw(outRaw);
  }

  std::shared_ptr<const fjsi::PreparedJavaScript> prepareJavaScript(
      const std::shared_ptr<const fjsi::Buffer>& buffer,
      std::string sourceURL) override {
    if (!buffer) {
      throw fjsi::JSINativeException("prepareJavaScript received null buffer");
    }
    const uint8_t* data = buffer->data();
    const size_t size = buffer->size();
    void* owner = isChbcMagic(data, size) ? new JsiBufferPin{buffer} : nullptr;
    ChJsiReleaseFn releaseFn = owner ? &releaseJsiBufferPin : nullptr;
    void* prepared = nullptr;
    int32_t st = ops_.compileScript(
        swiftVm_,
        data,
        size,
        sourceURL.data(),
        sourceURL.size(),
        owner,
        releaseFn,
        &prepared);
    checkStatus(st);
    return std::make_shared<ChamoisPreparedJavaScript>(
        prepared, ops_.freePreparedScript);
  }

  fjsi::Value evaluatePreparedJavaScript(
      const std::shared_ptr<const fjsi::PreparedJavaScript>& js) override {
    auto chPrepared =
        std::dynamic_pointer_cast<const ChamoisPreparedJavaScript>(js);
    if (!chPrepared) {
      throw fjsi::JSINativeException(
          "PreparedJavaScript was not created by ChamoisJSIRuntime");
    }
    FastPoolThreadGuard fastPoolGuard(pool_);
    uint64_t outRaw = CH_ETAG_UNDEFINED;
    int32_t st = ops_.evalPrepared(swiftVm_, chPrepared->prepared(), &outRaw);
    checkStatus(st);
    return valueFromRaw(outRaw);
  }

  void queueMicrotask(const fjsi::Function& callback) override {
    ops_.queueMicrotask(swiftVm_, rawOf(callback));
  }

  bool drainMicrotasks(int maxMicrotasksHint) override {
    FastPoolThreadGuard fastPoolGuard(pool_);
    uint8_t done = 0;
    int32_t st = ops_.drainMicrotasks(
        swiftVm_, static_cast<int32_t>(maxMicrotasksHint), &done);
    checkStatus(st);
    return done != 0;
  }

  fjsi::Object global() override {
    uint64_t gRaw =
        vmState_->globalObj != 0 ? (CH_PTAG_OBJECT | vmState_->globalObj)
                                 : ops_.getGlobal(swiftVm_);
    return make<fjsi::Object>(pool_->allocValue(gRaw));
  }

  std::string description() override {
    return "ChamoisJSIRuntime";
  }

  bool isInspectable() override {
    // Line breakpoints and statement steps need code with debugger markers.
    return debugStatements_;
  }

  fjsi::Instrumentation& instrumentation() override {
    return *instrumentation_;
  }

  // MARK: Runtime Data

  void setRuntimeDataImpl(
      const fjsi::UUID& uuid,
      const void* data,
      void (*deleter)(const void* data)) override {
    const void* oldData = nullptr;
    void (*oldDeleter)(const void*) = nullptr;
    {
      std::lock_guard<std::mutex> lock(runtimeDataMutex_);
      auto it = runtimeData_.find(uuid);
      if (it != runtimeData_.end()) {
        oldData = it->second.first;
        oldDeleter = it->second.second;
        it->second = {data, deleter};
      } else {
        runtimeData_.emplace(uuid, std::make_pair(data, deleter));
      }
    }
    if (oldDeleter) {
      oldDeleter(oldData);
    }
  }

  const void* getRuntimeDataImpl(const fjsi::UUID& uuid) override {
    std::lock_guard<std::mutex> lock(runtimeDataMutex_);
    auto it = runtimeData_.find(uuid);
    return it != runtimeData_.end() ? it->second.first : nullptr;
  }

  // MARK: Clone PointerValues (Single-Owner Pool Allocation)

  PointerValue* cloneSymbol(const PointerValue* pv) override {
    return pool_->allocValue(static_cast<const ChJsiHandle*>(pv)->raw);
  }
  PointerValue* cloneBigInt(const PointerValue* pv) override {
    return pool_->allocValue(static_cast<const ChJsiHandle*>(pv)->raw);
  }
  PointerValue* cloneString(const PointerValue* pv) override {
    return pool_->allocValue(static_cast<const ChJsiHandle*>(pv)->raw);
  }
  PointerValue* cloneObject(const PointerValue* pv) override {
    return pool_->allocValue(static_cast<const ChJsiHandle*>(pv)->raw);
  }
  PointerValue* clonePropNameID(const PointerValue* pv) override {
    return pool_->allocPropNameID(
        static_cast<uint32_t>(static_cast<const ChJsiHandle*>(pv)->raw));
  }

  // MARK: PropNameID

  fjsi::PropNameID createPropNameIDFromAscii(
      const char* str,
      size_t length) override {
    uint32_t atom = internAtomUtf8Fast(
        reinterpret_cast<const uint8_t*>(str), length);
    return make<fjsi::PropNameID>(pool_->allocPropNameID(atom));
  }

  fjsi::PropNameID createPropNameIDFromUtf8(
      const uint8_t* utf8,
      size_t length) override {
    uint32_t atom = internAtomUtf8Fast(utf8, length);
    return make<fjsi::PropNameID>(pool_->allocPropNameID(atom));
  }

  fjsi::PropNameID createPropNameIDFromUtf16(
      const char16_t* utf16,
      size_t length) override {
    if (canUseInlineFastPath() && length <= kUtf8AtomMaxLen) {
      uint8_t stackBuf[kUtf8AtomMaxLen];
      bool isAscii = true;
      size_t outLen = encodeUtf16Bounded<true>(
          utf16, length, stackBuf, kUtf8AtomMaxLen, isAscii);
      if (outLen <= kUtf8AtomMaxLen) {
        uint32_t atom = internAtomUtf8Fast(stackBuf, outLen);
        return make<fjsi::PropNameID>(pool_->allocPropNameID(atom));
      }
    }
    uint32_t atom = ops_.internAtomUtf16(
        swiftVm_, reinterpret_cast<const uint16_t*>(utf16), length);
    return make<fjsi::PropNameID>(pool_->allocPropNameID(atom));
  }

  fjsi::PropNameID createPropNameIDFromString(const fjsi::String& str) override {
    if (canUseInlineFastPath()) {
      const uint8_t* ptr = nullptr;
      size_t len = 0;
      bool isAscii = false;
      if (readStringSpan(vmState_->cageBase, rawOf(str), ptr, len, isAscii) &&
          len <= kUtf8AtomMaxLen &&
          (isAscii || !wtf8HasLoneSurrogate(ptr, len))) {
        uint32_t atom = internAtomUtf8Fast(ptr, len);
        return make<fjsi::PropNameID>(pool_->allocPropNameID(atom));
      }
    }
    uint32_t atom = ops_.internAtomFromString(swiftVm_, rawOf(str));
    return make<fjsi::PropNameID>(pool_->allocPropNameID(atom));
  }

  fjsi::PropNameID createPropNameIDFromSymbol(const fjsi::Symbol& sym) override {
    uint32_t atom = ops_.internAtomFromSymbol(swiftVm_, rawOf(sym));
    return make<fjsi::PropNameID>(pool_->allocPropNameID(atom));
  }

  std::string utf8(const fjsi::PropNameID& sym) override {
    const AtomCacheEntry& e = getAtomCacheEntry(atomOf(sym));
    return e.u8;
  }

  std::u16string utf16(const fjsi::PropNameID& sym) override {
    const AtomCacheEntry& e = getAtomCacheEntry(atomOf(sym));
    if (!e.hasU16) {
      auto& mut = const_cast<AtomCacheEntry&>(e);
      if (mut.isAscii) {
        mut.u16.resize(mut.u8.size());
        for (size_t i = 0; i < mut.u8.size(); ++i) {
          mut.u16[i] = static_cast<char16_t>(static_cast<uint8_t>(mut.u8[i]));
        }
      } else {
        mut.u16 = decodeWtf8ToUtf16(
            reinterpret_cast<const uint8_t*>(mut.u8.data()), mut.u8.size());
      }
      mut.hasU16 = true;
    }
    return e.u16;
  }

  void getPropNameIdData(
      const fjsi::PropNameID& sym,
      void* ctx,
      void (*cb)(void* ctx, bool ascii, const void* data, size_t num)) override {
    const AtomCacheEntry& e = getAtomCacheEntry(atomOf(sym));
    if (e.isAscii) {
      cb(ctx, true, e.u8.data(), e.u8.size());
    } else {
      if (!e.hasU16) {
        auto& mut = const_cast<AtomCacheEntry&>(e);
        mut.u16 = decodeWtf8ToUtf16(
            reinterpret_cast<const uint8_t*>(mut.u8.data()), mut.u8.size());
        mut.hasU16 = true;
      }
      cb(ctx, false, e.u16.data(), e.u16.size());
    }
  }

  bool compare(const fjsi::PropNameID& a, const fjsi::PropNameID& b) override {
    return atomOf(a) == atomOf(b);
  }

  // MARK: Symbol

  std::string symbolToString(const fjsi::Symbol& sym) override {
    std::string out;
    ops_.symbolToString(
        swiftVm_,
        rawOf(sym),
        &out,
        [](void* ctx, const uint8_t* bytes, size_t len) {
          if (bytes && len > 0) {
            static_cast<std::string*>(ctx)->assign(
                reinterpret_cast<const char*>(bytes), len);
          }
        });
    return out;
  }

  // MARK: BigInt

  fjsi::BigInt createBigIntFromInt64(int64_t val) override {
    if (canUseInlineFastPath()) {
      bool neg = val < 0;
      uint64_t mag = neg ? (0ULL - static_cast<uint64_t>(val))
                         : static_cast<uint64_t>(val);
      if (uint64_t fastRaw = tryAllocBigIntFast(mag, neg)) {
        return make<fjsi::BigInt>(pool_->allocValue(fastRaw));
      }
    }
    uint64_t outRaw = CH_ETAG_UNDEFINED;
    checkStatus(ops_.allocBigIntI64(swiftVm_, val, &outRaw));
    return make<fjsi::BigInt>(pool_->allocValue(outRaw));
  }

  fjsi::BigInt createBigIntFromUint64(uint64_t val) override {
    if (canUseInlineFastPath()) {
      if (uint64_t fastRaw = tryAllocBigIntFast(val, false)) {
        return make<fjsi::BigInt>(pool_->allocValue(fastRaw));
      }
    }
    uint64_t outRaw = CH_ETAG_UNDEFINED;
    checkStatus(ops_.allocBigIntU64(swiftVm_, val, &outRaw));
    return make<fjsi::BigInt>(pool_->allocValue(outRaw));
  }

  bool bigintIsInt64(const fjsi::BigInt& bi) override {
    uint64_t raw = rawOf(bi);
    if (canUseInlineFastPath() && ch_is_cell(raw)) {
      uint32_t off = ch_as_ptr(raw);
      ChCellHeader hdr;
      std::memcpy(&hdr, vmState_->cageBase + off, sizeof(hdr));
      if (hdr.kind == CH_CELL_BIGINT) {
        if (hdr.extra == 0) {
          return true;
        }
        if (hdr.extra > 1) {
          return false;
        }
        uint64_t mag = 0;
        std::memcpy(
            &mag, vmState_->cageBase + off + sizeof(ChBigIntCell), sizeof(mag));
        bool neg = (hdr.aux & 1) != 0;
        return neg ? (mag <= (uint64_t{1} << 63))
                   : (mag <= static_cast<uint64_t>(INT64_MAX));
      }
    }
    return ops_.bigIntIsI64(swiftVm_, raw) != 0;
  }

  bool bigintIsUint64(const fjsi::BigInt& bi) override {
    uint64_t raw = rawOf(bi);
    if (canUseInlineFastPath() && ch_is_cell(raw)) {
      uint32_t off = ch_as_ptr(raw);
      ChCellHeader hdr;
      std::memcpy(&hdr, vmState_->cageBase + off, sizeof(hdr));
      if (hdr.kind == CH_CELL_BIGINT) {
        if ((hdr.aux & 1) != 0 && hdr.extra > 0) {
          return false;
        }
        return hdr.extra <= 1;
      }
    }
    return ops_.bigIntIsU64(swiftVm_, raw) != 0;
  }

  uint64_t truncate(const fjsi::BigInt& bi) override {
    uint64_t raw = rawOf(bi);
    if (canUseInlineFastPath() && ch_is_cell(raw)) {
      uint32_t off = ch_as_ptr(raw);
      ChCellHeader hdr;
      std::memcpy(&hdr, vmState_->cageBase + off, sizeof(hdr));
      if (hdr.kind == CH_CELL_BIGINT) {
        if (hdr.extra == 0) {
          return 0;
        }
        uint64_t low = 0;
        std::memcpy(
            &low, vmState_->cageBase + off + sizeof(ChBigIntCell), sizeof(low));
        return (hdr.aux & 1) != 0 ? (0ULL - low) : low;
      }
    }
    return ops_.bigIntTruncateU64(swiftVm_, raw);
  }

  fjsi::String bigintToString(const fjsi::BigInt& bi, int radix) override {
    uint64_t outStr = CH_ETAG_UNDEFINED;
    checkStatus(ops_.bigIntToString(
        swiftVm_, rawOf(bi), static_cast<int32_t>(radix), &outStr));
    return make<fjsi::String>(pool_->allocValue(outStr));
  }

  // MARK: Strings & JSON

  CH_NOINLINE fjsi::String createStringFromUtf8Slow(
      const uint8_t* utf8,
      size_t length) {
    uint64_t outRaw = CH_ETAG_UNDEFINED;
    checkStatus(ops_.allocStringUtf8(swiftVm_, utf8, length, &outRaw));
    return make<fjsi::String>(pool_->allocValue(outRaw));
  }

  fjsi::String createStringFromAscii(const char* str, size_t length) override {
    const auto* bytes = reinterpret_cast<const uint8_t*>(str);
    if (uint64_t fastRaw = tryAllocInlineStringFast(bytes, length, true)) {
      return make<fjsi::String>(pool_->allocValue(fastRaw));
    }
    return createStringFromUtf8Slow(bytes, length);
  }

  fjsi::String createStringFromUtf8(
      const uint8_t* utf8,
      size_t length) override {
    if (__builtin_expect(canUseInlineFastPath() && length <= 4096, 1)) {
      bool isAscii = true;
      size_t i = 0;
      while (i + 8 <= length) {
        uint64_t w = 0;
        std::memcpy(&w, utf8 + i, 8);
        if ((w & 0x8080808080808080ULL) != 0) {
          isAscii = false;
          break;
        }
        i += 8;
      }
      if (isAscii) {
        for (; i < length; ++i) {
          if (utf8[i] >= 0x80) {
            isAscii = false;
            break;
          }
        }
      }
      if (uint64_t fastRaw = tryAllocInlineStringFast(utf8, length, isAscii)) {
        return make<fjsi::String>(pool_->allocValue(fastRaw));
      }
    }
    return createStringFromUtf8Slow(utf8, length);
  }

  fjsi::String createStringFromUtf16(
      const char16_t* utf16,
      size_t length) override {
    if (__builtin_expect(canUseInlineFastPath() && length <= 4096, 1)) {
      if (length == 0 || utf16 == nullptr) {
        if (uint64_t fastRaw = tryAllocInlineStringFast(nullptr, 0, true)) {
          return make<fjsi::String>(pool_->allocValue(fastRaw));
        }
      } else {
        uint8_t stackBuf[4096];
        bool isAscii = true;
        size_t outLen = encodeUtf16Bounded<false>(
            utf16, length, stackBuf, sizeof(stackBuf), isAscii);
        if (outLen <= sizeof(stackBuf)) {
          if (uint64_t fastRaw = tryAllocInlineStringFast(stackBuf, outLen, isAscii)) {
            return make<fjsi::String>(pool_->allocValue(fastRaw));
          }
        }
      }
    }
    uint64_t outRaw = CH_ETAG_UNDEFINED;
    checkStatus(ops_.allocStringUtf16(
        swiftVm_, reinterpret_cast<const uint16_t*>(utf16), length, &outRaw));
    return make<fjsi::String>(pool_->allocValue(outRaw));
  }

  std::string utf8(const fjsi::String& str) override {
    const uint8_t* ptr = nullptr;
    size_t len = 0;
    bool isAscii = false;
    if (readStringSpan(vmState_->cageBase, rawOf(str), ptr, len, isAscii) &&
        ptr && len > 0) {
      return std::string(reinterpret_cast<const char*>(ptr), len);
    }
    return "";
  }

  std::u16string utf16(const fjsi::String& str) override {
    const uint64_t strRaw = rawOf(str);
    if (canUseInlineFastPath()) {
      for (int slot = 0; slot < 2; ++slot) {
        if (vmState_->utf16CacheKey[slot] == strRaw &&
            vmState_->utf16CacheBuf[slot] != nullptr) {
          return std::u16string(
              reinterpret_cast<const char16_t*>(vmState_->utf16CacheBuf[slot]),
              vmState_->utf16CacheLen[slot]);
        }
      }
    }
    const uint8_t* ptr = nullptr;
    size_t len = 0;
    bool isAscii = false;
    if (readStringSpan(vmState_->cageBase, strRaw, ptr, len, isAscii)) {
      if (len == 0 || !ptr) {
        return u"";
      }
      if (isAscii) {
        std::u16string out;
        out.resize(len);
        for (size_t i = 0; i < len; ++i) {
          out[i] = static_cast<char16_t>(ptr[i]);
        }
        return out;
      }
      return decodeWtf8ToUtf16(ptr, len);
    }
    return u"";
  }

  size_t length(const fjsi::String& str) override {
    const uint8_t* ptr = nullptr;
    size_t len = 0;
    bool isAscii = false;
    if (readStringSpan(vmState_->cageBase, rawOf(str), ptr, len, isAscii)) {
      if (isAscii || len == 0 || !ptr) {
        return len;
      }
      return wtf8Utf16Length(ptr, len);
    }
    return 0;
  }

  void getStringData(
      const fjsi::String& str,
      void* ctx,
      void (*cb)(void* ctx, bool ascii, const void* data, size_t num)) override {
    const uint64_t strRaw = rawOf(str);
    const uint8_t* ptr = nullptr;
    size_t len = 0;
    bool isAscii = false;
    if (!readStringSpan(vmState_->cageBase, strRaw, ptr, len, isAscii)) {
      cb(ctx, true, "", 0);
      return;
    }
    if (isAscii) {
      cb(ctx, true, ptr, len);
      return;
    }
    if (canUseInlineFastPath()) {
      for (int slot = 0; slot < 2; ++slot) {
        if (vmState_->utf16CacheKey[slot] == strRaw &&
            vmState_->utf16CacheBuf[slot] != nullptr) {
          const uint32_t uLen = vmState_->utf16CacheLen[slot];
          if (uLen <= 1024) {
            char16_t stackBuf[1024];
            if (uLen > 0) {
              std::memcpy(
                  stackBuf,
                  vmState_->utf16CacheBuf[slot],
                  static_cast<size_t>(uLen) * sizeof(char16_t));
            }
            cb(ctx, false, stackBuf, uLen);
            return;
          }
          std::unique_ptr<char16_t[]> heapBuf(new char16_t[uLen]);
          std::memcpy(
              heapBuf.get(),
              vmState_->utf16CacheBuf[slot],
              static_cast<size_t>(uLen) * sizeof(char16_t));
          cb(ctx, false, heapBuf.get(), uLen);
          return;
        }
      }
    }
    if (len <= 1024) {
      char16_t stackBuf[1024];
      size_t outLen = decodeWtf8ToUtf16Buf(ptr, len, stackBuf);
      cb(ctx, false, stackBuf, outLen);
    } else {
      std::unique_ptr<char16_t[]> heapBuf(new char16_t[len]);
      size_t outLen = decodeWtf8ToUtf16Buf(ptr, len, heapBuf.get());
      cb(ctx, false, heapBuf.get(), outLen);
    }
  }

  fjsi::Value createValueFromJsonUtf8(
      const uint8_t* json,
      size_t length) override {
    uint64_t outRaw = CH_ETAG_UNDEFINED;
    checkStatus(ops_.jsonParseUtf8(swiftVm_, json, length, &outRaw));
    return valueFromRaw(outRaw);
  }

  // MARK: Objects, HostObject, NativeState, Prototypes

  CH_NOINLINE fjsi::Object createObjectSlow() {
    uint64_t outRaw = CH_ETAG_UNDEFINED;
    checkStatus(ops_.allocObject(swiftVm_, &outRaw));
    return make<fjsi::Object>(pool_->allocValue(outRaw));
  }

  fjsi::Object createObject() override {
    uint64_t outRaw = CH_ETAG_UNDEFINED;
    if (__builtin_expect(canUseInlineFastPath() && ch_new_object_fast(vmState_, 8, &outRaw), 1)) {
      return make<fjsi::Object>(pool_->allocValue(outRaw));
    }
    return createObjectSlow();
  }

  fjsi::Object createObject(std::shared_ptr<fjsi::HostObject> ho) override {
    auto* box = new HostObjectBox{this, std::move(ho)};
    uint64_t outRaw = CH_ETAG_UNDEFINED;
    int32_t st = ops_.allocHostObject(
        swiftVm_,
        box,
        &hostObjectGetTrampoline,
        &hostObjectSetTrampoline,
        &hostObjectKeysTrampoline,
        &hostObjectReleaseTrampoline,
        &outRaw);
    if (st != CH_DISPATCH_OK) {
      delete box;
      checkStatus(st);
    }
    return make<fjsi::Object>(pool_->allocValue(outRaw));
  }

  std::shared_ptr<fjsi::HostObject> getHostObject(
      const fjsi::Object& obj) override {
    void* ctx = ops_.getHostObjectCtx(swiftVm_, rawOf(obj));
    if (!ctx) {
      return nullptr;
    }
    return static_cast<HostObjectBox*>(ctx)->ho;
  }

  fjsi::HostFunctionType& getHostFunction(const fjsi::Function& fn) override {
    void* ctx = ops_.getHostFunctionCtx(swiftVm_, rawOf(fn));
    if (!ctx) {
      throw fjsi::JSINativeException("Function is not a HostFunction");
    }
    return static_cast<HostFunctionBox*>(ctx)->fn;
  }

  fjsi::Object createObjectWithPrototype(const fjsi::Value& prototype) override {
    uint64_t protoRaw = rawFromValue(prototype);
    if (canUseInlineFastPath() &&
        (protoRaw == CH_ETAG_NULL || ch_is_object(protoRaw))) {
      uint32_t protoOff = (protoRaw == CH_ETAG_NULL) ? 0u : ch_as_ptr(protoRaw);
      uint32_t sz = (uint32_t)sizeof(ChObjectCell) + 4u * 4u;
      uint32_t ptr = vmState_->nurseryPtr;
      if (static_cast<uint64_t>(ptr) + sz <= vmState_->nurseryEnd) {
        vmState_->nurseryPtr = ptr + sz;
        ChObjectCell cell = {{CH_CELL_OBJECT, vmState_->allocFlags, 4, 0}, 0, protoOff};
        uint8_t* dst = vmState_->cageBase + ptr;
        std::memcpy(dst, &cell, sizeof(cell));
        uint32_t emptySlots[4] = {
            CH_SV_EMPTY, CH_SV_EMPTY, CH_SV_EMPTY, CH_SV_EMPTY};
        std::memcpy(dst + sizeof(ChObjectCell), emptySlots, sizeof(emptySlots));
        return make<fjsi::Object>(
            pool_->allocValue(CH_PTAG_OBJECT | static_cast<uint64_t>(ptr)));
      }
    }
    uint64_t outRaw = CH_ETAG_UNDEFINED;
    checkStatus(ops_.allocObjectWithProto(swiftVm_, protoRaw, &outRaw));
    return make<fjsi::Object>(pool_->allocValue(outRaw));
  }

  bool hasNativeState(const fjsi::Object& obj) override {
    uint64_t raw = rawOf(obj);
    if (canUseInlineFastPath() && ch_is_object(raw)) {
      uint32_t off = ch_as_ptr(raw);
      ChCellHeader hdr;
      std::memcpy(&hdr, vmState_->cageBase + off, sizeof(hdr));
      if (hdr.kind == CH_CELL_OBJECT) {
        return (hdr.flags & CH_FLAG_NATIVE_STATE) != 0;
      }
    }
    return ops_.hasNativeState(swiftVm_, raw) != 0;
  }

  std::shared_ptr<fjsi::NativeState> getNativeState(
      const fjsi::Object& obj) override {
    void* ctx = ops_.getNativeStateCtx(swiftVm_, rawOf(obj));
    if (!ctx) {
      return nullptr;
    }
    return static_cast<NativeStateBox*>(ctx)->state;
  }

  void setNativeState(
      const fjsi::Object& obj,
      std::shared_ptr<fjsi::NativeState> state) override {
    if (!state) {
      checkStatus(ops_.setNativeState(swiftVm_, rawOf(obj), nullptr, nullptr));
      return;
    }
    auto* box = new NativeStateBox{finalizers_.get(), std::move(state)};
    int32_t st = ops_.setNativeState(
        swiftVm_, rawOf(obj), box, &nativeStateReleaseTrampoline);
    if (st != CH_DISPATCH_OK) {
      delete box;
      checkStatus(st);
    }
  }

  void setPrototypeOf(
      const fjsi::Object& object,
      const fjsi::Value& prototype) override {
    checkStatus(
        ops_.setPrototypeOf(swiftVm_, rawOf(object), rawFromValue(prototype)));
  }

  fjsi::Value getPrototypeOf(const fjsi::Object& object) override {
    uint64_t outRaw = CH_ETAG_NULL;
    checkStatus(ops_.getPrototypeOf(swiftVm_, rawOf(object), &outRaw));
    return valueFromRaw(outRaw);
  }

  // MARK: Property Access

  CH_NOINLINE fjsi::Value getPropertyAtomSlow(
      const fjsi::Object& obj,
      uint64_t objRaw,
      uint32_t atom) {
    uint64_t outRaw = CH_ETAG_UNDEFINED;
    checkStatus(ops_.getPropAtom(swiftVm_, objRaw, atom, &outRaw));
    if (canUseInlineFastPath()) {
      uint64_t afterRaw = rawOf(obj);
      if (ch_is_object(afterRaw)) {
        uint32_t afterOff = ch_as_ptr(afterRaw);
        const uint8_t* cage = vmState_->cageBase;
        ChObjectCell oc;
        std::memcpy(&oc, cage + afterOff, sizeof(oc));
        // The caches of this class do not hold dictionary shape ids (CH_SHAPE_IS_DICT): the
        // shape table uses those ids again after the VM empties its own caches.
        if (oc.header.kind == CH_CELL_OBJECT && !CH_SHAPE_IS_DICT(oc.header.extra)) {
          uint8_t writable = 0;
          int32_t slot = ops_.lookupShapeSlot(
              swiftVm_, oc.header.extra, atom, &writable);
          if (slot >= 0 && slot <= 0xFFFF) {
            // Do not cache accessor slots so getter invocations always go via Swift
            uint32_t sv = CH_SV_EMPTY;
            if (static_cast<uint32_t>(slot) < oc.header.aux) {
              std::memcpy(
                  &sv,
                  cage + afterOff + sizeof(ChObjectCell) +
                      static_cast<size_t>(slot) * 4u,
                  4);
            } else if (oc.overflow != 0) {
              uint32_t ovIdx = static_cast<uint32_t>(slot) - oc.header.aux;
              ChSmallValueArrayCell sa;
              std::memcpy(&sa, cage + oc.overflow, sizeof(sa));
              if (ovIdx < sa.len) {
                std::memcpy(
                    &sv,
                    cage + oc.overflow + sizeof(ChSmallValueArrayCell) +
                        static_cast<size_t>(ovIdx) * 4u,
                    4);
              }
            }
            if (sv != CH_SV_EMPTY &&
                !isAccessorRaw(cage, ch_unpack_sv(cage, sv))) {
              insertPropGet(
                  oc.header.extra, atom, static_cast<uint16_t>(slot), writable & 1u);
            }
          }
        }
      }
    }
    return valueFromRaw(outRaw);
  }

  fjsi::Value getProperty(
      const fjsi::Object& obj,
      const fjsi::PropNameID& name) override {
    uint64_t objRaw = rawOf(obj);
    uint32_t atom = atomOf(name);
    if (__builtin_expect(canUseInlineFastPath() && ch_is_object(objRaw), 1)) {
      uint32_t off = ch_as_ptr(objRaw);
      const uint8_t* cage = vmState_->cageBase;
      ChObjectCell oc;
      std::memcpy(&oc, cage + off, sizeof(oc));
      if (__builtin_expect(oc.header.kind == CH_CELL_OBJECT, 1)) {
        if (const PropGetCacheEntry* ce = lookupPropGet(oc.header.extra, atom)) {
          uint32_t sv = CH_SV_EMPTY;
          if (__builtin_expect(ce->slot < oc.header.aux, 1)) {
            std::memcpy(
                &sv,
                cage + off + sizeof(ChObjectCell) +
                    static_cast<size_t>(ce->slot) * 4u,
                4);
          } else if (oc.overflow != 0) {
            uint32_t ovIdx = static_cast<uint32_t>(ce->slot - oc.header.aux);
            ChSmallValueArrayCell sa;
            std::memcpy(&sa, cage + oc.overflow, sizeof(sa));
            if (ovIdx < sa.len) {
              std::memcpy(
                  &sv,
                  cage + oc.overflow + sizeof(ChSmallValueArrayCell) +
                      static_cast<size_t>(ovIdx) * 4u,
                  4);
            }
          }
          if (__builtin_expect(sv != CH_SV_EMPTY, 1)) {
            const uint32_t tag = sv & CH_STAG_MASK;
            if (__builtin_expect(tag == CH_STAG_SMI, 1)) {
              return fjsi::Value(static_cast<double>(static_cast<int32_t>(sv) >> 3));
            }
            if (tag == CH_STAG_BOXED_DOUBLE) {
              double d = 0.0;
              std::memcpy(&d, cage + (sv & ~7u) + 8u, 8);
              return fjsi::Value(d);
            }
            if (tag == CH_STAG_STRING) {
              return fjsi::Value(make<fjsi::String>(
                  pool_->allocValue(CH_PTAG_STRING | static_cast<uint64_t>(sv & ~7u))));
            }
            if (tag == CH_STAG_OBJECT) {
              uint32_t valOff = sv & ~7u;
              if (valOff != 0) {
                ChCellHeader vhdr;
                std::memcpy(&vhdr, cage + valOff, sizeof(vhdr));
                if (__builtin_expect(vhdr.kind != CH_CELL_ACCESSOR, 1)) {
                  return fjsi::Value(make<fjsi::Object>(
                      pool_->allocValue(CH_PTAG_OBJECT | static_cast<uint64_t>(valOff))));
                }
              }
            } else {
              return valueFromRaw(ch_unpack_sv(cage, sv));
            }
          }
        }
      }
    }
    return getPropertyAtomSlow(obj, objRaw, atom);
  }

  fjsi::Value getProperty(
      const fjsi::Object& obj,
      const fjsi::String& name) override {
    if (canUseInlineFastPath()) {
      const uint8_t* ptr = nullptr;
      size_t len = 0;
      bool isAscii = false;
      uint64_t objRaw = rawOf(obj);
      if (ch_is_object(objRaw) &&
          readStringSpan(vmState_->cageBase, rawOf(name), ptr, len, isAscii) &&
          len <= kUtf8AtomMaxLen &&
          (isAscii ? (len == 0 || ptr[0] < '0' || ptr[0] > '9')
                   : !wtf8HasLoneSurrogate(ptr, len))) {
        uint32_t off = ch_as_ptr(objRaw);
        const uint8_t* cage = vmState_->cageBase;
        ChObjectCell oc;
        std::memcpy(&oc, cage + off, sizeof(oc));
        if (oc.header.kind == CH_CELL_OBJECT) {
          uint32_t atom = internAtomUtf8Fast(ptr, len);
          if (const PropGetCacheEntry* ce = lookupPropGet(oc.header.extra, atom)) {
            uint32_t sv = CH_SV_EMPTY;
            if (ce->slot < oc.header.aux) {
              std::memcpy(
                  &sv,
                  cage + off + sizeof(ChObjectCell) +
                      static_cast<size_t>(ce->slot) * 4u,
                  4);
            } else if (oc.overflow != 0) {
              uint32_t ovIdx = static_cast<uint32_t>(ce->slot - oc.header.aux);
              ChSmallValueArrayCell sa;
              std::memcpy(&sa, cage + oc.overflow, sizeof(sa));
              if (ovIdx < sa.len) {
                std::memcpy(
                    &sv,
                    cage + oc.overflow + sizeof(ChSmallValueArrayCell) +
                        static_cast<size_t>(ovIdx) * 4u,
                    4);
              }
            }
            if (sv != CH_SV_EMPTY) {
              uint64_t valRaw = ch_unpack_sv(cage, sv);
              if (!isAccessorRaw(cage, valRaw)) {
                return valueFromRaw(valRaw);
              }
            }
          }
        }
      }
    }
    uint64_t outRaw = CH_ETAG_UNDEFINED;
    checkStatus(ops_.getPropVal(swiftVm_, rawOf(obj), rawOf(name), &outRaw));
    return valueFromRaw(outRaw);
  }

  fjsi::Value getProperty(
      const fjsi::Object& obj,
      const fjsi::Value& name) override {
    uint64_t outRaw = CH_ETAG_UNDEFINED;
    checkStatus(
        ops_.getPropVal(swiftVm_, rawOf(obj), rawFromValue(name), &outRaw));
    return valueFromRaw(outRaw);
  }

  bool hasProperty(
      const fjsi::Object& obj,
      const fjsi::PropNameID& name) override {
    uint64_t objRaw = rawOf(obj);
    uint32_t atom = atomOf(name);
    if (canUseInlineFastPath() && ch_is_object(objRaw)) {
      uint32_t off = ch_as_ptr(objRaw);
      ChCellHeader hdr;
      std::memcpy(&hdr, vmState_->cageBase + off, sizeof(hdr));
      if (hdr.kind == CH_CELL_OBJECT) {
        if (lookupPropGet(hdr.extra, atom) != nullptr) {
          return true;
        }
      }
    }
    uint8_t outHas = 0;
    checkStatus(ops_.hasPropAtom(swiftVm_, objRaw, atom, &outHas));
    if (outHas != 0 && canUseInlineFastPath()) {
      uint64_t afterRaw = rawOf(obj);
      if (ch_is_object(afterRaw)) {
        uint32_t afterOff = ch_as_ptr(afterRaw);
        const uint8_t* cage = vmState_->cageBase;
        ChObjectCell oc;
        std::memcpy(&oc, cage + afterOff, sizeof(oc));
        // The caches of this class do not hold dictionary shape ids (CH_SHAPE_IS_DICT): the
        // shape table uses those ids again after the VM empties its own caches.
        if (oc.header.kind == CH_CELL_OBJECT && !CH_SHAPE_IS_DICT(oc.header.extra)) {
          uint8_t writable = 0;
          int32_t slot = ops_.lookupShapeSlot(
              swiftVm_, oc.header.extra, atom, &writable);
          if (slot >= 0 && slot <= 0xFFFF) {
            uint32_t sv = CH_SV_EMPTY;
            if (static_cast<uint32_t>(slot) < oc.header.aux) {
              std::memcpy(
                  &sv,
                  cage + afterOff + sizeof(ChObjectCell) +
                      static_cast<size_t>(slot) * 4u,
                  4);
            } else if (oc.overflow != 0) {
              uint32_t ovIdx = static_cast<uint32_t>(slot) - oc.header.aux;
              ChSmallValueArrayCell sa;
              std::memcpy(&sa, cage + oc.overflow, sizeof(sa));
              if (ovIdx < sa.len) {
                std::memcpy(
                    &sv,
                    cage + oc.overflow + sizeof(ChSmallValueArrayCell) +
                        static_cast<size_t>(ovIdx) * 4u,
                    4);
              }
            }
            if (sv != CH_SV_EMPTY &&
                !isAccessorRaw(cage, ch_unpack_sv(cage, sv))) {
              insertPropGet(
                  oc.header.extra, atom, static_cast<uint16_t>(slot), writable & 1u);
            }
          }
        }
      }
    }
    return outHas != 0;
  }

  bool hasProperty(
      const fjsi::Object& obj,
      const fjsi::String& name) override {
    uint8_t outHas = 0;
    checkStatus(ops_.hasPropVal(swiftVm_, rawOf(obj), rawOf(name), &outHas));
    return outHas != 0;
  }

  bool hasProperty(
      const fjsi::Object& obj,
      const fjsi::Value& name) override {
    uint8_t outHas = 0;
    checkStatus(
        ops_.hasPropVal(swiftVm_, rawOf(obj), rawFromValue(name), &outHas));
    return outHas != 0;
  }

  CH_NOINLINE void writeBarrierSlow(uint32_t containerOff, uint32_t sv) noexcept {
    ch_check_write_barrier(vmState_, containerOff, sv);
  }

  CH_NOINLINE void setPropertyAtomSlow(
      const fjsi::Object& obj,
      uint64_t objRaw,
      uint32_t atom,
      const fjsi::Value& value) {
    bool trackedPlain = false;
    uint32_t beforeShape = 0;
    uint32_t beforeProto = 0;
    uint8_t beforeFlags = 0;
    uint32_t beforeEpoch = 0;
    uint32_t beforeObjProtoShape = 0;

    if (canUseInlineFastPath() && ch_is_object(objRaw)) {
      uint32_t off = ch_as_ptr(objRaw);
      const uint8_t* cage = vmState_->cageBase;
      ChObjectCell oc;
      std::memcpy(&oc, cage + off, sizeof(oc));
      if (oc.header.kind == CH_CELL_OBJECT) {
        trackedPlain = true;
        beforeShape = oc.header.extra;
        beforeProto = oc.proto;
        beforeFlags = oc.header.flags;
        beforeEpoch = vmState_->picEpoch;
        beforeObjProtoShape =
            (beforeProto == vmState_->objectProto && vmState_->objectProto != 0)
            ? readCellShape(cage, vmState_->objectProto)
            : 0u;
      }
    }

    uint64_t valRaw = rawFromValue(value);
    checkStatus(ops_.setPropAtom(swiftVm_, objRaw, atom, valRaw));

    if (trackedPlain && canUseInlineFastPath()) {
      uint64_t afterRaw = rawOf(obj);
      if (ch_is_object(afterRaw)) {
        uint32_t afterOff = ch_as_ptr(afterRaw);
        const uint8_t* cage = vmState_->cageBase;
        ChObjectCell afterOc;
        std::memcpy(&afterOc, cage + afterOff, sizeof(afterOc));
        if (afterOc.header.kind == CH_CELL_OBJECT && !CH_SHAPE_IS_DICT(afterOc.header.extra)) {
          uint8_t flags = 0;
          int32_t slot = ops_.lookupShapeSlot(
              swiftVm_, afterOc.header.extra, atom, &flags);
          const uint8_t writable = flags & 1u;
          const bool hasLazy = (flags & 2u) != 0;
          if (slot >= 0 && slot <= 0xFFFF && writable != 0) {
            if (afterOc.header.extra == beforeShape) {
              uint32_t sv = CH_SV_EMPTY;
              if (static_cast<uint32_t>(slot) < afterOc.header.aux) {
                std::memcpy(
                    &sv,
                    cage + afterOff + sizeof(ChObjectCell) +
                        static_cast<size_t>(slot) * 4u,
                    4);
              }
              if (sv != CH_SV_EMPTY && !isAccessorSv(cage, sv)) {
                insertPropGet(
                    afterOc.header.extra,
                    atom,
                    static_cast<uint16_t>(slot),
                    writable);
              }
            } else if (
                !hasLazy &&
                (beforeFlags & (CH_FLAG_FROZEN | CH_FLAG_NON_EXTENSIBLE)) ==
                    0 &&
                (beforeProto == 0 || beforeProto == vmState_->objectProto) &&
                beforeEpoch == vmState_->picEpoch &&
                static_cast<uint32_t>(slot) < afterOc.header.aux) {
              uint32_t curObjProtoShape =
                  (beforeProto == vmState_->objectProto &&
                   vmState_->objectProto != 0)
                  ? readCellShape(cage, vmState_->objectProto)
                  : 0u;
              if (curObjProtoShape == beforeObjProtoShape) {
                insertPropTrans(
                    beforeShape,
                    atom,
                    afterOc.header.extra,
                    beforeEpoch,
                    beforeObjProtoShape,
                    static_cast<uint16_t>(slot));
              }
            }
          }
        }
      }
    }
  }

  void setPropertyValue(
      const fjsi::Object& obj,
      const fjsi::PropNameID& name,
      const fjsi::Value& value) override {
    uint64_t objRaw = rawOf(obj);
    uint32_t atom = atomOf(name);

    if (__builtin_expect(canUseInlineFastPath() && ch_is_object(objRaw), 1)) {
      uint32_t off = ch_as_ptr(objRaw);
      uint8_t* cage = vmState_->cageBase;
      ChObjectCell oc;
      std::memcpy(&oc, cage + off, sizeof(oc));
      if (__builtin_expect(oc.header.kind == CH_CELL_OBJECT && (oc.header.flags & (CH_FLAG_FROZEN | CH_FLAG_PROTO_HOLDER)) == 0, 1)) {
        const uint32_t beforeShape = oc.header.extra;
        const size_t cacheIdx = propCacheHash(beforeShape, atom);

        // 1. Existing writable inline data slot hit (shape 0 has no own properties).
        if (beforeShape != 0) {
          if (const PropGetCacheEntry* ce =
                  lookupPropGetAt(cacheIdx, beforeShape, atom)) {
            if (ce->writable != 0 && ce->slot < oc.header.aux) {
              uint32_t oldSv = CH_SV_EMPTY;
              std::memcpy(
                  &oldSv,
                  cage + off + sizeof(ChObjectCell) +
                      static_cast<size_t>(ce->slot) * 4u,
                  4);
              if (!isAccessorSv(cage, oldSv)) {
                uint32_t newSv = 0;
                if (__builtin_expect(tryPackJsiValueToSv(value, newSv), 1)) {
                  std::memcpy(
                      cage + off + sizeof(ChObjectCell) +
                          static_cast<size_t>(ce->slot) * 4u,
                      &newSv,
                      4);
                  if (__builtin_expect(
                          ch_sv_is_ptr(newSv) &&
                              (oc.header.flags & (CH_FLAG_OLD_GEN | CH_FLAG_REMEMBERED)) == CH_FLAG_OLD_GEN,
                          0)) {
                    return writeBarrierSlow(off, newSv);
                  }
                  return;
                }
              }
            }
          }
        }

        // 2. Shape-transition inline add hit (plain extensible object with null or unmodified Object.prototype).
        if ((oc.header.flags & (CH_FLAG_NON_EXTENSIBLE | CH_FLAG_PROTO_HOLDER)) == 0 &&
            (oc.proto == 0 || oc.proto == vmState_->objectProto)) {
          const uint32_t objProtoShape =
              (oc.proto == vmState_->objectProto && vmState_->objectProto != 0)
              ? readCellShape(cage, vmState_->objectProto)
              : 0u;
          if (const PropTransCacheEntry* te = lookupPropTransAt(
                  cacheIdx, beforeShape, atom, vmState_->picEpoch, objProtoShape)) {
            if (te->slot < oc.header.aux) {
              uint32_t newSv = 0;
              if (__builtin_expect(tryPackJsiValueToSv(value, newSv), 1)) {
                std::memcpy(
                    cage + off + sizeof(ChObjectCell) +
                        static_cast<size_t>(te->slot) * 4u,
                    &newSv,
                    4);
                std::memcpy(
                    cage + off + offsetof(ChCellHeader, extra),
                    &te->toShape,
                    4);
                if (__builtin_expect(
                        ch_sv_is_ptr(newSv) &&
                            (oc.header.flags & (CH_FLAG_OLD_GEN | CH_FLAG_REMEMBERED)) == CH_FLAG_OLD_GEN,
                        0)) {
                  return writeBarrierSlow(off, newSv);
                }
                return;
              }
            }
          }
        }
      }
    }

    return setPropertyAtomSlow(obj, objRaw, atom, value);
  }

  void setPropertyValue(
      const fjsi::Object& obj,
      const fjsi::String& name,
      const fjsi::Value& value) override {
    checkStatus(ops_.setPropVal(
        swiftVm_, rawOf(obj), rawOf(name), rawFromValue(value)));
  }

  void setPropertyValue(
      const fjsi::Object& obj,
      const fjsi::Value& name,
      const fjsi::Value& value) override {
    checkStatus(ops_.setPropVal(
        swiftVm_, rawOf(obj), rawFromValue(name), rawFromValue(value)));
  }

  void deleteProperty(
      const fjsi::Object& obj,
      const fjsi::PropNameID& name) override {
    checkStatus(ops_.deletePropAtom(swiftVm_, rawOf(obj), atomOf(name)));
  }

  void deleteProperty(
      const fjsi::Object& obj,
      const fjsi::String& name) override {
    checkStatus(ops_.deletePropVal(swiftVm_, rawOf(obj), rawOf(name)));
  }

  void deleteProperty(
      const fjsi::Object& obj,
      const fjsi::Value& name) override {
    checkStatus(ops_.deletePropVal(swiftVm_, rawOf(obj), rawFromValue(name)));
  }

  // MARK: Object Type Predicates (Direct C++ Cell Header Checks)

  bool isArray(const fjsi::Object& obj) const override {
    uint64_t raw = rawOf(obj);
    if (!ch_is_object(raw)) {
      return false;
    }
    uint32_t off = ch_as_ptr(raw);
    ChCellHeader hdr;
    std::memcpy(&hdr, vmState_->cageBase + off, sizeof(hdr));
    if (hdr.kind == CH_CELL_ARRAY) {
      return true;
    }
    if (hdr.kind == CH_CELL_PROXY) {
      return ops_.isArray(swiftVm_, raw) != 0;
    }
    return false;
  }

  bool isArrayBuffer(const fjsi::Object& obj) const override {
    uint64_t raw = rawOf(obj);
    if (!ch_is_object(raw)) {
      return false;
    }
    uint32_t off = ch_as_ptr(raw);
    ChCellHeader hdr;
    std::memcpy(&hdr, vmState_->cageBase + off, sizeof(hdr));
    return hdr.kind == CH_CELL_ARRAY_BUFFER;
  }

  bool isTypedArray(const fjsi::Object& obj) const override {
    uint64_t raw = rawOf(obj);
    if (!ch_is_object(raw)) {
      return false;
    }
    uint32_t off = ch_as_ptr(raw);
    ChCellHeader hdr;
    std::memcpy(&hdr, vmState_->cageBase + off, sizeof(hdr));
    return hdr.kind == CH_CELL_TYPED_ARRAY;
  }

  bool isUint8Array(const fjsi::Object& obj) const override {
    uint64_t raw = rawOf(obj);
    if (!ch_is_object(raw)) {
      return false;
    }
    uint32_t off = ch_as_ptr(raw);
    ChCellHeader hdr;
    std::memcpy(&hdr, vmState_->cageBase + off, sizeof(hdr));
    return hdr.kind == CH_CELL_TYPED_ARRAY && hdr.aux == CH_TA_UINT8;
  }

  bool isFunction(const fjsi::Object& obj) const override {
    uint64_t raw = rawOf(obj);
    if (ch_is_closure(raw)) {
      return true;
    }
    if (!ch_is_object(raw)) {
      return false;
    }
    uint32_t off = ch_as_ptr(raw);
    ChCellHeader hdr;
    std::memcpy(&hdr, vmState_->cageBase + off, sizeof(hdr));
    if (hdr.kind == CH_CELL_NATIVE_FN) {
      return true;
    }
    if (hdr.kind == CH_CELL_PROXY) {
      return ops_.isFunction(swiftVm_, raw) != 0;
    }
    return false;
  }

  bool isHostObject(const fjsi::Object& obj) const override {
    uint64_t raw = rawOf(obj);
    if (!ch_is_object(raw)) {
      return false;
    }
    uint32_t off = ch_as_ptr(raw);
    ChCellHeader hdr;
    std::memcpy(&hdr, vmState_->cageBase + off, sizeof(hdr));
    return hdr.kind == CH_CELL_JSI_HOST_OBJ;
  }

  bool isHostFunction(const fjsi::Function& fn) const override {
    uint64_t raw = rawOf(fn);
    if (!ch_is_object(raw)) {
      return false;
    }
    uint32_t off = ch_as_ptr(raw);
    ChCellHeader hdr;
    std::memcpy(&hdr, vmState_->cageBase + off, sizeof(hdr));
    return hdr.kind == CH_CELL_NATIVE_FN &&
        (hdr.flags & CH_FLAG_JSI_HOST_FN) != 0 &&
        hdr.aux == CH_JSI_FN_AUX_HOST_FN;
  }

  fjsi::Array getPropertyNames(const fjsi::Object& obj) override {
    uint64_t objRaw = rawOf(obj);
    if (canUseInlineFastPath() && ch_is_object(objRaw)) {
      uint32_t off = ch_as_ptr(objRaw);
      uint8_t* cage = vmState_->cageBase;
      ChObjectCell oc;
      std::memcpy(&oc, cage + off, sizeof(oc));
      if (oc.header.kind == CH_CELL_OBJECT && !CH_SHAPE_IS_DICT(oc.header.extra) &&
          (oc.proto == 0 || oc.proto == vmState_->objectProto)) {
        bool protoEmpty = true;
        if (oc.proto != 0) {
          uint32_t opShape = readCellShape(cage, vmState_->objectProto);
          // shapeKeysCache_ does not hold dictionary shape ids.
          const auto* opEntry = !CH_SHAPE_IS_DICT(opShape) ? getShapeKeysEntry(opShape) : nullptr;
          protoEmpty = opEntry != nullptr && !opEntry->uncacheable && opEntry->atoms.empty();
        }
        const auto* objEntry = protoEmpty ? getShapeKeysEntry(oc.header.extra) : nullptr;
        if (objEntry != nullptr && !objEntry->uncacheable) {
          const std::vector<uint32_t>& keys = objEntry->atoms;
          size_t count = keys.size();
          if (count <= 256) {
            // Ensure all atom cache entries are populated before bumping nursery
            const AtomCacheEntry* atomEntries[256];
            for (size_t i = 0; i < count; ++i) {
              atomEntries[i] = &getAtomCacheEntry(keys[i]);
            }
            uint32_t savedNursery = vmState_->nurseryPtr;
            uint32_t cap = (count == 0) ? 4u : static_cast<uint32_t>(count);
            uint32_t stSz =
                static_cast<uint32_t>((sizeof(ChSmallValueArrayCell) +
                                       static_cast<size_t>(cap) * 4u + 7u) &
                                      ~size_t{7});
            uint32_t arrSz = static_cast<uint32_t>(sizeof(ChArrayCell));
            uint32_t curPtr = vmState_->nurseryPtr;
            if (static_cast<uint64_t>(curPtr) + stSz + arrSz <=
                vmState_->nurseryEnd) {
              uint32_t stOff = curPtr;
              uint32_t arrOff = curPtr + stSz;
              curPtr += stSz + arrSz;

              uint8_t aFlags = vmState_->allocFlags;
              ChSmallValueArrayCell sa = {
                  {CH_CELL_SV_ARRAY, aFlags, 0, cap},
                  static_cast<uint32_t>(count),
                  0};
              std::memcpy(cage + stOff, &sa, sizeof(sa));

              bool ok = true;
              for (size_t i = 0; i < count; ++i) {
                const AtomCacheEntry& ae = *atomEntries[i];
                size_t len = ae.u8.size();
                if (len > 4096) {
                  ok = false;
                  break;
                }
                uint32_t strSz = static_cast<uint32_t>(
                    (sizeof(ChStringInlineCell) + len + 7u) & ~size_t{7});
                if (static_cast<uint64_t>(curPtr) + strSz >
                    vmState_->nurseryEnd) {
                  ok = false;
                  break;
                }
                uint32_t strOff = curPtr;
                curPtr += strSz;
                ChStringInlineCell sc;
                sc.header.kind = CH_CELL_STRING_INLINE;
                sc.header.flags = static_cast<uint8_t>((ae.isAscii ? CH_FLAG_ASCII : 0) | aFlags);
                sc.header.aux = 0;
                sc.header.extra = static_cast<uint32_t>(len);
                sc.hash = 0;
                sc.pad = 0;
                std::memcpy(cage + strOff, &sc, sizeof(sc));
                if (len > 0) {
                  std::memcpy(
                      cage + strOff + sizeof(ChStringInlineCell),
                      ae.u8.data(),
                      len);
                }
                uint32_t strSv = strOff | CH_STAG_STRING;
                std::memcpy(
                    cage + stOff + sizeof(ChSmallValueArrayCell) + i * 4u,
                    &strSv,
                    4);
              }
              if (ok) {
                ChArrayCell ac = {
                    {CH_CELL_ARRAY,
                     aFlags,
                     CH_ELEM_PACKED_SV,
                     static_cast<uint32_t>(count)},
                    stOff,
                    vmState_->arrayProto};
                std::memcpy(cage + arrOff, &ac, sizeof(ac));
                vmState_->nurseryPtr = curPtr;
                return make<fjsi::Array>(pool_->allocValue(
                    CH_PTAG_OBJECT | static_cast<uint64_t>(arrOff)));
              }
            }
            vmState_->nurseryPtr = savedNursery;
          }
        }
      }
    }
    uint64_t outArr = CH_ETAG_UNDEFINED;
    checkStatus(ops_.getPropertyNames(swiftVm_, objRaw, &outArr));
    return make<fjsi::Array>(pool_->allocValue(outArr));
  }

  // MARK: WeakObject

  fjsi::WeakObject createWeakObject(const fjsi::Object& obj) override {
    uint64_t packed = ops_.allocWeakObject(swiftVm_, rawOf(obj));
    return make<fjsi::WeakObject>(pool_->allocWeakObject(packed));
  }

  fjsi::Value lockWeakObject(const fjsi::WeakObject& wo) override {
    uint64_t raw = ops_.lockWeakObject(swiftVm_, rawOf(wo));
    return valueFromRaw(raw);
  }

  // MARK: Arrays, ArrayBuffers, TypedArrays

  CH_NOINLINE fjsi::Array createArraySlow(size_t length) {
    uint64_t outArr = CH_ETAG_UNDEFINED;
    checkStatus(ops_.allocArray(swiftVm_, length, &outArr));
    return make<fjsi::Array>(pool_->allocValue(outArr));
  }

  fjsi::Array createArray(size_t length) override {
    if (__builtin_expect(canUseInlineFastPath() && length <= 1024, 1)) {
      uint32_t cap = (length == 0) ? 16u : static_cast<uint32_t>(length);
      uint32_t stSz =
          static_cast<uint32_t>((sizeof(ChSmallValueArrayCell) +
                                 static_cast<size_t>(cap) * 4u + 7u) &
                                ~size_t{7});
      uint32_t arrSz = static_cast<uint32_t>(sizeof(ChArrayCell));
      uint32_t ptr = vmState_->nurseryPtr;
      if (__builtin_expect(
              static_cast<uint64_t>(ptr) + arrSz + stSz <= vmState_->nurseryEnd, 1)) {
        vmState_->nurseryPtr = ptr + arrSz + stSz;
        // Place ChSmallValueArrayCell last so sequential push() calls can grow it in-place.
        uint32_t arrOff = ptr;
        uint32_t stOff = ptr + arrSz;
        uint8_t* cage = vmState_->cageBase;
        uint8_t aFlags = vmState_->allocFlags;

        ChArrayCell ac = {
            {CH_CELL_ARRAY, aFlags, CH_ELEM_PACKED_SV, static_cast<uint32_t>(length)},
            stOff,
            vmState_->arrayProto};
        std::memcpy(cage + arrOff, &ac, sizeof(ac));
        ChSmallValueArrayCell sa = {
            {CH_CELL_SV_ARRAY, aFlags, 0, cap}, static_cast<uint32_t>(length), 0};
        std::memcpy(cage + stOff, &sa, sizeof(sa));
        if (length > 0) {
          uint64_t undef2 =
              (static_cast<uint64_t>(CH_SV_UNDEFINED) << 32) | CH_SV_UNDEFINED;
          uint8_t* dst = cage + stOff + sizeof(ChSmallValueArrayCell);
          size_t i = 0;
          for (; i + 2 <= length; i += 2) {
            std::memcpy(dst + i * 4u, &undef2, 8);
          }
          if (i < length) {
            uint32_t undefSv = CH_SV_UNDEFINED;
            std::memcpy(dst + i * 4u, &undefSv, 4);
          }
        }
        return make<fjsi::Array>(
            pool_->allocValue(CH_PTAG_OBJECT | static_cast<uint64_t>(arrOff)));
      }
    }
    return createArraySlow(length);
  }

  fjsi::ArrayBuffer createArrayBuffer(
      std::shared_ptr<fjsi::MutableBuffer> buffer) override {
    if (!buffer) {
      throw fjsi::JSINativeException(
          "createArrayBuffer received null MutableBuffer");
    }
    uint8_t* ptr = buffer->data();
    size_t len = buffer->size();
    auto* box = new MutableBufferBox{std::move(buffer)};
    uint64_t outAb = CH_ETAG_UNDEFINED;
    int32_t st = ops_.allocExternalArrayBuffer(
        swiftVm_, ptr, len, box, &mutableBufferDeallocTrampoline, &outAb);
    if (st != CH_DISPATCH_OK) {
      delete box;
      checkStatus(st);
    }
    return make<fjsi::ArrayBuffer>(pool_->allocValue(outAb));
  }

  std::shared_ptr<fjsi::MutableBuffer> tryGetMutableBuffer(
      const fjsi::ArrayBuffer& arrayBuffer) override {
    void* owner = ops_.tryGetExternalBufferOwner(swiftVm_, rawOf(arrayBuffer));
    if (!owner) {
      return nullptr;
    }
    return static_cast<MutableBufferBox*>(owner)->buffer;
  }

  size_t size(const fjsi::Array& arr) override {
    uint64_t raw = rawOf(arr);
    if (ch_is_object(raw)) {
      uint32_t off = ch_as_ptr(raw);
      ChCellHeader hdr;
      std::memcpy(&hdr, vmState_->cageBase + off, sizeof(hdr));
      if (hdr.kind == CH_CELL_ARRAY) {
        return hdr.extra;
      }
    }
    size_t outLen = 0;
    checkStatus(ops_.arraySize(swiftVm_, raw, &outLen));
    return outLen;
  }

  size_t size(const fjsi::ArrayBuffer& ab) override {
    uint64_t raw = rawOf(ab);
    if (!ch_is_object(raw)) {
      return 0;
    }
    uint32_t off = ch_as_ptr(raw);
    ChArrayBufferCell cell;
    std::memcpy(&cell, vmState_->cageBase + off, sizeof(cell));
    if (cell.header.kind != CH_CELL_ARRAY_BUFFER ||
        (cell.header.flags & CH_FLAG_DETACHED) != 0) {
      return 0;
    }
    return cell.header.extra;
  }

  uint8_t* data(const fjsi::ArrayBuffer& ab) override {
    uint64_t raw = rawOf(ab);
    if (!ch_is_object(raw)) {
      return nullptr;
    }
    uint32_t off = ch_as_ptr(raw);
    ChArrayBufferCell cell;
    std::memcpy(&cell, vmState_->cageBase + off, sizeof(cell));
    if (cell.header.kind != CH_CELL_ARRAY_BUFFER ||
        (cell.header.flags & CH_FLAG_DETACHED) != 0) {
      return nullptr;
    }
    return cell.data;
  }

  bool detached(const fjsi::ArrayBuffer& ab) override {
    uint64_t raw = rawOf(ab);
    if (!ch_is_object(raw)) {
      return false;
    }
    uint32_t off = ch_as_ptr(raw);
    ChCellHeader hdr;
    std::memcpy(&hdr, vmState_->cageBase + off, sizeof(hdr));
    return hdr.kind == CH_CELL_ARRAY_BUFFER &&
        (hdr.flags & CH_FLAG_DETACHED) != 0;
  }

  CH_NOINLINE fjsi::Value getValueAtIndexSlow(uint64_t arrRaw, size_t i) {
    uint64_t outRaw = CH_ETAG_UNDEFINED;
    checkStatus(ops_.arrayGetIndex(swiftVm_, arrRaw, i, &outRaw));
    return valueFromRaw(outRaw);
  }

  fjsi::Value getValueAtIndex(const fjsi::Array& arr, size_t i) override {
    uint64_t arrRaw = rawOf(arr);
    if (__builtin_expect(canUseInlineFastPath() && ch_is_object(arrRaw) && i < 2147483647u, 1)) {
      uint32_t off = ch_as_ptr(arrRaw);
      const uint8_t* cage = vmState_->cageBase;
      ChArrayCell ac;
      std::memcpy(&ac, cage + off, sizeof(ac));
      uint32_t idx = static_cast<uint32_t>(i);
      if (__builtin_expect(
              ac.header.kind == CH_CELL_ARRAY &&
                  (ac.header.flags & CH_FLAG_ARRAY_HAS_PROPS) == 0 &&
                  idx < ac.header.extra && ac.storage != 0,
              1)) {
        if (ac.header.aux == CH_ELEM_PACKED_DOUBLE) {
          uint32_t dlen = 0;
          std::memcpy(&dlen, cage + ac.storage + offsetof(ChDoubleArrayCell, len), 4);
          if (idx < dlen) {
            double d = 0.0;
            std::memcpy(&d, cage + ac.storage + sizeof(ChDoubleArrayCell) + static_cast<size_t>(idx) * 8u, 8);
            return fjsi::Value(d);
          }
        } else {
          uint32_t slen = 0;
          std::memcpy(&slen, cage + ac.storage + offsetof(ChSmallValueArrayCell, len), 4);
          if (__builtin_expect(idx < slen, 1)) {
            uint32_t sv = CH_SV_EMPTY;
            std::memcpy(&sv, cage + ac.storage + sizeof(ChSmallValueArrayCell) + static_cast<size_t>(idx) * 4u, 4);
            if (__builtin_expect(sv != CH_SV_EMPTY, 1)) {
              const uint32_t tag = sv & CH_STAG_MASK;
              if (tag == CH_STAG_OBJECT) {
                return fjsi::Value(make<fjsi::Object>(
                    pool_->allocValue(CH_PTAG_OBJECT | static_cast<uint64_t>(sv & ~7u))));
              }
              if (tag == CH_STAG_SMI) {
                return fjsi::Value(static_cast<double>(static_cast<int32_t>(sv) >> 3));
              }
              if (tag == CH_STAG_STRING) {
                return fjsi::Value(make<fjsi::String>(
                    pool_->allocValue(CH_PTAG_STRING | static_cast<uint64_t>(sv & ~7u))));
              }
              if (tag == CH_STAG_BOXED_DOUBLE) {
                double d = 0.0;
                std::memcpy(&d, cage + (sv & ~7u) + 8u, 8);
                return fjsi::Value(d);
              }
              return valueFromRaw(ch_unpack_sv(cage, sv));
            }
          }
        }
      }
    }
    return getValueAtIndexSlow(arrRaw, i);
  }

  CH_NOINLINE void setValueAtIndexSlow(
      uint64_t arrRaw,
      size_t i,
      const fjsi::Value& value) {
    uint64_t valRaw = rawFromValue(value);
    checkStatus(ops_.arraySetIndex(swiftVm_, arrRaw, i, valRaw));
  }

  void setValueAtIndexImpl(
      const fjsi::Array& arr,
      size_t i,
      const fjsi::Value& value) override {
    uint64_t arrRaw = rawOf(arr);
    if (__builtin_expect(canUseInlineFastPath() && ch_is_object(arrRaw) && i < 2147483647u, 1)) {
      uint32_t off = ch_as_ptr(arrRaw);
      uint8_t* cage = vmState_->cageBase;
      ChArrayCell ac;
      std::memcpy(&ac, cage + off, sizeof(ac));
      uint32_t idx = static_cast<uint32_t>(i);
      if (__builtin_expect(
              ac.header.kind == CH_CELL_ARRAY &&
                  (ac.header.flags & (CH_FLAG_ARRAY_HAS_PROPS | CH_FLAG_FROZEN)) == 0 &&
                  idx < ac.header.extra && ac.storage != 0,
              1)) {
        if (ac.header.aux == CH_ELEM_PACKED_DOUBLE) {
          if (value.isNumber()) {
            uint32_t dlen = 0;
            std::memcpy(
                &dlen,
                cage + ac.storage + offsetof(ChDoubleArrayCell, len),
                4);
            if (idx < dlen) {
              double d = value.getNumber();
              std::memcpy(
                  cage + ac.storage + sizeof(ChDoubleArrayCell) +
                      static_cast<size_t>(idx) * 8u,
                  &d,
                  8);
              return;
            }
          }
        } else {
          ChSmallValueArrayCell sa;
          std::memcpy(&sa, cage + ac.storage, sizeof(sa));
          if (__builtin_expect(idx < sa.len, 1)) {
            uint32_t curSv = CH_SV_EMPTY;
            std::memcpy(
                &curSv,
                cage + ac.storage + sizeof(ChSmallValueArrayCell) +
                    static_cast<size_t>(idx) * 4u,
                4);
            if (__builtin_expect(curSv != CH_SV_EMPTY, 1)) {
              bool deferDoublePromo = false;
              if (__builtin_expect(
                      (ac.header.flags & CH_FLAG_ARRAY_NO_DOUBLE_PROMO) == 0 &&
                          sa.len == ac.header.extra && sa.len >= 8u &&
                          value.isNumber(),
                      0)) {
                double d = value.getNumber();
                int32_t di = static_cast<int32_t>(d);
                if (!(d >= -268435456.0 && d <= 268435455.0 &&
                      static_cast<double>(di) == d &&
                      !(d == 0.0 && std::signbit(d)))) {
                  deferDoublePromo = true;
                }
              }
              if (__builtin_expect(!deferDoublePromo, 1)) {
                uint32_t sv = 0;
                if (__builtin_expect(tryPackJsiValueToSv(value, sv), 1)) {
                  std::memcpy(
                      cage + ac.storage + sizeof(ChSmallValueArrayCell) +
                          static_cast<size_t>(idx) * 4u,
                      &sv,
                      4);
                  if (__builtin_expect(
                          ch_sv_is_ptr(sv) &&
                              (sa.header.flags & (CH_FLAG_OLD_GEN | CH_FLAG_REMEMBERED)) == CH_FLAG_OLD_GEN,
                          0)) {
                    return writeBarrierSlow(ac.storage, sv);
                  }
                  return;
                }
              }
            }
          }
        }
      }
    }
    return setValueAtIndexSlow(arrRaw, i, value);
  }

  size_t push(
      const fjsi::Array& arr,
      const fjsi::Value* elements,
      size_t count) override {
    uint64_t arrRaw = rawOf(arr);
    if (canUseInlineFastPath() && count > 0 && count <= 512 &&
        ch_is_object(arrRaw)) {
      uint32_t arrOff = ch_as_ptr(arrRaw);
      uint8_t* cage = vmState_->cageBase;
      ChArrayCell ac;
      std::memcpy(&ac, cage + arrOff, sizeof(ac));
      if (ac.header.kind == CH_CELL_ARRAY &&
          (ac.header.flags & (CH_FLAG_ARRAY_HAS_PROPS | CH_FLAG_FROZEN)) == 0 &&
          ac.storage != 0) {
        uint32_t curLen = ac.header.extra;
        uint64_t newLen64 = static_cast<uint64_t>(curLen) + count;
        if (newLen64 <= CH_ARRAY_DENSE_LIMIT) {
          uint32_t newLen = static_cast<uint32_t>(newLen64);
          uint32_t stOff = ac.storage;

          // Upgrade an empty PACKED_SV array to PACKED_DOUBLE when pushing floating-point doubles,
          // avoiding per-element CH_CELL_BOXED_DOUBLE allocations.
          if (ac.header.aux == CH_ELEM_PACKED_SV && curLen == 0 &&
              elements[0].isNumber()) {
            double d0 = elements[0].getNumber();
            int32_t i0 = static_cast<int32_t>(d0);
            bool isSmi0 = (d0 >= -268435456.0 && d0 <= 268435455.0 &&
                           static_cast<double>(i0) == d0 &&
                           !(d0 == 0.0 && std::signbit(d0)));
            if (!isSmi0) {
              bool allNumbers = true;
              for (size_t i = 1; i < count; ++i) {
                if (!elements[i].isNumber()) {
                  allNumbers = false;
                  break;
                }
              }
              if (allNumbers) {
                uint32_t newCap = newLen < 16u ? 16u : newLen;
                uint32_t daSz = static_cast<uint32_t>(
                    (sizeof(ChDoubleArrayCell) +
                     static_cast<size_t>(newCap) * 8u + 7u) &
                    ~size_t{7});
                uint32_t ptr = vmState_->nurseryPtr;
                if (static_cast<uint64_t>(ptr) + daSz <= vmState_->nurseryEnd) {
                  vmState_->nurseryPtr = ptr + daSz;
                  ChDoubleArrayCell newDa = {
                      {CH_CELL_DOUBLE_ARRAY, vmState_->allocFlags, 0, newCap}, newLen, 0};
                  std::memcpy(cage + ptr, &newDa, sizeof(newDa));
                  uint8_t* dst = cage + ptr + sizeof(ChDoubleArrayCell);
                  for (size_t i = 0; i < count; ++i) {
                    double dv = elements[i].getNumber();
                    std::memcpy(dst + i * 8u, &dv, 8);
                  }
                  ac.header.aux = CH_ELEM_PACKED_DOUBLE;
                  ac.header.extra = newLen;
                  ac.storage = ptr;
                  std::memcpy(cage + arrOff, &ac, sizeof(ac));
                  if ((ac.header.flags &
                       (CH_FLAG_OLD_GEN | CH_FLAG_REMEMBERED)) ==
                      CH_FLAG_OLD_GEN) {
                    vmState_->ops.writeBarrier(
                        vmState_, arrOff, ptr | CH_STAG_OBJECT);
                  }
                  return static_cast<size_t>(newLen);
                }
              }
            }
          }

          if (ac.header.aux == CH_ELEM_PACKED_DOUBLE) {
            ChDoubleArrayCell da;
            std::memcpy(&da, cage + stOff, sizeof(da));
            if (da.header.kind == CH_CELL_DOUBLE_ARRAY && da.len == curLen) {
              bool allNumbers = true;
              for (size_t i = 0; i < count; ++i) {
                if (!elements[i].isNumber()) {
                  allNumbers = false;
                  break;
                }
              }
              if (allNumbers) {
                bool needGrow = newLen > da.header.extra;
                uint32_t dstStOff = stOff;
                bool ok = true;
                bool grewInPlace = false;
                if (needGrow) {
                  uint32_t newCap = da.header.extra * 2u;
                  if (newCap < newLen) newCap = newLen;
                  if (newCap < 16u) newCap = 16u;
                  uint32_t oldSz = static_cast<uint32_t>(
                      (sizeof(ChDoubleArrayCell) +
                       static_cast<size_t>(da.header.extra) * 8u + 7u) &
                      ~size_t{7});
                  uint32_t newSz = static_cast<uint32_t>(
                      (sizeof(ChDoubleArrayCell) +
                       static_cast<size_t>(newCap) * 8u + 7u) &
                      ~size_t{7});
                  if ((da.header.flags & CH_FLAG_OLD_GEN) == 0 &&
                      stOff + oldSz == vmState_->nurseryPtr &&
                      static_cast<uint64_t>(stOff) + newSz <=
                          vmState_->nurseryEnd) {
                    vmState_->nurseryPtr = stOff + newSz;
                    da.header.extra = newCap;
                    std::memcpy(
                        cage + stOff + offsetof(ChCellHeader, extra),
                        &newCap,
                        4);
                    grewInPlace = true;
                  } else if (
                      static_cast<uint64_t>(vmState_->nurseryPtr) + newSz <=
                      vmState_->nurseryEnd) {
                    dstStOff = vmState_->nurseryPtr;
                    vmState_->nurseryPtr = dstStOff + newSz;
                    ChDoubleArrayCell newDa = {
                        {CH_CELL_DOUBLE_ARRAY, vmState_->allocFlags, 0, newCap}, newLen, 0};
                    std::memcpy(cage + dstStOff, &newDa, sizeof(newDa));
                    if (curLen > 0) {
                      std::memcpy(
                          cage + dstStOff + sizeof(ChDoubleArrayCell),
                          cage + stOff + sizeof(ChDoubleArrayCell),
                          static_cast<size_t>(curLen) * 8u);
                    }
                  } else {
                    ok = false;
                  }
                }
                if (ok) {
                  uint8_t* dst = cage + dstStOff + sizeof(ChDoubleArrayCell) +
                      static_cast<size_t>(curLen) * 8u;
                  for (size_t i = 0; i < count; ++i) {
                    double dv = elements[i].getNumber();
                    std::memcpy(dst + i * 8u, &dv, 8);
                  }
                  std::memcpy(
                      cage + dstStOff + offsetof(ChDoubleArrayCell, len),
                      &newLen,
                      4);
                  ac.header.extra = newLen;
                  if (needGrow && !grewInPlace) {
                    ac.storage = dstStOff;
                    std::memcpy(cage + arrOff, &ac, sizeof(ac));
                    if ((ac.header.flags &
                         (CH_FLAG_OLD_GEN | CH_FLAG_REMEMBERED)) ==
                        CH_FLAG_OLD_GEN) {
                      vmState_->ops.writeBarrier(
                          vmState_, arrOff, dstStOff | CH_STAG_OBJECT);
                    }
                  } else {
                    std::memcpy(
                        cage + arrOff + offsetof(ChCellHeader, extra),
                        &newLen,
                        4);
                  }
                  return static_cast<size_t>(newLen);
                }
              }
            }
          } else if (ac.header.aux == CH_ELEM_PACKED_SV) {
            ChSmallValueArrayCell sa;
            std::memcpy(&sa, cage + stOff, sizeof(sa));
            if (sa.header.kind == CH_CELL_SV_ARRAY && sa.len == curLen) {
              uint32_t savedNursery = vmState_->nurseryPtr;
              uint32_t oldCap = sa.header.extra;
              bool needGrow = newLen > oldCap;
              bool ok = true;
              bool grewInPlace = false;
              uint32_t dstStOff = stOff;
              uint8_t dstStFlags = sa.header.flags;

              if (needGrow) {
                uint32_t newCap = oldCap * 2u;
                if (newCap < newLen) newCap = newLen;
                if (newCap < 16u) newCap = 16u;
                uint32_t oldStSz = static_cast<uint32_t>(
                    (sizeof(ChSmallValueArrayCell) +
                     static_cast<size_t>(oldCap) * 4u + 7u) &
                    ~size_t{7});
                uint32_t newStSz = static_cast<uint32_t>(
                    (sizeof(ChSmallValueArrayCell) +
                     static_cast<size_t>(newCap) * 4u + 7u) &
                    ~size_t{7});
                if ((sa.header.flags & CH_FLAG_OLD_GEN) == 0 &&
                    stOff + oldStSz == vmState_->nurseryPtr &&
                    static_cast<uint64_t>(stOff) + newStSz <=
                        vmState_->nurseryEnd) {
                  vmState_->nurseryPtr = stOff + newStSz;
                  grewInPlace = true;
                  std::memcpy(
                      cage + stOff + offsetof(ChCellHeader, extra),
                      &newCap,
                      4);
                } else if (
                    static_cast<uint64_t>(vmState_->nurseryPtr) + newStSz <=
                    vmState_->nurseryEnd) {
                  dstStOff = vmState_->nurseryPtr;
                  vmState_->nurseryPtr = dstStOff + newStSz;
                  dstStFlags = vmState_->allocFlags;
                  ChSmallValueArrayCell newSa = {
                      {CH_CELL_SV_ARRAY, dstStFlags, 0, newCap}, curLen, 0};
                  std::memcpy(cage + dstStOff, &newSa, sizeof(newSa));
                  if (curLen > 0) {
                    std::memcpy(
                        cage + dstStOff + sizeof(ChSmallValueArrayCell),
                        cage + stOff + sizeof(ChSmallValueArrayCell),
                        static_cast<size_t>(curLen) * 4u);
                  }
                } else {
                  ok = false;
                }
              }

              if (ok) {
                uint8_t* dstSlots = cage + dstStOff +
                    sizeof(ChSmallValueArrayCell) +
                    static_cast<size_t>(curLen) * 4u;
                uint32_t nurseryPtrSv = 0;
                const bool needWbCheck =
                    (dstStFlags & (CH_FLAG_OLD_GEN | CH_FLAG_REMEMBERED)) ==
                    CH_FLAG_OLD_GEN;
                for (size_t i = 0; i < count; ++i) {
                  uint32_t sv = 0;
                  if (!tryPackJsiValueToSv(elements[i], sv)) {
                    ok = false;
                    break;
                  }
                  std::memcpy(dstSlots + i * 4u, &sv, 4);
                  if (needWbCheck && nurseryPtrSv == 0 && ch_sv_is_ptr(sv)) {
                    uint32_t p = sv & ~7u;
                    if (p != 0 && p < vmState_->barrierLimit) {
                      nurseryPtrSv = sv;
                    }
                  }
                }
                if (ok) {
                  std::memcpy(
                      cage + dstStOff + offsetof(ChSmallValueArrayCell, len),
                      &newLen,
                      4);
                  ac.header.extra = newLen;
                  if (needGrow && !grewInPlace) {
                    ac.storage = dstStOff;
                    std::memcpy(cage + arrOff, &ac, sizeof(ac));
                    if ((ac.header.flags &
                         (CH_FLAG_OLD_GEN | CH_FLAG_REMEMBERED)) ==
                        CH_FLAG_OLD_GEN) {
                      vmState_->ops.writeBarrier(
                          vmState_, arrOff, dstStOff | CH_STAG_OBJECT);
                    }
                  } else {
                    std::memcpy(
                        cage + arrOff + offsetof(ChCellHeader, extra),
                        &newLen,
                        4);
                    if (nurseryPtrSv != 0) {
                      vmState_->ops.writeBarrier(
                          vmState_, dstStOff, nurseryPtrSv);
                    }
                  }
                  return static_cast<size_t>(newLen);
                }
              }
              // Roll back speculative nursery bumps & in-place cap change on exhaustion
              if (grewInPlace) {
                std::memcpy(
                    cage + stOff + offsetof(ChCellHeader, extra), &oldCap, 4);
              }
              vmState_->nurseryPtr = savedNursery;
            }
          }
        }
      }
    }

    uint64_t stackRaw[128];
    std::vector<uint64_t> heapRaw;
    const uint64_t* rawPtr = nullptr;
    if (count <= 128) {
      for (size_t i = 0; i < count; ++i) {
        stackRaw[i] = rawFromValue(elements[i]);
      }
      rawPtr = stackRaw;
    } else {
      heapRaw.resize(count);
      for (size_t i = 0; i < count; ++i) {
        heapRaw[i] = rawFromValue(elements[i]);
      }
      rawPtr = heapRaw.data();
    }
    size_t newLen = 0;
    checkStatus(ops_.arrayPushMany(swiftVm_, arrRaw, rawPtr, count, &newLen));
    return newLen;
  }

  fjsi::ArrayBuffer buffer(const fjsi::TypedArray& typedArray) override {
    uint64_t raw = rawOf(typedArray);
    if (!ch_is_object(raw)) {
      throw fjsi::JSINativeException("Object is not a TypedArray");
    }
    uint32_t off = ch_as_ptr(raw);
    ChTypedArrayCell ta;
    std::memcpy(&ta, vmState_->cageBase + off, sizeof(ta));
    if (ta.header.kind != CH_CELL_TYPED_ARRAY || ta.buffer == 0) {
      throw fjsi::JSINativeException("TypedArray has no ArrayBuffer");
    }
    return make<fjsi::ArrayBuffer>(
        pool_->allocValue(CH_PTAG_OBJECT | static_cast<uint64_t>(ta.buffer)));
  }

  size_t byteOffset(const fjsi::TypedArray& typedArray) override {
    uint64_t raw = rawOf(typedArray);
    if (!ch_is_object(raw)) {
      return 0;
    }
    uint32_t off = ch_as_ptr(raw);
    ChTypedArrayCell ta;
    std::memcpy(&ta, vmState_->cageBase + off, sizeof(ta));
    if (ta.header.kind != CH_CELL_TYPED_ARRAY) {
      return 0;
    }
    if (ta.buffer != 0) {
      ChCellHeader abHdr;
      std::memcpy(&abHdr, vmState_->cageBase + ta.buffer, sizeof(abHdr));
      if ((abHdr.flags & CH_FLAG_DETACHED) != 0) {
        return 0;
      }
    }
    return ta.byteOffset;
  }

  size_t byteLength(const fjsi::TypedArray& typedArray) override {
    uint64_t raw = rawOf(typedArray);
    if (!ch_is_object(raw)) {
      return 0;
    }
    uint32_t off = ch_as_ptr(raw);
    ChTypedArrayCell ta;
    std::memcpy(&ta, vmState_->cageBase + off, sizeof(ta));
    if (ta.header.kind != CH_CELL_TYPED_ARRAY) {
      return 0;
    }
    if (ta.buffer != 0) {
      ChCellHeader abHdr;
      std::memcpy(&abHdr, vmState_->cageBase + ta.buffer, sizeof(abHdr));
      if ((abHdr.flags & CH_FLAG_DETACHED) != 0) {
        return 0;
      }
    }
    return static_cast<size_t>(ta.header.extra) *
        static_cast<size_t>(ch_typed_array_elem_size(ta.header.aux));
  }

  size_t length(const fjsi::TypedArray& typedArray) override {
    uint64_t raw = rawOf(typedArray);
    if (!ch_is_object(raw)) {
      return 0;
    }
    uint32_t off = ch_as_ptr(raw);
    ChTypedArrayCell ta;
    std::memcpy(&ta, vmState_->cageBase + off, sizeof(ta));
    if (ta.header.kind != CH_CELL_TYPED_ARRAY) {
      return 0;
    }
    if (ta.buffer != 0) {
      ChCellHeader abHdr;
      std::memcpy(&abHdr, vmState_->cageBase + ta.buffer, sizeof(abHdr));
      if ((abHdr.flags & CH_FLAG_DETACHED) != 0) {
        return 0;
      }
    }
    return ta.header.extra;
  }

  fjsi::Uint8Array createUint8Array(size_t length) override {
    if (typedArraysReady_ && canUseInlineFastPath() && length <= 256) {
      uint32_t abSz = static_cast<uint32_t>(
          (sizeof(ChArrayBufferCell) + length + 7u) & ~size_t{7});
      uint32_t taSz = static_cast<uint32_t>(sizeof(ChTypedArrayCell));
      uint32_t ptr = vmState_->nurseryPtr;
      if (static_cast<uint64_t>(ptr) + abSz + taSz <= vmState_->nurseryEnd) {
        vmState_->nurseryPtr = ptr + abSz + taSz;
        uint32_t abOff = ptr;
        uint32_t taOff = ptr + abSz;
        uint8_t* cage = vmState_->cageBase;
        uint8_t* inlineData = cage + abOff + sizeof(ChArrayBufferCell);
        if (length > 0) {
          std::memset(inlineData, 0, length);
        }
        ChArrayBufferCell ab;
        ab.header.kind = CH_CELL_ARRAY_BUFFER;
        ab.header.flags = vmState_->allocFlags;
        ab.header.aux = static_cast<uint16_t>(CH_AB_AUX_INLINE);
        ab.header.extra = static_cast<uint32_t>(length);
        ab.externalId = 0;
        ab.pad = static_cast<uint32_t>(length);
        ab.data = inlineData;
        std::memcpy(cage + abOff, &ab, sizeof(ab));
        ChTypedArrayCell ta;
        ta.header.kind = CH_CELL_TYPED_ARRAY;
        ta.header.flags = vmState_->allocFlags;
        ta.header.aux = static_cast<uint16_t>(CH_TA_UINT8);
        ta.header.extra = static_cast<uint32_t>(length);
        ta.buffer = abOff;
        ta.byteOffset = 0;
        std::memcpy(cage + taOff, &ta, sizeof(ta));
        return make<fjsi::Uint8Array>(
            pool_->allocValue(CH_PTAG_OBJECT | static_cast<uint64_t>(taOff)));
      }
    }
    uint64_t outTa = CH_ETAG_UNDEFINED;
    checkStatus(ops_.allocUint8Array(swiftVm_, length, &outTa));
    typedArraysReady_ = true;
    return make<fjsi::Uint8Array>(pool_->allocValue(outTa));
  }

  fjsi::Uint8Array createUint8Array(
      const fjsi::ArrayBuffer& buffer,
      size_t offset,
      size_t length) override {
    uint64_t outTa = CH_ETAG_UNDEFINED;
    checkStatus(ops_.allocUint8ArrayFromBuffer(
        swiftVm_, rawOf(buffer), offset, length, &outTa));
    typedArraysReady_ = true;
    return make<fjsi::Uint8Array>(pool_->allocValue(outTa));
  }

  // MARK: Functions & HostFunction

  fjsi::Function createFunctionFromHostFunction(
      const fjsi::PropNameID& name,
      unsigned int paramCount,
      fjsi::HostFunctionType func) override {
    auto* box = new HostFunctionBox{this, std::move(func)};
    uint64_t outFn = CH_ETAG_UNDEFINED;
    int32_t st = ops_.allocHostFunction(
        swiftVm_,
        atomOf(name),
        paramCount,
        box,
        &hostFunctionCallTrampoline,
        &hostFunctionReleaseTrampoline,
        &outFn);
    if (st != CH_DISPATCH_OK) {
      delete box;
      checkStatus(st);
    }
    return make<fjsi::Function>(pool_->allocValue(outFn));
  }

  fjsi::Value call(
      const fjsi::Function& fn,
      const fjsi::Value& jsThis,
      const fjsi::Value* args,
      size_t count) override {
    FastPoolThreadGuard fastPoolGuard(pool_);
    uint64_t stackArgs[8];
    std::vector<uint64_t> heapArgs;
    const uint64_t* argPtr = nullptr;
    if (count <= 8) {
      for (size_t i = 0; i < count; ++i) {
        stackArgs[i] = rawFromValue(args[i]);
      }
      argPtr = stackArgs;
    } else {
      heapArgs.resize(count);
      for (size_t i = 0; i < count; ++i) {
        heapArgs[i] = rawFromValue(args[i]);
      }
      argPtr = heapArgs.data();
    }
    uint64_t outRaw = CH_ETAG_UNDEFINED;
    const uint64_t fnRaw = rawOf(fn);
    const uint64_t thisRaw = rawFromValue(jsThis);
    // Direct C entry into the interpreter (or AOT code) for plain closures. It returns
    // CH_DISPATCH_FALLBACK, without side effects, for every case the Swift call path must handle.
    int32_t status = CH_DISPATCH_FALLBACK;
    if (count <= UINT16_MAX) {
      status = chamois_jsi_call_fast(
          vmState_, fnRaw, thisRaw, argPtr, static_cast<uint32_t>(count), &outRaw);
    }
    if (status == CH_DISPATCH_FALLBACK) {
      status = ops_.call(swiftVm_, fnRaw, thisRaw, argPtr, count, &outRaw);
    }
    checkStatus(status);
    return valueFromRaw(outRaw);
  }

  fjsi::Value callAsConstructor(
      const fjsi::Function& fn,
      const fjsi::Value* args,
      size_t count) override {
    FastPoolThreadGuard fastPoolGuard(pool_);
    const uint64_t fnRaw = rawOf(fn);
    if (canUseInlineFastPath() && count == 1 && args[0].isNumber() &&
        fnRaw == vmState_->dateCtor && vmState_->dateShapeId != 0 &&
        vmState_->dateProto != 0) {
      double t = args[0].getNumber();
      uint64_t msBits;
      if (!std::isfinite(t) || std::fabs(t) > 8.64e15) {
        msBits = CH_CANONICAL_NAN_BITS;
      } else {
        double tr = std::trunc(t);
        msBits = ch_f64_to_u64(tr == 0.0 ? 0.0 : tr);
      }
      uint32_t savedNursery = vmState_->nurseryPtr;
      uint32_t sv = 0;
      if (ch_try_pack_sv_fast(vmState_, msBits, &sv)) {
        constexpr uint32_t kDateInlineCap = 4u;
        constexpr uint32_t kDateCellSz =
            static_cast<uint32_t>(sizeof(ChObjectCell) + kDateInlineCap * 4u);
        uint32_t objOff = vmState_->nurseryPtr;
        if (static_cast<uint64_t>(objOff) + kDateCellSz <=
            vmState_->nurseryEnd) {
          vmState_->nurseryPtr = objOff + kDateCellSz;
          uint8_t* dst = vmState_->cageBase + objOff;
          ChObjectCell cell = {
              {CH_CELL_OBJECT, vmState_->allocFlags, static_cast<uint16_t>(kDateInlineCap),
               vmState_->dateShapeId},
              0,
              vmState_->dateProto};
          std::memcpy(dst, &cell, sizeof(cell));
          uint32_t slots[4] = {
              sv, CH_SV_UNDEFINED, CH_SV_UNDEFINED, CH_SV_UNDEFINED};
          std::memcpy(dst + sizeof(ChObjectCell), slots, sizeof(slots));
          return fjsi::Value(make<fjsi::Object>(
              pool_->allocValue(CH_PTAG_OBJECT | static_cast<uint64_t>(objOff))));
        }
      }
      vmState_->nurseryPtr = savedNursery;
    }
    uint64_t stackArgs[8];
    std::vector<uint64_t> heapArgs;
    const uint64_t* argPtr = nullptr;
    if (count <= 8) {
      for (size_t i = 0; i < count; ++i) {
        stackArgs[i] = rawFromValue(args[i]);
      }
      argPtr = stackArgs;
    } else {
      heapArgs.resize(count);
      for (size_t i = 0; i < count; ++i) {
        heapArgs[i] = rawFromValue(args[i]);
      }
      argPtr = heapArgs.data();
    }
    uint64_t outRaw = CH_ETAG_UNDEFINED;
    checkStatus(
        ops_.callAsConstructor(swiftVm_, fnRaw, argPtr, count, &outRaw));
    return valueFromRaw(outRaw);
  }

  // MARK: Strict Equality & InstanceOf & Memory Pressure

  bool strictEquals(const fjsi::Symbol& a, const fjsi::Symbol& b)
      const override {
    return rawOf(a) == rawOf(b);
  }

  bool strictEquals(const fjsi::BigInt& a, const fjsi::BigInt& b)
      const override {
    uint64_t ra = rawOf(a);
    uint64_t rb = rawOf(b);
    if (ra == rb) {
      return true;
    }
    return ch_bigint_eq_fast(vmState_->cageBase, ra, rb) != 0;
  }

  bool strictEquals(const fjsi::String& a, const fjsi::String& b)
      const override {
    uint64_t ra = rawOf(a);
    uint64_t rb = rawOf(b);
    if (ra == rb) {
      return true;
    }
    return ch_str_eq_fast(vmState_->cageBase, ra, rb) != 0;
  }

  bool strictEquals(const fjsi::Object& a, const fjsi::Object& b)
      const override {
    return rawOf(a) == rawOf(b);
  }

  bool instanceOf(const fjsi::Object& o, const fjsi::Function& f) override {
    uint64_t oRaw = rawOf(o);
    uint64_t fRaw = rawOf(f);
    if (canUseInlineFastPath()) {
      int res = ch_instanceof_fast(vmState_, vmState_->cageBase, oRaw, fRaw);
      if (res >= 0) {
        return res != 0;
      }
    }
    uint8_t out = 0;
    checkStatus(ops_.instanceOf(swiftVm_, oRaw, fRaw, &out));
    return out != 0;
  }

  void setExternalMemoryPressure(const fjsi::Object& obj, size_t amount)
      override {
    uint64_t raw = rawOf(obj);
    if (ch_is_object(raw)) {
      ChCellHeader hdr;
      std::memcpy(&hdr, vmState_->cageBase + ch_as_ptr(raw), sizeof(hdr));
      if (hdr.kind == CH_CELL_PROXY) {
        throw fjsi::JSINativeException("Cannot set external memory on Proxy");
      }
    }
    checkStatus(ops_.setExternalMemoryPressure(swiftVm_, raw, amount));
  }

  // MARK: Native Intrinsic Error Constructors

  fjsi::Value createError(const fjsi::String& msg) override {
    return createErrorImpl(CH_JSI_ERR_ERROR, msg);
  }
  fjsi::Value createEvalError(const fjsi::String& msg) override {
    return createErrorImpl(CH_JSI_ERR_EVAL, msg);
  }
  fjsi::Value createRangeError(const fjsi::String& msg) override {
    return createErrorImpl(CH_JSI_ERR_RANGE, msg);
  }
  fjsi::Value createReferenceError(const fjsi::String& msg) override {
    return createErrorImpl(CH_JSI_ERR_REFERENCE, msg);
  }
  fjsi::Value createSyntaxError(const fjsi::String& msg) override {
    return createErrorImpl(CH_JSI_ERR_SYNTAX, msg);
  }
  fjsi::Value createTypeError(const fjsi::String& msg) override {
    return createErrorImpl(CH_JSI_ERR_TYPE, msg);
  }
  fjsi::Value createURIError(const fjsi::String& msg) override {
    return createErrorImpl(CH_JSI_ERR_URI, msg);
  }

 private:
  // MARK: Internal Helpers

  inline bool canUseInlineFastPath() const noexcept {
    return inlineFastPath_;
  }

  static inline uint64_t rawOf(const fjsi::Pointer& p) noexcept {
    return static_cast<const ChJsiHandle*>(getPointerValue(p))->raw;
  }

  static inline uint32_t atomOf(const fjsi::PropNameID& p) noexcept {
    return static_cast<uint32_t>(
        static_cast<const ChJsiHandle*>(getPointerValue(p))->raw);
  }

  inline bool tryPackJsiValueToSv(const fjsi::Value& v, uint32_t& outSv) noexcept {
    if (v.isNumber()) {
      double d = v.getNumber();
      if (__builtin_expect(d >= -268435456.0 && d <= 268435455.0, 1)) {
        int32_t i = static_cast<int32_t>(d);
        if (__builtin_expect(
                static_cast<double>(i) == d && !(d == 0.0 && std::signbit(d)),
                1)) {
          outSv = (static_cast<uint32_t>(i) << 3) | CH_STAG_SMI;
          return true;
        }
      }
      uint32_t off = vmState_->nurseryPtr;
      uint32_t next = off + 16u;
      if (next <= vmState_->nurseryEnd) {
        vmState_->nurseryPtr = next;
        ChCellHeader hdr = {CH_CELL_BOXED_DOUBLE, vmState_->allocFlags, 0, 0};
        std::memcpy(vmState_->cageBase + off, &hdr, sizeof(hdr));
        uint64_t bits = ch_f64_to_u64(d);
        std::memcpy(vmState_->cageBase + off + 8u, &bits, sizeof(bits));
        outSv = off | CH_STAG_BOXED_DOUBLE;
        return true;
      }
      return false;
    }
    if (v.isBool()) {
      outSv = v.getBool() ? CH_SV_TRUE : CH_SV_FALSE;
      return true;
    }
    if (v.isUndefined()) {
      outSv = CH_SV_UNDEFINED;
      return true;
    }
    if (v.isNull()) {
      outSv = CH_SV_NULL;
      return true;
    }
    const auto* pv = getPointerValue(v);
    if (!pv) {
      outSv = CH_SV_UNDEFINED;
      return true;
    }
    uint64_t raw = static_cast<const ChJsiHandle*>(pv)->raw;
    return ch_try_pack_sv_fast(vmState_, raw, &outSv) != 0;
  }

  uint64_t rawFromValue(const fjsi::Value& v) const noexcept {
    if (v.isUndefined()) {
      return CH_ETAG_UNDEFINED;
    }
    if (v.isNull()) {
      return CH_ETAG_NULL;
    }
    if (v.isBool()) {
      return v.getBool() ? CH_ETAG_TRUE : CH_ETAG_FALSE;
    }
    if (v.isNumber()) {
      return ch_f64_to_u64(v.getNumber());
    }
    const auto* pv = getPointerValue(v);
    if (!pv) {
      return CH_ETAG_UNDEFINED;
    }
    return static_cast<const ChJsiHandle*>(pv)->raw;
  }

  fjsi::Value valueFromRaw(uint64_t raw) {
    if (raw < CH_FIRST_TAG_BITS) {
      return fjsi::Value(ch_u64_to_f64(raw));
    }
    if (raw >= CH_FIRST_PTR_BITS) {
      uint64_t ptag = raw & CH_PTAG_MASK;
      if (ptag == CH_PTAG_OBJECT || ptag == CH_PTAG_CLOSURE) {
        return fjsi::Value(make<fjsi::Object>(pool_->allocValue(raw)));
      }
      if (ptag == CH_PTAG_STRING) {
        return fjsi::Value(make<fjsi::String>(pool_->allocValue(raw)));
      }
      uint32_t off = ch_as_ptr(raw);
      if (off != 0) {
        ChCellHeader hdr;
        std::memcpy(&hdr, vmState_->cageBase + off, sizeof(hdr));
        if (hdr.kind == CH_CELL_SYMBOL) {
          return fjsi::Value(make<fjsi::Symbol>(pool_->allocValue(raw)));
        }
        if (hdr.kind == CH_CELL_BIGINT) {
          return fjsi::Value(make<fjsi::BigInt>(pool_->allocValue(raw)));
        }
      }
      return fjsi::Value::undefined();
    }
    if (raw == CH_ETAG_UNDEFINED || raw == CH_ETAG_EMPTY) {
      return fjsi::Value::undefined();
    }
    if (raw == CH_ETAG_NULL) {
      return fjsi::Value::null();
    }
    if (raw == CH_ETAG_TRUE) {
      return fjsi::Value(true);
    }
    if (raw == CH_ETAG_FALSE) {
      return fjsi::Value(false);
    }
    return fjsi::Value::undefined();
  }

  inline fjsi::Value borrowedValueFromRaw(
      uint64_t raw,
      ChJsiHandlePool::BorrowedFrame& frame) noexcept {
    if (raw < CH_FIRST_TAG_BITS) {
      return fjsi::Value(ch_u64_to_f64(raw));
    }
    if (raw >= CH_FIRST_PTR_BITS) {
      uint64_t ptag = raw & CH_PTAG_MASK;
      if (ptag == CH_PTAG_OBJECT || ptag == CH_PTAG_CLOSURE) {
        auto* slot = new (&frame.slots[frame.count++])
            ChJsiBorrowedHandle(pool_, HandleKind::BorrowedValue, raw);
        return fjsi::Value(make<fjsi::Object>(slot));
      }
      if (ptag == CH_PTAG_STRING) {
        auto* slot = new (&frame.slots[frame.count++])
            ChJsiBorrowedHandle(pool_, HandleKind::BorrowedValue, raw);
        return fjsi::Value(make<fjsi::String>(slot));
      }
      uint32_t off = ch_as_ptr(raw);
      if (off != 0) {
        ChCellHeader hdr;
        std::memcpy(&hdr, vmState_->cageBase + off, sizeof(hdr));
        if (hdr.kind == CH_CELL_SYMBOL) {
          auto* slot = new (&frame.slots[frame.count++])
              ChJsiBorrowedHandle(pool_, HandleKind::BorrowedValue, raw);
          return fjsi::Value(make<fjsi::Symbol>(slot));
        }
        if (hdr.kind == CH_CELL_BIGINT) {
          auto* slot = new (&frame.slots[frame.count++])
              ChJsiBorrowedHandle(pool_, HandleKind::BorrowedValue, raw);
          return fjsi::Value(make<fjsi::BigInt>(slot));
        }
      }
      return fjsi::Value::undefined();
    }
    if (raw == CH_ETAG_UNDEFINED || raw == CH_ETAG_EMPTY) {
      return fjsi::Value::undefined();
    }
    if (raw == CH_ETAG_NULL) {
      return fjsi::Value::null();
    }
    if (raw == CH_ETAG_TRUE) {
      return fjsi::Value(true);
    }
    if (raw == CH_ETAG_FALSE) {
      return fjsi::Value(false);
    }
    return fjsi::Value::undefined();
  }

  uint64_t tryAllocBigIntFast(uint64_t mag, bool neg) noexcept {
    uint32_t limbs = (mag == 0) ? 0u : 1u;
    uint32_t totalBytes =
        static_cast<uint32_t>(sizeof(ChBigIntCell) + limbs * sizeof(uint64_t));
    uint32_t ptr = vmState_->nurseryPtr;
    if (static_cast<uint64_t>(ptr) + totalBytes > vmState_->nurseryEnd) {
      return 0;
    }
    vmState_->nurseryPtr = ptr + totalBytes;
    ChBigIntCell cell;
    cell.header.kind = CH_CELL_BIGINT;
    cell.header.flags = vmState_->allocFlags;
    cell.header.aux = (neg && limbs > 0) ? 1u : 0u;
    cell.header.extra = limbs;
    std::memcpy(vmState_->cageBase + ptr, &cell, sizeof(cell));
    if (limbs > 0) {
      std::memcpy(
          vmState_->cageBase + ptr + sizeof(ChBigIntCell), &mag, sizeof(mag));
    }
    return CH_PTAG_CELL | static_cast<uint64_t>(ptr);
  }

  uint64_t tryAllocInlineStringFast(
      const uint8_t* bytes,
      size_t len,
      bool isAscii) noexcept {
    if (!canUseInlineFastPath() || len > 4096) {
      return 0;
    }
    size_t totalBytes = (sizeof(ChStringInlineCell) + len + 7u) & ~size_t{7};
    uint32_t ptr = vmState_->nurseryPtr;
    if (static_cast<uint64_t>(ptr) + totalBytes > vmState_->nurseryEnd) {
      return 0;
    }
    vmState_->nurseryPtr = ptr + static_cast<uint32_t>(totalBytes);
    ChStringInlineCell cell;
    cell.header.kind = CH_CELL_STRING_INLINE;
    cell.header.flags = static_cast<uint8_t>((isAscii ? CH_FLAG_ASCII : 0) | vmState_->allocFlags);
    cell.header.aux = 0;
    cell.header.extra = static_cast<uint32_t>(len);
    cell.hash = 0;
    cell.pad = 0;
    uint8_t* const cellPtr = vmState_->cageBase + ptr;
    std::memcpy(cellPtr, &cell, sizeof(cell));
    uint8_t* const dst = cellPtr + sizeof(ChStringInlineCell);
    if (len > 0 && bytes != nullptr) {
      // Strings of at most 16 bytes take two fixed-size copies that may overlap (no call to
      // memmove).
      if (len >= 8 && len <= 16) {
        uint64_t head, tail;
        std::memcpy(&head, bytes, 8);
        std::memcpy(&tail, bytes + len - 8, 8);
        std::memcpy(dst, &head, 8);
        std::memcpy(dst + len - 8, &tail, 8);
      } else if (len >= 4 && len < 8) {
        uint32_t head, tail;
        std::memcpy(&head, bytes, 4);
        std::memcpy(&tail, bytes + len - 4, 4);
        std::memcpy(dst, &head, 4);
        std::memcpy(dst + len - 4, &tail, 4);
      } else if (len < 4) {
        dst[0] = bytes[0];
        dst[len / 2] = bytes[len / 2];
        dst[len - 1] = bytes[len - 1];
      } else {
        std::memcpy(dst, bytes, len);
      }
    }
    return CH_PTAG_STRING | static_cast<uint64_t>(ptr);
  }

  static constexpr size_t kUtf8AtomCacheSize = 256;
  static constexpr size_t kUtf8AtomMaxLen = 32;

  struct Utf8AtomCacheEntry {
    uint32_t atomId = 0;
    uint8_t len = 0;
    uint8_t valid = 0;
    uint8_t key[kUtf8AtomMaxLen]{};
  };

  static inline size_t hashBytes(const uint8_t* bytes, size_t len) noexcept {
    uint32_t h = 2166136261u ^ static_cast<uint32_t>(len);
    for (size_t i = 0; i < len; ++i) {
      h ^= bytes[i];
      h *= 16777619u;
    }
    return static_cast<size_t>(h ^ (h >> 8)) & (kUtf8AtomCacheSize - 1u);
  }

  struct FreeDeleter {
    void operator()(void* p) const noexcept {
      std::free(p);
    }
  };

  Utf8AtomCacheEntry* ensureUtf8AtomCache() noexcept {
    if (__builtin_expect(!utf8AtomCache_, 0)) {
      utf8AtomCache_.reset(static_cast<Utf8AtomCacheEntry*>(
          std::calloc(kUtf8AtomCacheSize, sizeof(Utf8AtomCacheEntry))));
    }
    return utf8AtomCache_.get();
  }

  uint32_t internAtomUtf8Fast(const uint8_t* bytes, size_t len) {
    if (canUseInlineFastPath() && len <= kUtf8AtomMaxLen) {
      if (Utf8AtomCacheEntry* cache = ensureUtf8AtomCache()) {
        size_t idx = (len == 1)
            ? (static_cast<size_t>(bytes[0]) & (kUtf8AtomCacheSize - 1u))
            : hashBytes(bytes, len);
        Utf8AtomCacheEntry& entry = cache[idx];
        if (entry.valid && entry.len == len) {
          if (len == 1) {
            if (entry.key[0] == bytes[0]) {
              return entry.atomId;
            }
          } else if (len == 0 || std::memcmp(entry.key, bytes, len) == 0) {
            return entry.atomId;
          }
        }
        uint32_t atom = ops_.internAtomUtf8(swiftVm_, bytes, len);
        entry.atomId = atom;
        entry.len = static_cast<uint8_t>(len);
        if (len > 0) {
          std::memcpy(entry.key, bytes, len);
        }
        entry.valid = 1;
        return atom;
      }
    }
    return ops_.internAtomUtf8(swiftVm_, bytes, len);
  }

  struct AtomCacheEntry {
    bool populated = false;
    bool isAscii = true;
    bool hasU16 = false;
    std::string u8;
    std::u16string u16;
  };

  struct ShapeKeysCacheEntry {
    bool populated = false;
    bool uncacheable = false;
    std::vector<uint32_t> atoms;
  };

  static constexpr size_t kPropCacheSets = 512;

  // @ref LLP 0008#c-inline-caches-and-direct-call-paths -- 32B/64B caches; never cache dict shapes, accessors, or lazy-prop add transitions
  struct PropGetCacheEntry {
    // Packed `(uint64_t(shapeId) << 32) | atomId`; 0 denotes an empty entry (atom 0 is reserved,
    // so every real property key is non-zero).
    uint64_t key = 0;
    uint16_t slot = 0;
    uint8_t writable = 0;
    uint8_t pad = 0;
    uint32_t pad2 = 0;
  };

  struct PropGetCacheSet {
    PropGetCacheEntry ways[2];
  };
  static_assert(sizeof(PropGetCacheSet) == 32, "PropGetCacheSet must be 32 bytes for shift indexing");

  struct PropTransCacheEntry {
    uint64_t key = 0;
    uint64_t epochProto = 0;
    uint32_t toShape = 0;
    uint16_t slot = 0;
    uint16_t pad = 0;
    uint64_t pad2 = 0;
  };

  struct PropTransCacheSet {
    PropTransCacheEntry ways[2];
  };
  static_assert(sizeof(PropTransCacheSet) == 64, "PropTransCacheSet must be 64 bytes for shift indexing");

  struct PropCaches {
    PropGetCacheSet get[kPropCacheSets];
    PropTransCacheSet trans[kPropCacheSets];
    uint8_t getVictim[kPropCacheSets];
    uint8_t transVictim[kPropCacheSets];
  };

  PropCaches* ensurePropCaches() noexcept {
    if (__builtin_expect(!propCaches_, 0)) {
      propCaches_.reset(
          static_cast<PropCaches*>(std::calloc(1, sizeof(PropCaches))));
    }
    return propCaches_.get();
  }

  static inline uint64_t propCacheKey(uint32_t shapeId, uint32_t atomId) noexcept {
    return (static_cast<uint64_t>(shapeId) << 32) | static_cast<uint64_t>(atomId);
  }

  static inline size_t propCacheHash(uint32_t shapeId, uint32_t atomId) noexcept {
    uint32_t h = (shapeId * 2654435761u) ^ (atomId * 2246822519u);
    h ^= (h >> 16);
    return static_cast<size_t>(h) & (kPropCacheSets - 1u);
  }

  inline const PropGetCacheEntry* lookupPropGetAt(
      size_t idx,
      uint32_t shapeId,
      uint32_t atomId) const noexcept {
    if (__builtin_expect(!propCaches_ || atomId == 0u, 0)) {
      return nullptr;
    }
    const uint64_t k = propCacheKey(shapeId, atomId);
    const PropGetCacheSet& set = propCaches_->get[idx];
    if (__builtin_expect(set.ways[0].key == k, 1)) {
      return &set.ways[0];
    }
    if (set.ways[1].key == k) {
      return &set.ways[1];
    }
    return nullptr;
  }

  inline const PropGetCacheEntry* lookupPropGet(
      uint32_t shapeId,
      uint32_t atomId) const noexcept {
    return lookupPropGetAt(propCacheHash(shapeId, atomId), shapeId, atomId);
  }

  inline void insertPropGet(
      uint32_t shapeId,
      uint32_t atomId,
      uint16_t slot,
      uint8_t writable) noexcept {
    if (__builtin_expect(atomId == 0u, 0)) {
      return;
    }
    PropCaches* caches = ensurePropCaches();
    if (__builtin_expect(!caches, 0)) {
      return;
    }
    const size_t idx = propCacheHash(shapeId, atomId);
    const uint64_t k = propCacheKey(shapeId, atomId);
    PropGetCacheSet& set = caches->get[idx];
    for (int i = 0; i < 2; i++) {
      if (set.ways[i].key == 0 || set.ways[i].key == k) {
        set.ways[i].key = k;
        set.ways[i].slot = slot;
        set.ways[i].writable = writable;
        return;
      }
    }
    uint8_t v = caches->getVictim[idx] & 1u;
    caches->getVictim[idx] = v ^ 1u;
    set.ways[v].key = k;
    set.ways[v].slot = slot;
    set.ways[v].writable = writable;
  }

  inline const PropTransCacheEntry* lookupPropTransAt(
      size_t idx,
      uint32_t fromShape,
      uint32_t atomId,
      uint32_t epoch,
      uint32_t objProtoShape) const noexcept {
    if (__builtin_expect(!propCaches_ || atomId == 0u, 0)) {
      return nullptr;
    }
    const uint64_t k = propCacheKey(fromShape, atomId);
    const uint64_t ep =
        (static_cast<uint64_t>(epoch) << 32) | static_cast<uint64_t>(objProtoShape);
    const PropTransCacheSet& set = propCaches_->trans[idx];
    if (__builtin_expect(set.ways[0].key == k && set.ways[0].epochProto == ep, 1)) {
      return &set.ways[0];
    }
    if (set.ways[1].key == k && set.ways[1].epochProto == ep) {
      return &set.ways[1];
    }
    return nullptr;
  }

  inline const PropTransCacheEntry* lookupPropTrans(
      uint32_t fromShape,
      uint32_t atomId,
      uint32_t epoch,
      uint32_t objProtoShape) const noexcept {
    return lookupPropTransAt(
        propCacheHash(fromShape, atomId), fromShape, atomId, epoch, objProtoShape);
  }

  inline void insertPropTrans(
      uint32_t fromShape,
      uint32_t atomId,
      uint32_t toShape,
      uint32_t epoch,
      uint32_t objProtoShape,
      uint16_t slot) noexcept {
    if (__builtin_expect(atomId == 0u, 0)) {
      return;
    }
    PropCaches* caches = ensurePropCaches();
    if (__builtin_expect(!caches, 0)) {
      return;
    }
    const size_t idx = propCacheHash(fromShape, atomId);
    const uint64_t k = propCacheKey(fromShape, atomId);
    const uint64_t ep =
        (static_cast<uint64_t>(epoch) << 32) | static_cast<uint64_t>(objProtoShape);
    PropTransCacheSet& set = caches->trans[idx];
    for (int i = 0; i < 2; i++) {
      if (set.ways[i].key == 0 || set.ways[i].key == k) {
        set.ways[i].key = k;
        set.ways[i].epochProto = ep;
        set.ways[i].toShape = toShape;
        set.ways[i].slot = slot;
        return;
      }
    }
    uint8_t v = caches->transVictim[idx] & 1u;
    caches->transVictim[idx] = v ^ 1u;
    set.ways[v].key = k;
    set.ways[v].epochProto = ep;
    set.ways[v].toShape = toShape;
    set.ways[v].slot = slot;
  }

  static inline uint32_t readCellShape(
      const uint8_t* cage,
      uint32_t off) noexcept {
    ChCellHeader hdr;
    std::memcpy(&hdr, cage + off, sizeof(hdr));
    return hdr.extra;
  }

  static inline bool isAccessorRaw(
      const uint8_t* cage,
      uint64_t valRaw) noexcept {
    if (!ch_is_object(valRaw)) {
      return false;
    }
    uint32_t off = ch_as_ptr(valRaw);
    if (off == 0) {
      return false;
    }
    ChCellHeader hdr;
    std::memcpy(&hdr, cage + off, sizeof(hdr));
    return hdr.kind == CH_CELL_ACCESSOR;
  }

  static inline bool isAccessorSv(
      const uint8_t* cage,
      uint32_t sv) noexcept {
    if (!ch_sv_is_ptr(sv) || (sv & 7u) != CH_STAG_OBJECT) {
      return false;
    }
    uint32_t off = sv & ~7u;
    if (off == 0) {
      return false;
    }
    ChCellHeader hdr;
    std::memcpy(&hdr, cage + off, sizeof(hdr));
    return hdr.kind == CH_CELL_ACCESSOR;
  }

  const ShapeKeysCacheEntry* getShapeKeysEntry(uint32_t shapeId) {
    auto [it, inserted] = shapeKeysCache_.try_emplace(shapeId);
    ShapeKeysCacheEntry& entry = it->second;
    if (inserted || !entry.populated) {
      ops_.readShapeEnumerableKeys(
          swiftVm_,
          shapeId,
          &entry,
          [](void* ctx, const uint32_t* items, size_t count) {
            auto* e = static_cast<ShapeKeysCacheEntry*>(ctx);
            if (items == nullptr && count == static_cast<size_t>(INTPTR_MAX)) {
              e->uncacheable = true;
              return;
            }
            if (items && count > 0) {
              e->atoms.assign(items, items + count);
            }
          });
      entry.populated = true;
    }
    return &entry;
  }

  const AtomCacheEntry& getAtomCacheEntry(uint32_t atomId) {
    auto [it, inserted] = atomCache_.try_emplace(atomId);
    AtomCacheEntry& entry = it->second;
    if (inserted || !entry.populated) {
      ops_.readAtomUtf8(
          swiftVm_,
          atomId,
          &entry.u8,
          [](void* ctx, const uint8_t* bytes, size_t len) {
            if (bytes && len > 0) {
              static_cast<std::string*>(ctx)->assign(
                  reinterpret_cast<const char*>(bytes), len);
            }
          });
      bool ascii = true;
      for (unsigned char c : entry.u8) {
        if (c >= 0x80) {
          ascii = false;
          break;
        }
      }
      entry.isAscii = ascii;
      entry.populated = true;
    }
    return entry;
  }

  fjsi::Value createErrorImpl(int32_t kind, const fjsi::String& msg) {
    uint64_t outRaw = CH_ETAG_UNDEFINED;
    checkStatus(ops_.createError(swiftVm_, kind, rawOf(msg), &outRaw));
    return valueFromRaw(outRaw);
  }

  void checkStatus(int32_t status) {
    if (status == CH_DISPATCH_OK) {
      return;
    }
    if (status == CH_DISPATCH_OOM) {
      throw fjsi::JSINativeException("Chamois out of memory");
    }
    if (status == CH_DISPATCH_BUDGET) {
      throw fjsi::JSINativeException("Chamois execution fuel budget exceeded");
    }
    uint64_t excRaw = vmState_->exception;
    vmState_->exception = CH_ETAG_UNDEFINED;

    if (jsErrorDepth_ >= kMaxJsErrorDepth) {
      throw fjsi::JSINativeException(
          "Recursive JS exception while constructing JSError");
    }
    struct DepthGuard {
      uint32_t& depth;
      explicit DepthGuard(uint32_t& d) noexcept : depth(d) {
        ++depth;
      }
      ~DepthGuard() noexcept {
        --depth;
      }
    } guard(jsErrorDepth_);

    fjsi::Value excVal = valueFromRaw(excRaw);
    throw fjsi::JSError(*this, std::move(excVal));
  }

  void setCppExceptionAsJsError(
      ChVmState* vm,
      int32_t kind,
      const std::string& msg) noexcept {
    uint64_t errRaw = CH_ETAG_UNDEFINED;
    int32_t st = ops_.createErrorFromUtf8(
        swiftVm_,
        kind,
        reinterpret_cast<const uint8_t*>(msg.data()),
        msg.size(),
        &errRaw);
    vm->exception = (st == CH_DISPATCH_OK) ? errRaw : CH_ETAG_UNDEFINED;
  }

  // MARK: C Trampolines for HostObject, HostFunction, NativeState, MutableBuffer

  static int32_t hostObjectGetTrampoline(
      ChVmState* vm,
      void* ctx,
      uint32_t atomId,
      uint64_t* outVal) noexcept {
    auto* box = static_cast<HostObjectBox*>(ctx);
    auto* rt = box->rt;
    try {
      ChJsiBorrowedHandle propHandle(
          rt->pool_, HandleKind::BorrowedPropNameID, static_cast<uint64_t>(atomId));
      fjsi::PropNameID prop = make<fjsi::PropNameID>(&propHandle);
      fjsi::Value res = box->ho->get(*rt, prop);
      *outVal = rt->rawFromValue(res);
      return CH_DISPATCH_OK;
    } catch (const fjsi::JSError& err) {
      vm->exception = rt->rawFromValue(err.value());
      return CH_DISPATCH_THROW;
    } catch (const std::exception& ex) {
      rt->setCppExceptionAsJsError(
          vm,
          CH_JSI_ERR_ERROR,
          std::string("Exception in HostObject::get: ") + ex.what());
      return CH_DISPATCH_THROW;
    } catch (...) {
      rt->setCppExceptionAsJsError(
          vm, CH_JSI_ERR_ERROR, "Exception in HostObject::get: <unknown>");
      return CH_DISPATCH_THROW;
    }
  }

  static int32_t hostObjectSetTrampoline(
      ChVmState* vm,
      void* ctx,
      uint32_t atomId,
      uint64_t valRaw) noexcept {
    auto* box = static_cast<HostObjectBox*>(ctx);
    auto* rt = box->rt;
    try {
      alignas(ChJsiBorrowedHandle) unsigned char valStorage[sizeof(ChJsiBorrowedHandle)];
      auto* valSlots = reinterpret_cast<ChJsiBorrowedHandle*>(valStorage);
      ChJsiHandlePool::BorrowedFrame borrowedFrame{nullptr, valSlots, 0};
      struct BorrowedFrameGuard {
        ChJsiHandlePool* pool;
        ChJsiHandlePool::BorrowedFrame* frame;
        bool pushed = false;
        ~BorrowedFrameGuard() noexcept {
          if (pushed) {
            pool->popBorrowedFrame(frame);
          }
          for (uint32_t i = frame->count; i > 0; --i) {
            frame->slots[i - 1].~ChJsiBorrowedHandle();
          }
        }
      } borrowedGuard{rt->pool_, &borrowedFrame, false};
      ChJsiBorrowedHandle propHandle(
          rt->pool_, HandleKind::BorrowedPropNameID, static_cast<uint64_t>(atomId));
      fjsi::PropNameID prop = make<fjsi::PropNameID>(&propHandle);
      fjsi::Value val = rt->borrowedValueFromRaw(valRaw, borrowedFrame);
      if (borrowedFrame.count > 0) {
        rt->pool_->pushBorrowedFrame(&borrowedFrame);
        borrowedGuard.pushed = true;
      }
      box->ho->set(*rt, prop, val);
      return CH_DISPATCH_OK;
    } catch (const fjsi::JSError& err) {
      vm->exception = rt->rawFromValue(err.value());
      return CH_DISPATCH_THROW;
    } catch (const std::exception& ex) {
      rt->setCppExceptionAsJsError(
          vm,
          CH_JSI_ERR_ERROR,
          std::string("Exception in HostObject::set: ") + ex.what());
      return CH_DISPATCH_THROW;
    } catch (...) {
      rt->setCppExceptionAsJsError(
          vm, CH_JSI_ERR_ERROR, "Exception in HostObject::set: <unknown>");
      return CH_DISPATCH_THROW;
    }
  }

  static int32_t hostObjectKeysTrampoline(
      ChVmState* vm,
      void* ctx,
      uint64_t* outArrayRaw) noexcept {
    auto* box = static_cast<HostObjectBox*>(ctx);
    auto* rt = box->rt;
    try {
      std::vector<fjsi::PropNameID> names = box->ho->getPropertyNames(*rt);
      fjsi::Array arr = rt->createArray(names.size());
      for (size_t i = 0; i < names.size(); ++i) {
        std::string keyUtf8 = rt->utf8(names[i]);
        fjsi::String s = rt->createStringFromUtf8(
            reinterpret_cast<const uint8_t*>(keyUtf8.data()), keyUtf8.size());
        arr.setValueAtIndex(*rt, i, s);
      }
      *outArrayRaw = rawOf(arr);
      return CH_DISPATCH_OK;
    } catch (const fjsi::JSError& err) {
      vm->exception = rt->rawFromValue(err.value());
      return CH_DISPATCH_THROW;
    } catch (const std::exception& ex) {
      rt->setCppExceptionAsJsError(
          vm,
          CH_JSI_ERR_ERROR,
          std::string("Exception in HostObject::getPropertyNames: ") +
              ex.what());
      return CH_DISPATCH_THROW;
    } catch (...) {
      rt->setCppExceptionAsJsError(
          vm,
          CH_JSI_ERR_ERROR,
          "Exception in HostObject::getPropertyNames: <unknown>");
      return CH_DISPATCH_THROW;
    }
  }

  static void destroyHostObjectBox(void* ctx) noexcept {
    delete static_cast<HostObjectBox*>(ctx);
  }

  static void hostObjectReleaseTrampoline(void* ctx) noexcept {
    auto* box = static_cast<HostObjectBox*>(ctx);
    if (box && box->rt && box->rt->finalizers_) {
      box->rt->finalizers_->enqueue(box, &destroyHostObjectBox);
      return;
    }
    delete box;
  }

  static CH_NOINLINE int32_t hostFunctionCallManyArgs(
      ChVmState* vm,
      HostFunctionBox* box,
      ChamoisJSIRuntime* rt,
      uint64_t thisRaw,
      const uint64_t* args,
      uint32_t argc,
      uint64_t* outVal) noexcept {
    try {
      fjsi::Value thisVal = rt->valueFromRaw(thisRaw);
      std::vector<fjsi::Value> argVals;
      argVals.reserve(argc);
      if (args) {
        for (uint32_t i = 0; i < argc; ++i) {
          argVals.push_back(rt->valueFromRaw(args[i]));
        }
      }
      fjsi::Value ret = box->fn(
          *rt,
          thisVal,
          argVals.empty() ? nullptr : argVals.data(),
          static_cast<size_t>(argc));
      *outVal = rt->rawFromValue(ret);
      return CH_DISPATCH_OK;
    } catch (const fjsi::JSError& err) {
      vm->exception = rt->rawFromValue(err.value());
      return CH_DISPATCH_THROW;
    } catch (const std::exception& ex) {
      rt->setCppExceptionAsJsError(
          vm,
          CH_JSI_ERR_ERROR,
          std::string("Exception in HostFunction: ") + ex.what());
      return CH_DISPATCH_THROW;
    } catch (...) {
      rt->setCppExceptionAsJsError(
          vm, CH_JSI_ERR_ERROR, "Exception in HostFunction: <unknown>");
      return CH_DISPATCH_THROW;
    }
  }

  static int32_t hostFunctionCallTrampoline(
      ChVmState* vm,
      void* ctx,
      uint64_t thisRaw,
      const uint64_t* args,
      uint32_t argc,
      uint64_t* outVal) noexcept {
    auto* box = static_cast<HostFunctionBox*>(ctx);
    auto* rt = box->rt;
    constexpr uint32_t kInlineArgs = 8;
    if (__builtin_expect(argc > kInlineArgs, 0)) {
      return hostFunctionCallManyArgs(vm, box, rt, thisRaw, args, argc, outVal);
    }
    try {
      union BorrowedSlot {
        ChJsiBorrowedHandle h;
        BorrowedSlot() noexcept {}
        ~BorrowedSlot() noexcept {}
      } borrowedStorage[1 + kInlineArgs];
      auto* borrowedSlots = &borrowedStorage[0].h;
      ChJsiHandlePool::BorrowedFrame borrowedFrame{nullptr, borrowedSlots, 0};
      struct BorrowedFrameGuard {
        ChJsiHandlePool* pool;
        ChJsiHandlePool::BorrowedFrame* frame;
        bool pushed = false;
        ~BorrowedFrameGuard() noexcept {
          if (pushed) {
            pool->popBorrowedFrame(frame);
          }
          for (uint32_t i = frame->count; i > 0; --i) {
            frame->slots[i - 1].~ChJsiBorrowedHandle();
          }
        }
      } borrowedGuard{rt->pool_, &borrowedFrame, false};

      fjsi::Value thisVal = rt->borrowedValueFromRaw(thisRaw, borrowedFrame);
      if (argc == 0) {
        if (borrowedFrame.count > 0) {
          rt->pool_->pushBorrowedFrame(&borrowedFrame);
          borrowedGuard.pushed = true;
        }
        fjsi::Value ret = box->fn(*rt, thisVal, nullptr, 0);
        *outVal = rt->rawFromValue(ret);
        return CH_DISPATCH_OK;
      }
      union ArgSlot {
        fjsi::Value v;
        ArgSlot() noexcept {}
        ~ArgSlot() noexcept {}
      } argStorage[kInlineArgs];
      auto* argPtr = &argStorage[0].v;
      uint32_t constructed = 0;
      struct StackArgsGuard {
        fjsi::Value* ptr;
        uint32_t& count;
        ~StackArgsGuard() noexcept {
          for (uint32_t i = count; i > 0; --i) {
            ptr[i - 1].~Value();
          }
        }
      } guard{argPtr, constructed};
      if (args) {
        for (uint32_t i = 0; i < argc; ++i) {
          new (&argPtr[i]) fjsi::Value(rt->borrowedValueFromRaw(args[i], borrowedFrame));
          ++constructed;
        }
      }
      if (borrowedFrame.count > 0) {
        rt->pool_->pushBorrowedFrame(&borrowedFrame);
        borrowedGuard.pushed = true;
      }
      fjsi::Value ret = box->fn(
          *rt,
          thisVal,
          constructed == 0 ? nullptr : argPtr,
          static_cast<size_t>(argc));
      *outVal = rt->rawFromValue(ret);
      return CH_DISPATCH_OK;
    } catch (const fjsi::JSError& err) {
      vm->exception = rt->rawFromValue(err.value());
      return CH_DISPATCH_THROW;
    } catch (const std::exception& ex) {
      rt->setCppExceptionAsJsError(
          vm,
          CH_JSI_ERR_ERROR,
          std::string("Exception in HostFunction: ") + ex.what());
      return CH_DISPATCH_THROW;
    } catch (...) {
      rt->setCppExceptionAsJsError(
          vm, CH_JSI_ERR_ERROR, "Exception in HostFunction: <unknown>");
      return CH_DISPATCH_THROW;
    }
  }

  static void destroyHostFunctionBox(void* ctx) noexcept {
    delete static_cast<HostFunctionBox*>(ctx);
  }

  static void hostFunctionReleaseTrampoline(void* ctx) noexcept {
    auto* box = static_cast<HostFunctionBox*>(ctx);
    if (box && box->rt && box->rt->finalizers_) {
      box->rt->finalizers_->enqueue(box, &destroyHostFunctionBox);
      return;
    }
    delete box;
  }

  static void destroyNativeStateBox(void* ctx) noexcept {
    delete static_cast<NativeStateBox*>(ctx);
  }

  static void nativeStateReleaseTrampoline(void* ctx) noexcept {
    auto* box = static_cast<NativeStateBox*>(ctx);
    if (box && box->finalizers) {
      box->finalizers->enqueue(box, &destroyNativeStateBox);
      return;
    }
    delete box;
  }

  static void mutableBufferDeallocTrampoline(void* ctx) noexcept {
    delete static_cast<MutableBufferBox*>(ctx);
  }

  ChJsiBridgeOps ops_{};
  void* swiftVm_ = nullptr;
  ChVmState* vmState_ = nullptr;
  bool gcStress_ = false;
  bool debugStatements_ = false;
  bool inlineFastPath_ = false;
  bool typedArraysReady_ = false;
  uint8_t threadSafetyMode_ = 0;
  uint32_t jsErrorDepth_ = 0;
  ChJsiHandlePool* pool_ = nullptr;
  std::unique_ptr<JsiFinalizerQueue> finalizers_;
  std::unique_ptr<ChamoisInstrumentation> instrumentation_;
  // Sparse maps keyed by atomId / shapeId: JSI callers only touch a tiny subset of the VM's
  // atoms and shapes, so dense vectors would waste megabytes on untouched slots.
  std::unordered_map<uint32_t, AtomCacheEntry> atomCache_;
  std::unordered_map<uint32_t, ShapeKeysCacheEntry> shapeKeysCache_;
  std::unique_ptr<PropCaches, FreeDeleter> propCaches_;
  std::unique_ptr<Utf8AtomCacheEntry, FreeDeleter> utf8AtomCache_;
  std::mutex runtimeDataMutex_;
  std::unordered_map<
      fjsi::UUID,
      std::pair<const void*, void (*)(const void*)>,
      fjsi::UUID::Hash>
      runtimeData_;
};

} // namespace

std::unique_ptr<facebook::jsi::Runtime> makeChamoisJSIRuntime(
    const ChJsiRuntimeConfig& config) {
  return std::make_unique<ChamoisJSIRuntime>(config);
}

// MARK: Debugger clients

namespace {

/// The send function of one client. The Swift session keeps a reference until its client object
/// goes away, so a message that is in flight when the client disconnects stays valid.
struct InspectorSendState {
  std::mutex mutex;
  InspectorClient::SendFn send;
  bool closed = false;
};

void inspectorSendTrampoline(void* ctx, const uint8_t* json, size_t len) {
  auto& state = *static_cast<std::shared_ptr<InspectorSendState>*>(ctx);
  InspectorClient::SendFn send;
  {
    std::lock_guard<std::mutex> lock(state->mutex);
    if (state->closed) {
      return;
    }
    send = state->send;
  }
  // No lock is held here: the function can do work that waits for the thread of `disconnect`.
  if (send) {
    send(std::string_view(reinterpret_cast<const char*>(json), len));
  }
}

void inspectorReleaseSendState(void* ctx) {
  delete static_cast<std::shared_ptr<InspectorSendState>*>(ctx);
}

// One per process: the Swift client object does not give `ctx` back, so `disconnect` finds the
// send state of a client here.
std::mutex gInspectorClientsMutex;
std::unordered_map<void*, std::shared_ptr<InspectorSendState>> gInspectorClients;

} // namespace

std::unique_ptr<InspectorClient> InspectorClient::connect(
    facebook::jsi::Runtime& runtime, const Options& options, SendFn send) {
  IChamoisRuntime* chamois = asChamoisRuntime(runtime);
  if (chamois == nullptr || chamois->chamoisSwiftVm() == nullptr) {
    return nullptr;
  }
  auto state = std::make_shared<InspectorSendState>();
  state->send = std::move(send);

  ChJsiInspectorClientConfig config{};
  config.executionContextId = options.executionContextId;
  config.executionContextName =
      options.executionContextName.empty() ? nullptr : options.executionContextName.c_str();
  config.executionContextOrigin =
      options.executionContextOrigin.empty() ? nullptr : options.executionContextOrigin.c_str();
  config.enableRuntimeDomain = options.enableRuntimeDomain ? 1 : 0;
  config.enableDebuggerDomain = options.enableDebuggerDomain ? 1 : 0;
  config.importedState = reinterpret_cast<const uint8_t*>(options.importedState.data());
  config.importedStateLen = options.importedState.size();

  auto* ctx = new std::shared_ptr<InspectorSendState>(state);
  void* client = chamois_jsi_inspector_connect(
      chamois->chamoisSwiftVm(), &config, ctx, &inspectorSendTrampoline, &inspectorReleaseSendState);
  if (client == nullptr) {
    delete ctx;
    return nullptr;
  }
  {
    std::lock_guard<std::mutex> lock(gInspectorClientsMutex);
    gInspectorClients[client] = std::move(state);
  }
  return std::unique_ptr<InspectorClient>(new InspectorClient(client));
}

bool InspectorClient::handles(std::string_view method) noexcept {
  for (std::string_view domain : {"Runtime.", "Debugger.", "Profiler.", "HeapProfiler."}) {
    if (method.substr(0, domain.size()) == domain) {
      return true;
    }
  }
  return false;
}

bool InspectorClient::dispatch(std::string_view requestJson) {
  if (client_ == nullptr) {
    return false;
  }
  return chamois_jsi_inspector_dispatch(
             client_, reinterpret_cast<const uint8_t*>(requestJson.data()), requestJson.size()) != 0;
}

std::string InspectorClient::exportState() {
  std::string out;
  if (client_ != nullptr) {
    chamois_jsi_inspector_export_state(
        client_, &out, [](void* ctx, const uint8_t* bytes, size_t len) {
          static_cast<std::string*>(ctx)->assign(reinterpret_cast<const char*>(bytes), len);
        });
  }
  return out;
}

void InspectorClient::disconnect() noexcept {
  if (client_ == nullptr) {
    return;
  }
  std::shared_ptr<InspectorSendState> state;
  {
    std::lock_guard<std::mutex> lock(gInspectorClientsMutex);
    auto it = gInspectorClients.find(client_);
    if (it != gInspectorClients.end()) {
      state = std::move(it->second);
      gInspectorClients.erase(it);
    }
  }
  if (state) {
    // No call of `send` starts after this point.
    std::lock_guard<std::mutex> lock(state->mutex);
    state->closed = true;
    state->send = nullptr;
  }
  chamois_jsi_inspector_disconnect(client_);
  client_ = nullptr;
}

InspectorClient::~InspectorClient() {
  disconnect();
}

std::optional<facebook::jsi::Function> makePromiseRejectionTracker(facebook::jsi::Runtime& runtime) {
  IChamoisRuntime* chamois = asChamoisRuntime(runtime);
  if (chamois == nullptr) {
    return std::nullopt;
  }
  return static_cast<ChamoisJSIRuntime*>(chamois)->makePromiseRejectionTracker();
}

void drainInspector(facebook::jsi::Runtime& runtime) {
  if (IChamoisRuntime* chamois = asChamoisRuntime(runtime)) {
    chamois_jsi_inspector_drain(chamois->chamoisSwiftVm());
  }
}

void addInspectorConsoleMessage(
    facebook::jsi::Runtime& runtime,
    const char* type,
    const facebook::jsi::Value* args,
    size_t count,
    double timestampMs) {
  IChamoisRuntime* chamois = asChamoisRuntime(runtime);
  if (chamois == nullptr) {
    return;
  }
  std::vector<uint64_t> bits;
  bits.reserve(count);
  for (size_t i = 0; i < count; ++i) {
    bits.push_back(chamois->chamoisValueBits(args[i]));
  }
  chamois_jsi_inspector_console(chamois->chamoisSwiftVm(), type, bits.data(), bits.size(), timestampMs);
}

} // namespace chamois::jsi

extern "C" {

void* chamois_jsi_runtime_create(const ChJsiRuntimeConfig* config) {
  ChJsiRuntimeConfig cfg{};
  if (config) {
    cfg = *config;
  }
  return chamois::jsi::makeChamoisJSIRuntime(cfg).release();
}

void chamois_jsi_runtime_destroy(void* runtime) {
  delete static_cast<facebook::jsi::Runtime*>(runtime);
}

} // extern "C"
