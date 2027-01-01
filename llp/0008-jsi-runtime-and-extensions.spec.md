# LLP 0008: JSI Runtime Bridge, Handle Pool, and Host Extensions

**Type:** Spec
**Status:** Active
**Systems:** ChamoisJSI, CChamoisJSI, ChamoisVM, CChamoisABI
**Author:** Tomasz Sapeta
**Date:** 2026-12-17
**Related:** LLP 0000, LLP 0001, LLP 0002, LLP 0003, LLP 0005

## Overview

`Sources/CChamoisJSI/` and `Sources/ChamoisJSI/` expose Chamois as a `facebook::jsi::Runtime` (gated behind `CHAMOIS_ENABLE_JSI=1`) alongside Chamois-specific extensions via `IChamoisRuntime` (`chamois::jsi::defineLazyProperties`, `createClass`, `defineProperties`, and `createObjectWithProperties`). The C++ runtime calls into Swift through `ChJsiBridgeOps` for slow paths and touches `ChVmState` directly for inline fast paths when `!gcStress_ && threadSafetyMode_ == 0`.

## Single-Owner Handle Pool and Teardown

`ChJsiHandlePool` (`Sources/CChamoisJSI/ChamoisJSIRuntime.cpp`) backs all `jsi::Value` pointer types, `jsi::PropNameID`, and `jsi::WeakObject` handles in 256-slot chunks (`Chunk`).

**Invariants:**

