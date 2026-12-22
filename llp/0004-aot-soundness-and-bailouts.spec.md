# LLP 0004: C11 AOT and Opt-In ARM64 JIT Soundness, Bailouts, and Static Archives

**Type:** Spec
**Status:** Active
**Systems:** ChamoisAOT, CChamoisABI, ChamoisVM
**Author:** Tomasz Sapeta
**Date:** 2026-12-16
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

- **`FastLeaf`:** Emits speculative `always_inline` Pass-1 value/terminal-`SET_PROP` leaves, Pass-2 nested leaves (up to 3 calls to pure or terminal-mutating Pass-1 leaves, guarded by `vm->hasFuelLimit == 0`), inline constructor leaves (2-pass, supporting `new Array()`/`new Array(n)` and 1 nested `CONSTRUCT`), `inlinit` initializer leaves (for `this.initialize.apply(this, arguments)` on fresh nursery instances), and shared `CH_NOINLINE` forwarding constructor wrappers (`inlwrap3`/`inlwrapN`, bounded to nesting depth 1 via a call-flag bit while verifying pristine `Function.prototype.apply` and active realm on every lookup). Also supports inline pure/terminal native calls (`Math.*` including `Math.pow`, `String.prototype.charCodeAt`, terminal `Array.prototype.push`/`pop`), backward `mustBail` dead-branch pruning, and intra-block `(obj, shape)` plus plain-object property load CSE (guarded by `_koOff != 0` so non-plain `HostObject` fast getters are never reused across reads). Constructor, initializer, and allocating leaf helpers must guard nursery capacity and roll back the nursery watermark (plus reset `shapeId = 0` and slots on `inlinit` when called from `emitFusedApplyArguments`) on bailout. Recursive AOT calls beyond `CH_AOT_MAX_DEPTH` must spill cleanly back to the interpreter frame stack to prevent native C stack overflow.
- **Register-passing AOT leaf ABI (`CH_AOT_ABI_VERSION 2u`):** Call-free small leaf functions (`nregs <= 24`, `params <= 4`, `effectiveCodeCount <= 120`, no calls/construct/throw/`try`/`arguments`/`new.target`) emit a secondary `ChAotRegFn` entry (`_reg_<id>`) returning `ChAotRegRet` (`status`, `value`) directly in registers without pushing a `ChCallFrame` on the hot path; cold slow paths materialize the frame lazily via `CH_ENSURE_FRAME()` and reload `this` after any GC safepoint. Function pointers live in a lazily allocated `ChVmState.funcAotRegFns` side table (preserving `sizeof(ChFuncMeta) == 96` and zero allocation in pure interpreter VMs). Monomorphic calls to non-`arguments` AOT callees skip dead register-stack argument spills.
- **Large-function hot-register promotion and direct builtin fast paths:** Functions exceeding the full register-scalarization cap (`nregs > 40`, no `try`/`catch`) promote up to 16 loop-weighted hot registers into C locals with exact reload/spill at safepoints. AOT emits direct pre-spill fast paths for `Array.prototype.indexOf`/`includes`, `RegExp.prototype.test`/`exec`/`replace` (with dead-result `exec` elision preserving `lastIndex` and non-global DFA fast path), and `__ch_to_prop_key`. AOT Clang invocations pass `-fno-builtin-sin` and `-fno-builtin-cos` to prevent libm sincos transformations from diverging from host `sin`/`cos`.
- **Virtual `arguments` and Own-Property CSE:** Functions whose `arguments` binding is only read via `.length` or indexed element loads avoid allocating an `arguments` object until a cold bailout requires materialization. Bitmask-gated own-property Load/Store CSE caches only own-slot PIC hits (`_hit == 1`) within flat register-scalarized functions (`nregs <= 40`, no `catch`, and skipped on functions backed by a `FastLeaf` or `CtorLeaf` helper so warmup invocations always populate every IC site) and flushes the mask on every safepoint, call, mutating store, slow path, and loop backedge.
- **TypeScript Level 2 (`UnboxedNum` and `TypedArrayLoopOpt`):** Uses TypeScript `: number` and `TypedArray` parameter/return annotations to emit unboxed `double`/`int32_t` helpers and SIMD-friendly compute loops. Because TypeScript types are erased and callers may still pass untyped JS values, entry guards must verify numeric tags or `TypedArray` element kinds/backing lengths and fall back cleanly when violated.

## Static AOT and PGO

