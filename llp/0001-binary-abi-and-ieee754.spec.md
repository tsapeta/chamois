# LLP 0001: Binary ABI, NaN-Boxing, and IEEE-754 Determinism

**Type:** Spec
**Status:** Active
**Systems:** CChamoisABI, ChamoisCore, ChamoisAOT
**Author:** Tomasz Sapeta
**Date:** 2026-12-25
**Related:** LLP 0000, LLP 0002, LLP 0004

## Single Source of Truth

Every binary layout shared across Swift, the C bytecode interpreter (`Dispatch.c`), the native GC (`GC.c`), `JSON.c`, `RegExp.c`, and generated C11 AOT modules is defined once in `Sources/CChamoisABI/include/DispatchABI.h`:
- Value tags and encodings (`JSValue`, `SmallValue`)
- Cell kinds, flags, and 8-byte-aligned cage cell structs
- Inline cache structs (`ChPic4`, `ChByValEntry`)
- VM execution state (`ChVmState`), 64-byte `ChCallFrame` (with per-frame `tryStacks` out-of-line in `ChVmState.tryStacks` indexed by `frameIdx * CH_MAX_TRY_DEPTH`, caller `regs`/`fm` derived from `(fp - 1)` on return, and `CH_FRAME_LIVE_MASK_FLAG` bit 31 in `ChCallFrame.pad` indicating that bits `0..30` hold an exact live-register bitmask for GC scanning), `ChFuncMeta` (including `leafKind`/`leafAux` for zero-frame interpreter leaf functions and constructors), `regExpPristineEpoch` (epoch-cached pristine `RegExp.prototype` fast-path guard), `ChCtorInitCacheEntry` (`ctorInitCache[32]` direct-mapped cache for forwarding constructor wrappers), slow-path vtable (`ChSlowOps`), and variable-length bytecode word-count decoding (`ch_insn_word_count` for `CH_OP_SWITCH_INT` / `CH_OP_SWITCH_STR` tables). Every `ChCallFrame` push/init site across Swift, C, AOT, and JIT (and every `CH_FRAME_LIVE_MASK_FLAG` AOT return) must clear `pad = 0` so no reused frame slot can inherit a stale live-register bitmask. Binary ABI changes bump `CH_AOT_ABI_VERSION` (currently `8u`).

`ChamoisAOT` emits `#include "DispatchABI.h"` directly rather than duplicating struct definitions. Any edit to `ChVmState` or a cage cell layout requires rebuilding `CChamoisABI` and running the full test suite (including AOT parity tests) so Swift, C, and generated AOT stay layout-identical.

## NaN-Boxing and SmallValue

- **Registers (`JSValue`, 64-bit):** IEEE-754 doubles live unboxed; non-double values (SMIs, booleans, `null`, `undefined`, symbols, and 32-bit cage pointers) use quiet-NaN tag space. Canonical NaN is enforced so JS NaN bit patterns never collide with tagged pointers.
- **Heap slots (`SmallValue`, 32-bit):** Object slots, `PACKED_SV` arrays, and upvalue cells store compressed 32-bit `SmallValue` words holding 29-bit signed SMIs, immediates, or 8-byte-aligned 32-bit `HeapPtr32` cage offsets (box-on-demand `ChDoubleCell` for non-SMI doubles). Every `CH_CELL_BOXED_DOUBLE` write across Swift, C, and AOT stores canonical NaN bits (`CH_CANON_NAN_BITS`) so unpack paths read the 64-bit IEEE-754 payload directly without re-canonicalization.
- **Zero-bit preservation:** `-0.0` and `NaN` must round-trip faithfully between `JSValue` and `SmallValue` (for example `-0.0` must box rather than collapse into integer `0`).

## String Inline Pad

