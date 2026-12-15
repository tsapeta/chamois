# LLP 0004: C11 AOT Soundness, Bailouts, and Static Archives

**Type:** Spec
**Status:** Active
**Systems:** ChamoisAOT, CChamoisABI, ChamoisVM
**Author:** Tomasz Sapeta
**Date:** 2026-12-14
**Related:** LLP 0000, LLP 0001, LLP 0002, LLP 0003

## Soundness Contract

C11 AOT compilation is strictly speculative and semantics-preserving:
- Every specialized AOT fast path (numeric dataflow, loop versioning, inline leaves, typed helpers, direct PICs) must carry a sound runtime guard and a clean fallback to the general path or interpreter slow path.
- Never omit overflow, NaN/`-0.0`, shape, prototype-epoch, array-kind, bounds, fuel, or exception checks unless statically proven invariant.
- Every AOT optimization must verify exact result parity against the bytecode interpreter under `evaluateAOT(..., ubsan: true)` and `heap.gcStress = true`.

## Alloc and Array Loop Bailouts

- **`AllocLoopOpt` (allocating-loop versioning):** Hoists nursery bump bounds, global loads, shapes, and upvalue cells out of counted loops with scalar promotion. If a guard fails mid-iteration (GC pressure, unexpected value tag, shape mismatch, or bailout), it must roll back any uncommitted nursery watermark advance and materialize promoted scalars back to registers before transferring to the generic loop body.
- **`ArrayLoopOpt` (untyped JS array loops):** Versions loops over untyped JS arrays into flat `double *` (`PACKED_DOUBLE`), exact `int64_t`/`double` (`PACKED_SV`), or pure `int64_t` bitwise (`PACKED_DOUBLE` and mixed `PACKED_SV` + `PACKED_DOUBLE`) loops guarded by array kind, length, and `picEpoch`. Any hole, non-numeric element, out-of-range double, length mutation, or integer overflow must bail out at the exact iteration index with zero duplicate side effects.

## Fast Leaf and Typed AOT

- **`FastLeaf`:** Emits speculative `always_inline` Pass-1 value/terminal-`SET_PROP` leaves, Pass-2 nested leaves (up to 3 calls to pure Pass-1 leaves, guarded by `vm->hasFuelLimit == 0`), inline constructor leaves, and `inlinit` initializer leaves (for `this.initialize.apply(this, arguments)` on fresh nursery instances). Constructor and initializer leaves must guard nursery capacity and roll back the nursery watermark (plus reset `shapeId = 0` and slots on `inlinit`) on bailout. Recursive AOT calls beyond `CH_AOT_MAX_DEPTH` must spill cleanly back to the interpreter frame stack to prevent native C stack overflow.
- **Virtual `arguments` and Own-Property CSE:** Functions whose `arguments` binding is only read via `.length` or indexed element loads avoid allocating an `arguments` object until a cold bailout requires materialization. Bitmask-gated own-property Load/Store CSE caches only own-slot PIC hits (`_hit == 1`) within flat register-scalarized functions (`nregs <= 24`, no `catch`) and flushes the mask on every safepoint, call, mutating store, slow path, and loop backedge.
- **TypeScript Level 2 (`UnboxedNum` and `TypedArrayLoopOpt`):** Uses TypeScript `: number` and `TypedArray` parameter/return annotations to emit unboxed `double`/`int32_t` helpers and SIMD-friendly compute loops. Because TypeScript types are erased and callers may still pass untyped JS values, entry guards must verify numeric tags or `TypedArray` element kinds/backing lengths and fall back cleanly when violated.

## Static AOT and PGO

- `chamois compile-aot` compiles C11 AOT into linkable `.o` / `.a` archives with `-DCH_AOT_STATIC_OBJECT=1` and a `__attribute__((constructor))` initializer calling `chamois_register_static_aot_module(&<prefix>_module)` (stored in a thread-safe linked registry in `AotHelpers.c`).
- `JSVM.loadModule` and `JSVM.loadMappedModule` automatically match registered static AOT modules by 64-bit bytecode `contentHash` (`CH_AOT_STATIC_OBJECT`), requiring zero `dlopen` on App Store iOS/macOS.
- `--pgo <file.cpuprofile>` filters compilation to hot functions via `buildPGOCompileMask` (cold functions stay in the bytecode interpreter).
- `--aot-size` (`sizeMode: true`) emits `#define CH_AOT_SIZE_MODE 1`, compiles with `-Os`, and outlines shared inline PIC helpers to shrink binary footprint. Standard `-O3` builds on Apple arm64 pass `-mno-outline` so Clang's MachineOutliner does not pull hot-path sequences into distant stubs across large bundles.
