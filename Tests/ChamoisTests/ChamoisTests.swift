import CChamoisABI
import Chamois
import Foundation
import os
import Testing

// MARK: - Sample JSRecord & JSSharedObject (Expo Modules v2 macro-ready patterns)

struct PointRecord: JSRecord, Equatable {
    let x: Double
    let y: Double
    let tag: String

    static var jsRecordFieldNames: [String] { ["x", "y", "tag"] }

    init(x: Double, y: Double, tag: String) {
        self.x = x
        self.y = y
        self.tag = tag
    }

    borrowing func writeJSRecordSlots(to slots: UnsafeMutablePointer<UInt32>, containerOff: UInt32, in vm: JSVM) throws {
        try vm.writeInlineSlot(.number(x), to: slots, index: 0, containerOff: containerOff)
        try vm.writeInlineSlot(.number(y), to: slots, index: 1, containerOff: containerOff)
        try vm.writeInlineBorrowedString(tag, to: slots, index: 2, containerOff: containerOff)
    }

    init(readingJSRecordSlots slots: UnsafePointer<UInt32>, in vm: JSVM) throws {
        let v0 = vm.heap.unpackSmallValue(SmallValue(raw: slots[0]))
        let v1 = vm.heap.unpackSmallValue(SmallValue(raw: slots[1]))
        let v2 = vm.heap.unpackSmallValue(SmallValue(raw: slots[2]))
        self.x = try Double.fromJSValue(v0, in: vm)
        self.y = try Double.fromJSValue(v1, in: vm)
        self.tag = try String.fromJSValue(v2, in: vm)
    }

    init(readingJSObjectFallback obj: JSValue, fieldAtoms: [UInt32], in vm: JSVM) throws {
        self.x = try Double.fromJSValue(vm.getProperty(obj, atomId: fieldAtoms[0]), in: vm)
        self.y = try Double.fromJSValue(vm.getProperty(obj, atomId: fieldAtoms[1]), in: vm)
        self.tag = try String.fromJSValue(vm.getProperty(obj, atomId: fieldAtoms[2]), in: vm)
    }
}

final class NativeCounter: JSSharedObject {
    var count: Int
    let onDeinit: (() -> Void)?

    init(initial: Int = 0, onDeinit: (() -> Void)? = nil) {
        self.count = initial
        self.onDeinit = onDeinit
    }

    deinit {
        onDeinit?()
    }
}

class Animal: JSObjectBridgeable {
    var name: String
    init(name: String) { self.name = name }
    func describe() -> String { "Animal(\(name))" }
}

class Dog: Animal {
    var age: Int
    init(name: String, age: Int) {
        self.age = age
        super.init(name: name)
    }
    func bark() -> String { "\(name):woof" }
}

final class Poodle: Dog {
    var fluff: Double
    init(name: String, age: Int, fluff: Double) {
        self.fluff = fluff
        super.init(name: name, age: age)
    }
}

@Suite("Chamois JS Engine Tests")
struct ChamoisTests {
    // MARK: - 1. Value Representation & SmallValue

    @Test("NaN-boxing and SmallValue roundtrips preserve -0.0, NaN, and SMI edges")
    func valueAndSmallValueInvariants() throws {
        let vm = JSVM()
        let values: [Double] = [0.0, -0.0, 1.0, -1.0, 42.0, 268_435_455.0, -268_435_456.0, 268_435_456.0, 3.141592653589793, .infinity, -.infinity]
        for d in values {
            let v = JSValue.number(d)
            #expect(v.isNumber)
            let sv = try vm.heap.packSmallValue(v, roots: vm)
            let unpacked = vm.heap.unpackSmallValue(sv)
            #expect(unpacked.asNumber == d)
            if d == 0.0 {
                #expect(unpacked.asNumber?.sign == d.sign)
            }
        }
        let nanVal = JSValue.number(.nan)
        #expect(nanVal.isNumber)
        #expect(nanVal.asNumber?.isNaN == true)
        #expect(!JSValue.undefined.isNumber)
        #expect(!JSValue.null.isNumber)
        #expect(!JSValue.true.isNumber)
    }

    // MARK: - 2. Generational GC, Copy-on-Promotion, and SharedObject Finalization

    @Test("Generational GC relocates nursery graphs, promotes HostArena strings, and sweeps dead SharedObjects")
    func generationalGCAndFinalization() throws {
        let vm = JSVM(nurseryBytes: 16_384, oldSemiSpaceBytes: 128_000)
        var deinitCount = 0

        try vm.registerModule(named: "TestMod") { mod in
            try mod.sharedObject(NativeCounter.self, named: "Counter") { cls in
                cls.constructor { (initial: Int) in
                    NativeCounter(initial: initial) { deinitCount += 1 }
                }
                try cls.method("inc") { (c: NativeCounter, by: Int) -> Int in
                    c.count += by
                    return c.count
                }
                try cls.method("get") { (c: NativeCounter) -> Int in
                    c.count
                }
            }
        }

        // Create a rooted borrowed HostArena string and survive both minor and major GC
        let borrowedStr = try vm.withRootScope { scope -> String in
            let sVal = try "hello_chamois_arena".withCString { cstr in
                let ptr = UnsafeRawPointer(cstr).assumingMemoryBound(to: UInt8.self)
                return try vm.allocBorrowedHostString(bytes: UnsafeBufferPointer(start: ptr, count: 19))
            }
            let r = scope.root(sVal)
            try vm.collectMinorGC() // promotes & copies HostArena string inline into old gen!
            try vm.collectMajorGC() // moves old gen across semi-spaces!
            return vm.readString(scope.get(r)) ?? ""
        }
        #expect(borrowedStr == "hello_chamois_arena")
        #expect(vm.heap.minorGCs >= 1)
        #expect(vm.heap.majorGCs >= 1)

        // Create temporary SharedObjects in JS, drop them, and verify GC releases Swift ARC instances
        let res = try vm.evaluate("""
            function testCounters() {
                let total = 0;
                for (let i = 0; i < 20; i++) {
                    const c = new TestMod.Counter(i);
                    total += c.inc(5);
                }
                return total;
            }
            testCounters();
            """)
        #expect(res.asNumber == 290) // sum_{i=0..19} (i + 5) = 190 + 100 = 290
        try vm.collectMajorGC()
        #expect(vm.liveHostObjectCount == 0)
        #expect(deinitCount == 20)
    }

    // MARK: - 3. Compiler & Interpreter Core Language Features

