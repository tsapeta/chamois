# LLP 0003: Hidden-Class Shapes and Inline Caches

**Type:** Spec
**Status:** Active
**Systems:** ChamoisVM, CChamoisABI, ChamoisAOT
**Author:** Tomasz Sapeta
**Date:** 2026-12-18
**Related:** LLP 0000, LLP 0001, LLP 0002, LLP 0004, LLP 0008

## Inline Slot Invariance

Own-property inline caches (`ChPic4`) compare only `obj->header.extra` (the `shapeId`) and then read or write slot `i` either inline (`i < header.aux`) or from the overflow array (`slots[i - header.aux]`).

**Core invariant:** Every object carrying a given `shapeId` must place the exact same slot indices inline vs in overflow, even when objects are constructed with different inline capacities (1-to-2-property non-spread object literals allocate `inlineCap = 2`, `{}` allocates `inlineCap = 4`, `new F()` allocates `inlineCap = 8`, `JSON.parse` allocates one inline slot per key).

- Always call `ShapeTable.transitionAdd(from:atomId:inlineCap:)` with the target object's actual `header.aux`, or pass `ShapeTable.allInline` only when every object receiving that shape is guaranteed to store all slots inline.
- Any path that assigns an existing shape directly (`Object.assign`, `JSON.parse` object templates, pre-built `JSRecord` shapes, class constructors) must uphold the same inline/overflow split.

## Batch Shape Transitions

`ShapeTable.transitionAddBatch(from:inlineCap:entries:)` (`Sources/ChamoisVM/ShapeTable.swift`) resolves or creates a single target shape adding an ordered list of unique new properties in one step, avoiding intermediate shapes and transition edges during batched object creation (`JSVM.createObject(prototype:properties:)` and `defineProperties`).

- **Inline split preserved:** The cache key includes `effectiveInlineKey = (totalCount <= Int(inlineCap)) ? ShapeTable.allInline : inlineCap`, preserving inline slot invariance across objects with different inline capacities.
- **Lazy 512-slot cache (`batchCache`):** Allocated only on first batch call, keyed by FNV-1a hash over `(startShape, effectiveInlineKey, addCount, (atom, attrs, isAccessor)...)` plus `accMask`, and verified entry-by-entry against the target shape's table on hit.
- **Non-cacheable fallbacks:** Dictionary shapes, shapes with deleted holes (`propCount != tableCount`), batches exceeding `ShapeTable.sharedSlotLimit`, or batches overwriting an existing property return `nil` so the caller falls back to per-property transitions. Shapes with `hasLazyProps` (or batches adding `lazyPropsAtom`) or accessors at index `>= 64` skip `batchCache` while still creating the target shape directly.

## Unique Internal Shapes

Shapes whose `shapeId` identifies an internal exotic or host kind (`Date`, `Promise`, `Map`, `Set`, `WeakMap`, `WeakSet`, `RegExp`, iterators, `arguments`, `Intl` objects, Swift host classes) must be created with `unique: true`. This prevents ordinary script property transitions from ever producing a plain object that aliases an internal shape ID.

## Dictionary Shapes

A shared shape is immutable, and many objects can have it. It has at most 65,535 slots (`ShapeTable.sharedSlotLimit`), so every 16-bit slot field in a PIC, a JIT instruction, or a cache entry stays valid. A delete from a shared shape makes a new shared shape and does not use the slot again.

A dictionary shape is the private property table of one object (`DictionaryShape` in `ShapeTable.swift`). Its ids are in `[0xC000_0000, 0xF000_0000)` (`CH_SHAPE_IS_DICT`). It has 32-bit slots, and an add uses the slot of a deleted property again. An object gets a dictionary shape in two cases:

- An add to a shared shape that has 65,535 slots.
- A delete that leaves the object with 16 or more unused slots (`JSVM.dictionaryDeadSlotThreshold`). The realm global objects and the global lexical environment are exceptions: they keep shared shapes.

**Invariants:**