`ChStringInlineCell` carries a 32-bit `pad` field at offset 12, initialized to `0` at every allocation site in Swift, C, C++ JSI, GC string-inlining promotion, and AOT codegen:
- **Non-ASCII strings (`(flags & CH_FLAG_ASCII) == 0`):** `ch_string_utf16_len` lazily caches the UTF-16 code-unit length in `pad`.
- **Non-empty ASCII strings (`(flags & CH_FLAG_ASCII) != 0 && header.extra > 0`):** `ch_string_utf16_len` returns `header.extra` immediately without reading or writing `pad`, so `pad` caches the string's global `AtomTable` ID (`>= 1`, `0` = uncached). `JSVM.allocStringFromAtom`, `JSVM.internAtomFromAsciiString`, and `JSVM.cacheAsciiInlineAtom` stamp `pad`, allowing dynamic `obj[key]` / `obj[key] = val` paths (`ch_interp_byval_get_fast`, `ch_interp_byval_set_fast`, `ch_tc_get_elem_slow`, `ch_tc_set_elem_slow`) to probe `megaGetCache`, `absentCache`, and `megaSetCache` in O(1) for ASCII keys of any length.
- **Snapshot and checkpoint coherence:** Minor and major GC copy `pad` with the cell; `VMCheckpoint.rollback`, `fork`, and `.chsnap` restore the compacted old-gen heap cage and `AtomTable` together, so cached atom IDs in `pad` never outlive an `AtomTable` rewind.

## String UTF-16 Decode Cache

A string is WTF-8 bytes. An ASCII string indexes by byte, but a read of one UTF-16 code unit of a non-ASCII string (`s.charCodeAt(i)`, `s[i]`, `codePointAt`, `at`) has no direct path: `JSVM.readStringUTF16` decodes the full string. A loop over a string of n code units then does n decodes, and the time is quadratic.

- `JSVM.utf16DecodeCache` holds the code units of the two strings that `readStringUTF16` decoded last, so such a loop decodes the string one time. Two entries permit a loop that reads two strings.
- The key of an entry is the raw value of the string (its cage offset). A string cell never changes its bytes (`LLP 0002#string-append-buffers`), so an entry is correct while the cell is alive and does not move.
- A GC can move or free the cell and give the offset to a different string. So `visitRoots` and `visitRootsFast` drop the entries in each minor and major GC (`clearUTF16DecodeCache`), as they drop the for-in and `Object.keys` caches. `resetEphemeralCachesForSnapshot` drops them before a checkpoint, a rollback, or a snapshot.
- Strings of less than `utf16DecodeCacheMinBytes` (64) bytes get no entry. The C fast paths read only ASCII strings and do not use the cache.

## String Keys

Two JavaScript strings are equal only when their code units are equal. Swift `String` compares by canonical equivalence: `"\u{e9}"` and `"e\u{301}"` are equal in Swift and different in JavaScript. So sets and dictionaries that have JavaScript strings as keys (string constants of `.chbc` files, the RegExp cache, `Symbol.for`, lists of property names) use `UTF8Key`, which compares the UTF-8 bytes. `String` keys are only for names that Chamois itself defines.

## Strict Aliasing and UBSan

All C11 code (`Dispatch.c`, `GC.c`, `JSON.c`, `RegExp.c`, `Platform.c`, and `AOTEmitter` output) must remain clean under Clang UndefinedBehaviorSanitizer:
- Use `memcpy` for `double <-> uint64_t` bit casts and for unaligned or cross-type cage memory accesses. Never type-pun through incompatible pointer casts.
- Cast to `uint32_t` or `uint64_t` for wrapping arithmetic or check bounds explicitly to prevent signed integer overflow UB.
- On macOS, AOT UBSan tests compile with `-fsanitize=undefined -fno-sanitize-recover=all`. On Linux and Windows, dynamically loaded AOT shared libraries use `-fsanitize=undefined -fsanitize-trap=undefined` because host executables do not export `__ubsan_handle_*` runtime symbols.

## IEEE-754 Determinism

`DispatchABI.h` emits `#pragma STDC FP_CONTRACT OFF` (`#pragma fp_contract(off)` on MSVC) directly so `CChamoisABI` guarantees no FMA contraction even without SwiftPM `unsafeFlags` (keeping semver tag resolution working for downstream packages). Clang AOT invocations (and `CHAMOIS_FAST_BUILD=1`) also pass `-ffp-contract=off -fno-fast-math`. Disabling FMA contraction and fast-math guarantees bit-identical IEEE-754 results (`-0.0`, `NaN`, rounding boundaries) between the C interpreter and C11 AOT across Apple Silicon, x86_64, Linux, and Windows.