- `chamois compile-aot` compiles C11 AOT into linkable `.o` / `.a` archives with `-DCH_AOT_STATIC_OBJECT=1` and a `__attribute__((constructor))` initializer calling `chamois_register_static_aot_module(&<prefix>_module)` (stored in a thread-safe linked registry in `AotHelpers.c`).
- `JSVM.loadModule` and `JSVM.loadMappedModule` automatically match registered static AOT modules by 64-bit bytecode `contentHash` (`CH_AOT_STATIC_OBJECT`), requiring zero `dlopen` on App Store iOS/macOS.
- `--pgo <file.cpuprofile>` filters compilation to hot functions via `buildPGOCompileMask` (cold functions stay in the bytecode interpreter).
- `--aot-size` (`sizeMode: true`) emits `#define CH_AOT_SIZE_MODE 1`, compiles with `-Os`, and outlines shared inline PIC helpers to shrink binary footprint. Standard `-O3` builds on Apple arm64 pass `-mno-outline` so Clang's MachineOutliner does not pull hot-path sequences into distant stubs across large bundles.

## Opt-In ARM64 Runtime JIT

`Sources/CChamoisABI/JIT.c` provides a strictly opt-in ARM64 runtime JIT compiler that tiers up warm functions directly from bytecode and live `ChPic4` inline caches:

- **Platform gating and hosts without a JIT:** Active only when `CH_ENABLE_JIT=1` on macOS and Linux ARM64 (`!TARGET_OS_IPHONE`, `!_WIN32`); iOS, tvOS, visionOS, watchOS, and Windows compile to tiny no-op stubs (`chamois_jit_is_supported() == 0`) with zero `MAP_JIT` or executable page allocations. Disabled at runtime unless `JSVM.jitEnabled = true` (`--jit`), gated in the interpreter via `vm->debugFlags & CH_DEBUG_FLAG_JIT` so default VMs pay zero dispatch overhead.
- **Dual-entry ABI & code arenas:** Compiled code lives in VM-scoped executable chunks (`MAP_JIT` with `pthread_jit_write_protect_np` + `sys_icache_invalidate` on Apple; W^X `mmap`/`mprotect` on Linux) and exports two entries: the standard `ChAotFn` ABI at `+0` bytes and a fast JIT-to-JIT entry at `+128` bytes (`CH_JIT_FAST_ENTRY_BYTES`) that reuses pinned VM registers (`x19`, `x23`, `x26`, `x27`, `x28`) and returns `(status in w0, value in x1)`.
- **Metadata ownership & `VMCheckpoint` invalidation:** JIT entries set `CH_FUNC_FLAG_JIT` (`0x80`) in `ChFuncMeta.pad0` to distinguish VM-private JIT code pointers from process-wide static/dynamic AOT modules. Because JIT code bakes VM-local shapes/PICs and points into a VM's private `ChJitState` arena, `VMCheckpoint` capture strips `CH_FUNC_FLAG_JIT` and clears `aotFn`, and rollback/restore calls `chamois_jit_reset(vm)` so stale or foreign JIT pointers are never invoked across rollbacks or forked VMs.
- **GC safety, loop BCE, and speculative inlining bailouts:**
  - Inline nursery allocations (`NEW_OBJECT`, `NEW_ARRAY`, `ARRAY_PUSH`, `NEW_CLOSURE`, `CONSTRUCT`, `new Array()`) guard `gcStress == 0` and nursery bounds, emit old-to-nursery write barriers when storing into containers, and roll back the nursery watermark atomically on constructor-inlining bailouts.
  - Intra-basic-block object/shape/`this` caching (`x21`/`w24`) and hot/cold `coldB` PIC splitting flush at every safepoint, call, and mutating store so moving minor/major GC never sees stale cage offsets or pointers.
  - Tier A (up to 26-register integer promotion) and Tier B / Dual-Domain loops guard array kind, length, preheader linear-IV BCE bounds, and `picEpoch`, materializing unboxed registers back to NaN-boxed frame slots at exact iteration indices on bailout.
  - Speculative monomorphic/polymorphic leaf and constructor inlining guards callee identity, active realm, plain function prototype, `CH_FUNC_FLAG_JIT`, and fuel budgets, falling back cleanly to the general call path or interpreter.
  - Every JIT optimization must preserve exact parity with the bytecode interpreter under `gcStress = true`, small-nursery OOM rollbacks, mid-flight minor/major GC, fuel limits, `VMCheckpoint` rollback/fork, and Test262 (`--jit --fuel 0`).
