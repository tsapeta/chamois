# LLP 0003: Hidden-Class Shapes and Inline Caches

**Type:** Spec
**Status:** Active
**Systems:** ChamoisVM, CChamoisABI, ChamoisAOT
**Author:** Tomasz Sapeta
**Date:** 2026-12-14
**Related:** LLP 0000, LLP 0001, LLP 0002, LLP 0004

## Inline Slot Invariance

Own-property inline caches (`ChPic4`) compare only `obj->header.extra` (the `shapeId`) and then read or write slot `i` either inline (`i < header.aux`) or from the overflow array (`slots[i - header.aux]`).

**Core invariant:** Every object carrying a given `shapeId` must place the exact same slot indices inline vs in overflow, even when objects are constructed with different inline capacities (1-to-2-property non-spread object literals allocate `inlineCap = 2`, `{}` allocates `inlineCap = 4`, `new F()` allocates `inlineCap = 8`, `JSON.parse` allocates one inline slot per key).

- Always call `ShapeTable.transitionAdd(from:atomId:inlineCap:)` with the target object's actual `header.aux`, or pass `ShapeTable.allInline` only when every object receiving that shape is guaranteed to store all slots inline.
- Any path that assigns an existing shape directly (`Object.assign`, `JSON.parse` object templates, pre-built `JSRecord` shapes, class constructors) must uphold the same inline/overflow split.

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

**JSON:** `JSON.parse` makes dictionary shapes without its caches. `JSON.stringify` keeps the pre-quoted keys of a dictionary shape in a small table with the id as key (`ChJsonDictDesc`). A descriptor has 16-bit slots, so the generic serializer writes an object that has a slot above 65,535. The generic serializer also writes a value that has a dictionary object above a `toJSON` call, because that function can change the object, and a dictionary shape uses slots again.

## PIC Invalidation and Epochs

- Property access sites use 4-entry `ChPic4` tables (shared between the C interpreter and C11 AOT) covering own data slots, prototype chains (including multi-hop, overflow, and absent chains), closures/native functions, globals, and direct `@convention(c)` Swift accessors (`CH_PIC_FAST_ACCESSOR`).
- Once a warm `CH_OP_GET_PROP` or `CH_OP_CALL_METHOD` site saturates all 4 PIC slots for the current `picEpoch`, the slow path stamps `CH_PIC_MEGA_SENTINEL` and quickens the opcode in place to `CH_XOP_GET_PROP_MEGA` / `CH_XOP_CALL_METHOD_MEGA`, probing the shared `ChVmState.megaGetCache` directly without touching the 4-entry PIC. Prototype mutations still invalidate cached entries via `picEpoch`.
- Dynamic keyed accesses use 2-way `ChByValEntry` caches storing up to two recent keys and updating in place.
- Prototype mutations invalidate prototype PICs via `picEpoch`. `picPrototypeHolders` tracks shapes that actually participate in prototype chains so mutating unrelated old-gen objects (such as ES module namespace exports) does not needlessly flush `picEpoch` across the entire VM.
- Defining an accessor, freezing, deleting a property, or shadowing a prototype property must transition the shape or bump `picEpoch` so neither the interpreter nor AOT can observe stale cached slots.