1. **One id is one layout.** Each add, delete, or attribute change gives the dictionary shape a new id (`renewDictionaryId`). So code that compares a shape id before and after an operation (`newShape != oldShape`), and each cache that has a shape id as its key, stays correct. The id before the change stays valid until the next change, because the caller writes the new id to the object header later, possibly after a GC.
2. **One object per dictionary shape.** `allocObjectCell` makes a copy of a dictionary shape for a new object (`shapeForNewObject`). C code never writes a dictionary id to an object header. A cached transition never starts or ends at a dictionary shape (PIC add kinds, `megaSet` add kinds, `byValSet`, `ch_long_define_store`, `argsMapCache`, the `JSON.parse` transition cache and templates), and a path that copies the shape of a source object (`Object.assign`, object rest, spread) does not take a dictionary shape.
3. **PICs never hold a dictionary id.** `recordPIC`, the PIC backfill paths in `DispatchABI.h`, and the JIT refuse it, because JIT code keeps the shape ids of its PICs and of prototype objects in machine code. The global caches (`megaGet`, `megaSet`, by-value, own-key, `Object.keys`, for-in) can hold a dictionary id.

**Lifetime:**

- A major GC calls `ChGcCtx.dictShapeSeen` for each live object with a dictionary shape. Then `sweepUnmarkedDictionaries` removes the dictionary shapes that no live object has. The sweep keeps the shape that a Swift caller changed last (`lastTouchedDictionary`) and the shapes that a `JSON.parse` call has pinned, because their objects do not have the id yet.
- When the number of dictionary shapes is larger than `max(4096, 2 x the number after the last sweep)`, the shape table sets `HeapCage.majorGCRequested`, and the next minor GC runs as a major GC.
- An id is not given again until the id counter starts again at `0xC000_0000`. Before that, `JSVM.dropDictionaryShapeIdsFromCaches` empties each cache that can hold a dictionary id (also `ch_json_drop_dict_descs`). `ShapeTable.dictionaryIdLimit` lets a test make the id range small.
- The id table (`dictSlots`) has a shape at index `id & (count - 1)`, and the table gives out only ids whose index is free. Two ids that have different indexes in a table can have the same index in a smaller table. So a snapshot (`ShapeTable.Snapshot`, for `VMCheckpoint` and for `.chsnap` files) records the size of the table, and a restore makes a table of that size.

**JSON:** `JSON.parse` makes dictionary shapes without its caches, allocates its `ChJsonParseCache` lazily on first parse, and keeps parse roots on the stack (`inlineRoots[512]`) unless a call exceeds 512 live roots. `JSON.stringify` keeps pre-quoted keys for shared shapes in a fixed 512-entry direct-mapped `ChJsonShapeSlot` cache (`~20 KiB`, epoch-guarded against same-call hash collisions) and for dictionary shapes in a small direct-mapped `ChJsonDictDesc` table. A descriptor has 16-bit slots, so the generic serializer writes an object that has a slot above 65,535. The generic serializer also writes a value that has a dictionary object above a `toJSON` call, because that function can change the object, and a dictionary shape uses slots again.

## Lazy Properties

Any normal `CH_CELL_OBJECT` (including realm globals, prototypes, and objects carrying `NativeState` or subclass prototypes) can defer property creation via `JSVM.defineLazyProperty`, `JSVM.defineLazyProperties`, `JSVM.defineLazyGroup`, or the C++/JSI helper `chamois::jsi::defineLazyProperties`. Unlike a `HostObject`, the target remains a regular plain object with full prototype inheritance, zero upfront `ChNativeFnCell` / `ChAccessorCell` / `HostFunction` allocations, and full C/AOT/JIT PIC speed once a property materializes.

**Representation (`Sources/ChamoisVM/ShapeTable.swift`, `Sources/ChamoisVM/LazyProperties.swift`):**

- Attaching a `LazyPropertyTable` adds the internal slot `JSVM.lazyPropsAtomName` (`"\u{E002}lazyProps"`, storing a 1-based table index as an inline SMI) with `unique: true`.
- `ShapeTable.Shape` packs `hasLazyProps: Bool` into its trailing padding byte (keeping the 32-byte stride), and `DictionaryShape` carries the same flag. Every descendant transition inherits `hasLazyProps = true`, so a single shape check guards every slow path with zero overhead for ordinary objects.
- `LazyPropertyTable.owner` is a weak `HeapPtr32` updated during GC (`JSVM.onUpdateWeakRefs`), releasing host resolver closures and recycling table slots deterministically when the owning object dies.

**Invariants:**

