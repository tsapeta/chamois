# LLP 0001: Binary ABI, NaN-Boxing, and IEEE-754 Determinism

**Type:** Spec
**Status:** Active
**Systems:** CChamoisABI, ChamoisCore, ChamoisAOT
**Author:** Tomasz Sapeta
**Date:** 2026-12-14
**Related:** LLP 0000, LLP 0002, LLP 0004

## Single Source of Truth

Every binary layout shared across Swift, the C bytecode interpreter (`Dispatch.c`), the native GC (`GC.c`), `JSON.c`, `RegExp.c`, and generated C11 AOT modules is defined once in `Sources/CChamoisABI/include/DispatchABI.h`:
- Value tags and encodings (`JSValue`, `SmallValue`)
- Cell kinds, flags, and 8-byte-aligned cage cell structs
- Inline cache structs (`ChPic4`, `ChByValEntry`)
- VM execution state (`ChVmState`) and slow-path vtable (`ChSlowOps`)

`ChamoisAOT` emits `#include "DispatchABI.h"` directly rather than duplicating struct definitions. Any edit to `ChVmState` or a cage cell layout requires rebuilding `CChamoisABI` and running the full test suite (including AOT parity tests) so Swift, C, and generated AOT stay layout-identical.

## NaN-Boxing and SmallValue

- **Registers (`JSValue`, 64-bit):** IEEE-754 doubles live unboxed; non-double values (SMIs, booleans, `null`, `undefined`, symbols, and 32-bit cage pointers) use quiet-NaN tag space. Canonical NaN is enforced so JS NaN bit patterns never collide with tagged pointers.
- **Heap slots (`SmallValue`, 32-bit):** Object slots, `PACKED_SV` arrays, and upvalue cells store compressed 32-bit `SmallValue` words holding 29-bit signed SMIs, immediates, or 8-byte-aligned 32-bit `HeapPtr32` cage offsets (box-on-demand `ChDoubleCell` for non-SMI doubles).
- **Zero-bit preservation:** `-0.0` and `NaN` must round-trip faithfully between `JSValue` and `SmallValue` (for example `-0.0` must box rather than collapse into integer `0`).

## Strict Aliasing and UBSan

All C11 code (`Dispatch.c`, `GC.c`, `JSON.c`, `RegExp.c`, `Platform.c`, and `AOTEmitter` output) must remain clean under Clang UndefinedBehaviorSanitizer:
- Use `memcpy` for `double <-> uint64_t` bit casts and for unaligned or cross-type cage memory accesses. Never type-pun through incompatible pointer casts.
- Cast to `uint32_t` or `uint64_t` for wrapping arithmetic or check bounds explicitly to prevent signed integer overflow UB.
- On macOS, AOT UBSan tests compile with `-fsanitize=undefined -fno-sanitize-recover=all`. On Linux and Windows, dynamically loaded AOT shared libraries use `-fsanitize=undefined -fsanitize-trap=undefined` because host executables do not export `__ubsan_handle_*` runtime symbols.

## IEEE-754 Determinism

`DispatchABI.h` emits `#pragma STDC FP_CONTRACT OFF` (`#pragma fp_contract(off)` on MSVC) directly so `CChamoisABI` guarantees no FMA contraction even without SwiftPM `unsafeFlags` (keeping semver tag resolution working for downstream packages). Clang AOT invocations (and `CHAMOIS_FAST_BUILD=1`) also pass `-ffp-contract=off -fno-fast-math`. Disabling FMA contraction and fast-math guarantees bit-identical IEEE-754 results (`-0.0`, `NaN`, rounding boundaries) between the C interpreter and C11 AOT across Apple Silicon, x86_64, Linux, and Windows.

## Platform ABI

- **Windows dispatch ABI:** `CH_HAVE_TAIL_DISPATCH` and `CH_PRESERVE_MOST` are disabled on `_WIN32` in `DispatchABI.h`. Apple and Linux arm64/x86_64 use 32-byte-aligned `preserve_none` + `musttail` tail-call dispatch; Windows uses the computed-goto loop under the standard Win64/ARM64 ABI.
- **DLL symbol export:** Emitted AOT module descriptors carry `CH_AOT_EXPORT` (`__declspec(dllexport)` on `_WIN32` unless `CH_AOT_STATIC_OBJECT` is defined, `__attribute__((visibility("default")))` on GCC/Clang).
- **OS header isolation:** `ChamoisPlatform.h` is a pure C11 header exposing no OS headers (`<windows.h>`, `<winsock2.h>`, `<pthread.h>`, `<sys/mman.h>` stay private inside `Platform.c` and `Sync.c`) so Swift's Clang importer never sees Win32/POSIX macro collisions.
