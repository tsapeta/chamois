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
    int32_t (*collectMinor)(void* swiftVm);
    int32_t (*collectMajor)(void* swiftVm);
    void (*getHeapInfo)(void* swiftVm, ChJsiHeapInfo* outInfo);
    void (*setExternalMemoryPressure)(void* swiftVm, size_t bytes);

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

#ifdef __cplusplus
}
#endif

#endif // CHAMOIS_JSI_BRIDGE_H