1. **Materialized slots hit normal PICs.** Once a lazy key resolves into a regular own slot, own-property PICs (`CH_PIC_OWN_INLINE`, `CH_PIC_OWN_OVERFLOW`, `megaGet`, `globalCache`, AOT, JIT, and C++ JSI `propGetCache_`) run unchanged at native speed.
2. **No absent or add-transition cache may bypass pending lazy keys.** While `shapes.hasLazyProps(shapeId)` is true, caches that assume a missing slot stays absent or transitions directly without calling Swift (`recordProtoAbsentPIC`, `recordHolderAbsentPIC`, `addCacheProtoGuard`, `recordByValSet` add path, `recordMegaSet` add path, `noteDefinePropertyByAtom`, `recordObjectKeys`, `recordForInCache`, `plainAssignCount`, C++ JSI `propSetCache_` add transitions, and `shapeKeysCache_`) refuse to cache or mark the shape uncacheable.
3. **Non-materializing inspection and suppression.** `in`, `hasOwnProperty`, `Object.keys`, `Object.getOwnPropertyNames`, `Object.getOwnPropertySymbols`, `Reflect.ownKeys`, `Object.isSealed`, `Object.isFrozen`, and `delete` inspect or remove pending entries without invoking resolvers. Writing to a writable pending property consumes it without materializing while preserving its declared `PropAttrs`; for grouped built-ins (`LazyPropertyGroup`), deleted or overwritten keys are recorded in `suppressedGlobalAtoms` / `suppressedNonGlobalAtoms` so materializing a sibling key never resurrects them.
4. **Preventing extensions, sealing, freezing, and `JSON.stringify` / `Object.assign` / `structuredClone`** check `hasLazyProps` so pending properties are materialized or enumerated accurately.
5. **No own-slot shadowing on lazy redefinition.** Before inserting a lazy entry, `defineLazyProperty`, `defineLazyProperties`, `defineLazyPropertiesByAtoms`, and mixed batched `defineProperties` validate that no target key conflicts with a non-configurable own or pending lazy property (rejecting before mutating the object), and delete any existing configurable own slot (`removeExistingOwnSlotForLazyLocked`) before inserting the pending entry so the old own slot never shadows the lazy resolver or resurrects it on a later `delete`.

## PIC Invalidation and Epochs

