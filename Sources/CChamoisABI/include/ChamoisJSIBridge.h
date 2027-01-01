#ifndef CHAMOIS_JSI_BRIDGE_H
#define CHAMOIS_JSI_BRIDGE_H

#include <stddef.h>
#include <stdint.h>
#include "DispatchABI.h"

#ifdef __cplusplus
extern "C" {
#endif

typedef struct ChJsiRuntimeConfig {
    size_t nurseryBytes;
    size_t oldSemiSpaceBytes;
    uint8_t threadSafetyMode;       // 0 = unchecked, 1 = assertSingleThread, 2 = locked
    uint8_t validateForeignValues;  // 0 = off, 1 = on
    uint8_t gcStress;               // 0 = off, 1 = minor GC on every allocation
    uint8_t skipBytecodeChecksum;   // 0 = verify full .chbc checksum (default), 1 = header + lazy per-fn verify only
    uint8_t debugStatements;        // 0 = off, 1 = compile JS source with a debugger marker at each statement
                                    // (line breakpoints and statement steps; see chamois_jsi_inspector_connect)
    uint8_t disallowDynamicCode;    // 0 = eval and the Function constructors compile code (default),
                                    // 1 = they throw an EvalError (JSVMConfiguration.allowsDynamicCode = false)
    size_t maxOldSemiSpaceBytes;    // 0 = default (512 MiB, or oldSemiSpaceBytes when larger)
    size_t launchNurseryBytes;      // Size of the nursery until the first GC, when larger than nurseryBytes
                                    // (0 = nurseryBytes; at most 1/8 of maxOldSemiSpaceBytes)
    size_t maxNurseryBytes;         // Upper bound for adaptive nursery growth after the first GC
                                    // (0 = default adaptive limit up to 16 MiB)
} ChJsiRuntimeConfig;

typedef struct ChJsiHeapInfo {
    int64_t nurseryUsedBytes;
    int64_t nurseryCapacityBytes;
    int64_t oldUsedBytes;
    int64_t oldCapacityBytes;
    int64_t externalBytes;
    int64_t minorGcCount;
    int64_t majorGcCount;
} ChJsiHeapInfo;

typedef enum ChJsiErrorKind {
    CH_JSI_ERR_ERROR = 0,
    CH_JSI_ERR_EVAL = 1,
    CH_JSI_ERR_RANGE = 2,
    CH_JSI_ERR_REFERENCE = 3,
    CH_JSI_ERR_SYNTAX = 4,
    CH_JSI_ERR_TYPE = 5,
    CH_JSI_ERR_URI = 6
} ChJsiErrorKind;

typedef void (*ChJsiUtf8SinkFn)(void* ctx, const uint8_t* bytes, size_t len);
typedef void (*ChJsiUtf16SinkFn)(void* ctx, const uint16_t* units, size_t len);
typedef void (*ChJsiReleaseFn)(void* ctx);

typedef enum ChJsiLazyPropAttr {
    CH_LAZY_ATTR_WRITABLE     = 1 << 0,
    CH_LAZY_ATTR_ENUMERABLE   = 1 << 1,
    CH_LAZY_ATTR_CONFIGURABLE = 1 << 2,
    CH_LAZY_ATTR_DEFAULT      = CH_LAZY_ATTR_WRITABLE | CH_LAZY_ATTR_ENUMERABLE | CH_LAZY_ATTR_CONFIGURABLE
} ChJsiLazyPropAttr;

typedef enum ChJsiPropAttr {
    CH_PROP_ATTR_WRITABLE         = 1 << 0,
    CH_PROP_ATTR_ENUMERABLE       = 1 << 1,
    CH_PROP_ATTR_CONFIGURABLE     = 1 << 2,
    CH_PROP_ATTR_DEFAULT          = CH_PROP_ATTR_WRITABLE | CH_PROP_ATTR_ENUMERABLE | CH_PROP_ATTR_CONFIGURABLE,
    CH_PROP_ATTR_ACCESSOR_DEFAULT = CH_PROP_ATTR_ENUMERABLE | CH_PROP_ATTR_CONFIGURABLE
} ChJsiPropAttr;

typedef enum ChJsiPropKind {
    CH_JSI_PROP_VALUE    = 0,
    CH_JSI_PROP_HOST_FN  = 1,
    CH_JSI_PROP_ACCESSOR = 2,
    CH_JSI_PROP_LAZY     = 3
} ChJsiPropKind;

typedef struct ChJsiPropSpec {
    uint32_t atomId;
    uint8_t kind;        /* ChJsiPropKind */
    uint8_t attrs;       /* ChJsiPropAttr */
    uint16_t reserved;
    uint32_t paramCount; /* for CH_JSI_PROP_HOST_FN */
    uint64_t valueRaw;   /* for CH_JSI_PROP_VALUE */
    void* fnCtx;         /* for CH_JSI_PROP_HOST_FN or getter of CH_JSI_PROP_ACCESSOR */
    void* setterCtx;     /* optional setter for CH_JSI_PROP_ACCESSOR */
} ChJsiPropSpec;

typedef enum ChJsiClassFlag {
    CH_CLASS_DEFAULT    = 0,
    CH_CLASS_ALLOW_CALL = 1 << 0 /* allow invoking without `new` (default: throw TypeError) */
} ChJsiClassFlag;

typedef int32_t (*ChJsiLazyResolveCallback)(
    ChVmState* vm,
    void* ctx,
    uint64_t objRaw,
    uint32_t atomId,
    uint64_t* outVal
);

typedef int32_t (*ChJsiHostObjectGetCallback)(
    ChVmState* vm,
    void* ctx,
    uint32_t atomId,
    uint64_t* outVal
);

typedef int32_t (*ChJsiHostObjectSetCallback)(
    ChVmState* vm,
    void* ctx,
    uint32_t atomId,
    uint64_t valRaw
);

typedef int32_t (*ChJsiHostObjectKeysCallback)(
    ChVmState* vm,
    void* ctx,
    uint64_t* outArrayRaw
);

typedef int32_t (*ChJsiHostFunctionCallCallback)(
    ChVmState* vm,
    void* ctx,
    uint64_t thisRaw,
    const uint64_t* args,
    uint32_t argc,
    uint64_t* outVal
);

typedef void (*ChJsiU32SinkFn)(void* ctx, const uint32_t* items, size_t count);

typedef struct ChJsiBridgeOps {
    // Lifecycle & GC
    void* (*vmCreate)(const ChJsiRuntimeConfig* config);
    void (*vmDestroy)(void* swiftVm);
    ChVmState* (*vmGetState)(void* swiftVm);
    // The end of the address range of the nursery. It is constant, and `vm->nurseryEnd` is not: the
    // nursery can grow up to this offset.
    uint32_t (*nurseryLimit)(void* swiftVm);
    int32_t (*collectMinor)(void* swiftVm);
    int32_t (*collectMajor)(void* swiftVm);
    void (*getHeapInfo)(void* swiftVm, ChJsiHeapInfo* outInfo);
    int32_t (*setExternalMemoryPressure)(void* swiftVm, uint64_t objRaw, size_t bytes);
    void (*setFinalizeCallbacks)(
        void* swiftVm,
        void* ctx,
        void (*willFinalize)(void* ctx),
        void (*didFinalize)(void* ctx)
    );

    // Compilation, evaluation, microtasks
    int32_t (*compileScript)(
        void* swiftVm,
        const uint8_t* utf8,
        size_t len,
        const char* sourceUrl,
        size_t sourceUrlLen,
        void* bufferOwner,
        ChJsiReleaseFn bufferRelease,
        void** outPrepared
    );
    void (*freePreparedScript)(void* prepared);
    int32_t (*evalScript)(
        void* swiftVm,
        const uint8_t* utf8,
        size_t len,
        const char* sourceUrl,
        size_t sourceUrlLen,
        void* bufferOwner,
        ChJsiReleaseFn bufferRelease,
        uint64_t* outVal
    );
    int32_t (*evalPrepared)(void* swiftVm, void* prepared, uint64_t* outVal);
    void (*queueMicrotask)(void* swiftVm, uint64_t fnRaw);
    int32_t (*drainMicrotasks)(void* swiftVm, int32_t maxTasks, uint8_t* outDone);

    // Atoms / PropNameID
    uint32_t (*internAtomUtf8)(void* swiftVm, const uint8_t* bytes, size_t len);
    uint32_t (*internAtomUtf16)(void* swiftVm, const uint16_t* units, size_t len);
    uint32_t (*internAtomFromString)(void* swiftVm, uint64_t strRaw);
    uint32_t (*internAtomFromSymbol)(void* swiftVm, uint64_t symRaw);
    int32_t (*readAtomUtf8)(void* swiftVm, uint32_t atomId, void* ctx, ChJsiUtf8SinkFn sink);
    int32_t (*readAtomUtf16)(void* swiftVm, uint32_t atomId, void* ctx, ChJsiUtf16SinkFn sink);

    // Strings, Symbols, BigInts, JSON
    int32_t (*allocStringUtf8)(void* swiftVm, const uint8_t* bytes, size_t len, uint64_t* outVal);
    int32_t (*allocStringUtf16)(void* swiftVm, const uint16_t* units, size_t len, uint64_t* outVal);
    int32_t (*readStringUtf16)(void* swiftVm, uint64_t strRaw, void* ctx, ChJsiUtf16SinkFn sink);
    int32_t (*symbolToString)(void* swiftVm, uint64_t symRaw, void* ctx, ChJsiUtf8SinkFn sink);
    int32_t (*allocBigIntI64)(void* swiftVm, int64_t val, uint64_t* outVal);
    int32_t (*allocBigIntU64)(void* swiftVm, uint64_t val, uint64_t* outVal);
    uint8_t (*bigIntIsI64)(void* swiftVm, uint64_t biRaw);
    uint8_t (*bigIntIsU64)(void* swiftVm, uint64_t biRaw);
    uint64_t (*bigIntTruncateU64)(void* swiftVm, uint64_t biRaw);
    int32_t (*bigIntToString)(void* swiftVm, uint64_t biRaw, int32_t radix, uint64_t* outStrRaw);
    uint8_t (*bigIntEquals)(void* swiftVm, uint64_t aRaw, uint64_t bRaw);
    int32_t (*jsonParseUtf8)(void* swiftVm, const uint8_t* bytes, size_t len, uint64_t* outVal);

    // Objects, prototypes, HostObject, NativeState, WeakObject
    uint64_t (*getGlobal)(void* swiftVm);
    int32_t (*allocObject)(void* swiftVm, uint64_t* outVal);
    int32_t (*allocObjectWithProto)(void* swiftVm, uint64_t protoRaw, uint64_t* outVal);
    int32_t (*allocHostObject)(
        void* swiftVm,
        void* ctx,
        ChJsiHostObjectGetCallback getFn,
        ChJsiHostObjectSetCallback setFn,
        ChJsiHostObjectKeysCallback keysFn,
        ChJsiReleaseFn releaseFn,
        uint64_t* outVal
    );
    void* (*getHostObjectCtx)(void* swiftVm, uint64_t objRaw);
    uint8_t (*hasNativeState)(void* swiftVm, uint64_t objRaw);
    void* (*getNativeStateCtx)(void* swiftVm, uint64_t objRaw);
    int32_t (*setNativeState)(void* swiftVm, uint64_t objRaw, void* ctx, ChJsiReleaseFn releaseFn);
    int32_t (*setPrototypeOf)(void* swiftVm, uint64_t objRaw, uint64_t protoRaw);
    int32_t (*getPrototypeOf)(void* swiftVm, uint64_t objRaw, uint64_t* outProtoRaw);
    int32_t (*getPropAtom)(void* swiftVm, uint64_t objRaw, uint32_t atomId, uint64_t* outVal);
    int32_t (*getPropVal)(void* swiftVm, uint64_t objRaw, uint64_t nameRaw, uint64_t* outVal);
    int32_t (*hasPropAtom)(void* swiftVm, uint64_t objRaw, uint32_t atomId, uint8_t* outHas);
    int32_t (*hasPropVal)(void* swiftVm, uint64_t objRaw, uint64_t nameRaw, uint8_t* outHas);
    int32_t (*setPropAtom)(void* swiftVm, uint64_t objRaw, uint32_t atomId, uint64_t valRaw);
    int32_t (*setPropVal)(void* swiftVm, uint64_t objRaw, uint64_t nameRaw, uint64_t valRaw);
    int32_t (*deletePropAtom)(void* swiftVm, uint64_t objRaw, uint32_t atomId);
    int32_t (*deletePropVal)(void* swiftVm, uint64_t objRaw, uint64_t nameRaw);
    int32_t (*getPropertyNames)(void* swiftVm, uint64_t objRaw, uint64_t* outArrRaw);
    int32_t (*lookupShapeSlot)(void* swiftVm, uint32_t shapeId, uint32_t atomId, uint8_t* outWritable);
    void (*readShapeEnumerableKeys)(void* swiftVm, uint32_t shapeId, void* ctx, ChJsiU32SinkFn sink);
    int32_t (*defineLazyProperties)(
        void* swiftVm,
        uint64_t objRaw,
        const uint32_t* atoms,
        const uint8_t* attrs,
        size_t count,
        void* ctx,
        ChJsiLazyResolveCallback resolveFn,
        ChJsiReleaseFn releaseFn,
        uint8_t* outOk
    );
    int32_t (*defineProperties)(
        void* swiftVm,
        uint64_t objRaw,
        ChJsiPropSpec* specs,
        size_t count,
        ChJsiHostFunctionCallCallback hostFnCall,
        ChJsiReleaseFn hostFnRelease,
        void* lazyCtx,
        ChJsiLazyResolveCallback lazyResolve,
        ChJsiReleaseFn lazyRelease,
        uint8_t* outOk
    );
    int32_t (*createObjectWithProperties)(
        void* swiftVm,
        uint64_t protoRaw,
        ChJsiPropSpec* specs,
        size_t count,
        ChJsiHostFunctionCallCallback hostFnCall,
        ChJsiReleaseFn hostFnRelease,
        void* lazyCtx,
        ChJsiLazyResolveCallback lazyResolve,
        ChJsiReleaseFn lazyRelease,
        uint64_t* outObjRaw
    );
    uint64_t (*allocWeakObject)(void* swiftVm, uint64_t objRaw);
    uint64_t (*lockWeakObject)(void* swiftVm, uint64_t packedHandle);
    void (*releaseWeakObject)(void* swiftVm, uint64_t packedHandle);

    // Arrays, ArrayBuffer, TypedArray
    uint8_t (*isArray)(void* swiftVm, uint64_t objRaw);
    int32_t (*allocArray)(void* swiftVm, size_t length, uint64_t* outArrRaw);
    int32_t (*arraySize)(void* swiftVm, uint64_t arrRaw, size_t* outLen);
    int32_t (*arrayGetIndex)(void* swiftVm, uint64_t arrRaw, size_t index, uint64_t* outVal);
    int32_t (*arraySetIndex)(void* swiftVm, uint64_t arrRaw, size_t index, uint64_t valRaw);
    int32_t (*arrayPushMany)(
        void* swiftVm,
        uint64_t arrRaw,
        const uint64_t* elems,
        size_t count,
        size_t* outNewLen
    );
    int32_t (*allocExternalArrayBuffer)(
        void* swiftVm,
        uint8_t* data,
        size_t byteLength,
        void* owner,
        ChJsiReleaseFn deallocFn,
        uint64_t* outAbRaw
    );
    void* (*tryGetExternalBufferOwner)(void* swiftVm, uint64_t abRaw);
    int32_t (*allocUint8Array)(void* swiftVm, size_t length, uint64_t* outTaRaw);
    int32_t (*allocUint8ArrayFromBuffer)(
        void* swiftVm,
        uint64_t abRaw,
        size_t byteOffset,
        size_t length,
        uint64_t* outTaRaw
    );

    // Functions, HostFunction, Call, Construct, InstanceOf, Errors
    uint8_t (*isFunction)(void* swiftVm, uint64_t objRaw);
    int32_t (*allocHostFunction)(
        void* swiftVm,
        uint32_t nameAtomId,
        uint32_t paramCount,
        void* ctx,
        ChJsiHostFunctionCallCallback callFn,
        ChJsiReleaseFn releaseFn,
        uint64_t* outFnRaw
    );
    int32_t (*allocClass)(
        void* swiftVm,
        uint32_t nameAtomId,
        uint32_t paramCount,
        uint64_t superClassRaw,
        uint32_t flags,
        void* ctx,
        ChJsiHostFunctionCallCallback ctorFn,
        ChJsiReleaseFn releaseFn,
        uint64_t* outClassRaw
    );
    void* (*getHostFunctionCtx)(void* swiftVm, uint64_t fnRaw);
    int32_t (*call)(
        void* swiftVm,
        uint64_t fnRaw,
        uint64_t thisRaw,
        const uint64_t* args,
        size_t argc,
        uint64_t* outVal
    );
    int32_t (*callAsConstructor)(
        void* swiftVm,
        uint64_t fnRaw,
        const uint64_t* args,
        size_t argc,
        uint64_t* outVal
    );
    int32_t (*instanceOf)(void* swiftVm, uint64_t objRaw, uint64_t ctorRaw, uint8_t* outResult);
    int32_t (*createError)(void* swiftVm, int32_t kind, uint64_t msgStrRaw, uint64_t* outErrRaw);
    int32_t (*createErrorFromUtf8)(
        void* swiftVm,
        int32_t kind,
        const uint8_t* msg,
        size_t len,
        uint64_t* outErrRaw
    );
} ChJsiBridgeOps;

// Implemented in Swift (`ChamoisJSI` target) via `@_cdecl("chamois_jsi_get_bridge_ops")`.
extern void chamois_jsi_get_bridge_ops(ChJsiBridgeOps* outOps);

// Implemented in Swift (`ChamoisJSI` target). Compiles JavaScript source to a `.chbc` bytecode file,
// the format that evaluateJavaScript and prepareJavaScript also take, for example to cache a
// compiled bundle. Returns 1 and a buffer in `*outBytes` (`*outLen` bytes), or 0 and a
// NUL-terminated error message in `*outBytes`. The caller frees the buffer with free().
extern int32_t chamois_jsi_compile_bytecode(
    const uint8_t* src, size_t len, const char* moduleName, uint8_t** outBytes, size_t* outLen);

// ---- Debugger (Chrome DevTools Protocol) ----
//
// Each VM has one debugger session with one or more clients (debugger frontends). The session
// answers the CDP domains Runtime, Debugger, Profiler, and HeapProfiler. Implemented in Swift
// (`ChamoisJSI` target) on top of `ChamoisInspector.CDPSession`.
//
// Threads: `connect`, `dispatch`, `export_state`, and `disconnect` are safe on all threads while the
// VM is alive. `drain` and `console` run on the JS thread. The session calls `sendFn` on the JS thread.

// Receives one CDP message (a response or an event) as UTF-8 JSON.
typedef void (*ChJsiInspectorSendFn)(void* ctx, const uint8_t* json, size_t len);

typedef struct ChJsiInspectorClientConfig {
    const char* title;                // NUL-terminated UTF-8, or NULL
    const char* scriptUrl;            // URL of the main script, or NULL
    int32_t executionContextId;       // 0 = keep the value of the session (default 1)
    const char* executionContextName; // NULL = the title
    const char* executionContextOrigin; // NULL = default
    uint8_t enableRuntimeDomain;      // 1 = the client had the Runtime domain enabled before (reload)
    uint8_t enableDebuggerDomain;     // 1 = the client had the Debugger domain enabled before (reload)
    const uint8_t* importedState;     // state from chamois_jsi_inspector_export_state, or NULL
    size_t importedStateLen;
} ChJsiInspectorClientConfig;

// Adds a debugger client to the VM. Returns the client, or NULL. The session keeps `ctx` while
// a `sendFn` call can still use it. It calls `releaseFn(ctx)` (when it is not NULL) one time,
// after `chamois_jsi_inspector_disconnect` and after the last `sendFn` call returned. That can
// be later than the return of `chamois_jsi_inspector_disconnect`, and on a different thread.
extern void* chamois_jsi_inspector_connect(
    void* swiftVm,
    const ChJsiInspectorClientConfig* config,
    void* ctx,
    ChJsiInspectorSendFn sendFn,
    ChJsiReleaseFn releaseFn);

// Queues one CDP request of the client. Returns 1 when the text was a CDP request, else 0. The
// host then makes the JS thread call `chamois_jsi_inspector_drain`. A VM that is paused at a
// breakpoint runs the request without that call. A VM that runs interpreted JS runs the request
// at its next call, loop iteration, or statement marker, so `Debugger.pause` stops that JS.
extern int32_t chamois_jsi_inspector_dispatch(void* client, const uint8_t* json, size_t len);

// JS thread. Runs the queued requests of all clients. Does not block.
extern void chamois_jsi_inspector_drain(void* swiftVm);

// JS thread. Reports one console call to the clients. `type` is a CDP console type ("log",
// "warning", "error", ...). `args` are JS values (raw NaN-boxed bits).
extern void chamois_jsi_inspector_console(
    void* swiftVm, const char* type, const uint64_t* args, size_t argc, double timestampMs);

// Gives the state of the session (the breakpoints) as UTF-8 JSON to `sink`. A host gives it to
// the first client of the next VM (`ChJsiInspectorClientConfig.importedState`) after a reload.
extern void chamois_jsi_inspector_export_state(void* client, void* ctx, ChJsiUtf8SinkFn sink);

// Removes the client. After the call returns, the session starts no new `sendFn` call for it. A
// `sendFn` call that runs on the JS thread at that moment can still complete, so the host must
// keep `ctx` valid until `releaseFn`. A VM that is paused continues when its last client leaves,
// and then the VM reports no debugger events until a client connects again.
extern void chamois_jsi_inspector_disconnect(void* client);

// JS thread. Makes a new JS function `enablePromiseRejectionTracker(options)` with the options of the
// same function in Hermes, and writes its NaN-boxed bits to `outFn`. Returns a CH_DISPATCH_* status.
extern int32_t chamois_jsi_make_promise_rejection_tracker(void* swiftVm, uint64_t* outFn);

#ifdef __cplusplus
}
#endif

#endif // CHAMOIS_JSI_BRIDGE_H
