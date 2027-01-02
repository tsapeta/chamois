/*
 * Chamois Shared C ABI (DispatchABI.h)
 *
 * Single source of truth for NaN-boxed 64-bit Value, 32-bit SmallValue,
 * 8-byte-aligned heap cage cell layouts, 4-entry PICs, VmState, and inline
 * helpers shared verbatim between:
 *   1. Swift runtime (ChamoisCore / ChamoisVM / ChamoisSeam)
 *   2. C computed-goto bytecode interpreter (Dispatch.c)
 *   3. Generated GNU C11 native AOT modules (ChamoisAOT)
 */

// @ref LLP 0001#single-source-of-truth -- Shared binary ABI across Swift, C interpreter, GC, JSON, RegExp, and AOT
// @ref LLP 0001#nan-boxing-and-smallvalue -- 64-bit NaN-boxed JSValue and 32-bit SmallValue layouts
#ifndef CHAMOIS_DISPATCH_ABI_H
#define CHAMOIS_DISPATCH_ABI_H

#include <math.h>
#include <stddef.h>
#include <stdint.h>
#include <string.h>
// @ref LLP 0001#ieee-754-determinism -- Disable FMA contraction via ISO C pragma so downstream SwiftPM tags need no unsafeFlags
#if !defined(__swift__)
#if defined(__clang__) || defined(__GNUC__)
#pragma STDC FP_CONTRACT OFF
#elif defined(_MSC_VER)
#pragma fp_contract(off)
#endif
#endif
#if !defined(__swift__) && (defined(__aarch64__) || defined(_M_ARM64))
#include <arm_neon.h>
#endif
#if !defined(__swift__) && defined(__ARM_FEATURE_JCVT)
#include <arm_acle.h>
#endif

#ifdef __cplusplus
extern "C" {
#endif

/* Hot fast-path helpers shared by the interpreter and AOT modules.
 * Dispatch.c defines CH_INTERP_FORCE_INLINE so Clang always inlines them into the
 * computed-goto loop (its inliner otherwise gives up on the very large dispatch function).
 * Every other translation unit, including emitted AOT C11, keeps plain `static inline`,
 * so AOT code generation is unchanged. */
#if defined(CH_INTERP_FORCE_INLINE) || (defined(CH_AOT_MODULE) && !defined(CH_AOT_UBSAN_OUTLINE) && !defined(CH_AOT_SIZE_MODE))
#define CH_HOT_INLINE static inline __attribute__((always_inline))
#else
#define CH_HOT_INLINE static inline
#endif

/* -------------------------------------------------------------------------
 * Portable Clang / GCC Optimization Attributes (C11-compatible)
 * ------------------------------------------------------------------------- */

#if defined(__GNUC__) || defined(__clang__)
#define CH_NOINLINE __attribute__((noinline))
#define CH_COLD     __attribute__((cold))
#define CH_UNUSED   __attribute__((unused))
/* For small recursive functions of AOT code: their speed depends on the place of the code in a 64-byte line. */
#define CH_LINE_ALIGNED __attribute__((aligned(64)))
#else
#define CH_NOINLINE
#define CH_COLD
#define CH_UNUSED
#define CH_LINE_ALIGNED
#endif

/* AOT inline fast-path helpers: force-inlined in normal -O3 builds for peak performance,
 * outlined under CH_AOT_UBSAN_OUTLINE (set by ClangAOTDriver when ubsan == true) so
 * Clang -O3 -fsanitize=undefined checks every helper without quadratic CFG blowup on
 * large multi-thousand-line AOT test modules. */
#if defined(CH_AOT_UBSAN_OUTLINE)
#define CH_AOT_INLINE static CH_NOINLINE CH_UNUSED
#elif defined(CH_AOT_SIZE_MODE)
#define CH_AOT_INLINE static inline
#elif defined(__GNUC__) || defined(__clang__)
#define CH_AOT_INLINE static inline __attribute__((always_inline))
#else
#define CH_AOT_INLINE static inline
#endif

// @ref LLP 0001#platform-abi -- Export AOT module descriptors for Windows DLLs and POSIX shared libraries
#if defined(_WIN32)
#  if defined(CH_AOT_STATIC_OBJECT)
#    define CH_AOT_EXPORT
#  else
#    define CH_AOT_EXPORT __declspec(dllexport)
#  endif
#elif defined(__GNUC__) || defined(__clang__)
#  define CH_AOT_EXPORT __attribute__((visibility("default")))
#else
#  define CH_AOT_EXPORT
#endif

/* The generated file of a large module has several parts. With -DCH_AOT_PART=<k>, the compiler gets only the functions of
 * part k, and the functions of all parts can call each other. Without it, the file is one unit as before. */
// @ref LLP 0004#parts-of-large-modules -- the compiler processes run at the same time
#if !defined(CH_AOT_PART)
#  define CH_AOT_FN static
#  define CH_AOT_IN_PART(k) 1
#else
#  define CH_AOT_IN_PART(k) (CH_AOT_PART == (k))
#  if defined(_WIN32)
#    define CH_AOT_FN
#  else
#    define CH_AOT_FN __attribute__((visibility("hidden")))
#  endif
#endif

#if defined(__clang__) && defined(__has_attribute) && !defined(_WIN32)
#  if __has_attribute(preserve_most) && (defined(__aarch64__) || defined(__x86_64__))
#    define CH_PRESERVE_MOST __attribute__((preserve_most))
#  else
#    define CH_PRESERVE_MOST
#  endif
#  if !defined(CH_HAVE_TAIL_DISPATCH)
#    if __has_attribute(preserve_none) && __has_attribute(musttail) && (defined(__aarch64__) || defined(__x86_64__))
#      define CH_HAVE_TAIL_DISPATCH 1
#    else
#      define CH_HAVE_TAIL_DISPATCH 0
#    endif
#  endif
#  if CH_HAVE_TAIL_DISPATCH
#    define CH_PRESERVE_NONE __attribute__((preserve_none))
#    define CH_MUSTTAIL      __attribute__((musttail))
#  else
#    define CH_PRESERVE_NONE
#    define CH_MUSTTAIL
#  endif
#else
#  define CH_PRESERVE_MOST
#  if !defined(CH_HAVE_TAIL_DISPATCH)
#    define CH_HAVE_TAIL_DISPATCH 0
#  endif
#  define CH_PRESERVE_NONE
#  define CH_MUSTTAIL
#endif
/* A CH_PRESERVE_MOST function that several C files of the runtime call by its name. It must be hidden.
 * @ref LLP 0001#preserve-most-functions-are-hidden -- the dynamic linker of Linux does not keep all registers */
#if defined(__clang__) && !defined(_WIN32)
#  define CH_PRESERVE_MOST_HIDDEN CH_PRESERVE_MOST __attribute__((visibility("hidden")))
#else
#  define CH_PRESERVE_MOST_HIDDEN CH_PRESERVE_MOST
#endif

/* -------------------------------------------------------------------------
 * 64-bit NaN-boxed Value & 32-bit Heap SmallValue
 * ------------------------------------------------------------------------- */

#define CH_CANONICAL_NAN_BITS  0x7ff8000000000000ULL
#define CH_FIRST_TAG_BITS      0xfff9000000000000ULL

/* Extended 17-bit immediate tags (bits 63..47) */
#define CH_ETAG_EMPTY          0xfff9000000000000ULL
#define CH_ETAG_UNDEFINED      0xfff9800000000000ULL
#define CH_ETAG_NULL           0xfffa000000000000ULL
#define CH_ETAG_BOOL           0xfffa800000000000ULL
#define CH_ETAG_FALSE          0xfffa800000000000ULL
#define CH_ETAG_TRUE           0xfffa800000000001ULL
#define CH_ETAG_HOST_CAP       0xfffb000000000000ULL
#define CH_ETAG_MASK           0xffff800000000000ULL

/* 16-bit pointer tags (bits 63..48); low 32 bits = 8-byte aligned HeapPtr32 */
#define CH_PTAG_STRING         0xfffc000000000000ULL
#define CH_PTAG_CLOSURE        0xfffd000000000000ULL
#define CH_PTAG_OBJECT         0xfffe000000000000ULL
#define CH_PTAG_CELL           0xffff000000000000ULL
#define CH_PTAG_MASK           0xffff000000000000ULL
#define CH_FIRST_PTR_BITS      0xfffc000000000000ULL

/* 32-bit SmallValue tags (low 3 bits) */
#define CH_STAG_MASK           7u
#define CH_STAG_OBJECT         0u
#define CH_STAG_STRING         1u
#define CH_STAG_BOXED_DOUBLE   2u
#define CH_STAG_SMI            3u
#define CH_STAG_CLOSURE        4u
#define CH_STAG_CELL           5u
#define CH_STAG_HOST_CAP       6u
#define CH_STAG_IMMEDIATE      7u

#define CH_SV_EMPTY            7u
#define CH_SV_UNDEFINED        15u
#define CH_SV_NULL             23u
#define CH_SV_FALSE            31u
#define CH_SV_TRUE             39u

/* -------------------------------------------------------------------------
 * Heap Cell Kinds & Flags
 * ------------------------------------------------------------------------- */

#define CH_CELL_FREE           0u
#define CH_CELL_BOXED_DOUBLE   1u
#define CH_CELL_OBJECT         2u
#define CH_CELL_SV_ARRAY       3u
#define CH_CELL_DOUBLE_ARRAY   4u
#define CH_CELL_ARRAY          5u
#define CH_CELL_STRING_INLINE  6u
#define CH_CELL_STRING_EXT     7u
#define CH_CELL_CLOSURE        8u
#define CH_CELL_UPVAL_CELL     9u
#define CH_CELL_ARRAY_BUFFER   10u
#define CH_CELL_TYPED_ARRAY    11u
#define CH_CELL_HOST_OBJECT    12u
#define CH_CELL_NATIVE_FN      13u
#define CH_CELL_ACCESSOR       14u
#define CH_CELL_BIGINT         15u
#define CH_CELL_SYMBOL         16u
#define CH_CELL_JSI_HOST_OBJ   17u
#define CH_CELL_NATIVE_STATE   18u
#define CH_CELL_PROXY          19u
#define CH_CELL_DATA_VIEW      20u

/* CellHeader flags (uint8_t) */
#define CH_FLAG_MARKED         0x01u
#define CH_FLAG_PROTO_HOLDER   0x01u /* on CH_CELL_OBJECT only: object is on a cached prototype chain */
#define CH_FLAG_FORWARDED      0x02u
#define CH_FLAG_REMEMBERED     0x04u
#define CH_FLAG_OLD_GEN        0x08u
#define CH_FLAG_HOST_ARENA     0x10u
#define CH_FLAG_NON_EXTENSIBLE 0x10u /* on objects/arrays/functions only */
#define CH_FLAG_FROZEN         0x20u
#define CH_FLAG_DETACHED       0x40u
#define CH_FLAG_ARGUMENTS      0x40u /* on CH_CELL_OBJECT only */
#define CH_FLAG_ASCII          0x80u /* on CH_CELL_STRING_* only */
#define CH_FLAG_NATIVE_STATE   0x80u /* on CH_CELL_OBJECT only */
#define CH_FLAG_JSI_HOST_FN    0x80u /* on CH_CELL_NATIVE_FN only */
#define CH_FLAG_NATIVE_CUSTOM_PROTO 0x40u /* on CH_CELL_NATIVE_FN only (non-default prototype) */
#define CH_FLAG_ARRAY_HAS_PROPS 0x80u /* on CH_CELL_ARRAY only (has lazy expando/accessors) */
#define CH_FLAG_ARRAY_NO_DOUBLE_PROMO 0x40u /* on CH_CELL_ARRAY only (skip PACKED_SV -> PACKED_DOUBLE promotion) */
#define CH_FLAG_AB_RESIZABLE   0x80u /* on CH_CELL_ARRAY_BUFFER only */
#define CH_FLAG_VIEW_AUTO_LEN  0x80u /* on CH_CELL_TYPED_ARRAY / CH_CELL_DATA_VIEW only */
#define CH_FLAG_TA_HAS_PROPS   0x40u /* on CH_CELL_TYPED_ARRAY / CH_CELL_DATA_VIEW (has lazy expando) */
#define CH_FLAG_CLASS_CTOR     0x40u /* on CH_CELL_CLOSURE only */
#define CH_FLAG_NON_CTOR       0x80u /* on CH_CELL_CLOSURE only */
#define CH_FLAG_BOXED_OWNED    0x40u /* on CH_CELL_BOXED_DOUBLE only: exclusively owned by one writable slot */
#define CH_PIC_MEGA_SENTINEL   0xFFFFFFFEu /* entries[0].shapeId marker once a 4-entry PIC goes megamorphic */

/* ElementsKind for ArrayCell.header.aux */
#define CH_ELEM_PACKED_DOUBLE  0u
#define CH_ELEM_PACKED_SV      1u

/* The largest number of elements in the dense storage of an array. A store at a larger index,
 * or far after the dense elements, makes a property of the array's expando object instead
 * (JSVM.arrayStoresDensely has the rule). The `length` of an array (header.extra) can be larger
 * than the `len` of its storage: code that reads elements checks the index against `len`. */
#define CH_ARRAY_DENSE_LIMIT   (1u << 26)

/* Proxy capability bits in ChProxyCell.header.aux */
#define CH_PROXY_CALLABLE      1u
#define CH_PROXY_CONSTRUCTABLE 2u

/* TypedArrayKind for TypedArrayCell.header.aux */
#define CH_TA_UINT8            0u
#define CH_TA_INT32            1u
#define CH_TA_FLOAT64          2u
#define CH_TA_INT8             3u
#define CH_TA_UINT8_CLAMPED    4u
#define CH_TA_INT16            5u
#define CH_TA_UINT16           6u
#define CH_TA_UINT32           7u
#define CH_TA_FLOAT32          8u
#define CH_TA_BIGINT64         9u
#define CH_TA_BIGUINT64        10u

static inline uint32_t ch_typed_array_elem_size(uint16_t taKind) {
    switch (taKind) {
        case CH_TA_UINT8:
        case CH_TA_INT8:
        case CH_TA_UINT8_CLAMPED:
            return 1u;
        case CH_TA_INT16:
        case CH_TA_UINT16:
            return 2u;
        case CH_TA_INT32:
        case CH_TA_UINT32:
        case CH_TA_FLOAT32:
            return 4u;
        case CH_TA_FLOAT64:
        case CH_TA_BIGINT64:
        case CH_TA_BIGUINT64:
            return 8u;
        default:
            return 1u;
    }
}

/* -------------------------------------------------------------------------
 * Cell Layouts (all 8-byte aligned inside contiguous cage)
 * ------------------------------------------------------------------------- */

typedef struct {
    uint8_t kind;
    uint8_t flags;
    uint16_t aux;
    uint32_t extra;
} ChCellHeader;

/* Dictionary shapes (ShapeTable.makeDictionary, LLP 0003 "Dictionary Shapes"): the private shape
 * of one CH_CELL_OBJECT that is used as a map (more than 65,535 properties, or many deletes). As
 * with a shared shape, one id identifies one layout: each add, delete, and attribute change gives
 * the dictionary shape a new id. The rules for C code:
 *   - Only one object has a dictionary shape id. C code never writes one to an object header, so
 *     no cached transition (PIC add kinds, byValSet, assignMergeCache, objRestCache, argsMapCache,
 *     the JSON caches) starts or ends at a dictionary shape, and no copy path (ObjectProperties.c,
 *     JSON templates) accepts one as a source shape.
 *   - A PIC (ChPic4) never holds a dictionary shape id (ch_pic_fields_have_dict_shape), because
 *     JIT code keeps the shapes of PIC entries. The global caches of ChVmState can hold one;
 *     JSVM empties them before an id is used again.
 * The slots of all other (shared) shapes are below 65,535; only a dictionary shape has larger
 * slots. The ids are above every shared shape id and below the cache sentinels (0xFFFFFFF0 and
 * up). */
#define CH_SHAPE_DICT_BASE     0xC0000000u
#define CH_SHAPE_DICT_END      0xF0000000u
#define CH_SHAPE_IS_DICT(s)    ((uint32_t)((uint32_t)(s) - CH_SHAPE_DICT_BASE) < (CH_SHAPE_DICT_END - CH_SHAPE_DICT_BASE))

typedef struct {
    ChCellHeader header;
    double value;
} ChBoxedDoubleCell;

/* header.aux = inlineCap, header.extra = shapeId */
/* Followed immediately by inlineCap * uint32_t SmallValue slots */
typedef struct {
    ChCellHeader header;
    uint32_t overflow; /* HeapPtr32 to SmallValueArrayCell, or 0 */
    uint32_t proto;    /* HeapPtr32 to prototype ObjectCell, or 0 */
} ChObjectCell;

/* header.aux = ElementsKind, header.extra = length */
typedef struct {
    ChCellHeader header;
    uint32_t storage;  /* HeapPtr32 to DoubleArrayCell or SmallValueArrayCell */
    uint32_t proto;    /* HeapPtr32 */
} ChArrayCell;

/* header.extra = capacity; followed by capacity * double */
typedef struct {
    ChCellHeader header;
    uint32_t len;
    uint32_t pad;
} ChDoubleArrayCell;

/* header.extra = capacity; followed by capacity * uint32_t SmallValue */
typedef struct {
    ChCellHeader header;
    uint32_t len;
    uint32_t pad;
} ChSmallValueArrayCell;

/* header.extra = byteLen; followed by byteLen UTF-8 bytes (padded to 8) */
typedef struct {
    ChCellHeader header;
    uint32_t hash;
    uint32_t pad;
} ChStringInlineCell;

/* header.extra = byteLen; flags may include CH_FLAG_HOST_ARENA */
typedef struct {
    ChCellHeader header;
    uint32_t hash;
    uint32_t arenaId;
    const uint8_t *ptr;
} ChStringExternalCell;

/* An append buffer is a block of the host string arena that holds the bytes of a string built
 * with `s += x`. Each result of the chain is a nursery CH_CELL_STRING_EXT cell with
 * CH_FLAG_HOST_ARENA and arenaId == CH_STRING_ARENA_APPEND. Its ptr is the first byte of the
 * buffer, and its byteLen is a prefix of the used bytes. This header is in the bytes before
 * ptr. A cell whose byteLen is equal to `used` is the tail view: an append copies only the new
 * bytes behind it. The bytes below `used` never change, so the older cells stay correct. */
// @ref LLP 0002#string-append-buffers -- views are nursery cells; a GC copies each live view inline
#define CH_STRING_ARENA_APPEND 1u
typedef struct {
    uint32_t used;
    uint32_t cap;
    /* The UTF-16 length of the first utf16Bytes bytes of the buffer (0 and 0 until
     * ch_string_utf16_len fills them). A view has no field for its UTF-16 length, so without
     * this each `s.length` of a non-ASCII view counts all its bytes. */
    uint32_t utf16Bytes;
    uint32_t utf16Len;
} ChAppendBufHeader;

/* header.aux = upvalCount, header.extra = fnId; followed by upvalCount * uint32_t SmallValue */
typedef struct {
    ChCellHeader header;
    uint32_t env;
    uint32_t pad;
} ChClosureCell;

/* Mutable captured variable box */
typedef struct {
    ChCellHeader header;
    uint32_t slot;
    uint32_t pad;
} ChUpvalCell;

/* ChArrayBufferCell.header.aux flags */
#define CH_AB_AUX_SHARED       1u
#define CH_AB_AUX_IMMUTABLE    2u
/* Inline cage-allocated backing bytes stored immediately after ChArrayBufferCell.
 * When set, externalId == 0, pad holds the immutable allocated byte capacity (<= 256),
 * header.extra holds the live byteLength (0 when detached), and GC updates `data` on move. */
#define CH_AB_AUX_INLINE       4u
/* The buffer has an object with its own properties and its prototype (JSVM.arrayExpandos), as CH_FLAG_TA_HAS_PROPS. */
#define CH_AB_AUX_HAS_PROPS    8u

/* header.extra = byteLen; flags may include CH_FLAG_DETACHED */
typedef struct {
    ChCellHeader header;
    uint32_t externalId;
    uint32_t pad;
    uint8_t *data;
} ChArrayBufferCell;

/* header.aux = TypedArrayKind, header.extra = elementLength */
typedef struct {
    ChCellHeader header;
    uint32_t buffer;     /* HeapPtr32 to ArrayBufferCell */
    uint32_t byteOffset;
} ChTypedArrayCell;

/* Compute live TypedArray element length (0 when detached or out-of-bounds on a shrunk resizable ArrayBuffer). */
static inline uint32_t ch_typed_array_live_len(const uint8_t *cage, uint32_t off) {
    ChTypedArrayCell ta;
    memcpy(&ta, cage + off, sizeof(ta));
    if (__builtin_expect(ta.buffer == 0, 0)) return 0u;
    ChCellHeader abHdr;
    memcpy(&abHdr, cage + ta.buffer, sizeof(abHdr));
    if (__builtin_expect((abHdr.flags & CH_FLAG_DETACHED) != 0, 0)) return 0u;
    if (__builtin_expect((abHdr.flags & CH_FLAG_AB_RESIZABLE) == 0, 1)) {
        return ta.header.extra;
    }
    uint32_t abLen = abHdr.extra;
    if (ta.byteOffset > abLen) return 0u;
    uint32_t elemSize = ch_typed_array_elem_size(ta.header.aux);
    if ((ta.header.flags & CH_FLAG_VIEW_AUTO_LEN) != 0) {
        return (abLen - ta.byteOffset) / elemSize;
    }
    uint64_t endByte = (uint64_t)ta.byteOffset + (uint64_t)ta.header.extra * (uint64_t)elemSize;
    if (endByte > (uint64_t)abLen) return 0u;
    return ta.header.extra;
}

/* header.extra = shapeId; maps directly to Swift class instance in HostObjectTable. Property caches compare only the
 * shape, so all objects with one shape have the same prototype. */
// @ref LLP 0003#shapes-of-swift-objects -- an object with another prototype gets another shape
typedef struct {
    ChCellHeader header;
    uint32_t hostId;
    uint32_t proto;
    uint32_t expando;   /* optional lazy ChObjectCell for JS-added own properties, or 0 */
    uint32_t classShape; /* the shape of the Swift class when header.extra is a different shape, else 0 */
} ChHostObjectCell;

/* header.extra = nativeFnId; proto holds `.prototype` for Swift class constructors */
typedef struct {
    ChCellHeader header;
    uint32_t hostId;
    uint32_t proto;     /* `.prototype` HeapPtr32 for constructors, or 0 */
} ChNativeFnCell;

/* ChNativeFnCell header.aux when CH_FLAG_JSI_HOST_FN is set. */
#define CH_JSI_FN_AUX_HOST_FN            0u
#define CH_JSI_FN_AUX_CLASS              1u /* class constructor: calling without `new` throws TypeError */
#define CH_JSI_FN_AUX_CLASS_CALLABLE     2u /* class constructor with CH_CLASS_ALLOW_CALL */

/* ChNativeFnCell header.aux on builtins that the interpreter runs in C (ch_interp_call_builtin in
 * Dispatch.c) when their arguments need no conversion; 0 = always call the Swift builtin. The C code
 * must give the same result as the Swift builtin, and it returns "not handled" for any other case. */
#define CH_NATIVE_FAST_NONE              0u
#define CH_NATIVE_FAST_MATH_FLOOR        1u
#define CH_NATIVE_FAST_MATH_CEIL         2u
#define CH_NATIVE_FAST_MATH_TRUNC        3u
#define CH_NATIVE_FAST_MATH_ABS          4u
#define CH_NATIVE_FAST_MATH_SQRT         5u
#define CH_NATIVE_FAST_MATH_ROUND        6u
#define CH_NATIVE_FAST_MATH_MIN          7u
#define CH_NATIVE_FAST_MATH_MAX          8u
#define CH_NATIVE_FAST_STR_CHAR_CODE_AT  9u
#define CH_NATIVE_FAST_ARRAY_POP         10u
#define CH_NATIVE_FAST_ARRAY_INDEX_OF    11u
#define CH_NATIVE_FAST_BIND_MAPPED_ARG   12u /* the compiler's __ch_bind_mapped_arg helper */
#define CH_NATIVE_FAST_FOR_IN_KEYS       13u /* the compiler's __ch_for_in_keys helper */
#define CH_NATIVE_FAST_ARRAY_ITER_NEXT   14u /* %ArrayIteratorPrototype%.next */
#define CH_NATIVE_FAST_ITER_STEP         15u /* the compiler's __ch_iter_step helper */
#define CH_NATIVE_FAST_GET_ITER          16u /* the compiler's __ch_get_iter helper */
#define CH_NATIVE_FAST_ITER_CLOSE        17u /* the compiler's __ch_iter_close helper */
#define CH_NATIVE_FAST_SPREAD_INTO       18u /* the compiler's __ch_spread_into helper */
#define CH_NATIVE_FAST_FN_APPLY          19u /* Function.prototype.apply */
#define CH_NATIVE_FAST_FN_CALL           20u /* Function.prototype.call */
#define CH_NATIVE_FAST_REFLECT_APPLY     21u /* Reflect.apply */
#define CH_NATIVE_FAST_OBJECT_ASSIGN     22u /* Object.assign */
#define CH_NATIVE_FAST_OBJECT_KEYS       23u /* Object.keys */
#define CH_NATIVE_FAST_REQUIRE_OBJ       24u /* the compiler's __ch_require_obj helper (destructuring) */
#define CH_NATIVE_FAST_STR_CHAR_AT       25u /* String.prototype.charAt */
#define CH_NATIVE_FAST_HAS_OWN_PROPERTY  26u /* Object.prototype.hasOwnProperty */
#define CH_NATIVE_FAST_OBJECT_HAS_OWN    27u /* Object.hasOwn */
#define CH_NATIVE_FAST_IN                28u /* the compiler's __ch_in helper (the `in` operator) */
#define CH_NATIVE_FAST_OBJECT_IS         29u /* Object.is */
#define CH_NATIVE_FAST_GET_PROTOTYPE_OF  30u /* Object.getPrototypeOf */
#define CH_NATIVE_FAST_ARRAY_IS_ARRAY    31u /* Array.isArray */
#define CH_NATIVE_FAST_ARRAY_SLICE       32u /* Array.prototype.slice */
#define CH_NATIVE_FAST_ARRAY_CONCAT      33u /* Array.prototype.concat */
#define CH_NATIVE_FAST_ARRAY_FROM        34u /* Array.from */
#define CH_NATIVE_FAST_ARRAY_INCLUDES    35u /* Array.prototype.includes */
/* A bound function made by Function.prototype.bind (JSVM.makeBoundFunction). Every one shares the
 * native id JSVM.boundFnCallId or JSVM.boundFnCtorId, and ChNativeFnCell.hostId is its own-property
 * object. While that object has shape vm->boundFnShape, its inline slots are: 0 the target
 * function, 1 the bound `this`, 2 an array of the bound arguments or undefined, 3 `length`,
 * 4 `name`. ch_interp_call_native handles this kind; ch_interp_call_builtin does not. */
#define CH_NATIVE_FAST_BOUND             36u
#define CH_BOUND_SLOT_TARGET 0u
#define CH_BOUND_SLOT_THIS   1u
#define CH_BOUND_SLOT_ARGS   2u
/* Array.prototype iteration methods. ch_interp_call_native runs them in C for arrays and plain
 * closure callbacks (see ch_interp_array_iter in Dispatch.c). */
#define CH_NATIVE_FAST_ARRAY_FOR_EACH    37u
#define CH_NATIVE_FAST_ARRAY_MAP         38u
#define CH_NATIVE_FAST_ARRAY_FILTER      39u
#define CH_NATIVE_FAST_ARRAY_SOME        40u
#define CH_NATIVE_FAST_ARRAY_EVERY       41u
#define CH_NATIVE_FAST_ARRAY_FIND        42u
#define CH_NATIVE_FAST_ARRAY_FIND_INDEX  43u
/* Reflect.construct. ch_interp_call_native pushes a construct frame for plain constructor closures
 * (see ch_interp_reflect_construct_frame in Dispatch.c). */
#define CH_NATIVE_FAST_REFLECT_CONSTRUCT 44u
/* Object.defineProperty (ch_object_define_property adds a new property to a plain object). */
#define CH_NATIVE_FAST_OBJECT_DEFINE_PROPERTY 45u
/* String called as a function, and the compiler's __ch_to_str helper (template literals). */
#define CH_NATIVE_FAST_TO_STRING         46u
/* The compiler's __ch_super_get(homeObject, receiver, key) helper (`super.key`, `super[key]`):
 * ch_interp_call_builtin reads an own data property of the plain-object [[Prototype]] of a plain-object
 * home object through the byValGet cache, which the Swift helper fills (JSVM.recordByValGet). */
#define CH_NATIVE_FAST_SUPER_GET         47u
/* String.prototype.split. ch_interp_call_builtin splits an ASCII string on a non-empty ASCII string
 * separator with no limit (ch_interp_string_split in Dispatch.c). */
#define CH_NATIVE_FAST_STR_SPLIT         48u
/* Map.prototype.get / set / has and Set.prototype.has / add on plain Map and Set objects, through
 * the ChCollTable of the receiver (ch_interp_coll_op in Dispatch.c). */
#define CH_NATIVE_FAST_MAP_GET           49u
#define CH_NATIVE_FAST_MAP_SET           50u
#define CH_NATIVE_FAST_MAP_HAS           51u
#define CH_NATIVE_FAST_SET_HAS           52u
#define CH_NATIVE_FAST_SET_ADD           53u
/* String.prototype.toUpperCase / toLowerCase on an ASCII string (ch_interp_string_case). */
#define CH_NATIVE_FAST_STR_TO_UPPER      54u
#define CH_NATIVE_FAST_STR_TO_LOWER      55u
/* Array.prototype.reduce: ch_interp_call_native runs it with the iteration methods above
 * (ch_interp_array_iter in Dispatch.c). */
#define CH_NATIVE_FAST_ARRAY_REDUCE      56u
/* Symbol.for: ch_interp_call_builtin returns the registered symbol for a string key from
 * ChVmState.symForCache, which the Swift Symbol.for fills (JSVM.noteSymbolFor). */
#define CH_NATIVE_FAST_SYMBOL_FOR        57u
/* The compiler's __ch_construct_args(target, newTarget, ...args) helper (`super(args)` with no
 * spread): Reflect.construct(target, args, newTarget) with the arguments passed directly, so no
 * argument array is made. ch_interp_call_native pushes a construct frame for plain constructor
 * closures (see ch_interp_reflect_construct_frame in Dispatch.c). */
#define CH_NATIVE_FAST_CONSTRUCT_ARGS    58u
/* Boolean(x) non-constructor call -> ch_inline_truthy_cage. */
#define CH_NATIVE_FAST_BOOLEAN           59u
/* String.prototype.startsWith / endsWith / includes on ASCII string receiver and search string. */
#define CH_NATIVE_FAST_STR_STARTS_WITH   60u
#define CH_NATIVE_FAST_STR_ENDS_WITH     61u
#define CH_NATIVE_FAST_STR_INCLUDES      62u
/* Generator.prototype.next on pre-shaped generator objects (ch_interp_gen_resume in Dispatch.c). */
#define CH_NATIVE_FAST_GEN_NEXT          63u
/* Compiler __ch_to_prop_key helper for string, symbol, and canonical array-index number keys. */
#define CH_NATIVE_FAST_TO_PROP_KEY       64u
/* Date.prototype.getTime / valueOf on plain Date instances (slot 0 of dateShapeId). */
#define CH_NATIVE_FAST_DATE_GET_TIME     65u
/* Date.parse on UTC / offset ISO-8601 date strings. */
#define CH_NATIVE_FAST_DATE_PARSE        66u
/* BigInt(str) for ASCII decimal strings fitting in uint64_t. */
#define CH_NATIVE_FAST_BIGINT_CTOR       67u
/* Reflect.defineProperty on plain objects (same fast path as Object.defineProperty, returns true). */
#define CH_NATIVE_FAST_REFLECT_DEFINE_PROPERTY 68u
/* String.prototype.substring / slice / indexOf on ASCII string receivers. */
#define CH_NATIVE_FAST_STR_SUBSTRING     69u
#define CH_NATIVE_FAST_STR_SLICE         70u
#define CH_NATIVE_FAST_STR_INDEX_OF      71u
/* Array.prototype.join on dense ASCII arrays and multi-arg Array.prototype.push. */
#define CH_NATIVE_FAST_ARRAY_JOIN        72u
#define CH_NATIVE_FAST_ARRAY_PUSH        73u
/* Object.entries on plain cached shapes and Array.prototype.flatMap on dense arrays. */
#define CH_NATIVE_FAST_OBJECT_ENTRIES    74u
#define CH_NATIVE_FAST_ARRAY_FLAT_MAP    75u
/* Trusted Release .chbc v2 fast path for __ch_regexp(pattern, flags) literals. */
#define CH_NATIVE_FAST_REGEXP_LITERAL    76u
/* Compiler's __ch_obj_rest(src, excludedKeys) helper (object rest destructuring). */
#define CH_NATIVE_FAST_OBJ_REST          77u
/* Compiler's __ch_to_numeric(v) helper (postfix ++/-- on member expressions). */
#define CH_NATIVE_FAST_TO_NUMERIC        78u
/* Compiler's __ch_construct_forward(target, newTarget) helper (default derived class constructors). */
#define CH_NATIVE_FAST_CONSTRUCT_FORWARD 79u
/* Pristine C fast paths for RegExp.prototype.exec / test and String.prototype.replace(re, str). */
#define CH_NATIVE_FAST_REGEXP_EXEC       80u
#define CH_NATIVE_FAST_REGEXP_TEST       81u
#define CH_NATIVE_FAST_STR_REPLACE       82u
/* Compiler's __ch_bind_this_cell(cell, inst) and __ch_peek_this_cell(cell) helpers (derived super()). */
#define CH_NATIVE_FAST_BIND_THIS_CELL    83u
#define CH_NATIVE_FAST_PEEK_THIS_CELL    84u
/* Map/Set delete (ch_interp_coll_op) and forEach (ch_interp_coll_for_each) C fast paths. */
#define CH_NATIVE_FAST_MAP_DELETE        85u
#define CH_NATIVE_FAST_SET_DELETE        86u
#define CH_NATIVE_FAST_MAP_FOR_EACH      87u
#define CH_NATIVE_FAST_SET_FOR_EACH      88u
/* Object.values and Object.create(null|obj) with one argument. */
#define CH_NATIVE_FAST_OBJECT_VALUES         89u
#define CH_NATIVE_FAST_OBJECT_CREATE         90u
/* Promise.resolve and async/await intrinsic helpers with C microtask queue fast paths. */
#define CH_NATIVE_FAST_PROMISE_RESOLVE       91u
#define CH_NATIVE_FAST_ASYNC_PROMISE         92u
#define CH_NATIVE_FAST_ASYNC_RESOLVE         93u
#define CH_NATIVE_FAST_AWAIT_THEN            94u
#define CH_NATIVE_FAST_ASYNC_PROMISE_RESOLVE 95u
/* Real-world string, array, number, Date.now, and WeakMap C fast paths. */
#define CH_NATIVE_FAST_STR_TRIM              96u
#define CH_NATIVE_FAST_ARRAY_SHIFT           97u
#define CH_NATIVE_FAST_ARRAY_UNSHIFT         98u
#define CH_NATIVE_FAST_ARRAY_SPLICE          99u
#define CH_NATIVE_FAST_DATE_NOW              100u
#define CH_NATIVE_FAST_NUMBER_IS_NAN         101u
#define CH_NATIVE_FAST_NUMBER_IS_FINITE      102u
#define CH_NATIVE_FAST_NUMBER_IS_INTEGER     103u
#define CH_NATIVE_FAST_NUMBER_IS_SAFE_INTEGER 104u
#define CH_NATIVE_FAST_PARSE_INT             105u
#define CH_NATIVE_FAST_PARSE_FLOAT           106u
#define CH_NATIVE_FAST_NUMBER_CTOR           107u
#define CH_NATIVE_FAST_WEAKMAP_GET           108u
#define CH_NATIVE_FAST_WEAKMAP_HAS           109u
#define CH_NATIVE_FAST_WEAKMAP_SET           110u
#define CH_NATIVE_FAST_WEAKMAP_DELETE        111u
/* Single-allocation template literal concat (__ch_tpl_concat) and evaluation-order primitive guard (__ch_tpl_prim). */
#define CH_NATIVE_FAST_TEMPLATE_CONCAT       112u
#define CH_NATIVE_FAST_TPL_PRIM              113u
/* Additional high-frequency String.prototype / Array.prototype C fast paths. */
#define CH_NATIVE_FAST_STR_TRIM_START        114u
#define CH_NATIVE_FAST_STR_TRIM_END          115u
#define CH_NATIVE_FAST_STR_REPEAT            116u
#define CH_NATIVE_FAST_STR_LAST_INDEX_OF     117u
#define CH_NATIVE_FAST_STR_AT                118u
#define CH_NATIVE_FAST_ARRAY_AT              119u
#define CH_NATIVE_FAST_ARRAY_REVERSE         120u
#define CH_NATIVE_FAST_ARRAY_FILL            121u
#define CH_NATIVE_FAST_ARRAY_LAST_INDEX_OF   122u
/* Real-world app & React Native interpreter fast paths. */
#define CH_NATIVE_FAST_OBJECT_FREEZE         123u
#define CH_NATIVE_FAST_OBJECT_IS_FROZEN      124u
#define CH_NATIVE_FAST_OBJECT_FROM_ENTRIES   125u
#define CH_NATIVE_FAST_STR_REPLACE_ALL       126u
#define CH_NATIVE_FAST_STR_PAD_START         127u
#define CH_NATIVE_FAST_STR_PAD_END           128u
#define CH_NATIVE_FAST_PRIV_IN               131u
#define CH_NATIVE_FAST_PROMISE_ALL           132u
#define CH_NATIVE_FAST_MAP_ITER_NEXT         133u
#define CH_NATIVE_FAST_SET_ITER_NEXT         134u
#define CH_NATIVE_FAST_FOR_IN_HAS            135u
#define CH_NATIVE_FAST_MATH_POW              137u
#define CH_NATIVE_FAST_NUMBER_TO_FIXED       138u
#define CH_NATIVE_FAST_MAP_KEYS              139u
#define CH_NATIVE_FAST_MAP_VALUES            140u
#define CH_NATIVE_FAST_MAP_ENTRIES           141u
#define CH_NATIVE_FAST_SET_VALUES            142u
#define CH_NATIVE_FAST_SET_ENTRIES           143u
#define CH_NATIVE_FAST_ITER_SELF             144u
#define CH_NATIVE_FAST_ASYNC_ITER_STEP_CHECK 145u
#define CH_NATIVE_FAST_ASYNC_CALL_METHOD     146u
#define CH_NATIVE_FAST_ASYNC_GEN_NEXT        147u
#define CH_NATIVE_FAST_ASYNC_GEN_RESUME      148u
#define CH_NATIVE_FAST_DV_GET_U8             149u
#define CH_NATIVE_FAST_DV_SET_U8             150u
#define CH_NATIVE_FAST_DV_GET_I8             151u
#define CH_NATIVE_FAST_DV_SET_I8             152u
#define CH_NATIVE_FAST_DV_GET_U16            153u
#define CH_NATIVE_FAST_DV_SET_U16            154u
#define CH_NATIVE_FAST_DV_GET_I16            155u
#define CH_NATIVE_FAST_DV_SET_I16            156u
#define CH_NATIVE_FAST_DV_GET_U32            157u
#define CH_NATIVE_FAST_DV_SET_U32            158u
#define CH_NATIVE_FAST_DV_GET_I32            159u
#define CH_NATIVE_FAST_DV_SET_I32            160u
#define CH_NATIVE_FAST_DV_GET_F32            161u
#define CH_NATIVE_FAST_DV_SET_F32            162u
#define CH_NATIVE_FAST_DV_GET_F64            163u
#define CH_NATIVE_FAST_DV_SET_F64            164u
#define CH_NATIVE_FAST_STR_FROM_CHAR_CODE    165u
#define CH_NATIVE_FAST_WEAKSET_HAS           166u
#define CH_NATIVE_FAST_WEAKSET_ADD           167u
#define CH_NATIVE_FAST_WEAKSET_DELETE        168u
#define CH_NATIVE_FAST_MATH_SIN              169u
#define CH_NATIVE_FAST_MATH_COS              170u
#define CH_NATIVE_FAST_MATH_LOG              171u
#define CH_NATIVE_FAST_MATH_EXP              172u
#define CH_NATIVE_FAST_MATH_ATAN2            173u
#define CH_NATIVE_FAST_MATH_IMUL             174u
#define CH_NATIVE_FAST_MATH_CLZ32            175u
#define CH_NATIVE_FAST_TDZ_GET               176u /* __ch_tdz_get(value, name) */
/* The constructors Map and Set (ch_coll_construct). A call without `new` goes to Swift. */
#define CH_NATIVE_FAST_MAP_CTOR              177u
#define CH_NATIVE_FAST_SET_CTOR              178u
#define CH_NATIVE_FAST_STRING_ITER       179u /* String.prototype[Symbol.iterator] */
#define CH_NATIVE_FAST_STRING_ITER_NEXT  180u /* %StringIteratorPrototype%.next */
#define CH_NATIVE_FAST_ITER_STEP_ARG     181u /* the __ch_iter_step_arg helper (yield*) */
#define CH_NATIVE_FAST_MAKE_GENERATOR    182u /* the __ch_make_generator helper */
#define CH_NATIVE_FAST_MAP_CLEAR         183u
#define CH_NATIVE_FAST_SET_CLEAR         184u
#define CH_NATIVE_FAST_PROMISE_THEN      185u
#define CH_NATIVE_FAST_PROMISE_CATCH     186u
#define CH_NATIVE_FAST_PROMISE_SETTLE    187u /* (box, state, value): the body of the resolve and reject functions */
/* The constructor Promise (ch_promise_construct). A call without `new` goes to Swift. */
#define CH_NATIVE_FAST_PROMISE_CTOR      188u
#define CH_NATIVE_FAST_ASYNC_REJECT      189u /* the __ch_async_reject helper */
#define CH_NATIVE_FAST_ARRAY_WITH        190u
#define CH_NATIVE_FAST_ARRAY_TO_REVERSED 191u
#define CH_NATIVE_FAST_ARRAY_TO_SPLICED  192u
#define CH_NATIVE_FAST_STR_SUBSTR        193u
#define CH_NATIVE_FAST_STR_CONCAT        194u
#define CH_NATIVE_FAST_OBJECT_TO_STRING  195u /* Object.prototype.toString */
#define CH_NATIVE_FAST_MATH_RANDOM       196u
#define CH_NATIVE_FAST_REFLECT_GET       197u
#define CH_NATIVE_FAST_REFLECT_HAS       198u
/* JSON.parse(text) and JSON.stringify(value) without other arguments (ch_interp_json_builtin) */
#define CH_NATIVE_FAST_JSON_PARSE        199u
#define CH_NATIVE_FAST_JSON_STRINGIFY    200u
/* Array.prototype.sort and toSorted (ch_interp_array_sort) */
#define CH_NATIVE_FAST_ARRAY_SORT        201u
#define CH_NATIVE_FAST_ARRAY_TO_SORTED   202u
#define CH_NATIVE_FAST_STR_MATCH         203u
#define CH_NATIVE_FAST_STR_LOCALE_COMPARE 204u
#define CH_NATIVE_FAST_PLAIN_ARRAY       205u /* the compiler's __ch_plain_array helper (array patterns) */
#define CH_NATIVE_FAST_SPREAD_NEW        206u /* the compiler's __ch_spread_new helper ([...src, x]) */
/* Generator.prototype.return and throw (ch_interp_gen_resume, as CH_NATIVE_FAST_GEN_NEXT) */
#define CH_NATIVE_FAST_GEN_RETURN        207u
#define CH_NATIVE_FAST_GEN_THROW         208u
#define CH_NATIVE_FAST_OBJECT_GET_OWN_PROP_DESC 209u /* Object.getOwnPropertyDescriptor */
#define CH_NATIVE_FAST_OBJ_SPREAD        210u /* the compiler's __ch_obj_spread helper ({ ...source }) */
/* `keys`, `values`, and `entries` of Array.prototype, and then of %TypedArray%.prototype. The order is that of the
 * kinds of the iterator (0 = keys, 1 = values, 2 = entries). */
#define CH_NATIVE_FAST_ARRAY_KEYS        211u
#define CH_NATIVE_FAST_ARRAY_VALUES      212u
#define CH_NATIVE_FAST_ARRAY_ENTRIES     213u
#define CH_NATIVE_FAST_TA_KEYS           214u
#define CH_NATIVE_FAST_TA_VALUES         215u
#define CH_NATIVE_FAST_TA_ENTRIES        216u
#define CH_NATIVE_FAST_PROMISE_ALL_SETTLED 217u
#define CH_NATIVE_FAST_PROMISE_ANY       218u
#define CH_NATIVE_FAST_PROMISE_RACE      219u
/* TypedArray and ArrayBuffer C fast paths (TypedArrays.c) */
#define CH_NATIVE_FAST_TA_AT             220u
#define CH_NATIVE_FAST_TA_FILL           221u
#define CH_NATIVE_FAST_TA_COPY_WITHIN    222u
#define CH_NATIVE_FAST_TA_SET            223u
#define CH_NATIVE_FAST_TA_REVERSE        224u
#define CH_NATIVE_FAST_TA_INDEX_OF       225u
#define CH_NATIVE_FAST_TA_LAST_INDEX_OF  226u
#define CH_NATIVE_FAST_TA_INCLUDES       227u
#define CH_NATIVE_FAST_TA_SORT           228u
#define CH_NATIVE_FAST_TA_JOIN           229u
#define CH_NATIVE_FAST_AB_IS_VIEW        230u
/* Additional String C fast paths (Strings.c) */
#define CH_NATIVE_FAST_STR_IS_WELL_FORMED 231u
#define CH_NATIVE_FAST_STR_TO_WELL_FORMED 232u
#define CH_NATIVE_FAST_STR_CODE_POINT_AT 233u
#define CH_NATIVE_FAST_STR_FROM_CODE_POINT 234u
/* Remaining Array C fast paths (Dispatch.c) */
#define CH_NATIVE_FAST_ARRAY_COPY_WITHIN 235u
#define CH_NATIVE_FAST_ARRAY_FLAT        236u
#define CH_NATIVE_FAST_ARRAY_OF          237u
#define CH_NATIVE_FAST_ARRAY_FIND_LAST   238u
#define CH_NATIVE_FAST_ARRAY_FIND_LAST_INDEX 239u
#define CH_NATIVE_FAST_ARRAY_REDUCE_RIGHT 240u
/* Date, Number formatting, and remaining DataView C fast paths */
#define CH_NATIVE_FAST_DATE_TO_ISO       241u
#define CH_NATIVE_FAST_NUMBER_TO_EXPONENTIAL 242u
#define CH_NATIVE_FAST_NUMBER_TO_PRECISION 243u
#define CH_NATIVE_FAST_DV_GET_F16        244u
#define CH_NATIVE_FAST_DV_SET_F16        245u
#define CH_NATIVE_FAST_DV_GET_BI64       246u
#define CH_NATIVE_FAST_DV_SET_BI64       247u
#define CH_NATIVE_FAST_DV_GET_BU64       248u
#define CH_NATIVE_FAST_DV_SET_BU64       249u
/* Extended 16-bit fast-builtin families: low byte (250..254) indexes the 256-entry leaf dispatch
 * tables; high byte (kind >> 8) selects the sub-operation inside ch_interp_call_builtin. */
#define CH_NATIVE_FAST_ATOMICS           250u
#define CH_NATIVE_FAST_SET_OP            251u
#define CH_NATIVE_FAST_MATH_UNARY        252u
#define CH_NATIVE_FAST_CODEC             253u
#define CH_NATIVE_FAST_PROMISE_EXT       254u
#define CH_NATIVE_FAST_SUB(base, sub)    ((uint32_t)(base) | ((uint32_t)(sub) << 8))

/* Sub-operations for CH_NATIVE_FAST_PROMISE_EXT (stored in kind >> 8). */
#define CH_PROMISE_EXT_REJECT            0u

/* The atoms: one number for each property name. AtomStore.h has the functions. */
typedef struct {
    uint32_t off;         /* of the name in ChAtomStore.bytes */
    uint32_t lenAndFlags; /* the length in bytes, and bit 31 when all bytes are ASCII */
    uint32_t hash;
} ChAtomMeta;
_Static_assert(sizeof(ChAtomMeta) == 12u, "ChAtomMeta must be 12 bytes");

typedef struct ChAtomStore {
    uint8_t *bytes;
    ChAtomMeta *metas;
    uint32_t *buckets;
    uint32_t bucketCap; /* a power of two */
    uint32_t count;
    uint32_t metaCap;
    uint32_t pad;
    size_t byteCount;
    size_t byteCap;
    size_t bytesMapped; /* the size for ch_vm_free, or 0 for memory from malloc */
    size_t metasMapped;
} ChAtomStore;

/* The shared shapes and their properties (LLP 0003#shared-property-store). ShapeStore.h has the functions.
 * ChPropEntry is one property, and ChPropTable is a list of properties in the block `ChShapeStore.words`. */
typedef struct {
    uint32_t atom;
    uint16_t slot;
    uint8_t attrs;
    uint8_t pad;
} ChPropEntry;
_Static_assert(sizeof(ChPropEntry) == 8u, "ChPropEntry must be 8 bytes");

typedef struct {
    uint32_t entries; /* the word where the entries start */
    uint32_t count;
    uint32_t buckets; /* the word where the hash index starts, or 0 for a short table */
    uint8_t entriesLog2;
    uint8_t bucketsLog2;
    uint16_t pad;
} ChPropTable;
_Static_assert(sizeof(ChPropTable) == 16u, "ChPropTable must be 16 bytes");

/* One shape. Only the fields firstEdge* and `simple` change after its creation. The fields firstEdge* hold the first
 * transition from the shape. The others are in `ChShapeStore.extraEdges`. */
typedef struct {
    uint32_t parent;
    uint32_t atomId;     /* the property that the shape adds to its parent, or 0 for other changes */
    uint16_t slot;       /* the slot of this property */
    uint16_t propCount;  /* the number of slots: the properties, and the slots that deletes left */
    uint32_t table;      /* the properties are the first `tableCount` entries of this table */
    uint32_t tableCount;
    uint32_t firstEdgeAtom; /* CH_SHAPE_NONE without a transition */
    uint32_t firstEdgeTarget;
    uint8_t firstEdgeMeta;  /* the tag (ch_shape_edge_tag), and bit 7 when `extraEdges` has more transitions */
    uint8_t defaultAttrsOnly;
    uint8_t special;        /* CH_SHAPE_HAS_*: operations on an object with one of them need Swift */
    uint8_t simple;         /* CH_SHAPE_SIMPLE_*: the result of ch_shape_is_simple */
} ChShapeDesc;
_Static_assert(sizeof(ChShapeDesc) == 32u, "ChShapeDesc must be 32 bytes");

typedef struct {
    uint32_t shape; /* CH_SHAPE_NONE in an empty entry */
    uint32_t atom;
    uint32_t target;
    uint8_t tag;
    uint8_t pad0;
    uint16_t pad1;
} ChExtraEdgeEntry;
_Static_assert(sizeof(ChExtraEdgeEntry) == 16u, "ChExtraEdgeEntry must be 16 bytes");

#define CH_SHAPE_NONE           0xFFFFFFFFu
#define CH_SHAPE_HAS_SYM_PRIM   1u /* the property ChShapeStore.symPrimAtom: the object of a primitive value */
#define CH_SHAPE_HAS_LAZY_PROPS 2u /* the property ChShapeStore.lazyPropsAtom */
#define CH_SHAPE_SIMPLE_UNKNOWN 0u
#define CH_SHAPE_SIMPLE_YES     1u
#define CH_SHAPE_SIMPLE_NO      2u
#define CH_SHAPE_SLAB_SHIFT     9u
#define CH_SHAPE_SLAB_SIZE      (1u << CH_SHAPE_SLAB_SHIFT) /* shapes in a slab: 16 KiB */
#define CH_SHAPE_MAX_SLOTS      65535u /* of a shared shape. An object with more gets a dictionary shape. */
#define CH_PROP_HASH            2654435761u
#define CH_PROP_RANGE_CLASSES   32u

typedef struct {
    uint32_t atom;
    uint8_t attrs;
    uint8_t isAccessor;
    uint16_t pad;
} ChBatchShapeEntry;
_Static_assert(sizeof(ChBatchShapeEntry) == 8u, "ChBatchShapeEntry must be 8 bytes");

#define CH_BATCH_SHAPE_CACHE_SIZE 512u
#define CH_BATCH_SHAPE_CACHE_MASK (CH_BATCH_SHAPE_CACHE_SIZE - 1u)
typedef struct {
    uint64_t hash;
    uint32_t startShape;
    uint32_t targetShape;
    uint16_t inlineKey;
    uint16_t addedCount;
    uint32_t pad;
    uint64_t accMask;
} ChBatchShapeSlot;

#define CH_DICT_DEAD_ATOM       0xFFFFFFFFu

typedef struct {
    uint32_t atom;
    uint32_t slot;
    uint8_t attrs;
    uint8_t pad0;
    uint16_t pad1;
} ChDictEntry;
_Static_assert(sizeof(ChDictEntry) == 12u, "ChDictEntry must be 12 bytes");

typedef struct ChDictShape {
    ChDictEntry *entries;
    uint32_t entryCount;
    uint32_t entryCap;
    uint32_t *buckets;     /* entryIdx + 1, 0 = empty; bucketCap is power of two */
    uint32_t bucketCap;
    uint32_t liveCount;
    uint32_t slotCount;
    uint32_t *freeSlots;
    uint32_t freeSlotCount;
    uint32_t freeSlotCap;
    uint32_t nonDefaultAttrCount;
    uint32_t id;           /* current dictionary shape id, or 0 while assigning */
    uint32_t prevId;       /* previous id kept valid until next mutation, or 0 */
    uint8_t special;       /* CH_SHAPE_HAS_SYM_PRIM | CH_SHAPE_HAS_LAZY_PROPS */
    uint8_t marked;
    uint8_t pinned;
    uint8_t pad;
} ChDictShape;

/* All shapes of a VM (shared slabs + lazily allocated dictionary shapes table). */
typedef struct ChShapeStore {
    ChShapeDesc **slabs; /* they never move, but this list does */
    uint32_t slabCount;
    uint32_t slabCap;
    uint32_t count;
    uint32_t tableCount;
    ChPropTable *tables;
    uint8_t *words;      /* the entries and the hash indexes of all tables. Word 0 is not used. */
    uint64_t wordCount;
    uint64_t wordCap;
    uint32_t tableCap;
    uint32_t extraEdgeCap; /* a power of two, or 0 */
    ChExtraEdgeEntry *extraEdges;
    uint32_t extraEdgeCount;
    uint32_t watchedAtom;  /* a new shape with this property sets *watchedAtomFlag to 1 */
    uint32_t *watchedAtomFlag;
    uint32_t symPrimAtom;
    uint32_t lazyPropsAtom;
    /* The first free range of 1 << i words, or 0. The first word of a free range has the offset of the next one. */
    uint32_t freeRanges[CH_PROP_RANGE_CLASSES];
    /* Lazy 512-slot batch shape transition cache (NULL until first cacheable batch). */
    ChBatchShapeSlot *batchCache;
    /* Dictionary shapes table (NULL until first dictionary shape is created). */
    ChDictShape **dictSlots;
    uint32_t dictSlotCap;
    uint32_t dictIdsInUse;
    uint32_t nextDictId;
    uint32_t dictIdLimit;
    uint32_t dictCount;
    uint32_t dictCountAfterSweep;
    uint32_t dictIdWraps;
    uint32_t dictSweepMinimum;
    ChDictShape *lastTouchedDict;
    ChDictShape **pinnedDicts;
    uint32_t pinnedDictCount;
    uint32_t pinnedDictCap;
    uint8_t dictSweepActive;
    uint8_t dictSweepWanted;
    uint16_t dictPad;
    void (*onDictIdWrap)(void *ctx);
    void (*onDictSweepWanted)(void *ctx);
    void *dictCallbackCtx;
} ChShapeStore;

#define CH_FREEZE_CACHE_SIZE                 256u
#define CH_FREEZE_CACHE_MASK                 255u
typedef struct {
    uint32_t srcShape;
    uint32_t dstShape;
    uint32_t epoch;
    uint32_t propCount;
} ChFreezeCacheEntry;

#define CH_REGEXP_FAST_CACHE_SIZE        2048u
#define CH_REGEXP_FAST_CACHE_MASK        2047u

typedef struct {
    uint32_t patOff;
    uint32_t flgOff;
    uint32_t flagsRaw;
    uint32_t numRanges;
    void    *nativeRegex;
    uint8_t  fastMatchKind; /* CH_RE_INLINE_* */
    uint8_t  fastLitLen;
    uint8_t  fastLit[6];
} ChRegExpFastEntry;

/* Direct-mapped cache for __ch_obj_rest(src, excludedKeys) (0..8 excluded ASCII keys matched by
 * cached global atomId on ChStringInlineCell.pad, 0..12 copied data slots from inline or overflow
 * storage). Value-copied atomIds and shape ids; zero GC pointers. */
#define CH_OBJ_REST_CACHE_SIZE  256u
#define CH_OBJ_REST_CACHE_MASK  255u
#define CH_OBJ_REST_MAX_EXCL    8u
#define CH_OBJ_REST_MAX_COPY    12u
typedef struct {
    uint32_t exclAtoms[CH_OBJ_REST_MAX_EXCL];
    uint32_t srcShapeId;
    uint32_t dstShapeId;
    uint32_t epoch;
    uint16_t dstInlineCap; /* >= 4, >= numCopy */
    uint8_t  exclCount;    /* 0..CH_OBJ_REST_MAX_EXCL */
    uint8_t  numCopy;      /* 0..CH_OBJ_REST_MAX_COPY */
    uint8_t  valid;        /* 1 = populated */
    uint8_t  pad0[3];
    uint8_t  srcSlots[CH_OBJ_REST_MAX_COPY];
} ChObjRestEntry;

static inline uint32_t ch_obj_rest_hash(uint32_t srcShapeId, const uint32_t *exclAtoms, uint32_t exclCount) {
    uint32_t h = (srcShapeId * 2246822519u) ^ (exclCount * 2654435761u);
    for (uint32_t i = 0; i < exclCount; i++) {
        h = (h ^ exclAtoms[i]) * 2654435761u;
    }
    return (h ^ (h >> 16)) & CH_OBJ_REST_CACHE_MASK;
}

/* FIFO microtask queue entry shared by Swift queueMicrotask and C async/await fast paths. */
#define CH_MICROTASK_FLAG_ARG1_TRUE       1u /* pass CH_ETAG_TRUE as 2nd arg (direct async rejection) */
#define CH_MICROTASK_FLAG_RESOLVE_PROMISE 2u /* entry.callback is pending Promise, entry.arg0 is fulfillment value */
/* Promise jobs (main realm). With REACTION, `callback` is a reaction record (promiseRecShapeId: onFulfilled,
 * onRejected, derived promise) and `arg0` the result of its promise. With ADOPT, `callback` is a
 * pending promise that takes the state of the promise `arg0` (NewPromiseResolveThenableJob for a
 * promise with the built-in `then`). REACTION | ARG1_TRUE is a reaction to a rejection, and
 * RESOLVE_PROMISE | ARG1_TRUE rejects the promise. */
// @ref LLP 0007#promise-jobs -- both microtask loops in C and the one in Swift run these entries
#define CH_MICROTASK_FLAG_REACTION        4u
#define CH_MICROTASK_FLAG_ADOPT           8u
#define CH_MICROTASK_PROMISE_JOB          14u /* one of the three flags above */
/* ChVmState.promiseRejectionHooks */
#define CH_REJECTIONS_HOOKS 1u /* functions of JSVM.setPromiseRejectionHooks: Swift does these cases */
#define CH_REJECTIONS_LIST  2u /* JSVM.uncaughtErrorHandler: C adds the promise to rejectedPromises */

/* Promise.all, allSettled, any, and race have one state object with these inline slots. The first two are the
 * {promise, done} box of the resolve and reject functions of the result (promiseBoxShapeId). An element is a
 * reaction record with the state in slot 2 and its index (a small integer) in slot 3. */
// @ref LLP 0007#promise-combinators -- C and Swift use the same objects
#define CH_COMB_PROMISE   0u
#define CH_COMB_DONE      1u
#define CH_COMB_VALUES    2u /* the array of the results or of the errors */
#define CH_COMB_REMAINING 3u /* the elements without a result, plus 1 while Swift reads the iterable */
#define CH_COMB_KIND      4u /* CH_COMB_KIND_* */
#define CH_COMB_FINISH    5u /* undefined, or the function that gets the result for a subclass (Swift only) */
#define CH_COMB_SLOTS     6u
#define CH_COMB_KEYS      6u /* the names for allKeyed and allSettledKeyed (Swift only) */
#define CH_COMB_KIND_ALL               0u
#define CH_COMB_KIND_ALL_SETTLED       1u
#define CH_COMB_KIND_ANY               2u
#define CH_COMB_KIND_RACE              3u
#define CH_COMB_KIND_ALL_KEYED         4u
#define CH_COMB_KIND_ALL_SETTLED_KEYED 5u
typedef struct {
    uint64_t callback;
    uint64_t arg0;              /* CH_ETAG_EMPTY = 0 args */
    uint32_t swallowJSException;
    uint32_t pad;               /* CH_MICROTASK_FLAG_* */
} ChMicrotaskEntry;

/* Direct-mapped merge cache for Object.assign(target, src) when target is already non-empty
 * (e.g. Object.assign({}, s1, s2, s3) or Object.assign({ a: 1 }, patch)). Keyed by
 * (targetShape, srcShape, targetInlineCap); stores final resultShape and destination slot indices.
 * targetShape 0 is an empty target with a different number of inline slots than the source: the slots
 * are the same as in the source, so dstSlots is not used and srcCount can be up to 255.
 * Zero GC pointers; invalidated via picEpoch. Never caches dictionary shapes. */
#define CH_ASSIGN_MERGE_CACHE_SIZE 256u
#define CH_ASSIGN_MERGE_CACHE_MASK 255u
#define CH_ASSIGN_MERGE_MAX_PROPS  16u
typedef struct {
    uint32_t targetShape;
    uint32_t srcShape;
    uint32_t resultShape;
    uint32_t epoch;
    uint16_t targetInlineCap;
    uint8_t  srcCount;    /* 1..CH_ASSIGN_MERGE_MAX_PROPS */
    uint8_t  totalSlots;  /* total slots on resultShape (inline + overflow) */
    uint8_t  valid;       /* 1 = populated */
    uint8_t  replaces;    /* 1 = the target has a property of the source already */
    uint8_t  pad0[2];
    uint8_t  dstSlots[CH_ASSIGN_MERGE_MAX_PROPS];
} ChAssignMergeEntry;

/* The fields of a property descriptor with a shape: bit k of `has`, and the slot, for each name in descFieldAtoms. */
#define CH_DESCRIPTOR_LAYOUTS 16u
typedef struct {
    uint32_t shape;
    uint8_t  has;
    uint8_t  slots[6];
    uint8_t  pad;
} ChDescriptorLayout;

static inline uint32_t ch_assign_merge_hash(uint32_t targetShape, uint32_t srcShape, uint16_t targetInlineCap) {
    uint32_t h = (targetShape * 2654435761u) ^ (srcShape * 2246822519u) ^ ((uint32_t)targetInlineCap * 3266489917u);
    return (h ^ (h >> 16)) & CH_ASSIGN_MERGE_CACHE_MASK;
}

/* A Symbol.for cache entry: a string key of at most 16 bytes in ch_byval_pack_key form, and its
 * registered symbol (a raw JSValue; 0 = an empty entry). The symbol is a heap pointer, so every GC
 * empties the cache (JSVM.visitRoots). */
typedef struct {
    uint64_t keyLo;
    uint64_t keyHi;
    uint32_t keyLen;
    uint32_t pad;
    uint64_t sym;
} ChSymForEntry;
#define CH_SYMFOR_CACHE_SIZE 16u

/* ChAccessorCell.header.aux flags: when set, getterFnId / setterFnId holds a GC-traced SmallValue
 * for the JS callable directly instead of a native function table ID. */
#define CH_ACC_AUX_JS_GETTER   0x0001u
#define CH_ACC_AUX_JS_SETTER   0x0002u
/* From this bit, the kind of a native getter that C code can run itself (ch_native_getter), or 0. */
#define CH_ACC_AUX_GETTER_SHIFT 8u
#define CH_GETTER_TA_LENGTH      1u
#define CH_GETTER_TA_BYTE_LENGTH 2u
#define CH_GETTER_TA_BYTE_OFFSET 3u
#define CH_GETTER_TA_BUFFER      4u
#define CH_GETTER_AB_BYTE_LENGTH 5u
#define CH_GETTER_DV_BUFFER      6u

/* Prototype / own getter/setter accessor descriptor for Swift and JS properties */
typedef struct {
    ChCellHeader header;
    uint32_t getterFnId;     /* native fn id (CH_NO_ACCESSOR_FN = none), or SmallValue if CH_ACC_AUX_JS_GETTER */
    uint32_t setterFnId;     /* native fn id (CH_NO_ACCESSOR_FN = none), or SmallValue if CH_ACC_AUX_JS_SETTER */
    uint32_t fastGetterId;   /* 0xffffffff = use slow getterFnId */
    uint32_t fastSetterId;   /* 0xffffffff = use slow setterFnId */
} ChAccessorCell;

/* BigInt cell under CH_PTAG_CELL.
 * header.aux: bit 0 = negative (1 if < 0, 0 if >= 0).
 * header.extra: limbCount (0 for 0n; 1 for any non-zero 64-bit value).
 * Followed immediately by limbCount * uint64_t little-endian magnitude limbs. */
typedef struct {
    ChCellHeader header;
} ChBigIntCell;

/* Symbol cell under CH_PTAG_CELL. The keys of private names (`#x`) are such cells too, but no script
 * code can get them.
 * header.aux: CH_SYMBOL_* bits.
 * header.extra: unique symbol id, or, with CH_SYMBOL_PRIVATE_DEFINE, the atom of the private name. */
// @ref LLP 0003#private-names -- a read or a write with a private key never looks at a prototype or a proxy trap
#define CH_SYMBOL_REGISTERED     1u /* in the registry of Symbol.for */
#define CH_SYMBOL_PRIVATE        2u /* the key of a private field, or the brand of a class */
#define CH_SYMBOL_PRIVATE_DEFINE 4u /* with CH_SYMBOL_PRIVATE: a write with this key adds the field */
#define CH_SYMBOL_BRAND          8u /* with CH_SYMBOL_PRIVATE: shows that an object has the private methods of a class */
#define CH_SYMBOL_STATIC_BRAND  16u /* with CH_SYMBOL_BRAND: the brand is for the class itself */
typedef struct {
    ChCellHeader header;
    uint32_t atomId;   /* pre-interned ShapeTable atomId for O(1) property & JSI PropNameID lookup */
    uint32_t descOff;  /* HeapPtr32 to description string cell, or 0 for undefined */
} ChSymbolCell;

/* header.aux flag on CH_CELL_NATIVE_STATE and CH_CELL_JSI_HOST_OBJ when explicit
 * external memory pressure was recorded via setExternalMemoryPressure(obj, bytes).
 * On CH_CELL_NATIVE_STATE the byte count is stored in pad0 (low 32) and pad1 (high 32).
 * On CH_CELL_JSI_HOST_OBJ the byte count (clamped to UINT32_MAX) is stored in pad. */
#define CH_NS_AUX_HAS_PRESSURE 1u

/* Dynamic JSI HostObject cell under CH_PTAG_OBJECT.
 * header.extra = jsiHostObjId in VM's JSI HostObject table. */
typedef struct {
    ChCellHeader header;
    uint32_t proto;    /* HeapPtr32 to prototype ObjectCell */
    uint32_t pad;      /* explicit external pressure bytes when header.aux & CH_NS_AUX_HAS_PRESSURE */
} ChJsiHostObjectCell;

/* NativeState attachment cell stored in an invisible internal slot on CH_CELL_OBJECT.
 * header.extra = nativeStateId in VM's NativeState table (0 for pressure-only cells; finalized on GC sweep). */
typedef struct {
    ChCellHeader header;
    uint32_t pad0;     /* low 32 bits of explicit external pressure when CH_NS_AUX_HAS_PRESSURE */
    uint32_t pad1;     /* high 32 bits of explicit external pressure when CH_NS_AUX_HAS_PRESSURE */
} ChNativeStateCell;

/* ES6 Proxy cell under CH_PTAG_OBJECT (target = object/closure, handler = object or 0 if revoked). */
typedef struct {
    ChCellHeader header;
    uint32_t target;
    uint32_t handler;
} ChProxyCell;

/* DataView cell under CH_PTAG_OBJECT (header.extra = byteLength). */
typedef struct {
    ChCellHeader header;
    uint32_t buffer;
    uint32_t byteOffset;
} ChDataViewCell;

#define CH_NO_ACCESSOR_FN      0xffffffffu

/* -------------------------------------------------------------------------
 * Bytecode Opcodes (32-bit instruction words, optional 32-bit extension word)
 *   bits  0.. 7: opcode (uint8_t)
 *   bits  8..15: a (uint8_t)
 *   bits 16..23: b (uint8_t)
 *   bits 24..31: c (uint8_t)
 *   For ABx / AsBx: bx = (uint16_t)(word >> 16), sbx = (int16_t)(word >> 16)
 * ------------------------------------------------------------------------- */

enum ChOpcode {
    CH_OP_NOP = 0,
    CH_OP_LOAD_CONST = 1,     /* a = dst, bx = constIdx */
    CH_OP_LOAD_INT = 2,       /* a = dst, sbx = int16 */
    CH_OP_LOAD_IMM = 3,       /* a = dst, b = immKind (0=undef,1=null,2=false,3=true) */
    CH_OP_LOAD_STR = 4,       /* a = dst, bx = strPoolIdx */
    CH_OP_MOVE = 5,           /* a = dst, b = src */

    CH_OP_ADD = 6,            /* a = b + c */
    CH_OP_SUB = 7,            /* a = b - c */
    CH_OP_MUL = 8,            /* a = b * c */
    CH_OP_DIV = 9,            /* a = b / c */
    CH_OP_MOD = 10,           /* a = b % c */
    CH_OP_NEG = 11,           /* a = -b */
    CH_OP_NOT = 12,           /* a = !b */

    CH_OP_BIT_AND = 13,       /* a = (i32)b & (i32)c */
    CH_OP_BIT_OR = 14,        /* a = (i32)b | (i32)c */
    CH_OP_BIT_XOR = 15,       /* a = (i32)b ^ (i32)c */
    CH_OP_SHL = 16,           /* a = (i32)b << (c & 31) */
    CH_OP_SHR = 17,           /* a = (i32)b >> (c & 31) */
    CH_OP_USHR = 18,          /* a = (u32)b >> (c & 31) */

    CH_OP_LT = 19,            /* a = b < c */
    CH_OP_LE = 20,            /* a = b <= c */
    CH_OP_GT = 21,            /* a = b > c */
    CH_OP_GE = 22,            /* a = b >= c */
    CH_OP_EQ = 23,            /* a = b == c */
    CH_OP_NEQ = 24,           /* a = b != c */
    CH_OP_STRICT_EQ = 25,     /* a = b === c */
    CH_OP_STRICT_NEQ = 26,    /* a = b !== c */

    CH_OP_JMP = 27,           /* pc += sbx (relative to instruction after JMP) */
    CH_OP_JMP_FALSE = 28,     /* if !truthy(a): pc += sbx */
    CH_OP_JMP_TRUE = 29,      /* if truthy(a): pc += sbx */

    CH_OP_NEW_OBJECT = 30,    /* a = new Object(inlineCap=b) */
    CH_OP_NEW_ARRAY = 31,     /* a = new Array(len=b, elemKind=c) */
    CH_OP_GET_PROP = 32,      /* a = b[atom]; extra word: (icIdx << 16) | atomId */
    CH_OP_SET_PROP = 33,      /* a[atom] = b; extra word: (icIdx << 16) | atomId */
    CH_OP_GET_ELEM = 34,      /* a = b[c] */
    CH_OP_SET_ELEM = 35,      /* a[b] = c */
    CH_OP_GET_LENGTH = 36,    /* a = b.length */
    CH_OP_ARRAY_PUSH = 37,    /* a.push(b) */

    CH_OP_NEW_CLOSURE = 38,   /* a = new Closure(fnId = current function's closureBase + bx) */
    CH_OP_SET_CL_UPVAL = 39,  /* closure(a).upval[b] = c */
    CH_OP_GET_UPVAL = 40,     /* a = curClosure.upval[b] */
    CH_OP_NEW_CELL = 41,      /* a = new UpvalCell(init=b) */
    CH_OP_LOAD_CELL = 42,     /* a = cell(b).slot */
    CH_OP_STORE_CELL = 43,    /* cell(a).slot = b */

    CH_OP_GET_GLOBAL = 44,    /* a = global[atom]; extra word: (icIdx << 16) | atomId */
    CH_OP_SET_GLOBAL = 45,    /* global[atom=bx] = a */

    CH_OP_CALL = 46,          /* a = call(callee=b, argc=c); args in regs[b+1..b+c] */
    CH_OP_CALL_METHOD = 47,   /* a = callMethod(this=b, argc=c); extra word: (icIdx << 16) | atomId; args in regs[b+1..b+c] */
    CH_OP_CONSTRUCT = 48,     /* a = new callee(b, argc=c); args in regs[b+1..b+c] */
    CH_OP_TYPEOF = 49,        /* a = typeof b */

    CH_OP_RET = 50,           /* return a */
    CH_OP_THROW = 51,         /* throw a */
    CH_OP_ENTER_TRY = 52,     /* push handler: a = excReg, sbx = relative offset to catch */
    CH_OP_LEAVE_TRY = 53,     /* pop handler */

    CH_OP_INC_REG = 54,       /* a = ToNumeric(a) + 1 (see CH_UPDATE_KEEP_OLD) */
    CH_OP_LOAD_THIS = 55,     /* a = fp->thisVal */
    CH_OP_INSTANCEOF = 56,    /* a = (b instanceof c) */
    CH_OP_SET_PROTO = 57,     /* set [[Prototype]] of obj(a) to proto(b) */
    /* a = b: the object that super() made or returned (c = new.target, not used). */
    // @ref LLP 0007#super-calls -- the base constructor gives the object its prototype, never this instruction
    CH_OP_SUPER_INIT = 58,
    CH_OP_LOAD_ARGUMENTS = 59, /* a = arguments object (bx=0xffff) or rest array (bx=startIdx) */
    CH_OP_BIT_NOT = 60,        /* a = ~b */
    CH_OP_DEC_REG = 61,        /* a = a - 1 (Number or BigInt) */
    CH_OP_CALL_THIS = 62,      /* a = call(callee=b, this=b+1, argc=c); args in regs[b+2..b+1+c] */
    CH_OP_SWITCH_INT = 63,     /* dense int32 jump table on reg a; varlen 3 + range words */
    CH_OP_SWITCH_STR = 64,     /* FNV-1a open-addressed string hash switch on reg a; varlen 2 + 2*(1<<log2Sz) words */
    CH_OP_NEW_OBJ_BUF = 65,    /* a = new Object from module constant template bx */
    CH_OP_NEW_ARR_BUF = 66,    /* a = new Array from module constant template bx */
    CH_OP_TAIL_CALL = 67,      /* proper tail call (callee=b, this=b+1, argc=c, fallback dst=a); always followed by CH_OP_RET a */
    CH_OP_COUNT = 68
};

/* Operand C of INC_REG and DEC_REG: the value of a postfix update (`x++`) is ToNumeric of the old value.
 * The compiler copies the old value to register B before the update. For a number, that copy is the
 * result. For each other value, the update also writes ToNumeric(old) to B. Fast paths for numbers
 * ignore B and C. @ref LLP 0007#postfix-updates -- slow paths must write B */
#define CH_UPDATE_KEEP_OLD 1u

/* Total 32-bit word length of a canonical bytecode instruction from word 0 alone. */
static inline uint32_t ch_insn_word_count(uint32_t w) {
    uint32_t op = w & 0xffu;
    switch (op) {
        case CH_OP_GET_PROP:
        case CH_OP_SET_PROP:
        case CH_OP_CALL_METHOD:
        case CH_OP_GET_GLOBAL:
        case CH_OP_SET_GLOBAL:
            return 2u;
        case CH_OP_SWITCH_INT: {
            uint32_t range = w >> 16;
            return 3u + range;
        }
        case CH_OP_SWITCH_STR: {
            uint32_t log2Sz = w >> 16;
            if (log2Sz > 12u) return 2u;
            return 2u + (2u << log2Sz);
        }
        default:
            return 1u;
    }
}

/* -------------------------------------------------------------------------
 * Inline Caches (4-entry Polymorphic Inline Cache)
 * ------------------------------------------------------------------------- */

#define CH_PIC_EMPTY                0u
#define CH_PIC_OWN_INLINE           1u
#define CH_PIC_OWN_OVERFLOW         2u
#define CH_PIC_PROTO_INLINE         3u
#define CH_PIC_ADD_INLINE           4u
#define CH_PIC_PROTO_ACCESSOR       5u
#define CH_PIC_FAST_ACCESSOR        6u
#define CH_PIC_GLOBAL_LEX_INLINE    7u
#define CH_PIC_GLOBAL_LEX_OVERFLOW  8u
/* Method lookups on primitive-like receivers that resolve on their prototype object (`arr.push`,
 * `str.charCodeAt`). shapeId = the holder's shape, aux = the holder's offset, slot = an inline slot
 * on the holder. ARRAY: the receiver is a CH_CELL_ARRAY without own named properties and its `proto`
 * is the holder. STRING: the receiver is a string primitive and vm->stringProto is the holder. The
 * atom is never `length` or an array index. Readers check the holder's current shape, so deletes and
 * accessor redefinitions on the holder miss. */
#define CH_PIC_ARRAY_PROTO_INLINE   9u
#define CH_PIC_STRING_PROTO_INLINE  10u
/* Reads on function receivers (`fn.call`, `Klass.staticMethod`, `Object.assign`), recorded by
 * JSVM.recordClosurePIC and read only by the interpreter. The atom is never `prototype`, `caller`,
 * `arguments`, `name`, or `length`. shapeId = the holder's shape, slot = a slot on the holder;
 * readers check the holder's current shape, so deletes and accessor redefinitions miss.
 * FN_OWN: the holder is the object with the function's own properties: ChClosureCell.pad of a
 * closure, or ChNativeFnCell.hostId of a native function that is not a JSI host function.
 * CLOSURE_PROTO: the closure has no own properties, CH_FUNC_FLAG_PLAIN_FN_PROTO, and belongs to the
 * active realm, so its prototype is vm->functionProto; aux = the holder's offset. */
#define CH_PIC_FN_OWN_INLINE        11u
#define CH_PIC_CLOSURE_PROTO_INLINE 12u
/* NATIVE_PROTO: like CLOSURE_PROTO for a native function (not a JSI host function) with no own
 * properties (hostId 0) and no custom prototype, so its prototype is vm->functionProto. aux = the
 * native function id instead of the holder offset; JSVM.setNativeFnCustomProto bumps picEpoch. */
#define CH_PIC_NATIVE_PROTO_INLINE  13u
/* `F.prototype` reads, recorded only at sites whose atom is `prototype`, with a shapeId that no
 * shape has (UINT32_MAX and UINT32_MAX - 1), so no other reader matches them.
 * CLOSURE_PROTOTYPE: a closure without CH_FLAG_NON_CTOR whose prototype object exists
 * (ChClosureCell.env). NATIVE_PROTOTYPE: a native function with ChNativeFnCell.proto set. */
#define CH_PIC_CLOSURE_PROTOTYPE    14u
#define CH_PIC_NATIVE_PROTOTYPE     15u
/* FN_PROTO: a read on a closure with own properties (ChClosureCell.pad) that resolves on the
 * prototype of the own-property object (`method.apply` on a class method), recorded by
 * JSVM.recordFnProtoPIC and read only by the interpreter. shapeId = the own-property object's
 * shape, aux = its prototype (an old-generation plain object, the holder), slot = an inline slot on
 * the holder. The guards are those of CH_PIC_PROTO_INLINE, with the own-property object as the
 * receiver; the atom is one that JSVM.closurePICAllowed accepts. */
#define CH_PIC_FN_PROTO_INLINE      16u
/* PROTO_ABSENT: a read of a property that neither the receiver (a plain object) nor its prototype
 * has, where the prototype is a plain object with no prototype (`props.ref` when props has no
 * `ref`, which ends at Object.prototype). The result is undefined. shapeId = the receiver's shape,
 * aux = the prototype's offset, slot = the prototype's shape. Readers check the receiver's shape and
 * prototype, and the prototype's kind, shape, and null prototype, so these guards alone fix the
 * result: an object at that offset with that shape and no prototype does not have the property. */
#define CH_PIC_PROTO_ABSENT         17u
/* HOLDER_ABSENT: like PROTO_ABSENT for the holders of CH_PIC_ARRAY_PROTO_INLINE,
 * CH_PIC_CLOSURE_PROTO_INLINE, and CH_PIC_STRING_PROTO_INLINE (an array's prototype,
 * Function.prototype, String.prototype): neither the holder nor its prototype has the property, and
 * that prototype has no prototype (`arr.type`, `fn.defaultProps`, `"View".defaultProps`). The
 * result is undefined. shapeId = the holder's shape, slot = the shape of the holder's prototype.
 * Read only by the interpreter (ch_interp_get_prim_method), which applies the receiver checks of
 * those kinds; the atom is one they allow. */
#define CH_PIC_HOLDER_ABSENT        18u
/* ADD_INLINE_PROTO: a [[Set]] that adds the property to a plain, extensible object in a free inline
 * slot (`this.x = v` in a constructor), recorded by JSVM.setPropertyLocked. shapeId = the receiver's
 * shape before the add, aux = the receiver's prototype (an offset, or 0 for none), slot = the target
 * shape << 8 | the inline slot (CH_PIC_ADD_PROTO_SHAPE, CH_PIC_ADD_PROTO_SLOT). Readers check the
 * receiver's shape and prototype. Shapes do not record the prototype, so the prototype check is what
 * keeps a setter or a read-only property on another prototype from being skipped.
 * Swift records it only when every object on the prototype chain is an old-generation plain object
 * and none has an accessor or a read-only data property with the atom. Such a chain gets one only
 * through steps that change picEpoch:
 * an accessor or read-only data property defined on an old-generation object, a new prototype, a
 * freeze, and a major GC (which moves old-generation objects).
 * CH_PIC_ADD_INLINE is the same transition without the prototype check: define sites (object
 * literals, class fields) record it, because a define does not look at the prototype chain. */
#define CH_PIC_ADD_INLINE_PROTO     19u
#define CH_PIC_ADD_PROTO_SLOT(s)    ((s) & 0xffu)
#define CH_PIC_ADD_PROTO_SHAPE(s)   ((s) >> 8)
/* Own-property accessor (e.g. ES module `exports.foo` getter) on a CH_CELL_OBJECT.
 * shapeId = receiver shape, slot = logical slot index (< header.aux inline, else overflow[slot - aux]). */
#define CH_PIC_OWN_ACCESSOR         20u
/* Direct old-gen prototype inline-slot accessor (JS or native).
 * shapeId = receiver shape, aux = direct prototype offset, slot = inline slot on prototype. */
#define CH_PIC_PROTO_SLOT_ACCESSOR  21u
/* Multi-hop old-gen prototype inline slot (steps >= 2, e.g. Sub extends Base).
 * shapeId = receiver shape, aux = direct prototype offset,
 * slot = ((hops - 1) << 16) | holderSlot (every intermediate proto and holder are old-gen plain objects). */
#define CH_PIC_PROTO_DEEP_INLINE    22u
/* Single- or multi-hop old-gen prototype overflow slot (prototypes with > inlineCap properties).
 * shapeId = receiver shape, aux = direct prototype offset,
 * slot = ((hops - 1) << 16) | ovfIdx. */
#define CH_PIC_PROTO_OVERFLOW       23u
/* Intrinsic `.name` read on a CH_CELL_CLOSURE with cl.pad == 0 (reads cached ChFuncMeta.nameVal). */
#define CH_PIC_CLOSURE_NAME         24u
/* Plain unfrozen array `.length = newLen` truncation/no-op (CH_CELL_ARRAY without CH_FLAG_ARRAY_HAS_PROPS). */
#define CH_PIC_ARRAY_LENGTH         25u
/* A [[Set]] that adds a property in the overflow array of a plain object, in byValSet and
 * megaSetCache only (ch_add_overflow_prop). The guards are those of CH_PIC_ADD_INLINE_PROTO:
 * aux = newShape, slot = (expectedInlineCap << 16) | ovfIdx, pad = protoGuard. */
#define CH_PIC_ADD_OVERFLOW         26u
/* Number primitive method lookup (`(x).toFixed(2)`): like CH_PIC_STRING_PROTO_INLINE with vm->numberProto. */
#define CH_PIC_NUMBER_PROTO_INLINE  27u
/* DataView method / getter lookups when the cell has no expando (`CH_FLAG_TA_HAS_PROPS` clear).
 * shapeId = dataViewProto's shape, aux = vm->dataViewProto. */
#define CH_PIC_DATAVIEW_PROTO_INLINE 28u
#define CH_PIC_DATAVIEW_BYTE_LEN     29u
#define CH_PIC_DATAVIEW_BYTE_OFF     30u
/* Direct old-gen prototype closure method call (CALL_METHOD only, upgraded in-place from
 * CH_PIC_PROTO_INLINE / DEEP_INLINE / OVERFLOW when jitEnabled == 0 and the resolved closure
 * is an old-gen non-class-constructor ChClosureCell):
 * shapeId = receiver shape, aux = direct prototype offset, slot = closure cage offset.
 * Valid while epoch == vm->picEpoch (every write to a cached prototype bumps picEpoch). */
#define CH_PIC_PROTO_METHOD          31u
/* JS getter on a prototype that CH_PIC_PROTO_SLOT_ACCESSOR does not cover: more than one hop, or a
 * slot in the overflow array. Only in megaGetCache, never in a ChPic4.
 * shapeId = receiver shape, aux = direct prototype offset,
 * slot = ((hops - 1) << 16) | logical slot on the holder, holderShape = the holder's shape. */
#define CH_PIC_PROTO_DEEP_ACCESSOR   32u
/* The expando object of an array has no property with this name, so the read continues at the
 * prototype of the array (`match.map`). Only in megaGetCache, never in a ChPic4, and read only by
 * ch_mega_get_array_expando. shapeId = the shape of the expando object. */
#define CH_PIC_EXPANDO_ABSENT        33u

typedef struct {
    uint32_t shapeId;
    uint32_t aux;       /* targetShapeId (ADD_INLINE) or protoOff (PROTO_INLINE) */
    uint32_t slot;
    uint32_t kindEpoch; /* low 8 bits = kind, upper 24 bits = epoch */
} ChPicEntry;

typedef struct {
    ChPicEntry entries[4];
} ChPic4;

/* 1 when a PIC entry with these fields would hold a dictionary shape id. A PIC never holds one:
 * JIT code keeps the shapes of PIC entries, and the ids of dictionary shapes are used again after
 * JSVM empties the VM caches (LLP 0003, "Dictionary Shapes"). The global caches (megaGetCache and
 * the others in ChVmState) can hold them. */
static inline int ch_pic_fields_have_dict_shape(uint32_t shapeId, uint32_t kindEpoch, uint32_t slot, uint32_t aux) {
    const uint32_t kind = kindEpoch & 0xffu;
    if (CH_SHAPE_IS_DICT(shapeId)) return 1;
    if (kind == 4u /* CH_PIC_ADD_INLINE */ && CH_SHAPE_IS_DICT(aux)) return 1;
    if ((kind == 17u /* CH_PIC_PROTO_ABSENT */ || kind == 18u /* CH_PIC_HOLDER_ABSENT */) && CH_SHAPE_IS_DICT(slot)) return 1;
    return 0;
}

#define CH_BYVAL_CACHE_SIZE   1024u
#define CH_BYVAL_CACHE_MASK   1023u

/* Property attribute bits, the same as PropAttrs in ShapeTable.swift. */
#define CH_PROP_WRITABLE     1u
#define CH_PROP_ENUMERABLE   2u
#define CH_PROP_CONFIGURABLE 4u
#define CH_PROP_DEFAULT_ATTRS 7u

/* String-keyed property cache entry of a 2-way ByVal cache (up to 32-byte value-copied keys,
 * zero GC pointers; see ch_byval_find and ch_byval_store) */
typedef struct {
    uint64_t keyLo;
    uint64_t keyHi;
    uint64_t keyHi2;
    uint64_t keyHi3;
    uint32_t shapeId;
    uint32_t aux;       /* targetShapeId (ADD_INLINE) */
    uint32_t slot;
    uint32_t kindEpoch; /* low 8 bits = kind, upper 24 bits = epoch */
    uint32_t keyLen;
    /* byValSet ADD_INLINE: the receiver's prototype, with the guards of CH_PIC_ADD_INLINE_PROTO. */
    uint32_t pad;
} ChByValEntry;

/* Direct-mapped cache of own-property answers for `hasOwnProperty`, `Object.hasOwn`, and `in` on
 * CH_CELL_OBJECT receivers. The own properties of such an object are a function of its shape
 * (JSVM.getOwnPropertyAttrs), and a shape id is always the same layout, so an entry stays valid.
 * The one exception is a dictionary shape id that the VM gives again after the id counter starts
 * again: JSVM.dropDictionaryShapeIdsFromCaches empties the cache before that.
 * Keys are ASCII strings of at most 16 bytes, stored by value. */
#define CH_OWNKEY_CACHE_SIZE  512u
#define CH_OWNKEY_CACHE_MASK  511u
#define CH_OWNKEY_EMPTY       0u
#define CH_OWNKEY_ABSENT      1u
#define CH_OWNKEY_PRESENT     2u

typedef struct {
    uint64_t keyLo;
    uint64_t keyHi;
    uint32_t shapeId;
    uint32_t keyLen;
    uint32_t state;     /* CH_OWNKEY_EMPTY, CH_OWNKEY_ABSENT, or CH_OWNKEY_PRESENT */
    uint32_t pad;
} ChOwnKeyEntry;

/* Direct-mapped cache of property reads that give undefined, for GET_PROP sites whose PIC has no
 * room left (more than 4 receiver shapes, as at `element.props.ref` in React). An entry has the
 * meaning of a CH_PIC_PROTO_ABSENT PIC entry for one (receiver shape, global atom) pair: a plain
 * object with shape `shapeId` and prototype `protoOff` has no property `atomId` when the object at
 * `protoOff` is a plain object with shape `protoShape` and no prototype. Readers check all of
 * these and `epoch` (the picEpoch when the entry was made). Swift owns the buffer
 * (JSVM.absentCacheBuf) and fills it in recordProtoAbsentPIC. */
#define CH_ABSENT_CACHE_SIZE  512u
#define CH_ABSENT_CACHE_INDEX(shape, atom) \
    (((((uint32_t)(shape) * 2654435761u) ^ ((uint32_t)(atom) * 2246822519u)) >> 23) & (CH_ABSENT_CACHE_SIZE - 1u))

typedef struct {
    uint32_t shapeId;
    uint32_t atomId;    /* global atom id; UINT32_MAX in an empty entry */
    uint32_t protoOff;
    uint32_t protoShape;
    uint32_t epoch;
    uint32_t pad;       /* CH_OBJECT_TAG_* in an entry of Object.prototype.toString */
} ChAbsentCacheEntry;

/* Object.prototype.toString in C also uses ChVmState.absentCache. An entry with one of these two atom ids
 * (no real atom has them) says: Symbol.toStringTag is absent, and the result has the tag `pad`. The
 * receiver of a CH_ATOM_OBJECT_TAG entry is a plain object with shape `shapeId`. A CH_ATOM_ARRAY_TAG
 * entry is for all arrays without named properties: `shapeId` is the shape of Array.prototype. Swift
 * makes the entries (JSVM.recordObjectTag). */
#define CH_ATOM_OBJECT_TAG    0xFFFFFFFEu
#define CH_ATOM_ARRAY_TAG     0xFFFFFFFDu
#define CH_OBJECT_TAG_OBJECT  1u
#define CH_OBJECT_TAG_ARRAY   2u
#define CH_OBJECT_TAG_DATE    3u
#define CH_OBJECT_TAG_REGEXP  4u
#define CH_OBJECT_TAG_ERROR   5u
#define CH_OBJECT_TAG_UNDEFINED 6u
#define CH_OBJECT_TAG_NULL    7u

/* Random bits for Math.random, from ch_random_bytes. Each VM has its own numbers: a fork and a
 * restored VM start with an empty pool. */
#define CH_RANDOM_POOL_COUNT  64u
typedef struct {
    uint64_t left;
    uint64_t bits[CH_RANDOM_POOL_COUNT];
} ChRandomPool;

/* Direct-mapped cache from an integer key to the global atom of its string (`obj[7]` on a plain
 * object). atom is 0 in an empty entry. Swift owns the buffer (JSVM.intAtomCacheBuf) and fills it. */
#define CH_INT_ATOM_CACHE_SIZE  1024u

typedef struct {
    int32_t key;
    uint32_t atom;
} ChIntAtomEntry;

/* Fixed-size direct-mapped global property lookup cache shared across all Cold and Warm sites.
 * Eliminates Swift FFI for GET_GLOBAL in Cold tier (ics == NULL) and first-time Warm sites. */
#define CH_GLOBAL_CACHE_SIZE  256u
#define CH_GLOBAL_CACHE_MASK  255u
#define CH_GLOBAL_CACHE_INDEX(atom) ((((uint32_t)(atom) * 2654435761u) >> 24) & CH_GLOBAL_CACHE_MASK)

typedef struct {
    uint32_t atomId;    /* global atom id; UINT32_MAX when empty */
    uint32_t shapeId;   /* globalObj or globalLexEnv shape */
    uint32_t slot;      /* inline or overflow slot index */
    uint32_t kindEpoch; /* low 8 bits = CH_PIC_*, upper 24 = picEpoch */
    uint32_t targetOff; /* vm->globalObj or vm->globalLexEnv */
    uint32_t pad;       /* vm->padFast (activeRealmId + 1) */
} ChGlobalCacheEntry;

/* Fixed-size direct-mapped megamorphic & Cold-tier property read cache keyed by (shapeId, globalAtom).
 * Serves Cold GET_PROP/CALL_METHOD (ics == NULL), megamorphic Warm misses, and Symbol obj[sym] reads. */
#define CH_MEGA_GET_SIZE  2048u
#define CH_MEGA_GET_MASK  2047u
#define CH_MEGA_GET_INDEX(shape, atom) \
    (((((uint32_t)(shape) * 2654435761u) ^ ((uint32_t)(atom) * 2246822519u)) >> 21) & CH_MEGA_GET_MASK)

/* Synthetic shapeId keys for primitive / array / closure / native-fn lookups in megaGetCache. */
#define CH_MEGA_SHAPE_ARRAY_PROTO   0xfffffff1u
#define CH_MEGA_SHAPE_STRING_PROTO  0xfffffff2u
#define CH_MEGA_SHAPE_CLOSURE_PROTO 0xfffffff3u
#define CH_MEGA_NFN_PROPS_BIT       0x40000000u

typedef struct {
    uint32_t shapeId;     /* receiver CH_CELL_OBJECT shape, or CH_MEGA_SHAPE_*_PROTO */
    uint32_t atomId;      /* global atom id; UINT32_MAX when empty */
    uint32_t aux;         /* 0 for OWN_*, protoOff for PROTO_* */
    uint32_t slot;        /* inline or overflow slot index */
    uint32_t kindEpoch;   /* low 8 bits = CH_PIC_*, upper 24 = picEpoch */
    uint32_t holderShape; /* 0 for OWN_*, holder shape for PROTO_* */
} ChMegaGetEntry;

/* Fixed-size direct-mapped megamorphic & Cold-tier property write cache keyed by (shapeId, globalAtom).
 * Serves Cold SET_PROP (ics == NULL), megamorphic Warm misses, and Symbol obj[sym] = val writes. */
#define CH_MEGA_SET_SIZE  2048u
#define CH_MEGA_SET_MASK  2047u
#define CH_MEGA_SET_INDEX(shape, atom) \
    (((((uint32_t)(shape) * 2654435761u) ^ ((uint32_t)(atom) * 2246822519u)) >> 21) & CH_MEGA_SET_MASK)

typedef struct {
    uint32_t shapeId;   /* receiver CH_CELL_OBJECT shape before write */
    uint32_t atomId;    /* global atom id; UINT32_MAX when empty */
    uint32_t aux;       /* targetShape (ADD_INLINE, ADD_OVERFLOW), protoOff (ADD_INLINE_PROTO), or 0 (OWN_*) */
    uint32_t slot;      /* slot index, (targetShape << 8 | slot) for ADD_INLINE_PROTO, or
                         * (inline capacity << 16 | overflow index) for ADD_OVERFLOW */
    uint32_t kindEpoch; /* low 8 bits = CH_PIC_*, upper 24 = picEpoch */
    uint32_t pad;       /* protoOff (ADD_OVERFLOW), else 1 if OWN_* property has defaultData attrs (safe
                         * for define mode), CH_MEGA_SET_DEFINE_KEY (ADD_INLINE), else 0 */
} ChMegaSetEntry;
/* The atom of the entry is that of a key with CH_SYMBOL_PRIVATE_DEFINE, so each write with it adds the field. */
#define CH_MEGA_SET_DEFINE_KEY 2u

/* -------------------------------------------------------------------------
 * Dispatch Statuses & AOT ABI
 * ------------------------------------------------------------------------- */

#define CH_DISPATCH_OK          0
#define CH_DISPATCH_THROW       1
#define CH_DISPATCH_OOM         2
#define CH_DISPATCH_BUDGET      3
/* Returned only by chamois_jsi_call_fast: the call was not started; take the Swift call path. */
#define CH_DISPATCH_FALLBACK    (-1)

#define CH_AOT_ABI_VERSION      11u
#define CH_AOT_MAX_DEPTH        256u
/* Values that stay free above `regEnd`: a call can write this many values above the registers of the
 * callee, because it copies arguments and fills registers four at a time (`ch_tc_init_call_regs`). */
#define CH_REG_STACK_SLACK      8u
#define CH_MAX_TRY_DEPTH        32u

/* One Map or Set entry. key is the SameValueZero-normalized key (the element, for a Set) and value
 * the Map value, as raw JSValues. Entries live outside the cage, so the write barrier of cells does not
 * see stores into them: each store of a key or a value calls ch_coll_note_store. A deleted entry stays
 * as a dead entry (alive = 0, key and value undefined) until ch_coll_rebuild_index removes it. */
typedef struct {
    uint64_t key;
    uint64_t value;
    uint32_t hash;
    uint8_t alive;
    uint8_t byAddress; /* hash is the key's address (objects, functions, symbols) */
    uint16_t pad;
} ChCollEntry;

/* Order numbers. The entries of a Map or Set have the numbers 0, 1, 2, ... in the order of their
 * insertion, and an entry keeps its number when it moves. A walk keeps the number of the next entry, not
 * its position (ch_coll_order, ch_coll_seek). A table has this block only when entries moved while a walk
 * was open. The entry at position p has the number numbers[p] when p < packed, and tail + (p - packed)
 * if not. */
typedef struct {
    uint64_t tail;
    uint32_t packed;
    uint32_t lastFound; /* the last result of the search in ch_coll_packed_position */
    uint64_t numbers[];
} ChCollOrders;

/* The entries and hash index of a Map, Set, WeakMap, or WeakSet (collCache owns it). slots holds
 * entry position + 1 per slot, CH_COLL_EMPTY_SLOT, or CH_COLL_DELETED_SLOT; slotCount is 0 or a power
 * of two with at most half of the slots in use. Address hashes go stale when the GC moves their keys:
 * validEpoch is the ChVmState.gcEpoch at which Swift last knew them to be current
 * (JSVM.collectionIndexRefresh), and a reader that looks up an address key needs addressKeys == 0 or
 * validEpoch == gcEpoch. Lookups of other keys do not depend on address hashes. */
typedef struct ChCollTable {
    ChCollEntry *entries;
    uint32_t *slots;
    uint32_t count;      /* entries in use, alive or dead */
    uint32_t cap;        /* entries capacity */
    uint32_t slotCount;
    uint32_t used;       /* slots that are not empty (deleted slots too) */
    uint32_t liveCount;
    uint32_t addressKeys;
    uint32_t youngAddressKeys;
    uint32_t minorGCs;   /* HeapCage GC counts when Swift computed the address hashes */
    uint32_t majorGCs;
    uint32_t validEpoch;
    uint32_t isSet;      /* 0 = Map, 1 = Set, 2 = WeakMap, 3 = WeakSet */
    uint32_t id;         /* the collection id, and the cage offset of the collection object */
    uint32_t owner;
    /* The list ChVmState.collYoungHead: the tables that a minor GC must look at, because the owner is
     * new since the last GC, or because an entry can point into the nursery. Those entries have
     * positions >= youngFrom - 1; 0 means that there are none. ch_coll_note_store keeps both. */
    uint32_t inYoungList;
    uint32_t youngFrom;
    struct ChCollTable *nextYoung;
    uint32_t countedCap; /* the capacity that JSVM.collectionTableLiveBytes counts for this table */
    uint32_t visitedGC;  /* the GC that visited all entries of this table (JSVM.visitCollectionEphemerons) */
    uint32_t firstLive;  /* all entries at lower positions are dead */
    /* The number of walks (iterators, forEach, methods of Set) that did not end. UINT32_MAX: too many
     * to count. */
    uint32_t openWalks;
    ChCollOrders *orders; /* NULL: the order number of each entry is its position */
} ChCollTable;

#define CH_COLL_KIND_MAP     0u
#define CH_COLL_KIND_SET     1u
#define CH_COLL_KIND_WEAKMAP 2u
#define CH_COLL_KIND_WEAKSET 3u

#define CH_COLL_EMPTY_SLOT   0u
#define CH_COLL_DELETED_SLOT 0xffffffffu
/* The first size of ChVmState.collCache, a power of two. */
#define CH_COLL_CACHE_SIZE     64u
/* The largest id of a Map, Set, WeakMap, or WeakSet: it must be a positive SMI. WeakRef and
 * FinalizationRegistry objects have larger ids (JSVM.nextWeakBackingId). */
#define CH_COLL_MAX_ID         0x0fffffffu
/* The largest number of free tables that ChVmState.collPool keeps, and the largest entries capacity
 * that such a table keeps (its index has at most two times that many slots). */
#define CH_COLL_POOL_MAX       1024u
#define CH_COLL_POOL_MAX_CAP   8u
/* A delete removes the dead entries of a table with at least this many entries when less than 1/8 of
 * them are alive. */
#define CH_COLL_COMPACT_MIN    32u
/* The largest entries capacity, and the largest number of slots, that clear() keeps. */
#define CH_COLL_CLEAR_MAX_CAP  512u
/* Inline slots of new Map and Set objects. Slot 0 has the id. */
#define CH_COLL_MAP_INLINE_CAP 4u
#define CH_COLL_SET_INLINE_CAP 2u
/* The C heap bytes that ChVmState.collYoungBytes counts for one entry of new capacity: the entry
 * (24 bytes) and its share of the slots (2 slots of 4 bytes at the largest load). An estimate. */
#define CH_COLL_BYTES_PER_ENTRY 32u

/* The entry of an id that no collection has now has id 0, and pad is the next free id (0 = last). */
typedef struct {
    uint32_t id;
    uint32_t pad;
    ChCollTable *table;
} ChCollCacheEntry;

typedef struct ChVmState ChVmState;
typedef struct ChCallFrame ChCallFrame;
typedef struct ChAotHelpers ChAotHelpers;
struct ChTree;
struct ChTrees;
struct ChTreeSpec;
#if defined(__clang__)
#define CH_NOINLINE_CALL [[clang::noinline]]
#else
#define CH_NOINLINE_CALL
#endif

typedef int32_t (*ChAotFn)(ChVmState *vm, ChCallFrame *fp, uint64_t *outRet);
typedef struct {
    int32_t status;
    uint32_t pad_;
    uint64_t val;
} ChAotRegRet;
/* Direct register-passing AOT function ABI (8 register args on ARM64, 2-register return).
 * clAndFn = ((uint64_t)calleeFnId << 32) | (uint64_t)closureOff | preframedBit:
 *   bit 0 == 0: lazy register entry (fp = vm->fp + 1, materialized on first safepoint).
 *   bit 0 == 1: pre-framed entry from the _fn_<id> wrapper (fp = vm->fp already pushed). */
typedef ChAotRegRet (*ChAotRegFn)(
    ChVmState * __restrict vm,
    uint64_t * __restrict fregs,
    uint64_t clAndFn,
    uint64_t thisVal,
    uint64_t a0,
    uint64_t a1,
    uint64_t a2,
    uint64_t a3
);
typedef uint64_t (*ChFastGetterFn)(void *swiftObj);
typedef void (*ChFastSetterFn)(void *swiftObj, uint64_t rawVal);

#define CH_FUNC_FLAG_STRICT       0x01u
#define CH_FUNC_FLAG_DERIVED_CTOR 0x02u
#define CH_FUNC_FLAG_TOP_LEVEL    0x04u
#define CH_FUNC_FLAG_NON_CTOR     0x08u
#define CH_FUNC_FLAG_UNMAPPED_ARGS 0x10u /* strict or non-simple parameters: unmapped `arguments` */
#define CH_FUNC_FLAG_PLAIN_FN_PROTO 0x20u /* not a generator or async function: closures default to %Function.prototype% */
#define CH_FUNC_FLAG_COLD         0x40u /* 1st-tier cold execution: runs mmap raw code directly with ics == NULL */
/* @ref LLP 0004#opt-in-arm64-runtime-jit -- Distinguish VM-private JIT code pointers from static/dynamic AOT for checkpoint reset */
#define CH_FUNC_FLAG_JIT          0x80u /* aotFn points into this VM's runtime JIT code arena (not static/dynamic AOT) */

/* ChFuncMeta.pad1 encoding:
 *   0                                       = unused / unmaterialized slot
 *   (realmId + 1)                           = materialized & warm (or unprepared with code == prepStub)
 *   (realmId + 1) | COLD | (rem << 12)      = materialized & cold; rem = remaining cold calls before warm promotion */
#define CH_FUNC_PAD1_COLD         0x8000u
#define CH_FUNC_PAD1_COUNT_MASK   0x7000u
#define CH_FUNC_PAD1_COUNT_STEP   0x1000u
#define CH_FUNC_PAD1_COUNT_SHIFT  12u
#define CH_FUNC_PAD1_REALM_MASK   0x0fffu
#define CH_FUNC_COLD_INIT_COUNT   2u /* 3 cold calls (1st run + 2 decrements), promotes to warm on 4th call */
/* A backward jump also makes a function warm, but that copies and fuses all its code. So a function first
 * runs one backward jump in the cold tier for each 128 words of code: the module functions of large libraries
 * run once, and often have only a small loop. */
#define CH_FUNC_COLD_EDGE_SHIFT   7u

/* High bit of a closure's fnId (ChClosureCell.header.extra) and ChFuncMeta.closureBase:
 *   bit 31 == 0 -> dense index in vm->funcs[0 ..< vm->numFuncs]
 *   bit 31 == 1 -> unmaterialized mapped .chbc v2 function; low 31 bits index vm->mappedFuncSlots
 *                  (0 = not yet materialized, denseId + 1 = materialized dense index in vm->funcs). */
#define CH_UNMAT_FN_BIT           0x80000000u

/* Largest argument count that the interpreter's C `arguments` object path handles */
#define CH_ARGS_FAST_MAX 15u

/* One mapped `arguments` binding (__ch_bind_mapped_arg) that Swift has run: adding the internal
 * mapping property of argument `idx` to an arguments object of shape fromShape gives shape toShape,
 * with the mapping in slot `slot`. lenSlot is the slot of `length` in fromShape. fromShape == 0
 * marks an empty entry. */
typedef struct {
    uint32_t fromShape;
    uint32_t toShape;
    uint16_t idx;
    uint16_t slot;
    uint16_t lenSlot;
    uint16_t pad;
} ChArgsMapEntry;

/* One cached for-in key list (__ch_for_in_keys): a CH_CELL_OBJECT receiver with shape `shape`
 * whose prototype chain is exactly protos[0 ..< depth] (each a CH_CELL_OBJECT with the matching
 * protoShapes entry) followed by null enumerates `keys`, an array of key strings that only the
 * for-in loops read. keys == 0 marks an empty entry. JSVM.visitRoots clears the whole cache at
 * every GC, so the entries never hold moved or freed offsets. */
#define CH_FOR_IN_MAX_DEPTH 4u
typedef struct {
    uint32_t shape;
    uint32_t keys;
    uint32_t depth;
    uint32_t protos[CH_FOR_IN_MAX_DEPTH];
    uint32_t protoShapes[CH_FOR_IN_MAX_DEPTH];
} ChForInCacheEntry;

#define CH_FOR_IN_CACHE_SIZE    64u
#define CH_FOR_IN_ARRAY_LEN_BIT 0x80000000u
#define CH_FOR_IN_ARRAY_MAX_LEN 256u
#define CH_FOR_IN_CACHE_INDEX(shape, proto) ((((shape) * 31u) ^ ((proto) >> 3)) & (CH_FOR_IN_CACHE_SIZE - 1u))

/* JSON.parse gives an object min(property count, CH_JSON_OBJ_INLINE_MAX) inline slots (4 when it
 * has none), so slot i of a parsed object is inline when i < CH_JSON_OBJ_INLINE_MAX. Its shape
 * transitions use that capacity (see ShapeTable.transitionAdd). */
#define CH_JSON_OBJ_INLINE_MAX  256u

/* The keys of plain objects by shape (ObjectProperties.c): `keys` is a frozen PACKED_SV array of the strings that
 * Object.keys returns for an object with that shape, or 0. No script code gets this array, but a for-in loop reads it.
 * The entries hold raw offsets, so JSVM.visitRoots clears them before every GC. */
#define CH_OBJECT_KEYS_CACHE_SIZE 64u
#define CH_OBJECT_KEYS_INDEX(shape) ((((shape) * 2654435761u) >> 26) & (CH_OBJECT_KEYS_CACHE_SIZE - 1u))
typedef struct {
    uint32_t shape;
    uint32_t keys;
} ChObjectKeysCacheEntry;

#define CH_CTOR_INIT_CACHE_SIZE 32u
/* Direct-mapped cache for forwarding constructor wrappers (`this.<init>.apply(this, arguments)`):
 * maps (protoOff, wFnId, epoch, padFast) -> (initClOff, initFnId). Every cached protoOff and
 * Function.prototype is already marked CH_FLAG_PROTO_HOLDER via the wrapper's warmed PICs, so any
 * mutation to either prototype bumps vm->picEpoch; nursery initClOff sets vm->hasNurseryMethodInPIC
 * so minor GC bumps vm->picEpoch. Callers also verify initCl.pad == 0 on hit. */
typedef struct {
    uint32_t protoOff;
    uint32_t wFnId;
    uint32_t epoch;
    uint32_t initClOff;
    uint32_t initFnId;
    uint32_t padFast;
} ChCtorInitCacheEntry;

#define CH_CTOR_PLAN_CACHE_SIZE 64u
#define CH_CTOR_PLAN_MAX_PROPS  6u

#define CH_SHAPE_VIEW_CACHE_SIZE 512u
#define CH_SHAPE_VIEW_CACHE_MASK 511u
#define CH_SHAPE_VIEW_INDEX(key) ((((key) * 2654435761u) >> 23) & CH_SHAPE_VIEW_CACHE_MASK)
#define CH_SHAPE_VIEW_WRITE_BIT  0x8000u
#define CH_SHAPE_VIEW_SLOT_MASK  0x7fffu
/* Direct-mapped runtime verification cache for AOT/JIT planned multi-field shape views.
 * Stores up to two verified shared shapeIds (never CH_SHAPE_IS_DICT) per (globalFnId, groupIdx)
 * for the current vm->picEpoch; lazily allocated on first miss and zeroed on checkpoint restore. */
typedef struct {
    uint32_t siteKey;   /* ((globalFnId & 0xFFFFFFu) << 8) | (groupIdx & 0xFFu) */
    uint32_t epoch;     /* vm->picEpoch when verified */
    uint32_t shapeId;   /* primary verified shapeId */
    uint32_t shapeId2;  /* secondary verified shapeId (sibling subclass sharing prefix slots) */
} ChShapeViewEntry;
/* Direct-mapped constructor leaf allocation plan: caches resolved final shape, inline slot indices,
 * and property sources for CH_LEAF_CTOR_SET_PROPS (and single-prop setter ctors) across calls.
 * Validated by (fnId, protoOff, epoch == vm->picEpoch, cap). Nursery protoOff sets
 * vm->hasNurseryMethodInPIC so minor GC bumps vm->picEpoch. */
typedef struct {
    uint32_t fnId;
    uint32_t protoOff;
    uint32_t epoch;
    uint32_t finalShape;
    uint16_t cap;
    uint8_t count;
    uint8_t contiguous; /* 1 when slots[k] == k for all k < count */
    uint8_t slots[CH_CTOR_PLAN_MAX_PROPS];
    uint8_t srcKind[CH_CTOR_PLAN_MAX_PROPS]; /* 0=arg, 1=falsy-zero-arg, 2=int16, 3=imm */
    int16_t srcVal[CH_CTOR_PLAN_MAX_PROPS];
} ChCtorPlanEntry;

#define CH_ARGS_MAP_CACHE_SIZE 64u
#define CH_ARGS_MAP_CACHE_INDEX(fromShape, idx) ((((fromShape) * 7u) + (idx)) & (CH_ARGS_MAP_CACHE_SIZE - 1u))

typedef struct {
    uint32_t modIndex;
    uint32_t localId;
} ChFuncOrigin;

/* Constant literal template value kinds (low 3 bits of packed uint32_t) inside CHBCLIT\x02 sections.
 * CH_LIT_SMI intentionally matches CH_STAG_SMI (3) so a packed SMI word is already a runtime SmallValue. */
#define CH_LIT_UNDEFINED 0u
#define CH_LIT_NULL      1u
#define CH_LIT_FALSE     2u
#define CH_LIT_SMI       3u  /* == CH_STAG_SMI: packed word IS the pre-encoded SmallValue */
#define CH_LIT_TRUE      4u
#define CH_LIT_DOUBLE    5u  /* (packed >> 3) = index into module's literal doubles table */
#define CH_LIT_STR_IDX   6u  /* (packed >> 3) = strIdx into module's strPool */

#define CH_LIT_OBJ_HAS_DOUBLE 1u
#define CH_LIT_ARR_HAS_DOUBLE 1u
#define CH_LIT_ARR_ALL_SMI    2u

/* 8-byte constant object literal entry (identical layout in memory and in zero-copy .chbc mmap). */
typedef struct {
    uint32_t atomIdx;   /* module-local atom index for object property key */
    uint32_t packed;    /* (payload << 3) | kind; for CH_LIT_SMI, equals SmallValue directly */
} ChLitObjEntry;

/* 8-byte constant object literal descriptor (zero-copy in .chbc mmap). */
typedef struct {
    uint32_t entryOffset; /* index into objEntries */
    uint16_t count;       /* 2..65535 constant own properties */
    uint8_t  inlineCap;   /* exact ChObjectCell.header.aux: >= count, or 255 when `count` is larger */
    uint8_t  flags;       /* CH_LIT_OBJ_HAS_DOUBLE */
} ChLitObjDesc;

/* 8-byte constant array literal descriptor (zero-copy in .chbc mmap). */
typedef struct {
    uint32_t entryOffset; /* index into arrEntries (PACKED_SV) or doubles (PACKED_DOUBLE) */
    uint16_t count;       /* 0..4096 elements */
    uint8_t  elemKind;    /* CH_ELEM_PACKED_SV or CH_ELEM_PACKED_DOUBLE */
    uint8_t  flags;       /* CH_LIT_ARR_HAS_DOUBLE */
} ChLitArrDesc;

/* VM-local per-object-template shape cache (zero heap pointers; zeroed on checkpoint/snapshot restore). */
typedef struct {
    uint32_t shapeId; /* 0 = uncached; else shared ShapeId built with exact desc.inlineCap */
    uint32_t pad;
} ChLitObjCache;

/* Module-wide constant literal template table referenced by ChFuncMeta.litBuf (NULL when empty). */
typedef struct {
    const ChLitObjDesc *objs;
    const ChLitArrDesc *arrs;
    const ChLitObjEntry *objEntries;
    const uint32_t *arrEntries;
    const double *doubles;
    ChLitObjCache *objCache;
    uint32_t objCount;
    uint32_t arrCount;
    uint32_t objEntryCount;
    uint32_t arrEntryCount;
    uint32_t doubleCount;
    uint32_t pad;
} ChLitBufTable;

typedef struct {
    const uint32_t *code;
    ChPic4 *ics;
    const double *consts;
    const uint64_t *strPool;
    /* The atoms of the module: atomMapCount entries (0 = no code needed the atom yet, see ch_module_atom), then
     * 2 more (see chamois_interp_fuse_on_entry). */
    const uint32_t *atomMap;
    ChAotFn aotFn;
    uint32_t codeLen;
    uint32_t numStrings;
    uint32_t atomMapCount;
    uint16_t numRegs;
    uint16_t numParams;
    uint16_t numUpvalues;
    uint16_t numIcs;
    uint8_t closureFlags;
    uint8_t pad0; /* CH_FUNC_FLAG_* */
    uint16_t pad1; /* realmId */
    /* Inline slots of the objects that `new` makes when this function is new.target: a multiple of 4 from
     * CH_CTOR_INLINE_DEFAULT to CH_CTOR_INLINE_MAX, or 0 before the first `new`, which computes it
     * (ch_ctor_inline_cap). ch_note_ctor_overflow raises it when an object gets more properties. */
    uint16_t ctorInlineCap;
    /* Zero-frame tiny-leaf interpreter classification (CH_LEAF_NONE when unset). Fills the
     * 2-byte alignment gap before closureBase so sizeof(ChFuncMeta) stays 96 bytes. */
    uint8_t leafKind;
    uint8_t leafAux;
    /* Global function id of this function's first NEW_CLOSURE target (the loaded module's first
     * function id plus FunctionBytecode.closureBase). NEW_CLOSURE creates closureBase + bx. */
    uint32_t closureBase;
    /* Lazily cached old-gen string JSValue for `fn.name` (CH_PIC_CLOSURE_NAME; traced on major GC). */
    uint64_t nameVal;
    /* Module-wide constant literal templates for CH_OP_NEW_OBJ_BUF / CH_OP_NEW_ARR_BUF, or NULL. */
    const ChLitBufTable *litBuf;
} ChFuncMeta;
#if !defined(__swift__) && defined(__STDC_VERSION__) && __STDC_VERSION__ >= 201112L
_Static_assert(sizeof(ChFuncMeta) == 96u, "ChFuncMeta must remain 96 bytes");
#endif

/* Zero-frame tiny leaf kinds stored in ChFuncMeta.leafKind (classified on canonical bytecode
 * right before chamois_interp_fuse). Kinds 1..31 run in ch_tc_call_leaf_* without pushing a
 * ChCallFrame; CH_LEAF_CTOR_SET_PROPS (32) runs in ch_tc_construct_leaf with nursery rollback. */
#define CH_LEAF_NONE                     0u
#define CH_LEAF_RET_IMM                  1u
#define CH_LEAF_RET_INT                  2u
#define CH_LEAF_RET_ARG                  3u
#define CH_LEAF_RET_THIS                 4u
#define CH_LEAF_THIS_GET_PROP            5u
#define CH_LEAF_ARG0_GET_PROP            6u
#define CH_LEAF_THIS_GET_PROP_LEN        7u
#define CH_LEAF_THIS_GET_PROP_ELEM       8u
#define CH_LEAF_THIS_SET_PROP_IMM        9u
#define CH_LEAF_THIS_SET_PROP_ARG0      10u
#define CH_LEAF_THIS_SET_PROP_GLOBAL    11u
#define CH_LEAF_THIS_BITOP_GLOBAL_SET   12u
#define CH_LEAF_THIS_INC_PROP           13u
#define CH_LEAF_THIS_PROP_CMP_GLOB_PROP 14u
#define CH_LEAF_THIS_TERNARY_PROP       15u
#define CH_LEAF_ARG_PROP_CMP            16u
#define CH_LEAF_ARG0_TYPEOF_IS          17u
#define CH_LEAF_ARG0_INSTANCEOF_GLOBAL  18u
#define CH_LEAF_CTOR_SET_PROPS          32u

#define CH_CTOR_INLINE_DEFAULT 8u
#define CH_CTOR_INLINE_MAX     64u


typedef struct {
    uint32_t catchPc;
    uint8_t excReg;
    uint8_t pad[3];
} ChTryHandler;

struct ChCallFrame {
    /* The interpreter ip of the frame below, where it continues after this call. The interpreter
     * resumes through it only for the frames that it pushes itself. For an entry frame (pushed by
     * Swift or a C helper) it is the caller's ip at the call when the caller runs in the
     * interpreter, and stack traces alone read it. Native code (AOT, JIT) stores NULL. */
    const uint32_t *savedIp;
    ChPic4 *savedIcs;
    uint64_t *regs;
    const uint64_t *argPtr;
    uint32_t fnId;
    uint32_t closure;   /* HeapPtr32 */
    uint64_t thisVal;
    uint64_t newTarget;
    uint16_t argc;
    uint8_t dstReg;
    uint8_t tryDepth;
    uint32_t pad;
};
/* When bit 31 of ChCallFrame.pad is set, bits 0..30 give the exact bitmask of initialized/live
 * slots in fp->regs[0..30] for GC root scanning (used by AOT register-passing frames so they never
 * need to zero-fill dead register slots with ch_fill_undefined_regs on every call). */
#define CH_FRAME_LIVE_MASK_FLAG 0x80000000u
#if !defined(__swift__) && defined(__STDC_VERSION__) && __STDC_VERSION__ >= 201112L
_Static_assert(sizeof(ChCallFrame) == 64u, "ChCallFrame must be 64 bytes (2 frames per 128B cache line)");
#endif

/* A property name in the code of a constructor (ch_ctor_scan_names). */
typedef struct {
    const uint32_t *atomMap; /* the module of the name */
    uint32_t atomId;
} ChCtorName;

/* Slow-path C callbacks populated by Swift ChamoisVM on init */
typedef struct {
    int32_t (*writeBarrier)(ChVmState *vm, uint32_t objOff, uint32_t sv);
    int32_t (*loadStr)(ChVmState *vm, uint32_t strIdx, uint64_t *outVal);
    int32_t (*add)(ChVmState *vm, uint64_t lhs, uint64_t rhs, uint64_t *outVal);
    int32_t (*toNumber)(ChVmState *vm, uint64_t val, double *outNum);
    int32_t (*abstractEq)(ChVmState *vm, uint64_t lhs, uint64_t rhs);
    int32_t (*strictEq)(ChVmState *vm, uint64_t lhs, uint64_t rhs);
    int32_t (*compareLt)(ChVmState *vm, uint64_t lhs, uint64_t rhs);
    int32_t (*compareLe)(ChVmState *vm, uint64_t lhs, uint64_t rhs);
    int32_t (*newObject)(ChVmState *vm, uint32_t inlineCap, uint64_t *outVal);
    int32_t (*newArray)(ChVmState *vm, uint32_t len, uint32_t elemKind, uint64_t *outVal);
    int32_t (*getProp)(ChVmState *vm, uint64_t obj, uint32_t atomId, ChPic4 *ic, uint64_t *outVal);
    int32_t (*getProtoProp)(ChVmState *vm, uint64_t receiver, uint32_t protoOff, uint32_t localAtomId, uint64_t *outVal);
    int32_t (*setProp)(ChVmState *vm, uint64_t obj, uint32_t atomId, uint64_t val, ChPic4 *ic);
    int32_t (*getElem)(ChVmState *vm, uint64_t obj, uint64_t key, uint64_t *outVal);
    int32_t (*setElem)(ChVmState *vm, uint64_t obj, uint64_t key, uint64_t val);
    int32_t (*getLength)(ChVmState *vm, uint64_t obj, uint64_t *outVal);
    int32_t (*arrayPush)(ChVmState *vm, uint64_t arr, uint64_t val);
    int32_t (*newClosure)(ChVmState *vm, uint32_t fnId, uint64_t *outVal);
    int32_t (*newCell)(ChVmState *vm, uint64_t initVal, uint64_t *outVal);
    int32_t (*boxDouble)(ChVmState *vm, double num, uint32_t *outSv);
    int32_t (*getGlobal)(ChVmState *vm, uint32_t atomId, ChPic4 *ic, uint64_t *outVal);
    int32_t (*setGlobal)(ChVmState *vm, uint32_t atomId, uint64_t val, ChPic4 *ic);
    int32_t (*callNative)(ChVmState *vm, uint64_t callee, uint64_t thisVal, const uint64_t *args, uint32_t argc, uint64_t *outRet);
    int32_t (*callNativeId)(ChVmState *vm, uint32_t nativeFnId, uint64_t thisVal, const uint64_t *args, uint32_t argc, uint64_t *outRet);
    int32_t (*construct)(ChVmState *vm, uint64_t callee, const uint64_t *args, uint32_t argc, uint64_t *outRet);
    int32_t (*typeOf)(ChVmState *vm, uint64_t val, uint64_t *outVal);
    int32_t (*instanceOf)(ChVmState *vm, uint64_t lhs, uint64_t rhs);
    int32_t (*setProto)(ChVmState *vm, uint64_t obj, uint64_t proto);
    int32_t (*newArguments)(ChVmState *vm, ChCallFrame *fp, uint32_t restStart, uint64_t *outVal);
    int32_t (*dispatchInterpreted)(ChVmState *vm, ChCallFrame *entryFp, uint64_t *outRet);
    int32_t (*binaryOp)(ChVmState *vm, uint32_t op, uint64_t lhs, uint64_t rhs, uint64_t *outVal);
    int32_t (*boxThis)(ChVmState *vm, uint64_t val, uint64_t *outVal);
    /* Element `index` of `obj` for the array iteration builtins, as JSVM's Array.prototype methods
     * read it: when checkHas is nonzero, HasProperty first (*present = 0 and no Get when it is
     * absent), then Get into *outVal with *present = 1. */
    int32_t (*iterElement)(ChVmState *vm, uint64_t obj, uint32_t index, uint32_t checkHas, int32_t *present, uint64_t *outVal);
    /* Sets the exception for a derived class constructor frame that returned `retVal`, which is not
     * an object: a ReferenceError when `this` was never bound (CH_ETAG_EMPTY), else a TypeError.
     * Returns CH_DISPATCH_THROW. */
    int32_t (*derivedCtorReturn)(ChVmState *vm, uint64_t retVal);
    /* Prepares or promotes a function:
     *   warm == 0: 1st execution. Verifies bytecode, interns referenced atoms, and for mapped
     *              .chbc v2 functions runs raw mmap code in place with ics == NULL (cold tier).
     *   warm == 1: 4th call or loop back-edge (ch_cold_backedge_promotes). Allocates writable fused code slab + ChPic4 ICs
     *              and promotes the function to warm tier. */
    int32_t (*prepareFunc)(ChVmState *vm, uint32_t fnId, uint32_t warm);
    /* Appends mappedVal (flattening 1 level if Array.isArray(mappedVal)) to plain outArr.
     * Used by C Array.prototype.flatMap only when mappedVal is a Proxy or non-dense/prop-having Array. */
    int32_t (*flatMapAppend)(ChVmState *vm, uint64_t outArr, uint64_t mappedVal);
    /* Sets the exception for a JS call that does not fit in the frame stack or the register stack:
     * `RangeError: Maximum call stack size exceeded`. The caller stores vm->fp (and vm->curIp in
     * the interpreter) first. Returns CH_DISPATCH_THROW, or CH_DISPATCH_OOM. */
    int32_t (*stackOverflow)(ChVmState *vm);
    /* Slow paths for CH_OP_NEW_OBJ_BUF and CH_OP_NEW_ARR_BUF (cold shape build, unloaded strings,
     * nursery full, or gcStress). */
    int32_t (*newObjBuf)(ChVmState *vm, uint32_t tplIdx, uint64_t *outVal);
    int32_t (*newArrBuf)(ChVmState *vm, uint32_t tplIdx, uint64_t *outVal);
    /* The index of `ip` in the code of function `fnId`, for an `ip` that is not in
     * funcs[fnId].code: a frame that started in the cold tier keeps its ip in the raw code of
     * the file-mapped .chbc module after its function becomes warm (see ch_ip_in_code). */
    uint32_t (*rawCodePc)(ChVmState *vm, uint32_t fnId, const uint32_t *ip);
    /* One-shot startup minor GC to promote nursery prototypes/methods to old gen before JIT baking. */
    void (*settleNursery)(ChVmState *vm);
    /* Set(obj, index, val, true): throws a TypeError when the store is not possible, also when the
     * running function is not in strict mode. */
    int32_t (*setIndexStrict)(ChVmState *vm, uint64_t obj, uint32_t index, uint64_t val);
    /* ch_ctor_scan_names with the code of a function that the interpreter did not prepare yet. It prepares nothing and
     * runs no GC. */
    uint32_t (*ctorNames)(ChVmState *vm, uint32_t fnId, ChCtorName *names, uint32_t count);
    /* A cache holds a property of the object at `protoOff` or of its prototypes: each change of one of these objects then
     * changes vm->picEpoch. It allocates nothing on the JavaScript heap. */
    void (*holdPrototypes)(ChVmState *vm, uint32_t protoOff);
    /* The atom of a name of the module that has the code of function `fnId`. It runs no GC. */
    uint32_t (*moduleAtom)(ChVmState *vm, uint32_t fnId, uint32_t atomIdx);
} ChSlowOps;

/* Heap values that C code keeps across a call back into JS (which can run a moving GC). The block
 * lives on the C stack and is linked into ChVmState.cRootChain while the call runs; JSVM.visitRoots
 * updates vals[0 ..< count] in every linked block. Unlike cTempRoots, blocks nest. */
typedef struct ChRootBlock {
    struct ChRootBlock *prev;
    uint64_t *vals;
    uint32_t count;
    uint32_t pad;
} ChRootBlock;

typedef void (*ChJsiRootSlotVisitFn)(void *ctx, uint64_t *valSlot);
typedef void (*ChJsiVisitHandlesFn)(void *pool, void *ctx, uint8_t isMajor, ChJsiRootSlotVisitFn visit);

/* Debug & CPU profiler flags in ChVmState.debugFlags (0 when off -> zero hot-path overhead) */
#define CH_DEBUG_FLAG_PROFILE   1u
#define CH_DEBUG_FLAG_DEBUGGER  2u
#define CH_DEBUG_FLAG_JIT       4u

#define CH_DEBUG_EVENT_SAMPLE   1u
#define CH_DEBUG_EVENT_CALL     2u
#define CH_DEBUG_EVENT_LOOP     3u
#define CH_DEBUG_EVENT_DEBUGGER 4u
#define CH_DEBUG_EVENT_STATEMENT 5u
#define CH_DEBUG_EVENT_EXCEPTION_CAUGHT   6u
#define CH_DEBUG_EVENT_EXCEPTION_UNCAUGHT 7u

/* ChVmState.exceptionPauseMode values (CDP Debugger.setPauseOnExceptions). */
#define CH_DEBUG_EXC_NONE     0u
#define CH_DEBUG_EXC_UNCAUGHT 1u
#define CH_DEBUG_EXC_ALL      2u

/* Operand A of CH_OP_NOP. A NOP with A != 0 is a debugger marker: the interpreter reports it to
 * `debugHook` when CH_DEBUG_FLAG_DEBUGGER is set, and does nothing in all other cases. AOT and
 * JIT code ignore the operand. The compiler emits CH_NOP_STATEMENT at the start of each
 * statement only for debuggable modules, and CH_NOP_DEBUGGER_STMT for each `debugger` statement. */
#define CH_NOP_STATEMENT     1u
#define CH_NOP_DEBUGGER_STMT 2u

struct ChVmState {
    uint8_t *cageBase;
    uint32_t nurseryPtr;
    uint32_t nurseryEnd;
    uint32_t picEpoch;
    uint32_t aotDepth;
    uint32_t globalObj;
    uint32_t globalLexEnv;
    uint32_t objectProto;
    uint32_t arrayProto;
    uint32_t functionProto;
    uint32_t gcStress;
    int64_t fuelBudgetLeft;
    uint64_t fuelSpent;
    uint64_t exception;
    uint32_t hasFuelLimit;
    uint32_t debugFlags;
    uint32_t numFuncs;
    /* Upper bound for write-barrier target offsets: equals nurseryEnd when idle, and 0xFFFFFFF8u
     * while incremental old-gen marking is active so every old->old store also triggers the barrier
     * with zero extra steady-state instructions. */
    uint32_t barrierLimit;
    /* CH_FLAG_OLD_GEN while a direct old-space allocation window is active, else 0. */
    uint8_t allocFlags;
    /* Set to 1 if any legacy C allocator bumps nurseryPtr during a direct window without stamping allocFlags. */
    uint8_t directHasUnstamped;
    /* Set to 1 if CH_PIC_PROTO_METHOD cached a nursery closure offset (minor GC must invalidate PICs). */
    uint8_t hasNurseryMethodInPIC;
    uint8_t allocFlagsPad;
    /* Main-realm default Function.prototype.apply SmallValue (0 if unavailable or in secondary realms). */
    uint32_t fnApplySv;
    ChFuncMeta *funcs;
    ChCallFrame *frames;
    /* Out-of-line per-frame try-handler stacks (frameCapacity * CH_MAX_TRY_DEPTH entries,
     * demand-paged mmap so frames without try/catch touch zero pages). */
    ChTryHandler *tryStacks;
    ChCallFrame *fp;
    ChCallFrame *entryFp;
    uint64_t *dispatchOutRet;
    ChCallFrame *frameEnd;
    uint64_t *regStack;
    uint64_t *regEnd;
    const uint32_t *curIp;
    void *swiftVm;
    void **hostPtrs;
    uint32_t hostPtrCount;
    uint32_t fastGetterCount;
    ChFastGetterFn *fastGetters;
    ChFastSetterFn *fastSetters;
    uint32_t fastSetterCount;
    uint32_t padFast;
    /* Shared fixed-size caches for Cold-tier (ics == NULL), megamorphic sites, and Symbol keys. */
    ChGlobalCacheEntry *globalCache;
    ChMegaGetEntry *megaGetCache;
    ChMegaSetEntry *megaSetCache;
    /* Pre-interned canonical typeof strings in old gen (zero-alloc CH_OP_TYPEOF) */
    uint64_t typeofUndefined;
    uint64_t typeofBoolean;
    uint64_t typeofNumber;
    uint64_t typeofString;
    uint64_t typeofObject;
    uint64_t typeofFunction;
    uint64_t typeofSymbol;
    uint64_t typeofBigInt;
    /* Direct-mapped 256-entry string-key ByVal property caches */
    ChByValEntry *byValGet;
    ChByValEntry *byValSet;
    /* C-side GC temporary root stack (traced by JSVM.visitRoots during native C helpers) */
    uint64_t *cTempRoots;
    uint32_t cTempRootCount;
    uint32_t arrayPushNativeId;
    void *jsonCache;
    /* Optional JSI handle pool (set by CChamoisJSI; NULL when JSI is not attached) */
    void *jsiHandlePool;
    ChJsiVisitHandlesFn visitJsiHandles;
    /* Direct C-to-C++ JSI HostFunction & HostObject fast dispatch (bypasses SlowPaths Swift bridge) */
    void **jsiHostFnCtxs;
    void **jsiHostObjCtxs;
    uint32_t jsiHostFnCount;
    uint32_t jsiHostObjCount;
    int32_t (*jsiHostCallFast)(struct ChVmState *vm, void *ctx, uint64_t thisVal, const uint64_t *args, uint32_t argc, uint64_t *outRet);
    int32_t (*jsiHostObjGetFast)(struct ChVmState *vm, void *ctx, uint32_t atomId, uint64_t *outVal);
    int32_t (*jsiHostObjSetFast)(struct ChVmState *vm, void *ctx, uint32_t atomId, uint64_t val);
    uint32_t *allFunctionProtos;
    uint32_t allFunctionProtoCount;
    uint32_t gcEpoch;
    uint32_t pristineArrayProtoShape;
    uint32_t pristineObjectProtoShape;
    /* Shapes of Array.prototype and Object.prototype verified to contain no property that a number key
     * can name (array indices, `-1`, `1.5`). Starts equal to pristine*ProtoShape and updates lazily if non-index methods (e.g.
     * Object.prototype.inheritsFrom) are added, keeping Array push/append/hole fast paths alive. */
    uint32_t safeArrayProtoShape;
    uint32_t safeObjectProtoShape;
    ChSlowOps ops;
    /* Host -> JS call nesting depth. JSVM.callLocked (Swift) and chamois_jsi_call_fast (C) share
     * this counter and its limit, so both entry paths enforce one recursion bound. */
    uint32_t hostCallDepth;
    uint32_t hostCallDepthMax;
    /* Nonzero when chamois_jsi_call_fast may run a call without the Swift VM boundary: Swift sets it
     * only for VMs with VMThreadSafetyMode.unchecked and validateForeignValues == false. */
    uint32_t hostCallFastEnabled;
    /* String.prototype of the active realm (synced by JSVM.syncToC), or 0 */
    uint32_t stringProto;
    uint32_t numberProto;
    uint32_t dataViewProto;
    uint32_t typedArraySubProtos[12];
    uint32_t arrayBufferProto;
    uint32_t sharedArrayBufferProto;
    /* Interpreter `arguments` objects (CH_OP_LOAD_ARGUMENTS) of the active realm. Swift owns these
     * values. argsShapes[u * (CH_ARGS_FAST_MAX + 1) + n] is the final shape of an arguments object
     * with n arguments (u = 1 when unmapped), or 0 until Swift builds it. argsCalleeAccessor is the
     * shared %ThrowTypeError% accessor cell of an unmapped `callee` (0 until built), and
     * argsValuesFn is %Array.prototype.values%. Swift keeps both rooted and copies them here in
     * syncToC and on a realm switch. */
    uint32_t argsCalleeAccessor;
    uint64_t argsValuesFn;
    uint32_t argsShapes[2u * (CH_ARGS_FAST_MAX + 1u)];
    /* Direct-mapped cache of mapped `arguments` bindings, indexed by CH_ARGS_MAP_CACHE_INDEX.
     * Only shared shapes are stored, and they never change, so entries stay valid in every realm. */
    ChArgsMapEntry argsMapCache[CH_ARGS_MAP_CACHE_SIZE];
    /* for-in key lists, indexed by CH_FOR_IN_CACHE_INDEX (see ChForInCacheEntry) */
    ChForInCacheEntry forInCache[CH_FOR_IN_CACHE_SIZE];
    /* Shape of every array iterator (JSVM.createArrayIterator): inline slots 0, 1, 2 hold the
     * iterated object (undefined when done), the next index, and the kind (0 keys, 1 values,
     * 2 entries). 0 until Swift builds it. */
    uint32_t arrayIterShape;
    /* Shape of an iterator result object { value, done } (slots 0 and 1) */
    uint32_t iterResultShape;
    /* %ArrayIteratorPrototype% of the active realm (synced by JSVM.syncToC) */
    uint32_t arrayIterProto;
    /* Slot of @@iterator in the main realm's pristine Array.prototype shape (inline when below
     * the object's cap, otherwise in its overflow array), or UINT32_MAX */
    uint32_t pristineArrayProtoIterSlot;
    /* Main-realm shapes of %ArrayIteratorPrototype% and %IteratorPrototype% at VM start, when
     * neither of them (nor Object.prototype) has a `return` property; 0 otherwise */
    uint32_t pristineArrayIterProtoShape;
    uint32_t pristineIteratorProtoShape;
    /* Inline slot of `next` in pristineArrayIterProtoShape, or UINT32_MAX */
    uint32_t pristineArrayIterProtoNextSlot;
    ChObjectKeysCacheEntry objectKeysCache[CH_OBJECT_KEYS_CACHE_SIZE];
    /* The one-character strings "\x00" ..< "\x7f" in old gen, indexed by code unit, for `str[i]`
     * and String.prototype.charAt on ASCII strings. Swift owns the buffer (JSVM.asciiCharStrings),
     * roots its values in visitRoots, and fills it before any script runs; NULL until then. */
    uint64_t *asciiCharStrings;
    /* CH_OWNKEY_CACHE_SIZE entries (ObjectProperties.c); NULL until the first use. */
    ChOwnKeyEntry *ownKeyCache;
    /* CH_ABSENT_CACHE_SIZE entries owned by Swift (JSVM.absentCacheBuf); NULL until set. */
    ChAbsentCacheEntry *absentCache;
    /* Array species state at VM start, for the interpreter's array-creating builtins: the native
     * function id of the main realm's %Array%, the slot of `constructor` in pristineArrayProtoShape,
     * the shape of %Array%'s own-property object (ChNativeFnCell.hostId) and the slot of its @@species
     * accessor there, and that accessor's getter id. UINT32_MAX slots turn the fast paths off. */
    uint32_t arrayCtorNativeId;
    uint32_t pristineArrayProtoCtorSlot;
    uint32_t pristineArrayCtorPropsShape;
    uint32_t pristineArrayCtorSpeciesSlot;
    uint32_t arraySpeciesGetterId;
    /* The own-property object shape of a bound function before any change (CH_NATIVE_FAST_BOUND);
     * 0 until the first Function.prototype.bind call. */
    uint32_t boundFnShape;
    /* Innermost linked ChRootBlock, or NULL. */
    ChRootBlock *cRootChain;
    /* 1 once any object other than the main realm's Function.prototype got an own @@hasInstance
     * property (ShapeTable.watchedAtom), else 0. While it is 0, a lookup of @@hasInstance on a chain
     * of ordinary objects and closures finds %Function.prototype%[@@hasInstance] or nothing. */
    uint32_t hasInstanceDefined;
    /* The atoms of the fields of a property descriptor (ObjectProperties.c). The first one is 0 until the first use. */
    uint32_t descFieldAtoms[6];
    ChDescriptorLayout descriptorLayouts[CH_DESCRIPTOR_LAYOUTS];
    /* The directory of the Map, Set, WeakMap, and WeakSet tables: entry `id` has the table of
     * collection `id`, and it owns the table (Collections.c). collShape is the shape of Map, Set,
     * WeakMap, WeakSet, WeakRef, and FinalizationRegistry objects without other own properties
     * (JSVM.collectionShape): inline slot 0 holds the collection id. 0 until JSVM installs them. */
    ChCollCacheEntry *collCache;
    uint32_t collShape;
    /* Symbol.for results by key (CH_NATIVE_FAST_SYMBOL_FOR), at index ch_byval_pack_key's index &
     * (CH_SYMFOR_CACHE_SIZE - 1). */
    ChSymForEntry symForCache[CH_SYMFOR_CACHE_SIZE];
    /* Compact dense ChFuncMeta indirection for mapped .chbc v2 modules:
     * Unmaterialized mapped fnIds carry CH_UNMAT_FN_BIT; low 31 bits index mappedFuncSlots
     * (0 = not yet materialized, denseId + 1 = index in vm->funcs). mappedFuncTable points
     * to the read-only mmap descriptor table of the largest mapped module so CH_OP_NEW_CLOSURE
     * creates uncalled closures with zero ChFuncMeta materialization. */
    const uint8_t *mappedFuncTable;
    uint32_t *mappedFuncSlots;
    uint32_t mappedSlotCount;
    uint32_t mappedBaseFnId;
    uint32_t mappedFuncCount;
    uint32_t mappedRealmPad;
    /* C-side fast helpers shared with AOT dylibs (initialized by chamois_init_aot_helpers when the VM gets AOT or JIT code) */
    int32_t (*aotCallNative)(ChVmState *vm, ChCallFrame *fp, uint64_t callee, uint64_t thisVal, const uint64_t *args, uint32_t argc, uint64_t *outRet);
    int32_t (*aotConstruct)(ChVmState *vm, ChCallFrame *fp, uint64_t callee, const uint64_t *args, uint32_t argc, uint64_t *outRet);
    int32_t (*aotGetPropSlow)(ChVmState *vm, ChCallFrame *fp, uint64_t obj, uint32_t atomId, ChPic4 *ic, uint64_t *outVal);
    int32_t (*aotSetPropSlow)(ChVmState *vm, ChCallFrame *fp, uint64_t obj, uint32_t atomId, uint64_t val, ChPic4 *ic);
    int32_t (*aotSetElemSlow)(ChVmState *vm, ChCallFrame *fp, uint64_t obj, uint64_t key, uint64_t val);
    int32_t (*aotGetElemSlow)(ChVmState *vm, ChCallFrame *fp, uint64_t obj, uint64_t key, uint64_t *outVal);
    int32_t (*aotNewArguments)(ChVmState *vm, ChCallFrame *fp, uint32_t restStart, uint64_t *outVal);
    /* Shared out-of-line AOT helper dispatch table (implemented once in AotHelpers.c) */
    const ChAotHelpers *aotHelpers;
    /* Pre-built unique generator shape ({ gen_step, gen_state }) for CH_NATIVE_FAST_GEN_NEXT */
    uint32_t genShapeId;
    uint32_t genPad;
    /* Pre-interned old-gen "done" string for generator fallback done-property reads (traced by visitRoots) */
    uint64_t doneStr;
    /* Active realm Date fast-path state (synced by JSVM.syncToC; dateCtor traced by visitRoots) */
    uint32_t dateProto;
    uint32_t dateShapeId;
    uint64_t dateCtor;
    /* 1 once user JS mutates a CH_CELL_NATIVE_FN's [[Prototype]] via setPrototypeOf. */
    uint32_t hasUserNativeProto;
    uint32_t pad2;
    /* Optional CPU profiler & CDP debugger hooks (0 / NULL when disabled; debugFlags lives hot near hasFuelLimit) */
    uint32_t profileTickStride;
    uint32_t debugPad0;
    uint64_t profileTickAccum;
    uint64_t profileLastSampleNs;
    uint64_t profileIntervalNs;
    uint64_t *profileCallCounts;
    uint64_t *profileBackEdges;
    uint32_t profileFuncCap;
    uint32_t debugPad;
    int32_t (*debugHook)(ChVmState *vm, ChCallFrame *fp, uint32_t eventKind, uint32_t pc);
    /* GC nursery lower bound and collection counters (synced by JSVM.syncToC for C Map/Set fast paths) */
    uint32_t nurseryStart;
    uint32_t minorGCs;
    uint32_t majorGCs;
    uint32_t gcCountsPad;
    /* Active realm RegExp fast-path state and trusted bytecode flag (synced by JSVM.syncToC) */
    uint32_t regexpProto;
    uint32_t regExpShapeId;
    uint32_t trustVerifiedBytecode;
    uint32_t funcCap;
    /* Primary mapped .chbc v2 C fast materialization & string loading state */
    ChFuncOrigin *funcOrigins;
    const uint32_t *mappedCodeSection;
    const double *mappedConstSection;
    uint64_t *mappedStrPool;
    uint32_t *mappedAtomMap;
    const ChLitBufTable *mappedLitBuf;
    const uint8_t *mappedStringTable;
    const uint8_t *mappedUtf8Blob;
    const uint8_t *mappedFuncOverflow;
    uint32_t mappedFuncOverflowCount;
    uint32_t mappedModIndex;
    uint32_t mappedTotalCodeWords;
    uint32_t mappedTotalConsts;
    uint32_t mappedStringCount;
    uint32_t mappedAtomCount;
    uint32_t mappedUtf8BlobSize;
    uint32_t mappedStrMinIdx;
    uint32_t mappedStrMaxIdx;
    /* Old-gen bump pointer synced by JSVM.syncFromC/syncToC for permanent mapped string literals */
    uint32_t oldPtr;
    uint32_t oldEnd;
    /* Direct-mapped cache for __ch_obj_rest (ObjectProperties.c); NULL until the first use. */
    ChObjRestEntry *objRestCache;
    /* Direct-mapped native RegExp cache & pristine metadata (owned by Swift, synced on major GC) */
    ChRegExpFastEntry *regExpFastCache;
    uint32_t regExpCacheEpoch;
    uint32_t regExpResultExpandoShapeId;
    uint32_t regExpEmptyStrOff;
    uint32_t regExpProtoPristineShape;
    uint32_t regExpProtoExecSlot;
    uint32_t regExpProtoReplaceSlot;
    uint32_t defaultRegExpExecNativeId;
    uint32_t defaultRegExpReplaceNativeId;
    uint32_t regExpProtoMutated;
    /* Last vm->picEpoch at which RegExp.prototype exec/replace slots were verified pristine (0 = unverified). */
    uint32_t regExpPristineEpoch;
    /* Opt-in runtime native JIT state (NULL / 0 when disabled; compiled out on iOS). */
    void *jitState;
    uint32_t jitEnabled;
    uint32_t jitThreshold;
    /* Direct-mapped cache of the slots for Object.assign (ObjectProperties.c); NULL until the first use. */
    ChAssignMergeEntry *assignMergeCache;
    /* Main-realm intrinsic Promise metadata for Promise.resolve & async/await (0 in secondary realms). */
    uint32_t promiseProto;
    uint32_t promiseShapeId;
    uint32_t promiseProtoPristineShape;
    uint32_t promiseProtoCtorSlot;
    uint64_t promiseCtor;
    uint32_t promiseRecShapeId;
    uint32_t microtaskHead;
    uint32_t microtaskTail;
    uint32_t microtaskCap;
    /* Lazily allocated FIFO microtask queue (NULL on cold JSVM). */
    ChMicrotaskEntry *microtasks;
    /* State for active in-interpreter tail-call microtask draining (when dispatchOutRet == NULL). */
    int32_t  microtaskDrainLimit;
    int32_t  microtaskDrainCount;
    uint32_t microtaskCurSwallow;
    uint32_t microtaskDrainPad;
    /* Debugger pause-on-exception mode (CH_DEBUG_EXC_*) and unwind de-duplication flag. */
    uint32_t exceptionPauseMode;
    uint32_t exceptionPauseReported;
    /* Bytes of Map and Set table memory (ChCollTable, C heap) that tables got since the last GC:
     * the new tables, and CH_COLL_BYTES_PER_ENTRY for each entry of new capacity. The GC does not see this memory, and
     * it frees the table of a dead Map or Set only when it runs. So JSVM starts a GC when a new Map
     * or Set finds this count above its budget (JSVM.collectForCollectionTablePressure). */
    uint64_t collYoungBytes;
    /* Direct-mapped Object.freeze shape transition cache (lazy, owned by Swift). */
    ChFreezeCacheEntry *freezeCache;
    /* Main-realm pristine Promise constructor metadata for Promise.all fast path. */
    uint32_t promiseCtorPristineShape;
    uint32_t promiseCtorResolveSlot;
    /* Map / Set iterator fast-path metadata (main realm; 0 when unavailable or in secondary realms). */
    uint32_t mapIterShape;
    uint32_t setIterShape;
    uint32_t mapIterProto;
    uint32_t setIterProto;
    uint32_t mapProto;
    uint32_t setProto;
    uint32_t mapProtoPristineShape;
    uint32_t setProtoPristineShape;
    uint32_t mapProtoIterSlot;
    uint32_t setProtoIterSlot;
    uint32_t mapIterProtoPristineShape;
    uint32_t setIterProtoPristineShape;
    uint32_t mapIterProtoNextSlot;
    uint32_t setIterProtoNextSlot;
    uint64_t defaultMapEntriesFn;
    uint64_t defaultSetValuesFn;
    /* Main-realm %IteratorPrototype% object and its @@iterator slot for zero-bounce __ch_get_iter on iterators. */
    uint32_t iteratorProto;
    uint32_t pristineIteratorProtoIterSlot;
    /* Main-realm RegExp.prototype[Symbol.split] + species guard for C str.split(regex). */
    uint32_t regExpProtoSplitSlot;
    uint32_t defaultRegExpSplitNativeId;
    uint32_t regExpProtoCtorSlot;
    uint32_t regExpCtorPristineShape;
    uint32_t regExpCtorSpeciesSlot;
    uint32_t regExpCtorSpeciesGetterId;
    uint64_t regExpCtor;
    /* Global atom id of "then" for absentCache non-thenable plain-object checks in async resolve. */
    uint32_t thenAtom;
    /* AsyncGenerator C fast-path metadata (main realm; 0 / UINT32_MAX when unavailable). */
    uint32_t asyncGenShapeId;
    uint32_t asyncAwaitMarkerShapeId;
    uint32_t agFinishNativeId;
    /* Lazily allocated parallel table of direct register-passing AOT entrypoints (NULL until AOT attaches). */
    ChAotRegFn *funcAotRegFns;
    /* C-accessible remembered-set buffer owned by HeapCage (shared live via HeapCage.cRemStatePtr). */
    uint32_t *remBuf;
    uint32_t remCount;
    uint32_t remCap;
    /* Direct-mapped cache for forwarding constructor wrappers (zeroed on init and checkpoint restore). */
    ChCtorInitCacheEntry ctorInitCache[CH_CTOR_INIT_CACHE_SIZE];
    /* Direct-mapped cache for resolved zero-frame constructor leaf plans (zeroed on init and checkpoint restore). */
    ChCtorPlanEntry ctorPlanCache[CH_CTOR_PLAN_CACHE_SIZE];
    /* Lazily allocated 512-entry planned multi-field shape-view verification cache (NULL until first hit). */
    ChShapeViewEntry *shapeViewCache;
    /* Bounded nursery-method settling latch (0 until startup nursery prototypes/methods have been settled). */
    uint32_t nurserySettled;
    /* Interned atom ID of compiler helper "__ch_to_prop_key" (for unwarmed Tier B loop matching). */
    uint32_t toPropKeyAtom;
    /* The large cold function that runs a loop now (its fnId + 1), and the number of backward jumps
     * that it still runs in the cold tier. See ch_cold_backedge_promotes. */
    uint32_t coldEdgeFn;
    uint32_t coldEdgeLeft;
    /* The list of the Map, Set, WeakMap, and WeakSet tables that the next minor GC must look at
     * (ChCollTable.nextYoung), and the size of collCache minus 1. */
    ChCollTable *collYoungHead;
    uint32_t collCacheMask;
    /* Global atom id of "length", for the `.length` reads of plain objects (GET_LENGTH has no atom). */
    uint32_t lengthAtom;
    /* Like safeArrayProtoShape, for String.prototype. 0 until the first read past the end of a string. */
    uint32_t safeStringProtoShape;
    ChIntAtomEntry *intAtomCache;
    /* The smallest id that no collection had until now, and the first id that is free again (a list
     * through ChCollCacheEntry.pad, 0 = empty). The live collections by CH_COLL_KIND_*. */
    uint32_t collNextId;
    uint32_t collFreeId;
    uint32_t collLive[4];
    /* Free tables, linked by ChCollTable.nextYoung. */
    ChCollTable *collPool;
    uint32_t collPoolCount;
    /* 1 when C code can make a Map or Set (ch_coll_construct): HeapCage knows that there are
     * collections. The Swift constructor sets it, and a GC that leaves no collection clears it. */
    uint32_t collCtorReady;
    /* The value of collYoungBytes above which a new Map or Set starts a GC. */
    uint64_t collYoungLimit;
    /* The slots of `set` in mapProtoPristineShape and of `add` in setProtoPristineShape, or UINT32_MAX. */
    uint32_t mapProtoSetSlot;
    uint32_t setProtoAddSlot;
    /* The shape of string iterators (slot 0 = the string, or undefined at the end; slot 1 = the byte
     * position) and %StringIteratorPrototype%. 0 outside the main realm. */
    uint32_t stringIterShape;
    uint32_t stringIterProto;
    /* Global atom ids of Symbol.iterator, "next", "done", and "value". */
    uint32_t iteratorAtom;
    uint32_t nextAtom;
    uint32_t doneAtom;
    uint32_t valueAtom;
    /* The rare parts of the iteration protocol (CH_ITER_OP_*). Returns a CH_DISPATCH_* status. */
    int32_t (*iterOp)(ChVmState *vm, uint32_t op, uint64_t a, uint64_t b, uint64_t *out);
    /* Facts for `then`, `catch`, and `new Promise` in C (main realm): the slot of `then` in
     * promiseProtoPristineShape, the slot of @@species in promiseCtorPristineShape and the native
     * id of its built-in getter, and the shape of the {promise, done} box of resolve and reject. */
    uint32_t promiseProtoThenSlot;
    uint32_t promiseCtorSpeciesSlot;
    uint32_t promiseCtorSpeciesGetterId;
    uint32_t promiseBoxShapeId;
    /* The native function behind resolve and reject (CH_NATIVE_FAST_PROMISE_SETTLE). */
    uint64_t promiseSettleFn;
    /* header.extra + 1 and header.flags of the last resolve and reject closures that Swift made. 0 until
     * then, and after a restore, which can drop functions. */
    uint32_t promiseResolveFnId;
    uint32_t promiseRejectFnId;
    uint32_t promiseResolveFlags;
    /* Who tracks the promises that are rejected without a handler (LLP 0007#promise-rejections): bits CH_REJECTIONS_*,
     * or 0. */
    uint32_t promiseRejectionHooks;
    /* The objects that Promise.allSettled copies for each element: {status: "fulfilled", value} and
     * {status: "rejected", reason}. 0 until Swift made the first ones, and after a restore. */
    uint64_t promiseSettledEntries[2];
    /* The promises that were rejected without a handler since the last report (CH_REJECTIONS_LIST). Some of them can
     * have a handler now. Swift allocates the list and makes it larger. */
    uint64_t *rejectedPromises;
    uint32_t rejectedCount;
    uint32_t rejectedCap;
    /* Two roots of the active chamois_drain_c_microtasks_tail: the derived promise of the reaction that
     * runs now (microtaskCurSwallow == CH_MICROTASK_CUR_REACTION), and the result that Swift must
     * give to that promise (CH_DISPATCH_MICROTASK_REST). */
    uint64_t *microtaskReactionRoots;
    /* The pool of Math.random. C allocates it at the first call, and JSVM frees it. */
    ChRandomPool *randomPool;
    /* The callbacks of the JSON functions, for the calls that do not go through Swift. */
    const struct ChJsonHostOps *jsonHost;
    /* 1 while a JSON.stringify call with a `space` argument is active: JSVM.jsonSpace is for that call. */
    uint32_t jsonHasSpace;
    /* The cage offset of the native function that the interpreter calls now
     * (DispatchTailBuiltins.h). It is not a root. */
    uint32_t tcCallee;
    /* The slot of RegExp.prototype[Symbol.match] and the id of its built-in function. */
    uint32_t regExpProtoMatchSlot;
    uint32_t defaultRegExpMatchNativeId;
    /* The ids of the getters `size` of Map.prototype and Set.prototype. */
    uint32_t mapSizeGetterId;
    uint32_t setSizeGetterId;
    /* Slots of `size`, `has`, and `keys` in setProtoPristineShape (UINT32_MAX until initialized). */
    uint32_t setProtoSizeSlot;
    uint32_t setProtoHasSlot;
    uint32_t setProtoKeysSlot;
    /* 1 when `a.localeCompare(b)` compares ASCII strings in the root order (JSVM sets it at the first call). */
    uint32_t localeCompareIsAscii;
    /* The global atom id of "return", like nextAtom. */
    uint32_t returnAtom;
    /* The shared shapes and the atoms. JSVM.shapes and JSVM.atomTable use the same stores. */
    ChShapeStore *shapeStore;
    ChAtomStore *atomStore;
    /* The offset and the length of each atom name in mappedUtf8Blob (as mappedStringTable). */
    const uint8_t *mappedAtomTable;
    /* The shapes of the results of Object.getOwnPropertyDescriptor (0 until the first one is built). */
    uint32_t dataPropDescShape;
    uint32_t accessorPropDescShape;
    /* Compact .chbc v4 code section (NULL for v3 word-aligned code) and C cold-decode bump slab. */
    const uint8_t *mappedCompactCode;
    uint32_t mappedTotalCodeBytes;
    uint32_t mappedCompactPad;
    uint32_t *mappedColdCodeCur;
    uint32_t *mappedColdCodeEnd;
    /* The tables of the call trees of AOT code (CallTrees.c), or NULL. */
    struct ChTrees *callTrees;
    /* Open-addressing set of CH_CELL_OBJECT offsets referenced by a live prototype-dependent
     * PIC or cache entry for the current picEpoch (0 = empty slot; cleared on invalidatePICs()).
     * hasNurseryProtoInPIC is 1 when any marked holder resides in the nursery so minor GC bumps picEpoch. */
    uint32_t *picProtoHolders;
    uint32_t picProtoHolderCap;
    uint32_t picProtoHolderCount;
    uint32_t hasNurseryProtoInPIC;
    /* 2-entry UTF-16 decode cache for non-ASCII strings (keyed by raw JSValue; cleared on every GC). */
    uint64_t utf16CacheKey[2];
    uint16_t *utf16CacheBuf[2];
    uint32_t utf16CacheLen[2];
    uint32_t utf16CacheCap[2];
    /* Lazily allocated C generational WeakObject table (JsiSupport.c), freed on VM teardown. */
    struct ChWeakObjectTable *weakObjectTable;
};

/* ---- Call trees: the constants for the tables in the generated code (see the end of this file) ---- */
/* The slot of a property that the tree writes (ChTreeClassSpec.words). */
#define CH_TREE_PROP_WRITTEN 0x80000000u
/* The most functions that a tree has active at one point. */
#define CH_TREE_MAX_FRAMES 10u
/* The kinds of values in an exit (ChTreeSpec.states): bits 0..7 are the register, bits 8..15 the kind, and the upper
 * bits the index in `values`. A constant has its value in the next word. */
#define CH_TREE_VALUE_SV    0u
#define CH_TREE_VALUE_INT   1u
#define CH_TREE_VALUE_F64   2u
#define CH_TREE_VALUE_BOOL  3u
#define CH_TREE_VALUE_CONST 4u
#define CH_TREE_VALUE_WORD  5u /* a closure from a word of the tree */

/* ChVmState.microtaskCurSwallow: the running closure is the handler of a reaction. Its result or its
 * exception settles the derived promise. (0 = an exception ends the loop, 1 = it is ignored.) */
#define CH_MICROTASK_CUR_REACTION 2u

/* ChVmState.iterOp: a[atom b]; a.call(b) with no arguments; IteratorClose(a) that keeps the current
 * exception; and the TypeError for an iterator (result) `a` that is not an object. */
#define CH_ITER_OP_GET        0u
#define CH_ITER_OP_CALL       1u
#define CH_ITER_OP_CLOSE      2u
#define CH_ITER_OP_BAD_RESULT 3u

static inline ChTryHandler *ch_frame_try_stack(const ChVmState *vm, const ChCallFrame *fp) {
    return vm->tryStacks + (size_t)(fp - vm->frames) * CH_MAX_TRY_DEPTH;
}
/* Sets or clears bits of ChVmState.debugFlags. A debugger can request a pause from a thread that
 * does not run the VM (CH_DEBUG_FLAG_DEBUGGER), so each write is one atomic operation and no
 * writer loses the bits of a different writer. The interpreter reads the field with a plain load. */
static inline void ch_vm_debug_flags_set(ChVmState *vm, uint32_t mask) {
    (void)__atomic_fetch_or(&vm->debugFlags, mask, __ATOMIC_RELAXED);
}
static inline void ch_vm_debug_flags_clear(ChVmState *vm, uint32_t mask) {
    (void)__atomic_fetch_and(&vm->debugFlags, ~mask, __ATOMIC_RELAXED);
}

/* Marks the active direct old-space window dirty when a legacy C path bumps without stamping vm->allocFlags. */
#define CH_MARK_DIRECT_UNSTAMPED(vm) do { \
    if (__builtin_expect((vm)->allocFlags != 0u, 0)) (vm)->directHasUnstamped = 1u; \
} while (0)


/* The cached for-in key array of objVal, if forInCache has a valid entry for it. Used by the
 * interpreter's C builtin and by the Swift __ch_for_in_keys. */
static inline int ch_for_in_cache_lookup(const ChVmState *vm, uint64_t objVal, uint64_t *outKeys) {
    if ((objVal & CH_PTAG_MASK) != CH_PTAG_OBJECT) return 0;
    const uint8_t *cage = vm->cageBase;
    const uint32_t off = (uint32_t)objVal;
    if (off == 0) return 0;
    ChCellHeader hdr;
    memcpy(&hdr, cage + off, sizeof(hdr));
    uint32_t keyShape;
    uint32_t cur;
    if (hdr.kind == CH_CELL_OBJECT) {
        if ((hdr.flags & CH_FLAG_ARGUMENTS) != 0 || (hdr.extra & CH_FOR_IN_ARRAY_LEN_BIT) != 0) return 0;
        ChObjectCell oc;
        memcpy(&oc, cage + off, sizeof(oc));
        keyShape = oc.header.extra;
        cur = oc.proto;
    } else if (hdr.kind == CH_CELL_ARRAY) {
        if ((hdr.flags & CH_FLAG_ARRAY_HAS_PROPS) != 0) return 0;
        ChArrayCell ac;
        memcpy(&ac, cage + off, sizeof(ac));
        const uint32_t len = ac.header.extra;
        if (len > CH_FOR_IN_ARRAY_MAX_LEN) return 0;
        if (len > 0u) {
            if (ac.storage == 0) return 0;
            if (ac.header.aux == CH_ELEM_PACKED_DOUBLE) {
                uint32_t dlen;
                memcpy(&dlen, cage + ac.storage + offsetof(ChDoubleArrayCell, len), 4);
                if (dlen < len) return 0;
            } else if (ac.header.aux == CH_ELEM_PACKED_SV) {
                uint32_t slen;
                memcpy(&slen, cage + ac.storage + offsetof(ChSmallValueArrayCell, len), 4);
                if (slen < len) return 0;
                const uint8_t *slots = cage + ac.storage + sizeof(ChSmallValueArrayCell);
                for (uint32_t i = 0; i < len; i++) {
                    uint32_t sv;
                    memcpy(&sv, slots + (size_t)i * 4u, 4);
                    if (sv == CH_SV_EMPTY) return 0;
                }
            } else {
                return 0;
            }
        }
        keyShape = CH_FOR_IN_ARRAY_LEN_BIT | len;
        cur = ac.proto;
    } else {
        return 0;
    }
    const ChForInCacheEntry *e = &vm->forInCache[CH_FOR_IN_CACHE_INDEX(keyShape, cur)];
    if (e->keys == 0 || e->shape != keyShape || e->depth > CH_FOR_IN_MAX_DEPTH) return 0;
    for (uint32_t d = 0; d < e->depth; d++) {
        if (cur == 0 || cur != e->protos[d]) return 0;
        ChObjectCell pc;
        memcpy(&pc, cage + cur, sizeof(pc));
        if (pc.header.kind != CH_CELL_OBJECT || pc.header.extra != e->protoShapes[d]) return 0;
        cur = pc.proto;
    }
    if (cur != 0) return 0;
    *outKeys = CH_PTAG_OBJECT | (uint64_t)e->keys;
    return 1;
}

/* Native C11 JSON.parse / JSON.stringify host callbacks */
typedef void (*ChJsonAddPropFn)(void *ctx, const uint8_t *keyBytes, uint32_t keyLen, uint32_t atomId, uint32_t slot);

/* The kind of the property key in a JSON.stringify callback. */
#define CH_JSON_KEY_ATOM        0u  /* `key` is an atom */
#define CH_JSON_KEY_INDEX       1u  /* `key` is an array index */
#define CH_JSON_KEY_EMPTY       2u  /* the empty string: the key of the root value */

typedef struct ChJsonHostOps {
    uint32_t (*allocBytes)(ChVmState *vm, uint32_t byteSize, uint8_t *outIsOld);
    /* A dictionary shape (CH_SHAPE_IS_DICT) as the result belongs to the object that the caller
     * builds now: the caller must not cache the transition. The host keeps such a shape until
     * `releaseShapes`. Returns the number of shapes that the host keeps now and did not keep
     * before this call (0 or 1), or a negative number for an error. */
    int32_t (*shapeTransition)(ChVmState *vm, uint32_t parentShapeId, const uint8_t *keyBytes, uint32_t keyLen, uint32_t *outNextShapeId, uint32_t *outSlot);
    /* The objects with the last `count` shapes that shapeTransition counted are complete. */
    void (*releaseShapes)(ChVmState *vm, uint32_t count);
    /* Gives the enumerable properties of a shape to `addProp`, in the order of JSON.stringify.
     * -1 when only `serializeValue` can write an object with this shape. */
    int32_t (*shapeDescribe)(ChVmState *vm, uint32_t shapeId, void *ctx, ChJsonAddPropFn addProp, uint8_t *outHasToJSON);
    /* 1 when an object with this shape has no property `toJSON`. */
    int32_t (*shapeLacksToJSON)(ChVmState *vm, uint32_t shapeId);
    /* The callbacks below can run script code and a GC. They return -1 after an exception, which
     * the host keeps. */
    int32_t (*getProperty)(ChVmState *vm, uint64_t objVal, uint32_t key, uint32_t keyKind, uint64_t *outVal);
    /* The value after the call of its method `toJSON`, or the value itself without that method. */
    int32_t (*applyToJSON)(ChVmState *vm, uint64_t val, uint32_t key, uint32_t keyKind, uint64_t *outVal);
    /* The JSON text of a value at nesting depth `depth`, or undefined for a value that JSON
     * leaves out. The caller has applied `toJSON`, and `vm->cTempRoots` has the objects around
     * the value. */
    int32_t (*serializeValue)(ChVmState *vm, uint64_t val, uint32_t depth, uint64_t *outText);
    /* The interpreter's JSON.stringify ended with an error after a callback that can run script
     * code. The host keeps the error, and the next call of the Swift function throws it. */
    void (*keepError)(ChVmState *vm, int32_t status, const char *message);
} ChJsonHostOps;

#define CH_JSON_OK              0
#define CH_JSON_ERR_SYNTAX      1
#define CH_JSON_ERR_DEPTH       2
#define CH_JSON_ERR_CIRCULAR    3
#define CH_JSON_ERR_OOM         4
#define CH_JSON_ERR_THROWN      5

int32_t ch_json_parse(
    ChVmState *vm,
    uint64_t inputStrVal,
    const ChJsonHostOps *host,
    uint64_t *outVal,
    char *errBuf,
    uint32_t errBufLen
);

int32_t ch_json_stringify(
    ChVmState *vm,
    uint64_t rootVal,
    const uint8_t *spaceBytes,
    uint32_t spaceLen,
    const ChJsonHostOps *host,
    uint64_t *outVal,
    char *errBuf,
    uint32_t errBufLen,
    uint32_t *outHostCalls   /* the number of callbacks that can run script code, or NULL */
);

void ch_json_cache_destroy(ChVmState *vm);
/* Forgets the JSON.stringify descriptors of dictionary shapes. The VM calls it before a
 * dictionary shape id is used again (JSVM.dropDictionaryShapeIdsFromCaches). */
void ch_json_drop_dict_descs(ChVmState *vm);

/* Fast ARM64 NEON UTF-8 -> UTF-16 code unit length (caches result in ChStringInlineCell.pad) */
uint32_t ch_string_utf16_len(uint8_t *cage, uint32_t strOff);

/* Connects the functions of an AOT module to single functions of a bundle. Entry i of the lists is for
 * entry i of ChAotModule.functions. */
// @ref LLP 0004#linked-aot -- native code that stays usable when an update changes other functions
typedef struct {
    const uint64_t *image;           /* the compiled functions with their tables and hashes, as a .chbc file */
    uint64_t imageSize;              /* in bytes */
    uint32_t sourceFunctionCount;    /* the number of functions of the bundle that was compiled */
    const uint32_t *sourceFunctions; /* the ids of the functions in that bundle */
    const uint32_t *hashRanks;       /* how many functions with a smaller id in that bundle have the same hash */
} ChAotLinkInfo;

/* Descriptor exported by every AOT-compiled C11 module */
typedef struct {
    uint32_t abiVersion;
    uint32_t numFunctions;
    uint64_t moduleHash;
    const ChAotFn *functions;
    const ChAotRegFn *regFunctions;
    const ChAotLinkInfo *link;       /* NULL when the ids of the functions are those of the bundle */
} ChAotModule;

/* Process-wide registry for statically linked AOT modules (zero-dlopen iOS / embedded AOT).
 * Emitted C11 static modules with CH_AOT_STATIC_REGISTER automatically register their
 * ChAotModule descriptor at process startup via __attribute__((constructor)). */
// @ref LLP 0004#static-aot-and-pgo -- ChamoisVM defines this function, so that only programs with AOT code contain the code for it
void chamois_register_static_aot_module(const ChAotModule *mod);
void chamois_static_aot_registry_add(const ChAotModule *mod);
void chamois_unregister_static_aot_module(const ChAotModule *mod);
const ChAotModule *chamois_find_static_aot_module(uint64_t moduleHash, uint32_t numFunctions);
uint32_t chamois_static_aot_module_count(void);
/* Writes up to `cap` registered modules to `out` and returns their number. */
uint32_t chamois_list_static_aot_modules(const ChAotModule **out, uint32_t cap);

/* C interpreter entry point (tail-call threaded on Clang arm64/x86_64, computed-goto fallback) */
int32_t chamois_dispatch_run(ChVmState *vm, ChCallFrame *entryFp, uint64_t *outRet);
/* Resume interpreter execution at an arbitrary frame and ip after Tier-2 JIT deoptimization,
 * stopping when control returns from (or unwinds past) stopFp. */
int32_t chamois_dispatch_resume(
    ChVmState *vm, ChCallFrame *stopFp, ChCallFrame *startFp,
    const uint32_t *startIp, uint64_t *outRet
);

/* Load-time superinstruction pass for the interpreter. It rewrites, in place, the interpreter's
 * private copy of one function's code (the ChFuncMeta.code buffer): for some adjacent instruction
 * pairs it replaces the opcode byte of the first instruction with an interpreter-only fused opcode
 * (value >= CH_OP_COUNT). Operand fields and the second instruction stay unchanged, so jump targets
 * and code layout are preserved. Canonical bytecode (BytecodeModule) and AOT input never contain
 * fused opcodes. Opcodes it does not know are left unchanged. doneAtom and valueAtom are the
 * module-local atom ids of `done` and `value` (UINT32_MAX when the module has none), for the
 * iterator-step superinstructions. */
void chamois_interp_classify_leaf(ChFuncMeta *fm);
int32_t chamois_cached_get(const ChVmState *vm, uint64_t obj, uint32_t atom, uint64_t *outVal);
int32_t chamois_cached_length(const ChVmState *vm, uint64_t obj, uint64_t *outVal);
void chamois_interp_fuse(uint32_t *code, uint32_t codeLen, uint32_t doneAtom, uint32_t valueAtom);

/* Collections.c: the storage of Maps, Sets, WeakMaps, and WeakSets. */
/* A new table that no VM owns, or NULL when there is no memory. */
ChCollTable *ch_coll_table_new(uint32_t kind);
ChCollTable *ch_coll_table_clone(const ChCollTable *src);
void ch_coll_table_free(ChCollTable *t);
/* Gives a new collection an id and an empty table, and puts it in the list of the next minor GC.
 * `owner` is the cage offset of its object. NULL when there is no memory or no id. */
ChCollTable *ch_coll_create(ChVmState *vm, uint32_t kind, uint32_t owner);
/* Puts a filled table in the directory under `id` (after a restore). The VM owns the table then.
 * Returns 0 when the id is not possible or not free. Call ch_coll_rebuild_free_ids after the last one. */
int ch_coll_install(ChVmState *vm, uint32_t id, ChCollTable *t);
/* Frees the id and the table of a dead collection. The table must not be in the young list. */
void ch_coll_release(ChVmState *vm, ChCollTable *t);
/* Makes the list of free ids again, in ascending order, and gives back memory of the directory. */
void ch_coll_rebuild_free_ids(ChVmState *vm);
void ch_coll_trim_pool(ChVmState *vm);
/* Frees all tables and the directory. */
void ch_coll_destroy_all(ChVmState *vm);
/* `new Map(items)` and `new Set(items)` (`kind` is the CH_NATIVE_FAST_* kind of the constructor at cage
 * offset ctorOff) without items, with an array, or with a collection of the same kind. Returns 0 when
 * Swift must do it. */
int ch_coll_construct(ChVmState *vm, uint32_t kind, uint32_t ctorOff, const uint64_t *args, uint32_t argc, uint64_t *outRet);
/* ES2025 Set.prototype.{union,intersection,difference,symmetricDifference,isSubsetOf,isSupersetOf,isDisjointFrom}
 * fast path for native Set receivers and pristine native Set arguments (subOp: 0..6). */
typedef enum {
    CH_SET_OP_UNION = 0,
    CH_SET_OP_INTERSECTION = 1,
    CH_SET_OP_DIFFERENCE = 2,
    CH_SET_OP_SYMMETRIC_DIFFERENCE = 3,
    CH_SET_OP_IS_SUBSET_OF = 4,
    CH_SET_OP_IS_SUPERSET_OF = 5,
    CH_SET_OP_IS_DISJOINT_FROM = 6
} ChSetFastOp;
int ch_coll_set_op_fast(ChVmState *vm, uint32_t subOp, uint64_t thisVal, const uint64_t *args, uint32_t argc, uint64_t *out);
/* `new Promise(executor)` for the constructor at cage offset ctorOff. `fp` is the frame of the caller.
 * CH_DISPATCH_FALLBACK = Swift must do it (the executor did not run). */
int32_t ch_promise_construct(ChVmState *vm, ChCallFrame *fp, uint32_t ctorOff, const uint64_t *args, uint32_t argc, uint64_t *outRet);
/* Adds the elements of the array at cage offset arrOff to a table, from the index `from` on: the
 * elements, or for a Map or WeakMap the [key, value] arrays. Returns the index of the first element that
 * needs Swift (a hole, a getter, a BigInt key, an entry that is no array), or the length of the array.
 * It runs no script code. */
uint32_t ch_coll_add_array(ChVmState *vm, ChCollTable *t, uint32_t arrOff, uint32_t from);
/* Copies the entries of a Map to a new Map, or of a Set to a new Set. */
int ch_coll_copy_entries(ChVmState *vm, ChCollTable *dst, const ChCollTable *src);
/* Dispatch.c: operations on collections and iterators that Collections.c and Swift use. None of them
 * runs script code or a GC. Swift calls syncToC() before them. */
/* Map.prototype.set, Set.prototype.add, ... on a table (a Set and a WeakSet have no value). Returns 0,
 * with nothing changed, for a BigInt key, a key that a weak collection cannot hold, and no memory. */
int ch_coll_add(ChVmState *vm, ChCollTable *t, uint64_t rawKey, uint64_t value);
/* Appends an entry with a key that is not in the table: normalized, with its hash. Returns 0, with
 * nothing changed, when there is no memory. */
int ch_coll_append(ChVmState *vm, ChCollTable *t, uint64_t key, uint32_t hash, int byAddress, uint64_t value);
/* Collections.c: the entries can move in each of these, except in ch_coll_clear, so a caller must not
 * use a position after them.
 * Removes the dead entries, and makes the hash index again. Returns 0, with nothing changed, when there
 * is no memory. */
int ch_coll_rebuild_index(const ChVmState *vm, ChCollTable *t);
/* Deletes the live entry at `pos`; `slot` is its index slot. */
void ch_coll_remove(ChVmState *vm, ChCollTable *t, uint32_t pos, uint32_t slot);
void ch_coll_remove_at(ChVmState *vm, ChCollTable *t, uint32_t pos);
/* Map.prototype.clear and Set.prototype.clear. */
void ch_coll_clear(ChCollTable *t);
/* Gives a table a block for `packed` order numbers, with 0 for each, or no block when both values are 0.
 * Returns 0, with nothing changed, when there is no memory. */
int ch_coll_set_orders(ChCollTable *t, uint32_t packed, uint64_t tail);
void ch_coll_forget_orders(ChCollTable *t);
/* ch_coll_seek for a table whose entries moved, for dead entries, and for the end of the table. */
uint32_t ch_coll_seek_general(ChCollTable *t, uint64_t order);
/* 1 when Map.prototype.set or Set.prototype.add of the main realm is the builtin. */
int ch_coll_adder_is_intrinsic(const ChVmState *vm, uint32_t isSet);
/* 1 when no script code runs in an iteration of the array, or of the Map or Set. */
int ch_array_iterates_intrinsically(const ChVmState *vm, uint32_t arrOff);
int ch_coll_iterates_intrinsically(const ChVmState *vm, uint64_t obj, uint32_t isSet);
/* For Swift builtins, both return a CH_DISPATCH_* status.
 * One step of the iterator iterAndNext[0] with the method iterAndNext[1]: *done, or the value. */
int32_t ch_iterator_step_value(ChVmState *vm, const uint64_t *iterAndNext, int32_t *done, uint64_t *outVal);
/* Appends the values of the iterable `items` to the new plain array `arr`; *out is the array, which
 * can be at a new offset. CH_DISPATCH_FALLBACK = nothing is done, and Swift must do it. */
int32_t ch_append_iterable(ChVmState *vm, uint64_t arr, uint64_t items, uint64_t *out);
/* 1 when the result object of a generator step ends the generator. It runs no getter. */
uint32_t ch_generator_result_is_done(ChVmState *vm, uint64_t res);
void chamois_interp_unfuse_copy(const uint32_t *src, uint32_t *dst, uint32_t codeLen);

/* ChFuncMeta.ctorInlineCap for the first `new` with the function at newTargetOff as new.target: the number of names
 * that the constructor and its parent classes write to `this`. */
uint32_t ch_ctor_first_inline_cap(ChVmState *vm, uint32_t newTargetOff);
/* Adds the names of the properties that the code of a constructor writes to `this` to names[0..<count] and returns the
 * new count, at most CH_CTOR_INLINE_MAX. */
uint32_t ch_ctor_scan_names(const uint32_t *code, uint32_t codeLen, const uint32_t *atomMap, ChCtorName *names, uint32_t count);

#if !defined(CH_AOT_MODULE)
/* The inline slots of a new object. `fm` is the function of new.target, the closure at newTargetOff. Code in AOT modules
 * reads ctorInlineCap itself and takes the general path when it is 0. */
static inline uint32_t ch_ctor_inline_cap(ChVmState *vm, const ChFuncMeta *fm, uint32_t newTargetOff) {
    const uint32_t cap = fm->ctorInlineCap;
    return __builtin_expect(cap != 0u, 1) ? cap : ch_ctor_first_inline_cap(vm, newTargetOff);
}
#endif

/* Opt-in runtime native JIT (ARM64 on macOS/Linux when CH_ENABLE_JIT=1; stubs elsewhere). */
void chamois_jit_init(ChVmState *vm);
void chamois_jit_destroy(ChVmState *vm);
void chamois_jit_reset(ChVmState *vm);
void chamois_jit_record_event(ChVmState *vm, uint32_t fnId, uint32_t eventKind);
int32_t chamois_jit_compile_fn(ChVmState *vm, uint32_t fnId);
int32_t chamois_jit_is_supported(void);

/* Runs chamois_interp_fuse when the interpreter first runs the function, not at load: most functions
 * of a large bundle never run. `code` is a ChFuncMeta.code buffer of codeLen + 1 words. This moves
 * word 0 to word codeLen and writes an interpreter-only opcode to word 0. That opcode puts word 0
 * back and fuses the code with the atom ids that follow the module's atom map (ChFuncMeta.atomMap
 * has atomMapCount + 2 entries: the last two are the doneAtom and valueAtom of chamois_interp_fuse). */
void chamois_interp_fuse_on_entry(uint32_t *code, uint32_t codeLen);

/* Shared 1-word sentinel bytecode pointer for functions that have not been prepared yet.
 * Executing pc 0 dispatches directly to L_x_fuse_entry, which invokes vm->ops.prepareFunc to
 * lazily verify, intern atoms, allocate ChPic4 ICs, and fuse code on first run. */
const uint32_t *chamois_interp_prep_stub_ptr(void);

/* Shared 1-word sentinel bytecode pointer (CH_OP_RET of reg 0) for degenerate zero-length functions. */
const uint32_t *chamois_interp_empty_code_ptr(void);

/* Fast 4-way unrolled non-cryptographic checksum for .chbc files (strict-aliasing clean). */
uint64_t chamois_chbc_checksum(const uint8_t *bytes, size_t len);

/* Encodes canonical uint32_t bytecode into the compact .chbc v4 byte stream.
 * Worst-case output is `wordCount * 5u + 1u` bytes. Returns encoded byte count, or 0 on overflow (when wordCount > 0). */
size_t chamois_chbc_encode_func(
    const uint32_t *words,
    uint32_t wordCount,
    uint8_t *outBuf,
    size_t outCap
);

/* Decodes a compact .chbc v4 byte stream into `expectedWords` canonical uint32_t instructions.
 * Returns 1 on exact match, 0 if truncated, malformed, or word count mismatch. */
int chamois_chbc_decode_func(
    const uint8_t *inBuf,
    size_t inBytes,
    uint32_t *outWords,
    uint32_t expectedWords
);

typedef enum {
    CH_CHBC_OK = 0,
    CH_CHBC_ERR_NOT_BYTECODE = 1,
    CH_CHBC_ERR_UNSUPPORTED_VERSION = 2,
    CH_CHBC_ERR_ISA_MISMATCH = 3,
    CH_CHBC_ERR_TRUNCATED = 4,
    CH_CHBC_ERR_CHECKSUM = 5,
    CH_CHBC_ERR_INVALID = 6
} ChChbcParseStatus;

typedef struct {
    uint64_t contentHash;
    uint32_t entryFunctionId;
    uint32_t functionCount;
    uint32_t stringCount;
    uint32_t atomCount;
    uint32_t doneLocalAtom;
    uint32_t valueLocalAtom;
    uint32_t totalCodeWords;
    uint32_t totalCodeBytes;
    uint32_t totalConsts;
    uint32_t utf8BlobSize;
    uint32_t funcOverflowCount;
    uint32_t uniqueNameCount;
    uint32_t debugBlobSize;
    uint32_t debugLocalsBlobSize;
    uint32_t litObjCount;
    uint32_t litArrCount;
    uint32_t litObjEntryCount;
    uint32_t litArrEntryCount;
    uint32_t litDoubleCount;
    uint32_t badVersion;
    uint8_t  isCompactCode;
    uint8_t  fnNameIdxIs32Bit;
    uint16_t pad;
    const uint8_t *funcTablePtr;
    const uint8_t *funcOverflowPtr;
    const uint8_t *uniqueNamesPtr;
    const uint8_t *fnNameIdxPtr;
    const uint32_t *codeSectionPtr;
    const uint8_t *compactCodeBytesPtr;
    const double *constSectionPtr;
    const uint8_t *stringTablePtr;
    const uint8_t *atomTablePtr;
    const uint8_t *utf8BlobPtr;
    const uint8_t *debugOffsetsPtr;
    const uint8_t *debugBlobPtr;
    const uint8_t *debugLocalsOffsetsPtr;
    const uint8_t *debugLocalsBlobPtr;
    const ChLitObjDesc *litObjsPtr;
    const ChLitArrDesc *litArrsPtr;
    const ChLitObjEntry *litObjEntriesPtr;
    const uint32_t *litArrEntriesPtr;
    const double *litDoublesPtr;
    const uint64_t *functionHashesPtr;
} ChChbcImage;

/* Parses and validates a .chbc v4/v3 mapped bytecode buffer in one C pass. */
ChChbcParseStatus chamois_chbc_parse_image(
    const uint8_t *base,
    size_t count,
    int verifyChecksum,
    ChChbcImage *out,
    char *errMsg,
    size_t errMsgCap
);

/* Interns an array of local module atom IDs from a mapped .chbc image directly in C.
 * Returns the number of newly interned atoms written into atomMap. */
uint32_t chamois_chbc_intern_atoms(
    ChAtomStore *atomStore,
    uint32_t *atomMap,
    const uint8_t *atomTablePtr,
    uint32_t atomCount,
    const uint8_t *utf8BlobPtr,
    uint32_t utf8BlobSize,
    const uint32_t *localAtoms,
    uint32_t localCount
);

/* Scans raw decoded bytecode for any un-interned IC local atoms (>64 overflow path) and interns them in C.
 * Returns the number of newly interned atoms written into atomMap. */
uint32_t chamois_chbc_intern_code_atoms(
    ChAtomStore *atomStore,
    uint32_t *atomMap,
    const uint8_t *atomTablePtr,
    uint32_t atomCount,
    const uint8_t *utf8BlobPtr,
    uint32_t utf8BlobSize,
    const uint32_t *rawCode,
    uint32_t codeLen
);

/* Single-pass C11 bytecode verifier + un-interned local atom scanner.
 * Returns 0 on valid bytecode, non-zero if malformed (caller can re-run Swift verifier for full error). */
int32_t chamois_verify_and_scan_atoms(
    const uint32_t *code,
    uint32_t codeLen,
    uint16_t numRegs,
    uint16_t numParams,
    uint32_t constCount,
    uint32_t stringCount,
    uint32_t atomCount,
    uint32_t functionCount,
    uint16_t numICs,
    uint32_t closureBase,
    uint32_t litObjCount,
    uint32_t litArrCount,
    const uint32_t *atomMap,
    uint32_t *missingAtoms,
    uint32_t missingCap,
    uint32_t *outMissingCount,
    uint8_t *outHasMoreMissing,
    uint8_t *outEndsWithTerm
);

/* Direct host -> JS call for embedders such as the JSI adapter. It runs the same steps as
 * JSVM.callLocked for a plain closure in the active realm, without the C -> Swift -> C round trip.
 * Returns CH_DISPATCH_FALLBACK, with no side effects, when the call needs the Swift path (fast path
 * disabled, fuel limit, non-closure or class-constructor callee, other realm, more arguments than
 * registers, depth limit, or stack overflow). Otherwise it returns the dispatch status: on
 * CH_DISPATCH_OK *outRet holds the result, and on CH_DISPATCH_THROW vm->exception holds the value. */
int32_t chamois_jsi_call_fast(ChVmState *vm, uint64_t callee, uint64_t thisVal, const uint64_t *args, uint32_t argc, uint64_t *outRet);

/* Drains queued closure microtasks from vm->microtasks directly in C without crossing into Swift.
 * Stops and returns CH_DISPATCH_OK when the queue is empty, maxTasks is reached, or the head job
 * requires Swift (non-closure callback, fuel limit, debugFlags, or hostCallFastEnabled == 0).
 * Returns CH_DISPATCH_FALLBACK with *outFallback populated if a popped closure needs callLocked. */
int32_t chamois_drain_c_microtasks(ChVmState *vm, int32_t maxTasks, int32_t *outExecuted, ChMicrotaskEntry *outFallback);

/* Callback call for a Swift builtin that calls one function many times (a sort comparator). The
 * caller is a native that the interpreter, AOT code, or JIT code called, and the VM state in C is
 * current: the builtin ran JSVM.syncToC() and changed nothing in the VM after that. The call runs
 * on a frame above vm->fp, as JSVM.callLocked does, and the arguments are in that frame's registers
 * before anything can allocate. Returns CH_DISPATCH_FALLBACK, with no side effects, when the call
 * needs JSVM.callLocked (no frame below, non-closure or class-constructor callee, other realm,
 * depth limit, or stack overflow). Otherwise it returns the dispatch status, as
 * chamois_jsi_call_fast does. After the call, Swift must run JSVM.syncFromC(). */
int32_t chamois_builtin_call_nested(ChVmState *vm, uint64_t callee, uint64_t thisVal, const uint64_t *args, uint32_t argc, uint64_t *outRet);

/* Compares two strings in WTF-8 by their UTF-16 code units, as `<` and the default order of
 * Array.prototype.sort do. Returns -1, 0, or 1. */
int32_t chamois_wtf8_compare(const uint8_t *a, size_t aLen, const uint8_t *b, size_t bLen);
/* The same for two string values. Returns 0 when one of them is not a string, else 1 with -1, 0, or
 * 1 in *order. Runs no script code and does not allocate. */
int32_t chamois_string_compare(const ChVmState *vm, uint64_t lhs, uint64_t rhs, int32_t *order);

/* Populate vm->aot* C fast-path helpers so AOT dylibs share Dispatch.c and AotHelpers.c fast paths. */
void chamois_init_aot_helpers(ChVmState *vm);
const ChAotHelpers *chamois_aot_helpers_table(void);

#if !defined(__swift__)
typedef struct {
    uint32_t objOff;
    uint32_t slotByteOff;
    uint32_t sv;
    uint32_t boxOff;
    uint64_t f64Val;
    uint8_t isBoxInPlace;
    uint8_t needWB;
    uint8_t pad[6];
} ChLeafWrite;

/* Shared table of out-of-line runtime helpers compiled once in CChamoisABI/AotHelpers.c
 * and invoked indirectly from generated AOT dylibs. Keeps every cold helper and generic
 * CALL/CONSTRUCT dispatcher out of emitted .dylibs while preserving caller-saved GPRs
 * across cold guards via CH_PRESERVE_MOST. */
struct ChAotHelpers {
    int (CH_PRESERVE_MOST *allocBoxedOwnedCold)(
        ChVmState *vm, uint8_t *cage, uint32_t containerOff,
        uint8_t containerFlags, uint32_t slotByteOff, uint64_t val);
    int (CH_PRESERVE_MOST *getGlobalCold)(
        const uint8_t *cage, uint32_t epoch, uint32_t globalOff,
        uint32_t globalLexOff, const ChPic4 *ic, uint64_t *outVal);
    int (CH_PRESERVE_MOST *setGlobalCold)(
        ChVmState *vm, uint32_t epoch, uint64_t val, const ChPic4 *ic);
    int (CH_PRESERVE_MOST *getPropCold)(
        const ChVmState *vm, const uint8_t *cage, uint32_t epoch,
        uint64_t objVal, const ChPic4 *ic, uint64_t *outVal, uint32_t *outAccFnId);
    int (CH_PRESERVE_MOST *megaObjMiss)(
        const ChVmState *vm, const ChFuncMeta *fm, uint64_t objVal,
        uint32_t atomId, ChPic4 *ic, uint64_t *outVal);
    int (CH_PRESERVE_MOST *setPropCold)(
        ChVmState *vm, uint32_t epoch, uint64_t objVal, uint64_t val,
        const ChPic4 *ic, uint32_t *outAccFnId);
    int (CH_PRESERVE_MOST *getMethodCold)(
        const ChVmState *vm, const uint8_t *cage, uint32_t epoch,
        uint64_t objVal, const ChPic4 *ic, uint64_t *outVal, uint32_t *outAccFnId);
    int (CH_PRESERVE_MOST *getElemCold)(
        const ChVmState *vm, const uint8_t *cage, uint64_t objVal,
        uint64_t keyVal, uint64_t *outVal);
    int (CH_PRESERVE_MOST *setElemCold)(
        ChVmState *vm, uint64_t objVal, uint64_t keyVal, uint64_t val);
    int (CH_PRESERVE_MOST *getLengthCold)(
        const ChVmState *vm, const uint8_t *cage, uint64_t objVal, uint64_t *outVal);
    int (CH_PRESERVE_MOST *collGetFast)(
        const ChVmState *vm, const uint8_t *cage, uint64_t callee,
        uint64_t thisVal, uint64_t keyArg, uint64_t *outRet);
    int (CH_PRESERVE_MOST *collHasFast)(
        const ChVmState *vm, const uint8_t *cage, uint64_t callee,
        uint64_t thisVal, uint64_t keyArg, uint64_t *outRet);
    int (CH_PRESERVE_MOST *collSetFast)(
        ChVmState *vm, const uint8_t *cage, uint64_t callee,
        uint64_t thisVal, uint64_t keyArg, uint64_t valArg, uint64_t *outRet);
    int (CH_PRESERVE_MOST *collAddFast)(
        ChVmState *vm, const uint8_t *cage, uint64_t callee,
        uint64_t thisVal, uint64_t keyArg, uint64_t *outRet);
    int (CH_PRESERVE_MOST *instanceofFast)(
        const ChVmState *vm, const uint8_t *cage, uint64_t lhs, uint64_t rhs);
    int (CH_PRESERVE_MOST *concatStrFast)(
        ChVmState *vm, uint64_t lhs, uint64_t rhs, uint64_t *outVal);
    int32_t (CH_PRESERVE_MOST *callGeneric)(
        ChVmState *vm, ChCallFrame *fp, uint32_t nregs,
        uint64_t callee, uint64_t thisVal, const uint64_t *args,
        uint32_t argc, uint64_t *outRet);
    int32_t (CH_PRESERVE_MOST *constructGeneric)(
        ChVmState *vm, ChCallFrame *fp, uint32_t nregs,
        uint64_t ctor, const uint64_t *args, uint32_t argc, uint64_t *outRet);
    int32_t (CH_PRESERVE_MOST *getPropSlow)(
        ChVmState *vm, ChCallFrame *fp, int hit, uint64_t objVal,
        uint32_t atomId, ChPic4 *ic, uint32_t accFn, uint64_t *outVal);
    int32_t (CH_PRESERVE_MOST *setPropSlow)(
        ChVmState *vm, ChCallFrame *fp, int hit, uint64_t objVal,
        uint32_t rawAtom, uint64_t val, ChPic4 *ic, uint32_t accFn);
    /* Outlined full PIC/elem helpers for cold one-shot entry scripts (zero I-cache/compile bloat) */
    int (CH_PRESERVE_MOST *getGlobalOl)(
        const ChVmState *vm, const uint8_t *cage, uint32_t epoch,
        uint32_t globalOff, uint32_t globalLexOff, const ChPic4 *ic, uint64_t *outVal);
    int (CH_PRESERVE_MOST *setGlobalOl)(
        ChVmState *vm, uint32_t epoch, uint64_t val, const ChPic4 *ic);
    int (CH_PRESERVE_MOST *getPropMegaOl)(
        const ChVmState *vm, const ChFuncMeta *fm, const uint8_t *cage,
        uint32_t epoch, uint64_t objVal, uint32_t atomId, ChPic4 *ic,
        uint64_t *outVal, uint32_t *outAccFnId);
    int (CH_PRESERVE_MOST *setPropOl)(
        ChVmState *vm, uint32_t epoch, uint64_t objVal, uint64_t val,
        const ChPic4 *ic, uint32_t *outAccFnId);
    int (CH_PRESERVE_MOST *getElemOl)(
        const ChVmState *vm, const uint8_t *cage, uint64_t objVal,
        uint64_t keyVal, uint64_t *outVal);
    int (CH_PRESERVE_MOST *setElemOl)(
        ChVmState *vm, uint64_t objVal, uint64_t keyVal, uint64_t val);
    int (CH_PRESERVE_MOST *arrayIndexOf)(
        ChVmState *vm, uint64_t thisVal, uint64_t search, uint64_t *outVal);
    int (CH_PRESERVE_MOST *arrayIncludes)(
        ChVmState *vm, uint64_t thisVal, uint64_t search, uint64_t *outVal);
    int (CH_PRESERVE_MOST *regExpTest)(
        ChVmState *vm, uint64_t thisVal, uint64_t arg0, uint64_t *outVal);
    int (CH_PRESERVE_MOST *regExpExec)(
        ChVmState *vm, uint64_t thisVal, uint64_t arg0, int discardResult, uint64_t *outVal);
    int (CH_PRESERVE_MOST *strReplace)(
        ChVmState *vm, uint64_t thisVal, uint64_t arg0, uint64_t arg1, int discardResult, uint64_t *outVal);
    void (CH_PRESERVE_MOST *initRegFrame)(
        ChVmState *vm, ChCallFrame *fp, uint64_t *fregs, uint32_t nregs,
        uint32_t fnId, uint32_t clOff, uint64_t thisVal);
    uint32_t (CH_PRESERVE_MOST *formatNumber)(double d, uint8_t *out);
    int (CH_PRESERVE_MOST *getPropMegaCold)(
        const ChVmState *vm, const ChFuncMeta *fm, const uint8_t *cage,
        uint32_t epoch, uint64_t objVal, uint32_t atomId, ChPic4 *ic,
        uint64_t *outVal, uint32_t *outAccFnId);
    int (CH_PRESERVE_MOST *getMethodMegaCold)(
        const ChVmState *vm, const ChFuncMeta *fm, const uint8_t *cage,
        uint32_t epoch, uint64_t objVal, uint32_t atomId, ChPic4 *ic,
        uint64_t *outVal, uint32_t *outAccFnId);
    int (CH_PRESERVE_MOST *lookupCtorInitWrapperCold)(
        const ChVmState *vm, const uint8_t *cage, uint32_t epoch,
        uint32_t protoOff, uint32_t wFnId, const ChFuncMeta *wfm,
        uint32_t initIc, uint32_t applyIc,
        uint32_t *outInitClOff, uint32_t *outInitFnId);
    int (CH_PRESERVE_MOST *verifyShapeView)(
        ChVmState *vm, const ChFuncMeta *fm, ChPic4 *ics, uint32_t epoch,
        uint32_t siteKey, uint32_t objOff, uint32_t shapeId, uint32_t inlineCap,
        const uint64_t *icSlotsPacked, uint32_t count);
    int (CH_PRESERVE_MOST *arrayJoin)(
        ChVmState *vm, uint64_t thisVal, const uint64_t *args, uint32_t argc, uint64_t *outVal);
    /* Not preserve_most: it only makes tail calls, and the caller has no live value in a register. */
    int32_t (*callMethod)(
        ChVmState *vm, ChCallFrame *fp, uint64_t thisVal, uint32_t atomId, ChPic4 *ic,
        const uint64_t *args, uint32_t shape, uint64_t *outRet);
    int (CH_PRESERVE_MOST *iterStep)(
        ChVmState *vm, uint64_t helper, uint64_t iterVal, uint64_t next, uint64_t *outVal);
    uint64_t (CH_PRESERVE_MOST *leafGetPropCold)(
        const ChVmState *vm, const uint8_t *cage, uint32_t epoch,
        uint32_t off, uint32_t sh, const ChPic4 *ic);
    uint64_t (CH_PRESERVE_MOST *leafGetMethodCold)(
        const ChVmState *vm, const uint8_t *cage, uint32_t epoch,
        uint64_t objVal, const ChPic4 *ic);
    uint64_t (CH_PRESERVE_MOST *forOfNext)(ChVmState *vm, uint64_t iterVal, uint64_t how);
    int32_t (CH_PRESERVE_MOST *getLengthSlow)(
        ChVmState *vm, ChCallFrame *fp, int hit, uint64_t objVal, uint64_t *outVal);
    /* Call trees (CallTrees.c). */
    struct ChTree *(*treeEnter)(ChVmState *vm, const struct ChTreeSpec *spec, uint32_t fnId, uint32_t *globals);
    int (CH_PRESERVE_MOST *treeClass)(
        ChVmState *vm, struct ChTree *tree, const struct ChTreeSpec *spec, uint32_t classIdx, uint32_t sv);
    int (CH_PRESERVE_MOST *treeFillsHole)(const ChVmState *vm, uint32_t arrayOff);
    int32_t (*treeExit)(ChVmState *vm, ChCallFrame *fp, struct ChTree *tree, uint32_t exit, const uint64_t *values);
};

/* `shape` of callMethod: the number of arguments, the number of registers of the caller, and a flag
 * for a site that already did the fuel accounting. */
#define CH_AOT_CALL_COUNTED         0x80000000u
#define CH_AOT_CALL_SHAPE(argc, nregs) ((uint32_t)(argc) | ((uint32_t)(nregs) << 8))
#endif

#if !defined(CH_AOT_MODULE)
/* A call of the native function at `fnOff` from compiled code, by CH_NATIVE_FAST_* kind (AotCalls.h). */
typedef int32_t (*ChAotNativeFn)(ChVmState *vm, ChCallFrame *fp, uint32_t fnOff, uint64_t thisVal, const uint64_t *args, uint32_t argc, uint64_t *out);
extern const ChAotNativeFn chamois_aot_native_table[256];
int chamois_coll_size(const ChVmState *vm, uint32_t getterId, uint64_t recv, uint64_t *out);
/* The dense function id of the closure at `*clOff` for a call from native code, also when the function
 * did not run before or is in the cold tier, or UINT32_MAX when Swift must do the call (class
 * constructors, functions of a different realm, code that is not valid). A GC updates `*clOff` and
 * `*thisVal`. The caller sets vm->fp to its own frame. */
uint32_t chamois_aot_prepare_callee(ChVmState *vm, uint32_t *clOff, uint64_t *thisVal);
int32_t chamois_aot_call_closure(ChVmState *vm, ChCallFrame *fp, uint32_t nregs, uint32_t clOff, uint64_t thisVal, const uint64_t *args, uint32_t argc, uint64_t *outRet);
uint32_t chamois_ecma_number_to_ascii(double d, uint8_t *out);
/* `new ctor(...args)` for the interpreter, AOT code, and JIT code: constructor functions, and Promise, Map, Set, and Array in C. */
CH_PRESERVE_MOST_HIDDEN int32_t chamois_construct_value(ChVmState *vm, ChCallFrame *fp, uint32_t nregs, uint64_t ctor, const uint64_t *args, uint32_t argc, uint64_t *outRet);
CH_PRESERVE_MOST_HIDDEN int chamois_iter_step(ChVmState *vm, uint64_t helper, uint64_t iterVal, uint64_t next, uint64_t *outVal);
CH_PRESERVE_MOST_HIDDEN uint64_t chamois_for_of_next(ChVmState *vm, uint64_t iterVal, uint64_t how);
CH_PRESERVE_MOST_HIDDEN int chamois_array_join_ascii(ChVmState *vm, uint64_t thisVal, const uint64_t *args, uint32_t argc, uint64_t *out);
int32_t chamois_aot_call_getter(ChVmState *vm, ChCallFrame *fp, uint64_t getter, uint64_t recv, uint64_t *outVal);
#endif

/* -------------------------------------------------------------------------
 * Out-of-Line preserve_most Slow-Path Wrappers
 *
 * Forwarding indirect vm->ops.* callbacks through static noinline preserve_most
 * trampolines keeps caller-saved GPRs (x9..x15 on arm64) live across cold
 * guards in hot AOT loops and interpreter handlers while preserving standard
 * C ABI compatibility for Swift @convention(c) callbacks.
 * ------------------------------------------------------------------------- */

static CH_NOINLINE CH_COLD CH_UNUSED CH_PRESERVE_MOST int32_t ch_slow_write_barrier(ChVmState *vm, uint32_t objOff, uint32_t sv) {
    return vm->ops.writeBarrier(vm, objOff, sv);
}
static CH_NOINLINE CH_COLD CH_UNUSED CH_PRESERVE_MOST int32_t ch_slow_load_str(ChVmState *vm, uint32_t strIdx, uint64_t *outVal) {
    return vm->ops.loadStr(vm, strIdx, outVal);
}
static CH_NOINLINE CH_COLD CH_UNUSED CH_PRESERVE_MOST int32_t ch_slow_add(ChVmState *vm, uint64_t lhs, uint64_t rhs, uint64_t *outVal) {
    return vm->ops.add(vm, lhs, rhs, outVal);
}
static CH_NOINLINE CH_COLD CH_UNUSED CH_PRESERVE_MOST int32_t ch_slow_to_number(ChVmState *vm, uint64_t val, double *outNum) {
    return vm->ops.toNumber(vm, val, outNum);
}
static CH_NOINLINE CH_COLD CH_UNUSED CH_PRESERVE_MOST int32_t ch_slow_abstract_eq(ChVmState *vm, uint64_t lhs, uint64_t rhs) {
    return vm->ops.abstractEq(vm, lhs, rhs);
}
static CH_NOINLINE CH_COLD CH_UNUSED CH_PRESERVE_MOST int32_t ch_slow_compare_lt(ChVmState *vm, uint64_t lhs, uint64_t rhs) {
    return vm->ops.compareLt(vm, lhs, rhs);
}
static CH_NOINLINE CH_COLD CH_UNUSED CH_PRESERVE_MOST int32_t ch_slow_compare_le(ChVmState *vm, uint64_t lhs, uint64_t rhs) {
    return vm->ops.compareLe(vm, lhs, rhs);
}
static CH_NOINLINE CH_COLD CH_UNUSED CH_PRESERVE_MOST int32_t ch_slow_new_object(ChVmState *vm, uint32_t inlineCap, uint64_t *outVal) {
    return vm->ops.newObject(vm, inlineCap, outVal);
}
static CH_NOINLINE CH_COLD CH_UNUSED CH_PRESERVE_MOST int32_t ch_slow_new_array(ChVmState *vm, uint32_t len, uint32_t elemKind, uint64_t *outVal) {
    return vm->ops.newArray(vm, len, elemKind, outVal);
}
static int ch_new_large_obj_buf(ChVmState *vm, const ChFuncMeta *fm, uint32_t tplIdx, uint64_t *outVal);
static CH_NOINLINE CH_COLD CH_UNUSED CH_PRESERVE_MOST int32_t ch_slow_new_obj_buf(ChVmState *vm, uint32_t tplIdx, uint64_t *outVal) {
    if (vm->fp != NULL && ch_new_large_obj_buf(vm, &vm->funcs[vm->fp->fnId], tplIdx, outVal)) return CH_DISPATCH_OK;
    return vm->ops.newObjBuf(vm, tplIdx, outVal);
}
static CH_NOINLINE CH_COLD CH_UNUSED CH_PRESERVE_MOST int32_t ch_slow_new_arr_buf(ChVmState *vm, uint32_t tplIdx, uint64_t *outVal) {
    return vm->ops.newArrBuf(vm, tplIdx, outVal);
}
static CH_NOINLINE CH_COLD CH_UNUSED CH_PRESERVE_MOST int32_t ch_slow_get_prop(ChVmState *vm, uint64_t obj, uint32_t atomId, ChPic4 *ic, uint64_t *outVal) {
    return vm->aotGetPropSlow ? vm->aotGetPropSlow(vm, vm->fp, obj, atomId, ic, outVal) : vm->ops.getProp(vm, obj, atomId, ic, outVal);
}
static CH_NOINLINE CH_COLD CH_UNUSED CH_PRESERVE_MOST int32_t ch_slow_get_proto_prop(ChVmState *vm, uint64_t receiver, uint32_t protoOff, uint32_t localAtomId, uint64_t *outVal) {
    return vm->ops.getProtoProp(vm, receiver, protoOff, localAtomId, outVal);
}
static CH_NOINLINE CH_COLD CH_UNUSED CH_PRESERVE_MOST int32_t ch_slow_set_prop(ChVmState *vm, uint64_t obj, uint32_t atomId, uint64_t val, ChPic4 *ic) {
    return vm->aotSetPropSlow ? vm->aotSetPropSlow(vm, vm->fp, obj, atomId, val, ic) : vm->ops.setProp(vm, obj, atomId, val, ic);
}
static CH_NOINLINE CH_COLD CH_UNUSED CH_PRESERVE_MOST int32_t ch_slow_get_elem(ChVmState *vm, uint64_t obj, uint64_t key, uint64_t *outVal) {
    return vm->aotGetElemSlow ? vm->aotGetElemSlow(vm, vm->fp, obj, key, outVal) : vm->ops.getElem(vm, obj, key, outVal);
}
static CH_NOINLINE CH_COLD CH_UNUSED CH_PRESERVE_MOST int32_t ch_slow_set_elem(ChVmState *vm, uint64_t obj, uint64_t key, uint64_t val) {
    return vm->aotSetElemSlow ? vm->aotSetElemSlow(vm, vm->fp, obj, key, val) : vm->ops.setElem(vm, obj, key, val);
}
static CH_NOINLINE CH_COLD CH_UNUSED CH_PRESERVE_MOST int32_t ch_slow_array_push(ChVmState *vm, uint64_t arr, uint64_t val) {
    return vm->ops.arrayPush(vm, arr, val);
}
static CH_NOINLINE CH_COLD CH_UNUSED CH_PRESERVE_MOST int32_t ch_slow_new_closure(ChVmState *vm, uint32_t fnId, uint64_t *outVal) {
    return vm->ops.newClosure(vm, fnId, outVal);
}
static CH_NOINLINE CH_COLD CH_UNUSED CH_PRESERVE_MOST int32_t ch_slow_new_cell(ChVmState *vm, uint64_t initVal, uint64_t *outVal) {
    return vm->ops.newCell(vm, initVal, outVal);
}
static CH_NOINLINE CH_COLD CH_UNUSED CH_PRESERVE_MOST int32_t ch_slow_box_double(ChVmState *vm, double num, uint32_t *outSv) {
    return vm->ops.boxDouble(vm, num, outSv);
}
static CH_NOINLINE CH_COLD CH_UNUSED CH_PRESERVE_MOST int32_t ch_slow_get_global(ChVmState *vm, uint32_t atomId, ChPic4 *ic, uint64_t *outVal) {
    return vm->ops.getGlobal(vm, atomId, ic, outVal);
}
static CH_NOINLINE CH_COLD CH_UNUSED CH_PRESERVE_MOST int32_t ch_slow_set_global(ChVmState *vm, uint32_t atomId, uint64_t val, ChPic4 *ic) {
    return vm->ops.setGlobal(vm, atomId, val, ic);
}
static CH_NOINLINE CH_UNUSED CH_PRESERVE_MOST int32_t ch_slow_call_native(ChVmState *vm, uint64_t callee, uint64_t thisVal, const uint64_t *args, uint32_t argc, uint64_t *outRet) {
    return vm->aotCallNative ? vm->aotCallNative(vm, vm->fp, callee, thisVal, args, argc, outRet) : vm->ops.callNative(vm, callee, thisVal, args, argc, outRet);
}
static CH_NOINLINE CH_UNUSED CH_PRESERVE_MOST int32_t ch_slow_call_native_id(ChVmState *vm, uint32_t nativeFnId, uint64_t thisVal, const uint64_t *args, uint32_t argc, uint64_t *outRet) {
    return vm->ops.callNativeId(vm, nativeFnId, thisVal, args, argc, outRet);
}
static CH_NOINLINE CH_UNUSED CH_PRESERVE_MOST int32_t ch_slow_construct(ChVmState *vm, uint64_t callee, const uint64_t *args, uint32_t argc, uint64_t *outRet) {
    return vm->aotConstruct ? vm->aotConstruct(vm, vm->fp, callee, args, argc, outRet) : vm->ops.construct(vm, callee, args, argc, outRet);
}
static CH_NOINLINE CH_COLD CH_UNUSED CH_PRESERVE_MOST int32_t ch_slow_instance_of(ChVmState *vm, uint64_t lhs, uint64_t rhs) {
    return vm->ops.instanceOf(vm, lhs, rhs);
}
static CH_NOINLINE CH_COLD CH_UNUSED CH_PRESERVE_MOST int32_t ch_slow_set_proto(ChVmState *vm, uint64_t obj, uint64_t proto) {
    return vm->ops.setProto(vm, obj, proto);
}
static CH_NOINLINE CH_COLD CH_UNUSED CH_PRESERVE_MOST int32_t ch_slow_new_arguments(ChVmState *vm, ChCallFrame *fp, uint32_t restStart, uint64_t *outVal) {
    return vm->aotNewArguments ? vm->aotNewArguments(vm, fp, restStart, outVal) : vm->ops.newArguments(vm, fp, restStart, outVal);
}
static CH_NOINLINE CH_UNUSED CH_PRESERVE_MOST int32_t ch_slow_dispatch_interpreted(ChVmState *vm, ChCallFrame *entryFp, uint64_t *outRet) {
    return vm->ops.dispatchInterpreted(vm, entryFp, outRet);
}
static CH_NOINLINE CH_COLD CH_UNUSED CH_PRESERVE_MOST int32_t ch_slow_binary_op(ChVmState *vm, uint32_t op, uint64_t lhs, uint64_t rhs, uint64_t *outVal) {
    return vm->ops.binaryOp(vm, op, lhs, rhs, outVal);
}
static CH_NOINLINE CH_COLD CH_UNUSED CH_PRESERVE_MOST int32_t ch_slow_box_this(ChVmState *vm, uint64_t val, uint64_t *outVal) {
    return vm->ops.boxThis(vm, val, outVal);
}

/* -------------------------------------------------------------------------
 * Inline NaN-box & SmallValue Helpers (strict-aliasing clean via memcpy)
 * ------------------------------------------------------------------------- */

static inline uint64_t ch_f64_to_u64(double d) {
    if (__builtin_expect(isnan(d), 0)) {
        return CH_CANONICAL_NAN_BITS;
    }
    uint64_t bits;
    memcpy(&bits, &d, sizeof(bits));
    return bits;
}

static inline uint64_t ch_f64_to_u64_nonan(double d) {
    uint64_t bits;
    memcpy(&bits, &d, sizeof(bits));
    return bits;
}

static inline double ch_u64_to_f64(uint64_t bits) {
    double d;
    memcpy(&d, &bits, sizeof(d));
    return d;
}

static inline int ch_is_number(uint64_t v) {
    return v < CH_FIRST_TAG_BITS;
}

/* Allocation-free ToNumber for Number, Boolean, Null, and Undefined primitives. */
static inline int ch_try_prim_to_number(uint64_t v, double *out) {
    if (ch_is_number(v)) { *out = ch_u64_to_f64(v); return 1; }
    if (v == CH_ETAG_FALSE || v == CH_ETAG_NULL) { *out = 0.0; return 1; }
    if (v == CH_ETAG_TRUE) { *out = 1.0; return 1; }
    if (v == CH_ETAG_UNDEFINED) { *out = NAN; return 1; }
    return 0;
}

static inline int ch_is_object(uint64_t v) {
    return (v & CH_PTAG_MASK) == CH_PTAG_OBJECT;
}

static inline int ch_is_string(uint64_t v) {
    return (v & CH_PTAG_MASK) == CH_PTAG_STRING;
}

static inline int ch_is_closure(uint64_t v) {
    return (v & CH_PTAG_MASK) == CH_PTAG_CLOSURE;
}

static inline int ch_is_cell(uint64_t v) {
    return (v & CH_PTAG_MASK) == CH_PTAG_CELL;
}

static inline int ch_may_be_bigint(uint64_t v) {
    return ch_is_cell(v) || ch_is_object(v) || ch_is_closure(v);
}

/* ToNumeric(v): the old value of a postfix update (see CH_UPDATE_KEEP_OLD). */
static CH_NOINLINE CH_COLD CH_UNUSED CH_PRESERVE_MOST int32_t ch_slow_to_numeric(ChVmState *vm, uint64_t v, uint64_t *outVal) {
    double n = 0.0;
    if (!ch_try_prim_to_number(v, &n)) {
        if (ch_may_be_bigint(v)) return vm->ops.binaryOp(vm, CH_OP_MOVE, v, CH_ETAG_UNDEFINED, outVal);
        const int32_t st = vm->ops.toNumber(vm, v, &n);
        if (st != CH_DISPATCH_OK) return st;
    }
    *outVal = ch_f64_to_u64(n);
    return CH_DISPATCH_OK;
}

static inline uint32_t ch_as_ptr(uint64_t v) {
    return (uint32_t)v;
}

CH_HOT_INLINE uint64_t ch_unpack_sv(const uint8_t *cage, uint32_t sv) {
    uint32_t tag = sv & CH_STAG_MASK;
    if (__builtin_expect(tag == CH_STAG_SMI, 1)) {
        int32_t smi = ((int32_t)sv) >> 3;
        return ch_f64_to_u64_nonan((double)smi);
    }
    switch (tag) {
        case CH_STAG_OBJECT:
            return CH_PTAG_OBJECT | (uint64_t)(sv & ~7u);
        case CH_STAG_STRING:
            return CH_PTAG_STRING | (uint64_t)(sv & ~7u);
        case CH_STAG_BOXED_DOUBLE: {
            /* All CH_CELL_BOXED_DOUBLE writes canonicalize NaN on store (LLP 0001). */
            uint32_t off = sv & ~7u;
            uint64_t bits;
            memcpy(&bits, cage + off + 8u, sizeof(bits));
            return bits;
        }
        case CH_STAG_CLOSURE:
            return CH_PTAG_CLOSURE | (uint64_t)(sv & ~7u);
        case CH_STAG_CELL:
            return CH_PTAG_CELL | (uint64_t)(sv & ~7u);
        case CH_STAG_HOST_CAP:
            return CH_ETAG_HOST_CAP | (uint64_t)(sv >> 3);
        default: {
            uint32_t imm = sv >> 3;
            switch (imm) {
                case 0: return CH_ETAG_EMPTY;
                case 1: return CH_ETAG_UNDEFINED;
                case 2: return CH_ETAG_NULL;
                case 3: return CH_ETAG_FALSE;
                case 4: return CH_ETAG_TRUE;
                default: return CH_ETAG_UNDEFINED;
            }
        }
    }
}

/* The SmallValue of a value that is not a number, in less code than ch_aot_pack_nonnum_noalloc. Objects are the most
 * frequent kind and have a branch of their own. For the others, the tags of the pointers (string, closure, object, cell)
 * are the four largest values. The tags of the constants (empty, undefined, null, false) have adjacent numbers, and `true`
 * is `false` with bit 0. */
// @ref LLP 0001#nan-boxing-and-smallvalue -- depends on the order of CH_PTAG_*, CH_ETAG_*, CH_STAG_*, and CH_SV_*
static inline uint32_t ch_pack_nonnum_sv(uint64_t v) {
    if (__builtin_expect((v & CH_PTAG_MASK) == CH_PTAG_OBJECT, 1)) return (uint32_t)v | CH_STAG_OBJECT;
    if (__builtin_expect(v >= CH_PTAG_STRING, 1)) {
        const uint32_t tags = CH_STAG_STRING | (CH_STAG_CLOSURE << 4) | (CH_STAG_OBJECT << 8) | (CH_STAG_CELL << 12);
        return (uint32_t)v | ((tags >> ((uint32_t)(v >> 46) & 12u)) & CH_STAG_MASK);
    }
    if (__builtin_expect(v < CH_ETAG_HOST_CAP, 1)) {
        return (((uint32_t)((v - CH_ETAG_EMPTY) >> 47) + ((uint32_t)v & 1u)) << 3) | CH_STAG_IMMEDIATE;
    }
    return ((uint32_t)v << 3) | CH_STAG_HOST_CAP;
}

/* Non-allocating SmallValue pack (zero vm->nurseryPtr mutation); returns 0 on non-SMI double. */
static inline int ch_try_pack_sv_noalloc(uint64_t v, uint32_t *outSv) {
    if (v < CH_FIRST_TAG_BITS) {
        double d = ch_u64_to_f64(v);
#if defined(__aarch64__) && defined(__ARM_FEATURE_JCVT)
        int32_t i;
        uint32_t exact;
        __asm__("fjcvtzs %w0, %d2\n\tcset %w1, eq" : "=r"(i), "=r"(exact) : "w"(d) : "cc");
        if (__builtin_expect(exact != 0u && ((uint32_t)i + 268435456u) < 536870912u, 1)) {
            *outSv = ((uint32_t)i << 3) | CH_STAG_SMI;
            return 1;
        }
#else
        if (v == 0) {
            *outSv = CH_STAG_SMI;
            return 1;
        }
        if (__builtin_expect(d >= -268435456.0 && d <= 268435455.0, 1)) {
            int32_t i = (int32_t)d;
            if (__builtin_expect((double)i == d && v != UINT64_C(0x8000000000000000), 1)) {
                *outSv = ((uint32_t)i << 3) | CH_STAG_SMI;
                return 1;
            }
        }
#endif
        return 0;
    }
    uint64_t ptag = v & CH_PTAG_MASK;
    if (ptag == CH_PTAG_OBJECT)  { *outSv = ((uint32_t)v) | CH_STAG_OBJECT;  return 1; }
    if (ptag == CH_PTAG_STRING)  { *outSv = ((uint32_t)v) | CH_STAG_STRING;  return 1; }
    if (ptag == CH_PTAG_CLOSURE) { *outSv = ((uint32_t)v) | CH_STAG_CLOSURE; return 1; }
    if (ptag == CH_PTAG_CELL)    { *outSv = ((uint32_t)v) | CH_STAG_CELL;    return 1; }
    if ((v & CH_ETAG_MASK) == CH_ETAG_HOST_CAP) {
        *outSv = (((uint32_t)v) << 3) | CH_STAG_HOST_CAP;
        return 1;
    }
    if (v == CH_ETAG_UNDEFINED) { *outSv = CH_SV_UNDEFINED; return 1; }
    if (v == CH_ETAG_NULL)      { *outSv = CH_SV_NULL;      return 1; }
    if (v == CH_ETAG_FALSE)     { *outSv = CH_SV_FALSE;     return 1; }
    if (v == CH_ETAG_TRUE)      { *outSv = CH_SV_TRUE;      return 1; }
    *outSv = CH_SV_EMPTY;
    return 1;
}

/* Packs vals[0 ..< n] (n <= 8) into the SmallValue slots at `slots` without allocation. Returns 0,
 * with nothing written, when a value needs a heap double. One call for Swift callers that fill
 * several slots (JSVM.makeBoundFunction). */
static inline int ch_try_store_svs_noalloc(uint8_t *slots, const uint64_t *vals, uint32_t n) {
    uint32_t tmp[8];
    if (n > 8u) return 0;
    for (uint32_t i = 0; i < n; i++) {
        if (!ch_try_pack_sv_noalloc(vals[i], &tmp[i])) return 0;
    }
    memcpy(slots, tmp, (size_t)n * 4u);
    return 1;
}

/* Fast pack without GC safepoint; returns 1 on success, 0 if boxed double needs slow path. */
CH_HOT_INLINE int ch_try_pack_sv_fast(ChVmState *vm, uint64_t v, uint32_t *outSv) {
    if (v < CH_FIRST_TAG_BITS) {
        if (v == 0) {
            *outSv = CH_STAG_SMI;
            return 1;
        }
        double d = ch_u64_to_f64(v);
#if defined(__aarch64__) && defined(__ARM_FEATURE_JCVT)
        int32_t i;
        uint32_t exact;
        __asm__("fjcvtzs %w0, %d2\n\tcset %w1, eq" : "=r"(i), "=r"(exact) : "w"(d) : "cc");
        if (__builtin_expect(exact != 0u && ((uint32_t)i + 268435456u) < 536870912u, 1)) {
            *outSv = ((uint32_t)i << 3) | CH_STAG_SMI;
            return 1;
        }
#else
        if (__builtin_expect(d >= -268435456.0 && d <= 268435455.0, 1)) {
            int32_t i = (int32_t)d;
            if (__builtin_expect((double)i == d && v != UINT64_C(0x8000000000000000), 1)) {
                *outSv = ((uint32_t)i << 3) | CH_STAG_SMI;
                return 1;
            }
        }
#endif
        uint32_t off = vm->nurseryPtr;
        uint32_t next = off + 16u;
        if (next <= vm->nurseryEnd) {
            vm->nurseryPtr = next;
            ChCellHeader hdr = { CH_CELL_BOXED_DOUBLE, vm->allocFlags, 0, 0 };
            memcpy(vm->cageBase + off, &hdr, sizeof(hdr));
            memcpy(vm->cageBase + off + 8u, &v, sizeof(v));
            *outSv = off | CH_STAG_BOXED_DOUBLE;
            return 1;
        }
        return 0;
    }
    uint64_t ptag = v & CH_PTAG_MASK;
    if (ptag == CH_PTAG_OBJECT)  { *outSv = ((uint32_t)v) | CH_STAG_OBJECT;  return 1; }
    if (ptag == CH_PTAG_STRING)  { *outSv = ((uint32_t)v) | CH_STAG_STRING;  return 1; }
    if (ptag == CH_PTAG_CLOSURE) { *outSv = ((uint32_t)v) | CH_STAG_CLOSURE; return 1; }
    if (ptag == CH_PTAG_CELL)    { *outSv = ((uint32_t)v) | CH_STAG_CELL;    return 1; }
    if ((v & CH_ETAG_MASK) == CH_ETAG_HOST_CAP) {
        *outSv = (((uint32_t)v) << 3) | CH_STAG_HOST_CAP;
        return 1;
    }
    if (v == CH_ETAG_UNDEFINED) { *outSv = CH_SV_UNDEFINED; return 1; }
    if (v == CH_ETAG_NULL)      { *outSv = CH_SV_NULL;      return 1; }
    if (v == CH_ETAG_FALSE)     { *outSv = CH_SV_FALSE;     return 1; }
    if (v == CH_ETAG_TRUE)      { *outSv = CH_SV_TRUE;      return 1; }
    *outSv = CH_SV_EMPTY;
    return 1;
}

static inline int ch_is_non_smi_double(uint64_t v) {
    if (v >= CH_FIRST_TAG_BITS || v == 0) return 0;
    double d = ch_u64_to_f64(v);
    if (d >= -268435456.0 && d <= 268435455.0) {
        int32_t i = (int32_t)d;
        if ((double)i == d && v != UINT64_C(0x8000000000000000)) return 0;
    }
    return 1;
}

static inline int ch_sv_is_ptr(uint32_t sv) {
    return ((0x37u >> (sv & CH_STAG_MASK)) & 1u) != 0;
}

/* True iff `sv` is a non-null heap pointer below `barrierLimit`.
 * Equals `ch_sv_is_nursery_ptr` when idle (barrierLimit == nurseryEnd), and matches every non-null
 * heap pointer (nursery + old gen) while incremental marking is active (barrierLimit == 0xFFFFFFF8u). */
static inline int ch_sv_is_barrier_ptr(uint32_t barrierLimit, uint32_t sv) {
    return (uint32_t)(sv - 8u) < (uint32_t)(barrierLimit - 8u) && ch_sv_is_ptr(sv);
}

/* True iff `sv` is a non-null heap pointer residing in the nursery (< nurseryEnd).
 * Because nurseryEnd is 8-byte aligned and every live cell offset is >= 8,
 * (off != 0 && off < nurseryEnd) is equivalent to ((uint32_t)(sv - 8u) < (uint32_t)(nurseryEnd - 8u)). */
static inline int ch_sv_is_nursery_ptr(uint32_t nurseryEnd, uint32_t sv) {
    return (uint32_t)(sv - 8u) < (uint32_t)(nurseryEnd - 8u) && ch_sv_is_ptr(sv);
}

// @ref LLP 0002#write-barriers-and-array-expandos -- Record old->nursery (and during incremental mark, old->old) pointer stores
CH_HOT_INLINE void ch_record_write_barrier(
    ChVmState *vm, uint32_t objOff, uint8_t flags, uint32_t sv
) {
    if (__builtin_expect(vm->remCount < vm->remCap && vm->remBuf != NULL, 1)) {
        vm->cageBase[objOff + 1u] = (uint8_t)(flags | CH_FLAG_REMEMBERED);
        vm->remBuf[vm->remCount++] = objOff;
    } else {
        ch_slow_write_barrier(vm, objOff, sv);
    }
}

/* The write barrier of a ChCollTable: call it after each store of a key or a value at entry `pos`. It
 * records the entry for the next minor GC when it can point into the nursery. */
// @ref LLP 0002#collections-in-minor-gcs -- a store without this call leaves a stale pointer in the table
CH_HOT_INLINE void ch_coll_note_store(ChVmState *vm, ChCollTable *t, uint32_t pos, uint64_t key, uint64_t val) {
    const uint32_t limit = vm->barrierLimit;
    if (!((val >= CH_FIRST_PTR_BITS && (uint32_t)val < limit) || (key >= CH_FIRST_PTR_BITS && (uint32_t)key < limit))) return;
    if (t->youngFrom - 1u <= pos) return; /* 0 - 1 is above each position */
    t->youngFrom = pos + 1u;
    if (t->inYoungList == 0u) {
        t->inYoungList = 1u;
        t->nextYoung = vm->collYoungHead;
        vm->collYoungHead = t;
    }
}

/* A walk over the live entries of a Map or Set, while script code can change it:
 *
 *   ch_coll_open_walk(t);
 *   for (uint64_t order = 0; (pos = ch_coll_seek(t, order)) < t->count;) {
 *       order = ch_coll_order(t, pos + 1);  ... entries[pos] ...
 *   }
 *   ch_coll_close_walk(t);
 *
 * An iterator opens a walk when it is made and closes it when it is done. An iterator that nobody uses
 * to the end leaves its walk open: the table then keeps the order numbers for it. */
// @ref LLP 0002#deleted-entries-of-maps-and-sets -- a walk that is not counted reads wrong entries after a compaction
CH_HOT_INLINE void ch_coll_open_walk(ChCollTable *t) {
    if (t->openWalks == 0u && t->orders != NULL) ch_coll_forget_orders(t);
    if (t->openWalks != UINT32_MAX) t->openWalks++;
}

CH_HOT_INLINE void ch_coll_close_walk(ChCollTable *t) {
    if (t->openWalks != 0u && t->openWalks != UINT32_MAX) t->openWalks--;
}

/* The order number of the entry at `pos`, or of the next new entry when `pos` is t->count. */
CH_HOT_INLINE uint64_t ch_coll_order(const ChCollTable *t, uint32_t pos) {
    const ChCollOrders *o = t->orders;
    if (__builtin_expect(o == NULL, 1)) return pos;
    return pos < o->packed ? o->numbers[pos] : o->tail + (pos - o->packed);
}

/* The position of the first live entry with an order number >= `order`, or t->count. */
CH_HOT_INLINE uint32_t ch_coll_seek(ChCollTable *t, uint64_t order) {
    if (__builtin_expect(t->orders == NULL && order < t->count && t->entries[order].alive != 0u, 1)) return (uint32_t)order;
    return ch_coll_seek_general(t, order);
}

CH_HOT_INLINE void ch_check_write_barrier(ChVmState *vm, uint32_t objOff, uint32_t sv) {
    if (__builtin_expect(objOff < vm->nurseryEnd, 1)) return;
    if (__builtin_expect(!ch_sv_is_barrier_ptr(vm->barrierLimit, sv), 1)) return;
    ChCellHeader hdr;
    memcpy(&hdr, vm->cageBase + objOff, sizeof(hdr));
    if (__builtin_expect((hdr.flags & (CH_FLAG_OLD_GEN | CH_FLAG_REMEMBERED)) == CH_FLAG_OLD_GEN, 0)) {
        ch_record_write_barrier(vm, objOff, hdr.flags, sv);
    }
}

static inline int ch_inline_truthy_cage(const uint8_t *cage, uint64_t v) {
    if (v < CH_FIRST_TAG_BITS) {
        double d = ch_u64_to_f64(v);
        return d != 0.0 && !isnan(d);
    }
    if ((v - CH_PTAG_CLOSURE) < (CH_PTAG_CELL - CH_PTAG_CLOSURE)) {
        return 1;
    }
    if (v == CH_ETAG_FALSE || v == CH_ETAG_NULL || v == CH_ETAG_UNDEFINED || v == CH_ETAG_EMPTY) {
        return 0;
    }
    if (v == CH_ETAG_TRUE) {
        return 1;
    }
    if (ch_is_string(v)) {
        ChCellHeader hdr;
        memcpy(&hdr, cage + ch_as_ptr(v), sizeof(hdr));
        return hdr.extra != 0;
    }
    if (ch_is_cell(v)) {
        uint32_t off = ch_as_ptr(v);
        if (off != 0) {
            ChCellHeader hdr;
            memcpy(&hdr, cage + off, sizeof(hdr));
            if (hdr.kind == CH_CELL_BIGINT) return hdr.extra != 0;
        }
    }
    return 1;
}

static inline int ch_inline_truthy(ChVmState *vm, uint64_t v) {
    return ch_inline_truthy_cage(vm->cageBase, v);
}

/* Compact always-inline truthiness check for AOT branches: handles numbers, objects,
 * closures, booleans, null, and undefined inline without reloading vm->cageBase,
 * falling back to ch_inline_truthy_cage only for strings and BigInt cells. */
static inline __attribute__((always_inline)) int ch_aot_truthy_cage(const uint8_t *cage, uint64_t v) {
    if (v < CH_FIRST_TAG_BITS) {
        double d = ch_u64_to_f64(v);
        return d != 0.0 && !isnan(d);
    }
    if ((v - CH_PTAG_CLOSURE) < (CH_PTAG_CELL - CH_PTAG_CLOSURE)) {
        return 1;
    }
    if (v == CH_ETAG_FALSE || v == CH_ETAG_NULL || v == CH_ETAG_UNDEFINED || v == CH_ETAG_EMPTY) {
        return 0;
    }
    if (v == CH_ETAG_TRUE) {
        return 1;
    }
    return ch_inline_truthy_cage(cage, v);
}

static inline __attribute__((always_inline)) uint64_t ch_box_arith_result(double d) {
#if defined(__aarch64__)
    return ch_f64_to_u64_nonan(d);
#else
    return ch_f64_to_u64(d);
#endif
}

static inline int32_t ch_f64_to_i32(double d) {
#if !defined(__swift__) && defined(__ARM_FEATURE_JCVT)
    return __jcvt(d);
#else
    if (__builtin_expect(d >= -2147483648.0 && d <= 2147483647.0, 1)) {
        return (int32_t)d;
    }
    if (!isfinite(d) || d == 0.0) return 0;
    double t = trunc(d);
    double m = fmod(t, 4294967296.0);
    if (m < 0.0) m += 4294967296.0;
    uint32_t u = (uint32_t)m;
    return (int32_t)u;
#endif
}

static inline uint32_t ch_f64_to_u32(double d) {
    return (uint32_t)ch_f64_to_i32(d);
}

static inline uint8_t ch_f64_to_u8_clamped(double d) {
    double c = (d > 0.0) ? ((d >= 255.0) ? 255.0 : rint(d)) : 0.0;
    return (uint8_t)c;
}

/* Element `idx` of the typed array data at `base`. Returns 0 for the kinds with BigInts, which need an allocation. */
static inline __attribute__((always_inline)) int ch_typed_array_load(uint16_t taKind, const uint8_t *base, uint32_t idx, uint64_t *outVal) {
    double d;
    switch (taKind) {
    case CH_TA_UINT8:
    case CH_TA_UINT8_CLAMPED: d = (double)base[idx]; break;
    case CH_TA_INT8: d = (double)(int8_t)base[idx]; break;
    case CH_TA_INT16: { int16_t v; memcpy(&v, base + (size_t)idx * 2u, 2); d = (double)v; break; }
    case CH_TA_UINT16: { uint16_t v; memcpy(&v, base + (size_t)idx * 2u, 2); d = (double)v; break; }
    case CH_TA_INT32: { int32_t v; memcpy(&v, base + (size_t)idx * 4u, 4); d = (double)v; break; }
    case CH_TA_UINT32: { uint32_t v; memcpy(&v, base + (size_t)idx * 4u, 4); d = (double)v; break; }
    case CH_TA_FLOAT32: {
        float f;
        memcpy(&f, base + (size_t)idx * 4u, 4);
        *outVal = ch_f64_to_u64((double)f);
        return 1;
    }
    case CH_TA_FLOAT64:
        memcpy(&d, base + (size_t)idx * 8u, 8);
        *outVal = ch_f64_to_u64(d);
        return 1;
    default: return 0;
    }
    *outVal = ch_f64_to_u64_nonan(d);
    return 1;
}

/* Writes the number `d` to element `idx` of the typed array data at `base`. Returns 0 for the kinds with BigInts. */
static inline __attribute__((always_inline)) int ch_typed_array_store(uint16_t taKind, uint8_t *base, uint32_t idx, double d) {
    switch (taKind) {
    case CH_TA_UINT8:
    case CH_TA_INT8: base[idx] = (uint8_t)ch_f64_to_i32(d); return 1;
    case CH_TA_UINT8_CLAMPED: base[idx] = ch_f64_to_u8_clamped(d); return 1;
    case CH_TA_INT16:
    case CH_TA_UINT16: { const uint16_t v = (uint16_t)ch_f64_to_i32(d); memcpy(base + (size_t)idx * 2u, &v, 2); return 1; }
    case CH_TA_INT32:
    case CH_TA_UINT32: { const uint32_t v = ch_f64_to_u32(d); memcpy(base + (size_t)idx * 4u, &v, 4); return 1; }
    case CH_TA_FLOAT32: { const float f = (float)d; memcpy(base + (size_t)idx * 4u, &f, 4); return 1; }
    case CH_TA_FLOAT64: memcpy(base + (size_t)idx * 8u, &d, 8); return 1;
    default: return 0;
    }
}

static inline uint32_t ch_closure_fn_id(const uint8_t *cage, uint64_t val) {
    uint32_t off = ch_as_ptr(val);
    ChCellHeader hdr;
    memcpy(&hdr, cage + off, sizeof(hdr));
    return hdr.extra;
}

static inline int ch_is_native_fast_kind(const uint8_t *cage, uint64_t val, uint16_t fastKind) {
    if (!ch_is_object(val)) return 0;
    uint32_t off = ch_as_ptr(val);
    if (off == 0) return 0;
    ChCellHeader hdr;
    memcpy(&hdr, cage + off, sizeof(hdr));
    return hdr.kind == CH_CELL_NATIVE_FN && (hdr.flags & CH_FLAG_JSI_HOST_FN) == 0 && hdr.aux == fastKind;
}

static inline double ch_js_math_round(double x) {
    if (!isfinite(x) || x == 0.0) return x;
    if (x < 0.0 && x >= -0.5) return -0.0;
    if (x > 0.0 && x < 0.5) return 0.0;
    double f = floor(x);
    return (x - f >= 0.5) ? (f + 1.0) : f;
}

/* Math.min and Math.max of two numbers. The results of FMIN and FMAX are those of JavaScript, also for -0. A NaN
 * can have the bits of the operand, so callers use ch_f64_to_u64. */
static inline double ch_js_math_min2(double a, double b) {
#if defined(__aarch64__) && defined(__ARM_NEON) && !defined(__swift__)
    return vget_lane_f64(vmin_f64(vdup_n_f64(a), vdup_n_f64(b)), 0);
#else
    if (isnan(a) || isnan(b)) return NAN;
    if (a < b) return a;
    if (b < a) return b;
    return signbit(a) ? a : b;
#endif
}

static inline double ch_js_math_max2(double a, double b) {
#if defined(__aarch64__) && defined(__ARM_NEON) && !defined(__swift__)
    return vget_lane_f64(vmax_f64(vdup_n_f64(a), vdup_n_f64(b)), 0);
#else
    if (isnan(a) || isnan(b)) return NAN;
    if (a > b) return a;
    if (b > a) return b;
    return signbit(a) ? b : a;
#endif
}

/* Number::exponentiate. Squares and square roots are common and have exact rounding this way (the `pow` of
 * the C library can be one unit in the last place off). */
static inline double ch_js_math_pow(double base, double exp) {
    if (exp == 2.0) return base * base;
    if (exp == 0.5 && base > 0.0) return sqrt(base);
    if (isnan(exp)) return NAN;
    if (exp == 0.0) return 1.0;
    if (isnan(base)) return NAN;
    if (fabs(base) == 1.0 && isinf(exp)) return NAN;
    return pow(base, exp);
}

static inline double ch_js_math_imul(double a, double b) {
    return (double)(int32_t)((uint32_t)ch_f64_to_i32(a) * (uint32_t)ch_f64_to_i32(b));
}

static inline double ch_js_math_clz32(double x) {
    uint32_t u = ch_f64_to_u32(x);
    if (u == 0u) return 32.0;
    return (double)__builtin_clz(u);
}

/* Fast inline SmallValue -> double helper (29-bit SMI in 2 cycles, boxed double fallback). */
static inline int ch_sv_to_f64_fast(const uint8_t *cage, uint32_t sv, double *out) {
    uint32_t tag = sv & CH_STAG_MASK;
    if (__builtin_expect(tag == CH_STAG_SMI, 1)) {
        *out = (double)((int32_t)sv >> 3);
        return 1;
    }
    if (tag == CH_STAG_BOXED_DOUBLE) {
        uint32_t off = sv & ~7u;
        memcpy(out, cage + off + sizeof(ChCellHeader), sizeof(double));
        return 1;
    }
    return 0;
}

/* Resolves a possibly-unmaterialized closure fnId to its dense vm->funcs index if already
 * materialized, without writing or invoking Swift. Returns UINT32_MAX if still unmaterialized. */
static inline uint32_t ch_resolve_dense_fn_id(const ChVmState *vm, uint32_t fnId) {
    if (__builtin_expect((fnId & CH_UNMAT_FN_BIT) == 0u, 1)) {
        return fnId < vm->numFuncs ? fnId : UINT32_MAX;
    }
    const uint32_t mappedIdx = fnId & ~CH_UNMAT_FN_BIT;
    if (__builtin_expect(mappedIdx < vm->mappedSlotCount && vm->mappedFuncSlots != NULL, 1)) {
        const uint32_t slot = vm->mappedFuncSlots[mappedIdx];
        if (slot != 0u) return slot - 1u;
    }
    return UINT32_MAX;
}

/* The function id for a closure that `NEW_CLOSURE` with operand `bx` makes in the function `curFnId`: the
 * dense id when the function has one, as in ch_new_closure_fast. */
static inline uint32_t ch_aot_closure_target(const ChVmState *vm, uint32_t curFnId, uint32_t bx) {
    const uint32_t fnId = vm->funcs[curFnId].closureBase + bx;
    const uint32_t dense = ch_resolve_dense_fn_id(vm, fnId);
    return dense != UINT32_MAX ? dense : fnId;
}

static inline int ch_mapped_closure_info(const ChVmState *vm, uint32_t localId, uint16_t *outNuv, uint8_t *outFlags) {
    const uint8_t *p = vm->mappedFuncTable + (size_t)localId * 16u;
    uint32_t w0;
    memcpy(&w0, p, 4);
    if (__builtin_expect((w0 & 0x80000000u) == 0u, 1)) {
        uint32_t w3;
        memcpy(&w3, p + 12, 4);
        *outNuv = (uint16_t)((w3 >> 24) & 0x3Fu);
        *outFlags = (uint8_t)((w0 >> 24) & 0x7Fu);
        return 1;
    }
    const uint32_t ovIdx = w0 & 0x7FFFFFFFu;
    if (__builtin_expect(vm->mappedFuncOverflow == NULL || ovIdx >= vm->mappedFuncOverflowCount, 0)) return 0;
    const uint8_t *lp = vm->mappedFuncOverflow + (size_t)ovIdx * 48u;
    memcpy(outNuv, lp + 42u, sizeof(uint16_t));
    *outFlags = lp[46u];
    return 1;
}

#if !defined(CH_AOT_MODULE)
int ch_prop_holder_may_have(const ChVmState *vm, uint32_t holder, uint32_t atom);

/* Whether an own property of a Swift object can hide the property of a cache entry. `holder` has the own properties.
 * Only the accessor entries of Swift objects keep the atom of the name (`aux`). */
// @ref LLP 0003#property-holders -- the shape of a Swift object says nothing about its own properties
static inline int ch_host_own_prop_hides(const ChVmState *vm, uint32_t holder, uint32_t kind, uint32_t aux) {
    if (kind != CH_PIC_FAST_ACCESSOR && kind != CH_PIC_PROTO_ACCESSOR) return 1;
    return aux == 0u || ch_prop_holder_may_have(vm, holder, aux);
}

/* Out-of-line polymorphic / host-object / overflow PIC fallback helpers.
 * Compiled into Dispatch.c and AotHelpers.c; AOT modules invoke them via vm->aotHelpers. */
static CH_NOINLINE CH_UNUSED CH_PRESERVE_MOST int ch_pic_get_prop_poly(const ChVmState *vm, const uint8_t *cage, uint32_t epoch, uint64_t objVal, const ChPic4 *ic, uint64_t *outVal, uint32_t *outAccFnId) {
    if (__builtin_expect(!ch_is_object(objVal), 0)) return 0;
    uint32_t off = ch_as_ptr(objVal);
    if (__builtin_expect(off == 0u, 0)) return 0;
    ChCellHeader hdr;
    memcpy(&hdr, cage + off, sizeof(hdr));
    if (hdr.kind == CH_CELL_OBJECT) {
        uint32_t shapeId = hdr.extra;
        for (int i = 0; i < 4; i++) {
            uint32_t ke = ic->entries[i].kindEpoch;
            uint32_t kind = ke & 0xffu;
            if (kind == CH_PIC_EMPTY) break;
            if (ic->entries[i].shapeId == shapeId && (ke >> 8) == epoch) {
                uint32_t slot = ic->entries[i].slot;
                if (kind == CH_PIC_OWN_INLINE) {
                    uint32_t sv;
                    memcpy(&sv, cage + off + sizeof(ChObjectCell) + (size_t)slot * 4u, 4);
                    *outVal = ch_unpack_sv(cage, sv);
                    return 1;
                } else if (kind == CH_PIC_OWN_OVERFLOW) {
                    uint32_t ovfOff;
                    memcpy(&ovfOff, cage + off + offsetof(ChObjectCell, overflow), 4);
                    if (ovfOff != 0) {
                        uint32_t sv;
                        memcpy(&sv, cage + ovfOff + sizeof(ChSmallValueArrayCell) + (size_t)slot * 4u, 4);
                        *outVal = ch_unpack_sv(cage, sv);
                        return 1;
                    }
                } else if (kind == CH_PIC_PROTO_METHOD) {
                    uint32_t protoOff = ic->entries[i].aux;
                    uint32_t objProto;
                    memcpy(&objProto, cage + off + offsetof(ChObjectCell, proto), 4);
                    if (protoOff != 0 && objProto == protoOff) {
                        *outVal = CH_PTAG_CLOSURE | (uint64_t)slot;
                        return 1;
                    }
                } else if (kind == CH_PIC_PROTO_INLINE) {
                    uint32_t protoOff = ic->entries[i].aux;
                    uint32_t objProto;
                    memcpy(&objProto, cage + off + offsetof(ChObjectCell, proto), 4);
                    if (protoOff != 0 && objProto == protoOff) {
                        uint32_t sv;
                        memcpy(&sv, cage + protoOff + sizeof(ChObjectCell) + (size_t)slot * 4u, 4);
                        *outVal = ch_unpack_sv(cage, sv);
                        return 1;
                    }
                } else if (kind == CH_PIC_PROTO_DEEP_INLINE) {
                    uint32_t protoOff = ic->entries[i].aux;
                    uint32_t objProto;
                    memcpy(&objProto, cage + off + offsetof(ChObjectCell, proto), 4);
                    if (protoOff != 0 && objProto == protoOff) {
                        uint32_t hops = slot >> 16;
                        uint32_t hSlot = slot & 0xffffu;
                        uint32_t holder = protoOff;
                        while (hops > 0 && holder != 0) {
                            memcpy(&holder, cage + holder + offsetof(ChObjectCell, proto), 4);
                            hops--;
                        }
                        if (holder != 0) {
                            uint32_t sv;
                            memcpy(&sv, cage + holder + sizeof(ChObjectCell) + (size_t)hSlot * 4u, 4);
                            *outVal = ch_unpack_sv(cage, sv);
                            return 1;
                        }
                    }
                } else if (kind == CH_PIC_PROTO_OVERFLOW) {
                    uint32_t protoOff = ic->entries[i].aux;
                    uint32_t objProto;
                    memcpy(&objProto, cage + off + offsetof(ChObjectCell, proto), 4);
                    if (protoOff != 0 && objProto == protoOff) {
                        uint32_t hops = slot >> 16;
                        uint32_t ovfIdx = slot & 0xffffu;
                        uint32_t holder = protoOff;
                        while (hops > 0 && holder != 0) {
                            memcpy(&holder, cage + holder + offsetof(ChObjectCell, proto), 4);
                            hops--;
                        }
                        if (holder != 0) {
                            uint32_t ovfOff;
                            memcpy(&ovfOff, cage + holder + offsetof(ChObjectCell, overflow), 4);
                            if (ovfOff != 0) {
                                uint32_t ovfLen;
                                memcpy(&ovfLen, cage + ovfOff + offsetof(ChSmallValueArrayCell, len), 4);
                                if (ovfIdx < ovfLen) {
                                    uint32_t sv;
                                    memcpy(&sv, cage + ovfOff + sizeof(ChSmallValueArrayCell) + (size_t)ovfIdx * 4u, 4);
                                    *outVal = ch_unpack_sv(cage, sv);
                                    return 1;
                                }
                            }
                        }
                    }
                } else if (kind == CH_PIC_PROTO_ACCESSOR) {
                    uint32_t protoGuard = ic->entries[i].aux;
                    uint32_t objProto;
                    memcpy(&objProto, cage + off + offsetof(ChObjectCell, proto), 4);
                    if (protoGuard != 0 && objProto == protoGuard) {
                        *outAccFnId = slot;
                        return 2;
                    }
                } else if (kind == CH_PIC_OWN_ACCESSOR) {
                    uint32_t accSv = CH_SV_EMPTY;
                    if (slot < hdr.aux) {
                        memcpy(&accSv, cage + off + sizeof(ChObjectCell) + (size_t)slot * 4u, 4);
                    } else {
                        uint32_t ovfOff;
                        memcpy(&ovfOff, cage + off + offsetof(ChObjectCell, overflow), 4);
                        if (ovfOff != 0) {
                            memcpy(&accSv, cage + ovfOff + sizeof(ChSmallValueArrayCell) + (size_t)(slot - hdr.aux) * 4u, 4);
                        }
                    }
                    if ((accSv & CH_STAG_MASK) == CH_STAG_OBJECT && (accSv & ~7u) != 0) {
                        ChAccessorCell acc;
                        memcpy(&acc, cage + (accSv & ~7u), sizeof(acc));
                        if (acc.header.kind == CH_CELL_ACCESSOR) {
                            if ((acc.header.aux & CH_ACC_AUX_JS_GETTER) != 0) {
                                *outVal = ch_unpack_sv(cage, acc.getterFnId);
                                return 3;
                            }
                            if (acc.getterFnId == CH_NO_ACCESSOR_FN) {
                                *outVal = CH_ETAG_UNDEFINED;
                                return 1;
                            }
                            *outAccFnId = acc.getterFnId;
                            return 2;
                        }
                    }
                } else if (kind == CH_PIC_PROTO_SLOT_ACCESSOR) {
                    uint32_t protoOff = ic->entries[i].aux;
                    uint32_t objProto;
                    memcpy(&objProto, cage + off + offsetof(ChObjectCell, proto), 4);
                    if (protoOff != 0 && objProto == protoOff) {
                        uint32_t accSv;
                        memcpy(&accSv, cage + protoOff + sizeof(ChObjectCell) + (size_t)slot * 4u, 4);
                        if ((accSv & CH_STAG_MASK) == CH_STAG_OBJECT && (accSv & ~7u) != 0) {
                            ChAccessorCell acc;
                            memcpy(&acc, cage + (accSv & ~7u), sizeof(acc));
                            if (acc.header.kind == CH_CELL_ACCESSOR) {
                                if ((acc.header.aux & CH_ACC_AUX_JS_GETTER) != 0) {
                                    *outVal = ch_unpack_sv(cage, acc.getterFnId);
                                    return 3;
                                }
                                if (acc.getterFnId == CH_NO_ACCESSOR_FN) {
                                    *outVal = CH_ETAG_UNDEFINED;
                                    return 1;
                                }
                                *outAccFnId = acc.getterFnId;
                                return 2;
                            }
                        }
                    }
                } else if (kind == CH_PIC_PROTO_ABSENT) {
                    uint32_t protoOff = ic->entries[i].aux;
                    uint32_t objProto;
                    memcpy(&objProto, cage + off + offsetof(ChObjectCell, proto), 4);
                    if (protoOff != 0 && objProto == protoOff) {
                        ChObjectCell po;
                        memcpy(&po, cage + protoOff, sizeof(po));
                        if (po.header.kind == CH_CELL_OBJECT && po.header.extra == slot) {
                            *outVal = CH_ETAG_UNDEFINED;
                            return 1;
                        }
                    }
                }
            }
        }
        return 0;
    }
    if (hdr.kind == CH_CELL_HOST_OBJECT) {
        ChHostObjectCell ho;
        memcpy(&ho, cage + off, sizeof(ho));
        uint32_t shapeId = hdr.extra;
        for (int i = 0; i < 4; i++) {
            uint32_t ke = ic->entries[i].kindEpoch;
            uint32_t kind = ke & 0xffu;
            if (kind == CH_PIC_EMPTY) break;
            if (ic->entries[i].shapeId == shapeId && (ke >> 8) == epoch) {
                uint32_t slot = ic->entries[i].slot;
                if (ho.expando != 0 && ch_host_own_prop_hides(vm, ho.expando, kind, ic->entries[i].aux)) return 0;
                if (kind == CH_PIC_FAST_ACCESSOR) {
                    if (ho.hostId < vm->hostPtrCount && slot < vm->fastGetterCount) {
                        void *swiftObj = vm->hostPtrs[ho.hostId];
                        if (swiftObj != NULL) {
                            *outVal = vm->fastGetters[slot](swiftObj);
                            return 1;
                        }
                    }
                } else if (kind == CH_PIC_PROTO_METHOD) {
                    uint32_t protoOff = ic->entries[i].aux;
                    uint32_t objProto;
                    memcpy(&objProto, cage + off + offsetof(ChObjectCell, proto), 4);
                    if (protoOff != 0 && objProto == protoOff) {
                        *outVal = CH_PTAG_CLOSURE | (uint64_t)slot;
                        return 1;
                    }
                } else if (kind == CH_PIC_PROTO_INLINE) {
                    uint32_t protoOff = ic->entries[i].aux;
                    if (protoOff != 0) {
                        uint32_t sv;
                        memcpy(&sv, cage + protoOff + sizeof(ChObjectCell) + (size_t)slot * 4u, 4);
                        *outVal = ch_unpack_sv(cage, sv);
                        return 1;
                    }
                } else if (kind == CH_PIC_PROTO_ACCESSOR) {
                    *outAccFnId = slot;
                    return 2;
                }
            }
        }
    }
    if (hdr.kind == CH_CELL_DATA_VIEW && (hdr.flags & CH_FLAG_TA_HAS_PROPS) == 0 && vm->dataViewProto != 0) {
        ChObjectCell dvp;
        memcpy(&dvp, cage + vm->dataViewProto, sizeof(dvp));
        if (dvp.header.kind == CH_CELL_OBJECT) {
            const uint32_t dvShape = dvp.header.extra;
            for (int i = 0; i < 4; i++) {
                const uint32_t ke = ic->entries[i].kindEpoch;
                const uint32_t kind = ke & 0xffu;
                if (kind == CH_PIC_EMPTY) break;
                if ((ke >> 8) != epoch || ic->entries[i].shapeId != dvShape || ic->entries[i].aux != vm->dataViewProto) continue;
                if (kind == CH_PIC_DATAVIEW_BYTE_LEN || kind == CH_PIC_DATAVIEW_BYTE_OFF) {
                    ChDataViewCell dv;
                    memcpy(&dv, cage + off, sizeof(dv));
                    if (dv.buffer != 0 && (dv.header.flags & CH_FLAG_VIEW_AUTO_LEN) == 0) {
                        ChCellHeader abHdr;
                        memcpy(&abHdr, cage + dv.buffer, sizeof(abHdr));
                        if ((abHdr.flags & CH_FLAG_DETACHED) == 0 &&
                            (uint64_t)dv.byteOffset + (uint64_t)dv.header.extra <= (uint64_t)abHdr.extra) {
                            *outVal = ch_f64_to_u64_nonan((double)(kind == CH_PIC_DATAVIEW_BYTE_LEN ? dv.header.extra : dv.byteOffset));
                            return 1;
                        }
                    }
                    return 0;
                }
            }
        }
    }
    return 0;
}

static CH_NOINLINE CH_UNUSED CH_PRESERVE_MOST int ch_pic_set_prop_poly(ChVmState *vm, uint32_t epoch, uint64_t objVal, uint64_t val, const ChPic4 *ic, uint32_t *outAccFnId) {
    uint32_t off = ch_as_ptr(objVal);
    uint8_t *cage = vm->cageBase;
    ChCellHeader hdr;
    memcpy(&hdr, cage + off, sizeof(hdr));
    if (hdr.kind == CH_CELL_OBJECT) {
        if (hdr.flags & (CH_FLAG_FROZEN | CH_FLAG_PROTO_HOLDER)) return 0;
        uint32_t shapeId = hdr.extra;
        for (int i = 0; i < 4; i++) {
            uint32_t ke = ic->entries[i].kindEpoch;
            uint32_t kind = ke & 0xffu;
            if (kind == CH_PIC_EMPTY) break;
            if (ic->entries[i].shapeId == shapeId && (ke >> 8) == epoch) {
                uint32_t slot = ic->entries[i].slot;
                if (kind == CH_PIC_OWN_INLINE) {
                    uint32_t sv;
                    if (!ch_try_pack_sv_fast(vm, val, &sv)) return 0;
                    memcpy(cage + off + sizeof(ChObjectCell) + (size_t)slot * 4u, &sv, 4);
                    if (__builtin_expect((hdr.flags & (CH_FLAG_OLD_GEN | CH_FLAG_REMEMBERED)) == CH_FLAG_OLD_GEN && ch_sv_is_barrier_ptr(vm->barrierLimit, sv), 0)) {
                        ch_record_write_barrier(vm, off, hdr.flags, sv);
                    }
                    return 1;
                } else if (kind == CH_PIC_OWN_OVERFLOW) {
                    uint32_t ovfOff;
                    memcpy(&ovfOff, cage + off + offsetof(ChObjectCell, overflow), 4);
                    if (ovfOff != 0) {
                        uint32_t sv;
                        if (!ch_try_pack_sv_fast(vm, val, &sv)) return 0;
                        memcpy(cage + ovfOff + sizeof(ChSmallValueArrayCell) + (size_t)slot * 4u, &sv, 4);
                        ch_check_write_barrier(vm, ovfOff, sv);
                        return 1;
                    }
                } else if (kind == CH_PIC_ADD_INLINE || kind == CH_PIC_ADD_INLINE_PROTO) {
                    uint32_t newShape = ic->entries[i].aux;
                    if (kind == CH_PIC_ADD_INLINE_PROTO) {
                        uint32_t objProto;
                        memcpy(&objProto, cage + off + offsetof(ChObjectCell, proto), 4);
                        if (objProto != newShape) continue;
                        newShape = CH_PIC_ADD_PROTO_SHAPE(slot);
                        slot = CH_PIC_ADD_PROTO_SLOT(slot);
                    }
                    if (slot >= hdr.aux || (hdr.flags & (CH_FLAG_NON_EXTENSIBLE | CH_FLAG_PROTO_HOLDER)) ||
                        off == vm->globalObj || off == vm->arrayProto) continue;
                    uint32_t sv;
                    if (!ch_try_pack_sv_fast(vm, val, &sv)) return 0;
                    memcpy(cage + off + sizeof(ChObjectCell) + (size_t)slot * 4u, &sv, 4);
                    hdr.extra = newShape;
                    memcpy(cage + off, &hdr, sizeof(hdr));
                    if (__builtin_expect((hdr.flags & (CH_FLAG_OLD_GEN | CH_FLAG_REMEMBERED)) == CH_FLAG_OLD_GEN && ch_sv_is_barrier_ptr(vm->barrierLimit, sv), 0)) {
                        ch_record_write_barrier(vm, off, hdr.flags, sv);
                    }
                    return 1;
                } else if (kind == CH_PIC_PROTO_ACCESSOR) {
                    uint32_t protoGuard = ic->entries[i].aux;
                    uint32_t objProto;
                    memcpy(&objProto, cage + off + offsetof(ChObjectCell, proto), 4);
                    if (protoGuard != 0 && objProto == protoGuard) {
                        *outAccFnId = slot;
                        return 2;
                    }
                } else if (kind == CH_PIC_OWN_ACCESSOR) {
                    uint32_t accSv = CH_SV_EMPTY;
                    if (slot < hdr.aux) {
                        memcpy(&accSv, cage + off + sizeof(ChObjectCell) + (size_t)slot * 4u, 4);
                    } else {
                        uint32_t ovfOff;
                        memcpy(&ovfOff, cage + off + offsetof(ChObjectCell, overflow), 4);
                        if (ovfOff != 0) {
                            memcpy(&accSv, cage + ovfOff + sizeof(ChSmallValueArrayCell) + (size_t)(slot - hdr.aux) * 4u, 4);
                        }
                    }
                    if ((accSv & CH_STAG_MASK) == CH_STAG_OBJECT && (accSv & ~7u) != 0) {
                        ChAccessorCell acc;
                        memcpy(&acc, cage + (accSv & ~7u), sizeof(acc));
                        if (acc.header.kind == CH_CELL_ACCESSOR) {
                            if ((acc.header.aux & CH_ACC_AUX_JS_SETTER) != 0) {
                                *outAccFnId = acc.setterFnId;
                                return 3;
                            }
                            if (acc.setterFnId == CH_NO_ACCESSOR_FN) return 0;
                            *outAccFnId = acc.setterFnId;
                            return 2;
                        }
                    }
                } else if (kind == CH_PIC_PROTO_SLOT_ACCESSOR) {
                    uint32_t protoOff = ic->entries[i].aux;
                    uint32_t objProto;
                    memcpy(&objProto, cage + off + offsetof(ChObjectCell, proto), 4);
                    if (protoOff != 0 && objProto == protoOff) {
                        uint32_t accSv;
                        memcpy(&accSv, cage + protoOff + sizeof(ChObjectCell) + (size_t)slot * 4u, 4);
                        if ((accSv & CH_STAG_MASK) == CH_STAG_OBJECT && (accSv & ~7u) != 0) {
                            ChAccessorCell acc;
                            memcpy(&acc, cage + (accSv & ~7u), sizeof(acc));
                            if (acc.header.kind == CH_CELL_ACCESSOR) {
                                if ((acc.header.aux & CH_ACC_AUX_JS_SETTER) != 0) {
                                    *outAccFnId = acc.setterFnId;
                                    return 3;
                                }
                                if (acc.setterFnId == CH_NO_ACCESSOR_FN) return 0;
                                *outAccFnId = acc.setterFnId;
                                return 2;
                            }
                        }
                    }
                }
            }
        }
        return 0;
    }
    if (hdr.kind == CH_CELL_HOST_OBJECT) {
        ChHostObjectCell ho;
        memcpy(&ho, cage + off, sizeof(ho));
        uint32_t shapeId = hdr.extra;
        for (int i = 0; i < 4; i++) {
            uint32_t ke = ic->entries[i].kindEpoch;
            uint32_t kind = ke & 0xffu;
            if (kind == CH_PIC_EMPTY) break;
            if (ic->entries[i].shapeId == shapeId && (ke >> 8) == epoch) {
                uint32_t slot = ic->entries[i].slot;
                if (ho.expando != 0 && ch_host_own_prop_hides(vm, ho.expando, kind, ic->entries[i].aux)) return 0;
                if (kind == CH_PIC_FAST_ACCESSOR) {
                    if (ho.hostId < vm->hostPtrCount && slot < vm->fastSetterCount) {
                        void *swiftObj = vm->hostPtrs[ho.hostId];
                        if (swiftObj != NULL) {
                            vm->fastSetters[slot](swiftObj, val);
                            return 1;
                        }
                    }
                } else if (kind == CH_PIC_PROTO_ACCESSOR) {
                    *outAccFnId = slot;
                    return 2;
                }
            }
        }
    }
    return 0;
}

/* Inline monomorphic PIC property read fast path (shared by interpreter and AOT).
 * Polymorphic entries 1..3, overflow slots, prototype hits, and HostObjects fall back out-of-line
 * so hot AOT loops stay tiny and register-pressure-free.
 * Returns: 1 = hit (*outVal set), 2 = slow accessor hit (*outAccFnId set), 0 = miss. */
CH_HOT_INLINE int ch_pic_get_prop_fast(const ChVmState *vm, const uint8_t *cage, uint32_t epoch, uint64_t objVal, const ChPic4 *ic, uint64_t *outVal, uint32_t *outAccFnId) {
    if (__builtin_expect(ch_is_object(objVal), 1)) {
        uint32_t off = ch_as_ptr(objVal);
        if (__builtin_expect(off != 0, 1)) {
            ChCellHeader hdr;
            memcpy(&hdr, cage + off, sizeof(hdr));
            const ChPicEntry *e0 = &ic->entries[0];
            if (__builtin_expect(hdr.kind == CH_CELL_OBJECT && e0->shapeId == hdr.extra && e0->kindEpoch == ((epoch << 8) | CH_PIC_OWN_INLINE), 1)) {
                uint32_t sv;
                memcpy(&sv, cage + off + sizeof(ChObjectCell) + (size_t)e0->slot * 4u, 4);
                *outVal = ch_unpack_sv(cage, sv);
                return 1;
            } else if (hdr.kind == CH_CELL_DATA_VIEW && (hdr.flags & CH_FLAG_TA_HAS_PROPS) == 0 &&
                       e0->kindEpoch == ((epoch << 8) | CH_PIC_DATAVIEW_PROTO_INLINE)) {
                uint32_t dvp = vm->dataViewProto;
                if (__builtin_expect(dvp != 0 && dvp == e0->aux, 1)) {
                    ChObjectCell ho;
                    memcpy(&ho, cage + dvp, sizeof(ho));
                    if (__builtin_expect(ho.header.kind == CH_CELL_OBJECT && ho.header.extra == e0->shapeId, 1)) {
                        uint32_t slot = e0->slot;
                        uint32_t sv = CH_SV_EMPTY;
                        if (slot < ho.header.aux) {
                            memcpy(&sv, cage + dvp + sizeof(ChObjectCell) + (size_t)slot * 4u, 4);
                        } else if (ho.overflow != 0) {
                            uint32_t oi = slot - ho.header.aux;
                            uint32_t olen;
                            memcpy(&olen, cage + ho.overflow + offsetof(ChSmallValueArrayCell, len), 4);
                            if (oi < olen) {
                                memcpy(&sv, cage + ho.overflow + sizeof(ChSmallValueArrayCell) + (size_t)oi * 4u, 4);
                            }
                        }
                        if (sv != CH_SV_EMPTY) {
                            if ((sv & CH_STAG_MASK) == CH_STAG_OBJECT && (sv & ~7u) != 0) {
                                ChCellHeader vh;
                                memcpy(&vh, cage + (sv & ~7u), sizeof(vh));
                                if (vh.kind == CH_CELL_ACCESSOR) return 0;
                            }
                            *outVal = ch_unpack_sv(cage, sv);
                            return 1;
                        }
                    }
                }
            }
            return ch_pic_get_prop_poly(vm, cage, epoch, objVal, ic, outVal, outAccFnId);
        }
    }
    return 0;
}

/* Inline monomorphic PIC method read fast path (for AOT CALL_METHOD).
 * Checks entry 0 inline for prototype methods (PROTO_INLINE / PROTO_DEEP_INLINE), own inline
 * methods, and Array/String prototype methods before falling back to ch_pic_get_prop_poly.
 * Avoids out-of-line PIC calls and AOT register spills on monomorphic method calls. */
CH_HOT_INLINE int ch_pic_get_method_fast(const ChVmState *vm, const uint8_t *cage, uint32_t epoch, uint64_t objVal, const ChPic4 *ic, uint64_t *outVal, uint32_t *outAccFnId) {
    const ChPicEntry *e0 = &ic->entries[0];
    if (__builtin_expect(ch_is_object(objVal), 1)) {
        uint32_t off = ch_as_ptr(objVal);
        if (__builtin_expect(off != 0, 1)) {
            ChCellHeader hdr;
            memcpy(&hdr, cage + off, sizeof(hdr));
            if (__builtin_expect(hdr.kind == CH_CELL_OBJECT, 1)) {
                if (__builtin_expect(e0->shapeId == hdr.extra, 1)) {
                    uint32_t ke = e0->kindEpoch;
                    if (__builtin_expect(ke == ((epoch << 8) | CH_PIC_PROTO_INLINE), 1)) {
                        uint32_t objProto;
                        memcpy(&objProto, cage + off + offsetof(ChObjectCell, proto), 4);
                        if (__builtin_expect(objProto != 0 && objProto == e0->aux, 1)) {
                            uint32_t sv;
                            memcpy(&sv, cage + objProto + sizeof(ChObjectCell) + (size_t)e0->slot * 4u, 4);
                            *outVal = ch_unpack_sv(cage, sv);
                            return 1;
                        }
                    } else if (ke == ((epoch << 8) | CH_PIC_OWN_INLINE)) {
                        uint32_t sv;
                        memcpy(&sv, cage + off + sizeof(ChObjectCell) + (size_t)e0->slot * 4u, 4);
                        *outVal = ch_unpack_sv(cage, sv);
                        return 1;
                    } else if (ke == ((epoch << 8) | CH_PIC_PROTO_DEEP_INLINE)) {
                        uint32_t objProto;
                        memcpy(&objProto, cage + off + offsetof(ChObjectCell, proto), 4);
                        if (__builtin_expect(objProto != 0 && objProto == e0->aux, 1)) {
                            uint32_t hops = e0->slot >> 16;
                            uint32_t hSlot = e0->slot & 0xffffu;
                            uint32_t holder = objProto;
                            while (hops > 0 && holder != 0) {
                                memcpy(&holder, cage + holder + offsetof(ChObjectCell, proto), 4);
                                hops--;
                            }
                            if (holder != 0) {
                                uint32_t sv;
                                memcpy(&sv, cage + holder + sizeof(ChObjectCell) + (size_t)hSlot * 4u, 4);
                                *outVal = ch_unpack_sv(cage, sv);
                                return 1;
                            }
                        }
                    }
                }
                return ch_pic_get_prop_poly(vm, cage, epoch, objVal, ic, outVal, outAccFnId);
            }
            if (hdr.kind == CH_CELL_ARRAY && (hdr.flags & CH_FLAG_ARRAY_HAS_PROPS) == 0 &&
                e0->kindEpoch == ((epoch << 8) | CH_PIC_ARRAY_PROTO_INLINE)) {
                uint32_t arrProto;
                memcpy(&arrProto, cage + off + offsetof(ChArrayCell, proto), 4);
                if (__builtin_expect(arrProto != 0 && arrProto == e0->aux, 1)) {
                    ChObjectCell ho;
                    memcpy(&ho, cage + arrProto, sizeof(ho));
                    if (__builtin_expect(ho.header.kind == CH_CELL_OBJECT && ho.header.extra == e0->shapeId, 1)) {
                        uint32_t slot = e0->slot;
                        uint32_t sv = CH_SV_EMPTY;
                        if (slot < ho.header.aux) {
                            memcpy(&sv, cage + arrProto + sizeof(ChObjectCell) + (size_t)slot * 4u, 4);
                        } else if (ho.overflow != 0) {
                            uint32_t oi = slot - ho.header.aux;
                            uint32_t olen;
                            memcpy(&olen, cage + ho.overflow + offsetof(ChSmallValueArrayCell, len), 4);
                            if (oi < olen) {
                                memcpy(&sv, cage + ho.overflow + sizeof(ChSmallValueArrayCell) + (size_t)oi * 4u, 4);
                            }
                        }
                        if (sv != CH_SV_EMPTY) {
                            if ((sv & CH_STAG_MASK) == CH_STAG_OBJECT && (sv & ~7u) != 0) {
                                ChCellHeader vh;
                                memcpy(&vh, cage + (sv & ~7u), sizeof(vh));
                                if (vh.kind == CH_CELL_ACCESSOR) return 0;
                            }
                            *outVal = ch_unpack_sv(cage, sv);
                            return 1;
                        }
                    }
                }
            } else if (hdr.kind == CH_CELL_DATA_VIEW && (hdr.flags & CH_FLAG_TA_HAS_PROPS) == 0 &&
                       e0->kindEpoch == ((epoch << 8) | CH_PIC_DATAVIEW_PROTO_INLINE)) {
                uint32_t dvp = vm->dataViewProto;
                if (__builtin_expect(dvp != 0 && dvp == e0->aux, 1)) {
                    ChObjectCell ho;
                    memcpy(&ho, cage + dvp, sizeof(ho));
                    if (__builtin_expect(ho.header.kind == CH_CELL_OBJECT && ho.header.extra == e0->shapeId, 1)) {
                        uint32_t slot = e0->slot;
                        uint32_t sv = CH_SV_EMPTY;
                        if (slot < ho.header.aux) {
                            memcpy(&sv, cage + dvp + sizeof(ChObjectCell) + (size_t)slot * 4u, 4);
                        } else if (ho.overflow != 0) {
                            uint32_t oi = slot - ho.header.aux;
                            uint32_t olen;
                            memcpy(&olen, cage + ho.overflow + offsetof(ChSmallValueArrayCell, len), 4);
                            if (oi < olen) {
                                memcpy(&sv, cage + ho.overflow + sizeof(ChSmallValueArrayCell) + (size_t)oi * 4u, 4);
                            }
                        }
                        if (sv != CH_SV_EMPTY) {
                            if ((sv & CH_STAG_MASK) == CH_STAG_OBJECT && (sv & ~7u) != 0) {
                                ChCellHeader vh;
                                memcpy(&vh, cage + (sv & ~7u), sizeof(vh));
                                if (vh.kind == CH_CELL_ACCESSOR) return 0;
                            }
                            *outVal = ch_unpack_sv(cage, sv);
                            return 1;
                        }
                    }
                }
            }
            return ch_pic_get_prop_poly(vm, cage, epoch, objVal, ic, outVal, outAccFnId);
        }
    } else if (ch_is_string(objVal) && e0->kindEpoch == ((epoch << 8) | CH_PIC_STRING_PROTO_INLINE)) {
        uint32_t sp = vm->stringProto;
        if (__builtin_expect(sp != 0 && sp == e0->aux, 1)) {
            ChObjectCell ho;
            memcpy(&ho, cage + sp, sizeof(ho));
            if (__builtin_expect(ho.header.kind == CH_CELL_OBJECT && ho.header.extra == e0->shapeId, 1)) {
                uint32_t slot = e0->slot;
                uint32_t sv = CH_SV_EMPTY;
                if (slot < ho.header.aux) {
                    memcpy(&sv, cage + sp + sizeof(ChObjectCell) + (size_t)slot * 4u, 4);
                } else if (ho.overflow != 0) {
                    uint32_t oi = slot - ho.header.aux;
                    uint32_t olen;
                    memcpy(&olen, cage + ho.overflow + offsetof(ChSmallValueArrayCell, len), 4);
                    if (oi < olen) {
                        memcpy(&sv, cage + ho.overflow + sizeof(ChSmallValueArrayCell) + (size_t)oi * 4u, 4);
                    }
                }
                if (sv != CH_SV_EMPTY) {
                    if ((sv & CH_STAG_MASK) == CH_STAG_OBJECT && (sv & ~7u) != 0) {
                        ChCellHeader vh;
                        memcpy(&vh, cage + (sv & ~7u), sizeof(vh));
                        if (vh.kind == CH_CELL_ACCESSOR) return 0;
                    }
                    *outVal = ch_unpack_sv(cage, sv);
                    return 1;
                }
            }
        }
    } else if (ch_is_number(objVal) && e0->kindEpoch == ((epoch << 8) | CH_PIC_NUMBER_PROTO_INLINE)) {
        uint32_t np = vm->numberProto;
        if (__builtin_expect(np != 0 && np == e0->aux, 1)) {
            ChObjectCell ho;
            memcpy(&ho, cage + np, sizeof(ho));
            if (__builtin_expect(ho.header.kind == CH_CELL_OBJECT && ho.header.extra == e0->shapeId, 1)) {
                uint32_t slot = e0->slot;
                uint32_t sv = CH_SV_EMPTY;
                if (slot < ho.header.aux) {
                    memcpy(&sv, cage + np + sizeof(ChObjectCell) + (size_t)slot * 4u, 4);
                } else if (ho.overflow != 0) {
                    uint32_t oi = slot - ho.header.aux;
                    uint32_t olen;
                    memcpy(&olen, cage + ho.overflow + offsetof(ChSmallValueArrayCell, len), 4);
                    if (oi < olen) {
                        memcpy(&sv, cage + ho.overflow + sizeof(ChSmallValueArrayCell) + (size_t)oi * 4u, 4);
                    }
                }
                if (sv != CH_SV_EMPTY) {
                    if ((sv & CH_STAG_MASK) == CH_STAG_OBJECT && (sv & ~7u) != 0) {
                        ChCellHeader vh;
                        memcpy(&vh, cage + (sv & ~7u), sizeof(vh));
                        if (vh.kind == CH_CELL_ACCESSOR) return 0;
                    }
                    *outVal = ch_unpack_sv(cage, sv);
                    return 1;
                }
            }
        }
    }
    return 0;
}

static inline void ch_unshare_boxed_double(uint8_t *cage, uint32_t sv) {
    if (__builtin_expect((sv & CH_STAG_MASK) == CH_STAG_BOXED_DOUBLE, 0)) {
        const uint32_t off = sv & ~7u;
        ChCellHeader bh;
        memcpy(&bh, cage + off, sizeof(bh));
        if ((bh.flags & CH_FLAG_BOXED_OWNED) != 0) {
            bh.flags = (uint8_t)(bh.flags & ~CH_FLAG_BOXED_OWNED);
            memcpy(cage + off, &bh, sizeof(bh));
        }
    }
}

static inline int ch_try_pack_sv_fast_owned(ChVmState *vm, uint64_t v, uint32_t *outSv) {
    if (__builtin_expect(ch_try_pack_sv_noalloc(v, outSv), 1)) return 1;
    if (v < CH_FIRST_TAG_BITS && vm->gcStress == 0) {
        uint32_t off = vm->nurseryPtr;
        uint32_t next = off + 16u;
        if (__builtin_expect(next <= vm->nurseryEnd, 1)) {
            vm->nurseryPtr = next;
            ChCellHeader hdr = { CH_CELL_BOXED_DOUBLE, (uint8_t)(CH_FLAG_BOXED_OWNED | vm->allocFlags), 0, 0 };
            memcpy(vm->cageBase + off, &hdr, sizeof(hdr));
            memcpy(vm->cageBase + off + 8u, &v, sizeof(v));
            *outSv = off | CH_STAG_BOXED_DOUBLE;
            return 1;
        }
    }
    return 0;
}

static inline int ch_store_slot_owned(
    ChVmState *vm,
    uint8_t *cage,
    uint32_t containerOff,
    uint8_t containerFlags,
    uint32_t slotByteOff,
    uint64_t val
) {
    uint32_t sv;
    if (__builtin_expect(ch_try_pack_sv_noalloc(val, &sv), 1)) {
        memcpy(cage + slotByteOff, &sv, 4);
        if (__builtin_expect((containerFlags & (CH_FLAG_OLD_GEN | CH_FLAG_REMEMBERED)) == CH_FLAG_OLD_GEN && ch_sv_is_barrier_ptr(vm->barrierLimit, sv), 0)) {
            ch_record_write_barrier(vm, containerOff, containerFlags, sv);
        }
        return 1;
    }
    if (val < CH_FIRST_TAG_BITS) {
        uint32_t oldSv;
        memcpy(&oldSv, cage + slotByteOff, 4);
        if (__builtin_expect((oldSv & CH_STAG_MASK) == CH_STAG_BOXED_DOUBLE, 1)) {
            uint32_t boxOff = oldSv & ~7u;
            ChCellHeader bh;
            memcpy(&bh, cage + boxOff, sizeof(bh));
            if (__builtin_expect((bh.flags & CH_FLAG_BOXED_OWNED) != 0, 1)) {
                double d = ch_u64_to_f64(val);
                memcpy(cage + boxOff + 8u, &d, sizeof(d));
                return 1;
            }
        }
        if (vm->gcStress == 0) {
            uint32_t off = vm->nurseryPtr;
            uint32_t next = off + 16u;
            if (__builtin_expect(next <= vm->nurseryEnd, 1)) {
                vm->nurseryPtr = next;
                ChCellHeader hdr = { CH_CELL_BOXED_DOUBLE, (uint8_t)(CH_FLAG_BOXED_OWNED | vm->allocFlags), 0, 0 };
                memcpy(cage + off, &hdr, sizeof(hdr));
                memcpy(cage + off + 8u, &val, sizeof(val));
                sv = off | CH_STAG_BOXED_DOUBLE;
                memcpy(cage + slotByteOff, &sv, 4);
                if (__builtin_expect((containerFlags & (CH_FLAG_OLD_GEN | CH_FLAG_REMEMBERED)) == CH_FLAG_OLD_GEN && ch_sv_is_barrier_ptr(vm->barrierLimit, sv), 0)) {
                    ch_slow_write_barrier(vm, containerOff, sv);
                }
                return 1;
            }
        }
    }
    return 0;
}

/* Inline monomorphic PIC property write fast path (shared by interpreter and AOT).
 * Returns: 1 = hit (including inline fast Swift setter), 2 = slow accessor hit, 0 = miss. */
CH_HOT_INLINE int ch_pic_set_prop_fast(ChVmState *vm, uint32_t epoch, uint64_t objVal, uint64_t val, const ChPic4 *ic, uint32_t *outAccFnId) {
    if (__builtin_expect(ch_is_object(objVal), 1)) {
        uint32_t off = ch_as_ptr(objVal);
        if (__builtin_expect(off != 0, 1)) {
            uint8_t *cage = vm->cageBase;
            ChCellHeader hdr;
            memcpy(&hdr, cage + off, sizeof(hdr));
            if (__builtin_expect(hdr.kind == CH_CELL_OBJECT && !(hdr.flags & (CH_FLAG_FROZEN | CH_FLAG_PROTO_HOLDER)), 1)) {
                const ChPicEntry *e0 = &ic->entries[0];
                uint32_t e0ke = e0->kindEpoch;
                if (__builtin_expect(e0->shapeId == hdr.extra && e0ke == ((epoch << 8) | CH_PIC_OWN_INLINE), 1)) {
                    return ch_store_slot_owned(vm, cage, off, hdr.flags, off + (uint32_t)sizeof(ChObjectCell) + e0->slot * 4u, val);
                }
                /* Add transitions: ADD_INLINE_PROTO (set sites) also checks the prototype. */
                uint32_t slot = e0->slot, newShape = e0->aux;
                int addHit = e0ke == ((epoch << 8) | CH_PIC_ADD_INLINE);
                if (e0ke == ((epoch << 8) | CH_PIC_ADD_INLINE_PROTO)) {
                    uint32_t objProto;
                    memcpy(&objProto, cage + off + offsetof(ChObjectCell, proto), 4);
                    addHit = objProto == newShape;
                    newShape = CH_PIC_ADD_PROTO_SHAPE(slot);
                    slot = CH_PIC_ADD_PROTO_SLOT(slot);
                }
                if (__builtin_expect(e0->shapeId == hdr.extra && addHit && slot < hdr.aux &&
                        !(hdr.flags & (CH_FLAG_NON_EXTENSIBLE | CH_FLAG_PROTO_HOLDER)) &&
                        off != vm->globalObj && off != vm->arrayProto, 1)) {
                    uint32_t sv;
                    if (!ch_try_pack_sv_fast_owned(vm, val, &sv)) return 0;
                    memcpy(cage + off + sizeof(ChObjectCell) + (size_t)slot * 4u, &sv, 4);
                    hdr.extra = newShape;
                    memcpy(cage + off, &hdr, sizeof(hdr));
                    if (__builtin_expect((hdr.flags & (CH_FLAG_OLD_GEN | CH_FLAG_REMEMBERED)) == CH_FLAG_OLD_GEN && ch_sv_is_barrier_ptr(vm->barrierLimit, sv), 0)) {
                        ch_record_write_barrier(vm, off, hdr.flags, sv);
                    }
                    return 1;
                }
            } else if (hdr.kind == CH_CELL_ARRAY && !(hdr.flags & (CH_FLAG_FROZEN | CH_FLAG_ARRAY_HAS_PROPS)) && ch_is_number(val)) {
                uint32_t wantLenKe = (epoch << 8) | CH_PIC_ARRAY_LENGTH;
                if (ic->entries[0].kindEpoch == wantLenKe || ic->entries[1].kindEpoch == wantLenKe ||
                    ic->entries[2].kindEpoch == wantLenKe || ic->entries[3].kindEpoch == wantLenKe) {
                    double vd = ch_u64_to_f64(val);
                    if (vd >= 0.0 && vd < 2147483647.0) {
                        uint32_t newLen = (uint32_t)vd;
                        if ((double)newLen == vd && newLen <= hdr.extra) {
                            if (newLen < hdr.extra) {
                                uint32_t stOff;
                                memcpy(&stOff, cage + off + offsetof(ChArrayCell, storage), 4);
                                if (stOff != 0) {
                                    uint32_t slen;
                                    memcpy(&slen, cage + stOff + offsetof(ChSmallValueArrayCell, len), 4);
                                    if (newLen < slen) {
                                        memcpy(cage + stOff + offsetof(ChSmallValueArrayCell, len), &newLen, 4);
                                    }
                                }
                                hdr.extra = newLen;
                                memcpy(cage + off, &hdr, sizeof(hdr));
                            }
                            return 1;
                        }
                    }
                }
            }
            return ch_pic_set_prop_poly(vm, epoch, objVal, val, ic, outAccFnId);
        }
    } else if (ch_is_closure(objVal)) {
        uint32_t off = ch_as_ptr(objVal);
        if (off != 0) {
            uint8_t *cage = vm->cageBase;
            ChClosureCell cl;
            memcpy(&cl, cage + off, sizeof(cl));
            if (!(cl.header.flags & (CH_FLAG_FROZEN | CH_FLAG_PROTO_HOLDER)) && cl.pad != 0) {
                ChObjectCell po;
                memcpy(&po, cage + cl.pad, sizeof(po));
                if (po.header.kind == CH_CELL_OBJECT && !(po.header.flags & (CH_FLAG_FROZEN | CH_FLAG_PROTO_HOLDER))) {
                    uint32_t wantKe = (epoch << 8) | CH_PIC_FN_OWN_INLINE;
                    for (int i = 0; i < 4; i++) {
                        const ChPicEntry *e = &ic->entries[i];
                        if ((e->kindEpoch & 0xffu) == CH_PIC_EMPTY) break;
                        if (e->shapeId == po.header.extra && e->kindEpoch == wantKe) {
                            if (e->slot < po.header.aux) {
                                return ch_store_slot_owned(vm, cage, cl.pad, po.header.flags, cl.pad + (uint32_t)sizeof(ChObjectCell) + e->slot * 4u, val);
                            }
                            if (po.overflow != 0u) {
                                const uint32_t oi = e->slot - (uint32_t)po.header.aux;
                                ChSmallValueArrayCell ov;
                                memcpy(&ov, cage + po.overflow, sizeof(ov));
                                if (ov.header.kind == CH_CELL_SV_ARRAY && oi < ov.len) {
                                    return ch_store_slot_owned(vm, cage, po.overflow, ov.header.flags, po.overflow + (uint32_t)sizeof(ChSmallValueArrayCell) + oi * 4u, val);
                                }
                            }
                        }
                    }
                }
            }
        }
    }
    return 0;
}

/* Specialized fast paths for GET_GLOBAL / SET_GLOBAL (globalObj and globalLexEnv are non-frozen old-gen ChObjectCells) */
static inline int ch_pic_get_global_fast(const uint8_t *cage, uint32_t epoch, uint32_t globalOff, uint32_t globalLexOff, const ChPic4 *ic, uint64_t *outVal) {
    const ChPicEntry *e0 = &ic->entries[0];
    uint32_t ke = e0->kindEpoch;
    if (__builtin_expect((ke >> 8) != epoch, 0)) return 0;
    uint32_t kind = ke & 0xFFu;
    if (kind == CH_PIC_OWN_OVERFLOW) {
        ChObjectCell obj;
        memcpy(&obj, cage + globalOff, sizeof(obj));
        if (__builtin_expect(e0->shapeId == obj.header.extra && obj.overflow != 0, 1)) {
            uint32_t sv;
            memcpy(&sv, cage + obj.overflow + sizeof(ChSmallValueArrayCell) + (size_t)e0->slot * 4u, 4);
            *outVal = ch_unpack_sv(cage, sv);
            return 1;
        }
        return 0;
    }
    if (kind == CH_PIC_OWN_INLINE) {
        uint32_t shapeId;
        memcpy(&shapeId, cage + globalOff + offsetof(ChCellHeader, extra), 4);
        if (__builtin_expect(e0->shapeId == shapeId, 1)) {
            uint32_t sv;
            memcpy(&sv, cage + globalOff + sizeof(ChObjectCell) + (size_t)e0->slot * 4u, 4);
            *outVal = ch_unpack_sv(cage, sv);
            return 1;
        }
        return 0;
    }
    if (kind == CH_PIC_GLOBAL_LEX_INLINE) {
        if (__builtin_expect(globalLexOff == 0, 0)) return 0;
        uint32_t shapeId;
        memcpy(&shapeId, cage + globalLexOff + offsetof(ChCellHeader, extra), 4);
        if (__builtin_expect(e0->shapeId == shapeId, 1)) {
            uint32_t sv;
            memcpy(&sv, cage + globalLexOff + sizeof(ChObjectCell) + (size_t)e0->slot * 4u, 4);
            if (__builtin_expect(sv == CH_SV_EMPTY, 0)) return 0;
            *outVal = ch_unpack_sv(cage, sv);
            return 1;
        }
        return 0;
    }
    if (kind == CH_PIC_GLOBAL_LEX_OVERFLOW) {
        if (__builtin_expect(globalLexOff == 0, 0)) return 0;
        ChObjectCell obj;
        memcpy(&obj, cage + globalLexOff, sizeof(obj));
        if (__builtin_expect(e0->shapeId == obj.header.extra && obj.overflow != 0, 1)) {
            uint32_t sv;
            memcpy(&sv, cage + obj.overflow + sizeof(ChSmallValueArrayCell) + (size_t)e0->slot * 4u, 4);
            if (__builtin_expect(sv == CH_SV_EMPTY, 0)) return 0;
            *outVal = ch_unpack_sv(cage, sv);
            return 1;
        }
        return 0;
    }
    return 0;
}

static inline int ch_pic_set_global_fast(ChVmState *vm, uint32_t epoch, uint64_t val, const ChPic4 *ic) {
    const ChPicEntry *e0 = &ic->entries[0];
    uint32_t ke = e0->kindEpoch;
    if (__builtin_expect((ke >> 8) != epoch, 0)) return 0;
    uint32_t kind = ke & 0xFFu;
    uint8_t *cage = vm->cageBase;
    if (kind == CH_PIC_GLOBAL_LEX_INLINE) {
        uint32_t off = vm->globalLexEnv;
        if (__builtin_expect(off == 0, 0)) return 0;
        ChCellHeader hdr;
        memcpy(&hdr, cage + off, sizeof(hdr));
        if (__builtin_expect(e0->shapeId == hdr.extra, 1)) {
            uint32_t slotByteOff = off + (uint32_t)sizeof(ChObjectCell) + e0->slot * 4u;
            uint32_t oldSv;
            memcpy(&oldSv, cage + slotByteOff, 4);
            if (__builtin_expect(oldSv == CH_SV_EMPTY, 0)) return 0;
            return ch_store_slot_owned(vm, cage, off, hdr.flags, slotByteOff, val);
        }
        return 0;
    }
    if (kind == CH_PIC_OWN_OVERFLOW) {
        uint32_t off = vm->globalObj;
        ChObjectCell obj;
        memcpy(&obj, cage + off, sizeof(obj));
        if (__builtin_expect(e0->shapeId == obj.header.extra && obj.overflow != 0 && !(obj.header.flags & (CH_FLAG_FROZEN | CH_FLAG_PROTO_HOLDER)), 1)) {
            ChCellHeader oh;
            memcpy(&oh, cage + obj.overflow, sizeof(oh));
            return ch_store_slot_owned(vm, cage, obj.overflow, oh.flags, obj.overflow + (uint32_t)sizeof(ChSmallValueArrayCell) + e0->slot * 4u, val);
        }
        return 0;
    }
    if (kind == CH_PIC_OWN_INLINE) {
        uint32_t off = vm->globalObj;
        ChCellHeader hdr;
        memcpy(&hdr, cage + off, sizeof(hdr));
        if (__builtin_expect(e0->shapeId == hdr.extra && !(hdr.flags & (CH_FLAG_FROZEN | CH_FLAG_PROTO_HOLDER)), 1)) {
            return ch_store_slot_owned(vm, cage, off, hdr.flags, off + (uint32_t)sizeof(ChObjectCell) + e0->slot * 4u, val);
        }
        return 0;
    }
    if (kind == CH_PIC_GLOBAL_LEX_OVERFLOW) {
        uint32_t off = vm->globalLexEnv;
        if (__builtin_expect(off == 0, 0)) return 0;
        ChObjectCell obj;
        memcpy(&obj, cage + off, sizeof(obj));
        if (__builtin_expect(e0->shapeId == obj.header.extra && obj.overflow != 0, 1)) {
            uint32_t slotByteOff = obj.overflow + (uint32_t)sizeof(ChSmallValueArrayCell) + e0->slot * 4u;
            uint32_t oldSv;
            memcpy(&oldSv, cage + slotByteOff, 4);
            if (__builtin_expect(oldSv == CH_SV_EMPTY, 0)) return 0;
            ChCellHeader oh;
            memcpy(&oh, cage + obj.overflow, sizeof(oh));
            return ch_store_slot_owned(vm, cage, obj.overflow, oh.flags, slotByteOff, val);
        }
        return 0;
    }
    return 0;
}

/* Shared global lookup cache for Cold tier (ics == NULL) and first-time Warm GET_GLOBAL sites. */
static inline int ch_global_cache_get_fast(const ChVmState *vm, const uint8_t *cage, uint32_t globalAtom, uint64_t *outVal, ChPic4 *ic) {
    if (__builtin_expect(vm->globalCache == NULL || globalAtom == 0u, 0)) return 0;
    const ChGlobalCacheEntry *e = &vm->globalCache[CH_GLOBAL_CACHE_INDEX(globalAtom)];
    uint32_t ke = e->kindEpoch;
    if (e->atomId != globalAtom || e->pad != vm->padFast || (ke >> 8) != vm->picEpoch) return 0;
    uint32_t kind = ke & 0xffu;
    if (kind == CH_PIC_OWN_INLINE) {
        uint32_t gOff = vm->globalObj;
        if (e->targetOff != gOff) return 0;
        uint32_t shapeId;
        memcpy(&shapeId, cage + gOff + offsetof(ChCellHeader, extra), 4);
        if (shapeId != e->shapeId) return 0;
        uint32_t sv;
        memcpy(&sv, cage + gOff + sizeof(ChObjectCell) + (size_t)e->slot * 4u, 4);
        *outVal = ch_unpack_sv(cage, sv);
    } else if (kind == CH_PIC_OWN_OVERFLOW) {
        uint32_t gOff = vm->globalObj;
        if (e->targetOff != gOff) return 0;
        ChObjectCell obj;
        memcpy(&obj, cage + gOff, sizeof(obj));
        if (obj.header.extra != e->shapeId || obj.overflow == 0) return 0;
        uint32_t sv;
        memcpy(&sv, cage + obj.overflow + sizeof(ChSmallValueArrayCell) + (size_t)e->slot * 4u, 4);
        *outVal = ch_unpack_sv(cage, sv);
    } else if (kind == CH_PIC_GLOBAL_LEX_INLINE) {
        uint32_t lOff = vm->globalLexEnv;
        if (lOff == 0 || e->targetOff != lOff) return 0;
        uint32_t shapeId;
        memcpy(&shapeId, cage + lOff + offsetof(ChCellHeader, extra), 4);
        if (shapeId != e->shapeId) return 0;
        uint32_t sv;
        memcpy(&sv, cage + lOff + sizeof(ChObjectCell) + (size_t)e->slot * 4u, 4);
        if (__builtin_expect(sv == CH_SV_EMPTY, 0)) return 0;
        *outVal = ch_unpack_sv(cage, sv);
    } else if (kind == CH_PIC_GLOBAL_LEX_OVERFLOW) {
        uint32_t lOff = vm->globalLexEnv;
        if (lOff == 0 || e->targetOff != lOff) return 0;
        ChObjectCell obj;
        memcpy(&obj, cage + lOff, sizeof(obj));
        if (obj.header.extra != e->shapeId || obj.overflow == 0) return 0;
        uint32_t sv;
        memcpy(&sv, cage + obj.overflow + sizeof(ChSmallValueArrayCell) + (size_t)e->slot * 4u, 4);
        if (__builtin_expect(sv == CH_SV_EMPTY, 0)) return 0;
        *outVal = ch_unpack_sv(cage, sv);
    } else {
        return 0;
    }
    if (ic != NULL && !CH_SHAPE_IS_DICT(e->shapeId)) {
        ic->entries[0].shapeId = e->shapeId;
        ic->entries[0].aux = 0u;
        ic->entries[0].slot = e->slot;
        ic->entries[0].kindEpoch = ke;
    }
    return 1;
}

static inline int ch_mapped_is_plain_fn(const ChVmState *vm, uint32_t localId) {
    const uint8_t *p = vm->mappedFuncTable + (size_t)localId * 16u;
    uint32_t w0;
    memcpy(&w0, p, 4);
    if (__builtin_expect((w0 & 0x80000000u) == 0u, 1)) {
        uint32_t w3;
        memcpy(&w3, p + 12, 4);
        return ((w3 >> 30) & 3u) == 0u;
    }
    const uint32_t ovIdx = w0 & 0x7FFFFFFFu;
    if (vm->mappedFuncOverflow == NULL || ovIdx >= vm->mappedFuncOverflowCount) return 0;
    return vm->mappedFuncOverflow[(size_t)ovIdx * 48u + 47u] == 0u;
}

/* Reads logical slot `slot` (inline < aux, else overflow[slot - aux]) from a CH_CELL_OBJECT. */
static inline int ch_mega_read_obj_slot(const uint8_t *cage, uint32_t objOff, uint16_t aux, uint32_t slot, uint64_t *outVal) {
    uint32_t sv;
    if (slot < (uint32_t)aux) {
        memcpy(&sv, cage + objOff + sizeof(ChObjectCell) + (size_t)slot * 4u, 4);
    } else {
        uint32_t ovfOff;
        memcpy(&ovfOff, cage + objOff + offsetof(ChObjectCell, overflow), 4);
        if (ovfOff == 0) return 0;
        memcpy(&sv, cage + ovfOff + sizeof(ChSmallValueArrayCell) + (size_t)(slot - (uint32_t)aux) * 4u, 4);
    }
    *outVal = ch_unpack_sv(cage, sv);
    return 1;
}

/* Reads the accessor property value `accVal`: 3 = JS getter in *outVal, 1 = no getter (undefined),
 * 0 = a native getter, which the slow path calls. */
static inline int ch_mega_read_getter(const uint8_t *cage, uint64_t accVal, uint64_t *outVal) {
    if (!ch_is_object(accVal) || ch_as_ptr(accVal) == 0) return 0;
    ChAccessorCell acc;
    memcpy(&acc, cage + ch_as_ptr(accVal), sizeof(acc));
    if (acc.header.kind != CH_CELL_ACCESSOR) return 0;
    if ((acc.header.aux & CH_ACC_AUX_JS_GETTER) != 0) {
        *outVal = ch_unpack_sv(cage, acc.getterFnId);
        return 3;
    }
    if (acc.getterFnId != CH_NO_ACCESSOR_FN) return 0;
    *outVal = CH_ETAG_UNDEFINED;
    return 1;
}

/* A read of the named property `atom` of an array with an expando object (`match.index`): 1 = the
 * value in *outVal, -1 = the expando object does not have it, 0 = unknown, or an accessor. */
static inline int ch_mega_get_array_expando(const ChVmState *vm, const uint8_t *cage, uint32_t storage, uint32_t atom, uint64_t *outVal) {
    if (storage == 0u) return 0;
    uint32_t expOff;
    memcpy(&expOff, cage + storage + offsetof(ChSmallValueArrayCell, pad), 4);
    if (expOff == 0u) return 0;
    ChCellHeader eh;
    memcpy(&eh, cage + expOff, sizeof(eh));
    const ChMegaGetEntry *e = &vm->megaGetCache[CH_MEGA_GET_INDEX(eh.extra, atom)];
    if (e->shapeId != eh.extra || e->atomId != atom || (e->kindEpoch >> 8) != vm->picEpoch) return 0;
    const uint32_t kind = e->kindEpoch & 0xffu;
    if (kind == CH_PIC_EXPANDO_ABSENT) return -1;
    if (kind != CH_PIC_OWN_INLINE && kind != CH_PIC_OWN_OVERFLOW) return 0;
    uint64_t v;
    if (!ch_mega_read_obj_slot(cage, expOff, eh.aux, kind == CH_PIC_OWN_INLINE ? e->slot : (uint32_t)eh.aux + e->slot, &v)) return 0;
    if (ch_is_object(v) && ch_as_ptr(v) != 0u) {
        ChCellHeader vh;
        memcpy(&vh, cage + ch_as_ptr(v), sizeof(vh));
        if (vh.kind == CH_CELL_ACCESSOR) return 0;
    }
    *outVal = v;
    return 1;
}

static inline void ch_mega_backfill_pic(ChPic4 *ic, uint32_t epoch, uint32_t shapeId, uint32_t ke, uint32_t slot, uint32_t aux) {
    if (ic == NULL || ((ic->entries[3].kindEpoch & 0xffu) != CH_PIC_EMPTY && (ic->entries[3].kindEpoch >> 8) == epoch)) {
        return;
    }
    if (ch_pic_fields_have_dict_shape(shapeId, ke, slot, aux)) return;
    if ((ic->entries[0].kindEpoch >> 8) != epoch) {
        ic->entries[0].shapeId = shapeId;
        ic->entries[0].aux = aux;
        ic->entries[0].slot = slot;
        ic->entries[0].kindEpoch = ke;
        ic->entries[1].kindEpoch = 0u;
        ic->entries[2].kindEpoch = 0u;
        ic->entries[3].kindEpoch = 0u;
    } else {
        for (int pi = 0; pi < 4; pi++) {
            uint32_t pke = ic->entries[pi].kindEpoch;
            if ((pke & 0xffu) == CH_PIC_EMPTY || (pke >> 8) != epoch) {
                ic->entries[pi].shapeId = shapeId;
                ic->entries[pi].aux = aux;
                ic->entries[pi].slot = slot;
                ic->entries[pi].kindEpoch = ke;
                break;
            }
            if (ic->entries[pi].shapeId == shapeId && pke == ke && ic->entries[pi].aux == aux) {
                break;
            }
        }
    }
}

/* Shared megamorphic / Cold-tier / Symbol property read cache keyed by (shapeId, globalAtom).
 * Returns: 1 = value in *outVal, 3 = JS getter callable in *outVal, 0 = miss. */
static inline int ch_mega_get_fast(const ChVmState *vm, const uint8_t *cage, uint64_t objVal, uint32_t globalAtom, uint64_t *outVal, ChPic4 *ic) {
    if (vm->megaGetCache == NULL || globalAtom == 0u) return 0;
    if (ch_is_object(objVal)) {
        const uint32_t off = ch_as_ptr(objVal);
        if (off == 0) return 0;
        ChCellHeader hdr;
        memcpy(&hdr, cage + off, sizeof(hdr));
        if (hdr.kind == CH_CELL_OBJECT) {
            if ((hdr.flags & CH_FLAG_ARGUMENTS) != 0) return 0;
            const ChMegaGetEntry *e = &vm->megaGetCache[CH_MEGA_GET_INDEX(hdr.extra, globalAtom)];
            uint32_t ke = e->kindEpoch;
            const uint32_t k0 = ke & 0xffu;
            int hitPrimary = (e->shapeId == hdr.extra && e->atomId == globalAtom && (ke >> 8) == vm->picEpoch &&
                (k0 == CH_PIC_OWN_INLINE || k0 == CH_PIC_OWN_OVERFLOW || k0 == CH_PIC_OWN_ACCESSOR));
            if (!hitPrimary && e->shapeId == hdr.extra && e->atomId == globalAtom && (ke >> 8) == vm->picEpoch &&
                k0 == CH_PIC_PROTO_INLINE) {
                uint32_t objProto;
                memcpy(&objProto, cage + off + offsetof(ChObjectCell, proto), 4);
                hitPrimary = (e->aux != 0u && objProto == e->aux);
            }
            if (!hitPrimary) {
                uint32_t objProto;
                memcpy(&objProto, cage + off + offsetof(ChObjectCell, proto), 4);
                if (objProto == 0) return 0;
                e = &vm->megaGetCache[CH_MEGA_GET_INDEX(hdr.extra ^ objProto, globalAtom)];
                ke = e->kindEpoch;
                if (e->shapeId != hdr.extra || e->atomId != globalAtom || (ke >> 8) != vm->picEpoch) return 0;
            }
            const uint32_t kind = ke & 0xffu;
            int ret = 1;
            if (kind == CH_PIC_OWN_INLINE) {
                uint32_t sv;
                memcpy(&sv, cage + off + sizeof(ChObjectCell) + (size_t)e->slot * 4u, 4);
                *outVal = ch_unpack_sv(cage, sv);
            } else if (kind == CH_PIC_OWN_OVERFLOW) {
                uint32_t ovfOff;
                memcpy(&ovfOff, cage + off + offsetof(ChObjectCell, overflow), 4);
                if (ovfOff == 0) return 0;
                uint32_t sv;
                memcpy(&sv, cage + ovfOff + sizeof(ChSmallValueArrayCell) + (size_t)e->slot * 4u, 4);
                *outVal = ch_unpack_sv(cage, sv);
            } else if (kind == CH_PIC_PROTO_METHOD) {
                uint32_t objProto;
                memcpy(&objProto, cage + off + offsetof(ChObjectCell, proto), 4);
                if (e->aux == 0 || objProto != e->aux) return 0;
                *outVal = CH_PTAG_CLOSURE | (uint64_t)e->slot;
            } else if (kind == CH_PIC_PROTO_INLINE) {
                uint32_t objProto;
                memcpy(&objProto, cage + off + offsetof(ChObjectCell, proto), 4);
                if (e->aux == 0 || objProto != e->aux) return 0;
                ChCellHeader hh;
                memcpy(&hh, cage + objProto, sizeof(hh));
                if (hh.kind != CH_CELL_OBJECT || hh.extra != e->holderShape) return 0;
                uint32_t sv;
                memcpy(&sv, cage + objProto + sizeof(ChObjectCell) + (size_t)e->slot * 4u, 4);
                *outVal = ch_unpack_sv(cage, sv);
            } else if (kind == CH_PIC_PROTO_DEEP_INLINE) {
                uint32_t objProto;
                memcpy(&objProto, cage + off + offsetof(ChObjectCell, proto), 4);
                if (e->aux == 0 || objProto != e->aux) return 0;
                uint32_t hops = e->slot >> 16;
                uint32_t hSlot = e->slot & 0xffffu;
                uint32_t holder = objProto;
                while (hops > 0 && holder != 0) {
                    memcpy(&holder, cage + holder + offsetof(ChObjectCell, proto), 4);
                    hops--;
                }
                if (holder == 0) return 0;
                ChCellHeader hh;
                memcpy(&hh, cage + holder, sizeof(hh));
                if (hh.kind != CH_CELL_OBJECT || hh.extra != e->holderShape) return 0;
                uint32_t sv;
                memcpy(&sv, cage + holder + sizeof(ChObjectCell) + (size_t)hSlot * 4u, 4);
                *outVal = ch_unpack_sv(cage, sv);
            } else if (kind == CH_PIC_PROTO_OVERFLOW) {
                uint32_t objProto;
                memcpy(&objProto, cage + off + offsetof(ChObjectCell, proto), 4);
                if (e->aux == 0 || objProto != e->aux) return 0;
                uint32_t hops = e->slot >> 16;
                uint32_t ovfIdx = e->slot & 0xffffu;
                uint32_t holder = objProto;
                while (hops > 0 && holder != 0) {
                    memcpy(&holder, cage + holder + offsetof(ChObjectCell, proto), 4);
                    hops--;
                }
                if (holder == 0) return 0;
                ChCellHeader hh;
                memcpy(&hh, cage + holder, sizeof(hh));
                if (hh.kind != CH_CELL_OBJECT || hh.extra != e->holderShape) return 0;
                uint32_t ovfOff;
                memcpy(&ovfOff, cage + holder + offsetof(ChObjectCell, overflow), 4);
                if (ovfOff == 0) return 0;
                uint32_t ovfLen;
                memcpy(&ovfLen, cage + ovfOff + offsetof(ChSmallValueArrayCell, len), 4);
                if (ovfIdx >= ovfLen) return 0;
                uint32_t sv;
                memcpy(&sv, cage + ovfOff + sizeof(ChSmallValueArrayCell) + (size_t)ovfIdx * 4u, 4);
                *outVal = ch_unpack_sv(cage, sv);
            } else if (kind == CH_PIC_OWN_ACCESSOR) {
                uint64_t accVal;
                if (!ch_mega_read_obj_slot(cage, off, hdr.aux, e->slot, &accVal)) return 0;
                ret = ch_mega_read_getter(cage, accVal, outVal);
                if (ret == 0) return 0;
            } else if (kind == CH_PIC_PROTO_SLOT_ACCESSOR || kind == CH_PIC_PROTO_DEEP_ACCESSOR) {
                uint32_t holder;
                memcpy(&holder, cage + off + offsetof(ChObjectCell, proto), 4);
                if (e->aux == 0 || holder != e->aux) return 0;
                uint32_t slot = e->slot;
                if (kind == CH_PIC_PROTO_DEEP_ACCESSOR) {
                    for (uint32_t hops = slot >> 16; hops > 0 && holder != 0; hops--) {
                        memcpy(&holder, cage + holder + offsetof(ChObjectCell, proto), 4);
                    }
                    if (holder == 0) return 0;
                    slot &= 0xffffu;
                }
                ChCellHeader hh;
                memcpy(&hh, cage + holder, sizeof(hh));
                if (hh.kind != CH_CELL_OBJECT || hh.extra != e->holderShape) return 0;
                uint64_t accVal;
                if (!ch_mega_read_obj_slot(cage, holder, hh.aux, slot, &accVal)) return 0;
                ret = ch_mega_read_getter(cage, accVal, outVal);
                /* The readers of a ChPic4 do not know this kind. */
                if (ret == 0 || kind == CH_PIC_PROTO_DEEP_ACCESSOR) return ret;
            } else {
                return 0;
            }
            if (ic != NULL && !ch_pic_fields_have_dict_shape(e->shapeId, ke, e->slot, e->aux) &&
                ((ic->entries[3].kindEpoch & 0xffu) == CH_PIC_EMPTY || (ic->entries[3].kindEpoch >> 8) != vm->picEpoch)) {
                uint32_t epoch = vm->picEpoch;
                if ((ic->entries[0].kindEpoch >> 8) != epoch) {
                    ic->entries[0].shapeId = e->shapeId;
                    ic->entries[0].aux = e->aux;
                    ic->entries[0].slot = e->slot;
                    ic->entries[0].kindEpoch = ke;
                    ic->entries[1].kindEpoch = 0u;
                    ic->entries[2].kindEpoch = 0u;
                    ic->entries[3].kindEpoch = 0u;
                } else {
                    for (int pi = 0; pi < 4; pi++) {
                        uint32_t pke = ic->entries[pi].kindEpoch;
                        if ((pke & 0xffu) == CH_PIC_EMPTY || (pke >> 8) != epoch) {
                            ic->entries[pi].shapeId = e->shapeId;
                            ic->entries[pi].aux = e->aux;
                            ic->entries[pi].slot = e->slot;
                            ic->entries[pi].kindEpoch = ke;
                            break;
                        }
                        if (ic->entries[pi].shapeId == e->shapeId && pke == ke && ic->entries[pi].aux == e->aux) {
                            break;
                        }
                    }
                }
            }
            return ret;
        }
        if (hdr.kind == CH_CELL_NATIVE_FN && (hdr.flags & CH_FLAG_JSI_HOST_FN) == 0) {
            uint32_t propsOff;
            memcpy(&propsOff, cage + off + offsetof(ChNativeFnCell, hostId), 4);
            if (propsOff == 0) return 0;
            ChCellHeader ph;
            memcpy(&ph, cage + propsOff, sizeof(ph));
            if (ph.kind != CH_CELL_OBJECT) return 0;
            const uint32_t keyShape = ph.extra | CH_MEGA_NFN_PROPS_BIT;
            const ChMegaGetEntry *e = &vm->megaGetCache[CH_MEGA_GET_INDEX(keyShape, globalAtom)];
            const uint32_t ke = e->kindEpoch;
            if (e->shapeId != keyShape || e->atomId != globalAtom || (ke >> 8) != vm->picEpoch) return 0;
            const uint32_t kind = ke & 0xffu;
            if (kind == CH_PIC_OWN_INLINE) {
                uint32_t sv;
                memcpy(&sv, cage + propsOff + sizeof(ChObjectCell) + (size_t)e->slot * 4u, 4);
                *outVal = ch_unpack_sv(cage, sv);
                ch_mega_backfill_pic(ic, vm->picEpoch, ph.extra, (vm->picEpoch << 8) | CH_PIC_FN_OWN_INLINE, e->slot, propsOff);
                return 1;
            }
            if (kind == CH_PIC_OWN_OVERFLOW) {
                uint32_t ovfOff;
                memcpy(&ovfOff, cage + propsOff + offsetof(ChObjectCell, overflow), 4);
                if (ovfOff == 0) return 0;
                uint32_t sv;
                memcpy(&sv, cage + ovfOff + sizeof(ChSmallValueArrayCell) + (size_t)e->slot * 4u, 4);
                *outVal = ch_unpack_sv(cage, sv);
                ch_mega_backfill_pic(ic, vm->picEpoch, ph.extra, (vm->picEpoch << 8) | CH_PIC_FN_OWN_INLINE, (uint32_t)ph.aux + e->slot, propsOff);
                return 1;
            }
            return 0;
        }
        if (hdr.kind == CH_CELL_ARRAY) {
            ChArrayCell arr;
            memcpy(&arr, cage + off, sizeof(arr));
            const int hasExpando = (hdr.flags & CH_FLAG_ARRAY_HAS_PROPS) != 0;
            if (hasExpando) {
                const int own = ch_mega_get_array_expando(vm, cage, arr.storage, globalAtom, outVal);
                if (own >= 0) return own;
            }
            const ChMegaGetEntry *e = &vm->megaGetCache[CH_MEGA_GET_INDEX(CH_MEGA_SHAPE_ARRAY_PROTO, globalAtom)];
            const uint32_t ke = e->kindEpoch;
            if (e->shapeId != CH_MEGA_SHAPE_ARRAY_PROTO || e->atomId != globalAtom || (ke >> 8) != vm->picEpoch ||
                (ke & 0xffu) != CH_PIC_PROTO_INLINE || e->aux == 0) return 0;
            if (arr.proto != e->aux) return 0;
            ChCellHeader hh;
            memcpy(&hh, cage + arr.proto, sizeof(hh));
            if (hh.kind != CH_CELL_OBJECT || hh.extra != e->holderShape) return 0;
            if (!ch_mega_read_obj_slot(cage, arr.proto, hh.aux, e->slot, outVal)) return 0;
            /* A ChPic4 entry for arrays is only for arrays without an expando object. */
            if (!hasExpando) {
                ch_mega_backfill_pic(ic, vm->picEpoch, e->holderShape, (vm->picEpoch << 8) | CH_PIC_ARRAY_PROTO_INLINE, e->slot, arr.proto);
            }
            return 1;
        }
        return 0;
    }
    if (ch_is_string(objVal)) {
        const ChMegaGetEntry *e = &vm->megaGetCache[CH_MEGA_GET_INDEX(CH_MEGA_SHAPE_STRING_PROTO, globalAtom)];
        const uint32_t ke = e->kindEpoch;
        if (e->shapeId != CH_MEGA_SHAPE_STRING_PROTO || e->atomId != globalAtom || (ke >> 8) != vm->picEpoch ||
            (ke & 0xffu) != CH_PIC_PROTO_INLINE || e->aux == 0 || vm->stringProto != e->aux) return 0;
        ChCellHeader hh;
        memcpy(&hh, cage + e->aux, sizeof(hh));
        if (hh.kind != CH_CELL_OBJECT || hh.extra != e->holderShape) return 0;
        if (!ch_mega_read_obj_slot(cage, e->aux, hh.aux, e->slot, outVal)) return 0;
        ch_mega_backfill_pic(ic, vm->picEpoch, e->holderShape, (vm->picEpoch << 8) | CH_PIC_STRING_PROTO_INLINE, e->slot, e->aux);
        return 1;
    }
    if (ch_is_closure(objVal)) {
        const uint32_t off = ch_as_ptr(objVal);
        if (off == 0) return 0;
        ChClosureCell cl;
        memcpy(&cl, cage + off, sizeof(cl));
        if (cl.pad != 0) {
            ChCellHeader ph;
            memcpy(&ph, cage + cl.pad, sizeof(ph));
            if (ph.kind != CH_CELL_OBJECT) return 0;
            const uint32_t keyShape = ph.extra | CH_MEGA_NFN_PROPS_BIT;
            const ChMegaGetEntry *e = &vm->megaGetCache[CH_MEGA_GET_INDEX(keyShape, globalAtom)];
            const uint32_t ke = e->kindEpoch;
            if (e->shapeId != keyShape || e->atomId != globalAtom || (ke >> 8) != vm->picEpoch) return 0;
            const uint32_t kind = ke & 0xffu;
            if (kind == CH_PIC_OWN_INLINE) {
                uint32_t sv;
                memcpy(&sv, cage + cl.pad + sizeof(ChObjectCell) + (size_t)e->slot * 4u, 4);
                *outVal = ch_unpack_sv(cage, sv);
                ch_mega_backfill_pic(ic, vm->picEpoch, ph.extra, (vm->picEpoch << 8) | CH_PIC_FN_OWN_INLINE, e->slot, cl.pad);
                return 1;
            }
            if (kind == CH_PIC_OWN_OVERFLOW) {
                uint32_t ovfOff;
                memcpy(&ovfOff, cage + cl.pad + offsetof(ChObjectCell, overflow), 4);
                if (ovfOff == 0) return 0;
                uint32_t sv;
                memcpy(&sv, cage + ovfOff + sizeof(ChSmallValueArrayCell) + (size_t)e->slot * 4u, 4);
                *outVal = ch_unpack_sv(cage, sv);
                ch_mega_backfill_pic(ic, vm->picEpoch, ph.extra, (vm->picEpoch << 8) | CH_PIC_FN_OWN_INLINE, (uint32_t)ph.aux + e->slot, cl.pad);
                return 1;
            }
            return 0;
        }
        if (vm->functionProto == 0) return 0;
        const uint32_t denseId = ch_resolve_dense_fn_id(vm, cl.header.extra);
        if (denseId != UINT32_MAX) {
            const ChFuncMeta *cfm = &vm->funcs[denseId];
            if ((cfm->pad0 & CH_FUNC_FLAG_PLAIN_FN_PROTO) == 0 ||
                (cfm->pad1 & CH_FUNC_PAD1_REALM_MASK) != (uint16_t)vm->padFast) return 0;
        } else {
            const uint32_t rawFnId = cl.header.extra;
            if (vm->mappedFuncTable == NULL || rawFnId < vm->mappedBaseFnId ||
                vm->mappedRealmPad != vm->padFast) return 0;
            const uint32_t localId = rawFnId - vm->mappedBaseFnId;
            if (localId >= vm->mappedFuncCount) return 0;
            if (!ch_mapped_is_plain_fn(vm, localId)) return 0;
        }
        const ChMegaGetEntry *e = &vm->megaGetCache[CH_MEGA_GET_INDEX(CH_MEGA_SHAPE_CLOSURE_PROTO, globalAtom)];
        const uint32_t ke = e->kindEpoch;
        if (e->shapeId != CH_MEGA_SHAPE_CLOSURE_PROTO || e->atomId != globalAtom || (ke >> 8) != vm->picEpoch ||
            (ke & 0xffu) != CH_PIC_PROTO_INLINE || e->aux != vm->functionProto) return 0;
        ChCellHeader hh;
        memcpy(&hh, cage + e->aux, sizeof(hh));
        if (hh.kind != CH_CELL_OBJECT || hh.extra != e->holderShape) return 0;
        if (!ch_mega_read_obj_slot(cage, e->aux, hh.aux, e->slot, outVal)) return 0;
        ch_mega_backfill_pic(ic, vm->picEpoch, e->holderShape, (vm->picEpoch << 8) | CH_PIC_CLOSURE_PROTO_INLINE, e->slot, e->aux);
        return 1;
    }
    return 0;
}

/* Puts `sv` in slot `idx` of the overflow array of the plain object at `off`, which gets the shape `newShape`. Makes or
 * grows the array in the nursery (or in the direct old-space window). Returns 0, with nothing changed, when the array
 * must grow and the nursery is full (or under gcStress). */
static CH_NOINLINE CH_UNUSED int ch_add_overflow_slot(ChVmState *vm, uint32_t off, uint32_t newShape, uint32_t idx, uint32_t sv) {
    uint8_t *const cage = vm->cageBase;
    ChObjectCell oc;
    memcpy(&oc, cage + off, sizeof(oc));
    ChSmallValueArrayCell ov = { { 0 }, 0u, 0u };
    if (oc.overflow != 0u) memcpy(&ov, cage + oc.overflow, sizeof(ov));
    uint32_t dst = oc.overflow;
    if (dst == 0u || idx >= ov.header.extra) {
        uint32_t cap = ov.header.extra < 4u ? 8u : ov.header.extra * 2u;
        if (cap <= idx) cap = idx + 4u;
        const uint32_t sz = (uint32_t)((sizeof(ChSmallValueArrayCell) + (size_t)cap * 4u + 7u) & ~(size_t)7u);
        dst = vm->nurseryPtr;
        if (vm->gcStress != 0u || dst + sz > vm->nurseryEnd || dst + sz < dst) return 0;
        vm->nurseryPtr = dst + sz;
        const ChSmallValueArrayCell cell = { { CH_CELL_SV_ARRAY, vm->allocFlags, 0u, cap }, ov.len, 0u };
        memcpy(cage + dst, &cell, sizeof(cell));
        uint32_t *slots = (uint32_t *)(cage + dst + sizeof(ChSmallValueArrayCell));
        if (ov.len > 0u) memcpy(slots, cage + oc.overflow + sizeof(ChSmallValueArrayCell), (size_t)ov.len * 4u);
        for (uint32_t i = ov.len; i < cap; i++) slots[i] = CH_SV_UNDEFINED;
        oc.overflow = dst;
    }
    uint32_t *slots = (uint32_t *)(cage + dst + sizeof(ChSmallValueArrayCell));
    for (uint32_t i = ov.len; i < idx; i++) slots[i] = CH_SV_UNDEFINED;
    slots[idx] = sv;
    if (idx >= ov.len) {
        const uint32_t len = idx + 1u;
        memcpy(cage + dst + offsetof(ChSmallValueArrayCell, len), &len, 4);
    }
    oc.header.extra = newShape;
    memcpy(cage + off, &oc, sizeof(oc));
    ch_check_write_barrier(vm, dst, sv);
    ch_check_write_barrier(vm, off, CH_STAG_OBJECT | dst);
    return 1;
}

/* Property `slot` of the object at `off` is in the overflow array. When a constructor of the object runs, later objects
 * from that new.target get enough inline slots for it (ChFuncMeta.ctorInlineCap), so their property adds and reads stay
 * on the inline paths. The write can be in the constructor or in a function that it calls: the prototype of the object
 * shows which of the last frames is the constructor. */
// @ref LLP 0003#inline-slots-of-constructors -- the count for the first object does not see all writes
static inline void ch_note_ctor_overflow(const ChVmState *vm, uint32_t off, uint32_t slot) {
    uint32_t proto;
    memcpy(&proto, vm->cageBase + off + offsetof(ChObjectCell, proto), 4);
    if (proto == 0u || proto == vm->objectProto) return;
    const ChCallFrame *fp = vm->fp;
    for (uint32_t depth = 0; fp != NULL && fp >= vm->frames && depth < 4u; depth++, fp--) {
        const uint32_t ntOff = ch_is_closure(fp->newTarget) ? ch_as_ptr(fp->newTarget) : 0u;
        if (ntOff == 0u) continue;
        ChClosureCell nt;
        memcpy(&nt, vm->cageBase + ntOff, sizeof(nt));
        if (nt.env != proto) continue;
        const uint32_t fnId = ch_resolve_dense_fn_id(vm, nt.header.extra);
        if (fnId == UINT32_MAX) return;
        ChFuncMeta *fm = &vm->funcs[fnId];
        uint32_t want = (slot + 4u) & ~3u;
        if (want > CH_CTOR_INLINE_MAX) want = CH_CTOR_INLINE_MAX;
        if (fm->pad1 != 0u && want > fm->ctorInlineCap) fm->ctorInlineCap = (uint16_t)want;
        return;
    }
}

/* A [[Set]] that adds a property to the plain object at `off` in the overflow array
 * (CH_PIC_ADD_OVERFLOW): newShape is the shape after the add, packedSlot is
 * (inline capacity << 16) | overflow index, and protoGuard the prototype that the entry is for. The
 * caller compared the shape and the epoch. Returns 0, with nothing changed, when the Swift path must run. */
static CH_NOINLINE CH_UNUSED int ch_add_overflow_prop(ChVmState *vm, uint32_t off, uint32_t newShape, uint32_t packedSlot, uint32_t protoGuard, uint64_t val) {
    ChObjectCell oc;
    memcpy(&oc, vm->cageBase + off, sizeof(oc));
    if (vm->gcStress != 0 || off == vm->globalObj || oc.header.aux != (packedSlot >> 16) || oc.proto != protoGuard ||
        (oc.header.flags & (CH_FLAG_FROZEN | CH_FLAG_ARGUMENTS | CH_FLAG_NON_EXTENSIBLE | CH_FLAG_PROTO_HOLDER)) != 0) {
        return 0;
    }
    const uint32_t idx = packedSlot & 0xffffu;
    const uint32_t savedNursery = vm->nurseryPtr;
    uint32_t sv;
    if (!ch_try_pack_sv_fast(vm, val, &sv)) return 0;
    if (!ch_add_overflow_slot(vm, off, newShape, idx, sv)) {
        vm->nurseryPtr = savedNursery;
        return 0;
    }
    ch_note_ctor_overflow(vm, off, (uint32_t)oc.header.aux + idx);
    return 1;
}

/* Shared megamorphic / Cold-tier / Symbol property write cache keyed by (shapeId, globalAtom). */
static inline int ch_mega_set_fast(ChVmState *vm, uint64_t objVal, uint32_t globalAtom, uint64_t val, int isDefine, ChPic4 *ic) {
    if (!ch_is_object(objVal) || vm->megaSetCache == NULL || globalAtom == 0u) return 0;
    const uint32_t off = ch_as_ptr(objVal);
    if (off == 0 || off == vm->arrayProto) return 0;
    uint8_t *cage = vm->cageBase;
    ChCellHeader hdr;
    memcpy(&hdr, cage + off, sizeof(hdr));
    if (hdr.kind != CH_CELL_OBJECT || (hdr.flags & (CH_FLAG_FROZEN | CH_FLAG_ARGUMENTS | CH_FLAG_PROTO_HOLDER)) != 0) return 0;
    const ChMegaSetEntry *e = &vm->megaSetCache[CH_MEGA_SET_INDEX(hdr.extra, globalAtom)];
    const uint32_t ke = e->kindEpoch;
    if (e->shapeId != hdr.extra || e->atomId != globalAtom || (ke >> 8) != vm->picEpoch) return 0;
    const uint32_t kind = ke & 0xffu;
    if (kind == CH_PIC_OWN_INLINE) {
        if (isDefine && e->pad == 0) return 0;
        uint32_t sv;
        if (!ch_try_pack_sv_fast(vm, val, &sv)) return 0;
        memcpy(cage + off + sizeof(ChObjectCell) + (size_t)e->slot * 4u, &sv, 4);
        ch_check_write_barrier(vm, off, sv);
    } else if (kind == CH_PIC_OWN_OVERFLOW) {
        if (isDefine && e->pad == 0) return 0;
        uint32_t ovfOff;
        memcpy(&ovfOff, cage + off + offsetof(ChObjectCell, overflow), 4);
        if (ovfOff == 0) return 0;
        uint32_t sv;
        if (!ch_try_pack_sv_fast(vm, val, &sv)) return 0;
        memcpy(cage + ovfOff + sizeof(ChSmallValueArrayCell) + (size_t)e->slot * 4u, &sv, 4);
        ch_check_write_barrier(vm, ovfOff, sv);
    } else if (kind == CH_PIC_ADD_INLINE) {
        if ((!isDefine && e->pad != CH_MEGA_SET_DEFINE_KEY) || e->slot >= hdr.aux ||
            (hdr.flags & (CH_FLAG_NON_EXTENSIBLE | CH_FLAG_PROTO_HOLDER)) != 0 || off == vm->globalObj) return 0;
        uint32_t sv;
        if (!ch_try_pack_sv_fast(vm, val, &sv)) return 0;
        memcpy(cage + off + sizeof(ChObjectCell) + (size_t)e->slot * 4u, &sv, 4);
        hdr.extra = e->aux;
        memcpy(cage + off, &hdr, sizeof(hdr));
        if (__builtin_expect((hdr.flags & (CH_FLAG_OLD_GEN | CH_FLAG_REMEMBERED)) == CH_FLAG_OLD_GEN && ch_sv_is_barrier_ptr(vm->barrierLimit, sv), 0)) {
            ch_record_write_barrier(vm, off, hdr.flags, sv);
        }
    } else if (kind == CH_PIC_ADD_INLINE_PROTO) {
        if ((hdr.flags & (CH_FLAG_NON_EXTENSIBLE | CH_FLAG_PROTO_HOLDER)) != 0 || off == vm->globalObj) return 0;
        uint32_t objProto;
        memcpy(&objProto, cage + off + offsetof(ChObjectCell, proto), 4);
        if (objProto != e->aux) return 0;
        uint32_t slot = CH_PIC_ADD_PROTO_SLOT(e->slot);
        uint32_t newShape = CH_PIC_ADD_PROTO_SHAPE(e->slot);
        if (slot >= hdr.aux) return 0;
        uint32_t sv;
        if (!ch_try_pack_sv_fast(vm, val, &sv)) return 0;
        memcpy(cage + off + sizeof(ChObjectCell) + (size_t)slot * 4u, &sv, 4);
        hdr.extra = newShape;
        memcpy(cage + off, &hdr, sizeof(hdr));
        if (__builtin_expect((hdr.flags & (CH_FLAG_OLD_GEN | CH_FLAG_REMEMBERED)) == CH_FLAG_OLD_GEN && ch_sv_is_barrier_ptr(vm->barrierLimit, sv), 0)) {
            ch_record_write_barrier(vm, off, hdr.flags, sv);
        }
    } else if (kind == CH_PIC_ADD_OVERFLOW) {
        /* The readers of a ChPic4 do not know this kind. */
        return ch_add_overflow_prop(vm, off, e->aux, e->slot, e->pad, val);
    } else {
        return 0;
    }
    if (ic != NULL && !ch_pic_fields_have_dict_shape(e->shapeId, ke, e->slot, e->aux)) {
        uint32_t epoch = vm->picEpoch;
        if ((ic->entries[0].kindEpoch >> 8) != epoch) {
            ic->entries[0].shapeId = e->shapeId;
            ic->entries[0].aux = e->aux;
            ic->entries[0].slot = e->slot;
            ic->entries[0].kindEpoch = ke;
            ic->entries[1].kindEpoch = 0u;
            ic->entries[2].kindEpoch = 0u;
            ic->entries[3].kindEpoch = 0u;
        } else {
            for (int pi = 0; pi < 4; pi++) {
                uint32_t pke = ic->entries[pi].kindEpoch;
                if ((pke & 0xffu) == CH_PIC_EMPTY || (pke >> 8) != epoch) {
                    ic->entries[pi].shapeId = e->shapeId;
                    ic->entries[pi].aux = e->aux;
                    ic->entries[pi].slot = e->slot;
                    ic->entries[pi].kindEpoch = ke;
                    break;
                }
                if (ic->entries[pi].shapeId == e->shapeId && pke == ke && ic->entries[pi].aux == e->aux) {
                    break;
                }
            }
        }
    }
    return 1;
}
#endif /* !defined(CH_AOT_MODULE) */

static inline int ch_is_symbol_val(const uint8_t *cage, uint64_t val) {
    if (!ch_is_cell(val)) return 0;
    uint32_t off = ch_as_ptr(val);
    if (off == 0) return 0;
    ChCellHeader hdr;
    memcpy(&hdr, cage + off, sizeof(hdr));
    return hdr.kind == CH_CELL_SYMBOL;
}

static inline int ch_is_bigint_val(const uint8_t *cage, uint64_t val) {
    if (!ch_is_cell(val)) return 0;
    uint32_t off = ch_as_ptr(val);
    if (off == 0) return 0;
    ChCellHeader hdr;
    memcpy(&hdr, cage + off, sizeof(hdr));
    return hdr.kind == CH_CELL_BIGINT;
}

/* Inline fast-path BigInt strict value equality (=== / !==) without Swift FFI */
static inline int ch_bigint_eq_fast(const uint8_t *cage, uint64_t a, uint64_t b) {
    if (a == b) return 1;
    if (!ch_is_cell(a) || !ch_is_cell(b)) return 0;
    uint32_t oa = ch_as_ptr(a), ob = ch_as_ptr(b);
    if (oa == 0 || ob == 0) return oa == ob;
    ChCellHeader ha, hb;
    memcpy(&ha, cage + oa, sizeof(ha));
    memcpy(&hb, cage + ob, sizeof(hb));
    if (ha.kind != CH_CELL_BIGINT || hb.kind != CH_CELL_BIGINT) return 0;
    if (ha.aux != hb.aux || ha.extra != hb.extra) return 0;
    uint32_t n = ha.extra;
    if (n == 0) return 1;
    if (__builtin_expect(n == 1u, 1)) {
        uint64_t la, lb;
        memcpy(&la, cage + oa + sizeof(ChBigIntCell), 8u);
        memcpy(&lb, cage + ob + sizeof(ChBigIntCell), 8u);
        return la == lb ? 1 : 0;
    }
    return memcmp(cage + oa + sizeof(ChBigIntCell), cage + ob + sizeof(ChBigIntCell), (size_t)n * 8u) == 0 ? 1 : 0;
}

/* Zero-allocation typeof using pre-interned old-gen strings on ChVmState */
static inline uint64_t ch_typeof_fast(const ChVmState *vm, const uint8_t *cage, uint64_t val) {
    if (ch_is_number(val)) return vm->typeofNumber;
    if (val == CH_ETAG_UNDEFINED) return vm->typeofUndefined;
    if (val == CH_ETAG_FALSE || val == CH_ETAG_TRUE) return vm->typeofBoolean;
    if (val == CH_ETAG_NULL) return vm->typeofObject;
    if (ch_is_string(val)) return vm->typeofString;
    if (ch_is_closure(val)) return vm->typeofFunction;
    if (ch_is_cell(val)) {
        uint32_t off = ch_as_ptr(val);
        if (off != 0) {
            ChCellHeader hdr;
            memcpy(&hdr, cage + off, sizeof(hdr));
            if (hdr.kind == CH_CELL_SYMBOL) return vm->typeofSymbol;
            if (hdr.kind == CH_CELL_BIGINT) return vm->typeofBigInt;
        }
        return vm->typeofUndefined;
    }
    if (ch_is_object(val)) {
        uint32_t off = ch_as_ptr(val);
        if (off != 0) {
            if (__builtin_expect(off == vm->functionProto, 0)) return vm->typeofFunction;
            if (__builtin_expect(vm->allFunctionProtoCount > 0, 0)) {
                for (uint32_t i = 0; i < vm->allFunctionProtoCount; i++) {
                    if (vm->allFunctionProtos[i] == off) return vm->typeofFunction;
                }
            }
            ChCellHeader hdr;
            memcpy(&hdr, cage + off, sizeof(hdr));
            if (hdr.kind == CH_CELL_NATIVE_FN) return vm->typeofFunction;
            if (hdr.kind == CH_CELL_PROXY) {
                return (hdr.aux & CH_PROXY_CALLABLE) ? vm->typeofFunction : vm->typeofObject;
            }
        }
        return vm->typeofObject;
    }
    return vm->typeofUndefined;
}

/* Inline fast-path string equality (strict === / !==) without Swift FFI */
static inline int ch_str_eq_fast(const uint8_t *cage, uint64_t a, uint64_t b) {
    if (a == b) return 1;
    if (!ch_is_string(a) || !ch_is_string(b)) return 0;
    uint32_t oa = ch_as_ptr(a), ob = ch_as_ptr(b);
    if (oa == 0 || ob == 0) return oa == ob;
    ChCellHeader ha, hb;
    memcpy(&ha, cage + oa, sizeof(ha));
    memcpy(&hb, cage + ob, sizeof(hb));
    uint32_t la = ha.extra, lb = hb.extra;
    if (la != lb) return 0;
    if (la == 0) return 1;
    if (__builtin_expect(ha.kind == CH_CELL_STRING_INLINE && hb.kind == CH_CELL_STRING_INLINE && la <= 8u, 1)) {
        uint64_t wa, wb;
        memcpy(&wa, cage + oa + sizeof(ChStringInlineCell), 8u);
        memcpy(&wb, cage + ob + sizeof(ChStringInlineCell), 8u);
        uint64_t mask = (la == 8u) ? ~UINT64_C(0) : ((UINT64_C(1) << (la * 8u)) - 1u);
        return ((wa ^ wb) & mask) == 0 ? 1 : 0;
    }
    const uint8_t *pa = NULL, *pb = NULL;
    if (ha.kind == CH_CELL_STRING_INLINE) {
        pa = cage + oa + sizeof(ChStringInlineCell);
    } else if (ha.kind == CH_CELL_STRING_EXT) {
        ChStringExternalCell ea; memcpy(&ea, cage + oa, sizeof(ea)); pa = ea.ptr;
    } else { return 0; }
    if (hb.kind == CH_CELL_STRING_INLINE) {
        pb = cage + ob + sizeof(ChStringInlineCell);
    } else if (hb.kind == CH_CELL_STRING_EXT) {
        ChStringExternalCell eb; memcpy(&eb, cage + ob, sizeof(eb)); pb = eb.ptr;
    } else { return 0; }
    if (pa == NULL || pb == NULL) return pa == pb;
    return memcmp(pa, pb, la) == 0 ? 1 : 0;
}

/* Computes (and lazily caches in ChString*Cell.hash) the 32-bit FNV-1a hash of a string JSValue,
 * also returning its UTF-8 byte pointer and byte length. Returns 1 on success, 0 if not a readable
 * string. hash == 0 means uncached; true hash 0 is simply recomputed. */
static inline int ch_str_hash_cached_bytes(
    uint8_t *cage,
    uint64_t strVal,
    uint32_t *outHash,
    const uint8_t **outBytes,
    uint32_t *outLen
) {
    if (__builtin_expect(!ch_is_string(strVal), 0)) return 0;
    uint32_t off = ch_as_ptr(strVal);
    if (__builtin_expect(off == 0, 0)) return 0;
    ChCellHeader hdr;
    memcpy(&hdr, cage + off, sizeof(hdr));
    const uint8_t *bytes;
    if (__builtin_expect(hdr.kind == CH_CELL_STRING_INLINE, 1)) {
        bytes = cage + off + sizeof(ChStringInlineCell);
    } else if (hdr.kind == CH_CELL_STRING_EXT) {
        memcpy(&bytes, cage + off + offsetof(ChStringExternalCell, ptr), sizeof(bytes));
        if (bytes == NULL && hdr.extra != 0u) return 0;
    } else {
        return 0;
    }
    uint32_t len = hdr.extra;
    uint32_t h;
    memcpy(&h, cage + off + offsetof(ChStringInlineCell, hash), 4);
    if (__builtin_expect(h == 0u, 0)) {
        h = 2166136261u;
        for (uint32_t i = 0; i < len; i++) {
            h ^= bytes[i];
            h *= 16777619u;
        }
        if (h != 0u) {
            memcpy(cage + off + offsetof(ChStringInlineCell, hash), &h, 4);
        }
    }
    *outHash = h;
    *outBytes = bytes;
    *outLen = len;
    return 1;
}

/* Pack up to 32 bytes of a JS string key into (keyLo..keyHi3, keyLen) for ByVal caches */
static inline int ch_byval_pack_key(
    const uint8_t *cage,
    uint64_t keyVal,
    uint64_t *outLo,
    uint64_t *outHi,
    uint64_t *outHi2,
    uint64_t *outHi3,
    uint32_t *outLen,
    uint32_t *outIdx,
    uint32_t shapeId
) {
    uint32_t kOff = ch_as_ptr(keyVal);
    if (__builtin_expect(kOff == 0, 0)) return 0;
    ChCellHeader kh;
    memcpy(&kh, cage + kOff, sizeof(kh));
    uint32_t len = kh.extra;
    if (__builtin_expect(len > 32u, 0)) return 0;
    uint64_t lo = 0, hi = 0, hi2 = 0, hi3 = 0;
    if (__builtin_expect(kh.kind == CH_CELL_STRING_INLINE, 1)) {
        const uint8_t *kp = cage + kOff + sizeof(ChStringInlineCell);
        if (__builtin_expect(len <= 8u, 1)) {
            if (len > 0) {
                uint64_t w0;
                memcpy(&w0, kp, 8u);
                lo = (len == 8u) ? w0 : (w0 & ((UINT64_C(1) << (len * 8u)) - 1u));
            }
        } else if (__builtin_expect(len <= 16u, 1)) {
            memcpy(&lo, kp, 8u);
            uint64_t w1;
            memcpy(&w1, kp + 8u, 8u);
            uint32_t rem = len - 8u;
            hi = (rem == 8u) ? w1 : (w1 & ((UINT64_C(1) << (rem * 8u)) - 1u));
        } else if (len <= 24u) {
            memcpy(&lo, kp, 8u);
            memcpy(&hi, kp + 8u, 8u);
            uint64_t w2;
            memcpy(&w2, kp + 16u, 8u);
            uint32_t rem = len - 16u;
            hi2 = (rem == 8u) ? w2 : (w2 & ((UINT64_C(1) << (rem * 8u)) - 1u));
        } else {
            memcpy(&lo, kp, 8u);
            memcpy(&hi, kp + 8u, 8u);
            memcpy(&hi2, kp + 16u, 8u);
            uint64_t w3;
            memcpy(&w3, kp + 24u, 8u);
            uint32_t rem = len - 24u;
            hi3 = (rem == 8u) ? w3 : (w3 & ((UINT64_C(1) << (rem * 8u)) - 1u));
        }
    } else if (kh.kind == CH_CELL_STRING_EXT) {
        ChStringExternalCell ke; memcpy(&ke, cage + kOff, sizeof(ke));
        const uint8_t *kp = ke.ptr;
        if (kp == NULL && len > 0) return 0;
        uint64_t tmp[4] = { 0, 0, 0, 0 };
        if (len > 0) memcpy(tmp, kp, len);
        lo = tmp[0]; hi = tmp[1]; hi2 = tmp[2]; hi3 = tmp[3];
    } else {
        return 0;
    }
    *outLo = lo;
    *outHi = hi;
    *outHi2 = hi2;
    *outHi3 = hi3;
    *outLen = len;
    uint64_t folded = lo ^ hi ^ hi2 ^ hi3;
    uint32_t h = (uint32_t)((folded ^ (folded >> 32)) * 2654435761u) ^ (shapeId * 2246822519u) ^ len;
    *outIdx = (h ^ (h >> 16)) & CH_BYVAL_CACHE_MASK;
    return 1;
}

static inline int ch_byval_pack_key16(const uint8_t *cage, uint64_t keyVal, uint64_t *outLo, uint64_t *outHi, uint32_t *outLen, uint32_t *outIdx, uint32_t shapeId) {
    uint64_t hi2, hi3;
    if (!ch_byval_pack_key(cage, keyVal, outLo, outHi, &hi2, &hi3, outLen, outIdx, shapeId)) return 0;
    return *outLen <= 16u;
}

/* The ByVal caches (byValGet, byValSet) are 2-way set associative: the entry for
 * index `idx` of ch_byval_pack_key is at `idx` or at `idx ^ 1` (ch_byval_store). Returns the
 * entry for the key and shape with the current epoch, or NULL. */
static inline const ChByValEntry *ch_byval_find(const ChByValEntry *cache, uint32_t idx, uint32_t shapeId,
                                                uint64_t lo, uint64_t hi, uint64_t hi2, uint64_t hi3,
                                                uint32_t len, uint32_t epoch) {
    const ChByValEntry *e = &cache[idx];
    if (e->shapeId == shapeId &&
        ((e->keyLo ^ lo) | (e->keyHi ^ hi) | (e->keyHi2 ^ hi2) | (e->keyHi3 ^ hi3)) == 0u &&
        e->keyLen == len && (e->kindEpoch >> 8) == epoch) {
        return e;
    }
    e = &cache[idx ^ 1u];
    if (e->shapeId == shapeId &&
        ((e->keyLo ^ lo) | (e->keyHi ^ hi) | (e->keyHi2 ^ hi2) | (e->keyHi3 ^ hi3)) == 0u &&
        e->keyLen == len && (e->kindEpoch >> 8) == epoch) {
        return e;
    }
    return NULL;
}

#if !defined(CH_AOT_MODULE)
static inline int ch_byval_same_key(const ChByValEntry *a, const ChByValEntry *b) {
    return a->shapeId == b->shapeId && a->keyLo == b->keyLo && a->keyHi == b->keyHi && a->keyHi2 == b->keyHi2 && a->keyHi3 == b->keyHi3 && a->keyLen == b->keyLen;
}

/* Puts `entry` (index `idx` of ch_byval_pack_key) in its set of 2 slots, `idx` and `idx ^ 1`: over
 * the entry for the same key and shape, else in a slot whose entry has another epoch (an empty
 * slot too), else in slot `idx`, and the entry that was there moves to `idx ^ 1`. So two hot keys
 * of one set both stay cached. */
static inline void ch_byval_store(ChByValEntry *cache, uint32_t idx, const ChByValEntry *entry) {
    ChByValEntry *a = &cache[idx];
    ChByValEntry *b = &cache[idx ^ 1u];
    uint32_t epoch = entry->kindEpoch >> 8;
    if (ch_byval_same_key(a, entry)) {
        *a = *entry;
    } else if (ch_byval_same_key(b, entry)) {
        *b = *entry;
    } else if ((a->kindEpoch >> 8) != epoch) {
        *a = *entry;
    } else if ((b->kindEpoch >> 8) != epoch) {
        *b = *entry;
    } else {
        *b = *a;
        *a = *entry;
    }
}

/* The code unit at index `key` of the ASCII string `str`, as a cached one-character string (see
 * ChVmState.asciiCharStrings). Returns 0, with nothing written, for any other case: non-ASCII or
 * rope strings, a key that is not an integral Number in range, or no table yet. */
static inline int ch_ascii_string_index(const ChVmState *vm, uint64_t str, uint64_t key, uint64_t *out) {
    if ((str & CH_PTAG_MASK) != CH_PTAG_STRING || vm->asciiCharStrings == NULL || !ch_is_number(key)) return 0;
    const uint8_t *cage = vm->cageBase;
    const uint32_t off = (uint32_t)str;
    if (off == 0) return 0;
    ChCellHeader hdr;
    memcpy(&hdr, cage + off, sizeof(hdr));
    if ((hdr.flags & CH_FLAG_ASCII) == 0) return 0;
    const double d = ch_u64_to_f64(key);
    if (!(d >= 0.0 && d < (double)hdr.extra)) return 0;
    const uint32_t idx = (uint32_t)d;
    if ((double)idx != d) return 0;
    const uint8_t *bytes;
    if (hdr.kind == CH_CELL_STRING_INLINE) {
        bytes = cage + off + sizeof(ChStringInlineCell);
    } else if (hdr.kind == CH_CELL_STRING_EXT) {
        memcpy(&bytes, cage + off + offsetof(ChStringExternalCell, ptr), sizeof(bytes));
        if (bytes == NULL) return 0;
    } else {
        return 0;
    }
    const uint8_t c = bytes[idx];
    if (c >= 128u) return 0;
    const uint64_t v = vm->asciiCharStrings[c];
    if (v == 0) return 0;
    *out = v;
    return 1;
}

/* Packs `n` bytes at `p` (at most 16) as an ownKeyCache key. */
static inline int ch_ownkey_pack_bytes(const uint8_t *p, uint32_t n, uint64_t *lo, uint64_t *hi, uint32_t *len) {
    if (n > 16u) return 0;
    uint64_t l = 0, h = 0;
    if (n <= 8u) {
        if (n > 0) memcpy(&l, p, n);
    } else {
        memcpy(&l, p, 8u);
        memcpy(&h, p + 8u, n - 8u);
    }
    *lo = l;
    *hi = h;
    *len = n;
    return 1;
}

/* Packs the ASCII string `keyVal` (at most 16 bytes) as an ownKeyCache key. Returns 0 for every
 * other value. */
static inline int ch_ownkey_pack(const uint8_t *cage, uint64_t keyVal, uint64_t *lo, uint64_t *hi, uint32_t *len) {
    if ((keyVal & CH_PTAG_MASK) != CH_PTAG_STRING) return 0;
    const uint32_t off = (uint32_t)keyVal;
    if (off == 0) return 0;
    ChCellHeader kh;
    memcpy(&kh, cage + off, sizeof(kh));
    if ((kh.flags & CH_FLAG_ASCII) == 0 || kh.extra > 16u) return 0;
    const uint8_t *kp;
    if (kh.kind == CH_CELL_STRING_INLINE) {
        /* An inline string cell is padded to 8 bytes, so whole-word reads stay in the cell (as in
         * ch_byval_pack_key). */
        kp = cage + off + sizeof(ChStringInlineCell);
        const uint32_t n = kh.extra;
        uint64_t l = 0, h = 0;
        if (n > 0) {
            memcpy(&l, kp, 8u);
            if (n < 8u) l &= (UINT64_C(1) << (n * 8u)) - 1u;
        }
        if (n > 8u) {
            memcpy(&h, kp + 8u, 8u);
            if (n < 16u) h &= (UINT64_C(1) << ((n - 8u) * 8u)) - 1u;
        }
        *lo = l;
        *hi = h;
        *len = n;
        return 1;
    } else if (kh.kind == CH_CELL_STRING_EXT) {
        memcpy(&kp, cage + off + offsetof(ChStringExternalCell, ptr), sizeof(kp));
        if (kp == NULL && kh.extra > 0) return 0;
    } else {
        return 0;
    }
    return ch_ownkey_pack_bytes(kp, kh.extra, lo, hi, len);
}

static inline uint32_t ch_ownkey_index(uint64_t lo, uint64_t hi, uint32_t len, uint32_t shapeId) {
    /* The multiplications and additions alternate: with XOR alone, two keys that have the same place for
     * one shape have the same place for all shapes. */
    const uint32_t h = ((uint32_t)(lo ^ (lo >> 32) ^ hi ^ (hi >> 32)) * 2654435761u + len + shapeId) * 2246822519u;
    return (h ^ (h >> 15)) >> 8 & CH_OWNKEY_CACHE_MASK;
}

/* Whether a CH_CELL_OBJECT with shape `shapeId` has the own property with the packed key: 1 for
 * yes, 0 for no, and -1 when ownKeyCache has no answer. */
static inline int ch_ownkey_lookup(const ChVmState *vm, uint32_t shapeId, uint64_t lo, uint64_t hi, uint32_t len) {
    const ChOwnKeyEntry *e = &vm->ownKeyCache[ch_ownkey_index(lo, hi, len, shapeId)];
    if (e->state == CH_OWNKEY_EMPTY || e->shapeId != shapeId || e->keyLo != lo || e->keyHi != hi || e->keyLen != len) {
        return -1;
    }
    return e->state == CH_OWNKEY_PRESENT;
}

/* HasOwnProperty(objVal, keyVal) for a CH_CELL_OBJECT and an ASCII string key that ownKeyCache
 * answers. Returns 0, with nothing written, for every other case. */
static inline int ch_ownkey_has_own(const ChVmState *vm, uint64_t objVal, uint64_t keyVal, uint64_t *out) {
    if ((objVal & CH_PTAG_MASK) != CH_PTAG_OBJECT || vm->ownKeyCache == NULL) return 0;
    const uint8_t *cage = vm->cageBase;
    const uint32_t off = (uint32_t)objVal;
    if (off == 0) return 0;
    ChCellHeader hdr;
    memcpy(&hdr, cage + off, sizeof(hdr));
    if (hdr.kind != CH_CELL_OBJECT) return 0;
    uint64_t lo, hi;
    uint32_t len;
    if (!ch_ownkey_pack(cage, keyVal, &lo, &hi, &len)) return 0;
    const int r = ch_ownkey_lookup(vm, hdr.extra, lo, hi, len);
    if (r < 0) return 0;
    *out = r ? CH_ETAG_TRUE : CH_ETAG_FALSE;
    return 1;
}

/* `keyVal in objVal` (JSVM.hasPropertyInThrowing) for an ASCII string key and a prototype chain of
 * CH_CELL_OBJECT cells that ownKeyCache answers at every step. Returns 0, with nothing written, for
 * every other case. */
static inline int ch_ownkey_has_property(const ChVmState *vm, uint64_t keyVal, uint64_t objVal, uint64_t *out) {
    if ((objVal & CH_PTAG_MASK) != CH_PTAG_OBJECT || vm->ownKeyCache == NULL) return 0;
    const uint8_t *cage = vm->cageBase;
    uint64_t lo, hi;
    uint32_t len;
    if (!ch_ownkey_pack(cage, keyVal, &lo, &hi, &len)) return 0;
    uint32_t off = (uint32_t)objVal;
    for (uint32_t depth = 0; depth < 16u; depth++) {
        if (off == 0) return 0;
        ChObjectCell oc;
        memcpy(&oc, cage + off, sizeof(oc));
        if (oc.header.kind != CH_CELL_OBJECT) return 0;
        const int r = ch_ownkey_lookup(vm, oc.header.extra, lo, hi, len);
        if (r < 0) return 0;
        if (r > 0) {
            *out = CH_ETAG_TRUE;
            return 1;
        }
        if (oc.proto == 0) {
            *out = CH_ETAG_FALSE;
            return 1;
        }
        off = oc.proto;
    }
    return 0;
}

/* Element `idx` of a CH_CELL_ARRAY when it is in dense storage. This needs no look at the expando
 * object (CH_FLAG_ARRAY_HAS_PROPS): a slot that is not CH_SV_EMPTY always has the current element.
 * @ref LLP 0001#array-element-storage -- a slot with a value is always the current element */
static inline __attribute__((always_inline)) int ch_get_array_elem_idx(const uint8_t *cage, uint32_t off, ChCellHeader hdr, uint32_t idx, uint64_t *outVal) {
    if (idx >= hdr.extra) return 0;
    uint32_t stOff;
    memcpy(&stOff, cage + off + offsetof(ChArrayCell, storage), 4);
    if (stOff == 0) return 0;
    if (hdr.aux == CH_ELEM_PACKED_DOUBLE) {
        uint32_t dlen;
        memcpy(&dlen, cage + stOff + offsetof(ChDoubleArrayCell, len), 4);
        if (idx >= dlen) return 0;
        double d;
        memcpy(&d, cage + stOff + sizeof(ChDoubleArrayCell) + (size_t)idx * 8u, 8);
        *outVal = ch_f64_to_u64(d);
        return 1;
    } else {
        uint32_t slen;
        memcpy(&slen, cage + stOff + offsetof(ChSmallValueArrayCell, len), 4);
        if (idx >= slen) return 0;
        uint32_t sv;
        memcpy(&sv, cage + stOff + sizeof(ChSmallValueArrayCell) + (size_t)idx * 4u, 4);
        if (sv == CH_SV_EMPTY) return 0;
        *outVal = ch_unpack_sv(cage, sv);
        return 1;
    }
}

/* Element `idx` of a CH_CELL_TYPED_ARRAY: undefined past the end and for a detached buffer. Returns 0
 * for the arrays of BigInts, which need an allocation. */
static inline __attribute__((always_inline)) int ch_get_typed_array_elem_idx(const uint8_t *cage, uint32_t off, uint32_t idx, uint64_t *outVal) {
    ChTypedArrayCell ta;
    memcpy(&ta, cage + off, sizeof(ta));
    if (__builtin_expect(ta.buffer == 0u, 0)) {
        *outVal = CH_ETAG_UNDEFINED;
        return 1;
    }
    ChArrayBufferCell ab;
    memcpy(&ab, cage + ta.buffer, sizeof(ab));
    uint32_t len = ta.header.extra;
    if (__builtin_expect((ab.header.flags & (CH_FLAG_DETACHED | CH_FLAG_AB_RESIZABLE)) != 0u, 0)) {
        len = ch_typed_array_live_len(cage, off);
    }
    if (__builtin_expect((idx >= len) | (ab.data == NULL), 0)) {
        *outVal = CH_ETAG_UNDEFINED;
        return 1;
    }
    return ch_typed_array_load(ta.header.aux, ab.data + ta.byteOffset, idx, outVal);
}

/* Inline fast-path indexed element read for Arrays, TypedArrays, ASCII strings, arguments, and ByVal Objects */
static inline int ch_get_elem_fast(const ChVmState *vm, const uint8_t *cage, uint64_t objVal, uint64_t keyVal, uint64_t *outVal) {
    if (!ch_is_object(objVal)) {
        return ch_ascii_string_index(vm, objVal, keyVal, outVal);
    }
    uint32_t off = ch_as_ptr(objVal);
    if (off == 0) return 0;
    if (__builtin_expect(ch_is_number(keyVal), 1)) {
        double kd = ch_u64_to_f64(keyVal);
        if (!(kd >= 0.0 && kd < 2147483647.0)) return 0;
        uint32_t idx = (uint32_t)kd;
        if ((double)idx != kd) return 0;
        ChCellHeader hdr;
        memcpy(&hdr, cage + off, sizeof(hdr));
        if (hdr.kind == CH_CELL_ARRAY) {
            return ch_get_array_elem_idx(cage, off, hdr, idx, outVal);
        } else if (hdr.kind == CH_CELL_TYPED_ARRAY) {
            return ch_get_typed_array_elem_idx(cage, off, idx, outVal);
        } else if (hdr.kind == CH_CELL_OBJECT && (hdr.flags & CH_FLAG_ARGUMENTS) != 0 && hdr.aux >= 4u && hdr.extra != 0) {
            uint32_t perKind = CH_ARGS_FAST_MAX + 1u;
            uint32_t n = (uint32_t)hdr.aux - 3u;
            int32_t argc = -1;
            if (n < perKind && (hdr.extra == vm->argsShapes[n] || hdr.extra == vm->argsShapes[perKind + n])) {
                argc = (int32_t)n;
            } else if (hdr.aux == 4u && (hdr.extra == vm->argsShapes[0] || hdr.extra == vm->argsShapes[perKind])) {
                argc = 0;
            }
            if (argc >= 0 && idx < (uint32_t)argc) {
                uint32_t sv;
                memcpy(&sv, cage + off + sizeof(ChObjectCell) + (size_t)idx * 4u, 4);
                *outVal = ch_unpack_sv(cage, sv);
                return 1;
            }
        }
        return 0;
    }
    if (ch_is_string(keyVal)) {
        ChCellHeader hdr;
        memcpy(&hdr, cage + off, sizeof(hdr));
        if (hdr.kind == CH_CELL_ARRAY) {
            uint32_t kOff = ch_as_ptr(keyVal);
            if (kOff != 0) {
                ChCellHeader kh;
                memcpy(&kh, cage + kOff, sizeof(kh));
                if (kh.kind == CH_CELL_STRING_INLINE && (kh.flags & CH_FLAG_ASCII) != 0 && kh.extra >= 1u && kh.extra <= 10u) {
                    const uint8_t *kb = cage + kOff + sizeof(ChStringInlineCell);
                    if (kh.extra == 1u) {
                        uint8_t d0 = kb[0];
                        if (d0 >= '0' && d0 <= '9') {
                            return ch_get_array_elem_idx(cage, off, hdr, (uint32_t)(d0 - '0'), outVal);
                        }
                    } else if (kb[0] >= '1' && kb[0] <= '9') {
                        uint64_t acc = (uint64_t)(kb[0] - '0');
                        int ok = 1;
                        for (uint32_t j = 1u; j < kh.extra; j++) {
                            uint8_t dj = kb[j];
                            if (dj < '0' || dj > '9') { ok = 0; break; }
                            acc = acc * 10u + (uint64_t)(dj - '0');
                        }
                        if (ok && acc < 2147483647u) {
                            return ch_get_array_elem_idx(cage, off, hdr, (uint32_t)acc, outVal);
                        }
                    }
                }
            }
            return 0;
        }
        if (vm->byValGet != NULL && hdr.kind == CH_CELL_OBJECT && !(hdr.flags & CH_FLAG_ARGUMENTS)) {
            uint32_t shapeId = hdr.extra;
            uint64_t lo, hi, hi2, hi3; uint32_t len, cIdx;
            if (ch_byval_pack_key(cage, keyVal, &lo, &hi, &hi2, &hi3, &len, &cIdx, shapeId)) {
                const ChByValEntry *e = ch_byval_find(vm->byValGet, cIdx, shapeId, lo, hi, hi2, hi3, len, vm->picEpoch);
                if (e != NULL) {
                    uint32_t kind = e->kindEpoch & 0xffu;
                    if (kind == CH_PIC_OWN_INLINE) {
                        uint32_t sv;
                        memcpy(&sv, cage + off + sizeof(ChObjectCell) + (size_t)e->slot * 4u, 4);
                        *outVal = ch_unpack_sv(cage, sv);
                        return 1;
                    } else if (kind == CH_PIC_OWN_OVERFLOW) {
                        uint32_t ovfOff;
                        memcpy(&ovfOff, cage + off + offsetof(ChObjectCell, overflow), 4);
                        if (ovfOff != 0) {
                            uint32_t sv;
                            memcpy(&sv, cage + ovfOff + sizeof(ChSmallValueArrayCell) + (size_t)e->slot * 4u, 4);
                            *outVal = ch_unpack_sv(cage, sv);
                            return 1;
                        }
                    } else if (kind == CH_PIC_PROTO_ABSENT) {
                        uint32_t objProto;
                        memcpy(&objProto, cage + off + offsetof(ChObjectCell, proto), 4);
                        if (objProto == e->aux) {
                            if (objProto == 0) {
                                *outVal = CH_ETAG_UNDEFINED;
                                return 1;
                            }
                            ChObjectCell po;
                            memcpy(&po, cage + objProto, sizeof(po));
                            if (po.header.kind == CH_CELL_OBJECT && po.header.extra == e->pad && po.proto == 0) {
                                *outVal = CH_ETAG_UNDEFINED;
                                return 1;
                            }
                        }
                    }
                }
            }
        }
    }
    return 0;
}

/* Writes element `idx` of a CH_CELL_TYPED_ARRAY; a write past the end has no effect. Returns 0 for the arrays
 * of BigInts, for a value that is no number, and for an immutable buffer. */
static inline __attribute__((always_inline)) int ch_set_typed_array_elem_idx(const uint8_t *cage, uint32_t off, uint32_t idx, uint64_t val) {
    ChTypedArrayCell ta;
    memcpy(&ta, cage + off, sizeof(ta));
    if (ta.header.aux == CH_TA_BIGINT64 || ta.header.aux == CH_TA_BIGUINT64 || !ch_is_number(val)) return 0;
    if (ta.buffer == 0) return 1;
    ChArrayBufferCell ab;
    memcpy(&ab, cage + ta.buffer, sizeof(ab));
    uint32_t len = ta.header.extra;
    if (__builtin_expect((ab.header.flags & (CH_FLAG_DETACHED | CH_FLAG_AB_RESIZABLE)) != 0u, 0)) {
        len = ch_typed_array_live_len(cage, off);
    }
    if (idx >= len || ab.data == NULL) return 1;
    if (__builtin_expect((ab.header.aux & CH_AB_AUX_IMMUTABLE) != 0, 0)) return 0;
    return ch_typed_array_store(ta.header.aux, ab.data + ta.byteOffset, idx, ch_u64_to_f64(val));
}

/* Inline fast-path indexed element write for Arrays, TypedArrays, and ByVal string-keyed Objects */
static inline int ch_set_elem_fast(ChVmState *vm, uint64_t objVal, uint64_t keyVal, uint64_t val) {
    if (!ch_is_object(objVal)) return 0;
    uint32_t off = ch_as_ptr(objVal);
    if (off == 0) return 0;
    uint8_t *cage = vm->cageBase;
    if (__builtin_expect(ch_is_number(keyVal), 1)) {
        double kd = ch_u64_to_f64(keyVal);
        if (!(kd >= 0.0 && kd < 2147483647.0)) return 0;
        uint32_t idx = (uint32_t)kd;
        if ((double)idx != kd) return 0;
        ChCellHeader hdr;
        memcpy(&hdr, cage + off, sizeof(hdr));
        if (hdr.kind == CH_CELL_ARRAY) {
            if ((hdr.flags & (CH_FLAG_ARRAY_HAS_PROPS | CH_FLAG_FROZEN)) != 0) return 0;
            if (idx >= hdr.extra) return 0;
            uint32_t stOff;
            memcpy(&stOff, cage + off + offsetof(ChArrayCell, storage), 4);
            if (stOff == 0) return 0;
            if (hdr.aux == CH_ELEM_PACKED_DOUBLE) {
                if (!ch_is_number(val)) return 0;
                uint32_t dlen;
                memcpy(&dlen, cage + stOff + offsetof(ChDoubleArrayCell, len), 4);
                if (idx >= dlen) return 0;
                double d = ch_u64_to_f64(val);
                memcpy(cage + stOff + sizeof(ChDoubleArrayCell) + (size_t)idx * 8u, &d, 8);
                return 1;
            } else {
                uint32_t slen;
                memcpy(&slen, cage + stOff + offsetof(ChSmallValueArrayCell, len), 4);
                if (idx >= slen) return 0;
                uint32_t curSv;
                memcpy(&curSv, cage + stOff + sizeof(ChSmallValueArrayCell) + (size_t)idx * 4u, 4);
                if (curSv == CH_SV_EMPTY) return 0;
                if (__builtin_expect((hdr.flags & CH_FLAG_ARRAY_NO_DOUBLE_PROMO) == 0 && slen == hdr.extra && slen >= 8u && ch_is_non_smi_double(val), 0)) {
                    return 0; /* let Swift promote dense numeric PACKED_SV array to PACKED_DOUBLE */
                }
                uint32_t sv;
                if (!ch_try_pack_sv_fast(vm, val, &sv)) return 0;
                memcpy(cage + stOff + sizeof(ChSmallValueArrayCell) + (size_t)idx * 4u, &sv, 4);
                ch_check_write_barrier(vm, stOff, sv);
                return 1;
            }
        } else if (hdr.kind == CH_CELL_TYPED_ARRAY) {
            return ch_set_typed_array_elem_idx(cage, off, idx, val);
        }
        return 0;
    }
    if (ch_is_string(keyVal) && vm->byValSet != NULL) {
        ChCellHeader hdr;
        memcpy(&hdr, cage + off, sizeof(hdr));
        if (hdr.kind == CH_CELL_OBJECT && !(hdr.flags & (CH_FLAG_FROZEN | CH_FLAG_ARGUMENTS | CH_FLAG_PROTO_HOLDER))) {
            uint32_t shapeId = hdr.extra;
            uint64_t lo, hi, hi2, hi3; uint32_t len, cIdx;
            if (ch_byval_pack_key(cage, keyVal, &lo, &hi, &hi2, &hi3, &len, &cIdx, shapeId)) {
                const ChByValEntry *e = ch_byval_find(vm->byValSet, cIdx, shapeId, lo, hi, hi2, hi3, len, vm->picEpoch);
                if (e != NULL) {
                    uint32_t kind = e->kindEpoch & 0xffu;
                    if (kind == CH_PIC_OWN_INLINE) {
                        uint32_t sv;
                        if (!ch_try_pack_sv_fast(vm, val, &sv)) return 0;
                        memcpy(cage + off + sizeof(ChObjectCell) + (size_t)e->slot * 4u, &sv, 4);
                        ch_check_write_barrier(vm, off, sv);
                        return 1;
                    } else if (kind == CH_PIC_OWN_OVERFLOW) {
                        uint32_t ovfOff;
                        memcpy(&ovfOff, cage + off + offsetof(ChObjectCell, overflow), 4);
                        if (ovfOff != 0) {
                            uint32_t sv;
                            if (!ch_try_pack_sv_fast(vm, val, &sv)) return 0;
                            memcpy(cage + ovfOff + sizeof(ChSmallValueArrayCell) + (size_t)e->slot * 4u, &sv, 4);
                            ch_check_write_barrier(vm, ovfOff, sv);
                            return 1;
                        }
                    } else if (kind == CH_PIC_ADD_INLINE && e->slot < hdr.aux && !(hdr.flags & (CH_FLAG_NON_EXTENSIBLE | CH_FLAG_OLD_GEN | CH_FLAG_PROTO_HOLDER))) {
                        uint32_t objProto;
                        memcpy(&objProto, cage + off + offsetof(ChObjectCell, proto), 4);
                        if (objProto != e->pad) return 0;
                        uint32_t sv;
                        if (!ch_try_pack_sv_fast(vm, val, &sv)) return 0;
                        memcpy(cage + off + sizeof(ChObjectCell) + (size_t)e->slot * 4u, &sv, 4);
                        hdr.extra = e->aux;
                        memcpy(cage + off, &hdr, sizeof(hdr));
                        ch_check_write_barrier(vm, off, sv);
                        return 1;
                    } else if (kind == CH_PIC_ADD_OVERFLOW) {
                        return ch_add_overflow_prop(vm, off, e->aux, e->slot, e->pad, val);
                    }
                }
            }
        }
    }
    return 0;
}
#endif /* !defined(CH_AOT_MODULE) */

/* -------------------------------------------------------------------------
 * Inline C Nursery Bump-Pointer Allocators (zero Swift FFI on fast path)
 * ------------------------------------------------------------------------- */

static inline int ch_new_object_fast(ChVmState *vm, uint32_t inlineCap, uint64_t *outVal) {
    if (__builtin_expect(vm->gcStress != 0, 0)) return 0;
    uint32_t cap = inlineCap == 0u ? 4u : (inlineCap < 2u ? 2u : inlineCap);
    uint32_t sz = (uint32_t)(((sizeof(ChObjectCell) + (size_t)cap * 4u) + 7u) & ~7u);
    uint32_t off = vm->nurseryPtr;
    uint32_t next = off + sz;
    if (__builtin_expect(next > vm->nurseryEnd, 0)) return 0;
    vm->nurseryPtr = next;
    uint8_t *dst = vm->cageBase + off;
    ChObjectCell cell = { { CH_CELL_OBJECT, vm->allocFlags, (uint16_t)cap, 0 }, 0, vm->objectProto };
    memcpy(dst, &cell, sizeof(cell));
    uint8_t *slots = dst + sizeof(ChObjectCell);
    uint64_t undef2 = ((uint64_t)CH_SV_UNDEFINED << 32) | (uint64_t)CH_SV_UNDEFINED;
    if (__builtin_expect(cap == 4u, 1)) {
        memcpy(slots, &undef2, 8);
        memcpy(slots + 8u, &undef2, 8);
    } else if (cap == 2u) {
        memcpy(slots, &undef2, 8);
    } else {
        uint32_t i = 0;
        for (; i + 2u <= cap; i += 2u) {
            memcpy(slots + (size_t)i * 4u, &undef2, 8);
        }
        if (i < cap) {
            uint32_t undefSv = CH_SV_UNDEFINED;
            memcpy(slots + (size_t)i * 4u, &undefSv, 4);
        }
    }
    *outVal = CH_PTAG_OBJECT | (uint64_t)off;
    return 1;
}

static inline int ch_new_array_fast(ChVmState *vm, uint32_t reqCap, uint32_t elemKind, uint64_t *outVal) {
    if (__builtin_expect(vm->gcStress != 0, 0)) return 0;
    uint32_t cap = reqCap < 4u ? 4u : reqCap;
    uint32_t stSz = (elemKind == CH_ELEM_PACKED_DOUBLE)
        ? (uint32_t)(((sizeof(ChDoubleArrayCell) + (size_t)cap * 8u) + 7u) & ~7u)
        : (uint32_t)(((sizeof(ChSmallValueArrayCell) + (size_t)cap * 4u) + 7u) & ~7u);
    uint32_t arrSz = (uint32_t)((sizeof(ChArrayCell) + 7u) & ~7u);
    uint32_t stOff = vm->nurseryPtr;
    uint32_t arrOff = stOff + stSz;
    uint32_t next = arrOff + arrSz;
    if (__builtin_expect(next > vm->nurseryEnd, 0)) return 0;
    vm->nurseryPtr = next;
    uint8_t *cage = vm->cageBase;
    uint8_t aFlags = vm->allocFlags;
    if (elemKind == CH_ELEM_PACKED_DOUBLE) {
        ChDoubleArrayCell da = { { CH_CELL_DOUBLE_ARRAY, aFlags, 0, cap }, 0, 0 };
        memcpy(cage + stOff, &da, sizeof(da));
    } else {
        ChSmallValueArrayCell sa = { { CH_CELL_SV_ARRAY, aFlags, 0, cap }, 0, 0 };
        memcpy(cage + stOff, &sa, sizeof(sa));
    }
    ChArrayCell ac = { { CH_CELL_ARRAY, aFlags, (uint16_t)elemKind, 0 }, stOff, vm->arrayProto };
    memcpy(cage + arrOff, &ac, sizeof(ac));
    *outVal = CH_PTAG_OBJECT | (uint64_t)arrOff;
    return 1;
}

/* An object of a literal with more properties than inline slots. Returns 0 for other literals, before the first
 * use of the literal, and when the nursery is full. */
// @ref LLP 0007#constant-literal-buffers -- JSVM.newObjBufSlowLocked makes the same object
static CH_NOINLINE CH_UNUSED int ch_new_large_obj_buf(ChVmState *vm, const ChFuncMeta *fm, uint32_t tplIdx, uint64_t *outVal) {
    const ChLitBufTable *tbl = fm->litBuf;
    if (vm->gcStress != 0u || tbl == NULL || tplIdx >= tbl->objCount || tbl->objCache[tplIdx].shapeId == 0u) return 0;
    const ChLitObjDesc desc = tbl->objs[tplIdx];
    if (desc.count <= desc.inlineCap) return 0;
    const ChLitObjEntry *entries = tbl->objEntries + desc.entryOffset;
    const uint32_t count = desc.count, inlineCap = desc.inlineCap, rest = count - inlineCap;
    uint32_t doubles = 0u;
    for (uint32_t i = 0; i < count; i++) {
        const uint32_t kind = entries[i].packed & 7u, index = entries[i].packed >> 3;
        if (kind == CH_LIT_DOUBLE) {
            if (index >= tbl->doubleCount) return 0;
            doubles++;
        } else if (kind == CH_LIT_STR_IDX && (index >= fm->numStrings || fm->strPool[index] == 0u)) {
            return 0;
        }
    }
    /* The object, its overflow array, and the cells of the doubles. */
    const uint32_t objectBytes = (uint32_t)((sizeof(ChObjectCell) + (size_t)inlineCap * 4u + 7u) & ~(size_t)7u);
    const uint32_t restBytes = (uint32_t)((sizeof(ChSmallValueArrayCell) + (size_t)rest * 4u + 7u) & ~(size_t)7u);
    const uint32_t off = vm->nurseryPtr, bytes = objectBytes + restBytes + doubles * (uint32_t)sizeof(ChBoxedDoubleCell);
    if (bytes > vm->nurseryEnd - off) return 0;
    vm->nurseryPtr = off + bytes;
    uint8_t *const cage = vm->cageBase;
    const ChObjectCell object = { { CH_CELL_OBJECT, vm->allocFlags, (uint16_t)inlineCap, tbl->objCache[tplIdx].shapeId }, off + objectBytes, vm->objectProto };
    const ChSmallValueArrayCell overflow = { { CH_CELL_SV_ARRAY, vm->allocFlags, 0u, rest }, rest, 0u };
    memcpy(cage + off, &object, sizeof(object));
    memcpy(cage + off + objectBytes, &overflow, sizeof(overflow));
    uint8_t *const inlineSlots = cage + off + sizeof(object);
    uint8_t *const restSlots = cage + off + objectBytes + sizeof(overflow);
    uint32_t boxOff = off + objectBytes + restBytes;
    for (uint32_t i = 0; i < count; i++) {
        const uint32_t packed = entries[i].packed;
        uint32_t sv;
        switch (packed & 7u) {
            case CH_LIT_SMI: sv = packed; break;
            case CH_LIT_STR_IDX: sv = ch_as_ptr(fm->strPool[packed >> 3]) | CH_STAG_STRING; break;
            case CH_LIT_FALSE: sv = CH_SV_FALSE; break;
            case CH_LIT_TRUE: sv = CH_SV_TRUE; break;
            case CH_LIT_NULL: sv = CH_SV_NULL; break;
            case CH_LIT_DOUBLE: {
                ChBoxedDoubleCell box = { { CH_CELL_BOXED_DOUBLE, (uint8_t)(CH_FLAG_BOXED_OWNED | vm->allocFlags), 0u, 0u }, 0 };
                memcpy(&box.value, &tbl->doubles[packed >> 3], sizeof(box.value));
                memcpy(cage + boxOff, &box, sizeof(box));
                sv = boxOff | CH_STAG_BOXED_DOUBLE;
                boxOff += (uint32_t)sizeof(box);
                break;
            }
            default: sv = CH_SV_UNDEFINED; break;
        }
        memcpy(i < inlineCap ? inlineSlots + (size_t)i * 4u : restSlots + (size_t)(i - inlineCap) * 4u, &sv, 4u);
    }
    *outVal = CH_PTAG_OBJECT | (uint64_t)off;
    return 1;
}

/* The interpreter needs this inline: the loop over the properties is slower in a function of its own. */
static inline __attribute__((always_inline)) int ch_new_obj_buf_inline(ChVmState *vm, const ChFuncMeta *fm, uint32_t tplIdx, uint64_t *outVal) {
    if (__builtin_expect(vm->gcStress != 0, 0)) return 0;
    const ChLitBufTable *tbl = fm->litBuf;
    if (__builtin_expect(tbl == NULL || tplIdx >= tbl->objCount, 0)) return 0;
    const uint32_t shapeId = tbl->objCache[tplIdx].shapeId;
    if (__builtin_expect(shapeId == 0u, 0)) return 0;

    const ChLitObjDesc desc = tbl->objs[tplIdx];
    const uint32_t count = desc.count;
    const uint32_t cap = desc.inlineCap;
    if (__builtin_expect(count > cap, 0)) return 0;
    const uint32_t objSz = (uint32_t)(((sizeof(ChObjectCell) + (size_t)cap * 4u) + 7u) & ~7u);
    uint32_t curPtr = vm->nurseryPtr;
    if (__builtin_expect((uint64_t)curPtr + (uint64_t)objSz > (uint64_t)vm->nurseryEnd, 0)) return 0;
    const uint32_t objOff = curPtr;
    curPtr += objSz;

    uint8_t *cage = vm->cageBase;
    const ChLitObjEntry *entries = tbl->objEntries + desc.entryOffset;
    const uint64_t *strPool = fm->strPool;
    uint8_t *slots = cage + objOff + sizeof(ChObjectCell);

    for (uint32_t i = 0; i < count; i++) {
        uint32_t sv;
        const uint32_t packed = entries[i].packed;
        const uint32_t kind = packed & 7u;
        if (kind == CH_LIT_SMI) {
            sv = packed;
        } else if (kind == CH_LIT_STR_IDX) {
            const uint32_t sIdx = packed >> 3;
            if (__builtin_expect(sIdx >= fm->numStrings, 0)) return 0;
            const uint64_t sVal = strPool[sIdx];
            if (__builtin_expect(sVal == 0, 0)) return 0;
            sv = ch_as_ptr(sVal) | CH_STAG_STRING;
        } else if (kind == CH_LIT_DOUBLE) {
            const uint32_t dIdx = packed >> 3;
            if (__builtin_expect(dIdx >= tbl->doubleCount, 0)) return 0;
            const uint32_t dbSz = (uint32_t)((sizeof(ChBoxedDoubleCell) + 7u) & ~7u);
            if (__builtin_expect((uint64_t)curPtr + (uint64_t)dbSz > (uint64_t)vm->nurseryEnd, 0)) return 0;
            const uint32_t dbOff = curPtr;
            curPtr += dbSz;
            ChBoxedDoubleCell db;
            db.header.kind = CH_CELL_BOXED_DOUBLE;
            db.header.flags = (uint8_t)(CH_FLAG_BOXED_OWNED | vm->allocFlags);
            db.header.aux = 0;
            db.header.extra = 0;
            double rawD;
            memcpy(&rawD, &tbl->doubles[dIdx], sizeof(double));
            uint64_t dbits = ch_f64_to_u64(rawD);
            memcpy(&db.value, &dbits, sizeof(dbits));
            memcpy(cage + dbOff, &db, sizeof(db));
            sv = dbOff | CH_STAG_BOXED_DOUBLE;
        } else if (kind == CH_LIT_FALSE) {
            sv = CH_SV_FALSE;
        } else if (kind == CH_LIT_TRUE) {
            sv = CH_SV_TRUE;
        } else if (kind == CH_LIT_NULL) {
            sv = CH_SV_NULL;
        } else {
            sv = CH_SV_UNDEFINED;
        }
        memcpy(slots + (size_t)i * 4u, &sv, 4u);
    }

    for (uint32_t i = count; i < cap; i++) {
        const uint32_t undefSv = CH_SV_UNDEFINED;
        memcpy(slots + (size_t)i * 4u, &undefSv, 4u);
    }

    ChObjectCell cell = { { CH_CELL_OBJECT, vm->allocFlags, (uint16_t)cap, shapeId }, 0, vm->objectProto };
    memcpy(cage + objOff, &cell, sizeof(cell));
    vm->nurseryPtr = curPtr;
    *outVal = CH_PTAG_OBJECT | (uint64_t)objOff;
    return 1;
}

static inline int ch_new_obj_buf_fast(ChVmState *vm, const ChFuncMeta *fm, uint32_t tplIdx, uint64_t *outVal) {
    return ch_new_obj_buf_inline(vm, fm, tplIdx, outVal);
}

static inline int ch_new_arr_buf_fast(ChVmState *vm, const ChFuncMeta *fm, uint32_t tplIdx, uint64_t *outVal) {
    if (__builtin_expect(vm->gcStress != 0, 0)) return 0;
    const ChLitBufTable *tbl = fm->litBuf;
    if (__builtin_expect(tbl == NULL || tplIdx >= tbl->arrCount, 0)) return 0;
    const ChLitArrDesc desc = tbl->arrs[tplIdx];
    const uint32_t count = desc.count;
    const uint32_t elemKind = desc.elemKind;
    if (elemKind == CH_ELEM_PACKED_DOUBLE) {
        if (__builtin_expect((uint64_t)desc.entryOffset + (uint64_t)count > (uint64_t)tbl->doubleCount, 0)) return 0;
    } else if (elemKind == CH_ELEM_PACKED_SV) {
        if (__builtin_expect((uint64_t)desc.entryOffset + (uint64_t)count > (uint64_t)tbl->arrEntryCount, 0)) return 0;
    } else {
        return 0;
    }
    const uint32_t cap = count < 4u ? 4u : count;
    const uint32_t stSz = (elemKind == CH_ELEM_PACKED_DOUBLE)
        ? (uint32_t)(((sizeof(ChDoubleArrayCell) + (size_t)cap * 8u) + 7u) & ~7u)
        : (uint32_t)(((sizeof(ChSmallValueArrayCell) + (size_t)cap * 4u) + 7u) & ~7u);
    const uint32_t arrSz = (uint32_t)((sizeof(ChArrayCell) + 7u) & ~7u);
    uint32_t curPtr = vm->nurseryPtr;
    if (__builtin_expect((uint64_t)curPtr + (uint64_t)stSz + (uint64_t)arrSz > (uint64_t)vm->nurseryEnd, 0)) return 0;
    const uint32_t stOff = curPtr;
    const uint32_t arrOff = stOff + stSz;
    curPtr = arrOff + arrSz;

    uint8_t *cage = vm->cageBase;
    uint8_t aFlags = vm->allocFlags;
    if (elemKind == CH_ELEM_PACKED_DOUBLE) {
        ChDoubleArrayCell da = { { CH_CELL_DOUBLE_ARRAY, aFlags, 0, cap }, count, 0 };
        memcpy(cage + stOff, &da, sizeof(da));
        if (count > 0u) {
            const uint32_t bytes = count * (uint32_t)sizeof(double);
            if (bytes <= 64u) {
                uint8_t *dst = cage + stOff + sizeof(ChDoubleArrayCell);
                const uint8_t *src = (const uint8_t *)(tbl->doubles + desc.entryOffset);
                for (uint32_t i = 0; i < count; i++) {
                    double dv;
                    memcpy(&dv, src + (size_t)i * 8u, 8u);
                    memcpy(dst + (size_t)i * 8u, &dv, 8u);
                }
            } else {
                memcpy(cage + stOff + sizeof(ChDoubleArrayCell), tbl->doubles + desc.entryOffset, bytes);
            }
        }
    } else {
        const uint32_t *entries = tbl->arrEntries + desc.entryOffset;
        uint8_t *dstElems = cage + stOff + sizeof(ChSmallValueArrayCell);
        if (__builtin_expect((desc.flags & CH_LIT_ARR_ALL_SMI) != 0u, 1)) {
            if (count > 0u) {
                memcpy(dstElems, entries, (size_t)count * 4u);
            }
        } else {
            const uint64_t *strPool = fm->strPool;
            for (uint32_t i = 0; i < count; i++) {
                const uint32_t packed = entries[i];
                if (__builtin_expect((packed & 7u) == CH_LIT_SMI, 1)) {
                    memcpy(dstElems + (size_t)i * 4u, &packed, 4u);
                    continue;
                }
                uint32_t sv;
                const uint32_t kind = packed & 7u;
                if (kind == CH_LIT_STR_IDX) {
                    const uint32_t sIdx = packed >> 3;
                    if (__builtin_expect(sIdx >= fm->numStrings, 0)) return 0;
                    const uint64_t sVal = strPool[sIdx];
                    if (__builtin_expect(sVal == 0, 0)) return 0;
                    sv = ch_as_ptr(sVal) | CH_STAG_STRING;
                } else if (kind == CH_LIT_DOUBLE) {
                    const uint32_t dIdx = packed >> 3;
                    if (__builtin_expect(dIdx >= tbl->doubleCount, 0)) return 0;
                    const uint32_t dbSz = (uint32_t)((sizeof(ChBoxedDoubleCell) + 7u) & ~7u);
                    if (__builtin_expect((uint64_t)curPtr + (uint64_t)dbSz > (uint64_t)vm->nurseryEnd, 0)) return 0;
                    const uint32_t dbOff = curPtr;
                    curPtr += dbSz;
                    ChBoxedDoubleCell db;
                    db.header.kind = CH_CELL_BOXED_DOUBLE;
                    db.header.flags = (uint8_t)(CH_FLAG_BOXED_OWNED | aFlags);
                    db.header.aux = 0;
                    db.header.extra = 0;
                    double rawD;
                    memcpy(&rawD, &tbl->doubles[dIdx], sizeof(double));
                    uint64_t dbits = ch_f64_to_u64(rawD);
                    memcpy(&db.value, &dbits, sizeof(dbits));
                    memcpy(cage + dbOff, &db, sizeof(db));
                    sv = dbOff | CH_STAG_BOXED_DOUBLE;
                } else if (kind == CH_LIT_FALSE) {
                    sv = CH_SV_FALSE;
                } else if (kind == CH_LIT_TRUE) {
                    sv = CH_SV_TRUE;
                } else if (kind == CH_LIT_NULL) {
                    sv = CH_SV_NULL;
                } else {
                    sv = CH_SV_UNDEFINED;
                }
                memcpy(dstElems + (size_t)i * 4u, &sv, 4u);
            }
        }
        ChSmallValueArrayCell sa = { { CH_CELL_SV_ARRAY, aFlags, 0, cap }, count, 0 };
        memcpy(cage + stOff, &sa, sizeof(sa));
    }

    ChArrayCell ac = { { CH_CELL_ARRAY, aFlags, (uint16_t)elemKind, count }, stOff, vm->arrayProto };
    memcpy(cage + arrOff, &ac, sizeof(ac));
    vm->nurseryPtr = curPtr;
    *outVal = CH_PTAG_OBJECT | (uint64_t)arrOff;
    return 1;
}

/* Dense int32 switch index helper (CH_OP_SWITCH_INT): returns idx in [0, range-1] on match
 * (-0.0 matches 0 per ES2025 ===), or `range` for default. */
static inline __attribute__((always_inline)) uint32_t ch_switch_int_slot(uint64_t val, int32_t minVal, uint32_t range) {
    if (__builtin_expect(ch_is_number(val), 1)) {
        double d = ch_u64_to_f64(val);
#if defined(__aarch64__) && defined(__ARM_FEATURE_JCVT)
        int32_t iv;
        uint32_t exact;
        __asm__("fjcvtzs %w0, %d2\n\tcset %w1, eq" : "=r"(iv), "=r"(exact) : "w"(d) : "cc");
        if (__builtin_expect(exact != 0u || val == UINT64_C(0x8000000000000000), 1)) {
            int64_t diff = (int64_t)iv - (int64_t)minVal;
            if (__builtin_expect((uint64_t)diff < (uint64_t)range, 1)) {
                return (uint32_t)diff;
            }
        }
#else
        double diff = d - (double)minVal;
        if (__builtin_expect(diff >= 0.0 && diff < (double)range, 1)) {
            uint32_t idx = (uint32_t)diff;
            if (__builtin_expect((double)idx == diff, 1)) {
                return idx;
            }
        }
#endif
    }
    return range;
}

/* Call-free inline byte equality for hot preserve_none string switch probing (zero stack spills). */
static inline __attribute__((always_inline)) int ch_switch_str_bytes_eq(const uint8_t *a, const uint8_t *b, uint32_t len) {
    uint32_t i = 0;
    while (i + 8u <= len) {
        uint64_t wa, wb;
        memcpy(&wa, a + i, 8u);
        memcpy(&wb, b + i, 8u);
        if (wa != wb) return 0;
        i += 8u;
    }
    if (i + 4u <= len) {
        uint32_t wa, wb;
        memcpy(&wa, a + i, 4u);
        memcpy(&wb, b + i, 4u);
        if (wa != wb) return 0;
        i += 4u;
    }
    while (i < len) {
        if (a[i] != b[i]) return 0;
        i++;
    }
    return 1;
}

/* Open-addressed FNV-1a string switch probe (CH_OP_SWITCH_STR).
 * `payload` points to word 1 (defaultRel), followed by `size = (1u << log2Sz)` pairs
 * `(uint32_t strIdx, int32_t caseRel)`. Returns:
 *   0 .. size-1 : matched hash slot index (offset at payload[2 + 2*slot])
 *   size        : miss / non-string (take defaultRel at payload[0])
 *   -1          : unmaterialized strPool[*outNeedStrIdx]; caller loads and retries. */
static inline __attribute__((always_inline)) int32_t ch_switch_str_probe(
    uint8_t *cage,
    const uint64_t *strPool,
    uint32_t numStrings,
    uint64_t discVal,
    const uint32_t *payload,
    uint32_t log2Sz,
    uint32_t *outNeedStrIdx
) {
    const uint32_t size = 1u << log2Sz;
    uint32_t h = 0u, len = 0u;
    const uint8_t *bytes = NULL;
    if (__builtin_expect(!ch_str_hash_cached_bytes(cage, discVal, &h, &bytes, &len), 0)) {
        return (int32_t)size;
    }
    const uint32_t mask = size - 1u;
    const uint32_t *entries = payload + 1u;
    uint32_t slot = h & mask;
    for (uint32_t probe = 0; probe < size; probe++) {
        const uint32_t strIdx = entries[slot << 1];
        if (strIdx == 0xFFFFFFFFu) {
            return (int32_t)size;
        }
        if (__builtin_expect(strPool == NULL || strIdx >= numStrings, 0)) {
            *outNeedStrIdx = strIdx;
            return -1;
        }
        const uint64_t caseVal = strPool[strIdx];
        if (__builtin_expect(caseVal == 0u, 0)) {
            *outNeedStrIdx = strIdx;
            return -1;
        }
        if (caseVal == discVal) {
            return (int32_t)slot;
        }
        if (__builtin_expect(ch_is_string(caseVal), 1)) {
            const uint32_t cOff = ch_as_ptr(caseVal);
            if (cOff != 0u) {
                ChCellHeader chdr;
                memcpy(&chdr, cage + cOff, sizeof(chdr));
                if (chdr.extra == len) {
                    if (len == 0u) return (int32_t)slot;
                    const uint8_t *cBytes = NULL;
                    if (__builtin_expect(chdr.kind == CH_CELL_STRING_INLINE, 1)) {
                        cBytes = cage + cOff + sizeof(ChStringInlineCell);
                    } else if (chdr.kind == CH_CELL_STRING_EXT) {
                        memcpy(&cBytes, cage + cOff + offsetof(ChStringExternalCell, ptr), sizeof(cBytes));
                    }
                    if (cBytes != NULL && ch_switch_str_bytes_eq(bytes, cBytes, len)) {
                        return (int32_t)slot;
                    }
                }
            }
        }
        slot = (slot + 1u) & mask;
    }
    return (int32_t)size;
}

static inline int ch_array_push_fast(ChVmState *vm, uint64_t arrVal, uint64_t val) {
    if (__builtin_expect(!ch_is_object(arrVal), 0)) return 0;
    uint32_t off = ch_as_ptr(arrVal);
    if (off == 0) return 0;
    uint8_t *cage = vm->cageBase;
    ChArrayCell ac;
    memcpy(&ac, cage + off, sizeof(ac));
    if (__builtin_expect(ac.header.kind != CH_CELL_ARRAY || ac.storage == 0, 0)) return 0;
    uint32_t len = ac.header.extra;
    if (ac.header.aux == CH_ELEM_PACKED_DOUBLE) {
        if (!ch_is_number(val)) return 0;
        ChDoubleArrayCell da;
        memcpy(&da, cage + ac.storage, sizeof(da));
        if (__builtin_expect(len >= da.header.extra, 0)) return 0;
        double d = ch_u64_to_f64(val);
        memcpy(cage + ac.storage + sizeof(ChDoubleArrayCell) + (size_t)len * 8u, &d, 8);
        da.len = len + 1u;
        ac.header.extra = len + 1u;
        memcpy(cage + ac.storage, &da, sizeof(da));
        memcpy(cage + off, &ac, sizeof(ac));
        return 1;
    } else {
        ChSmallValueArrayCell sa;
        memcpy(&sa, cage + ac.storage, sizeof(sa));
        if (__builtin_expect(len >= sa.header.extra, 0)) return 0;
        uint32_t sv;
        if (!ch_try_pack_sv_fast(vm, val, &sv)) return 0;
        memcpy(cage + ac.storage + sizeof(ChSmallValueArrayCell) + (size_t)len * 4u, &sv, 4);
        sa.len = len + 1u;
        ac.header.extra = len + 1u;
        memcpy(cage + ac.storage, &sa, sizeof(sa));
        memcpy(cage + off, &ac, sizeof(ac));
        ch_check_write_barrier(vm, ac.storage, sv);
        return 1;
    }
}

static inline int ch_new_closure_fast(ChVmState *vm, uint32_t fnId, uint64_t *outVal) {
    if (__builtin_expect(vm->gcStress != 0, 0)) return 0;
    uint16_t nuv;
    uint8_t cFlags;
    uint32_t storedFnId = fnId;
    if (__builtin_expect((fnId & CH_UNMAT_FN_BIT) == 0u, 1)) {
        if (__builtin_expect(fnId >= vm->numFuncs || vm->funcs[fnId].pad1 == 0u, 0)) return 0;
        nuv = vm->funcs[fnId].numUpvalues;
        cFlags = vm->funcs[fnId].closureFlags;
    } else {
        const uint32_t mappedIdx = fnId & ~CH_UNMAT_FN_BIT;
        const uint32_t slot = (mappedIdx < vm->mappedSlotCount && vm->mappedFuncSlots != NULL)
            ? vm->mappedFuncSlots[mappedIdx] : 0u;
        if (slot != 0u) {
            /* Already materialized: store the dense id so subsequent calls skip mappedFuncSlots. */
            storedFnId = slot - 1u;
            nuv = vm->funcs[storedFnId].numUpvalues;
            cFlags = vm->funcs[storedFnId].closureFlags;
        } else {
            /* Unmaterialized mapped .chbc function: read numUpvalues and flags directly from
             * the read-only mmap compact funcTable without materializing a dense ChFuncMeta entry. */
            if (__builtin_expect(vm->mappedFuncTable == NULL || fnId < vm->mappedBaseFnId, 0)) return 0;
            const uint32_t localId = fnId - vm->mappedBaseFnId;
            if (__builtin_expect(localId >= vm->mappedFuncCount, 0)) return 0;
            uint8_t dFlags = 0;
            if (__builtin_expect(!ch_mapped_closure_info(vm, localId, &nuv, &dFlags), 0)) return 0;
            if (__builtin_expect(nuv > 255u, 0)) return 0;
            cFlags = (uint8_t)(((dFlags & 2u) ? CH_FLAG_CLASS_CTOR : 0u) | ((dFlags & 16u) ? CH_FLAG_NON_CTOR : 0u));
        }
    }
    uint32_t sz = (uint32_t)(((sizeof(ChClosureCell) + (size_t)nuv * 4u) + 7u) & ~7u);
    uint32_t off = vm->nurseryPtr;
    uint32_t next = off + sz;
    if (__builtin_expect(next > vm->nurseryEnd || next < off, 0)) return 0;
    vm->nurseryPtr = next;
    uint8_t *dst = vm->cageBase + off;
    ChClosureCell cl = { { CH_CELL_CLOSURE, (uint8_t)(cFlags | vm->allocFlags), nuv, storedFnId }, 0, 0 };
    memcpy(dst, &cl, sizeof(cl));
    uint32_t undefSv = CH_SV_UNDEFINED;
    for (uint32_t i = 0; i < nuv; i++) {
        memcpy(dst + sizeof(ChClosureCell) + (size_t)i * 4u, &undefSv, 4);
    }
    *outVal = CH_PTAG_CLOSURE | (uint64_t)off;
    return 1;
}

static inline int ch_new_cell_fast(ChVmState *vm, uint64_t initVal, uint64_t *outVal) {
    if (__builtin_expect(vm->gcStress != 0, 0)) return 0;
    uint32_t sv;
    if (!ch_try_pack_sv_fast(vm, initVal, &sv)) return 0;
    uint32_t off = vm->nurseryPtr;
    uint32_t next = off + (uint32_t)sizeof(ChUpvalCell);
    if (__builtin_expect(next > vm->nurseryEnd, 0)) return 0;
    vm->nurseryPtr = next;
    ChUpvalCell cell = { { CH_CELL_UPVAL_CELL, vm->allocFlags, 0, 0 }, sv, 0 };
    memcpy(vm->cageBase + off, &cell, sizeof(cell));
    *outVal = CH_PTAG_CELL | (uint64_t)off;
    return 1;
}

#if !defined(CH_AOT_MODULE)
/* `s + x` where s is the tail view of an append buffer with room for the bytes of x: copies only
 * those bytes and makes a new 24-byte view. Returns 0 when s is not such a view, when the nursery
 * is full, or when the two strings meet at a surrogate pair (the slow path merges the pair). */
// @ref LLP 0002#string-append-buffers -- only the tail view can grow in place
static __attribute__((noinline, unused)) int ch_append_tail_bytes(ChVmState *vm, uint32_t loff, const uint8_t *rsrc, uint32_t rlen, uint8_t rflags, uint64_t *outVal) {
    uint8_t *cage = vm->cageBase;
    ChStringExternalCell lext;
    memcpy(&lext, cage + loff, sizeof(lext));
    if (lext.header.kind != CH_CELL_STRING_EXT || (lext.header.flags & CH_FLAG_HOST_ARENA) == 0) return 0;
    if (lext.arenaId != CH_STRING_ARENA_APPEND || lext.ptr == NULL) return 0;
    const uint32_t llen = lext.header.extra;
    uint8_t *buf = (uint8_t *)(uintptr_t)lext.ptr;
    ChAppendBufHeader bh;
    memcpy(&bh, buf - sizeof(bh), sizeof(bh));
    if (bh.used != llen || bh.cap - bh.used < rlen) return 0;
    if (((lext.header.flags | rflags) & CH_FLAG_ASCII) == 0 && llen >= 3u && rlen >= 3u
        && buf[llen - 3u] == 0xEDu && buf[llen - 2u] >= 0xA0u && buf[llen - 2u] <= 0xAFu
        && rsrc[0] == 0xEDu && rsrc[1] >= 0xB0u && rsrc[1] <= 0xBFu) {
        return 0;
    }
    const uint32_t off = vm->nurseryPtr;
    const uint32_t next = off + (uint32_t)sizeof(ChStringExternalCell);
    if (__builtin_expect(next > vm->nurseryEnd || next < off, 0)) return 0;
    vm->nurseryPtr = next;
    memcpy(buf + llen, rsrc, rlen);
    bh.used = llen + rlen;
    memcpy(buf - sizeof(bh), &bh, sizeof(bh));
    ChStringExternalCell out;
    out.header.kind = (uint8_t)CH_CELL_STRING_EXT;
    out.header.flags = (uint8_t)(CH_FLAG_HOST_ARENA | (lext.header.flags & rflags & CH_FLAG_ASCII));
    out.header.aux = 0;
    out.header.extra = llen + rlen;
    out.hash = 0;
    out.arenaId = CH_STRING_ARENA_APPEND;
    out.ptr = buf;
    memcpy(cage + off, &out, sizeof(out));
    *outVal = CH_PTAG_STRING | (uint64_t)off;
    return 1;
}

/* `s + n` and `n + s` for an inline string s (or tail view of an append buffer for `s + n`)
 * and any IEEE-754 number n, formatted with exact ECMA-262 Number::toString rules (inline integer
 * fast path + ch_dtoa_ecma fallback). The formatted digits are always ASCII, so the result
 * keeps the ASCII flag of s. */
static __attribute__((noinline, unused)) int ch_concat_str_int(ChVmState *vm, uint64_t lhs, uint64_t rhs, uint64_t *outVal) {
    const int numLeft = ch_is_number(lhs);
    const uint64_t sv = numLeft ? rhs : lhs;
    const double d = ch_u64_to_f64(numLeft ? lhs : rhs);
    uint8_t *cage = vm->cageBase;
    const uint32_t soff = ch_as_ptr(sv);
    if (soff == 0) return 0;
    ChCellHeader sh;
    memcpy(&sh, cage + soff, sizeof(sh));
    if (sh.kind != CH_CELL_STRING_INLINE && (numLeft || sh.kind != CH_CELL_STRING_EXT)) return 0;
    uint8_t num[36];
    const uint8_t *numPtr;
    uint32_t nlen;
    if (__builtin_expect(d > -9007199254740992.0 && d < 9007199254740992.0, 1)) {
        const int64_t iv = (int64_t)d;
        if ((double)iv == d) {
            uint32_t pos = sizeof(num);
            uint64_t u = iv < 0 ? (uint64_t)0 - (uint64_t)iv : (uint64_t)iv;
            do {
                num[--pos] = (uint8_t)('0' + (u % 10u));
                u /= 10u;
            } while (u != 0);
            if (iv < 0) num[--pos] = '-';
            numPtr = num + pos;
            nlen = (uint32_t)sizeof(num) - pos;
        } else {
            numPtr = num;
            nlen = chamois_ecma_number_to_ascii(d, num);
        }
    } else {
        numPtr = num;
        nlen = chamois_ecma_number_to_ascii(d, num);
    }
    if (sh.kind == CH_CELL_STRING_EXT) {
        return ch_append_tail_bytes(vm, soff, numPtr, nlen, (uint8_t)CH_FLAG_ASCII, outVal);
    }
    const uint32_t slen = sh.extra;
    const uint32_t totalLen = slen + nlen;
    if (__builtin_expect(totalLen > 256u, 0)) return 0;
    const uint32_t sz = (uint32_t)(((sizeof(ChStringInlineCell) + (size_t)totalLen) + 7u) & ~7u);
    const uint32_t off = vm->nurseryPtr;
    const uint32_t next = off + sz;
    if (__builtin_expect(next > vm->nurseryEnd || next < off, 0)) return 0;
    vm->nurseryPtr = next;
    ChStringInlineCell hdr = { { CH_CELL_STRING_INLINE, (uint8_t)((sh.flags & CH_FLAG_ASCII) | vm->allocFlags), 0, totalLen }, 0, 0 };
    memcpy(cage + off, &hdr, sizeof(hdr));
    uint8_t *body = cage + off + sizeof(ChStringInlineCell);
    const uint8_t *ssrc = cage + soff + sizeof(ChStringInlineCell);
    if (numLeft) {
        memcpy(body, numPtr, nlen);
        if (slen > 0) memcpy(body + nlen, ssrc, slen);
    } else {
        if (slen > 0) memcpy(body, ssrc, slen);
        memcpy(body + slen, numPtr, nlen);
    }
    *outVal = CH_PTAG_STRING | (uint64_t)off;
    return 1;
}

/* `s + x` for a string s that is not inline and a string x. */
static __attribute__((noinline, unused)) int ch_concat_str_append(ChVmState *vm, uint32_t loff, uint32_t roff, uint64_t *outVal) {
    uint8_t *cage = vm->cageBase;
    ChCellHeader rhdr;
    memcpy(&rhdr, cage + roff, sizeof(rhdr));
    const uint8_t *rsrc;
    if (rhdr.kind == CH_CELL_STRING_INLINE) {
        rsrc = cage + roff + sizeof(ChStringInlineCell);
    } else if (rhdr.kind == CH_CELL_STRING_EXT) {
        ChStringExternalCell rext;
        memcpy(&rext, cage + roff, sizeof(rext));
        rsrc = rext.ptr;
        if (rsrc == NULL) return 0;
    } else {
        return 0;
    }
    if (rhdr.extra == 0) return 0;
    return ch_append_tail_bytes(vm, loff, rsrc, rhdr.extra, rhdr.flags, outVal);
}

/* Inline byte copy for short strings (<= 64 bytes) using exact-bounds head+tail loads/stores,
 * avoiding dynamic _platform_memmove PLT calls in string concat and Array.prototype.join. */
CH_HOT_INLINE void ch_copy_small_bytes(uint8_t *dst, const uint8_t *src, uint32_t len) {
    if (len <= 8u) {
        if (len >= 4u) {
            uint32_t a, b;
            memcpy(&a, src, 4u);
            memcpy(&b, src + len - 4u, 4u);
            memcpy(dst, &a, 4u);
            memcpy(dst + len - 4u, &b, 4u);
        } else if (len >= 2u) {
            uint16_t a;
            memcpy(&a, src, 2u);
            memcpy(dst, &a, 2u);
            dst[len - 1u] = src[len - 1u];
        } else if (len == 1u) {
            dst[0] = src[0];
        }
        return;
    }
    if (len <= 16u) {
        uint64_t a, b;
        memcpy(&a, src, 8u);
        memcpy(&b, src + len - 8u, 8u);
        memcpy(dst, &a, 8u);
        memcpy(dst + len - 8u, &b, 8u);
        return;
    }
    if (len <= 32u) {
        uint64_t a0, a1, b0, b1;
        memcpy(&a0, src, 8u);
        memcpy(&a1, src + 8u, 8u);
        memcpy(&b0, src + len - 16u, 8u);
        memcpy(&b1, src + len - 8u, 8u);
        memcpy(dst, &a0, 8u);
        memcpy(dst + 8u, &a1, 8u);
        memcpy(dst + len - 16u, &b0, 8u);
        memcpy(dst + len - 8u, &b1, 8u);
        return;
    }
    if (len <= 64u) {
        uint32_t i = 0u;
        while (i + 16u <= len) {
            uint64_t w0, w1;
            memcpy(&w0, src + i, 8u);
            memcpy(&w1, src + i + 8u, 8u);
            memcpy(dst + i, &w0, 8u);
            memcpy(dst + i + 8u, &w1, 8u);
            i += 16u;
        }
        if (i < len) {
            uint64_t w0, w1;
            memcpy(&w0, src + len - 16u, 8u);
            memcpy(&w1, src + len - 8u, 8u);
            memcpy(dst + len - 16u, &w0, 8u);
            memcpy(dst + len - 8u, &w1, 8u);
        }
        return;
    }
    memcpy(dst, src, len);
}

static inline int ch_concat_str_fast(ChVmState *vm, uint64_t lhs, uint64_t rhs, uint64_t *outVal) {
    if (__builtin_expect(vm->gcStress != 0, 0)) return 0;
    if (__builtin_expect(!ch_is_string(lhs) || !ch_is_string(rhs), 0)) {
        if ((ch_is_string(lhs) && ch_is_number(rhs)) || (ch_is_number(lhs) && ch_is_string(rhs))) {
            return ch_concat_str_int(vm, lhs, rhs, outVal);
        }
        return 0;
    }
    uint8_t *cage = vm->cageBase;
    uint32_t loff = ch_as_ptr(lhs), roff = ch_as_ptr(rhs);
    if (loff == 0 || roff == 0) return 0;
    ChCellHeader lhdr, rhdr;
    memcpy(&lhdr, cage + loff, sizeof(lhdr));
    memcpy(&rhdr, cage + roff, sizeof(rhdr));
    if (__builtin_expect(lhdr.kind != CH_CELL_STRING_INLINE || rhdr.kind != CH_CELL_STRING_INLINE, 0)) {
        if (lhdr.kind == CH_CELL_STRING_EXT) return ch_concat_str_append(vm, loff, roff, outVal);
        return 0;
    }
    if (__builtin_expect(((lhdr.flags | rhdr.flags) & CH_FLAG_ASCII) == 0, 0)) return 0;
    uint32_t llen = lhdr.extra, rlen = rhdr.extra;
    uint32_t totalLen = llen + rlen;
    if (__builtin_expect(totalLen > 256u, 0)) return 0;
    uint32_t sz = (uint32_t)(((sizeof(ChStringInlineCell) + (size_t)totalLen) + 7u) & ~7u);
    uint32_t off = vm->nurseryPtr;
    uint32_t next = off + sz;
    if (__builtin_expect(next > vm->nurseryEnd, 0)) return 0;
    vm->nurseryPtr = next;
    uint8_t flags = (uint8_t)(((lhdr.flags & rhdr.flags) & CH_FLAG_ASCII) | vm->allocFlags);
    ChStringInlineCell hdr = { { CH_CELL_STRING_INLINE, flags, 0, totalLen }, 0, 0 };
    uint8_t *dst = cage + off;
    memcpy(dst, &hdr, sizeof(hdr));
    uint8_t *body = dst + sizeof(ChStringInlineCell);
    const uint8_t *lsrc = cage + loff + sizeof(ChStringInlineCell);
    const uint8_t *rsrc = cage + roff + sizeof(ChStringInlineCell);
    if (__builtin_expect(llen <= 8u && rlen <= 8u && totalLen > 0, 1)) {
        if (llen == 0) {
            uint64_t wr; memcpy(&wr, rsrc, 8u); memcpy(body, &wr, 8u);
        } else if (rlen == 0) {
            uint64_t wl; memcpy(&wl, lsrc, 8u); memcpy(body, &wl, 8u);
        } else {
            uint64_t wl, wr;
            memcpy(&wl, lsrc, 8u);
            memcpy(&wr, rsrc, 8u);
            if (llen == 8u) {
                memcpy(body, &wl, 8u);
                memcpy(body + 8u, &wr, 8u);
            } else {
                uint32_t sh = llen * 8u;
                uint64_t maskL = (UINT64_C(1) << sh) - 1u;
                uint64_t w0 = (wl & maskL) | (wr << sh);
                memcpy(body, &w0, 8u);
                if (totalLen > 8u) {
                    uint64_t w1 = wr >> (64u - sh);
                    memcpy(body + 8u, &w1, 8u);
                }
            }
        }
    } else {
        if (llen > 0) ch_copy_small_bytes(body, lsrc, llen);
        if (rlen > 0) ch_copy_small_bytes(body + llen, rsrc, rlen);
    }
    *outVal = CH_PTAG_STRING | (uint64_t)off;
    return 1;
}
#else
/* Inline byte copy for short strings (<= 64 bytes) using exact-bounds head+tail loads/stores,
 * avoiding dynamic _platform_memmove PLT calls in string concat and Array.prototype.join. */
CH_HOT_INLINE void ch_copy_small_bytes(uint8_t *dst, const uint8_t *src, uint32_t len) {
    if (len <= 8u) {
        if (len >= 4u) {
            uint32_t a, b;
            memcpy(&a, src, 4u);
            memcpy(&b, src + len - 4u, 4u);
            memcpy(dst, &a, 4u);
            memcpy(dst + len - 4u, &b, 4u);
        } else if (len >= 2u) {
            uint16_t a;
            memcpy(&a, src, 2u);
            memcpy(dst, &a, 2u);
            dst[len - 1u] = src[len - 1u];
        } else if (len == 1u) {
            dst[0] = src[0];
        }
        return;
    }
    if (len <= 16u) {
        uint64_t a, b;
        memcpy(&a, src, 8u);
        memcpy(&b, src + len - 8u, 8u);
        memcpy(dst, &a, 8u);
        memcpy(dst + len - 8u, &b, 8u);
        return;
    }
    if (len <= 32u) {
        uint64_t a0, a1, b0, b1;
        memcpy(&a0, src, 8u);
        memcpy(&a1, src + 8u, 8u);
        memcpy(&b0, src + len - 16u, 8u);
        memcpy(&b1, src + len - 8u, 8u);
        memcpy(dst, &a0, 8u);
        memcpy(dst + 8u, &a1, 8u);
        memcpy(dst + len - 16u, &b0, 8u);
        memcpy(dst + len - 8u, &b1, 8u);
        return;
    }
    if (len <= 64u) {
        uint32_t i = 0u;
        while (i + 16u <= len) {
            uint64_t w0, w1;
            memcpy(&w0, src + i, 8u);
            memcpy(&w1, src + i + 8u, 8u);
            memcpy(dst + i, &w0, 8u);
            memcpy(dst + i + 8u, &w1, 8u);
            i += 16u;
        }
        if (i < len) {
            uint64_t w0, w1;
            memcpy(&w0, src + len - 16u, 8u);
            memcpy(&w1, src + len - 8u, 8u);
            memcpy(dst + len - 16u, &w0, 8u);
            memcpy(dst + len - 8u, &w1, 8u);
        }
        return;
    }
    memcpy(dst, src, len);
}

static inline int ch_concat_str_fast(ChVmState *vm, uint64_t lhs, uint64_t rhs, uint64_t *outVal) {
    return vm->aotHelpers->concatStrFast(vm, lhs, rhs, outVal);
}
#endif /* !defined(CH_AOT_MODULE) */

/* Single-allocation 3-way ASCII string/number concatenation (eliminates intermediate string garbage
 * for `a + b + c` and `a + (b + c)`). Requires neither `(a, b)` nor `(b, c)` to be a pair of numbers
 * so both left- and right-associated JS `+` chains evaluate identically as string concatenation. */
CH_HOT_INLINE int ch_str_or_num_ascii_inline(
    const ChVmState *vm,
    const uint8_t *cage,
    uint64_t v,
    uint8_t *numBuf,
    const uint8_t **outPtr,
    uint32_t *outLen
) {
    if (ch_is_string(v)) {
        const uint32_t off = ch_as_ptr(v);
        if (__builtin_expect(off == 0u, 0)) return 0;
        ChCellHeader hdr;
        memcpy(&hdr, cage + off, sizeof(hdr));
        if (__builtin_expect((hdr.flags & CH_FLAG_ASCII) == 0u, 0)) return 0;
        *outLen = hdr.extra;
        if (__builtin_expect(hdr.kind == CH_CELL_STRING_INLINE, 1)) {
            *outPtr = cage + off + sizeof(ChStringInlineCell);
            return 1;
        }
        if (hdr.kind == CH_CELL_STRING_EXT) {
            ChStringExternalCell ext;
            memcpy(&ext, cage + off, sizeof(ext));
            if (ext.ptr == NULL && hdr.extra > 0u) return 0;
            *outPtr = ext.ptr;
            return 1;
        }
        return 0;
    }
    if (ch_is_number(v)) {
        const double d = ch_u64_to_f64(v);
        *outPtr = numBuf;
#if defined(CH_AOT_MODULE)
        *outLen = vm->aotHelpers->formatNumber(d, numBuf);
#else
        (void)vm;
        *outLen = chamois_ecma_number_to_ascii(d, numBuf);
#endif
        return 1;
    }
    return 0;
}

CH_AOT_INLINE int ch_concat_str3_fast(
    ChVmState *vm, uint64_t a, uint64_t b, uint64_t c, uint64_t *outVal
) {
    if (__builtin_expect(vm->gcStress != 0, 0)) return 0;
    if (__builtin_expect((ch_is_number(a) && ch_is_number(b)) || (ch_is_number(b) && ch_is_number(c)), 0)) {
        return 0;
    }
    uint8_t *cage = vm->cageBase;
    uint8_t na[36], nb[36], nc[36];
    const uint8_t *pa, *pb, *pc;
    uint32_t la, lb, lc;
    if (__builtin_expect(!ch_str_or_num_ascii_inline(vm, cage, a, na, &pa, &la) ||
                         !ch_str_or_num_ascii_inline(vm, cage, b, nb, &pb, &lb) ||
                         !ch_str_or_num_ascii_inline(vm, cage, c, nc, &pc, &lc), 0)) {
        return 0;
    }
    const uint64_t total64 = (uint64_t)la + (uint64_t)lb + (uint64_t)lc;
    if (__builtin_expect(total64 > 512u, 0)) return 0;
    const uint32_t totalLen = (uint32_t)total64;
    const uint32_t sz = (uint32_t)(((sizeof(ChStringInlineCell) + (size_t)totalLen) + 7u) & ~7u);
    const uint32_t off = vm->nurseryPtr;
    const uint32_t next = off + sz;
    if (__builtin_expect(next > vm->nurseryEnd || next < off, 0)) return 0;
    vm->nurseryPtr = next;
    ChStringInlineCell hdr = { { CH_CELL_STRING_INLINE, (uint8_t)(CH_FLAG_ASCII | vm->allocFlags), 0, totalLen }, 0, 0 };
    uint8_t *dst = cage + off;
    memcpy(dst, &hdr, sizeof(hdr));
    uint8_t *body = dst + sizeof(ChStringInlineCell);
    if (la > 0u) ch_copy_small_bytes(body, pa, la);
    if (lb > 0u) ch_copy_small_bytes(body + la, pb, lb);
    if (lc > 0u) ch_copy_small_bytes(body + la + lb, pc, lc);
    *outVal = CH_PTAG_STRING | (uint64_t)off;
    return 1;
}

/* Inline fast path for 1-arg `Array.prototype.push(x)` on pristine dense arrays
 * (handles both in-capacity append and nursery-bump doubling with rollback). */
static inline int ch_try_array_append_fast(ChVmState *vm, uint8_t *cage, uint64_t thisVal, uint64_t arg0, uint64_t *outRet);

CH_HOT_INLINE int ch_try_array_push_1_fast(
    ChVmState *vm,
    uint8_t *cage,
    uint64_t callee,
    uint64_t thisVal,
    uint64_t arg0,
    uint64_t *outRet
) {
    if (__builtin_expect(vm->arrayPushNativeId == 0 || !ch_is_object(callee), 0)) {
        return 0;
    }
    uint32_t fnOff = ch_as_ptr(callee);
    if (__builtin_expect(fnOff == 0, 0)) return 0;
    ChCellHeader fnHdr;
    memcpy(&fnHdr, cage + fnOff, sizeof(fnHdr));
    if (__builtin_expect(
            fnHdr.kind != CH_CELL_NATIVE_FN ||
            fnHdr.extra != vm->arrayPushNativeId ||
            (fnHdr.flags & CH_FLAG_JSI_HOST_FN) != 0, 0)) {
        return 0;
    }
    return ch_try_array_append_fast(vm, cage, thisVal, arg0, outRet);
}

/* Appends one element to a plain array at index `length` (the steps of Array.prototype.push for one
 * argument, and of `a[a.length] = v`): an extensible ARRAY with Array.prototype as its proto and no
 * named properties, while Array.prototype and Object.prototype keep their pristine shapes (so no
 * prototype setter or read-only property applies to the new index). It grows the storage in the
 * nursery when it is full. Sets *outRet to the new length. Returns 0, with nothing changed, in
 * every other case. */
static inline int ch_try_array_append_fast(
    ChVmState *vm,
    uint8_t *cage,
    uint64_t thisVal,
    uint64_t arg0,
    uint64_t *outRet
) {
    if (__builtin_expect(vm->gcStress != 0 || !ch_is_object(thisVal), 0)) {
        return 0;
    }
    uint32_t arrOff = ch_as_ptr(thisVal);
    if (__builtin_expect(arrOff == 0, 0)) return 0;
    ChArrayCell ac;
    memcpy(&ac, cage + arrOff, sizeof(ac));
    if (__builtin_expect(
            ac.header.kind != CH_CELL_ARRAY ||
            ac.proto != vm->arrayProto ||
            ac.storage == 0 ||
            (ac.header.flags & (CH_FLAG_ARRAY_HAS_PROPS | CH_FLAG_FROZEN | CH_FLAG_NON_EXTENSIBLE)) != 0, 0)) {
        return 0;
    }
    if (__builtin_expect(vm->arrayProto == 0 || vm->objectProto == 0, 0)) return 0;
    ChObjectCell ap, op;
    memcpy(&ap, cage + vm->arrayProto, sizeof(ap));
    memcpy(&op, cage + vm->objectProto, sizeof(op));
    if (__builtin_expect(
            ap.header.extra != vm->safeArrayProtoShape ||
            ap.proto != vm->objectProto ||
            op.header.extra != vm->safeObjectProtoShape ||
            op.proto != 0, 0)) {
        return 0;
    }

    uint32_t len = ac.header.extra;
    if (ac.header.aux == CH_ELEM_PACKED_SV) {
        ChSmallValueArrayCell st;
        memcpy(&st, cage + ac.storage, sizeof(st));
        if (__builtin_expect(st.len != len, 0)) return 0;
        if (__builtin_expect((ac.header.flags & CH_FLAG_ARRAY_NO_DOUBLE_PROMO) == 0 && (len == 0 || len >= 8u) && ch_is_non_smi_double(arg0), 0)) {
            return 0; /* let Swift promote dense numeric PACKED_SV array to PACKED_DOUBLE */
        }
        uint32_t savedNursery = vm->nurseryPtr;
        uint32_t sv = 0;
        if (__builtin_expect(!ch_try_pack_sv_fast(vm, arg0, &sv), 0)) return 0;
        if (__builtin_expect(len < st.header.extra, 1)) {
            uint32_t newLen = len + 1u;
            memcpy(cage + ac.storage + sizeof(ChSmallValueArrayCell) + (size_t)len * 4u, &sv, 4u);
            memcpy(cage + ac.storage + offsetof(ChSmallValueArrayCell, len), &newLen, 4u);
            memcpy(cage + arrOff + offsetof(ChArrayCell, header.extra), &newLen, 4u);
            ch_check_write_barrier(vm, ac.storage, sv);
            *outRet = ch_f64_to_u64((double)newLen);
            return 1;
        }
        uint32_t cap = st.header.extra;
        if (cap > 0 && cap <= 32768u) {
            uint32_t newCap = cap * 2u;
            uint32_t stBytes = (uint32_t)(((sizeof(ChSmallValueArrayCell) + (size_t)newCap * 4u) + 7u) & ~7u);
            uint32_t newOff = vm->nurseryPtr;
            if (newOff + stBytes <= vm->nurseryEnd && newOff + stBytes >= newOff) {
                vm->nurseryPtr = newOff + stBytes;
                uint32_t newLen = len + 1u;
                ChSmallValueArrayCell nst = { { CH_CELL_SV_ARRAY, vm->allocFlags, 0, newCap }, newLen, 0 };
                memcpy(cage + newOff, &nst, sizeof(nst));
                if (len > 0) {
                    memcpy(cage + newOff + sizeof(ChSmallValueArrayCell), cage + ac.storage + sizeof(ChSmallValueArrayCell), (size_t)len * 4u);
                }
                memcpy(cage + newOff + sizeof(ChSmallValueArrayCell) + (size_t)len * 4u, &sv, 4u);
                memcpy(cage + arrOff + offsetof(ChArrayCell, storage), &newOff, 4u);
                memcpy(cage + arrOff + offsetof(ChArrayCell, header.extra), &newLen, 4u);
                ch_check_write_barrier(vm, arrOff, newOff | CH_STAG_OBJECT);
                *outRet = ch_f64_to_u64((double)newLen);
                return 1;
            }
        }
        vm->nurseryPtr = savedNursery;
        return 0;
    }

    if (ac.header.aux == CH_ELEM_PACKED_DOUBLE && ch_is_number(arg0)) {
        ChDoubleArrayCell st;
        memcpy(&st, cage + ac.storage, sizeof(st));
        if (__builtin_expect(st.len != len, 0)) return 0;
        double dv = ch_u64_to_f64(arg0);
        if (__builtin_expect(len < st.header.extra, 1)) {
            uint32_t newLen = len + 1u;
            memcpy(cage + ac.storage + sizeof(ChDoubleArrayCell) + (size_t)len * 8u, &dv, 8u);
            memcpy(cage + ac.storage + offsetof(ChDoubleArrayCell, len), &newLen, 4u);
            memcpy(cage + arrOff + offsetof(ChArrayCell, header.extra), &newLen, 4u);
            *outRet = ch_f64_to_u64((double)newLen);
            return 1;
        }
        uint32_t cap = st.header.extra;
        if (cap > 0 && cap <= 32768u) {
            uint32_t newCap = cap * 2u;
            uint32_t stBytes = (uint32_t)(((sizeof(ChDoubleArrayCell) + (size_t)newCap * 8u) + 7u) & ~7u);
            uint32_t newOff = vm->nurseryPtr;
            if (newOff + stBytes <= vm->nurseryEnd && newOff + stBytes >= newOff) {
                vm->nurseryPtr = newOff + stBytes;
                uint32_t newLen = len + 1u;
                ChDoubleArrayCell nst = { { CH_CELL_DOUBLE_ARRAY, vm->allocFlags, 0, newCap }, newLen, 0 };
                memcpy(cage + newOff, &nst, sizeof(nst));
                if (len > 0) {
                    memcpy(cage + newOff + sizeof(ChDoubleArrayCell), cage + ac.storage + sizeof(ChDoubleArrayCell), (size_t)len * 8u);
                }
                memcpy(cage + newOff + sizeof(ChDoubleArrayCell) + (size_t)len * 8u, &dv, 8u);
                memcpy(cage + arrOff + offsetof(ChArrayCell, storage), &newOff, 4u);
                memcpy(cage + arrOff + offsetof(ChArrayCell, header.extra), &newLen, 4u);
                ch_check_write_barrier(vm, arrOff, newOff | CH_STAG_OBJECT);
                *outRet = ch_f64_to_u64((double)newLen);
                return 1;
            }
        }
    }
    return 0;
}

/* Shared fast path for `a[i] = v` on a plain array when `i == a.length` (append via
 * ch_try_array_append_fast) or when filling a `CH_SV_EMPTY` hole below `length` in a
 * PACKED_SV array (e.g. `new Array(n); a[i] = v`). Both add an own element, so they guard
 * extensibility and pristine Array.prototype / Object.prototype shapes. Returns 1 when stored. */
static inline int ch_set_elem_append_fast(ChVmState *vm, uint64_t obj, uint64_t key, uint64_t val) {
    if (__builtin_expect(vm->gcStress != 0 || !ch_is_object(obj) || !ch_is_number(key), 0)) return 0;
    const uint32_t off = ch_as_ptr(obj);
    if (__builtin_expect(off == 0u, 0)) return 0;
    uint8_t *cage = vm->cageBase;
    ChArrayCell ac;
    memcpy(&ac, cage + off, sizeof(ac));
    if (__builtin_expect(ac.header.kind != CH_CELL_ARRAY, 0)) return 0;
    const double kd = ch_u64_to_f64(key);
    if (kd == (double)ac.header.extra) {
        uint64_t newLen;
        return ch_try_array_append_fast(vm, cage, obj, val, &newLen);
    }
    if (!(kd >= 0.0 && kd < (double)ac.header.extra)) return 0;
    const uint32_t idx = (uint32_t)kd;
    if ((double)idx != kd) return 0;
    if (ac.header.aux != CH_ELEM_PACKED_SV || ac.storage == 0u || ac.proto != vm->arrayProto ||
        (ac.header.flags & (CH_FLAG_ARRAY_HAS_PROPS | CH_FLAG_FROZEN | CH_FLAG_NON_EXTENSIBLE)) != 0 ||
        vm->objectProto == 0u) {
        return 0;
    }
    ChObjectCell ap, op;
    memcpy(&ap, cage + vm->arrayProto, sizeof(ap));
    memcpy(&op, cage + vm->objectProto, sizeof(op));
    if (ap.header.extra != vm->safeArrayProtoShape || ap.proto != vm->objectProto ||
        op.header.extra != vm->safeObjectProtoShape || op.proto != 0u) {
        return 0;
    }
    uint32_t slen;
    memcpy(&slen, cage + ac.storage + offsetof(ChSmallValueArrayCell, len), 4);
    if (idx >= slen) return 0;
    const size_t slotOff = (size_t)ac.storage + sizeof(ChSmallValueArrayCell) + (size_t)idx * 4u;
    uint32_t cur;
    memcpy(&cur, cage + slotOff, 4);
    if (cur != CH_SV_EMPTY) return 0;
    uint32_t sv;
    if (!ch_try_pack_sv_fast(vm, val, &sv)) return 0;
    memcpy(cage + slotOff, &sv, 4);
    ch_check_write_barrier(vm, ac.storage, sv);
    return 1;
}

/* Shared fast loose equality (== / !=) for nullish, same-type strings/objects/closures/booleans.
 * Returns 1 (equal), 0 (not equal), or -1 (needs ToPrimitive / coercion slow path). */
CH_AOT_INLINE int ch_loose_eq_fast(const uint8_t *cage, uint64_t a, uint64_t b) {
    const int aNullish = a == CH_ETAG_UNDEFINED || a == CH_ETAG_NULL;
    const int bNullish = b == CH_ETAG_UNDEFINED || b == CH_ETAG_NULL;
    if (aNullish || bNullish) {
        return (aNullish && bNullish) ? 1 : 0;
    }
    if (a == b && !ch_is_number(a)) return 1;
    if ((ch_is_object(a) || ch_is_closure(a)) && (ch_is_object(b) || ch_is_closure(b))) return 0;
    if ((a == CH_ETAG_FALSE || a == CH_ETAG_TRUE) && (b == CH_ETAG_FALSE || b == CH_ETAG_TRUE)) return 0;
    if (ch_is_string(a) && ch_is_string(b)) return ch_str_eq_fast(cage, a, b);
    return -1;
}

#if !defined(CH_AOT_MODULE)
static inline int ch_default_has_instance_abi(const ChVmState *vm, const uint8_t *cage, const ChClosureCell *cl) {
    if (vm->hasInstanceDefined != 0) return 0;
    uint32_t cur;
    memcpy(&cur, cage + cl->pad + offsetof(ChObjectCell, proto), sizeof(cur));
    for (uint32_t steps = 0; steps < 64u; steps++) {
        if (cur == 0 || cur == vm->functionProto) return 1;
        ChCellHeader hdr;
        memcpy(&hdr, cage + cur, sizeof(hdr));
        if (hdr.kind == CH_CELL_OBJECT) {
            memcpy(&cur, cage + cur + offsetof(ChObjectCell, proto), sizeof(cur));
        } else if (hdr.kind == CH_CELL_CLOSURE) {
            ChClosureCell c2;
            memcpy(&c2, cage + cur, sizeof(c2));
            if (c2.pad != 0) {
                memcpy(&cur, cage + c2.pad + offsetof(ChObjectCell, proto), sizeof(cur));
                continue;
            }
            const uint32_t denseId = ch_resolve_dense_fn_id(vm, c2.header.extra);
            if (denseId == UINT32_MAX) return 0;
            const ChFuncMeta *m = &vm->funcs[denseId];
            return (m->pad0 & CH_FUNC_FLAG_PLAIN_FN_PROTO) != 0 && (m->pad1 & CH_FUNC_PAD1_REALM_MASK) == (uint16_t)vm->padFast;
        } else if (hdr.kind == CH_CELL_NATIVE_FN) {
            if (vm->hasUserNativeProto == 0 &&
                (hdr.flags & (CH_FLAG_JSI_HOST_FN | CH_FLAG_NATIVE_CUSTOM_PROTO)) == 0 &&
                hdr.aux != CH_NATIVE_FAST_BOUND) {
                return 1;
            }
            return 0;
        } else {
            return 0;
        }
    }
    return 0;
}

/* Shared OrdinaryHasInstance fast path for `lhs instanceof rhs` (no allocations, no GC).
 * Handles both JS constructor closures and native constructors (e.g. Date, Set, Array, Error, Promise).
 * Returns 1 (true), 0 (false), or -1 (needs slow path). */
static CH_NOINLINE CH_UNUSED CH_PRESERVE_MOST int ch_instanceof_fast(const ChVmState *vm, const uint8_t *cage, uint64_t lhs, uint64_t rhs) {
    uint32_t targetProto = 0;
    if (ch_is_closure(rhs)) {
        ChClosureCell cl;
        memcpy(&cl, cage + ch_as_ptr(rhs), sizeof(cl));
        if ((cl.header.flags & CH_FLAG_NON_CTOR) != 0 || cl.env == 0) return -1;
        if (cl.pad != 0 && !ch_default_has_instance_abi(vm, cage, &cl)) return -1;
        targetProto = cl.env;
    } else if (ch_is_object(rhs)) {
        if (vm->hasInstanceDefined != 0 || vm->hasUserNativeProto != 0) return -1;
        uint32_t rhsOff = ch_as_ptr(rhs);
        if (rhsOff == 0) return -1;
        ChNativeFnCell nf;
        memcpy(&nf, cage + rhsOff, sizeof(nf));
        if (nf.header.kind != CH_CELL_NATIVE_FN ||
            (nf.header.flags & (CH_FLAG_JSI_HOST_FN | CH_FLAG_NATIVE_CUSTOM_PROTO)) != 0 ||
            nf.header.aux == CH_NATIVE_FAST_BOUND ||
            nf.proto == 0) {
            return -1;
        }
        targetProto = nf.proto;
    } else {
        return -1;
    }
    uint32_t cur = 0;
    if (ch_is_object(lhs)) {
        cur = ch_as_ptr(lhs);
    } else if (ch_is_closure(lhs)) {
        uint32_t clOff = ch_as_ptr(lhs);
        if (clOff == 0) return 0;
        ChClosureCell lcl;
        memcpy(&lcl, cage + clOff, sizeof(lcl));
        if (lcl.pad != 0) {
            memcpy(&cur, cage + lcl.pad + offsetof(ChObjectCell, proto), sizeof(cur));
        } else {
            const uint32_t denseId = ch_resolve_dense_fn_id(vm, lcl.header.extra);
            if (denseId == UINT32_MAX) return -1;
            const ChFuncMeta *m = &vm->funcs[denseId];
            if ((m->pad0 & CH_FUNC_FLAG_PLAIN_FN_PROTO) == 0 ||
                (m->pad1 & CH_FUNC_PAD1_REALM_MASK) != (uint16_t)vm->padFast) {
                return -1;
            }
            cur = vm->functionProto;
        }
        if (cur == targetProto) return 1;
    } else {
        return 0;
    }
    for (uint32_t steps = 0; steps <= 128u && cur != 0; steps++) {
        ChCellHeader hdr;
        memcpy(&hdr, cage + cur, sizeof(hdr));
        uint32_t proto;
        if (hdr.kind == CH_CELL_OBJECT) {
            memcpy(&proto, cage + cur + offsetof(ChObjectCell, proto), sizeof(proto));
        } else if (hdr.kind == CH_CELL_ARRAY) {
            memcpy(&proto, cage + cur + offsetof(ChArrayCell, proto), sizeof(proto));
        } else if (hdr.kind == CH_CELL_TYPED_ARRAY && (hdr.flags & CH_FLAG_TA_HAS_PROPS) == 0 && hdr.aux < 12u) {
            proto = vm->typedArraySubProtos[hdr.aux];
            if (proto == 0) return -1;
        } else if (hdr.kind == CH_CELL_DATA_VIEW && (hdr.flags & CH_FLAG_TA_HAS_PROPS) == 0) {
            proto = vm->dataViewProto;
            if (proto == 0) return -1;
        } else {
            return -1;
        }
        if (proto == targetProto) return 1;
        cur = proto;
    }
    return cur == 0 ? 0 : -1;
}
#else
static inline int ch_instanceof_fast(const ChVmState *vm, const uint8_t *cage, uint64_t lhs, uint64_t rhs) {
    return vm->aotHelpers->instanceofFast(vm, cage, lhs, rhs);
}
#endif /* !defined(CH_AOT_MODULE) */

/* Inline 1-hop instanceof fast path for plain constructors (avoids indirect aotHelpers call on
 * non-object primitives and direct instances such as `term instanceof sc_Pair`). */
CH_AOT_INLINE int ch_aot_instanceof_inline(const ChVmState *vm, const uint8_t *cage, uint64_t lhs, uint64_t rhs) {
    if (__builtin_expect(vm->hasInstanceDefined == 0 && ch_is_closure(rhs), 1)) {
        uint32_t rhsOff = ch_as_ptr(rhs);
        if (__builtin_expect(rhsOff != 0, 1)) {
            ChClosureCell cl;
            memcpy(&cl, cage + rhsOff, sizeof(cl));
            if (__builtin_expect((cl.header.flags & CH_FLAG_NON_CTOR) == 0 && cl.env != 0 && cl.pad == 0, 1)) {
                if (!ch_is_object(lhs)) {
                    return ch_is_closure(lhs) ? -1 : 0;
                }
                uint32_t lhsOff = ch_as_ptr(lhs);
                if (__builtin_expect(lhsOff != 0, 1)) {
                    ChCellHeader lh;
                    memcpy(&lh, cage + lhsOff, sizeof(lh));
                    if (__builtin_expect(lh.kind == CH_CELL_OBJECT, 1)) {
                        uint32_t proto;
                        memcpy(&proto, cage + lhsOff + offsetof(ChObjectCell, proto), sizeof(proto));
                        if (proto == cl.env) return 1;
                        if (proto == 0 || (proto == vm->objectProto && cl.env != vm->objectProto)) return 0;
                    }
                }
            }
        }
    }
    return ch_instanceof_fast(vm, cage, lhs, rhs);
}

/* -------------------------------------------------------------------------
 * C11 Generational Copying + Incremental Mark-Sweep GC (GC.c)
 * ------------------------------------------------------------------------- */

#define CH_GC_NUM_FREE_CLASSES 32u

typedef struct {
    uint8_t *base;
    uint32_t nurseryStart;
    uint32_t nurseryEnd;
    uint32_t dstStart;
    uint32_t dstPtr;
    uint32_t dstEnd;
    uint32_t isMajor;
    uint32_t poisoned;
    /* When non-NULL (major GC / incremental mark), GC marks each visited live dictionary shape
     * directly in C without a Swift callback. NULL in a plain minor GC. */
    ChShapeStore *dictShapeStore;
    /* Called when the inline copy of a host arena string does not fit below dstEnd / frontierEnd.
     * The cell is 24 bytes in the nursery, so the worst case of the GC does not include its bytes.
     * The function makes `needed` more bytes usable at the destination frontier and moves dstEnd /
     * frontierEnd, or changes nothing. */
    void (*growDst)(void *growCtx, void *gcCtx, uint64_t needed);
    void *growDstCtx;
    /* Incremental tri-color mark-sweep fields */
    uint32_t isMarkOnly;        /* 1 during Initial Mark / Final Remark root scan (never moves cells) */
    uint32_t skipPicInvalidate; /* 1 during Initial Mark so mutator PICs stay warm across slices */
    uint32_t isIncMarking;      /* 1 during minor GC while an incremental mark cycle is active */
    uint32_t markBase;          /* oldFromStart at Initial Mark */
    uint32_t markSpan;          /* markCeiling - markBase; cells at >= markCeiling are allocate-black */
    uint32_t markStackCount;
    uint32_t markStackCap;
    uint32_t useFreeLists;      /* 1 during minor GC when free-list LAB reuse is enabled */
    uint64_t *markBitmap;       /* 1 bit per 8-byte granule in [markBase ..< markBase + markSpan) */
    uint32_t *markStack;        /* gray worklist of 8-byte-aligned old-gen cell offsets */
    uint64_t markedBytes;       /* total live bytes marked in [markBase ..< markCeiling) */
    void (*growMarkStack)(void *ctx, void *gcCtx);
    void *growMarkStackCtx;
    /* DFS minor evacuation & segregated free-list LAB state */
    uint32_t frontierStart;
    uint32_t frontierPtr;
    uint32_t frontierEnd;
    uint32_t curLabStart;
    uint32_t curLabIsFrontier;
    uint32_t labRefills;        /* count of LAB switches during minor GC (diagnostic) */
    uint32_t evacStackCount;    /* LIFO DFS worklist of promoted non-leaf old-gen offsets */
    uint32_t evacStackCap;
    uint32_t freeListMask;
    uint32_t sweepCursor;       /* on-demand lazy sweep cursor during minor GC (.sweeping phase) */
    uint32_t sweepEnd;
    uint32_t sweepBudget;       /* remaining weighted sweep budget for lazy sweep inside minor GC */
    uint64_t freeListBytes;
    uint64_t sweptLiveBytes;    /* exact live bytes seen by ch_gc_sweep_slice */
    uint64_t promotedBytes;
    uint32_t *evacStack;
    void (*growEvacStack)(void *ctx, void *gcCtx);
    void *growEvacStackCtx;
    uint32_t *freeListHeads;    /* CH_GC_NUM_FREE_CLASSES head offsets (0 = empty) */
} ChGcCtx;

uint32_t ch_gc_evacuate_ptr(ChGcCtx *ctx, uint32_t off);
uint64_t ch_gc_evacuate_val(ChGcCtx *ctx, uint64_t val);
void ch_gc_evacuate_val_slice(ChGcCtx *ctx, uint64_t *vals, uint32_t count);
void ch_gc_evacuate_frames(
    ChGcCtx *ctx,
    ChCallFrame *frameStack,
    ChCallFrame *topFp,
    const ChFuncMeta *funcMeta
);
void ch_gc_minor_scan_remembered(ChGcCtx *ctx, const uint32_t *remembered, uint32_t count);
uint32_t ch_gc_cheney_scan(ChGcCtx *ctx, uint32_t scanPtr);
void ch_gc_dfs_scan_evac(ChGcCtx *ctx);
void ch_gc_finish_minor_labs(ChGcCtx *ctx);
void ch_gc_scan_cells_for_mark(ChGcCtx *ctx, const uint32_t *offsets, uint32_t count, uint32_t clearRemembered);
uint32_t ch_gc_mark_slice(ChGcCtx *ctx, uint32_t byteBudget);
uint32_t ch_gc_sweep_slice(
    uint8_t *base,
    uint32_t cursor,
    uint32_t sweepEnd,
    uint32_t byteBudget,
    const uint64_t *markBitmap,
    uint32_t markBase,
    uint32_t *freeListHeads,
    uint32_t *freeListMask,
    uint64_t *freeListBytes,
    uint32_t *oldPtrInOut,
    uint64_t *sweptLiveBytesInOut
);
uint32_t ch_gc_free_list_alloc(
    uint8_t *base,
    uint32_t size,
    uint32_t *freeListHeads,
    uint32_t *freeListMask,
    uint64_t *freeListBytes
);
uint32_t ch_gc_free_list_pop_window(
    uint8_t *base,
    uint32_t minSize,
    uint32_t *freeListHeads,
    uint32_t *freeListMask,
    uint64_t *freeListBytes,
    uint32_t *outBlockSize
);
void ch_gc_free_list_return_span(
    uint8_t *base,
    uint32_t off,
    uint32_t spanBytes,
    uint32_t *freeListHeads,
    uint32_t *freeListMask,
    uint64_t *freeListBytes
);
void ch_gc_stamp_old_gen(uint8_t *base, uint32_t start, uint32_t end);

/* Evacuate/mark active microtasks queue entries [head ..< tail) directly in C. */
void ch_gc_evacuate_microtasks(ChGcCtx *ctx, ChMicrotaskEntry *buf, uint32_t head, uint32_t tail);

/* Clear ephemeral cage-offset caches (forInCache, objectKeysCache, symForCache, utf16Cache) in one C pass. */
void ch_gc_clear_ephemeral_caches(ChVmState *vm);

typedef struct {
    uint32_t survivingCount;
    uint32_t deadCount;
    uint64_t survivingTotalNative;
    uint64_t survivingPreMarkNative;
    uint64_t survivingExplicit;
    uint64_t deadExplicit;
} ChGcFinalizerSweepResult;

ChGcFinalizerSweepResult ch_gc_sweep_nursery_finalizers(
    const uint8_t *base,
    const uint32_t *nurseryBuf,
    uint32_t nurseryCount,
    uint32_t *outSurvivingOld,
    uint32_t *outDead
);

ChGcFinalizerSweepResult ch_gc_sweep_old_finalizers_mark(
    const uint8_t *base,
    uint32_t *oldBuf,
    uint32_t oldCount,
    uint32_t preMarkCutoff,
    const uint64_t *markBitmap,
    uint32_t markBase,
    uint32_t markCeiling,
    uint32_t oldPtr,
    uint32_t *outDead
);

ChGcFinalizerSweepResult ch_gc_sweep_finalizers_major(
    const uint8_t *base,
    const uint32_t *nurseryBuf,
    uint32_t nurseryCount,
    uint32_t *oldBufInOut,
    uint32_t oldCount,
    uint32_t *outDead
);

void ch_gc_sum_native_pressure(
    const uint8_t *base,
    const uint32_t *buf,
    uint32_t count,
    uint64_t *outTotal,
    uint64_t *outExplicit
);

typedef enum {
    CH_GC_RESOLVE_MINOR = 0,
    CH_GC_RESOLVE_MAJOR_COPY = 1,
    CH_GC_RESOLVE_OLD_MARK = 2
} ChGcResolveMode;

typedef struct {
    const uint8_t *base;
    const uint64_t *markBitmap;
    uint32_t mode;
    uint32_t rangeStart;
    uint32_t rangeEnd;
    uint32_t oldPtr;
} ChGcResolveInfo;

/* Resolves a live cell offset under the active GC phase, returning the new offset or 0 if dead. */
static inline uint32_t ch_gc_resolve_alive(const ChGcResolveInfo *info, uint32_t off) {
    if (off == 0u) return 0u;
    if (info->mode == (uint32_t)CH_GC_RESOLVE_MINOR) {
        if (off < info->rangeStart || off >= info->rangeEnd) return off;
        ChCellHeader hdr;
        memcpy(&hdr, info->base + off, sizeof(hdr));
        return (hdr.flags & CH_FLAG_FORWARDED) != 0u ? hdr.extra : 0u;
    }
    if (info->mode == (uint32_t)CH_GC_RESOLVE_MAJOR_COPY) {
        if (off >= info->rangeStart && off < info->rangeEnd) return off;
        ChCellHeader hdr;
        memcpy(&hdr, info->base + off, sizeof(hdr));
        return (hdr.flags & CH_FLAG_FORWARDED) != 0u ? hdr.extra : 0u;
    }
    if (off >= info->rangeEnd) return off < info->oldPtr ? off : 0u;
    if (off < info->rangeStart || info->markBitmap == NULL) return 0u;
    uint32_t gran = (off - info->rangeStart) >> 3;
    return ((info->markBitmap[gran >> 6] >> (gran & 63u)) & 1ULL) != 0ULL ? off : 0u;
}

int ch_gc_visit_collections(
    ChGcCtx *ctx,
    ChVmState *vm,
    const ChGcResolveInfo *info,
    uint32_t gcId,
    int youngOnly
);

void ch_gc_update_collections(
    ChVmState *vm,
    const ChGcResolveInfo *info,
    int isMinor,
    int64_t *liveBytesInOut
);

/* The CH_SYMBOL_PRIVATE* bits of a key, or 0 for all keys that script code can have. */
static inline CH_UNUSED uint32_t ch_private_key_bits(const uint8_t *cage, uint64_t key) {
    if (!ch_is_cell(key) || ch_as_ptr(key) == 0u) return 0u;
    ChCellHeader hdr;
    memcpy(&hdr, cage + ch_as_ptr(key), sizeof(hdr));
    return hdr.kind == CH_CELL_SYMBOL ? hdr.aux & (CH_SYMBOL_PRIVATE | CH_SYMBOL_PRIVATE_DEFINE) : 0u;
}

#if !defined(__swift__)
/* Stores undefined in n registers, two per store pair. The empty asm statements keep Clang from
 * turning the loop into an out-of-line memset_pattern16 call on every JS call frame push. */
static inline __attribute__((always_inline)) void ch_fill_undefined_regs(uint64_t *dst, uint32_t n) {
    uint64_t undefBits = CH_ETAG_UNDEFINED;
    __asm__("" : "+r"(undefBits));
    while (n >= 2u) {
        __asm__("" : "+r"(dst));
        dst[0] = undefBits;
        dst[1] = undefBits;
        dst += 2;
        n -= 2u;
    }
    if (n != 0u) *dst = undefBits;
}

/* Stores CH_SV_UNDEFINED in the `cap` (even) inline slots at `slots`, 8 bytes at a time, with no
 * memset_pattern16 call (see ch_fill_undefined_regs). */
static inline __attribute__((always_inline)) void ch_fill_undefined_slots(uint8_t *slots, uint32_t cap) {
    uint64_t undef2 = ((uint64_t)CH_SV_UNDEFINED << 32) | (uint64_t)CH_SV_UNDEFINED;
    __asm__("" : "+r"(undef2));
    for (uint32_t i = 0; i < cap; i += 2u) {
        __asm__("" : "+r"(slots));
        memcpy(slots + (size_t)i * 4u, &undef2, 8);
    }
}

#if !defined(CH_AOT_MODULE)
static inline int ch_pic_has_kind(const ChPic4 *ic, uint32_t kindEpoch) {
    return ic->entries[0].kindEpoch == kindEpoch || ic->entries[1].kindEpoch == kindEpoch ||
           ic->entries[2].kindEpoch == kindEpoch || ic->entries[3].kindEpoch == kindEpoch;
}

/* Shared PIC lookup for closure, native function, array, and string receivers: reads
 * CH_PIC_CLOSURE_PROTOTYPE, CH_PIC_FN_OWN_INLINE, CH_PIC_FN_PROTO_INLINE,
 * CH_PIC_CLOSURE_PROTO_INLINE, CH_PIC_NATIVE_PROTOTYPE, CH_PIC_NATIVE_PROTO_INLINE,
 * CH_PIC_ARRAY_PROTO_INLINE, CH_PIC_STRING_PROTO_INLINE, and CH_PIC_HOLDER_ABSENT.
 * Read-only (no allocations, no GC); returns 1 on hit (*outVal set), 0 on miss. */
CH_AOT_INLINE int ch_get_prim_method_fast(
    const ChVmState *vm,
    const uint8_t *cage,
    uint32_t epoch,
    uint64_t recv,
    const ChPic4 *ic,
    uint64_t *outVal
) {
    uint32_t holder, kind;
    uint32_t auxKey = 0;
    if (ch_is_closure(recv)) {
        const uint32_t off = ch_as_ptr(recv);
        if (off == 0) return 0;
        ChClosureCell cl;
        memcpy(&cl, cage + off, sizeof(cl));
        if (cl.env != 0 && (cl.header.flags & CH_FLAG_NON_CTOR) == 0 &&
            ch_pic_has_kind(ic, (epoch << 8) | CH_PIC_CLOSURE_PROTOTYPE)) {
            ChCellHeader ph;
            memcpy(&ph, cage + cl.env, sizeof(ph));
            *outVal = (ph.kind == CH_CELL_CLOSURE ? CH_PTAG_CLOSURE : CH_PTAG_OBJECT) | (uint64_t)cl.env;
            return 1;
        }
        if (cl.pad == 0 && ch_pic_has_kind(ic, (epoch << 8) | CH_PIC_CLOSURE_NAME)) {
            const uint32_t denseId = ch_resolve_dense_fn_id(vm, cl.header.extra);
            if (denseId != UINT32_MAX && vm->funcs[denseId].nameVal != 0u) {
                *outVal = vm->funcs[denseId].nameVal;
                return 1;
            }
        }
        if (cl.pad != 0) {
            ChObjectCell po;
            memcpy(&po, cage + cl.pad, sizeof(po));
            if (po.proto != 0) {
                const uint32_t fw = (epoch << 8) | CH_PIC_FN_PROTO_INLINE;
                for (int i = 0; i < 4; i++) {
                    const ChPicEntry *e = &ic->entries[i];
                    if (e->kindEpoch != fw || e->shapeId != po.header.extra || e->aux != po.proto) continue;
                    uint32_t sv;
                    memcpy(&sv, cage + po.proto + sizeof(ChObjectCell) + (size_t)e->slot * 4u, 4);
                    if (sv == CH_SV_EMPTY) return 0;
                    if ((sv & CH_STAG_MASK) == CH_STAG_CLOSURE) {
                        *outVal = CH_PTAG_CLOSURE | (uint64_t)(sv & ~7u);
                        return 1;
                    }
                    if ((sv & CH_STAG_MASK) == CH_STAG_OBJECT && (sv & ~7u) != 0) {
                        ChCellHeader vh;
                        memcpy(&vh, cage + (sv & ~7u), sizeof(vh));
                        if (vh.kind == CH_CELL_ACCESSOR) return 0;
                    }
                    *outVal = ch_unpack_sv(cage, sv);
                    return 1;
                }
            }
            holder = cl.pad;
            kind = CH_PIC_FN_OWN_INLINE;
        } else {
            const uint32_t denseId = ch_resolve_dense_fn_id(vm, cl.header.extra);
            if (denseId != UINT32_MAX) {
                const ChFuncMeta *cfm = &vm->funcs[denseId];
                if ((cfm->pad0 & CH_FUNC_FLAG_PLAIN_FN_PROTO) == 0 || (cfm->pad1 & CH_FUNC_PAD1_REALM_MASK) != (uint16_t)vm->padFast) return 0;
            } else {
                const uint32_t rawFnId = cl.header.extra;
                if (vm->mappedFuncTable == NULL || rawFnId < vm->mappedBaseFnId ||
                    vm->mappedRealmPad != vm->padFast) return 0;
                const uint32_t localId = rawFnId - vm->mappedBaseFnId;
                if (localId >= vm->mappedFuncCount || !ch_mapped_is_plain_fn(vm, localId)) return 0;
            }
            holder = vm->functionProto;
            kind = CH_PIC_CLOSURE_PROTO_INLINE;
        }
    } else if (ch_is_object(recv)) {
        const uint32_t off = ch_as_ptr(recv);
        if (off == 0) return 0;
        ChArrayCell ac;
        memcpy(&ac, cage + off, sizeof(ac));
        if (ac.header.kind == CH_CELL_NATIVE_FN) {
            ChNativeFnCell nf;
            memcpy(&nf, cage + off, sizeof(nf));
            if (nf.proto != 0 && ch_pic_has_kind(ic, (epoch << 8) | CH_PIC_NATIVE_PROTOTYPE)) {
                *outVal = CH_PTAG_OBJECT | (uint64_t)nf.proto;
                return 1;
            }
            if ((nf.header.flags & CH_FLAG_JSI_HOST_FN) != 0) return 0;
            if (nf.hostId != 0) {
                holder = nf.hostId;
                kind = CH_PIC_FN_OWN_INLINE;
            } else {
                holder = vm->functionProto;
                kind = CH_PIC_NATIVE_PROTO_INLINE;
                auxKey = nf.header.extra;
            }
        } else if (ac.header.kind == CH_CELL_DATA_VIEW) {
            if ((ac.header.flags & CH_FLAG_TA_HAS_PROPS) != 0) return 0;
            holder = vm->dataViewProto;
            kind = CH_PIC_DATAVIEW_PROTO_INLINE;
        } else {
            if (ac.header.kind != CH_CELL_ARRAY || (ac.header.flags & CH_FLAG_ARRAY_HAS_PROPS) != 0) return 0;
            holder = ac.proto;
            kind = CH_PIC_ARRAY_PROTO_INLINE;
        }
    } else if (ch_is_string(recv)) {
        holder = vm->stringProto;
        kind = CH_PIC_STRING_PROTO_INLINE;
    } else if (ch_is_number(recv)) {
        holder = vm->numberProto;
        kind = CH_PIC_NUMBER_PROTO_INLINE;
    } else {
        return 0;
    }
    if (holder == 0) return 0;
    ChObjectCell ho;
    memcpy(&ho, cage + holder, sizeof(ho));
    if (ho.header.kind != CH_CELL_OBJECT) return 0;
    const uint32_t want = (epoch << 8) | kind;
    for (int i = 0; i < 4; i++) {
        const ChPicEntry *e = &ic->entries[i];
        if (e->kindEpoch != want || e->shapeId != ho.header.extra) continue;
        if (kind == CH_PIC_NATIVE_PROTO_INLINE) {
            if (e->aux != auxKey) continue;
        } else if (kind != CH_PIC_FN_OWN_INLINE && e->aux != holder) {
            continue;
        }
        const uint32_t slot = e->slot;
        uint32_t sv;
        if (slot < ho.header.aux) {
            memcpy(&sv, cage + holder + sizeof(ChObjectCell) + (size_t)slot * 4u, 4);
        } else {
            if (ho.overflow == 0) return 0;
            const uint32_t oi = slot - ho.header.aux;
            uint32_t olen;
            memcpy(&olen, cage + ho.overflow + offsetof(ChSmallValueArrayCell, len), 4);
            if (oi >= olen) return 0;
            memcpy(&sv, cage + ho.overflow + sizeof(ChSmallValueArrayCell) + (size_t)oi * 4u, 4);
        }
        if (sv == CH_SV_EMPTY) return 0;
        if ((sv & CH_STAG_MASK) == CH_STAG_CLOSURE) {
            *outVal = CH_PTAG_CLOSURE | (uint64_t)(sv & ~7u);
            return 1;
        }
        if ((sv & CH_STAG_MASK) == CH_STAG_OBJECT && (sv & ~7u) != 0) {
            ChCellHeader vh;
            memcpy(&vh, cage + (sv & ~7u), sizeof(vh));
            if (vh.kind == CH_CELL_ACCESSOR) return 0;
        }
        *outVal = ch_unpack_sv(cage, sv);
        return 1;
    }
    if ((kind == CH_PIC_ARRAY_PROTO_INLINE || kind == CH_PIC_CLOSURE_PROTO_INLINE || kind == CH_PIC_STRING_PROTO_INLINE) &&
        ho.proto != 0) {
        const uint32_t aw = (epoch << 8) | CH_PIC_HOLDER_ABSENT;
        for (int i = 0; i < 4; i++) {
            const ChPicEntry *e = &ic->entries[i];
            if (e->kindEpoch != aw || e->shapeId != ho.header.extra) continue;
            ChObjectCell p2;
            memcpy(&p2, cage + ho.proto, sizeof(p2));
            if (p2.header.kind != CH_CELL_OBJECT || p2.header.extra != e->slot || p2.proto != 0) return 0;
            *outVal = CH_ETAG_UNDEFINED;
            return 1;
        }
    }
    return 0;
}

/* -------------------------------------------------------------------------
 * Compact AOT Inline Helpers (small always_inline hot paths + cold fallbacks)
 *
 * Keeps large multi-hundred-function AOT modules (like v8-v7) fast to compile
 * and tight in I-cache while executing monomorphic & 4-shape polymorphic
 * property/method/array operations 100% inline with zero function calls.
 * ------------------------------------------------------------------------- */
#endif /* !defined(CH_AOT_MODULE) */

static CH_NOINLINE CH_UNUSED CH_PRESERVE_MOST uint64_t ch_aot_unpack_sv_cold(const uint8_t *cage, uint32_t sv) {
    return ch_unpack_sv(cage, sv);
}

CH_AOT_INLINE uint64_t ch_aot_unpack_sv(const uint8_t *cage, uint32_t sv) {
    uint32_t tag = sv & CH_STAG_MASK;
    if (__builtin_expect(tag == CH_STAG_OBJECT, 1)) return CH_PTAG_OBJECT | (uint64_t)sv;
    if (__builtin_expect(tag == CH_STAG_SMI, 1)) {
        return ch_f64_to_u64_nonan((double)(((int32_t)sv) >> 3));
    }
    if (__builtin_expect(tag == CH_STAG_BOXED_DOUBLE, 1)) {
        /* All CH_CELL_BOXED_DOUBLE writes store canonical IEEE-754 bits (LLP 0001). */
        uint64_t bits;
        memcpy(&bits, cage + (sv & ~7u) + 8u, sizeof(bits));
        return bits;
    }
    if (__builtin_expect(tag == CH_STAG_IMMEDIATE, 1)) {
        uint64_t isTrue = (uint64_t)(sv == CH_SV_TRUE);
        return CH_ETAG_EMPTY + (((uint64_t)(sv >> 3) - isTrue) << 47) + isTrue;
    }
    if (__builtin_expect(tag == CH_STAG_STRING, 1)) return CH_PTAG_STRING | (uint64_t)(sv & ~7u);
    if (__builtin_expect(tag == CH_STAG_CLOSURE, 1)) return CH_PTAG_CLOSURE | (uint64_t)(sv & ~7u);
    return ch_aot_unpack_sv_cold(cage, sv);
}

static CH_NOINLINE CH_UNUSED CH_PRESERVE_MOST int ch_aot_pack_sv_noalloc_cold(uint64_t v, uint32_t *outSv) {
    return ch_try_pack_sv_noalloc(v, outSv);
}

CH_AOT_INLINE int ch_aot_pack_smi_fast(uint64_t v, uint32_t *outSv) {
    double d = ch_u64_to_f64(v);
#if defined(__aarch64__) && defined(__ARM_FEATURE_JCVT)
    int32_t i;
    uint32_t exact;
    __asm__("fjcvtzs %w0, %d2\n\tcset %w1, eq" : "=r"(i), "=r"(exact) : "w"(d) : "cc");
    if (__builtin_expect(exact != 0u && ((uint32_t)i + 268435456u) < 536870912u, 1)) {
        *outSv = ((uint32_t)i << 3) | CH_STAG_SMI;
        return 1;
    }
    return 0;
#else
    if (v == 0) { *outSv = CH_STAG_SMI; return 1; }
    if (__builtin_expect(d >= -268435456.0 && d <= 268435455.0, 1)) {
        int32_t i = (int32_t)d;
        if (__builtin_expect((double)i == d && v != UINT64_C(0x8000000000000000), 1)) {
            *outSv = ((uint32_t)i << 3) | CH_STAG_SMI;
            return 1;
        }
    }
    return 0;
#endif
}

CH_AOT_INLINE int ch_aot_pack_nonnum_noalloc(uint64_t v, uint32_t *outSv) {
    if ((v & CH_PTAG_MASK) == CH_PTAG_OBJECT) { *outSv = ((uint32_t)v) | CH_STAG_OBJECT; return 1; }
    if (v == CH_ETAG_NULL) { *outSv = CH_SV_NULL; return 1; }
    if ((v & CH_PTAG_MASK) == CH_PTAG_STRING) { *outSv = ((uint32_t)v) | CH_STAG_STRING; return 1; }
    if (v == CH_ETAG_UNDEFINED) { *outSv = CH_SV_UNDEFINED; return 1; }
    if (v == CH_ETAG_FALSE) { *outSv = CH_SV_FALSE; return 1; }
    if (v == CH_ETAG_TRUE) { *outSv = CH_SV_TRUE; return 1; }
    if ((v & CH_PTAG_MASK) == CH_PTAG_CLOSURE) { *outSv = ((uint32_t)v) | CH_STAG_CLOSURE; return 1; }
    {
        uint32_t csv = 0u;
        int r = ch_aot_pack_sv_noalloc_cold(v, &csv);
        *outSv = csv;
        return r;
    }
}

CH_AOT_INLINE int ch_aot_pack_sv_noalloc(uint64_t v, uint32_t *outSv) {
    if (v < CH_FIRST_TAG_BITS) {
        return ch_aot_pack_smi_fast(v, outSv);
    }
    return ch_aot_pack_nonnum_noalloc(v, outSv);
}

/* Pack SmallValue for a fresh nursery object slot (caller already checked vm->gcStress == 0). */
CH_AOT_INLINE int ch_aot_pack_sv_fresh(ChVmState *vm, uint8_t *cage, uint64_t v, uint32_t *outSv) {
    if (__builtin_expect(v < CH_FIRST_TAG_BITS, 1)) {
        if (ch_aot_pack_smi_fast(v, outSv)) return 1;
        uint32_t off = vm->nurseryPtr;
        uint32_t next = off + 16u;
        if (__builtin_expect(next <= vm->nurseryEnd, 1)) {
            vm->nurseryPtr = next;
            ChCellHeader bhdr = { CH_CELL_BOXED_DOUBLE, (uint8_t)(CH_FLAG_BOXED_OWNED | vm->allocFlags), 0, 0 };
            memcpy(cage + off, &bhdr, sizeof(bhdr));
            memcpy(cage + off + 8u, &v, sizeof(v));
            *outSv = off | CH_STAG_BOXED_DOUBLE;
            return 1;
        }
        return 0;
    }
    return ch_aot_pack_nonnum_noalloc(v, outSv);
}

CH_AOT_INLINE int ch_aot_pack_sv_fast(ChVmState *vm, uint64_t v, uint32_t *outSv) {
    if (__builtin_expect(ch_aot_pack_sv_noalloc(v, outSv), 1)) return 1;
    if (v < CH_FIRST_TAG_BITS && vm->gcStress == 0) {
        uint32_t off = vm->nurseryPtr;
        uint32_t next = off + 16u;
        if (__builtin_expect(next <= vm->nurseryEnd, 1)) {
            vm->nurseryPtr = next;
            ChCellHeader bhdr = { CH_CELL_BOXED_DOUBLE, vm->allocFlags, 0, 0 };
            memcpy(vm->cageBase + off, &bhdr, sizeof(bhdr));
            memcpy(vm->cageBase + off + 8u, &v, sizeof(v));
            *outSv = off | CH_STAG_BOXED_DOUBLE;
            return 1;
        }
    }
    return 0;
}

CH_AOT_INLINE int ch_aot_pack_sv_owned(ChVmState *vm, uint64_t v, uint32_t *outSv) {
    if (__builtin_expect(ch_aot_pack_sv_noalloc(v, outSv), 1)) return 1;
    if (v < CH_FIRST_TAG_BITS && vm->gcStress == 0) {
        uint32_t off = vm->nurseryPtr;
        uint32_t next = off + 16u;
        if (__builtin_expect(next <= vm->nurseryEnd, 1)) {
            vm->nurseryPtr = next;
            ChCellHeader bhdr = { CH_CELL_BOXED_DOUBLE, (uint8_t)(CH_FLAG_BOXED_OWNED | vm->allocFlags), 0, 0 };
            memcpy(vm->cageBase + off, &bhdr, sizeof(bhdr));
            memcpy(vm->cageBase + off + 8u, &v, sizeof(v));
            *outSv = off | CH_STAG_BOXED_DOUBLE;
            return 1;
        }
    }
    return 0;
}

#if !defined(CH_AOT_MODULE)
static CH_NOINLINE CH_UNUSED CH_PRESERVE_MOST int ch_aot_alloc_boxed_owned_cold(
    ChVmState *vm,
    uint8_t *cage,
    uint32_t containerOff,
    uint8_t containerFlags,
    uint32_t slotByteOff,
    uint64_t val
) {
    if (vm->gcStress != 0) return 0;
    uint32_t off = vm->nurseryPtr;
    uint32_t next = off + 16u;
    if (__builtin_expect(next > vm->nurseryEnd, 0)) return 0;
    vm->nurseryPtr = next;
    ChCellHeader bhdr = { CH_CELL_BOXED_DOUBLE, (uint8_t)(CH_FLAG_BOXED_OWNED | vm->allocFlags), 0, 0 };
    memcpy(cage + off, &bhdr, sizeof(bhdr));
    memcpy(cage + off + 8u, &val, sizeof(val));
    uint32_t sv = off | CH_STAG_BOXED_DOUBLE;
    memcpy(cage + slotByteOff, &sv, 4);
    if (__builtin_expect((containerFlags & (CH_FLAG_OLD_GEN | CH_FLAG_REMEMBERED)) == CH_FLAG_OLD_GEN && ch_sv_is_barrier_ptr(vm->barrierLimit, sv), 0)) {
        ch_record_write_barrier(vm, containerOff, containerFlags, sv);
    }
    return 1;
}
#else
static inline int ch_aot_alloc_boxed_owned_cold(
    ChVmState *vm,
    uint8_t *cage,
    uint32_t containerOff,
    uint8_t containerFlags,
    uint32_t slotByteOff,
    uint64_t val
) {
    return vm->aotHelpers->allocBoxedOwnedCold(vm, cage, containerOff, containerFlags, slotByteOff, val);
}
#endif

CH_AOT_INLINE int ch_aot_store_slot_owned(
    ChVmState *vm,
    uint8_t *cage,
    uint32_t containerOff,
    uint8_t containerFlags,
    uint32_t slotByteOff,
    uint64_t val
) {
    if (__builtin_expect(val < CH_FIRST_TAG_BITS, 1)) {
        uint32_t oldSv;
        memcpy(&oldSv, cage + slotByteOff, 4);
        if ((oldSv & CH_STAG_MASK) == CH_STAG_BOXED_DOUBLE) {
            uint32_t boxOff = oldSv & ~7u;
            ChCellHeader bh;
            memcpy(&bh, cage + boxOff, sizeof(bh));
            if (__builtin_expect((bh.flags & CH_FLAG_BOXED_OWNED) != 0, 1)) {
                memcpy(cage + boxOff + 8u, &val, sizeof(val));
                return 1;
            }
        }
        uint32_t sv;
        if (__builtin_expect(ch_aot_pack_smi_fast(val, &sv), 1)) {
            memcpy(cage + slotByteOff, &sv, 4);
            return 1;
        }
        return ch_aot_alloc_boxed_owned_cold(vm, cage, containerOff, containerFlags, slotByteOff, val);
    }
    uint32_t sv;
    if (__builtin_expect(ch_aot_pack_nonnum_noalloc(val, &sv), 1)) {
        memcpy(cage + slotByteOff, &sv, 4);
        if (__builtin_expect((containerFlags & (CH_FLAG_OLD_GEN | CH_FLAG_REMEMBERED)) == CH_FLAG_OLD_GEN && ch_sv_is_barrier_ptr(vm->barrierLimit, sv), 0)) {
            ch_record_write_barrier(vm, containerOff, containerFlags, sv);
        }
        return 1;
    }
    return 0;
}

#if !defined(CH_AOT_MODULE)
static CH_NOINLINE CH_UNUSED CH_PRESERVE_MOST int ch_aot_get_global_cold(
    const ChVmState *vm,
    const uint8_t *cage,
    uint32_t epoch,
    uint32_t globalOff,
    uint32_t globalLexOff,
    const ChPic4 *ic,
    uint64_t *outVal
) {
    (void)vm;
    return ch_pic_get_global_fast(cage, epoch, globalOff, globalLexOff, ic, outVal);
}
#else
static inline int ch_aot_get_global_cold(
    const ChVmState *vm,
    const uint8_t *cage,
    uint32_t epoch,
    uint32_t globalOff,
    uint32_t globalLexOff,
    const ChPic4 *ic,
    uint64_t *outVal
) {
    return vm->aotHelpers->getGlobalCold(cage, epoch, globalOff, globalLexOff, ic, outVal);
}
#endif

CH_AOT_INLINE int ch_aot_get_global(
    const ChVmState *vm,
    const uint8_t *cage,
    uint32_t epoch,
    uint32_t globalOff,
    uint32_t globalLexOff,
    const ChPic4 *ic,
    uint64_t *outVal
) {
    const ChPicEntry *e0 = &ic->entries[0];
    uint32_t ke = e0->kindEpoch;
    uint32_t sv;
    if (__builtin_expect(ke == ((epoch << 8) | CH_PIC_OWN_OVERFLOW), 1)) {
        ChObjectCell obj;
        memcpy(&obj, cage + globalOff, sizeof(obj));
        if (__builtin_expect(e0->shapeId == obj.header.extra && obj.overflow != 0, 1)) {
            memcpy(&sv, cage + obj.overflow + sizeof(ChSmallValueArrayCell) + (size_t)e0->slot * 4u, 4);
            goto unpack;
        }
        return 0;
    }
    if (ke == ((epoch << 8) | CH_PIC_GLOBAL_LEX_INLINE) && globalLexOff != 0) {
        uint32_t shapeId;
        memcpy(&shapeId, cage + globalLexOff + offsetof(ChCellHeader, extra), 4);
        if (__builtin_expect(e0->shapeId == shapeId, 1)) {
            memcpy(&sv, cage + globalLexOff + sizeof(ChObjectCell) + (size_t)e0->slot * 4u, 4);
            if (__builtin_expect(sv != CH_SV_EMPTY, 1)) goto unpack;
        }
        return 0;
    }
    if (ke == ((epoch << 8) | CH_PIC_OWN_INLINE)) {
        uint32_t shapeId;
        memcpy(&shapeId, cage + globalOff + offsetof(ChCellHeader, extra), 4);
        if (__builtin_expect(e0->shapeId == shapeId, 1)) {
            memcpy(&sv, cage + globalOff + sizeof(ChObjectCell) + (size_t)e0->slot * 4u, 4);
            goto unpack;
        }
        return 0;
    }
    {
        uint64_t cv = CH_ETAG_UNDEFINED;
        int r = ch_aot_get_global_cold(vm, cage, epoch, globalOff, globalLexOff, ic, &cv);
        *outVal = cv;
        return r;
    }
unpack:
    *outVal = ch_aot_unpack_sv(cage, sv);
    return 1;
}

#if !defined(CH_AOT_MODULE)
static CH_NOINLINE CH_UNUSED CH_PRESERVE_MOST int ch_aot_set_global_cold(
    ChVmState *vm,
    uint32_t epoch,
    uint64_t val,
    const ChPic4 *ic
) {
    return ch_pic_set_global_fast(vm, epoch, val, ic);
}
#else
static inline int ch_aot_set_global_cold(
    ChVmState *vm,
    uint32_t epoch,
    uint64_t val,
    const ChPic4 *ic
) {
    return vm->aotHelpers->setGlobalCold(vm, epoch, val, ic);
}
#endif

CH_AOT_INLINE int ch_aot_set_global(
    ChVmState *vm,
    uint32_t epoch,
    uint64_t val,
    const ChPic4 *ic
) {
    const ChPicEntry *e0 = &ic->entries[0];
    uint32_t ke = e0->kindEpoch;
    uint8_t *cage = vm->cageBase;
    uint32_t cOff, slotByteOff;
    uint8_t cFlags;
    if (__builtin_expect(ke == ((epoch << 8) | CH_PIC_GLOBAL_LEX_INLINE), 1)) {
        cOff = vm->globalLexEnv;
        if (__builtin_expect(cOff == 0, 0)) return 0;
        ChCellHeader hdr;
        memcpy(&hdr, cage + cOff, sizeof(hdr));
        if (__builtin_expect(e0->shapeId != hdr.extra, 0)) return 0;
        slotByteOff = cOff + (uint32_t)sizeof(ChObjectCell) + e0->slot * 4u;
        uint32_t oldSv;
        memcpy(&oldSv, cage + slotByteOff, 4);
        if (__builtin_expect(oldSv == CH_SV_EMPTY, 0)) return 0;
        cFlags = hdr.flags;
        goto do_store;
    }
    if (ke == ((epoch << 8) | CH_PIC_OWN_OVERFLOW)) {
        ChObjectCell obj;
        memcpy(&obj, cage + vm->globalObj, sizeof(obj));
        if (__builtin_expect(e0->shapeId != obj.header.extra || obj.overflow == 0 || (obj.header.flags & (CH_FLAG_FROZEN | CH_FLAG_PROTO_HOLDER)) != 0, 0)) return 0;
        cOff = obj.overflow;
        ChCellHeader oh;
        memcpy(&oh, cage + cOff, sizeof(oh));
        cFlags = oh.flags;
        slotByteOff = cOff + (uint32_t)sizeof(ChSmallValueArrayCell) + e0->slot * 4u;
        goto do_store;
    }
    return ch_aot_set_global_cold(vm, epoch, val, ic);
do_store:
    return ch_aot_store_slot_owned(vm, cage, cOff, cFlags, slotByteOff, val);
}

/* Inline fast path for closure own properties (`Klass.staticMethod`, `Klass.CONST`). */
CH_AOT_INLINE int ch_aot_get_fn_own_inline(
    const uint8_t *cage,
    uint32_t epoch,
    uint64_t objVal,
    const ChPic4 *ic,
    uint64_t *outVal
) {
    uint32_t off = ch_as_ptr(objVal);
    const ChPicEntry *e0 = &ic->entries[0];
    if (__builtin_expect(off != 0 && e0->kindEpoch == ((epoch << 8) | CH_PIC_FN_OWN_INLINE), 1)) {
        uint32_t holder;
        memcpy(&holder, cage + off + offsetof(ChClosureCell, pad), 4);
        if (__builtin_expect(holder != 0, 1)) {
            ChObjectCell ho;
            memcpy(&ho, cage + holder, sizeof(ho));
            if (__builtin_expect(ho.header.kind == CH_CELL_OBJECT && ho.header.extra == e0->shapeId, 1)) {
                uint32_t slot = e0->slot;
                uint32_t sv;
                if (slot < ho.header.aux) {
                    memcpy(&sv, cage + holder + sizeof(ChObjectCell) + (size_t)slot * 4u, 4);
                } else if (__builtin_expect(ho.overflow != 0, 1)) {
                    uint32_t oi = slot - ho.header.aux;
                    uint32_t olen;
                    memcpy(&olen, cage + ho.overflow + offsetof(ChSmallValueArrayCell, len), 4);
                    if (__builtin_expect(oi >= olen, 0)) return 0;
                    memcpy(&sv, cage + ho.overflow + sizeof(ChSmallValueArrayCell) + (size_t)oi * 4u, 4);
                } else {
                    return 0;
                }
                if (__builtin_expect(sv != CH_SV_EMPTY, 1)) {
                    if ((sv & CH_STAG_MASK) == CH_STAG_CLOSURE) {
                        *outVal = CH_PTAG_CLOSURE | (uint64_t)(sv & ~7u);
                        return 1;
                    }
                    if ((sv & CH_STAG_MASK) == CH_STAG_OBJECT && (sv & ~7u) != 0) {
                        ChCellHeader vh;
                        memcpy(&vh, cage + (sv & ~7u), sizeof(vh));
                        if (vh.kind == CH_CELL_ACCESSOR) return 0;
                    }
                    *outVal = ch_aot_unpack_sv(cage, sv);
                    return 1;
                }
            }
        }
    }
    return 0;
}

/* The property lookups of compiled code (ch_aot_get_prop and the functions after it) return 0 for a property that
 * is not in the caches, 1 for the value of a data property, 2 for a native getter (its id in *outAccFnId), and 3
 * for a JS getter (its closure in *outVal). Compiled code changes a 3 to this value when an inline getter gave the
 * value of the property.
 * @ref LLP 0004#inline-getters -- compiled code keeps the value of a data property until a write of that name, but
 * other writes, too, change what a getter gives */
#define CH_PROP_HIT_GETTER_VALUE 4

#if !defined(CH_AOT_MODULE)
static CH_NOINLINE CH_UNUSED CH_PRESERVE_MOST int ch_aot_get_fn_own_fast(
    const uint8_t *cage,
    uint32_t epoch,
    uint64_t objVal,
    const ChPic4 *ic,
    uint64_t *outVal
) {
    return ch_aot_get_fn_own_inline(cage, epoch, objVal, ic, outVal);
}

static CH_NOINLINE CH_UNUSED CH_PRESERVE_MOST int ch_aot_get_prop_cold(
    const ChVmState *vm,
    const uint8_t *cage,
    uint32_t epoch,
    uint64_t objVal,
    const ChPic4 *ic,
    uint64_t *outVal,
    uint32_t *outAccFnId
) {
    if (ch_is_closure(objVal)) {
        if (ch_aot_get_fn_own_fast(cage, epoch, objVal, ic, outVal)) return 1;
        return ch_get_prim_method_fast(vm, cage, epoch, objVal, ic, outVal);
    }
    if (ch_is_object(objVal) && ch_as_ptr(objVal) != 0u) {
        int hit = ch_pic_get_prop_poly(vm, cage, epoch, objVal, ic, outVal, outAccFnId);
        if (hit != 0) return hit;
    }
    return ch_get_prim_method_fast(vm, cage, epoch, objVal, ic, outVal);
}
#else
static inline int ch_aot_get_prop_cold(
    const ChVmState *vm,
    const uint8_t *cage,
    uint32_t epoch,
    uint64_t objVal,
    const ChPic4 *ic,
    uint64_t *outVal,
    uint32_t *outAccFnId
) {
    return vm->aotHelpers->getPropCold(vm, cage, epoch, objVal, ic, outVal, outAccFnId);
}
#endif

/* 3 with the closure in *outVal when the caches of the site have a JS getter for `objVal`, else 0. A site with an
 * inline getter calls this before the other lookups, so it looks only at sites whose first entry is a getter. */
CH_AOT_INLINE int ch_aot_find_getter(const uint8_t *cage, uint32_t epoch, uint64_t objVal, const ChPic4 *ic, uint64_t *outVal) {
    const uint32_t ownKE = (epoch << 8) | CH_PIC_OWN_ACCESSOR, protoKE = (epoch << 8) | CH_PIC_PROTO_SLOT_ACCESSOR;
    const ChPicEntry *e = &ic->entries[0];
    if ((e->kindEpoch != protoKE && e->kindEpoch != ownKE) || !ch_is_object(objVal)) return 0;
    const uint32_t off = ch_as_ptr(objVal);
    if (__builtin_expect(off == 0u, 0)) return 0;
    ChObjectCell oc;
    memcpy(&oc, cage + off, sizeof(oc));
    if (__builtin_expect(oc.header.kind != CH_CELL_OBJECT, 0)) return 0;
    if (__builtin_expect(e->shapeId != oc.header.extra || (e->kindEpoch == protoKE && e->aux != oc.proto), 0)) {
        const ChPicEntry *const last = &ic->entries[3];
#pragma clang loop unroll(disable)
        do {
            if (e == last) return 0;
            ++e;
        } while (e->shapeId != oc.header.extra || (e->kindEpoch != ownKE && (e->kindEpoch != protoKE || e->aux != oc.proto)));
    }
    if (e->kindEpoch == ownKE && e->slot >= oc.header.aux) return 0;
    const uint32_t holder = e->kindEpoch == ownKE ? off : oc.proto;
    uint32_t sv;
    memcpy(&sv, cage + holder + sizeof(ChObjectCell) + (size_t)e->slot * 4u, 4);
    if (__builtin_expect((sv & CH_STAG_MASK) != CH_STAG_OBJECT || sv == 0u, 0)) return 0;
    ChAccessorCell acc;
    memcpy(&acc, cage + sv, sizeof(acc));
    if (__builtin_expect(acc.header.kind != CH_CELL_ACCESSOR || (acc.header.aux & CH_ACC_AUX_JS_GETTER) == 0u ||
                         (acc.getterFnId & CH_STAG_MASK) != CH_STAG_CLOSURE, 0)) {
        return 0;
    }
    *outVal = CH_PTAG_CLOSURE | (uint64_t)(acc.getterFnId & ~7u);
    return 3;
}

CH_AOT_INLINE int ch_aot_get_prop(
    const ChVmState *vm,
    const uint8_t *cage,
    uint32_t epoch,
    uint64_t objVal,
    const ChPic4 *ic,
    uint64_t *outVal,
    uint32_t *outAccFnId
) {
    if (__builtin_expect(ch_is_object(objVal), 1)) {
        uint32_t off = ch_as_ptr(objVal);
        if (__builtin_expect(off != 0, 1)) {
            ChCellHeader hdr;
            memcpy(&hdr, cage + off, sizeof(hdr));
            if (__builtin_expect(hdr.kind == CH_CELL_OBJECT, 1)) {
                uint32_t sh = hdr.extra;
                uint32_t ownKE = (epoch << 8) | CH_PIC_OWN_INLINE;
                const ChPicEntry *e = &ic->entries[0];
                uint32_t slotIdx;
                if (__builtin_expect(e->shapeId != sh, 0)) {
                    if (e->shapeId == CH_PIC_MEGA_SENTINEL && (e->kindEpoch >> 8) == epoch) {
                        if (__builtin_expect((hdr.flags & CH_FLAG_ARGUMENTS) == 0, 1)) {
                            const ChMegaGetEntry *me = &vm->megaGetCache[CH_MEGA_GET_INDEX(sh, e->slot)];
                            if (__builtin_expect(me->shapeId == sh && me->atomId == e->slot && me->kindEpoch == ownKE, 1)) {
                                slotIdx = me->slot;
                                goto read_slot;
                            }
                        }
                        return 0;
                    }
                    const ChPicEntry *end = &ic->entries[4];
                    ++e;
#pragma clang loop unroll(disable)
                    while (e != end) {
                        if (e->shapeId == sh) goto found;
                        if ((e->kindEpoch & 0xffu) == CH_PIC_EMPTY) return 0;
                        ++e;
                    }
                    return 0;
                }
            found:;
                uint32_t ke;
                uint32_t slot;
                ke = e->kindEpoch;
                slot = e->slot;
                if (__builtin_expect(ke == ownKE, 1)) {
                    slotIdx = slot;
                read_slot:;
                    uint32_t sv;
                    memcpy(&sv, cage + off + sizeof(ChObjectCell) + (size_t)slotIdx * 4u, 4);
                    *outVal = ch_aot_unpack_sv(cage, sv);
                    return 1;
                }
            }
        }
    }
    {
        uint64_t cv = CH_ETAG_UNDEFINED;
        uint32_t ca = 0u;
        int r = ch_aot_get_prop_cold(vm, cage, epoch, objVal, ic, &cv, &ca);
        *outVal = cv;
        *outAccFnId = ca;
        return r;
    }
}

/* GET_PROP on an already-validated CH_CELL_OBJECT (`off != 0`, `kind == CH_CELL_OBJECT`, shape `sh`).
 * Used by FastLeaf for consecutive property reads from the same object register (`v.x, v.y, v.z`). */
CH_AOT_INLINE int ch_aot_get_prop_known_obj(
    const ChVmState *vm,
    const uint8_t *cage,
    uint32_t epoch,
    uint32_t off,
    uint32_t sh,
    uint64_t objVal,
    const ChPic4 *ic,
    uint64_t *outVal,
    uint32_t *outAccFnId
) {
    if (__builtin_expect(off == 0u, 0)) {
        goto cold_pk;
    }
    /* C++ (ChamoisJSI) includes this header: a `goto` must not skip an initializer. */
    uint32_t ownKE, slotIdx;
    const ChPicEntry *e;
    ownKE = (epoch << 8) | CH_PIC_OWN_INLINE;
    e = &ic->entries[0];
    if (__builtin_expect(e->shapeId != sh, 0)) {
        if (e->shapeId == CH_PIC_MEGA_SENTINEL && (e->kindEpoch >> 8) == epoch) {
            ChCellHeader hdr;
            memcpy(&hdr, cage + off, sizeof(hdr));
            if (__builtin_expect((hdr.flags & CH_FLAG_ARGUMENTS) == 0, 1)) {
                const ChMegaGetEntry *me = &vm->megaGetCache[CH_MEGA_GET_INDEX(sh, e->slot)];
                if (__builtin_expect(me->shapeId == sh && me->atomId == e->slot && me->kindEpoch == ownKE, 1)) {
                    slotIdx = me->slot;
                    goto read_slot_k;
                }
            }
            return 0;
        }
        const ChPicEntry *end = &ic->entries[4];
        ++e;
#pragma clang loop unroll(disable)
        while (e != end) {
            if (e->shapeId == sh) goto found_k;
            if ((e->kindEpoch & 0xffu) == CH_PIC_EMPTY) return 0;
            ++e;
        }
        return 0;
    }
found_k:;
    uint32_t ke;
    uint32_t slot;
    ke = e->kindEpoch;
    slot = e->slot;
    if (__builtin_expect(ke == ownKE, 1)) {
        slotIdx = slot;
    read_slot_k:;
        uint32_t sv;
        memcpy(&sv, cage + off + sizeof(ChObjectCell) + (size_t)slotIdx * 4u, 4);
        *outVal = ch_aot_unpack_sv(cage, sv);
        return 1;
    }
cold_pk: {
        uint64_t cv = CH_ETAG_UNDEFINED;
        uint32_t ca = 0u;
        int r = ch_aot_get_prop_cold(vm, cage, epoch, objVal, ic, &cv, &ca);
        *outVal = cv;
        *outAccFnId = ca;
        return r;
    }
}

/* GET_PROP that also exports `(off, sh)` when `objVal` is a validated CH_CELL_OBJECT. */
CH_AOT_INLINE int ch_aot_get_prop_capture_obj(
    const ChVmState *vm,
    const uint8_t *cage,
    uint32_t epoch,
    uint64_t objVal,
    const ChPic4 *ic,
    uint64_t *outVal,
    uint32_t *outAccFnId,
    uint32_t *outOff,
    uint32_t *outSh
) {
    if (__builtin_expect(ch_is_object(objVal), 1)) {
        uint32_t off = ch_as_ptr(objVal);
        if (__builtin_expect(off != 0, 1)) {
            ChCellHeader hdr;
            memcpy(&hdr, cage + off, sizeof(hdr));
            if (__builtin_expect(hdr.kind == CH_CELL_OBJECT, 1)) {
                uint32_t sh = hdr.extra;
                int hit = ch_aot_get_prop_known_obj(vm, cage, epoch, off, sh, objVal, ic, outVal, outAccFnId);
                if (__builtin_expect(hit == 1, 1)) {
                    *outOff = off;
                    *outSh = sh;
                }
                return hit;
            }
        }
    }
    *outOff = 0u;
    {
        uint64_t cv = CH_ETAG_UNDEFINED;
        uint32_t ca = 0u;
        int r = ch_aot_get_prop_cold(vm, cage, epoch, objVal, ic, &cv, &ca);
        *outVal = cv;
        *outAccFnId = ca;
        return r;
    }
}

static inline uint64_t ch_aot_mod_num(uint64_t lb, uint64_t rb) {
    const double l = ch_u64_to_f64(lb), r = ch_u64_to_f64(rb);
    if (__builtin_expect((lb >> 63) == 0 && l < 2147483648.0 && r >= 1.0 && r < 2147483648.0, 1)) {
        const int32_t li = (int32_t)l, ri = (int32_t)r;
        if (__builtin_expect((double)li == l && (double)ri == r, 1)) {
            return ch_f64_to_u64_nonan((double)(li % ri));
        }
    }
    return ch_f64_to_u64(fmod(l, r));
}

/* 1 when vm->absentCache says that the plain object `obj` and its prototype have no property
 * `globalAtom` (see ChAbsentCacheEntry): the read gives undefined. */
CH_AOT_INLINE int ch_absent_cache_hit(const ChVmState *vm, const uint8_t *cage, uint64_t obj, uint32_t globalAtom) {
    if (!ch_is_object(obj) || vm->absentCache == NULL || globalAtom == 0u) return 0;
    const uint32_t off = ch_as_ptr(obj);
    if (off == 0) return 0;
    ChObjectCell oc;
    memcpy(&oc, cage + off, sizeof(oc));
    if (oc.header.kind != CH_CELL_OBJECT || (oc.header.flags & CH_FLAG_ARGUMENTS) != 0 || oc.proto == 0) return 0;
    const ChAbsentCacheEntry *e = &vm->absentCache[CH_ABSENT_CACHE_INDEX(oc.header.extra, globalAtom)];
    if (e->shapeId != oc.header.extra || e->atomId != globalAtom || e->protoOff != oc.proto || e->epoch != vm->picEpoch) {
        return 0;
    }
    ChObjectCell po;
    memcpy(&po, cage + oc.proto, sizeof(po));
    return po.header.kind == CH_CELL_OBJECT && po.header.extra == e->protoShape;
}

#if !defined(CH_AOT_MODULE)
static CH_NOINLINE CH_UNUSED CH_PRESERVE_MOST int ch_aot_mega_obj_miss(
    const ChVmState *vm,
    const ChFuncMeta *fm,
    uint64_t objVal,
    uint32_t atomId,
    ChPic4 *ic,
    uint64_t *outVal
) {
    if (vm->megaGetCache == NULL) return 0;
    const uint32_t globalAtom = atomId < fm->atomMapCount ? fm->atomMap[atomId] : atomId;
    if (globalAtom == 0u) return 0;
    int hit = ch_mega_get_fast(vm, vm->cageBase, objVal, globalAtom, outVal, ic);
    if (hit == 0 && ch_absent_cache_hit(vm, vm->cageBase, objVal, globalAtom)) {
        *outVal = CH_ETAG_UNDEFINED;
        hit = 1;
    }
    if (hit == 1 && ch_is_object(objVal) && ic != NULL && ic->entries[0].shapeId != CH_PIC_MEGA_SENTINEL &&
        (ic->entries[3].kindEpoch & 0xffu) != CH_PIC_EMPTY &&
        (ic->entries[3].kindEpoch >> 8) == vm->picEpoch) {
        ic->entries[0].shapeId = CH_PIC_MEGA_SENTINEL;
        ic->entries[0].slot = globalAtom;
        ic->entries[0].kindEpoch = (vm->picEpoch << 8) | CH_PIC_OWN_INLINE;
    }
    return hit;
}
#else
static inline int ch_aot_mega_obj_miss(
    const ChVmState *vm,
    const ChFuncMeta *fm,
    uint64_t objVal,
    uint32_t atomId,
    ChPic4 *ic,
    uint64_t *outVal
) {
    return vm->aotHelpers->megaObjMiss(vm, fm, objVal, atomId, ic, outVal);
}
#endif

#if !defined(CH_AOT_MODULE)
static CH_NOINLINE CH_UNUSED CH_PRESERVE_MOST int ch_aot_get_prop_mega_cold(
    const ChVmState *vm,
    const ChFuncMeta *fm,
    const uint8_t *cage,
    uint32_t epoch,
    uint64_t objVal,
    uint32_t atomId,
    ChPic4 *ic,
    uint64_t *outVal,
    uint32_t *outAccFnId
) {
    if (ic->entries[0].shapeId != CH_PIC_MEGA_SENTINEL) {
        const int coldHit = ch_aot_get_prop_cold(vm, cage, epoch, objVal, ic, outVal, outAccFnId);
        if (coldHit != 0) return coldHit;
    }
    return ch_aot_mega_obj_miss(vm, fm, objVal, atomId, ic, outVal);
}
#else
static inline int ch_aot_get_prop_mega_cold(
    const ChVmState *vm,
    const ChFuncMeta *fm,
    const uint8_t *cage,
    uint32_t epoch,
    uint64_t objVal,
    uint32_t atomId,
    ChPic4 *ic,
    uint64_t *outVal,
    uint32_t *outAccFnId
) {
    return vm->aotHelpers->getPropMegaCold(vm, fm, cage, epoch, objVal, atomId, ic, outVal, outAccFnId);
}
#endif

CH_AOT_INLINE int ch_aot_get_prop_mega(
    const ChVmState *vm,
    const ChFuncMeta *fm,
    const uint8_t *cage,
    uint32_t epoch,
    uint64_t objVal,
    uint32_t atomId,
    ChPic4 *ic,
    uint64_t *outVal,
    uint32_t *outAccFnId
) {
    if (__builtin_expect(ch_is_object(objVal), 1)) {
        uint32_t off = ch_as_ptr(objVal);
        if (__builtin_expect(off != 0, 1)) {
            ChCellHeader hdr;
            memcpy(&hdr, cage + off, sizeof(hdr));
            if (__builtin_expect(hdr.kind == CH_CELL_OBJECT, 1)) {
                uint32_t sh = hdr.extra;
                uint32_t ownKE = (epoch << 8) | CH_PIC_OWN_INLINE;
                const ChPicEntry *e = &ic->entries[0];
                uint32_t sv;
                if (__builtin_expect(e->shapeId != sh, 0)) {
                    if (e->shapeId == CH_PIC_MEGA_SENTINEL && (e->kindEpoch >> 8) == epoch) {
                        if (__builtin_expect((hdr.flags & CH_FLAG_ARGUMENTS) == 0, 1)) {
                            const uint32_t gAtom = e->slot;
                            const ChMegaGetEntry *me = &vm->megaGetCache[CH_MEGA_GET_INDEX(sh, gAtom)];
                            if (__builtin_expect(me->shapeId == sh && me->atomId == gAtom, 1)) {
                                if (__builtin_expect(me->kindEpoch == ownKE, 1)) {
                                    memcpy(&sv, cage + off + sizeof(ChObjectCell) + (size_t)me->slot * 4u, 4);
                                    goto unpack;
                                }
                                if (me->kindEpoch == ((epoch << 8) | CH_PIC_PROTO_INLINE)) {
                                    uint32_t objProto;
                                    memcpy(&objProto, cage + off + offsetof(ChObjectCell, proto), 4);
                                    if (__builtin_expect(objProto != 0u && objProto == me->aux, 1)) {
                                        ChCellHeader hh;
                                        memcpy(&hh, cage + objProto, sizeof(hh));
                                        if (__builtin_expect(hh.kind == CH_CELL_OBJECT && hh.extra == me->holderShape, 1)) {
                                            memcpy(&sv, cage + objProto + sizeof(ChObjectCell) + (size_t)me->slot * 4u, 4);
                                            goto unpack;
                                        }
                                    }
                                }
                            }
                        }
                        goto cold;
                    }
                    const ChPicEntry *end = &ic->entries[4];
                    ++e;
#pragma clang loop unroll(disable)
                    while (e != end) {
                        if (e->shapeId == sh) goto found;
                        if ((e->kindEpoch & 0xffu) == CH_PIC_EMPTY) return 0;
                        ++e;
                    }
                    goto cold;
                }
            found:;
                uint32_t ke;
                uint32_t slot;
                ke = e->kindEpoch;
                slot = e->slot;
                if (__builtin_expect(ke == ownKE, 1)) {
                    memcpy(&sv, cage + off + sizeof(ChObjectCell) + (size_t)slot * 4u, 4);
                unpack:;
                    *outVal = ch_aot_unpack_sv(cage, sv);
                    return 1;
                }
                if (ke == ((epoch << 8) | CH_PIC_PROTO_INLINE)) {
                    uint32_t objProto;
                    memcpy(&objProto, cage + off + offsetof(ChObjectCell, proto), 4);
                    if (__builtin_expect(objProto != 0 && objProto == e->aux, 1)) {
                        memcpy(&sv, cage + objProto + sizeof(ChObjectCell) + (size_t)slot * 4u, 4);
                        goto unpack;
                    }
                }
            }
        }
    }
cold: {
        uint64_t cv = CH_ETAG_UNDEFINED;
        uint32_t ca = 0u;
        int r = ch_aot_get_prop_mega_cold(vm, fm, cage, epoch, objVal, atomId, ic, &cv, &ca);
        *outVal = cv;
        *outAccFnId = ca;
        return r;
    }
}

/* GET_PROP on an already-validated non-arguments plain CH_CELL_OBJECT (`off != 0`, shape `sh`).
 * Used by AOT intra-block `knownObjRegs` for consecutive property reads from the same object. */
CH_AOT_INLINE int ch_aot_get_prop_mega_known_obj(
    const ChVmState *vm,
    const ChFuncMeta *fm,
    const uint8_t *cage,
    uint32_t epoch,
    uint32_t off,
    uint32_t sh,
    uint64_t objVal,
    uint32_t atomId,
    ChPic4 *ic,
    uint64_t *outVal,
    uint32_t *outAccFnId
) {
    if (__builtin_expect(off == 0u, 0)) {
        uint64_t cv = CH_ETAG_UNDEFINED;
        uint32_t ca = 0u;
#if defined(CH_AOT_MODULE)
        int r = vm->aotHelpers->getPropMegaOl(vm, fm, cage, epoch, objVal, atomId, ic, &cv, &ca);
#else
        int r = ch_aot_get_prop_mega(vm, fm, cage, epoch, objVal, atomId, ic, &cv, &ca);
#endif
        *outVal = cv;
        *outAccFnId = ca;
        return r;
    }
    uint32_t ownKE = (epoch << 8) | CH_PIC_OWN_INLINE;
    const ChPicEntry *e = &ic->entries[0];
    uint32_t sv;
    if (__builtin_expect(e->shapeId != sh, 0)) {
        if (e->shapeId == CH_PIC_MEGA_SENTINEL && (e->kindEpoch >> 8) == epoch) {
            const uint32_t gAtom = e->slot;
            const ChMegaGetEntry *me = &vm->megaGetCache[CH_MEGA_GET_INDEX(sh, gAtom)];
            if (__builtin_expect(me->shapeId == sh && me->atomId == gAtom, 1)) {
                if (__builtin_expect(me->kindEpoch == ownKE, 1)) {
                    memcpy(&sv, cage + off + sizeof(ChObjectCell) + (size_t)me->slot * 4u, 4);
                    goto unpack_k;
                }
                if (me->kindEpoch == ((epoch << 8) | CH_PIC_PROTO_INLINE)) {
                    uint32_t objProto;
                    memcpy(&objProto, cage + off + offsetof(ChObjectCell, proto), 4);
                    if (__builtin_expect(objProto != 0u && objProto == me->aux, 1)) {
                        ChCellHeader hh;
                        memcpy(&hh, cage + objProto, sizeof(hh));
                        if (__builtin_expect(hh.kind == CH_CELL_OBJECT && hh.extra == me->holderShape, 1)) {
                            memcpy(&sv, cage + objProto + sizeof(ChObjectCell) + (size_t)me->slot * 4u, 4);
                            goto unpack_k;
                        }
                    }
                }
            }
            goto cold_k;
        }
        const ChPicEntry *end = &ic->entries[4];
        ++e;
#pragma clang loop unroll(disable)
        while (e != end) {
            if (e->shapeId == sh) goto found_k;
            if ((e->kindEpoch & 0xffu) == CH_PIC_EMPTY) return 0;
            ++e;
        }
        goto cold_k;
    }
found_k:;
    /* C++ (ChamoisJSI) includes this header: a `goto` must not skip an initializer. */
    uint32_t ke, slot;
    ke = e->kindEpoch;
    slot = e->slot;
    if (__builtin_expect(ke == ownKE, 1)) {
        memcpy(&sv, cage + off + sizeof(ChObjectCell) + (size_t)slot * 4u, 4);
    unpack_k:;
        *outVal = ch_aot_unpack_sv(cage, sv);
        return 1;
    }
    if (ke == ((epoch << 8) | CH_PIC_PROTO_INLINE)) {
        uint32_t objProto;
        memcpy(&objProto, cage + off + offsetof(ChObjectCell, proto), 4);
        if (__builtin_expect(objProto != 0u && objProto == e->aux, 1)) {
            memcpy(&sv, cage + objProto + sizeof(ChObjectCell) + (size_t)slot * 4u, 4);
            goto unpack_k;
        }
    }
cold_k: {
        uint64_t cv = CH_ETAG_UNDEFINED;
        uint32_t ca = 0u;
        int r = ch_aot_get_prop_mega_cold(vm, fm, cage, epoch, objVal, atomId, ic, &cv, &ca);
        *outVal = cv;
        *outAccFnId = ca;
        return r;
    }
}

/* GET_PROP that validates `objVal` as a non-arguments CH_CELL_OBJECT and exports `(off, sh)`. */
CH_AOT_INLINE int ch_aot_get_prop_mega_capture_obj(
    const ChVmState *vm,
    const ChFuncMeta *fm,
    const uint8_t *cage,
    uint32_t epoch,
    uint64_t objVal,
    uint32_t atomId,
    ChPic4 *ic,
    uint64_t *outVal,
    uint32_t *outAccFnId,
    uint32_t *outOff,
    uint32_t *outSh
) {
    if (__builtin_expect(ch_is_object(objVal), 1)) {
        uint32_t off = ch_as_ptr(objVal);
        if (__builtin_expect(off != 0u, 1)) {
            ChCellHeader hdr;
            memcpy(&hdr, cage + off, sizeof(hdr));
            if (__builtin_expect(hdr.kind == CH_CELL_OBJECT && (hdr.flags & CH_FLAG_ARGUMENTS) == 0u, 1)) {
                uint32_t sh = hdr.extra;
                int hit = ch_aot_get_prop_mega_known_obj(vm, fm, cage, epoch, off, sh, objVal, atomId, ic, outVal, outAccFnId);
                if (__builtin_expect(hit == 1, 1)) {
                    *outOff = off;
                    *outSh = sh;
                } else {
                    *outOff = 0u;
                }
                return hit;
            }
        }
    }
    *outOff = 0u;
    {
        uint64_t cv = CH_ETAG_UNDEFINED;
        uint32_t ca = 0u;
        int r = ch_aot_get_prop_mega_cold(vm, fm, cage, epoch, objVal, atomId, ic, &cv, &ca);
        *outVal = cv;
        *outAccFnId = ca;
        return r;
    }
}

/* Specialized GET_PROP for `.prototype` reads (inlines CH_PIC_CLOSURE_PROTOTYPE for constructors). */
CH_AOT_INLINE int ch_aot_get_prop_prototype(
    const ChVmState *vm,
    const ChFuncMeta *fm,
    const uint8_t *cage,
    uint32_t epoch,
    uint64_t objVal,
    uint32_t atomId,
    ChPic4 *ic,
    uint64_t *outVal,
    uint32_t *outAccFnId
) {
    if (__builtin_expect(ch_is_closure(objVal), 1)) {
        uint32_t off = ch_as_ptr(objVal);
        if (__builtin_expect(off != 0 && ic->entries[0].kindEpoch == ((epoch << 8) | CH_PIC_CLOSURE_PROTOTYPE), 1)) {
            ChClosureCell cl;
            memcpy(&cl, cage + off, sizeof(cl));
            if (__builtin_expect(cl.env != 0 && (cl.header.flags & CH_FLAG_NON_CTOR) == 0, 1)) {
                ChCellHeader ph;
                memcpy(&ph, cage + cl.env, sizeof(ph));
                *outVal = (ph.kind == CH_CELL_CLOSURE ? CH_PTAG_CLOSURE : CH_PTAG_OBJECT) | (uint64_t)cl.env;
                return 1;
            }
        }
    }
    return ch_aot_get_prop_mega(vm, fm, cage, epoch, objVal, atomId, ic, outVal, outAccFnId);
}

/* Specialized GET_PROP when receiver may be a constructor/function closure (e.g. `Strength.REQUIRED`). */
CH_AOT_INLINE int ch_aot_get_prop_fn_mega(
    const ChVmState *vm,
    const ChFuncMeta *fm,
    const uint8_t *cage,
    uint32_t epoch,
    uint64_t objVal,
    uint32_t atomId,
    ChPic4 *ic,
    uint64_t *outVal,
    uint32_t *outAccFnId
) {
    if (ch_is_closure(objVal)) {
        if (__builtin_expect(ch_aot_get_fn_own_inline(cage, epoch, objVal, ic, outVal), 1)) {
            return 1;
        }
    }
    return ch_aot_get_prop_mega(vm, fm, cage, epoch, objVal, atomId, ic, outVal, outAccFnId);
}

#if !defined(CH_AOT_MODULE)
static CH_NOINLINE CH_UNUSED CH_PRESERVE_MOST int ch_aot_set_prop_cold(
    ChVmState *vm,
    uint32_t epoch,
    uint64_t objVal,
    uint64_t val,
    const ChPic4 *ic,
    uint32_t *outAccFnId
) {
    if (ic != NULL && ic->entries[0].shapeId == CH_PIC_MEGA_SENTINEL &&
        (ic->entries[0].kindEpoch >> 8) == epoch && vm->megaSetCache != NULL && ch_is_object(objVal)) {
        if (ch_mega_set_fast(vm, objVal, ic->entries[0].slot, val, 0, NULL)) {
            return 1;
        }
        return 0;
    }
    return ch_pic_set_prop_fast(vm, epoch, objVal, val, ic, outAccFnId);
}
#else
static inline int ch_aot_set_prop_cold(
    ChVmState *vm,
    uint32_t epoch,
    uint64_t objVal,
    uint64_t val,
    const ChPic4 *ic,
    uint32_t *outAccFnId
) {
    return vm->aotHelpers->setPropCold(vm, epoch, objVal, val, ic, outAccFnId);
}
#endif

CH_AOT_INLINE int ch_aot_set_prop(
    ChVmState *vm,
    uint32_t epoch,
    uint64_t objVal,
    uint64_t val,
    const ChPic4 *ic,
    uint32_t *outAccFnId
) {
    if (__builtin_expect(ch_is_object(objVal), 1)) {
        /* C++ (ChamoisJSI) includes this header: a `goto` must not skip an initializer. */
        uint32_t off;
        off = ch_as_ptr(objVal);
        if (__builtin_expect(off != 0, 1)) {
            uint8_t *cage;
            cage = vm->cageBase;
            ChCellHeader hdr;
            memcpy(&hdr, cage + off, sizeof(hdr));
            if (__builtin_expect(hdr.kind == CH_CELL_OBJECT && !(hdr.flags & (CH_FLAG_FROZEN | CH_FLAG_ARGUMENTS | CH_FLAG_PROTO_HOLDER)), 1)) {
                uint32_t sh = hdr.extra;
                const ChPicEntry *e = &ic->entries[0];
                uint32_t ke, slot, aux;
                if (__builtin_expect(e->shapeId != sh, 0)) {
                    if (e->shapeId == CH_PIC_MEGA_SENTINEL) {
                        if (__builtin_expect((e->kindEpoch >> 8) == epoch && vm->megaSetCache != NULL && off != vm->arrayProto, 1)) {
                            const uint32_t gAtom = e->slot;
                            const ChMegaSetEntry *me = &vm->megaSetCache[CH_MEGA_SET_INDEX(sh, gAtom)];
                            if (__builtin_expect(me->shapeId == sh && me->atomId == gAtom, 1)) {
                                ke = me->kindEpoch;
                                if (__builtin_expect(ke == ((epoch << 8) | CH_PIC_OWN_INLINE) ||
                                                     ke == ((epoch << 8) | CH_PIC_ADD_INLINE_PROTO), 1)) {
                                    slot = me->slot;
                                    aux = me->aux;
                                    goto apply_entry;
                                }
                            }
                        }
                        goto cold_set;
                    }
                    const ChPicEntry *end = &ic->entries[4];
                    ++e;
#pragma clang loop unroll(disable)
                    while (e != end) {
                        if (e->shapeId == sh) goto found;
                        if ((e->kindEpoch & 0xffu) == CH_PIC_EMPTY) return 0;
                        ++e;
                    }
                    return 0;
                }
            found:;
                ke = e->kindEpoch;
                slot = e->slot;
                aux = e->aux;
            apply_entry:;
                uint32_t sv;
                if (__builtin_expect(ke == ((epoch << 8) | CH_PIC_OWN_INLINE), 1)) {
                    if (__builtin_expect(ch_aot_store_slot_owned(vm, cage, off, hdr.flags, off + (uint32_t)sizeof(ChObjectCell) + slot * 4u, val), 1)) {
                        return 1;
                    }
                } else if (!(hdr.flags & (CH_FLAG_NON_EXTENSIBLE | CH_FLAG_PROTO_HOLDER)) &&
                           off != vm->globalObj && off != vm->arrayProto) {
                    uint32_t addSlot = UINT32_MAX, newSh = 0;
                    if (ke == ((epoch << 8) | CH_PIC_ADD_INLINE_PROTO)) {
                        uint32_t objProto;
                        memcpy(&objProto, cage + off + offsetof(ChObjectCell, proto), 4);
                        if (__builtin_expect(objProto == aux, 1)) {
                            addSlot = CH_PIC_ADD_PROTO_SLOT(slot);
                            newSh = CH_PIC_ADD_PROTO_SHAPE(slot);
                        }
                    } else if (ke == ((epoch << 8) | CH_PIC_ADD_INLINE)) {
                        addSlot = slot;
                        newSh = aux;
                    }
                    if (addSlot < hdr.aux) {
                        const uint32_t slotByteOff = off + (uint32_t)sizeof(ChObjectCell) + addSlot * 4u;
                        if (__builtin_expect(ch_aot_pack_sv_noalloc(val, &sv), 1)) {
                            memcpy(cage + slotByteOff, &sv, 4);
                            memcpy(cage + off + offsetof(ChCellHeader, extra), &newSh, 4);
                            if (__builtin_expect((hdr.flags & (CH_FLAG_OLD_GEN | CH_FLAG_REMEMBERED)) == CH_FLAG_OLD_GEN && ch_sv_is_barrier_ptr(vm->barrierLimit, sv), 0)) {
                                ch_record_write_barrier(vm, off, hdr.flags, sv);
                            }
                            return 1;
                        }
                        if (val < CH_FIRST_TAG_BITS &&
                            ch_aot_alloc_boxed_owned_cold(vm, cage, off, hdr.flags, slotByteOff, val)) {
                            memcpy(cage + off + offsetof(ChCellHeader, extra), &newSh, 4);
                            return 1;
                        }
                    }
                }
            }
        cold_set: {
                uint32_t ca = 0u;
                int r = ch_aot_set_prop_cold(vm, epoch, objVal, val, ic, &ca);
                *outAccFnId = ca;
                return r;
            }
        }
    } else if (ch_is_closure(objVal)) {
        goto cold_set;
    }
    return 0;
}

#if defined(CH_AOT_MODULE)
/* Property reads and writes at places that seldom run many times. Only the first cache entry of an own property is in
 * place. All other cases share one function in each unit. A complete inline version has 200 to 300 instructions, and in a
 * large module these versions were most of the work of the C compiler.
 * @ref LLP 0004#code-size-of-large-modules -- which places use them
 */
static CH_NOINLINE CH_UNUSED CH_PRESERVE_MOST int ch_aot_get_prop_mega_shared(
    const ChVmState *vm,
    const ChFuncMeta *fm,
    const uint8_t *cage,
    uint32_t epoch,
    uint64_t objVal,
    uint32_t atomId,
    ChPic4 *ic,
    uint64_t *outVal,
    uint32_t *outAccFnId
) {
    return ch_aot_get_prop_mega(vm, fm, cage, epoch, objVal, atomId, ic, outVal, outAccFnId);
}

static CH_NOINLINE CH_UNUSED CH_PRESERVE_MOST int ch_aot_set_prop_shared(
    ChVmState *vm,
    uint32_t epoch,
    uint64_t objVal,
    uint64_t val,
    const ChPic4 *ic,
    uint32_t *outAccFnId
) {
    return ch_aot_set_prop(vm, epoch, objVal, val, ic, outAccFnId);
}

/* Uses one unit of the fuel. Returns 1 when nothing is left. Compiled code calls it only when the VM has a limit. */
static CH_NOINLINE CH_COLD CH_UNUSED CH_PRESERVE_MOST int ch_aot_use_fuel(ChVmState *vm) {
    vm->fuelSpent++;
    return --vm->fuelBudgetLeft <= 0;
}

static CH_NOINLINE CH_UNUSED CH_PRESERVE_MOST int ch_aot_get_global_shared(
    const ChVmState *vm,
    const uint8_t *cage,
    uint32_t epoch,
    uint32_t globalOff,
    uint32_t globalLexOff,
    const ChPic4 *ic,
    uint64_t *outVal
) {
    return ch_aot_get_global(vm, cage, epoch, globalOff, globalLexOff, ic, outVal);
}

/* Most globals of a large module are built-in objects, which are in the overflow array of the global object. */
CH_AOT_INLINE int ch_aot_get_global_slim(
    const ChVmState *vm,
    const uint8_t *cage,
    uint32_t epoch,
    uint32_t globalOff,
    uint32_t globalLexOff,
    const ChPic4 *ic,
    uint64_t *outVal
) {
    const ChPicEntry *e = &ic->entries[0];
    if (__builtin_expect(e->kindEpoch == ((epoch << 8) | CH_PIC_OWN_OVERFLOW), 1)) {
        ChObjectCell obj;
        memcpy(&obj, cage + globalOff, sizeof(obj));
        if (__builtin_expect(e->shapeId == obj.header.extra && obj.overflow != 0u, 1)) {
            uint32_t sv;
            memcpy(&sv, cage + obj.overflow + sizeof(ChSmallValueArrayCell) + (size_t)e->slot * 4u, 4);
            *outVal = ch_aot_unpack_sv(cage, sv);
            return 1;
        }
    }
    uint64_t cv = CH_ETAG_UNDEFINED;
    const int r = ch_aot_get_global_shared(vm, cage, epoch, globalOff, globalLexOff, ic, &cv);
    *outVal = cv;
    return r;
}

CH_AOT_INLINE int ch_aot_get_prop_mega_slim(
    const ChVmState *vm,
    const ChFuncMeta *fm,
    const uint8_t *cage,
    uint32_t epoch,
    uint64_t objVal,
    uint32_t atomId,
    ChPic4 *ic,
    uint64_t *outVal,
    uint32_t *outAccFnId
) {
    const uint32_t off = ch_as_ptr(objVal);
    if (__builtin_expect(ch_is_object(objVal) && off != 0u, 1)) {
        ChCellHeader hdr;
        memcpy(&hdr, cage + off, sizeof(hdr));
        const ChPicEntry *e = &ic->entries[0];
        if (__builtin_expect(e->shapeId == hdr.extra && e->kindEpoch == ((epoch << 8) | CH_PIC_OWN_INLINE) && hdr.kind == CH_CELL_OBJECT, 1)) {
            uint32_t sv;
            memcpy(&sv, cage + off + sizeof(ChObjectCell) + (size_t)e->slot * 4u, 4);
            *outVal = ch_aot_unpack_sv(cage, sv);
            return 1;
        }
    }
    /* The variables of the caller stay in registers when their addresses do not leave it. */
    uint64_t cv = CH_ETAG_UNDEFINED;
    uint32_t ca = 0u;
    const int r = ch_aot_get_prop_mega_shared(vm, fm, cage, epoch, objVal, atomId, ic, &cv, &ca);
    *outVal = cv;
    *outAccFnId = ca;
    return r;
}

CH_AOT_INLINE int ch_aot_get_prop_fn_mega_slim(
    const ChVmState *vm,
    const ChFuncMeta *fm,
    const uint8_t *cage,
    uint32_t epoch,
    uint64_t objVal,
    uint32_t atomId,
    ChPic4 *ic,
    uint64_t *outVal,
    uint32_t *outAccFnId
) {
    if (ch_is_closure(objVal) && __builtin_expect(ch_aot_get_fn_own_inline(cage, epoch, objVal, ic, outVal), 1)) return 1;
    return ch_aot_get_prop_mega_slim(vm, fm, cage, epoch, objVal, atomId, ic, outVal, outAccFnId);
}

CH_AOT_INLINE int ch_aot_set_prop_slim(
    ChVmState *vm,
    uint32_t epoch,
    uint64_t objVal,
    uint64_t val,
    const ChPic4 *ic,
    uint32_t *outAccFnId
) {
    const uint32_t off = ch_as_ptr(objVal);
    if (__builtin_expect(ch_is_object(objVal) && off != 0u, 1)) {
        uint8_t *cage = vm->cageBase;
        ChCellHeader hdr;
        memcpy(&hdr, cage + off, sizeof(hdr));
        const ChPicEntry *e = &ic->entries[0];
        if (__builtin_expect(e->shapeId == hdr.extra && e->kindEpoch == ((epoch << 8) | CH_PIC_OWN_INLINE) && hdr.kind == CH_CELL_OBJECT &&
                             !(hdr.flags & (CH_FLAG_FROZEN | CH_FLAG_ARGUMENTS | CH_FLAG_PROTO_HOLDER)), 1)) {
            uint8_t *slot = cage + off + sizeof(ChObjectCell) + (size_t)e->slot * 4u;
            uint32_t sv;
            if (val < CH_FIRST_TAG_BITS) {
                /* A slot with a box of its own keeps the box, also for a small integer. */
                uint32_t oldSv;
                memcpy(&oldSv, slot, 4);
                if (__builtin_expect((oldSv & CH_STAG_MASK) != CH_STAG_BOXED_DOUBLE && ch_aot_pack_smi_fast(val, &sv), 1)) {
                    memcpy(slot, &sv, 4);
                    return 1;
                }
            } else {
                sv = ch_pack_nonnum_sv(val);
                if (__builtin_expect((hdr.flags & (CH_FLAG_OLD_GEN | CH_FLAG_REMEMBERED)) != CH_FLAG_OLD_GEN || !ch_sv_is_barrier_ptr(vm->barrierLimit, sv), 1)) {
                    memcpy(slot, &sv, 4);
                    return 1;
                }
            }
        }
    }
    uint32_t ca = 0u;
    const int r = ch_aot_set_prop_shared(vm, epoch, objVal, val, ic, &ca);
    *outAccFnId = ca;
    return r;
}
#endif

/* Zero-barrier SET_PROP fast path for statically known non-heap SmallValues (bool, null,
 * undefined, exact constant SMI). Skips old-slot double check, packing, and write barrier. */
CH_AOT_INLINE int ch_aot_set_prop_prim(
    ChVmState *vm,
    uint32_t epoch,
    uint64_t objVal,
    uint32_t sv,
    uint64_t rawVal,
    const ChPic4 *ic,
    uint32_t *outAccFnId
) {
    if (__builtin_expect(ch_is_object(objVal), 1)) {
        /* C++ (ChamoisJSI) includes this header: a `goto` must not skip an initializer. */
        uint32_t off;
        off = ch_as_ptr(objVal);
        if (__builtin_expect(off != 0u, 1)) {
            uint8_t *cage;
            cage = vm->cageBase;
            ChCellHeader hdr;
            memcpy(&hdr, cage + off, sizeof(hdr));
            if (__builtin_expect(hdr.kind == CH_CELL_OBJECT && !(hdr.flags & (CH_FLAG_FROZEN | CH_FLAG_ARGUMENTS | CH_FLAG_PROTO_HOLDER)), 1)) {
                uint32_t sh = hdr.extra;
                const ChPicEntry *e = &ic->entries[0];
                uint32_t ke, slot, aux;
                if (__builtin_expect(e->shapeId != sh, 0)) {
                    if (e->shapeId == CH_PIC_MEGA_SENTINEL) {
                        if (__builtin_expect((e->kindEpoch >> 8) == epoch && vm->megaSetCache != NULL && off != vm->arrayProto, 1)) {
                            const uint32_t gAtom = e->slot;
                            const ChMegaSetEntry *me = &vm->megaSetCache[CH_MEGA_SET_INDEX(sh, gAtom)];
                            if (__builtin_expect(me->shapeId == sh && me->atomId == gAtom, 1)) {
                                ke = me->kindEpoch;
                                if (__builtin_expect(ke == ((epoch << 8) | CH_PIC_OWN_INLINE) ||
                                                     ke == ((epoch << 8) | CH_PIC_ADD_INLINE_PROTO), 1)) {
                                    slot = me->slot;
                                    aux = me->aux;
                                    goto apply_prim_entry;
                                }
                            }
                        }
                        goto cold_set_prim;
                    }
                    const ChPicEntry *end = &ic->entries[4];
                    ++e;
#pragma clang loop unroll(disable)
                    while (e != end) {
                        if (e->shapeId == sh) goto found_prim;
                        if ((e->kindEpoch & 0xffu) == CH_PIC_EMPTY) return 0;
                        ++e;
                    }
                    return 0;
                }
            found_prim:;
                ke = e->kindEpoch;
                slot = e->slot;
                aux = e->aux;
            apply_prim_entry:;
                if (__builtin_expect(ke == ((epoch << 8) | CH_PIC_OWN_INLINE), 1)) {
                    memcpy(cage + off + sizeof(ChObjectCell) + (size_t)slot * 4u, &sv, 4);
                    return 1;
                }
                if (!(hdr.flags & (CH_FLAG_NON_EXTENSIBLE | CH_FLAG_PROTO_HOLDER)) &&
                    off != vm->globalObj && off != vm->arrayProto) {
                    uint32_t addSlot = UINT32_MAX, newSh = 0;
                    if (ke == ((epoch << 8) | CH_PIC_ADD_INLINE_PROTO)) {
                        uint32_t objProto;
                        memcpy(&objProto, cage + off + offsetof(ChObjectCell, proto), 4);
                        if (__builtin_expect(objProto == aux, 1)) {
                            addSlot = CH_PIC_ADD_PROTO_SLOT(slot);
                            newSh = CH_PIC_ADD_PROTO_SHAPE(slot);
                        }
                    } else if (ke == ((epoch << 8) | CH_PIC_ADD_INLINE)) {
                        addSlot = slot;
                        newSh = aux;
                    }
                    if (addSlot < hdr.aux) {
                        memcpy(cage + off + sizeof(ChObjectCell) + (size_t)addSlot * 4u, &sv, 4);
                        memcpy(cage + off + offsetof(ChCellHeader, extra), &newSh, 4);
                        return 1;
                    }
                }
            }
        cold_set_prim: {
                uint32_t ca = 0u;
                int r = ch_aot_set_prop_cold(vm, epoch, objVal, rawVal, ic, &ca);
                *outAccFnId = ca;
                return r;
            }
        }
    } else if (ch_is_closure(objVal)) {
        goto cold_set_prim;
    }
    return 0;
}

/* Fast SET_PROP for a known-fresh nursery CH_CELL_OBJECT (`flags == 0`, prototype `objProto`,
 * inline capacity `cap`). Tracks shape in `*ioShape` (caller flushes to `hdr.extra` before any
 * read of `objOff` or exit) and skips all object/flag/write-barrier checks. */
CH_AOT_INLINE int ch_aot_set_prop_fresh(
    ChVmState *vm,
    uint8_t *cage,
    uint32_t epoch,
    uint32_t objOff,
    uint32_t objProto,
    uint32_t cap,
    uint32_t *ioShape,
    uint64_t val,
    const ChPic4 *ic
) {
    uint32_t sh = *ioShape;
    const ChPicEntry *e = &ic->entries[0];
    if (__builtin_expect(e->shapeId != sh, 0)) {
        const ChPicEntry *end = &ic->entries[4];
        ++e;
#pragma clang loop unroll(disable)
        while (e != end) {
            if (e->shapeId == sh) goto found_f;
            if ((e->kindEpoch & 0xffu) == CH_PIC_EMPTY) return 0;
            ++e;
        }
        return 0;
    }
found_f:;
    uint32_t ke = e->kindEpoch;
    uint32_t sv;
    if (__builtin_expect(ke == ((epoch << 8) | CH_PIC_ADD_INLINE_PROTO), 1)) {
        if (__builtin_expect(objProto == e->aux, 1)) {
            uint32_t addSlot = CH_PIC_ADD_PROTO_SLOT(e->slot);
            if (__builtin_expect(addSlot < cap && ch_aot_pack_sv_fresh(vm, cage, val, &sv), 1)) {
                memcpy(cage + objOff + sizeof(ChObjectCell) + (size_t)addSlot * 4u, &sv, 4);
                *ioShape = CH_PIC_ADD_PROTO_SHAPE(e->slot);
                return 1;
            }
        }
    } else if (ke == ((epoch << 8) | CH_PIC_OWN_INLINE)) {
        if (__builtin_expect(ch_aot_store_slot_owned(vm, cage, objOff, 0u, objOff + (uint32_t)sizeof(ChObjectCell) + e->slot * 4u, val), 1)) {
            return 1;
        }
    } else if (ke == ((epoch << 8) | CH_PIC_ADD_INLINE)) {
        uint32_t addSlot = e->slot;
        if (__builtin_expect(addSlot < cap && ch_aot_pack_sv_fresh(vm, cage, val, &sv), 1)) {
            memcpy(cage + objOff + sizeof(ChObjectCell) + (size_t)addSlot * 4u, &sv, 4);
            *ioShape = e->aux;
            return 1;
        }
    }
    return 0;
}

/* Fast SET_PROP for a known-fresh nursery CH_CELL_OBJECT whose shape/proto/cap are read from its
 * cell header (used by FastLeaf `freshObjRegs` such as `result = new Color(...); result.red = ...`). */
CH_AOT_INLINE int ch_aot_set_prop_fresh_obj(
    ChVmState *vm,
    uint8_t *cage,
    uint32_t epoch,
    uint64_t objVal,
    uint64_t val,
    const ChPic4 *ic
) {
    uint32_t off = ch_as_ptr(objVal);
    ChObjectCell oc;
    memcpy(&oc, cage + off, sizeof(oc));
    uint32_t sh = oc.header.extra;
    const ChPicEntry *e = &ic->entries[0];
    if (__builtin_expect(e->shapeId != sh, 0)) {
        const ChPicEntry *end = &ic->entries[4];
        ++e;
#pragma clang loop unroll(disable)
        while (e != end) {
            if (e->shapeId == sh) goto found_fo;
            if ((e->kindEpoch & 0xffu) == CH_PIC_EMPTY) return 0;
            ++e;
        }
        return 0;
    }
found_fo:;
    uint32_t ke = e->kindEpoch;
    uint32_t sv;
    if (__builtin_expect(ke == ((epoch << 8) | CH_PIC_OWN_INLINE), 1)) {
        return ch_aot_store_slot_owned(vm, cage, off, 0u, off + (uint32_t)sizeof(ChObjectCell) + e->slot * 4u, val);
    } else if (ke == ((epoch << 8) | CH_PIC_ADD_INLINE_PROTO)) {
        if (__builtin_expect(oc.proto == e->aux, 1)) {
            uint32_t addSlot = CH_PIC_ADD_PROTO_SLOT(e->slot);
            if (__builtin_expect(addSlot < oc.header.aux && ch_aot_pack_sv_fresh(vm, cage, val, &sv), 1)) {
                uint32_t newSh = CH_PIC_ADD_PROTO_SHAPE(e->slot);
                memcpy(cage + off + sizeof(ChObjectCell) + (size_t)addSlot * 4u, &sv, 4);
                memcpy(cage + off + offsetof(ChCellHeader, extra), &newSh, 4);
                return 1;
            }
        }
    } else if (ke == ((epoch << 8) | CH_PIC_ADD_INLINE)) {
        uint32_t addSlot = e->slot;
        if (__builtin_expect(addSlot < oc.header.aux && ch_aot_pack_sv_fresh(vm, cage, val, &sv), 1)) {
            uint32_t newSh = e->aux;
            memcpy(cage + off + sizeof(ChObjectCell) + (size_t)addSlot * 4u, &sv, 4);
            memcpy(cage + off + offsetof(ChCellHeader, extra), &newSh, 4);
            return 1;
        }
    }
    return 0;
}

/* Inline fast path for `new Array()` (0 args) and `new Array(n)` (0 <= n <= 1024). */
CH_AOT_INLINE int ch_try_new_array_ctor_0_fast(
    ChVmState *vm,
    uint64_t ctor,
    uint64_t *outVal
) {
    if (__builtin_expect(!ch_is_object(ctor) || vm->gcStress != 0 ||
                         vm->arrayProto == 0u || vm->arrayCtorNativeId == UINT32_MAX, 0)) {
        return 0;
    }
    uint32_t cOff = ch_as_ptr(ctor);
    if (__builtin_expect(cOff == 0u, 0)) return 0;
    uint8_t *cage = vm->cageBase;
    ChCellHeader hdr;
    memcpy(&hdr, cage + cOff, sizeof(hdr));
    if (__builtin_expect(hdr.kind != CH_CELL_NATIVE_FN ||
                         (hdr.flags & CH_FLAG_JSI_HOST_FN) != 0u ||
                         hdr.extra != vm->arrayCtorNativeId, 0)) {
        return 0;
    }
    return ch_new_array_fast(vm, 4u, CH_ELEM_PACKED_SV, outVal);
}

CH_AOT_INLINE int ch_try_new_array_ctor_1_fast(
    ChVmState *vm,
    uint64_t ctor,
    uint64_t lenVal,
    uint64_t *outVal
) {
    if (__builtin_expect(!ch_is_object(ctor) || !ch_is_number(lenVal) || vm->gcStress != 0 ||
                         vm->arrayProto == 0u || vm->arrayCtorNativeId == UINT32_MAX, 0)) {
        return 0;
    }
    uint32_t cOff = ch_as_ptr(ctor);
    if (__builtin_expect(cOff == 0u, 0)) return 0;
    uint8_t *cage = vm->cageBase;
    ChCellHeader hdr;
    memcpy(&hdr, cage + cOff, sizeof(hdr));
    if (__builtin_expect(hdr.kind != CH_CELL_NATIVE_FN ||
                         (hdr.flags & CH_FLAG_JSI_HOST_FN) != 0u ||
                         hdr.extra != vm->arrayCtorNativeId, 0)) {
        return 0;
    }
    double d = ch_u64_to_f64(lenVal);
    if (__builtin_expect(!(d >= 0.0 && d <= 1024.0 && (double)(uint32_t)d == d), 0)) return 0;
    uint32_t initLen = (uint32_t)d;
    uint32_t cap = initLen > 4u ? initLen : 4u;
    uint32_t arrSize = (uint32_t)((sizeof(ChArrayCell) + 7u) & ~7u);
    uint32_t storSize = (uint32_t)((sizeof(ChSmallValueArrayCell) + (size_t)cap * 4u + 7u) & ~7u);
    uint32_t totalSize = arrSize + storSize;
    uint32_t arrOff = vm->nurseryPtr;
    uint32_t next = arrOff + totalSize;
    if (__builtin_expect(next > vm->nurseryEnd || next < arrOff, 0)) return 0;
    uint32_t storOff = arrOff + arrSize;
    vm->nurseryPtr = next;
    uint8_t aFlags = vm->allocFlags;
    ChArrayCell ac = { { CH_CELL_ARRAY, aFlags, CH_ELEM_PACKED_SV, initLen }, storOff, vm->arrayProto };
    memcpy(cage + arrOff, &ac, sizeof(ac));
    ChSmallValueArrayCell sc = { { CH_CELL_SV_ARRAY, aFlags, 0, cap }, initLen, 0 };
    memcpy(cage + storOff, &sc, sizeof(sc));
    const uint32_t empty = CH_SV_EMPTY;
    uint8_t *slotBase = cage + storOff + sizeof(ChSmallValueArrayCell);
    for (uint32_t i = 0; i < cap; i++) {
        memcpy(slotBase + (size_t)i * 4u, &empty, 4);
    }
    *outVal = CH_PTAG_OBJECT | (uint64_t)arrOff;
    return 1;
}

#if !defined(CH_AOT_MODULE)
static CH_NOINLINE CH_UNUSED CH_PRESERVE_MOST int ch_aot_get_method_cold(
    const ChVmState *vm,
    const uint8_t *cage,
    uint32_t epoch,
    uint64_t objVal,
    const ChPic4 *ic,
    uint64_t *outVal,
    uint32_t *outAccFnId
) {
    if (ch_is_closure(objVal)) {
        if (ch_aot_get_fn_own_fast(cage, epoch, objVal, ic, outVal)) return 1;
        return ch_get_prim_method_fast(vm, cage, epoch, objVal, ic, outVal);
    }
    int hit = ch_pic_get_method_fast(vm, cage, epoch, objVal, ic, outVal, outAccFnId);
    if (hit != 0) return hit;
    return ch_get_prim_method_fast(vm, cage, epoch, objVal, ic, outVal);
}
#else
static inline int ch_aot_get_method_cold(
    const ChVmState *vm,
    const uint8_t *cage,
    uint32_t epoch,
    uint64_t objVal,
    const ChPic4 *ic,
    uint64_t *outVal,
    uint32_t *outAccFnId
) {
    return vm->aotHelpers->getMethodCold(vm, cage, epoch, objVal, ic, outVal, outAccFnId);
}
#endif

CH_AOT_INLINE int ch_aot_get_method(
    const ChVmState *vm,
    const uint8_t *cage,
    uint32_t epoch,
    uint64_t objVal,
    const ChPic4 *ic,
    uint64_t *outVal,
    uint32_t *outAccFnId
) {
    if (__builtin_expect(ch_is_object(objVal), 1)) {
        uint32_t off = ch_as_ptr(objVal);
        if (__builtin_expect(off != 0, 1)) {
            ChCellHeader hdr;
            memcpy(&hdr, cage + off, sizeof(hdr));
            if (__builtin_expect(hdr.kind == CH_CELL_OBJECT, 1)) {
                uint32_t sh = hdr.extra;
                const ChPicEntry *e = &ic->entries[0];
                if (__builtin_expect(e->shapeId != sh, 0)) {
                    const ChPicEntry *end = &ic->entries[4];
                    ++e;
#pragma clang loop unroll(disable)
                    while (e != end) {
                        if (e->shapeId == sh) goto found;
                        if ((e->kindEpoch & 0xffu) == CH_PIC_EMPTY) return 0;
                        ++e;
                    }
                    return 0;
                }
            found:;
                uint32_t ke = e->kindEpoch;
                uint32_t slot = e->slot;
                uint32_t sv;
                if (__builtin_expect(ke == ((epoch << 8) | CH_PIC_PROTO_INLINE), 1)) {
                    uint32_t objProto;
                    memcpy(&objProto, cage + off + offsetof(ChObjectCell, proto), 4);
                    if (__builtin_expect(objProto != 0 && objProto == e->aux, 1)) {
                        memcpy(&sv, cage + objProto + sizeof(ChObjectCell) + (size_t)slot * 4u, 4);
                        goto unpack_m;
                    }
                } else if ((ke == ((epoch << 8) | CH_PIC_PROTO_OVERFLOW) && (slot >> 16) <= 1u) ||
                           (ke == ((epoch << 8) | CH_PIC_PROTO_DEEP_INLINE) && (slot >> 16) <= 2u)) {
                    uint32_t objProto;
                    memcpy(&objProto, cage + off + offsetof(ChObjectCell, proto), 4);
                    if (__builtin_expect(objProto != 0 && objProto == e->aux, 1)) {
                        uint32_t hops = slot >> 16;
                        uint32_t holder = objProto;
                        if (hops >= 1u) {
                            memcpy(&holder, cage + holder + offsetof(ChObjectCell, proto), 4);
                            if (hops == 2u && holder != 0u) {
                                memcpy(&holder, cage + holder + offsetof(ChObjectCell, proto), 4);
                            }
                        }
                        if (__builtin_expect(holder != 0, 1)) {
                            if ((ke & 0xffu) == CH_PIC_PROTO_DEEP_INLINE) {
                                memcpy(&sv, cage + holder + sizeof(ChObjectCell) + (size_t)(slot & 0xffffu) * 4u, 4);
                                goto unpack_m;
                            }
                            uint32_t ovfOff;
                            memcpy(&ovfOff, cage + holder + offsetof(ChObjectCell, overflow), 4);
                            if (__builtin_expect(ovfOff != 0, 1)) {
                                memcpy(&sv, cage + ovfOff + sizeof(ChSmallValueArrayCell) + (size_t)(slot & 0xffffu) * 4u, 4);
                                goto unpack_m;
                            }
                        }
                    }
                } else if (ke == ((epoch << 8) | CH_PIC_OWN_INLINE)) {
                    memcpy(&sv, cage + off + sizeof(ChObjectCell) + (size_t)slot * 4u, 4);
                unpack_m:;
                    if (__builtin_expect((sv & CH_STAG_MASK) == CH_STAG_CLOSURE, 1)) {
                        *outVal = CH_PTAG_CLOSURE | (uint64_t)(sv & ~7u);
                        return 1;
                    }
                    if (__builtin_expect((sv & CH_STAG_MASK) == CH_STAG_OBJECT, 1)) {
                        *outVal = CH_PTAG_OBJECT | (uint64_t)sv;
                        return 1;
                    }
                    *outVal = ch_aot_unpack_sv_cold(cage, sv);
                    return 1;
                }
            }
        }
    }
    {
        uint64_t cv = CH_ETAG_UNDEFINED;
        uint32_t ca = 0u;
        int r = ch_aot_get_method_cold(vm, cage, epoch, objVal, ic, &cv, &ca);
        *outVal = cv;
        *outAccFnId = ca;
        return r;
    }
}

/* Specialized method lookup on a plain closure's Function.prototype (`fn.apply` in forwarding wrappers). */
CH_AOT_INLINE int ch_aot_get_closure_proto_method(
    const ChVmState *vm,
    const uint8_t *cage,
    uint32_t epoch,
    uint64_t objVal,
    const ChPic4 *ic,
    uint64_t *outVal,
    uint32_t *outAccFnId
) {
    if (__builtin_expect(ch_is_closure(objVal), 1)) {
        uint32_t off = ch_as_ptr(objVal);
        const ChPicEntry *e0 = &ic->entries[0];
        if (__builtin_expect(off != 0 && e0->kindEpoch == ((epoch << 8) | CH_PIC_CLOSURE_PROTO_INLINE), 1)) {
            ChClosureCell cl;
            memcpy(&cl, cage + off, sizeof(cl));
            if (__builtin_expect(cl.pad == 0 && (cl.header.extra & CH_UNMAT_FN_BIT) == 0 && cl.header.extra < vm->numFuncs, 1)) {
                const ChFuncMeta *cfm = &vm->funcs[cl.header.extra];
                uint32_t holder = vm->functionProto;
                if (__builtin_expect((cfm->pad0 & CH_FUNC_FLAG_PLAIN_FN_PROTO) != 0 &&
                                     (cfm->pad1 & CH_FUNC_PAD1_REALM_MASK) == (uint16_t)vm->padFast &&
                                     holder != 0 && holder == e0->aux, 1)) {
                    ChObjectCell ho;
                    memcpy(&ho, cage + holder, sizeof(ho));
                    if (__builtin_expect(ho.header.kind == CH_CELL_OBJECT && ho.header.extra == e0->shapeId, 1)) {
                        uint32_t slot = e0->slot;
                        uint32_t sv = CH_SV_EMPTY;
                        if (slot < ho.header.aux) {
                            memcpy(&sv, cage + holder + sizeof(ChObjectCell) + (size_t)slot * 4u, 4);
                        } else if (ho.overflow != 0) {
                            uint32_t oi = slot - ho.header.aux;
                            uint32_t olen;
                            memcpy(&olen, cage + ho.overflow + offsetof(ChSmallValueArrayCell, len), 4);
                            if (oi < olen) {
                                memcpy(&sv, cage + ho.overflow + sizeof(ChSmallValueArrayCell) + (size_t)oi * 4u, 4);
                            }
                        }
                        if (__builtin_expect((sv & CH_STAG_MASK) == CH_STAG_OBJECT && (sv & ~7u) != 0, 1)) {
                            ChCellHeader vh;
                            memcpy(&vh, cage + (sv & ~7u), sizeof(vh));
                            if (__builtin_expect(vh.kind == CH_CELL_NATIVE_FN, 1)) {
                                *outVal = CH_PTAG_OBJECT | (uint64_t)(sv & ~7u);
                                return 1;
                            }
                        } else if ((sv & CH_STAG_MASK) == CH_STAG_CLOSURE) {
                            *outVal = CH_PTAG_CLOSURE | (uint64_t)(sv & ~7u);
                            return 1;
                        }
                    }
                }
            }
        }
    }
    return ch_aot_get_method(vm, cage, epoch, objVal, ic, outVal, outAccFnId);
}

#if !defined(CH_AOT_MODULE)
static CH_NOINLINE CH_UNUSED CH_PRESERVE_MOST int ch_aot_get_method_mega_cold(
    const ChVmState *vm,
    const ChFuncMeta *fm,
    const uint8_t *cage,
    uint32_t epoch,
    uint64_t objVal,
    uint32_t atomId,
    ChPic4 *ic,
    uint64_t *outVal,
    uint32_t *outAccFnId
) {
    if (ch_is_object(objVal) && ic->entries[0].shapeId != CH_PIC_MEGA_SENTINEL) {
        const uint32_t off = ch_as_ptr(objVal);
        if (off != 0u) {
            ChObjectCell oc;
            memcpy(&oc, cage + off, sizeof(oc));
            /* A builtin of `Math`, `Object`, `JSON`, ...: the inline code only takes closures.
             * An own slot needs no epoch: the shape alone decides where it is. */
            const ChPicEntry *const first = &ic->entries[0];
            if (oc.header.kind == CH_CELL_OBJECT && first->shapeId == oc.header.extra &&
                (first->kindEpoch & 0xffu) == CH_PIC_OWN_INLINE) {
                uint32_t own;
                memcpy(&own, cage + off + sizeof(ChObjectCell) + (size_t)first->slot * 4u, 4);
                if ((own & CH_STAG_MASK) == CH_STAG_OBJECT) {
                    *outVal = CH_PTAG_OBJECT | (uint64_t)own;
                    return 1;
                }
            }
            if (oc.header.kind == CH_CELL_OBJECT && oc.proto != 0u) {
                const uint32_t sh = oc.header.extra;
                const uint32_t objProto = oc.proto;
                for (int i = 0; i < 4; i++) {
                    ChPicEntry *e = &ic->entries[i];
                    if ((e->kindEpoch & 0xffu) == CH_PIC_EMPTY) break;
                    if (e->shapeId != sh || e->aux != objProto || (e->kindEpoch >> 8) != epoch) continue;
                    const uint32_t k = e->kindEpoch & 0xffu;
                    const uint32_t slot = e->slot;
                    uint32_t sv = 0u;
                    if (k == CH_PIC_PROTO_INLINE) {
                        memcpy(&sv, cage + objProto + sizeof(ChObjectCell) + (size_t)slot * 4u, 4);
                    } else if ((k == CH_PIC_PROTO_DEEP_INLINE && (slot >> 16) <= 2u) ||
                               (k == CH_PIC_PROTO_OVERFLOW && (slot >> 16) <= 1u)) {
                        uint32_t hops = slot >> 16;
                        uint32_t holder = objProto;
                        if (hops >= 1u) {
                            memcpy(&holder, cage + holder + offsetof(ChObjectCell, proto), 4);
                            if (hops == 2u && holder != 0u) {
                                memcpy(&holder, cage + holder + offsetof(ChObjectCell, proto), 4);
                            }
                        }
                        if (holder == 0u) continue;
                        if (k == CH_PIC_PROTO_DEEP_INLINE) {
                            memcpy(&sv, cage + holder + sizeof(ChObjectCell) + (size_t)(slot & 0xffffu) * 4u, 4);
                        } else {
                            uint32_t ovfOff;
                            memcpy(&ovfOff, cage + holder + offsetof(ChObjectCell, overflow), 4);
                            if (ovfOff == 0u) continue;
                            memcpy(&sv, cage + ovfOff + sizeof(ChSmallValueArrayCell) + (size_t)(slot & 0xffffu) * 4u, 4);
                        }
                    } else {
                        continue;
                    }
                    if ((sv & CH_STAG_MASK) == CH_STAG_CLOSURE) {
                        const uint32_t clOff = sv & ~7u;
                        if (clOff != 0u && (vm->debugFlags & CH_DEBUG_FLAG_JIT) == 0u) {
                            ChCellHeader ch;
                            memcpy(&ch, cage + clOff, sizeof(ch));
                            if ((ch.flags & CH_FLAG_CLASS_CTOR) == 0u && (ch.extra & CH_UNMAT_FN_BIT) == 0u) {
                                if ((ch.flags & CH_FLAG_OLD_GEN) == 0u) {
                                    ((ChVmState *)vm)->hasNurseryMethodInPIC = 1u;
                                }
                                e->slot = clOff;
                                e->kindEpoch = (epoch << 8) | CH_PIC_PROTO_METHOD;
                            }
                        }
                        *outVal = CH_PTAG_CLOSURE | (uint64_t)clOff;
                        return 1;
                    }
                    if ((sv & CH_STAG_MASK) == CH_STAG_OBJECT) {
                        *outVal = CH_PTAG_OBJECT | (uint64_t)sv;
                        return 1;
                    }
                    *outVal = ch_aot_unpack_sv_cold(cage, sv);
                    return 1;
                }
            }
        }
    }
    if (ic->entries[0].shapeId != CH_PIC_MEGA_SENTINEL) {
        const int coldHit = ch_aot_get_method_cold(vm, cage, epoch, objVal, ic, outVal, outAccFnId);
        if (coldHit != 0) return coldHit;
    }
    return ch_aot_mega_obj_miss(vm, fm, objVal, atomId, ic, outVal);
}
#else
static inline int ch_aot_get_method_mega_cold(
    const ChVmState *vm,
    const ChFuncMeta *fm,
    const uint8_t *cage,
    uint32_t epoch,
    uint64_t objVal,
    uint32_t atomId,
    ChPic4 *ic,
    uint64_t *outVal,
    uint32_t *outAccFnId
) {
    return vm->aotHelpers->getMethodMegaCold(vm, fm, cage, epoch, objVal, atomId, ic, outVal, outAccFnId);
}
#endif

CH_AOT_INLINE int ch_aot_get_method_mega(
    const ChVmState *vm,
    const ChFuncMeta *fm,
    const uint8_t *cage,
    uint32_t epoch,
    uint64_t objVal,
    uint32_t atomId,
    ChPic4 *ic,
    uint64_t *outVal,
    uint32_t *outAccFnId
) {
    if (__builtin_expect(ch_is_object(objVal), 1)) {
        uint32_t off = ch_as_ptr(objVal);
        if (__builtin_expect(off != 0, 1)) {
            ChObjectCell oc;
            memcpy(&oc, cage + off, sizeof(oc));
            if (__builtin_expect(oc.header.kind == CH_CELL_OBJECT, 1)) {
                const uint32_t sh = oc.header.extra;
                const uint32_t objProto = oc.proto;
                const uint32_t pmKE = (epoch << 8) | CH_PIC_PROTO_METHOD;
                const ChPicEntry *e = &ic->entries[0];
                if (__builtin_expect(e->shapeId == sh && e->aux == objProto && e->kindEpoch == pmKE, 1)) {
                    *outVal = CH_PTAG_CLOSURE | (uint64_t)e->slot;
                    return 1;
                }
                if (__builtin_expect(e->shapeId != CH_PIC_MEGA_SENTINEL, 1)) {
                    const ChPicEntry *end = &ic->entries[4];
                    const uint32_t ownKE = (epoch << 8) | CH_PIC_OWN_INLINE;
                    if (e->shapeId == sh) {
                        if (e->kindEpoch == ownKE) {
                            uint32_t sv;
                            memcpy(&sv, cage + off + sizeof(ChObjectCell) + (size_t)e->slot * 4u, 4);
                            if (__builtin_expect((sv & CH_STAG_MASK) == CH_STAG_CLOSURE, 1)) {
                                *outVal = CH_PTAG_CLOSURE | (uint64_t)(sv & ~7u);
                                return 1;
                            }
                            goto cold_mm;
                        }
                        if (e->kindEpoch != pmKE) goto cold_mm;
                    } else if ((e->kindEpoch & 0xffu) == CH_PIC_EMPTY) {
                        return 0;
                    }
                    ++e;
#pragma clang loop unroll(disable)
                    while (e != end) {
                        if (e->shapeId == sh) {
                            if (__builtin_expect(e->kindEpoch == pmKE && e->aux == objProto, 1)) {
                                *outVal = CH_PTAG_CLOSURE | (uint64_t)e->slot;
                                return 1;
                            }
                            if (e->kindEpoch == ownKE) {
                                uint32_t sv;
                                memcpy(&sv, cage + off + sizeof(ChObjectCell) + (size_t)e->slot * 4u, 4);
                                if (__builtin_expect((sv & CH_STAG_MASK) == CH_STAG_CLOSURE, 1)) {
                                    *outVal = CH_PTAG_CLOSURE | (uint64_t)(sv & ~7u);
                                    return 1;
                                }
                                goto cold_mm;
                            }
                            if (e->kindEpoch != pmKE) goto cold_mm;
                        } else if ((e->kindEpoch & 0xffu) == CH_PIC_EMPTY) {
                            return 0;
                        }
                        ++e;
                    }
                }
            }
        }
    }
cold_mm: {
        uint64_t cv = CH_ETAG_UNDEFINED;
        uint32_t ca = 0u;
        int r = ch_aot_get_method_mega_cold(vm, fm, cage, epoch, objVal, atomId, ic, &cv, &ca);
        *outVal = cv;
        *outAccFnId = ca;
        return r;
    }
}

/* The inline method lookups of CALL_METHOD in compiled code. They find only the frequent cases, and
 * they return 0 for all others: the site then calls ch_aot_call_method, which finds the method and
 * calls it.
 * @ref LLP 0003#calls-of-builtins-from-compiled-code
 */
CH_AOT_INLINE int ch_aot_find_method(
    const uint8_t *cage,
    uint32_t epoch,
    uint64_t objVal,
    const ChPic4 *ic,
    uint64_t *outVal
) {
    if (__builtin_expect(!ch_is_object(objVal), 0)) return 0;
    const uint32_t off = ch_as_ptr(objVal);
    if (__builtin_expect(off == 0u, 0)) return 0;
    ChObjectCell oc;
    memcpy(&oc, cage + off, sizeof(oc));
    if (__builtin_expect(oc.header.kind != CH_CELL_OBJECT, 0)) return 0;
    const uint32_t sh = oc.header.extra;
    const uint64_t wantKey = (uint64_t)sh | ((uint64_t)oc.proto << 32);
    const uint32_t pmKE = (epoch << 8) | CH_PIC_PROTO_METHOD;
    const ChPicEntry *e = &ic->entries[0];
    uint64_t ek;
    memcpy(&ek, e, 8);
    if (__builtin_expect(ek == wantKey && e->kindEpoch == pmKE, 1)) {
        *outVal = CH_PTAG_CLOSURE | (uint64_t)e->slot;
        return 1;
    }
    const ChPicEntry *const end = &ic->entries[4];
#pragma clang loop unroll(disable)
    do {
        if (e->shapeId == sh) {
            if (__builtin_expect(e->kindEpoch == pmKE && e->aux == oc.proto, 1)) {
                *outVal = CH_PTAG_CLOSURE | (uint64_t)e->slot;
                return 1;
            }
            /* An own slot needs no epoch: the shape alone decides where it is. */
            if ((e->kindEpoch & 0xffu) == CH_PIC_OWN_INLINE) {
                uint32_t sv;
                memcpy(&sv, cage + off + sizeof(ChObjectCell) + (size_t)e->slot * 4u, 4);
                if (__builtin_expect((sv & CH_STAG_MASK) != CH_STAG_CLOSURE, 0)) return 0;
                *outVal = CH_PTAG_CLOSURE | (uint64_t)(sv & ~7u);
                return 1;
            }
        } else if ((e->kindEpoch & 0xffu) == CH_PIC_EMPTY) {
            return 0;
        }
    } while (++e != end);
    return 0;
}

/* The receiver can be a constructor or another function (`Strength.stronger`). */
CH_AOT_INLINE int ch_aot_find_method_fn(
    const uint8_t *cage,
    uint32_t epoch,
    uint64_t objVal,
    const ChPic4 *ic,
    uint64_t *outVal
) {
    if (ch_is_closure(objVal)) return ch_aot_get_fn_own_inline(cage, epoch, objVal, ic, outVal);
    return ch_aot_find_method(cage, epoch, objVal, ic, outVal);
}

/* A native function in the slot `sv` of a holder. */
CH_AOT_INLINE int ch_aot_native_fn_sv(const uint8_t *cage, uint32_t sv, uint64_t *outVal) {
    if (__builtin_expect((sv & CH_STAG_MASK) != CH_STAG_OBJECT || sv == 0u, 0)) return 0;
    if (__builtin_expect(cage[sv] != CH_CELL_NATIVE_FN, 0)) return 0;
    *outVal = CH_PTAG_OBJECT | (uint64_t)sv;
    return 1;
}

/* A native function of the prototype object `holder` that the first entry of the site describes. */
CH_AOT_INLINE int ch_aot_holder_native_fn(const uint8_t *cage, uint32_t holder, const ChPicEntry *e0, uint64_t *outVal) {
    if (__builtin_expect(holder == 0u || holder != e0->aux, 0)) return 0;
    ChObjectCell ho;
    memcpy(&ho, cage + holder, sizeof(ho));
    if (__builtin_expect(ho.header.kind != CH_CELL_OBJECT || ho.header.extra != e0->shapeId, 0)) return 0;
    uint32_t sv;
    if (e0->slot < ho.header.aux) {
        memcpy(&sv, cage + holder + sizeof(ChObjectCell) + (size_t)e0->slot * 4u, 4);
    } else {
        const uint32_t oi = e0->slot - ho.header.aux;
        if (__builtin_expect(ho.overflow == 0u, 0)) return 0;
        uint32_t olen;
        memcpy(&olen, cage + ho.overflow + offsetof(ChSmallValueArrayCell, len), 4);
        if (__builtin_expect(oi >= olen, 0)) return 0;
        memcpy(&sv, cage + ho.overflow + sizeof(ChSmallValueArrayCell) + (size_t)oi * 4u, 4);
    }
    return ch_aot_native_fn_sv(cage, sv, outVal);
}

/* Common methods of arrays (`push`, `pop`, `join`, ...). */
CH_AOT_INLINE int ch_aot_find_method_arr(
    const uint8_t *cage,
    uint32_t epoch,
    uint64_t objVal,
    const ChPic4 *ic,
    uint64_t *outVal
) {
    if (__builtin_expect(!ch_is_object(objVal), 0)) return 0;
    const uint32_t off = ch_as_ptr(objVal);
    if (__builtin_expect(off == 0u, 0)) return 0;
    ChArrayCell ac;
    memcpy(&ac, cage + off, sizeof(ac));
    if (__builtin_expect(ac.header.kind == CH_CELL_ARRAY && (ac.header.flags & CH_FLAG_ARRAY_HAS_PROPS) == 0u, 1)) {
        const ChPicEntry *e0 = &ic->entries[0];
        if (__builtin_expect(e0->kindEpoch != ((epoch << 8) | CH_PIC_ARRAY_PROTO_INLINE), 0)) return 0;
        return ch_aot_holder_native_fn(cage, ac.proto, e0, outVal);
    }
    return ch_aot_find_method(cage, epoch, objVal, ic, outVal);
}

/* Common methods of strings (`charCodeAt`, `replace`, ...). */
CH_AOT_INLINE int ch_aot_find_method_str(
    const ChVmState *vm,
    const uint8_t *cage,
    uint32_t epoch,
    uint64_t objVal,
    const ChPic4 *ic,
    uint64_t *outVal
) {
    if (__builtin_expect(ch_is_string(objVal), 1)) {
        const ChPicEntry *e0 = &ic->entries[0];
        if (__builtin_expect(e0->kindEpoch != ((epoch << 8) | CH_PIC_STRING_PROTO_INLINE), 0)) return 0;
        return ch_aot_holder_native_fn(cage, vm->stringProto, e0, outVal);
    }
    return ch_aot_find_method(cage, epoch, objVal, ic, outVal);
}

/* The first lookup of a GET_PROP whose name is a method of strings or arrays and whose result a call uses. It knows
 * only the usual case, a primitive string or an array without named properties, and returns 0 for all others. */
// @ref LLP 0004#method-reads-before-arguments -- text.charCodeAt(i++) in strict code
CH_AOT_INLINE int ch_aot_find_builtin_method(
    const ChVmState *vm,
    const uint8_t *cage,
    uint32_t epoch,
    uint64_t objVal,
    const ChPic4 *ic,
    uint64_t *outVal
) {
    const ChPicEntry *e0 = &ic->entries[0];
    if (e0->kindEpoch == ((epoch << 8) | CH_PIC_STRING_PROTO_INLINE)) {
        return ch_is_string(objVal) && ch_aot_holder_native_fn(cage, vm->stringProto, e0, outVal);
    }
    if (e0->kindEpoch != ((epoch << 8) | CH_PIC_ARRAY_PROTO_INLINE) || !ch_is_object(objVal)) return 0;
    const uint32_t off = ch_as_ptr(objVal);
    if (__builtin_expect(off == 0u, 0)) return 0;
    ChArrayCell ac;
    memcpy(&ac, cage + off, sizeof(ac));
    if (ac.header.kind != CH_CELL_ARRAY || (ac.header.flags & CH_FLAG_ARRAY_HAS_PROPS) != 0u) return 0;
    return ch_aot_holder_native_fn(cage, ac.proto, e0, outVal);
}

/* Methods of built-in prototypes (`RegExp.exec`, `Map.get`, ...). */
CH_AOT_INLINE int ch_aot_find_method_native(
    const uint8_t *cage,
    uint32_t epoch,
    uint64_t objVal,
    const ChPic4 *ic,
    uint64_t *outVal
) {
    if (__builtin_expect(!ch_is_object(objVal), 0)) return 0;
    const uint32_t off = ch_as_ptr(objVal);
    if (__builtin_expect(off == 0u, 0)) return 0;
    ChObjectCell oc;
    memcpy(&oc, cage + off, sizeof(oc));
    const ChPicEntry *e0 = &ic->entries[0];
    if (__builtin_expect(oc.header.kind == CH_CELL_OBJECT && oc.proto != 0u && e0->shapeId == oc.header.extra &&
                         e0->aux == oc.proto && e0->kindEpoch == ((epoch << 8) | CH_PIC_PROTO_INLINE), 1)) {
        uint32_t sv;
        memcpy(&sv, cage + oc.proto + sizeof(ChObjectCell) + (size_t)e0->slot * 4u, 4);
        return ch_aot_native_fn_sv(cage, sv, outVal);
    }
    return ch_aot_find_method(cage, epoch, objVal, ic, outVal);
}

/* Functions of `Math`. */
CH_AOT_INLINE int ch_aot_find_method_math(
    const uint8_t *cage,
    uint32_t epoch,
    uint64_t objVal,
    const ChPic4 *ic,
    uint64_t *outVal
) {
    if (__builtin_expect(!ch_is_object(objVal), 0)) return 0;
    const uint32_t off = ch_as_ptr(objVal);
    if (__builtin_expect(off == 0u, 0)) return 0;
    ChObjectCell oc;
    memcpy(&oc, cage + off, sizeof(oc));
    const ChPicEntry *e0 = &ic->entries[0];
    if (__builtin_expect(oc.header.kind != CH_CELL_OBJECT || e0->shapeId != oc.header.extra, 0)) return 0;
    uint32_t sv;
    if (e0->kindEpoch == ((epoch << 8) | CH_PIC_OWN_OVERFLOW)) {
        /* The entry has the index in the overflow array. */
        uint32_t olen;
        if (__builtin_expect(oc.overflow == 0u, 0)) return 0;
        memcpy(&olen, cage + oc.overflow + offsetof(ChSmallValueArrayCell, len), 4);
        if (__builtin_expect(e0->slot >= olen, 0)) return 0;
        memcpy(&sv, cage + oc.overflow + sizeof(ChSmallValueArrayCell) + (size_t)e0->slot * 4u, 4);
    } else if ((e0->kindEpoch & 0xffu) == CH_PIC_OWN_INLINE) {
        memcpy(&sv, cage + off + sizeof(ChObjectCell) + (size_t)e0->slot * 4u, 4);
    } else {
        return 0;
    }
    return ch_aot_native_fn_sv(cage, sv, outVal);
}

/* Inline fast path for 0-arg `Array.prototype.pop()` on non-empty dense arrays.
 * Mirrors Dispatch.c CH_NATIVE_FAST_ARRAY_POP with zero GC safepoints and atomic mutation. */
CH_AOT_INLINE int ch_try_array_pop_0_fast(
    uint8_t *cage,
    uint64_t callee,
    uint64_t thisVal,
    uint64_t *outRet
) {
    if (__builtin_expect(!ch_is_native_fast_kind(cage, callee, CH_NATIVE_FAST_ARRAY_POP) || !ch_is_object(thisVal), 0)) {
        return 0;
    }
    uint32_t off = ch_as_ptr(thisVal);
    if (__builtin_expect(off == 0, 0)) return 0;
    ChArrayCell ac;
    memcpy(&ac, cage + off, sizeof(ac));
    if (__builtin_expect(
            ac.header.kind != CH_CELL_ARRAY ||
            (ac.header.flags & (CH_FLAG_ARRAY_HAS_PROPS | CH_FLAG_FROZEN | CH_FLAG_NON_EXTENSIBLE)) != 0 ||
            ac.header.extra == 0 || ac.storage == 0, 0)) {
        return 0;
    }
    uint32_t idx = ac.header.extra - 1u;
    if (__builtin_expect(idx >= 2147483647u, 0)) return 0;
    uint64_t v;
    if (ac.header.aux == CH_ELEM_PACKED_DOUBLE) {
        uint32_t dlen;
        memcpy(&dlen, cage + ac.storage + offsetof(ChDoubleArrayCell, len), 4);
        if (__builtin_expect(idx >= dlen, 0)) return 0;
        double d;
        memcpy(&d, cage + ac.storage + sizeof(ChDoubleArrayCell) + (size_t)idx * 8u, 8);
        v = ch_f64_to_u64(d);
        memcpy(cage + off + offsetof(ChArrayCell, header.extra), &idx, 4);
        memcpy(cage + ac.storage + offsetof(ChDoubleArrayCell, len), &idx, 4);
    } else {
        uint32_t slen;
        memcpy(&slen, cage + ac.storage + offsetof(ChSmallValueArrayCell, len), 4);
        if (__builtin_expect(idx >= slen, 0)) return 0;
        uint32_t sv;
        memcpy(&sv, cage + ac.storage + sizeof(ChSmallValueArrayCell) + (size_t)idx * 4u, 4);
        if (__builtin_expect(sv == CH_SV_EMPTY, 0)) return 0;
        v = ch_aot_unpack_sv(cage, sv);
        memcpy(cage + off + offsetof(ChArrayCell, header.extra), &idx, 4);
        memcpy(cage + ac.storage + offsetof(ChSmallValueArrayCell, len), &idx, 4);
    }
    *outRet = v;
    return 1;
}

/* Inline fast path for `String.prototype.charCodeAt(i)` on ASCII inline/external strings. */
CH_AOT_INLINE int ch_aot_str_char_code_at_fast(
    const uint8_t *cage,
    uint64_t thisVal,
    uint64_t idxVal,
    uint64_t *outRet
) {
    if (__builtin_expect(!ch_is_string(thisVal) || !ch_is_number(idxVal), 0)) return 0;
    uint32_t off = ch_as_ptr(thisVal);
    if (__builtin_expect(off == 0, 0)) return 0;
    ChCellHeader hdr;
    memcpy(&hdr, cage + off, sizeof(hdr));
    if (__builtin_expect((hdr.flags & CH_FLAG_ASCII) == 0, 0)) return 0;
    double d = ch_u64_to_f64(idxVal);
    double t = isnan(d) ? 0.0 : trunc(d);
    if (__builtin_expect(!(t >= 0.0 && t < (double)hdr.extra), 0)) {
        *outRet = ch_f64_to_u64(NAN);
        return 1;
    }
    uint32_t idx = (uint32_t)t;
    const uint8_t *bytes;
    if (hdr.kind == CH_CELL_STRING_INLINE) {
        bytes = cage + off + sizeof(ChStringInlineCell);
    } else if (hdr.kind == CH_CELL_STRING_EXT) {
        memcpy(&bytes, cage + off + offsetof(ChStringExternalCell, ptr), sizeof(bytes));
        if (__builtin_expect(bytes == NULL, 0)) return 0;
    } else {
        return 0;
    }
    *outRet = ch_f64_to_u64_nonan((double)bytes[idx]);
    return 1;
}

/* Resolve the `<init>` closure for a forwarding constructor wrapper of the form
 * `function() { [return] this.<init>.apply(this, arguments); }` directly from the wrapper's
 * warmed PICs / megaGetCache while verifying `Function.prototype.apply` is unmodified. */
#if !defined(CH_AOT_MODULE)
static CH_NOINLINE CH_UNUSED CH_PRESERVE_MOST int ch_aot_lookup_ctor_init_wrapper_cold(
    const ChVmState *vm,
    const uint8_t *cage,
    uint32_t epoch,
    uint32_t protoOff,
    uint32_t wFnId,
    const ChFuncMeta *wfm,
    uint32_t initIc,
    uint32_t applyIc,
    uint32_t *outInitClOff,
    uint32_t *outInitFnId
) {
    if (__builtin_expect(wfm->ics == NULL || initIc >= wfm->numIcs || applyIc >= wfm->numIcs, 0)) {
        return 0;
    }
    /* 1. Verify Function.prototype.apply is still the pristine native apply builtin. */
    const ChPicEntry *ae = &wfm->ics[applyIc].entries[0];
    uint32_t fnProto = vm->functionProto;
    if (__builtin_expect(ae->kindEpoch != ((epoch << 8) | CH_PIC_CLOSURE_PROTO_INLINE) ||
                         fnProto == 0u || ae->aux != fnProto, 0)) {
        return 0;
    }
    ChObjectCell fpo;
    memcpy(&fpo, cage + fnProto, sizeof(fpo));
    if (__builtin_expect(fpo.header.kind != CH_CELL_OBJECT || fpo.header.extra != ae->shapeId, 0)) {
        return 0;
    }
    uint32_t apSv = CH_SV_EMPTY;
    if (__builtin_expect(ae->slot < fpo.header.aux, 1)) {
        memcpy(&apSv, cage + fnProto + sizeof(ChObjectCell) + (size_t)ae->slot * 4u, 4);
    } else if (fpo.overflow != 0u) {
        uint32_t oi = ae->slot - fpo.header.aux;
        uint32_t olen;
        memcpy(&olen, cage + fpo.overflow + offsetof(ChSmallValueArrayCell, len), 4);
        if (oi < olen) {
            memcpy(&apSv, cage + fpo.overflow + sizeof(ChSmallValueArrayCell) + (size_t)oi * 4u, 4);
        }
    }
    if (__builtin_expect(vm->fnApplySv == 0u || apSv != vm->fnApplySv, 0)) {
        if (__builtin_expect((apSv & CH_STAG_MASK) != CH_STAG_OBJECT || apSv == 0u, 0)) return 0;
        ChCellHeader nh;
        memcpy(&nh, cage + apSv, sizeof(nh));
        if (__builtin_expect(nh.kind != CH_CELL_NATIVE_FN ||
                             (nh.flags & CH_FLAG_JSI_HOST_FN) != 0u ||
                             nh.aux != CH_NATIVE_FAST_FN_APPLY, 0)) {
            return 0;
        }
    }

    /* 2. Look up `<init>` on the constructor's prototype object (`this` starts with shape 0). */
    ChObjectCell po;
    memcpy(&po, cage + protoOff, sizeof(po));
    if (__builtin_expect(po.header.kind != CH_CELL_OBJECT, 0)) return 0;
    uint32_t initSv = CH_SV_EMPTY;
    const ChPic4 *ipic = &wfm->ics[initIc];
    if (__builtin_expect(ipic->entries[0].shapeId == CH_PIC_MEGA_SENTINEL &&
                         (ipic->entries[0].kindEpoch >> 8) == epoch && vm->megaGetCache != NULL, 1)) {
        uint32_t gAtom = ipic->entries[0].slot;
        const ChMegaGetEntry *me = &vm->megaGetCache[CH_MEGA_GET_INDEX(0u ^ protoOff, gAtom)];
        uint32_t mek = me->kindEpoch & 0xffu;
        if (__builtin_expect(me->shapeId == 0u && me->atomId == gAtom && me->aux == protoOff &&
                             (me->kindEpoch >> 8) == epoch, 1)) {
            if (mek == CH_PIC_PROTO_METHOD && me->slot != 0u) {
                initSv = me->slot | CH_STAG_CLOSURE;
            } else if (me->holderShape == po.header.extra) {
                if (__builtin_expect(mek == CH_PIC_PROTO_INLINE && me->slot < po.header.aux, 1)) {
                    memcpy(&initSv, cage + protoOff + sizeof(ChObjectCell) + (size_t)me->slot * 4u, 4);
                } else if (mek == CH_PIC_PROTO_OVERFLOW && (me->slot >> 16) == 0u && po.overflow != 0u) {
                    uint32_t sIdx = me->slot & 0xffffu;
                    ChSmallValueArrayCell ovf;
                    memcpy(&ovf, cage + po.overflow, sizeof(ovf));
                    if (ovf.header.kind == CH_CELL_SV_ARRAY && sIdx < ovf.len) {
                        memcpy(&initSv, cage + po.overflow + sizeof(ChSmallValueArrayCell) + (size_t)sIdx * 4u, 4);
                    }
                }
            }
        }
    } else {
        for (int k = 0; k < 4; k++) {
            const ChPicEntry *e = &ipic->entries[k];
            uint32_t ek = e->kindEpoch & 0xffu;
            if (ek == CH_PIC_EMPTY || e->shapeId == CH_PIC_MEGA_SENTINEL) break;
            if (e->shapeId != 0u || e->aux != protoOff || (e->kindEpoch >> 8) != epoch) continue;
            if (ek == CH_PIC_PROTO_METHOD && e->slot != 0u) {
                initSv = e->slot | CH_STAG_CLOSURE;
                break;
            } else if (ek == CH_PIC_PROTO_INLINE && e->slot < po.header.aux) {
                memcpy(&initSv, cage + protoOff + sizeof(ChObjectCell) + (size_t)e->slot * 4u, 4);
                break;
            } else if (ek == CH_PIC_PROTO_OVERFLOW && (e->slot >> 16) == 0u && po.overflow != 0u) {
                uint32_t sIdx = e->slot & 0xffffu;
                ChSmallValueArrayCell ovf;
                memcpy(&ovf, cage + po.overflow, sizeof(ovf));
                if (ovf.header.kind == CH_CELL_SV_ARRAY && sIdx < ovf.len) {
                    memcpy(&initSv, cage + po.overflow + sizeof(ChSmallValueArrayCell) + (size_t)sIdx * 4u, 4);
                }
                break;
            }
        }
    }

    /* 3. Verify resolved init closure has plain Function.prototype and active realm. */
    if (__builtin_expect((initSv & CH_STAG_MASK) != CH_STAG_CLOSURE, 0)) return 0;
    uint32_t initClOff = initSv & ~7u;
    if (__builtin_expect(initClOff == 0u, 0)) return 0;
    ChClosureCell icl;
    memcpy(&icl, cage + initClOff, sizeof(icl));
    if (__builtin_expect(icl.header.kind != CH_CELL_CLOSURE || icl.pad != 0u ||
                         (icl.header.flags & CH_FLAG_CLASS_CTOR) != 0u ||
                         (icl.header.extra & CH_UNMAT_FN_BIT) != 0u ||
                         icl.header.extra >= vm->numFuncs, 0)) {
        return 0;
    }
    uint32_t iFnId = icl.header.extra;
    const ChFuncMeta *ifm = &vm->funcs[iFnId];
    if (__builtin_expect((ifm->pad0 & CH_FUNC_FLAG_PLAIN_FN_PROTO) == 0u ||
                         ifm->pad1 != (uint16_t)vm->padFast, 0)) {
        return 0;
    }
    if ((icl.header.flags & CH_FLAG_OLD_GEN) == 0u || (po.header.flags & CH_FLAG_OLD_GEN) == 0u) {
        ((ChVmState *)vm)->hasNurseryMethodInPIC = 1u;
    }
    uint32_t cidx = ((protoOff >> 3) ^ wFnId) & (CH_CTOR_INIT_CACHE_SIZE - 1u);
    ChCtorInitCacheEntry *ce = &((ChVmState *)vm)->ctorInitCache[cidx];
    ce->protoOff = protoOff;
    ce->wFnId = wFnId;
    ce->epoch = epoch;
    ce->initClOff = initClOff;
    ce->initFnId = iFnId;
    ce->padFast = vm->padFast;
    *outInitClOff = initClOff;
    *outInitFnId = iFnId;
    return 1;
}
#else
static inline int ch_aot_lookup_ctor_init_wrapper_cold(
    const ChVmState *vm,
    const uint8_t *cage,
    uint32_t epoch,
    uint32_t protoOff,
    uint32_t wFnId,
    const ChFuncMeta *wfm,
    uint32_t initIc,
    uint32_t applyIc,
    uint32_t *outInitClOff,
    uint32_t *outInitFnId
) {
    return vm->aotHelpers->lookupCtorInitWrapperCold(vm, cage, epoch, protoOff, wFnId, wfm, initIc, applyIc, outInitClOff, outInitFnId);
}
#endif

CH_AOT_INLINE int ch_aot_lookup_ctor_init_wrapper(
    const ChVmState *vm,
    const uint8_t *cage,
    uint32_t epoch,
    uint32_t protoOff,
    uint32_t wFnId,
    const ChFuncMeta *wfm,
    uint32_t initIc,
    uint32_t applyIc,
    uint32_t *outInitClOff,
    uint32_t *outInitFnId
) {
    uint32_t cidx = ((protoOff >> 3) ^ wFnId) & (CH_CTOR_INIT_CACHE_SIZE - 1u);
    const ChCtorInitCacheEntry *ce = &vm->ctorInitCache[cidx];
    if (__builtin_expect(ce->protoOff == protoOff && ce->wFnId == wFnId &&
                         ce->epoch == epoch && ce->padFast == vm->padFast, 1)) {
        uint32_t iclPad;
        memcpy(&iclPad, cage + ce->initClOff + offsetof(ChClosureCell, pad), 4);
        if (__builtin_expect(iclPad == 0u, 1)) {
            *outInitClOff = ce->initClOff;
            *outInitFnId = ce->initFnId;
            return 1;
        }
    }
    return ch_aot_lookup_ctor_init_wrapper_cold(vm, cage, epoch, protoOff, wFnId, wfm, initIc, applyIc, outInitClOff, outInitFnId);
}

#if !defined(CH_AOT_MODULE)
/* 1 when the number key `key`, for which ch_get_elem_fast found no element, names no property of
 * `obj` or of its prototypes: a read past the end or at a hole of an array without named properties,
 * or a read past the end of an ASCII string. The read gives undefined. The Swift slow path finds the
 * safe shapes (JSVM.numberKeysAbsent). */
// @ref LLP 0003#element-reads-without-a-property -- only shapes without number-like names are safe
static CH_UNUSED int ch_number_key_absent(const ChVmState *vm, const uint8_t *cage, uint64_t obj, uint64_t key) {
    if (!ch_is_number(key) || vm->objectProto == 0u) return 0;
    const double kd = ch_u64_to_f64(key);
    if (!(kd - kd == 0.0)) return 0;
    const uint32_t off = ch_as_ptr(obj);
    uint32_t proto, safeShape;
    if (ch_is_object(obj)) {
        if (off == 0u) return 0;
        ChArrayCell ac;
        memcpy(&ac.header, cage + off, sizeof(ac.header));
        if (ac.header.kind != CH_CELL_ARRAY || (ac.header.flags & CH_FLAG_ARRAY_HAS_PROPS) != 0) return 0;
        memcpy(&ac, cage + off, sizeof(ac));
        proto = ac.proto;
        if (proto != vm->arrayProto) return 0;
        safeShape = vm->safeArrayProtoShape;
    } else if (ch_is_string(obj)) {
        if (off == 0u) return 0;
        ChCellHeader hdr;
        memcpy(&hdr, cage + off, sizeof(hdr));
        if ((hdr.flags & CH_FLAG_ASCII) == 0 || (kd >= 0.0 && kd < (double)hdr.extra)) return 0;
        proto = vm->stringProto;
        safeShape = vm->safeStringProtoShape;
    } else {
        return 0;
    }
    if (proto == 0u || safeShape == 0u) return 0;
    ChObjectCell po, op;
    memcpy(&po, cage + proto, sizeof(po));
    memcpy(&op, cage + vm->objectProto, sizeof(op));
    return po.header.extra == safeShape && po.proto == vm->objectProto &&
           op.header.extra == vm->safeObjectProtoShape && op.proto == 0u;
}

/* Reads or writes the private field with the key `key`, or adds it (CH_SYMBOL_PRIVATE_DEFINE), and puts the
 * operation in megaGetCache or megaSetCache. These return 0 when the Swift path must run, which also throws the errors. */
int ch_private_get(const ChVmState *vm, uint64_t objVal, uint64_t key, uint64_t *outVal);
int ch_private_set(ChVmState *vm, uint64_t objVal, uint64_t key, uint64_t val);

/* The global atom of the computed key `key` when C code can find it: the atom of a symbol, or, for a
 * plain object, the atom that an ASCII string cell keeps or intAtomCache has. Else 0. */
static CH_UNUSED uint32_t ch_elem_key_atom(const ChVmState *vm, const uint8_t *cage, uint64_t obj, uint64_t key) {
    if (ch_is_cell(key)) {
        const uint32_t kOff = ch_as_ptr(key);
        if (kOff == 0u || cage[kOff] != CH_CELL_SYMBOL) return 0;
        uint32_t atom;
        memcpy(&atom, cage + kOff + offsetof(ChSymbolCell, atomId), 4);
        return atom;
    }
    if (!ch_is_object(obj)) return 0;
    const uint32_t oOff = ch_as_ptr(obj);
    if (oOff == 0u || cage[oOff] != CH_CELL_OBJECT) return 0;
    if (ch_is_string(key)) {
        const uint32_t kOff = ch_as_ptr(key);
        if (kOff == 0u) return 0;
        ChStringInlineCell sc;
        memcpy(&sc, cage + kOff, sizeof(sc));
        return (sc.header.kind == CH_CELL_STRING_INLINE && (sc.header.flags & CH_FLAG_ASCII) != 0u && sc.header.extra > 0u)
            ? sc.pad : 0u;
    }
    if (!ch_is_number(key) || vm->intAtomCache == NULL) return 0;
    const double kd = ch_u64_to_f64(key);
    if (!(kd >= -2147483648.0 && kd <= 2147483647.0)) return 0;
    const int32_t i = (int32_t)kd;
    if ((double)i != kd) return 0;
    const ChIntAtomEntry *e = &vm->intAtomCache[(uint32_t)i & (CH_INT_ATOM_CACHE_SIZE - 1u)];
    return e->key == i ? e->atom : 0u;
}

/* 1 when `objVal` is a typed array and `keyVal` an array index, and the buffer cannot change its length. */
static inline __attribute__((always_inline)) int ch_aot_fixed_typed_array_index(const uint8_t *cage, uint64_t objVal, uint64_t keyVal, uint32_t *outIdx) {
    const uint32_t off = ch_as_ptr(objVal);
    if (!ch_is_object(objVal) || !ch_is_number(keyVal) || off == 0u || cage[off] != CH_CELL_TYPED_ARRAY) return 0;
    const double kd = ch_u64_to_f64(keyVal);
    if (!(kd >= 0.0 && kd < 2147483647.0)) return 0;
    *outIdx = (uint32_t)kd;
    if ((double)*outIdx != kd) return 0;
    uint32_t buffer;
    memcpy(&buffer, cage + off + offsetof(ChTypedArrayCell, buffer), 4);
    return buffer != 0u && (cage[buffer + offsetof(ChCellHeader, flags)] & (CH_FLAG_DETACHED | CH_FLAG_AB_RESIZABLE)) == 0;
}

/* Writes the own data property `atom` of the plain object `obj`, which ch_mega_get_fast just found, to
 * byValGet under the text of `key`. Each new picEpoch empties both caches. Without this entry, a hit in
 * megaGetCache hides the slow path that fills byValGet (JSVM.recordByValGet), and compiled code, which
 * looks only in byValGet before its cold path, would stay slow until the end of the program. */
// @ref LLP 0003#pic-invalidation-and-epochs -- a hit in the second cache must fill the first one
static CH_UNUSED void ch_byval_fill_from_mega(const ChVmState *vm, const uint8_t *cage, uint64_t obj, uint64_t key, uint32_t atom) {
    if (vm->byValGet == NULL || !ch_is_string(key) || !ch_is_object(obj)) return;
    ChCellHeader hdr;
    memcpy(&hdr, cage + ch_as_ptr(obj), sizeof(hdr));
    if (hdr.kind != CH_CELL_OBJECT || (hdr.flags & CH_FLAG_ARGUMENTS) != 0) return;
    const ChMegaGetEntry *e = &vm->megaGetCache[CH_MEGA_GET_INDEX(hdr.extra, atom)];
    const uint32_t kind = e->kindEpoch & 0xffu;
    if (e->shapeId != hdr.extra || e->atomId != atom || (e->kindEpoch >> 8) != vm->picEpoch ||
        (kind != CH_PIC_OWN_INLINE && kind != CH_PIC_OWN_OVERFLOW)) {
        return;
    }
    ChByValEntry n = { 0, 0, 0, 0, hdr.extra, 0, e->slot, e->kindEpoch, 0, 0 };
    uint32_t idx;
    if (!ch_byval_pack_key(cage, key, &n.keyLo, &n.keyHi, &n.keyHi2, &n.keyHi3, &n.keyLen, &idx, hdr.extra)) return;
    ch_byval_store(vm->byValGet, idx, &n);
}

/* The other cases of ch_aot_get_elem_cold. */
static CH_NOINLINE CH_UNUSED CH_PRESERVE_MOST int ch_aot_get_elem_general(
    const ChVmState *vm,
    const uint8_t *cage,
    uint64_t objVal,
    uint64_t keyVal,
    uint64_t *outVal
) {
    if (ch_get_elem_fast(vm, cage, objVal, keyVal, outVal)) {
        return 1;
    }
    if (ch_number_key_absent(vm, cage, objVal, keyVal)) {
        *outVal = CH_ETAG_UNDEFINED;
        return 1;
    }
    const uint32_t atom = ch_elem_key_atom(vm, cage, objVal, keyVal);
    if (atom != 0u) {
        if (ch_mega_get_fast(vm, cage, objVal, atom, outVal, NULL) == 1) {
            ch_byval_fill_from_mega(vm, cage, objVal, keyVal, atom);
            return 1;
        }
        if (ch_private_key_bits(cage, keyVal) != 0u) return ch_private_get(vm, objVal, keyVal, outVal);
        if (ch_absent_cache_hit(vm, cage, objVal, atom)) {
            *outVal = CH_ETAG_UNDEFINED;
            return 1;
        }
    }
    return 0;
}
/* The inline code does not read typed arrays and strings, so most calls are for these. Their reads need no
 * stack frame, because all other cases are a tail call of a separate function. */
static CH_NOINLINE CH_UNUSED CH_PRESERVE_MOST int ch_aot_get_elem_cold(
    const ChVmState *vm,
    const uint8_t *cage,
    uint64_t objVal,
    uint64_t keyVal,
    uint64_t *outVal
) {
    uint32_t idx;
    if (ch_aot_fixed_typed_array_index(cage, objVal, keyVal, &idx)) {
        if (ch_get_typed_array_elem_idx(cage, ch_as_ptr(objVal), idx, outVal)) return 1;
    } else if (ch_ascii_string_index(vm, objVal, keyVal, outVal)) {
        return 1;
    }
    return ch_aot_get_elem_general(vm, cage, objVal, keyVal, outVal);
}
#else
static inline int ch_aot_get_elem_cold(
    const ChVmState *vm,
    const uint8_t *cage,
    uint64_t objVal,
    uint64_t keyVal,
    uint64_t *outVal
) {
    return vm->aotHelpers->getElemCold(vm, cage, objVal, keyVal, outVal);
}
#endif

CH_AOT_INLINE int ch_aot_array_index(double kd, uint32_t *outIdx) {
#if defined(__aarch64__) || defined(_M_ARM64)
    uint64_t i = vcvtd_u64_f64(kd);
    if (__builtin_expect((double)i != kd || i >= 2147483647u, 0)) return 0;
    *outIdx = (uint32_t)i;
    return 1;
#else
    if (!(kd >= 0.0 && kd < 2147483647.0)) return 0;
    uint32_t i = (uint32_t)kd;
    if ((double)i != kd) return 0;
    *outIdx = i;
    return 1;
#endif
}

/* Exact non-negative-zero integer guard for ArrayLoopOpt preheaders.
 * On ARM64 with JCVT, FJCVTZS validates exact non-(-0.0) int32 values in a single instruction
 * and falls back to the full 44-bit / 53-bit range check only outside int32. */
CH_HOT_INLINE int ch_aot_try_exact_i44(uint64_t raw, int64_t *out) {
    double d = ch_u64_to_f64(raw);
#if defined(__aarch64__) && defined(__ARM_FEATURE_JCVT)
    int32_t i32;
    uint32_t eq;
    __asm__("fjcvtzs %w0, %d2\n\tcset %w1, eq" : "=r"(i32), "=r"(eq) : "w"(d) : "cc");
    if (__builtin_expect(eq != 0u, 1)) {
        *out = (int64_t)i32;
        return 1;
    }
#endif
    if (__builtin_expect(!(d >= -8796093022208.0 && d <= 8796093022207.0 && raw != UINT64_C(0x8000000000000000)), 0)) {
        return 0;
    }
    int64_t iv = (int64_t)d;
    if (__builtin_expect((double)iv != d, 0)) return 0;
    *out = iv;
    return 1;
}

CH_HOT_INLINE int ch_aot_try_exact_safe53(uint64_t raw, int64_t *out) {
    double d = ch_u64_to_f64(raw);
#if defined(__aarch64__) && defined(__ARM_FEATURE_JCVT)
    int32_t i32;
    uint32_t eq;
    __asm__("fjcvtzs %w0, %d2\n\tcset %w1, eq" : "=r"(i32), "=r"(eq) : "w"(d) : "cc");
    if (__builtin_expect(eq != 0u, 1)) {
        *out = (int64_t)i32;
        return 1;
    }
#endif
    if (__builtin_expect(!(d >= -4503599627370495.0 && d <= 4503599627370494.0 && raw != UINT64_C(0x8000000000000000)), 0)) {
        return 0;
    }
    int64_t iv = (int64_t)d;
    if (__builtin_expect((double)iv != d, 0)) return 0;
    *out = iv;
    return 1;
}

CH_HOT_INLINE int ch_aot_try_exact_elem_i52(double d, int64_t *out) {
#if defined(__aarch64__) && defined(__ARM_FEATURE_JCVT)
    int32_t i32;
    uint32_t eq;
    __asm__("fjcvtzs %w0, %d2\n\tcset %w1, eq" : "=r"(i32), "=r"(eq) : "w"(d) : "cc");
    if (__builtin_expect(eq != 0u, 1)) {
        *out = (int64_t)i32;
        return 1;
    }
#endif
    uint64_t vb;
    memcpy(&vb, &d, 8u);
    if (__builtin_expect(!(d >= -4503599627370496.0 && d <= 4503599627370495.0 && vb != UINT64_C(0x8000000000000000)), 0)) {
        return 0;
    }
    int64_t iv = (int64_t)d;
    if (__builtin_expect((double)iv != d, 0)) return 0;
    *out = iv;
    return 1;
}

CH_HOT_INLINE int ch_aot_try_pack_smi_d(double d, uint32_t *outSv) {
#if defined(__aarch64__) && defined(__ARM_FEATURE_JCVT)
    int32_t i32;
    uint32_t eq;
    __asm__("fjcvtzs %w0, %d2\n\tcset %w1, eq" : "=r"(i32), "=r"(eq) : "w"(d) : "cc");
    if (__builtin_expect(eq == 0u || ((uint32_t)i32 + 268435456u) >= 536870912u, 0)) {
        return 0;
    }
    *outSv = ((uint32_t)i32 << 3) | CH_STAG_SMI;
    return 1;
#else
    uint64_t wb;
    memcpy(&wb, &d, 8u);
    if (__builtin_expect(!(d >= -268435456.0 && d <= 268435455.0 && wb != UINT64_C(0x8000000000000000)), 0)) {
        return 0;
    }
    int32_t wi = (int32_t)d;
    if (__builtin_expect((double)wi != d, 0)) return 0;
    *outSv = ((uint32_t)wi << 3) | CH_STAG_SMI;
    return 1;
#endif
}

/* Element `idx` of a typed array when the buffer has a fixed length and has the element, else CH_ETAG_EMPTY (then the
 * general path does the read). The inline element read calls this function directly, and the result needs no memory. */
static CH_NOINLINE CH_UNUSED CH_PRESERVE_MOST uint64_t ch_aot_typed_elem(const uint8_t *cage, uint32_t off, uint32_t idx) {
    ChTypedArrayCell ta;
    ChArrayBufferCell ab;
    memcpy(&ta, cage + off, sizeof(ta));
    if (__builtin_expect(ta.buffer == 0u || idx >= ta.header.extra, 0)) return CH_ETAG_EMPTY;
    memcpy(&ab, cage + ta.buffer, sizeof(ab));
    if (__builtin_expect((ab.header.flags & (CH_FLAG_DETACHED | CH_FLAG_AB_RESIZABLE)) != 0u || ab.data == NULL, 0)) return CH_ETAG_EMPTY;
    uint64_t v;
    return ch_typed_array_load(ta.header.aux, ab.data + ta.byteOffset, idx, &v) ? v : CH_ETAG_EMPTY;
}

/* Writes the number `val` to element `idx` of such a typed array. Returns 0 when the general path must do it. */
static CH_NOINLINE CH_UNUSED CH_PRESERVE_MOST int ch_aot_set_typed_elem(const uint8_t *cage, uint32_t off, uint32_t idx, uint64_t val) {
    ChTypedArrayCell ta;
    ChArrayBufferCell ab;
    memcpy(&ta, cage + off, sizeof(ta));
    if (__builtin_expect(ta.buffer == 0u || idx >= ta.header.extra || !ch_is_number(val), 0)) return 0;
    memcpy(&ab, cage + ta.buffer, sizeof(ab));
    if (__builtin_expect((ab.header.flags & (CH_FLAG_DETACHED | CH_FLAG_AB_RESIZABLE)) != 0u || (ab.header.aux & CH_AB_AUX_IMMUTABLE) != 0u ||
                         ab.data == NULL, 0)) return 0;
    return ch_typed_array_store(ta.header.aux, ab.data + ta.byteOffset, idx, ch_u64_to_f64(val));
}

CH_AOT_INLINE int ch_aot_get_elem(
    const ChVmState *vm,
    const uint8_t *cage,
    uint64_t objVal,
    uint64_t keyVal,
    uint64_t *outVal
) {
    if (__builtin_expect(ch_is_object(objVal), 1)) {
        uint32_t off = ch_as_ptr(objVal);
        if (__builtin_expect(off != 0, 1)) {
            if (__builtin_expect(ch_is_number(keyVal), 1)) {
                uint32_t idx;
                if (__builtin_expect(ch_aot_array_index(ch_u64_to_f64(keyVal), &idx), 1)) {
                    ChArrayCell ac;
                    memcpy(&ac, cage + off, sizeof(ac));
                    if (__builtin_expect(ac.header.kind == CH_CELL_ARRAY && idx < ac.header.extra && ac.storage != 0, 1)) {
                        if (__builtin_expect(ac.header.aux == CH_ELEM_PACKED_SV, 1)) {
                            uint32_t slen;
                            memcpy(&slen, cage + ac.storage + offsetof(ChSmallValueArrayCell, len), 4);
                            if (__builtin_expect(idx < slen, 1)) {
                                uint32_t sv;
                                memcpy(&sv, cage + ac.storage + sizeof(ChSmallValueArrayCell) + (size_t)idx * 4u, 4);
                                if (__builtin_expect(sv != CH_SV_EMPTY, 1)) {
                                    *outVal = ch_aot_unpack_sv(cage, sv);
                                    return 1;
                                }
                            }
                        } else if (ac.header.aux == CH_ELEM_PACKED_DOUBLE) {
                            uint32_t dlen;
                            memcpy(&dlen, cage + ac.storage + offsetof(ChDoubleArrayCell, len), 4);
                            if (__builtin_expect(idx < dlen, 1)) {
                                double d;
                                memcpy(&d, cage + ac.storage + sizeof(ChDoubleArrayCell) + (size_t)idx * 8u, 8);
                                *outVal = ch_f64_to_u64(d);
                                return 1;
                            }
                        }
                    } else if (ac.header.kind == CH_CELL_TYPED_ARRAY) {
                        const uint64_t v = ch_aot_typed_elem(cage, off, idx);
                        if (__builtin_expect(v != CH_ETAG_EMPTY, 1)) {
                            *outVal = v;
                            return 1;
                        }
                    }
                }
#if !defined(CH_AOT_SIZE_MODE)
            } else if (ch_is_string(keyVal) && vm->byValGet != NULL) {
                ChCellHeader hdr;
                memcpy(&hdr, cage + off, sizeof(hdr));
                if (__builtin_expect(hdr.kind == CH_CELL_OBJECT && !(hdr.flags & CH_FLAG_ARGUMENTS), 1)) {
                    uint32_t shapeId = hdr.extra;
                    uint64_t lo, hi, hi2, hi3; uint32_t len, cIdx;
                    if (__builtin_expect(ch_byval_pack_key(cage, keyVal, &lo, &hi, &hi2, &hi3, &len, &cIdx, shapeId), 1)) {
                        const ChByValEntry *e = ch_byval_find(vm->byValGet, cIdx, shapeId, lo, hi, hi2, hi3, len, vm->picEpoch);
                        if (__builtin_expect(e != NULL, 1)) {
                            uint32_t kind = e->kindEpoch & 0xffu;
                            if (__builtin_expect(kind == CH_PIC_OWN_INLINE, 1)) {
                                uint32_t sv;
                                memcpy(&sv, cage + off + sizeof(ChObjectCell) + (size_t)e->slot * 4u, 4);
                                *outVal = ch_aot_unpack_sv(cage, sv);
                                return 1;
                            } else if (kind == CH_PIC_OWN_OVERFLOW) {
                                uint32_t ovfOff;
                                memcpy(&ovfOff, cage + off + offsetof(ChObjectCell, overflow), 4);
                                if (__builtin_expect(ovfOff != 0, 1)) {
                                    uint32_t sv;
                                    memcpy(&sv, cage + ovfOff + sizeof(ChSmallValueArrayCell) + (size_t)e->slot * 4u, 4);
                                    *outVal = ch_aot_unpack_sv(cage, sv);
                                    return 1;
                                }
                            } else if (kind == CH_PIC_PROTO_ABSENT) {
                                uint32_t objProto;
                                memcpy(&objProto, cage + off + offsetof(ChObjectCell, proto), 4);
                                if (__builtin_expect(objProto == e->aux, 1)) {
                                    if (objProto == 0) {
                                        *outVal = CH_ETAG_UNDEFINED;
                                        return 1;
                                    }
                                    ChObjectCell po;
                                    memcpy(&po, cage + objProto, sizeof(po));
                                    if (__builtin_expect(po.header.kind == CH_CELL_OBJECT && po.header.extra == e->pad && po.proto == 0, 1)) {
                                        *outVal = CH_ETAG_UNDEFINED;
                                        return 1;
                                    }
                                }
                            }
                        }
                    }
                }
#endif
            }
        }
    }
    {
        uint64_t cv = CH_ETAG_UNDEFINED;
        int r = ch_aot_get_elem_cold(vm, cage, objVal, keyVal, &cv);
        *outVal = cv;
        return r;
    }
}

/* Compact array-indexed GET_ELEM (skips inlined string-keyed byValGet; still falls back to
 * ch_aot_get_elem_cold for strings, TypedArrays, and prototypes). Used by FastLeaf and known-numeric indices. */
CH_AOT_INLINE int ch_aot_get_elem_idx(
    const ChVmState *vm,
    const uint8_t *cage,
    uint64_t objVal,
    uint64_t keyVal,
    uint64_t *outVal
) {
    if (__builtin_expect(ch_is_object(objVal) && ch_is_number(keyVal), 1)) {
        uint32_t off = ch_as_ptr(objVal);
        uint32_t idx;
        if (__builtin_expect(off != 0 && ch_aot_array_index(ch_u64_to_f64(keyVal), &idx), 1)) {
            ChArrayCell ac;
            memcpy(&ac, cage + off, sizeof(ac));
            if (__builtin_expect(ac.header.kind == CH_CELL_ARRAY && idx < ac.header.extra && ac.storage != 0, 1)) {
                if (__builtin_expect(ac.header.aux == CH_ELEM_PACKED_SV, 1)) {
                    uint32_t slen;
                    memcpy(&slen, cage + ac.storage + offsetof(ChSmallValueArrayCell, len), 4);
                    if (__builtin_expect(idx < slen, 1)) {
                        uint32_t sv;
                        memcpy(&sv, cage + ac.storage + sizeof(ChSmallValueArrayCell) + (size_t)idx * 4u, 4);
                        if (__builtin_expect(sv != CH_SV_EMPTY, 1)) {
                            *outVal = ch_aot_unpack_sv(cage, sv);
                            return 1;
                        }
                    }
                } else if (ac.header.aux == CH_ELEM_PACKED_DOUBLE) {
                    uint32_t dlen;
                    memcpy(&dlen, cage + ac.storage + offsetof(ChDoubleArrayCell, len), 4);
                    if (__builtin_expect(idx < dlen, 1)) {
                        double d;
                        memcpy(&d, cage + ac.storage + sizeof(ChDoubleArrayCell) + (size_t)idx * 8u, 8);
                        *outVal = ch_f64_to_u64(d);
                        return 1;
                    }
                }
            } else if (ac.header.kind == CH_CELL_TYPED_ARRAY) {
                const uint64_t v = ch_aot_typed_elem(cage, off, idx);
                if (__builtin_expect(v != CH_ETAG_EMPTY, 1)) {
                    *outVal = v;
                    return 1;
                }
            }
        }
    }
    {
        uint64_t cv = CH_ETAG_UNDEFINED;
        int r = ch_aot_get_elem_cold(vm, cage, objVal, keyVal, &cv);
        *outVal = cv;
        return r;
    }
}

/* -------------------------------------------------------------------------
 * Call-Free Speculative FastLeaf Helpers (LLP 0004)
 *
 * Used strictly inside speculative FastLeaf / CtorLeaf helpers that bail out
 * (return 0) cleanly to the full AOT function on any cold miss. Having zero
 * external calls eliminates caller-save spills, preserves Clang GVN/CSE across
 * inlined leaf chains, and avoids jump-table code bloat in hot callers.
 * ------------------------------------------------------------------------- */

CH_AOT_INLINE int ch_aot_leaf_unpack_sv(const uint8_t *cage, uint32_t sv, uint64_t *outVal) {
    uint32_t tag = sv & CH_STAG_MASK;
    if (__builtin_expect(tag == CH_STAG_OBJECT, 1)) {
        *outVal = CH_PTAG_OBJECT | (uint64_t)sv;
        return 1;
    }
    if (__builtin_expect(tag == CH_STAG_SMI, 1)) {
        *outVal = ch_f64_to_u64_nonan((double)(((int32_t)sv) >> 3));
        return 1;
    }
    if (__builtin_expect(tag == CH_STAG_BOXED_DOUBLE, 1)) {
        uint64_t bits;
        memcpy(&bits, cage + (sv & ~7u) + 8u, sizeof(bits));
        *outVal = bits;
        return 1;
    }
    if (__builtin_expect(tag == CH_STAG_IMMEDIATE, 1)) {
        uint64_t isTrue = (uint64_t)(sv == CH_SV_TRUE);
        *outVal = CH_ETAG_EMPTY + (((uint64_t)(sv >> 3) - isTrue) << 47) + isTrue;
        return 1;
    }
    if (__builtin_expect(tag == CH_STAG_STRING, 1)) {
        *outVal = CH_PTAG_STRING | (uint64_t)(sv & ~7u);
        return 1;
    }
    if (__builtin_expect(tag == CH_STAG_CLOSURE, 1)) {
        *outVal = CH_PTAG_CLOSURE | (uint64_t)(sv & ~7u);
        return 1;
    }
    return 0;
}

CH_AOT_INLINE int ch_aot_leaf_pack_sv_noalloc(uint64_t v, uint32_t *outSv) {
    if (__builtin_expect(v < CH_FIRST_TAG_BITS, 1)) {
        return ch_aot_pack_smi_fast(v, outSv);
    }
    if ((v & CH_PTAG_MASK) == CH_PTAG_OBJECT) { *outSv = ((uint32_t)v) | CH_STAG_OBJECT; return 1; }
    if (v == CH_ETAG_NULL) { *outSv = CH_SV_NULL; return 1; }
    if ((v & CH_PTAG_MASK) == CH_PTAG_STRING) { *outSv = ((uint32_t)v) | CH_STAG_STRING; return 1; }
    if (v == CH_ETAG_UNDEFINED) { *outSv = CH_SV_UNDEFINED; return 1; }
    if (v == CH_ETAG_FALSE) { *outSv = CH_SV_FALSE; return 1; }
    if (v == CH_ETAG_TRUE) { *outSv = CH_SV_TRUE; return 1; }
    if ((v & CH_PTAG_MASK) == CH_PTAG_CLOSURE) { *outSv = ((uint32_t)v) | CH_STAG_CLOSURE; return 1; }
    return 0;
}

CH_AOT_INLINE int ch_aot_leaf_pack_sv_fresh(ChVmState *vm, uint8_t *cage, uint64_t v, uint32_t *outSv) {
    if (__builtin_expect(v < CH_FIRST_TAG_BITS, 1)) {
        if (ch_aot_pack_smi_fast(v, outSv)) return 1;
        uint32_t off = vm->nurseryPtr;
        uint32_t next = off + 16u;
        if (__builtin_expect(next <= vm->nurseryEnd && next >= off, 1)) {
            vm->nurseryPtr = next;
            ChCellHeader bhdr = { CH_CELL_BOXED_DOUBLE, (uint8_t)(CH_FLAG_BOXED_OWNED | vm->allocFlags), 0, 0 };
            memcpy(cage + off, &bhdr, sizeof(bhdr));
            memcpy(cage + off + 8u, &v, sizeof(v));
            *outSv = off | CH_STAG_BOXED_DOUBLE;
            return 1;
        }
        return 0;
    }
    return ch_aot_leaf_pack_sv_noalloc(v, outSv);
}

CH_AOT_INLINE int ch_aot_leaf_get_global(
    const uint8_t *cage,
    uint32_t epoch,
    uint32_t globalOff,
    uint32_t globalLexOff,
    const ChPic4 *ic,
    uint64_t *outVal
) {
    const ChPicEntry *e0 = &ic->entries[0];
    uint32_t ke = e0->kindEpoch;
    uint32_t sv;
    if (__builtin_expect(ke == ((epoch << 8) | CH_PIC_OWN_OVERFLOW), 1)) {
        ChObjectCell obj;
        memcpy(&obj, cage + globalOff, sizeof(obj));
        if (__builtin_expect(e0->shapeId == obj.header.extra && obj.overflow != 0u, 1)) {
            memcpy(&sv, cage + obj.overflow + sizeof(ChSmallValueArrayCell) + (size_t)e0->slot * 4u, 4);
            goto unpack_lg;
        }
        return 0;
    }
    if (ke == ((epoch << 8) | CH_PIC_GLOBAL_LEX_OVERFLOW) && globalLexOff != 0u) {
        ChObjectCell obj;
        memcpy(&obj, cage + globalLexOff, sizeof(obj));
        if (__builtin_expect(e0->shapeId == obj.header.extra && obj.overflow != 0u, 1)) {
            memcpy(&sv, cage + obj.overflow + sizeof(ChSmallValueArrayCell) + (size_t)e0->slot * 4u, 4);
            if (__builtin_expect(sv != CH_SV_EMPTY, 1)) goto unpack_lg;
        }
        return 0;
    }
    if (ke == ((epoch << 8) | CH_PIC_GLOBAL_LEX_INLINE) && globalLexOff != 0u) {
        uint32_t shapeId;
        memcpy(&shapeId, cage + globalLexOff + offsetof(ChCellHeader, extra), 4);
        if (__builtin_expect(e0->shapeId == shapeId, 1)) {
            memcpy(&sv, cage + globalLexOff + sizeof(ChObjectCell) + (size_t)e0->slot * 4u, 4);
            if (__builtin_expect(sv != CH_SV_EMPTY, 1)) goto unpack_lg;
        }
        return 0;
    }
    if (ke == ((epoch << 8) | CH_PIC_OWN_INLINE)) {
        uint32_t shapeId;
        memcpy(&shapeId, cage + globalOff + offsetof(ChCellHeader, extra), 4);
        if (__builtin_expect(e0->shapeId == shapeId, 1)) {
            memcpy(&sv, cage + globalOff + sizeof(ChObjectCell) + (size_t)e0->slot * 4u, 4);
            goto unpack_lg;
        }
    }
    return 0;
unpack_lg:
    return ch_aot_leaf_unpack_sv(cage, sv, outVal);
}

#if !defined(CH_AOT_MODULE)
extern CH_PRESERVE_MOST_HIDDEN uint64_t ch_aot_leaf_get_prop_known_obj_cold(
    const ChVmState *vm, const uint8_t *cage, uint32_t epoch,
    uint32_t off, uint32_t sh, const ChPic4 *ic);
extern CH_PRESERVE_MOST_HIDDEN uint64_t ch_aot_leaf_get_method_cold(
    const ChVmState *vm, const uint8_t *cage, uint32_t epoch,
    uint64_t objVal, const ChPic4 *ic);
#else
static inline uint64_t ch_aot_leaf_get_prop_known_obj_cold(
    const ChVmState *vm, const uint8_t *cage, uint32_t epoch,
    uint32_t off, uint32_t sh, const ChPic4 *ic
) {
    return vm->aotHelpers->leafGetPropCold(vm, cage, epoch, off, sh, ic);
}
static inline uint64_t ch_aot_leaf_get_method_cold(
    const ChVmState *vm, const uint8_t *cage, uint32_t epoch,
    uint64_t objVal, const ChPic4 *ic
) {
    return vm->aotHelpers->leafGetMethodCold(vm, cage, epoch, objVal, ic);
}
#endif

CH_AOT_INLINE int ch_aot_leaf_get_prop_known_obj(
    const ChVmState *vm,
    const uint8_t *cage,
    uint32_t epoch,
    uint32_t off,
    uint32_t sh,
    const ChPic4 *ic,
    uint64_t *outVal
) {
    const uint32_t ownKE = (epoch << 8) | CH_PIC_OWN_INLINE;
    const ChPicEntry *e0 = &ic->entries[0];
    if (__builtin_expect(e0->shapeId == sh && e0->kindEpoch == ownKE, 1)) {
        uint32_t sv;
        memcpy(&sv, cage + off + sizeof(ChObjectCell) + (size_t)e0->slot * 4u, 4);
        return ch_aot_leaf_unpack_sv(cage, sv, outVal);
    }
    if (e0->shapeId == CH_PIC_MEGA_SENTINEL) {
        const uint32_t gAtom = e0->slot;
        const ChMegaGetEntry *me = &vm->megaGetCache[CH_MEGA_GET_INDEX(sh, gAtom)];
        if (__builtin_expect(me->shapeId == sh && me->atomId == gAtom && me->kindEpoch == ownKE, 1)) {
            uint32_t sv;
            memcpy(&sv, cage + off + sizeof(ChObjectCell) + (size_t)me->slot * 4u, 4);
            return ch_aot_leaf_unpack_sv(cage, sv, outVal);
        }
    }
    const ChPicEntry *e1 = &ic->entries[1];
    if (__builtin_expect(e1->shapeId == sh && e1->kindEpoch == ownKE, 1)) {
        uint32_t sv;
        memcpy(&sv, cage + off + sizeof(ChObjectCell) + (size_t)e1->slot * 4u, 4);
        return ch_aot_leaf_unpack_sv(cage, sv, outVal);
    }
    uint64_t v = ch_aot_leaf_get_prop_known_obj_cold(vm, cage, epoch, off, sh, ic);
    if (__builtin_expect(v == CH_ETAG_EMPTY, 0)) return 0;
    *outVal = v;
    return 1;
}

CH_AOT_INLINE int ch_aot_leaf_get_prop_capture_obj(
    const ChVmState *vm,
    const uint8_t *cage,
    uint32_t epoch,
    uint64_t objVal,
    const ChPic4 *ic,
    uint64_t *outVal,
    uint32_t *outOff,
    uint32_t *outSh
) {
    if (__builtin_expect(ch_is_object(objVal), 1)) {
        uint32_t off = ch_as_ptr(objVal);
        if (__builtin_expect(off != 0u, 1)) {
            ChCellHeader hdr;
            memcpy(&hdr, cage + off, sizeof(hdr));
            if (__builtin_expect(hdr.kind == CH_CELL_OBJECT && (hdr.flags & CH_FLAG_ARGUMENTS) == 0u, 1)) {
                uint32_t sh = hdr.extra;
                if (__builtin_expect(ch_aot_leaf_get_prop_known_obj(vm, cage, epoch, off, sh, ic, outVal), 1)) {
                    *outOff = off;
                    *outSh = sh;
                    return 1;
                }
            }
        }
    }
    return 0;
}

CH_AOT_INLINE int ch_aot_leaf_get_prop(
    const ChVmState *vm,
    const uint8_t *cage,
    uint32_t epoch,
    uint64_t objVal,
    const ChPic4 *ic,
    uint64_t *outVal
) {
    if (__builtin_expect(ch_is_object(objVal), 1)) {
        uint32_t off = ch_as_ptr(objVal);
        if (__builtin_expect(off != 0u, 1)) {
            ChCellHeader hdr;
            memcpy(&hdr, cage + off, sizeof(hdr));
            if (__builtin_expect(hdr.kind == CH_CELL_OBJECT && (hdr.flags & CH_FLAG_ARGUMENTS) == 0u, 1)) {
                return ch_aot_leaf_get_prop_known_obj(vm, cage, epoch, off, hdr.extra, ic, outVal);
            }
        }
    } else if (ch_is_closure(objVal)) {
        uint32_t off = ch_as_ptr(objVal);
        const ChPicEntry *e0 = &ic->entries[0];
        if (__builtin_expect(off != 0u && e0->kindEpoch == ((epoch << 8) | CH_PIC_FN_OWN_INLINE), 1)) {
            uint32_t holder;
            memcpy(&holder, cage + off + offsetof(ChClosureCell, pad), 4);
            if (__builtin_expect(holder != 0u, 1)) {
                ChObjectCell ho;
                memcpy(&ho, cage + holder, sizeof(ho));
                if (__builtin_expect(ho.header.kind == CH_CELL_OBJECT && ho.header.extra == e0->shapeId, 1)) {
                    uint32_t slot = e0->slot;
                    uint32_t sv;
                    if (slot < ho.header.aux) {
                        memcpy(&sv, cage + holder + sizeof(ChObjectCell) + (size_t)slot * 4u, 4);
                    } else if (__builtin_expect(ho.overflow != 0u, 1)) {
                        uint32_t oi = slot - ho.header.aux;
                        uint32_t olen;
                        memcpy(&olen, cage + ho.overflow + offsetof(ChSmallValueArrayCell, len), 4);
                        if (__builtin_expect(oi >= olen, 0)) return 0;
                        memcpy(&sv, cage + ho.overflow + sizeof(ChSmallValueArrayCell) + (size_t)oi * 4u, 4);
                    } else {
                        return 0;
                    }
                    if (__builtin_expect(sv != CH_SV_EMPTY, 1)) {
                        if ((sv & CH_STAG_MASK) == CH_STAG_OBJECT && (sv & ~7u) != 0u) {
                            ChCellHeader vh;
                            memcpy(&vh, cage + (sv & ~7u), sizeof(vh));
                            if (vh.kind == CH_CELL_ACCESSOR) return 0;
                        }
                        return ch_aot_leaf_unpack_sv(cage, sv, outVal);
                    }
                }
            }
        }
    }
    return 0;
}

CH_AOT_INLINE int ch_aot_leaf_get_method(
    const ChVmState *vm,
    const uint8_t *cage,
    uint32_t epoch,
    uint64_t objVal,
    const ChPic4 *ic,
    uint64_t *outVal
) {
    if (__builtin_expect(ch_is_object(objVal), 1)) {
        const uint32_t off = ch_as_ptr(objVal);
        if (__builtin_expect(off != 0u, 1)) {
            ChObjectCell oc;
            memcpy(&oc, cage + off, sizeof(oc));
            if (__builtin_expect(oc.header.kind == CH_CELL_OBJECT, 1)) {
                const uint64_t wantKey = (uint64_t)oc.header.extra | ((uint64_t)oc.proto << 32);
                const uint32_t pmKE = (epoch << 8) | CH_PIC_PROTO_METHOD;
                const ChPicEntry *e0 = &ic->entries[0];
                uint64_t ek;
                memcpy(&ek, e0, 8);
                if (__builtin_expect(ek == wantKey && e0->kindEpoch == pmKE, 1)) {
                    *outVal = CH_PTAG_CLOSURE | (uint64_t)e0->slot;
                    return 1;
                }
                const ChPicEntry *e1 = &ic->entries[1];
                memcpy(&ek, e1, 8);
                if (__builtin_expect(ek == wantKey && e1->kindEpoch == pmKE, 1)) {
                    *outVal = CH_PTAG_CLOSURE | (uint64_t)e1->slot;
                    return 1;
                }
            }
        }
    }
    uint64_t v = ch_aot_leaf_get_method_cold(vm, cage, epoch, objVal, ic);
    if (__builtin_expect(v == CH_ETAG_EMPTY, 0)) return 0;
    *outVal = v;
    return 1;
}

CH_AOT_INLINE int ch_aot_leaf_get_elem_idx(
    const uint8_t *cage,
    uint64_t objVal,
    uint64_t keyVal,
    uint64_t *outVal
) {
    if (__builtin_expect(!ch_is_object(objVal) || !ch_is_number(keyVal), 0)) return 0;
    uint32_t off = ch_as_ptr(objVal);
    uint32_t idx;
    if (__builtin_expect(off == 0u || !ch_aot_array_index(ch_u64_to_f64(keyVal), &idx), 0)) return 0;
    ChArrayCell ac;
    memcpy(&ac, cage + off, sizeof(ac));
    if (__builtin_expect(ac.header.kind != CH_CELL_ARRAY || idx >= ac.header.extra || ac.storage == 0u, 0)) {
        return 0;
    }
    if (__builtin_expect(ac.header.aux == CH_ELEM_PACKED_SV, 1)) {
        uint32_t slen;
        memcpy(&slen, cage + ac.storage + offsetof(ChSmallValueArrayCell, len), 4);
        if (__builtin_expect(idx < slen, 1)) {
            uint32_t sv;
            memcpy(&sv, cage + ac.storage + sizeof(ChSmallValueArrayCell) + (size_t)idx * 4u, 4);
            if (__builtin_expect(sv != CH_SV_EMPTY, 1)) {
                return ch_aot_leaf_unpack_sv(cage, sv, outVal);
            }
        }
    } else if (ac.header.aux == CH_ELEM_PACKED_DOUBLE) {
        uint32_t dlen;
        memcpy(&dlen, cage + ac.storage + offsetof(ChDoubleArrayCell, len), 4);
        if (__builtin_expect(idx < dlen, 1)) {
            double d;
            memcpy(&d, cage + ac.storage + sizeof(ChDoubleArrayCell) + (size_t)idx * 8u, 8);
            *outVal = ch_f64_to_u64(d);
            return 1;
        }
    }
    return 0;
}

CH_AOT_INLINE int ch_aot_leaf_set_prop(
    ChVmState *vm,
    uint32_t epoch,
    uint64_t objVal,
    uint64_t val,
    const ChPic4 *ic
) {
    if (__builtin_expect(!ch_is_object(objVal), 0)) return 0;
    uint32_t off = ch_as_ptr(objVal);
    if (__builtin_expect(off == 0u, 0)) return 0;
    uint8_t *cage = vm->cageBase;
    ChCellHeader hdr;
    memcpy(&hdr, cage + off, sizeof(hdr));
    if (__builtin_expect(hdr.kind != CH_CELL_OBJECT || (hdr.flags & (CH_FLAG_FROZEN | CH_FLAG_ARGUMENTS | CH_FLAG_PROTO_HOLDER)) != 0u, 0)) {
        return 0;
    }
    uint32_t sh = hdr.extra;
    const ChPicEntry *e = &ic->entries[0];
    uint32_t ke, slot, aux;
    if (__builtin_expect(e->shapeId != sh, 0)) {
        if (e->shapeId == CH_PIC_MEGA_SENTINEL) {
            if (__builtin_expect((e->kindEpoch >> 8) == epoch && vm->megaSetCache != NULL && off != vm->arrayProto, 1)) {
                const uint32_t gAtom = e->slot;
                const ChMegaSetEntry *me = &vm->megaSetCache[CH_MEGA_SET_INDEX(sh, gAtom)];
                if (__builtin_expect(me->shapeId == sh && me->atomId == gAtom, 1)) {
                    ke = me->kindEpoch;
                    if (__builtin_expect(ke == ((epoch << 8) | CH_PIC_OWN_INLINE) ||
                                         ke == ((epoch << 8) | CH_PIC_ADD_INLINE_PROTO), 1)) {
                        slot = me->slot;
                        aux = me->aux;
                        goto apply_leaf_set;
                    }
                }
            }
            return 0;
        }
        const ChPicEntry *end = &ic->entries[4];
        ++e;
#pragma clang loop unroll(disable)
        while (e != end) {
            if (e->shapeId == sh) goto found_leaf_set;
            if ((e->kindEpoch & 0xffu) == CH_PIC_EMPTY) return 0;
            ++e;
        }
        return 0;
    }
found_leaf_set:;
    ke = e->kindEpoch;
    slot = e->slot;
    aux = e->aux;
apply_leaf_set:;
    uint32_t dstSlot;
    uint32_t newSh = 0u;
    int isAdd = 0;
    if (__builtin_expect(ke == ((epoch << 8) | CH_PIC_OWN_INLINE), 1)) {
        dstSlot = slot;
    } else if (!(hdr.flags & (CH_FLAG_NON_EXTENSIBLE | CH_FLAG_PROTO_HOLDER)) &&
               off != vm->globalObj && off != vm->arrayProto) {
        if (ke == ((epoch << 8) | CH_PIC_ADD_INLINE_PROTO)) {
            uint32_t objProto;
            memcpy(&objProto, cage + off + offsetof(ChObjectCell, proto), 4);
            if (__builtin_expect(objProto != aux, 0)) return 0;
            dstSlot = CH_PIC_ADD_PROTO_SLOT(slot);
            newSh = CH_PIC_ADD_PROTO_SHAPE(slot);
        } else if (ke == ((epoch << 8) | CH_PIC_ADD_INLINE)) {
            dstSlot = slot;
            newSh = aux;
        } else {
            return 0;
        }
        if (__builtin_expect(dstSlot >= hdr.aux, 0)) return 0;
        isAdd = 1;
    } else {
        return 0;
    }
    const uint32_t slotByteOff = off + (uint32_t)sizeof(ChObjectCell) + dstSlot * 4u;
    if (!isAdd && val < CH_FIRST_TAG_BITS) {
        uint32_t oldSv;
        memcpy(&oldSv, cage + slotByteOff, 4);
        if ((oldSv & CH_STAG_MASK) == CH_STAG_BOXED_DOUBLE) {
            uint32_t curBoxOff = oldSv & ~7u;
            ChCellHeader bh;
            memcpy(&bh, cage + curBoxOff, sizeof(bh));
            if (__builtin_expect((bh.flags & CH_FLAG_BOXED_OWNED) != 0u, 1)) {
                memcpy(cage + curBoxOff + 8u, &val, sizeof(val));
                return 1;
            }
        }
    }
    uint32_t sv;
    int needBox = 0;
    uint32_t boxOff = 0u;
    uint32_t boxNext = 0u;
    if (__builtin_expect(!ch_aot_leaf_pack_sv_noalloc(val, &sv), 0)) {
        if (__builtin_expect(val >= CH_FIRST_TAG_BITS || vm->gcStress != 0, 0)) return 0;
        boxOff = vm->nurseryPtr;
        boxNext = boxOff + 16u;
        if (__builtin_expect(boxNext > vm->nurseryEnd || boxNext < boxOff, 0)) return 0;
        sv = boxOff | CH_STAG_BOXED_DOUBLE;
        needBox = 1;
    }
    const int needWB = ((hdr.flags & (CH_FLAG_OLD_GEN | CH_FLAG_REMEMBERED)) == CH_FLAG_OLD_GEN &&
                        ch_sv_is_barrier_ptr(vm->barrierLimit, sv));
    if (__builtin_expect(needWB, 0)) {
        if (__builtin_expect(vm->remBuf == NULL || vm->remCount >= vm->remCap, 0)) return 0;
    }
    if (__builtin_expect(needBox, 0)) {
        vm->nurseryPtr = boxNext;
        ChCellHeader bhdr = { CH_CELL_BOXED_DOUBLE, (uint8_t)(CH_FLAG_BOXED_OWNED | vm->allocFlags), 0, 0 };
        memcpy(cage + boxOff, &bhdr, sizeof(bhdr));
        memcpy(cage + boxOff + 8u, &val, sizeof(val));
    }
    memcpy(cage + slotByteOff, &sv, 4);
    if (__builtin_expect(isAdd, 0)) {
        memcpy(cage + off + offsetof(ChCellHeader, extra), &newSh, 4);
    }
    if (__builtin_expect(needWB, 0)) {
        cage[off + 1u] = (uint8_t)(hdr.flags | CH_FLAG_REMEMBERED);
        vm->remBuf[vm->remCount++] = off;
    }
    return 1;
}

/* Stage an own-inline SET_PROP into a stack write-log without mutating the heap or remBuf.
 * Used by atomic multi-mutation FastLeaf helpers (<= 3 writes): if any later instruction in
 * the leaf bails out, zero heap mutations occurred; on RET, ch_aot_leaf_commit_writes applies
 * every staged entry infallibly in program order. */
CH_AOT_INLINE int ch_aot_leaf_stage_set_prop(
    const ChVmState *vm,
    const uint8_t *cage,
    uint32_t epoch,
    uint64_t objVal,
    uint64_t val,
    const ChPic4 *ic,
    ChLeafWrite *wl,
    uint32_t *ioCount,
    uint32_t *ioWbCount
) {
    if (__builtin_expect(!ch_is_object(objVal), 0)) return 0;
    const uint32_t off = ch_as_ptr(objVal);
    if (__builtin_expect(off == 0u || off == vm->globalObj, 0)) return 0;
    ChCellHeader hdr;
    memcpy(&hdr, cage + off, sizeof(hdr));
    if (__builtin_expect(hdr.kind != CH_CELL_OBJECT ||
            (hdr.flags & (CH_FLAG_FROZEN | CH_FLAG_ARGUMENTS | CH_FLAG_PROTO_HOLDER)) != 0u, 0)) {
        return 0;
    }
    const uint32_t sh = hdr.extra;
    const uint32_t ownKE = (epoch << 8) | CH_PIC_OWN_INLINE;
    const ChPicEntry *e = &ic->entries[0];
    uint32_t dstSlot;
    if (__builtin_expect(e->shapeId == sh && e->kindEpoch == ownKE, 1)) {
        dstSlot = e->slot;
    } else if (e->shapeId == CH_PIC_MEGA_SENTINEL) {
        if (__builtin_expect((e->kindEpoch >> 8) == epoch && vm->megaSetCache != NULL && off != vm->arrayProto, 1)) {
            const uint32_t gAtom = e->slot;
            const ChMegaSetEntry *me = &vm->megaSetCache[CH_MEGA_SET_INDEX(sh, gAtom)];
            if (__builtin_expect(me->shapeId == sh && me->atomId == gAtom && me->kindEpoch == ownKE, 1)) {
                dstSlot = me->slot;
                goto staged_slot;
            }
        }
        return 0;
    } else {
        const ChPicEntry *end = &ic->entries[4];
        ++e;
#pragma clang loop unroll(disable)
        while (e != end) {
            if (e->shapeId == sh) {
                if (__builtin_expect(e->kindEpoch == ownKE, 1)) {
                    dstSlot = e->slot;
                    goto staged_slot;
                }
                return 0;
            }
            if ((e->kindEpoch & 0xffu) == CH_PIC_EMPTY) return 0;
            ++e;
        }
        return 0;
    }
staged_slot:;
    const uint32_t slotByteOff = off + (uint32_t)sizeof(ChObjectCell) + dstSlot * 4u;
    const uint32_t cnt = *ioCount;
    if (__builtin_expect(cnt >= 12u, 0)) return 0;
    uint32_t sv;
    if (__builtin_expect(ch_aot_leaf_pack_sv_noalloc(val, &sv), 1)) {
        const uint8_t needWB = ((hdr.flags & (CH_FLAG_OLD_GEN | CH_FLAG_REMEMBERED)) == CH_FLAG_OLD_GEN &&
                                ch_sv_is_barrier_ptr(vm->barrierLimit, sv)) ? 1u : 0u;
        if (__builtin_expect(needWB != 0u, 0)) {
            if (__builtin_expect(vm->remBuf == NULL || vm->remCount + *ioWbCount >= vm->remCap, 0)) return 0;
            (*ioWbCount)++;
        }
        wl[cnt].objOff = off;
        wl[cnt].slotByteOff = slotByteOff;
        wl[cnt].sv = sv;
        wl[cnt].boxOff = 0u;
        wl[cnt].f64Val = 0u;
        wl[cnt].isBoxInPlace = 0u;
        wl[cnt].needWB = needWB;
        *ioCount = cnt + 1u;
        return 1;
    }
    if (val < CH_FIRST_TAG_BITS) {
        for (uint32_t j = 0u; j < cnt; j++) {
            if (__builtin_expect(wl[j].slotByteOff == slotByteOff, 0)) return 0;
        }
        uint32_t oldSv;
        memcpy(&oldSv, cage + slotByteOff, 4);
        if (__builtin_expect((oldSv & CH_STAG_MASK) == CH_STAG_BOXED_DOUBLE, 1)) {
            const uint32_t curBoxOff = oldSv & ~7u;
            ChCellHeader bh;
            memcpy(&bh, cage + curBoxOff, sizeof(bh));
            if (__builtin_expect((bh.flags & CH_FLAG_BOXED_OWNED) != 0u, 1)) {
                wl[cnt].objOff = off;
                wl[cnt].slotByteOff = slotByteOff;
                wl[cnt].sv = 0u;
                wl[cnt].boxOff = curBoxOff;
                wl[cnt].f64Val = val;
                wl[cnt].isBoxInPlace = 1u;
                wl[cnt].needWB = 0u;
                *ioCount = cnt + 1u;
                return 1;
            }
        }
    }
    return 0;
}

/* Read a property inside a write-log FastLeaf, forwarding any staged own-inline write
 * matching `(objOff, slot)` in reverse program order (latest write wins) before reading cage. */
CH_AOT_INLINE int ch_aot_leaf_get_prop_wlog(
    const ChVmState *vm,
    const ChFuncMeta *fm,
    const uint8_t *cage,
    uint32_t epoch,
    uint64_t objVal,
    uint32_t localAtom,
    const ChPic4 *ic,
    const ChLeafWrite *wl,
    uint32_t wlCount,
    uint64_t *outVal
) {
    if (__builtin_expect(ch_is_object(objVal), 1)) {
        uint32_t off = ch_as_ptr(objVal);
        if (__builtin_expect(off != 0u, 1)) {
            ChCellHeader hdr;
            memcpy(&hdr, cage + off, sizeof(hdr));
            if (__builtin_expect(hdr.kind == CH_CELL_OBJECT && (hdr.flags & CH_FLAG_ARGUMENTS) == 0u, 1)) {
                const uint32_t sh = hdr.extra;
                const uint32_t ownKE = (epoch << 8) | CH_PIC_OWN_INLINE;
                const ChPicEntry *e = &ic->entries[0];
                uint32_t slot = 0u;
                int isOwnInline = 0;
                if (__builtin_expect(e->shapeId == sh && e->kindEpoch == ownKE, 1)) {
                    slot = e->slot;
                    isOwnInline = 1;
                } else if (e->shapeId == CH_PIC_MEGA_SENTINEL) {
                    if (__builtin_expect((e->kindEpoch >> 8) == epoch && vm->megaGetCache != NULL, 1)) {
                        const uint32_t gAtom = e->slot;
                        const ChMegaGetEntry *me = &vm->megaGetCache[CH_MEGA_GET_INDEX(sh, gAtom)];
                        if (__builtin_expect(me->shapeId == sh && me->atomId == gAtom && me->kindEpoch == ownKE, 1)) {
                            slot = me->slot;
                            isOwnInline = 1;
                        }
                    }
                } else {
                    for (int k = 1; k < 4; k++) {
                        if (ic->entries[k].shapeId == sh && ic->entries[k].kindEpoch == ownKE) {
                            slot = ic->entries[k].slot;
                            isOwnInline = 1;
                            break;
                        }
                        if ((ic->entries[k].kindEpoch & 0xffu) == CH_PIC_EMPTY) break;
                    }
                }
                if (!isOwnInline && vm->megaGetCache != NULL && fm != NULL &&
                    fm->atomMap != NULL && localAtom < fm->atomMapCount) {
                    const uint32_t gAtom = fm->atomMap[localAtom];
                    if (gAtom != 0u) {
                        const ChMegaGetEntry *me = &vm->megaGetCache[CH_MEGA_GET_INDEX(sh, gAtom)];
                        if (me->shapeId == sh && me->atomId == gAtom && me->kindEpoch == ownKE) {
                            slot = me->slot;
                            isOwnInline = 1;
                        }
                    }
                }
                if (__builtin_expect(isOwnInline, 1)) {
                    uint32_t sbo = off + (uint32_t)sizeof(ChObjectCell) + slot * 4u;
                    for (int k = (int)wlCount - 1; k >= 0; k--) {
                        if (__builtin_expect(wl[k].slotByteOff == sbo, 0)) {
                            if (wl[k].isBoxInPlace) {
                                *outVal = wl[k].f64Val;
                                return 1;
                            }
                            return ch_aot_leaf_unpack_sv(cage, wl[k].sv, outVal);
                        }
                    }
                    uint32_t sv;
                    memcpy(&sv, cage + sbo, 4);
                    if (__builtin_expect(sv == CH_SV_EMPTY, 0)) return 0;
                    if ((sv & CH_STAG_MASK) == CH_STAG_OBJECT && (sv & ~7u) != 0u) {
                        ChCellHeader vh;
                        memcpy(&vh, cage + (sv & ~7u), sizeof(vh));
                        if (vh.kind == CH_CELL_ACCESSOR) return 0;
                    }
                    return ch_aot_leaf_unpack_sv(cage, sv, outVal);
                }
                return ch_aot_leaf_get_prop_known_obj(vm, cage, epoch, off, sh, ic, outVal);
            }
        }
    }
    return ch_aot_leaf_get_prop(vm, cage, epoch, objVal, ic, outVal);
}

CH_AOT_INLINE void ch_aot_leaf_commit_writes(ChVmState *vm, const ChLeafWrite *wl, uint32_t count) {
    uint8_t *cage = vm->cageBase;
    for (uint32_t i = 0u; i < count; i++) {
        if (__builtin_expect(wl[i].isBoxInPlace != 0u, 0)) {
            memcpy(cage + wl[i].boxOff + 8u, &wl[i].f64Val, 8u);
        } else {
            memcpy(cage + wl[i].slotByteOff, &wl[i].sv, 4u);
            if (__builtin_expect(wl[i].needWB != 0u, 0)) {
                const uint32_t off = wl[i].objOff;
                const uint8_t curFl = cage[off + 1u];
                if ((curFl & CH_FLAG_REMEMBERED) == 0u) {
                    cage[off + 1u] = (uint8_t)(curFl | CH_FLAG_REMEMBERED);
                    vm->remBuf[vm->remCount++] = off;
                }
            }
        }
    }
}

CH_AOT_INLINE int ch_aot_leaf_set_prop_fresh(
    ChVmState *vm,
    uint8_t *cage,
    uint32_t epoch,
    uint32_t objOff,
    uint32_t objProto,
    uint32_t cap,
    uint32_t *ioShape,
    uint64_t val,
    const ChPic4 *ic
) {
    uint32_t sh = *ioShape;
    const ChPicEntry *e = &ic->entries[0];
    if (__builtin_expect(e->shapeId != sh, 0)) {
        const ChPicEntry *end = &ic->entries[4];
        ++e;
#pragma clang loop unroll(disable)
        while (e != end) {
            if (e->shapeId == sh) goto found_lf;
            if ((e->kindEpoch & 0xffu) == CH_PIC_EMPTY) return 0;
            ++e;
        }
        return 0;
    }
found_lf:;
    uint32_t ke = e->kindEpoch;
    uint32_t sv;
    if (__builtin_expect(ke == ((epoch << 8) | CH_PIC_ADD_INLINE_PROTO), 1)) {
        if (__builtin_expect(objProto == e->aux, 1)) {
            uint32_t addSlot = CH_PIC_ADD_PROTO_SLOT(e->slot);
            if (__builtin_expect(addSlot < cap && ch_aot_leaf_pack_sv_fresh(vm, cage, val, &sv), 1)) {
                memcpy(cage + objOff + sizeof(ChObjectCell) + (size_t)addSlot * 4u, &sv, 4);
                *ioShape = CH_PIC_ADD_PROTO_SHAPE(e->slot);
                return 1;
            }
        }
    } else if (ke == ((epoch << 8) | CH_PIC_OWN_INLINE)) {
        uint32_t slotByteOff = objOff + (uint32_t)sizeof(ChObjectCell) + e->slot * 4u;
        if (val < CH_FIRST_TAG_BITS) {
            uint32_t oldSv;
            memcpy(&oldSv, cage + slotByteOff, 4);
            if ((oldSv & CH_STAG_MASK) == CH_STAG_BOXED_DOUBLE) {
                uint32_t curBoxOff = oldSv & ~7u;
                ChCellHeader bh;
                memcpy(&bh, cage + curBoxOff, sizeof(bh));
                if (__builtin_expect((bh.flags & CH_FLAG_BOXED_OWNED) != 0u, 1)) {
                    memcpy(cage + curBoxOff + 8u, &val, sizeof(val));
                    return 1;
                }
            }
        }
        if (__builtin_expect(ch_aot_leaf_pack_sv_fresh(vm, cage, val, &sv), 1)) {
            memcpy(cage + slotByteOff, &sv, 4);
            return 1;
        }
    } else if (ke == ((epoch << 8) | CH_PIC_ADD_INLINE)) {
        uint32_t addSlot = e->slot;
        if (__builtin_expect(addSlot < cap && ch_aot_leaf_pack_sv_fresh(vm, cage, val, &sv), 1)) {
            memcpy(cage + objOff + sizeof(ChObjectCell) + (size_t)addSlot * 4u, &sv, 4);
            *ioShape = e->aux;
            return 1;
        }
    }
    return 0;
}

CH_AOT_INLINE int ch_aot_leaf_set_prop_fresh_obj(
    ChVmState *vm,
    uint8_t *cage,
    uint32_t epoch,
    uint64_t objVal,
    uint64_t val,
    const ChPic4 *ic
) {
    uint32_t off = ch_as_ptr(objVal);
    ChObjectCell oc;
    memcpy(&oc, cage + off, sizeof(oc));
    uint32_t sh = oc.header.extra;
    const ChPicEntry *e = &ic->entries[0];
    if (__builtin_expect(e->shapeId != sh, 0)) {
        const ChPicEntry *end = &ic->entries[4];
        ++e;
#pragma clang loop unroll(disable)
        while (e != end) {
            if (e->shapeId == sh) goto found_lfo;
            if ((e->kindEpoch & 0xffu) == CH_PIC_EMPTY) return 0;
            ++e;
        }
        return 0;
    }
found_lfo:;
    uint32_t ke = e->kindEpoch;
    uint32_t sv;
    if (__builtin_expect(ke == ((epoch << 8) | CH_PIC_OWN_INLINE), 1)) {
        uint32_t slotByteOff = off + (uint32_t)sizeof(ChObjectCell) + e->slot * 4u;
        if (val < CH_FIRST_TAG_BITS) {
            uint32_t oldSv;
            memcpy(&oldSv, cage + slotByteOff, 4);
            if ((oldSv & CH_STAG_MASK) == CH_STAG_BOXED_DOUBLE) {
                uint32_t curBoxOff = oldSv & ~7u;
                ChCellHeader bh;
                memcpy(&bh, cage + curBoxOff, sizeof(bh));
                if (__builtin_expect((bh.flags & CH_FLAG_BOXED_OWNED) != 0u, 1)) {
                    memcpy(cage + curBoxOff + 8u, &val, sizeof(val));
                    return 1;
                }
            }
        }
        if (__builtin_expect(ch_aot_leaf_pack_sv_fresh(vm, cage, val, &sv), 1)) {
            memcpy(cage + slotByteOff, &sv, 4);
            return 1;
        }
    } else if (ke == ((epoch << 8) | CH_PIC_ADD_INLINE_PROTO)) {
        if (__builtin_expect(oc.proto == e->aux, 1)) {
            uint32_t addSlot = CH_PIC_ADD_PROTO_SLOT(e->slot);
            if (__builtin_expect(addSlot < oc.header.aux && ch_aot_leaf_pack_sv_fresh(vm, cage, val, &sv), 1)) {
                uint32_t newSh = CH_PIC_ADD_PROTO_SHAPE(e->slot);
                memcpy(cage + off + sizeof(ChObjectCell) + (size_t)addSlot * 4u, &sv, 4);
                memcpy(cage + off + offsetof(ChCellHeader, extra), &newSh, 4);
                return 1;
            }
        }
    } else if (ke == ((epoch << 8) | CH_PIC_ADD_INLINE)) {
        uint32_t addSlot = e->slot;
        if (__builtin_expect(addSlot < oc.header.aux && ch_aot_leaf_pack_sv_fresh(vm, cage, val, &sv), 1)) {
            uint32_t newSh = e->aux;
            memcpy(cage + off + sizeof(ChObjectCell) + (size_t)addSlot * 4u, &sv, 4);
            memcpy(cage + off + offsetof(ChCellHeader, extra), &newSh, 4);
            return 1;
        }
    }
    return 0;
}

#if !defined(CH_AOT_MODULE)
/* The other cases of ch_aot_set_elem_cold. */
static CH_NOINLINE CH_UNUSED CH_PRESERVE_MOST int ch_aot_set_elem_general(
    ChVmState *vm,
    uint64_t objVal,
    uint64_t keyVal,
    uint64_t val
) {
    if (ch_is_cell(keyVal)) {
        const uint32_t atom = ch_elem_key_atom(vm, vm->cageBase, objVal, keyVal);
        return atom != 0u && (ch_mega_set_fast(vm, objVal, atom, val, 0, NULL) ||
                              (ch_private_key_bits(vm->cageBase, keyVal) != 0u && ch_private_set(vm, objVal, keyVal, val)));
    }
    if (ch_set_elem_fast(vm, objVal, keyVal, val)) return 1;
    return ch_set_elem_append_fast(vm, objVal, keyVal, val);
}
/* Typed arrays need no stack frame here, in the same way as in ch_aot_get_elem_cold. */
static CH_NOINLINE CH_UNUSED CH_PRESERVE_MOST int ch_aot_set_elem_cold(
    ChVmState *vm,
    uint64_t objVal,
    uint64_t keyVal,
    uint64_t val
) {
    uint32_t idx;
    if (ch_aot_fixed_typed_array_index(vm->cageBase, objVal, keyVal, &idx) &&
        ch_set_typed_array_elem_idx(vm->cageBase, ch_as_ptr(objVal), idx, val)) {
        return 1;
    }
    return ch_aot_set_elem_general(vm, objVal, keyVal, val);
}
#else
static inline int ch_aot_set_elem_cold(
    ChVmState *vm,
    uint64_t objVal,
    uint64_t keyVal,
    uint64_t val
) {
    return vm->aotHelpers->setElemCold(vm, objVal, keyVal, val);
}
#endif

/* obj[key] for a key that the compiler knows as a private name: an inline look at the property caches, and then all
 * other cases as ch_aot_get_elem. */
// @ref LLP 0003#private-names -- why the caches need no check of the prototype
CH_AOT_INLINE int ch_aot_get_private(const ChVmState *vm, const uint8_t *cage, uint64_t objVal, uint64_t key, uint64_t *outVal) {
    if (__builtin_expect(ch_is_object(objVal) && ch_is_cell(key) && ch_as_ptr(objVal) != 0u && vm->megaGetCache != NULL, 1)) {
        const uint32_t off = ch_as_ptr(objVal);
        ChCellHeader hdr;
        ChSymbolCell name;
        memcpy(&hdr, cage + off, sizeof(hdr));
        memcpy(&name, cage + ch_as_ptr(key), sizeof(name));
        const ChMegaGetEntry *e = &vm->megaGetCache[CH_MEGA_GET_INDEX(hdr.extra, name.atomId)];
        if (__builtin_expect(hdr.kind == CH_CELL_OBJECT && name.header.kind == CH_CELL_SYMBOL && (hdr.flags & CH_FLAG_ARGUMENTS) == 0u &&
                             ((e->shapeId ^ hdr.extra) | (e->atomId ^ name.atomId) |
                              (e->kindEpoch ^ ((vm->picEpoch << 8) | CH_PIC_OWN_INLINE))) == 0u, 1)) {
            uint32_t sv;
            memcpy(&sv, cage + off + sizeof(ChObjectCell) + (size_t)e->slot * 4u, 4);
            *outVal = ch_aot_unpack_sv(cage, sv);
            return 1;
        }
    }
    return ch_aot_get_elem_cold(vm, cage, objVal, key, outVal);
}

/* obj[key] = val for such a key, or the definition of the field with the key for definitions. */
CH_AOT_INLINE int ch_aot_set_private(ChVmState *vm, uint64_t objVal, uint64_t key, uint64_t val) {
    uint32_t sv;
    if (__builtin_expect(ch_is_object(objVal) && ch_is_cell(key) && ch_as_ptr(objVal) != 0u && vm->megaSetCache != NULL &&
                         ch_aot_pack_sv_noalloc(val, &sv), 1)) {
        uint8_t *const cage = vm->cageBase;
        const uint32_t off = ch_as_ptr(objVal);
        ChCellHeader hdr;
        ChSymbolCell name;
        memcpy(&hdr, cage + off, sizeof(hdr));
        memcpy(&name, cage + ch_as_ptr(key), sizeof(name));
        const ChMegaSetEntry *e = &vm->megaSetCache[CH_MEGA_SET_INDEX(hdr.extra, name.atomId)];
        if (__builtin_expect(hdr.kind == CH_CELL_OBJECT && name.header.kind == CH_CELL_SYMBOL &&
                             (hdr.flags & (CH_FLAG_FROZEN | CH_FLAG_ARGUMENTS | CH_FLAG_PROTO_HOLDER)) == 0u &&
                             ((e->shapeId ^ hdr.extra) | (e->atomId ^ name.atomId) | ((e->kindEpoch >> 8) ^ vm->picEpoch)) == 0u, 1)) {
            const uint32_t kind = e->kindEpoch & 0xffu;
            uint8_t *const slot = cage + off + sizeof(ChObjectCell) + (size_t)e->slot * 4u;
            if (kind == CH_PIC_OWN_INLINE &&
                !((hdr.flags & (CH_FLAG_OLD_GEN | CH_FLAG_REMEMBERED)) == CH_FLAG_OLD_GEN && ch_sv_is_barrier_ptr(vm->barrierLimit, sv))) {
                memcpy(slot, &sv, 4);
                return 1;
            }
            if (kind == CH_PIC_ADD_INLINE && e->pad == CH_MEGA_SET_DEFINE_KEY && e->slot < hdr.aux &&
                (hdr.flags & (CH_FLAG_NON_EXTENSIBLE | CH_FLAG_OLD_GEN)) == 0u) {
                memcpy(slot, &sv, 4);
                hdr.extra = e->aux;
                memcpy(cage + off, &hdr, sizeof(hdr));
                return 1;
            }
        }
    }
    return ch_aot_set_elem_cold(vm, objVal, key, val);
}

CH_AOT_INLINE int ch_aot_set_elem(
    ChVmState *vm,
    uint64_t objVal,
    uint64_t keyVal,
    uint64_t val
) {
    if (__builtin_expect(ch_is_object(objVal), 1)) {
        uint32_t off = ch_as_ptr(objVal);
        if (__builtin_expect(off != 0, 1)) {
            uint8_t *cage = vm->cageBase;
            if (__builtin_expect(ch_is_number(keyVal), 1)) {
                uint32_t idx;
                if (__builtin_expect(ch_aot_array_index(ch_u64_to_f64(keyVal), &idx), 1)) {
                    ChArrayCell ac;
                    memcpy(&ac, cage + off, sizeof(ac));
                    if (__builtin_expect(ac.header.kind == CH_CELL_ARRAY && (ac.header.flags & (CH_FLAG_ARRAY_HAS_PROPS | CH_FLAG_FROZEN)) == 0 && idx < ac.header.extra && ac.storage != 0, 1)) {
                        if (__builtin_expect(ac.header.aux == CH_ELEM_PACKED_SV, 1)) {
                            uint32_t slen;
                            memcpy(&slen, cage + ac.storage + offsetof(ChSmallValueArrayCell, len), 4);
                            if (__builtin_expect(idx < slen, 1)) {
                                uint32_t curSv;
                                memcpy(&curSv, cage + ac.storage + sizeof(ChSmallValueArrayCell) + (size_t)idx * 4u, 4);
                                uint32_t sv;
                                if (__builtin_expect(curSv != CH_SV_EMPTY && ch_aot_pack_sv_noalloc(val, &sv), 1)) {
                                    memcpy(cage + ac.storage + sizeof(ChSmallValueArrayCell) + (size_t)idx * 4u, &sv, 4);
                                    ch_check_write_barrier(vm, ac.storage, sv);
                                    return 1;
                                }
                            }
                        } else if (ac.header.aux == CH_ELEM_PACKED_DOUBLE && ch_is_number(val)) {
                            uint32_t dlen;
                            memcpy(&dlen, cage + ac.storage + offsetof(ChDoubleArrayCell, len), 4);
                            if (__builtin_expect(idx < dlen, 1)) {
                                double d = ch_u64_to_f64(val);
                                memcpy(cage + ac.storage + sizeof(ChDoubleArrayCell) + (size_t)idx * 8u, &d, 8);
                                return 1;
                            }
                        }
                    } else if (ac.header.kind == CH_CELL_TYPED_ARRAY && ch_aot_set_typed_elem(cage, off, idx, val)) {
                        return 1;
                    }
                }
#if !defined(CH_AOT_SIZE_MODE)
            } else if (ch_is_string(keyVal) && vm->byValSet != NULL) {
                ChCellHeader hdr;
                memcpy(&hdr, cage + off, sizeof(hdr));
                if (__builtin_expect(hdr.kind == CH_CELL_OBJECT && !(hdr.flags & (CH_FLAG_FROZEN | CH_FLAG_ARGUMENTS | CH_FLAG_PROTO_HOLDER)), 1)) {
                    uint32_t shapeId = hdr.extra;
                    uint64_t lo, hi, hi2, hi3; uint32_t len, cIdx;
                    if (__builtin_expect(ch_byval_pack_key(cage, keyVal, &lo, &hi, &hi2, &hi3, &len, &cIdx, shapeId), 1)) {
                        const ChByValEntry *e = ch_byval_find(vm->byValSet, cIdx, shapeId, lo, hi, hi2, hi3, len, vm->picEpoch);
                        if (__builtin_expect(e != NULL, 1)) {
                            uint32_t kind = e->kindEpoch & 0xffu;
                            if (__builtin_expect(kind == CH_PIC_OWN_INLINE, 1)) {
                                if (__builtin_expect(ch_aot_store_slot_owned(vm, cage, off, hdr.flags, off + (uint32_t)sizeof(ChObjectCell) + e->slot * 4u, val), 1)) {
                                    return 1;
                                }
                            } else if (kind == CH_PIC_OWN_OVERFLOW) {
                                uint32_t ovfOff;
                                memcpy(&ovfOff, cage + off + offsetof(ChObjectCell, overflow), 4);
                                if (__builtin_expect(ovfOff != 0, 1)) {
                                    uint8_t ovfFlags;
                                    memcpy(&ovfFlags, cage + ovfOff + offsetof(ChCellHeader, flags), 1);
                                    if (__builtin_expect(ch_aot_store_slot_owned(vm, cage, ovfOff, ovfFlags, ovfOff + (uint32_t)sizeof(ChSmallValueArrayCell) + e->slot * 4u, val), 1)) {
                                        return 1;
                                    }
                                }
                            } else if (kind == CH_PIC_ADD_INLINE && e->slot < hdr.aux && !(hdr.flags & (CH_FLAG_NON_EXTENSIBLE | CH_FLAG_OLD_GEN | CH_FLAG_PROTO_HOLDER))) {
                                uint32_t objProto;
                                memcpy(&objProto, cage + off + offsetof(ChObjectCell, proto), 4);
                                uint32_t sv;
                                if (__builtin_expect(objProto == e->pad && ch_aot_pack_sv_noalloc(val, &sv), 1)) {
                                    memcpy(cage + off + sizeof(ChObjectCell) + (size_t)e->slot * 4u, &sv, 4);
                                    hdr.extra = e->aux;
                                    memcpy(cage + off, &hdr, sizeof(hdr));
                                    ch_check_write_barrier(vm, off, sv);
                                    return 1;
                                }
                            }
                        }
                    }
                }
#endif
            }
        }
    }
    return ch_aot_set_elem_cold(vm, objVal, keyVal, val);
}

#if !defined(CH_AOT_MODULE)
/* `length` of the receivers that ch_aot_get_length_cold does not know, as chamois_cached_get: 1 = the value is in
 * *outVal, 3 = a JS getter is in *outVal, 0 = call ops.getLength. */
static CH_NOINLINE CH_UNUSED CH_PRESERVE_MOST int ch_aot_get_length_other(const ChVmState *vm, uint64_t objVal, uint64_t *outVal) {
    if (ch_is_string(objVal) && ch_as_ptr(objVal) != 0) {
        *outVal = ch_f64_to_u64_nonan((double)ch_string_utf16_len(vm->cageBase, ch_as_ptr(objVal)));
        return 1;
    }
    return chamois_cached_length(vm, objVal, outVal);
}

static CH_NOINLINE CH_UNUSED CH_PRESERVE_MOST int ch_aot_get_length_cold(
    const ChVmState *vm,
    const uint8_t *cage,
    uint64_t objVal,
    uint64_t *outVal
) {
    if (ch_is_object(objVal)) {
        uint32_t off = ch_as_ptr(objVal);
        if (off != 0) {
            ChCellHeader hdr;
            memcpy(&hdr, cage + off, sizeof(hdr));
            if (hdr.kind == CH_CELL_TYPED_ARRAY && (hdr.flags & CH_FLAG_TA_HAS_PROPS) == 0) {
                *outVal = ch_f64_to_u64_nonan((double)ch_typed_array_live_len(cage, off));
                return 1;
            }
            if (hdr.kind == CH_CELL_OBJECT && (hdr.flags & CH_FLAG_ARGUMENTS) != 0 && hdr.aux >= 4u && hdr.extra != 0) {
                uint32_t perKind = CH_ARGS_FAST_MAX + 1u;
                uint32_t n = (uint32_t)hdr.aux - 3u;
                int32_t argc = -1;
                if (n < perKind && (hdr.extra == vm->argsShapes[n] || hdr.extra == vm->argsShapes[perKind + n])) {
                    argc = (int32_t)n;
                } else if (hdr.aux == 4u && (hdr.extra == vm->argsShapes[0] || hdr.extra == vm->argsShapes[perKind])) {
                    argc = 0;
                }
                if (argc >= 0) {
                    uint32_t sv;
                    memcpy(&sv, cage + off + sizeof(ChObjectCell) + (size_t)argc * 4u, 4);
                    *outVal = ch_unpack_sv(cage, sv);
                    return 1;
                }
            }
        }
    } else if (ch_is_string(objVal)) {
        uint32_t off = ch_as_ptr(objVal);
        if (off != 0) {
            ChCellHeader hdr;
            memcpy(&hdr, cage + off, sizeof(hdr));
            if (hdr.flags & CH_FLAG_ASCII) {
                *outVal = ch_f64_to_u64_nonan((double)hdr.extra);
                return 1;
            }
        }
    }
    return ch_aot_get_length_other(vm, objVal, outVal);
}
#else
static inline int ch_aot_get_length_cold(
    const ChVmState *vm,
    const uint8_t *cage,
    uint64_t objVal,
    uint64_t *outVal
) {
    return vm->aotHelpers->getLengthCold(vm, cage, objVal, outVal);
}

static inline int32_t ch_aot_call_generic(
    ChVmState *vm,
    ChCallFrame *fp,
    uint32_t nregs,
    uint64_t callee,
    uint64_t thisVal,
    const uint64_t *args,
    uint32_t argc,
    uint64_t *outRet
) {
    return vm->aotHelpers->callGeneric(vm, fp, nregs, callee, thisVal, args, argc, outRet);
}

static inline int32_t ch_aot_call_method(
    ChVmState *vm,
    ChCallFrame *fp,
    uint64_t thisVal,
    uint32_t atomId,
    ChPic4 *ic,
    const uint64_t *args,
    uint32_t shape,
    uint64_t *outRet
) {
    return vm->aotHelpers->callMethod(vm, fp, thisVal, atomId, ic, args, shape, outRet);
}

static inline int32_t ch_aot_construct_generic(
    ChVmState *vm,
    ChCallFrame *fp,
    uint32_t nregs,
    uint64_t ctor,
    const uint64_t *args,
    uint32_t argc,
    uint64_t *outRet
) {
    return vm->aotHelpers->constructGeneric(vm, fp, nregs, ctor, args, argc, outRet);
}

static inline int32_t ch_aot_get_prop_slow(
    ChVmState *vm,
    ChCallFrame *fp,
    int hit,
    uint64_t objVal,
    uint32_t atomId,
    ChPic4 *ic,
    uint32_t accFn,
    uint64_t *outVal
) {
    return vm->aotHelpers->getPropSlow(vm, fp, hit, objVal, atomId, ic, accFn, outVal);
}

/* `length` after ch_aot_get_length returned `hit`, which is not 1. *outVal has what it returned. */
static inline int32_t ch_aot_get_length_slow(ChVmState *vm, ChCallFrame *fp, int hit, uint64_t objVal, uint64_t *outVal) {
    return vm->aotHelpers->getLengthSlow(vm, fp, hit, objVal, outVal);
}

static inline int32_t ch_aot_set_prop_slow(
    ChVmState *vm,
    ChCallFrame *fp,
    int hit,
    uint64_t objVal,
    uint32_t rawAtom,
    uint64_t val,
    ChPic4 *ic,
    uint32_t accFn
) {
    return vm->aotHelpers->setPropSlow(vm, fp, hit, objVal, rawAtom, val, ic, accFn);
}

static inline int ch_aot_get_global_ol(
    const ChVmState *vm, const uint8_t *cage, uint32_t epoch,
    uint32_t globalOff, uint32_t globalLexOff, const ChPic4 *ic, uint64_t *outVal
) {
    return vm->aotHelpers->getGlobalOl(vm, cage, epoch, globalOff, globalLexOff, ic, outVal);
}

static inline int ch_aot_set_global_ol(
    ChVmState *vm, uint32_t epoch, uint64_t val, const ChPic4 *ic
) {
    return vm->aotHelpers->setGlobalOl(vm, epoch, val, ic);
}

static inline int ch_aot_get_prop_mega_ol(
    const ChVmState *vm, const ChFuncMeta *fm, const uint8_t *cage,
    uint32_t epoch, uint64_t objVal, uint32_t atomId, ChPic4 *ic,
    uint64_t *outVal, uint32_t *outAccFnId
) {
    return vm->aotHelpers->getPropMegaOl(vm, fm, cage, epoch, objVal, atomId, ic, outVal, outAccFnId);
}

static inline int ch_aot_set_prop_ol(
    ChVmState *vm, uint32_t epoch, uint64_t objVal, uint64_t val,
    const ChPic4 *ic, uint32_t *outAccFnId
) {
    return vm->aotHelpers->setPropOl(vm, epoch, objVal, val, ic, outAccFnId);
}

static inline int ch_aot_get_elem_ol(
    const ChVmState *vm, const uint8_t *cage, uint64_t objVal,
    uint64_t keyVal, uint64_t *outVal
) {
    return vm->aotHelpers->getElemOl(vm, cage, objVal, keyVal, outVal);
}

static inline int ch_aot_set_elem_ol(
    ChVmState *vm, uint64_t objVal, uint64_t keyVal, uint64_t val
) {
    return vm->aotHelpers->setElemOl(vm, objVal, keyVal, val);
}

static inline void ch_aot_init_reg_frame(
    ChVmState *vm, ChCallFrame *fp, uint64_t *fregs, uint32_t nregs,
    uint32_t fnId, uint32_t clOff, uint64_t thisVal
) {
    vm->aotHelpers->initRegFrame(vm, fp, fregs, nregs, fnId, clOff, thisVal);
}
#endif

/* 1 = the value is in *outVal. All other results are for ch_aot_get_length_slow, also what is in *outVal then. */
CH_AOT_INLINE int ch_aot_get_length(
    const ChVmState *vm,
    const uint8_t *cage,
    uint64_t objVal,
    uint64_t *outVal
) {
    if (__builtin_expect(ch_is_object(objVal), 1)) {
        uint32_t off = ch_as_ptr(objVal);
        if (__builtin_expect(off != 0, 1)) {
            ChCellHeader hdr;
            memcpy(&hdr, cage + off, sizeof(hdr));
            if (__builtin_expect(hdr.kind == CH_CELL_ARRAY, 1)) {
                *outVal = ch_f64_to_u64_nonan((double)hdr.extra);
                return 1;
            }
        }
    }
    {
        uint64_t cv = CH_ETAG_UNDEFINED;
        int r = ch_aot_get_length_cold(vm, cage, objVal, &cv);
        *outVal = cv;
        return r;
    }
}

/* -------------------------------------------------------------------------
 * Zero-spill AOT Map / Set Fast Paths (in-capacity lookup / update / insert;
 * growth, hash rebuild, stale GC epochs, and BigInt keys bail to ch_interp_coll_op)
 * ------------------------------------------------------------------------- */

#if !defined(CH_AOT_MODULE)
static inline uint32_t ch_aot_coll_mix(uint64_t x) {
    uint64_t z = x * UINT64_C(0x9E3779B97F4A7C15);
    z ^= z >> 32;
    z *= UINT64_C(0xD6E8FEB86659FD93);
    z ^= z >> 29;
    return (uint32_t)z;
}

static inline ChCollTable *ch_aot_coll_table(const ChVmState *vm, const uint8_t *cage, uint64_t recv, uint32_t isSet) {
    if (__builtin_expect(!ch_is_object(recv) || vm->collShape == 0 || vm->collCache == NULL, 0)) return NULL;
    uint32_t off = ch_as_ptr(recv);
    if (__builtin_expect(off == 0, 0)) return NULL;
    ChCellHeader hdr;
    memcpy(&hdr, cage + off, sizeof(hdr));
    if (__builtin_expect(hdr.kind != CH_CELL_OBJECT || hdr.extra != vm->collShape || hdr.aux == 0, 0)) return NULL;
    uint32_t sv;
    memcpy(&sv, cage + off + sizeof(ChObjectCell), 4);
    if (__builtin_expect((sv & CH_STAG_MASK) != CH_STAG_SMI || (sv & 0x80000000u) != 0, 0)) return NULL;
    uint32_t id = sv >> 3;
    if (__builtin_expect(id == 0, 0)) return NULL;
    const ChCollCacheEntry *e = &vm->collCache[id & vm->collCacheMask];
    if (__builtin_expect(e->id != id || e->table == NULL || e->table->isSet != isSet, 0)) return NULL;
    return e->table;
}

static inline int ch_aot_coll_str_bytes(const uint8_t *cage, uint64_t v, const uint8_t **outBytes, uint32_t *outLen) {
    uint32_t off = ch_as_ptr(v);
    if (__builtin_expect(off == 0, 0)) return 0;
    ChCellHeader hdr;
    memcpy(&hdr, cage + off, sizeof(hdr));
    if (hdr.kind == CH_CELL_STRING_INLINE) {
        *outBytes = cage + off + sizeof(ChStringInlineCell);
    } else if (hdr.kind == CH_CELL_STRING_EXT) {
        memcpy(outBytes, cage + off + offsetof(ChStringExternalCell, ptr), sizeof(*outBytes));
        if (*outBytes == NULL && hdr.extra != 0) return 0;
    } else {
        return 0;
    }
    *outLen = hdr.extra;
    return 1;
}

static inline int ch_aot_coll_key(
    uint8_t *cage,
    uint64_t raw,
    uint64_t *outKey,
    uint32_t *outHash,
    int *outByAddr
) {
    *outKey = raw;
    *outByAddr = 0;
    if (ch_is_number(raw)) {
        double d = ch_u64_to_f64(raw);
        if (d != d) {
            *outHash = ch_aot_coll_mix(CH_CANONICAL_NAN_BITS);
            return 1;
        }
        if (d == 0.0) *outKey = 0;
        *outHash = ch_aot_coll_mix(*outKey);
        return 1;
    }
    if (ch_is_string(raw)) {
        uint32_t off = ch_as_ptr(raw);
        if (__builtin_expect(off == 0, 0)) return 0;
        uint32_t h;
        memcpy(&h, cage + off + offsetof(ChStringInlineCell, hash), 4);
        if (__builtin_expect(h != 0u, 1)) {
            *outHash = h;
            return 1;
        }
        const uint8_t *bytes = NULL;
        uint32_t len = 0;
        if (!ch_str_hash_cached_bytes(cage, raw, &h, &bytes, &len)) return 0;
        *outHash = h;
        return 1;
    }
    if (raw >= CH_FIRST_PTR_BITS) {
        uint32_t off = (uint32_t)raw;
        if ((raw & CH_PTAG_MASK) == CH_PTAG_CELL && off != 0) {
            ChCellHeader h;
            memcpy(&h, cage + off, sizeof(h));
            if (h.kind == CH_CELL_BIGINT) return 0;
        }
        *outByAddr = off != 0;
    }
    *outHash = ch_aot_coll_mix(raw);
    return 1;
}

static inline int ch_aot_coll_refresh_fast(const ChVmState *vm, ChCollTable *t) {
    if (__builtin_expect(t->addressKeys == 0u || t->validEpoch == vm->gcEpoch, 1)) return 1;
    if (t->majorGCs != vm->majorGCs || (t->youngAddressKeys != 0u && t->minorGCs != vm->minorGCs)) return 0;
    t->minorGCs = vm->minorGCs;
    t->validEpoch = vm->gcEpoch;
    return 1;
}

static inline int64_t ch_aot_coll_find(
    const uint8_t *cage,
    const ChCollTable *t,
    uint64_t key,
    uint32_t hash
) {
    if (__builtin_expect(t->slotCount == 0, 0)) return -1;
    const uint32_t mask = t->slotCount - 1u;
    uint32_t i = hash & mask;
    const int keyIsStr = ch_is_string(key);
    const int keyIsNum = ch_is_number(key);
    for (;;) {
        const uint32_t s = t->slots[i];
        if (s == CH_COLL_EMPTY_SLOT) return -1;
        if (s != CH_COLL_DELETED_SLOT) {
            const ChCollEntry *e = &t->entries[s - 1u];
            if (e->hash == hash) {
                if (__builtin_expect(e->key == key, 1)) return (int64_t)(s - 1u);
                if (keyIsStr && ch_is_string(e->key)) {
                    if (ch_str_eq_fast(cage, e->key, key)) return (int64_t)(s - 1u);
                } else if (keyIsNum && ch_is_number(e->key)) {
                    double x = ch_u64_to_f64(e->key), y = ch_u64_to_f64(key);
                    if (x == y || (x != x && y != y)) return (int64_t)(s - 1u);
                }
            }
        }
        i = (i + 1u) & mask;
    }
}

static inline int ch_aot_coll_insert_in_cap(
    ChVmState *vm,
    ChCollTable *t,
    uint64_t key,
    uint32_t hash,
    int byAddr,
    uint64_t val
) {
    if (__builtin_expect(t->count >= t->cap || t->slotCount == 0u ||
                         ((uint64_t)t->used + 1u) * 2u > (uint64_t)t->slotCount, 0)) {
        return 0;
    }
    const uint32_t pos = t->count;
    const ChCollEntry e = { key, val, hash, 1u, (uint8_t)(byAddr ? 1u : 0u), 0u };
    t->entries[pos] = e;
    ch_coll_note_store(vm, t, pos, key, val);
    t->count = pos + 1u;
    t->liveCount++;
    if (byAddr) {
        if (t->addressKeys == 0u) {
            t->minorGCs = vm->minorGCs;
            t->majorGCs = vm->majorGCs;
            t->youngAddressKeys = 0u;
            t->validEpoch = vm->gcEpoch;
        }
        t->addressKeys++;
        const uint32_t off = (uint32_t)key;
        if (off >= vm->nurseryStart && off < vm->nurseryEnd) {
            if (t->youngAddressKeys == 0u) t->minorGCs = vm->minorGCs;
            t->youngAddressKeys = 1u;
        }
    }
    const uint32_t mask = t->slotCount - 1u;
    uint32_t i = hash & mask;
    for (;;) {
        const uint32_t s = t->slots[i];
        if (s == CH_COLL_EMPTY_SLOT) {
            t->used++;
            break;
        }
        if (s == CH_COLL_DELETED_SLOT) break;
        i = (i + 1u) & mask;
    }
    t->slots[i] = pos + 1u;
    return 1;
}

static inline int ch_aot_is_weak_key(const uint8_t *cage, uint64_t raw) {
    if (ch_is_object(raw) || ch_is_closure(raw)) {
        return ch_as_ptr(raw) != 0u;
    }
    if (ch_is_cell(raw)) {
        uint32_t off = ch_as_ptr(raw);
        if (off == 0u) return 0;
        ChCellHeader hdr;
        memcpy(&hdr, cage + off, sizeof(hdr));
        return hdr.kind == CH_CELL_SYMBOL && (hdr.aux & 1u) == 0u;
    }
    return 0;
}

static CH_NOINLINE CH_UNUSED CH_PRESERVE_MOST int ch_aot_coll_get_fast(
    const ChVmState *vm,
    const uint8_t *cage,
    uint64_t callee,
    uint64_t thisVal,
    uint64_t keyArg,
    uint64_t *outRet
) {
    if (__builtin_expect(!ch_is_object(callee), 0)) return 0;
    uint32_t fnOff = ch_as_ptr(callee);
    if (__builtin_expect(fnOff == 0, 0)) return 0;
    ChCellHeader fnHdr;
    memcpy(&fnHdr, cage + fnOff, sizeof(fnHdr));
    if (__builtin_expect(fnHdr.kind != CH_CELL_NATIVE_FN || (fnHdr.flags & CH_FLAG_JSI_HOST_FN) != 0, 0)) {
        return 0;
    }
    if (fnHdr.aux == CH_NATIVE_FAST_WEAKMAP_GET) {
        ChCollTable *t = ch_aot_coll_table(vm, cage, thisVal, CH_COLL_KIND_WEAKMAP);
        if (__builtin_expect(t == NULL, 0)) return 0;
        if (!ch_aot_is_weak_key(cage, keyArg)) {
            *outRet = CH_ETAG_UNDEFINED;
            return 1;
        }
        if (__builtin_expect(!ch_aot_coll_refresh_fast(vm, t), 0)) return 0;
        int64_t pos = ch_aot_coll_find(cage, t, keyArg, ch_aot_coll_mix(keyArg));
        *outRet = pos >= 0 ? t->entries[pos].value : CH_ETAG_UNDEFINED;
        return 1;
    }
    if (__builtin_expect(fnHdr.aux != CH_NATIVE_FAST_MAP_GET, 0)) return 0;
    ChCollTable *t = ch_aot_coll_table(vm, cage, thisVal, CH_COLL_KIND_MAP);
    if (__builtin_expect(t == NULL, 0)) return 0;
    uint64_t key;
    uint32_t hash;
    int byAddr;
    if (__builtin_expect(!ch_aot_coll_key(vm->cageBase, keyArg, &key, &hash, &byAddr), 0)) return 0;
    if (byAddr && __builtin_expect(!ch_aot_coll_refresh_fast(vm, t), 0)) return 0;
    int64_t pos = ch_aot_coll_find(cage, t, key, hash);
    *outRet = pos >= 0 ? t->entries[pos].value : CH_ETAG_UNDEFINED;
    return 1;
}

static CH_NOINLINE CH_UNUSED CH_PRESERVE_MOST int ch_aot_coll_has_fast(
    const ChVmState *vm,
    const uint8_t *cage,
    uint64_t callee,
    uint64_t thisVal,
    uint64_t keyArg,
    uint64_t *outRet
) {
    if (__builtin_expect(!ch_is_object(callee), 0)) return 0;
    uint32_t fnOff = ch_as_ptr(callee);
    if (__builtin_expect(fnOff == 0, 0)) return 0;
    ChCellHeader fnHdr;
    memcpy(&fnHdr, cage + fnOff, sizeof(fnHdr));
    if (__builtin_expect(fnHdr.kind != CH_CELL_NATIVE_FN || (fnHdr.flags & CH_FLAG_JSI_HOST_FN) != 0, 0)) {
        return 0;
    }
    if (fnHdr.aux == CH_NATIVE_FAST_WEAKMAP_HAS || fnHdr.aux == CH_NATIVE_FAST_WEAKSET_HAS) {
        const uint32_t collKind = (fnHdr.aux == CH_NATIVE_FAST_WEAKSET_HAS) ? CH_COLL_KIND_WEAKSET : CH_COLL_KIND_WEAKMAP;
        ChCollTable *t = ch_aot_coll_table(vm, cage, thisVal, collKind);
        if (__builtin_expect(t == NULL, 0)) return 0;
        if (!ch_aot_is_weak_key(cage, keyArg)) {
            *outRet = CH_ETAG_FALSE;
            return 1;
        }
        if (__builtin_expect(!ch_aot_coll_refresh_fast(vm, t), 0)) return 0;
        int64_t pos = ch_aot_coll_find(cage, t, keyArg, ch_aot_coll_mix(keyArg));
        *outRet = pos >= 0 ? CH_ETAG_TRUE : CH_ETAG_FALSE;
        return 1;
    }
    if (__builtin_expect(fnHdr.aux != CH_NATIVE_FAST_MAP_HAS && fnHdr.aux != CH_NATIVE_FAST_SET_HAS, 0)) {
        return 0;
    }
    const uint32_t isSet = (fnHdr.aux == CH_NATIVE_FAST_SET_HAS) ? CH_COLL_KIND_SET : CH_COLL_KIND_MAP;
    ChCollTable *t = ch_aot_coll_table(vm, cage, thisVal, isSet);
    if (__builtin_expect(t == NULL, 0)) return 0;
    uint64_t key;
    uint32_t hash;
    int byAddr;
    if (__builtin_expect(!ch_aot_coll_key(vm->cageBase, keyArg, &key, &hash, &byAddr), 0)) return 0;
    if (byAddr && __builtin_expect(!ch_aot_coll_refresh_fast(vm, t), 0)) return 0;
    int64_t pos = ch_aot_coll_find(cage, t, key, hash);
    *outRet = pos >= 0 ? CH_ETAG_TRUE : CH_ETAG_FALSE;
    return 1;
}

static CH_NOINLINE CH_UNUSED CH_PRESERVE_MOST int ch_aot_coll_set_fast(
    ChVmState *vm,
    const uint8_t *cage,
    uint64_t callee,
    uint64_t thisVal,
    uint64_t keyArg,
    uint64_t valArg,
    uint64_t *outRet
) {
    if (__builtin_expect(!ch_is_object(callee), 0)) return 0;
    uint32_t fnOff = ch_as_ptr(callee);
    if (__builtin_expect(fnOff == 0, 0)) return 0;
    ChCellHeader fnHdr;
    memcpy(&fnHdr, cage + fnOff, sizeof(fnHdr));
    if (__builtin_expect(fnHdr.kind != CH_CELL_NATIVE_FN || (fnHdr.flags & CH_FLAG_JSI_HOST_FN) != 0, 0)) {
        return 0;
    }
    if (fnHdr.aux == CH_NATIVE_FAST_WEAKMAP_SET) {
        ChCollTable *t = ch_aot_coll_table(vm, cage, thisVal, CH_COLL_KIND_WEAKMAP);
        if (__builtin_expect(t == NULL || !ch_aot_is_weak_key(cage, keyArg), 0)) return 0;
        if (__builtin_expect(!ch_aot_coll_refresh_fast(vm, t), 0)) return 0;
        uint32_t hash = ch_aot_coll_mix(keyArg);
        int64_t pos = ch_aot_coll_find(cage, t, keyArg, hash);
        if (pos >= 0) {
            t->entries[pos].value = valArg;
            ch_coll_note_store(vm, t, (uint32_t)pos, 0u, valArg);
        } else if (__builtin_expect(!ch_aot_coll_insert_in_cap(vm, t, keyArg, hash, 1, valArg), 0)) {
            return 0;
        }
        *outRet = thisVal;
        return 1;
    }
    if (__builtin_expect(fnHdr.aux != CH_NATIVE_FAST_MAP_SET, 0)) return 0;
    ChCollTable *t = ch_aot_coll_table(vm, cage, thisVal, CH_COLL_KIND_MAP);
    if (__builtin_expect(t == NULL, 0)) return 0;
    uint64_t key;
    uint32_t hash;
    int byAddr;
    if (__builtin_expect(!ch_aot_coll_key(vm->cageBase, keyArg, &key, &hash, &byAddr), 0)) return 0;
    if (byAddr && __builtin_expect(!ch_aot_coll_refresh_fast(vm, t), 0)) return 0;
    int64_t pos = ch_aot_coll_find(cage, t, key, hash);
    if (pos >= 0) {
        t->entries[pos].value = valArg;
        ch_coll_note_store(vm, t, (uint32_t)pos, 0u, valArg);
    } else if (__builtin_expect(!ch_aot_coll_insert_in_cap(vm, t, key, hash, byAddr, valArg), 0)) {
        return 0;
    }
    *outRet = thisVal;
    return 1;
}

static CH_NOINLINE CH_UNUSED CH_PRESERVE_MOST int ch_aot_coll_add_fast(
    ChVmState *vm,
    const uint8_t *cage,
    uint64_t callee,
    uint64_t thisVal,
    uint64_t keyArg,
    uint64_t *outRet
) {
    if (__builtin_expect(!ch_is_object(callee), 0)) return 0;
    uint32_t fnOff = ch_as_ptr(callee);
    if (__builtin_expect(fnOff == 0, 0)) return 0;
    ChCellHeader fnHdr;
    memcpy(&fnHdr, cage + fnOff, sizeof(fnHdr));
    if (__builtin_expect(fnHdr.kind != CH_CELL_NATIVE_FN || (fnHdr.flags & CH_FLAG_JSI_HOST_FN) != 0, 0)) {
        return 0;
    }
    if (fnHdr.aux == CH_NATIVE_FAST_WEAKSET_ADD) {
        ChCollTable *t = ch_aot_coll_table(vm, cage, thisVal, CH_COLL_KIND_WEAKSET);
        if (__builtin_expect(t == NULL || !ch_aot_is_weak_key(cage, keyArg), 0)) return 0;
        if (__builtin_expect(!ch_aot_coll_refresh_fast(vm, t), 0)) return 0;
        uint32_t hash = ch_aot_coll_mix(keyArg);
        int64_t pos = ch_aot_coll_find(cage, t, keyArg, hash);
        if (pos < 0 && __builtin_expect(!ch_aot_coll_insert_in_cap(vm, t, keyArg, hash, 1, CH_ETAG_UNDEFINED), 0)) {
            return 0;
        }
        *outRet = thisVal;
        return 1;
    }
    if (__builtin_expect(fnHdr.aux != CH_NATIVE_FAST_SET_ADD, 0)) return 0;
    ChCollTable *t = ch_aot_coll_table(vm, cage, thisVal, CH_COLL_KIND_SET);
    if (__builtin_expect(t == NULL, 0)) return 0;
    uint64_t key;
    uint32_t hash;
    int byAddr;
    if (__builtin_expect(!ch_aot_coll_key(vm->cageBase, keyArg, &key, &hash, &byAddr), 0)) return 0;
    if (byAddr && __builtin_expect(!ch_aot_coll_refresh_fast(vm, t), 0)) return 0;
    int64_t pos = ch_aot_coll_find(cage, t, key, hash);
    if (pos < 0 && __builtin_expect(!ch_aot_coll_insert_in_cap(vm, t, key, hash, byAddr, CH_ETAG_UNDEFINED), 0)) {
        return 0;
    }
    *outRet = thisVal;
    return 1;
}
#else
static inline int ch_aot_coll_get_fast(
    const ChVmState *vm,
    const uint8_t *cage,
    uint64_t callee,
    uint64_t thisVal,
    uint64_t keyArg,
    uint64_t *outRet
) {
    return vm->aotHelpers->collGetFast(vm, cage, callee, thisVal, keyArg, outRet);
}

static inline int ch_aot_coll_has_fast(
    const ChVmState *vm,
    const uint8_t *cage,
    uint64_t callee,
    uint64_t thisVal,
    uint64_t keyArg,
    uint64_t *outRet
) {
    return vm->aotHelpers->collHasFast(vm, cage, callee, thisVal, keyArg, outRet);
}

static inline int ch_aot_coll_set_fast(
    ChVmState *vm,
    const uint8_t *cage,
    uint64_t callee,
    uint64_t thisVal,
    uint64_t keyArg,
    uint64_t valArg,
    uint64_t *outRet
) {
    return vm->aotHelpers->collSetFast(vm, cage, callee, thisVal, keyArg, valArg, outRet);
}

static inline int ch_aot_coll_add_fast(
    ChVmState *vm,
    const uint8_t *cage,
    uint64_t callee,
    uint64_t thisVal,
    uint64_t keyArg,
    uint64_t *outRet
) {
    return vm->aotHelpers->collAddFast(vm, cage, callee, thisVal, keyArg, outRet);
}
#endif /* !defined(CH_AOT_MODULE) */

#if !defined(__swift__)
#if !defined(CH_AOT_MODULE)
extern CH_PRESERVE_MOST_HIDDEN int ch_aot_array_index_of_fast(
    ChVmState *vm, uint64_t thisVal, uint64_t search, uint64_t *outVal);
extern CH_PRESERVE_MOST_HIDDEN int ch_aot_array_includes_fast(
    ChVmState *vm, uint64_t thisVal, uint64_t search, uint64_t *outVal);
extern CH_PRESERVE_MOST_HIDDEN int ch_aot_regexp_test_fast(
    ChVmState *vm, uint64_t thisVal, uint64_t arg0, uint64_t *outVal);
extern CH_PRESERVE_MOST_HIDDEN int ch_aot_regexp_exec_fast(
    ChVmState *vm, uint64_t thisVal, uint64_t arg0, int discardResult, uint64_t *outVal);
extern CH_PRESERVE_MOST_HIDDEN int ch_aot_str_replace_fast(
    ChVmState *vm, uint64_t thisVal, uint64_t arg0, uint64_t arg1, int discardResult, uint64_t *outVal);
extern CH_PRESERVE_MOST_HIDDEN int ch_aot_verify_shape_view_cold(
    ChVmState *vm, const ChFuncMeta *fm, ChPic4 *ics, uint32_t epoch,
    uint32_t siteKey, uint32_t objOff, uint32_t shapeId, uint32_t inlineCap,
    const uint64_t *icSlotsPacked, uint32_t count);
extern CH_PRESERVE_MOST_HIDDEN int ch_aot_array_join_fast(
    ChVmState *vm, uint64_t thisVal, const uint64_t *args, uint32_t argc, uint64_t *outVal);
#else
static inline int ch_aot_array_index_of_fast(
    ChVmState *vm, uint64_t thisVal, uint64_t search, uint64_t *outVal
) {
    return vm->aotHelpers->arrayIndexOf(vm, thisVal, search, outVal);
}
static inline int ch_aot_array_includes_fast(
    ChVmState *vm, uint64_t thisVal, uint64_t search, uint64_t *outVal
) {
    return vm->aotHelpers->arrayIncludes(vm, thisVal, search, outVal);
}
static inline int ch_aot_regexp_test_fast(
    ChVmState *vm, uint64_t thisVal, uint64_t arg0, uint64_t *outVal
) {
    return vm->aotHelpers->regExpTest(vm, thisVal, arg0, outVal);
}
static inline int ch_aot_regexp_exec_fast(
    ChVmState *vm, uint64_t thisVal, uint64_t arg0, int discardResult, uint64_t *outVal
) {
    return vm->aotHelpers->regExpExec(vm, thisVal, arg0, discardResult, outVal);
}
static inline int ch_aot_str_replace_fast(
    ChVmState *vm, uint64_t thisVal, uint64_t arg0, uint64_t arg1, int discardResult, uint64_t *outVal
) {
    return vm->aotHelpers->strReplace(vm, thisVal, arg0, arg1, discardResult, outVal);
}
static inline int ch_aot_verify_shape_view_cold(
    ChVmState *vm, const ChFuncMeta *fm, ChPic4 *ics, uint32_t epoch,
    uint32_t siteKey, uint32_t objOff, uint32_t shapeId, uint32_t inlineCap,
    const uint64_t *icSlotsPacked, uint32_t count
) {
    return vm->aotHelpers->verifyShapeView(vm, fm, ics, epoch, siteKey, objOff, shapeId, inlineCap, icSlotsPacked, count);
}
static inline int ch_aot_array_join_fast(
    ChVmState *vm, uint64_t thisVal, const uint64_t *args, uint32_t argc, uint64_t *outVal
) {
    return vm->aotHelpers->arrayJoin(vm, thisVal, args, argc, outVal);
}
#endif /* !defined(CH_AOT_MODULE) */

/* Hot inline guard for a planned multi-field shape view. Verifies `objVal` is a CH_CELL_OBJECT
 * with acceptable flags and checks vm->shapeViewCache; on cache miss, calls the outlined pure-C
 * verifier against the group's warmed PICs / megamorphic caches (zero Swift calls).
 * On hit, writes `*outOff` and `*outFlags` and returns 1. */
CH_AOT_INLINE int ch_aot_shape_view_check(
    ChVmState *vm,
    const ChFuncMeta *fm,
    const uint8_t *cage,
    ChPic4 *ics,
    uint32_t epoch,
    uint32_t siteKey,
    uint64_t objVal,
    uint8_t badFlags,
    const uint64_t *icSlotsPacked,
    uint32_t count,
    uint32_t *outOff,
    uint8_t *outFlags
) {
    if (__builtin_expect(ch_is_object(objVal), 1)) {
        uint32_t off = ch_as_ptr(objVal);
        if (__builtin_expect(off != 0u, 1)) {
            ChCellHeader hdr;
            memcpy(&hdr, cage + off, sizeof(hdr));
            if (__builtin_expect(hdr.kind == CH_CELL_OBJECT && (hdr.flags & badFlags) == 0u, 1)) {
                uint32_t sh = hdr.extra;
                if (__builtin_expect(sh != 0u, 1)) {
                    const ChShapeViewEntry *svc = vm->shapeViewCache;
                    if (__builtin_expect(svc != NULL, 1)) {
                        const ChShapeViewEntry *e = &svc[CH_SHAPE_VIEW_INDEX(siteKey)];
                        if (__builtin_expect(e->siteKey == siteKey && e->epoch == epoch &&
                                             (e->shapeId == sh || e->shapeId2 == sh), 1)) {
                            *outOff = off;
                            *outFlags = hdr.flags;
                            return 1;
                        }
                    }
                    if (ch_aot_verify_shape_view_cold(vm, fm, ics, epoch, siteKey, off, sh, hdr.aux, icSlotsPacked, count)) {
                        *outOff = off;
                        *outFlags = hdr.flags;
                        return 1;
                    }
                }
            }
        }
    }
    *outOff = 0u;
    *outFlags = 0u;
    return 0;
}

/* Return-value Scalar Replacement of Aggregates (SRA) runtime helpers for fixed-layout
 * 2-to-4-field numeric constructors. Pure C checks against warmed constructor/method PICs;
 * zero heap allocations, zero raw cage pointers stored across safepoints. */
typedef struct ChSraTuple {
    uint64_t ctor;    /* GC-rooted constructor closure (mirrored into caller register r<dst>) */
    uint32_t shape;   /* Verified final instance shapeId */
    uint32_t epoch;   /* vm->picEpoch when verified */
    uint32_t layout;  /* 1-based SraCtorLayout.layoutId (0 = inactive) */
    double f[4];      /* Unboxed IEEE-754 field values */
} ChSraTuple;

/* Verify that a fresh object with prototype `objProto` executing `count` straight-line
 * `this.prop_i = val_i` assignments via `ics[icIdxs[i]]` transitions cleanly from shape 0
 * to `*outFinalShape` via CH_PIC_ADD_INLINE_PROTO (matching `objProto`) or CH_PIC_ADD_INLINE
 * with slot == i, proving no prototype setters or non-data descriptors exist. */
CH_AOT_INLINE int ch_aot_sra_verify_init_ics(
    uint32_t epoch,
    uint32_t objProto,
    const ChPic4 *ics,
    const uint16_t *icIdxs,
    uint32_t count,
    uint32_t *outFinalShape
) {
    uint32_t sh = 0u;
    const uint32_t protoKE = (epoch << 8) | CH_PIC_ADD_INLINE_PROTO;
    const uint32_t plainKE = (epoch << 8) | CH_PIC_ADD_INLINE;
    for (uint32_t i = 0u; i < count; i++) {
        const ChPic4 *pic = &ics[icIdxs[i]];
        const ChPicEntry *e = &pic->entries[0];
        if (__builtin_expect(e->shapeId != sh, 0)) {
            int found = 0;
            for (int k = 1; k < 4; k++) {
                e = &pic->entries[k];
                if (e->shapeId == sh) { found = 1; break; }
                if ((e->kindEpoch & 0xffu) == CH_PIC_EMPTY) return 0;
            }
            if (!found) return 0;
        }
        uint32_t ke = e->kindEpoch;
        if (__builtin_expect(ke == protoKE && e->aux == objProto, 1)) {
            if (__builtin_expect(CH_PIC_ADD_PROTO_SLOT(e->slot) != i, 0)) return 0;
            sh = CH_PIC_ADD_PROTO_SHAPE(e->slot);
        } else if (ke == plainKE) {
            if (__builtin_expect(e->slot != i, 0)) return 0;
            sh = e->aux;
        } else {
            return 0;
        }
    }
    *outFinalShape = sh;
    return sh != 0u;
}

/* Verify that `count` post-construct `res.prop_i = val_i` stores via `ics[icIdxs[i]]` hit
 * CH_PIC_OWN_INLINE at `shapeId` and `expectedSlots[i]`. */
CH_AOT_INLINE int ch_aot_sra_verify_own_ics(
    uint32_t epoch,
    uint32_t shapeId,
    const ChPic4 *ics,
    const uint16_t *icIdxs,
    const uint8_t *expectedSlots,
    uint32_t count
) {
    const uint32_t ownKE = (epoch << 8) | CH_PIC_OWN_INLINE;
    for (uint32_t i = 0u; i < count; i++) {
        const ChPic4 *pic = &ics[icIdxs[i]];
        const ChPicEntry *e = &pic->entries[0];
        if (__builtin_expect(e->shapeId != shapeId, 0)) {
            int found = 0;
            for (int k = 1; k < 4; k++) {
                e = &pic->entries[k];
                if (e->shapeId == shapeId) { found = 1; break; }
                if ((e->kindEpoch & 0xffu) == CH_PIC_EMPTY) return 0;
            }
            if (!found) return 0;
        }
        if (__builtin_expect(e->kindEpoch != ownKE || e->slot != (uint32_t)expectedSlots[i], 0)) return 0;
    }
    return 1;
}

/* Resolve a method on a virtualized SRA instance without constructing it: reads the
 * GC-rooted constructor closure's `.prototype` (`_cl.env`) and checks `CH_PIC_PROTO_METHOD`
 * at `(shapeId, objProto, epoch)` in `ic` (or `vm->megaGetCache`). */
CH_AOT_INLINE int ch_aot_sra_resolve_method(
    const ChVmState *vm,
    const uint8_t *cage,
    uint32_t epoch,
    uint32_t sraEpoch,
    uint32_t shapeId,
    uint64_t ctorVal,
    const ChPic4 *ic,
    uint64_t *outCallee
) {
    if (__builtin_expect(epoch != sraEpoch || !ch_is_closure(ctorVal), 0)) return 0;
    uint32_t clOff = ch_as_ptr(ctorVal);
    if (__builtin_expect(clOff == 0u, 0)) return 0;
    ChClosureCell cl;
    memcpy(&cl, cage + clOff, sizeof(cl));
    uint32_t objProto = cl.env;
    if (__builtin_expect(objProto == 0u, 0)) return 0;
    const uint32_t pmKE = (epoch << 8) | CH_PIC_PROTO_METHOD;
    const ChPicEntry *e = &ic->entries[0];
    if (__builtin_expect(e->shapeId != shapeId, 0)) {
        if (e->shapeId == CH_PIC_MEGA_SENTINEL && (e->kindEpoch >> 8) == epoch) {
            const uint32_t gAtom = e->slot;
            const ChMegaGetEntry *me = &vm->megaGetCache[CH_MEGA_GET_INDEX(shapeId, gAtom)];
            if (__builtin_expect(me->shapeId == shapeId && me->atomId == gAtom &&
                                 me->kindEpoch == pmKE && me->aux == objProto, 1)) {
                *outCallee = CH_PTAG_CLOSURE | (uint64_t)me->slot;
                return 1;
            }
            return 0;
        }
        for (int k = 1; k < 4; k++) {
            e = &ic->entries[k];
            if (e->shapeId == shapeId) goto found_sm;
            if ((e->kindEpoch & 0xffu) == CH_PIC_EMPTY) return 0;
        }
        return 0;
    }
found_sm:;
    if (__builtin_expect(e->kindEpoch == pmKE && e->aux == objProto, 1)) {
        *outCallee = CH_PTAG_CLOSURE | (uint64_t)e->slot;
        return 1;
    }
    return 0;
}

/* Cold out-of-line fallback when fast nursery SRA materialization returns CH_ETAG_EMPTY.
 * Optional `ioExtraRoot` roots a C-local JSValue (such as a resolved CALL_METHOD `_callee`)
 * across GC in `constructGeneric`. */
static CH_NOINLINE CH_COLD CH_UNUSED int32_t ch_aot_sra_mat_slow(
    ChVmState *vm,
    ChCallFrame *fp,
    uint32_t nregs,
    const ChSraTuple *t,
    uint64_t ctorVal,
    uint32_t argc,
    uint64_t *ioExtraRoot,
    uint64_t *outObj
) {
    uint64_t args[4] = {
        ch_f64_to_u64(t->f[0]),
        ch_f64_to_u64(t->f[1]),
        ch_f64_to_u64(t->f[2]),
        ch_f64_to_u64(t->f[3])
    };
    if (ioExtraRoot != NULL) {
        ChRootBlock rb;
        rb.prev = vm->cRootChain;
        rb.vals = ioExtraRoot;
        rb.count = 1u;
        rb.pad = 0u;
        vm->cRootChain = &rb;
        int32_t st = vm->aotHelpers->constructGeneric(vm, fp, nregs, ctorVal, args, argc, outObj);
        vm->cRootChain = rb.prev;
        return st;
    }
    return vm->aotHelpers->constructGeneric(vm, fp, nregs, ctorVal, args, argc, outObj);
}
#endif /* !defined(__swift__) */
static inline int ch_aot_regexp_literal_fast(
    ChVmState *vm, uint64_t patVal, uint64_t flgVal, uint64_t *outVal
) {
    if (__builtin_expect(vm->gcStress != 0 || vm->regExpFastCache == NULL ||
            vm->regExpCacheEpoch != vm->majorGCs ||
            vm->regExpShapeId == 0u || vm->regexpProto == 0u ||
            !ch_is_string(patVal) || !ch_is_string(flgVal), 0)) {
        return 0;
    }
    const uint32_t patOff = ch_as_ptr(patVal);
    const uint32_t flgOff = ch_as_ptr(flgVal);
    if (__builtin_expect(patOff == 0u || flgOff == 0u, 0)) return 0;
    uint8_t *cage = vm->cageBase;
    ChCellHeader patHdr, flgHdr;
    memcpy(&patHdr, cage + patOff, sizeof(patHdr));
    memcpy(&flgHdr, cage + flgOff, sizeof(flgHdr));
    if (__builtin_expect(((patHdr.flags & flgHdr.flags) & CH_FLAG_OLD_GEN) == 0u, 0)) return 0;
    const uint32_t base = (((patOff * 2654435761u) ^ (flgOff * 2246822519u)) >> 20) & (CH_REGEXP_FAST_CACHE_MASK & ~1u);
    uint32_t hitIdx;
    const ChRegExpFastEntry *e0 = &vm->regExpFastCache[base];
    if (e0->patOff == patOff && e0->flgOff == flgOff && e0->nativeRegex != NULL) {
        hitIdx = base;
    } else {
        const ChRegExpFastEntry *e1 = &vm->regExpFastCache[base | 1u];
        if (__builtin_expect(e1->patOff == patOff && e1->flgOff == flgOff && e1->nativeRegex != NULL, 1)) {
            hitIdx = base | 1u;
        } else {
            return 0;
        }
    }
    const uint32_t objSize = (uint32_t)((sizeof(ChObjectCell) + 4u * 4u + 7u) & ~7u);
    const uint32_t objOff = vm->nurseryPtr;
    if (__builtin_expect(objOff + objSize > vm->nurseryEnd || objOff + objSize < objOff, 0)) return 0;
    vm->nurseryPtr = objOff + objSize;
    ChObjectCell oc = { { CH_CELL_OBJECT, vm->allocFlags, 4u, vm->regExpShapeId }, 0u, vm->regexpProto };
    memcpy(cage + objOff, &oc, sizeof(oc));
    const uint32_t slots[4] = {
        patOff | CH_STAG_STRING,
        flgOff | CH_STAG_STRING,
        CH_STAG_SMI,
        (hitIdx << 3) | CH_STAG_SMI
    };
    memcpy(cage + objOff + sizeof(ChObjectCell), slots, sizeof(slots));
    *outVal = CH_PTAG_OBJECT | (uint64_t)objOff;
    return 1;
}

static inline int ch_obj_rest_fast(ChVmState *vm, uint64_t srcVal, uint64_t exclVal, uint64_t *outVal) {
    if (__builtin_expect(vm->gcStress != 0 || vm->objRestCache == NULL || vm->objectProto == 0, 0)) return 0;
    if (__builtin_expect(!ch_is_object(srcVal) || !ch_is_object(exclVal), 0)) return 0;
    uint32_t srcOff = ch_as_ptr(srcVal);
    uint32_t exclOff = ch_as_ptr(exclVal);
    if (__builtin_expect(srcOff == 0 || exclOff == 0, 0)) return 0;
    uint8_t *cage = vm->cageBase;
    ChObjectCell srcOc;
    memcpy(&srcOc, cage + srcOff, sizeof(srcOc));
    if (__builtin_expect(srcOc.header.kind != CH_CELL_OBJECT ||
            (srcOc.header.flags & (CH_FLAG_ARGUMENTS | CH_FLAG_NATIVE_STATE)) != 0, 0)) return 0;
    ChArrayCell exclAc;
    memcpy(&exclAc, cage + exclOff, sizeof(exclAc));
    if (__builtin_expect(exclAc.header.kind != CH_CELL_ARRAY ||
            (exclAc.header.flags & CH_FLAG_ARRAY_HAS_PROPS) != 0 ||
            exclAc.header.aux != CH_ELEM_PACKED_SV, 0)) return 0;
    uint32_t exclCount = exclAc.header.extra;
    if (__builtin_expect(exclCount > CH_OBJ_REST_MAX_EXCL, 0)) return 0;
    uint32_t exclAtoms[CH_OBJ_REST_MAX_EXCL];
    if (exclCount > 0u) {
        if (__builtin_expect(exclAc.storage == 0u, 0)) return 0;
        uint32_t slen;
        memcpy(&slen, cage + exclAc.storage + offsetof(ChSmallValueArrayCell, len), 4);
        if (__builtin_expect(slen < exclCount, 0)) return 0;
        for (uint32_t i = 0u; i < exclCount; i++) {
            uint32_t ksv;
            memcpy(&ksv, cage + exclAc.storage + sizeof(ChSmallValueArrayCell) + (size_t)i * 4u, 4);
            if (__builtin_expect((ksv & CH_STAG_MASK) != CH_STAG_STRING, 0)) return 0;
            uint32_t kOff = ksv & ~7u;
            if (__builtin_expect(kOff == 0u, 0)) return 0;
            ChStringInlineCell ks;
            memcpy(&ks, cage + kOff, sizeof(ks));
            if (__builtin_expect(ks.header.kind != CH_CELL_STRING_INLINE ||
                    (ks.header.flags & CH_FLAG_ASCII) == 0u ||
                    ks.header.extra == 0u || ks.pad == 0u, 0)) return 0;
            exclAtoms[i] = ks.pad;
        }
    }
    uint32_t srcShape = srcOc.header.extra;
    const ChObjRestEntry *e = &vm->objRestCache[ch_obj_rest_hash(srcShape, exclAtoms, exclCount)];
    if (__builtin_expect(e->valid == 0 || e->srcShapeId != srcShape ||
            e->exclCount != exclCount || e->epoch != vm->picEpoch, 0)) {
        return 0;
    }
    for (uint32_t i = 0u; i < exclCount; i++) {
        if (__builtin_expect(e->exclAtoms[i] != exclAtoms[i], 0)) return 0;
    }
    uint32_t numCopy = e->numCopy;
    uint32_t cap = e->dstInlineCap;
    uint32_t srcInline = srcOc.header.aux;
    uint32_t srcOvLen = 0u;
    if (srcOc.overflow != 0u) {
        memcpy(&srcOvLen, cage + srcOc.overflow + offsetof(ChSmallValueArrayCell, len), 4);
    }
    uint32_t copySvs[CH_OBJ_REST_MAX_COPY];
    for (uint32_t i = 0u; i < numCopy; i++) {
        uint32_t sSlot = e->srcSlots[i];
        uint32_t sv;
        if (sSlot < srcInline) {
            memcpy(&sv, cage + srcOff + sizeof(ChObjectCell) + (size_t)sSlot * 4u, 4);
        } else {
            uint32_t oi = sSlot - srcInline;
            if (__builtin_expect(srcOc.overflow == 0u || oi >= srcOvLen, 0)) return 0;
            memcpy(&sv, cage + srcOc.overflow + sizeof(ChSmallValueArrayCell) + (size_t)oi * 4u, 4);
        }
        uint32_t tag = sv & CH_STAG_MASK;
        if (__builtin_expect(sv == CH_SV_EMPTY, 0)) return 0;
        if (tag == CH_STAG_OBJECT && (sv & ~7u) != 0) {
            ChCellHeader vh;
            memcpy(&vh, cage + (sv & ~7u), sizeof(vh));
            if (__builtin_expect(vh.kind == CH_CELL_ACCESSOR, 0)) return 0;
        }
        copySvs[i] = sv;
    }
    uint32_t sz = (uint32_t)(((sizeof(ChObjectCell) + (size_t)cap * 4u) + 7u) & ~7u);
    uint32_t dstOff = vm->nurseryPtr;
    uint32_t next = dstOff + sz;
    if (__builtin_expect(next > vm->nurseryEnd || next < dstOff, 0)) return 0;
    vm->nurseryPtr = next;
    ChObjectCell dstCell = { { CH_CELL_OBJECT, vm->allocFlags, (uint16_t)cap, e->dstShapeId }, 0, vm->objectProto };
    memcpy(cage + dstOff, &dstCell, sizeof(dstCell));
    uint8_t *dstSlots = cage + dstOff + sizeof(ChObjectCell);
    for (uint32_t i = 0u; i < numCopy; i++) {
        uint32_t sv = copySvs[i];
        if (__builtin_expect((sv & CH_STAG_MASK) == CH_STAG_BOXED_DOUBLE, 0)) {
            uint32_t boff = sv & ~7u;
            ChCellHeader bh;
            memcpy(&bh, cage + boff, sizeof(bh));
            if ((bh.flags & CH_FLAG_BOXED_OWNED) != 0) {
                bh.flags &= (uint8_t)~CH_FLAG_BOXED_OWNED;
                memcpy(cage + boff, &bh, sizeof(bh));
            }
        }
        memcpy(dstSlots + (size_t)i * 4u, &sv, 4);
    }
    for (uint32_t i = numCopy; i < cap; i++) {
        uint32_t undef = CH_SV_UNDEFINED;
        memcpy(dstSlots + (size_t)i * 4u, &undef, 4);
    }
    *outVal = CH_PTAG_OBJECT | (uint64_t)dstOff;
    return 1;
}

static inline int ch_aot_array_is_array_fast(const ChVmState *vm, const uint8_t *cage, uint64_t v, uint64_t *outVal) {
    if (!ch_is_object(v)) {
        *outVal = CH_ETAG_FALSE;
        return 1;
    }
    uint32_t off = ch_as_ptr(v);
    if (__builtin_expect(off == 0, 0)) return 0;
    ChCellHeader hdr;
    memcpy(&hdr, cage + off, sizeof(hdr));
    if (hdr.kind == CH_CELL_ARRAY) {
        *outVal = CH_ETAG_TRUE;
        return 1;
    }
    if (hdr.kind == CH_CELL_PROXY || vm->allFunctionProtoCount != 0) return 0;
    *outVal = (off == vm->arrayProto) ? CH_ETAG_TRUE : CH_ETAG_FALSE;
    return 1;
}

static inline int ch_aot_get_array_iter(ChVmState *vm, uint64_t target, uint64_t *outVal) {
    if (__builtin_expect(!ch_is_object(target) || vm->gcStress != 0 || vm->hasFuelLimit != 0 || vm->arrayIterShape == 0 ||
                         vm->arrayIterProto == 0 || vm->arrayProto == 0 || vm->pristineArrayProtoIterSlot == UINT32_MAX, 0)) {
        return 0;
    }
    uint8_t *cage = vm->cageBase;
    uint32_t tOff = ch_as_ptr(target);
    if (__builtin_expect(tOff == 0, 0)) return 0;
    ChArrayCell ac;
    memcpy(&ac, cage + tOff, sizeof(ac));
    if (__builtin_expect(ac.header.kind != CH_CELL_ARRAY || (ac.header.flags & CH_FLAG_ARRAY_HAS_PROPS) != 0 || ac.proto != vm->arrayProto, 0)) {
        return 0;
    }
    ChObjectCell ap;
    memcpy(&ap, cage + vm->arrayProto, sizeof(ap));
    if (__builtin_expect(ap.header.extra != vm->pristineArrayProtoShape, 0)) return 0;
    uint32_t iterSlot = vm->pristineArrayProtoIterSlot;
    uint32_t iterSv;
    if (iterSlot < ap.header.aux) {
        memcpy(&iterSv, cage + vm->arrayProto + sizeof(ChObjectCell) + (size_t)iterSlot * 4u, 4);
    } else {
        if (ap.overflow == 0) return 0;
        ChSmallValueArrayCell ov;
        memcpy(&ov, cage + ap.overflow, sizeof(ov));
        if (iterSlot - ap.header.aux >= ov.header.extra) return 0;
        memcpy(&iterSv, cage + ap.overflow + sizeof(ChSmallValueArrayCell) + (size_t)(iterSlot - ap.header.aux) * 4u, 4);
    }
    if (__builtin_expect(ch_aot_unpack_sv(cage, iterSv) != vm->argsValuesFn, 0)) return 0;
    uint32_t itSize = (uint32_t)((sizeof(ChObjectCell) + 4u * 4u + 7u) & ~7u);
    uint32_t itOff = vm->nurseryPtr;
    if (__builtin_expect(itOff + itSize > vm->nurseryEnd || itOff + itSize < itOff, 0)) return 0;
    vm->nurseryPtr = itOff + itSize;
    ChObjectCell ic = { { CH_CELL_OBJECT, vm->allocFlags, 4u, vm->arrayIterShape }, 0, vm->arrayIterProto };
    memcpy(cage + itOff, &ic, sizeof(ic));
    const uint32_t slots[4] = { tOff | CH_STAG_OBJECT, CH_STAG_SMI, (1u << 3) | CH_STAG_SMI, CH_SV_UNDEFINED };
    memcpy(cage + itOff + sizeof(ChObjectCell), slots, sizeof(slots));
    *outVal = CH_PTAG_OBJECT | (uint64_t)itOff;
    return 1;
}

static inline int ch_aot_array_iter_close(const ChVmState *vm, uint64_t iterVal) {
    if (__builtin_expect(!ch_is_object(iterVal) || vm->arrayIterShape == 0 || vm->pristineArrayIterProtoShape == 0 ||
                         vm->pristineIteratorProtoShape == 0 || vm->arrayIterProto == 0 || vm->objectProto == 0, 0)) {
        return 0;
    }
    const uint8_t *cage = vm->cageBase;
    uint32_t off = ch_as_ptr(iterVal);
    if (__builtin_expect(off == 0, 0)) return 0;
    ChObjectCell it, aip, ip, op;
    memcpy(&it, cage + off, sizeof(it));
    if (__builtin_expect(it.header.kind != CH_CELL_OBJECT || it.header.extra != vm->arrayIterShape || it.proto != vm->arrayIterProto, 0)) return 0;
    memcpy(&aip, cage + it.proto, sizeof(aip));
    if (__builtin_expect(aip.header.extra != vm->pristineArrayIterProtoShape || aip.proto == 0, 0)) return 0;
    memcpy(&ip, cage + aip.proto, sizeof(ip));
    if (__builtin_expect(ip.header.extra != vm->pristineIteratorProtoShape || ip.proto != vm->objectProto, 0)) return 0;
    memcpy(&op, cage + vm->objectProto, sizeof(op));
    return op.header.extra == vm->pristineObjectProtoShape && op.proto == 0;
}

/* Zero-allocation fused iterator step for AOT `for..of` loops (identical semantics to
 * ch_interp_array_iter_step: returns 1 when done, 0 with *outVal set for an element, -1 on fallback).
 * The values and keys of arrays are inline, and chamois_iter_step does the other native iterators. */
static inline int ch_aot_array_iter_step(ChVmState *vm, uint64_t helper, uint64_t iterVal, uint64_t next, uint64_t *outVal) {
    if (__builtin_expect(vm->hasFuelLimit != 0 || vm->arrayIterShape == 0 || !ch_is_object(helper) ||
                         !ch_is_object(next) || !ch_is_object(iterVal), 0)) {
        return -1;
    }
    uint8_t *cage = vm->cageBase;
    uint32_t hOff = ch_as_ptr(helper), nOff = ch_as_ptr(next), itOff = ch_as_ptr(iterVal);
    if (__builtin_expect(hOff == 0 || nOff == 0 || itOff == 0, 0)) return -1;
    ChCellHeader hh, nh, ih;
    memcpy(&hh, cage + hOff, sizeof(hh));
    memcpy(&nh, cage + nOff, sizeof(nh));
    if (__builtin_expect(hh.kind != CH_CELL_NATIVE_FN || (hh.flags & CH_FLAG_JSI_HOST_FN) != 0 || hh.aux != CH_NATIVE_FAST_ITER_STEP ||
                         nh.kind != CH_CELL_NATIVE_FN || (nh.flags & CH_FLAG_JSI_HOST_FN) != 0, 0)) {
        return -1;
    }
    if (nh.aux != CH_NATIVE_FAST_ARRAY_ITER_NEXT) return vm->aotHelpers->iterStep(vm, helper, iterVal, next, outVal);
    memcpy(&ih, cage + itOff, sizeof(ih));
    if (__builtin_expect(ih.kind != CH_CELL_OBJECT || ih.extra != vm->arrayIterShape || ih.aux < 3u, 0)) return -1;
    uint32_t it[3];
    memcpy(it, cage + itOff + sizeof(ChObjectCell), sizeof(it));
    if (__builtin_expect((it[1] & CH_STAG_MASK) != CH_STAG_SMI || (it[1] & 0x80000000u) != 0 ||
                         (it[2] & CH_STAG_MASK) != CH_STAG_SMI || (it[2] >> 3) > 1u, 0)) {
        return vm->aotHelpers->iterStep(vm, helper, iterVal, next, outVal);
    }
    if (it[0] == CH_SV_UNDEFINED) return 1;
    if (__builtin_expect((it[0] & CH_STAG_MASK) != CH_STAG_OBJECT, 0)) return -1;
    uint32_t tOff = it[0] & ~CH_STAG_MASK;
    if (__builtin_expect(tOff == 0, 0)) return -1;
    ChArrayCell ac;
    memcpy(&ac, cage + tOff, sizeof(ac));
    if (__builtin_expect(ac.header.kind != CH_CELL_ARRAY, 0)) return vm->aotHelpers->iterStep(vm, helper, iterVal, next, outVal);
    uint32_t index = it[1] >> 3;
    if (index >= ac.header.extra) {
        uint32_t undef = CH_SV_UNDEFINED;
        memcpy(cage + itOff + sizeof(ChObjectCell), &undef, 4);
        return 1;
    }
    if (__builtin_expect(index >= 268435455u, 0)) return -1;
    uint64_t v;
    if ((it[2] >> 3) == 0) {
        v = ch_f64_to_u64_nonan((double)index);
    } else {
        if (__builtin_expect(ac.storage == 0, 0)) return -1;
        if (ac.header.aux == CH_ELEM_PACKED_DOUBLE) {
            uint32_t dlen;
            memcpy(&dlen, cage + ac.storage + offsetof(ChDoubleArrayCell, len), 4);
            if (__builtin_expect(index >= dlen, 0)) return -1;
            double d;
            memcpy(&d, cage + ac.storage + sizeof(ChDoubleArrayCell) + (size_t)index * 8u, 8);
            v = ch_f64_to_u64(d);
        } else {
            uint32_t slen;
            memcpy(&slen, cage + ac.storage + offsetof(ChSmallValueArrayCell, len), 4);
            if (__builtin_expect(index >= slen, 0)) return -1;
            uint32_t sv;
            memcpy(&sv, cage + ac.storage + sizeof(ChSmallValueArrayCell) + (size_t)index * 4u, 4);
            if (__builtin_expect(sv == CH_SV_EMPTY, 0)) return -1;
            v = ch_aot_unpack_sv(cage, sv);
        }
    }
    uint32_t nextIdx = ((index + 1u) << 3) | CH_STAG_SMI;
    memcpy(cage + itOff + sizeof(ChObjectCell) + 4u, &nextIdx, 4);
    *outVal = v;
    return 0;
}

/* The state of a for-of loop. The interpreter keeps it in the register `s` of the loop (the result of the CALL
 * of a step, which only the two GET_PROPs of the step read) while the body runs, and AOT code in a local
 * variable. It says that the last step was a step of a native iterator with the builtin `next`, and what the
 * next step must do. No script value is equal to one of these values, and the registers of the loop do not
 * change, so the step at the end of the body needs no second check of `helper` and `next`. */
#define CH_FOR_OF_NONE        CH_ETAG_UNDEFINED
#define CH_FOR_OF_ARRAY       (CH_ETAG_EMPTY | 1u) /* the values of an array */
#define CH_FOR_OF_COLL_KEYS   (CH_ETAG_EMPTY | 2u) /* the keys of a Map, or the values of a Set */
#define CH_FOR_OF_COLL_VALUES (CH_ETAG_EMPTY | 3u) /* the values of a Map */
#define CH_FOR_OF_ENTRIES     (CH_ETAG_EMPTY | 4u) /* the [key, value] arrays of a Map */
#define CH_FOR_OF_GEN         (CH_ETAG_EMPTY | 5u) /* the values of a generator (only in the interpreter) */
#define CH_FOR_OF_OTHER       (CH_ETAG_EMPTY | 6u) /* all other native iterators (only in AOT code) */
/* The results of a step in AOT code that are no value: the iterator is done, or the step at the start of the
 * loop must run. */
#define CH_FOR_OF_DONE        (CH_ETAG_EMPTY | 7u)
#define CH_FOR_OF_STOP        (CH_ETAG_EMPTY | 8u)

/* The state of a loop in AOT code after a step of the native iterator `iterVal` that gave a value. */
static inline uint64_t ch_aot_for_of_state(const ChVmState *vm, const uint8_t *cage, uint64_t iterVal) {
    const uint32_t off = ch_as_ptr(iterVal);
    uint32_t shape, it[3];
    memcpy(&shape, cage + off + offsetof(ChCellHeader, extra), 4);
    memcpy(it, cage + off + sizeof(ChObjectCell), sizeof(it));
    const uint32_t kind = it[2] >> 3;
    if (shape == vm->arrayIterShape) {
        return kind == 1u && cage[it[0] & ~CH_STAG_MASK] == CH_CELL_ARRAY ? CH_FOR_OF_ARRAY : CH_FOR_OF_OTHER;
    }
    if (shape == vm->mapIterShape) return kind == 0u ? CH_FOR_OF_COLL_KEYS : kind == 1u ? CH_FOR_OF_COLL_VALUES : CH_FOR_OF_ENTRIES;
    return shape == vm->setIterShape && kind < 2u ? CH_FOR_OF_COLL_KEYS : CH_FOR_OF_OTHER;
}

/* The next step of a for-of loop with CH_FOR_OF_ARRAY: the value, CH_FOR_OF_DONE, or CH_FOR_OF_STOP with nothing
 * changed. The checks are those of ch_interp_for_of_array. */
// @ref LLP 0003#for-of-loops-in-the-interpreter -- the checks that script code can make false during the body
static inline __attribute__((always_inline)) uint64_t ch_aot_for_of_array(const ChVmState *vm, uint8_t *cage, uint64_t iterVal) {
    const uint32_t itOff = ch_as_ptr(iterVal);
    uint32_t shape, it[2];
    memcpy(&shape, cage + itOff + offsetof(ChCellHeader, extra), 4);
    memcpy(it, cage + itOff + sizeof(ChObjectCell), sizeof(it));
    if (__builtin_expect(shape != vm->arrayIterShape || (it[0] & CH_STAG_MASK) != CH_STAG_OBJECT ||
                         (it[1] & (0x80000000u | CH_STAG_MASK)) != CH_STAG_SMI || vm->hasFuelLimit != 0, 0)) {
        return CH_FOR_OF_STOP;
    }
    ChArrayCell ac;
    memcpy(&ac, cage + it[0], sizeof(ac));
    const uint32_t index = it[1] >> 3;
    if (__builtin_expect(index >= ac.header.extra, 0)) {
        const uint32_t undef = CH_SV_UNDEFINED;
        memcpy(cage + itOff + sizeof(ChObjectCell), &undef, 4);
        return CH_FOR_OF_DONE;
    }
    if (__builtin_expect(index >= 268435455u || ac.storage == 0u, 0)) return CH_FOR_OF_STOP;
    uint32_t len;
    memcpy(&len, cage + ac.storage + offsetof(ChSmallValueArrayCell, len), 4);
    if (__builtin_expect(index >= len, 0)) return CH_FOR_OF_STOP;
    const uint32_t nextIdx = it[1] + (1u << 3);
    if (ac.header.aux == CH_ELEM_PACKED_DOUBLE) {
        double d;
        memcpy(&d, cage + ac.storage + sizeof(ChDoubleArrayCell) + (size_t)index * 8u, 8);
        memcpy(cage + itOff + sizeof(ChObjectCell) + 4u, &nextIdx, 4);
        return ch_f64_to_u64(d);
    }
    uint32_t sv;
    memcpy(&sv, cage + ac.storage + sizeof(ChSmallValueArrayCell) + (size_t)index * 4u, 4);
    if (__builtin_expect(sv == CH_SV_EMPTY, 0)) return CH_FOR_OF_STOP;
    memcpy(cage + itOff + sizeof(ChObjectCell) + 4u, &nextIdx, 4);
    return ch_aot_unpack_sv(cage, sv);
}

static inline int ch_aot_to_string_fast(ChVmState *vm, uint64_t v, uint64_t *outVal) {
    if (ch_is_string(v)) {
        *outVal = v;
        return 1;
    }
    if (!ch_is_number(v) || vm->gcStress != 0) return 0;
    double d = ch_u64_to_f64(v);
    uint8_t buf[36];
    uint32_t len;
#if defined(__aarch64__) && defined(__ARM_FEATURE_JCVT)
    int32_t i32;
    uint32_t eq;
    __asm__("fjcvtzs %w0, %d2\n\tcset %w1, eq" : "=r"(i32), "=r"(eq) : "w"(d) : "cc");
    if (eq != 0u) {
        uint32_t u = i32 < 0 ? (uint32_t)(-(int64_t)i32) : (uint32_t)i32;
        uint8_t digits[12];
        uint32_t nd = 0;
        do {
            digits[nd++] = (uint8_t)('0' + (u % 10u));
            u /= 10u;
        } while (u != 0);
        uint32_t pos = 0;
        if (i32 < 0) buf[pos++] = '-';
        while (nd != 0) buf[pos++] = digits[--nd];
        len = pos;
    } else
#endif
    {
#if !defined(CH_AOT_MODULE)
        len = chamois_ecma_number_to_ascii(d, buf);
#else
        len = vm->aotHelpers->formatNumber(d, buf);
#endif
    }
    uint32_t sz = (uint32_t)(((sizeof(ChStringInlineCell) + (size_t)len) + 7u) & ~7u);
    uint32_t off = vm->nurseryPtr;
    if (__builtin_expect(off + sz > vm->nurseryEnd || off + sz < off, 0)) return 0;
    vm->nurseryPtr = off + sz;
    uint8_t *cage = vm->cageBase;
    ChStringInlineCell hdr = { { CH_CELL_STRING_INLINE, (uint8_t)(CH_FLAG_ASCII | vm->allocFlags), 0, len }, 0, 0 };
    memcpy(cage + off, &hdr, sizeof(hdr));
    memcpy(cage + off + sizeof(ChStringInlineCell), buf, len);
    *outVal = CH_PTAG_STRING | (uint64_t)off;
    return 1;
}

/* Zero-allocation in-place double store for monomorphic object-array numeric loops (ObjLoopOpt).
 * Updates an existing CH_FLAG_BOXED_OWNED double cell in-place or stores a 29-bit SMI without
 * allocating or touching write barriers; returns 0 to trigger exact mid-loop bailout otherwise. */
static inline int ch_objloop_store_f64(uint8_t *cage, uint32_t objOff, uint32_t slot, double d) {
    uint32_t slotOff = objOff + (uint32_t)sizeof(ChObjectCell) + slot * 4u;
    uint32_t oldSv;
    memcpy(&oldSv, cage + slotOff, 4);
    if (__builtin_expect((oldSv & CH_STAG_MASK) == CH_STAG_BOXED_DOUBLE, 1)) {
        uint32_t boxOff = oldSv & ~7u;
        ChCellHeader bh;
        memcpy(&bh, cage + boxOff, sizeof(bh));
        if (__builtin_expect((bh.flags & CH_FLAG_BOXED_OWNED) != 0, 1)) {
            double storeD = (d == d) ? d : ch_u64_to_f64(CH_CANONICAL_NAN_BITS);
            memcpy(cage + boxOff + 8u, &storeD, sizeof(double));
            return 1;
        }
    }
    uint32_t sv;
    if (ch_aot_pack_sv_noalloc(ch_box_arith_result(d), &sv)) {
        memcpy(cage + slotOff, &sv, 4);
        return 1;
    }
    return 0;
}

/* -------------------------------------------------------------------------
 * Call trees of AOT code (CallTrees.c, CallTreeBuilder.swift)
 *
 * A call tree is a second version of a loop together with the bodies of the functions that it calls. It has no frames and
 * no general paths. All values are SmallValue, int32_t, double, or 0/1 values. It starts at the head of the loop with the
 * registers of the function. When a check fails, the general code continues: from the start of this step of the loop, or
 * at the instruction, after the interpreter ran the rest of the called functions.
 * A tree allocates nothing on the JavaScript heap and calls no script code, so no GC runs in it.
 * ------------------------------------------------------------------------- */
// @ref LLP 0004#call-trees -- what a tree may assume, and what each table entry proves

/* The results of the C function of a tree. The numbers after CH_TREE_ENDS are the places after the loop where the function
 * continues, and then the exits. */
#define CH_TREE_DID_NOT_RUN 0 /* the registers did not change */
#define CH_TREE_REPEATS     1 /* the general code must run the next step: the values are the registers at its start */
#define CH_TREE_RETURNS     2 /* the function returns the first value */
#define CH_TREE_ENDS        3

/* The objects that `new` makes with one constructor: what the code of a tree assumes about them. */
typedef struct {
    /* `propCount` pairs (atom, slot | CH_TREE_PROP_WRITTEN), then `methodCount` triples (atom, function, word of the tree
     * that gets the offset of the closure). The functions and atoms have the indexes of the module. */
    const uint32_t *words;
    uint32_t propCount;
    uint32_t methodCount;
} ChTreeClassSpec;

typedef struct ChTreeSpec {
    uint32_t fnId;          /* the function with the loop */
    uint32_t classCount;
    uint32_t wordCount;     /* the words after the classes in ChTree */
    uint32_t globalCount;
    uint32_t functionCount;
    uint32_t testsExits;    /* 1 for tests: each run leaves the tree at a different check */
    const ChTreeClassSpec *classes;
    const uint32_t *globals;   /* atoms */
    const uint32_t *functions; /* the functions that the tree has inside, without methods of classes */
    const uint32_t *exits;     /* the start of each exit in `states` */
    const uint32_t *states;
    /* 1 when the tree left too often in some VM. The general code then does not call it in any VM. */
    uint32_t *isOff;
} ChTreeSpec;

/* What a tree knows about the objects of a class: the header (CH_TREE_HEADER_MASK) and the prototype. */
typedef struct {
    uint64_t header;
    uint64_t header2; /* a second shape with the same slots for the properties that the tree uses */
    uint32_t proto;
    uint32_t pad;
} ChTreeClass;

typedef struct ChTree {
    const ChTreeSpec *spec;
    struct ChTree *sibling; /* the tree of another loop of the function */
    uint64_t steps;    /* the steps of the loop in all runs */
    uint32_t epoch;    /* vm->picEpoch when the tables were filled */
    uint32_t realm;
    uint32_t baseFn;   /* the function id of the first function of the module */
    uint32_t runs;
    uint32_t exits;
    uint32_t resets;
    uint32_t globalShape;
    uint32_t lexShape;
    uint32_t countdown; /* the checks until a run with `testsExits` leaves the tree */
    ChTreeClass classes[]; /* then wordCount words: closures of methods, then the places of the globals */
} ChTree;

/* All trees of a VM that ran. */
struct ChTrees {
    uint32_t count; /* the entries of `byFunction` */
    uint32_t used;  /* the entries of `functions` */
    uint32_t *functions; /* the functions with trees */
    ChTree *byFunction[];
};

/* The kind, the shape, and the flags PROTO_HOLDER, FROZEN, and ARGUMENTS of an object. */
#define CH_TREE_HEADER_MASK UINT64_C(0xffffffff000061ff)
#define CH_TREE_WORDS(tree, classCount) ((uint32_t *)(void *)((tree)->classes + (classCount)))

/* The condition for an exit. A module for tests has its own definition, which also leaves without a reason. */
#if defined(CH_TREE_TESTS_EXITS)
#define CH_TREE_FAILS(condition) __builtin_expect((condition) || --T->countdown == 0u, 0)
#define CH_TREE_IS_TEST 1u
#else
#define CH_TREE_FAILS(condition) CH_TREE_STORE_FAILS(condition)
#define CH_TREE_IS_TEST 0u
#endif
/* The same for a store that did nothing when it fails. A test must not leave after a store that worked. */
#define CH_TREE_STORE_FAILS(condition) __builtin_expect(!!(condition), 0)

/* The general code reads this value at the start of each step, and VMs on other threads can write it. */
static inline int ch_tree_is_off(const uint32_t *isOff) {
#if defined(__GNUC__) || defined(__clang__)
    return __atomic_load_n(isOff, __ATOMIC_RELAXED) != 0u;
#else
    return *(const volatile uint32_t *)isOff != 0u;
#endif
}

static inline void ch_tree_turn_off(const ChTreeSpec *spec) {
#if defined(__GNUC__) || defined(__clang__)
    __atomic_store_n(spec->isOff, 1u, __ATOMIC_RELAXED);
#else
    *(volatile uint32_t *)spec->isOff = 1u;
#endif
}

/* Counts an exit. A tree that leaves too often costs more than it saves. */
static inline void ch_tree_count_exit(ChTree *tree, uint32_t steps, int isTest) {
    tree->steps += steps;
    tree->exits++;
    if (tree->exits >= 10u && (uint64_t)tree->exits * 8u > tree->steps && !isTest) ch_tree_turn_off(tree->spec);
}

/* A register has a value that the tree has no form for. */
static inline int32_t ch_tree_refuse(ChTree *tree) {
    ch_tree_count_exit(tree, 0u, CH_TREE_IS_TEST != 0u);
    return CH_TREE_DID_NOT_RUN;
}

/* An exit in a step that has no store yet (`hasStores` is 0): the general code can run the step from its start. Tests use
 * both kinds of exits. */
static inline int ch_tree_can_repeat(const ChTree *tree, int hasStores) {
    return !hasStores && (CH_TREE_IS_TEST == 0u || (tree->runs & 1u) == 0u);
}

static inline uint32_t ch_tree_load(const uint8_t *cage, uint32_t off) {
    uint32_t v;
    memcpy(&v, cage + off, 4);
    return v;
}

static inline uint64_t ch_tree_header(const uint8_t *cage, uint32_t off) {
    uint64_t v;
    memcpy(&v, cage + off, 8);
    return v & CH_TREE_HEADER_MASK;
}

/* Stores a value that is not a boxed double in a slot of the cell at `off`. */
static inline void ch_tree_store(ChVmState *vm, uint8_t *cage, uint32_t off, uint32_t slotOff, uint32_t sv) {
    memcpy(cage + slotOff, &sv, 4);
    const uint8_t flags = cage[off + 1u];
    if (__builtin_expect((flags & (CH_FLAG_OLD_GEN | CH_FLAG_REMEMBERED)) == CH_FLAG_OLD_GEN && ch_sv_is_barrier_ptr(vm->barrierLimit, sv), 0)) {
        ch_record_write_barrier(vm, off, flags, sv);
    }
}

/* The number is an integer that an int32_t (or a SmallValue) can hold. -0 is not. */
static inline int ch_tree_is_int(double d) {
    return d >= -2147483648.0 && d <= 2147483647.0 && (double)(int32_t)d == d && !(d == 0.0 && signbit(d));
}
/* The value of a register as a number. (`ch_try_pack_sv_noalloc` gives it as a SmallValue.) */
static inline int ch_tree_register_int(uint64_t v, int32_t *out) {
    if (v >= CH_FIRST_TAG_BITS || !ch_tree_is_int(ch_u64_to_f64(v))) return 0;
    *out = (int32_t)ch_u64_to_f64(v);
    return 1;
}
static inline int ch_tree_register_f64(uint64_t v, double *out) {
    *out = ch_u64_to_f64(v);
    return v < CH_FIRST_TAG_BITS;
}
static inline int ch_tree_is_small_int(double d) {
    return d >= -268435456.0 && d <= 268435455.0 && (double)(int32_t)d == d && !(d == 0.0 && signbit(d));
}

/* Stores a value that is not a pointer. */
static inline void ch_tree_put(uint8_t *cage, uint32_t slotOff, uint32_t sv) { memcpy(cage + slotOff, &sv, 4); }

/* Stores a number. Returns 0 when it needs a new cell. */
static inline int ch_tree_store_f64(uint8_t *cage, uint32_t slotOff, double d) {
    const uint32_t old = ch_tree_load(cage, slotOff);
    if ((old & CH_STAG_MASK) == CH_STAG_BOXED_DOUBLE && (cage[(old & ~7u) + 1u] & CH_FLAG_BOXED_OWNED) != 0u) {
        const uint64_t bits = ch_box_arith_result(d);
        memcpy(cage + (old & ~7u) + 8u, &bits, 8);
        return 1;
    }
    if (!ch_tree_is_small_int(d)) return 0;
    ch_tree_put(cage, slotOff, ((uint32_t)(int32_t)d << 3) | CH_STAG_SMI);
    return 1;
}

static inline int ch_tree_is_nullish(uint32_t sv) { return sv == CH_SV_NULL || sv == CH_SV_UNDEFINED; }

/* ToBoolean, or -1 for a string, a BigInt, and a boxed double. */
static inline int ch_tree_truthy(uint32_t sv) {
    const uint32_t tag = sv & CH_STAG_MASK;
    if (tag == CH_STAG_SMI) return sv != CH_STAG_SMI;
    if (tag == CH_STAG_OBJECT || tag == CH_STAG_CLOSURE) return 1;
    if (tag == 7u && sv != CH_SV_EMPTY) return sv == CH_SV_TRUE;
    return -1;
}

/* a == b or a === b, or -1 when the result needs the contents of cells or a conversion. */
static inline int ch_tree_equal(uint32_t a, uint32_t b, int isStrict) {
    const uint32_t ta = a & CH_STAG_MASK, tb = b & CH_STAG_MASK;
    if (ta == CH_STAG_BOXED_DOUBLE || tb == CH_STAG_BOXED_DOUBLE) return -1;
    if (a == b) return a == CH_SV_EMPTY ? -1 : 1;
    if (ta == tb && (ta == CH_STAG_SMI || ta == CH_STAG_OBJECT || ta == CH_STAG_CLOSURE)) return 0;
    if (ta == CH_STAG_CELL || tb == CH_STAG_CELL || (ta == CH_STAG_STRING && tb == CH_STAG_STRING)) return -1;
    if (isStrict) return 0;
    if (ch_tree_is_nullish(a) || ch_tree_is_nullish(b)) return ch_tree_is_nullish(a) && ch_tree_is_nullish(b);
    if ((ta == CH_STAG_OBJECT || ta == CH_STAG_CLOSURE) && (tb == CH_STAG_OBJECT || tb == CH_STAG_CLOSURE)) return 0;
    if (ta == 7u && tb == 7u) return 0;
    return -1;
}

/* The value as a number, or 0 when it is not a number. */
static inline int ch_tree_to_f64(const uint8_t *cage, uint32_t sv, double *out) {
    return ch_sv_to_f64_fast(cage, sv, out);
}

static inline int ch_tree_must_stop(const ChVmState *vm) {
#if defined(__GNUC__) || defined(__clang__)
    return __atomic_load_n(&vm->debugFlags, __ATOMIC_RELAXED) != 0u;
#else
    return *(const volatile uint32_t *)&vm->debugFlags != 0u;
#endif
}

#if !defined(CH_AOT_MODULE)
struct ChTree *chamois_tree_enter(ChVmState *vm, const struct ChTreeSpec *spec, uint32_t fnId, uint32_t *globals);
CH_PRESERVE_MOST_HIDDEN int chamois_tree_class(ChVmState *vm, struct ChTree *tree, const struct ChTreeSpec *spec, uint32_t classIdx, uint32_t sv);
CH_PRESERVE_MOST_HIDDEN int chamois_tree_fills_hole(const ChVmState *vm, uint32_t arrayOff);
int32_t chamois_tree_exit(ChVmState *vm, ChCallFrame *fp, struct ChTree *tree, uint32_t exit, const uint64_t *values);
#endif
#endif /* !defined(__swift__) */

/* Frees the tables of all call trees of a VM. */
void chamois_trees_free(ChVmState *vm);

/* The numbers of all call trees of a VM, for tests. */
typedef struct {
    uint32_t trees; /* the trees that ran */
    uint64_t runs;
    uint64_t exits;
    uint64_t steps; /* the steps of the loops in the trees */
} ChTreeStatistics;
void chamois_trees_statistics(const ChVmState *vm, ChTreeStatistics *out);

#ifdef __cplusplus
}
#endif

#endif /* CHAMOIS_DISPATCH_ABI_H */