## Number Text

`ch_dtoa_ecma` (`NumberText.h`) is the only code that writes the digits of a number that is not an integer, for `String(x)`, templates, `JSON.stringify`, and compiled code. The result is the shortest decimal that reads as the same double, and of all shortest decimals the nearest one (ECMA-262 Number::toString). Two algorithms give these digits, and both must give the same result for each number that both can do:

- **Short decimals:** `d * 10^k` is rounded to an integer `m` with at most 15 digits, and `m / 10^k` must be exactly `d`. Both operations have at most one rounding, because `10^k` is exact for `k <= 22`. Two different decimals with at most 15 digits never read as the same double, so `m` without its trailing zeros is the shortest decimal. The most frequent case, a number below `10^8` with at most 6 decimals, is a separate first step with `k = 6` that writes the parts before and after the point directly.
- **All other numbers:** Schubfach, with a table of 128-bit powers of ten.

`ch_js_math_pow` is the only power function (`**`, `Math.pow`, constant arguments in compiled code). It computes squares as `x * x` and square roots with `sqrt`, as fdlibm does. The `pow` of a C library can differ from these exact results in the last bit.

`toFixed` takes the larger magnitude when two results are equally near (`(2.5).toFixed(0)` is `3`, and `(-2.5).toFixed(0)` is `-3`). `printf` takes the even result. So `fixedDecimalText` finds these numbers first: a number with `k` bits after the binary point is in the middle of two results only for `k - 1` decimals. The C path of `toFixed` returns to Swift for numbers near the middle.

## RegExp Tiers

`RegExp.c` runs a pattern in the first tier that accepts it. Each tier must give the same match and the same captures as the backtracking machine (tier 2), which is the reference:

- **Tier 0:** literals, one character class, and linear patterns (`ChReLinear`). A pattern is linear when it is a sequence of character sets with repeat counts and when no loop can stop early: the next steps, up to the first step that must match, do not accept a character of the loop. Then one pass finds the match, and there is no backtracking. A linear pattern that ends with `$` runs from the end of the text when the same rule is true in that direction. `linear_compile` has the rules for lazy loops, `\b`, and `\B`.
- **Tier 1:** a bounded ASCII DFA (up to 255 states) for patterns without captures or as a leftmost-start filter, with a 64-state bit-parallel Glushkov NFA fallback (`ChRegexBitNfa`) when subset construction exceeds the DFA limit or the pattern uses lazy quantifiers or larger bounded repeats (up to 64 character positions). The bit-parallel NFA runs unanchored searches in O(N) time (forward scan with NEON/`memchr` first-byte skipping plus reverse Glushkov scan for the exact leftmost start) and reports `exact_end` only when every match has a fixed length or acceptance occurs exclusively at `$`.
- **Tier 2:** the backtracking machine.

There is one machine for ASCII strings, one for WTF-8 (all characters up to U+FFFF), and one for UTF-16. A pattern without the flags `u` and `v` reads code units, so the two halves of a surrogate pair are two characters. ICU cannot do this, because it reads the pair as one character. So such patterns run in C for all strings:

- `JSRegExpCompiler.nativePattern` writes each code unit that is not ASCII as a `\uXXXX` escape before the C compiler reads the pattern.
- When a class has explicit code units that are not ASCII, or the flag `i` is used with a letter that is not ASCII, the masks of the first program do not have enough information. `ch_re_compile` then makes a second program (`ChRegex.wide`), whose classes have ranges of code units (`RE_NA_RANGES`). Only the UTF-16 machine runs it. The first program still runs for ASCII strings.
- `re_case_runs` is the Canonicalize operation of ECMA-262 for the flag `i` without `u`. A class gets all code units that have the same canonical code unit as one of its members (`ranges_close_over_case`), so the machine needs no case conversion.