- Property access sites use 4-entry `ChPic4` tables (shared between the C interpreter and C11 AOT) covering own data slots, prototype chains (including multi-hop, overflow, and absent chains), closures/native functions, globals, and direct `@convention(c)` Swift accessors (`CH_PIC_FAST_ACCESSOR`).
- Once a warm `CH_OP_GET_PROP` or `CH_OP_CALL_METHOD` site saturates all 4 PIC slots for the current `picEpoch`, the slow path stamps `CH_PIC_MEGA_SENTINEL` and quickens the opcode in place to `CH_XOP_GET_PROP_MEGA` / `CH_XOP_CALL_METHOD_MEGA`, probing the shared `ChVmState.megaGetCache` directly without touching the 4-entry PIC. Prototype mutations still invalidate cached entries via `picEpoch`.
- When a warm `CH_OP_CALL_METHOD` site resolves to a JSI `HostFunction` (`CH_CELL_NATIVE_FN` with `CH_FLAG_JSI_HOST_FN`, not a class constructor) through an own-inline, own-overflow, proto-inline, proto-overflow, or deep-proto-inline PIC entry, the slow path quickens the opcode in place to `CH_XOP_CALL_METHOD_JSI`. That handler probes the 4-entry PIC once (checking `picEpoch`), syncs `vm->fp`/`vm->curIp`, and calls `vm->jsiHostCallFast` directly without adding spills to `ch_tc_call_method`; misses, closures, fuel limits, or shape changes fall back to `ch_tc_call_method_slow`, and `chamois_interp_unfuse_copy` restores `CH_OP_CALL_METHOD`.
- Likewise, warm `CH_OP_CALL_METHOD` sites resolving to a C fast-path native builtin (`CH_CELL_NATIVE_FN` without `CH_FLAG_JSI_HOST_FN`, `aux != 0`) quicken in place to `CH_XOP_CALL_METHOD_BUILTIN` (handling 1-arg `Array.prototype.push` and 1-arg numeric `Math.sqrt`/`floor`/`ceil`/`abs`/`trunc` inline); warm `CH_OP_CALL_METHOD` sites resolving to `Map.prototype.get` or `Map.prototype.set` on plain `collShape` receivers (`CH_PIC_PROTO_INLINE`) quicken to spill-free `CH_XOP_CALL_METHOD_MAP_GET` / `CH_XOP_CALL_METHOD_MAP_SET` (probing, updating, and appending in-capacity inline without C ABI calls, while `ch_interp_coll_rebuild` reuses stored hashes on non-GC table growth); warm `CH_OP_CALL_METHOD` sites resolving to a static closure method (`CH_PIC_FN_OWN_INLINE`) quicken to `CH_XOP_CALL_METHOD_STATIC`; warm `CH_OP_CALL` sites resolving to direct C builtins or `super()` construct helpers quicken to `CH_XOP_CALL_BUILTIN`; and warm `CH_OP_GET_ELEM` / `CH_OP_SET_ELEM` sites on plain objects with string keys quicken to `CH_XOP_GET_ELEM_BYVAL` / `CH_XOP_SET_ELEM_BYVAL` (reverting to canonical opcodes if a numeric key later hits). `CH_XOP_GET_ELEM_BYVAL` / `CH_XOP_SET_ELEM_BYVAL` probe `megaGetCache`, `absentCache`, and `megaSetCache` in O(1) via the cached global `atomId` in ASCII `ChStringInlineCell.pad` (`LLP 0001#string-inline-pad`) for keys of any length, accepting only `CH_PIC_OWN_INLINE`, `CH_PIC_OWN_OVERFLOW`, and prototype-guarded `CH_PIC_ADD_INLINE_PROTO` (never unguarded `CH_PIC_ADD_INLINE`) on assignment, and falling back to the 2-way `byValGet`/`byValSet` caches for uncached or non-ASCII keys. `ch_mega_get_fast` backfills `CH_PIC_ARRAY_PROTO_INLINE`, `CH_PIC_STRING_PROTO_INLINE`, and `CH_PIC_CLOSURE_PROTO_INLINE` entries after cold-to-warm promotion so warm sites populate their PICs and quicken immediately. `chamois_interp_unfuse_copy` restores all quickened opcodes to their canonical forms.
- **Quickening writes only to writable code:** A function of a file-mapped `.chbc` module starts in the cold tier: its frames run the raw, read-only code of the file with `ics == NULL` (`CH_FUNC_FLAG_COLD`). On the 4th call or a backward jump, `JSVM.prepareFunctionLocked` makes the function warm: it gets a writable, fused copy of the code and its `ChPic4` caches. Frames of the function that are already active do not move: they keep their ip in the raw code until they return or catch an exception, and a slow path can give them the caches (`ics = fm->ics`). So a clear cold flag and a non-NULL `ics` do not show that the ip of a frame is in writable code. Each opcode rewrite goes through `ch_interp_quicken`, which checks that the instruction word is in `fm->code`. Code that needs the pc of a frame uses `ch_ip_in_code` first and asks `ChSlowOps.rawCodePc` for a frame in raw code: `ENTER_TRY` stores the pc of the catch block this way, and debug events report their pc through `ch_frame_pc`. A jump to a catch block goes to `fm->code` and reloads `ics`, because the frame can have started without caches.
- Dynamic keyed accesses use 2-way `ChByValEntry` caches storing up to two recent keys and updating in place.
- **Lazy VM caches and zero atom sentinels:** Atom ID `0` is reserved (`"\u{E002}@@reserved_atom_0"`), so every real property and module atom has `atomId >= 1`. `LoadedModule.atomMapBuf`, `ShapeTable`'s direct-mapped lookup/add caches, and the 11 VM-wide C caches (`ownKeyCache`, `absentCache`, `globalCache`, `megaGetCache`, `megaSetCache`, `byValGet`, `byValSet`, `byValDefine`, `objRestCache`, `collCache`, `regExpFastCache`) use `0` as the unmapped/empty sentinel and are allocated with `calloc` (with the 11 VM-wide caches and `oldGenRegExpCache` allocated lazily on first write). Every C/AOT/JIT reader checks for `NULL` cache pointers and `globalAtom == 0u`, so cold VMs pay zero physical memory for unused caches.
- Prototype mutations invalidate prototype PICs via `picEpoch`. `picPrototypeHolders` tracks shapes that actually participate in prototype chains so mutating unrelated old-gen objects (such as ES module namespace exports) does not needlessly flush `picEpoch` across the entire VM.
- Defining an accessor, freezing, deleting a property, or shadowing a prototype property must transition the shape or bump `picEpoch` so neither the interpreter nor AOT can observe stale cached slots.
