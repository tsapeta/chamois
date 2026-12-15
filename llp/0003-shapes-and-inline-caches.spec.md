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

## PIC Invalidation and Epochs

- Property access sites use 4-entry `ChPic4` tables (shared between the C interpreter and C11 AOT) covering own data slots, prototype chains (including multi-hop, overflow, and absent chains), closures/native functions, globals, and direct `@convention(c)` Swift accessors (`CH_PIC_FAST_ACCESSOR`).
- Dynamic keyed accesses use 2-way `ChByValEntry` caches storing up to two recent keys and updating in place.
- Prototype mutations invalidate prototype PICs via `picEpoch`. `picPrototypeHolders` tracks shapes that actually participate in prototype chains so mutating unrelated old-gen objects (such as ES module namespace exports) does not needlessly flush `picEpoch` across the entire VM.
- Defining an accessor, freezing, deleting a property, or shadowing a prototype property must transition the shape or bump `picEpoch` so neither the interpreter nor AOT can observe stale cached slots.