- **Syntax check:** a constructor must throw the `SyntaxError`, but the C compiler accepts some patterns that are not valid. `ch_re_scan_simple` checks frequent patterns (ASCII, at most 256 bytes, no `u` or `v`, no named groups, backreferences, lookbehinds, or modifiers) and counts their captures in one pass. For all other patterns, `JSRegExpCompiler.Translator` checks the syntax while it translates the pattern for ICU. The scan can refuse a valid pattern, but it must never accept one that is not valid. The C compiler runs at the first match, and a pattern from the scan gets its translation for ICU only when ICU must run it.
- **A quantifier after a lookahead** (Annex B, only without `u` and `v`): an optional iteration that matches no characters fails, so `(?=a)*` and `(?=a)?` match nothing and set no capture, and `(?=a)+` and `(?=a){2}` are `(?=a)`. The C parser and the translation for ICU (which refuses such a quantifier) both use this rule.

ICU runs only the patterns that the C compiler refuses (mainly with `u` or `v`), and matches that reach `CH_RE_DEFAULT_MAX_STEPS` or `CH_RE_MAX_BACKTRACK`. These limits are high on purpose: ICU is not faster for a match with many steps, and at its own stack limit it finds no match.

## Source Positions and Debugger Markers

- **Position tables:** The compiler emits one `Stmt.sourcePos` marker for each statement, and `SourcePositionTable` records `(pc, line, column)` for the first instruction of the statement. A function declaration is hoisted, so it gets no table entry and no debugger marker: a breakpoint on its line moves to the next statement, and a step does not stop on it. Compiler passes that move, insert, or remove instructions must keep `pc` values of the table correct.
- **Frame ip:** The interpreter increments `ip` when it reads an instruction. The ip of the top frame is `ChVmState.curIp`, which `ch_sync_before_slow` stores before each slow call; the ip of a lower frame is the `savedIp` of the frame above it. So `ip - 1` is always in the instruction that the frame runs (`JSVM.framePc`). Code that calls out of the interpreter without `ch_sync_before_slow` gives wrong lines in `Error.stack`. Frames of AOT and JIT code have no ip and no line. A frame that started in the cold tier of a file-mapped module keeps its ip in the raw code of the file after its function becomes warm (`LLP 0003#pic-invalidation-and-epochs`), so `JSVM.framePc` and the pc of a debug event (`ch_frame_pc`) also accept an ip in that code (`JSVM.rawCodePc`).
- **Debugger markers:** `CH_OP_NOP` with operand A = `CH_NOP_STATEMENT` marks the start of a statement, and A = `CH_NOP_DEBUGGER_STMT` is a `debugger;` statement. The interpreter calls `ChVmState.debugHook` for a marker only when `CH_DEBUG_FLAG_DEBUGGER` is set, and reports the pc of the marker, which is the pc that the position table has for the statement. Statement markers exist only in code that was compiled with `debugStatements: true`. AOT and JIT code ignore the operand, and the JIT compiles no function while the debugger flag is set. Superinstruction fusion must not rewrite a `CH_OP_NOP`: `JSVM.resolveBreakpointLocations` finds markers by their opcode and operand.
- **Debug flag writes:** A debugger client asks for a pause from a thread that does not run the VM, so each write of `ChVmState.debugFlags` is one atomic operation (`ch_vm_debug_flags_set`, `ch_vm_debug_flags_clear`). A plain `|=` or `&=` on the VM thread can lose the bit that the second thread set. The interpreter reads the field with a plain load. `ChVmState.debugHook` is set when the VM is made and is never cleared, so the second thread writes only the flags. `CDPSession` sets `CH_DEBUG_FLAG_DEBUGGER` for each command that it queues and clears it at the next debug event when no client needs events, so a VM with no debugger client pays for no marker.
- **Function ids of debug events:** A debug event reports `ChCallFrame.fnId`, an index into `ChVmState.funcs`. A function of a file-mapped module gets that index when it first runs, so breakpoints use the id that the module gives (`LoadedModule.baseFnId` + local id, `JSVM.debugCanonicalFunctionId`).
- **`.chbc` debug sections:** The position tables are an optional section after the UTF-8 blob, with magic `BytecodeModule.debugSectionMagic` (`CHBCDBG\x01`). Functions compiled with `debugStatements: true` or containing a `debugger;` statement also emit a cold `DebugScopeTable` (local register live ranges, boxing/spilling/const flags, and upvalue names) serialized in an optional trailing section with magic `BytecodeModule.debugLocalsSectionMagic` (`CHBCLOC\x01`). Both sections are excluded from `contentHash`, stripped by `BytecodeModule.withoutSourcePositions()` (`--strip-debug`), and ignored by readers that do not need them. A stack frame of code without positions prints the code address (word offset in the code section), which `BytecodeModule.sourceMapJSON` maps back to the source.
- **Pause on exceptions:** `ChVmState.exceptionPauseMode` (`CH_DEBUG_EXC_NONE`, `CH_DEBUG_EXC_UNCAUGHT`, `CH_DEBUG_EXC_ALL`) controls whether the interpreter reports `CH_DEBUG_EVENT_EXCEPTION_CAUGHT` / `CH_DEBUG_EVENT_EXCEPTION_UNCAUGHT` before unwinding a frame. `ChVmState.exceptionPauseReported` de-duplicates pauses across nested native calls (such as `Array.prototype.map`) and is cleared when a JS `throw` executes, when a JS `catch` handler takes over, when a fresh Swift-originated error is raised, or when top-level JS exits. `ch_handle_exception_debug_event` roots `vm->exception` in a `ChRootBlock` across the debug callback so DevTools evaluations and GCs during the pause cannot clobber or move the thrown value.
- **Call depth:** A call that needs more frames or registers than the VM has (`frameStackCapacity`, default 8,192 frames; `regStackCapacity`, default 262,144 registers) throws a catchable `RangeError`. The interpreter, AOT code, and JIT code must all report this case as a `RangeError`, never as memory access past the stacks. Host-call recursion (`JSVM.callLocked` and `ArraySort`) also checks `nativeStackIsLow()` against the OS thread stack bounds so small secondary threads (such as 512 KiB macOS cooperative worker threads) throw `RangeError` before hitting the stack guard page (`SIGBUS`). C code that calls script code (`ch_interp_nested_call_overflows`: array methods, `sort`, generators) does the same check. Both check from the fourth nested level on: without optimization, one level of the fallback interpreter uses about 25 KiB, so a 256 KiB stack ends at level 11.
- **Proper tail calls (`CH_OP_TAIL_CALL = 67`):** Every `CH_OP_TAIL_CALL a, b, c` (`callee = regs[b]`, `thisVal = regs[b+1]`, `args = regs[b+2..b+1+c]`) is followed by a trailing `CH_OP_RET a` in canonical bytecode. In the C interpreter (`ch_interp_tail_call_frame` in `Dispatch.c` / `DispatchTail.h`), when `fp != entryFp`, `(fp->newTarget & CH_CONSTRUCT_FRAME_BIT) == 0`, and the callee is a same-realm non-constructor JS closure (with `aotFn == NULL` or `vm->aotDepth >= CH_AOT_MAX_DEPTH`), the interpreter reuses `fp` in place: it preserves `savedIp`/`savedIcs`/`dstReg`, resets `frameBase = (fp - 1)->regs + vm->funcs[(fp - 1)->fnId].numRegs`, copies the arguments to `fp->argPtr = frameBase` and sets `fp->regs = frameBase + argc` (which matches both `GC.c`'s `ch_gc_evacuate_frames` and `JSVM.visitRoots` scanning of `argPtr < regs`), resets `tryDepth = 0`, and jumps directly to `cfm->code`. Non-reusable frames (`entryFp`, `new F()`), native/bound/proxy callees, and JIT/AOT calls below `CH_AOT_MAX_DEPTH` execute as `CH_OP_CALL_THIS` and fall through to the trailing `CH_OP_RET a` (deep JIT/AOT tail recursion hits `CH_AOT_MAX_DEPTH` and transitions into O(1) interpreter tail calls).
- **Fuel exhaustion vs JS exceptions:** `VMError.outOfFuel` (`CH_DISPATCH_BUDGET`) is non-catchable by JS `try`/`catch`. Every C-to-Swift slow-path callback in `SlowPaths.swift` MUST route errors through `handleSlowError` so `VMError.outOfFuel` never degrades into a catchable `CH_DISPATCH_THROW`.
- **What uses fuel:** Each step back in a loop and each call instruction costs one unit. A function that starts without a call instruction costs one unit in `JSVM.callLocked`: getters and constructors of AOT code, and callbacks of builtins. Without this, getters that read other getters could run without a limit. Calls of the host cost nothing, so the host can still call a small function after the budget is used up. A path in C that runs a function without its instructions (an inline getter, a pure callback) must not run while `hasFuelLimit` is set.

## Array Element Storage

A `CH_CELL_ARRAY` keeps its elements in two places. The dense storage (`ChSmallValueArrayCell` or `ChDoubleArrayCell`) has the indices below its `len`, with `CH_SV_EMPTY` for a hole. All other elements, and the named properties, are properties of the expando object of the array (`CH_FLAG_ARRAY_HAS_PROPS`).

- **A value in the dense storage is always the current value of the element.** When an element is a property of the expando object (an accessor, or an element that is read-only, hidden, or not configurable), its slot in the dense storage is a hole. So code that reads an element looks at the dense storage first, for all arrays, and needs the expando object and the prototype only for a hole or an index above `len`. Without this rule, `for...of` and destructuring read old values. `defineOwnProperty` and deletes use `clearDenseElement`, and `sealObject` moves all elements to the expando object and sets `len` to 0.
- A frozen array keeps its elements in the dense storage and gets no expando object: `CH_FLAG_FROZEN` makes the elements and `length` read-only. So each write of an element or of `length`, in C, Swift, JIT, and AOT code, must test this flag, and `CH_FLAG_NON_EXTENSIBLE` for a new element. `getOwnPropertyAttrs` gives the attributes of the elements from the flag.
- `length` (`header.extra` of the array cell) can be larger than the `len` of the storage: after `arr.length = n`, or for `new Array(n)` with a very large `n`, which has no storage at first (`storage == 0`). Code that reads elements from the storage must compare the index with `len`, not with `length`.
- `JSVM.arrayStoresDensely` decides where a store goes. An index goes to dense storage when it is below `CH_ARRAY_DENSE_LIMIT` (2^26), the element is not a property of the expando object, and the store adds at most 4,096 holes after the dense elements. For an index below 65,536 on an array with storage, the 4,096 is counted from `length`. So an array that script code fills from index 0 stays dense at all sizes, and a store far after the elements does not allocate storage for the gap.
- `arraySetDenseElement` and `arrayPush` fill the gap up to the index or `length` with holes. Call them only when `arrayStoresDensely` is true for the index, or for an array that the caller made dense itself.
- `new Array(n)` gets dense storage full of holes for `n` up to 2^20 (`JSVM.denseArrayPreallocLimit`).
- An `Array.prototype` builtin visits a long receiver by its index keys only when the receiver is sparse (`JSVM.iteratesSparsely`). An array with most of its indices in dense storage, a typed array, and a proxy use the loop over each index.
- `ChCallFrame.argc` has 16 bits. A call with more than 65,535 arguments (from `apply` or a spread) throws a `RangeError`.

## Platform ABI

- **Windows dispatch ABI:** `CH_HAVE_TAIL_DISPATCH` and `CH_PRESERVE_MOST` are disabled on `_WIN32` in `DispatchABI.h`. Apple and Linux arm64/x86_64 use 32-byte-aligned `preserve_none` + `musttail` tail-call dispatch; Windows uses the computed-goto loop under the standard Win64/ARM64 ABI.
- **DLL symbol export:** Emitted AOT module descriptors carry `CH_AOT_EXPORT` (`__declspec(dllexport)` on `_WIN32` unless `CH_AOT_STATIC_OBJECT` is defined, `__attribute__((visibility("default")))` on GCC/Clang).
- **OS header isolation:** `ChamoisPlatform.h` is a pure C11 header exposing no OS headers (`<windows.h>`, `<winsock2.h>`, `<pthread.h>`, `<sys/mman.h>` stay private inside `Platform.c` and `Sync.c`) so Swift's Clang importer never sees Win32/POSIX macro collisions.