    @Test("Closures, mutable upvalues, classes, arrays, TypedArrays, try/catch, and fuel work in interpreter")
    func coreLanguageSemantics() throws {
        let vm = JSVM()

        let closureRes = try vm.evaluate("""
            function makeAdder(start) {
                let acc = start;
                return (delta) => {
                    acc += delta;
                    return acc;
                };
            }
            const f = makeAdder(10);
            f(5) + f(7);
            """)
        #expect(closureRes.asNumber == 37) // 15 + 22

        let classRes = try vm.evaluate("""
            class Vec2 {
                constructor(x, y) {
                    this.x = x;
                    this.y = y;
                }
                dot(other) {
                    return this.x * other.x + this.y * other.y;
                }
            }
            const a = new Vec2(3, 4);
            const b = new Vec2(5, 6);
            a.dot(b);
            """)
        #expect(classRes.asNumber == 39)

        let tryCatchRes = try vm.evaluate("""
            function risky(x) {
                if (x < 0) throw "negative";
                return x * 2;
            }
            let out = "";
            try {
                risky(-1);
            } catch (e) {
                out = `caught:${e}`;
            }
            out;
            """)
        #expect(vm.readString(tryCatchRes) == "caught:negative")

        let arrRes = try vm.evaluate("""
            const nums = [1, 2, 3, 4];
            const doubled = nums.map(x => x * 2);
            doubled.push(10);
            let sum = 0;
            for (let i = 0; i < doubled.length; i++) sum += doubled[i];
            sum;
            """)
        #expect(arrRes.asNumber == 30)

        // Fuel budget enforcement
        let boundedVm = JSVM()
        boundedVm.setFuelBudget(500)
        #expect(throws: VMError.self) {
            _ = try boundedVm.evaluate("let i = 0; while (true) { i++; }")
        }
    }

    // MARK: - 4. Zero-Copy Swift <-> JS Seam & Expo Modules v2 Patterns

    @Test("Zero-copy seam: pre-shaped JSRecord, PackedDouble views, DetachedBufferScope, and Expo-style modules")
    func zeroCopySwiftJSSeam() throws {
        let vm = JSVM()
        let pointShape = vm.registerRecordShape(PointRecord.self)

        // 1. Pre-shaped JSRecord batch Swift -> JS -> Swift
        let inputPoints = [
            PointRecord(x: 1.5, y: 2.5, tag: "alpha"),
            PointRecord(x: -4.0, y: 8.25, tag: "beta"),
            PointRecord(x: 100.0, y: 0.0, tag: "gamma"),
        ]
        try vm.evaluate("""
            function shiftPoints(pts, dx) {
                for (let i = 0; i < pts.length; i++) {
                    pts[i].x = pts[i].x + dx;
                }
                return pts;
            }
            """)
        let shifted = try vm.withRootScope { scope -> [PointRecord] in
            let jsPts = try vm.materializeRecordArray(inputPoints, shape: pointShape)
            let root = scope.root(jsPts)
            let out = try vm.call(vm.getGlobal("shiftPoints"), args: [scope.get(root), .number(10.0)])
            return try vm.readRecordArray(out, as: PointRecord.self, shape: pointShape)
        }
        #expect(shifted.count == 3)
        #expect(shifted[0] == PointRecord(x: 11.5, y: 2.5, tag: "alpha"))
        #expect(shifted[1] == PointRecord(x: 6.0, y: 8.25, tag: "beta"))
        #expect(shifted[2] == PointRecord(x: 110.0, y: 0.0, tag: "gamma"))

        // Shape-mismatch fallback (object constructed in JS with different key order)
        let fallbackObj = try vm.evaluate("({ tag: 'js_order', y: 9, x: 4 })")
        let fallbackRec = try vm.readRecord(fallbackObj, as: PointRecord.self, shape: pointShape)
        #expect(fallbackRec == PointRecord(x: 4, y: 9, tag: "js_order"))

        // 2. Zero-copy PackedDouble slice read directly out of the heap cage (+ Swift 6 Span check!)
        let packedArr = try [10.0, 20.5, 30.25].toJSValue(in: vm)
        let directSum = vm.withReadView { view -> Double in
            if #available(macOS 26, *) {
                return view.withPackedDoubleSpan(of: packedArr) { span in
                    var acc = 0.0
                    for i in 0..<span.count { acc += span[i] }
                    return acc
                } ?? -1
            }
            guard let doubles = view.packedDoubles(of: packedArr) else { return -1 }
            return doubles.reduce(0, +)
        }
        #expect(directSum == 60.75)

        // 3. DetachedBufferScope: buffer readable inside turn, deterministically detached after scope (even on throw!)
        try vm.evaluate("""
            let stashed = null;
            function readAndStash(buf, shouldThrow) {
                stashed = buf;
                let s = buf[0] + buf[1] + buf[2];
                if (shouldThrow) throw "boom";
                return s;
            }
            """)
        let sumInTurn = try vm.withDetachedBuffers { scope -> Double in
            let ta = try scope.allocUint8Array(copying: [10, 20, 30])
            let r = try vm.call(vm.getGlobal("readAndStash"), args: [ta, .false])
            return r.asNumber ?? -1
        }
        #expect(sumInTurn == 60)
        // After scope exit, the stashed buffer is detached!
        let stashedAfter = vm.getGlobal("stashed")
        let bytesAfterDetach = vm.withReadView { $0.uint8Bytes(of: stashedAfter) }
        #expect(bytesAfterDetach == nil)

        // Also detached when JS throws
        do {
            try vm.withDetachedBuffers { scope in
                let ta = try scope.allocUint8Array(copying: [1, 2, 3])
                _ = try vm.call(vm.getGlobal("readAndStash"), args: [ta, .true])
            }
            Issue.record("Expected JS throw")
        } catch VMError.jsException(let msg) {
            #expect(msg == "boom")
        }
        let stashedAfterThrow = vm.getGlobal("stashed")
        #expect(vm.withReadView { $0.uint8Bytes(of: stashedAfterThrow) } == nil)

        // 4. Expo Modules v2-style native module + JSHandle (@dynamicMemberLookup / @dynamicCallable)
        try vm.registerModule(named: "ExpoMath") { mod in
            try mod.constant("SCALE", 10.0)
            try mod.function("hypot") { (a: Double, b: Double) -> Double in
                sqrt(a * a + b * b)
            }
        }
        try vm.evaluate("function compute(a, b) { return ExpoMath.hypot(a, b) * ExpoMath.SCALE; }")
        let computeHandle = vm.handle(vm.getGlobal("compute"))
        let dynRes = try computeHandle(.number(3), .number(4))
        #expect(dynRes.value.asNumber == 50.0)
    }

    // MARK: - 5. Native C11 AOT Parity, Mixed-Mode Interop, UBSan, and GC Stress

    @Test("C11 native AOT matches interpreter across closures, classes, PICs, try/catch, and TypedArrays (with UBSan)")
    func nativeAOTParityAndUBSan() throws {
        let source = """
            class Accum {
                constructor(seed) { this.val = seed; }
                add(x) { this.val = this.val + x; return this.val; }
            }

            function makeScale(k) {
                let factor = k;
                return (x) => {
                    factor = factor + 1;
                    return x * factor;
                };
            }

            function fib(n) {
                if (n <= 1) return n;
                return fib(n - 1) + fib(n - 2);
            }

            function sumBytes(n) {
                const b = new Uint8Array(n);
                for (let i = 0; i < n; i++) b[i] = (i * 3) & 255;
                let s = 0;
                for (let i = 0; i < b.length; i++) s += b[i];
                return s;
            }

            function testTry(x) {
                try {
                    if (x === 0) throw 99;
                    return x + 1;
                } catch (e) {
                    return e + 1;
                }
            }

            function main() {
                const a = new Accum(10);
                const s = makeScale(2);
                const r1 = a.add(s(3)) + a.add(s(4)); // s(3)=9 -> 19; s(4)=16 -> 35; 19+35=54
                const r2 = fib(12); // 144
                const r3 = sumBytes(100);
                const r4 = testTry(0) + testTry(5); // 100 + 6 = 106
                return r1 + r2 + r3 + r4;
            }
            main();
            """

        // 1. Pure interpreter baseline
        let interpVm = JSVM()
        let interpVal = try interpVm.evaluate(source)

        // 2. Full C11 AOT with Clang UBSan enabled (verifies zero C undefined behavior!)
        let aotVm = JSVM()
        let (aotVal, aotLib) = try aotVm.evaluateAOT(source, ubsan: true)
        _ = aotLib
        #expect(aotVal == interpVal)

        // 3. Mixed-mode AOT (compile only odd function IDs, keep even function IDs interpreted!)
        let bc = try JSCompiler.compile(source)
        let mixedMask = (0..<bc.functions.count).map { $0 % 2 == 1 }
        let mixedVm = JSVM()
        let (mixedVal, mixedLib) = try mixedVm.evaluateAOT(source, compileMask: mixedMask)
        _ = mixedLib
        #expect(mixedVal == interpVal)

        // 4. Full AOT under aggressive GC stress (minor GC on every allocation!)
        let stressVm = JSVM(nurseryBytes: 8192, oldSemiSpaceBytes: 256_000)
        stressVm.heap.gcStress = true
        let (stressVal, stressLib) = try stressVm.evaluateAOT(source)
        _ = stressLib
        #expect(stressVal == interpVal)
        #expect(stressVm.heap.minorGCs > 10)
    }

    @Test("C11 AOT code calls Swift Expo-style module functions and SharedObject methods directly")
    func aotCallsSwiftModuleAndSharedObject() throws {
        let vm = JSVM()
        let pointShape = vm.registerRecordShape(PointRecord.self)

        try vm.registerModule(named: "SwiftBridge") { mod in
            try mod.function("makePoint") { (x: Double, y: Double) -> JSValue in
                try vm.materializeRecord(PointRecord(x: x, y: y, tag: "from_swift"), shape: pointShape)
            }
            try mod.sharedObject(NativeCounter.self, named: "Counter") { cls in
                cls.constructor { (initial: Int) in NativeCounter(initial: initial) }
                try cls.method("inc") { (c: NativeCounter, by: Int) -> Int in
                    c.count += by
                    return c.count
                }
            }
        }

        let (res, lib) = try vm.evaluateAOT("""
            function run() {
                const c = new SwiftBridge.Counter(10);
                let total = 0;
                for (let i = 0; i < 100; i++) {
                    const p = SwiftBridge.makePoint(i, i * 2);
                    total += p.x + p.y + c.inc(1);
                }
                return total;
            }
            run();
            """)
        _ = lib
        // sum_{i=0..99} (3*i + (11 + i)) = sum_{i=0..99} (4*i + 11) = 4*4950 + 1100 = 20900
        #expect(res.asNumber == 20900)
    }

    // MARK: - 6. Unified Swift Class -> JS Prototype Chain, Identity, Accessors, and `extends`

    private func registerAnimalHierarchy(in vm: JSVM) throws {
        try vm.registerClass(Animal.self, named: "Animal") { cls in
            cls.constructor { (name: String) in Animal(name: name) }
            try cls.property("name", keyPath: \Animal.name)
            try cls.method("describe") { $0.describe() }
        }
        try vm.registerClass(Dog.self, named: "Dog", inherits: Animal.self) { cls in
            cls.constructor { (name: String, age: Int) in Dog(name: name, age: age) }
            try cls.property("age", keyPath: \Dog.age)
            try cls.method("bark") { $0.bark() }
        }
        try vm.registerClass(Poodle.self, named: "Poodle", inherits: Dog.self) { cls in
            cls.constructor { (name: String, age: Int, fluff: Double) in
                Poodle(name: name, age: age, fluff: fluff)
            }
            try cls.property("fluff", keyPath: \Poodle.fluff)
        }
    }

    @Test("Swift class hierarchy maps to JS prototype chain with instanceof, live properties, identity, expandos, and JS extends")
    func swiftClassPrototypeChainAndSubclassing() throws {
        let vm = JSVM()
        try registerAnimalHierarchy(in: vm)

        // 1. Prototype chain inheritance, instanceof, and live Swift property mutations
        let rex = Dog(name: "Rex", age: 2)
        try vm.setGlobal("rex1", try vm.bridgeObject(rex))
        try vm.setGlobal("rex2", try vm.bridgeObject(rex))

        let identityCheck = try vm.evaluate("""
            const same = (rex1 === rex2);
            rex1.age = 7;
            rex1.nickname = "GoodBoy"; // expando property on Swift object!
            const p = new Poodle("Fifi", 4, 9.5);
            const checks = (
                same &&
                rex2.age === 7 &&
                rex2.nickname === "GoodBoy" &&
                (p instanceof Poodle) &&
                (p instanceof Dog) &&
                (p instanceof Animal) &&
                (p instanceof Object) &&
                !(new Animal("Cat") instanceof Dog)
            );
            checks ? (p.describe() + "|" + p.bark() + "|" + p.fluff + "|" + rex1.age) : "FAIL";
            """)
        #expect(vm.readString(identityCheck) == "Animal(Fifi)|Fifi:woof|9.5|7")
        #expect(rex.age == 7) // live mutation reflected directly on Swift instance!

        // Survives minor + major GC while preserving === identity and expando
        try vm.collectMinorGC()
        try vm.collectMajorGC()
        let rexAfterGC = try vm.bridgeObject(rex)
        try vm.setGlobal("rex3", rexAfterGC)
        let afterGC = try vm.evaluate("rex3 === rex1 && rex3.nickname === 'GoodBoy' && rex3.age === 7")
        #expect(afterGC.asBool == true)

        // 2. JS class extending a Swift class directly (`class SuperDog extends Dog`)
        let subRes = try vm.evaluate("""
            class SuperDog extends Dog {
                constructor(name, age, cape) {
                    super(name, age);
                    this.cape = cape;
                }
                barkLoudly() {
                    return this.bark() + "!(" + this.cape + ")";
                }
            }
            const sd = new SuperDog("Krypto", 3, "red");
            sd.age = 5;
            globalThis_sd = sd;
            const ok = (sd instanceof SuperDog) && (sd instanceof Dog) && (sd instanceof Animal) && (sd instanceof Object);
            ok ? (sd.describe() + "|" + sd.barkLoudly() + "|" + sd.age) : "FAIL";
            """)
        #expect(vm.readString(subRes) == "Animal(Krypto)|Krypto:woof!(red)|5")

        // Unwrapping the JS subclass instance in Swift gives the live Swift Dog instance!
        let unwrappedDog = vm.unwrapHostObject(vm.getGlobal("globalThis_sd"), as: Dog.self)
        #expect(unwrappedDog != nil)
        #expect(unwrappedDog?.name == "Krypto")
        #expect(unwrappedDog?.age == 5)
    }

    @Test("C11 AOT with UBSan and GC stress matches interpreter for Swift class hierarchy, PIC accessors, and JS extends")
    func aotSwiftClassHierarchyAndPICAccessors() throws {
        let script = """
            class SuperDog extends Dog {
                constructor(name, age) {
                    super(name, age);
                    this.bonus = 10;
                }
                score() {
                    return this.age + this.bonus;
                }
            }
            function run() {
                const d = new Dog("Rex", 1);
                const p = new Poodle("Fifi", 2, 3.5);
                const sd = new SuperDog("Krypto", 4);
                let total = 0;
                for (let i = 0; i < 500; i++) {
                    d.age = d.age + 1;
                    p.age = p.age + 2;
                    total += d.age + p.age + p.fluff;
                }
                const ok = (sd instanceof SuperDog) && (sd instanceof Dog) && (sd instanceof Animal) && (p instanceof Dog);
                return ok ? (total + sd.score()) : -1;
            }
            run();
            """

        // 1. Interpreter
        let interpVm = JSVM()
        try registerAnimalHierarchy(in: interpVm)
        let interpVal = try interpVm.evaluate(script)

        // 2. Full C11 AOT + UBSan
        let aotVm = JSVM()
        try registerAnimalHierarchy(in: aotVm)
        let (aotVal, aotLib) = try aotVm.evaluateAOT(script, ubsan: true)
        _ = aotLib
        #expect(aotVal == interpVal)

        // 3. Full C11 AOT + GC stress
        let stressVm = JSVM(nurseryBytes: 16_384, oldSemiSpaceBytes: 256_000)
        try registerAnimalHierarchy(in: stressVm)
        stressVm.heap.gcStress = true
        let (stressVal, stressLib) = try stressVm.evaluateAOT(script)
        _ = stressLib
        #expect(stressVal == interpVal)
    }

    @Test("C11 AOT fast paths (ByVal cache, SET_GLOBAL PIC, fused literals, FusedPropLeaf, Int64Leaf, typeof) pass UBSan and GC stress")
    func aotFastPathsAndAllocatingLeaves() throws {
        let script = """
            let last = null;
            function vNum(min, max) {
                return (v, path) => {
                    if (typeof v !== "number" || v < min || v > max) return { ok: false, path };
                    return { ok: true, value: v };
                };
            }
            function vStr(min, max) {
                return (v, path) => {
                    if (typeof v !== "string" || v.length < min || v.length > max) return { ok: false, path };
                    return { ok: true, value: v };
                };
            }
            function vObj(shape) {
                const keys = Object.keys(shape);
                return (v, path) => {
                    if (typeof v !== "object" || v === null) return { ok: false, path };
                    const out = {};
                    for (let i = 0; i < keys.length; i++) {
                        const k = keys[i];
                        const r = shape[k](v[k], path + "." + k);
                        if (!r.ok) return r;
                        out[k] = r.value;
                    }
                    return { ok: true, value: out };
                };
            }
            function dot(o) { return o.x * o.y + o.y * o.z + o.z * o.x; }
            function pick(a, b, c) { return c; }
            function run() {
                const items = [];
                for (let i = 0; i < 64; i++) {
                    if ((i & 1) === 0) items.push({ x: i + 1, y: i + 2, z: i + 3 });
                    else items.push({ pad: 1, x: i + 1, y: i + 2, z: i + 3 });
                }
                let sum = 0;
                for (let r = 0; r < 3; r++) {
                    for (let i = 0; i < items.length; i++) {
                        sum += dot(items[i]);
                    }
                }
                for (let i = 0; i < 100; i++) {
                    sum += pick(0, 0, i & 1);
                    const o = { a: i & 1, b: 1, c: 2, d: 3 };
                    const a = [i & 1, 1, 2, 3];
                    if (o !== last && a !== last) sum += o.a + a[3];
                    last = o;
                }
                const schema = vObj({ id: vNum(0, 1000), name: vStr(2, 32) });
                let okSum = 0;
                for (let i = 0; i < 40; i++) {
                    const r = schema({ id: i, name: "item_" + i }, "root");
                    if (r.ok) okSum += r.value.id;
                }
                const bad = schema({ id: -5, name: "x" }, "root");
                return sum + okSum + (bad.ok ? 0 : 1000);
            }
            run();
            """

        // 1. Interpreter
        let interpVm = JSVM()
        let interpVal = try interpVm.evaluate(script)

        // 2. Full C11 AOT + UBSan
        let aotVm = JSVM()
        let (aotVal, aotLib) = try aotVm.evaluateAOT(script, ubsan: true)
        _ = aotLib
        #expect(aotVal == interpVal)

        // 3. Full C11 AOT + GC stress (exercises nursery rollback & GC relocation on every alloc!)
        let stressVm = JSVM(nurseryBytes: 16_384, oldSemiSpaceBytes: 256_000)
        stressVm.heap.gcStress = true
        let (stressVal, stressLib) = try stressVm.evaluateAOT(script)
        _ = stressLib
        #expect(stressVal == interpVal)
    }

    // MARK: - 6. Native C11 JSON.parse & JSON.stringify (Spec, Edge Cases, UBSan, GC Stress)

    @Test("JSON.parse and JSON.stringify handle full RFC 8259, Unicode, toJSON, reviver/replacer, errors, and GC stress")
    func jsonParseAndStringifyComprehensive() throws {
        let script = """
            // 1. Primitives & numbers
            const pNull = JSON.parse("null");
            const pTrue = JSON.parse("true");
            const pFalse = JSON.parse("false");
            const pInt = JSON.parse("42");
            const pNeg = JSON.parse("-123456");
            const pFloat = JSON.parse("3.141592653589793");
            const pExp = JSON.parse("1.5e-4");
            if (pNull !== null || pTrue !== true || pFalse !== false) throw "prim";
            if (pInt !== 42 || pNeg !== -123456) throw "int";
            if (pFloat !== 3.141592653589793 || pExp !== 0.00015) throw "float";

            // 2. String escapes & Unicode surrogate pairs (😀 = U+1F600 = D83D DE00)
            const sEsc = JSON.parse('"hello\\\\n\\\\t\\\\"world\\\\"\\\\\\\\\\\\/\\\\u0041\\\\uD83D\\\\uDE00"');
            const sRound = JSON.stringify(sEsc);
            if (JSON.parse(sRound) !== sEsc) throw "unicode roundtrip";

            // 3. Nested objects, arrays, duplicate keys, undefined/function omission
            const dup = JSON.parse('{"a": 1, "b": [1, 2.5, 3], "a": 99}');
            if (dup.a !== 99 || dup.b.length !== 3 || dup.b[1] !== 2.5) throw "dup";
            const omit = JSON.stringify({ x: 1, u: undefined, f: () => 1, y: [undefined, 2, () => 0] });
            if (omit !== '{"x":1,"y":[null,2,null]}') throw "omit: " + omit;
            if (JSON.stringify(undefined) !== undefined) throw "root undef";
            if (JSON.stringify(-0) !== "0") throw "neg zero";
            if (JSON.stringify(0 / 0) !== "null") throw "nan";

            // 3b. Ryu shortest-roundtrip double formatting (ECMA-262 edge cases)
            if (JSON.stringify(0.1) !== "0.1") throw "0.1";
            if (JSON.stringify(0.1 + 0.2) !== "0.30000000000000004") throw "0.1+0.2";
            if (JSON.stringify(3.141592653589793) !== "3.141592653589793") throw "pi";
            if (JSON.stringify(1e-6) !== "0.000001") throw "1e-6";
            if (JSON.stringify(1e-7) !== "1e-7") throw "1e-7";
            if (JSON.stringify(1e20) !== "100000000000000000000") throw "1e20";
            if (JSON.stringify(1e21) !== "1e+21") throw "1e21";
            if (JSON.stringify(5e-324) !== "5e-324") throw "min subnormal";
            if (JSON.stringify([0.125, -42, 3.14159265, 1e-7, 1e21]) !== "[0.125,-42,3.14159265,1e-7,1e+21]") throw "num arr";

            // 3c. Multi-escape long string NEON copy+escape round-trip
            const multiEsc = 'Line 1: "hello" from café — item #0\\n\\tpath=C:\\\\tmp\\\\data_0 🚀 and "more" \\\\ escapes\\r\\nend';
            const multiEscJson = JSON.stringify(multiEsc);
            if (JSON.parse(multiEscJson) !== multiEsc) throw "multiEsc roundtrip";

            // 4. toJSON() protocol (object, nested omission, root omission)
            const withToJson = { a: 1, toJSON: function(k) { return { key: k, v: this.a * 10 }; } };
            const tjOut = JSON.stringify({ item: withToJson });
            if (tjOut !== '{"item":{"key":"item","v":10}}') throw "toJSON: " + tjOut;
            const omitToJson = { a: { toJSON: function() { return undefined; } }, b: 2 };
            if (JSON.stringify(omitToJson) !== '{"b":2}') throw "omitToJson";
            if (JSON.stringify({ toJSON: function() { return undefined; } }) !== undefined) throw "rootToJsonUndef";

            // 5. Pretty printing (space number & string)
            const pretty = JSON.stringify({ a: 1, b: [2, 3] }, null, 2);
            if (pretty !== '{\\n  "a": 1,\\n  "b": [\\n    2,\\n    3\\n  ]\\n}') throw "pretty: " + pretty;

            // 6. Reviver & replacer (function & whitelist array)
            const revived = JSON.parse('{"a":1,"b":2}', (k, v) => typeof v === "number" ? v * 10 : v);
            if (revived.a !== 10 || revived.b !== 20) throw "reviver";
            const repArr = JSON.stringify({ a: 1, b: 2, c: 3 }, ["c", "a"]);
            if (repArr !== '{"c":3,"a":1}') throw "repArr: " + repArr;
            const repFn = JSON.stringify({ a: 1, b: 2 }, (k, v) => k === "b" ? undefined : (typeof v === "number" ? v + 5 : v));
            if (repFn !== '{"a":6}') throw "repFn: " + repFn;

            // 7. Large object (> 256 keys, tests overflow storage in parse + stringify)
            let bigJson = "{";
            for (let i = 0; i < 300; i++) {
                if (i > 0) bigJson = bigJson + ",";
                bigJson = bigJson + '"k' + i + '":' + i;
            }
            bigJson = bigJson + "}";
            const bigObj = JSON.parse(bigJson);
            if (bigObj.k0 !== 0 || bigObj.k299 !== 299) throw "bigObj";
            if (JSON.stringify(bigObj) !== bigJson) throw "bigRoundtrip";

            // 8. Error handling: syntax errors & circular structure
            let errs = 0;
            const badInputs = ["", "   ", "{bad:1}", "[1,]", "01", "+1", "1.", "1e", '"unterminated', "true false"];
            for (let i = 0; i < badInputs.length; i++) {
                try { JSON.parse(badInputs[i]); } catch (e) { errs++; }
            }
            if (errs !== badInputs.length) throw "syntax errs: " + errs;

            let circCaught = 0;
            const cyc = { x: 1 };
            cyc.self = cyc;
            try { JSON.stringify(cyc); } catch (e) { circCaught = 1; }
            if (circCaught !== 1) throw "circular";

            // 9. Multi-row round-trip (mini j3-json-1m)
            const rows = [];
            for (let i = 0; i < 64; i++) {
                rows.push({
                    id: i,
                    name: "station_entry_" + i + "_caltrain_express",
                    active: (i & 1) === 0,
                    score: (i * 17) % 1000,
                    tags: ["north", "local", "zone_" + (i & 7)],
                    meta: { platform: (i & 3) + 1, minute: i % 60 }
                });
            }
            const encoded = JSON.stringify(rows);
            const decoded = JSON.parse(encoded);
            const reencoded = JSON.stringify(decoded);
            if (reencoded !== encoded || decoded.length !== 64 || decoded[63].meta.minute !== 3) throw "rows";
            decoded.length;
            """

        // 1. Interpreter
        let interpVm = JSVM()
        let interpVal = try interpVm.evaluate(script)
        #expect(interpVal.asNumber == 64.0)

        // 2. C11 AOT + UBSan
        let aotVm = JSVM()
        let (aotVal, aotLib) = try aotVm.evaluateAOT(script, ubsan: true)
        _ = aotLib
        #expect(aotVal.asNumber == 64.0)

        // 3. Aggressive GC stress (triggers minor GC on every nursery allocation during JSON.parse!)
        let stressScript = """
            const rows = [];
            for (let i = 0; i < 32; i++) {
                rows.push({ id: i, f: i + 0.5, name: "row_" + i, tags: ["a", "b"], meta: { ok: true, n: i } });
            }
            const s = JSON.stringify(rows);
            const p = JSON.parse(s);
            const s2 = JSON.stringify(p);
            s2 === s ? p.length : -1;
            """
        let stressVm = JSVM(nurseryBytes: 32_768, oldSemiSpaceBytes: 1_048_576)
        stressVm.heap.gcStress = true
        let stressVal = try stressVm.evaluate(stressScript)
        #expect(stressVal.asNumber == 32.0)
        #expect(stressVm.heap.minorGCs > 20)
    }

    @Test("ES language constructs (switch, do-while, for-in/of, delete, in, try-finally, Errors, Function.call/apply/bind, Math) pass interpreter, AOT UBSan, and GC stress")
    func test262Phase1LanguageAndBuiltins() throws {
        let script = """
            // 1. switch with fallthrough & break
            function classify(x) {
                let out = "";
                switch (x) {
                    case 1:
                    case 2:
                        out += "low";
                        break;
                    case 3:
                        out += "mid-";
                    default:
                        out += "end";
                }
                return out;
            }
            if (classify(1) !== "low" || classify(2) !== "low" || classify(3) !== "mid-end" || classify(9) !== "end") throw "switch";

            // 2. do-while & compound assigns & comma sequence & unary ops
            let dw = 0, acc = 1;
            do {
                dw += 1;
                acc <<= 1;
            } while (dw < 4);
            if (dw !== 4 || acc !== 16 || (~0) !== -1 || void 42 !== undefined || (1, 2, 3) !== 3) throw "dowhile";

            // 3. try/catch/finally & Error hierarchy & instanceof
            let fin = 0;
            let caughtType = false;
            try {
                try {
                    JSON.parse("{bad");
                } finally {
                    fin += 1;
                }
            } catch (e) {
                caughtType = (e instanceof SyntaxError) && (e instanceof Error) && (e.constructor === SyntaxError);
            }
            if (!caughtType || fin !== 1) throw "errors";

            // 4. Function properties, prototype, call/apply/bind
            function Greeter(prefix) { this.prefix = prefix; }
            Greeter.tag = "v1";
            Greeter.prototype.say = function(who) { return this.prefix + ":" + who; };
            const g = new Greeter("hi");
            const bound = g.say.bind(g, "world");
            if (Greeter.tag !== "v1" || g.say.call({ prefix: "yo" }, "js") !== "yo:js" || g.say.apply(g, ["all"]) !== "hi:all" || bound() !== "hi:world") {
                throw "fn";
            }

            // 5. delete, in, for-in, for-of
            const obj = { a: 1, b: 2, c: 3 };
            if (!("b" in obj)) throw "in1";
            delete obj.b;
            if (("b" in obj) || obj.hasOwnProperty("b")) throw "del";
            let keys = "";
            for (var k in obj) keys += k;
            if (keys !== "ac") throw "forin:" + keys;
            let sum = 0;
            for (const v of [10, 20, 30]) sum += v;
            if (sum !== 60) throw "forof";

            // 6. Object.prototype.toString, Array-like map/join, Math edge cases
            if (Object.prototype.toString.call([1]) !== "[object Array]" || Object.prototype.toString.call(null) !== "[object Null]") throw "toString";
            const joined = Array.prototype.map.call({ 0: "a", 1: "b", length: 2 }, String).join("-");
            if (joined !== "a-b") throw "arraylike";
            if (!Number.isNaN(Math.pow(1, Infinity)) || Math.round(0.49999999999999994) !== 0 || Math.clz32(1) !== 31 || Math.hypot(3, 4) !== 5) throw "math";

            // 7. Non-constructor throws TypeError
            let ctorErr = false;
            try { new Math.abs(); } catch (e) { ctorErr = (e instanceof TypeError); }
            if (!ctorErr) throw "notctor";

            100;
            """

        let interpVm = JSVM()
        let interpVal = try interpVm.evaluate(script)
        #expect(interpVal.asNumber == 100.0)

        let aotVm = JSVM()
        let (aotVal, aotLib) = try aotVm.evaluateAOT(script, ubsan: true)
        _ = aotLib
        #expect(aotVal.asNumber == 100.0)

        let stressVm = JSVM(nurseryBytes: 32_768, oldSemiSpaceBytes: 1_048_576)
        stressVm.heap.gcStress = true
        let stressVal = try stressVm.evaluate(script)
        #expect(stressVal.asNumber == 100.0)
        #expect(stressVm.heap.minorGCs > 10)
    }

    @Test("ES Phase 2 (arguments, property descriptors, destructuring, rest/default params, spread, class expr, JSON.rawJSON) passes interpreter, AOT UBSan, and GC stress")
    func testESPhase2Conformance() throws {
        let script = """
            // 1. arguments object & lexical arrow capture
            function argSum(a) {
                const arrow = () => arguments.length;
                let total = 0;
                for (let i = 0; i < arguments.length; i++) total += arguments[i];
                return total * 10 + arrow();
            }
            if (argSum(1, 2, 3, 4) !== 104) throw "arguments";
            if (Object.prototype.toString.call((function() { return arguments; })()) !== "[object Arguments]") throw "argtag";

            // 2. Rest & default parameters
            function mix(a = 10, b = a + 5, ...rest) {
                return a + b + rest.length;
            }
            if (mix() !== 25 || mix(2, undefined, 9, 8) !== 11) throw "params";

            // 3. Array & object destructuring (decl, params, assignment, for-of)
            const [first, , third = 30, ...tail] = [1, 2, undefined, 4, 5];
            if (first !== 1 || third !== 30 || tail.length !== 2 || tail[1] !== 5) throw "arrdestr";
            const { x, y: renamed = 99, ...objRest } = { x: 7, z: 8 };
            if (x !== 7 || renamed !== 99 || objRest.z !== 8 || ("x" in objRest)) throw "objdestr";
            let swA = 1, swB = 2;
            [swA, swB] = [swB, swA];
            if (swA !== 2 || swB !== 1) throw "swap";
            let pairSum = 0;
            for (const [k, v] of [[1, 10], [2, 20]]) pairSum += k + v;
            if (pairSum !== 33) throw "forofdestr";

            // 4. Spread in arrays & calls, computed properties, object getters/setters, class expressions
            const merged = [0, ...[1, 2], 3];
            if (merged.length !== 4 || Math.max(...merged) !== 3) throw "spread";
            const keyName = "dyn";
            let backing = 5;
            const rich = { [keyName]: 42, get v() { return backing; }, set v(n) { backing = n * 2; } };
            rich.v = 6;
            if (rich.dyn !== 42 || rich.v !== 12) throw "richobj";
            const Box = class {
                static kind() { return "box"; }
                constructor(v = 3) { this.v = v; }
                getVal() { return this.v; }
            };
            if (Box.kind() !== "box" || new Box().getVal() !== 3 || new Box(9).getVal() !== 9) throw "classexpr";

            // 5. Property descriptors, builtin attrs, Symbol.toStringTag, Math.f16round/sumPrecise
            const piDesc = Object.getOwnPropertyDescriptor(Math, "PI");
            if (piDesc.writable || piDesc.enumerable || piDesc.configurable) throw "pidesc";
            const absName = Object.getOwnPropertyDescriptor(Math.abs, "name");
            if (absName.value !== "abs" || absName.writable || absName.enumerable || !absName.configurable) throw "fnmeta";
            if (Math[Symbol.toStringTag] !== "Math" || Object.prototype.toString.call(Math) !== "[object Math]") throw "tag";
            if (Math.f16round(1.5) !== 1.5 || Math.sumPrecise([1e20, 0.1, -1e20]) !== 0.1) throw "math2025";

            // 6. Boxed wrapper objects & JSON.rawJSON / isRawJSON
            const sObj = new String("abc");
            const nObj = new Number(42);
            const bObj = new Boolean(false);
            const jw = JSON.stringify([sObj, nObj, bObj]);
            if (typeof sObj !== "object" || sObj.valueOf() !== "abc" || jw !== '["abc",42,false]') throw "wrappers:" + typeof sObj + ":" + sObj.valueOf() + ":" + jw;
            const raw = JSON.rawJSON("12345678901234567890");
            if (!JSON.isRawJSON(raw) || JSON.isRawJSON({}) || JSON.stringify({ n: raw }) !== '{"n":12345678901234567890}') throw "rawjson";

            200;
            """

        let interpVm = JSVM()
        let interpVal = try interpVm.evaluate(script)
        #expect(interpVal.asNumber == 200.0)

        let aotVm = JSVM()
        let (aotVal, aotLib) = try aotVm.evaluateAOT(script, ubsan: true)
        _ = aotLib
        #expect(aotVal.asNumber == 200.0)

        let stressVm = JSVM(nurseryBytes: 32_768, oldSemiSpaceBytes: 1_048_576)
        stressVm.heap.gcStress = true
        let stressVal = try stressVm.evaluate(script)
        #expect(stressVal.asNumber == 200.0)
        #expect(stressVm.heap.minorGCs > 10)
    }

    @Test("AllocLoopOpt (hoisted nursery/globals/shapes/upval cells, bailout rollback, re-entry) passes UBSan, small nursery, and GC stress")
    func testAllocLoopOptBailoutAndReentry() throws {
        let script = """
            let last = null;
            const parts = ["ab", "cd", "efg", "hi"];
            const mixed = [1, 2, 3, "x"];

            function benchObj0(n) {
                let s = 0;
                for (let i = 0; i < n; i++) {
                    const o = {};
                    if (o !== last) { s += 1; last = o; }
                }
                return s;
            }

            function benchObj4(n) {
                let s = 0;
                for (let i = 0; i < n; i++) {
                    const o = { a: i, b: i + 1, c: i + 2, d: i + 3 };
                    if (o !== last) { s += o.a + o.d - 3; last = o; }
                }
                return s;
            }

            function benchArr4(n) {
                let s = 0;
                for (let i = 0; i < n; i++) {
                    const a = [i, i + 1, i + 2, i + 3];
                    if (a !== last) { s += a[0] + a[3] - 3; last = a; }
                }
                return s;
            }

            function benchClosure(n) {
                let s = 0;
                for (let i = 0; i < n; i++) {
                    const c = () => (i & 1);
                    if (c !== last) { s += c(); last = c; }
                }
                return s;
            }

            function benchConcat(n) {
                let s = 0;
                for (let i = 0; i < n; i++) {
                    const t = parts[i & 3] + parts[(i + 1) & 3];
                    s += t.length - 3;
                }
                return s;
            }

            // Edge cases: live-out shadow register + mid-loop bailout on non-SMI element
            function benchEdgeCases(n) {
                let lastIdx = 0;
                let acc = 0;
                for (let i = 0; i < n; i++) {
                    const o = { v: i & 7 };
                    lastIdx = o.v;
                    acc += o.v;
                }
                let mixedOut = "";
                for (let i = 0; i < 8; i++) {
                    const o = { k: i };
                    mixedOut += mixed[i & 3];
                    if (o !== last) last = o;
                }
                if (mixedOut !== "123x123x") throw "mixed:" + mixedOut;
                return lastIdx * 100000 + acc;
            }

            // Warm PICs on first call, then run enough iterations to trigger dozens of nursery-full bailouts & re-entries
            const w = benchObj0(4) + benchObj4(4) + benchArr4(4) + benchClosure(4) + benchConcat(4);
            const r1 = benchObj0(4000);
            const r2 = benchObj4(4000);
            const r3 = benchArr4(4000);
            const r4 = benchClosure(4000);
            const r5 = benchConcat(4000);
            const r6 = benchEdgeCases(2000);
            w + r1 + r2 + r3 + r4 + r5 + r6;
            """

        // 1. Interpreter baseline
        let interpVm = JSVM()
        let interpVal = try interpVm.evaluate(script)

        // 2. C11 AOT + UBSan with small 32 KB nursery -> forces 50+ nursery-full bailouts, minor GCs, and fast-loop re-entries!
        let smallNurseryVm = JSVM(nurseryBytes: 32_768, oldSemiSpaceBytes: 2_097_152)
        let (aotVal, aotLib) = try smallNurseryVm.evaluateAOT(script, moduleName: "alloc_loop_ubsan", ubsan: true)
        _ = aotLib
        #expect(aotVal.asNumber == interpVal.asNumber)
        #expect(smallNurseryVm.heap.minorGCs >= 15)

        // 3. C11 AOT + UBSan with gcStress = true (exercises bailout-to-general-loop path on every allocation)
        let stressVm = JSVM(nurseryBytes: 65_536, oldSemiSpaceBytes: 4_194_304)
        stressVm.heap.gcStress = true
        let smallStressScript = """
            let last = null;
            const parts = ["ab", "cd", "efg", "hi"];
            let s = 0;
            for (let i = 0; i < 64; i++) {
                const o = { a: i, b: i + 1, c: i + 2, d: i + 3 };
                const a = [i, i + 1, i + 2, i + 3];
                const t = parts[i & 3] + parts[(i + 1) & 3];
                if (o !== last) { s += o.a + a[3] + t.length; last = o; }
            }
            s;
            """
        let interpStress = try JSVM().evaluate(smallStressScript)
        let (aotStress, aotStressLib) = try stressVm.evaluateAOT(smallStressScript, moduleName: "alloc_loop_stress", ubsan: true)
        _ = aotStressLib
        #expect(aotStress.asNumber == interpStress.asNumber)
        #expect(stressVm.heap.minorGCs > 50)
    }

    @Test("Prototype cycle guards, sparse large Array, accessor descriptors, and RangeError stack guard pass interpreter, AOT UBSan, and GC stress")
    func testSafetyAndDescriptors() throws {
        let script = """
            // 1. Sparse large Array(2^32 - 1) does not OOM or trap
            const big = new Array(4294967295);
            if (big.length !== 4294967295) throw "biglen";
            if (big[0] !== undefined) throw "big0";

            // 2. Object.setPrototypeOf rejects cycles and immutable Object.prototype mutation
            let threwImmutable = false;
            try { Object.setPrototypeOf(Object.prototype, {}); } catch (e) { threwImmutable = (e instanceof TypeError); }
            if (!threwImmutable) throw "immutable";

            let threwCycle = false;
            const a = {};
            const b = Object.create(a);
            try { Object.setPrototypeOf(a, b); } catch (e) { threwCycle = (e instanceof TypeError); }
            if (!threwCycle) throw "cycle";

            // 3. Object.getOwnPropertyDescriptor returns accessor descriptor without invoking getter
            let getterHits = 0;
            const accObj = {
                get val() {
                    getterHits++;
                    const d = Object.getOwnPropertyDescriptor(accObj, "val");
                    return typeof d.get === "function" ? 42 : -1;
                }
            };
            const desc = Object.getOwnPropertyDescriptor(accObj, "val");
            if (getterHits !== 0) throw "invoked";
            if (typeof desc.get !== "function" || desc.set !== undefined || !desc.enumerable || !desc.configurable) throw "accdesc";
            if (accObj.val !== 42 || getterHits !== 1) throw "accval";

            const protoDesc = Object.getOwnPropertyDescriptor(Object.prototype, "__proto__");
            if (typeof protoDesc.get !== "function" || typeof protoDesc.set !== "function" || protoDesc.enumerable) throw "protodesc";

            // 4. Deep Swift-reentrant recursion throws RangeError cleanly
            let threwStack = false;
            function boom() { return boom.call(null); }
            try { boom(); } catch (e) { threwStack = (e instanceof RangeError); }
            if (!threwStack) throw "stack";

            100;
            """

        let interpVal = try JSVM().evaluate(script)
        #expect(interpVal.asNumber == 100.0)

        let (aotVal, aotLib) = try JSVM().evaluateAOT(script, moduleName: "safety_desc_ubsan", ubsan: true)
        _ = aotLib
        #expect(aotVal.asNumber == 100.0)

        let stressVm = JSVM(nurseryBytes: 32_768, oldSemiSpaceBytes: 1_048_576)
        stressVm.heap.gcStress = true
        let stressVal = try stressVm.evaluate(script)
        #expect(stressVal.asNumber == 100.0)
        #expect(stressVm.heap.minorGCs > 10)
    }

    @Test("ES2022 frontend (Unicode idents, private fields/methods, super.prop, labels, optional chaining, logical assign, RegExp) passes interpreter, AOT UBSan, and GC stress")
    func testFrontendES2022Features() throws {
        let script = """
            // 1. Unicode identifiers and \\u escapes
            const \\u0061lpha = 10;
            const β = 32;
            if (alpha + β !== 42) throw "unicode";

            // 2. Private class fields, methods, accessors, static blocks, computed methods, non-enumerable methods, super.prop
            const dynKey = "compute";
            class Base {
                #secret = 10;
                static #count = 0;
                static {
                    Base.#count = 5;
                }
                baseVal = 7;
                get #doubleSecret() { return this.#secret * 2; }
                set #doubleSecret(v) { this.#secret = v / 2; }
                #add(x) { return this.#doubleSecret + x; }
                read(x) { return this.#add(x); }
                write(v) { this.#doubleSecret = v; }
                static hasSecret(o) { return #secret in o; }
                static getCount() { return Base.#count; }
                greet() { return "hi:" + this.baseVal; }
                [dynKey](n) { return n * 3; }
            }
            const Sub = class extends Base {
                extra = 1;
                greet() { return super.greet() + "+" + this.extra; }
            };
            const s = new Sub();
            if (s.read(3) !== 23) throw "privread:" + s.read(3);
            s.write(40);
            if (s.read(1) !== 41) throw "privwrite";
            if (!Base.hasSecret(s) || Base.hasSecret({})) throw "privin";
            if (Base.getCount() !== 5) throw "staticblock";
            if (s.greet() !== "hi:7+1") throw "superprop:" + s.greet();
            if (s.compute(4) !== 12) throw "computed";
            if (Object.getOwnPropertyDescriptor(Base.prototype, "read").enumerable) throw "nonenum";
            if (Object.keys(s).indexOf("#secret") !== -1) throw "privleak";
            let brandThrew = false;
            try { Base.prototype.read.call({}, 1); } catch (e) { brandThrew = (e instanceof TypeError); }
            if (!brandThrew) throw "brand";

            // 3. Labeled break / continue
            let sum = 0;
            outer: for (let i = 0; i < 5; i++) {
                for (let j = 0; j < 5; j++) {
                    if (j === 2) continue outer;
                    if (i === 3) break outer;
                    sum += 1;
                }
            }
            if (sum !== 6) throw "label:" + sum;

            // 4. Optional chaining & logical assignment
            const deep = { a: { b: (x) => x + 1 } };
            const missing = null;
            if (deep?.a?.b?.(41) !== 42 || missing?.a?.b !== undefined) throw "optchain";
            let la = 0; la ||= 5; la &&= 9;
            let ln = null; ln ??= 11; ln ??= 99;
            if (la !== 9 || ln !== 11) throw "logassign";

            // 5. Function/class name inference & default-param length
            const fn = function() {};
            const arrFn = (a, b = 1, c) => a + b;
            const AnonCls = class {};
            if (fn.name !== "fn" || arrFn.name !== "arrFn" || arrFn.length !== 1 || AnonCls.name !== "AnonCls") throw "nameinfer";

            // 6. RegExp literals and destructuring defaults
            const re = /^ch[a-z]+$/i;
            if (!re.test("Chamois") || re.test("123")) throw "regexp";
            let da, db;
            ({ a: da = 10, b: db = 20 } = { a: 7 });
            if (da !== 7 || db !== 20) throw "dstrdef";

            debugger;
            300;
            """

        let interpVal = try JSVM().evaluate(script)
        #expect(interpVal.asNumber == 300.0)

        let (aotVal, aotLib) = try JSVM().evaluateAOT(script, moduleName: "frontend_es2022_ubsan", ubsan: true)
        _ = aotLib
        #expect(aotVal.asNumber == 300.0)

        let stressVm = JSVM(nurseryBytes: 32_768, oldSemiSpaceBytes: 2_097_152)
        stressVm.heap.gcStress = true
        let stressVal = try stressVm.evaluate(script)
        #expect(stressVal.asNumber == 300.0)
        #expect(stressVm.heap.minorGCs > 10)

        // Early SyntaxError checks
        #expect(throws: Error.self) { _ = try JSCompiler.compile("const x;") }
        #expect(throws: Error.self) { _ = try JSCompiler.compile("return 1;") }
        #expect(throws: Error.self) { _ = try JSCompiler.compile("-2 ** 2;") }
        #expect(throws: Error.self) { _ = try JSCompiler.compile("a ?? b || c;") }
        #expect(throws: Error.self) { _ = try JSCompiler.compile("let a = 1; let a = 2;") }
        #expect(throws: Error.self) { _ = try JSCompiler.compile("class C { #x; m() { delete this.#x; } }") }
    }

    @Test("Core JS semantics (strict mode, ReferenceError, typeof, var hoisting, arrow this, ToPrimitive, Symbol, try-finally abrupt completion) pass interpreter, AOT UBSan, and GC stress")
    func testCoreSemanticsPhase3() throws {
        let script = """
            // 1. ReferenceError on undeclared global read & safe typeof
            if (typeof neverDeclaredGlobal !== "undefined") throw "typeof-undef";
            let refThrew = false;
            try { let _ = neverDeclaredGlobal; } catch (e) { refThrew = (e instanceof ReferenceError); }
            if (!refThrew) throw "ref-read";

            // 2. Null/undefined property access throws TypeError
            let nullReadThrew = false;
            try { let _ = null.x; } catch (e) { nullReadThrew = (e instanceof TypeError); }
            if (!nullReadThrew) throw "null-read";
            let undefSetThrew = false;
            try { undefined.x = 1; } catch (e) { undefSetThrew = (e instanceof TypeError); }
            if (!undefSetThrew) throw "undef-set";

            // 3. Strict mode semantics (undeclared write, non-writable write, strict/sloppy this)
            function strictTests() {
                "use strict";
                if (this !== undefined) throw "strict-this";
                let undeclWrite = false;
                try { strictUndeclared = 1; } catch (e) { undeclWrite = (e instanceof ReferenceError); }
                if (!undeclWrite) throw "strict-undecl";
                const ro = {};
                Object.defineProperty(ro, "x", { value: 1, writable: false });
                let roThrew = false;
                try { ro.x = 2; } catch (e) { roThrew = (e instanceof TypeError); }
                if (!roThrew) throw "strict-ro";
                let primThrew = false;
                try { (42).foo = 1; } catch (e) { primThrew = (e instanceof TypeError); }
                if (!primThrew) throw "strict-prim";
                return true;
            }
            if (!strictTests()) throw "strict-fn";

            function sloppyThis() { return this === globalThis; }
            if (!sloppyThis() || !sloppyThis.call(null)) throw "sloppy-this";

            // 4. Lexical `this` in arrow functions
            const hostObj = {
                val: 77,
                makeArrow() { return () => () => this.val; }
            };
            if (hostObj.makeArrow()()() !== 77) throw "arrow-this";

            // 5. `var` hoisting across blocks and loops
            function hoistTest() {
                const before = v;
                if (true) { var v = 123; }
                for (var k = 0; k < 3; k++) {}
                return before === undefined && v === 123 && k === 3;
            }
            if (!hoistTest()) throw "hoist";

            // 6. ToPrimitive / Symbol.toPrimitive / valueOf / toString in +, ==, <, <=
            const custom = {
                [Symbol.toPrimitive](hint) {
                    return hint === "string" ? "str" : 10;
                }
            };
            if (custom + 5 !== 15 || String(custom) !== "str" || !(custom == 10) || !(custom < 11) || !(custom <= 10)) throw "toprim";
            const withValOf = { valueOf() { return 4; } };
            if (withValOf + 6 !== 10 || !(withValOf == 4) || !(withValOf < 5)) throw "valueof";

            // 7. Symbol typeof, prototype, description, Symbol.for/keyFor, and coercion TypeErrors
            const s1 = Symbol("desc");
            const s2 = Symbol();
            const sf1 = Symbol.for("shared");
            const sf2 = Symbol.for("shared");
            if (typeof s1 !== "symbol" || s1.description !== "desc" || s2.description !== undefined) throw "sym-desc";
            if (s1.toString() !== "Symbol(desc)" || String(s1) !== "Symbol(desc)") throw "sym-str";
            if (sf1 !== sf2 || Symbol.keyFor(sf1) !== "shared" || Symbol.keyFor(s1) !== undefined) throw "sym-for";
            if (Object.prototype.toString.call(s1) !== "[object Symbol]") throw "sym-tag";
            let symAddThrew = false;
            try { let _ = s1 + ""; } catch (e) { symAddThrew = (e instanceof TypeError); }
            if (!symAddThrew) throw "sym-add";
            let symNumThrew = false;
            try { let _ = +s1; } catch (e) { symNumThrew = (e instanceof TypeError); }
            if (!symNumThrew) throw "sym-num";

            // 8. try-finally runs on continue/break/return without leaking try handlers
            let finCount = 0;
            for (let i = 0; i < 3; i++) {
                try { continue; } catch (e) {} finally { finCount += 1; }
            }
            function retFin() {
                try { return 99; } finally { finCount += 10; }
            }
            if (retFin() !== 99 || finCount !== 13) throw "try-fin:" + finCount;

            // 9. %TypedArray%.prototype hierarchy and byteLength getter
            const u8 = new Uint8Array(8);
            const taProto = Object.getPrototypeOf(Uint8Array.prototype);
            const blGetter = Object.getOwnPropertyDescriptor(taProto, "byteLength").get;
            if (blGetter.call(u8) !== 8 || !(u8 instanceof Uint8Array) || (u8 instanceof Int32Array)) throw "ta-proto";

            400;
            """

        let interpVal = try JSVM().evaluate(script)
        #expect(interpVal.asNumber == 400.0)

        let (aotVal, aotLib) = try JSVM().evaluateAOT(script, moduleName: "core_semantics_p3_ubsan", ubsan: true)
        _ = aotLib
        #expect(aotVal.asNumber == 400.0)

        let stressVm = JSVM(nurseryBytes: 32_768, oldSemiSpaceBytes: 2_097_152)
        stressVm.heap.gcStress = true
        let stressVal = try stressVm.evaluate(script)
        #expect(stressVal.asNumber == 400.0)
        #expect(stressVm.heap.minorGCs > 10)

        // Strict-mode early SyntaxError checks
        #expect(throws: Error.self) { _ = try JSCompiler.compile("'use strict'; var x = 1; delete x;") }
        #expect(throws: Error.self) { _ = try JSCompiler.compile("'use strict'; function f(a, a) {}") }
        #expect(throws: Error.self) { _ = try JSCompiler.compile("'use strict'; var eval = 1;") }
        #expect(throws: Error.self) { _ = try JSCompiler.compile("'use strict'; arguments = 1;") }
    }

    @Test("Extended built-ins (Math.sumPrecise, Object freeze/seal/defineProperties/fromEntries/groupBy, Reflect, Array ES6-ES2023, String, Number, Date, JSON reviver context) pass interpreter, AOT UBSan, and GC stress")
    func testBuiltinsPhase4() throws {
        let script = """
            // 1. Exact Kulisch Math.sumPrecise with massive cancellation
            if (Math.sumPrecise([1e308, 1e308, 0.1, 0.1, 1e30, 0.1, -1e30, -1e308, -1e308]) !== 0.30000000000000004) throw "sumPrecise";

            // 2. Object extensibility, seal, freeze, defineProperties, create(p, props), fromEntries, hasOwn, groupBy
            const base = { inherited: 1 };
            const created = Object.create(base, {
                a: { value: 10, writable: true, enumerable: true, configurable: true },
                b: { get() { return this.a * 2; }, enumerable: true, configurable: true }
            });
            if (created.inherited !== 1 || created.a !== 10 || created.b !== 20 || !Object.hasOwn(created, "a") || Object.hasOwn(created, "inherited")) throw "obj-create";
            Object.seal(created);
            if (!Object.isSealed(created) || Object.isExtensible(created) || Object.isFrozen(created)) throw "obj-seal";
            Object.freeze(created);
            if (!Object.isFrozen(created)) throw "obj-freeze";
            const fromEnt = Object.fromEntries([["x", 1], ["y", 2]]);
            if (fromEnt.x !== 1 || fromEnt.y !== 2) throw "fromEntries";
            const grouped = Object.groupBy([1, 2, 3, 4], (n) => (n & 1) ? "odd" : "even");
            if (grouped.odd.length !== 2 || grouped.even[1] !== 4) throw "groupBy";

            // 3. Reflect namespace
            const rt = { k: 5 };
            if (!Reflect.has(rt, "k") || Reflect.get(rt, "k") !== 5) throw "refl-get";
            if (!Reflect.set(rt, "k", 9) || rt.k !== 9) throw "refl-set";
            if (!Reflect.deleteProperty(rt, "k") || Reflect.has(rt, "k")) throw "refl-del";
            if (!Reflect.preventExtensions(rt) || Reflect.isExtensible(rt) || Reflect.set(rt, "z", 1)) throw "refl-ext";
            if (Reflect.apply(Math.max, null, [3, 7, 2]) !== 7) throw "refl-apply";

            // 4. Array ES6-ES2023 methods
            const a1 = Array.from("abc");
            const a2 = Array.of(3, 1, 4, 1, 5);
            if (a1.join("") !== "abc" || a2.at(-1) !== 5) throw "arr-from-at";
            if (a2.find((x) => x > 3) !== 4 || a2.findLastIndex((x) => x === 1) !== 3) throw "arr-find";
            if ([[1, [2]], 3].flat(2).join(",") !== "1,2,3") throw "arr-flat";
            if ([1, 2].flatMap((x) => [x, x * 10]).join(",") !== "1,10,2,20") throw "arr-flatMap";
            const mut = [1, 2, 3, 4];
            if (mut.shift() !== 1 || mut.unshift(9, 8) !== 5 || mut.join(",") !== "9,8,2,3,4") throw "arr-shift";
            const del = mut.splice(1, 2, 77);
            if (del.join(",") !== "8,2" || mut.join(",") !== "9,77,3,4") throw "arr-splice";
            if (mut.toSorted((x, y) => x - y).join(",") !== "3,4,9,77" || mut[0] !== 9) throw "arr-toSorted";
            if (mut.toReversed().join(",") !== "4,3,77,9" || mut.with(1, 5).join(",") !== "9,5,3,4") throw "arr-immutable";
            if ([1, 2, 3, 4, 5].copyWithin(0, 3).join(",") !== "4,5,3,4,5") throw "arr-copyWithin";
            if ([1, 2, 3].fill(0, 1, 3).join(",") !== "1,0,0") throw "arr-fill";

            // 5. String, Number, Date, global functions
            if (String.fromCodePoint(65, 66) !== "AB" || "hi".padStart(5, "0") !== "000hi" || "hi".padEnd(4, "!") !== "hi!!") throw "str-pad";
            if ("  x  ".trimStart() !== "x  " || "  x  ".trimEnd() !== "  x" || "a-b-a".replaceAll("a", "z") !== "z-b-z") throw "str-trim-rep";
            if ((3.14159).toFixed(2) !== "3.14" || Number.prototype.valueOf() !== 0 || Boolean.prototype.toString() !== "false") throw "num-bool-proto";
            const d = new Date(Date.UTC(2025, 0, 15, 12, 30, 0));
            if (d.toISOString() !== "2025-01-15T12:30:00.000Z" || d.getTime() !== Date.UTC(2025, 0, 15, 12, 30, 0)) throw "date";
            if (isNaN("foo") !== true || isFinite("42") !== true || parseFloat("\\uFEFF3.5") !== 3.5) throw "globals";

            // 6. JSON.parse reviver ES2025 context.source & deletion
            let sawSrc = "";
            const parsed = JSON.parse('{"keep": 1.00, "drop": 2}', (k, v, ctx) => {
                if (k === "keep") sawSrc = ctx.source;
                if (k === "drop") return undefined;
                return v;
            });
            if (sawSrc !== "1.00" || parsed.keep !== 1 || ("drop" in parsed)) throw "json-reviver:" + sawSrc;

            500;
            """

        let interpVal = try JSVM().evaluate(script)
        #expect(interpVal.asNumber == 500.0)

        let (aotVal, aotLib) = try JSVM().evaluateAOT(script, moduleName: "builtins_p4_ubsan", ubsan: true)
        _ = aotLib
        #expect(aotVal.asNumber == 500.0)

        let stressVm = JSVM(nurseryBytes: 32_768, oldSemiSpaceBytes: 2_097_152)
        stressVm.heap.gcStress = true
        let stressVal = try stressVm.evaluate(script)
        #expect(stressVal.asNumber == 500.0)
        #expect(stressVm.heap.minorGCs > 10)
    }

    @Test("VM thread safety (.locked re-entrancy, parallel AOT VMs, .assertSingleThread handoff) works cleanly")
    func testThreadSafetyModesAndReentrancy() throws {
        // 1. Single LockedJSVM accessed concurrently from 8 threads with JS -> Swift -> JS re-entrant callbacks
        let lockedVm = LockedJSVM(validateForeignValues: true)
        try lockedVm.withVM { vm in
            let bumpFn = try vm.registerNativeFunction({ innerVm, _, args in
                // Re-entrant call into the same VM from inside JS execution must not deadlock!
                let delta = args.count > 0 ? (args[0].asNumber ?? 0) : 0
                let cur = innerVm.getGlobal("counter").asNumber ?? 0
                let next = cur + delta
                try innerVm.setGlobal("counter", .number(next))
                _ = try innerVm.allocString("tick-\(Int(next))")
                return .number(next)
            }, name: "nativeBump", length: 1)
            try vm.setGlobal("counter", .number(0))
            try vm.setGlobal("nativeBump", bumpFn)
            _ = try vm.evaluate("""
                function step(k) {
                    return nativeBump(k);
                }
                """)
        }

        let workerCount = 8
        let itersPerWorker = 40
        let errors = OSAllocatedUnfairLock<[String]>(initialState: [])
        DispatchQueue.concurrentPerform(iterations: workerCount) { worker in
            for i in 0..<itersPerWorker {
                do {
                    try lockedVm.withVM { vm in
                        let fn = vm.getGlobal("step")
                        let res = try vm.call(fn, args: [.number(Double((worker + i) % 3 + 1))])
                        if res.asNumber == nil {
                            errors.withLock { $0.append("non-number result") }
                        }
                    }
                } catch {
                    errors.withLock { $0.append("\(error)") }
                }
            }
        }
        #expect(errors.withLock { $0.isEmpty })

        let expectedSum: Double = (0..<workerCount).reduce(0.0) { acc, w in
            acc + (0..<itersPerWorker).reduce(0.0) { s, i in s + Double((w + i) % 3 + 1) }
        }
        let finalCounter = lockedVm.withVM { vm in vm.getGlobal("counter").asNumber }
        #expect(finalCounter == expectedSum)

        // 2. Parallel independent JSVMs sharing one BytecodeModule and one CompiledAOTLibrary
        let sharedBytecode = try JSCompiler.compile("""
            function fibSum(n) {
                let a = 0, b = 1, s = 0;
                for (let i = 0; i < n; i++) {
                    s += a;
                    const t = a + b;
                    a = b;
                    b = t;
                }
                return s;
            }
            fibSum(20);
            """, moduleName: "parallel_aot_shared")
        let sharedAot = try ClangAOTDriver.compileAndLoad(sharedBytecode, ubsan: true)
        let parallelResults = OSAllocatedUnfairLock<[Double]>(initialState: Array(repeating: -1, count: 4))
        DispatchQueue.concurrentPerform(iterations: 4) { idx in
            do {
                let vm = JSVM()
                let loaded = try vm.loadModule(sharedBytecode)
                try vm.registerAOTModule(sharedAot.modulePointer, for: loaded)
                let res = try vm.run(loaded)
                parallelResults.withLock { $0[idx] = res.asNumber ?? -2 }
            } catch {
                parallelResults.withLock { $0[idx] = -3 }
            }
        }
        let expectedFibSum = 10_945.0
        for r in parallelResults.withLock({ $0 }) {
            #expect(r == expectedFibSum)
        }

        // 3. .assertSingleThread mode with explicit bindToCurrentThread() handoff
        nonisolated(unsafe) let singleVm = JSVM(configuration: JSVMConfiguration(threadSafety: .assertSingleThread))
        let bgOk = OSAllocatedUnfairLock<Bool>(initialState: false)
        let sem = DispatchSemaphore(value: 0)
        DispatchQueue.global().async {
            singleVm.bindToCurrentThread()
            let val = try? singleVm.evaluate("6 * 7")
            bgOk.withLock { $0 = (val?.asNumber == 42.0) }
            sem.signal()
        }
        sem.wait()
        #expect(bgOk.withLock { $0 })
    }

    @Test("Cross-runtime safeguards (validateForeignValues, generational HostRoot, JSTransferValue, direct clone, zero-copy ArrayBuffer transfer)")
    func testCrossRuntimeSafeguardsAndTransfer() throws {
        let cfg = JSVMConfiguration(threadSafety: .locked, validateForeignValues: true)
        let vmA = JSVM(configuration: cfg)
        let vmB = JSVM(configuration: cfg)
        #expect(vmA.vmId != vmB.vmId)

        // 1. validateForeignValues rejects values allocated in vmA when passed into vmB
        let foreignStr = try vmA.allocString("from-A")
        let foreignObj = try vmA.evaluate("({ a: 1, b: 'hello' })")
        let foreignFn = try vmA.evaluate("(function(x) { return x + 1; })")

        #expect(throws: VMError.self) {
            try vmB.setGlobal("badStr", foreignStr)
        }
        #expect(throws: VMError.self) {
            try vmB.setGlobal("badObj", foreignObj)
        }
        #expect(throws: VMError.self) {
            _ = try vmB.call(foreignFn, args: [.number(1)])
        }
        #expect(throws: VMError.self) {
            _ = try vmB.getPropertyThrowing(foreignObj, atomId: vmB.internAtom("a"))
        }
        #expect(throws: VMError.self) {
            _ = try vmB.jsonStringify(foreignObj)
        }
        #expect(vmB.readString(foreignStr) == nil)
        #expect(vmB.withReadView { $0.asciiBytes(of: foreignStr) } == nil)

        // 2. Generational flat HostRoot table invalidates unpinned handles even after slot reuse
        let r1 = vmA.pinRoot(foreignStr)
        #expect(vmA.readString(vmA.getRoot(r1)) == "from-A")
        vmA.unpinRoot(r1)
        let replacement = try vmA.allocString("new-slot-occupant")
        let r2 = vmA.pinRoot(replacement)
        #expect(vmA.getRoot(r1).isUndefined) // stale handle must NOT alias r2!
        #expect(vmA.readString(vmA.getRoot(r2)) == "new-slot-occupant")
        vmA.unpinRoot(r2)

        // 3. JSTransferValue export/import roundtrip across VMs (including GC stress)
        let payloadA = try vmA.evaluate("""
            ({
                title: "chamois",
                nums: [1.5, 2.5, 3.5],
                mixed: [true, null, "ok", { nested: 42 }],
                u8: new Uint8Array([10, 20, 30, 40]),
                i32: new Int32Array([-5, 0, 999]),
                f64: new Float64Array([1.25, -3.5])
            })
            """)
        let snapshot = try vmA.exportTransferValue(payloadA)
        vmB.heap.gcStress = true
        let importedB = try vmB.importTransferValue(snapshot)
        try vmB.setGlobal("imported", importedB)
        let checkImport = try vmB.evaluate("""
            imported.title === "chamois" &&
            imported.nums.length === 3 && imported.nums[2] === 3.5 &&
            imported.mixed[0] === true && imported.mixed[1] === null &&
            imported.mixed[2] === "ok" && imported.mixed[3].nested === 42 &&
            imported.u8[3] === 40 && imported.i32[0] === -5 && imported.i32[2] === 999 &&
            imported.f64[1] === -3.5;
            """)
        #expect(checkImport == .true)
        vmB.heap.gcStress = false

        // Reject cycles and closures cleanly
        let cyclic = try vmA.evaluate("const c = {}; c.self = c; c;")
        #expect(throws: VMError.self) { _ = try vmA.exportTransferValue(cyclic) }
        #expect(throws: VMError.self) { _ = try vmA.exportTransferValue(foreignFn) }

        // 4. Direct cage-to-cage clone (fast path without JSON or intermediate Swift boxes)
        let clonedB = try vmB.clone(payloadA, from: vmA)
        try vmB.setGlobal("cloned", clonedB)
        let checkClone = try vmB.evaluate("""
            cloned.title === "chamois" && cloned.nums[1] === 2.5 &&
            cloned.mixed[3].nested === 42 && cloned.u8[1] === 20 &&
            cloned.i32[2] === 999 && cloned.f64[0] === 1.25;
            """)
        #expect(checkClone == .true)

        // Same-VM clone under gcStress
        vmA.heap.gcStress = true
        let sameClone = try vmA.clone(payloadA, from: vmA)
        try vmA.setGlobal("sameClone", sameClone)
        let checkSame = try vmA.evaluate("sameClone !== null && sameClone.title === 'chamois' && sameClone.nums[0] === 1.5;")
        #expect(checkSame == .true)
        vmA.heap.gcStress = false

        // 5. Zero-copy ArrayBuffer & TypedArray ownership transfer with source detachment
        let bytesA: [UInt8] = [1, 2, 3, 4, 5, 6, 7, 8]
        let (taA, abA) = try bytesA.withUnsafeBufferPointer { try vmA.allocTypedArray(copying: $0) }
        let originalAddr = vmA.withReadView { view -> UInt in
            UInt(bitPattern: view.uint8Bytes(of: taA)?.baseAddress)
        }
        #expect(originalAddr != 0)

        vmB.heap.gcStress = true
        let taB = try vmB.transferTypedArray(taA, from: vmA)
        vmB.heap.gcStress = false

        // Source ArrayBuffer must be detached immediately; destination must point to exact same bytes!
        #expect(vmA.getProperty(abA, atomId: vmA.internAtom("byteLength")).asNumber == 0.0)
        #expect(vmA.withReadView { $0.uint8Bytes(of: taA) } == nil)
        let movedAddr = vmB.withReadView { view -> UInt in
            UInt(bitPattern: view.uint8Bytes(of: taB)?.baseAddress)
        }
        #expect(movedAddr == originalAddr) // Zero-copy verified!
        try vmB.setGlobal("transferredU8", taB)
        let sumMoved = try vmB.evaluate("""
            let s = 0;
            for (let i = 0; i < transferredU8.length; i++) s += transferredU8[i];
            s;
            """)
        #expect(sumMoved.asNumber == 36.0)

        // Borrowed non-owning buffer from DetachedBufferScope must be rejected on transfer
        var stackBuf: [UInt8] = [9, 8, 7, 6]
        try stackBuf.withUnsafeMutableBufferPointer { rawBuf in
            try vmA.withDetachedBuffers { scope in
                let borrowedTa = try scope.borrowUint8Array(rawBuf)
                #expect(throws: VMError.self) {
                    _ = try vmB.transferTypedArray(borrowedTa, from: vmA)
                }
            }
        }
    }

    @Test("JSI Phase 1 core primitives (Symbol cell, BigInt, TypedArrays, DataView, Map/Set/WeakMap/WeakSet, Proxy, Promise/microtasks, HostObject, NativeState, HostFunction, WeakObject, UTF-16 WTF-8) pass interpreter, AOT UBSan, and GC stress")
    func testJSIPrimitivesPhase1() throws {
        // 1. JS language primitives across Interpreter, C11 AOT (UBSan), and gcStress
        let script = """
            // Dedicated CH_CELL_SYMBOL
            const s1 = Symbol("alpha");
            const s2 = Symbol("alpha");
            if (typeof s1 !== "symbol" || s1 === s2 || s1.description !== "alpha") throw "sym-basic";
            const g1 = Symbol.for("shared");
            const g2 = Symbol.for("shared");
            if (g1 !== g2 || Symbol.keyFor(g1) !== "shared" || Symbol.keyFor(s1) !== undefined) throw "sym-global";
            const symHolder = { [s1]: 123, visible: 456 };
            const ownSyms = Object.getOwnPropertySymbols(symHolder);
            if (ownSyms.length !== 1 || ownSyms[0] !== s1 || typeof ownSyms[0] !== "symbol") throw "sym-own";
            if (Object.keys(symHolder).join(",") !== "visible") throw "sym-keys";

            // Arbitrary-precision BigInt (CH_CELL_BIGINT)
            const bigA = 9007199254740993n;
            const bigB = 0x1_0000_0000_0000_0000n;
            if (typeof bigA !== "bigint" || Boolean(0n) !== false || Boolean(1n) !== true) throw "bi-typeof";
            if (bigA + 2n !== 9007199254740995n) throw "bi-add";
            if (bigB * 2n !== 0x20000000000000000n) throw "bi-mul";
            if ((bigB / 16n).toString(16) !== "1000000000000000") throw "bi-div-hex";
            if ((100n % 7n) !== 2n || (-100n % 7n) !== -2n) throw "bi-mod";
            if ((2n ** 65n) !== 36893488147419103232n) throw "bi-pow";
            if (~1n !== -2n || ~(-1n) !== 0n) throw "bi-not";
            let biCnt = 10n;
            biCnt++;
            if (biCnt !== 11n) throw "bi-inc";
            if ((0b1100n & 0b1010n) !== 0b1000n || (0b1100n | 0b1010n) !== 0b1110n || (0b1100n ^ 0b1010n) !== 0b0110n) throw "bi-bits";
            if ((1n << 70n) >> 68n !== 4n) throw "bi-shift";
            if (!(10n == 10 && 10n !== 10 && 10n < 10.5 && 10.5 > 10n && 10n == "10")) throw "bi-cmp";
            if (BigInt.asUintN(8, -1n) !== 255n || BigInt.asIntN(8, 255n) !== -1n) throw "bi-asN";
            let threwMix = false;
            try { const bad = 1n + 1; } catch (e) { threwMix = true; }
            if (!threwMix) throw "bi-mix";
            let threwUshr = false;
            try { const bad2 = 1n >>> 1n; } catch (e) { threwUshr = true; }
            if (!threwUshr) throw "bi-ushr";
            let threwJson = false;
            try { JSON.stringify({ x: 1n }); } catch (e) { threwJson = true; }
            if (!threwJson) throw "bi-json";

            // All 11 TypedArrays + Symbol.toStringTag + DataView + ArrayBuffer.isView
            const i8 = new Int8Array([-128, 127]);
            const u8c = new Uint8ClampedArray([-5, 128.5, 300]);
            const i16 = new Int16Array([-32000, 32000]);
            const u16 = new Uint16Array([65535]);
            const u32 = new Uint32Array([4000000000]);
            const f32 = new Float32Array([1.5]);
            const bi64 = new BigInt64Array([-9007199254740993n, 42n]);
            const bu64 = new BigUint64Array([18446744073709551615n]);
            if (i8[0] !== -128 || u8c[0] !== 0 || u8c[1] !== 128 || u8c[2] !== 255) throw "ta-8";
            if (i16[0] !== -32000 || u16[0] !== 65535 || u32[0] !== 4000000000 || f32[0] !== 1.5) throw "ta-16-32";
            if (bi64[0] !== -9007199254740993n || bu64[0] !== 18446744073709551615n) throw "ta-bi64";
            if (i8[Symbol.toStringTag] !== "Int8Array" || u8c[Symbol.toStringTag] !== "Uint8ClampedArray") throw "ta-tag1";
            if (bi64[Symbol.toStringTag] !== "BigInt64Array" || f32[Symbol.toStringTag] !== "Float32Array") throw "ta-tag2";
            if (!ArrayBuffer.isView(i8) || !ArrayBuffer.isView(bi64) || ArrayBuffer.isView({})) throw "ab-isView";
            const sub = i8.subarray(1);
            if (sub.length !== 1 || sub[0] !== 127 || sub.byteOffset !== 1) throw "ta-subarray";
            const dvBuf = new ArrayBuffer(16);
            const dv = new DataView(dvBuf);
            dv.setInt16(0, -1234, true);
            dv.setFloat64(4, 3.25, false);
            if (!ArrayBuffer.isView(dv) || dv.getInt16(0, true) !== -1234 || dv.getFloat64(4, false) !== 3.25) throw "dataview";

            // Map, Set, WeakMap, WeakSet
            const m = new Map([["a", 1], ["b", 2]]);
            m.set(NaN, 99);
            if (m.size !== 3 || m.get("a") !== 1 || m.get(NaN) !== 99 || !m.has("b")) throw "map";
            m.delete("a");
            if (m.size !== 2 || m.has("a")) throw "map-del";
            const st = new Set([1, 2, 2, 3]);
            if (st.size !== 3 || !st.has(2)) throw "set";
            const wm = new WeakMap();
            const wk = { id: 1 };
            wm.set(wk, "secret");
            if (!wm.has(wk) || wm.get(wk) !== "secret") throw "weakmap";
            const ws = new WeakSet([wk]);
            if (!ws.has(wk)) throw "weakset";

            // Proxy & Proxy.revocable
            const target = { x: 10 };
            const proxy = new Proxy(target, {
                get(t, prop) { return prop === "x" ? t.x * 2 : t[prop]; },
                set(t, prop, v) { t[prop] = v + 1; return true; },
                has(t, prop) { return prop === "magic" || (prop in t); }
            });
            proxy.y = 5;
            if (proxy.x !== 20 || target.y !== 6 || !("magic" in proxy)) throw "proxy-basic";
            const fnProxy = new Proxy(function(a, b) { return a + b; }, {
                apply(t, thisArg, args) { return t(args[0], args[1]) * 10; }
            });
            if (fnProxy(2, 3) !== 50) throw "proxy-apply";
            const rev = Proxy.revocable({ k: 1 }, {});
            if (rev.proxy.k !== 1) throw "proxy-rev-before";
            rev.revoke();
            let revThrew = false;
            try { const _ = rev.proxy.k; } catch (e) { revThrew = true; }
            if (!revThrew) throw "proxy-rev-after";

            777;
            """

        let interpVal = try JSVM().evaluate(script)
        #expect(interpVal.asNumber == 777.0)

        let (aotVal, aotLib) = try JSVM().evaluateAOT(script, moduleName: "jsi_phase1_ubsan", ubsan: true)
        _ = aotLib
        #expect(aotVal.asNumber == 777.0)

        let stressVm = JSVM(nurseryBytes: 32_768, oldSemiSpaceBytes: 2_097_152)
        stressVm.heap.gcStress = true
        let stressVal = try stressVm.evaluate(script)
        #expect(stressVal.asNumber == 777.0)
        #expect(stressVm.heap.minorGCs > 10)

        // 2. Promise + microtask FIFO ordering + incremental drainMicrotasks
        let promiseVm = JSVM()
        _ = try promiseVm.evaluate("""
            const log = [];
            queueMicrotask(() => log.push("q1"));
            Promise.resolve(10).then(x => { log.push("p1:" + x); return x * 2; }).then(y => log.push("p2:" + y));
            Promise.all([Promise.resolve(1), Promise.resolve(2)]).then(xs => log.push("all:" + xs.join("+")));
            """)
        #expect(promiseVm.hasPendingMicrotasks)
        let drainedOne = try promiseVm.drainMicrotasks(maxTasks: 1)
        #expect(!drainedOne)
        let drainedAll = try promiseVm.drainMicrotasks()
        #expect(drainedAll)
        #expect(!promiseVm.hasPendingMicrotasks)
        let logStr = try promiseVm.evaluate("log.join(',')")
        #expect(promiseVm.readString(logStr) == "q1,p1:10,p2:20,all:1+2")

        // 3. JSIHostObject, NativeState, GC-collectible JSIHostFunction, WeakObject, & External ArrayBuffer finalization
        final class CounterBox {
            var count: Int = 0
            var released: Bool = false
        }
        let vm = JSVM(nurseryBytes: 32_768, oldSemiSpaceBytes: 1_048_576)

        // 3a. JSIHostObject get/set/keys/proto + GC release
        let hostBox = CounterBox()
        let hostCtx = Unmanaged.passRetained(hostBox).toOpaque()
        let hostObj = try vm.allocJsiHostObject(
            context: hostCtx,
            get: { state, ctx, atomId, outVal in
                let vm2 = Unmanaged<JSVM>.fromOpaque(state.assumingMemoryBound(to: ChVmState.self).pointee.swiftVm!).takeUnretainedValue()
                let box = Unmanaged<CounterBox>.fromOpaque(ctx).takeUnretainedValue()
                if vm2.atomName(atomId) == "value" {
                    outVal.pointee = JSValue.number(Double(box.count)).raw
                } else {
                    outVal.pointee = CH_ETAG_UNDEFINED
                }
                return CH_DISPATCH_OK
            },
            set: { state, ctx, atomId, valRaw in
                let vm2 = Unmanaged<JSVM>.fromOpaque(state.assumingMemoryBound(to: ChVmState.self).pointee.swiftVm!).takeUnretainedValue()
                let box = Unmanaged<CounterBox>.fromOpaque(ctx).takeUnretainedValue()
                if vm2.atomName(atomId) == "value" {
                    box.count = Int(JSValue(raw: valRaw).asNumber ?? 0)
                }
                return CH_DISPATCH_OK
            },
            keys: { state, _, outArr in
                let vm2 = Unmanaged<JSVM>.fromOpaque(state.assumingMemoryBound(to: ChVmState.self).pointee.swiftVm!).takeUnretainedValue()
                if let arr = try? vm2.allocArray(capacity: 1, elementsKind: UInt16(CH_ELEM_PACKED_SV)),
                   let s = try? vm2.allocString("value") {
                    try? vm2.arrayPush(arrayVal: arr, element: s)
                    outArr.pointee = arr.raw
                }
                return CH_DISPATCH_OK
            },
            release: { ctx in
                let box = Unmanaged<CounterBox>.fromOpaque(ctx).takeRetainedValue()
                box.released = true
            }
        )
        try vm.setGlobal("ho", hostObj)
        let hoRes = try vm.evaluate("""
            (() => {
                ho.value = 42;
                const child = Object.create(ho);
                return ho.value === 42 && child.value === 42 && Object.keys(ho).join(",") === "value";
            })();
            """)
        #expect(hoRes == .true)
        #expect(vm.isJsiHostObject(vm.getGlobal("ho")))
        try vm.setGlobal("ho", .undefined)
        try vm.collectMajorGC()
        #expect(hostBox.released)

        // 3b. NativeState attach, invisibility to JS, overwrite release, nil reset, & GC release
        let nsBox1 = CounterBox()
        let nsBox2 = CounterBox()
        let holder = try vm.evaluate("({ a: 1 })")
        let holderRoot = vm.pinRoot(holder)
        #expect(!vm.hasNativeState(vm.getRoot(holderRoot)))
        try vm.setNativeState(vm.getRoot(holderRoot), context: Unmanaged.passRetained(nsBox1).toOpaque()) { ctx in
            Unmanaged<CounterBox>.fromOpaque(ctx).takeRetainedValue().released = true
        }
        #expect(vm.hasNativeState(vm.getRoot(holderRoot)))
        #expect(vm.getNativeStateContext(vm.getRoot(holderRoot)) != nil)
        try vm.setGlobal("nsHolder", vm.getRoot(holderRoot))
        let nsInvisible = try vm.evaluate("""
            Object.keys(nsHolder).join(",") === "a" &&
            Object.getOwnPropertyNames(nsHolder).join(",") === "a" &&
            Object.getOwnPropertySymbols(nsHolder).length === 0 &&
            JSON.stringify(nsHolder) === '{"a":1}';
            """)
        #expect(nsInvisible == .true)
        // Overwrite releases nsBox1 immediately
        try vm.setNativeState(vm.getRoot(holderRoot), context: Unmanaged.passRetained(nsBox2).toOpaque()) { ctx in
            Unmanaged<CounterBox>.fromOpaque(ctx).takeRetainedValue().released = true
        }
        #expect(nsBox1.released)
        #expect(!nsBox2.released)
        // Unroot holder and run major GC -> releases nsBox2
        vm.unpinRoot(holderRoot)
        try vm.setGlobal("nsHolder", .undefined)
        try vm.collectMajorGC()
        #expect(nsBox2.released)
        // Resetting with nil keeps hasNativeState == true while getNativeStateContext == nil
        let holder2 = try vm.evaluate("({})")
        let h2Root = vm.pinRoot(holder2)
        try vm.setNativeState(vm.getRoot(h2Root), context: nil, release: nil)
        #expect(vm.hasNativeState(vm.getRoot(h2Root)))
        #expect(vm.getNativeStateContext(vm.getRoot(h2Root)) == nil)
        vm.unpinRoot(h2Root)

        // 3c. GC-collectible JSIHostFunction
        let fnBox = CounterBox()
        let hostFn = try vm.allocJsiHostFunction(
            name: "addTen",
            paramCount: 1,
            context: Unmanaged.passRetained(fnBox).toOpaque(),
            call: { _, ctx, _, args, argc, outRet in
                let box = Unmanaged<CounterBox>.fromOpaque(ctx).takeUnretainedValue()
                box.count += 1
                let x = (argc > 0 && args != nil) ? (JSValue(raw: args![0]).asNumber ?? 0) : 0
                outRet.pointee = JSValue.number(x + 10.0).raw
                return CH_DISPATCH_OK
            },
            release: { ctx in
                Unmanaged<CounterBox>.fromOpaque(ctx).takeRetainedValue().released = true
            }
        )
        try vm.setGlobal("addTen", hostFn)
        let fnCheck = try vm.evaluate("addTen.name === 'addTen' && addTen.length === 1 && addTen(5) === 15;")
        #expect(fnCheck == .true)
        #expect(fnBox.count == 1)
        try vm.setGlobal("addTen", .undefined)
        try vm.collectMajorGC()
        #expect(fnBox.released)

        // 3d. WeakObject survives minor + major GC while rooted, collects after unrooting
        let weakTarget = try vm.evaluate("({ tag: 'alive' })")
        let weakTargetRoot = vm.pinRoot(weakTarget)
        let weakHandle = vm.allocWeakObject(vm.getRoot(weakTargetRoot))
        try vm.collectMinorGC()
        try vm.collectMajorGC()
        let lockedAlive = vm.lockWeakObject(weakHandle)
        #expect(vm.readString(vm.getProperty(lockedAlive, atomId: vm.internAtom("tag"))) == "alive")
        vm.unpinRoot(weakTargetRoot)
        try vm.collectMajorGC()
        #expect(vm.lockWeakObject(weakHandle).isUndefined)
        vm.releaseWeakObject(weakHandle)

        // 3e. External MutableBuffer ArrayBuffer + owner retrieval + GC release
        let extBox = CounterBox()
        let rawMem = UnsafeMutablePointer<UInt8>.allocate(capacity: 4)
        rawMem[0] = 10; rawMem[1] = 20; rawMem[2] = 30; rawMem[3] = 40
        let extOwner = Unmanaged.passRetained(extBox).toOpaque()
        let extAb = try vm.allocExternalArrayBuffer(data: rawMem, byteLength: 4, owner: extOwner) { owner in
            Unmanaged<CounterBox>.fromOpaque(owner).takeRetainedValue().released = true
        }
        #expect(vm.tryGetExternalBufferOwner(extAb) == extOwner)
        try vm.setGlobal("extAb", extAb)
        let extSum = try vm.evaluate("(() => { const u = new Uint8Array(extAb); return u[0] + u[1] + u[2] + u[3]; })();")
        #expect(extSum.asNumber == 100.0)
        try vm.setGlobal("extAb", .undefined)
        try vm.collectMajorGC()
        #expect(extBox.released)
        rawMem.deallocate()

        // 3f. Error.stack contains sourceURL
        let mod = try JSCompiler.compile("function boom() { return new Error('kaboom').stack; } boom();")
        let loaded = try vm.loadModule(mod, sourceURL: "app://bundle/main.js")
        let stackVal = try vm.run(loaded)
        let stackStr = vm.readString(stackVal) ?? ""
        #expect(stackStr.contains("boom"))
        #expect(stackStr.contains("app://bundle/main.js"))

        // 3g. Lossless UTF-16 <-> WTF-8 lone surrogates
        let utf16Input: [UInt16] = [0x0041, 0xD83D, 0xDE00, 0xD800, 0x0042, 0xDC00] // "A😀<high>B<low>"
        let sVal = try utf16Input.withUnsafeBufferPointer { buf in
            try vm.allocStringFromUTF16(buf.baseAddress, count: buf.count)
        }
        let roundtrip = vm.readStringUTF16(sVal)
        #expect(roundtrip == utf16Input)
        try vm.setGlobal("surStr", sVal)
        #expect(try vm.evaluate("surStr.length").asNumber == 6.0)
    }

    @Test("Phase 3 ExpoModulesJSI compatibility and performance invariants (proto PIC guard, async/await lowering, ISO Date, Set O(1), top-level try/catch, frozen NativeState, external buffer GC)")
    func testPhase3ExpoCompatibilityAndPerfInvariants() throws {
        // 1. Interpreter + C11 AOT (UBSan) + gcStress parity for core language additions
        let script = """
            // Proto PIC guard: distinct prototypes sharing empty shapeId = 0
            function makeClass(tag) {
                function C() {}
                C.prototype.tag = tag;
                return C;
            }
            const First = makeClass("first");
            const Second = makeClass("second");
            function readTag(o) { return o.tag; }
            const a = new First();
            const b = new Second();
            for (let i = 0; i < 8; i++) {
                if (readTag(a) !== "first" || readTag(b) !== "second") throw "proto-pic";
            }

            // Empty string property key gets a real non-zero atomId
            const emptyKeyObj = { "": 77 };
            if (emptyKeyObj[""] !== 77 || Object.keys(emptyKeyObj).length !== 1 || Object.keys(emptyKeyObj)[0] !== "") {
                throw "empty-key";
            }

            // Symbol.hasInstance support in instanceof
            const EvenChecker = { [Symbol.hasInstance](v) { return typeof v === "number" && (v % 2) === 0; } };
            if (!(4 instanceof EvenChecker) || (5 instanceof EvenChecker)) throw "hasInstance";

            // Pure-integer ISO-8601 Date parsing (date-only UTC midnight + date-time with offset + fractional ms)
            if (Date.parse("2024-02-29") !== Date.UTC(2024, 1, 29, 0, 0, 0, 0)) throw "date-leap";
            if (Date.parse("1970-01-01") !== 0) throw "date-epoch";
            if (Date.parse("2024") !== Date.UTC(2024, 0, 1)) throw "date-year";
            if (Date.parse("2024-06") !== Date.UTC(2024, 5, 1)) throw "date-ym";
            if (Date.parse("2024-06-15T12:30:45.125Z") !== Date.UTC(2024, 5, 15, 12, 30, 45, 125)) throw "date-ms";
            if (Date.parse("2024-06-15T14:30:45+02:00") !== Date.UTC(2024, 5, 15, 12, 30, 45, 0)) throw "date-tz";

            // Set O(1) prim/string indexing, new Set(array) fast path, and Array.from(set) fast path
            const arr = [];
            for (let i = 0; i < 200; i++) arr.push(i % 100);
            const s = new Set(arr);
            if (s.size !== 100 || !s.has(0) || !s.has(99) || s.has(100)) throw "set-num";
            s.add(-0);
            if (s.size !== 100) throw "set-negzero";
            s.add("hello");
            s.add("world");
            if (s.size !== 102 || !s.has("hello") || !s.delete("hello") || s.has("hello")) throw "set-str";
            const back = Array.from(s);
            if (back.length !== 101 || back[0] !== 0 || back[100] !== "world") throw "set-array-from";

            // Async function declarations, expressions, arrows, and await loops
            let asyncSum = 0;
            async function addLoop(n) {
                let acc = 0;
                for (let i = 1; i <= n; i++) {
                    acc += await Promise.resolve(i);
                }
                return acc;
            }
            const asyncArrow = async (x) => (await Promise.resolve(x)) * 2;
            const asyncCatch = async () => {
                try {
                    await Promise.reject(new Error("boom"));
                    return 0;
                } catch (e) {
                    return e.message === "boom" ? 1 : -1;
                }
            };
            addLoop(50).then((v) => { asyncSum += v; });
            asyncArrow(21).then((v) => { asyncSum += v; });
            asyncCatch().then((v) => { asyncSum += v; });

            "setup-ok";
            """

        // Interpreter run
        let vmInterp = JSVM()
        #expect(vmInterp.readString(try vmInterp.evaluate(script)) == "setup-ok")
        #expect(try vmInterp.drainMicrotasks())
        #expect(try vmInterp.evaluate("asyncSum").asNumber == Double(1275 + 42 + 1))

        // C11 AOT run with Clang UBSan enabled
        let vmAot = JSVM()
        let (aotRes, aotLib) = try vmAot.evaluateAOT(script, ubsan: true)
        #expect(vmAot.readString(aotRes) == "setup-ok")
        #expect(try vmAot.drainMicrotasks())
        #expect(try vmAot.evaluate("asyncSum").asNumber == Double(1275 + 42 + 1))
        withExtendedLifetime(aotLib) {}

        // Interpreter under gcStress = true
        let vmStress = JSVM()
        vmStress.heap.gcStress = true
        #expect(vmStress.readString(try vmStress.evaluate(script)) == "setup-ok")
        #expect(try vmStress.drainMicrotasks())
        #expect(try vmStress.evaluate("asyncSum").asNumber == Double(1275 + 42 + 1))
        vmStress.heap.gcStress = false

        // 2. Top-level try/catch completion value
        #expect(try vmInterp.evaluate("try { 10 + 32; } catch (e) { -1; }").asNumber == 42.0)
        #expect(try vmInterp.evaluate("try { throw new Error('x'); } catch (e) { e.message; }") != .undefined)
        #expect(vmInterp.readString(try vmInterp.evaluate("try { throw new Error('x'); } catch (e) { e.message; }")) == "x")

        // 3. Frozen object rejects setNativeState
        let frozenObj = try vmInterp.evaluate("Object.freeze({ a: 1 })")
        let dummyState = UnsafeMutableRawPointer.allocate(byteCount: 8, alignment: 8)
        defer { dummyState.deallocate() }
        #expect(throws: VMError.self) {
            try vmInterp.setNativeState(frozenObj, context: dummyState) { _ in }
        }

        // 4. External ArrayBuffer pressure triggers GC reclamation instead of premature OOM
        let smallVm = JSVM(nurseryBytes: 256 * 1024, oldSemiSpaceBytes: 1024 * 1024)
        // maxExternalBytes = 4 * 1 MiB = 4 MiB; allocate 10 transient 1 MiB Uint8Arrays sequentially
        let extOk = try smallVm.evaluate("""
            let total = 0;
            for (let i = 0; i < 10; i++) {
                const u = new Uint8Array(1024 * 1024);
                u[0] = i + 1;
                total += u[0];
            }
            total;
            """)
        #expect(extOk.asNumber == 55.0)
    }

    @Test("ArrayBuffer (resizable/transfer/slice), %TypedArray% hierarchy & methods, DataView, and sparse Array holes pass interpreter, AOT UBSan, and gcStress")
    func testArrayBufferTypedArrayDataViewAndSparseArrayConformance() throws {
        let script = """
            // 1. Resizable ArrayBuffer + transfer + slice + auto-length views
            const rab = new ArrayBuffer(8, { maxByteLength: 32 });
            if (!rab.resizable || rab.detached || rab.byteLength !== 8 || rab.maxByteLength !== 32) throw "rab-init";
            const u16 = new Uint16Array(rab);
            if (u16.length !== 4 || u16.byteLength !== 8) throw "u16-init";
            u16.set([10, 20, 30, 40]);
            rab.resize(16);
            if (u16.length !== 8 || u16[4] !== 0 || u16[3] !== 40) throw "u16-grow";
            rab.resize(4);
            if (u16.length !== 2 || u16[2] !== undefined) throw "u16-shrink";
            const dv = new DataView(rab);
            if (dv.byteLength !== 4 || dv.getUint16(2, true) !== 20) throw "dv-auto";
            const sliced = rab.slice(2, 4);
            if (sliced.byteLength !== 2 || new Uint16Array(sliced)[0] !== 20) throw "ab-slice";
            const moved = rab.transfer(12);
            if (!rab.detached || rab.byteLength !== 0 || u16.length !== 0) throw "ab-transfer-old";
            if (!moved.resizable || moved.byteLength !== 12 || moved.maxByteLength !== 32) throw "ab-transfer-new";
            const fixed = moved.transferToFixedLength(4);
            if (!moved.detached || fixed.resizable || fixed.byteLength !== 4) throw "ab-transfer-fixed";

            // 2. %TypedArray% prototype hierarchy, static from/of, and prototype methods
            const TypedArray = Object.getPrototypeOf(Int8Array);
            if (Object.getPrototypeOf(Uint8Array) !== TypedArray || TypedArray.prototype !== Object.getPrototypeOf(Int8Array.prototype)) throw "ta-hier";
            const a = Int32Array.of(5, -2, 10, 0, 3);
            const b = Int32Array.from([1, 2, 3], (x, i) => x * 10 + i);
            if (b.join(",") !== "10,21,32") throw "ta-from:" + b.join(",");
            if (a.toSorted().join(",") !== "-2,0,3,5,10") throw "ta-tosorted";
            if (a.toReversed().join(",") !== "3,0,10,-2,5") throw "ta-toreversed";
            if (a.with(-1, 99).at(-1) !== 99 || a.at(-1) !== 3) throw "ta-with-at";
            if (a.filter(x => x > 0).map(x => x * 2).reduce((s, v) => s + v, 0) !== 36) throw "ta-hof";
            if (a.findLast(x => x > 0) !== 3 || a.findLastIndex(x => x > 0) !== 4) throw "ta-findlast";
            if (!a.includes(10) || a.indexOf(10) !== 2 || a.lastIndexOf(10) !== 2) throw "ta-search";
            a.copyWithin(0, 3, 5);
            if (a[0] !== 0 || a[1] !== 3) throw "ta-copywithin";
            let iterSum = 0;
            for (const [k, v] of Int16Array.of(4, 5, 6).entries()) iterSum += k * 10 + v;
            if (iterSum !== 45) throw "ta-entries:" + iterSum;

            // 3. BigInt64Array resizable & sorting
            const brab = new ArrayBuffer(16, { maxByteLength: 32 });
            const bi = new BigInt64Array(brab);
            bi[0] = 30n; bi[1] = -5n;
            brab.resize(24);
            bi[2] = 7n;
            bi.sort();
            if (bi[0] !== -5n || bi[1] !== 7n || bi[2] !== 30n) throw "bi-sort";

            // 4. Sparse Array holes & 64-bit reduceRight near MAX_SAFE_INTEGER
            const holes = new Array(5);
            holes[1] = 10;
            holes[3] = 30;
            let seen = 0;
            holes.forEach(v => { seen += v; });
            if (seen !== 40 || (0 in holes) || !(1 in holes)) throw "sparse-holes";
            holes.length = 10;
            holes.push(99);
            if (holes.length !== 11 || holes[10] !== 99 || (9 in holes)) throw "sparse-push";
            const bigLike = { length: Number.MAX_SAFE_INTEGER };
            bigLike[Number.MAX_SAFE_INTEGER - 1] = 1;
            bigLike[Number.MAX_SAFE_INTEGER - 3] = 3;
            const rr = Array.prototype.reduceRight.call(bigLike, (acc, v, idx) => acc + v + (idx === Number.MAX_SAFE_INTEGER - 1 ? 10 : 20), 0);
            if (rr !== 34) throw "reduceRight-max:" + rr;

            300;
            """

        let interpVm = JSVM()
        #expect(try interpVm.evaluate(script).asNumber == 300.0)

        let aotVm = JSVM()
        let (aotVal, aotLib) = try aotVm.evaluateAOT(script, ubsan: true)
        withExtendedLifetime(aotLib) {}
        #expect(aotVal.asNumber == 300.0)

        let stressVm = JSVM(nurseryBytes: 32_768, oldSemiSpaceBytes: 1_048_576)
        stressVm.heap.gcStress = true
        #expect(try stressVm.evaluate(script).asNumber == 300.0)
        #expect(stressVm.heap.minorGCs > 10)
    }

    @Test("ES6 generators (function*, *method, yield, yield*, return/throw/finally) and iterator destructuring pass interpreter, AOT UBSan, and gcStress")
    func testES6GeneratorsAndIteratorDestructuring() throws {
        let script = """
            // 1. Basic generator, bidirectional .next(v), lazy execution, eager default params
            let eagerCount = 0;
            function* counter(start = (++eagerCount, 1)) {
                let x = yield start;
                let y = yield (start + x);
                return x + y;
            }
            const g1 = counter();
            if (eagerCount !== 1) throw "eager-default";
            const s1 = g1.next(999);
            const s2 = g1.next(10);
            const s3 = g1.next(20);
            const s4 = g1.next(30);
            if (s1.value !== 1 || s1.done || s2.value !== 11 || s2.done || s3.value !== 30 || !s3.done || s4.value !== undefined || !s4.done) {
                throw "gen-basic:" + JSON.stringify([s1, s2, s3, s4]);
            }

            // 2. yield* delegation with return value and .throw()/.return() forwarding
            function* inner() {
                try {
                    const a = yield "a";
                    yield "b:" + a;
                    return 42;
                } catch (e) {
                    yield "caught:" + e;
                    return 99;
                }
            }
            function* outer() {
                const r = yield* inner();
                yield r;
            }
            const o1 = outer();
            if (o1.next().value !== "a" || o1.next("ok").value !== "b:ok" || o1.next().value !== 42 || !o1.next().done) {
                throw "yield-star-normal";
            }
            const o2 = outer();
            if (o2.next().value !== "a" || o2.throw("boom").value !== "caught:boom" || o2.next().value !== 99 || !o2.next().done) {
                throw "yield-star-throw";
            }

            // 3. try/finally unwinding on .return() and for-of break
            const log = [];
            function* withFinally() {
                try {
                    yield 1;
                    yield 2;
                    yield 3;
                } finally {
                    log.push("fin");
                }
            }
            const gf = withFinally();
            if (gf.next().value !== 1) throw "fin-1";
            const rf = gf.return(77);
            if (rf.value !== 77 || !rf.done || log.join(",") !== "fin") throw "fin-ret:" + JSON.stringify(rf) + ":" + log;

            // Infinite generator + for-of break triggers finally
            function* naturals() {
                let n = 0;
                try {
                    while (true) yield n++;
                } finally {
                    log.push("nat-closed");
                }
            }
            let natSum = 0;
            for (const n of naturals()) {
                if (n === 5) break;
                natSum += n;
            }
            if (natSum !== 10 || log.join(",") !== "fin,nat-closed") throw "for-of-infinite:" + natSum + ":" + log;

            // 4. Object & class generator methods (*method)
            const obj = {
                base: 10,
                *gen(k) {
                    yield this.base + k;
                    yield this.base + k * 2;
                }
            };
            class Seq {
                constructor(v) { this.v = v; }
                *items() { yield this.v; yield this.v + 1; }
                static *pair() { yield "p1"; yield "p2"; }
            }
            if ([...obj.gen(3)].join(",") !== "13,16") throw "obj-gen";
            if ([...new Seq(7).items()].join(",") !== "7,8") throw "cls-gen";
            if ([...Seq.pair()].join(",") !== "p1,p2") throw "cls-static-gen";

            // 5. Iterator protocol array destructuring + IteratorClose
            let closed = 0;
            const customIter = {
                [Symbol.iterator]() {
                    let i = 0;
                    return {
                        next() { i++; return { value: i * 10, done: false }; },
                        return() { closed++; return { value: undefined, done: true }; }
                    };
                }
            };
            const [d1, , d3 = 99] = customIter;
            if (d1 !== 10 || d3 !== 30 || closed !== 1) throw "dstr-decl:" + d1 + "," + d3 + "," + closed;
            let a1, a2;
            [a1, a2] = customIter;
            if (a1 !== 10 || a2 !== 20 || closed !== 2) throw "dstr-assign:" + a1 + "," + a2 + "," + closed;

            400;
            """

        let interpVm = JSVM()
        #expect(try interpVm.evaluate(script).asNumber == 400.0)

        let aotVm = JSVM()
        let (aotVal, aotLib) = try aotVm.evaluateAOT(script, ubsan: true)
        withExtendedLifetime(aotLib) {}
        #expect(aotVal.asNumber == 400.0)

        let stressVm = JSVM(nurseryBytes: 32_768, oldSemiSpaceBytes: 1_048_576)
        stressVm.heap.gcStress = true
        #expect(try stressVm.evaluate(script).asNumber == 400.0)
        #expect(stressVm.heap.minorGCs > 10)
    }

    @Test("Date, ES2025 Set methods, Map upsert/groupBy, Promise combinators, and Proxy invariants pass interpreter, AOT UBSan, and GC stress")
    func testDateSetMapPromiseAndProxyConformance() throws {
        let script = """
            // 1. Date getters, setters, formatters, UTC, parse, and Object.prototype.toString
            const d = new Date(Date.UTC(2025, 2, 15, 14, 30, 45, 123));
            if (Object.prototype.toString.call(d) !== "[object Date]") throw "date-tag";
            if (d.getUTCFullYear() !== 2025 || d.getUTCMonth() !== 2 || d.getUTCDate() !== 15) throw "date-ymd";
            if (d.getUTCHours() !== 14 || d.getUTCMinutes() !== 30 || d.getUTCSeconds() !== 45 || d.getUTCMilliseconds() !== 123) throw "date-hms";
            if (d.toUTCString() !== "Sat, 15 Mar 2025 14:30:45 GMT") throw "date-utc:" + d.toUTCString();
            if (Date.prototype.toGMTString !== Date.prototype.toUTCString) throw "date-gmt-same";
            if (Date.parse(d.toUTCString()) !== Date.UTC(2025, 2, 15, 14, 30, 45)) throw "date-parse-utc";
            d.setUTCFullYear(2026, 0, 1);
            d.setUTCHours(0, 0, 0, 0);
            if (d.toISOString() !== "2026-01-01T00:00:00.000Z") throw "date-set:" + d.toISOString();
            const inv = new Date(NaN);
            let sideEffect = 0;
            inv.setUTCDate({ valueOf() { sideEffect++; inv.setTime(0); return 5; } });
            if (sideEffect !== 1 || inv.getTime() !== 0) throw "date-inv-setter:" + inv.getTime();
            let badHint = false;
            try { d[Symbol.toPrimitive]({}); } catch (e) { badHint = e instanceof TypeError; }
            if (!badHint) throw "date-bad-hint";

            // 2. ES2025 Set methods + live Set/Map iterators + Map.groupBy / getOrInsert
            const sa = new Set([1, 2, 3]);
            const sb = new Set([2, 3, 4]);
            if ([...sa.union(sb)].join(",") !== "1,2,3,4") throw "set-union";
            if ([...sa.intersection(sb)].join(",") !== "2,3") throw "set-inter";
            if ([...sa.difference(sb)].join(",") !== "1") throw "set-diff";
            if ([...sa.symmetricDifference(sb)].join(",") !== "1,4") throw "set-symdiff";
            if (!new Set([1, 2]).isSubsetOf(sa) || sa.isSubsetOf(sb)) throw "set-subset";
            if (!sa.isSupersetOf(new Set([1, 3])) || sb.isSupersetOf(sa)) throw "set-superset";
            if (!new Set([9, 10]).isDisjointFrom(sa) || sa.isDisjointFrom(sb)) throw "set-disjoint";
            const liveSet = new Set([1, 2]);
            const seenLive = [];
            for (const v of liveSet) {
                seenLive.push(v);
                if (v === 1) liveSet.add(3);
            }
            if (seenLive.join(",") !== "1,2,3") throw "set-live-iter:" + seenLive.join(",");
            const grouped = Map.groupBy([1, 2, 3, 4], x => x % 2 === 0 ? "even" : "odd");
            if (grouped.get("even").join(",") !== "2,4" || grouped.get("odd").join(",") !== "1,3") throw "map-groupby";
            if (grouped.getOrInsert("other", 99) !== 99 || grouped.get("other") !== 99) throw "map-getorinsert";
            if (grouped.getOrInsertComputed("comp", k => k + "!") !== "comp!") throw "map-getorinsertcomp";

            // 3. Promise.allSettled, Promise.any, AggregateError, Promise.try, streaming IteratorClose
            let closedIter = 0;
            function CustomP(exec) { exec(() => {}, () => {}); }
            CustomP.resolve = function() { throw new Error("stop"); };
            Promise.all.call(CustomP, {
                [Symbol.iterator]() {
                    return {
                        next() { return { value: 1, done: false }; },
                        return() { closedIter++; return { value: undefined, done: true }; }
                    };
                }
            });
            if (closedIter !== 1) throw "p-all-iter-close:" + closedIter;
            let pAllSettledOut = "";
            Promise.allSettled([Promise.resolve(10), Promise.reject("boom")]).then(rs => {
                pAllSettledOut = rs.map(r => r.status + ":" + (r.value ?? r.reason)).join(",");
            });
            let pAnyOk = 0;
            Promise.any([Promise.reject("e1"), Promise.resolve(42)]).then(v => { pAnyOk = v; });
            let pAnyErr = "";
            Promise.any([Promise.reject("a"), Promise.reject("b")]).catch(e => {
                pAnyErr = (e instanceof AggregateError) + ":" + e.errors.join(",");
            });
            let pTryRes = 0;
            Promise.try((a, b) => a + b, 17, 25).then(v => { pTryRes = v; });
            let pTryErr = "";
            Promise.try(() => { throw new RangeError("bad"); }).catch(e => { pTryErr = e.name; });

            // 4. Proxy traps, callable/constructable typeof, revocable, and ES6 invariants
            const fnTarget = function(x) { this.x = x; return x * 2; };
            const rev = Proxy.revocable(fnTarget, {
                apply(t, th, a) { return a[0] + 100; },
                construct(t, a, nt) { return { made: a[0], sameNt: nt === rev.proxy }; }
            });
            if (typeof rev.proxy !== "function") throw "proxy-typeof-fn";
            if (rev.proxy(5) !== 105 || Function.prototype.call.call(rev.proxy, null, 7) !== 107) throw "proxy-apply";
            const constructed = new rev.proxy(9);
            if (constructed.made !== 9 || !constructed.sameNt) throw "proxy-construct";
            rev.revoke();
            if (typeof rev.proxy !== "function") throw "proxy-revoked-typeof";
            let revThrew = false;
            try { rev.proxy(1); } catch (e) { revThrew = e instanceof TypeError; }
            if (!revThrew) throw "proxy-revoked-call";

            const sealedTarget = Object.defineProperty({}, "fixed", { value: 7, writable: false, configurable: false });
            Object.preventExtensions(sealedTarget);
            const badProxy = new Proxy(sealedTarget, {
                get() { return 999; },
                has() { return false; },
                deleteProperty() { return true; },
                isExtensible() { return true; },
                ownKeys() { return []; }
            });
            let invHits = 0;
            try { void badProxy.fixed; } catch (e) { if (e instanceof TypeError) invHits++; }
            try { void ("fixed" in badProxy); } catch (e) { if (e instanceof TypeError) invHits++; }
            try { delete badProxy.fixed; } catch (e) { if (e instanceof TypeError) invHits++; }
            try { Object.isExtensible(badProxy); } catch (e) { if (e instanceof TypeError) invHits++; }
            try { Reflect.ownKeys(badProxy); } catch (e) { if (e instanceof TypeError) invHits++; }
            if (invHits !== 5) throw "proxy-invariants:" + invHits;

            ({ checkAsync() {
                if (pAllSettledOut !== "fulfilled:10,rejected:boom") throw "p-allsettled:" + pAllSettledOut;
                if (pAnyOk !== 42) throw "p-any-ok:" + pAnyOk;
                if (pAnyErr !== "true:a,b") throw "p-any-err:" + pAnyErr;
                if (pTryRes !== 42 || pTryErr !== "RangeError") throw "p-try:" + pTryRes + ":" + pTryErr;
                return 500;
            }});
            """

        func runAndDrain(_ vm: JSVM, aot: Bool) throws -> Double {
            if aot {
                let (obj, lib) = try vm.evaluateAOT(script, ubsan: true)
                let r = vm.pinRoot(obj)
                defer { vm.unpinRoot(r) }
                try vm.drainMicrotasks()
                let fn = vm.getProperty(vm.getRoot(r), atomId: vm.internAtom("checkAsync"))
                let res = try vm.call(fn, thisVal: vm.getRoot(r), args: [])
                withExtendedLifetime(lib) {}
                return res.asNumber ?? -1
            } else {
                let obj = try vm.evaluate(script)
                let r = vm.pinRoot(obj)
                defer { vm.unpinRoot(r) }
                try vm.drainMicrotasks()
                let fn = vm.getProperty(vm.getRoot(r), atomId: vm.internAtom("checkAsync"))
                let res = try vm.call(fn, thisVal: vm.getRoot(r), args: [])
                return res.asNumber ?? -1
            }
        }

        #expect(try runAndDrain(JSVM(), aot: false) == 500.0)
        #expect(try runAndDrain(JSVM(), aot: true) == 500.0)

        let stressVm = JSVM(nurseryBytes: 32_768, oldSemiSpaceBytes: 1_048_576)
        stressVm.heap.gcStress = true
        #expect(try runAndDrain(stressVm, aot: false) == 500.0)
        #expect(stressVm.heap.minorGCs > 10)
    }

    @Test("Early SyntaxErrors, strict mode, TDZ, class/non-ctor flags, object super, and single-eval compound ops pass interpreter, AOT UBSan, and GC stress")
    func testEarlySyntaxErrorsStrictModeTDZAndSuperConformance() throws {
        // 1. Parser / compiler early SyntaxErrors
        let invalidSources: [String] = [
            "function f(a = 1) { 'use strict'; }",
            "function f(a, a, b = 1) {}",
            "function f(a, a) { 'use strict'; }",
            "function f([a, a]) {}",
            "const f = (a = 1) => { 'use strict'; };",
            "if (true) let x = 1;",
            "if (true) const x = 1;",
            "if (true) class C {}",
            "if (true) function* g() {}",
            "if (true) async function f() {}",
            "'use strict'; if (true) function f() {}",
            "while (false) function f() {}",
            "for (;;) l: function f() {}",
            "do l: function f() {} while (false);",
            "switch (1) { case 1: let x = 1; case 2: let x = 2; }",
            "switch (1) { case 1: let x = 1; case 2: var x = 2; }",
            "for (let x = 0; x < 1; x++) { var x = 2; }",
            "for (let x of []) { var x; }",
            "try {} catch ({ a }) { var a; }",
            "{ let a = 1; var a = 2; }",
            "function f(a) { let a = 1; }",
            "\\u0061sync function f() {}",
            "class C { \\u0061sync m() {} }",
            "async function f() { let\n await 0; }",
            "async function f(a = await 1) {}",
            "function* g(a = yield 1) {}",
            "let [...a,] = [];",
            "let {...a,} = {};",
            "([...a,] = []);",
            "({...a,} = {});",
            "([a]) = [1];",
            "({a}) = {a: 1};",
            "let o = { a = 1 };",
            "({ a = { b = 2 } } = {});",
            "break;",
            "continue;",
            "l: { continue l; }",
            "l: l: while (false) {}",
            "'use strict'; delete x;",
            "'use strict'; var eval = 1;",
            "'use strict'; function f(arguments) {}",
            "class C { constructor() { super(); } }",
            "class C extends Object { m() { super(); } }",
            "function f() { return super.x; }",
            "class C { a = arguments; }",
            "class C { static { arguments; } }",
            "class C { static { return; } }",
            "class C extends (class { m() { this.#x; } }) { #x; }",
            "for (async of []) {}",
            "for (1 in {}) {}",
            "let x = 1 let y = 2",
        ]
        for bad in invalidSources {
            #expect(throws: CompileError.self, "Expected early SyntaxError for: \(bad)") {
                _ = try JSCompiler.compile(bad)
            }
        }

        // 2. Runtime semantics: interpreter + AOT UBSan + gcStress
        let script = """
            // Class constructor requires new; non-constructors reject new and omit .prototype
            class Base {
                constructor(v) { this.v = v; }
                method() { return this.v; }
                get val() { return this.v * 2; }
                *gen() { yield this.v; }
                async afn() { return this.v; }
            }
            let threw = 0;
            try { Base(1); } catch (e) { if (e instanceof TypeError) threw++; }
            const b = new Base(10);
            const arrow = (x) => x + 1;
            const obj = { m() { return 1; }, get g() { return 2; } };
            const nonCtors = [arrow, b.method, obj.m, Base.prototype.gen, Base.prototype.afn];
            for (const fn of nonCtors) {
                if ("prototype" in fn && fn !== Base.prototype.gen) throw "nonctor-has-proto";
                try { new fn(); } catch (e) { if (e instanceof TypeError) threw++; }
            }
            if (threw !== 6) throw "ctor-flags:" + threw;
            const protoDesc = Object.getOwnPropertyDescriptor(Base, "prototype");
            if (protoDesc.writable !== false) throw "class-proto-writable";

            // Class extends validation + extends null + derived arrow super()
            let extErrs = 0;
            try { class E1 extends 42 {} } catch (e) { if (e instanceof TypeError) extErrs++; }
            try { class E2 extends (() => {}) {} } catch (e) { if (e instanceof TypeError) extErrs++; }
            if (extErrs !== 2) throw "extends-errs:" + extErrs;
            class NullSub extends null {
                constructor() { return Object.create(new.target.prototype); }
            }
            if (Object.getPrototypeOf(NullSub.prototype) !== null) throw "extends-null-proto";
            if (!(new NullSub() instanceof NullSub)) throw "extends-null-inst";

            class DerivedArrow extends Base {
                constructor(v) {
                    const init = () => super(v + 5);
                    init();
                    this.extra = this.v * 3;
                }
            }
            const da = new DerivedArrow(7);
            if (da.v !== 12 || da.extra !== 36) throw "derived-arrow-super:" + da.v + ":" + da.extra;

            // Object literal super.prop, super.x = v (invoking proto setter without recursion), delete super.x, Reflect.set receiver
            const superProto = {
                _x: 0,
                baseVal: 41,
                get x() { return this._x; },
                set x(v) { this._x = v * 10; },
                getBase() { return this.baseVal + 1; }
            };
            const superObj = {
                _x: 0,
                set x(v) { super.x = v; },
                get x() { return super.x; },
                readSuper() { return super.getBase(); },
                delSuper() { delete super.baseVal; }
            };
            Object.setPrototypeOf(superObj, superProto);
            superObj.x = 3;
            if (superObj._x !== 30 || superProto._x !== 0 || superObj.x !== 30) throw "obj-super-set";
            if (superObj.readSuper() !== 42) throw "obj-super-get";
            let delSuperErr = false;
            try { superObj.delSuper(); } catch (e) { delSuperErr = e instanceof ReferenceError; }
            if (!delSuperErr) throw "del-super-err";
            const recvTarget = { _x: 0 };
            if (!Reflect.set(superProto, "x", 9, recvTarget) || recvTarget._x !== 90 || superProto._x !== 0) {
                throw "reflect-set-receiver";
            }

            // Single evaluation of obj and ToPropertyKey(idx) in compound/update + LHS-before-RHS in simple assign
            let objEval = 0, keyEval = 0;
            const box = { k: 10 };
            const getBox = () => { objEval++; return box; };
            const keyObj = { toString() { keyEval++; return "k"; } };
            getBox()[keyObj] += 5;
            if (box.k !== 15 || objEval !== 1 || keyEval !== 1) throw "compound-once:" + box.k + ":" + objEval + ":" + keyEval;
            getBox()[keyObj]++;
            if (box.k !== 16 || objEval !== 2 || keyEval !== 2) throw "update-once:" + box.k + ":" + objEval + ":" + keyEval;
            getBox()[keyObj] &&= 20;
            if (box.k !== 20 || objEval !== 3 || keyEval !== 3) throw "logical-once:" + box.k + ":" + objEval + ":" + keyEval;
            let orderLog = "";
            const targetA = { p: 0 };
            const getLhs = () => { orderLog += "L"; return targetA; };
            const getRhs = () => { orderLog += "R"; return 77; };
            getLhs().p = getRhs();
            if (orderLog !== "LR" || targetA.p !== 77) throw "assign-order:" + orderLog;

            // Object destructuring RequireObjectCoercible + computed rest exclusion
            let reqErrs = 0;
            try { ({} = null); } catch (e) { if (e instanceof TypeError) reqErrs++; }
            try { let {} = undefined; } catch (e) { if (e instanceof TypeError) reqErrs++; }
            if (reqErrs !== 2) throw "require-obj:" + reqErrs;
            let restOut;
            const dynKey = "b";
            ({ [dynKey]: _, ...restOut } = { a: 1, b: 2, c: 3 });
            if (restOut.a !== 1 || "b" in restOut || restOut.c !== 3) throw "computed-rest";

            // Parameter TDZ, block/top-level/for TDZ, and forward-captured let
            function tdzParam(a = b, b = 1) { return a + b; }
            let tdzHits = 0;
            if (tdzParam(5, 6) !== 11) throw "tdz-param-ok";
            try { tdzParam(); } catch (e) { if (e instanceof ReferenceError) tdzHits++; }
            function tdzSelf(a = a) { return a; }
            try { tdzSelf(); } catch (e) { if (e instanceof ReferenceError) tdzHits++; }
            try {
                let outer = "out";
                {
                    void outer;
                    let outer = "in";
                }
            } catch (e) { if (e instanceof ReferenceError) tdzHits++; }
            try {
                for (let x of [x]) {}
            } catch (e) { if (e instanceof ReferenceError) tdzHits++; }
            try {
                class SelfExt extends SelfExt {}
            } catch (e) { if (e instanceof ReferenceError) tdzHits++; }
            if (tdzHits !== 5) throw "tdz-hits:" + tdzHits;

            // Forward-captured lexical binding in hoisted function & arrow
            function forwardCapture() {
                function readLater() { return secret; }
                const readArrow = () => secret + 1;
                let secret = 99;
                return readLater() + readArrow();
            }
            if (forwardCapture() !== 199) throw "forward-capture";

            // Sloppy-mode single-statement `let` ASI
            var let = 5;
            for (; false; ) let
            let = 6;
            if (let !== 6) throw "sloppy-let-asi";

            // Class computed property yield in generator
            function* genCls() {
                class G {
                    [yield "key"]() { return 88; }
                }
                return new G().dyn();
            }
            const gi = genCls();
            if (gi.next().value !== "key") throw "gen-cls-1";
            if (gi.next("dyn").value !== 88) throw "gen-cls-2";

            // Nested IIFEs
            const deepRes = (function(){return (function(){return (function(){return (function(){
                return 777;
            })()})()})()})();
            if (deepRes !== 777) throw "deep-iife";

            600;
            """

        let interpRes = try JSVM().evaluate(script)
        #expect(interpRes.asNumber == 600.0)

        let (aotRes, aotLib) = try JSVM().evaluateAOT(script, ubsan: true)
        withExtendedLifetime(aotLib) {}
        #expect(aotRes.asNumber == 600.0)

        let stressVm = JSVM(nurseryBytes: 32_768, oldSemiSpaceBytes: 1_048_576)
        stressVm.heap.gcStress = true
        let stressRes = try stressVm.evaluate(script)
        #expect(stressRes.asNumber == 600.0)
        #expect(stressVm.heap.minorGCs > 10)
    }

    @Test("Async iteration (for await, async function* yield*/await), Array.fromAsync, Object/JSON/Symbol/Number conformance pass interpreter, AOT UBSan, and GC stress")
    func testAsyncIterationAndBuiltinConformancePhase5() throws {
        // Early SyntaxErrors for invalid for-await forms
        let badForAwaitSources = [
            "for await (let x of []) {}",
            "function f() { for await (let x of []) {} }",
            "async function f() { for await (var x in {}) {} }",
            "async function f() { for await (;;) {} }",
            "async function f() { for await (let x = 1 of []) {} }",
        ]
        for bad in badForAwaitSources {
            #expect(throws: Error.self) {
                _ = try JSCompiler.compile(bad)
            }
        }

        let script = """
            globalThis.__p5Done = false;
            globalThis.__p5Err = null;

            // 1. ECMAScript Number::toString formatting
            if (String(100000000000000000000) !== "100000000000000000000") throw "num-1e20:" + String(1e20);
            if (String(1e21) !== "1e+21") throw "num-1e21:" + String(1e21);
            if (String(0.000012345) !== "0.000012345") throw "num-1e-5:" + String(0.000012345);
            if (String(0.000001) !== "0.000001") throw "num-1e-6:" + String(0.000001);
            if (String(0.00000012345) !== "1.2345e-7") throw "num-1e-7:" + String(0.00000012345);
            if (String(-1e-7) !== "-1e-7") throw "num-neg-1e-7:" + String(-1e-7);

            // 2. ES6 OrdinaryOwnPropertyKeys ordering + Array delete/defineProperty/expando
            const ordObj = { b: 1, "2": 2, a: 3, "0": 4, "1": 5 };
            if (Object.keys(ordObj).join(",") !== "0,1,2,b,a") throw "key-order:" + Object.keys(ordObj).join(",");

            const arrDel = [10, 20, 30];
            if (!delete arrDel[1] || (1 in arrDel) || Object.keys(arrDel).join(",") !== "0,2") throw "arr-del";
            const arrDef = [];
            arrDef[0] = 101;
            Object.defineProperty(arrDef, "0", {});
            if (arrDef[0] !== 101 || !delete arrDef[0] || (0 in arrDef)) throw "arr-def-preserve";
            Object.defineProperty(arrDef, "length", { writable: false });
            let lenRo = false;
            try { (function() { "use strict"; arrDef.length = 5; })(); } catch (e) { lenRo = e instanceof TypeError; }
            if (!lenRo || Object.getOwnPropertyDescriptor(arrDef, "length").writable !== false) throw "arr-len-ro";

            // 3. Object.assign (boxed target, string source, Symbol, single-ownKeys Proxy), frozen setter, Annex B
            const boxedTarget = Object.assign("hi", { x: 9 });
            if (typeof boxedTarget !== "object" || boxedTarget.x !== 9 || boxedTarget[0] !== "h") throw "assign-boxed";
            const fromStr = Object.assign({}, "ab");
            if (fromStr[0] !== "a" || fromStr[1] !== "b") throw "assign-str";
            let ownKeysCount = 0;
            const pSrc = new Proxy({ k: 42 }, {
                ownKeys(t) { ownKeysCount++; return Reflect.ownKeys(t); }
            });
            const assignedP = Object.assign({}, pSrc);
            if (assignedP.k !== 42 || ownKeysCount !== 1) throw "assign-proxy:" + ownKeysCount;

            let frozenSetVal = 0;
            const frozenAcc = {};
            Object.defineProperty(frozenAcc, "v", {
                get() { return frozenSetVal; },
                set(x) { frozenSetVal = x; },
                enumerable: true,
                configurable: true
            });
            Object.freeze(frozenAcc);
            frozenAcc.v = 55;
            if (frozenSetVal !== 55) throw "frozen-setter:" + frozenSetVal;

            const annObj = {};
            let annBacking = 7;
            annObj.__defineGetter__("g", function() { return annBacking; });
            annObj.__defineSetter__("g", function(v) { annBacking = v * 2; });
            annObj.g = 11;
            if (annObj.g !== 22 || typeof annObj.__lookupGetter__("g") !== "function" || typeof annObj.__lookupSetter__("g") !== "function") {
                throw "annexb-acc";
            }

            // 4. Array[Symbol.species], Array.prototype[Symbol.unscopables], Array.from
            if (Array[Symbol.species] !== Array) throw "arr-species";
            if (Array.prototype[Symbol.unscopables].at !== true || Object.getPrototypeOf(Array.prototype[Symbol.unscopables]) !== null) {
                throw "arr-unscopables";
            }
            class CustomArr {
                constructor(n) { this.initLen = n; }
            }
            const customFrom = Array.from.call(CustomArr, [10, 20], (x, i) => x + i);
            if (!(customFrom instanceof CustomArr) || customFrom[0] !== 10 || customFrom[1] !== 21 || customFrom.length !== 2) {
                throw "arr-from-ctor";
            }
            let iterClosedOnFromErr = false;
            const badIter = {
                [Symbol.iterator]() {
                    return {
                        next() { return { value: 1, done: false }; },
                        return() { iterClosedOnFromErr = true; return { done: true }; }
                    };
                }
            };
            let customErrCaught = false;
            try { Array.from(badIter, () => { throw new RangeError("boom"); }); } catch (e) { customErrCaught = e instanceof RangeError; }
            if (!iterClosedOnFromErr || !customErrCaught) throw "arr-from-close";

            // 5. JSON.parse reviver + JSON.stringify edge cases
            const lone = JSON.stringify("\\ud834");
            if (lone !== '"\\\\ud834"') throw "json-surrogate:" + lone;
            const symObj = { a: 1, [Symbol("s")]: 2 };
            if (JSON.stringify(symObj) !== '{"a":1}') throw "json-sym:" + JSON.stringify(symObj);
            const ordJson = JSON.stringify({ p2: 2, 1: 1, 0: 0, p1: 3 });
            if (ordJson !== '{"0":0,"1":1,"p2":2,"p1":3}') throw "json-order:" + ordJson;
            const repNumObj = JSON.stringify({ toString: 2, x: 1 }, [new Number(1), new String("toString")]);
            if (repNumObj !== '{"toString":2}') throw "json-rep-num:" + repNumObj;
            const pJson = JSON.stringify(new Proxy({ a: 1, b: 2 }, {}));
            if (pJson !== '{"a":1,"b":2}') throw "json-proxy:" + pJson;
            const revOrder = [];
            JSON.parse('{"b":1,"2":2,"a":3,"0":4}', function(k, v) { revOrder.push(k); return v; });
            if (revOrder.join(",") !== "0,2,b,a,") throw "json-rev-order:" + revOrder.join(",");
            let revokedErr = false;
            const revPair = Proxy.revocable([], {});
            revPair.revoke();
            try {
                JSON.parse('[1, 2]', function(k, v) { if (k === "0") this[1] = revPair.proxy; return v; });
            } catch (e) { revokedErr = e instanceof TypeError; }
            if (!revokedErr) throw "json-rev-revoked";

            // 6. Function.prototype.caller/arguments + Symbol.dispose/asyncDispose + isConstructor(Symbol)
            if ((function(){}).caller !== null) throw "fn-caller-sloppy";
            let callerThrow = 0;
            try { void (function(){ "use strict"; }).caller; } catch (e) { if (e instanceof TypeError) callerThrow++; }
            try { void (function(){ "use strict"; }).arguments; } catch (e) { if (e instanceof TypeError) callerThrow++; }
            if (callerThrow !== 2) throw "fn-caller:" + callerThrow;
            if (typeof Symbol.dispose !== "symbol" || typeof Symbol.asyncDispose !== "symbol") throw "sym-dispose";
            let symNewErr = false;
            try { new Symbol(); } catch (e) { symNewErr = e instanceof TypeError; }
            if (!symNewErr) throw "sym-new";
            const rcSym = Reflect.construct(function() {}, [], Symbol);
            if (Object.getPrototypeOf(rcSym) !== Symbol.prototype) throw "sym-is-ctor";

            // 7. Async iteration: for await, async function* await/yield*, Array.fromAsync
            async function runAsyncChecks() {
                // for-await over sync iterable with Promise elements + destructuring + break AsyncIteratorClose
                let closedAsync = 0;
                const asyncSrc = {
                    [Symbol.asyncIterator]() {
                        let i = 0;
                        return {
                            next() {
                                i++;
                                return Promise.resolve(i <= 4 ? { value: [i, i * 10], done: false } : { value: undefined, done: true });
                            },
                            return() {
                                closedAsync++;
                                return Promise.resolve({ done: true });
                            }
                        };
                    }
                };
                let sumA = 0;
                for await (const [a, b] of asyncSrc) {
                    sumA += a + b;
                    if (a === 2) break;
                }
                if (sumA !== 33 || closedAsync !== 1) throw "for-await-break:" + sumA + ":" + closedAsync;

                // async function* with await, yield Promise, and yield* Symbol.asyncIterator precedence
                const precObj = {
                    get [Symbol.iterator]() { throw new Error("must-not-read-sync-iter"); },
                    [Symbol.asyncIterator]() {
                        let n = 0;
                        return {
                            next() {
                                n++;
                                return Promise.resolve(n <= 2 ? { value: Promise.resolve(n * 5), done: false } : { value: 99, done: true });
                            }
                        };
                    }
                };
                async function* ag() {
                    const a = await Promise.resolve(3);
                    yield Promise.resolve(a);
                    const starRet = yield* precObj;
                    return starRet + a;
                }
                const g = ag();
                const r1 = await g.next();
                const r2 = await g.next();
                const r3 = await g.next();
                const r4 = await g.next();
                if (r1.value !== 3 || r2.value !== 5 || r3.value !== 10 || r4.value !== 102 || r4.done !== true) {
                    throw "ag-vals:" + r1.value + "," + r2.value + "," + r3.value + "," + r4.value + "," + r4.done;
                }

                // for await inside async function*
                async function* agForAwait() {
                    for await (const x of [Promise.resolve(1), Promise.resolve(2), Promise.resolve(3)]) {
                        yield x * 2;
                    }
                }
                const faOut = await Array.fromAsync(agForAwait(), async (x, i) => x + i);
                if (faOut.join(",") !== "2,5,8") throw "fromAsync-gen:" + faOut.join(",");

                // Array.fromAsync array-like + RangeError on 2^32 length
                const faLike = await Array.fromAsync({ length: 2, 0: Promise.resolve(7), 1: Promise.resolve(8) });
                if (faLike.join(",") !== "7,8") throw "fromAsync-like:" + faLike.join(",");
                let tooLongRej = false;
                try {
                    await Array.fromAsync({ length: 4294967296 });
                } catch (e) {
                    tooLongRej = e instanceof RangeError;
                }
                if (!tooLongRej) throw "fromAsync-too-long";

                // for-await destructuring with `in` operator inside default initializer
                let inVal = false;
                for await (const [flag = "a" in { a: 1 }] of [[undefined]]) {
                    inVal = flag;
                }
                if (!inVal) throw "for-await-in-default";

                return 700;
            }

            runAsyncChecks().then(
                v => { globalThis.__p5Done = v; },
                e => { globalThis.__p5Err = String(e); }
            );
            700;
            """

        // 1. Interpreter
        let interpVm = JSVM()
        let interpRes = try interpVm.evaluate(script)
        #expect(interpRes.asNumber == 700.0)
        _ = try interpVm.drainMicrotasks()
        #expect(interpVm.getGlobal("__p5Err").isNull)
        #expect(interpVm.getGlobal("__p5Done").asNumber == 700.0)

        // 1b. Major-GC rooting check for %MapIteratorPrototype% and %SetIteratorPrototype% + Array.from(Set)
        try interpVm.collectMajorGC()
        try interpVm.collectMajorGC()
        let postGcIter = try interpVm.evaluate("""
            const s = new Set([10, 20, 30]);
            const m = new Map([["a", 1], ["b", 2]]);
            const fromSet = Array.from(s);
            const spreadSet = [...s];
            const mapEntries = [...m.entries()].map(e => e[0] + e[1]);
            fromSet.join(",") + "|" + spreadSet.join(",") + "|" + mapEntries.join(",");
        """)
        #expect(interpVm.readString(postGcIter) == "10,20,30|10,20,30|a1,b2")

        // 2. Full C11 AOT with UBSan
        let aotVm = JSVM()
        let (aotRes, aotLib) = try aotVm.evaluateAOT(script, ubsan: true)
        #expect(aotRes.asNumber == 700.0)
        _ = try aotVm.drainMicrotasks()
        withExtendedLifetime(aotLib) {}
        #expect(aotVm.getGlobal("__p5Err").isNull)
        #expect(aotVm.getGlobal("__p5Done").asNumber == 700.0)

        // 3. GC stress
        let stressVm = JSVM(nurseryBytes: 32_768, oldSemiSpaceBytes: 2_097_152)
        stressVm.heap.gcStress = true
        let stressRes = try stressVm.evaluate(script)
        #expect(stressRes.asNumber == 700.0)
        _ = try stressVm.drainMicrotasks()
        #expect(stressVm.getGlobal("__p5Err").isNull)
        #expect(stressVm.getGlobal("__p5Done").asNumber == 700.0)
        #expect(stressVm.heap.minorGCs > 20)
    }

    @Test("Phase 6: RegExp prototype/symbols/named groups/escape and WTF-8 String conformance pass interpreter, major GC, AOT UBSan, and gcStress")
    func testRegExpAndStringConformancePhase6() throws {
        let script = """
            // 1. RegExp.prototype getters and Object.prototype.toString
            if (Object.prototype.toString.call(RegExp.prototype) !== "[object Object]") throw "re-proto-tag";
            if (Object.prototype.toString.call(/a/) !== "[object RegExp]") throw "re-inst-tag";
            if (RegExp.prototype.source !== "(?:)" || RegExp.prototype.flags !== "") throw "re-proto-src-flg";
            if (RegExp.prototype.global !== undefined || RegExp.prototype.unicode !== undefined) throw "re-proto-getters";
            const descFlags = Object.getOwnPropertyDescriptor(RegExp.prototype, "flags");
            if (typeof descFlags.get !== "function" || descFlags.get.name !== "get flags" || descFlags.set !== undefined) throw "re-flags-desc";

            // 2. exec: index, input, groups, duplicate named groups, indices (d flag), sticky, empty classes, \\s BOM
            const reNamed = /(?<x>a)|(?<x>b)/d;
            const m1 = reNamed.exec("zzb");
            if (!m1 || m1[0] !== "b" || m1.index !== 2 || m1.input !== "zzb") throw "re-exec-basic";
            if (m1.groups.x !== "b" || Object.getPrototypeOf(m1.groups) !== null) throw "re-exec-groups";
            if (m1.indices[0][0] !== 2 || m1.indices[0][1] !== 3 || m1.indices.groups.x[0] !== 2) throw "re-exec-indices";
            if (/[]a/.test("a") || !/[^]/.test("\\n")) throw "re-empty-class";
            if (!/\\s/.test("\\uFEFF") || /\\S/.test("\\uFEFF")) throw "re-bom-ws";
            if (!/\\0/.test("\\x00")) throw "re-nul";
            const sticky = /a/y;
            sticky.lastIndex = 1;
            if (sticky.exec("ba").index !== 1 || sticky.lastIndex !== 2 || sticky.exec("ba") !== null || sticky.lastIndex !== 0) throw "re-sticky";

            // 3. RegExp[Symbol.match/matchAll/replace/search/split] and String delegation
            const gm = "a1b22c333".match(/\\d+/g);
            if (gm.join(",") !== "1,22,333") throw "str-match-g";
            const ma = Array.from("x1y2".matchAll(/(\\d)/g), m => m[1] + "@" + m.index);
            if (ma.join(",") !== "1@1,2@3") throw "str-matchAll";
            const rep1 = "foo-12 bar-34".replace(/(?<w>[a-z]+)-(\\d+)/g, "$2:$<w>($$)");
            if (rep1 !== "12:foo($) 34:bar($)") throw "str-replace-subst";
            const rep2 = "a-b-c".replaceAll("-", (m, pos) => String(pos));
            if (rep2 !== "a1b3c") throw "str-replaceAll-fn";
            if ("abc123".search(/\\d+/) !== 3) throw "str-search";
            if ("a1b2c".split(/(\\d)/).join("|") !== "a|1|b|2|c") throw "str-split-re";

            // 4. RegExp.escape (ES2025)
            if (RegExp.escape("a.b+c?") !== "\\\\x61\\\\.b\\\\+c\\\\?") throw "re-escape";

            // 5. String includes/startsWith/endsWith IsRegExp check
            let threwReInc = false;
            try { "abc".includes(/a/); } catch (e) { threwReInc = (e instanceof TypeError); }
            if (!threwReInc) throw "str-inc-re";

            // 6. WTF-8 lone surrogates across String built-ins and O(1)-step StringIterator
            const hi = String.fromCodePoint(0xD800);
            const lo = String.fromCharCode(0xDC00);
            if (hi.codePointAt(0) !== 0xD800 || hi.at(0) !== hi) throw "str-surr-cp";
            if (hi.isWellFormed() !== false || (hi + lo).isWellFormed() !== true) throw "str-wellformed";
            if (("a" + hi + "b").toWellFormed() !== "a\\uFFFDb") throw "str-towellformed";
            const iterated = Array.from("a" + hi + "\\u{1F600}b");
            if (iterated.length !== 4 || iterated[1].codePointAt(0) !== 0xD800 || iterated[2].codePointAt(0) !== 0x1F600) throw "str-iter";

            800;
            """

        // 1. Interpreter
        let interpVm = JSVM()
        let interpRes = try interpVm.evaluate(script)
        #expect(interpRes.asNumber == 800.0)

        // 1b. Major-GC rooting check for regexpProto, regexpStringIterProto, stringIterProto
        try interpVm.collectMajorGC()
        try interpVm.collectMajorGC()
        let postGc = try interpVm.evaluate("""
            const parts = [...("hi" + String.fromCodePoint(0xD800))];
            const matches = [..."a1b2".matchAll(/\\d/g)].map(m => m[0]);
            parts.length + ":" + matches.join(",");
        """)
        #expect(interpVm.readString(postGc) == "3:1,2")

        // 2. Full C11 AOT with Clang UBSan
        let aotVm = JSVM()
        let (aotRes, aotLib) = try aotVm.evaluateAOT(script, ubsan: true)
        #expect(aotRes.asNumber == 800.0)
        withExtendedLifetime(aotLib) {}

        // 3. GC stress
        let stressVm = JSVM(nurseryBytes: 32_768, oldSemiSpaceBytes: 2_097_152)
        stressVm.heap.gcStress = true
        let stressRes = try stressVm.evaluate(script)
        #expect(stressRes.asNumber == 800.0)
        #expect(stressVm.heap.minorGCs > 20)
    }

    @Test("Phase 7: Number(BigInt), class static/builtin inheritance, DataView Float16, Uint8Array Base64/Hex, Immutable ArrayBuffer, and SharedArrayBuffer pass interpreter, major GC, AOT UBSan, and gcStress")
    func testTypedArrayDataViewBase64HexSharedImmutablePhase7() throws {
        let script = """
            // 1. Number(BigInt) and new Number(BigInt)
            if (Number(42n) !== 42 || Number(-9007199254740991n) !== -9007199254740991) throw "num-bigint";
            if ((new Number(7n)).valueOf() !== 7) throw "new-num-bigint";

            // 2. Class static inheritance & built-in subclassing (CH_CELL_CLOSURE & TypedArray proto)
            class MyUint8 extends Uint8Array {}
            if (MyUint8.BYTES_PER_ELEMENT !== 1 || Object.getPrototypeOf(MyUint8) !== Uint8Array) throw "ta-sub-static";
            const mu = new MyUint8([10, 20, 30]);
            if (!(mu instanceof MyUint8) || !(mu instanceof Uint8Array) || mu[1] !== 20) throw "ta-sub-inst";
            if (Reflect.has(mu, "-0") || Reflect.has(mu, "-1") || Reflect.has(mu, "5")) throw "ta-has-oob";
            if (Reflect.defineProperty(mu, "-1", { value: 1 }) !== false) throw "ta-def-oob";

            // 3. DataView getFloat16 / setFloat16 & missing-arg NaN
            const dvBuf = new ArrayBuffer(16);
            const dv = new DataView(dvBuf);
            dv.setFloat16(0, 1.5, true);
            dv.setFloat16(2, -0.0, false);
            if (dv.getFloat16(0, true) !== 1.5 || !Object.is(dv.getFloat16(2, false), -0.0)) throw "dv-f16";
            dv.setFloat32(4);
            dv.setFloat64(8);
            if (!Number.isNaN(dv.getFloat32(4)) || !Number.isNaN(dv.getFloat64(8))) throw "dv-nan";

            // 4. ES2025 Uint8Array Base64 & Hex
            const b64 = Uint8Array.fromBase64("SGVsbG8=");
            if (b64.length !== 5 || b64.toBase64() !== "SGVsbG8=") throw "u8-b64";
            if (b64.toBase64({ omitPadding: true }) !== "SGVsbG8") throw "u8-b64-nopad";
            const u8t = new Uint8Array(3);
            const r1 = u8t.setFromBase64("SGVsbG8=");
            if (r1.read !== 4 || r1.written !== 3 || u8t.toHex() !== "48656c") throw "u8-setb64-hex";
            const fh = Uint8Array.fromHex("deadBEEF");
            if (fh.length !== 4 || fh[0] !== 0xde || fh[3] !== 0xef || fh.toHex() !== "deadbeef") throw "u8-hex";
            const emptyU8 = new Uint8Array(0);
            if (emptyU8.toBase64() !== "" || emptyU8.toHex() !== "") throw "u8-empty";

            // 5. Immutable ArrayBuffer (immutable, transferToImmutable, sliceToImmutable)
            const ab = new ArrayBuffer(4);
            new Uint8Array(ab).set([1, 2, 3, 4]);
            const sliceImm = ab.sliceToImmutable(1, 3);
            if (!sliceImm.immutable || sliceImm.byteLength !== 2 || new Uint8Array(sliceImm)[0] !== 2) throw "ab-slice-imm";
            const imm = ab.transferToImmutable();
            if (!ab.detached || !imm.immutable || imm.resizable || imm.byteLength !== 4) throw "ab-xfer-imm";
            let threwImmDV = false;
            try { new DataView(imm).setUint8(0, 9); } catch (e) { threwImmDV = (e instanceof TypeError); }
            if (!threwImmDV) throw "dv-imm-write";
            let threwImmTA = false;
            try { new Uint8Array(imm).fill(9); } catch (e) { threwImmTA = (e instanceof TypeError); }
            if (!threwImmTA) throw "ta-imm-fill";

            // 6. SharedArrayBuffer (growable, grow, slice, ArrayBuffer rejection)
            const sab = new SharedArrayBuffer(4, { maxByteLength: 8 });
            if (!sab.growable || sab.byteLength !== 4 || sab.maxByteLength !== 8) throw "sab-props";
            const sabView = new Uint8Array(sab);
            sabView[0] = 77;
            sab.grow(8);
            if (sab.byteLength !== 8 || sabView.length !== 8 || sabView[0] !== 77) throw "sab-grow";
            let threwABOnSAB = false;
            try { Object.getOwnPropertyDescriptor(ArrayBuffer.prototype, "byteLength").get.call(sab); } catch (e) { threwABOnSAB = (e instanceof TypeError); }
            if (!threwABOnSAB) throw "ab-reject-sab";

            900;
            """

        // 1. Interpreter + Major GC rooting check for sharedArrayBufferProto
        let interpVm = JSVM()
        let interpRes = try interpVm.evaluate(script)
        #expect(interpRes.asNumber == 900.0)
        try interpVm.collectMajorGC()
        try interpVm.collectMajorGC()
        let postGc = try interpVm.evaluate("new SharedArrayBuffer(4).byteLength + Uint8Array.fromHex('0a')[0]")
        #expect(postGc.asNumber == 14.0)

        // 2. Full C11 AOT with Clang UBSan
        let aotVm = JSVM()
        let (aotRes, aotLib) = try aotVm.evaluateAOT(script, ubsan: true)
        #expect(aotRes.asNumber == 900.0)
        withExtendedLifetime(aotLib) {}

        // 3. GC stress
        let stressVm = JSVM(nurseryBytes: 32_768, oldSemiSpaceBytes: 2_097_152)
        stressVm.heap.gcStress = true
        let stressRes = try stressVm.evaluate(script)
        #expect(stressRes.asNumber == 900.0)
        #expect(stressVm.heap.minorGCs > 20)
    }

    @Test("Phase 8: Promise keyed combinators, Error.isError/cause/stack accessor, WeakMap/WeakSet symbols & upsert, ThrowTypeError, generators, and sparse arrays pass interpreter, major GC, AOT UBSan, and gcStress")
    func testPhase8BuiltinsConformance() throws {
        let syncScript = """
            // 1. %ThrowTypeError% identity, frozen state, property order, unmapped arguments
            const tte1 = Object.getOwnPropertyDescriptor(Function.prototype, "caller").get;
            const tte2 = Object.getOwnPropertyDescriptor(function() { "use strict"; return arguments; }(), "callee").get;
            const tte3 = Object.getOwnPropertyDescriptor((function(a = 1) { return arguments; })(), "callee").set;
            if (tte1 !== tte2 || tte2 !== tte3) throw "tte-identity";
            if (!Object.isFrozen(tte1) || Object.isExtensible(tte1)) throw "tte-frozen";
            const tteKeys = Object.getOwnPropertyNames(tte1);
            if (tteKeys[0] !== "length" || tteKeys[1] !== "name") throw "tte-order";

            // 2. Error.isError, cause option, own message omission, Error.prototype.stack accessor
            const err1 = new Error();
            if (!Error.isError(err1) || Object.prototype.hasOwnProperty.call(err1, "message")) throw "err-nomsg";
            if (Object.prototype.hasOwnProperty.call(err1, "stack") || typeof err1.stack !== "string") throw "err-stack-getter";
            const err2 = new TypeError("bad", { cause: 42 });
            if (!Error.isError(err2) || err2.cause !== 42 || err2.message !== "bad") throw "err-cause";
            const agg = new AggregateError([err1], "multi", { cause: err2 });
            if (!Error.isError(agg) || agg.cause !== err2 || agg.errors.length !== 1) throw "err-agg";
            if (Error.isError(Object.create(Error.prototype)) || Error.isError(new Proxy(err1, {}))) throw "err-fake";
            if (Object.prototype.toString.call(TypeError.prototype) !== "[object Object]") throw "err-proto-tag";
            err1.stack = "custom-stack";
            if (!Object.prototype.hasOwnProperty.call(err1, "stack") || err1.stack !== "custom-stack") throw "err-stack-set";
            let threwBadStack = false;
            try { Object.getOwnPropertyDescriptor(Error.prototype, "stack").set.call({}, 123); } catch (e) { threwBadStack = (e instanceof TypeError); }
            if (!threwBadStack) throw "err-stack-nonstring";

            // 3. WeakMap / WeakSet non-registered Symbol keys + getOrInsert / getOrInsertComputed
            const wm = new WeakMap();
            const ws = new WeakSet();
            const symLocal = Symbol("local");
            const symWK = Symbol.hasInstance;
            wm.set(symLocal, 11);
            if (wm.get(symLocal) !== 11 || wm.getOrInsert(symLocal, 99) !== 11) throw "wm-sym-get";
            if (wm.getOrInsert(symWK, 22) !== 22 || wm.get(symWK) !== 22) throw "wm-sym-insert";
            const kObj = {};
            if (wm.getOrInsertComputed(kObj, k => (k === kObj ? 33 : -1)) !== 33) throw "wm-computed";
            if (wm.getOrInsertComputed(kObj, () => { throw "should-not-run"; }) !== 33) throw "wm-computed-hit";
            ws.add(symLocal);
            if (!ws.has(symLocal)) throw "ws-sym";
            let threwRegSym = false;
            try { wm.set(Symbol.for("reg"), 1); } catch (e) { threwRegSym = (e instanceof TypeError); }
            if (!threwRegSym) throw "wm-reg-sym";

            // 4. Generator & AsyncGenerator .prototype and %AsyncIteratorPrototype%
            function* sg() { yield 1; }
            async function* ag() { yield 2; }
            const genProto = Object.getPrototypeOf(sg.prototype);
            const asyncGenProto = Object.getPrototypeOf(ag.prototype);
            const asyncIterProto = Object.getPrototypeOf(asyncGenProto);
            if (genProto[Symbol.toStringTag] !== "Generator") throw "gen-proto-tag";
            if (asyncGenProto[Symbol.toStringTag] !== "AsyncGenerator") throw "agen-proto-tag";
            if (typeof asyncIterProto[Symbol.asyncDispose] !== "function") throw "aiter-dispose";
            if (Object.getPrototypeOf(sg()) !== sg.prototype) throw "sg-inst-proto";

            // 5. Sparse array holes and toSorted length limit
            const sparse = [1, 2];
            sparse[5] = 9;
            if (("2" in sparse) || ("4" in sparse) || sparse[5] !== 9) throw "sparse-holes";
            const big = [0, 1];
            big[999999] = -6.6;
            let mappedCount = 0;
            const mapped = big.map(v => { mappedCount++; return v; });
            if (mappedCount !== 3 || mapped.length !== 1000000 || mapped[999999] !== -6.6) throw "sparse-map";
            let threwToSorted = false;
            try { Array.prototype.toSorted.call({ length: 2 ** 32 }); } catch (e) { threwToSorted = (e instanceof RangeError); }
            if (!threwToSorted) throw "tosorted-limit";

            1000;
            """

        // 1. Interpreter + Major GC rooting check
        let interpVm = JSVM()
        let interpRes = try interpVm.evaluate(syncScript)
        #expect(interpRes.asNumber == 1000.0)
        try interpVm.collectMajorGC()
        try interpVm.collectMajorGC()

        // 1b. Async Promise.allKeyed, Promise.allSettledKeyed, AsyncIteratorPrototype[Symbol.asyncDispose], AsyncGenerator receiver check
        _ = try interpVm.evaluate("""
            globalThis.__p8Done = 0;
            const symKey = Symbol("sk");
            const input = { a: Promise.resolve(10), b: 20 };
            input[symKey] = Promise.resolve(30);
            Object.defineProperty(input, "hidden", { value: Promise.reject("boom"), enumerable: false });
            Promise.allKeyed(input).then(res => {
                if (Object.getPrototypeOf(res) === null && res.a === 10 && res.b === 20 && res[symKey] === 30 && !("hidden" in res)) {
                    globalThis.__p8Done += 1;
                }
            });
            Promise.allSettledKeyed({ ok: Promise.resolve(1), bad: Promise.reject("err") }).then(res => {
                if (Object.getPrototypeOf(res) === null && res.ok.status === "fulfilled" && res.ok.value === 1 && res.bad.status === "rejected" && res.bad.reason === "err") {
                    globalThis.__p8Done += 2;
                }
            });
            async function* ag2() { yield 1; }
            function* sg2() { yield 1; }
            const aip = Object.getPrototypeOf(Object.getPrototypeOf(ag2.prototype));
            let disposed = false;
            const obj = { return() { disposed = true; return { value: 99, done: true }; } };
            aip[Symbol.asyncDispose].call(obj).then(v => {
                if (disposed && v === undefined) globalThis.__p8Done += 4;
            });
            Object.getPrototypeOf(ag2.prototype).next.call(sg2()).catch(e => {
                if (e instanceof TypeError) globalThis.__p8Done += 8;
            });
        """)
        try interpVm.drainMicrotasks()
        #expect(interpVm.getGlobal("__p8Done").asNumber == 15.0)

        // 2. Full C11 AOT with Clang UBSan
        let aotVm = JSVM()
        let (aotRes, aotLib) = try aotVm.evaluateAOT(syncScript, ubsan: true)
        #expect(aotRes.asNumber == 1000.0)
        withExtendedLifetime(aotLib) {}

        // 3. GC stress
        let stressVm = JSVM(nurseryBytes: 32_768, oldSemiSpaceBytes: 2_097_152)
        stressVm.heap.gcStress = true
        let stressRes = try stressVm.evaluate(syncScript)
        #expect(stressRes.asNumber == 1000.0)
        #expect(stressVm.heap.minorGCs > 20)
    }

    @Test("Phase 9: %ArrayIteratorPrototype% and ES2025/ES2026 Iterator Helpers (from, concat, zip, zipKeyed, map, filter, take, drop, flatMap, chunks, windows, reduce, toArray, forEach, some, every, find, join, includes, Symbol.dispose) pass interpreter, major GC, AOT UBSan, and gcStress")
    func testPhase9IteratorHelpersConformance() throws {
        let script = """
            // 1. %ArrayIteratorPrototype% identity, Symbol.toStringTag, and exhaustion semantics
            const arrIt = [10, 20].values();
            const taIt = new Uint8Array([1, 2]).values();
            const arrIterProto = Object.getPrototypeOf(arrIt);
            if (Object.getPrototypeOf(taIt) !== arrIterProto) throw "ai-ta-proto";
            if (arrIterProto[Symbol.toStringTag] !== "Array Iterator") throw "ai-tag";
            if (Object.getPrototypeOf(arrIterProto) !== Iterator.prototype) throw "ai-iter-proto";
            const mut = [1];
            const mutIt = mut.values();
            if (mutIt.next().value !== 1 || !mutIt.next().done) throw "ai-exhaust-1";
            mut.push(2);
            if (!mutIt.next().done) throw "ai-exhaust-stays-done";

            // 2. Abstract subclassable Iterator constructor & Iterator.prototype accessors
            let threwDirect = false;
            try { new Iterator(); } catch (e) { threwDirect = (e instanceof TypeError); }
            if (!threwDirect) throw "iter-abstract";
            class SubIter extends Iterator {
                constructor(n) { super(); this.i = 0; this.n = n; }
                next() { return this.i < this.n ? { value: this.i++, done: false } : { value: undefined, done: true }; }
            }
            const sub = new SubIter(4);
            if (!(sub instanceof SubIter) || !(sub instanceof Iterator)) throw "iter-subclass";
            if (Iterator.prototype.constructor !== Iterator || Iterator.prototype[Symbol.toStringTag] !== "Iterator") throw "iter-proto-acc";

            // 3. Iterator.from, map, filter, take, drop, flatMap, reduce, toArray, forEach, some, every, find, join, includes
            const chained = Iterator.from([1, 2, 3, 4, 5, 6])
                .drop(1)
                .filter(x => x % 2 === 0)
                .map(x => x * 10)
                .take(2)
                .toArray();
            if (chained.join(",") !== "20,40") throw "iter-chain";

            const flat = Iterator.from([1, 2, 3]).flatMap(x => [x, x * 2]).toArray();
            if (flat.join(",") !== "1,2,2,4,3,6") throw "iter-flatmap";

            const sum = Iterator.from([1, 2, 3, 4]).reduce((a, b) => a + b, 0);
            if (sum !== 10) throw "iter-reduce";
            if (!Iterator.from([1, 2, 3]).some(x => x === 2) || Iterator.from([1, 2, 3]).every(x => x < 3)) throw "iter-some-every";
            if (Iterator.from([5, 10, 15]).find(x => x > 6) !== 10) throw "iter-find";
            if (Iterator.from(["a", null, "b"]).join("-") !== "a--b") throw "iter-join";
            if (!Iterator.from([NaN, 1, 2]).includes(NaN) || Iterator.from([1, 2, 3]).includes(1, 1)) throw "iter-includes";

            // 4. Iterator.concat, chunks, windows
            const conc = Iterator.concat([1, 2], new Set([3, 4])).toArray();
            if (conc.join(",") !== "1,2,3,4") throw "iter-concat";

            const ch = Iterator.from([1, 2, 3, 4, 5]).chunks(2).toArray();
            if (ch.length !== 3 || ch[0].join(",") !== "1,2" || ch[2].join(",") !== "5") throw "iter-chunks";

            const win = Iterator.from([1, 2, 3, 4]).windows(3).toArray();
            if (win.length !== 2 || win[0].join(",") !== "1,2,3" || win[1].join(",") !== "2,3,4") throw "iter-windows";
            const winPart = Iterator.from([1, 2]).windows(3, "allow-partial").toArray();
            if (winPart.length !== 1 || winPart[0].join(",") !== "1,2") throw "iter-windows-partial";

            // 5. Iterator.zip & Iterator.zipKeyed (shortest, longest+padding, strict)
            const zShort = Iterator.zip([[1, 2, 3], ["a", "b"]]).toArray();
            if (zShort.length !== 2 || zShort[1][0] !== 2 || zShort[1][1] !== "b") throw "iter-zip-short";
            const zLong = Iterator.zip([[1], ["a", "b"]], { mode: "longest", padding: [99] }).toArray();
            if (zLong.length !== 2 || zLong[1][0] !== 99 || zLong[1][1] !== "b") throw "iter-zip-long";
            let threwStrict = false;
            try { Iterator.zip([[1], [1, 2]], { mode: "strict" }).toArray(); } catch (e) { threwStrict = (e instanceof TypeError); }
            if (!threwStrict) throw "iter-zip-strict";

            const zk = Iterator.zipKeyed({ a: [1, 2], b: ["x", "y"] }).toArray();
            if (zk.length !== 2 || Object.getPrototypeOf(zk[0]) !== null || zk[1].a !== 2 || zk[1].b !== "y") throw "iter-zipkeyed";

            // 6. Symbol.dispose & abrupt close on bad callback
            let closedCount = 0;
            const custom = { __proto__: Iterator.prototype, next() { return { value: 1, done: false }; }, return() { closedCount++; return {}; } };
            custom[Symbol.dispose]();
            let threwBadMap = false;
            try { custom.map(123); } catch (e) { threwBadMap = (e instanceof TypeError); }
            if (!threwBadMap || closedCount !== 2) throw "iter-close";

            1100;
            """

        // 1. Interpreter + Major GC rooting check for arrayIterProto, iteratorHelperProto, wrapForValidIteratorProto
        let interpVm = JSVM()
        let interpRes = try interpVm.evaluate(script)
        #expect(interpRes.asNumber == 1100.0)
        try interpVm.collectMajorGC()
        try interpVm.collectMajorGC()
        let postGc = try interpVm.evaluate("Iterator.from([1, 2, 3]).map(x => x * 2).toArray().join(',')")
        #expect(interpVm.readString(postGc) == "2,4,6")

        // 2. Full C11 AOT with Clang UBSan
        let aotVm = JSVM()
        let (aotRes, aotLib) = try aotVm.evaluateAOT(script, ubsan: true)
        #expect(aotRes.asNumber == 1100.0)
        withExtendedLifetime(aotLib) {}

        // 3. GC stress
        let stressVm = JSVM(nurseryBytes: 32_768, oldSemiSpaceBytes: 2_097_152)
        stressVm.heap.gcStress = true
        let stressRes = try stressVm.evaluate(script)
        #expect(stressRes.asNumber == 1100.0)
        #expect(stressVm.heap.minorGCs > 20)
    }

    @Test("ES2025 with, using/await using, DisposableStack, SuppressedError, URI functions, WeakRef/FinalizationRegistry, boxed TDZ, and ES modules pass interpreter, AOT UBSan, and GC stress")
    func testPhase10ModulesWithUsingUriWeakRef() throws {
        let script = """
            // 1. `with` statement including Symbol.unscopables & Proxy has re-check
            let outerX = 100;
            const env = { x: 42, y: 7, [Symbol.unscopables]: { y: true } };
            let withSum = 0;
            with (env) {
                withSum = x + (typeof y === "undefined" ? 1 : 0);
                x = 50;
            }
            if (withSum !== 43 || env.x !== 50 || outerX !== 100) throw "with-basic";

            // 2. `using`, SuppressedError, DisposableStack
            const log = [];
            {
                using a = { [Symbol.dispose]() { log.push("a"); } };
                using b = { [Symbol.dispose]() { log.push("b"); } };
                log.push("body");
            }
            if (log.join(",") !== "body,b,a") throw "using-lifo";

            let caughtSup = null;
            try {
                using r1 = { [Symbol.dispose]() { throw new Error("d1"); } };
                using r2 = { [Symbol.dispose]() { throw new Error("d2"); } };
                throw new Error("bodyErr");
            } catch (e) {
                caughtSup = e;
            }
            if (!(caughtSup instanceof SuppressedError)) throw "using-sup-type";
            if (caughtSup.error.message !== "d1" || !(caughtSup.suppressed instanceof SuppressedError)) throw "using-sup-chain";

            const ds = new DisposableStack();
            const dsLog = [];
            ds.defer(() => dsLog.push("first"));
            ds.adopt("tok", (v) => dsLog.push(v));
            ds.dispose();
            if (!ds.disposed || dsLog.join(",") !== "tok,first") throw "ds-basic";

            // 3. URI functions & Function.prototype.length inheritance
            const raw = "https://example.com/a b?q=hello&k=100%25#😀";
            const enc = encodeURI(raw);
            if (decodeURI(enc) !== raw) throw "uri-roundtrip";
            const comp = "a/b?c=1&d=😀";
            if (decodeURIComponent(encodeURIComponent(comp)) !== comp) throw "uricomponent-roundtrip";
            if (Function.prototype.length !== 0 || Function.prototype.name !== "") throw "fn-proto-meta";

            // 4. Runtime TDZ for boxed lexical upvalues
            let tdzHit = false;
            try {
                const readLater = () => lateVal;
                readLater();
                let lateVal = 99;
            } catch (e) {
                tdzHit = (e instanceof ReferenceError);
            }
            if (!tdzHit) throw "boxed-tdz";

            // 5. Async `await using` + AsyncDisposableStack
            var asyncOk = false;
            (async () => {
                const alog = [];
                {
                    await using x = { async [Symbol.asyncDispose]() { alog.push("x"); } };
                    await using y = { [Symbol.dispose]() { alog.push("y"); } };
                    alog.push("inner");
                }
                const ads = new AsyncDisposableStack();
                ads.defer(async () => alog.push("ads"));
                await ads.disposeAsync();
                if (alog.join(",") === "inner,y,x,ads" && ads.disposed) asyncOk = true;
            })();

            1200;
            """

        // 1. Interpreter + WeakRef / FinalizationRegistry GC collection verification
        let vm = JSVM()
        let interpRes = try vm.evaluate(script)
        try vm.drainMicrotasks()
        #expect(interpRes.asNumber == 1200.0)
        #expect(vm.getProperty(.object(vm.globalObject), atomId: vm.internAtom("asyncOk")).asBool == true)

        // Verify WeakRef clearing and FinalizationRegistry callback on GC
        let weakRes = try vm.evaluate("""
            globalThis.__frHeld = [];
            const fr = new FinalizationRegistry((held) => { globalThis.__frHeld.push(held); });
            globalThis.__wr = (() => {
                let target = { tag: "ephemeral" };
                fr.register(target, "cleaned-1");
                return new WeakRef(target);
            })();
            globalThis.__wr.deref() !== undefined;
            """)
        #expect(weakRes.asBool == true)
        vm.clearKeptObjects()
        try vm.collectMajorGC()
        try vm.collectMajorGC()
        try vm.drainFinalizerJobs()
        let afterGc = try vm.evaluate("globalThis.__wr.deref() === undefined && globalThis.__frHeld.join(',') === 'cleaned-1'")
        #expect(afterGc.asBool == true)

        // Verify ES Module compiler & buildModuleNamespace
        let compiledMod = try JSCompiler.compileModule("""
            export let count = 1;
            export function inc() { count += 1; return count; }
            export default 42;
            """, moduleName: "test.mjs")
        #expect(compiledMod.localExports.count == 3)
        let loadedMod = try vm.loadModule(compiledMod.bytecode)
        let modExec = try vm.run(loadedMod)
        var modExports: [(name: String, getter: HostRoot)] = []
        let regFn = try vm.registerNativeFunction({ vm, _, args in
            if args.count >= 2, let n = vm.readString(args[0]) {
                modExports.append((n, vm.pinRoot(args[1])))
            }
            return .undefined
        }, name: "__reg", length: 2)
        let noopDeps = try vm.registerNativeFunction({ _, _, _ in .undefined }, name: "__deps", length: 0)
        let impArr = try vm.allocSVArray(capacity: 0)
        _ = try vm.call(modExec, thisVal: .undefined, args: [impArr, regFn, noopDeps])
        let ns = try vm.buildModuleNamespace(exports: modExports.map { ($0.name, vm.getRoot($0.getter)) })
        #expect(try vm.getPropertyThrowing(ns, atomId: vm.internAtom("default")).asNumber == 42.0)
        #expect(try vm.getPropertyThrowing(ns, atomId: vm.internAtom("count")).asNumber == 1.0)
        let incFn = try vm.getPropertyThrowing(ns, atomId: vm.internAtom("inc"))
        _ = try vm.call(incFn, thisVal: .undefined, args: [])
        #expect(try vm.getPropertyThrowing(ns, atomId: vm.internAtom("count")).asNumber == 2.0)

        // 2. Full C11 AOT with Clang UBSan
        let aotVm = JSVM()
        let (aotRes, aotLib) = try aotVm.evaluateAOT(script, ubsan: true)
        try aotVm.drainMicrotasks()
        #expect(aotRes.asNumber == 1200.0)
        #expect(aotVm.getProperty(.object(aotVm.globalObject), atomId: aotVm.internAtom("asyncOk")).asBool == true)
        withExtendedLifetime(aotLib) {}

        // 3. GC stress
        let stressVm = JSVM(nurseryBytes: 32_768, oldSemiSpaceBytes: 2_097_152)
        stressVm.heap.gcStress = true
        let stressRes = try stressVm.evaluate(script)
        try stressVm.drainMicrotasks()
        #expect(stressRes.asNumber == 1200.0)
        #expect(stressVm.getProperty(.object(stressVm.globalObject), atomId: stressVm.internAtom("asyncOk")).asBool == true)
        #expect(stressVm.heap.minorGCs > 20)
    }

    @Test("Phase 11 built-ins & multi-realm conformance (new.target, derived ctors, tagged templates, Number formatting, JSON reviver/BigInt, DataView/TypedArray, Promise species, AsyncFunction, realms) passes interpreter, AOT UBSan, and GC stress")
    func testPhase11BuiltinsAndMultiRealm() throws {
        let script = """
            // 1. new.target, derived class constructor return validation, and sloppy this boxing
            class Base {
                constructor(x) {
                    this.nt = new.target;
                    this.x = x;
                }
            }
            class Sub extends Base {
                constructor(x) {
                    const readNT = () => new.target;
                    super(x * 2);
                    this.arrowNT = readNT();
                }
            }
            const sub = new Sub(21);
            if (sub.nt !== Sub || sub.arrowNT !== Sub || sub.x !== 42) throw "newtarget";
            function sloppyBox() { this.flag = 7; return this; }
            const boxed = sloppyBox.call(123);
            if (typeof boxed !== "object" || boxed.valueOf() !== 123 || boxed.flag !== 7) throw "boxthis";
            if (Function.prototype(1, 2) !== undefined || typeof Function.prototype !== "function") throw "fnproto";
            if (!Function.prototype[Symbol.hasInstance].call(Sub, sub)) throw "hasinst";

            // 2. Tagged templates (cached frozen site + invalid escape cooked === undefined) & untagged ToString
            function siteId(s) { return s; }
            function getSite() { return siteId`a\\u0062\\u12${1 + 2}c`; }
            const s1 = getSite();
            const s2 = getSite();
            if (s1 !== s2 || !Object.isFrozen(s1) || !Object.isFrozen(s1.raw)) throw "sitefreeze";
            if (s1[0] !== undefined || s1.raw[0] !== "a\\\\u0062\\\\u12" || s1[1] !== "c") throw "sitecooked";
            if (String.raw`hi\\n${42}\\u0065` !== "hi\\\\n42\\\\u0065") throw "strraw";
            let symTemplateThrew = false;
            try { `${Symbol("x")}`; } catch (e) { symTemplateThrew = e instanceof TypeError; }
            if (!symTemplateThrew) throw "symtpl";
            const customToPrim = { toString() { return "S"; }, valueOf() { return "V"; } };
            if (`${customToPrim}` !== "S") throw "tplhint";

            // 3. Array holes, ArraySetLength, exotic Array.prototype, AsyncFunction tag
            const sparse = [1, , 3];
            if ((1 in sparse) !== false || sparse.length !== 3) throw "hole";
            sparse.length = 1;
            if (sparse.length !== 1 || (2 in sparse)) throw "setlen";
            const af = async function() { return 1; };
            if (Object.prototype.toString.call(af) !== "[object AsyncFunction]") throw "asyncfn";
            if (Object.prototype.toString.call(new Proxy(af, {})) !== "[object AsyncFunction]") throw "asyncproxy";

            // 4. Exact Number.prototype.toExponential / toPrecision & Unicode String.normalize / Final_Sigma
            if ((25).toExponential(0) !== "3e+1") throw "toexp-round";
            if ((1000).toExponential() !== "1e+3") throw "toexp-short";
            if ((0).toPrecision(2) !== "0.0" || (7).toPrecision(2) !== "7.0") throw "toprec";
            if ("\\u0391\\u03A3".toLowerCase() !== "\\u03B1\\u03C2") throw "finalsigma";
            if ("\\u1E9B\\u0323".normalize("NFD") !== "\\u017F\\u0323\\u0307") throw "norm-nfd";
            if ("o\\u0308".localeCompare("\\u00F6") !== 0) throw "localecomp";

            // 5. JSON.stringify BigInt wrapper TypeError & reviver forward modification clears context.source
            let biJsonThrew = false;
            try { JSON.stringify(Object(1n)); } catch (e) { biJsonThrew = e instanceof TypeError; }
            if (!biJsonThrew) throw "bijson";
            let modifiedSrc = "UNSET";
            JSON.parse('{"a": 1, "b": 2}', function(k, v, ctx) {
                if (k === "a") this.b = 99;
                if (k === "b") modifiedSrc = ctx.source;
                return v;
            });
            if (modifiedSrc !== undefined) throw "revsrc";

            // 6. BigInt.asIntN / asUintN ToIndex & WeakMap / Math.sumPrecise iterator closing
            let biRangeThrew = false;
            try { BigInt.asUintN(-1, 0n); } catch (e) { biRangeThrew = e instanceof RangeError; }
            if (!biRangeThrew || BigInt.asIntN(Number.MAX_SAFE_INTEGER, -5n) !== -5n) throw "bigint-n";
            let closed = 0;
            const badIter = {
                [Symbol.iterator]() {
                    return {
                        next() { return { value: "bad", done: false }; },
                        return() { closed += 1; return { done: true }; }
                    };
                }
            };
            try { Math.sumPrecise(badIter); } catch (_) {}
            try { new WeakMap(badIter); } catch (_) {}
            if (closed !== 2) throw "iterclose:" + closed;

            // 7. Promise.prototype.finally + species + DataView resizable OOB
            globalThis.__p11 = 0;
            Promise.resolve(10).finally(() => 999).then(v => { globalThis.__p11 = v; });
            const rab = new ArrayBuffer(8, { maxByteLength: 16 });
            const dv = new DataView(rab, 4, 4);
            rab.resize(2);
            if (dv.byteLength !== 0 || dv.byteOffset !== 0) throw "dvoob";

            1100;
            """

        // 1. Interpreter + multi-realm verification
        let vm = JSVM()
        let interpRes = try vm.evaluate(script)
        try vm.drainMicrotasks()
        #expect(interpRes.asNumber == 1100.0)
        #expect(vm.getProperty(.object(vm.globalObject), atomId: vm.internAtom("__p11")).asNumber == 10.0)

        // Multi-realm intrinsic isolation & cross-realm construction
        let (otherRealmId, otherGlobal) = try vm.createRealm()
        let otherArr = try vm.withRealm(otherRealmId) {
            try vm.evaluate("[1, 2, 3]")
        }
        let mainArrProto = JSValue.object(vm.arrayProto)
        let otherArrProto = try vm.withRealm(otherRealmId) { JSValue.object(vm.arrayProto) }
        #expect(mainArrProto != otherArrProto)
        #expect(otherGlobal != JSValue.object(vm.globalObject))
        let getProtoOf = try vm.getPropertyThrowing(
            vm.getProperty(.object(vm.globalObject), atomId: vm.internAtom("Object")),
            atomId: vm.internAtom("getPrototypeOf")
        )
        let actualOtherProto = try vm.call(getProtoOf, thisVal: .undefined, args: [otherArr])
        #expect(actualOtherProto == otherArrProto)

        // 2. Full C11 AOT with Clang UBSan
        let aotVm = JSVM()
        let (aotRes, aotLib) = try aotVm.evaluateAOT(script, ubsan: true)
        try aotVm.drainMicrotasks()
        #expect(aotRes.asNumber == 1100.0)
        #expect(aotVm.getProperty(.object(aotVm.globalObject), atomId: aotVm.internAtom("__p11")).asNumber == 10.0)
        withExtendedLifetime(aotLib) {}

        // 3. GC stress
        let stressVm = JSVM(nurseryBytes: 32_768, oldSemiSpaceBytes: 2_097_152)
        stressVm.heap.gcStress = true
        let stressRes = try stressVm.evaluate(script)
        try stressVm.drainMicrotasks()
        #expect(stressRes.asNumber == 1100.0)
        #expect(stressVm.getProperty(.object(stressVm.globalObject), atomId: stressVm.internAtom("__p11")).asNumber == 10.0)
        #expect(stressVm.heap.minorGCs > 20)
    }

    @Test("Phase 12: Mapped arguments, private brands/Proxy, param-body var split, globalLexEnv, BigInt ToNumeric, ByVal overflow accessors, destructuring order, async super/finally, and direct eval pass interpreter, AOT UBSan, and gcStress")
    func testLanguageSemanticsAndDirectEvalPhase12() throws {
        let script = """
            // 1. Mapped arguments (ES 10.4.4)
            function mappedArgs(a, b) {
                a = 10;
                if (arguments[0] !== 10) throw "map-a-to-args";
                arguments[1] = 20;
                if (b !== 20) throw "map-args-to-b";
                delete arguments[0];
                a = 99;
                if (arguments[0] !== undefined || a !== 99) throw "map-deleted";
                return a + b;
            }
            if (mappedArgs(1, 2) !== 119) throw "mapped-args-sum";

            // 2. Runtime-unique private brands, private accessors on Proxy, public field DefineOwnProperty
            function makeBrandClass() {
                return class {
                    #x = 1;
                    get #v() { return this.#x * 2; }
                    set #v(val) { this.#x = val; }
                    read(o) { return o.#v; }
                    write(o, val) { o.#v = val; }
                    has(o) { return #x in o; }
                };
            }
            const C1 = makeBrandClass();
            const C2 = makeBrandClass();
            const c1 = new C1();
            const c2 = new C2();
            if (!c1.has(c1) || c1.has(c2)) throw "priv-brand";
            let crossBrandThrew = false;
            try { c1.read(c2); } catch (e) { crossBrandThrew = e instanceof TypeError; }
            if (!crossBrandThrew) throw "priv-brand-throw";

            class ProxyBase { constructor(o) { return o; } }
            class ProxyPriv extends ProxyBase {
                #p = 7;
                get #g() { return this.#p + 1; }
                read() { return this.#g; }
            }
            let proxyTrapHits = 0;
            const px = new Proxy({}, {
                get(t, k, r) { proxyTrapHits++; return Reflect.get(t, k, r); },
                set(t, k, v, r) { proxyTrapHits++; return Reflect.set(t, k, v, r); },
                defineProperty(t, k, d) { proxyTrapHits++; return Reflect.defineProperty(t, k, d); }
            });
            const pp = new ProxyPriv(px);
            if (ProxyPriv.prototype.read.call(pp) !== 8 || proxyTrapHits !== 0) throw "priv-proxy:" + proxyTrapHits;

            let superSetterHit = false;
            class SuperWithSetter { set f(v) { superSetterHit = true; } }
            class SubWithField extends SuperWithSetter { f = 42; }
            const sf = new SubWithField();
            if (sf.f !== 42 || superSetterHit) throw "field-define";

            // 3. Per-iteration capture in for-of and for-in
            const fnsOf = [];
            for (const x of [1, 2, 3]) { fnsOf.push(() => x); }
            if (fnsOf.map(f => f()).join(",") !== "1,2,3") throw "for-of-cap";
            const fnsIn = [];
            for (const k in { a: 1, b: 2 }) { fnsIn.push(() => k); }
            if (fnsIn.map(f => f()).join(",") !== "a,b") throw "for-in-cap";

            // 4. Separate parameter-expression and body variable environments
            function paramBodySplit(a = 1, f = () => a) {
                var a = 2;
                return [a, f()];
            }
            if (paramBodySplit().join(",") !== "2,1") throw "param-body-split";

            // 5. BigInt non-primitive ToNumeric + strict LHS-before-RHS evaluation order
            const biObj = { valueOf() { return 5n; } };
            if (biObj + 3n !== 8n || 10n - biObj !== 5n) throw "bigint-obj";
            const biOrder = [];
            try {
                ({ valueOf() { biOrder.push("L"); return 1n; } }) + ({ valueOf() { biOrder.push("R"); return 2; } });
            } catch (e) {
                if (!(e instanceof TypeError)) throw "bigint-mix-err";
            }
            if (biOrder.join(",") !== "L,R") throw "bigint-order:" + biOrder.join(",");

            // 6. ByVal overflow accessor safety (inline + overflow properties)
            const wide = { a: 1, b: 2, c: 3, d: 4, e: 5, f: 6, g: 7, h: 8, i: 9 };
            let ovfVal = 100;
            Object.defineProperty(wide, "ovfAcc", {
                get() { return ovfVal; },
                set(v) { ovfVal = v + 1; },
                enumerable: true,
                configurable: true
            });
            const kAcc = "ovfAcc";
            for (let t = 0; t < 16; t++) {
                wide[kAcc] = t;
                if (wide[kAcc] !== t + 1) throw "ovf-acc:" + t;
            }

            // 7. Destructuring LHS target evaluation order & object rest Symbols
            const dLog = [];
            const dTarget = {};
            const dIter = {
                [Symbol.iterator]() {
                    dLog.push("iter");
                    return {
                        next() { dLog.push("next"); return { value: 9, done: false }; },
                        return() { dLog.push("close"); return { done: true }; }
                    };
                }
            };
            const dKey = { toString() { dLog.push("keyToStr"); return "k"; } };
            [ (dLog.push("tgt"), dTarget)[(dLog.push("key"), dKey)] ] = dIter;
            if (dLog.join(",") !== "iter,tgt,key,next,keyToStr,close" || dTarget.k !== 9) {
                throw "dstr-order:" + dLog.join(",");
            }
            const symR = Symbol("r");
            const { a: _om, ...restWithSym } = { a: 1, b: 2, [symR]: 3 };
            if (restWithSym.b !== 2 || restWithSym[symR] !== 3 || ("a" in restWithSym)) throw "obj-rest-sym";

            // 8. Async try/finally return override & async method super.m()
            globalThis.__p12 = "";
            class AsyncBase { async m() { return "base"; } }
            class AsyncSub extends AsyncBase {
                async m() {
                    const s = await super.m();
                    try {
                        await Promise.resolve(1);
                        return s + ":try";
                    } finally {
                        await Promise.resolve(2);
                        return s + ":fin";
                    }
                }
            }
            new AsyncSub().m().then(v => { globalThis.__p12 = v; });

            1200;
            """

        // 1. Interpreter + globalLexEnv + dynamic eval + funcMetaPtr growth stress
        let vm = JSVM()
        let interpRes = try vm.evaluate(script)
        try vm.drainMicrotasks()
        #expect(interpRes.asNumber == 1200.0)
        #expect(vm.readString(vm.getProperty(.object(vm.globalObject), atomId: vm.internAtom("__p12"))) == "base:fin")

        // Cross-script globalLexEnv isolation and collision check
        _ = try vm.evaluate("let __gLex12 = 10; const __gConst12 = 20;")
        #expect(try vm.evaluate("__gLex12 + __gConst12").asNumber == 30.0)
        #expect(throws: Error.self) {
            _ = try vm.evaluate("let __gLex12 = 99;")
        }
        #expect(throws: Error.self) {
            _ = try vm.evaluate("__gConst12 = 99;")
        }

        // Eval compilation + funcMetaPtr growth across >300 dynamic modules (verifies no UAF on `fm`)
        for i in 0..<300 {
            let mod = try JSCompiler.compileEval(
                "let __e = \(i); __e * 2;",
                moduleName: "<eval-\(i)>",
                context: EvalCompileContext(isDirect: false, isStrictCaller: false, isGlobalVarEnv: true)
            )
            let loaded = try vm.loadModule(mod)
            let out = try vm.runEval(loaded, thisVal: .object(vm.globalObject), envObj: .undefined)
            #expect(out.asNumber == Double(i * 2))
        }

        // 2. Full C11 AOT with Clang UBSan
        let aotVm = JSVM()
        let (aotRes, aotLib) = try aotVm.evaluateAOT(script, ubsan: true)
        try aotVm.drainMicrotasks()
        #expect(aotRes.asNumber == 1200.0)
        #expect(aotVm.readString(aotVm.getProperty(.object(aotVm.globalObject), atomId: aotVm.internAtom("__p12"))) == "base:fin")
        withExtendedLifetime(aotLib) {}

        // 3. GC stress
        let stressVm = JSVM(nurseryBytes: 32_768, oldSemiSpaceBytes: 2_097_152)
        stressVm.heap.gcStress = true
        let stressRes = try stressVm.evaluate(script)
        try stressVm.drainMicrotasks()
        #expect(stressRes.asNumber == 1200.0)
        #expect(stressVm.readString(stressVm.getProperty(.object(stressVm.globalObject), atomId: stressVm.internAtom("__p12"))) == "base:fin")
        #expect(stressVm.heap.minorGCs > 20)
    }

    @Test("Phase 13: Atomics, ShadowRealm, AbstractModuleSource, Function.toString source slices, relational order/surrogates, and intrinsic await pass interpreter, AOT UBSan, and gcStress")
    func testPhase13AtomicsShadowRealmAndSemantics() throws {
        let script = """
            // 1. Atomics RMW, compareExchange, BigInt64Array, store return value, waitAsync + notify, isLockFree, pause
            const sab = new SharedArrayBuffer(32);
            const i32 = new Int32Array(sab);
            const stored = Atomics.store(i32, 0, 10.9);
            if (stored !== 10 || Atomics.load(i32, 0) !== 10) throw "atomics-store";
            if (Atomics.add(i32, 0, 5) !== 10 || Atomics.load(i32, 0) !== 15) throw "atomics-add";
            if (Atomics.sub(i32, 0, 3) !== 15 || Atomics.load(i32, 0) !== 12) throw "atomics-sub";
            if (Atomics.and(i32, 0, 10) !== 12 || Atomics.load(i32, 0) !== 8) throw "atomics-and";
            if (Atomics.or(i32, 0, 3) !== 8 || Atomics.load(i32, 0) !== 11) throw "atomics-or";
            if (Atomics.xor(i32, 0, 1) !== 11 || Atomics.load(i32, 0) !== 10) throw "atomics-xor";
            if (Atomics.exchange(i32, 0, 42) !== 10 || Atomics.load(i32, 0) !== 42) throw "atomics-xchg";
            if (Atomics.compareExchange(i32, 0, 99, 7) !== 42 || Atomics.load(i32, 0) !== 42) throw "atomics-cmpxchg-miss";
            if (Atomics.compareExchange(i32, 0, 42, 7) !== 42 || Atomics.load(i32, 0) !== 7) throw "atomics-cmpxchg-hit";
            if (!Atomics.isLockFree(4) || !Atomics.isLockFree(8) || Atomics.isLockFree(3)) throw "atomics-lockfree";
            Atomics.pause(2);

            const bi64 = new BigInt64Array(sab, 8, 2);
            if (Atomics.store(bi64, 0, 100n) !== 100n || Atomics.add(bi64, 0, 23n) !== 100n || Atomics.load(bi64, 0) !== 123n) {
                throw "atomics-bigint";
            }
            const neWait = Atomics.waitAsync(i32, 0, 999);
            if (neWait.async !== false || neWait.value !== "not-equal") throw "atomics-waitasync-ne";
            globalThis.__p13Wait = "";
            const asyncWait = Atomics.waitAsync(i32, 0, 7);
            if (asyncWait.async !== true) throw "atomics-waitasync-true";
            asyncWait.value.then(v => { globalThis.__p13Wait = v; });
            if (Atomics.notify(i32, 0, 1) !== 1) throw "atomics-notify";

            // 2. Function.prototype.toString source slice for object methods & eval caller
            const objM = { a(){} };
            if (objM.a.toString() !== "a(){}") throw "fn-tostring:" + objM.a.toString();

            // 3. Relational > and >= LHS-before-RHS evaluation order + UTF-16 lone surrogate ordering
            const relOrder = [];
            const rL = { valueOf() { relOrder.push("L"); return 2; } };
            const rR = { valueOf() { relOrder.push("R"); return 1; } };
            if (!(rL > rR) || relOrder.join(",") !== "L,R") throw "gt-order:" + relOrder.join(",");
            relOrder.length = 0;
            if (!(rL >= rR) || relOrder.join(",") !== "L,R") throw "ge-order:" + relOrder.join(",");
            if (!("\\uDC00" > "\\uD800") || !("\\uD800" < "\\uDC00")) throw "surrogate-cmp";

            // 4. Intrinsic await (immune to monkey-patched Promise.then) + obj.method(await ...) receiver preservation
            let monkeyHit = 0;
            const pPatched = Promise.resolve(11);
            pPatched.then = function(...a) { monkeyHit++; return Promise.prototype.then.apply(this, a); };
            globalThis.__p13Async = "";
            (async () => {
                const log = [];
                log.push("v:" + (await pPatched));
                globalThis.__p13Async = log.join(",") + ":" + monkeyHit;
            })();

            1300;
            """

        // 1. Interpreter + ShadowRealm + AbstractModuleSource
        let vm = JSVM()
        vm.evalSourceHandler = { vm, src in
            let mod = try JSCompiler.compileEval(src, moduleName: "<ShadowRealm>", context: EvalCompileContext(isDirect: false, isGlobalVarEnv: true))
            let loaded = try vm.loadModule(mod)
            return try vm.runEval(loaded, thisVal: .object(vm.globalObject), envObj: .undefined)
        }
        let interpRes = try vm.evaluate(script)
        try vm.drainMicrotasks()
        #expect(interpRes.asNumber == 1300.0)
        #expect(vm.readString(vm.getGlobal("__p13Wait")) == "ok")
        #expect(vm.readString(vm.getGlobal("__p13Async")) == "v:11:0")

        let srCheck = try vm.evaluate("""
            const sr = new ShadowRealm();
            const add10 = sr.evaluate("globalThis.base = 10; (x) => globalThis.base + x");
            let objThrew = false;
            try { sr.evaluate("({})"); } catch (e) { objThrew = e instanceof TypeError; }
            let rtThrew = false;
            try { sr.evaluate("throw new RangeError('boom')"); } catch (e) { rtThrew = e instanceof TypeError; }
            add10(32) === 42 && objThrew && rtThrew && typeof globalThis.base === "undefined";
        """)
        #expect(srCheck.asBool == true)

        // 2. Full C11 AOT with Clang UBSan
        let aotVm = JSVM()
        let (aotRes, aotLib) = try aotVm.evaluateAOT(script, ubsan: true)
        try aotVm.drainMicrotasks()
        #expect(aotRes.asNumber == 1300.0)
        #expect(aotVm.readString(aotVm.getGlobal("__p13Wait")) == "ok")
        #expect(aotVm.readString(aotVm.getGlobal("__p13Async")) == "v:11:0")
        withExtendedLifetime(aotLib) {}

        // 3. GC stress
        let stressVm = JSVM(nurseryBytes: 32_768, oldSemiSpaceBytes: 2_097_152)
        stressVm.heap.gcStress = true
        let stressRes = try stressVm.evaluate(script)
        try stressVm.drainMicrotasks()
        #expect(stressRes.asNumber == 1300.0)
        #expect(stressVm.readString(stressVm.getGlobal("__p13Wait")) == "ok")
        #expect(stressVm.readString(stressVm.getGlobal("__p13Async")) == "v:11:0")
        #expect(stressVm.heap.minorGCs > 20)
    }

    @Test("Phase 14: globalLexEnv PIC, CALL_THIS, sunk-result/lazy-arg leaves and object-mapper loops, dead-concat/closure loops, FusedPropLeaf unroll, and JSON.c caches pass interpreter, AOT UBSan, and gcStress")
    func testPhase14AOTAndJSONOptimizations() throws {
        let script = """
            // 1. globalLexEnv PIC: const/let hot access, TDZ, and const assignment TypeError
            let tdzHit = false;
            function readBeforeInit() { return laterLet; }
            try { readBeforeInit(); } catch (e) { tdzHit = e instanceof ReferenceError; }
            let laterLet = 7;
            if (!tdzHit || readBeforeInit() !== 7) throw "lex-tdz";

            const G_CONST = 10;
            let gLet = 0;
            function bumpGlobalLex(n) {
                for (let i = 0; i < n; i++) {
                    gLet += G_CONST;
                }
                return gLet;
            }
            if (bumpGlobalLex(50) !== 500) throw "lex-pic-sum";
            let constErr = false;
            try { G_CONST = 99; } catch (e) { constErr = e instanceof TypeError; }
            if (!constErr || G_CONST !== 10) throw "lex-const-assign";

            // 2. CH_OP_CALL_THIS: preserves `this`, ignores monkey-patched Function.prototype.apply, works on primitives
            let applyMonkeyHits = 0;
            const origApply = Function.prototype.apply;
            Function.prototype.apply = function() { applyMonkeyHits++; return origApply.apply(this, arguments); };
            const receiver = {
                base: 100,
                add(a, b) { return this.base + a + b; }
            };
            const mKey = "add";
            if (receiver[mKey](20, 3) !== 123 || applyMonkeyHits !== 0) throw "call-this-monkey";
            const sKey = "slice";
            if ("abcdef"[sKey](1, 4) !== "bcd" || applyMonkeyHits !== 0) throw "call-this-prim";
            let nonCallErr = false;
            try { receiver["base"](1); } catch (e) { nonCallErr = e instanceof TypeError; }
            Function.prototype.apply = origApply;
            if (!nonCallErr) throw "call-this-noncallable";

            // 3. Sunk-result + lazy-arg InlineLeaf & SunkObjLoop + plan cache + bailouts (error path, side-effect path, getter, GC)
            function vStr(min, max) {
                return (v, path) => {
                    if (typeof v !== "string" || v.length < min || v.length > max) return { ok: false, path };
                    return { ok: true, value: v };
                };
            }
            function vNum(min, max) {
                return (v, path) => {
                    if (typeof v !== "number" || v < min || v > max) return { ok: false, path };
                    return { ok: true, value: v };
                };
            }
            function vBool() {
                return (v, path) => {
                    if (typeof v !== "boolean") return { ok: false, path };
                    return { ok: true, value: v };
                };
            }
            function vObj(shape) {
                const keys = Object.keys(shape);
                return (v, path) => {
                    if (typeof v !== "object" || v === null) return { ok: false, path };
                    const out = {};
                    for (let i = 0; i < keys.length; i++) {
                        const k = keys[i];
                        const r = shape[k](v[k], path + "." + k);
                        if (!r.ok) return r;
                        out[k] = r.value;
                    }
                    return { ok: true, value: out };
                };
            }
            const Schema = vObj({
                id: vNum(0, 10000),
                name: vStr(2, 32),
                active: vBool(),
                meta: vObj({ platform: vNum(1, 16), code: vStr(2, 8) })
            });
            const recs = [];
            for (let i = 0; i < 120; i++) {
                recs.push({
                    id: i,
                    name: "rec_" + i,
                    active: (i & 1) === 0,
                    meta: { platform: (i & 7) + 1, code: "C" + (10 + (i & 7)) }
                });
            }
            function runSchema(list) {
                let okCount = 0, idSum = 0;
                for (let i = 0; i < list.length; i++) {
                    const r = Schema(list[i], "root");
                    if (r.ok) {
                        okCount++;
                        idSum += r.value.id + r.value.meta.platform;
                    }
                }
                return okCount * 100000 + idSum;
            }
            const expSchema = 120 * 100000 + (119 * 120 / 2) + 15 * 36;
            if (runSchema(recs) !== expSchema) throw "schema-happy:" + runSchema(recs);

            // Error path must construct exact full path string
            const badRec = { id: 1, name: "ok", active: true, meta: { platform: 999, code: "C10" } };
            const badRes = Schema(badRec, "root");
            if (badRes.ok !== false || badRes.path !== "root.meta.platform") throw "schema-err-path:" + badRes.path;

            // Side-effectful path object must bail out of lazy guard and call toString()
            let pathEffects = 0;
            const effPath = { toString() { pathEffects++; return "p"; } };
            const effRes = Schema(recs[0], effPath);
            if (!effRes.ok || pathEffects < 1) throw "schema-path-effect:" + pathEffects;

            // Getter on input object must bail out of plan cache and execute getter
            let getterHits = 0;
            const getterRec = {
                id: 5,
                name: "get",
                active: true,
                meta: { get platform() { getterHits++; return 4; }, code: "C10" }
            };
            const getterRes = Schema(getterRec, "root");
            if (!getterRes.ok || getterRes.value.meta.platform !== 4 || getterHits !== 1) throw "schema-getter:" + getterHits;

            // 4. Dead-concat sinking (ASCII fast path + non-ASCII UTF-8 bailout) & Int64UpvalLeaf closure flush
            const asciiParts = ["ab", "cd", "ef", "gh"];
            function concatBench(p, n) {
                let s = 0;
                for (let i = 0; i < n; i++) s += (p[i & 3] + p[(i + 1) & 3]).length - 3;
                return s;
            }
            if (concatBench(asciiParts, 200) !== 200) throw "concat-ascii";
            const utf8Parts = ["a", "\\u00e9", "b", "c"]; // "é" is 2 UTF-8 bytes, 1 UTF-16 code unit
            if (concatBench(utf8Parts, 4) !== -4) throw "concat-utf8:" + concatBench(utf8Parts, 4);

            let lastClosure = null;
            function closureLoop(n) {
                let s = 0;
                for (let i = 0; i < n; i++) {
                    const c = () => i & 1;
                    if (c !== lastClosure) s += c();
                    lastClosure = c;
                }
                return s;
            }
            if (closureLoop(100) !== 50 || lastClosure() !== 0) throw "closure-flush:" + lastClosure();

            // 5. FusedPropLeaf 2x unroll: odd length, negative SMIs, and boxed-double bailout
            function dot(o) { return o.x * o.y + o.y * o.z + o.z * o.x; }
            const items1 = [];
            for (let i = 0; i < 101; i++) {
                items1.push({ x: (i % 7) - 3, y: (i % 5) - 2, z: (i % 3) - 1 });
            }
            items1[97] = { x: 1.5, y: 2.0, z: 3.0 }; // forces SMI bailout -> double fallback mid-loop
            function sumDots(arr) {
                let s = 0;
                for (let i = 0; i < arr.length; i++) s += dot(arr[i]);
                return s;
            }
            let expectedDots = 0;
            for (let i = 0; i < items1.length; i++) {
                const o = items1[i];
                expectedDots += o.x * o.y + o.y * o.z + o.z * o.x;
            }
            if (sumDots(items1) !== expectedDots) throw "fused-dot-bailout";

            // 6. JSON.c short-string intern cache, localSvs object parse, duplicate keys, >32 keys, escapes, non-ASCII
            const jRows = [];
            for (let i = 0; i < 40; i++) {
                jRows.push({
                    id: i,
                    name: "station_entry_" + i + "_express",
                    active: (i & 1) === 0,
                    score: (i * 17) % 1000,
                    tags: ["north", "local", "zone_" + (i & 3)],
                    meta: { platform: (i & 3) + 1, minute: i % 60 }
                });
            }
            const jStr = JSON.stringify(jRows);
            const jParsed = JSON.parse(jStr);
            if (JSON.stringify(jParsed) !== jStr) throw "json-roundtrip";
            const dup1 = JSON.parse('{"a":"hi","a":5,"b":true,"c":false,"d":null}');
            const dup2 = JSON.parse('{"a":5,"a":"hi"}');
            if (dup1.a !== 5 || dup1.b !== true || dup1.c !== false || dup1.d !== null || dup2.a !== "hi") throw "json-dup";
            let bigObj = {};
            for (let i = 0; i < 40; i++) bigObj["k" + i] = (i === 10) ? 1.5 : i;
            const bigRT = JSON.parse(JSON.stringify(bigObj));
            if (bigRT.k0 !== 0 || bigRT.k10 !== 1.5 || bigRT.k39 !== 39) throw "json-big-obj";
            const escRT = JSON.parse(JSON.stringify({ s: "line1\\n\\"quoted\\"\\t\\u00e9\\u2603", n: -0.0, f: 1e20 }));
            if (escRT.s !== "line1\\n\\"quoted\\"\\t\\u00e9\\u2603" || escRT.f !== 1e20) throw "json-esc-utf8";

            1400;
            """

        // 1. Interpreter
        let interpVm = JSVM()
        #expect(try interpVm.evaluate(script).asNumber == 1400.0)

        // 2. Full C11 AOT with Clang UBSan (and small nursery to exercise mid-loop GC + gcEpoch invalidation!)
        let aotVm = JSVM(nurseryBytes: 32_768, oldSemiSpaceBytes: 2_097_152)
        let (aotRes, aotLib) = try aotVm.evaluateAOT(script, ubsan: true)
        #expect(aotRes.asNumber == 1400.0)
        #expect(aotVm.heap.minorGCs > 0)
        withExtendedLifetime(aotLib) {}

        // 3. GC stress (interpreter + AOT UBSan)
        let stressVm = JSVM(nurseryBytes: 32_768, oldSemiSpaceBytes: 2_097_152)
        stressVm.heap.gcStress = true
        #expect(try stressVm.evaluate(script).asNumber == 1400.0)
        #expect(stressVm.heap.minorGCs > 20)

        let aotStressVm = JSVM(nurseryBytes: 32_768, oldSemiSpaceBytes: 2_097_152)
        aotStressVm.heap.gcStress = true
        let (aotStressRes, aotStressLib) = try aotStressVm.evaluateAOT(script, ubsan: true)
        #expect(aotStressRes.asNumber == 1400.0)
        #expect(aotStressVm.heap.minorGCs > 20)
        withExtendedLifetime(aotStressLib) {}
    }

    @Test("Phase 15: bounded int64 recursion, global Uint8Array sum, int32 bitwise overflow bailout, Array.prototype.push fast path, JSON object template, and JSRecord GC relocation safety")
    func testPhase15OptimizationsAndSeamGCSafety() throws {
        let script = """
            // 1. Bounded int64 self-recursive leaf (`fib`), including >maxInput fallback, -0.0, negative, float, and global mutation
            function fib(n) {
                if (n <= 1) return n;
                return fib(n - 1) + fib(n - 2);
            }
            if (fib(20) !== 6765) throw "fib20";
            if (fib(-5) !== -5) throw "fib-neg";
            if (!Object.is(fib(-0.0), -0.0)) throw "fib-negzero";
            if (fib(5.5) !== 1.5) throw "fib-float:" + fib(5.5);
            // Deeper than bounded int64 maxInput (34) via a linear countdown recursion
            function countDown(n) {
                if (n <= 0) return 0;
                return countDown(n - 1) + 1;
            }
            if (countDown(25) !== 25 || countDown(80) !== 80) throw "countdown";

            // 2. Global lexical Uint8Array `.length` NEON sum + resizable auto-length fallback
            const GFRAME = new Uint8Array(1024);
            for (let i = 0; i < GFRAME.length; i++) GFRAME[i] = (i * 13 + 7) & 255;
            function sumGlobalFrame() {
                let s = 0;
                for (let i = 0; i < GFRAME.length; i++) s += GFRAME[i];
                return s;
            }
            let expectedFrame = 0;
            for (let i = 0; i < 1024; i++) expectedFrame += (i * 13 + 7) & 255;
            if (sumGlobalFrame() !== expectedFrame) throw "gframe";

            const RAB = new ArrayBuffer(16, { maxByteLength: 64 });
            const RVIEW = new Uint8Array(RAB);
            RVIEW.fill(5);
            function sumResizableGlobal() {
                let s = 0;
                for (let i = 0; i < RVIEW.length; i++) s += RVIEW[i];
                return s;
            }
            if (sumResizableGlobal() !== 80) throw "rab-before";
            RAB.resize(32);
            RVIEW.fill(2);
            if (sumResizableGlobal() !== 64) throw "rab-after";

            // 3. Loop-carried int32 bitwise+add loop, mid-loop int32 overflow bailout, and -0.0 zero-iter preservation
            function bitHash(start, n) {
                let h = start;
                for (let i = 0; i < n; i++) {
                    h = (h ^ (i & 255)) + ((i & 7) + 1);
                }
                return h;
            }
            if (bitHash(216613626, 1000) !== 216615194) throw "bithash:" + bitHash(216613626, 1000);
            if (!Object.is(bitHash(-0.0, 0), -0.0)) throw "bithash-negzero";
            // Mid-loop int32 overflow -> seamless bailout to IEEE-754 double
            function bitOverflow(n) {
                let h = 2147483640;
                for (let i = 0; i < n; i++) {
                    h = (h ^ (i & 3)) + 5;
                }
                return h;
            }
            if (bitOverflow(10) !== -2147483599) throw "bitovf:" + bitOverflow(10);

            // 4. Inline 1-arg Array.prototype.push fast path (PACKED_DOUBLE + PACKED_SV + nursery growth + frozen/proto guards)
            const dArr = [];
            for (let i = 0; i < 200; i++) {
                if (dArr.push(i * 1.5) !== i + 1) throw "push-dbl-len";
            }
            if (dArr[199] !== 298.5) throw "push-dbl-val";
            const oArr = [];
            for (let i = 0; i < 200; i++) {
                if (oArr.push({ k: i, s: "v" + i }) !== i + 1) throw "push-sv-len";
            }
            if (oArr[199].k !== 199 || oArr[199].s !== "v199") throw "push-sv-val";
            const frozenArr = Object.freeze([1, 2]);
            let threwFrozen = false;
            try { frozenArr.push(3); } catch (e) { threwFrozen = (e instanceof TypeError); }
            if (!threwFrozen) throw "push-frozen";
            const fixedLenArr = [1];
            Object.defineProperty(fixedLenArr, "length", { writable: false });
            let threwFixedLen = false;
            try { fixedLenArr.push(2); } catch (e) { threwFixedLen = (e instanceof TypeError); }
            if (!threwFixedLen) throw "push-fixedlen";

            // 5. JSON.c ChJsonObjTemplate hit, schema-switch miss/rewind, float/whitespace/escape/syntax error fallback
            const feed = [];
            for (let i = 0; i < 80; i++) {
                feed.push({
                    id: i,
                    title: "item_" + i + "_sdk",
                    published: (i & 1) === 0,
                    priority: (i * 7) % 100,
                    labels: ["ios", "android", "tier_" + (i & 3)],
                    metrics: { views: i * 11, likes: i * 3 }
                });
            }
            const feedJson = JSON.stringify(feed);
            const feedParsed = JSON.parse(feedJson);
            if (JSON.stringify(feedParsed) !== feedJson) throw "json-tpl-rt";
            const mixed = JSON.parse('[{"a":1,"b":2},{"a":3,"c":4},{"a":5,"b":6.5},{"a":7, "b":8},{"a":9,"b":"x\\\\ny"}]');
            if (mixed[1].c !== 4 || mixed[2].b !== 6.5 || mixed[3].b !== 8 || mixed[4].b !== "x\\ny") throw "json-tpl-mixed";
            let threwJsonErr = false;
            try { JSON.parse('[{"a":1,"b":2},{"a":1,"b":[1,}]'); } catch (e) { threwJsonErr = (e instanceof SyntaxError); }
            if (!threwJsonErr) throw "json-tpl-err";

            1500;
            """

        // 1. Interpreter
        let interpVm = JSVM()
        #expect(try interpVm.evaluate(script).asNumber == 1500.0)

        // 2. Full C11 AOT with Clang UBSan + small nursery (exercises mid-object GC template rewind & push growth)
        let aotVm = JSVM(nurseryBytes: 32_768, oldSemiSpaceBytes: 2_097_152)
        let (aotRes, aotLib) = try aotVm.evaluateAOT(script, ubsan: true)
        #expect(aotRes.asNumber == 1500.0)
        #expect(aotVm.heap.minorGCs > 0)
        withExtendedLifetime(aotLib) {}

        // 3. GC stress (interpreter + AOT UBSan)
        let stressVm = JSVM(nurseryBytes: 32_768, oldSemiSpaceBytes: 2_097_152)
        stressVm.heap.gcStress = true
        #expect(try stressVm.evaluate(script).asNumber == 1500.0)
        #expect(stressVm.heap.minorGCs > 20)

        let aotStressVm = JSVM(nurseryBytes: 32_768, oldSemiSpaceBytes: 2_097_152)
        aotStressVm.heap.gcStress = true
        let (aotStressRes, aotStressLib) = try aotStressVm.evaluateAOT(script, ubsan: true)
        #expect(aotStressRes.asNumber == 1500.0)
        #expect(aotStressVm.heap.minorGCs > 20)
        withExtendedLifetime(aotStressLib) {}

        // 4. Array.prototype setter invalidates ch_try_array_push_1_fast (isolated VM so prototype mutation stays local)
        let protoScript = """
            const a = [];
            a.push(1);
            let setterHit = 0;
            Object.defineProperty(Array.prototype, "1", {
                set(v) { setterHit = v; },
                configurable: true
            });
            a.push(42);
            delete Array.prototype[1];
            setterHit;
            """
        let protoVm = JSVM()
        let (protoAotRes, protoAotLib) = try protoVm.evaluateAOT(protoScript, ubsan: true)
        #expect(protoAotRes.asNumber == 42.0)
        withExtendedLifetime(protoAotLib) {}

        // 5. JSRecord materializeRecord / materializeRecordArray GC relocation safety with boxed doubles + strings under gcStress
        for useStress in [false, true] {
            let recVm = JSVM(nurseryBytes: 16_384, oldSemiSpaceBytes: 2_097_152)
            recVm.heap.gcStress = useStress
            let ptShape = recVm.registerRecordShape(PointRecord.self)
            let rows = (0..<300).map { i in
                PointRecord(x: 1_700_000_000.5 + Double(i), y: Double(i) * 3.25, tag: "row_\(i)")
            }
            let jsArr = try recVm.materializeRecordArray(rows, shape: ptShape)
            let readBack: [PointRecord] = try recVm.readRecordArray(jsArr, shape: ptShape)
            #expect(readBack == rows)
            let single = try recVm.materializeRecord(rows[123], shape: ptShape)
            let singleBack: PointRecord = try recVm.readRecord(single, shape: ptShape)
            #expect(singleBack == rows[123])
            #expect(recVm.heap.minorGCs > 0)
        }
    }
}