1. **Single ownership per pooled slot.** Every `clone*` method (`cloneSymbol`, `cloneBigInt`, `cloneString`, `cloneObject`, `clonePropNameID`) allocates an independent `ChJsiHandle` slot rather than refcounting a shared slot. Consequently, `ChJsiHandle::invalidate()` runs at most once per allocation lifetime and never races with another thread's `invalidate()` on the same slot. Do not reintroduce shared atomic refcounting without re-proving cross-thread release safety.
2. **Zero-atomic JS-thread recycle vs lock-free cross-thread release.** `thread_local ChJsiHandlePool* tlActiveFastPool` is scoped by `FastPoolThreadGuard` around JS entry points (`evaluateJavaScript`, `evaluatePreparedJavaScript`, `call`, `callAsConstructor`, `drainMicrotasks`) only when `!lockedAlloc_` (mode 0). When `invalidate()` runs with `tlActiveFastPool == pool`, it stores `alive = 0` (`memory_order_relaxed`) and pushes the slot onto `pool->free_` with zero atomics or fences; `allocValue` and `allocPropNameID` pop `free_` inline when `!lockedAlloc_`. From any other thread (or outside an active JS scope, or during runtime teardown), `invalidate()` stores `alive = 0` (`memory_order_release`) and pushes onto the lock-free `released_` stack via CAS (`pool->release`), which `allocSlotSlow` drains lazily with `released_.exchange(nullptr, memory_order_acquire)`.
3. **WeakObject release happens outside `lock_`.** A released `HandleKind::WeakObject` slot stays counted in `liveSlots_` on `free_`/`released_` until `allocSlotSlow` reuses it or `detachRuntimeAndRelease` finishes it; Swift `releaseWeakObject` is called only after dropping `lock_` because GC holds the VM lock before taking `lock_`.
4. **Deterministic 5-step runtime teardown (`~ChamoisJSIRuntime`).** Teardown must preserve this exact order so handles held by `HostObject`/`HostFunction`/`NativeState` destructors or outliving the runtime never touch a freed VM or pool:
   1. Clear `ops_.setFinalizeCallbacks`, null `vmState_->visitJsiHandles`, `jsiHandlePool`, `jsiHostCallFast`, `jsiHostObjGetFast`, `jsiHostObjSetFast`, and call `finalizers_->shutdown()` so any in-flight background finalizer batch completes and joins while `pool_`, `runtimeData_`, and `swiftVm_` are still live.
   2. Swap and release `runtimeData_` while `pool_` and `swiftVm_` are still live.
   3. Call `pool_->setShuttingDown(true)` so `WeakObject` destructors inside host object finalizers do not re-enter a dying VM.
   4. Call `ops_.vmDestroy(swiftVm_)` while `pool_` and `finalizers_` (already shut down, so synchronous) are still alive.
   5. Reset `instrumentation_` and `finalizers_`, then call `pool_->detachRuntimeAndRelease()`, which swaps `released_` to `releasedClosed()` (sentinel `1`) under `lock_`, finishes `released_` and `free_`, and deletes `pool_` immediately if `liveSlots_ == 0` (otherwise the last surviving handle's `releaseSlotLocked` deletes `pool_` on whichever thread destroys it).

## Background JSI Finalization

`JsiFinalizerQueue` (`Sources/CChamoisJSI/ChamoisJSIRuntime.cpp`) offloads C++ destruction of GC-collected `HostObject`, `HostFunction`, and `NativeState` wrappers onto a lazily started background thread (`chamois.finalizer`), analogous to Hermes's `finalizerExecutor_`, so tearing down large native object graphs (such as React Native Fabric `ShadowNode` trees) does not block JS execution or inflate GC pauses.

- **Batched single-lock handoff:** `ChamoisJSIRuntime` registers `willFinalizeTrampoline` and `didFinalizeTrampoline` via `ChJsiBridgeOps.setFinalizeCallbacks` (`HeapCage.onWillFinalize` / `onDidFinalize`). During a GC sweep, `enqueue()` appends dead boxes to an unsynchronized GC-thread `staging_` vector with zero per-object locking; at `endBatch()`, the whole batch moves into `pending_` under a single `std::mutex` lock and a single `notify_one()`.
- **Lazy spawn and synchronous non-GC releases:** The worker thread is created only on the first non-empty GC batch flush. Releases outside a GC batch (overwriting or clearing `NativeState`, failed batch property definitions, and final teardown in Step 4 after `shutdown()`) destroy synchronously and spawn no thread.
- **Deterministic drain and backpressure:** `ChamoisInstrumentation::collectGarbage` calls `finalizers_->drain()` after `collectMajor` so explicit `gc()`, iOS memory warnings, and tests observe all native destructors completed before returning. `flushStaging()` applies gentle backpressure once `pending_` reaches `32,768` items so runaway producers cannot queue unbounded native memory faster than C++ destructors free it.
- **Handle-pool safety:** Any `jsi::Value`, `jsi::Object`, `jsi::PropNameID`, or `jsi::WeakObject` destroyed inside a background finalizer has `tlActiveFastPool != pool_`, so `ChJsiHandle::invalidate()` pushes onto `ChJsiHandlePool::released_` via lock-free CAS without calling back into Swift (`releaseWeakObject` runs lazily on the JS thread or is skipped during teardown).
- **Per-object `setExternalMemoryPressure` and React Native heap defaults:** `ChamoisJSIRuntime::setExternalMemoryPressure` rejects `Proxy` objects with `jsi::JSINativeException` (matching Hermes) and forwards `(obj, amount)` to `JSVM.jsiSetExternalMemoryPressure` (`LLP 0002#native-memory-pressure-and-finalizer-pacing`). `ChJsiBridgeOps.vmCreate` defaults `oldSemiSpaceBytes` to `32 MiB` (growing seamlessly in place up to `512 MiB`), and `ChamoisRuntimeFactory.cpp` configures React Native with a `16 MiB` launch nursery, `2 MiB` steady-state nursery (`maxNurseryBytes = 2 MiB`), and `16 MiB` initial old generation.

## Text Coding Globals

React Native defines no `TextEncoder` and no `TextDecoder`. Expo (`fetch`, `Blob`) and other libraries expect them from the engine, because Hermes has them. So the JSI runtime makes them lazy globals (`JSVM.installTextCodingGlobalsLazily`, `Sources/ChamoisVM/TextCoding.swift`). It installs no other Web globals: React Native and Expo define those.

- **Cost at launch:** two names in the table of lazy properties (`LLP 0003#lazy-properties`). The first read makes both classes.
- **State of a stream:** `decode(chunk, { stream: true })` keeps the bytes of an incomplete code point. Forks and checkpoints share the Swift object of a decoder, so this state is not in that object: it is in `JSVM.textDecoderStreams`, which each VM copies. A `.chsnap` file cannot have it, and `serializeSnapshot` throws an error for a decoder in the middle of a stream.
- **Bytes in the heap:** a small `ArrayBuffer` has its bytes in the cage (`CH_AB_AUX_INLINE`), and a GC moves them. The decoder reads the bytes of other buffers without a copy, and copies small buffers before it makes the string.
- **`Error.prototype.jsEngine`:** `ChamoisRuntimeFactory` sets it to `"chamois"`. React Native adds this name to its error reports.

## Promises in React Native

React Native replaces the global `Promise` with the npm package `promise`, unless the engine reports that its own `Promise` works. The replacement is slower, `asyncFunction() instanceof Promise` is false with it, and new functions such as `Promise.withResolvers` are missing. The native `Promise` of Chamois works: React Native calls `jsi::Runtime::drainMicrotasks` after each task, and Chamois runs its promise jobs there.

- **`RN$NativePromise`:** `ChamoisRuntimeFactory` defines this global object before the bundle runs. React Native reads it in `polyfillPromise.js`, keeps the native `Promise`, and calls `enablePromiseRejectionTracker` of the object in development builds. A version of React Native that does not know the object installs its polyfill, as before. Chamois does not define `HermesInternal`, because libraries use that name to detect Hermes.
- **`enablePromiseRejectionTracker(options)`** (`chamois::jsi::makePromiseRejectionTracker`, `Sources/ChamoisJSI/PromiseRejectionTracker.swift`) has the options of the same function in Hermes: `onReject` and `onHandle` for synchronous calls, or `onUnhandled` and `onHandled` with timers of the global `setTimeout`. It uses the functions of `LLP 0007#promise-rejections`. The first call compiles the tracker, so release builds do not pay for it.

## One Library for React Native

The npm package `@chamois/react-native` (`npm/chamois-react-native`) puts Chamois into React Native and Expo apps for iOS and Android. It has prebuilt engine libraries for both platforms, one podspec, one `Package.swift`, and one Android Gradle library (`com.chamois.reactnative`).

- **Two parts on iOS:** `ChamoisEngine.xcframework` is a static library with all Swift and C modules (`scripts/build-apple-engine.sh`). The C++ code that uses the JSI and React Native headers (`ChamoisJSIRuntime.cpp`, `ChamoisRuntimeFactory.cpp`) is not in it: each app compiles these two files. The layout of the C++ classes of React Native changes between its versions, so a prebuilt adapter would work with only one version.
- **Two parts on Android:** `android/src/main/jniLibs/<abi>/libchamois_engine.so` (`arm64-v8a` and `x86_64`, API 24+, built by `scripts/build-android-engine.sh`) is a self-contained pure-C shared library exporting only the 12 `chamois_jsi_*` and `chamois_android_*` entry points via a linker version script. It statically links `libChamoisEngine.a`, the Swift Android static runtime (`swiftrt.o`, `libswiftCore.a`, `libswift_Concurrency.a`, `libdispatch.a`), and `libc++_static.a`, so `NEEDED` contains only `liblog.so`, `libm.so`, `libdl.so`, and `libc.so`. App builds and EAS Build need no Swift toolchain, and apps using any NDK (tested across NDK r27.1, r28.2, and r30) never hit `libc++_shared.so` ABI mismatches. Gradle CMake compiles only the thin C++ glue (`ChamoisJSIRuntime.cpp`, `ChamoisRuntimeFactory.cpp`, `JChamoisInstance.cpp`, `OnLoad.cpp`) into `libchamoisinstancejni.so` against the app's exact React Native prefab headers. `JNI_OnLoad` calls `chamois_android_set_java_vm(vm)` so `Intl`, ICU `RegExp`, IDNA, and `fetch` use ART's public SDK APIs via JNI. `ChamoisInstance` extends `JSRuntimeFactory`, and `ChamoisReactNativePackage` lets Expo and React Native autolinking include the module without manual Gradle edits.
- **Only the C interface is visible:** on Apple, `ld -r` joins the modules so only `_ch_*` and `_chamois_*` stay global; on Android, the linker version script keeps only the 12 C entry points global. The Swift code of the engine cannot collide with other Swift or C++ code of the app.
- **One package per manager:** React Native links one podspec, one `Package.swift`, and one Android library for each npm package. Seven pods, one for each module, needed changes in the Podfile by hand.
- **Paths in `Package.swift`:** React Native opens the manifest through a link in `ios/build/generated/autolinking/libs`. The relative paths to the packages `ReactNative` and `React-GeneratedCode` start there, and not in `node_modules`. Expo SDK 59 makes new apps with Swift packages.
- **Module map:** the Swift code of an app sees only `ChamoisRuntimeFactory.h`. The other public headers are C++ and are not in the module of the Swift package.
- **Bytecode:** Xcode builds run `HERMES_CLI_PATH` (`bin/hermesc`), Android Gradle builds run `hermesCommand` (`bin/hermesc-android`), and `expo export` runs `$REACT_NATIVE_OVERRIDE_HERMES_DIR/build/bin/hermesc`. `lib/hermesc.js` accepts the options of `hermesc` and runs `chamois compile` for every enabled platform (both iOS and Android by default, or a single platform via plugin options) and the real `hermesc` for any disabled platform. The plugin sets the export variable only for `export` and `export:embed`: with it, the pod `hermes-engine` builds Hermes from source, and `expo prebuild` starts `pod install` in its own environment. Positions go away only when the caller asks for a source map, as with `hermesc`. Without a source map they must stay, or stack traces have no lines.
- **Runtime version of updates:** an update with Chamois bytecode must never reach an app with Hermes, and the opposite. Only the `fingerprint` policy changes the runtime version together with this package, so `app.plugin.js` checks every enabled platform and stops for all other versions. As a second guard, the runtime reports a bundle that starts with the first 8 bytes of Hermes bytecode.
- **`gc()`:** `ChamoisRuntimeFactory` defines this global function, as Hermes does.

## Size of the Library

The engine is a part of each app that uses `@chamois/react-native`. `scripts/check-engine-size.sh` links it in the same way as a release build of an app, and CI has a limit for the result. Without the debugger, the engine and its JSI adapter add 4,673,656 bytes to an app for the iPhone (2,251,820 bytes with gzip), and with the debugger 4,839,040 bytes. Before these rules, version 0.7.0 added 6,647,928 bytes.

- **The linker of the app must see what is unused.** `engineSwiftSettings` in `Package.swift` has `-internalize-at-link`. Without it, each public Swift symbol has the mark "no dead strip", and the linker keeps it together with all code that it calls.
- **No metadata for reflection** (`-disable-reflection-metadata`). Swift then cannot make the text of a value from its type: `"\(error)"` gives only the name of the type. So each error type, and each other type whose text a user can see, needs a `description`. `ValueDescriptionTests` checks the source code for error types without one, and compares the texts with the texts of Swift. `Mirror` does not work in the engine.
- **No Foundation in the JSI bridge.** The library uses `ChamoisLock` and byte arrays, and `CHAMOIS_NO_FOUNDATION_API` leaves out the public functions with types of Foundation.
- **A section of its own for the interpreter.** `DispatchTail.h` puts the handlers into `__TEXT,__ch_interp`. The handlers need an alignment of 32 bytes, and a section has the largest alignment of its functions. In one section with all other code, the linker of the app keeps the address of each function modulo 32, and adds padding for each function that it removes.
- **The debugger is in debug builds only, as with Hermes.** `ChamoisRuntimeFactory.cpp` refers to the debugger session only when `DEBUG` or `REACT_NATIVE_DEBUGGER_ENABLED` is defined, so the linker removes the session from release builds. `CHAMOIS_ENABLE_DEBUGGER=1` keeps it. The prebuilt library is the same for both.
- **Definitions of builtins are calls and not inline code.** Use `JSVM.defineMethod` for a builtin method. `registerNativeFunction` and `defineBuiltin` with their error paths at each of more than 300 places were a large part of the install functions.
- **Do not use `-conditional-runtime-records`.** Together with link-time optimization, it removed a record that Swift needs for a dictionary type, and the app crashed at its first regular expression. Without link-time optimization it saves 16 bytes.
- **Android engine build (`scripts/build-android-engine.sh`, `CHAMOIS_ANDROID_ENGINE=1`):** builds `libChamoisEngine.a` per 64-bit ABI (`arm64-v8a`, `x86_64`) for Android API 24+ with `CHAMOIS_NO_FOUNDATION_API`, `-Osize` on cold targets, `-disable-reflection-metadata`, `-internalize-at-link`, and `-function-sections` (plus `-ffunction-sections -fdata-sections` on C code), verifies zero references to Foundation, `_FoundationICU`, or `_StringProcessing`, and links a self-contained pure-C `libchamois_engine.so` (static Swift runtime, static `libc++`, 16 KB `LOAD` alignment, `--gc-sections`, `--no-undefined`, version script exporting only the 12 C entry points). Stripped sizes: `12,156,240` bytes (`4,997,259` bytes with gzip) on `arm64-v8a` and `12,787,024` bytes (`5,159,643` bytes with gzip) on `x86_64`, plus `153,352` bytes for the app-compiled `libchamoisinstancejni.so` adapter, down from `63,511,368` bytes with Foundation.
- **Two options that are not in use:** `minsize` for C code that runs rarely, and `-Osize` for `ChamoisCore` and `ChamoisJSI`. Together they save 49,064 bytes (9,472 bytes with gzip), but the compiler for regular expressions needs 1.85 % more instructions and the compiler for a JavaScript bundle 0.8 % more.

## Stack-Borrowed Handles and GC Rooting

JSI callback trampolines (`hostFunctionCallTrampoline` for `argc <= 8`, `hostObjectGetTrampoline`, `hostObjectSetTrampoline`, and `lazyResolveTrampoline`) wrap `const` `thisVal`, `args[]`, and `PropNameID` parameters in stack-allocated `ChJsiBorrowedHandle` instances (whose `invalidate()` is an empty no-op) instead of allocating pooled handles.

**Invariants:**

1. **GC rooting via `borrowedTop_`.** Active frames containing heap-pointer `BorrowedValue` slots are linked onto `ChJsiHandlePool::borrowedTop_` via `BorrowedFrame`. `ChJsiHandlePool::visitCallback` scans `borrowedTop_` before scanning pooled chunks in both minor and major GC, updating each borrowed slot's `raw` in place whenever the moving GC relocates a cell. `BorrowedPropNameID` holds an atom ID and does not need GC tracing.
2. **Clone promotion.** Because `clone*` allocates a fresh pooled slot from `h->raw`, any borrowed handle copied or extracted via `getObject(rt)` / `getString(rt)` / `Value(rt, arg)` is promoted into a normal pooled `ChJsiHandle` that safely outlives the callback frame and can be released on another thread.
3. **Stack destruction order.** `BorrowedFrameGuard` (which pops `borrowedTop_` and destroys placement-new `ChJsiBorrowedHandle` slots) must be declared before `thisVal` and `StackArgsGuard` so `Value::~Value()` runs while the borrowed slots are still live and rooted.
4. **Dirty young-chunk tracking.** `allocSlotSlow` marks `chunkHasYoung_[cIdx] = 1` and appends `cIdx` to `youngChunks_` whenever a nursery `HandleKind::Value` enters a chunk; `allocValue`'s inline fast path only bypasses `allocSlotSlow` when `chunkHasYoung_[cIdx] != 0` or `ch_as_ptr(rawVal) >= nurseryLimit_`. `nurseryLimit_` is the end of the address range of the nursery (`ChJsiBridgeOps.nurseryLimit`) and not a copy of `vm->nurseryEnd`: the nursery can grow after the runtime starts, and a handle to a cell above the old end must also move with its cell. Minor GC scans only `youngChunks_` (plus `overflowChunksHaveYoung_` beyond chunk 65,534); major GC scans every chunk.

## C++ Inline Caches and Direct Call Paths

When `inlineFastPath_` is true (`!gcStress_ && threadSafetyMode_ == 0`), `ChamoisJSIRuntime` executes common operations directly against `ChVmState`:

- **Property and transition caches (`propCaches_`, `utf8AtomCache_`):**
  - `PropGetCacheSet` (32 bytes, 2-way, 64-bit `(shapeId, atomId)` key, `0` empty sentinel since atom ID `0` is reserved) and `PropTransCacheSet` (64 bytes, 2-way, 64-bit `(fromShape, atomId)` + `(picEpoch, objectProtoShape)` keys) use separate victim tables so indexing is a single bit shift. Both `propCaches_` (`propGetCache_`, `propTransCache_`, `shapeKeysCache_`) and `utf8AtomCache_` are lazily `calloc`-allocated on first use so cold JSI runtimes pay zero cache memory.
  - Never insert a dictionary shape ID (`CH_SHAPE_IS_DICT`), an accessor slot (`CH_CELL_ACCESSOR`), or an add-transition whose target shape has `hasLazyProps` (`LLP 0003#lazy-properties`).
  - `setPropertyValue` add-transitions must verify the object is extensible, not a prototype holder, has `proto == 0 || proto == vmState_->objectProto`, and matches both `vmState_->picEpoch` and `objectProto`'s current shape.
- **Direct array indexing (`getValueAtIndex`, `setValueAtIndexImpl`):**
  - Always guard `CH_FLAG_ARRAY_HAS_PROPS`, `CH_FLAG_FROZEN`, `idx < ac.header.extra`, `idx < storage.len` (`LLP 0001#array-element-storage`), and `curSv != CH_SV_EMPTY`.
  - When writing a non-SMI double to a dense `PACKED_SV` array of length `>= 8` without `CH_FLAG_ARRAY_NO_DOUBLE_PROMO`, fall back to Swift so dense numeric arrays still promote to `PACKED_DOUBLE`.
  - Any pointer store into an old-gen object or array storage must invoke `writeBarrierSlow` (`ch_check_write_barrier`).
- **Direct C <-> C++ dispatch:**
  - JS -> C++ calls (`HostFunction` and `HostObject` get/set) invoke `vm->jsiHostCallFast`, `vm->jsiHostObjGetFast`, and `vm->jsiHostObjSetFast` directly from `Dispatch.c` / `DispatchTail.h` after `ch_sync_before_slow(vm, fp, ip)`. Warm `CH_OP_CALL_METHOD` sites targeting JSI `HostFunction`s quicken in place to `CH_XOP_CALL_METHOD_JSI` (`LLP 0003#pic-invalidation-and-epochs`).
  - C++ -> JS calls (`ChamoisJSIRuntime::call`) try `chamois_jsi_call_fast` to enter the C interpreter directly for plain closures, returning `CH_DISPATCH_FALLBACK` with no side effects for anything requiring Swift.
- **Zero-copy `.chbc` buffers:** `evaluateJavaScript` and `prepareJavaScript` detect the 8-byte `CHBC` magic header and pin the caller's `std::shared_ptr<const jsi::Buffer>` inside a `JsiBufferPin` released when the VM drops the mapped bytecode image.

## Native Classes and Batched Property Extensions

`IChamoisRuntime` adds two startup-oriented primitives shared by both the Swift `JSVM` API and C++ JSI:

- **Native ES6 classes (`JSVM.createClass` / `chamois::jsi::createClass`, `Sources/ChamoisVM/NativeClass.swift`):**
  - Allocates a `CH_CELL_NATIVE_FN` with `CH_FLAG_JSI_HOST_FN` and `header.aux` set to `CH_JSI_FN_AUX_CLASS` (`1`, throws `TypeError` when called without `new`) or `CH_JSI_FN_AUX_CLASS_CALLABLE` (`2`, allows call without `new`).
  - `isHostFunction` returns `true` only when `header.aux == CH_JSI_FN_AUX_HOST_FN` (`0`), and `jsiHostCallFast` / `CH_XOP_CALL_METHOD_JSI` reject `CH_JSI_FN_AUX_CLASS` so direct non-`new` calls always route through Swift and throw `TypeError`.
  - Supports `superClass` (`extends` static and prototype chains, `nullPrototype`, `Reflect.construct`, and `new.target` subclass prototype resolution via `newTarget.prototype`).
- **Batched property installation (`JSVM.createObject(prototype:properties:)`, `JSVM.defineProperties(on:properties:)`, `IChamoisRuntime::createObjectWithProperties`, `IChamoisRuntime::defineProperties`, `Sources/ChamoisVM/BatchProperties.swift`):**
  - Fresh objects size their inline capacity up to `maxBatchInlineCap` (64), allocate at most one overflow array for larger batches, and resolve the target shape in one shot via `ShapeTable.transitionAddBatch` (`LLP 0003#batch-shape-transitions`).
  - `prepareBatchSpecs` (and Swift `applySwiftBatchLocked`) interns all atoms and deduplicates duplicate keys preserving first-occurrence key order with the last occurrence's descriptor before allocating any `HostFunctionBox` / `LazyResolverBox`, so validation errors never leak boxes and `defineLazyProperties`, `defineProperties`, and `createObjectWithProperties` agree with JS property order. After moving a `std::function` into a box (or skipping a superseded entry), it explicitly assigns `nullptr` to the source `std::function` so Apple libc++ small-buffer moves release captured `std::shared_ptr`s immediately.
  - JSI host functions and accessors store a zero-ARC `JsiHostFunctionEntry` (`nameAtomId` + `namePrefix` `0`/`1`/`2` for bare / `"get "` / `"set "` display names, avoiding per-method `String` heap allocations during registration).
  - Native accessor cells created in batches register JS-callable getter/setter cells with `CH_ACC_AUX_JS_GETTER` / `CH_ACC_AUX_JS_SETTER` so `Object.getOwnPropertyDescriptor` returns callable `get` / `set` functions matching JavaScript semantics.
- **Header-only C++ integration (`Sources/CChamoisJSI/include/ChamoisJSIRuntime.h`, `npm/chamois-react-native/ChamoisReactNative.podspec`):**
  - `ChamoisReactNative.podspec` exposes `ChamoisJSIRuntime.h` as a public header (`<ChamoisReactNative/ChamoisJSIRuntime.h>`) so downstream pods (such as `ExpoModulesJSI`) can detect Chamois via `__has_include` without mirroring ABI structs.
  - `asChamoisRuntime`, `defineLazyProperties`, `createClass`, `defineProperties`, `createObjectWithProperties`, and the `chamois::jsi::PropertyBatch` staging builder are implemented inline in `ChamoisJSIRuntime.h` taking `facebook::jsi::IRuntime&` and dispatching through `IChamoisRuntime` virtual calls, requiring zero extra linker symbols while accepting both `IRuntime&` and `Runtime&`.
  - `PropertyBatch` copies `std::string_view` names into a contiguous UTF-8 buffer resolved right before invoking `IChamoisRuntime`, routes lazy-only `defineOn` calls to `defineLazyProperties` (stack-buffered up to 32 entries), and routes mixed batches to `defineProperties`.
