import CChamoisABI
import Chamois
import Dispatch
import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#elseif canImport(Musl)
import Musl
#endif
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
            #if compiler(>=6.2)
            if #available(macOS 26, *) {
                return view.withPackedDoubleSpan(of: packedArr) { span in
                    var acc = 0.0
                    for i in 0..<span.count { acc += span[i] }
                    return acc
                } ?? -1
            }
            #endif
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

    @Test("Interpreter fused opcodes (compare+jump, INC_REG+JMP, GET_PROP pairs, arith+MOVE, constant loads) match AOT with UBSan, GC stress, and fuel limits")
    func interpreterFusedOpcodes() throws {
        // AOT compiles the canonical bytecode, so it is an independent reference for the fused
        // interpreter paths. The script covers each fused fast path and each fallback.
        let script = """
            const out = [];

            // 1. Compare + JMP_FALSE (if) and compare + JMP_TRUE (||) for every compare opcode,
            //    with number fast paths (NaN, -0, Infinity) and non-number fallbacks.
            function cmpF(a, b) {
                let r = 0;
                if (a < b) r += 1;
                if (a <= b) r += 2;
                if (a > b) r += 4;
                if (a >= b) r += 8;
                if (a == b) r += 16;
                if (a != b) r += 32;
                if (a === b) r += 64;
                if (a !== b) r += 128;
                return r;
            }
            function cmpT(a, b) {
                return [(a < b) || 0, (a <= b) || 0, (a > b) || 0, (a >= b) || 0,
                        (a == b) || 0, (a != b) || 0, (a === b) || 0, (a !== b) || 0].join("");
            }
            const vals = [1, 2, 2.5, -0, 0, NaN, Infinity, "1", "2", "a", undefined, null, true,
                          1n, 2n, { valueOf() { return 2; } }, [3]];
            for (const a of vals) {
                for (const b of vals) {
                    out.push(cmpF(a, b), cmpT(a, b));
                }
            }
            let caught = 0;
            const bad = { valueOf() { throw new Error("boom"); } };
            for (let i = 0; i < 3; i++) {
                try { if (bad < i) out.push("x"); } catch (e) { caught++; }
            }
            out.push("caught" + caught);

            // Backward compare + JMP_TRUE (do-while), with a number and a string bound.
            function dw(n) { let i = 0; do { i++; } while (i < n); return i; }
            out.push(dw(100), dw("5"), dw(0));

            // 2. INC_REG + JMP with number, string, BigInt, and fractional counters, and `continue`.
            function incLoop(start, n) { let k = 0; for (let i = start; i < n; i++) { k++; } return k; }
            function contLoop(n) { let k = 0; for (let i = 0; i < n; i++) { if (i % 3 === 0) continue; k += i; } return k; }
            function whileInc(a, b) { let k = 0; while (a !== b) { a++; k++; } return k; }
            out.push(incLoop(0, 50), incLoop("3", 10), incLoop(0n, 5n), incLoop(1.5, 4), contLoop(20), whileInc(-3, 4));

            // 3. GET_PROP + GET_PROP: monomorphic, polymorphic beyond 4 PIC entries, getters on either
            //    read, prototype properties, missing properties, primitives, chains, shape changes.
            function dot(o) { return o.x * o.y + o.y * o.z + o.z * o.x; }
            const shapes = [{ x: 1, y: 2, z: 3 }, { a: 0, x: 4, y: 5, z: 6 }, { a: 0, b: 0, x: 7, y: 8, z: 9 },
                            { a: 0, b: 0, c: 0, x: 1, y: 1, z: 1 }, { a: 0, b: 0, c: 0, d: 0, x: 2, y: 3, z: 4 }];
            let poly = 0;
            for (let r = 0; r < 20; r++) for (let i = 0; i < shapes.length; i++) poly += dot(shapes[i]);
            out.push(poly);
            const proto = { x: 5, y: 6 };
            const child = Object.create(proto);
            child.z = 2;
            out.push(dot({ get x() { return 10; }, y: 3, z: 1 }), dot({ x: 2, get y() { return 7; }, z: 1 }),
                     dot(child), dot({ z: 1 }), dot("str"), dot([1, 2]));
            function chain(o) { return o.a.b.c; }
            out.push(chain({ a: { b: { c: 42 } } }), chain({ a: { b: { get c() { return 7; } } } }));
            let chainErr = "none";
            try { chain({ a: null }); } catch (e) { chainErr = e instanceof TypeError ? "TE" : "other"; }
            out.push(chainErr);
            const mut = { x: 1, y: 2, z: 3 };
            let ms = 0;
            for (let i = 0; i < 10; i++) {
                ms += dot(mut);
                if (i === 5) { delete mut.y; mut.y = 9; }
            }
            out.push(ms);

            // 4. ADD / SUB / MUL + MOVE with numbers, strings, BigInt, valueOf objects, and NaN.
            function accS(f, n, s) { for (let i = 0; i < n; i++) { s += f(i); } return s; }
            function subM(f) { let s = 100; s -= f(); s -= f(); return s; }
            function mulM(f) { let s = 3; s *= f(); s *= f(); return s; }
            out.push(accS(i => i, 10, 0), accS(i => "a" + i, 3, ""), String(accS(i => BigInt(i), 4, 0n)),
                     accS(i => ({ valueOf() { return i * 2; } }), 4, 0));
            out.push(subM(() => 7), subM(() => "3"), mulM(() => 2), mulM(() => 1.5));
            function nanM(a, f) { let s = a; s -= f(); return s; }
            out.push(Object.is(nanM(Infinity, () => Infinity), NaN), Object.is(mulM(() => NaN), NaN));

            // 5. Constant load + consumer: LOAD_INT (int16) and LOAD_CONST (other numbers) feeding
            //    arithmetic, bitwise ops, shifts, compare + JMP_FALSE, and SET_PROP, with number fast
            //    paths and string, BigInt, object, undefined, and -0 fallbacks.
            function kOps(x) {
                return [x + 1, x - 2, x * 3, x & 255, x | 16, x ^ 7, x << 3, x >> 2, x >>> 1,
                        x + 100000, x - 2.5, x * 1e10, x & 65535, x | 0x7fffffff, x ^ 4294967295].join("/");
            }
            const kVals = [0, -0, 1, -1, 2.75, -2.75, 255, 2147483647, -2147483648, 4294967296 + 5, 1e300,
                           NaN, Infinity, -Infinity, "7", "x", undefined, null, true, 5n, { valueOf() { return 9; } }];
            for (const x of kVals) {
                try { out.push(kOps(x)); } catch (e) { out.push("E:" + (e instanceof TypeError)); }
            }
            function kCmp(x) {
                let r = 0;
                if (x < 10) r += 1;
                if (x <= 10) r += 2;
                if (x > 10) r += 4;
                if (x >= 10) r += 8;
                if (x === 10) r += 16;
                if (x !== 10) r += 32;
                if (x < 100000) r += 64;
                if (x <= 100000) r += 128;
                if (x > 100000) r += 256;
                if (x >= 100000) r += 512;
                if (x === 100000) r += 1024;
                if (x !== 100000) r += 2048;
                if (x === 0) r += 4096;
                return r;
            }
            for (const x of [9, 10, 11, 99999, 100000, 100001, -0, 0, NaN, "10", "100000", 10n, undefined, null]) {
                out.push(kCmp(x));
            }
            function kLoop(n) { let c = 0; for (let i = 0; i < 300000; i++) { if (i >= n) break; c += i & 3; } return c; }
            function kWhile(n) { let c = 0; while (n > 0) { n = n - 1; c = c + 2; } return c; }
            out.push(kLoop(1000), kLoop(400000), kWhile(50), kWhile("5"));
            function kSet(o) { o.count = 0; o.flag = 1; o.big = 123; return o.count + o.flag + o.big; }
            const frozen = Object.freeze({ count: 5, flag: 6, big: 7 });
            const withSetter = { set count(v) { this._c = v + 1000; }, get count() { return this._c; }, flag: 0, big: 0 };
            let kSetErr = "none";
            try { kSet(undefined); } catch (e) { kSetErr = e instanceof TypeError ? "TE" : "other"; }
            out.push(kSet({}), kSet({ count: 9 }), kSet(frozen), kSet(withSetter), kSetErr);
            const many = [];
            for (let i = 0; i < 6; i++) {
                const o = {};
                if (i & 1) o.pre = i;
                many.push(kSet(o));
            }
            out.push(many.join(""));

            out.join(",");
            """

        // 1. Interpreter
        let interpVm = JSVM()
        let interpVal = try interpVm.evaluate(script)
        let interpStr = try #require(interpVm.readString(interpVal))
        #expect(interpStr.hasPrefix("90,0true0truetrue0true0,163,truetrue000true0true,"))
        #expect(interpStr.contains(",caught3,100,5,1,50,7,5,3,127,7,6100,43,23,52,NaN,NaN,NaN,42,7,TE,222,45,a0a1a2,6,12,86,94,12,6.75,true,true,"))

        // 2. Full C11 AOT + UBSan (canonical bytecode, no fused opcodes)
        let aotVm = JSVM()
        let (aotVal, aotLib) = try aotVm.evaluateAOT(script, moduleName: "interp_fused_ubsan", ubsan: true)
        _ = aotLib
        #expect(aotVm.readString(aotVal) == interpStr)

        // 3. Interpreter under GC stress
        let stressVm = JSVM(nurseryBytes: 32_768, oldSemiSpaceBytes: 1_048_576)
        stressVm.heap.gcStress = true
        let stressVal = try stressVm.evaluate(script)
        #expect(stressVm.readString(stressVal) == interpStr)
        #expect(stressVm.heap.minorGCs > 10)

        // 4. Interpreter with a fuel limit: fused backward jumps hand off to the canonical jumps.
        let fuelVm = JSVM()
        fuelVm.setFuelBudget(50_000_000)
        let fuelVal = try fuelVm.evaluate(script)
        #expect(fuelVm.readString(fuelVal) == interpStr)

        // 5. C11 AOT under GC stress
        let aotStressVm = JSVM(nurseryBytes: 32_768, oldSemiSpaceBytes: 1_048_576)
        aotStressVm.heap.gcStress = true
        let (aotStressVal, aotStressLib) = try aotStressVm.evaluateAOT(script, moduleName: "interp_fused_stress")
        _ = aotStressLib
        #expect(aotStressVm.readString(aotStressVal) == interpStr)

        // Infinite loops whose back edges are fused (INC_REG+JMP, compare+JMP_TRUE) still stop at the
        // fuel budget.
        for loop in ["for (let i = 0; i >= 0; i++) {}", "let i = 0; do { i++; } while (i > -1);"] {
            let boundedVm = JSVM()
            boundedVm.setFuelBudget(10_000)
            #expect(throws: VMError.self) {
                _ = try boundedVm.evaluate(loop)
            }
        }
    }

    @Test("Interpreter fused loop back edges (INC_REG + JMP + header bound check) match AOT with UBSan, GC stress, and fuel limits")
    func interpreterFusedLoopBackEdges() throws {
        // Each loop is in a function, so its counter lives in a register and the back edge is fused
        // with the header: a constant bound (int16 or constant pool), a register bound, or
        // `arr.length`, each with < and <=.
        let script = """
            const out = [];
            function kiLt() { let s = 0; for (let i = 0; i < 10; i++) s += i; return s; }
            function kiLe() { let s = 0; for (let i = 0; i <= 10; i++) s += i; return s; }
            function kcLt() { let s = 0; for (let i = 0; i < 100000; i++) s += i & 3; return s; }
            function kcLe() { let s = 0; for (let i = 0; i <= 70000; i++) s += i & 1; return s; }
            out.push(kiLt(), kiLe(), kcLt(), kcLe());

            // Register bounds: numbers, NaN, and values that need the canonical compare.
            function rLt(n) { let k = 0; for (let i = 0; i < n; i++) k++; return k; }
            function rLe(n) { let k = 0; for (let i = 0; i <= n; i++) k++; return k; }
            let calls = 0;
            const counted = { valueOf() { calls++; return 4; } };
            for (const n of [0, 5, 5.5, -1, NaN, "7", "x", undefined, null, true, 3n, counted]) {
                out.push(rLt(n) + "/" + rLe(n));
            }
            out.push("calls" + calls);

            // Counters that are not numbers (strings, BigInt, NaN) or that the body changes; continue;
            // while loops; nested loops.
            function strVar(n) { let k = 0; for (let i = "0"; i < n; i++) k++; return k; }
            function bigVar() { let k = 0; for (let i = 0n; i < 5n; i++) k++; return k; }
            function floatVar() { let k = 0; for (let x = 0.5; x < 3; x++) k++; return k; }
            function nanVar() { let k = 0; for (let i = NaN; i < 3; i++) k++; return k; }
            function mutVar() { let k = 0; for (let i = 0; i < 10; i++) { k++; if (i === 3) i = "6"; } return k; }
            function contLoop(n) { let k = 0; for (let i = 0; i < n; i++) { if (i & 1) continue; k += i; } return k; }
            function whileLoop(n) { let i = 0, k = 0; while (i < n) { k += 2; i++; } return k; }
            function nested() { let s = 0; for (let a = 0; a < 20; a++) for (let b = 0; b <= a; b++) s += b; return s; }
            out.push(strVar(5), bigVar(), floatVar(), nanVar(), mutVar(), contLoop(10), whileLoop(7), nested());

            // `i < arr.length`: Arrays and TypedArrays (inline), strings and objects (canonical
            // GET_LENGTH), lengths that change in the loop, and a getter.
            function lenLoop(arr) { let s = 0; for (let i = 0; i < arr.length; i++) s += arr[i]; return s; }
            function lenLe(arr) { let k = 0; for (let i = 0; i <= arr.length; i++) k++; return k; }
            function lenGrow() { const a = [1, 2, 3]; let k = 0; for (let i = 0; i < a.length; i++) { if (a.length < 10) a.push(i); k++; } return k + ":" + a.length; }
            function lenShrink() { const a = [1, 2, 3, 4, 5, 6]; let k = 0; for (let i = 0; i < a.length; i++) { a.pop(); k++; } return k; }
            function lenGet() { let c = 0; const o = { get length() { c++; return 3; } }; let k = 0; for (let i = 0; i < o.length; i++) k++; return k + ":" + c; }
            function lenResize() {
                const rab = new ArrayBuffer(8, { maxByteLength: 16 });
                const ta = new Uint8Array(rab);
                let k = 0;
                for (let i = 0; i < ta.length; i++) { k++; if (i === 2) rab.resize(4); }
                return k;
            }
            function lenDetach() {
                const ab = new ArrayBuffer(8);
                const ta = new Uint8Array(ab);
                let k = 0;
                for (let i = 0; i < ta.length; i++) { k++; if (i === 1) ab.transfer(); }
                return k;
            }
            out.push(lenLoop([1, 2, 3, 4]), lenLoop(new Uint8Array([5, 6, 7])), lenLoop(new Float64Array([0.5, 1.5])),
                     lenLoop(new Int32Array([-1, -2])), lenLoop("abc"), lenLoop({ length: 3, 0: 1, 1: 2, 2: 3 }),
                     lenLoop([]), lenLe([1, 2]), lenLe("xy"), lenGrow(), lenShrink(), lenGet(), lenResize(), lenDetach());
            out.join(",");
            """
        let expected = "45,55,150000,35000,0/1,5/6,6/6,0/0,0/0,7/8,0/0,0/0,0/1,1/2,3/4,4/5,calls11,"
            + "5,5,3,0,7,20,14,1330,10,18,2,-3,0abc,6,0,3,3,10:10,3,3:4,4,2"

        // 1. Interpreter
        let interpVm = JSVM()
        let interpVal = try interpVm.evaluate(script)
        let interpStr = try #require(interpVm.readString(interpVal))
        #expect(interpStr == expected)

        // 2. Full C11 AOT + UBSan (canonical bytecode, no fused opcodes)
        let aotVm = JSVM()
        let (aotVal, aotLib) = try aotVm.evaluateAOT(script, moduleName: "interp_loop_fused_ubsan", ubsan: true)
        _ = aotLib
        #expect(aotVm.readString(aotVal) == expected)

        // 3. Interpreter under GC stress
        let stressVm = JSVM(nurseryBytes: 32_768, oldSemiSpaceBytes: 1_048_576)
        stressVm.heap.gcStress = true
        let stressVal = try stressVm.evaluate(script)
        #expect(stressVm.readString(stressVal) == expected)
        #expect(stressVm.heap.minorGCs > 10)

        // 4. Interpreter with a fuel limit: the fused back edges hand off to the canonical JMP.
        let fuelVm = JSVM()
        fuelVm.setFuelBudget(50_000_000)
        let fuelVal = try fuelVm.evaluate(script)
        #expect(fuelVm.readString(fuelVal) == expected)

        // 5. C11 AOT under GC stress
        let aotStressVm = JSVM(nurseryBytes: 32_768, oldSemiSpaceBytes: 1_048_576)
        aotStressVm.heap.gcStress = true
        let (aotStressVal, aotStressLib) = try aotStressVm.evaluateAOT(script, moduleName: "interp_loop_fused_stress")
        _ = aotStressLib
        #expect(aotStressVm.readString(aotStressVal) == expected)

        // Infinite loops with each kind of fused back edge stop at the fuel budget.
        let infinite = [
            "function f() { for (let i = 0; i < 10; i++) { i = 0; } } f();",
            "function f() { for (let i = 0; i < 1e300; i++) {} } f();",
            "function f(n) { for (let i = 0; i <= n; i++) {} } f(1e300);",
            "function f() { const a = [1]; for (let i = 0; i < a.length; i++) { if (a.length < 4) a.push(i); i = 0; } } f();",
        ]
        for loop in infinite {
            let boundedVm = JSVM()
            boundedVm.setFuelBudget(10_000)
            #expect(throws: VMError.self) {
                _ = try boundedVm.evaluate(loop)
            }
        }
    }

    @Test("Interpreter C builtins (Math, charCodeAt, pop, indexOf) and array / string method caches match AOT, Node, and GC stress")
    func interpreterBuiltinFastPaths() throws {
        // Expected output comes from Node. Each `rep` call warms the inline caches and the C builtin
        // paths, then the script changes prototypes and passes arguments that need conversion.
        let script = #"""
            const out = [];
            // Runs f 30 times so the inline caches and fast paths in f are warm, and returns the last result.
            function rep(f) { let r; for (let k = 0; k < 30; k++) r = f(k); return r; }
            function fmt(x) { return Object.is(x, -0) ? "-0" : String(x); }

            // Math builtins: numbers, -0, NaN, infinities, and arguments that need ToNumber.
            function mathAll(x) { return [Math.floor(x), Math.ceil(x), Math.trunc(x), Math.abs(x), Math.sqrt(x), Math.round(x)].map(fmt).join("/"); }
            for (const x of [0, -0, 1.5, -1.5, 2.5, -2.5, 0.49999999999999994, -0.5, -0.4, 0.5, 4, -4, NaN, Infinity, -Infinity, 1e300, -1e-300, 2147483648.5]) {
                out.push(rep(() => mathAll(x)));
            }
            let conv = 0;
            const vo = { valueOf() { conv++; return 2.7; } };
            out.push(rep(() => mathAll("3.5")), rep(() => mathAll(vo)), rep(() => mathAll(true)), rep(() => mathAll(null)), rep(() => mathAll(undefined)), "conv" + conv);
            function noArgs() { return [Math.floor(), Math.round(), Math.abs(), Math.sqrt()].map(fmt).join("/"); }
            out.push(rep(noArgs));
            function mm0() { return fmt(Math.max()) + "|" + fmt(Math.min()); }
            function mm1(a) { return fmt(Math.max(a)) + "|" + fmt(Math.min(a)); }
            function mm2(a, b) { return fmt(Math.max(a, b)) + "|" + fmt(Math.min(a, b)); }
            function mm3(a, b, c) { return fmt(Math.max(a, b, c)) + "|" + fmt(Math.min(a, b, c)); }
            out.push(rep(mm0), rep(() => mm1(3)), rep(() => mm2(0, -0)), rep(() => mm2(-0, 0)), rep(() => mm2(1, NaN)), rep(() => mm2(NaN, 1)));
            out.push(rep(() => mm3(1, 5, 3)), rep(() => mm3(-1, "9", 2)), rep(() => mm2(vo, 1)), rep(() => mm3(NaN, vo, 1)), "conv" + conv);

            // charCodeAt / charAt / codePointAt on ASCII and non-ASCII strings.
            const ascii = "Hello, world!";
            const uni = "héllo\u{1F600}x";
            function cc(s, i) { return s.charCodeAt(i); }
            function ccNoArg(s) { return s.charCodeAt(); }
            for (const i of [0, 4, 12, 13, -1, -0.5, 0.9, 12.9, NaN, Infinity, -Infinity, "3", null, undefined, true, vo]) {
                out.push(rep(() => cc(ascii, i)) + ":" + rep(() => cc(uni, i)));
            }
            out.push(rep(() => ccNoArg(ascii)), rep(() => ccNoArg(uni)), rep(() => ccNoArg("")), rep(() => cc(ascii + "abc", 14)));
            function ca(s, i) { const c = s.charAt(i); return c.length + "|" + c.charCodeAt(0) + "|" + s.codePointAt(i); }
            for (const i of [0, 1, 5, 6, 7, -1, 100, NaN, "2"]) {
                out.push(rep(() => ca(ascii, i)) + ":" + rep(() => ca(uni, i)));
            }
            out.push(rep(() => cc(new String("AB"), 1)), rep(() => String.prototype.charCodeAt.call(12345, 2)), "conv" + conv);
            try { String.prototype.charCodeAt.call(null, 0); out.push("no-throw"); } catch (e) { out.push(e instanceof TypeError); }

            // Method lookups on array and string receivers, including prototype changes after warmup.
            function pp(a, x) { a.push(x); return a.pop(); }
            function io(a, x) { return a.indexOf(x); }
            const arr = [1, 2, 3];
            out.push(rep((k) => pp(arr, k)), arr.length);
            const origPop = Array.prototype.pop;
            Array.prototype.pop = function () { return "patched" + origPop.call(this); };
            out.push(pp(arr, 9), arr.length);
            Array.prototype.pop = origPop;
            out.push(pp(arr, 8), arr.length);
            const own = [1, 2];
            out.push(rep(() => pp(own, 5)));
            own.pop = function () { return "own"; };
            out.push(pp(own, 6), own.length);
            function callFoo(a) { return a.foo(); }
            Array.prototype.foo = function () { return "foo" + this.length; };
            out.push(rep(() => callFoo([1, 2])));
            Object.defineProperty(Array.prototype, "foo", { get() { return () => "getter"; }, configurable: true });
            out.push(callFoo([1]));
            delete Array.prototype.foo;
            try { callFoo([1]); out.push("no-throw"); } catch (e) { out.push(e instanceof TypeError); }
            class MyArr extends Array {}
            const ma = MyArr.from([4, 5, 6]);
            out.push(rep(() => io(ma, 5)), rep(() => pp(ma, 7)), ma.length);
            Array.prototype["7"] = function () { return "seven"; };
            function callSeven(a) { return a["7"](); }
            out.push(rep(() => callSeven([1])), callSeven([0, 1, 2, 3, 4, 5, 6, () => "own7"]));
            delete Array.prototype["7"];
            function up(s) { return s.toUpperCase(); }
            out.push(rep(() => up("abc")));
            const origUp = String.prototype.toUpperCase;
            String.prototype.toUpperCase = function () { return "UP:" + origUp.call(this); };
            out.push(up("abc"));
            String.prototype.toUpperCase = origUp;
            out.push(up("xyz"));
            function trimIt(s) { return s.trim() + s.padStart(6, "*") + s.at(-2) + s.endsWith("  "); }
            out.push(rep(() => trimIt("  t  ")));
            const origTrim = String.prototype.trim;
            delete String.prototype.trim;
            try { trimIt("x"); out.push("no-throw"); } catch (e) { out.push(e instanceof TypeError); }
            String.prototype.trim = origTrim;
            out.push(trimIt(" y "));

            // Array.prototype.pop
            function popAll(a) { const r = []; while (a.length) r.push(String(a.pop())); r.push(String(a.pop())); return r.join(";"); }
            out.push(popAll([1, "two", {}, null, undefined, 2.5, true]), popAll([1.5, 2.5, -0]), popAll([]));
            out.push(rep(() => popAll([1, , 3])));
            Array.prototype[1] = "proto1";
            out.push(popAll([1, , 3]));
            delete Array.prototype[1];
            try { Object.freeze([1, 2]).pop(); out.push("no-throw"); } catch (e) { out.push(e instanceof TypeError); }
            try { Object.seal([1, 2]).pop(); out.push("no-throw"); } catch (e) { out.push(e instanceof TypeError); }
            const al = { length: 2, 0: "a", 1: "b" };
            out.push(Array.prototype.pop.call(al), al.length);
            const big = [];
            for (let i = 0; i < 1000; i++) big.push({ v: i });
            let sum = 0;
            while (big.length > 0) sum += big.pop().v;
            out.push(sum);

            // Array.prototype.indexOf
            const o1 = {}, f1 = () => 1;
            const mixed = [1, "1", o1, null, undefined, true, f1, -0, NaN, 2.5, 3n];
            for (const x of [1, "1", o1, {}, null, undefined, true, false, f1, 0, -0, NaN, 2.5, 3n, 7]) {
                out.push(rep(() => io(mixed, x)));
            }
            const dbl = [1.5, 2.5, -0, 3];
            for (const x of [2.5, 0, -0, NaN, "2.5", null]) {
                out.push(rep(() => io(dbl, x)));
            }
            out.push(rep(() => io([], 1)), rep(() => [1, 2, 1].indexOf(1, 1)), rep(() => [1, 2, 1].indexOf(1, -1)), rep(() => [1, 2].indexOf()));
            const holes = [1, , 3];
            out.push(rep(() => io(holes, undefined)));
            Array.prototype[1] = 42;
            out.push(io(holes, 42), io(holes, undefined));
            delete Array.prototype[1];
            out.push(Array.prototype.indexOf.call({ length: 3, 0: "a", 2: o1 }, o1));
            out.join(",");
            """#
        let expected = "0/0/0/0/0/0,-0/-0/-0/0/-0/-0,1/2/1/1.5/1.224744871391589/2,-2/-1/-1/1.5/NaN/-1,2/3/2/2.5/1.5811388300841898/3,-3/-2/-2/2.5/NaN/-2,0/1/0/0.49999999999999994/0.7071067811865475/0,-1/-0/-0/0.5/NaN/-0,-1/-0/-0/0.4/NaN/-0,0/1/0/0.5/0.7071067811865476/1,4/4/4/4/2/4,-4/-4/-4/4/NaN/-4,NaN/NaN/NaN/NaN/NaN/NaN,Infinity/Infinity/Infinity/Infinity/Infinity/Infinity,-Infinity/-Infinity/-Infinity/Infinity/NaN/-Infinity,1e+300/1e+300/1e+300/1e+300/1e+150/1e+300,-1/-0/-0/1e-300/NaN/-0,2147483648/2147483649/2147483648/2147483648.5/46340.95001723638/2147483649,3/4/3/3.5/1.8708286933869707/4,2/3/2/2.7/1.6431676725154984/3,1/1/1/1/1/1,0/0/0/0/0/0,NaN/NaN/NaN/NaN/NaN/NaN,conv180,NaN/NaN/NaN/NaN,-Infinity|Infinity,3|3,0|-0,0|-0,NaN|NaN,NaN|NaN,5|1,9|-1,2.7|1,NaN|NaN,conv300,72:104,111:111,33:NaN,NaN:NaN,NaN:NaN,72:104,72:104,33:NaN,72:104,NaN:NaN,NaN:NaN,108:108,72:104,72:104,101:233,108:108,72,104,NaN,98,1|72|72:1|104|104,1|101|101:1|233|233,1|44|44:1|55357|128512,1|32|32:1|56832|56832,1|119|119:1|120|120,0|NaN|undefined:0|NaN|undefined,0|NaN|undefined:0|NaN|undefined,1|72|72:1|104|104,1|108|108:1|108|108,66,51,conv360,true,29,3,patched9,3,8,3,5,own,3,foo2,getter,true,1,7,3,seven,own7,ABC,UP:ABC,XYZ,t*  t   true,true,y*** y yfalse,true;2.5;undefined;null;[object Object];two;1;undefined,0;2.5;1.5;undefined,undefined,3;undefined;1;undefined,3;proto1;1;undefined,true,true,b,1,499500,0,1,2,-1,3,4,5,-1,6,7,7,-1,9,10,-1,1,2,2,-1,-1,-1,-1,2,2,-1,-1,1,-1,2"

        // 1. Interpreter
        let interpVm = JSVM()
        let interpVal = try interpVm.evaluate(script)
        #expect(interpVm.readString(interpVal) == expected)

        // 2. Full C11 AOT + UBSan
        let aotVm = JSVM()
        let (aotVal, aotLib) = try aotVm.evaluateAOT(script, moduleName: "interp_builtin_fast_ubsan", ubsan: true)
        _ = aotLib
        #expect(aotVm.readString(aotVal) == expected)

        // 3. Interpreter under GC stress
        let stressVm = JSVM(nurseryBytes: 32_768, oldSemiSpaceBytes: 1_048_576)
        stressVm.heap.gcStress = true
        let stressVal = try stressVm.evaluate(script)
        #expect(stressVm.readString(stressVal) == expected)
        #expect(stressVm.heap.minorGCs > 10)

        // 4. Interpreter with a fuel limit
        let fuelVm = JSVM()
        fuelVm.setFuelBudget(50_000_000)
        let fuelVal = try fuelVm.evaluate(script)
        #expect(fuelVm.readString(fuelVal) == expected)

        // 5. C11 AOT under GC stress
        let aotStressVm = JSVM(nurseryBytes: 32_768, oldSemiSpaceBytes: 1_048_576)
        aotStressVm.heap.gcStress = true
        let (aotStressVal, aotStressLib) = try aotStressVm.evaluateAOT(script, moduleName: "interp_builtin_fast_stress")
        _ = aotStressLib
        #expect(aotStressVm.readString(aotStressVal) == expected)
    }

    @Test("Interpreter construct frames (new F) and store runs (object literals, o.x = ... stores) match AOT, Node, and GC stress")
    func interpreterConstructAndStoreRuns() throws {
        // Expected output comes from Node. Each `rep` call warms the inline caches, then the script
        // changes prototypes, freezes objects, and adds setters and read-only properties.
        let script = #"""
            const out = [];
            // Runs f 30 times so the inline caches and fast paths in f are warm, and returns the last result.
            function rep(f) { let r; for (let k = 0; k < 30; k++) r = f(k); return r; }
            function fmt(x) { return Object.is(x, -0) ? "-0" : (typeof x === "object" && x !== null ? "{" + Object.keys(x).map(k => k + ":" + fmt(x[k])).join(";") + "}" : typeof x === "function" ? "fn" : String(x)); }

            // new F(): plain constructors, prototypes, return values, new.target, arguments.
            function P(x, y) { this.x = x; this.y = y; this.z = 0; }
            P.prototype.sum = function () { return this.x + this.y; };
            out.push(rep(k => { const p = new P(k, 2); return fmt(p) + "|" + p.sum() + "|" + (p instanceof P) + "|" + (Object.getPrototypeOf(p) === P.prototype); }));
            function R() { this.a = 1; return { b: 2 }; }
            function S() { this.a = 1; return 5; }
            function T() { this.a = 1; return function () { return 7; }; }
            function Nl() { this.a = 1; return null; }
            function Str() { this.a = 1; return "s"; }
            function Un() { this.a = 1; return undefined; }
            function Arr() { this.a = 1; return [1, 2]; }
            out.push(rep(() => [fmt(new R()), fmt(new S()), new T()(), fmt(new Nl()), fmt(new Str()), fmt(new Un()), fmt(new Arr())].join(" ")));
            function N() { this.t = new.target === N; this.u = typeof new.target; }
            out.push(rep(() => fmt(new N())));
            function Ar() { this.n = arguments.length; this.s = Array.prototype.join.call(arguments, "+"); }
            out.push(rep(k => fmt(new Ar(1, 2, 3, 4, 5, 6, 7, 8, 9, k)) + fmt(new Ar()) + fmt(new Ar("x"))));
            function Few(a, b, c) { this.v = [a, b, c].map(String).join(","); }
            out.push(rep(() => fmt(new Few(1))));
            function U() { this.k = this instanceof U; this.self = this.constructor === U; }
            out.push(rep(() => fmt(new U())));
            function V() { this.v = 1; this.get = () => this.v; }
            out.push(rep(k => { const v = new V(); v.v = k; return v.get(); }));
            function Big() { for (let i = 0; i < 12; i++) this["p" + i] = i; this.last = "L"; }
            out.push(rep(() => fmt(new Big())));
            function Tree(d) { this.l = d > 0 ? new Tree(d - 1) : null; this.r = d > 0 ? new Tree(d - 1) : null; }
            function count(t) { return t === null ? 0 : 1 + count(t.l) + count(t.r); }
            out.push(rep(() => count(new Tree(8))));
            function TF() { try { this.a = 1; return 3; } finally { this.b = 2; } }
            out.push(rep(() => fmt(new TF())));
            function Thrower(x) { this.a = 1; if (x > 2) throw new Error("boom" + x); this.b = 2; }
            out.push(rep(k => { try { return fmt(new Thrower(k % 5)); } catch (e) { return e.message; } }));
            const plain = {}; P.call(plain, 3, 4);
            out.push(fmt(plain));

            // F.prototype changes: a new object, a primitive (Object.prototype is used), a function.
            function Q() { this.q = 1; }
            const qp1 = Q.prototype;
            out.push(rep(() => Object.getPrototypeOf(new Q()) === qp1));
            Q.prototype = { tag: "second" };
            out.push(rep(() => new Q().tag));
            Q.prototype = 42;
            out.push(rep(() => Object.getPrototypeOf(new Q()) === Object.prototype));
            Q.prototype = function protoFn() {};
            out.push(rep(() => typeof Object.getPrototypeOf(new Q()) + Object.getPrototypeOf(new Q()).name));
            function Self() { Self.prototype = { gen: (Self.prototype.gen || 0) + 1 }; this.g = 1; }
            out.push(rep(() => new Self().gen));

            // Classes: fields, private fields, implicit constructors, derived classes, accessors.
            class A { x = 1; #p = 2; constructor(v) { this.y = v; } getP() { return this.#p; } }
            class B { z = 3; }
            class C2 extends A { constructor() { super(5); this.w = 1; } }
            class D extends B { }
            class E { constructor() { return { e: 1 }; } }
            out.push(rep(k => fmt(new A(k)) + new A(k).getP() + fmt(new B()) + fmt(new C2()) + new C2().getP() + fmt(new D()) + fmt(new E()) + (new C2() instanceof A)));
            try { A(); } catch (e) { out.push(e instanceof TypeError); }

            // Values that are not constructors, and native / bound constructors.
            for (const f of [() => 1, ({ m() {} }).m, function* g() {}, async function af() {}, 5, "s", undefined, Math.max]) {
                try { new f(); out.push("constructed"); } catch (e) { out.push(e instanceof TypeError); }
            }
            out.push(rep(() => fmt(new (P.bind(null, 1))(2))));
            out.push(rep(() => new Array(3).length + "|" + new Map([[1, 2]]).get(1) + "|" + new Date(0).getTime() + "|" + fmt(new Object()) + "|" + new String("ab").length));
            out.push(rep(k => { const arr = []; for (let i = 0; i < 200; i++) arr.push(new P(i, k)); return arr.reduce((s, p) => s + p.sum(), 0); }));

            // Object literals: every value kind, computed values in between, order, and layout.
            let sideLog = "";
            function side(v) { sideLog += v; return v; }
            const objV = { k: 1 };
            function fnV() { return 1; }
            function lit(x) { return { a: 1, b: x, c: null, d: undefined, e: true, f: false, g: "str", h: 2.5, i: -0, j: 1e10, k: objV, l: fnV, m: -7, n: 32767, o: -32768 }; }
            out.push(rep(k => fmt(lit(k))));
            out.push(rep(k => { sideLog = ""; const o = { a: side(1), b: 2, c: side(3), d: "d", e: side(k) }; return fmt(o) + sideLog; }));
            out.push(rep(() => Object.keys({ z: 1, y: 2, x: 3, 1: "one", 0: "zero", w: 4 }).join("")));
            out.push(rep(k => fmt({ a: { b: { c: k } }, d: [1, { e: 2 }].length })));
            out.push(rep(() => fmt({ a: 1, a: 2, b: 3, a: 4 })));
            const key = "dyn";
            out.push(rep(() => fmt({ [key]: 1, b: 2, ["c" + 1]: 3 })));
            const src = { s1: 1, s2: 2 };
            out.push(rep(() => fmt({ ...src, a: 1, s1: "over" })));
            out.push(rep(() => { const o = { get g() { return 9; }, a: 2, set s(v) { this.a = v; } }; o.s = 5; return o.g + "|" + o.a; }));
            out.push(rep(() => { const o = { __proto__: P.prototype, x: 1, y: 2 }; return o.sum() + "|" + fmt(o); }));
            out.push(rep(k => fmt({ p0: 0, p1: 1, p2: 2, p3: 3, p4: 4, p5: 5, p6: 6, p7: 7, p8: 8, p9: 9, p10: 10, p11: 11, p12: 12, p13: 13, p14: 14, p15: k, p16: "x", p17: null, p18: true, p19: 19 })));

            // Runs of `o.x = ...` stores: polymorphic objects, frozen / sealed / non-extensible objects,
            // setters and read-only properties on the prototype chain, arrays, functions.
            function setAll(o, v) { o.a = v; o.b = 1; o.c = "c"; o.d = null; return o; }
            out.push(rep(k => [fmt(setAll({}, k)), fmt(setAll({ a: 0, b: 0, c: 0, d: 0 }, k)), fmt(setAll({ z: 1 }, k)), fmt(setAll({ d: 1, c: 2, b: 3, a: 4 }, k))].join(" ")));
            out.push(rep(k => fmt(setAll(Object.freeze({ a: 1, b: 2 }), k))));
            out.push(rep(k => fmt(setAll(Object.seal({ a: 1, b: 2 }), k))));
            out.push(rep(k => fmt(setAll(Object.preventExtensions({ a: 1, c: 2 }), k))));
            function strictSetAll(o, v) { "use strict"; o.a = v; o.b = 1; return o; }
            out.push(rep(k => { try { strictSetAll(Object.freeze({ a: 1 }), k); return "no"; } catch (e) { return e instanceof TypeError; } }));
            let setterLog = "";
            const withSetter = { set b(v) { setterLog += "b" + v; } };
            out.push(rep(k => { setterLog = ""; const o = Object.create(withSetter); setAll(o, k); return fmt(o) + setterLog; }));
            const readOnlyProto = Object.defineProperty({}, "c", { value: "ro", writable: false });
            out.push(rep(k => { const o = Object.create(readOnlyProto); setAll(o, k); return fmt(o) + o.c; }));
            const ownRo = (k) => { const o = { a: 0 }; Object.defineProperty(o, "b", { value: "fixed", writable: false, enumerable: true }); setAll(o, k); return fmt(o); };
            out.push(rep(ownRo));
            out.push(rep(k => { const a = [1, 2]; setAll(a, k); return a.a + "|" + a.b + "|" + a.length; }));
            out.push(rep(k => { const f = function () {}; setAll(f, k); return f.a + "|" + f.c; }));
            out.push(rep(k => { const o = { a: 1, b: 2, c: 3, d: 4 }; delete o.b; setAll(o, k); return fmt(o); }));
            // Long-lived object (promoted under GC stress) that gets fresh nursery objects stored into it.
            const holder = { a: null, b: null, c: null, d: null };
            for (let i = 0; i < 2000; i++) { const t = { v: i }; holder.a = t; holder.b = "s" + (i % 10); holder.c = [i]; holder.d = { w: t }; }
            out.push(holder.a.v + "|" + holder.b + "|" + holder.c[0] + "|" + holder.d.w.v);

            // Loose equality (==, !=) across value types, and in conditions (fused compare + jump).
            const eqVals = [undefined, null, 0, -0, 1, NaN, "", "0", "1", "a", "ab", true, false, objV, fnV, [], [0], { valueOf() { return 1; } }, Symbol.iterator, 10n];
            out.push(rep(() => { let bits = ""; for (const x of eqVals) for (const y of eqVals) { bits += (x == y ? "1" : "0") + (x != y ? "" : "="); if (x == y) bits += "j"; if (x != y) bits += "k"; } return bits.length + ":" + bits.slice(0, 120) + bits.slice(-80); }));
            let eqCalls = 0;
            const eqObj = { valueOf() { eqCalls++; return 7; } };
            out.push(rep(() => [eqObj == 7, eqObj != 7, 7 == eqObj, eqObj == null, null == eqObj, eqObj == eqObj, "7" == eqObj].join("")) + eqCalls);

            // instanceof: plain functions, classes, derived classes, Symbol.hasInstance, bound functions,
            // changed prototypes, null-prototype objects, arrays, functions, proxies, and primitives.
            function IF() {}
            class IC {}
            class ID extends IC {}
            class IH { static [Symbol.hasInstance](v) { return v === 1; } }
            const IB = IF.bind(null);
            const ifObj = new IF(), icObj = new IC(), idObj = new ID(), nullProto = Object.create(null), deepObj = Object.create(Object.create(Object.create(icObj)));
            const proxyObj = new Proxy(icObj, {}), proxyProtoObj = Object.create(new Proxy(IC.prototype, {}));
            out.push(rep(() => [ifObj instanceof IF, icObj instanceof IC, idObj instanceof IC, idObj instanceof ID, icObj instanceof ID, 1 instanceof IH, 2 instanceof IH, ifObj instanceof IB, nullProto instanceof IF, deepObj instanceof IC, [] instanceof Array, [] instanceof Object, IF instanceof Function, IF instanceof Object, "s" instanceof String, 5 instanceof Number, null instanceof IF, undefined instanceof IC, proxyObj instanceof IC, proxyProtoObj instanceof IC, (() => 1) instanceof Function, new Map() instanceof Map, ifObj instanceof Object].map(b => b ? 1 : 0).join("")));
            out.push(rep(() => { const r = []; for (const f of [1, {}, () => 1, Math.max]) { try { r.push(ifObj instanceof f); } catch (e) { r.push(e.constructor.name); } } return r.join("/"); }));
            function IP() {}
            const ipOld = new IP();
            out.push(rep(() => ipOld instanceof IP));
            IP.prototype = {};
            out.push(rep(() => (ipOld instanceof IP) + "|" + (new IP() instanceof IP)));
            IP.prototype = 3;
            out.push(rep(() => { try { return ipOld instanceof IP; } catch (e) { return e.constructor.name; } }));

            // a[a.length] = v appends: holes, frozen and non-extensible arrays, typed arrays, and index setters.
            out.push(rep(k => { const a = []; for (let j = 0; j < 20; j++) a[j] = j * k; return a.length + "|" + a[19] + "|" + a.join("").length; }));
            out.push(rep(() => { const a = [1.5]; a[1] = 2.5; a[2] = "s"; a[3] = { x: 1 }; return a.length + "|" + a[2] + "|" + a[3].x; }));
            out.push(rep(() => { const a = [1, , 3]; a[3] = 4; a[5] = 6; return a.length + "|" + (1 in a) + "|" + (4 in a); }));
            out.push(rep(() => { const a = Object.freeze([1, 2]); a[2] = 3; return a.length; }));
            out.push(rep(() => { const a = Object.preventExtensions([1, 2]); a[2] = 3; return a.length + "|" + a[2]; }));
            out.push(rep(() => { "use strict"; const a = Object.preventExtensions([1]); try { a[1] = 2; return "no"; } catch (e) { return e.constructor.name; } }));
            out.push(rep(() => { const t = new Uint8Array(2); t[2] = 5; return t.length + "|" + t[2]; }));
            out.push(rep(() => { const a = [1]; a.extra = 1; a[1] = 2; return a.length + "|" + a.extra; }));
            let idxSetterLog = "";
            Object.defineProperty(Array.prototype, "3", { set(v) { idxSetterLog += "s" + v; }, configurable: true });
            out.push(rep(() => { idxSetterLog = ""; const a = [0, 1, 2]; a[3] = 9; return a.length + "|" + idxSetterLog; }));
            delete Array.prototype[3];
            out.push(rep(() => { const a = [0, 1, 2]; a[3] = 9; return a.length + "|" + a[3]; }));
            out.join(",");
            """#
        let expected = "{x:29;y:2;z:0}|31|true|true,{b:2} {a:1} 7 {a:1} {a:1} {a:1} {0:1;1:2},{t:true;u:function},{n:10;s:1+2+3+4+5+6+7+8+9+29}{n:0;s:}{n:1;s:x},{v:1,undefined,undefined},{k:true;self:true},29,{p0:0;p1:1;p2:2;p3:3;p4:4;p5:5;p6:6;p7:7;p8:8;p9:9;p10:10;p11:11;last:L},511,{a:1;b:2},boom4,{x:3;y:4;z:0},true,second,true,functionprotoFn,29,{x:1;y:29}2{z:3}{x:1;y:5;w:1}2{z:3}{e:1}true,true,true,true,true,true,true,true,true,true,{x:1;y:2;z:0},3|2|0|{}|2,25700,{a:1;b:29;c:null;d:undefined;e:true;f:false;g:str;h:2.5;i:-0;j:10000000000;k:{k:1};l:fn;m:-7;n:32767;o:-32768},{a:1;b:2;c:3;d:d;e:29}1329,01zyxw,{a:{b:{c:29}};d:2},{a:4;b:3},{dyn:1;b:2;c1:3},{s1:over;s2:2;a:1},9|5,3|{x:1;y:2},{p0:0;p1:1;p2:2;p3:3;p4:4;p5:5;p6:6;p7:7;p8:8;p9:9;p10:10;p11:11;p12:12;p13:13;p14:14;p15:29;p16:x;p17:null;p18:true;p19:19},{a:29;b:1;c:c;d:null} {a:29;b:1;c:c;d:null} {z:1;a:29;b:1;c:c;d:null} {d:null;c:c;b:1;a:29},{a:1;b:2},{a:29;b:1},{a:29;c:c},true,{a:29;c:c;d:null}b1,{a:29;b:1;d:null}ro,{a:29;b:fixed;c:c;d:null},29|1|2,29|c,{a:29;c:c;d:null;b:1},1999|s9|1999|1999,867:1=j1=j0k0k0k0k0k0k0k0k0k0k0k0k0k0k0k0k0k0k1=j1=j0k0k0k0k0k0k0k0k0k0k0k0k0k0k0k0k0k0k0k0k1=j1=j0k0k1=j1=j0k0k0k0k1=j0k0k10k0k0k0k0k0k0k0k0k0k0k0k0k0k0k0k0k1=j0k0k0k0k0k0k0k0k0k0k0k0k0k0k0k0k0k0k0k0k1=j,truefalsetruefalsefalsetruetrue120,11110101011111000010111,TypeError/TypeError/TypeError/TypeError,true,false|true,TypeError,20|551|55,4|s|1,6|false|false,2,2|undefined,TypeError,2|undefined,2|1,3|s9,4|9"

        // 1. Interpreter
        let interpVm = JSVM()
        let interpVal = try interpVm.evaluate(script)
        #expect(interpVm.readString(interpVal) == expected)

        // 2. Full C11 AOT + UBSan
        let aotVm = JSVM()
        let (aotVal, aotLib) = try aotVm.evaluateAOT(script, moduleName: "interp_construct_store_ubsan", ubsan: true)
        _ = aotLib
        #expect(aotVm.readString(aotVal) == expected)

        // 3. Interpreter under GC stress
        let stressVm = JSVM(nurseryBytes: 32_768, oldSemiSpaceBytes: 1_048_576)
        stressVm.heap.gcStress = true
        let stressVal = try stressVm.evaluate(script)
        #expect(stressVm.readString(stressVal) == expected)
        #expect(stressVm.heap.minorGCs > 10)

        // 4. Interpreter with a fuel limit
        let fuelVm = JSVM()
        fuelVm.setFuelBudget(50_000_000)
        let fuelVal = try fuelVm.evaluate(script)
        #expect(fuelVm.readString(fuelVal) == expected)

        // 5. C11 AOT under GC stress
        let aotStressVm = JSVM(nurseryBytes: 32_768, oldSemiSpaceBytes: 1_048_576)
        aotStressVm.heap.gcStress = true
        let (aotStressVal, aotStressLib) = try aotStressVm.evaluateAOT(script, moduleName: "interp_construct_store_stress")
        _ = aotStressLib
        #expect(aotStressVm.readString(aotStressVal) == expected)
    }

    /// Runs `script` in the interpreter, in AOT (`-O3` + UBSan), in the interpreter under GC stress, in the
    /// interpreter with a fuel limit, and in AOT (`-O3` + UBSan) under GC stress, and checks every result against
    /// `expected` (the Node output). Compiles bytecode and the immutable AOT dylib once per test.
    private func expectInterpreterScriptMatches(_ script: String, expected: String, moduleName: String) throws {
        let bytecode = try JSCompiler.compile(script, moduleName: moduleName)

        let interpVm = JSVM()
        let interpLoaded = try interpVm.loadModule(bytecode, sourceURL: moduleName)
        #expect(interpVm.readString(try interpVm.run(interpLoaded)) == expected)

        let aotLib = try ClangAOTDriver.compileAndLoad(bytecode, ubsan: true)
        defer { withExtendedLifetime(aotLib) {} }

        let aotVm = JSVM()
        let aotLoaded = try aotVm.loadModule(bytecode, sourceURL: moduleName)
        try aotVm.registerAOTModule(aotLib.modulePointer, for: aotLoaded)
        #expect(aotVm.readString(try aotVm.run(aotLoaded)) == expected)

        let stressVm = JSVM(nurseryBytes: 32_768, oldSemiSpaceBytes: 1_048_576)
        stressVm.heap.gcStress = true
        let stressLoaded = try stressVm.loadModule(bytecode, sourceURL: moduleName)
        #expect(stressVm.readString(try stressVm.run(stressLoaded)) == expected)
        #expect(stressVm.heap.minorGCs > 10)

        let fuelVm = JSVM()
        fuelVm.setFuelBudget(50_000_000)
        let fuelLoaded = try fuelVm.loadModule(bytecode, sourceURL: moduleName)
        #expect(fuelVm.readString(try fuelVm.run(fuelLoaded)) == expected)

        let aotStressVm = JSVM(nurseryBytes: 32_768, oldSemiSpaceBytes: 1_048_576)
        aotStressVm.heap.gcStress = true
        let aotStressLoaded = try aotStressVm.loadModule(bytecode, sourceURL: moduleName)
        try aotStressVm.registerAOTModule(aotLib.modulePointer, for: aotStressLoaded)
        #expect(aotStressVm.readString(try aotStressVm.run(aotStressLoaded)) == expected)
    }

    @Test("Interpreter arguments objects (mapped, unmapped, templates, callee, length) match AOT, Node, and GC stress")
    func interpreterArgumentsObjectsMatchNode() throws {
        let script = #"""
            var out = [];
            function log(x) { out.push(String(x)); }
            // basic reads
            function a0() { return arguments.length + ":" + arguments[0] + ":" + arguments[1] + ":" + arguments[-1] + ":" + arguments[0.5] + ":" + arguments[2]; }
            log(a0()); log(a0(1)); log(a0(1, "x")); log(a0(1.5, -0)); log(a0(NaN, 2 ** 40, 3));
            function sstrict() { "use strict"; return arguments.length + ":" + arguments[0] + ":" + arguments[1]; }
            log(sstrict()); log(sstrict("a")); log(sstrict(null, undefined, true));
            // many args
            function many() { var s = 0; for (var i = 0; i < arguments.length; i++) s += arguments[i]; return arguments.length + ":" + s; }
            log(many(1,2,3,4,5,6,7,8,9,10,11,12,13,14,15)); log(many(1,2,3,4,5,6,7,8,9,10,11,12,13,14,15,16)); log(many(1,2,3,4,5,6,7,8,9,10,11,12,13,14,15,16,17,18,19,20));
            var big = []; for (var i = 0; i < 300; i++) big.push(i);
            log(many.apply(null, big)); log(many.apply(null, big.slice(0, 255))); log(many.apply(null, big.slice(0, 256)));
            // callee
            function sc() { return arguments.callee === sc; } log(sc(1));
            function stc() { "use strict"; try { return arguments.callee; } catch (e) { return e.constructor.name; } } log(stc(1));
            function stcd() { "use strict"; var d = Object.getOwnPropertyDescriptor(arguments, "callee"); return [d.get === d.set, typeof d.get, d.enumerable, d.configurable, "value" in d].join(); } log(stcd()); log(stcd(1, 2));
            function stcset() { "use strict"; try { arguments.callee = 1; return "no"; } catch (e) { return e.constructor.name; } } log(stcset());
            function dflt(a, b = 2) { try { return typeof Object.getOwnPropertyDescriptor(arguments, "callee").get; } catch (e) { return e.constructor.name; } } log(dflt(1));
            // descriptors and keys
            function desc() { var r = []; ["0", "length", "callee"].forEach(function (k) { var d = Object.getOwnPropertyDescriptor(arguments, k); r.push(k + "=" + (d ? [d.writable, d.enumerable, d.configurable].join("/") : "none")); }); var it = Object.getOwnPropertyDescriptor(arguments, Symbol.iterator); r.push("it=" + [it.writable, it.enumerable, it.configurable, it.value === Array.prototype.values].join("/")); return r.join(" "); }
            log(desc(1)); log(desc());
            function keys() { return Object.keys(arguments).join() + "|" + Object.getOwnPropertyNames(arguments).join() + "|" + JSON.stringify(arguments) + "|" + Object.prototype.toString.call(arguments); }
            log(keys()); log(keys("a", 2));
            function spread() { return [...arguments].join("-") + "|" + Array.prototype.slice.call(arguments, 1).join("-") + "|" + Array.from(arguments).length; }
            log(spread(1, 2, 3)); log(spread());
            function forof() { var r = []; for (var v of arguments) r.push(v); return r.join(); } log(forof("x", "y"));
            // writes, deletes, redefinitions
            function w1() { arguments[0] = 9; arguments.length = 5; return arguments[0] + ":" + arguments.length + ":" + arguments[1]; } log(w1(1, 2));
            function w2() { "use strict"; arguments[1] = "z"; return arguments[1] + ":" + arguments.length; } log(w2(1, 2)); log(w2(1));
            function d1() { delete arguments[0]; return arguments[0] + ":" + arguments.length + ":" + (0 in arguments); } log(d1(1, 2));
            function d2() { delete arguments.length; return arguments.length + ":" + arguments[0]; } log(d2(1, 2));
            function g1() { Object.defineProperty(arguments, "0", { get: function () { return "got"; } }); return arguments[0] + ":" + arguments.length; } log(g1(1));
            function g2() { Object.defineProperty(arguments, "length", { get: function () { return 42; } }); return arguments.length + ":" + arguments[0]; } log(g2(7));
            function fz() { "use strict"; Object.freeze(arguments); try { arguments[0] = 2; } catch (e) { return arguments[0] + ":" + e.constructor.name + ":" + Object.isFrozen(arguments); } return "nothrow"; } log(fz(1));
            function ext() { arguments.foo = 1; arguments[5] = 3; return arguments.length + ":" + arguments[5] + ":" + arguments.foo + ":" + Object.keys(arguments).join(); } log(ext(1));
            function lenStr() { arguments.length = "s"; return arguments.length; } log(lenStr(1));
            // mapped
            function m1(a) { arguments[0] = 5; return a; } log(m1(1)); log(m1());
            function m2(a, b) { a = 7; b = 8; return arguments[0] + ":" + arguments[1] + ":" + arguments.length; } log(m2(1, 2)); log(m2(1));
            function m3(a) { "use strict"; a = 7; return arguments[0]; } log(m3(1));
            function m4(a, a2) { delete arguments[0]; a = 3; return arguments[0] + ":" + a; } log(m4(1, 2));
            function m5(a, b, c) { arguments[2] = "z"; return [a, b, c, arguments.length].join(); } log(m5(1, 2)); log(m5(1, 2, 3));
            function m6(a, a) { a = 9; return [arguments[0], arguments[1]].join(); } log(m6(1, 2)); log(m6(1));
            function m7(a, b) { var f = function () { return a + b; }; arguments[0] = 10; return f(); } log(m7(1, 2));
            function m8(a, b) { arguments[1] = "B"; return b + arguments.length + arguments[19]; } log(m8.apply(null, big.slice(0, 20))); log(m8.apply(null, big.slice(0, 15)));
            function m9(a, b, c) { var r = arguments; return function () { r[0] = "x"; c = "y"; return a + ":" + r[2] + ":" + r.length; }; }
            var mk = []; for (var i = 0; i < 300; i++) { mk.push(m9(i, i + 1, i + 2)); var junk2 = [i, { j: i }]; }
            var mok = true; for (var i = 0; i < 300; i++) { var res = mk[i](); if (res !== "x:y:3") { mok = false; log("mbad " + i + " " + res); break; } } log("mapped keep " + mok);
            function m10(a, b) { return Object.keys(arguments).join() + "|" + JSON.stringify(arguments) + "|" + Object.getOwnPropertyNames(arguments).join(); } log(m10(1, 2)); log(m10(1)); log(m10());
            function m11(a) { Object.defineProperty(arguments, "0", { value: 5, writable: false }); a = 6; return arguments[0] + ":" + a; } log(m11(1));
            // iterator intrinsic vs a changed Array.prototype[Symbol.iterator]
            var origIt = Array.prototype[Symbol.iterator];
            Array.prototype[Symbol.iterator] = function () { return [][Symbol.iterator].call(["patched"]); };
            function itc() { return (arguments[Symbol.iterator] === Array.prototype.values) + ":" + (arguments[Symbol.iterator] === origIt); } log(itc(1)); log(itc());
            Array.prototype[Symbol.iterator] = origIt;
            // identity, survival across GC
            var keep = [];
            function save() { keep.push(arguments); return arguments; }
            for (var i = 0; i < 5000; i++) { save(i, "s" + i, { v: i }, i * 0.5); var junk = { a: [i, i + 1], b: "x" + i }; }
            var ok = true; for (var i = 0; i < 5000; i++) { var a = keep[i]; if (a.length !== 4 || a[0] !== i || a[1] !== "s" + i || a[2].v !== i || a[3] !== i * 0.5) { ok = false; log("bad " + i); break; } }
            log("keep " + ok + " " + (keep[0] !== keep[1]));
            // arrow and nested
            function outer() { var f = () => arguments[0] + arguments.length; return f(9); } log(outer(1, 2));
            function nest() { function inner() { return arguments.length; } return inner(1, 2, 3) + ":" + arguments.length; } log(nest());
            // babel default param pattern
            function bab() { "use strict"; var a = arguments.length > 0 && arguments[0] !== undefined ? arguments[0] : 1; var b = arguments.length > 1 && arguments[1] !== undefined ? arguments[1] : 2; return a + b; }
            log(bab()); log(bab(5)); log(bab(5, undefined)); log(bab(undefined, 10));
            // a getter receiver through the shared callee accessor in a loop
            function cl() { "use strict"; var r = 0; for (var i = 0; i < 3; i++) { try { arguments.callee; } catch (e) { r++; } } return r; } log(cl()); log(cl(1, 2));
            out.join(",");
            """#
        let expected = "0:undefined:undefined:undefined:undefined:undefined,1:1:undefined:undefined:undefined:undefined,2:1:x:undefined:undefined:undefined,2:1.5:0:undefined:undefined:undefined,3:NaN:1099511627776:undefined:undefined:3,0:undefined:undefined,1:a:undefined,3:null:undefined,15:120,16:136,20:210,300:44850,255:32385,256:32640,true,TypeError,true,function,false,false,false,true,function,false,false,false,TypeError,function,0=true/true/true length=true/false/true callee=true/false/true it=true/false/true/true,0=true/true/true length=true/false/true callee=true/false/true it=true/false/true/true,|length,callee|{}|[object Arguments],0,1|0,1,length,callee|{\"0\":\"a\",\"1\":2}|[object Arguments],1-2-3|2-3|3,||0,x,y,9:5:2,z:2,z:1,undefined:2:false,undefined:1,got:1,42:7,1:TypeError:true,1:3:1:0,5,foo,s,5,undefined,7:8:2,7:undefined:1,1,undefined:3,1,2,,2,1,2,z,3,1,9,1,,12,B2019,B15undefined,mapped keep true,0,1|{\"0\":1,\"1\":2}|0,1,length,callee,0|{\"0\":1}|0,length,callee,|{}|length,callee,5:6,true:true,true:true,keep true true,3,3:0,3,7,7,11,3,3"
        try expectInterpreterScriptMatches(script, expected: expected, moduleName: "interp_args")
    }

    @Test("Interpreter for-in key cache matches AOT, Node, and GC stress")
    func interpreterForInMatchesNode() throws {
        let script = #"""
            var out = [];
            function log(x) { out.push(String(x)); }
            function keys(o) { var r = []; for (var k in o) r.push(k); return r.join("."); }
            function keysLet(o) { var r = []; for (const k in o) { r.push(k + "=" + o[k]); } return r.join("."); }
            var o1 = { a: 1, b: 2, c: 3 };
            for (var i = 0; i < 3; i++) log(keys(o1));
            log(keysLet(o1));
            o1.d = 4; log(keys(o1));
            delete o1.a; log(keys(o1));
            var o2 = { b: 1, a: 2, 2: "x", 1: "y" }; log(keys(o2)); log(keys(o2));
            // same shape, different protos
            var P = { inherited: 1 }; var o3 = Object.create(P); o3.a = 1; var o4 = { a: 2 };
            log(keys(o3)); log(keys(o4)); log(keys(o3)); log(keys(o4));
            // proto gets an enumerable key later
            var Q = {}; var o5 = Object.create(Q); o5.x = 1; log(keys(o5)); Q.late = 2; log(keys(o5)); delete Q.late; log(keys(o5));
            // Object.prototype pollution
            var o6 = { z: 1 }; log(keys(o6)); Object.prototype.polluted = 1; log(keys(o6)); log(keys({ z: 2 })); delete Object.prototype.polluted; log(keys(o6));
            // non-enumerable own and shadowing
            var o7 = { a: 1 }; Object.defineProperty(o7, "hidden", { value: 1, enumerable: false }); log(keys(o7));
            var R = { s: 1 }; var o8 = Object.create(R); Object.defineProperty(o8, "s", { value: 2, enumerable: false }); log(keys(o8)); log(keys(o8));
            // class instances
            class A { constructor() { this.p = 1; this.q = 2; } m() {} }
            class B extends A { constructor() { super(); this.r = 3; } n() {} }
            log(keys(new A())); log(keys(new B())); log(keys(new A())); log(keys(new B()));
            A.prototype.en = 1; log(keys(new A())); log(keys(new B())); delete A.prototype.en; log(keys(new B()));
            // modifications during iteration
            var seen;
            var o10 = { a: 1, b: 2, c: 3 }; seen = []; for (var k in o10) { seen.push(k); } log(seen.join("."));
            // arrays, strings, arguments, null, primitives, functions, proxies
            log(keys([1, 2, 3])); var arr = [1, 2]; arr.extra = 1; log(keys(arr)); log(keys("hey")); log(keys(null)); log(keys(undefined)); log(keys(5));
            (function () { log(keys(arguments)); })(1, 2);
            function fnk() {} fnk.a = 1; log(keys(fnk));
            log(keys(new Proxy({ a: 1, b: 2 }, { ownKeys: function () { return ["b", "a"]; } })));
            // direct helper use cannot corrupt the cache
            var o11 = { u: 1, v: 2 }; log(keys(o11));
            try { var arr2 = __ch_for_in_keys(o11); arr2[0] = "bad"; arr2.push("evil"); } catch (e) {}
            log(keys(o11)); log(keys({ u: 3, v: 4 }));
            // getters, symbols, many keys, nested
            var o12 = { get g() { return 1; }, [Symbol("s")]: 1, n: 2 }; log(keys(o12));
            var big = {}; for (var i = 0; i < 40; i++) big["k" + i] = i; log(keys(big).length); var cnt = 0; for (var k in big) cnt += big[k]; log(cnt);
            var nest = { a: { x: 1, y: 2 }, b: { x: 3, y: 4 } }; var acc = []; for (var k1 in nest) for (var k2 in nest[k1]) acc.push(k1 + k2 + nest[k1][k2]); log(acc.join());
            // GC churn with cached keys
            var total = 0; for (var i = 0; i < 2000; i++) { var t = { a: i, b: "s" + i, c: [i] }; for (var k in t) total += k.length; } log(total);
            // frozen and sealed receivers
            var fz = Object.freeze({ f1: 1, f2: 2 }); log(keys(fz)); log(keys(fz));
            var dc = Object.create(null); dc.x = 1; dc.y = 2; log(keys(dc)); log(keys(dc));
            out.join(",");
            """#
        let expected = "a.b.c,a.b.c,a.b.c,a=1.b=2.c=3,a.b.c.d,b.c.d,1.2.b.a,1.2.b.a,a.inherited,a,a.inherited,a,x,x.late,x,z,z.polluted,z.polluted,z,a,,,p.q,p.q.r,p.q,p.q.r,p.q.en,p.q.r.en,p.q.r,a.b.c,0.1.2,0.1.extra,0.1.2,,,,0.1,a,b.a,u.v,u.v,u.v,g.n,149,780,ax1,ay2,bx3,by4,6000,f1.f2,f1.f2,x.y,x.y"
        try expectInterpreterScriptMatches(script, expected: expected, moduleName: "interp_forin")
    }

    @Test("Interpreter for-of array iterator fast paths match AOT, Node, and GC stress")
    func interpreterForOfMatchesNode() throws {
        let script = #"""
            var out = [];
            function log(x) { out.push(String(x)); }
            function sum(a) { var s = 0; for (const x of a) s += x; return s; }
            function list(a) { var r = []; for (const x of a) r.push(String(x)); return r.join("."); }
            log(sum([1, 2, 3])); log(sum([])); log(list([1.5, -0, NaN, 2 ** 31, "s", null, undefined, true, { a: 1 }]));
            log(list([1, , 3])); Array.prototype[1] = "P"; log(list([1, , 3])); delete Array.prototype[1];
            var grow = [1, 2]; var seen = []; for (const x of grow) { seen.push(x); if (grow.length < 5) grow.push(x * 10); } log(seen.join("."));
            var shrink = [1, 2, 3, 4]; seen = []; for (const x of shrink) { seen.push(x); shrink.length = 2; } log(seen.join("."));
            function brk(a) { var r = []; for (const x of a) { if (x === 3) break; if (x === 1) continue; r.push(x); } return r.join("."); } log(brk([1, 2, 3, 4]));
            function ret(a) { for (const x of a) { if (x > 1) return x; } return -1; } log(ret([1, 5, 9]));
            function thr(a) { try { for (const x of a) { if (x === 2) throw new Error("e" + x); } } catch (e) { return e.message; } } log(thr([1, 2, 3]));
            log(list([1, 2].keys())); log(list([7, 8].entries())); log(list([7, 8].values()));
            var it = [1, 2][Symbol.iterator](); var a1 = it.next(), a2 = it.next(), a3 = it.next(), a4 = it.next();
            log([a1.value, a1.done, a2.value, a2.done, a3.value, a3.done, a4.value, a4.done, Object.keys(a1).join("+")].join());
            var arr2 = [1]; var it2 = arr2[Symbol.iterator](); it2.next(); it2.next(); arr2.push(5); log(JSON.stringify(it2.next()));
            var it3 = [4, 5].keys(); log(JSON.stringify([it3.next(), it3.next(), it3.next()]));
            log(Object.prototype.toString.call([][Symbol.iterator]()) + Object.getPrototypeOf(Object.getPrototypeOf([][Symbol.iterator]())) === Object.getPrototypeOf(Object.getPrototypeOf((function* () {})())));
            log(list(new Uint8Array([3, 4]))); log(list("héllo")); log(list(new Map([[1, 2]]))); log(list(new Set([5, 6])));
            (function () { log(list(arguments)); })(9, 8);
            log(list((function* () { yield 1; yield 2; })()));
            class MyArr extends Array {} var ma = MyArr.from([1, 2, 3]); log(sum(ma));
            var own = [1, 2]; own[Symbol.iterator] = function* () { yield "own"; }; log(list(own));
            var saved = Array.prototype[Symbol.iterator];
            Array.prototype[Symbol.iterator] = function* () { yield "patched"; }; log(list([1, 2])); var [pd] = [1, 2]; log(pd); log([...[1, 2]].join()); log(Array.from([1, 2]).join("+")); log(new Set([1, 2]).size);
            Array.prototype[Symbol.iterator] = saved; log(list([1, 2]));
            var aip = Object.getPrototypeOf([][Symbol.iterator]()); var savedNext = aip.next;
            aip.next = function () { var r = savedNext.call(this); if (!r.done) r.value = "n" + r.value; return r; }; log(list([1, 2])); var [pn] = [3]; log(pn); log([...[4, 5]].join("+")); log(Array.from([6, 7]).join("+"));
            aip.next = savedNext; log(list([1, 2]));
            // destructuring and spread
            var [x, y] = [1, 2]; log(x + y); var [p, , q = 9, ...rest] = [1, 2, undefined, 4, 5]; log([p, q, rest.join("|")].join());
            var [d1 = "d"] = []; log(d1); var m1 = 1, m2 = 2; [m1, m2] = [m2, m1]; log(m1 + ":" + m2);
            log([...[1, 2, 3]].join()); log(Math.max(...[1, 7, 3])); log([..."ab"].join()); log([...new Set([1, 1, 2])].join());
            function dd([a, b] = [5, 6]) { return a * b; } log(dd()); log(dd([2, 3]));
            var [[n1, n2], [n3]] = [[1, 2], [3]]; log(n1 + n2 + n3);
            var dbl = [0.5, 1.25, -2.75, 3]; log(sum(dbl)); var [db1, db2] = dbl; log(db1 + db2);
            // GC churn
            var tot = 0; for (var i = 0; i < 3000; i++) { var arr = [i, "s" + i, { v: i }, i + 0.5]; for (const v of arr) { tot += typeof v === "object" ? v.v : (typeof v === "string" ? v.length : v); } } log(tot);
            var big = []; for (var i = 0; i < 1000; i++) big.push(i * 1.5); log(sum(big));
            var kept = []; for (var i = 0; i < 500; i++) { var itx = [i, i + 1][Symbol.iterator](); itx.next(); kept.push(itx); var junk = { j: [i] }; } var ks = 0; for (var i = 0; i < 500; i++) ks += kept[i].next().value; log(ks);
            out.join(",");
            """#
        let expected = "6,0,1.5.0.NaN.2147483648.s.null.undefined.true.[object Object],1.undefined.3,1.P.3,1.2.10.20.100,1.2,2,5,e2,0.1,0,7.1,8,7.8,1,false,2,false,,true,,true,value+done,{\"done\":true},[{\"value\":0,\"done\":false},{\"value\":1,\"done\":false},{\"done\":true}],false,3.4,h.é.l.l.o,1,2,5.6,9.8,1.2,6,own,patched,patched,patched,patched,1,1.2,n1.n2,n3,n4+n5,n6+n7,1.2,3,1,9,4|5,d,2:1,1,2,3,7,a,b,1,2,30,6,6,2,1.75,13510890,749250,125250"
        try expectInterpreterScriptMatches(script, expected: expected, moduleName: "interp_forof")
    }

    @Test("Interpreter array spread and iterator close fast paths match AOT, Node, and GC stress")
    func interpreterArraySpreadMatchesNode() throws {
        let script = #"""
            var out = [];
            function show(a) { var s = []; for (var i = 0; i < a.length; i++) { var v = a[i]; s.push(Object.is(v, -0) ? "-0" : String(v)); } return "[" + s.join("|") + "]"; }
            // plain spreads
            var a = [1, 2, 3], b = ["x", {k: 1}.k, null];
            out.push(show([...a]));
            out.push(show([0, ...a, 4, ...b, 5]));
            out.push(show([...[], ...a, ...[]]));
            var d = [1.5, -0, 2, NaN, 3.25, 1e300];
            out.push(show([...d]));
            out.push(show(["p", ...d, "q"]));
            var big = []; for (var i = 0; i < 1000; i++) big.push(i * 0.5);
            var bs = [...big, ...big];
            out.push(bs.length + ":" + bs[0] + ":" + bs[1999] + ":" + bs[1001]);
            function sum() { var s = 0; for (var i = 0; i < arguments.length; i++) s += arguments[i]; return s; }
            out.push(sum(...a, ...d.slice(0, 3)));
            out.push(Math.max(...big));
            // holes keep undefined
            var h = [1, , 3];
            out.push(show([...h]));
            // own props on source and target
            var p = [7, 8]; p.extra = 1;
            out.push(show([...p]));
            // repeated target growth in a loop
            var acc = [];
            for (var r = 0; r < 50; r++) acc = [...acc, r, ...a];
            out.push(acc.length + ":" + acc[acc.length - 1]);
            // patched Array.prototype[Symbol.iterator]
            var savedIter = Array.prototype[Symbol.iterator];
            Array.prototype[Symbol.iterator] = function* () { yield "patched"; };
            out.push(show([...a]));
            Array.prototype[Symbol.iterator] = savedIter;
            out.push(show([...a]));
            // patched %ArrayIteratorPrototype%.next
            var AIP = Object.getPrototypeOf([][Symbol.iterator]());
            var savedNext = AIP.next;
            AIP.next = function () { var r = savedNext.call(this); if (!r.done) r.value = r.value * 10; return r; };
            out.push(show([...a]));
            AIP.next = savedNext;
            out.push(show([...a]));
            // own @@iterator on the array
            var own = [1, 2]; own[Symbol.iterator] = function* () { yield 42; };
            out.push(show([...own]));
            // iterator close on for-of break and destructuring
            var closed = 0;
            for (var x of a) { if (x === 2) break; }
            var [f1, f2] = a;
            out.push(f1 + f2);
            AIP.return = function () { closed++; return {}; };
            for (var x2 of a) { if (x2 === 2) break; }
            var [g1] = a;
            out.push("closed:" + closed);
            delete AIP.return;
            for (var x3 of a) { if (x3 === 2) break; }
            out.push("closed2:" + closed);
            var IP = Object.getPrototypeOf(AIP);
            IP.return = function () { closed += 10; return {}; };
            for (var x4 of a) { if (x4 === 1) break; }
            out.push("closed3:" + closed);
            delete IP.return;
            Object.prototype.return = function () { closed += 100; return {}; };
            for (var x5 of a) { if (x5 === 1) break; }
            delete Object.prototype.return;
            out.push("closed4:" + closed);
            for (var x6 of a) { if (x6 === 1) break; }
            out.push("closed5:" + closed);
            // spread after frozen target is impossible from syntax; spread into args of frozen source
            var fz = Object.freeze([5, 6]);
            out.push(show([...fz]));
            // strings and objects keep identity
            var o1 = {}, o2 = {};
            var arr2 = [...[o1, o2]];
            out.push((arr2[0] === o1) + "," + (arr2[1] === o2));
            out.join(",");
            """#
        let expected = "[1|2|3],[0|1|2|3|4|x|1|null|5],[1|2|3],[1.5|-0|2|NaN|3.25|1e+300],[p|1.5|-0|2|NaN|3.25|1e+300|q],2000:0:499.5:0.5,9.5,499.5,[1|undefined|3],[7|8],200:3,[patched],[1|2|3],[10|20|30],[1|2|3],[42],3,closed:2,closed2:2,closed3:12,closed4:112,closed5:112,[5|6],true,true"
        try expectInterpreterScriptMatches(script, expected: expected, moduleName: "interp_spread")
    }

    @Test("Interpreter Function.prototype.apply / call and Reflect.apply fast paths match AOT, Node, and GC stress")
    func interpreterApplyCallMatchesNode() throws {
        let script = #"""
            var out = [];
            var G = this;
            function sum3(a, b, c) { return a + b + c; }
            function thisOf() { return this === G ? "global" : (this === undefined ? "undef" : typeof this); }
            function strictThis() { "use strict"; return this === undefined ? "undef" : (this === null ? "null" : typeof this); }
            function argsLen() { return arguments.length + ":" + Array.prototype.join.call(arguments, "|"); }
            function rest(a, ...r) { return a + "/" + r.length + "/" + r.join(";"); }
            function lazyArgs() { var x = 1, y = 2, z = x + y; var t = [x, y, z]; return arguments[0] + "," + arguments.length + "," + t.length; }
            function mapped(a) { arguments[0] = 9; return a; }
            function mapped2(a, b) { a = 5; return arguments[0] + arguments[1]; }
            out.push(sum3.apply(null, [1, 2, 3]));
            out.push(sum3.apply(null, [1.5, 2.25, -0]));
            out.push(sum3.apply(null, ["a", "b", "c"]));
            out.push(sum3.apply(null, [1]));
            out.push(sum3.apply(null));
            out.push(sum3.apply(null, null));
            out.push(thisOf.apply(undefined, []) + "," + thisOf.apply(5, []) + "," + thisOf.apply({}, []));
            out.push(strictThis.apply(undefined, []) + "," + strictThis.apply(null, []) + "," + strictThis.apply(5, []));
            out.push(argsLen.apply(null, [1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12]));
            out.push(rest.apply(null, [1, 2, 3, 4]));
            out.push(lazyArgs.apply(null, [7, 8, 9, 10, 11]));
            out.push(mapped.apply(null, [1]) + "," + mapped2.apply(null, [1, 2]));
            var big = []; for (var i = 0; i < 1000; i++) big.push(i);
            out.push(argsLen.apply(null, big).length);
            // holes go through the prototype
            Array.prototype[1] = "P";
            out.push(argsLen.apply(null, [1, , 3]));
            delete Array.prototype[1];
            out.push(argsLen.apply(null, [1, , 3]));
            // array-likes
            out.push(argsLen.apply(null, {length: 2, 0: "a", 1: "b"}));
            var withProp = [1, 2]; withProp.foo = 1;
            out.push(argsLen.apply(null, withProp));
            // arguments forwarding
            function fwd() { return argsLen.apply(this, arguments); }
            out.push(fwd(1, 2, 3) + "," + fwd() + "," + fwd("x"));
            function fwdStrict() { "use strict"; return argsLen.apply(this, arguments); }
            out.push(fwdStrict(4, 5));
            function fwdLen() { arguments.length = 1; return argsLen.apply(this, arguments); }
            out.push(fwdLen(4, 5, 6));
            function fwdMapped(a) { a = 42; return argsLen.apply(this, arguments); }
            out.push(fwdMapped(1, 2));
            // call
            out.push(sum3.call(null, 1, 2, 3) + "," + sum3.call(null) + "," + thisOf.call(7) + "," + strictThis.call(7));
            out.push(argsLen.call(null, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15, 16, 17, 18, 19, 20));
            // Reflect.apply
            out.push(Reflect.apply(sum3, null, [4, 5, 6]) + "," + Reflect.apply(Math.max, null, [4, 9, 6]));
            try { Reflect.apply(sum3, null); out.push("no throw"); } catch (e) { out.push(e instanceof TypeError); }
            // natives
            out.push(Math.max.apply(null, [1, 5, 3]) + "," + Math.min.apply(Math, [2.5, -1.5]) + "," + Math.max.apply(null, []));
            out.push(Math.floor.call(null, 2.7) + "," + "abc".charCodeAt.call("xyz", 1));
            out.push(Math.max(...big) + "," + Math.min(...[3, 1, 2]));
            // class constructors throw
            class K { constructor() { this.v = 1; } }
            try { K.apply(null, []); out.push("no throw"); } catch (e) { out.push(e instanceof TypeError); }
            try { K.call(null); out.push("no throw"); } catch (e) { out.push(e instanceof TypeError); }
            // generators, async, arrows, bound functions
            function* gen(a, b) { yield a; yield b; }
            var it = gen.apply(null, [1, 2]);
            out.push(it.next().value + "," + it.next().value);
            var arrow = (a, b) => [this === G, a + b];
            out.push(arrow.apply({}, [1, 2]).join("/"));
            var bound = sum3.bind(null, 100);
            out.push(bound.apply(null, [1, 2]) + "," + bound.call(null, 3, 4));
            // exceptions from the callee
            function thrower(m) { throw new Error(m); }
            try { thrower.apply(null, ["boom"]); } catch (e) { out.push(e.message); }
            try { thrower.call(null, "bang"); } catch (e) { out.push(e.message); }
            function outer() { try { return thrower.apply(null, ["inner"]); } catch (e) { return "caught:" + e.message; } }
            out.push(outer());
            // recursion through apply and call
            function fact(n) { return n <= 1 ? 1 : n * fact.apply(null, [n - 1]); }
            function fib(n) { return n < 2 ? n : fib.call(null, n - 1) + fib.call(null, n - 2); }
            out.push(fact(10) + "," + fib(15));
            // methods via apply keep `this`
            var obj = { k: 3, m: function (a) { return this.k * a; } };
            out.push(obj.m.apply(obj, [5]) + "," + obj.m.call({k: 4}, 5));
            // spread calls with allocation in the callee
            function mk(a, b, c) { var o = []; for (var j = 0; j < 50; j++) o.push({a: a, b: b, c: c, j: j}); return o[49].a + o[49].b + o[49].c + o[49].j; }
            var acc = 0;
            for (var r = 0; r < 200; r++) acc += mk(...[r, "x", r * 0.5]).length;
            out.push(acc);
            function keep() { return arguments; }
            var kept = keep.apply(null, [{q: 1}, "s", 2.5]);
            for (var r2 = 0; r2 < 300; r2++) [r2, {r2: r2}];
            out.push(kept[0].q + "," + kept[1] + "," + kept[2] + "," + kept.length);
            // apply with this patched apply not used: own property on a function
            function own() { return "own"; }
            own.apply = function () { return "patched"; };
            out.push(own.apply(null, []));
            out.join(",");
            """#
        let expected = "6,3.75,abc,NaN,NaN,NaN,global,object,object,undef,null,number,12:1|2|3|4|5|6|7|8|9|10|11|12,1/3/2;3;4,7,5,3,9,7,3894,3:1|P|3,3:1||3,2:a|b,2:1|2,3:1|2|3,0:,1:x,2:4|5,1:4,2:42|2,6,NaN,object,number,20:1|2|3|4|5|6|7|8|9|10|11|12|13|14|15|16|17|18|19|20,15,9,true,5,-1.5,-Infinity,2,121,999,1,true,true,1,2,true/3,103,107,boom,bang,caught:inner,3628800,610,15,20,1670,1,s,2.5,3,patched"
        try expectInterpreterScriptMatches(script, expected: expected, moduleName: "interp_apply")
    }

    @Test("Interpreter property caches on closures and native functions match AOT, Node, and GC stress")
    func interpreterFunctionPropertyCachesMatchNode() throws {
        let script = #"""
            var out = [];
            function f(a, b) { return a + b; }
            function g() { return this && this.k; }
            function* gen() { yield 1; }
            async function af() { return 1; }
            var arrow = (x) => x * 2;
            class A { static create(v) { return new A(v); } constructor(v) { this.v = v; } static get sg() { return "sg"; } }
            A.field = 7;
            class B extends A { static extra() { return "extra"; } }
            function read(o, n) { var s = []; for (var i = 0; i < n; i++) s.push(typeof o.call + "|" + typeof o.apply + "|" + typeof o.bind); return s[n - 1]; }
            function callIt(fn) { var s = 0; for (var i = 0; i < 20; i++) s += fn.call(null, i, 1); return s; }
            out.push(callIt(f));
            out.push(read(f, 5) + "," + read(gen, 5) + "," + read(af, 5) + "," + read(arrow, 5) + "," + read(A, 5));
            out.push(callIt(arrow));
            // static methods and fields
            function st(K) { var r = []; for (var i = 0; i < 10; i++) r.push(K.create(i).v); return r.join(""); }
            out.push(st(A) + "," + st(B));
            function fld(K) { var s = 0; for (var i = 0; i < 10; i++) s += K.field; return s; }
            out.push(fld(A) + "," + fld(B));
            function sgx(K) { var s = ""; for (var i = 0; i < 3; i++) s += K.sg; return s; }
            out.push(sgx(A) + "," + sgx(B));
            function ex(K) { var s = ""; for (var i = 0; i < 3; i++) s += (K.extra ? K.extra() : "none"); return s; }
            out.push(ex(B) + "," + ex(A));
            // own properties on plain functions shadow Function.prototype
            function h() { return "h"; }
            out.push(callIt(f));
            h.call = function () { return "own call"; };
            function callH(fn) { var r = []; for (var i = 0; i < 3; i++) r.push(fn.call(null)); return r.join("/"); }
            out.push(callH(h) + "," + callH(g));
            // Function.prototype changes
            var savedCall = Function.prototype.call;
            Function.prototype.call = function () { return "patched"; };
            out.push(callH(g));
            Function.prototype.call = savedCall;
            out.push(callH(g) === "undefined/undefined/undefined" || callH(g));
            Function.prototype.extraM = function () { return "xm"; };
            function xm(fn) { var r = ""; for (var i = 0; i < 3; i++) r += fn.extraM(); return r; }
            out.push(xm(f) + "," + xm(A));
            delete Function.prototype.extraM;
            try { xm(f); out.push("no throw"); } catch (e) { out.push(e instanceof TypeError); }
            Object.defineProperty(Function.prototype, "extraG", { get: function () { return "getter:" + typeof this; }, configurable: true });
            function xg(fn) { var r = ""; for (var i = 0; i < 2; i++) r += fn.extraG; return r; }
            out.push(xg(f));
            delete Function.prototype.extraG;
            out.push(xg(f));
            // static method replaced and deleted
            function cr(K) { try { return K.create(1).v; } catch (e) { return "err"; } }
            for (var i = 0; i < 5; i++) cr(A);
            A.create = function (v) { return { v: "re" + v }; };
            out.push(cr(A));
            delete A.create;
            out.push(cr(A));
            // static getter turns into data and back
            Object.defineProperty(A, "field", { get: function () { return 100; }, configurable: true });
            out.push(fld(A));
            // Object.prototype methods on functions
            function hop(fn) { var r = ""; for (var i = 0; i < 2; i++) r += fn.hasOwnProperty("prototype"); return r; }
            out.push(hop(f) + "," + hop(arrow));
            // name/length/prototype stay right at shared sites
            function meta(fn) { return fn.name + ":" + fn.length + ":" + typeof fn.prototype; }
            out.push([f, g, arrow, A, B, gen, af].map(meta).join(";"));
            f.myProp = 3;
            function mp(fn) { var s = 0; for (var i = 0; i < 4; i++) s += fn.myProp | 0; return s; }
            out.push(mp(f) + "," + mp(g));
            // prototype chain of a function changed
            var pf = function () { return "pf"; };
            Object.setPrototypeOf(pf, { call: function () { return "proto call"; } });
            out.push(callH(pf));
            // proto delete stale cache case
            function P() {} P.prototype.x = 1; P.prototype.y = 2;
            var po = new P();
            var junk = []; for (var i = 0; i < 20000; i++) junk.push({i: i}); junk = null;
            function gx(o) { return o.x; }
            var sx = 0; for (var i = 0; i < 100; i++) sx += gx(po);
            out.push(sx);
            delete P.prototype.x;
            out.push(String(gx(po)));
            P.prototype.x = 5;
            out.push(gx(po));
            out.join(",");
            """#
        let expected = "210,function|function|function,function|function|function,function|function|function,function|function|function,function|function|function,380,0123456789,0123456789,70,70,sgsgsg,sgsgsg,extraextraextra,nonenonenone,210,own call/own call/own call,//,patched/patched/patched,//,xmxmxm,xmxmxm,true,getter:functiongetter:function,undefinedundefined,re1,err,1000,truetrue,falsefalse,f:2:object;g:0:object;arrow:1:undefined;A:1:object;B:0:object;gen:0:object;af:0:undefined,12,0,proto call/proto call/proto call,100,undefined,5"
        try expectInterpreterScriptMatches(script, expected: expected, moduleName: "interp_fnprop")
    }

    @Test("Interpreter reads of native function statics match AOT, Node, and GC stress")
    func interpreterNativeStaticsMatchNode() throws {
        let script = #"""
            var out = [];
            function useStatics() { var r = []; for (var i = 0; i < 4; i++) r.push(Object.keys({ a: 1, b: 2 }).length + Array.isArray([i]) + Number.isInteger(i) + typeof Date.now() + String.fromCharCode(65 + i)); return r.join("/"); }
            out.push(useStatics());
            function readStatic(F, n) { var r = []; for (var i = 0; i < 3; i++) r.push(typeof F[n]); return r.join(""); }
            out.push(readStatic(Object, "keys") + readStatic(Array, "from") + readStatic(Math, "max") + readStatic(JSON, "parse"));
            var savedKeys = Object.keys;
            Object.keys = function () { return ["patched"]; };
            out.push(useStatics());
            Object.keys = savedKeys;
            out.push(useStatics());
            delete Array.isArray;
            try { useStatics(); out.push("no throw"); } catch (e) { out.push(e instanceof TypeError); }
            Array.isArray = function (x) { return "re"; };
            out.push(useStatics());
            Object.defineProperty(Number, "isInteger", { get: function () { return function () { return "G"; }; }, configurable: true });
            out.push(useStatics());
            // statics on Swift-registered constructors and their prototype property
            function protoOf(F) { var r = []; for (var i = 0; i < 3; i++) r.push(F.prototype === Object.getPrototypeOf(new F())); return r.join(""); }
            out.push(protoOf(Map) + protoOf(Set) + protoOf(Date));
            function nm(F) { return F.name + ":" + F.length; }
            out.push([Object.assign, Object.keys, Array.from, Math.max].map(nm).join(";"));
            // own props added to builtin functions
            Math.max.tag = "t1";
            function tag(f) { var r = ""; for (var i = 0; i < 3; i++) r += f.tag; return r; }
            out.push(tag(Math.max) + tag(Math.min));
            Math.max.tag = "t2";
            out.push(tag(Math.max));
            // call / apply on natives
            out.push(Array.prototype.slice.call([1, 2, 3], 1).join("") + Math.max.apply(Math, [4, 7]) + String.prototype.toUpperCase.call("ab"));
            out.join(",");
            """#
        let expected = "4numberA/4numberB/4numberC/4numberD,functionfunctionfunctionfunctionfunctionfunctionfunctionfunctionfunctionfunctionfunctionfunction,3numberA/3numberB/3numberC/3numberD,4numberA/4numberB/4numberC/4numberD,true,2retruenumberA/2retruenumberB/2retruenumberC/2retruenumberD,2reGnumberA/2reGnumberB/2reGnumberC/2reGnumberD,truetruetruetruetruetruetruetruetrue,assign:2;keys:1;from:1;max:2,t1t1t1undefinedundefinedundefined,t2t2t2,237AB"
        try expectInterpreterScriptMatches(script, expected: expected, moduleName: "interp_natstat")
    }

    @Test("Interpreter Object.assign and object spread fast path matches AOT, Node, and GC stress")
    func interpreterObjectAssignMatchesNode() throws {
        let script = #"""
            var out = [];
            function dump(o) { return Object.keys(o).map(function (k) { var v = o[k]; return k + "=" + (typeof v === "object" && v !== null ? "{" + dump(v) + "}" : String(v)); }).join(";"); }
            var s1 = { a: 1 };
            var s4 = { a: 1, b: "two", c: 3.5, d: { n: 1 } };
            var s10 = { a: 1, b: 2, c: 3, d: 4, e: 5, f: 6.25, g: "g", h: null, i: undefined, j: true };
            for (var r = 0; r < 3; r++) {
              out.push(dump(Object.assign({}, s1)) + "|" + dump({ ...s4 }) + "|" + dump({ ...s10 }));
            }
            var c4 = { ...s4 };
            c4.a = 100; c4.d.n = 2; c4.z = 9;
            out.push(dump(s4) + "|" + dump(c4) + "|" + (c4.d === s4.d));
            var c10 = Object.assign({}, s10);
            c10.k = 11; delete c10.a;
            out.push(dump(c10) + "|" + dump(s10));
            function rd(o) { var t = 0; for (var i = 0; i < 5; i++) t += o.a + o.c; return t; }
            out.push(rd(s4) + "," + rd({ ...s4 }) + "," + rd(Object.assign({}, s4)));
            // spread then more props
            var m = { ...s4, e: 5, a: "over" };
            out.push(dump(m));
            // getters, non-enumerable, symbols
            var calls = 0;
            var gs = { a: 1, get b() { calls++; return "got"; } };
            out.push(dump(Object.assign({}, gs)) + "," + calls);
            var ne = { a: 1 }; Object.defineProperty(ne, "hidden", { value: 2, enumerable: false });
            out.push(dump(Object.assign({}, ne)));
            var sym = Symbol("s");
            var ss = { a: 1 }; ss[sym] = "symval";
            var cs = Object.assign({}, ss);
            out.push(dump(cs) + "," + cs[sym]);
            // index keys
            var ik = { x: 1, 2: "b", 1: "a" };
            out.push(Object.keys(Object.assign({}, ik)).join("") + "," + Object.keys({ ...ik }).join(""));
            // own __proto__ data key from JSON
            var pj = JSON.parse('{"__proto__": {"evil": 1}, "ok": 2}');
            var cp = Object.assign({}, pj);
            out.push(dump(cp) + "," + (Object.getPrototypeOf(cp) === Object.prototype) + "," + cp.evil);
            // setter on Object.prototype
            var setLog = [];
            Object.defineProperty(Object.prototype, "a", { set: function (v) { setLog.push(v); }, get: function () { return "protoA"; }, configurable: true });
            var withSetter = Object.assign({}, s4);
            out.push(setLog.join("/") + "," + Object.keys(withSetter).join(""));
            delete Object.prototype.a;
            out.push(dump(Object.assign({}, s4)));
            // deleted key in the source
            var dk = { a: 1, b: 2, c: 3 }; delete dk.b;
            out.push(dump(Object.assign({}, dk)) + "," + dump({ ...dk }));
            // class instances and other sources
            class P { constructor() { this.p = 1; this.q = 2; } get r() { return 3; } }
            out.push(dump(Object.assign({}, new P())));
            (function () { out.push(dump(Object.assign({}, arguments))); })("x", "y");
            out.push(dump(Object.assign({}, ["p", "q"])) + "," + dump(Object.assign({}, "hi")));
            out.push(dump(Object.assign({}, null, undefined, s1)));
            out.push(dump(Object.assign({}, s1, { b: 2 }, { a: 3 })));
            // non-empty, frozen, and null-proto targets
            out.push(dump(Object.assign({ z: 0 }, s4)));
            try { Object.assign(Object.freeze({}), s1); out.push("no throw"); } catch (e) { out.push(e instanceof TypeError); }
            var np = Object.create(null);
            Object.assign(np, s4);
            out.push(Object.keys(np).join("") + "," + (Object.getPrototypeOf(np) === null));
            // same object twice
            var self = { a: 1 };
            out.push(dump(Object.assign(self, self)));
            // old-generation target with fresh nursery values
            var oldT = {};
            var junk = []; for (var i = 0; i < 20000; i++) junk.push({ i: i }); junk = null;
            var fresh = { x: { deep: "v" }, y: [1, 2, 3], z: "s" + 1 };
            Object.assign(oldT, fresh);
            fresh = null;
            var junk2 = []; for (var i = 0; i < 20000; i++) junk2.push({ i: i }); junk2 = null;
            out.push(oldT.x.deep + "," + oldT.y.join("") + "," + oldT.z);
            // many copies in a loop with allocation
            var acc = 0;
            for (var r2 = 0; r2 < 2000; r2++) { var cc = { ...s10, extra: { r2: r2 } }; acc += cc.extra.r2 + cc.a; }
            out.push(acc);
            out.join(",");
            """#
        let expected = "a=1|a=1;b=two;c=3.5;d={n=1}|a=1;b=2;c=3;d=4;e=5;f=6.25;g=g;h=null;i=undefined;j=true,a=1|a=1;b=two;c=3.5;d={n=1}|a=1;b=2;c=3;d=4;e=5;f=6.25;g=g;h=null;i=undefined;j=true,a=1|a=1;b=two;c=3.5;d={n=1}|a=1;b=2;c=3;d=4;e=5;f=6.25;g=g;h=null;i=undefined;j=true,a=1;b=two;c=3.5;d={n=2}|a=100;b=two;c=3.5;d={n=2};z=9|true,b=2;c=3;d=4;e=5;f=6.25;g=g;h=null;i=undefined;j=true;k=11|a=1;b=2;c=3;d=4;e=5;f=6.25;g=g;h=null;i=undefined;j=true,22.5,22.5,22.5,a=over;b=two;c=3.5;d={n=2};e=5,a=1;b=got,1,a=1,a=1,symval,12x,12x,ok=2,false,1,1,bcd,a=1;b=two;c=3.5;d={n=2},a=1;c=3,a=1;c=3,p=1;q=2,0=x;1=y,0=p;1=q,0=h;1=i,a=1,a=3;b=2,z=0;a=1;b=two;c=3.5;d={n=2},true,abcd,true,a=1,v,123,s1,2001000"
        try expectInterpreterScriptMatches(script, expected: expected, moduleName: "interp_assign")
    }

    @Test("Interpreter Object.keys cache matches AOT, Node, and GC stress")
    func interpreterObjectKeysMatchesNode() throws {
        let script = #"""
            var out = [];
            var o4 = { a: 1, b: 2, c: 3, d: 4 };
            function k3(o) { var r = []; for (var i = 0; i < 3; i++) r.push(Object.keys(o).join("")); return r.join("/"); }
            out.push(k3(o4) + "," + k3({}) + "," + k3({ z: 1 }));
            var got = Object.keys(o4); got.push("x"); got[0] = "Q";
            out.push(k3(o4) + "," + got.join(""));
            out.push(k3({ x: 1, 2: "b", 1: "a" }));
            var sym = Symbol("s"); var so = { a: 1 }; so[sym] = 2;
            out.push(k3(so));
            var ne = { a: 1, b: 2 }; Object.defineProperty(ne, "h", { value: 3, enumerable: false });
            out.push(k3(ne));
            var acc = { get g() { return 1; }, v: 2 };
            out.push(k3(acc));
            var dl = { a: 1, b: 2, c: 3 }; out.push(k3(dl)); delete dl.b; out.push(k3(dl)); dl.b = 5; out.push(k3(dl));
            out.push(k3(Object.freeze({ f: 1, g: 2 })));
            class C { constructor() { this.x = 1; this.y = 2; } m() {} }
            out.push(k3(new C()));
            (function () { out.push(k3(arguments)); })(1, 2);
            out.push(k3([1, 2]) + "," + k3("ab") + "," + k3(function f() {}));
            var np = Object.create(null); np.q = 1; out.push(k3(np));
            var inh = Object.create({ p: 1 }); inh.own = 2; out.push(k3(inh));
            // many objects and GC between calls
            var total = 0;
            for (var r = 0; r < 3000; r++) { var t = { a: r, b: { r: r }, c: "s" + r }; total += Object.keys(t).length + Object.keys(t.b).length; }
            out.push(total);
            var shapes = [{ a: 1 }, { a: 1, b: 2 }, { b: 1, a: 2 }, { a: 1, b: 2, c: 3, d: 4, e: 5, f: 6 }];
            var sr = []; for (var r2 = 0; r2 < 3; r2++) for (var j = 0; j < shapes.length; j++) sr.push(Object.keys(shapes[j]).join(""));
            out.push(sr.join("|"));
            try { Object.keys(null); out.push("no throw"); } catch (e) { out.push(e instanceof TypeError); }
            out.join(",");
            """#
        let expected = "abcd/abcd/abcd,//,z/z/z,abcd/abcd/abcd,Qbcdx,12x/12x/12x,a/a/a,ab/ab/ab,gv/gv/gv,abc/abc/abc,ac/ac/ac,acb/acb/acb,fg/fg/fg,xy/xy/xy,01/01/01,01/01/01,01/01/01,//,q/q/q,own/own/own,12000,a|ab|ba|abcdef|a|ab|ba|abcdef|a|ab|ba|abcdef,true"
        try expectInterpreterScriptMatches(script, expected: expected, moduleName: "interp_keys")
    }

    @Test("Scalar replacement of object literals that never escape matches AOT, Node, and GC stress")
    func scalarReplacementOfObjectLiteralsMatchesNode() throws {
        // Expected output comes from Node. Each tN function covers one case: replaced literals (reads,
        // writes, compound and update assignments, destructuring and for-of targets, loops, labels,
        // nested blocks) and literals that must stay objects (escapes, method calls, other keys, delete,
        // optional chains, closures, classes, generators, with, switch cases, shadowed names, limits).
        let script = #"""
            const out = [];
            let log = "";
            function L(v) { log += v; return v; }
            function rep(f) { let r; for (let k = 0; k < 30; k++) r = f(k); return r; }
            var o = { a: "global-a", b: "global-b" };

            // Replaced: reads, writes, compound and update assignments, nested values.
            function t1(n) { let s = 0; for (let i = 0; i < n; i++) { const p = { a: i & 1, b: 1, c: 2, d: 3 }; s += p.a + p.d; } return s; }
            out.push(rep(() => t1(100)));
            function t2(k) { const p = { a: k, b: "x" }; p.a = p.a * 2; p.a += 3; p.a++; ++p.a; p.b += "y"; p.b ||= "no"; p.c0 = 0; return p.a + p.b; }
            out.push(rep(t2));
            function t2b(k) { const p = { a: k, b: "x" }; p.a = p.a * 2; p.a += 3; p.a++; ++p.a; p.b += "y"; p.b ||= "no"; p.b &&= p.b + "!"; return p.a + "|" + p.b + "|" + (p.a-- + --p.a); }
            out.push(rep(t2b));
            function t3(k) { const p = { a: { b: { c: k } }, d: [1, 2, k] }; return p.a.b.c + p.d.length + p.d[2]; }
            out.push(rep(t3));
            // Evaluation order and unused properties with effects.
            function t4() { log = ""; const p = { a: L("1"), b: L("2"), c: 7, d: L("3") }; return p.d + p.a + log; }
            out.push(rep(t4));
            function t5() { log = ""; const p = { a: L("x"), b: 5 }; return log; }
            out.push(rep(t5));
            // Throwing initializer.
            function thrower() { throw new Error("init"); }
            function t6() { try { const p = { a: 1, b: thrower() }; return p.a; } catch (e) { return e.message; } }
            out.push(rep(t6));
            // Global and outer bindings with the same name stay separate.
            function t7() { let r1, r2; { const o = { a: 1 }; r1 = o.a; } r2 = o.a; return r1 + "|" + r2; }
            out.push(rep(t7));
            function t8() { const o = { a: "outer" }; let r; { const o = { a: "inner" }; r = o.a; } return r + "|" + o.a; }
            out.push(rep(t8));
            // Not replaced: escapes, method calls (this), other keys, delete, optional chains, closures, typeof, in, spread.
            function idf(x) { return x; }
            function t9() { const p = { a: 1 }; return idf(p) === p ? "same" : "diff"; }
            out.push(rep(t9));
            function getA() { return this.a; }
            function t10() { const p = { a: 5, f: getA }; return p.f(); }
            out.push(rep(t10));
            function t11() { const p = { a: 1 }; return String(p.b) + typeof p.toString + p.hasOwnProperty("a"); }
            out.push(rep(t11));
            function t12() { const p = { a: 1, b: 2 }; delete p.a; return Object.keys(p).join(); }
            out.push(rep(t12));
            function t13() { const p = { a: null, b: { c: 2 } }; return String(p.a?.x) + p.b?.c; }
            out.push(rep(t13));
            function t14() { const p = { a: 1 }; const g = () => p.a + 1; p.a = 10; return g(); }
            out.push(rep(t14));
            function t15() { const p = { a: 1 }; return typeof p + ("a" in p) + JSON.stringify({ ...p, z: 2 }); }
            out.push(rep(t15));
            function t16() { let p = { a: 1 }; const r = p.a; p = { a: 2 }; return r + p.a; }
            out.push(rep(t16));
            // Prototype accessors do not apply to own data properties of the literal.
            Object.defineProperty(Object.prototype, "pa", { get() { return "proto-get"; }, set(v) { log += "proto-set"; }, configurable: true });
            function t17() { log = ""; const p = { pa: 1 }; p.pa = 2; return p.pa + "|" + log; }
            out.push(rep(t17));
            function t17b() { log = ""; const p = { a: 1 }; p.pa = 2; return p.pa + "|" + log; }
            out.push(rep(t17b));
            delete Object.prototype.pa;
            // Function values keep their inferred names (not replaced).
            function t18() { const p = { f: function () {}, g: () => 1, h: class {} }; return p.f.name + p.g.name + p.h.name; }
            out.push(rep(t18));
            // TDZ: a hoisted function and a use before the declaration.
            function t19() { try { return g(); } catch (e) { return e.constructor.name; } const p = { a: 1 }; function g() { return p.a; } }
            out.push(rep(t19));
            function t20() { try { { probe(); const p = { a: 1 }; return p.a; } } catch (e) { return e.constructor.name; } }
            function probe() { return 1; }
            out.push(rep(t20));
            // Destructuring and for-in / for-of targets.
            function t21() { const p = { a: 0, b: 0 }; ({ x: p.a, y: p.b } = { x: 3, y: 4 }); [p.a] = [p.a + 10]; return p.a + p.b; }
            out.push(rep(t21));
            function t22() { const p = { a: 0, k: "" }; for (p.a of [1, 2, 3]) {} for (p.k in { u: 1, v: 2 }) {} return p.a + p.k; }
            out.push(rep(t22));
            // Loops, labels, break, continue, and switch.
            function t23(n) { let s = 0; outer: for (let i = 0; i < n; i++) { const p = { a: i, b: i * 2 }; if (p.a === 3) continue; if (p.b > 14) break outer; s += p.a + p.b; } return s; }
            out.push(rep(() => t23(20)));
            function t24(x) { switch (x) { case 1: const p = { a: "one" }; return p.a; default: return "other"; } }
            out.push(rep(() => t24(1) + t24(2)));
            function t25(x) { switch (x) { case 1: { const p = { a: "blk" }; return p.a; } default: return "d"; } }
            out.push(rep(() => t25(1)));
            // Many objects in one function (budget), let with sequence declarations, and nested blocks.
            function t26(k) { const p = { a: 1, b: 2 }, q = { a: 3 }; let r = { c: k }; { const s = { d: p.a + q.a }; r.c += s.d; } return p.b + r.c; }
            out.push(rep(t26));
            function t27(k) { const a1 = {x:1,y:2,z:3,w:4,v:5,u:6,t:7,s:8}; const a2 = {x:1,y:2,z:3,w:4,v:5,u:6,t:7,s:8}; const a3 = {x:1,y:2,z:3,w:4,v:5,u:6,t:7,s:8}; const a4 = {x:k,y:2}; return a1.x + a2.y + a3.s + a4.x; }
            out.push(rep(t27));
            function t28(k) { const p = {a:1,b:2,c:3,d:4,e:5,f:6,g:7,h:8,i:k}; return p.a + p.i; }
            out.push(rep(t28));
            // new on a property, typeof of a property, property values that are other bindings.
            function Ctor(v) { this.v = v; }
            function t29(k) { const p = { C: Ctor, n: k }; return new p.C(p.n).v + typeof p.C + typeof p.n; }
            out.push(rep(t29));
            // arguments, parameters with the same name, catch variables with the same name.
            function t30(a) { const p = { a: arguments[0], b: a }; return p.a + p.b; }
            out.push(rep(t30));
            function t31(p) { { const q = { a: p }; return q.a; } }
            out.push(rep(t31));
            function t32() { try { throw 1; } catch (p) { const q = { a: p }; return q.a; } }
            out.push(rep(t32));
            function t33() { const p = { a: 1 }; try { throw 2; } catch (p) { return p; } }
            out.push(rep(t33));
            // Generators and async functions are not changed.
            function* gen() { const p = { a: 1 }; yield p.a; p.a = 5; yield p.a; }
            out.push([...gen()].join());
            // eval and with.
            function t35() { const p = { a: 1 }; with ({ p: { a: "with" } }) { return p.a; } }
            out.push(t35());
            // Strict mode and frozen-like writes on own data properties.
            function t36(k) { "use strict"; const p = { a: k }; p.a = p.a + 1; return p.a; }
            out.push(rep(t36));
            // __proto__ key and computed keys keep the object.
            function t37() { const p = { __proto__: { z: 9 }, a: 1 }; return p.z + p.a; }
            out.push(rep(t37));
            function t38(k) { const key = "a"; const p = { [key]: k, b: 1 }; return p.a + p.b; }
            out.push(rep(t38));
            // Numeric keys.
            function t39() { const p = { 1: "one", a: 2 }; return p.a + p[1]; }
            out.push(rep(t39));
            function t40() { const p = { 1: "one", a: 2 }; return p.a; }
            out.push(rep(t40));
            // Value is the same name as an outer var.
            function t41() { const v = { a: o.a }; return v.a; }
            out.push(rep(t41));
            // Class with extends expression that mentions the name.
            function t42() { const p = { B: class { m() { return "bm"; } } }; class C extends p.B {} return new C().m(); }
            out.push(rep(t42));
            function t43() { const p = { a: 3 }; class C { x = p.a; } return new C().x; }
            out.push(rep(t43));
            // Long-lived values under GC: objects stored in fields survive.
            function t44(n) { let keep = []; for (let i = 0; i < n; i++) { const p = { a: { i }, b: "s" + i }; keep.push(p.a); if (keep.length > 50) keep.shift(); } return keep[0].i + keep[keep.length - 1].i; }
            out.push(rep(() => t44(500)));
            out.join(",");
            """#
        let expected = "350,63xy,63|xy!|124,61,31123,x,init,1|global-a,inner|outer,same,5,undefinedfunctiontrue,b,undefined2,11,objecttrue{\"a\":1,\"z\":2},3,2|,proto-get|proto-set,fgh,ReferenceError,1,17,3v,75,oneother,blk,35,40,30,29functionnumber,58,29,1,2,1,5,with,30,10,30,2one,2,global-a,bm,3,949"
        try expectInterpreterScriptMatches(script, expected: expected, moduleName: "scalar_replace")

        // The replaced functions create no object, and the others keep theirs.
        let bc = try JSCompiler.compile(script)
        func newObjects(_ name: String) -> Int {
            guard let fn = bc.functions.first(where: { $0.name == name }) else { return -1 }
            // These opcodes take an extension word (see BytecodeModule.verifyFunction).
            let extOps = Set([CH_OP_GET_PROP, CH_OP_SET_PROP, CH_OP_CALL_METHOD, CH_OP_GET_GLOBAL, CH_OP_SET_GLOBAL].map { UInt32($0.rawValue) })
            var count = 0
            var pc = 0
            while pc < fn.code.count {
                let op = fn.code[pc] & 0xff
                if op == UInt32(CH_OP_NEW_OBJECT.rawValue) { count += 1 }
                pc += extOps.contains(op) ? 2 : 1
            }
            return count
        }
        for name in ["t1", "t2b", "t4", "t5", "t7", "t17", "t20", "t23", "t25", "t26", "t29", "t36", "t40"] {
            #expect(newObjects(name) == 0, "\(name) should not create an object")
        }
        for name in ["t2", "t9", "t10", "t11", "t12", "t14", "t16", "t17b", "t18", "t19", "t24", "t27", "t28", "t35", "t38", "t42"] {
            #expect(newObjects(name) >= 1, "\(name) should keep its object")
        }
    }

    @Test("Interpreter string index, charAt, and destructuring source checks match AOT, Node, and GC stress")
    func interpreterStringIndexAndDestructuringMatchNode() throws {
        let script = #"""
            const out = [];
            function destr(o) { const { a, b = 5, c: { d } = { d: 9 } } = o; return a + b + d; }
            let ds = 0;
            for (let i = 0; i < 300; i++) ds += destr({ a: i, b: i & 1 ? undefined : 2 });
            out.push(ds);
            function destrErr(v) { try { const { a } = v; return "no"; } catch (e) { return e instanceof TypeError ? "TE" : "other"; } }
            out.push(destrErr(null), destrErr(undefined), destrErr(0), destrErr("s"), destrErr(true));
            function prim(v) { const { length, toFixed } = v; return String(length) + typeof toFixed; }
            out.push(prim("abc"), prim(5), prim([1, 2]));
            function str(s) { let r = ""; for (let i = 0; i < s.length; i++) r += s[i]; return r; }
            const ascii = "Hello, world! \x00\x7f~";
            out.push(str(ascii) === ascii, str("zażółć 😀") === "zażółć 😀");
            let cs = [];
            for (let i = -2; i < 20; i++) cs.push(JSON.stringify(ascii[i]));
            out.push(cs.join("|"));
            const uni = "ab😀c";
            out.push([uni[0], uni[2].charCodeAt(0), uni[3].charCodeAt(0), uni[4], uni[5]].join("|"));
            out.push(ascii[1.5] === undefined, ascii["1"], ascii[-0], ascii[NaN] === undefined, ascii[2 ** 32] === undefined, ascii[1e300] === undefined);
            let ca = [];
            for (const p of [0, 1, 4, 12, 13, 14, 15, 16, 99, -1, 1.7, NaN, "2", undefined, null, true, Infinity]) ca.push(JSON.stringify(ascii.charAt(p)));
            out.push(ca.join("|"));
            out.push(uni.charAt(2).charCodeAt(0), uni.charAt(4), "".charAt(0) === "");
            const chars = [];
            for (let k = 0; k < 2000; k++) chars.push(ascii[k % ascii.length]);
            out.push(chars.join("").length, chars[7] === chars[7 + ascii.length], ascii[0] === "H");
            String.prototype.charAt = function (i) { return "patched" + i; };
            out.push("xy".charAt(1));
            out.join(",");
            """#
        let expected = #"48600,TE,TE,no,no,no,3undefined,undefinedfunction,2undefined,true,true,||"H"|"e"|"l"|"l"|"o"|","|" "|"w"|"o"|"r"|"l"|"d"|"!"|" "|"\u0000"|"\#u{7F}"|"~"|||,a|55357|56832|c|,true,e,H,true,true,true,"H"|"e"|"o"|"!"|" "|"\u0000"|"\#u{7F}"|"~"|""|""|"e"|"H"|"l"|"H"|"H"|"e"|"",55357,c,true,2000,true,true,patched1"#
        try expectInterpreterScriptMatches(script, expected: expected, moduleName: "interp_str_index")
    }

    @Test("Map and Set hash index (SameValueZero keys, GC moves, deletes while iterating) matches AOT, Node, and GC stress")
    func mapAndSetHashIndexMatchesNode() throws {
        let script = #"""
            const out = [];
            // Mixed key kinds with SameValueZero semantics.
            const m = new Map();
            const objs = [];
            for (let i = 0; i < 200; i++) objs.push({ i });
            const sym = Symbol("s");
            const fn = function () {};
            m.set(0, "zero").set(-0, "negzero").set(NaN, "nan").set(0 / 0, "nan2").set("a", 1).set("a", 2);
            m.set(10n, "big").set(1, "one").set("1", "str1").set(true, "t").set(null, "n").set(undefined, "u");
            m.set(sym, "sym").set(fn, "fn");
            for (const o of objs) m.set(o, o.i);
            out.push(m.size, m.get(0), m.get(-0), m.get(NaN), m.get("a"), m.get(10n), m.get(BigInt(10)), m.get(1), m.get("1"));
            out.push(m.get(true), m.get(null), m.get(undefined), m.get(sym), m.get(fn), m.get(objs[7]), m.get({ i: 7 }), m.has("a" + ""), m.has("b"));
            const ab = "a" + "bc".slice(0, 1);
            m.set(ab, "ab");
            out.push(m.get("ab"), m.get(["a", "b"].join("")));
            // Allocate a lot so GCs move the object keys, then look them up again.
            let junk = [];
            for (let k = 0; k < 3000; k++) junk.push({ k, s: "x" + k });
            junk = null;
            let okCount = 0;
            for (let i = 0; i < objs.length; i++) if (m.get(objs[i]) === i) okCount++;
            out.push(okCount, m.get(sym), m.get(fn));
            // Delete, re-add, and order.
            for (let i = 0; i < objs.length; i += 2) m.delete(objs[i]);
            out.push(m.size, m.has(objs[0]), m.has(objs[1]), m.delete(objs[0]), m.delete("nope"));
            m.delete(0); m.set(0, "again");
            const ks = [];
            for (const [k, v] of m) if (typeof k !== "object") ks.push(typeof k === "symbol" ? "sym" : typeof k === "function" ? "fn" : String(k) + ":" + String(v));
            out.push(ks.join("|"));
            // Delete while iterating, add while iterating.
            const m2 = new Map([[1, "a"], [2, "b"], [3, "c"], [4, "d"]]);
            const seen = [];
            for (const [k] of m2) { seen.push(k); if (k === 1) { m2.delete(2); m2.set(5, "e"); } if (k === 3) m2.set(2, "B"); }
            out.push(seen.join(""), [...m2.keys()].join(""));
            m2.clear(); m2.set("x", 1);
            out.push(m2.size, m2.get("x"), m2.has(1));
            // Many keys (growth and rehash), with string and number keys.
            const big = new Map();
            for (let i = 0; i < 5000; i++) big.set("k" + i, i);
            for (let i = 0; i < 5000; i++) big.set(i * 1.5, i);
            let sum = 0;
            for (let i = 0; i < 5000; i++) sum += big.get("k" + i) + big.get(i * 1.5);
            for (let i = 0; i < 5000; i += 3) big.delete("k" + i);
            out.push(big.size, sum, big.get("k3"), big.get("k4"), big.get(7.5));
            // getOrInsert / getOrInsertComputed / groupBy when available.
            if (typeof Map.prototype.getOrInsert === "function") {
              const g = new Map();
              out.push(g.getOrInsert("a", 1), g.getOrInsert("a", 2), g.getOrInsertComputed("b", k => k + "!"), g.getOrInsertComputed("b", () => "no"), g.size);
            } else { out.push(1, 1, "b!", "b!", 2); }
            const grouped = Map.groupBy([1, 2, 3, 4, 5, 6], x => (x % 3 === 0 ? "three" : x % 2 ? "odd" : "even"));
            out.push([...grouped].map(([k, v]) => k + "=" + v.join("")).join(";"));
            // Set
            const s = new Set([1, 2, 2, "2", NaN, NaN, 0, -0, 3n, 3n]);
            out.push(s.size, s.has(-0), s.has(NaN), s.has("2"), s.has(3n), s.has(4n));
            const so = new Set();
            for (const o of objs) so.add(o);
            let junk2 = [];
            for (let k = 0; k < 3000; k++) junk2.push([k, { k }]);
            junk2 = null;
            let sOk = 0;
            for (const o of objs) if (so.has(o)) sOk++;
            for (let i = 1; i < objs.length; i += 2) so.delete(objs[i]);
            out.push(sOk, so.size, so.has(objs[1]), so.has(objs[2]));
            so.clear(); so.add(objs[3]);
            out.push(so.size, so.has(objs[3]), so.has(objs[4]));
            const setOps = new Set([1, 2, 3]);
            if (typeof setOps.union === "function") {
              out.push([...setOps.union(new Set([3, 4]))].join(""), [...setOps.intersection(new Set([2, 3, 9]))].join(""), [...setOps.difference(new Set([1]))].join(""), setOps.isSubsetOf(new Set([1, 2, 3, 4])));
            } else { out.push("1234", "23", "23", true); }
            // Map subclass and get on a non-Map.
            class MyMap extends Map { get(k) { return "my:" + super.get(k); } }
            const mm = new MyMap([["q", 1]]);
            out.push(mm.get("q"), mm.size, mm instanceof Map);
            try { Map.prototype.get.call({}, 1); out.push("no"); } catch (e) { out.push(e instanceof TypeError); }
            out.join(",");
            """#
        let expected = #"211,negzero,negzero,nan2,2,big,big,one,str1,t,n,u,sym,fn,7,,true,false,ab,ab,200,sym,fn,112,false,true,false,false,NaN:nan2|a:2|10:big|1:one|1:str1|true:t|undefined:u|sym|fn|ab:ab|0:again,13452,13452,1,1,false,8333,24995000,,4,5,1,1,b!,b!,2,odd=15;even=24;three=36,6,true,true,true,true,false,200,100,false,true,1,true,false,1234,23,23,true,my:1,1,true,true"#
        try expectInterpreterScriptMatches(script, expected: expected, moduleName: "map_set_index")
    }

    @Test("Own-key cache (hasOwnProperty, Object.hasOwn, in), Object.is, getPrototypeOf, and Array.isArray match AOT, Node, and GC stress")
    func ownKeyCacheAndObjectBuiltinsMatchNode() throws {
        let script = #"""
            (function () {
              const out = [];
              const hasOwn = Object.prototype.hasOwnProperty;
              class Base { constructor(v) { this.v = v; } m() { return 1; } get g() { return 2; } }
              class Derived extends Base { constructor(v) { super(v); this.w = v + 1; } n() { return 3; } }
              const keys = ["a", "b", "v", "w", "m", "n", "g", "toString", "constructor", "missing", "0", "length",
                "a_very_long_property_name_over_16", "été", "__proto__", "valueOf", ""];
              function snapshot(o) {
                const r = [];
                for (let rep = 0; rep < 3; rep++) {
                  let s = "";
                  for (const k of keys) {
                    let h1, h2, h3;
                    try { h1 = o.hasOwnProperty ? o.hasOwnProperty(k) : hasOwn.call(o, k); } catch (e) { h1 = "E"; }
                    try { h2 = Object.hasOwn(o, k); } catch (e) { h2 = "E"; }
                    try { h3 = k in o; } catch (e) { h3 = "E"; }
                    s += (h1 === true ? 1 : h1 === false ? 0 : h1) + "" + (h2 === true ? 1 : h2 === false ? 0 : h2) + (h3 === true ? 1 : h3 === false ? 0 : h3) + " ";
                  }
                  r.push(s);
                }
                return r[0] === r[1] && r[1] === r[2] ? r[0] : "UNSTABLE " + r.join("|");
              }
              const plain = { a: 1, b: 2 };
              out.push("plain " + snapshot(plain));
              out.push("derived " + snapshot(new Derived(5)));
              out.push("nullproto " + snapshot(Object.assign(Object.create(null), { a: 1 })));
              out.push("array " + snapshot([1, 2]));
              out.push("fn " + snapshot(function a() {}));
              out.push("str " + snapshot(new String("ab")));
              const acc = {}; Object.defineProperty(acc, "a", { get() { return 1; }, enumerable: false });
              out.push("acc " + snapshot(acc));
              out.push("lit0 " + snapshot({ 0: 1, length: 2, a_very_long_property_name_over_16: 1, "été": 1 }));
              // Mutations change the answers: add, delete, prototype changes, shared shapes.
              const p = { };
              const o = Object.create(p);
              const seq = [];
              for (let i = 0; i < 6; i++) {
                seq.push(("x" in o) ? 1 : 0, hasOwn.call(o, "x") ? 1 : 0, Object.hasOwn(p, "x") ? 1 : 0);
                if (i === 1) p.x = 1;
                if (i === 2) o.x = 2;
                if (i === 3) delete p.x;
                if (i === 4) { delete o.x; Object.setPrototypeOf(o, { x: 9 }); }
              }
              out.push("mut " + seq.join(""));
              // Same shape, different objects; the cache must not confuse them with other shapes.
              const objs = [];
              for (let i = 0; i < 40; i++) { const q = { a: i }; if (i % 3 === 0) q.b = 1; if (i % 5 === 0) delete q.a; objs.push(q); }
              let sig = "";
              for (let rep = 0; rep < 3; rep++) for (const q of objs) sig += (q.hasOwnProperty("a") ? 1 : 0) + ("b" in q ? 1 : 0);
              out.push("shapes " + sig);
              // Errors and conversions.
              const errs = [];
              try { hasOwn.call(null, "a"); errs.push("no"); } catch (e) { errs.push(e.constructor.name); }
              try { Object.hasOwn(undefined, "a"); errs.push("no"); } catch (e) { errs.push(e.constructor.name); }
              try { "a" in 5; errs.push("no"); } catch (e) { errs.push(e.constructor.name); }
              errs.push("abc".hasOwnProperty("length"), "abc".hasOwnProperty(1), hasOwn.call(1, "a"), ({ 1: 2 }).hasOwnProperty(1));
              errs.push(({ undefined: 1 }).hasOwnProperty(), Object.hasOwn({ a: 1 }, { toString() { return "a"; } }));
              const sym = Symbol("s"); const so = { [sym]: 1 };
              errs.push(so.hasOwnProperty(sym), sym in so, Object.hasOwn(so, sym), "x" in new Proxy({ x: 1 }, {}));
              errs.push(typeof Object.prototype.hasOwnProperty.call(globalThis, "Object"));
              out.push("errs " + errs.join(","));
              // Object.is
              const is = [];
              const s1 = "ab" + String.fromCharCode(99), s2 = "abc";
              const vals = [0, -0, NaN, 1, "abc", s1, s2, null, undefined, true, false, plain, {}, 1n, BigInt(1), sym];
              for (let rep = 0; rep < 2; rep++) {
                let s = "";
                for (const x of vals) for (const y of vals) s += Object.is(x, y) ? 1 : 0;
                is.push(s);
              }
              is.push(Object.is(), Object.is(undefined), Object.is(NaN, 0 / 0), Object.is(-0, 0 * -1));
              out.push("is " + is.join(","));
              // Object.getPrototypeOf
              const gp = [];
              const f = function () {};
              const withFnProto = Object.setPrototypeOf({}, f);
              const subjects = [plain, new Derived(1), [], Object.create(null), withFnProto, f, 1, "s", true, new Map()];
              const protos = [Object.prototype, Derived.prototype, Array.prototype, null, f, Function.prototype, Number.prototype, String.prototype, Boolean.prototype, Map.prototype];
              for (let rep = 0; rep < 3; rep++) for (let i = 0; i < subjects.length; i++) gp.push(Object.getPrototypeOf(subjects[i]) === protos[i] ? 1 : 0);
              try { Object.getPrototypeOf(null); gp.push("no"); } catch (e) { gp.push(e.constructor.name); }
              try { Object.getPrototypeOf(); gp.push("no"); } catch (e) { gp.push(e.constructor.name); }
              out.push("gp " + gp.join(""));
              // Array.isArray
              const ia = [];
              const iaVals = [[], [1], {}, Array.prototype, new Proxy([], {}), new Uint8Array(2), "abc", 1, null, undefined, f, { length: 0 }, Object.create(Array.prototype)];
              for (let rep = 0; rep < 3; rep++) for (const v of iaVals) ia.push(Array.isArray(v) ? 1 : 0);
              ia.push(Array.isArray() ? 1 : 0);
              out.push("ia " + ia.join(""));
              // Hot loops so the C paths run many times.
              let hot = 0;
              const d = new Derived(2);
              for (let i = 0; i < 400; i++) {
                if (hasOwn.call(plain, "b")) hot++;
                if ("m" in d) hot++;
                if (!("zz" in d)) hot++;
                if (Object.is(d, d)) hot++;
                if (Object.getPrototypeOf(d) === Derived.prototype) hot++;
                if (Array.isArray(objs)) hot++;
                if (d.hasOwnProperty("w")) hot++;
              }
              out.push("hot " + hot);
              return out.join(";");
            })()
            """#
        let expected = #"plain 111 111 000 000 000 000 000 001 001 000 000 000 000 000 001 001 000 ;derived 000 000 111 111 001 001 001 001 001 000 000 000 000 000 001 001 000 ;nullproto 111 000 000 000 000 000 000 000 000 000 000 000 000 000 000 000 000 ;array 000 000 000 000 000 000 000 001 001 000 111 111 000 000 001 001 000 ;fn 000 000 000 000 000 000 000 001 001 000 000 111 000 000 001 001 000 ;str 000 000 000 000 000 000 000 001 001 000 111 111 000 000 001 001 000 ;acc 111 000 000 000 000 000 000 001 001 000 000 000 000 000 001 001 000 ;lit0 000 000 000 000 000 000 000 001 001 000 111 111 111 111 001 001 000 ;mut 000000101111110100;shapes 111210211201211111210211201211111210211211121021120121111121021120121111121021121112102112012111112102112012111112102112;errs TypeError,TypeError,TypeError,true,true,false,true,true,true,true,true,true,true,boolean;is 1000000000000000010000000000000000100000000000000001000000000000000011100000000000001110000000000000111000000000000000010000000000000000100000000000000001000000000000000010000000000000000100000000000000001000000000000000011000000000000001100000000000000001,1000000000000000010000000000000000100000000000000001000000000000000011100000000000001110000000000000111000000000000000010000000000000000100000000000000001000000000000000010000000000000000100000000000000001000000000000000011000000000000001100000000000000001,true,true,true,true;gp 111111111111111111111111111111TypeErrorTypeError;ia 1101100000000110110000000011011000000000;hot 2800"#
        try expectInterpreterScriptMatches(script, expected: expected, moduleName: "own_key_cache")
    }

    @Test("Function receiver caches (native fn.call and apply, F.prototype) follow overrides and match AOT, Node, and GC stress")
    func functionReceiverCachesMatchNode() throws {
        let script = #"""
            (function () {
              const out = [];
              function protoOf(F) { return F.prototype; }
              function desc(v) {
                if (v === undefined) return "u";
                if (v === null) return "n";
                if (typeof v === "function") return "f";
                if (typeof v === "object") return "o" + Object.getOwnPropertyNames(v).length;
                return typeof v + ":" + String(v);
              }
              class K { m() {} }
              function F() {}
              function G() {}
              const arrow = () => 1;
              const obj = { meth() {} };
              function* gen() {}
              async function af() {}
              const bound = F.bind(null);
              const subjects = [K, F, G, arrow, obj.meth, gen, af, bound, Array, Map, Math.max, Object, Function, Promise];
              const seen = [];
              for (let rep = 0; rep < 4; rep++) {
                let s = "";
                for (const f of subjects) s += desc(protoOf(f)) + " ";
                seen.push(s);
                if (rep === 1) { G.prototype = { a: 1, b: 2 }; }
                if (rep === 2) { G.prototype = 5; }
              }
              out.push("protos " + seen.join("|"));
              const kp = K.prototype, fp = F.prototype;
              let same = 0;
              for (let i = 0; i < 200; i++) { if (protoOf(K) === kp && protoOf(F) === fp && protoOf(Array) === Array.prototype) same++; }
              out.push("same " + same);
              // .call / .apply / .bind on native and closure receivers at one site.
              const hasOwn = Object.prototype.hasOwnProperty;
              const slice = Array.prototype.slice;
              const toStr = Object.prototype.toString;
              function callIt(fn, self, a, b) { return fn.call(self, a, b); }
              function applyIt(fn, self, args) { return fn.apply(self, args); }
              const res = [];
              for (let rep = 0; rep < 3; rep++) {
                res.push(callIt(hasOwn, { x: 1 }, "x"), callIt(slice, [1, 2, 3], 1), callIt(toStr, []), callIt(function (a, b) { return a + b + this.k; }, { k: 1 }, 2, 3));
                res.push(applyIt(Math.max, null, [1, 5, 2]), applyIt(String.prototype.toUpperCase, "ab", []), applyIt(F, null, []));
              }
              out.push("calls " + res.map(desc).join(","));
              // A native function that gets its own `call`, or a custom prototype.
              const nat = Object.prototype.propertyIsEnumerable;
              const nat2 = Object.prototype.isPrototypeOf;
              const r2 = [];
              for (let rep = 0; rep < 5; rep++) {
                r2.push(callIt(nat, { y: 1 }, "y"), callIt(nat2, Object.prototype, {}));
                if (rep === 1) nat.call = function () { return "own"; };
                if (rep === 2) Object.setPrototypeOf(nat2, { call() { return "custom"; } });
                if (rep === 3) { delete nat.call; }
              }
              out.push("override " + r2.map(desc).join(","));
              // Function.prototype.call replaced and restored.
              const origCall = Function.prototype.call;
              const r3 = [];
              for (let rep = 0; rep < 4; rep++) {
                r3.push(callIt(hasOwn, { z: 1 }, "z"));
                if (rep === 1) Function.prototype.call = function () { return "patched"; };
                if (rep === 2) Function.prototype.call = origCall;
              }
              out.push("patched " + r3.map(desc).join(","));
              // Accessor on Function.prototype for a new name.
              Object.defineProperty(Function.prototype, "zzq", { get() { return "getter:" + typeof this; }, configurable: true });
              const r4 = [];
              for (let rep = 0; rep < 3; rep++) r4.push(hasOwn.zzq, F.zzq, Math.min.zzq);
              delete Function.prototype.zzq;
              r4.push(hasOwn.zzq);
              out.push("acc " + r4.map(desc).join(","));
              // Hot loop.
              let hot = 0;
              const o = { b: 1 };
              for (let i = 0; i < 400; i++) {
                if (hasOwn.call(o, "b")) hot++;
                if (toStr.call(o) === "[object Object]") hot++;
                if (K.prototype === kp) hot++;
                if (Object.getPrototypeOf(new K()) === K.prototype) hot++;
              }
              out.push("hot " + hot);
              return out.join(";");
            })()
            """#
        let expected = #"protos o2 o1 o1 u u o0 u u o40 o13 u o12 f o4 |o2 o1 o1 u u o0 u u o40 o13 u o12 f o4 |o2 o1 o2 u u o0 u u o40 o13 u o12 f o4 |o2 o1 number:5 u u o0 u u o40 o13 u o12 f o4 ;same 200;calls boolean:true,o3,string:[object Array],number:6,number:5,string:AB,u,boolean:true,o3,string:[object Array],number:6,number:5,string:AB,u,boolean:true,o3,string:[object Array],number:6,number:5,string:AB,u;override boolean:true,boolean:true,boolean:true,boolean:true,string:own,boolean:true,string:own,string:custom,boolean:true,string:custom;patched boolean:true,boolean:true,string:patched,boolean:true;acc string:getter:function,string:getter:function,string:getter:function,string:getter:function,string:getter:function,string:getter:function,string:getter:function,string:getter:function,string:getter:function,u;hot 1600"#
        try expectInterpreterScriptMatches(script, expected: expected, moduleName: "fn_receiver_pics")
    }

    @Test("Array slice, concat, from, and includes fast paths follow species, holes, and iterator changes and match AOT, Node, and GC stress")
    func arrayCopyBuiltinsMatchNode() throws {
        let script = #"""
            (function () {
              const out = [];
              function show(a) {
                if (!Array.isArray(a)) return typeof a + ":" + String(a);
                let s = "[";
                for (let i = 0; i < a.length; i++) {
                  if (!(i in a)) { s += "_,"; continue; }
                  const v = a[i];
                  s += (Object.is(v, -0) ? "-0" : typeof v === "string" ? JSON.stringify(v) : Array.isArray(v) ? "arr" : typeof v === "function" ? "fn" : String(v)) + ",";
                }
                return s + "]" + (Object.getPrototypeOf(a) === Array.prototype ? "" : "!proto");
              }
              const ints = [1, 2, 3, 4, 5];
              const dbls = [1.5, -0, NaN, 2.25, 1e300];
              const mixed = [1, "a", null, undefined, true, { k: 1 }, 2.5, -0];
              const holey = [1, , 3];
              const empty = [];
              const sets = [ints, dbls, mixed, holey, empty];
              const bounds = [[], [1], [-2], [1, 3], [3, 1], [-10, 10], [0, -1], [NaN], [Infinity], [-Infinity, 2], [undefined, 2], [1.7, 3.2], [2, undefined]];
              for (let rep = 0; rep < 3; rep++) {
                const r = [];
                for (const a of sets) for (const b of bounds) r.push(show(a.slice(...b)));
                out.push("slice" + rep + " " + r.join(" "));
              }
              for (let rep = 0; rep < 3; rep++) {
                const r = [];
                r.push(show(ints.concat()), show(ints.concat(dbls)), show(dbls.concat(dbls)), show(dbls.concat(1, 2)), show(dbls.concat("x")));
                r.push(show(ints.concat([6], 7, "s", null, undefined, true)), show(empty.concat(empty, [], 1)), show(ints.concat(holey)), show(holey.concat(1)));
                r.push(show(mixed.concat(dbls)), show(dbls.concat(1.5, 2 ** 40)), show(ints.concat(Symbol.iterator === Symbol.iterator ? [Symbol.iterator.description] : 0)));
                r.push(show(ints.concat({ length: 1, 0: 9 })), show(ints.concat(function () {})), show(ints.concat(10n)));
                out.push("concat" + rep + " " + r.join(" "));
              }
              for (let rep = 0; rep < 3; rep++) {
                const r = [];
                for (const a of sets) r.push(show(Array.from(a)));
                r.push(show(Array.from(ints, (x) => x * 2)), show(Array.from("abc")), show(Array.from({ length: 2 })), show(Array.from(new Set([1, 1, 2]))));
                out.push("from" + rep + " " + r.join(" "));
              }
              for (let rep = 0; rep < 3; rep++) {
                const r = [];
                const probes = [1, 2.25, NaN, -0, 0, "a", "b", null, undefined, true, false, 1e300, "1"];
                for (const a of [ints, dbls, mixed, holey, empty, ["abc", "a" + "bc"]]) r.push(probes.map((p) => (a.includes(p) ? 1 : 0)).join(""));
                r.push(ints.includes(3, 3) ? 1 : 0, ints.includes(1, -5) ? 1 : 0, [10n].includes(10n) ? 1 : 0, ["ab" + "c"].includes("abc") ? 1 : 0);
                out.push("includes" + rep + " " + r.join(" "));
              }
              // Subclasses, species, and isConcatSpreadable change the results.
              class MyArr extends Array {}
              const my = MyArr.from([1, 2, 3]);
              out.push("sub " + show(my.slice(1)) + " " + (my.slice(1) instanceof MyArr) + " " + (my.concat([4]) instanceof MyArr) + " " + show(MyArr.from(ints)) + " " + (MyArr.from(ints) instanceof MyArr));
              const sp = [1, 2];
              const notSpread = [7, 8]; notSpread[Symbol.isConcatSpreadable] = false;
              const objSpread = { length: 2, 0: "x", 1: "y", [Symbol.isConcatSpreadable]: true };
              out.push("spread " + show(sp.concat(notSpread)) + " " + show(sp.concat(objSpread)));
              const seq = [];
              for (let rep = 0; rep < 6; rep++) {
                const a = [1, 2, 3];
                const s1 = a.slice(1), c1 = a.concat([9]);
                seq.push(show(s1) + (s1.constructor === Array ? "A" : "X") + show(c1) + (c1.tag || ""));
                if (rep === 1) Array.prototype[Symbol.isConcatSpreadable] = false;
                if (rep === 2) delete Array.prototype[Symbol.isConcatSpreadable];
                if (rep === 3) { a.constructor; Array.prototype.constructor = function Fake(n) { const r = new Array(n); r.tag = "fake"; return r; }; Array.prototype.constructor[Symbol.species] = Array.prototype.constructor; }
                if (rep === 4) Array.prototype.constructor = Array;
              }
              out.push("species " + seq.join(" "));
              const seq2 = [];
              const desc = Object.getOwnPropertyDescriptor(Array, Symbol.species);
              for (let rep = 0; rep < 4; rep++) {
                seq2.push(show([1, 2].slice(0)) + ([1, 2].slice(0).tag || "") + ([1].concat(2).tag || ""));
                if (rep === 1) Object.defineProperty(Array, Symbol.species, { get() { return function S(n) { const r = []; r.tag = "S" + n; return r; }; }, configurable: true });
                if (rep === 2) Object.defineProperty(Array, Symbol.species, desc);
              }
              out.push("species2 " + seq2.join(" "));
              const seq3 = [];
              for (let rep = 0; rep < 4; rep++) {
                seq3.push(show([1, , 3].slice(0)) + show([1, , 3].concat([4])) + show(Array.from([1, , 3])) + ([1, , 3].includes(undefined) ? "I" : "i"));
                if (rep === 1) Array.prototype[1] = "proto";
                if (rep === 2) delete Array.prototype[1];
              }
              out.push("holes " + seq3.join(" "));
              const seq4 = [];
              const origIter = Array.prototype[Symbol.iterator];
              for (let rep = 0; rep < 4; rep++) {
                seq4.push(show(Array.from([1, 2])));
                if (rep === 1) Array.prototype[Symbol.iterator] = function* () { yield "it"; };
                if (rep === 2) Array.prototype[Symbol.iterator] = origIter;
              }
              out.push("iter " + seq4.join(" "));
              // Large and hot.
              const big = []; for (let i = 0; i < 600; i++) big.push(i % 7 === 0 ? i + 0.5 : i);
              let hot = 0;
              for (let i = 0; i < 300; i++) {
                hot += big.slice(i, i + 3).length + ints.concat([i]).length + Array.from(ints).length + (big.includes(i) ? 1 : 0);
              }
              const bigCopy = big.slice();
              out.push("hot " + hot + " " + bigCopy.length + " " + bigCopy[7] + " " + big.concat(big).length + " " + Array.from(big)[599]);
              return out.join(";");
            })()
            """#
        let expected = #"slice0 [1,2,3,4,5,] [2,3,4,5,] [4,5,] [2,3,] [] [1,2,3,4,5,] [1,2,3,4,] [1,2,3,4,5,] [] [1,2,] [1,2,] [2,3,] [3,4,5,] [1.5,-0,NaN,2.25,1e+300,] [-0,NaN,2.25,1e+300,] [2.25,1e+300,] [-0,NaN,] [] [1.5,-0,NaN,2.25,1e+300,] [1.5,-0,NaN,2.25,] [1.5,-0,NaN,2.25,1e+300,] [] [1.5,-0,] [1.5,-0,] [-0,NaN,] [NaN,2.25,1e+300,] [1,"a",null,undefined,true,[object Object],2.5,-0,] ["a",null,undefined,true,[object Object],2.5,-0,] [2.5,-0,] ["a",null,] [] [1,"a",null,undefined,true,[object Object],2.5,-0,] [1,"a",null,undefined,true,[object Object],2.5,] [1,"a",null,undefined,true,[object Object],2.5,-0,] [] [1,"a",] [1,"a",] ["a",null,] [null,undefined,true,[object Object],2.5,-0,] [1,_,3,] [_,3,] [_,3,] [_,3,] [] [1,_,3,] [1,_,] [1,_,3,] [] [1,_,] [1,_,] [_,3,] [3,] [] [] [] [] [] [] [] [] [] [] [] [] [];slice1 [1,2,3,4,5,] [2,3,4,5,] [4,5,] [2,3,] [] [1,2,3,4,5,] [1,2,3,4,] [1,2,3,4,5,] [] [1,2,] [1,2,] [2,3,] [3,4,5,] [1.5,-0,NaN,2.25,1e+300,] [-0,NaN,2.25,1e+300,] [2.25,1e+300,] [-0,NaN,] [] [1.5,-0,NaN,2.25,1e+300,] [1.5,-0,NaN,2.25,] [1.5,-0,NaN,2.25,1e+300,] [] [1.5,-0,] [1.5,-0,] [-0,NaN,] [NaN,2.25,1e+300,] [1,"a",null,undefined,true,[object Object],2.5,-0,] ["a",null,undefined,true,[object Object],2.5,-0,] [2.5,-0,] ["a",null,] [] [1,"a",null,undefined,true,[object Object],2.5,-0,] [1,"a",null,undefined,true,[object Object],2.5,] [1,"a",null,undefined,true,[object Object],2.5,-0,] [] [1,"a",] [1,"a",] ["a",null,] [null,undefined,true,[object Object],2.5,-0,] [1,_,3,] [_,3,] [_,3,] [_,3,] [] [1,_,3,] [1,_,] [1,_,3,] [] [1,_,] [1,_,] [_,3,] [3,] [] [] [] [] [] [] [] [] [] [] [] [] [];slice2 [1,2,3,4,5,] [2,3,4,5,] [4,5,] [2,3,] [] [1,2,3,4,5,] [1,2,3,4,] [1,2,3,4,5,] [] [1,2,] [1,2,] [2,3,] [3,4,5,] [1.5,-0,NaN,2.25,1e+300,] [-0,NaN,2.25,1e+300,] [2.25,1e+300,] [-0,NaN,] [] [1.5,-0,NaN,2.25,1e+300,] [1.5,-0,NaN,2.25,] [1.5,-0,NaN,2.25,1e+300,] [] [1.5,-0,] [1.5,-0,] [-0,NaN,] [NaN,2.25,1e+300,] [1,"a",null,undefined,true,[object Object],2.5,-0,] ["a",null,undefined,true,[object Object],2.5,-0,] [2.5,-0,] ["a",null,] [] [1,"a",null,undefined,true,[object Object],2.5,-0,] [1,"a",null,undefined,true,[object Object],2.5,] [1,"a",null,undefined,true,[object Object],2.5,-0,] [] [1,"a",] [1,"a",] ["a",null,] [null,undefined,true,[object Object],2.5,-0,] [1,_,3,] [_,3,] [_,3,] [_,3,] [] [1,_,3,] [1,_,] [1,_,3,] [] [1,_,] [1,_,] [_,3,] [3,] [] [] [] [] [] [] [] [] [] [] [] [] [];concat0 [1,2,3,4,5,] [1,2,3,4,5,1.5,-0,NaN,2.25,1e+300,] [1.5,-0,NaN,2.25,1e+300,1.5,-0,NaN,2.25,1e+300,] [1.5,-0,NaN,2.25,1e+300,1,2,] [1.5,-0,NaN,2.25,1e+300,"x",] [1,2,3,4,5,6,7,"s",null,undefined,true,] [1,] [1,2,3,4,5,1,_,3,] [1,_,3,1,] [1,"a",null,undefined,true,[object Object],2.5,-0,1.5,-0,NaN,2.25,1e+300,] [1.5,-0,NaN,2.25,1e+300,1.5,1099511627776,] [1,2,3,4,5,"Symbol.iterator",] [1,2,3,4,5,[object Object],] [1,2,3,4,5,fn,] [1,2,3,4,5,10,];concat1 [1,2,3,4,5,] [1,2,3,4,5,1.5,-0,NaN,2.25,1e+300,] [1.5,-0,NaN,2.25,1e+300,1.5,-0,NaN,2.25,1e+300,] [1.5,-0,NaN,2.25,1e+300,1,2,] [1.5,-0,NaN,2.25,1e+300,"x",] [1,2,3,4,5,6,7,"s",null,undefined,true,] [1,] [1,2,3,4,5,1,_,3,] [1,_,3,1,] [1,"a",null,undefined,true,[object Object],2.5,-0,1.5,-0,NaN,2.25,1e+300,] [1.5,-0,NaN,2.25,1e+300,1.5,1099511627776,] [1,2,3,4,5,"Symbol.iterator",] [1,2,3,4,5,[object Object],] [1,2,3,4,5,fn,] [1,2,3,4,5,10,];concat2 [1,2,3,4,5,] [1,2,3,4,5,1.5,-0,NaN,2.25,1e+300,] [1.5,-0,NaN,2.25,1e+300,1.5,-0,NaN,2.25,1e+300,] [1.5,-0,NaN,2.25,1e+300,1,2,] [1.5,-0,NaN,2.25,1e+300,"x",] [1,2,3,4,5,6,7,"s",null,undefined,true,] [1,] [1,2,3,4,5,1,_,3,] [1,_,3,1,] [1,"a",null,undefined,true,[object Object],2.5,-0,1.5,-0,NaN,2.25,1e+300,] [1.5,-0,NaN,2.25,1e+300,1.5,1099511627776,] [1,2,3,4,5,"Symbol.iterator",] [1,2,3,4,5,[object Object],] [1,2,3,4,5,fn,] [1,2,3,4,5,10,];from0 [1,2,3,4,5,] [1.5,-0,NaN,2.25,1e+300,] [1,"a",null,undefined,true,[object Object],2.5,-0,] [1,undefined,3,] [] [2,4,6,8,10,] ["a","b","c",] [undefined,undefined,] [1,2,];from1 [1,2,3,4,5,] [1.5,-0,NaN,2.25,1e+300,] [1,"a",null,undefined,true,[object Object],2.5,-0,] [1,undefined,3,] [] [2,4,6,8,10,] ["a","b","c",] [undefined,undefined,] [1,2,];from2 [1,2,3,4,5,] [1.5,-0,NaN,2.25,1e+300,] [1,"a",null,undefined,true,[object Object],2.5,-0,] [1,undefined,3,] [] [2,4,6,8,10,] ["a","b","c",] [undefined,undefined,] [1,2,];includes0 1000000000000 0111100000010 1001110111000 1000000010000 0000000000000 0000000000000 0 1 1 1;includes1 1000000000000 0111100000010 1001110111000 1000000010000 0000000000000 0000000000000 0 1 1 1;includes2 1000000000000 0111100000010 1001110111000 1000000010000 0000000000000 0000000000000 0 1 1 1;sub [2,3,]!proto true true [1,2,3,4,5,]!proto true;spread [1,2,arr,] [1,2,"x","y",];species [2,3,]A[1,2,3,9,] [2,3,]A[1,2,3,9,] [2,3,]A[arr,arr,] [2,3,]A[1,2,3,9,] [2,3,]X[1,2,3,9,]fake [2,3,]A[1,2,3,9,];species2 [1,2,] [1,2,] [1,2,]S2S0 [1,2,];holes [1,_,3,][1,_,3,4,][1,undefined,3,]I [1,_,3,][1,_,3,4,][1,undefined,3,]I [1,"proto",3,][1,"proto",3,4,][1,"proto",3,]i [1,_,3,][1,_,3,4,][1,undefined,3,]I;iter [1,2,] [1,2,] ["it",] [1,2,];hot 4457 600 7.5 1200 599"#
        try expectInterpreterScriptMatches(script, expected: expected, moduleName: "array_copy_builtins")
    }

    @Test("Object.defineProperty plain descriptor reads keep spec order and redefinition rules and match AOT, Node, and GC stress")
    func definePropertyDescriptorsMatchNode() throws {
        let script = #"""
            (function () {
              const out = [];
              function d(o, k) {
                const x = Object.getOwnPropertyDescriptor(o, k);
                if (!x) return "none";
                return ("value" in x ? "v=" + String(x.value) : "g=" + typeof x.get + ",s=" + typeof x.set) + (x.writable ? "W" : "") + (x.enumerable ? "E" : "") + (x.configurable ? "C" : "");
              }
              function tryDef(o, k, desc) {
                try { Object.defineProperty(o, k, desc); return d(o, k); } catch (e) { return e.constructor.name; }
              }
              const descs = [
                { value: 1, enumerable: true, writable: true, configurable: true },
                { value: 2 },
                { enumerable: true },
                { get() { return 3; }, configurable: true },
                { set(v) {}, enumerable: 0 },
                { get: undefined, set: undefined },
                { value: 4, get() { return 1; } },
                { get: 5 },
                { set: "x" },
                { writable: 1, value: "s", enumerable: "", configurable: null },
                Object.assign(Object.create({ value: "inherited", enumerable: true }), { configurable: true }),
                Object.assign(Object.create(null), { value: "nullproto", writable: true }),
                (() => { const q = { configurable: true }; Object.defineProperty(q, "value", { get() { return "viaGetter"; }, enumerable: true }); return q; })(),
                new (class D { constructor() { this.value = "cls"; this.enumerable = true; } })(),
                [],
              ];
              for (let rep = 0; rep < 3; rep++) {
                const r = [];
                for (const ds of descs) r.push(tryDef({}, "x", ds));
                out.push("fresh" + rep + " " + r.join(" "));
              }
              // Redefinition rules.
              const r2 = [];
              for (let rep = 0; rep < 2; rep++) {
                const o = {};
                r2.push(tryDef(o, "a", { value: 1 }), tryDef(o, "a", { value: 1 }), tryDef(o, "a", { value: 2 }), tryDef(o, "a", { enumerable: true }));
                const p = { a: 1 };
                r2.push(tryDef(p, "a", { value: 5 }), tryDef(p, "a", { get() { return 6; } }), tryDef(p, "a", { value: 7, writable: false, configurable: false }), tryDef(p, "a", { value: 8 }));
                const ne = Object.preventExtensions({ b: 1 });
                r2.push(tryDef(ne, "c", { value: 1 }), tryDef(ne, "b", { value: 2 }));
                const arr = [1, 2, 3];
                r2.push(tryDef(arr, "length", { value: 1 }), String(arr), tryDef(arr, "5", { value: 9, enumerable: true }), arr.length, tryDef(arr, "foo", { value: "bar" }));
                const fn = function f() {};
                r2.push(tryDef(fn, "prototype", { value: 1 }), tryDef(fn, "q", { value: 1, enumerable: true }));
              }
              out.push("redef " + r2.join(" "));
              // Object.prototype gets a descriptor field: inherited fields must be read.
              const r3 = [];
              for (let rep = 0; rep < 4; rep++) {
                r3.push(tryDef({}, "z", { value: rep }));
                if (rep === 1) Object.prototype.enumerable = true;
                if (rep === 2) delete Object.prototype.enumerable;
              }
              out.push("protoField " + r3.join(" "));
              // Getter order on the descriptor (spec order: enumerable, configurable, value, writable, get, set).
              const order = [];
              const traced = {};
              for (const k of ["set", "get", "writable", "value", "configurable", "enumerable"]) {
                Object.defineProperty(traced, k, { get() { order.push(k); return k === "get" || k === "set" ? undefined : true; }, enumerable: true });
              }
              out.push("order " + tryDef({}, "t", traced) + " " + order.join(","));
              // Other entry points.
              const r4 = [];
              r4.push(Reflect.defineProperty(Object.freeze({}), "a", { value: 1 }), Reflect.defineProperty({}, "a", { value: 1 }));
              const dp = Object.defineProperties({}, { a: { value: 1, enumerable: true }, b: { get() { return 2; } } });
              r4.push(d(dp, "a"), d(dp, "b"), JSON.stringify(dp));
              const oc = Object.create({ base: 1 }, { own: { value: 3, writable: true } });
              r4.push(d(oc, "own"), oc.base);
              out.push("others " + r4.join(" "));
              // Hot loop like Babel's _defineProperty.
              let s = 0;
              for (let i = 0; i < 400; i++) {
                const o = {};
                Object.defineProperty(o, "x", { value: i, enumerable: true, writable: true, configurable: true });
                Object.defineProperty(o, "y", { value: 1 });
                s += o.x + o.y + Object.keys(o).length;
              }
              out.push("hot " + s);
              return out.join(";");
            })()
            """#
        let expected = #"fresh0 v=1WEC v=2 v=undefinedE g=function,s=undefinedC g=undefined,s=function g=undefined,s=undefined TypeError TypeError TypeError v=sW v=inheritedEC v=nullprotoW v=viaGetterC v=clsE v=undefined;fresh1 v=1WEC v=2 v=undefinedE g=function,s=undefinedC g=undefined,s=function g=undefined,s=undefined TypeError TypeError TypeError v=sW v=inheritedEC v=nullprotoW v=viaGetterC v=clsE v=undefined;fresh2 v=1WEC v=2 v=undefinedE g=function,s=undefinedC g=undefined,s=function g=undefined,s=undefined TypeError TypeError TypeError v=sW v=inheritedEC v=nullprotoW v=viaGetterC v=clsE v=undefined;redef v=1 v=1 TypeError TypeError v=5WEC g=function,s=undefinedEC v=7E TypeError TypeError v=2WEC v=1W 1 v=9E 6 v=bar v=1W v=1E v=1 v=1 TypeError TypeError v=5WEC g=function,s=undefinedEC v=7E TypeError TypeError v=2WEC v=1W 1 v=9E 6 v=bar v=1W v=1E;protoField v=0 v=1 v=2E v=3;order TypeError enumerable,configurable,value,writable,get,set;others false true v=1E g=function,s=undefined {"a":1} v=3W 1;hot 80600"#
        try expectInterpreterScriptMatches(script, expected: expected, moduleName: "define_property_desc")
    }

    @Test("Bound functions (calls, new, instanceof, name and length, prototypes, many arguments) match AOT, Node, and GC stress")
    func boundFunctionsMatchNode() throws {
        let script = #"""
            (function () {
              "use strict";
              const out = [];
              const show = (v) => typeof v === "function" ? "fn" : (typeof v === "symbol" ? "sym" : String(v));
              function add(a, b, c) { return [this === undefined ? "u" : show(this && this.tag), a, b, c].join("/"); }
              const o = { tag: "o" };
              // Calls, bound this, bound and call arguments.
              const b0 = add.bind(o), b1 = add.bind(o, 1), b2 = add.bind(undefined, 1, 2), b3 = add.bind(o, 1, 2, 3);
              out.push("calls " + [b0(), b0(7, 8, 9), b1(5), b1(5, 6, 7), b2(9), b3(4), b3()].join(" "));
              // Heap-double this and arguments, strings, objects as bound arguments.
              function kinds(a, b, c) { return [typeof this, show(this), show(a), show(b), show(c)].join(":"); }
              out.push("kinds " + [kinds.bind(1.5, 2.25, "s")(o), kinds.bind("t", null, undefined)(true), kinds.bind(o, [1, 2], 1e300)(-0)].join(" "));
              // name and length.
              function named(a, b, c, d) {}
              const anon = [function () {}][0];
              const lens = [named.bind(), named.bind(null, 1), named.bind(null, 1, 2, 3, 4, 5), anon.bind(), (() => 1).bind()];
              out.push("meta " + lens.map((f) => f.name + "#" + f.length).join(" "));
              const longLen = function () {}; Object.defineProperty(longLen, "length", { value: Infinity });
              const negLen = function () {}; Object.defineProperty(negLen, "length", { value: -Infinity });
              const strLen = function () {}; Object.defineProperty(strLen, "length", { value: "3" });
              const fracLen = function () {}; Object.defineProperty(fracLen, "length", { value: 4.7 });
              const noLen = function () {}; delete noLen.length;
              const symName = function () {}; Object.defineProperty(symName, "name", { value: Symbol("q") });
              out.push("lens " + [longLen.bind(null, 1).length, negLen.bind().length, strLen.bind().length, fracLen.bind(null, 1).length, noLen.bind().length, "[" + symName.bind().name + "]"].join(" "));
              const bb = named.bind(null, 1);
              out.push("bbname " + bb.bind().name + " " + bb.bind(null, 2).length);
              // Own properties, descriptors, prototype.
              const d = (k) => { const x = Object.getOwnPropertyDescriptor(b1, k); return x ? [show(x.value), x.writable, x.enumerable, x.configurable].join(",") : "none"; };
              out.push("own " + Object.getOwnPropertyNames(b1).join(",") + " | " + Reflect.ownKeys(b1).length + " | " + d("name") + " | " + d("length") + " | " + d("prototype"));
              out.push("proto " + [Object.getPrototypeOf(b1) === Function.prototype, b1.prototype === undefined, "prototype" in b1, typeof b1, b1.hasOwnProperty("name"), Object.keys(b1).length].join(","));
              out.push("str " + String(b1) + " " + Function.prototype.toString.call(b1));
              // Construction, instanceof, new.target.
              function P(x, y) { this.x = x; this.y = y; this.nt = new.target === P; }
              P.prototype.sum = function () { return this.x + this.y; };
              const BP = P.bind(null, 10);
              const p1 = new BP(5);
              out.push("ctor " + [p1.sum(), p1.nt, p1 instanceof P, p1 instanceof BP, Object.getPrototypeOf(p1) === P.prototype, BP.prototype === undefined].join(","));
              class K { constructor(a, b) { this.v = a * b; this.nt = new.target.name; } }
              const BK = K.bind(null, 3);
              const k1 = new BK(4);
              out.push("class " + [k1.v, k1.nt, k1 instanceof K, k1 instanceof BK].join(","));
              let threw;
              try { BK(1); threw = "no"; } catch (e) { threw = e.constructor.name; }
              out.push("classcall " + threw);
              try { new ((() => 1).bind())(); threw = "no"; } catch (e) { threw = e.constructor.name; }
              out.push("arrownew " + threw);
              try { new (o.m = function () {}.bind().bind())(); threw = "ok"; } catch (e) { threw = e.constructor.name; }
              out.push("bbnew " + threw);
              try { class Sub extends BK { constructor() { super(5); this.s = 1; } } threw = "no " + new Sub().v; } catch (e) { threw = e.constructor.name; }
              const BK2 = K.bind(null, 3); BK2.prototype = K.prototype;
              class Sub2 extends BK2 { constructor() { super(5); this.s = 1; } }
              const s2 = new Sub2();
              out.push("extends " + [threw, s2.v, s2.s, s2.nt, s2 instanceof K, s2 instanceof Sub2].join(","));
              out.push("reflect " + [Reflect.construct(BP, [1]).sum(), Reflect.construct(BP, [2], Object).constructor === P, Reflect.apply(b1, null, [2, 3])].join(","));
              // Bound of bound, call and apply on bound functions, bound natives.
              const bbb = add.bind(o, 1).bind({ tag: "ignored" }, 2).bind(null, 3);
              out.push("chain " + [bbb(), bbb.name, bbb.length, b1.call({ tag: "x" }, 8, 9), b1.apply(null, [8]), b0.call()].join(" "));
              const mx = Math.max.bind(null, 4);
              out.push("native " + [mx(1, 9), mx(), mx.name, mx.length, Array.prototype.join.bind([1, 2, 3])("-"), String.prototype.toUpperCase.bind("ab")()].join(" "));
              // Prototype changes affect only that bound function.
              const sp1 = add.bind(o), sp2 = add.bind(o);
              const marker = Object.create(Function.prototype, { mark: { value: "m" } });
              Object.setPrototypeOf(sp1, marker);
              out.push("setproto " + [sp1.mark, sp2.mark, sp1(1), Object.getPrototypeOf(sp2) === Function.prototype, add.bind(o).mark].join(","));
              const BPs = P.bind(null, 1); Object.setPrototypeOf(BPs, marker);
              out.push("setprotoctor " + [new BPs(2).sum(), BPs.mark].join(","));
              // Targets with a different prototype use the older representation.
              const odd = function (a) { return a * 2; }; Object.setPrototypeOf(odd, marker);
              const bOdd = odd.bind(null, 21);
              out.push("oddproto " + [bOdd(), bOdd.mark, Object.getPrototypeOf(bOdd) === marker].join(","));
              // Expandos, deletes, freezing.
              const ex = add.bind(o, 1);
              ex.extra = 5; delete ex.name;
              const fz = Object.freeze(add.bind(o, 2));
              out.push("mutate " + [ex(2), ex.extra, ex.name === "", Object.getOwnPropertyNames(ex).join("+"), fz(3), Object.isFrozen(fz), Object.isExtensible(fz)].join(","));
              Object.defineProperty(ex, "length", { value: 42 });
              out.push("redefine " + ex.length + " " + ex(7));
              // As callbacks, methods, getters.
              const scale = function (k, x) { return x * k + this.off; }.bind({ off: 1 }, 10);
              const holder = { m: add.bind(o, "m") };
              const gobj = {}; Object.defineProperty(gobj, "g", { get: function () { return this === undefined ? "u" : this.tag; }.bind({ tag: "bg" }) });
              out.push("cb " + [[1, 2, 3].map(scale).join("|"), holder.m("x"), gobj.g, [3, 1, 2].sort(function (a, b) { return a - b; }.bind()).join("")].join(","));
              // Exceptions pass through.
              const thrower = function (m) { throw new RangeError(m + this.tag); }.bind(o);
              try { thrower("bad-"); } catch (e) { out.push("throw " + e.constructor.name + ":" + e.message); }
              // Recursion through a bound function.
              let fact;
              const factImpl = function (n) { return n <= 1 ? this.base : n * fact(n - 1); };
              fact = factImpl.bind({ base: 1 });
              out.push("rec " + fact(10) + " " + fact(20));
              // Many bound arguments and many call arguments.
              const many = function () { let s = 0; for (let i = 0; i < arguments.length; i++) s += arguments[i]; return s + ":" + arguments.length; };
              const bargs = []; for (let i = 0; i < 300; i++) bargs.push(i);
              const bm = many.bind(null, ...bargs);
              out.push("many " + bm(...bargs) + " " + bm() + " " + many.bind(null, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10)(11, 12));
              // Proxy targets: observable order of the target's traps.
              const log = [];
              const prox = new Proxy(function pf(a, b) { return a + b; }, {
                getPrototypeOf(t) { log.push("gpo"); return Reflect.getPrototypeOf(t); },
                getOwnPropertyDescriptor(t, k) { log.push("gopd:" + String(k)); return Reflect.getOwnPropertyDescriptor(t, k); },
                get(t, k, r) { log.push("get:" + String(k)); return Reflect.get(t, k, r); },
              });
              const bpx = prox.bind(null, 1);
              out.push("proxy " + log.join(",") + " " + bpx(2) + " " + bpx.name + " " + bpx.length);
              // Many short-lived bound functions (garbage), with the results kept in a sum.
              let sum = 0;
              for (let i = 0; i < 600; i++) {
                const f = function (a, b) { return this.v + a + b; }.bind({ v: i }, i & 7);
                sum += f(1);
                if ((i % 100) === 0) sum += add.bind(o, i, 0.5)(1.25).length;
              }
              out.push("loop " + sum);
              // Targets with other prototypes and with own properties.
              async function af(a) { return a + this.v; }
              function* gf(a) { yield a + this.v; }
              const baf = af.bind({ v: 1 }, 2), bgf = gf.bind({ v: 3 }, 4);
              out.push("kinds2 " + [Object.getPrototypeOf(baf) === Object.getPrototypeOf(af), Object.getPrototypeOf(bgf) === Object.getPrototypeOf(gf), baf.name, bgf.name, bgf().next().value, typeof baf().then].join(","));
              const own = function ownName(a, b) { return a - b; }; own.extra = 1;
              const renamed = function r(a) { return a; }; Object.defineProperty(renamed, "name", { value: "zz" });
              class St { static name() { return "s"; } }
              out.push("own2 " + [own.bind(null, 9)(4), own.bind().name, renamed.bind().name, typeof St.bind().name, (function () {}).bind().name === "bound ", (() => 0).bind().length].join(","));
              const named2 = function n2(a, b, c) {};
              out.push("cache " + [named2.bind().name, named2.bind(null, 1).length, named2.bind().name === named2.bind().name].join(","));
              // Hot loop on one bound function.
              const hot = function (a) { return a + this.x; }.bind({ x: 1 });
              let h = 0; for (let i = 0; i < 2000; i++) h += hot(i & 1);
              out.push("hot " + h);
              return out.join(";");
            })()
            """#
        let expected = #"calls o/// o/7/8/9 o/1/5/ o/1/5/6 u/1/2/9 o/1/2/3 o/1/2/3;kinds number:1.5:2.25:s:[object Object] string:t:null:undefined:true object:[object Object]:1,2:1e+300:0;meta bound named#4 bound named#3 bound named#0 bound #0 bound #0;lens Infinity 0 0 3 0 [bound ];bbname bound bound named 2;own length,name | 2 | bound add,false,false,true | 2,false,false,true | none;proto true,true,false,function,true,0;str function () { [native code] } function () { [native code] };ctor 15,true,true,true,true,true;class 12,K,true,true;classcall TypeError;arrownew TypeError;bbnew ok;extends TypeError,15,1,Sub2,true,true;reflect 11,false,o/1/2/3;chain o/1/2/3 bound bound bound add 0 o/1/8/9 o/1/8/ o///;native 9 4 bound max 1 1-2-3 AB;setproto m,,o/1//,true,;setprotoctor 3,m;oddproto 42,m,true;mutate o/1/2/,5,true,length+extra,o/2/3/,true,false;redefine 42 o/1/7/;cb 11|21|31,o/m/x/,bg,123;throw RangeError:bad-o;rec 3628800 2432902008176640000;many 89700:600 44850:300 78:12;proxy get:bind,gpo,gopd:length,get:length,get:name 3 bound pf 1;loop 182482;kinds2 true,true,bound af,bound gf,7,function;own2 5,bound ownName,bound zz,string,true,0;cache bound n2,2,true;hot 3000"#
        try expectInterpreterScriptMatches(script, expected: expected, moduleName: "bound_functions")
    }

    @Test("for (let ...) loops make a fresh binding per iteration (body, test, update, continue, break, closures that write) and match AOT, Node, and GC stress")
    func forLetPerIterationBindingsMatchNode() throws {
        let script = #"""
            (function () {
              const out = [];
              const run = (fs) => fs.map((f) => f()).join(",");
              // Body closures see their own iteration's binding.
              const a = []; for (let i = 0; i < 4; i++) a.push(() => i);
              out.push("body " + run(a));
              // Closures in the test and the update see the binding of the iteration that ran them.
              const t = [], u = [];
              for (let i = 0; t.push(() => i), i < 3; u.push(() => i), i++) {}
              out.push("test " + run(t) + " update " + run(u));
              // Closures in the initializer keep the first binding.
              let fi;
              for (let i = 0, f = () => i; i < 3; i++) fi = f;
              out.push("init " + fi());
              // Body mutations are carried to the next iteration.
              const m = []; for (let i = 0; i < 10; i++) { m.push(() => i); i += 2; }
              out.push("mutate " + run(m));
              // continue still makes a fresh binding; break leaves the last one.
              const c = []; for (let i = 0; i < 6; i++) { if (i % 2) continue; c.push(() => i); }
              const b = []; let last; for (let i = 0; i < 6; i++) { b.push(() => i); if (i === 3) { last = () => i; break; } }
              out.push("continue " + run(c) + " break " + run(b) + " " + last());
              // Several bindings, destructuring, nested loops, closures that write.
              const d = []; for (let [x, y] = [0, 10]; x < 3; x++, y--) d.push(() => x + ":" + y);
              out.push("destructure " + run(d));
              const n = []; for (let i = 0; i < 2; i++) for (let j = 0; j < 2; j++) n.push(() => i * 10 + j);
              out.push("nested " + run(n));
              const w = []; for (let i = 0; i < 3; i++) { w.push(() => ++i); }
              out.push("write " + run(w) + " " + run(w));
              const setters = [], getters = [];
              for (let i = 0; i < 3; i++) { setters.push((v) => { i = v; }); getters.push(() => i); }
              setters[1](42);
              out.push("setget " + run(getters));
              // const and var heads, and loops without captures.
              const k = []; for (const q = 5; k.length < 2;) k.push(() => q);
              const v = []; for (var vi = 0; vi < 3; vi++) v.push(() => vi);
              let s = 0; for (let i = 0; i < 1000; i++) s += i;
              out.push("other " + run(k) + " " + run(v) + " " + s);
              // Labels.
              const l = []; outer: for (let i = 0; i < 3; i++) { for (let j = 0; j < 3; j++) { if (j === 1) continue outer; l.push(() => i + "" + j); } }
              out.push("label " + run(l));
              // A hot loop that creates closures.
              let total = 0; for (let i = 0; i < 2000; i++) { const f = () => i; total += f(); }
              out.push("hot " + total);
              return out.join(";");
            })()
            """#
        let expected = #"body 0,1,2,3;test 0,1,2,3 update 1,2,3;init 0;mutate 2,5,8,11;continue 0,2,4 break 0,1,2,3 3;destructure 0:10,1:9,2:8;nested 0,1,10,11;write 1,2,3 2,3,4;setget 0,42,2;other 5,5 3,3,3 499500;label 00,10,20;hot 1999000"#
        try expectInterpreterScriptMatches(script, expected: expected, moduleName: "for_let_bindings")

        // Top-level loops whose closures escape through globals use the AOT fast allocating loop,
        // which must give every iteration its own cell.
        let escaping = #"""
            let keep0 = null, keep1 = null;
            function closures(n) {
              let s = 0;
              for (let i = 0; i < n; i++) { const c = () => i & 3; if (c !== keep0) s += c(); keep1 = keep0; keep0 = c; }
              return s;
            }
            function counted(n) {
              let s = 0;
              for (let i = 0; i < n; i++) { const c = () => i + 1; s += c(); keep0 = c; }
              return s;
            }
            [closures(10), keep0(), keep1(), closures(300001), keep0(), keep1(), counted(200000), keep0()].join(",");
            """#
        try expectInterpreterScriptMatches(escaping, expected: "13,1,0,450000,0,3,20000100000,200000", moduleName: "for_let_escaping")
    }

    @Test("typeof tests, closures with captured values, update statements, and compound assignments match AOT, Node, and GC stress")
    func typeofClosureAndUpdateStatementsMatchNode() throws {
        // `typeof v === "name"` (both operand orders, !==, and in conditions) runs as one interpreter
        // superinstruction.
        let typeofScript = #"""
            (function () {
              const out = [];
              class K {}
              const vals = [undefined, null, true, 0, -0, 1.5, NaN, "", "s", Symbol("q"), 10n, {}, [], () => 1, function () {}, K, Math.max,
                new Proxy({}, {}), new Proxy(function () {}, {}), Object.create(null), new Date(0), /r/];
              const names = ["undefined", "object", "boolean", "number", "string", "symbol", "bigint", "function"];
              for (const v of vals) {
                let row = "";
                for (const n of names) {
                  // Value form (EQ), both operand orders, NEQ, and jump forms.
                  const a = typeof v === n, b = n === typeof v, c = typeof v !== n;
                  row += (a ? "1" : "0") + (b ? "1" : "0") + (c ? "1" : "0");
                }
                let lits = "";
                if (typeof v === "undefined") lits += "u";
                if (typeof v === "object") lits += "o";
                if (typeof v === "boolean") lits += "b";
                if (typeof v === "number") lits += "n";
                if (typeof v === "string") lits += "s";
                if (typeof v === "symbol") lits += "y";
                if (typeof v === "bigint") lits += "g";
                if (typeof v === "function") lits += "f";
                if (typeof v !== "function") lits += "!";
                if (typeof v === "nope") lits += "?";
                const isFn = typeof v === "function", notStr = typeof v !== "string";
                lits += (isFn ? "F" : "") + (notStr ? "" : "S") + (typeof v === "object" || typeof v === "function" ? "R" : "") + (typeof v === "number" && v > 0 ? "P" : "");
                out.push(row.replace(/0/g, "").length + lits);
              }
              // Undeclared globals and TDZ-free locals.
              out.push(typeof notDeclaredAnywhere === "undefined" ? "undecl" : "decl");
              // A hot loop over mixed values.
              let counts = [0, 0, 0, 0];
              for (let i = 0; i < 4000; i++) {
                const v = vals[i % vals.length];
                if (typeof v === "function") counts[0]++;
                else if (typeof v === "object") counts[1]++;
                else if (typeof v !== "number") counts[2]++;
                else counts[3]++;
              }
              out.push(counts.join("/"));
              return out.join(",");
            })()
            """#
        try expectInterpreterScriptMatches(typeofScript, expected: #"9u!,9o!R,9b!,9n!,9n!,9n!P,9n!,9s!S,9s!S,9y!,9g!,9o!R,9o!R,9fFR,9fFR,9fFR,9fFR,9o!R,9fFR,9o!R,9o!R,9o!R,undecl,909/1271/1092/728"#, moduleName: "typeof_tests")

        // Closures that capture values (the closure and its upvalue stores run as one superinstruction),
        // property stores, update statements, compound assignments with calls or writes to the target on
        // the right, unary reads of locals, and block lets without initializers.
        let statements = #"""
            (function () {
              const out = [];
              // Closures that capture several values, including doubles, strings, objects, and later-assigned cells.
              let sum = 0;
              const keep = [];
              for (let i = 0; i < 2000; i++) {
                const a = i, b = i * 0.5, c = "s" + (i & 7), d = { v: i }, e = i * 1e10;
                const f = () => a + b + c.length + d.v + e;
                if ((i & 63) === 0) keep.push(f);
                sum += f();
              }
              out.push(sum, keep.length, keep[3](), keep[keep.length - 1]());
              // Object literal stores after the closure handlers (fall-through regression).
              const objs = [];
              for (let i = 0; i < 50; i++) { const o = {}; o.x = 1; o.y = i; o.z = "k"; objs.push(o); }
              out.push(objs.reduce((s, o) => s + o.x + o.y + o.z.length, 0));
              // Decrement and increment statements on locals with number, string, and object values.
              let n = 10, s = "5", q = "x", m = { valueOf() { return 7; } }, big = 2 ** 31 - 1, neg = -(2 ** 31);
              n--; n--; s--; q--; m--; big++; neg--;
              let w = 3; w++; ++w; --w;
              out.push(n, s, typeof s, String(q), m, big, neg, w);
              let p1 = "5"; const r1 = p1++; let p2 = "5"; const r2 = p2--;
              out.push(r1, p1, r2, typeof r2, p2);
              // Compound assignment whose right side calls a function or assigns the target.
              let h = 1;
              const add = (v) => v * 2;
              for (let i = 0; i < 5; i++) h += add(i);
              let g = 1; g += (g = 10, 5);
              let g2 = 2; g2 *= ((g2) => g2 + 1)(4);
              let g3 = 3; g3 += [g3] = [100];
              let g4 = 4; g4 -= ({ g4 } = { g4: 40 }).g4;
              out.push(h, g, g2, g3, g4);
              // Unary reads of locals do not change the local.
              let u = 5; const nu = -u, pu = +u, bu = ~u, lu = !u, tu = typeof u;
              let us = "7"; const pus = +us;
              out.push(u, nu, pu, bu, lu, tu, us, typeof us, pus);
              // Block-scoped lets read before and after assignment.
              let acc = "";
              for (let i = 0; i < 3; i++) { let t; acc += String(t); t = i; acc += t; }
              { let z; acc += z === undefined ? "U" : "D"; }
              out.push(acc);
              return out.join(",");
            })()
            """#
        try expectInterpreterScriptMatches(statements, expected: #"19990000005001240,32,1920000000482,19840000004962,1325,8,4,number,NaN,6,2147483648,-2147483649,4,5,6,5,number,4,21,6,10,3100,-36,5,-5,5,-6,false,number,7,string,7,undefined0undefined1undefined2U"#, moduleName: "closure_update_statements")
    }

    @Test("Array forEach, map, filter, some, every, find, and findIndex (holes, arrays that change, exceptions, GC) match AOT, Node, and GC stress")
    func arrayIterationMethodsMatchNode() throws {
        // The interpreter runs these in C (ch_interp_array_iter) for arrays and plain closure
        // callbacks, and in Swift otherwise.
        let script = #"""
            (function () {
              const out = [];
              const show = (v) => Array.isArray(v) ? "[" + v.map(show).join(" ") + "]" : (v && typeof v === "object") ? "{" + Object.keys(v).map((k) => k + ":" + show(v[k])).join(",") + "}" : String(v);
              const ints = [1, 2, 3, 4, 5, 6, 7, 8, 9, 10];
              const dbl = [0.5, 1.5, -2.25, 1e300, NaN];
              const objs = [{ a: 1 }, { a: 2 }, { a: 3 }];
              // Basic results for each method, with 1-, 2-, and 3-parameter callbacks and `arguments`.
              out.push(show(ints.map((x) => x * 2)), show(ints.map((x, i) => x * i)), show(ints.map(function (x, i, a) { return a.length + arguments.length; })));
              out.push(show(ints.map(() => 0.1)), show(dbl.map((x) => x / 2)), show(objs.map((o) => o.a)), show(["a", "bb"].map((s) => s + s)));
              out.push(show(ints.filter((x) => x & 1)), show(objs.filter((o) => o.a > 1)), show(dbl.filter((x) => x > 0)), show([].filter(() => true)));
              let fe = 0; ints.forEach((x) => { fe += x; }); out.push(fe, String(ints.forEach(() => 1)));
              out.push(ints.some((x) => x > 9), ints.some((x) => x > 10), [].some(() => true), ints.every((x) => x > 0), ints.every((x) => x < 10), [].every(() => false));
              out.push(show(objs.find((o) => o.a === 2)), String(objs.find((o) => o.a === 9)), ints.findIndex((x) => x === 7), ints.findIndex((x) => x === 70));
              out.push(show([1, "s", null, undefined, 0, "", NaN, {}].filter((x) => x)), show([0, 1].map((x) => x ? "t" : 0n)));
              // thisArg, strict and sloppy callbacks.
              const ctx = { k: 5 };
              out.push(show(ints.map(function (x) { return x + this.k; }, ctx)), show([1].map(function () { "use strict"; return typeof this; })), show([1].map(function () { return this === globalThis; })));
              out.push(show([1].map(function () { "use strict"; return this; }, 7)), show([1].map(function () { return typeof this; }, 7)));
              // Holes and sparse arrays.
              const holes = [1, , 3, , 5];
              let seen = ""; holes.forEach((x, i) => { seen += i; });
              out.push(seen, show(holes.map((x) => x * 10)), holes.map((x) => x).length, 1 in holes.map((x) => x), show(holes.filter(() => true)));
              out.push(holes.findIndex((x) => x === undefined), String(holes.find((x) => x === undefined)), holes.some((x) => x === undefined), holes.every((x) => x !== undefined));
              // Callbacks that change the array they iterate.
              let log = "";
              const grow = [1, 2, 3]; grow.forEach((x) => { log += x; if (grow.length < 6) grow.push(x * 10); });
              const shrink = [1, 2, 3, 4, 5]; shrink.forEach((x) => { log += x; shrink.length = 2; });
              const del = [1, 2, 3, 4]; del.forEach((x, i) => { log += x; delete del[i + 1]; });
              const kinds = [1, 2, 3, 4]; kinds.forEach((x, i) => { log += x; kinds[i + 1] = 0.5 + i; });
              const toObj = [1, 2, 3]; toObj.forEach((x, i) => { log += typeof x; toObj[i + 1] = { v: i }; });
              out.push(log, show(grow), show(shrink), del.length, show(kinds), toObj.length);
              const acc = [1, 2, 3]; let accLog = "";
              acc.forEach((x, i) => { accLog += x; if (i === 0) Object.defineProperty(acc, 2, { get() { accLog += "G"; return 99; } }); });
              const exp = [1, 2, 3]; exp.forEach((x, i) => { accLog += x; exp.extra = i; });
              const protoHole = [1, , 3]; let ph = "";
              protoHole.forEach((x, i) => { ph += x; if (i === 0) Array.prototype[1] = "P"; });
              delete Array.prototype[1];
              out.push(accLog, ph, show(protoHole.map((x) => x)));
              const mm = [1, 2, 3]; out.push(show(mm.map((x, i, a) => { a[2] = 30; return x; })), show(mm.filter((x, i, a) => { a.pop(); return true; })));
              // Exceptions.
              let partial = 0;
              try { ints.forEach((x) => { partial += x; if (x === 4) throw new Error("stop" + x); }); } catch (e) { out.push(e.message, partial); }
              let kept = 1;
              try { kept = ints.map((x) => { if (x === 3) throw 7; return x; }); } catch (e) { out.push("caught " + e, kept); }
              try { ints.find(() => { null.x; }); } catch (e) { out.push(e instanceof TypeError); }
              // Nested and recursive iteration.
              out.push(show([[1, 2], [3]].map((r) => r.map((x) => x * x))), show([1, 2, 3].map((x) => [x].concat(ints.filter((y) => y < x)))));
              function rec(n) { return n === 0 ? 0 : [n].map((x) => x + rec(n - 1))[0]; }
              out.push(rec(20));
              // Callbacks that allocate (GC during the loop) and results that are objects or doubles.
              const big = []; for (let i = 0; i < 3000; i++) big.push(i);
              const mapped = big.map((x) => ({ x, s: "v" + x, d: x + 0.5, arr: [x, x] }));
              let chk = 0; for (const m of mapped) chk += m.x + m.s.length + m.d + m.arr[1];
              const filtered = mapped.filter((m) => m.x % 3 === 0);
              const dbls = big.map((x) => x * 1.5 + 0.25);
              out.push(chk, filtered.length, filtered[999].s, dbls[2999], show(mapped.find((m) => m.x === 1234)).length, mapped.findIndex((m) => m.s === "v2999"));
              // Callbacks that are not plain closures, and other receivers.
              out.push(show([1, 2].map(String)), show([1, 2].map(Math.sqrt)), show([1, 2].map(((x, y) => x + y).bind(null, 10))));
              class K {}
              try { [1].map(K); } catch (e) { out.push(e instanceof TypeError); }
              try { [1].forEach(5); } catch (e) { out.push(e instanceof TypeError); }
              out.push(show(Array.prototype.map.call({ length: 2, 0: "a", 1: "b" }, (x) => x + x)), show(Array.prototype.filter.call("abc", (c) => c !== "b")));
              class MyArr extends Array {}
              const my = MyArr.from([1, 2, 3]);
              out.push(my.map((x) => x) instanceof MyArr, my.filter(() => true) instanceof MyArr);
              const withProps = [1, 2, 3]; withProps.foo = 1;
              out.push(show(withProps.map((x) => x + 1)), withProps.some((x) => x === 3));
              const frozen = Object.freeze([4, 5]); out.push(show(frozen.map((x) => x)), frozen.every((x) => x > 3));
              async function af(x) { return x; }
              function* gf(x) { yield x; }
              out.push(ints.map(af)[0] instanceof Promise, ints.map(gf)[1].next().value);
              // arguments length and extra registers.
              out.push(show([5, 6].map(function () { return arguments.length + ":" + arguments[2].length; })), show([7].map((...r) => r.length)));
              return out.join("|");
            })()
            """#
        try expectInterpreterScriptMatches(script, expected: #"[2 4 6 8 10 12 14 16 18 20]|[0 2 6 12 20 30 42 56 72 90]|[13 13 13 13 13 13 13 13 13 13]|[0.1 0.1 0.1 0.1 0.1 0.1 0.1 0.1 0.1 0.1]|[0.25 0.75 -1.125 5e+299 NaN]|[1 2 3]|[aa bbbb]|[1 3 5 7 9]|[{a:2} {a:3}]|[0.5 1.5 1e+300]|[]|55|undefined|true|false|false|true|false|true|{a:2}|undefined|6|-1|[1 s {}]|[0 t]|[6 7 8 9 10 11 12 13 14 15]|[undefined]|[true]|[7]|[object]|024|[10  30  50]|5|false|[1 3 5]|1|undefined|false|true|123121310.51.52.5numberobjectobject|[1 2 3 10 20 30]|[1 2]|4|[1 0.5 1.5 2.5 3.5]|4|12G99123|1P3|[1  3]|[1 2 30]|[1 2]|stop4|10|caught 7|1|true|[[1 4] [9]]|[[1] [2 1] [3 1 2]]|210|13510890|1000|v2997|4498.75|41|2999|[1 2]|[1 1.4142135623730951]|[11 12]|true|true|[aa bb]|[a c]|true|true|[2 3 4]|true|[4 5]|true|true|2|[3:2 3:2]|[3]"#, moduleName: "array_iteration")
    }

    @Test("Closures that capture their own const binding and natives called with a Swift argument array match AOT, Node, and GC stress")
    func selfCapturingClosuresAndRootedNativeArgsMatchNode() throws {
        // AOT's fused closure allocation captures the new closure for `const f = () => f`, and
        // natives that convert their receiver before reading `args` see moved arguments.
        let script = #"""
            (function () {
              const out = [];
              const show = (v) => Array.isArray(v) ? "[" + v.map(show).join(" ") + "]" : String(v);
              out.push(show([1, [2, [3]]]));
              const fact = (n) => n <= 1 ? 1 : n * fact(n - 1);
              const self = () => typeof self;
              out.push(fact(10), self());
              let s = 0; const keep = [];
              for (let i = 0; i < 2000; i++) { const f = (n) => n > 0 ? f(n - 1) + i : 0; s += f(2); if (i % 500 === 0) keep.push(f); }
              out.push(s, keep.map((g) => g(1)).join(","));
              // Natives called through Function.prototype.call with a receiver that they convert to an object.
              const log = [];
              Array.prototype.forEach.call("abcdefgh", (c, i) => { log.push(i + c); });
              out.push(log.join(""), Array.prototype.map.call("xyz", (c) => c + c).join(""), Array.prototype.filter.call("abcabc", (c) => c !== "b").join(""));
              return out.join("|");
            })()
            """#
        try expectInterpreterScriptMatches(script, expected: #"[1 [2 [3]]]|3628800|function|3998000|0,500,1000,1500|0a1b2c3d4e5f6g7h|xxyyzz|acac"#, moduleName: "self_capture_rooted_args")
    }

    @Test("Babel-style classes with Reflect.construct, instanceof on functions with own properties, and Object.getPrototypeOf on functions match AOT, Node, and GC stress")
    func reflectConstructAndFunctionInstanceofMatchNode() throws {
        // Reflect.construct pushes an interpreter construct frame with newTarget, `instanceof` takes the C
        // path for constructors with own properties until a script defines Symbol.hasInstance, and a
        // constructor's own returned object keeps its prototype.
        let script = #"""
            (function () {
              const out = [];
              // Babel-style classes: instanceof on a closure with own properties, Reflect.construct with newTarget,
              // and Object.getPrototypeOf on closures.
              function _classCallCheck(inst, C) { if (!(inst instanceof C)) throw new TypeError("Cannot call a class as a function"); }
              function _callSuper(t, o, e) { o = Object.getPrototypeOf(o); return Reflect.construct(o, e || [], Object.getPrototypeOf(t).constructor); }
              function Base(x) { _classCallCheck(this, Base); this.x = x; this.nt = new.target === Derived ? "D" : new.target === Base ? "B" : "?"; }
              function Derived(x) { var _this; _classCallCheck(this, Derived); _this = _callSuper(this, Derived, [x, 7]); _this.y = 1; return _this; }
              Object.setPrototypeOf(Derived.prototype, Base.prototype); Object.setPrototypeOf(Derived, Base);
              let s = 0, nts = "";
              for (let i = 0; i < 3000; i++) {
                const d = new Derived(i & 3);
                s += d.x + d.y;
                if (i < 3) nts += d.nt + (d instanceof Derived) + (d instanceof Base) + (Object.getPrototypeOf(d) === Derived.prototype);
              }
              out.push(s, nts);
              out.push(Object.getPrototypeOf(Derived) === Base, Object.getPrototypeOf(Base) === Function.prototype);
              out.push(Object.getPrototypeOf(async function () {}) === Function.prototype, Object.getPrototypeOf(class {}) === Function.prototype);
              class K {} class L extends K {}
              out.push(Object.getPrototypeOf(L) === K, new L() instanceof L, new K() instanceof L, ({}) instanceof L, 5 instanceof L);
              // Reflect.construct: two-argument form, explicit object return, non-object newTarget.prototype,
              // holes in the argument list, array-like argument lists, too few arguments.
              function P(a, b) { this.sum = a + b; this.args = arguments.length; }
              const p2 = Reflect.construct(P, [3, 4]);
              out.push(p2.sum, p2.args, p2 instanceof P);
              function R() { this.ignored = 1; return { own: true }; }
              const r = Reflect.construct(R, [], P);
              out.push(r.own, Object.getPrototypeOf(r) === Object.prototype, r instanceof P);
              function N() {} N.prototype = 5;
              const n = Reflect.construct(P, [1, 2], N);
              out.push(n.sum, Object.getPrototypeOf(n) === Object.prototype);
              const h = Reflect.construct(P, [1, , 3]);
              out.push(h.sum, h.args);
              const al = Reflect.construct(P, { length: 2, 0: "a", 1: "b" });
              out.push(al.sum, al.args);
              try { Reflect.construct(P); out.push("no throw"); } catch (e) { out.push(e.constructor.name); }
              try { Reflect.construct(P, [], () => 1); out.push("no throw"); } catch (e) { out.push(e.constructor.name); }
              try { Reflect.construct(() => 1, []); out.push("no throw"); } catch (e) { out.push(e.constructor.name); }
              let thrown = 0;
              function T(v) { if (v) throw new RangeError("t"); this.v = 1; }
              for (let i = 0; i < 4; i++) { try { Reflect.construct(T, [i & 1], P); } catch (e) { thrown++; } }
              out.push(thrown);
              const many = []; for (let i = 0; i < 40; i++) many.push(i);
              function Many() { let t = 0; for (let i = 0; i < arguments.length; i++) t += arguments[i]; this.t = t; }
              out.push(Reflect.construct(Many, many, P).t);
              // A Proxy on the constructor's prototype chain sees the Symbol.hasInstance lookup.
              function Q() {}
              Object.setPrototypeOf(Q, new Proxy({}, { get(t, k, rcv) { return k === Symbol.hasInstance ? () => true : Reflect.get(t, k, rcv); } }));
              out.push(({}) instanceof Q, 1 instanceof Q);
              // A user Symbol.hasInstance on a closure with own properties (turns the C path off from here on).
              function U() {}
              U.tag = 1;
              out.push(({}) instanceof U, new U() instanceof U);
              Object.defineProperty(U, Symbol.hasInstance, { value: (v) => v === 42 });
              out.push(42 instanceof U, new U() instanceof U, new Derived(1) instanceof Derived);
              return out.join("|");
            })()
            """#
        try expectInterpreterScriptMatches(script, expected: #"7500|DtruetruetrueDtruetruetrueDtruetruetrue|true|true|false|true|true|true|false|false|false|7|2|true|true|true|false|3|true|NaN|3|ab|2|TypeError|TypeError|TypeError|2|780|true|true|false|true|true|false|true"#, moduleName: "reflect_construct")
    }

    @Test("Object.defineProperty data properties match AOT, Node, and GC stress")
    func defineDataPropertyMatchesNode() throws {
        // The C path adds default-attribute data properties to plain objects; other targets, attributes,
        // and descriptors keep the Swift path.
        let script = #"""
            (function () {
              const out = [];
              const desc = (o, k) => { const d = Object.getOwnPropertyDescriptor(o, k); return d ? [d.value, d.writable, d.enumerable, d.configurable].join(",") : "none"; };
              // Babel's _defineProperty helper, warm.
              function _defineProperty(obj, key, value) { Object.defineProperty(obj, key, { value: value, enumerable: true, configurable: true, writable: true }); return obj; }
              let s = 0;
              for (let i = 0; i < 2000; i++) {
                const o = {};
                _defineProperty(o, "x", i);
                _defineProperty(o, "y", { n: i });
                s += o.x + o.y.n + Object.keys(o).length;
              }
              out.push(s);
              // Other field orders and values.
              for (let i = 0; i < 3; i++) {
                const o = { a: 1 };
                Object.defineProperty(o, "b", { writable: true, value: i * 1.5, configurable: true, enumerable: true });
                Object.defineProperty(o, "c", { value: "s" + i, enumerable: true, configurable: true, writable: true });
                out.push(JSON.stringify(o), desc(o, "b"));
              }
              // Attributes that are not all true, and missing fields.
              for (let i = 0; i < 3; i++) {
                const o = {};
                Object.defineProperty(o, "x", { value: i, enumerable: false, configurable: true, writable: true });
                Object.defineProperty(o, "y", { value: i, enumerable: 1, configurable: true, writable: true });
                Object.defineProperty(o, "z", { value: i });
                out.push(desc(o, "x"), desc(o, "y"), desc(o, "z"), Object.keys(o).join(""));
              }
              // An existing property is redefined, not added.
              for (let i = 0; i < 3; i++) {
                const o = {};
                Object.defineProperty(o, "x", { value: 1, enumerable: true, configurable: true, writable: true });
                Object.defineProperty(o, "x", { value: 2, enumerable: true, configurable: true, writable: true });
                const f = {}; Object.defineProperty(f, "x", { value: 1 });
                try { Object.defineProperty(f, "x", { value: 3, enumerable: true, configurable: true, writable: true }); out.push("no throw"); } catch (e) { out.push(e.constructor.name); }
                out.push(desc(o, "x"), desc(f, "x"));
              }
              // A setter on the prototype chain is not called by a define.
              let setterCalls = 0;
              const proto = { set x(v) { setterCalls++; } };
              for (let i = 0; i < 3; i++) {
                const o = Object.create(proto);
                Object.defineProperty(o, "x", { value: i, enumerable: true, configurable: true, writable: true });
                out.push(desc(o, "x"));
              }
              out.push(setterCalls);
              // Non-extensible, frozen, and sealed targets.
              for (const make of [() => Object.preventExtensions({}), () => Object.freeze({}), () => Object.seal({ q: 1 })]) {
                try { Object.defineProperty(make(), "x", { value: 1, enumerable: true, configurable: true, writable: true }); out.push("no throw"); } catch (e) { out.push(e.constructor.name); }
              }
              // Primitive wrappers, arrays, functions, and the global object.
              const sw = new String("abc");
              try { Object.defineProperty(sw, "1", { value: "z", enumerable: true, configurable: true, writable: true }); out.push("no throw"); } catch (e) { out.push(e.constructor.name); }
              Object.defineProperty(sw, "5", { value: "z", enumerable: true, configurable: true, writable: true });
              const sw2 = new String("abcdefgh");
              try { Object.defineProperty(sw2, "5", { value: "z", enumerable: true, configurable: true, writable: true }); out.push("no throw"); } catch (e) { out.push(e.constructor.name); }
              out.push(sw[5], sw2[5]);
              const arr = [1, 2];
              Object.defineProperty(arr, "5", { value: 9, enumerable: true, configurable: true, writable: true });
              out.push(arr.length, arr[5]);
              function fn() {}
              Object.defineProperty(fn, "k", { value: 4, enumerable: true, configurable: true, writable: true });
              out.push(fn.k);
              Object.defineProperty(globalThis, "__dpGlobal", { value: 7, enumerable: true, configurable: true, writable: true });
              out.push(typeof __dpGlobal === "number" ? __dpGlobal : "missing");
              // Descriptors with an accessor field, a getter-valued field, or another prototype.
              const getterDesc = { get value() { return 11; }, enumerable: true, configurable: true, writable: true };
              const o1 = {}; Object.defineProperty(o1, "x", getterDesc); out.push(desc(o1, "x"));
              const o2 = {}; Object.defineProperty(o2, "x", { get() { return 12; }, enumerable: true, configurable: true }); out.push(o2.x);
              const protoDesc = Object.create({ enumerable: true }); protoDesc.value = 13; protoDesc.configurable = true; protoDesc.writable = true;
              const o3 = {}; Object.defineProperty(o3, "x", protoDesc); out.push(desc(o3, "x"));
              // Return value and symbol keys.
              const o4 = {};
              out.push(Object.defineProperty(o4, "r", { value: 1, enumerable: true, configurable: true, writable: true }) === o4);
              const sym = Symbol("s");
              Object.defineProperty(o4, sym, { value: 2, enumerable: true, configurable: true, writable: true });
              out.push(o4[sym]);
              // Long keys and objects with many properties (overflow slots).
              const big = {};
              for (let i = 0; i < 20; i++) Object.defineProperty(big, "property_name_" + i, { value: i, enumerable: true, configurable: true, writable: true });
              out.push(Object.keys(big).length, big.property_name_19);
              // Object.prototype gets a `get` field: descriptors now inherit it.
              Object.prototype.get = function () { return 99; };
              const o5 = {};
              try { Object.defineProperty(o5, "x", { value: 1, enumerable: true, configurable: true, writable: true }); out.push("no throw"); } catch (e) { out.push(e.constructor.name); }
              delete Object.prototype.get;
              const o6 = {}; Object.defineProperty(o6, "x", { value: 5, enumerable: true, configurable: true, writable: true }); out.push(desc(o6, "x"));
              return out.join("|");
            })()
            """#
        try expectInterpreterScriptMatches(script, expected: #"4002000|{"a":1,"b":0,"c":"s0"}|0,true,true,true|{"a":1,"b":1.5,"c":"s1"}|1.5,true,true,true|{"a":1,"b":3,"c":"s2"}|3,true,true,true|0,true,false,true|0,true,true,true|0,false,false,false|y|1,true,false,true|1,true,true,true|1,false,false,false|y|2,true,false,true|2,true,true,true|2,false,false,false|y|TypeError|2,true,true,true|1,false,false,false|TypeError|2,true,true,true|1,false,false,false|TypeError|2,true,true,true|1,false,false,false|0,true,true,true|1,true,true,true|2,true,true,true|0|TypeError|TypeError|TypeError|TypeError|TypeError|z|f|6|9|4|7|11,true,true,true|12|13,true,true,true|true|2|20|19|TypeError|5,true,true,true"#, moduleName: "define_property")
    }

    @Test("String() and template literal ToString match AOT, Node, and GC stress")
    func stringConversionMatchesNode() throws {
        // The C path formats integers below 2^53 and passes strings through; other values keep the Swift path.
        let script = #"""
            (function () {
              const out = [];
              const vals = [0, -0, 7, -7, 42, 1e6, 123456789, -2147483648, 2147483648, 4294967296, 9007199254740991, -9007199254740991,
                9007199254740992, 2 ** 60, 1e21, 1.5, -0.25, 1e-7, NaN, Infinity, -Infinity, "str", "", true, false, null, undefined,
                { toString() { return "obj"; } }, [1, [2, 3]], Symbol("d")];
              for (const v of vals) out.push(String(v));
              out.push(String(), String.call(null, 12), String.apply(null, [-3]));
              for (const v of vals) { if (typeof v !== "symbol") out.push(`<${v}>`); }
              let s = 0, t = "";
              for (let i = -500; i < 500; i++) { s += String(i).length + `${i}px`.length; if ((i & 127) === 0) t += String(i * 1000003) + `${i / 4}`; }
              out.push(s, t);
              const sObj = new String(5);
              out.push(typeof sObj, sObj.length, String(sObj), String(5) === "5", typeof String(5));
              return out.join("|");
            })()
            """#
        try expectInterpreterScriptMatches(script, expected: #"0|0|7|-7|42|1000000|123456789|-2147483648|2147483648|4294967296|9007199254740991|-9007199254740991|9007199254740992|1152921504606847000|1e+21|1.5|-0.25|1e-7|NaN|Infinity|-Infinity|str||true|false|null|undefined|obj|1,2,3|Symbol(d)||12|-3|<0>|<0>|<7>|<-7>|<42>|<1000000>|<123456789>|<-2147483648>|<2147483648>|<4294967296>|<9007199254740991>|<-9007199254740991>|<9007199254740992>|<1152921504606847000>|<1e+21>|<1.5>|<-0.25>|<1e-7>|<NaN>|<Infinity>|<-Infinity>|<str>|<>|<true>|<false>|<null>|<undefined>|<obj>|<1,2,3>|8564|-384001152-96-256000768-64-128000384-3200128000384322560007686438400115296|object|1|5|true|string"#, moduleName: "to_string")
    }

    @Test("Derived class construction matches AOT, Node, and GC stress")
    func derivedClassConstructionMatchesNode() throws {
        // Derived class constructors run as interpreter construct frames with `this` undefined until
        // super() binds it; returning a non-object, or no super() call, throws in the caller.
        let script = #"""
            (function () {
              const out = [];
              class Pt { constructor(x) { this.x = x; this.nt = new.target.name; } get dbl() { return this.x * 2; } }
              class Sub extends Pt { constructor(x) { super(x); } }
              class Sub2 extends Sub { constructor(x, y) { super(x + 1); this.y = y; } }
              class Sub3 extends Sub2 {}
              let s = 0, t = "";
              for (let i = 0; i < 3000; i++) {
                const a = new Sub(i & 3);
                const b = new Sub2(i & 7, 2);
                const c = new Sub3(1, i & 1);
                s += a.x + b.x + b.y + c.x + c.y + a.dbl;
                if (i < 2) t += a.nt + b.nt + c.nt + (a instanceof Sub) + (b instanceof Pt) + (c instanceof Sub2) + (Object.getPrototypeOf(c) === Sub3.prototype);
              }
              out.push(s, t);
              // Class fields after super(), and in the base class.
              class F0 { a = 1; constructor() { this.b = this.a + 1; } }
              class F1 extends F0 { c = this.b + 1; constructor(v) { super(); this.d = v; } }
              for (let i = 0; i < 3; i++) { const f = new F1(i); out.push([f.a, f.b, f.c, f.d].join(",")); }
              // Explicit object return, undefined return, and primitive return.
              class R1 extends Pt { constructor() { super(1); return { own: 1 }; } }
              class R2 extends Pt { constructor() { super(2); return undefined; } }
              class R3 extends Pt { constructor() { super(3); return 5; } }
              class R4 extends Pt { constructor() { return { noSuper: true }; } }
              class R5 extends Pt { constructor() { } }
              class R6 extends Pt { constructor() { if (false) super(1); return; } }
              for (let i = 0; i < 3; i++) {
                const r1 = new R1(); out.push(r1.own, r1 instanceof R1, r1.x);
                const r2 = new R2(); out.push(r2.x, r2 instanceof R2);
                try { new R3(); out.push("no throw"); } catch (e) { out.push(e.constructor.name); }
                const r4 = new R4(); out.push(r4.noSuper);
                try { new R5(); out.push("no throw"); } catch (e) { out.push(e.constructor.name); }
                try { new R6(); out.push("no throw"); } catch (e) { out.push(e.constructor.name); }
              }
              // super() inside an arrow function, and an exception thrown by the base constructor.
              class A1 extends Pt { constructor(v) { const f = () => super(v * 10); f(); this.after = this.x + 1; } }
              for (let i = 0; i < 3; i++) { const a = new A1(i); out.push(a.x, a.after); }
              class Thrower { constructor(v) { if (v) throw new RangeError("v"); this.ok = 1; } }
              class T1 extends Thrower { constructor(v) { super(v); this.after = 1; } }
              let caught = 0;
              for (let i = 0; i < 6; i++) { try { const t1 = new T1(i & 1); out.push(t1.ok + t1.after); } catch (e) { caught++; out.push(e instanceof RangeError); } }
              out.push(caught);
              // Builtin base classes.
              class E1 extends Error { constructor(m) { super(m); this.code = 7; } }
              class Arr extends Array { sum() { return this.reduce((a, b) => a + b, 0); } }
              class M1 extends Map { constructor() { super([[1, 2]]); } }
              for (let i = 0; i < 3; i++) {
                const e = new E1("m" + i); out.push(e.message, e.code, e instanceof E1, e instanceof Error);
                const ar = new Arr(); ar.push(1, 2, i); out.push(ar.sum(), ar.length, ar instanceof Arr, Array.isArray(ar));
                const m = new M1(); out.push(m.get(1), m instanceof M1);
              }
              // new.target in the base, Reflect.construct with a derived target, and a derived newTarget.
              class NT extends Pt { constructor() { super(1); this.ntSub = new.target === NT; } }
              class NT2 extends NT {}
              for (let i = 0; i < 3; i++) {
                const n1 = new NT(); const n2 = new NT2();
                out.push(n1.ntSub, n2.ntSub, n2.nt);
                const r = Reflect.construct(Sub, [9], Sub2); out.push(r.x, r instanceof Sub2, r.nt);
                const r2 = Reflect.construct(NT, [], NT2); out.push(r2 instanceof NT2, r2.ntSub);
              }
              // Function-style base and dynamic superclass.
              function FB(v) { this.v = v; }
              FB.prototype.get2 = function () { return this.v * 2; };
              class FD extends FB { constructor(v) { super(v + 1); } }
              const mk = (B) => class extends B { constructor() { super(5); this.k = 1; } };
              for (let i = 0; i < 3; i++) {
                const fd = new FD(i); out.push(fd.get2(), fd instanceof FB);
                const X = mk(i & 1 ? Pt : FB); const x = new X(); out.push(x.k, x.x === undefined ? x.v : x.x);
              }
              // Calling a class constructor without new.
              try { Sub(1); out.push("no throw"); } catch (e) { out.push(e.constructor.name); }
              // Deep recursion through derived constructors.
              class Deep extends Pt { constructor(n) { super(n); this.next = n > 0 ? new Deep(n - 1) : null; } }
              let d = new Deep(30), depth = 0; while (d) { depth++; d = d.next; } out.push(depth);
              // A getter that throws inside a derived constructor after super(), caught outside.
              class G extends Pt { constructor() { super(1); this.y = this.boom; } get boom() { throw new TypeError("boom"); } }
              try { new G(); } catch (e) { out.push(e.message); }
              return out.join("|");
            })()
            """#
        try expectInterpreterScriptMatches(script, expected: #"40500|SubSub2Sub3truetruetruetrueSubSub2Sub3truetruetruetrue|1,2,3,0|1,2,3,1|1,2,3,2|1|false||2|true|TypeError|true|ReferenceError|ReferenceError|1|false||2|true|TypeError|true|ReferenceError|ReferenceError|1|false||2|true|TypeError|true|ReferenceError|ReferenceError|0|1|10|11|20|21|2|true|2|true|2|true|3|m0|7|true|true|3|3|true|true|2|true|m1|7|true|true|4|3|true|true|2|true|m2|7|true|true|5|3|true|true|2|true|true|false|NT2|9|true|Sub2|true|false|true|false|NT2|9|true|Sub2|true|false|true|false|NT2|9|true|Sub2|true|false|2|true|1|5|4|true|1|5|6|true|1|5|TypeError|31|boom"#, moduleName: "derived_ctor")
    }

    @Test("super property reads and method calls match AOT, Node, and GC stress")
    func superPropertyAccessMatchesNode() throws {
        // `super.x` reads own data properties of the home object's prototype in C, and `super.m()` calls
        // the method with CALL_THIS; changes to the parent prototype must be seen at once.
        let script = #"""
            (function () {
              const out = [];
              class Pt { constructor(x) { this.x = x; } m(a) { return this.x + (a | 0); } get gx() { return this.x * 10; } set sx(v) { this.x = v; } static sm() { return "S" + this.name; } }
              class Sub extends Pt {
                constructor(x) { super(x); }
                m(a) { return super.m(a) + 1; }
                g() { return super.gx; }
                s(v) { super.sx = v; return this.x; }
                k(key) { return super[key]; }
                static sm() { return super.sm() + "!"; }
                gp() { return super.gpm ? super.gpm() : "none"; }
                miss() { return super.nothing; }
              }
              const sub = new Sub(3);
              let s = 0;
              for (let i = 0; i < 2000; i++) { s += sub.m(i & 3) + sub.g() + (sub.k("x") === undefined ? 2 : 0) + (sub.k("m") === Pt.prototype.m ? 1 : 0); }
              out.push(s, sub.s(4), sub.x, Sub.sm(), sub.gp(), sub.miss());
              // Method replaced, deleted, redefined as a getter, and a grandparent method.
              const orig = Pt.prototype.m;
              for (let i = 0; i < 3; i++) out.push(sub.m(1));
              Pt.prototype.m = function (a) { return 100 + a; };
              for (let i = 0; i < 3; i++) out.push(sub.m(1));
              delete Pt.prototype.m;
              try { sub.m(1); out.push("no throw"); } catch (e) { out.push(e.constructor.name); }
              Object.prototype.m = function () { return "objproto" + (this === sub); };
              for (let i = 0; i < 3; i++) out.push(sub.m(1));
              delete Object.prototype.m;
              Object.defineProperty(Pt.prototype, "m", { get() { const self = this; return function () { return "getter" + (self === sub); }; }, configurable: true });
              for (let i = 0; i < 3; i++) out.push(sub.m(1));
              Object.defineProperty(Pt.prototype, "m", { value: orig, writable: true, configurable: true });
              for (let i = 0; i < 3; i++) out.push(sub.m(2));
              class GP { gpm() { return "gp" + this.x; } }
              Object.setPrototypeOf(Pt.prototype, GP.prototype);
              for (let i = 0; i < 3; i++) out.push(sub.gp());
              // Another parent prototype.
              class Other { m(a) { return "other" + a; } }
              Object.setPrototypeOf(Sub.prototype, Other.prototype);
              for (let i = 0; i < 3; i++) out.push(sub.m(i));
              Object.setPrototypeOf(Sub.prototype, null);
              try { sub.m(1); out.push("no throw"); } catch (e) { out.push(e.constructor.name); }
              // Object literals with super, and a proxy as the parent.
              const base = { hi() { return "hi" + this.n; }, val: 7 };
              const lit = { __proto__: base, n: 2, hi() { return super.hi() + "/" + super.val; } };
              for (let i = 0; i < 3; i++) out.push(lit.hi());
              const prox = new Proxy({ hi() { return "proxied" + this.n; } }, { get(t, k, r) { return k === "val" ? "pv" : Reflect.get(t, k, r); } });
              Object.setPrototypeOf(lit, prox);
              for (let i = 0; i < 3; i++) out.push(lit.hi());
              // Many shapes of the parent prototype, and long keys.
              class LK { a_very_long_method_name_here() { return "long"; } }
              class LK2 extends LK { f() { return super.a_very_long_method_name_here() + super["a_very_long_method_name_here"](); } }
              const lk = new LK2();
              for (let i = 0; i < 3; i++) out.push(lk.f());
              for (let i = 0; i < 20; i++) LK.prototype["extra" + i] = i;
              for (let i = 0; i < 3; i++) out.push(lk.f());
              // Symbol keys and numeric keys.
              const sym = Symbol("q");
              class SY { [sym]() { return "sym"; } 5() { return "five"; } }
              class SY2 extends SY { f() { return super[sym]() + super[5]() + super["5"](); } }
              for (let i = 0; i < 3; i++) out.push(new SY2().f());
              return out.join("|");
            })()
            """#
        try expectInterpreterScriptMatches(script, expected: #"77000|4|4|SSub!|none||6|6|6|102|102|102|TypeError|objprototrue1|objprototrue1|objprototrue1|gettertrue1|gettertrue1|gettertrue1|7|7|7|gp4|gp4|gp4|other01|other11|other21|TypeError|hi2/7|hi2/7|hi2/7|proxied2/pv|proxied2/pv|proxied2/pv|longlong|longlong|longlong|longlong|longlong|longlong|symfivefive|symfivefive|symfivefive"#, moduleName: "super_props")
    }

    @Test("Method lookups on functions with own properties match AOT, Node, and GC stress")
    func functionPrototypeMethodLookupMatchesNode() throws {
        // `fn.call` / `fn.apply` on functions with own properties use CH_PIC_FN_PROTO_INLINE entries,
        // which must miss after the function or Function.prototype changes.
        let script = #"""
            (function () {
              const out = [];
              class K { m(a, b) { return (this ? this.v : 0) + a + b; } static s() { return 1; } }
              const m = K.prototype.m;
              const self = { v: 10 };
              function plain(a) { return a * 2; }
              plain.tag = "t"; // own properties
              const fns = [m, K.s, plain, function () { return 5; }, (x) => x];
              let s = 0;
              for (let i = 0; i < 3000; i++) {
                s += m.apply(self, [1, 2]) + m.call(self, 3, 4) + K.s.call(null) + plain.apply(null, [i & 7]) + fns[i % 5].call(null, 1, 1);
              }
              out.push(s, m.name, K.s.name, plain.tag, typeof m.bind(self));
              // Function.prototype.call replaced, then restored.
              const origCall = Function.prototype.call;
              Function.prototype.call = function () { return "patched"; };
              for (let i = 0; i < 3; i++) out.push(m.call(self, 1, 1), plain.call(null, 1));
              Function.prototype.call = origCall;
              for (let i = 0; i < 3; i++) out.push(m.call(self, 1, 1), plain.call(null, 1));
              // An own `call` shadows Function.prototype.call, then is deleted.
              plain.call = function () { return "own"; };
              for (let i = 0; i < 3; i++) out.push(plain.call(null, 1));
              delete plain.call;
              for (let i = 0; i < 3; i++) out.push(plain.call(null, 1));
              // Another prototype for one function.
              const fakeProto = { call() { return "fake"; }, apply() { return "fakeapply"; } };
              Object.setPrototypeOf(plain, fakeProto);
              for (let i = 0; i < 3; i++) out.push(plain.call(null, 1), plain.apply(null, [1]));
              Object.setPrototypeOf(plain, Function.prototype);
              for (let i = 0; i < 3; i++) out.push(plain.call(null, 1));
              // Function.prototype.call as an accessor, then deleted.
              Object.defineProperty(Function.prototype, "call", { get() { return () => "getter"; }, configurable: true });
              for (let i = 0; i < 3; i++) out.push(m.call(self, 1, 1));
              delete Function.prototype.call;
              for (let i = 0; i < 3; i++) { try { m.call(self, 1, 1); out.push("no throw"); } catch (e) { out.push(e.constructor.name); } }
              Object.defineProperty(Function.prototype, "call", { value: origCall, writable: true, configurable: true });
              for (let i = 0; i < 3; i++) out.push(m.call(self, 2, 2));
              // Static methods and inherited static methods on classes.
              class P { static hello() { return "hello" + this.name; } }
              class C extends P {}
              for (let i = 0; i < 3; i++) out.push(C.hello(), P.hello(), C.hello.call(P));
              return out.join("|");
            })()
            """#
        try expectInterpreterScriptMatches(script, expected: #"120600|m|s|t|function|patched|patched|patched|patched|patched|patched|12|2|12|2|12|2|own|own|own|2|2|2|fake|fakeapply|fake|fakeapply|fake|fakeapply|2|2|2|getter|getter|getter|TypeError|TypeError|TypeError|14|14|14|helloC|helloP|helloP|helloC|helloP|helloP|helloC|helloP|helloP"#, moduleName: "fn_proto_pic")
    }

    @Test("typeof of script-level lexical names matches AOT, Node, and GC stress")
    func typeofScriptLexicalMatchesNode() throws {
        // `typeof x` for a top-level let / const / class of the same script compiles to GET_GLOBAL and
        // TYPEOF: the TDZ still throws, and inner bindings still shadow the name.
        let script = #"""
            const out = [];
            function early() { try { return typeof later; } catch (e) { return e.constructor.name; } }
            function earlyFn() { try { return typeof LaterClass; } catch (e) { return e.constructor.name; } }
            out.push(early(), earlyFn());
            let later = 5;
            class LaterClass {}
            const str = "s";
            let fnv = () => 1;
            let undef;
            out.push(early(), earlyFn());
            function kernel() { let s = 0; for (let i = 0; i < 3000; i++) { if (typeof str === "string") s++; if (typeof fnv === "function") s++; if (typeof undef === "undefined") s++; } return s; }
            out.push(kernel());
            function shadow(str) { return typeof str; }
            out.push(shadow(1), shadow());
            function inner() { const later = "x"; return (() => typeof later)(); }
            out.push(inner());
            out.push(typeof notDeclaredAnywhere, typeof globalThis.str, typeof LaterClass);
            later = undefined; out.push(early());
            later = null; out.push(early());
            later = {}; out.push(early());
            out.join("|")
            """#
        try expectInterpreterScriptMatches(script, expected: #"ReferenceError|ReferenceError|number|function|9000|number|undefined|string|undefined|undefined|function|undefined|object|object"#, moduleName: "typeof_lex")
    }

    @Test("JS getters and setters match AOT, Node, and GC stress")
    func accessorFramesMatchNode() throws {
        // The interpreter runs plain-closure getters and setters as frames (ChVmState.accessorFnVals);
        // a setter's result is not used, and exceptions reach the caller's handlers.
        let script = #"""
            (function () {
              const out = [];
              class Pt {
                constructor(x) { this.x = x; }
                get gx() { return this.x * 2; }
                set sx(v) { this.x = v + 1; }
                get args() { return arguments.length; }
                set argsSet(v) { this.n = arguments.length; }
                get thrower() { throw new RangeError("get"); }
                set thrower(v) { throw new TypeError("set" + v); }
                get deep() { return this.gx + this.gx; }
                set chain(v) { this.sx = v; this.y = this.gx; }
                set retval(v) { return 99; }
              }
              const pt = new Pt(3);
              let s = 0;
              for (let i = 0; i < 3000; i++) {
                pt.sx = i & 3;
                s += pt.gx + pt.x + pt.deep;
                const r = (pt.retval = i);
                s += r === i ? 1 : 0;
              }
              out.push(s, pt.args, (pt.argsSet = 1, pt.n));
              // Exceptions from getters and setters reach the caller's handlers.
              let caught = "";
              for (let i = 0; i < 3; i++) {
                try { pt.thrower; } catch (e) { caught += e.constructor.name; }
                try { pt.thrower = i; } catch (e) { caught += e.message; }
              }
              out.push(caught);
              // Nested setters and getters, and a getter that calls itself many times.
              pt.chain = 5; out.push(pt.x, pt.y);
              class Rec { constructor(n) { this.n = n; } get depth() { return this.n <= 0 ? 0 : 1 + new Rec(this.n - 1).depth; } }
              out.push(new Rec(30).depth);
              // Object literal accessors, sloppy and strict getters, `this` for primitives via Object.defineProperty.
              const lit = { _v: 1, get v() { return this._v; }, set v(x) { this._v = x * 10; } };
              for (let i = 0; i < 3; i++) { lit.v = i; out.push(lit.v); }
              Object.defineProperty(Number.prototype, "twice", { get() { return typeof this === "object" ? "boxed" : this * 2; }, configurable: true });
              out.push((21).twice);
              Object.defineProperty(String.prototype, "strictTwice", { get: function () { "use strict"; return typeof this; }, configurable: true });
              out.push("s".strictTwice);
              // A getter replaced by a data property, a setter removed, and accessors that are bound or native.
              Object.defineProperty(Pt.prototype, "gx", { value: 42, configurable: true, writable: true });
              for (let i = 0; i < 3; i++) out.push(pt.gx);
              Object.defineProperty(Pt.prototype, "gx", { get: function () { return "re" + this.x; }.bind({ x: "bound" }), configurable: true });
              for (let i = 0; i < 3; i++) out.push(pt.gx);
              Object.defineProperty(Pt.prototype, "gx", { get: Object.prototype.valueOf, configurable: true });
              out.push(pt.gx === pt);
              Object.defineProperty(Pt.prototype, "sx", { get() { return "noset"; }, configurable: true });
              pt.sx = 7; out.push(pt.sx, pt.x);
              // Class getters on a derived class, inherited through two levels, and a static getter.
              class D extends Pt { get dx() { return super.x === undefined ? this.x * 3 : -1; } static get sg() { return "static" + this.name; } }
              class E extends D {}
              const e = new E(4);
              for (let i = 0; i < 3; i++) out.push(e.dx, E.sg, D.sg);
              // Getters and setters with many parameters, a generator-like class method, and async getters are not allowed.
              const many = { set m(v) { this.got = [v, arguments.length].join(); } };
              many.m = 1; out.push(many.got);
              // Getters that allocate a lot (GC while the getter frame is active).
              const alloc = { get big() { const a = []; for (let i = 0; i < 200; i++) a.push({ i }); return a.length + a[199].i; } };
              let t = 0; for (let i = 0; i < 200; i++) t += alloc.big; out.push(t);
              return out.join("|");
            })()
            """#
        try expectInterpreterScriptMatches(script, expected: #"55500|0|1|RangeErrorset0RangeErrorset1RangeErrorset2|6|12|30|0|10|20|boxed|string|42|42|42|rebound|rebound|rebound|true|noset|8|12|staticE|staticD|12|staticE|staticD|12|staticE|staticD|1,1|79800"#, moduleName: "accessor_frames")
    }

    @Test("for-of and array destructuring steps match AOT, Node, and GC stress")
    func iteratorStepSuperinstructionsMatchNode() throws {
        // The interpreter fuses the iterator step that the compiler emits for for-of and array
        // destructuring (CH_XOP_ITER_STEP*), with no result object for array iterators; every other
        // iterator, a patched next(), holes, and arrays that change while iterated keep their behavior.
        let script = #"""
            (function () {
              const out = [];
              const arr = [1, 2.5, "s", null, undefined, { k: 1 }, -0, NaN, 2 ** 40];
              const dbl = [0.5, 1.5, -0, NaN, 1e300];
              let s = "";
              for (let i = 0; i < 300; i++) { for (const x of arr) if (i === 0) s += String(x) + ","; for (const d of dbl) if (i === 0) s += Object.is(d, -0) + ":" + d + ","; }
              out.push(s);
              // Destructuring: declarations, assignments, defaults, holes, rest, nesting.
              let t = 0;
              for (let i = 0; i < 300; i++) {
                const [a, b] = arr; const [, , c = "dflt", ...rest] = [1, 2];
                let p, q; [p, q] = dbl;
                const [[n1], [n2, n3 = 9]] = [[i], [2]];
                t += a + (b > 2 ? 1 : 0) + (c === "dflt" ? 1 : 0) + rest.length + (Object.is(q, 1.5) ? 1 : 0) + n1 + n2 + n3;
              }
              out.push(t);
              // Arrays that change while iterated: push, shrink, holes, and a patched iterator.
              const grow = [1, 2, 3]; let g = 0;
              for (const x of grow) { g += x; if (grow.length < 6) grow.push(x * 10); }
              out.push(g, grow.join());
              const shrink = [1, 2, 3, 4, 5]; let h = "";
              for (const x of shrink) { h += x; shrink.length = 3; }
              out.push(h);
              const holes = [1, , 3]; let hs = "";
              for (const x of holes) hs += String(x);
              Array.prototype[1] = "P";
              for (const x of holes) hs += String(x);
              delete Array.prototype[1];
              out.push(hs);
              // break, continue, return, throw inside for-of (iterator close), labeled loops.
              let bc = 0;
              outer: for (const x of [1, 2, 3, 4]) { for (const y of [10, 20, 30]) { if (y === 20) continue; if (x === 3) continue outer; if (x === 4) break outer; bc += x * y; } }
              out.push(bc);
              function firstBig(a) { for (const x of a) if (x > 2) return x; return -1; }
              out.push(firstBig([1, 2, 5, 7]), firstBig([]));
              try { for (const x of [1, 2]) { if (x === 2) throw new Error("e" + x); } } catch (e) { out.push(e.message); }
              // Iterator protocol changes: custom next on the array iterator prototype, Symbol.iterator override.
              const ArrayIterProto = Object.getPrototypeOf([][Symbol.iterator]());
              const origNext = ArrayIterProto.next;
              let calls = 0;
              ArrayIterProto.next = function () { calls++; return origNext.call(this); };
              let sum = 0; for (const x of [1, 2, 3]) sum += x;
              const [d1, d2] = [7, 8];
              ArrayIterProto.next = origNext;
              out.push(sum, calls, d1 + d2);
              const custom = [1, 2, 3]; custom[Symbol.iterator] = function* () { yield "a"; yield "b"; };
              let cs = ""; for (const x of custom) cs += x; const [e1] = custom; out.push(cs, e1);
              // Strings, Maps, Sets, typed arrays, keys/entries iterators, and arguments.
              let str = ""; for (const ch of "héllo") str += ch + "."; out.push(str);
              let mp = ""; for (const [k, v] of new Map([["a", 1], ["b", 2]])) mp += k + v; out.push(mp);
              let ta = 0; for (const x of new Int32Array([5, 6])) ta += x; out.push(ta);
              let ks = ""; for (const k of ["x", "y"].keys()) ks += k; for (const [k, v] of ["x", "y"].entries()) ks += k + v; out.push(ks);
              (function () { let as = 0; for (const a of arguments) as += a; out.push(as); })(1, 2, 3);
              // Closures capture a fresh binding each iteration.
              const fns = []; for (const x of [1, 2, 3]) fns.push(() => x); out.push(fns.map(f => f()).join());
              // Large arrays of objects (GC during the loop).
              const objs = []; for (let i = 0; i < 2000; i++) objs.push({ i });
              let os = 0; for (const o of objs) { os += o.i; const tmp = [o, { o }]; os += tmp.length; } out.push(os);
              return out.join("|");
            })()
            """#
        try expectInterpreterScriptMatches(script, expected: #"1,2.5,s,null,undefined,[object Object],0,NaN,1099511627776,false:0.5,false:1.5,true:0,false:NaN,false:1e+300,|49350|66|1,2,3,10,20,30|123|1undefined31P3|120|5|-1|e2|6|6|15|ab|a|h.é.l.l.o.|a1b2|11|010x1y|6|1,2,3|2003000"#, moduleName: "iter_step")
    }

    @Test("String and integer concatenation matches AOT, Node, and GC stress")
    func stringIntegerConcatMatchesNode() throws {
        // `s + n` and `n + s` for an inline string and an integral number build the string in C
        // (ch_concat_str_int); fractions, large numbers, -0, non-ASCII strings, lone surrogates, and
        // lengths past the 256-byte limit keep the generic path's results.
        let script = ##"""
            (function () {
              const out = [];
              // Warm loop: string + int, int + string, compound assignment, template literals.
              let s = 0, acc = "";
              const o = {};
              for (let i = -3000; i < 3000; i++) {
                const a = "k" + (i & 7), b = (i % 13) + "v", c = `t${i}`;
                s += a.length + b.length + c.length;
                o[a] = (o[a] | 0) + 1;
                if ((i & 1023) === 0) acc += i + ",";
              }
              out.push(s, Object.keys(o).sort().join(""), o.k3, acc);
              // Edge values: -0, large integers, 2^53 boundary, fractions, NaN, infinities, exponents.
              const nums = [0, -0, 1, -1, 7, 10, 99, 100, -100, 2147483647, -2147483648, 4294967296, 9007199254740991, -9007199254740991,
                9007199254740992, -9007199254740992, 1e21, 1e20, 123456789012345680000, 0.5, -1.5, 1 / 3, NaN, Infinity, -Infinity, 5e-7, 1e-6];
              for (const n of nums) out.push("x" + n, n + "y", "" + n, n + "");
              // Strings that are not plain ASCII, empty strings, lone surrogates.
              const strs = ["", "é", "日本", "\ud83d", "\ude00", "a\ud83d", "😀"];
              const units = (x) => { const u = []; for (let j = 0; j < x.length; j++) u.push(x.charCodeAt(j)); return u.join("."); };
              for (const t of strs) { const r = t + 12, l = -34 + t, w = (t + 0) + "\ude00"; out.push(units(r), r.length, units(l), l.length, units(w), w.length); }
              // Lengths near the 256-byte limit.
              for (const len of [250, 251, 252, 253, 254, 255, 256, 257, 300]) {
                const base = "z".repeat(len);
                const r = base + 123456, l = -98765 + base;
                out.push(r.length, l.length, r.slice(-8), l.slice(0, 8), r === "z".repeat(len) + "123456");
              }
              // Order of evaluation and mixed chains.
              out.push(1 + 2 + "a", "a" + 1 + 2, 1 + "a" + 2, "a" + (1 + 2), true + "a", null + "b", undefined + "c");
              // Results used as property keys and compared with literals.
              const m = new Map();
              for (let i = 0; i < 50; i++) { const k = "key" + (i % 5); m.set(k, (m.get(k) || 0) + i); }
              out.push([...m.entries()].join(";"), ("p" + 1) === "p1", ("p" + 10) < ("p" + 9), JSON.stringify({ ["q" + 4]: 1 }));
              // Many allocations so concat results move through GC.
              const keep = [];
              for (let i = 0; i < 20000; i++) { const t = "item-" + i; if (i % 997 === 0) keep.push(t); }
              out.push(keep.join(","));
              return out.join("|");
            })()
            """##
        try expectInterpreterScriptMatches(script, expected: ##"58934|k0k1k2k3k4k5k6k7|750|-2048,-1024,0,1024,2048,|x0|0y|0|0|x0|0y|0|0|x1|1y|1|1|x-1|-1y|-1|-1|x7|7y|7|7|x10|10y|10|10|x99|99y|99|99|x100|100y|100|100|x-100|-100y|-100|-100|x2147483647|2147483647y|2147483647|2147483647|x-2147483648|-2147483648y|-2147483648|-2147483648|x4294967296|4294967296y|4294967296|4294967296|x9007199254740991|9007199254740991y|9007199254740991|9007199254740991|x-9007199254740991|-9007199254740991y|-9007199254740991|-9007199254740991|x9007199254740992|9007199254740992y|9007199254740992|9007199254740992|x-9007199254740992|-9007199254740992y|-9007199254740992|-9007199254740992|x1e+21|1e+21y|1e+21|1e+21|x100000000000000000000|100000000000000000000y|100000000000000000000|100000000000000000000|x123456789012345680000|123456789012345680000y|123456789012345680000|123456789012345680000|x0.5|0.5y|0.5|0.5|x-1.5|-1.5y|-1.5|-1.5|x0.3333333333333333|0.3333333333333333y|0.3333333333333333|0.3333333333333333|xNaN|NaNy|NaN|NaN|xInfinity|Infinityy|Infinity|Infinity|x-Infinity|-Infinityy|-Infinity|-Infinity|x5e-7|5e-7y|5e-7|5e-7|x0.000001|0.000001y|0.000001|0.000001|49.50|2|45.51.52|3|48.56832|2|233.49.50|3|45.51.52.233|4|233.48.56832|3|26085.26412.49.50|4|45.51.52.26085.26412|5|26085.26412.48.56832|4|55357.49.50|3|45.51.52.55357|4|55357.48.56832|3|56832.49.50|3|45.51.52.56832|4|56832.48.56832|3|97.55357.49.50|4|45.51.52.97.55357|5|97.55357.48.56832|4|55357.56832.49.50|4|45.51.52.55357.56832|5|55357.56832.48.56832|4|256|256|zz123456|-98765zz|true|257|257|zz123456|-98765zz|true|258|258|zz123456|-98765zz|true|259|259|zz123456|-98765zz|true|260|260|zz123456|-98765zz|true|261|261|zz123456|-98765zz|true|262|262|zz123456|-98765zz|true|263|263|zz123456|-98765zz|true|306|306|zz123456|-98765zz|true|3a|a12|1a2|a3|truea|nullb|undefinedc|key0,225;key1,235;key2,245;key3,255;key4,265|true|true|{"q4":1}|item-0,item-997,item-1994,item-2991,item-3988,item-4985,item-5982,item-6979,item-7976,item-8973,item-9970,item-10967,item-11964,item-12961,item-13958,item-14955,item-15952,item-16949,item-17946,item-18943,item-19940"##, moduleName: "str_int_concat")
    }

    @Test("String.prototype.split matches AOT, Node, and GC stress")
    func stringSplitMatchesNode() throws {
        // String.prototype.split on an ASCII string with a non-empty ASCII string separator and no limit
        // runs in C (CH_NATIVE_FAST_STR_SPLIT); every other separator, a limit, non-ASCII strings, more
        // than 4,096 pieces, and a user override keep the Swift builtin's results.
        let script = ##"""
            (function () {
              const out = [];
              const show = (a) => JSON.stringify(a);
              // Warm loop with GC pressure.
              const str = "hello world, this is a string";
              let s = 0;
              const keep = [];
              for (let i = 0; i < 20000; i++) {
                const parts = str.split(" ");
                s += parts.length + parts[i % parts.length].length;
                if (i % 4999 === 0) keep.push(parts);
              }
              out.push(s, show(keep));
              // Separators: one char, several chars, repeated, at the ends, longer than the string, equal to it.
              const cases = [["a,b,c", ","], [",a,,b,", ","], ["aaa", "aa"], ["aaaa", "aa"], ["abcabcab", "ab"], ["ab", "abc"], ["ab", "ab"],
                ["", ","], ["", "x"], ["x", "x"], ["a::b::::c", "::"], ["no separators here", "#"], ["  lead and trail  ", " "],
                ["a\nb\r\nc", "\n"], ["k=v&k2=v2&", "&"], ["1.2.3.4", "."], ["path/to/some/file.txt", "/"]];
              for (const [t, sep] of cases) {
                const r = t.split(sep);
                out.push(show(r), r.length, Array.isArray(r), Object.getPrototypeOf(r) === Array.prototype);
              }
              // Cases that take the generic path: empty, undefined, missing, regexp, numbers, limits, objects.
              out.push(show("a,b".split("")), show("a,b".split(undefined)), show("a,b".split()), show("a1b2c".split(/\d/)));
              out.push(show("1a1b1".split(1)), show("a,b,c".split(",", 2)), show("a,b,c".split(",", undefined)), show("a,b,c".split(",", 0)));
              out.push(show(new String("x y").split(" ")), show(String.prototype.split.call(12345, 3)), show("a b".split({ toString() { return " "; } })));
              out.push(show("a b".split({ [Symbol.split](str, lim) { return ["custom", str, lim]; } })));
              // Strings that are not ASCII.
              out.push(show("é,日本,😀".split(",")), show("a😀b😀c".split("😀")), show("aéb".split("é")), show("a,b".split("é")));
              // Many pieces (past the 4,096 limit too) and long pieces.
              const many = "x,".repeat(5000);
              const mr = many.split(",");
              out.push(mr.length, mr[4999], mr[5000] === "");
              const some = "y;".repeat(1000).split(";");
              out.push(some.length, some.join("").length);
              const long = ("z".repeat(300) + "|").repeat(4).split("|");
              out.push(long.length, long.map((p) => p.length).join(","));
              // The result is an ordinary array: push, sort, and keys.
              const arr = "c b a".split(" ");
              arr.push("d"); arr.sort();
              const o = {}; for (const k of "p q r p".split(" ")) o[k] = (o[k] | 0) + 1;
              out.push(show(arr), show(o), "a-b".split("-").map((x) => x + x).join("+"));
              // A user override of split is called instead.
              const saved = String.prototype.split;
              String.prototype.split = function (sep) { return ["over", String(this), sep]; };
              out.push(show("q r".split(" ")));
              String.prototype.split = saved;
              out.push(show("q r".split(" ")));
              return out.join("|");
            })()
            """##
        try expectInterpreterScriptMatches(script, expected: ##"200003|[["hello","world,","this","is","a","string"],["hello","world,","this","is","a","string"],["hello","world,","this","is","a","string"],["hello","world,","this","is","a","string"],["hello","world,","this","is","a","string"]]|["a","b","c"]|3|true|true|["","a","","b",""]|5|true|true|["","a"]|2|true|true|["","",""]|3|true|true|["","c","c",""]|4|true|true|["ab"]|1|true|true|["",""]|2|true|true|[""]|1|true|true|[""]|1|true|true|["",""]|2|true|true|["a","b","","c"]|4|true|true|["no separators here"]|1|true|true|["","","lead","and","trail","",""]|7|true|true|["a","b\r","c"]|3|true|true|["k=v","k2=v2",""]|3|true|true|["1","2","3","4"]|4|true|true|["path","to","some","file.txt"]|4|true|true|["a",",","b"]|["a,b"]|["a,b"]|["a","b","c"]|["","a","b",""]|["a","b"]|["a","b","c"]|[]|["x","y"]|["12","45"]|["a","b"]|["custom","a b",null]|["é","日本","😀"]|["a","b","c"]|["a","b"]|["a,b"]|5001|x|true|1001|1000|5|300,300,300,300,0|["a","b","c","d"]|{"p":2,"q":1,"r":1}|aa+bb|["over","q r"," "]|["q","r"]"##, moduleName: "str_split")
    }

    @Test("Map and Set operations match AOT, Node, and GC stress")
    func mapSetTablesMatchNode() throws {
        // Map.prototype.get/set/has and Set.prototype.has/add run in C on the backing's ChCollTable
        // (CH_NATIVE_FAST_MAP_* / SET_*). Object, function, and symbol keys need current address
        // hashes after GCs; BigInt keys, new object keys, full tables, subclasses with overrides, own
        // properties, wrong receivers, and patched methods take the Swift path.
        let script = ##"""
            (function () {
              const out = [];
              const show = (m) => JSON.stringify([...m].map((e) => Array.isArray(e) ? e.map(String) : String(e)));
              // Warm loops: string and number keys, get/set/has, growth past several capacities.
              const m = new Map();
              let s = 0;
              for (let i = 0; i < 5000; i++) {
                const k = "k" + (i % 700);
                m.set(k, (m.get(k) || 0) + i);
                if (m.has(i % 900)) s += 1;
                m.set(i % 900, i);
                s += m.get("k" + (i % 50)) & 7;
              }
              out.push(s, m.size, m.get("k3"), m.get(899), m.get("k700"), m.has("k699"), m.has(900));
              // Key kinds: -0 and +0, NaN, doubles, booleans, null, undefined, strings that look like numbers.
              const kinds = new Map();
              const keys = [0, -0, NaN, 0 / 0, 1.5, -1.5, 1e300, true, false, null, undefined, "", "0", "NaN", "é", "日本", "\ud83d"];
              for (let r = 0; r < 3; r++) for (let i = 0; i < keys.length; i++) kinds.set(keys[i], i + r * 100);
              out.push(kinds.size, keys.map((k) => kinds.get(k)).join(","), kinds.has(-0), Object.is([...kinds.keys()][0], 0));
              // Object, function, symbol, and BigInt keys, with many allocations so that the GC moves the keys.
              const objKeys = [];
              for (let i = 0; i < 300; i++) objKeys.push(i % 3 === 0 ? { i } : i % 3 === 1 ? function () { return i; } : Symbol("s" + i));
              const om = new Map(), os = new Set();
              for (let i = 0; i < objKeys.length; i++) { om.set(objKeys[i], i); os.add(objKeys[i]); }
              let found = 0, junk = [];
              for (let round = 0; round < 40; round++) {
                for (let j = 0; j < 200; j++) junk.push({ a: j, b: [j, j + 1], c: "x" + j });
                if (junk.length > 2000) junk = [];
                for (let i = 0; i < objKeys.length; i += 7) {
                  if (om.get(objKeys[i]) === i) found++;
                  if (os.has(objKeys[i])) found++;
                  om.set(objKeys[i], i);
                }
                const fresh = { round };
                om.set(fresh, round); os.add(fresh);
                if (om.get(fresh) === round && os.has(fresh)) found++;
              }
              out.push(found, om.size, os.size, om.has({}), os.has(function () {}));
              const big = new Map([[1n, "one"], [2n ** 70n, "big"]]);
              big.set(1n, "uno");
              out.push(big.get(1n), big.get(2n ** 70n), big.has(3n), big.size, new Set([1n, 1n, 2n]).size);
              // Deletes, clear, and iteration order with appends during iteration.
              const d = new Map([["a", 1], ["b", 2], ["c", 3]]);
              d.delete("b"); d.set("d", 4); d.set("b", 5);
              const seen = [];
              d.forEach((v, k) => { seen.push(k + v); if (k === "a") d.set("e", 6); if (k === "c") d.delete("d"); });
              out.push(seen.join(""), show(d), d.size);
              d.clear(); d.set("z", 1); d.set("y", 2);
              out.push(show(d), d.get("z"), d.has("a"));
              const st = new Set(["x", "y"]);
              for (const v of st) { if (v === "x") st.add("w"); }
              st.delete("y"); st.add("y"); st.add("x");
              out.push(show(st), st.size, st.has("w"), st.has("v"));
              // Sets: numbers and strings, chaining, size.
              const ss = new Set();
              for (let i = 0; i < 3000; i++) ss.add(i % 400).add("s" + (i % 300));
              let hits = 0;
              for (let i = 0; i < 1000; i++) if (ss.has(i) || ss.has("s" + i)) hits++;
              out.push(ss.size, hits, m.set("q", 1) === m, ss.add(1) === ss);
              // Subclasses, own properties, wrong receivers, and overrides.
              class MyMap extends Map { get(k) { return "my:" + super.get(k); } }
              const mm = new MyMap([["a", 1]]);
              mm.set("b", 2);
              out.push(mm.get("a"), mm.has("b"), Map.prototype.get.call(mm, "b"), mm instanceof Map);
              class MySet extends Set {}
              const ms = new MySet([1, 2]); ms.add(3);
              out.push(ms.has(3), ms.size);
              const withProp = new Map([["k", 1]]); withProp.extra = true; withProp.set("k2", 2);
              out.push(withProp.get("k2"), withProp.has("k"));
              for (const [fn, recv] of [[Map.prototype.get, new Set()], [Set.prototype.has, new Map()], [Map.prototype.set, {}], [Set.prototype.add, new WeakSet()], [Map.prototype.has, null]]) {
                try { fn.call(recv, 1); out.push("no throw"); } catch (e) { out.push(e.constructor.name); }
              }
              const wm = new WeakMap(); const wk = {}; wm.set(wk, 1); out.push(wm.get(wk), wm.has({}));
              const saved = Map.prototype.get;
              Map.prototype.get = function (k) { return "patched:" + k; };
              out.push(m.get("k1"));
              Map.prototype.get = saved;
              out.push(m.get("k1"));
              // Map.groupBy and a Map built from entries with duplicate keys.
              const g = Map.groupBy([1, 2, 3, 4, 5, 6], (x) => (x % 3 === 0 ? "three" : x % 2 ? "odd" : "even"));
              out.push(show(g), new Map([["a", 1], ["a", 2]]).get("a"));
              return out.join("|");
            })()
            """##
        try expectInterpreterScriptMatches(script, expected: ##"19500|1600|19624|4499||true|false|15|201,201,203,203,204,205,206,207,208,209,210,211,212,213,214,215,216|true|true|3480|340|340|false|false|uno|big|false|2|2|a1c3b5e6|[["a","1"],["c","3"],["b","5"],["e","6"]]|4|[["z","1"],["y","2"]]|1|false|["x","w","y"]|3|true|false|700|400|true|true|my:1|true|2|true|true|3|2|true|TypeError|TypeError|TypeError|TypeError|TypeError|1|false|patched:k1|19608|[["odd","1,5"],["even","2,4"],["three","3,6"]]|2"##, moduleName: "map_set_tables")
    }

    @Test("Remainder and ASCII case conversion match AOT, Node, and GC stress")
    func remainderAndCaseConversionMatchNode() throws {
        // MOD of non-negative int32 values uses the integer remainder (never -0); toUpperCase and
        // toLowerCase of ASCII strings run in C (CH_NATIVE_FAST_STR_TO_UPPER / TO_LOWER).
        let script = ##"""
            (function () {
              const out = [];
              // Remainder: warm loop, then edge values (signs, -0, fractions, zero and huge divisors, NaN, Infinity).
              let s = 0;
              for (let i = 0; i < 20000; i++) s += (i % 7) + (i % 1000) * 2 + (i % (i + 1));
              out.push(s);
              const vals = [0, -0, 1, -1, 5, -5, 7, 2147483647, 2147483648, -2147483648, 4294967296, 1.5, -1.5, 0.1, 1e21, NaN, Infinity, -Infinity];
              const divs = [1, -1, 2, 3, -3, 7, 0, -0, 0.5, 2147483647, 2147483648, NaN, Infinity, -Infinity];
              const fmt = (x) => (Object.is(x, -0) ? "-0" : String(x));
              for (const a of vals) out.push(divs.map((b) => fmt(a % b)).join(","));
              out.push(fmt("7" % 3), fmt(true % 2), fmt(null % 5), fmt(7n % 3n));
              // toUpperCase / toLowerCase: ASCII, mixed, unchanged, empty, long, and non-ASCII strings.
              const strs = ["hello world, this is a string", "ALREADY UPPER", "already lower", "", "MiXeD 123 !@#[]`{}", "x".repeat(1500) + "Y",
                "straße", "İstanbul", "ǅ", "ΣΑΣ", "é"];
              for (const t of strs) { const u = t.toUpperCase(), l = t.toLowerCase(); out.push(u.length > 40 ? u.slice(-3) + u.length : u, l.length > 40 ? l.slice(-3) + l.length : l, u === t, l === t); }
              let n = 0;
              for (let i = 0; i < 5000; i++) { const t = ("Key" + (i % 10)).toLowerCase(); if (t === "key3") n++; n += t.toUpperCase().length; }
              out.push(n, String.prototype.toUpperCase.call(123), String.prototype.toLowerCase.call(true), new String("AbC").toLowerCase());
              try { String.prototype.toUpperCase.call(null); out.push("no throw"); } catch (e) { out.push(e.constructor.name); }
              return out.join("|");
            })()
            """##
        try expectInterpreterScriptMatches(script, expected: ##"220029997|0,0,0,0,0,0,NaN,NaN,0,0,0,NaN,0,0|-0,-0,-0,-0,-0,-0,NaN,NaN,-0,-0,-0,NaN,-0,-0|0,0,1,1,1,1,NaN,NaN,0,1,1,NaN,1,1|-0,-0,-1,-1,-1,-1,NaN,NaN,-0,-1,-1,NaN,-1,-1|0,0,1,2,2,5,NaN,NaN,0,5,5,NaN,5,5|-0,-0,-1,-2,-2,-5,NaN,NaN,-0,-5,-5,NaN,-5,-5|0,0,1,1,1,0,NaN,NaN,0,7,7,NaN,7,7|0,0,1,1,1,1,NaN,NaN,0,0,2147483647,NaN,2147483647,2147483647|0,0,0,2,2,2,NaN,NaN,0,1,0,NaN,2147483648,2147483648|-0,-0,-0,-2,-2,-2,NaN,NaN,-0,-1,-0,NaN,-2147483648,-2147483648|0,0,0,1,1,4,NaN,NaN,0,2,0,NaN,4294967296,4294967296|0.5,0.5,1.5,1.5,1.5,1.5,NaN,NaN,0,1.5,1.5,NaN,1.5,1.5|-0.5,-0.5,-1.5,-1.5,-1.5,-1.5,NaN,NaN,-0,-1.5,-1.5,NaN,-1.5,-1.5|0.1,0.1,0.1,0.1,0.1,0.1,NaN,NaN,0.1,0.1,0.1,NaN,0.1,0.1|0,0,0,1,1,6,NaN,NaN,0,1244879972,1587544064,NaN,1e+21,1e+21|NaN,NaN,NaN,NaN,NaN,NaN,NaN,NaN,NaN,NaN,NaN,NaN,NaN,NaN|NaN,NaN,NaN,NaN,NaN,NaN,NaN,NaN,NaN,NaN,NaN,NaN,NaN,NaN|NaN,NaN,NaN,NaN,NaN,NaN,NaN,NaN,NaN,NaN,NaN,NaN,NaN,NaN|1|1|0|1|HELLO WORLD, THIS IS A STRING|hello world, this is a string|false|true|ALREADY UPPER|already upper|true|false|ALREADY LOWER|already lower|false|true|||true|true|MIXED 123 !@#[]`{}|mixed 123 !@#[]`{}|false|false|XXY1501|xxy1501|false|false|STRASSE|straße|false|true|İSTANBUL|i̇stanbul|false|false|Ǆ|ǆ|false|false|ΣΑΣ|σας|true|false|É|é|false|true|20500|123|true|abc|TypeError"##, moduleName: "mod_case")
    }

    @Test("Array.prototype.reduce matches AOT, Node, and GC stress")
    func arrayReduceMatchesNode() throws {
        // reduce with a plain closure callback runs in C (CH_NATIVE_FAST_ARRAY_REDUCE); empty arrays
        // and holes without an initial value, non-closure callbacks, typed arrays, array-likes, and
        // arrays that change during the loop keep the Swift builtin's results.
        let script = ##"""
            (function () {
              const out = [];
              const arr10 = [1, 2, 3, 4, 5, 6, 7, 8, 9, 10];
              let s = 0;
              for (let i = 0; i < 3000; i++) s += arr10.reduce((a, b) => a + b, 0) + arr10.reduce((a, b) => (a > b ? a : b));
              out.push(s);
              // Accumulator kinds, indices, the array argument, arguments.length, and `this`.
              out.push([1.5, 2.25, -0].reduce((a, b) => a + b), ["a", "b", "c"].reduce((a, b, i, arr) => a + b + i + arr.length, ">"));
              out.push([1, 2, 3].reduce(function () { return arguments.length; }, 0), [1, 2].reduce(function (a) { "use strict"; return a + String(this); }, ""));
              out.push(JSON.stringify([[1, 2], [3], []].reduce((a, b) => a.concat(b), [])), JSON.stringify(["x", "y", "x"].reduce((m, k) => { m[k] = (m[k] || 0) + 1; return m; }, {})));
              // Empty arrays, holes, explicit undefined, and a single element.
              for (const make of [() => [], () => [, , 3], () => [, 1, , 2], () => [5], () => [undefined]]) {
                const a = make();
                let r1, r2, r3;
                try { r1 = String(a.reduce((x, y) => x + "+" + y)); } catch (e) { r1 = e.constructor.name; }
                try { r2 = String(a.reduce((x, y) => x + "+" + y, undefined)); } catch (e) { r2 = e.constructor.name; }
                try { r3 = String(a.reduce((x, y, i) => x + "|" + i, "s")); } catch (e) { r3 = e.constructor.name; }
                out.push(r1, r2, r3);
              }
              // Holes read through the prototype, and a callback that changes the array.
              Array.prototype[1] = "P";
              out.push([0, , 2].reduce((a, b) => a + "," + b, "h"));
              delete Array.prototype[1];
              const grow = [1, 2, 3];
              out.push(grow.reduce((a, b, i, arr) => { if (i === 0) { arr.push(99); arr[2] = 30; } return a + b; }, 0), grow.length);
              const shrink = [1, 2, 3, 4, 5];
              out.push(shrink.reduce((a, b, i, arr) => { arr.length = 3; return a + b; }, 0));
              // Callbacks that throw, non-callables, and non-closure callbacks.
              try { [1, 2, 3].reduce((a, b) => { if (b === 2) throw new RangeError("stop"); return a + b; }, 0); out.push("no throw"); } catch (e) { out.push(e.constructor.name + e.message); }
              for (const cb of [null, 5, {}, undefined]) { try { [1].reduce(cb, 0); out.push("no throw"); } catch (e) { out.push(e.constructor.name); } }
              out.push([3, 1, 2].reduce(Math.max), [1, 2, 3].reduce(((a, b) => a * b).bind(null), 1));
              class Acc { constructor() { this.n = 0; } add(x) { this.n += x; return this; } }
              out.push([1, 2, 3].reduce((a, b) => a.add(b), new Acc()).n);
              // Typed arrays, array-likes, subclasses, and nested reduce.
              out.push(new Int32Array([1, 2, 3]).reduce((a, b) => a + b), Array.prototype.reduce.call({ length: 3, 0: 1, 1: 2, 2: 3 }, (a, b) => a + b));
              class MyArr extends Array {}
              out.push(MyArr.from([1, 2, 3]).reduce((a, b) => a + b), [[1, 2], [3, 4]].reduce((a, row) => a + row.reduce((x, y) => x + y, 0), 0));
              // Many allocations in the callback (GC moves the accumulator and the array).
              const objs = [];
              for (let i = 0; i < 200; i++) objs.push({ v: i, tag: "t" + i });
              let total = 0;
              for (let r = 0; r < 30; r++) total += objs.reduce((acc, o) => ({ sum: acc.sum + o.v, s: acc.s.length > 50 ? "" : acc.s + o.tag[1] }), { sum: 0, s: "" }).sum;
              out.push(total);
              return out.join("|");
            })()
            """##
        try expectInterpreterScriptMatches(script, expected: ##"195000|3.75|>a03b13c23|4|undefinedundefined|[1,2,3]|{"x":2,"y":1}|TypeError|undefined|s|3|undefined+3|s|2|1+2|undefined+1+2|s|1|3|5|undefined+5|s|0|undefined|undefined+undefined|s|0|h,0,P,2|33|4|6|RangeErrorstop|TypeError|TypeError|TypeError|TypeError|NaN|6|6|6|6|6|10|597000"##, moduleName: "array_reduce")
    }

    @Test("Hoisted leaf-call loops compile and match the interpreter when the callee register is reused")
    func hoistedLeafCallLoopRegisterReuse() throws {
        // In `for (let i = 0; i < N; i++) s += f()` the loop bound (LOAD_CONST in the header) and the
        // callee (GET_GLOBAL) share a register. The hoisted InlineLeaf call loop (LoopOpt Pattern 4)
        // keeps the header's number in its own C variable instead of dropping it.
        let script = ##"""
            const _hold = [];
            function opaque(x) { _hold.push(x); return _hold[_hold.length - 1]; }
            const f = opaque(function () { return 1; });
            const g = opaque(function (a) { return a; });
            const h = opaque(function (a, b, c) { return a + b + c; });
            const o = opaque({ m(a) { return a + 1; } });
            function m0() { let s = 0; for (let i = 0; i < 100000; i++) { s += f(); } return s; }
            function m1() { let s = 0; for (let i = 0; i < 100000; i++) { s += g(i & 1); } return s; }
            function m3() { let s = 0; for (let i = 0; i < 100000; i++) { s += h(i & 1, 1, 2); } return s; }
            function mm() { let s = 0; for (let i = 0; i < 100000; i++) { s += o.m(i & 3); } return s; }
            function mf() { let s = 0.5; for (let i = 0; i < 1000; i++) { s += g(i * 0.5); } return s; }
            function mbig() { let s = 0; for (let i = 0; i < 3000000000; i += 1000000000) { s += f(); } return s; }
            function mstr() { let s = ""; for (let i = 0; i < 5; i++) { s += f(); } return s; }
            [m0(), m1(), m3(), mm(), mf(), mbig(), mstr()].join("|")
            """##
        try expectInterpreterScriptMatches(script, expected: ##"100000|50000|350000|250000|249750.5|3|11111"##, moduleName: "hoisted_leaf_reuse")
    }

    @Test("Closures in for (let ...) and for-of loops capture the loop variable by value when only the loop head writes it")
    func loopVariableClosuresCaptureByValue() throws {
        // A `let` of a for head that only the update expression writes holds one value for all of an
        // iteration's body, so body closures capture the value and the loop needs no cell per
        // iteration. Writes in the body, in a nested closure, or closures in the head keep the cell.
        let script = ##"""
            (function () {
              "use strict";
              const out = [];
              const run = (fns) => fns.map((f) => { try { return String(f()); } catch (e) { return e.constructor.name; } }).join(",");
              let fns = [];
              for (let i = 0; i < 3; i++) fns.push(() => i);
              out.push(run(fns));
              // The body writes the binding after the closure is made.
              fns = [];
              for (let i = 0; i < 6; i++) { fns.push(() => i); i++; }
              out.push(run(fns));
              // Closures in the update, the test, and the init.
              fns = [];
              for (let i = 0; i < 3; fns.push(() => i), i++) {}
              out.push(run(fns));
              fns = [];
              for (let i = 0; i < 3; i++, fns.push(() => i)) {}
              out.push(run(fns));
              fns = [];
              for (let i = 0; (fns.push(() => i), i < 3); i++) {}
              out.push(run(fns));
              fns = [];
              for (let i = 0, f = () => i; i < 3; i++) fns.push(f);
              out.push(run(fns));
              fns = [];
              for (let i = (fns.push(() => i), 0); i < 2; i++) {}
              out.push(run(fns));
              // continue, labeled continue, and break.
              fns = [];
              for (let i = 0; i < 6; i++) { if (i & 1) continue; fns.push(() => i); }
              out.push(run(fns));
              fns = [];
              outer: for (let i = 0; i < 3; i++) { for (let j = 0; j < 3; j++) { if (j > i) continue outer; fns.push(() => i * 10 + j); } }
              out.push(run(fns));
              fns = [];
              for (let i = 0; ; i++) { fns.push(() => i); if (i == 2) break; }
              out.push(run(fns));
              // Two loops with the same name, and a name an earlier closure uses.
              fns = [];
              for (let k = 0; k < 2; k++) fns.push(() => k);
              for (let k = 5; k < 7; k++) fns.push(() => k);
              out.push(run(fns));
              // A nested closure writes the binding.
              fns = []; const setters = [];
              for (let i = 0; i < 3; i++) { fns.push(() => i); setters.push((v) => { i = v; }); }
              setters[1](42);
              out.push(run(fns));
              // Compound update, no update, destructuring head, and shadowing in the body.
              fns = [];
              for (let i = 0; i < 9; i += 4) fns.push(() => i);
              out.push(run(fns));
              fns = [];
              for (let i = 0; i < 3;) { fns.push(() => i); i++; }
              out.push(run(fns));
              fns = [];
              for (let [a, b] = [0, 10]; a < 3; a++, b--) fns.push(() => a + ":" + b);
              out.push(run(fns));
              fns = [];
              for (let i = 0; i < 3; i++) { { let i = 5; fns.push(() => i); } fns.push(() => i); }
              out.push(run(fns));
              // Function declarations in the body and closures that call each other.
              fns = [];
              for (let i = 0; i < 3; i++) { function g() { return i * 2; } fns.push(g); }
              out.push(run(fns));
              fns = [];
              for (let i = 0, n = 3; i < n; i++) { const a = () => i; const b = () => a() + n; fns.push(b); }
              out.push(run(fns));
              // for-of and for-in.
              fns = [];
              for (const x of [1, 2, 3]) fns.push(() => x);
              out.push(run(fns));
              fns = [];
              for (let x of [1, 2, 3]) { fns.push(() => x); x = x * 10; }
              out.push(run(fns));
              fns = [];
              for (let x of [1, 2, 3]) { fns.push(() => x); }
              out.push(run(fns));
              fns = [];
              for (const k in { a: 1, b: 2 }) fns.push(() => k);
              out.push(run(fns));
              fns = [];
              for (let k in { a: 1, b: 2 }) { fns.push(() => k); k += "!"; }
              out.push(run(fns));
              fns = [];
              for (const [k, v] of Object.entries({ p: 1, q: 2 })) fns.push(() => k + v);
              out.push(run(fns));
              fns = [];
              for (const x of [1, 2]) for (const y of [3, 4]) fns.push(() => x * y);
              out.push(run(fns));
              // A closure in the body reads the binding after a later iteration starts.
              fns = [];
              let read = null;
              for (let i = 0; i < 3; i++) { if (read) out.push("prev " + read()); read = () => i; }
              out.push(read());
              return out.join("|");
            })()
            """##
        try expectInterpreterScriptMatches(script, expected: ##"0,1,2|1,3,5|1,2,3|1,2,3|0,1,2,3|0,0,0|0|0,2,4|0,10,11,20,21,22|0,1,2|0,1,5,6|0,42,2|0,4,8|1,2,3|0:10,1:9,2:8|5,0,5,1,5,2|0,2,4|3,4,5|1,2,3|10,20,30|1,2,3|a,b|a!,b!|p1,q2|3,4,6,8|prev 0|prev 1|2"##, moduleName: "loop_closure_value")

        // The C11 AOT allocating loop inlines a leaf like `() => i & 1` as int64 code; a capture by
        // value is read from the new closure as a SMI, and other values (doubles, large ints) bail.
        let aotScript = ##"""
            (function () {
              const out = [];
              let last = null;
              function a1() { let s = 0; for (let i = 0; i < 5000; i++) { const c = () => i & 1; if (c !== last) s += c(); last = c; } return s; }
              function a2() { let s = 0; const k = 3; for (let i = 0; i < 5000; i++) { const c = () => i + k; s += c(); } return s; }
              function a3() { let s = 0; for (let i = 0; i < 5000; i++) { const c = () => i; s += c(); } return s; }
              function a4() { let s = 0; for (let i = 0; i < 50; i += 0.5) { const c = () => i; s += c(); } return s; }
              function a5() { let s = 0; for (let i = 268435400; i < 268435500; i++) { const c = () => i - 268435400; s += c(); } return s; }
              function a6() { let s = 0; let m = 0; for (let i = 0; i < 3000; i++) { m++; const c = () => i ^ m; s += c(); } return s + ":" + m; }
              function a7() { let s = 0; for (let i = 0; i < 3000; i++) { const c = () => (i | 4) - 1; s += c(); last = c; } return s + ":" + last(); }
              function a8() { let s = ""; for (let i = 0; i < 20; i++) { const c = () => i; s += c(); } return s; }
              function a9() { let s = 0; for (let i = -2000; i < 2000; i++) { const c = () => i & 7; s += c(); } return s; }
              function a10() { const fs = []; let s = 0; for (let i = 0; i < 100; i++) { const c = () => i * 2; fs.push(c); s += c(); } return s + ":" + fs[7]() + ":" + fs[99](); }
              out.push(a1(), a2(), a3(), a4(), a5(), a6(), a7(), a8(), a9(), a10());
              return out.join("|");
            })()
            """##
        try expectInterpreterScriptMatches(aotScript, expected: ##"2500|12512500|12497500|2475|4950|33328:3000|4501500:2998|012345678910111213141516171819|14000|9900:14:198"##, moduleName: "loop_closure_value_aot")

        let shapes = try JSCompiler.compile(##"""
            function byValue() { const fns = []; for (let i = 0; i < 3; i++) fns.push(() => i); return fns; }
            function forOfByValue(a) { const fns = []; for (const x of a) fns.push(() => x); return fns; }
            function bodyWrite() { const fns = []; for (let i = 0; i < 3; i++) { fns.push(() => i); i++; } return fns; }
            function updateClosure() { const fns = []; for (let i = 0; i < 3; fns.push(() => i), i++) {} return fns; }
            """##)
        func newCells(_ name: String) -> Int {
            guard let fn = shapes.functions.first(where: { $0.name == name }) else { return -1 }
            // These opcodes take an extension word (see BytecodeModule.verifyFunction).
            let extOps = Set([CH_OP_GET_PROP, CH_OP_SET_PROP, CH_OP_CALL_METHOD, CH_OP_GET_GLOBAL, CH_OP_SET_GLOBAL].map { UInt32($0.rawValue) })
            var count = 0
            var pc = 0
            while pc < fn.code.count {
                let op = fn.code[pc] & 0xff
                if op == UInt32(CH_OP_NEW_CELL.rawValue) { count += 1 }
                pc += extOps.contains(op) ? 2 : 1
            }
            return count
        }
        #expect(newCells("byValue") == 0)
        #expect(newCells("forOfByValue") == 0)
        #expect(newCells("bodyWrite") >= 1)
        #expect(newCells("updateClosure") >= 1)
    }

    @Test("Functions with hundreds of var and function declarations keep the extra cells in an environment array")
    func largeFunctionsSpillBindingsToEnvironment() throws {
        // A bundled CommonJS module (React's renderer has about 800 declarations) needs more than the
        // 250 registers that 8-bit operands can name. The compiler keeps the extra `var` and function
        // bindings as cells in one array, and nested functions capture those cells as before.
        var lines = ["function mod(seed) {"]
        for i in 0..<130 { lines.append("  var v\(i) = seed + \(i);") }
        for i in 0..<130 { lines.append("  function f\(i)() { return v\(i) + f\((i + 1) % 130).length; }") }
        lines.append("  var acc = 0;")
        lines.append("  for (var k = 0; k < 10; k++) { acc += v7 + v120; v3 = v3 + 1; }")
        lines.append("  var bump = function () { v10++; return v10; };")
        lines.append("  bump(); bump();")
        lines.append("  var s = 0; for (var j = 0; j < 300; j++) { s += [" + stride(from: 0, to: 130, by: 37).map { "f\($0)" }.joined(separator: ", ") + "].length; }")
        lines.append("  var t = 0;" + stride(from: 0, to: 130, by: 13).map { " t += f\($0)();" }.joined())
        lines.append("  for (var key in { a: 1, b: 2 }) { v20 = v20 + key; }")
        lines.append("  return [acc, v3, v10, s, t, v20, typeof f129, typeof v129, f129.name].join(\",\");")
        lines.append("}")
        // Bindings that no closure captures spill too, and 20-term sums fold through one register.
        let names = (0..<260).map { "a\($0)" }
        lines.append("function plain() {")
        lines.append("  var " + names.enumerated().map { "\($0.element) = \($0.offset)" }.joined(separator: ", ") + ";")
        lines.append("  a5 = a5 + 1; a6++; a7 += 3;")
        lines.append("  var sum = 0;")
        for chunk in stride(from: 0, to: 260, by: 20) {
            lines.append("  sum = sum + " + names[chunk..<chunk + 20].joined(separator: " + ") + ";")
        }
        lines.append("  for (var a8 in { x: 1 }) {}")
        lines.append("  var d = delete a9;")
        lines.append("  return [sum, a8, typeof a9, d].join(\",\");")
        lines.append("}")
        lines.append("[mod(1), mod(100), plain()].join(\"|\")")
        let script = lines.joined(separator: "\n") + "\n"
        try expectInterpreterScriptMatches(script, expected: "1290,14,13,1200,595,21ab,function,number,f129|3270,113,112,1200,1585,120ab,function,number,f129|33675,x,number,false", moduleName: "large_function_spill")

        // Long left-nested operator chains keep JS evaluation order (operands, then valueOf calls).
        let chain = ##"""
            (function () {
              var log = [];
              function v(x) { log.push(x); return { valueOf: function () { log.push("v" + x); return x; } }; }
              var a = 1;
              var s = a + 2 + 3 + 4 + 5 + 6 + 7 + 8 + 9 + 10 + 11 + 12 + 13 + 14 + 15 + 16 + 17 + 18 + 19 + 20;
              var t = "" + a + 2 + 3 + 4 + 5 + 6 + 7 + 8 + 9 + 10 + 11 + 12 + 13 + 14 + 15 + 16 + 17 + 18 + (a = 7) + a;
              var u = v(1) + v(2) - v(3) * 1 + v(4) + v(5) + v(6) + v(7) + v(8) + v(9) + v(10) + v(11) + v(12) + v(13) + v(14) + v(15) + v(16) + v(17) + v(18);
              var w = 1 < 2 == true === true != false;
              return [s, t, u, w, log.join("")].join("|");
            })()
            """##
        try expectInterpreterScriptMatches(chain, expected: "210|12345678910111213141516171877|165|true|12v1v23v34v45v56v67v78v89v910v1011v1112v1213v1314v1415v1516v1617v1718v18", moduleName: "binary_chain_fold")

        // Functions below the threshold keep every binding in a register.
        let small = try JSCompiler.compile("function small() { " + (0..<80).map { "var b\($0) = \($0); function g\($0)() { return b\($0); }" }.joined(separator: " ") + " return g7(); }")
        let smallFn = try #require(small.functions.first(where: { $0.name == "small" }))
        #expect(!smallFn.code.contains { $0 & 0xff == UInt32(CH_OP_NEW_ARRAY.rawValue) })
    }

    @Test("Assigning an expression that reads the target local reads the old value")
    func selfReferencingAssignmentReadsOldValue() throws {
        // An object or array literal, `&&`, `||`, `??`, a conditional or a sequence writes its
        // destination before it evaluates every operand, so it cannot build straight into the local.
        let script = ##"""
            function f(inst) { inst = { type: inst.type, b: 1 }; return JSON.stringify(inst); }
            function g(inst) { var x = inst; x = { type: x.type, n: x.n + 1 }; return JSON.stringify(x); }
            function h(a) { a = [a.length, a[0]]; return JSON.stringify(a); }
            function k(o) { o = { p: o.q, q: o.p }; return o.p + o.q; }
            function l(x, y) { x = y || x.v; return x; }
            function m(x, c) { x = c ? { a: x } : [x]; return JSON.stringify(x); }
            function n(x) { x = (x.a, { z: x.a }); return JSON.stringify(x); }
            function o(x) { var x = { w: x }; return JSON.stringify(x); }
            function p(x) { x = x ?? { q: x }; return JSON.stringify(x); }
            function q(x, y) { x = y && { r: x }; return JSON.stringify(x); }
            function r(node) { var c = 0; while (node) { c += node.v; node = node.next; } return c; }
            function s(a) { var t = 0; for (var i = 0; i < a.length; i++) t = t + a[i]; return t; }
            function u(x) { x = `${x.a}-${x.b}`; return x; }
            function v(x) { x = typeof x === "object" ? { o: x.k } : x; return JSON.stringify(x); }
            function w(x) { x = { ...x, extra: x.k }; return JSON.stringify(x); }
            function z(x) { x = new Array(x.n); return x.length; }
            [f({type: "View"}), g({type: "T", n: 1}), h([7, 8]), k({p: "x", q: "y"}), l({v: 3}, 0), m(4, true), m(5, false),
             n({a: 9}), o(6), p(null), p(2), q(1, true), q(1, 0), r({v: 1, next: {v: 2, next: null}}), s([1, 2, 3]),
             u({a: 1, b: 2}), v({k: 3}), w({k: 4}), z({n: 3})].join("|")
            """##
        try expectInterpreterScriptMatches(script, expected: ##"{"type":"View","b":1}|{"type":"T","n":2}|[2,7]|yx|3|{"a":4}|[5]|{"z":9}|{"w":6}|{"q":null}|2|{"r":1}|0|3|6|1-2|{"o":3}|{"k":4,"extra":4}|3"##, moduleName: "self_ref_assign")
    }

    @Test("defineProperty, accessors, freeze and delete reuse shapes and keep data and accessor slots apart")
    func nonDefaultTransitionsShareShapes() throws {
        let script = ##"""
            var out = [];
            function read(o) { return o.x; }
            function setX(o, v) { o.x = v; return o.x; }
            // Data and accessor properties with the same attributes, read through one site.
            var vals = [];
            for (var i = 0; i < 6; i++) {
              var o = { a: i };
              if (i % 3 === 0) Object.defineProperty(o, "x", { value: i, enumerable: true, configurable: true });
              else if (i % 3 === 1) Object.defineProperty(o, "x", { get: function () { return "g" + this.a; }, enumerable: true, configurable: true });
              else Object.defineProperty(o, "x", { value: "w" + i, writable: false, enumerable: true, configurable: true });
              vals.push(read(o));
            }
            out.push(vals.join(","));
            // Data -> accessor -> data on one object; another object keeps the first shape.
            var p = { a: 1 }; Object.defineProperty(p, "x", { value: 10, enumerable: true, configurable: true });
            var q = { a: 2 }; Object.defineProperty(q, "x", { value: 20, enumerable: true, configurable: true });
            var r1 = [read(p), read(q)];
            Object.defineProperty(p, "x", { get: function () { return "acc" + this.a; } });
            r1.push(read(p), read(q));
            Object.defineProperty(p, "x", { value: 30 });
            r1.push(read(p), read(q), JSON.stringify(Object.getOwnPropertyDescriptor(p, "x")));
            out.push(r1.join(","));
            // Getters that differ per object share one shape.
            var gs = [];
            for (var i = 0; i < 4; i++) {
              (function (j) {
                var o = {}; Object.defineProperty(o, "x", { get: function () { return j * 10; }, configurable: true });
                var l = { v: j, get x() { return "l" + this.v; } };
                gs.push(read(o) + "/" + read(l));
              })(i);
            }
            out.push(gs.join(","));
            // freeze, delete, and non-writable defines.
            var fr = [];
            for (var i = 0; i < 4; i++) { var f = Object.freeze({ x: i, y: -i }); fr.push(read(f) + ":" + Object.isFrozen(f) + ":" + setX(f, 9)); }
            out.push(fr.join(","));
            var dl = [];
            for (var i = 0; i < 4; i++) { var d = { x: i, y: i * 2, z: 3 }; delete d.y; d.w = i; dl.push(read(d) + ":" + Object.keys(d).join("") + ":" + setX(d, i + 5)); }
            out.push(dl.join(","));
            var nw = [];
            for (var i = 0; i < 3; i++) { var o = {}; Object.defineProperty(o, "x", { value: i, enumerable: true }); nw.push(setX(o, 7)); }
            var o2 = {}; Object.defineProperty(o2, "x", { value: 1, writable: true }); nw.push(setX(o2, 7));
            var o3 = { x: 1 }; nw.push(setX(o3, 8));
            out.push(nw.join(","));
            // arguments objects keep their own shapes.
            function args() { return arguments.length + ":" + arguments[0]; }
            function uargs() { "use strict"; try { return arguments.callee; } catch (e) { return e instanceof TypeError; } }
            out.push(args(1, 2) + "," + args() + "," + uargs(1) + "," + uargs());
            out.join("|")
            """##
        try expectInterpreterScriptMatches(
            script,
            expected: ##"0,g1,w2,3,g4,w5|10,20,acc1,20,30,20,{"value":30,"writable":false,"enumerable":true,"configurable":true}|0/l0,10/l1,20/l2,30/l3|0:true:0,1:true:1,2:true:2,3:true:3|0:xzw:5,1:xzw:6,2:xzw:7,3:xzw:8|0,1,2,7,8|2:1,0:undefined,true,true"##,
            moduleName: "shared_shapes"
        )

        // The same steps on more objects make no new shapes.
        let vm = JSVM()
        _ = try vm.evaluate(##"""
            var sym = Symbol.for("t");
            function churn(n) {
              for (var i = 0; i < n; i++) {
                var o = { type: "View", props: {} };
                Object.defineProperty(o, "$$typeof", { value: sym });
                Object.defineProperty(o, "g", { get: function () { return 1; }, enumerable: true });
                Object.freeze(o);
                var d = { x: 1, y: 2 }; delete d.x;
              }
              return n;
            }
            churn(5)
            """##)
        let shapeCount = vm.shapes.shapes.count
        _ = try vm.evaluate("churn(500)")
        #expect(vm.shapes.shapes.count == shapeCount)
    }

    @Test("Objects with one shape keep the same slots inline, whatever their inline capacity")
    func sharedShapesKeepOneInlineLayout() throws {
        // A constructor gives its object 8 inline slots, `{}` gives 4, and JSON.parse gives one per
        // key. The property caches compare only shapes, so a slot inline in one object with a shape
        // must be inline in every object with that shape. Before, a cache filled by `new F()` read
        // and wrote past the end of the smaller literal object.
        let script = ##"""
            var out = [];
            function getE(x) { return x.e; }
            function setE(x, v) { x.e = v; return x.e; }
            function getG(x) { return x.g; }
            function setG(x, v) { x.g = v; return x.g; }
            function F() { this.a = 1; this.b = 2; this.c = 3; this.d = 4; this.e = 5; this.f = 6; this.g = 7; }
            function lit() { var o = {}; o.a = 1; o.b = 2; o.c = 3; o.d = 4; o.e = "e"; o.f = "f"; o.g = "g"; return o; }
            function json() { var o = JSON.parse('{"a":1,"b":2,"c":3}'); o.d = 4; o.e = "je"; o.f = "jf"; o.g = "jg"; return o; }
            function big() { var o = { a: 1, b: 2, c: 3, d: 4, e: "be", f: "bf", g: "bg", h: 8 }; return o; }
            var objs = [new F(), lit(), json(), big(), new F(), lit(), json(), big()];
            // Reads and writes through shared sites, in mixed order.
            var r = [];
            for (var k = 0; k < 2; k++) for (var i = 0; i < objs.length; i++) r.push(getE(objs[i]) + "/" + getG(objs[i]));
            out.push(r.join(","));
            var w = [];
            for (var i = 0; i < objs.length; i++) w.push(setE(objs[i], "E" + i) + setG(objs[i], "G" + i));
            out.push(w.join(","));
            out.push(objs.map(function (o) { return JSON.stringify(o); }).join(";"));
            // Object.assign between objects with different inline capacities.
            var a1 = Object.assign({}, new F()), a2 = Object.assign({}, lit()), a3 = Object.assign({}, big());
            out.push([getE(a1), getG(a1), getE(a2), getG(a2), getE(a3), getG(a3), JSON.stringify(a3)].join(","));
            // Delete and add again, then read through the same sites.
            var d1 = new F(); delete d1.e; d1.e = "d1"; var d2 = lit(); delete d2.e; d2.e = "d2";
            out.push([getE(d1), getG(d1), getE(d2), getG(d2), Object.keys(d1).join(""), Object.keys(d2).join("")].join(","));
            // defineProperty on objects with different inline capacities.
            var p1 = new F(), p2 = lit();
            Object.defineProperty(p1, "h", { value: "p1h", enumerable: true }); Object.defineProperty(p2, "h", { value: "p2h", enumerable: true });
            function getH(x) { return x.h; }
            out.push([getH(p1), getH(p2), getH(p1), getH(p2)].join(","));
            out.join("|")
            """##
        try expectInterpreterScriptMatches(
            script,
            expected: ##"5/7,e/g,je/jg,be/bg,5/7,e/g,je/jg,be/bg,5/7,e/g,je/jg,be/bg,5/7,e/g,je/jg,be/bg|E0G0,E1G1,E2G2,E3G3,E4G4,E5G5,E6G6,E7G7|{"a":1,"b":2,"c":3,"d":4,"e":"E0","f":6,"g":"G0"};{"a":1,"b":2,"c":3,"d":4,"e":"E1","f":"f","g":"G1"};{"a":1,"b":2,"c":3,"d":4,"e":"E2","f":"jf","g":"G2"};{"a":1,"b":2,"c":3,"d":4,"e":"E3","f":"bf","g":"G3","h":8};{"a":1,"b":2,"c":3,"d":4,"e":"E4","f":6,"g":"G4"};{"a":1,"b":2,"c":3,"d":4,"e":"E5","f":"f","g":"G5"};{"a":1,"b":2,"c":3,"d":4,"e":"E6","f":"jf","g":"G6"};{"a":1,"b":2,"c":3,"d":4,"e":"E7","f":"bf","g":"G7","h":8}|5,7,e,g,be,bg,{"a":1,"b":2,"c":3,"d":4,"e":"be","f":"bf","g":"bg","h":8}|d1,7,d2,g,abcdfge,abcdfge|p1h,p2h,p1h,p2h"##,
            moduleName: "inline_layout"
        )
    }

    @Test("Constructors that add many properties give later objects enough inline slots")
    func constructorsSizeInlineSlotsFromEarlierObjects() throws {
        // `new F()` starts with 8 inline slots. When the constructor adds a property past them, later
        // objects from F get enough inline slots for that property (a multiple of 4, at most 64).
        let script = ##"""
            var out = [];
            function Fiber(tag, key) {
              this.tag = tag; this.key = key; this.elementType = null; this.type = null; this.stateNode = null;
              this.return = null; this.child = null; this.sibling = null; this.index = 0; this.ref = null;
              this.pendingProps = tag * 2; this.memoizedProps = null; this.updateQueue = null; this.memoizedState = null;
              this.dependencies = null; this.mode = 1; this.flags = 0; this.subtreeFlags = 0; this.deletions = null;
              this.lanes = 0; this.childLanes = 0; this.alternate = "alt" + tag;
            }
            function readLast(f) { return f.alternate + ":" + f.pendingProps + ":" + f.childLanes; }
            function bump(f) { f.lanes = f.lanes + 1; f.alternate = f.alternate + "!"; return f.lanes; }
            var fibers = [];
            for (var i = 0; i < 5; i++) fibers.push(new Fiber(i, "k" + i));
            out.push(fibers.map(readLast).join(","));
            out.push(fibers.map(bump).join(","), fibers.map(readLast).join(","));
            out.push(Object.keys(fibers[0]).length + "," + Object.keys(fibers[4]).join("").length);
            // Conditional fields: later objects add fewer or more fields than the first one.
            function Cond(n) { for (var j = 0; j < n; j++) this["p" + j] = j; this.last = n; }
            var conds = [new Cond(12), new Cond(3), new Cond(20), new Cond(12)];
            function last(o) { return o.last; }
            out.push(conds.map(last).join(","), conds.map(function (o) { return o.p11; }).join(","), JSON.stringify(conds[1]));
            // Class fields (define semantics), a derived class, and Reflect.construct with another new.target.
            class Base { a = 1; b = 2; c = 3; d = 4; e = 5; f = 6; g = 7; h = 8; i = 9; j = 10; }
            class Derived extends Base { k = 11; l = 12; constructor() { super(); this.m = 13; } }
            var bs = [new Base(), new Base(), new Derived(), new Derived()];
            function getJ(o) { return o.j; }
            out.push(bs.map(getJ).join(","), bs.map(function (o) { return o.l + ":" + o.m; }).join(","));
            function Plain() { this.x = 1; this.y = 2; this.z = 3; this.w = 4; this.v = 5; this.u = 6; this.t = 7; this.s = 8; this.r = 9; this.q = 10; }
            var rc = [Reflect.construct(Plain, []), Reflect.construct(Plain, []), Reflect.construct(Plain, [], Fiber)];
            out.push(rc.map(function (o) { return o.q + ":" + (o instanceof Fiber); }).join(","));
            // A constructor that returns another object.
            function Other() { this.a1 = 1; this.a2 = 2; this.a3 = 3; this.a4 = 4; this.a5 = 5; this.a6 = 6; this.a7 = 7; this.a8 = 8; this.a9 = 9; return { r: 1 }; }
            out.push(JSON.stringify(new Other()) + JSON.stringify(new Other()));
            out.join("|")
            """##
        try expectInterpreterScriptMatches(
            script,
            expected: ##"alt0:0:0,alt1:2:0,alt2:4:0,alt3:6:0,alt4:8:0|1,1,1,1,1|alt0!:0:0,alt1!:2:0,alt2!:4:0,alt3!:6:0,alt4!:8:0|22,171|12,3,20,12|11,,11,11|{"p0":0,"p1":1,"p2":2,"last":3}|10,10,10,10|undefined:undefined,undefined:undefined,12:13,12:13|10:false,10:false,10:true|{"r":1}{"r":1}"##,
            moduleName: "ctor_inline_cap"
        )

        // Fiber adds 22 properties: the first object overflows, later ones keep all 22 inline.
        let vm = JSVM()
        _ = try vm.evaluate(script)
        for expr in ["new Fiber(9, 'k')", "Reflect.construct(Fiber, [9, 'k'])"] {
            let obj = try vm.evaluate(expr)
            let ptr = try #require(obj.asPtr)
            #expect(vm.heap.rawPtr(ptr).load(as: ChCellHeader.self).aux >= 22)
        }
        let plain = try #require(try vm.evaluate("({})").asPtr)
        #expect(vm.heap.rawPtr(plain).load(as: ChCellHeader.self).aux == 4)
    }

    @Test("Object.defineProperty adds data properties with any attributes through the C fast path")
    func definePropertyFastPathAttributes() throws {
        // The C path repeats what the Swift path did for the same object shape, key, and
        // descriptor shape: descriptors with some of value, enumerable, configurable, and writable
        // (missing fields are false). Other descriptors, non-boolean fields, frozen targets, and a
        // changed Object.prototype take the Swift path.
        let script = ##"""
            var out = [];
            var sym = Symbol.for("dp.test");
            function desc(o, k) {
              var d = Object.getOwnPropertyDescriptor(o, k);
              if (!d) return "none";
              return (d.writable ? "w" : "-") + (d.enumerable ? "e" : "-") + (d.configurable ? "c" : "-") + ":" + String(d.value === sym ? "sym" : d.value);
            }
            function def(o, k, d) { Object.defineProperty(o, k, d); return o; }
            // One call site, many descriptor kinds; each runs several times so the C path records and then hits.
            var descs = [
              function (i) { return { value: sym }; },
              function (i) { return { value: i, enumerable: true }; },
              function (i) { return { value: i, writable: true, enumerable: true, configurable: true }; },
              function (i) { return { enumerable: true }; },
              function (i) { return { value: i, enumerable: 1 }; },
              function (i) { return { enumerable: false, value: i, writable: true }; },
              function (i) { return { value: i, configurable: true, writable: false }; },
              function (i) { return { get: function () { return "g" + i; }, enumerable: true }; },
              function (i) { return { value: i, extra: 1 }; },
              function (i) { return { value: "s" + i, enumerable: "" }; }
            ];
            for (var r = 0; r < descs.length; r++) {
              var line = [];
              for (var i = 0; i < 4; i++) {
                var o = def({ type: "View", props: i }, "$$typeof", descs[r](i));
                line.push(desc(o, "$$typeof") + "/" + Object.keys(o).join(""));
              }
              out.push(line.join(","));
            }
            // Mixed descriptors through one site on objects with one shape.
            var mixed = [];
            for (var i = 0; i < 12; i++) {
              var o = def({ a: 1 }, "k", descs[i % 3](i));
              mixed.push(desc(o, "k"));
            }
            out.push(mixed.join(","));
            // Writes, deletes, and strict-mode writes to the non-writable property.
            var t = def({ type: 1 }, "$$typeof", { value: 5 });
            t.$$typeof = 6;
            var delOk = delete t.$$typeof;
            var strictErr = (function () { "use strict"; try { t.$$typeof = 7; return "no"; } catch (e) { return e.constructor.name; } })();
            out.push([t.$$typeof, delOk, strictErr, JSON.stringify(t)].join(","));
            // Then a normal property add on the same shapes.
            function addX(o) { o.x = 9; return o.x; }
            out.push([addX(def({ type: 1 }, "$$typeof", { value: 5 })), addX(def({ type: 1 }, "$$typeof", { value: 5, writable: true }))].join(","));
            // Frozen and non-extensible targets.
            var errs = [];
            var fz = Object.freeze({ type: 1 });
            var ne = Object.preventExtensions({ type: 1 });
            for (var i = 0; i < 3; i++) {
              try { def(fz, "$$typeof", { value: 1 }); errs.push("ok"); } catch (e) { errs.push(e.constructor.name); }
              try { def(ne, "$$typeof", { value: 1 }); errs.push("ok"); } catch (e) { errs.push(e.constructor.name); }
            }
            out.push(errs.join(","));
            // A polluted Object.prototype changes what { value } means.
            var before = desc(def({ type: 2 }, "$$typeof", { value: 1 }), "$$typeof");
            Object.prototype.enumerable = true;
            var during = desc(def({ type: 2 }, "$$typeof", { value: 1 }), "$$typeof");
            delete Object.prototype.enumerable;
            var after = desc(def({ type: 2 }, "$$typeof", { value: 1 }), "$$typeof");
            out.push([before, during, after].join(","));
            // Many objects, like React toJSON.
            var sum = 0;
            for (var i = 0; i < 300; i++) {
              var inst = { type: "T" + (i % 3), props: { i: i }, children: null };
              def(inst, "$$typeof", { value: Symbol.for("react.test.json") });
              sum += inst.props.i + (inst.$$typeof === Symbol.for("react.test.json") ? 1 : 0) + Object.keys(inst).length;
            }
            out.push(sum);
            out.join("|")
            """##
        try expectInterpreterScriptMatches(
            script,
            expected: ##"---:sym/typeprops,---:sym/typeprops,---:sym/typeprops,---:sym/typeprops|-e-:0/typeprops$$typeof,-e-:1/typeprops$$typeof,-e-:2/typeprops$$typeof,-e-:3/typeprops$$typeof|wec:0/typeprops$$typeof,wec:1/typeprops$$typeof,wec:2/typeprops$$typeof,wec:3/typeprops$$typeof|-e-:undefined/typeprops$$typeof,-e-:undefined/typeprops$$typeof,-e-:undefined/typeprops$$typeof,-e-:undefined/typeprops$$typeof|-e-:0/typeprops$$typeof,-e-:1/typeprops$$typeof,-e-:2/typeprops$$typeof,-e-:3/typeprops$$typeof|w--:0/typeprops,w--:1/typeprops,w--:2/typeprops,w--:3/typeprops|--c:0/typeprops,--c:1/typeprops,--c:2/typeprops,--c:3/typeprops|-e-:undefined/typeprops$$typeof,-e-:undefined/typeprops$$typeof,-e-:undefined/typeprops$$typeof,-e-:undefined/typeprops$$typeof|---:0/typeprops,---:1/typeprops,---:2/typeprops,---:3/typeprops|---:s0/typeprops,---:s1/typeprops,---:s2/typeprops,---:s3/typeprops|---:sym,-e-:1,wec:2,---:sym,-e-:4,wec:5,---:sym,-e-:7,wec:8,---:sym,-e-:10,wec:11|5,false,TypeError,{"type":1}|9,9|TypeError,TypeError,TypeError,TypeError,TypeError,TypeError|---:1,-e-:1,---:1|46050"##,
            moduleName: "define_prop_attrs"
        )
    }

    @Test("Symbol.for and Array.prototype.indexOf with strings match Node through the C fast paths")
    func symbolForAndStringIndexOfFastPaths() throws {
        // Symbol.for keeps keys of at most 16 bytes in a C cache that every GC clears. indexOf
        // compares string search values by contents in C.
        let script = ##"""
            var out = [];
            // Symbol.for through one call site: short, 16-byte, long, empty, non-ASCII, and built keys.
            var keys = ["a", "react.test.json", "sixteen.bytes.ok", "seventeen.bytes.x", "", "été", "react.element"];
            var first = keys.map(function (k) { return Symbol.for(k); });
            var same = [];
            for (var r = 0; r < 50; r++) {
              for (var i = 0; i < keys.length; i++) {
                var built = keys[i].split("").join("");
                if (Symbol.for(keys[i]) !== first[i] || Symbol.for(built) !== first[i]) same.push(r + ":" + i);
                var junk = { r: r, s: "x" + r + i, a: [r, i] };
              }
            }
            out.push(same.length === 0 ? "same" : same.join(","));
            out.push(first.map(function (s) { return Symbol.keyFor(s) + "/" + String(s.description); }).join(","));
            // Non-string keys go through ToString.
            out.push([Symbol.for(1) === Symbol.for("1"), Symbol.for() === Symbol.for("undefined"), Symbol.for(null) === Symbol.for("null"),
              Symbol.for({ toString: function () { return "obj"; } }) === Symbol.for("obj")].join(","));
            // Different keys with the same cache slot stay different.
            var many = [];
            for (var i = 0; i < 64; i++) many.push(Symbol.for("k" + i));
            var ok = true;
            for (var r = 0; r < 3; r++) for (var i = 0; i < 64; i++) if (Symbol.for("k" + i) !== many[i]) ok = false;
            for (var i = 0; i < 64; i++) for (var j = i + 1; j < 64; j++) if (many[i] === many[j]) ok = false;
            out.push(ok, Symbol("react.test.json") === Symbol.for("react.test.json"));
            // A replaced Symbol.for is called as is.
            var orig = Symbol.for;
            Symbol.for = function (k) { return "mine:" + k; };
            out.push(Symbol.for("a"));
            Symbol.for = orig;
            out.push(Symbol.for("a") === first[0]);
            // indexOf with strings: inline and built strings, misses, mixed arrays, holes, and fromIndex.
            var ex = ["children", "key", "ref"];
            var props = ["style", "children", "onPress", "key", "numberOfLines", "ref", "child", "children2"];
            var idx = [];
            for (var r = 0; r < 3; r++) for (var i = 0; i < props.length; i++) idx.push(ex.indexOf(props[i]), ex.indexOf(props[i].split("").join("")));
            out.push(idx.join(","));
            var mixed = [1, "1", null, undefined, true, "true", { a: 1 }, "", "long string that is not inline maybe 1234567890"];
            out.push([mixed.indexOf("1"), mixed.indexOf(1), mixed.indexOf(""), mixed.indexOf("true"), mixed.indexOf(true),
              mixed.indexOf("long string that is not inline maybe " + "1234567890"), mixed.indexOf("nope"), mixed.indexOf("1", 2)].join(","));
            var holey = ["a", , "b"];
            Array.prototype[1] = "b";
            out.push(holey.indexOf("b"));
            delete Array.prototype[1];
            out.push(holey.indexOf("b"), [1.5, 2.5].indexOf("1.5"), ["é", "e"].indexOf("e"), ["é", "e"].indexOf("é"));
            out.join("|")
            """##
        try expectInterpreterScriptMatches(
            script,
            expected: ##"same|a/a,react.test.json/react.test.json,sixteen.bytes.ok/sixteen.bytes.ok,seventeen.bytes.x/seventeen.bytes.x,/,été/été,react.element/react.element|true,true,true,true|true|false|mine:a|true|-1,-1,0,0,-1,-1,1,1,-1,-1,2,2,-1,-1,-1,-1,-1,-1,0,0,-1,-1,1,1,-1,-1,2,2,-1,-1,-1,-1,-1,-1,0,0,-1,-1,1,1,-1,-1,2,2,-1,-1,-1,-1|1,0,7,5,4,8,-1,-1|1|2|-1|1|0"##,
            moduleName: "symbol_for_index_of"
        )
    }

    @Test("Fused interpreter opcodes for strict compares, switch cases, upvalue cells, and returns match Node")
    func fusedStrictSwitchUpvalueAndRunOpcodes() throws {
        // chamois_interp_fuse writes these at load: strict compare + jump for every value kind,
        // integer switch cases, immediate compares in both operand orders, GET_UPVAL + LOAD_CELL or
        // STORE_CELL (with TDZ checks), LOAD_IMM or MOVE + RET, and forward jump threading for
        // `&&` / `||` chains. Runs of LOAD_IMM and MOVE stay canonical.
        let script = ##"""
            var out = [];
            // switch on integers (LOAD_INT + STRICT_EQ + JMP_TRUE), with odd discriminants.
            function sw(tag) {
              switch (tag) {
                case 0: return "zero";
                case 1: return "one";
                case 5: case 6: return "five-six";
                case -3: return "minus";
                case 100000: return "big";
                default: return "other";
              }
            }
            var tags = [0, 1, 5, 6, -3, 100000, 2, "1", 1.0, -0, NaN, null, undefined, true, 0.5, 1n, {}];
            var r = [];
            for (var k = 0; k < 3; k++) r.push(tags.map(sw).join(","));
            out.push(r[0], r[0] === r[2]);
            function fallthrough(t) { var s = ""; switch (t) { case 1: s += "a"; case 2: s += "b"; break; case 3: s += "c"; default: s += "d"; } return s; }
            out.push([1, 2, 3, 4, "2"].map(fallthrough).join(","));
            // Immediate compares + jumps, both operand orders and both jump kinds.
            function imm(x) {
              var s = "";
              if (x !== null) s += "a";
              if (x === undefined) s += "b";
              if (x === null || x === false) s += "c";
              if (x !== true && x !== undefined) s += "d";
              if (null === x) s += "e";
              while (x !== null && x !== undefined && typeof x === "object" && x.next !== undefined) { x = x.next; s += "n"; }
              return s;
            }
            out.push([null, undefined, false, true, 0, "", {}, { next: { next: { next: null } } }, NaN].map(imm).join(","));
            // Strict compares of every kind through fused compare + jump.
            var vals = [0, -0, NaN, 1, 1.5, "a", "ab", "a" + "b", "", null, undefined, true, false, 1n, 2n, 1n + 0n, Symbol.for("s"), Symbol.for("s"), {}, [], "longer string over sixteen bytes", "longer string over " + "sixteen bytes"];
            var m = [];
            for (var i = 0; i < vals.length; i++) {
              var row = "";
              for (var j = 0; j < vals.length; j++) {
                if (vals[i] === vals[j]) row += "1"; else row += "0";
                if (vals[i] !== vals[j]) row += "x"; else row += "y";
              }
              m.push(row);
            }
            out.push(m.join("/"));
            // && / || chains in conditions (jump threading).
            function chain(a, b, c, d) {
              var s = "";
              if (a !== b && c !== d) s += "1";
              if (a === b || c === d) s += "2";
              if ((a && b) || (c && d)) s += "3";
              if (a && b && c && d) s += "4";
              if (!(a || b || c)) s += "5";
              s += (a ? b ? "6" : "7" : c ? "8" : "9");
              var t = a && b || c && d;
              s += String(t);
              return s;
            }
            var cs = [];
            var opts = [0, 1, null, "x"];
            for (var a = 0; a < 4; a++) for (var b = 0; b < 4; b++) for (var c = 0; c < 4; c++) cs.push(chain(opts[a], opts[b], opts[c], opts[(a + b + c) % 4]));
            out.push(cs.join(","));
            // Captured variables that some code assigns (upvalue cells): reads, writes, doubles, TDZ.
            function counter() {
              var n = 0, d = 0.5, s = "", o = null;
              function inc() { n = n + 1; d = d + 0.25; s = s + n; o = { n: n }; return n; }
              function get() { return n + ":" + d + ":" + s + ":" + o.n; }
              return [inc, get];
            }
            var c2 = counter();
            for (var i = 0; i < 20; i++) c2[0]();
            out.push(c2[1]());
            function tdz() {
              var res = [];
              function readX() { return x; }
              function writeX() { x = 5; }
              try { readX(); res.push("no"); } catch (e) { res.push(e.constructor.name); }
              try { writeX(); res.push("no"); } catch (e) { res.push(e.constructor.name); }
              let x = 1;
              res.push(readX());
              writeX();
              res.push(readX(), x);
              return res.join(",");
            }
            out.push(tdz(), tdz());
            // Runs of LOAD_IMM and MOVE.
            function runs(p, q, r2) {
              var a, b, c, d, e;
              let f, g;
              var h = null, i2 = true, j = false;
              var x = p, y = q, z = r2, w = x;
              return [a, b, c, d, e, f, g, h, i2, j, x, y, z, w].map(String).join("") + three(z, y, x);
            }
            function three(a, b, c) { return a + "" + b + c; }
            var rr = [];
            for (var i = 0; i < 5; i++) rr.push(runs(i, "q" + i, i * 2));
            out.push(rr.join(","));
            // Loops with backward jumps under these fused forms.
            var lsum = 0, node = { v: 1, next: { v: 2, next: { v: 3, next: null } } };
            for (var it = 0; it < 200; it++) { var p = node; while (p !== null) { lsum += p.v; p = p.next; } }
            out.push(lsum);
            // Yoda null checks, long switches with chained cases, and returns of immediates and registers.
            function yoda(x) {
              var s = "";
              if (null !== x) s += "a";
              if (void 0 === x) s += "b";
              if (null === x || false === x) s += "c";
              if (true !== x && undefined !== x) s += "d";
              return s;
            }
            out.push([null, undefined, false, true, 0, "", {}].map(yoda).join(","));
            function tagName(t) {
              switch (t) {
                case 0: return "FunctionComponent";
                case 1: return "ClassComponent";
                case 3: return "HostRoot";
                case 4: return "HostPortal";
                case 5: return "HostComponent";
                case 6: return "HostText";
                case 7: return "Fragment";
                case 8: return "Mode";
                case 9: return "ContextConsumer";
                case 10: return "ContextProvider";
                case 11: return "ForwardRef";
                case 12: return "Profiler";
                case 13: return "SuspenseComponent";
                case 14: return "MemoComponent";
                case 15: return "SimpleMemoComponent";
                case 16: return "LazyComponent";
              }
              return null;
            }
            var names = [];
            for (var t = -1; t < 18; t++) names.push(String(tagName(t)));
            names.push(String(tagName("5")), String(tagName(5.5)), String(tagName(null)));
            out.push(names.join(","));
            function rets(k) { if (k === 0) return; if (k === 1) return null; if (k === 2) return true; if (k === 3) return k; var z = k * 2; return z; }
            out.push([0, 1, 2, 3, 4].map(function (k) { return String(rets(k)); }).join(","));
            out.join("|")
            """##
        try expectInterpreterScriptMatches(
            script,
            expected: ##"zero,one,five-six,five-six,minus,big,other,other,one,zero,other,other,other,other,other,other,other|true|ab,b,cd,d,d|cde,ab,acd,a,ad,ad,ad,adnnn,ad|1y1y0x0x0x0x0x0x0x0x0x0x0x0x0x0x0x0x0x0x0x0x/1y1y0x0x0x0x0x0x0x0x0x0x0x0x0x0x0x0x0x0x0x0x/0x0x0x0x0x0x0x0x0x0x0x0x0x0x0x0x0x0x0x0x0x0x/0x0x0x1y0x0x0x0x0x0x0x0x0x0x0x0x0x0x0x0x0x0x/0x0x0x0x1y0x0x0x0x0x0x0x0x0x0x0x0x0x0x0x0x0x/0x0x0x0x0x1y0x0x0x0x0x0x0x0x0x0x0x0x0x0x0x0x/0x0x0x0x0x0x1y1y0x0x0x0x0x0x0x0x0x0x0x0x0x0x/0x0x0x0x0x0x1y1y0x0x0x0x0x0x0x0x0x0x0x0x0x0x/0x0x0x0x0x0x0x0x1y0x0x0x0x0x0x0x0x0x0x0x0x0x/0x0x0x0x0x0x0x0x0x1y0x0x0x0x0x0x0x0x0x0x0x0x/0x0x0x0x0x0x0x0x0x0x1y0x0x0x0x0x0x0x0x0x0x0x/0x0x0x0x0x0x0x0x0x0x0x1y0x0x0x0x0x0x0x0x0x0x/0x0x0x0x0x0x0x0x0x0x0x0x1y0x0x0x0x0x0x0x0x0x/0x0x0x0x0x0x0x0x0x0x0x0x0x1y0x1y0x0x0x0x0x0x/0x0x0x0x0x0x0x0x0x0x0x0x0x0x1y0x0x0x0x0x0x0x/0x0x0x0x0x0x0x0x0x0x0x0x0x1y0x1y0x0x0x0x0x0x/0x0x0x0x0x0x0x0x0x0x0x0x0x0x0x0x1y1y0x0x0x0x/0x0x0x0x0x0x0x0x0x0x0x0x0x0x0x0x1y1y0x0x0x0x/0x0x0x0x0x0x0x0x0x0x0x0x0x0x0x0x0x0x1y0x0x0x/0x0x0x0x0x0x0x0x0x0x0x0x0x0x0x0x0x0x0x1y0x0x/0x0x0x0x0x0x0x0x0x0x0x0x0x0x0x0x0x0x0x0x1y1y/0x0x0x0x0x0x0x0x0x0x0x0x0x0x0x0x0x0x0x0x1y1y|2590,2381,259null,238x,190,18null,19null,180,1590,138x,159null,1381,190,180,19null,18null,170,17null,17null,170,2361,23461,2361,23461,170,170,17null,17null,236x,2346x,236x,2346x,1590,138x,159null,1381,190,180,19null,18null,2590,2381,259null,238x,190,18null,19null,180,170,170,17null,17null,2361,23461,2361,23461,170,17null,17null,170,236x,2346x,236x,2346x|20:5.5:1234567891011121314151617181920:20|ReferenceError,ReferenceError,1,5,5|ReferenceError,ReferenceError,1,5,5|undefinedundefinedundefinedundefinedundefinedundefinedundefinednulltruefalse0q0000q00,undefinedundefinedundefinedundefinedundefinedundefinedundefinednulltruefalse1q1212q11,undefinedundefinedundefinedundefinedundefinedundefinedundefinednulltruefalse2q2424q22,undefinedundefinedundefinedundefinedundefinedundefinedundefinednulltruefalse3q3636q33,undefinedundefinedundefinedundefinedundefinedundefinedundefinednulltruefalse4q4848q44|1200|cd,ab,acd,a,ad,ad,ad|null,FunctionComponent,ClassComponent,null,HostRoot,HostPortal,HostComponent,HostText,Fragment,Mode,ContextConsumer,ContextProvider,ForwardRef,Profiler,SuspenseComponent,MemoComponent,SimpleMemoComponent,LazyComponent,null,null,null,null|undefined,null,true,3,8"##,
            moduleName: "fused_strict_switch"
        )
    }

    @Test("Cached reads of absent properties on objects, arrays, functions, and strings see later prototype changes")
    func absentPropertyReadCaches() throws {
        // CH_PIC_PROTO_ABSENT caches `o.ref` on a plain object when neither the object nor its
        // prototype (which has no prototype) has `ref`. CH_PIC_HOLDER_ABSENT does the same for the
        // prototype of an array and for Function.prototype. Each read checks the shapes again, so a
        // property or getter added later on any object in the chain is seen.
        let objects = ##"""
            var out = [];
            function readRef(p) { return p.ref; }
            function readX(o) { return o.x; }
            function readK(o) { return o.k; }
            var ps = [{ a: 1 }, { a: 1, b: 2 }, { b: 3 }, { a: 1, ref: 7 }, { c: 1 }];
            var r = [];
            for (var i = 0; i < 40; i++) r.push(String(readRef(ps[i % ps.length])));
            out.push(r.join(","));
            // Add the property to Object.prototype: every cached absent read must now see it.
            Object.prototype.ref = "proto-ref";
            r = [];
            for (var i = 0; i < 10; i++) r.push(String(readRef(ps[i % ps.length])));
            out.push(r.join(","));
            delete Object.prototype.ref;
            r = [];
            for (var i = 0; i < 10; i++) r.push(String(readRef(ps[i % ps.length])));
            out.push(r.join(","));
            // A getter added on Object.prototype after the absent entry.
            for (var i = 0; i < 20; i++) readX({ q: i });
            Object.defineProperty(Object.prototype, "x", { get: function () { return "getter-x"; }, configurable: true });
            out.push(readX({ q: 1 }) + " " + readX({ x: 5 }));
            delete Object.prototype.x;
            out.push(String(readX({ q: 1 })));
            // Receivers with other prototypes: depth 2, null prototype, setPrototypeOf.
            function K() {} K.prototype.k = "from-K";
            var plain = { z: 1 };
            for (var i = 0; i < 20; i++) readK(plain);
            var viaK = new K(); viaK.z = 1;
            out.push(readK(plain) + " " + readK(viaK) + " " + readK(Object.create(null)));
            var withProto = { z: 1 };
            Object.setPrototypeOf(withProto, { k: "set-proto" });
            out.push(readK(withProto) + " " + readK(plain));
            var nullProtoParent = Object.create(null); nullProtoParent.k = "np";
            var child = Object.create(nullProtoParent); child.z = 1;
            out.push(readK(child) + " " + readK({ z: 1 }));
            var emptyParent = Object.create(null);
            var child2 = Object.create(emptyParent); child2.z = 1;
            for (var i = 0; i < 10; i++) readK(child2);
            emptyParent.k = "added-later";
            out.push(readK(child2) + " " + readK({ z: 1 }));
            // Methods called on absent properties throw TypeError.
            function callIt(o) { try { return o.missing(); } catch (e) { return e.constructor.name; } }
            var cr = [];
            for (var i = 0; i < 5; i++) cr.push(callIt({ a: i }));
            Object.prototype.missing = function () { return "now-there"; };
            cr.push(callIt({ a: 1 }));
            delete Object.prototype.missing;
            cr.push(callIt({ a: 1 }));
            out.push(cr.join(","));
            // Many shapes at one site (megamorphic) and the same shapes with the property defined later.
            var objs = [];
            for (var i = 0; i < 12; i++) { var o = {}; o["p" + i] = i; objs.push(o); }
            r = [];
            for (var t = 0; t < 3; t++) for (var i = 0; i < objs.length; i++) r.push(String(readRef(objs[i])));
            objs[3].ref = "own"; objs[7].ref = null;
            for (var i = 0; i < objs.length; i++) r.push(String(readRef(objs[i])));
            out.push(r.join(","));
            // GC: many temporary objects between cached reads.
            var acc = 0;
            for (var i = 0; i < 3000; i++) { var tmp = { a: i, s: "x" + i }; if (readRef(tmp) === undefined) acc++; }
            out.push(acc);
            out.join("|")
            """##
        try expectInterpreterScriptMatches(
            objects,
            expected: "undefined,undefined,undefined,7,undefined,undefined,undefined,undefined,7,undefined,undefined,undefined,undefined,7,undefined,undefined,undefined,undefined,7,undefined,undefined,undefined,undefined,7,undefined,undefined,undefined,undefined,7,undefined,undefined,undefined,undefined,7,undefined,undefined,undefined,undefined,7,undefined|proto-ref,proto-ref,proto-ref,7,proto-ref,proto-ref,proto-ref,proto-ref,7,proto-ref|undefined,undefined,undefined,7,undefined,undefined,undefined,undefined,7,undefined|getter-x 5|undefined|undefined from-K undefined|set-proto undefined|np undefined|added-later undefined|TypeError,TypeError,TypeError,TypeError,TypeError,now-there,TypeError|undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,own,undefined,undefined,undefined,null,undefined,undefined,undefined,undefined|3000",
            moduleName: "absent_props_objects"
        )
        let arraysAndFunctions = ##"""
            var out = [];
            function readType(a) { return a.type; }
            function readDP(f) { return f.defaultProps; }
            function readT(x) { return x.$$typeof; }
            // Arrays: absent on Array.prototype and Object.prototype.
            var arrs = [[1, 2], [], ["a"], [1.5, 2.5], [{}, null]];
            var r = [];
            for (var i = 0; i < 20; i++) r.push(String(readType(arrs[i % arrs.length])));
            out.push(r.join(","));
            Object.prototype.type = "obj-type";
            r = [];
            for (var i = 0; i < 5; i++) r.push(String(readType(arrs[i])));
            out.push(r.join(","));
            delete Object.prototype.type;
            Array.prototype.type = "arr-type";
            r = [];
            for (var i = 0; i < 5; i++) r.push(String(readType(arrs[i])));
            out.push(r.join(","));
            delete Array.prototype.type;
            out.push(String(readType([7])));
            // An own expando on one array.
            var ex = [1]; ex.type = "own";
            out.push(readType(ex) + " " + String(readType([2])));
            // A getter on Array.prototype and Object.prototype.
            for (var i = 0; i < 10; i++) readType([i]);
            Object.defineProperty(Array.prototype, "type", { get: function () { return "get-arr-" + this.length; }, configurable: true });
            out.push(readType([1, 2, 3]));
            delete Array.prototype.type;
            Object.defineProperty(Object.prototype, "type", { get: function () { return "get-obj"; }, configurable: true });
            out.push(readType([1]));
            delete Object.prototype.type;
            out.push(String(readType([1])));
            // Subclass arrays and arrays with another prototype.
            class MyArr extends Array {}
            MyArr.prototype.type = "my-arr";
            var ma = new MyArr(); ma.push(1);
            out.push(readType(ma) + " " + String(readType([1])));
            var ap = [1]; Object.setPrototypeOf(ap, { type: "set-proto" });
            out.push(readType(ap) + " " + String(readType([1])));
            var np = [1]; Object.setPrototypeOf(np, null);
            out.push(String(readType(np)) + " " + String(readType([1])));
            // Functions: absent on Function.prototype and Object.prototype.
            function f1() {} function f2(a, b) { return a + b; } var f3 = function () {}; var f4 = () => 1;
            var fns = [f1, f2, f3, f4];
            r = [];
            for (var i = 0; i < 16; i++) r.push(String(readDP(fns[i % fns.length])));
            out.push(r.join(","));
            Function.prototype.defaultProps = "fn-dp";
            r = [];
            for (var i = 0; i < 4; i++) r.push(String(readDP(fns[i])));
            out.push(r.join(","));
            delete Function.prototype.defaultProps;
            Object.prototype.defaultProps = "obj-dp";
            r = [];
            for (var i = 0; i < 4; i++) r.push(String(readDP(fns[i])));
            out.push(r.join(","));
            delete Object.prototype.defaultProps;
            f2.defaultProps = { a: 1 };
            out.push(JSON.stringify(readDP(f2)) + " " + String(readDP(f1)));
            function Cls() {} Object.setPrototypeOf(Cls, { defaultProps: "custom" });
            out.push(readDP(Cls) + " " + String(readDP(f3)));
            class C1 { static defaultProps = "static"; } class C2 {}
            out.push(readDP(C1) + " " + String(readDP(C2)));
            function* gen() {} async function af() {}
            out.push(String(readDP(gen)) + " " + String(readDP(af)));
            out.push(String(readDP(Math.max)) + " " + String(readDP(f4)));
            // Mixed receivers at one site: objects, arrays, and functions.
            var mixed = [{ $$typeof: 1 }, [1], f1, { a: 1 }, [], f4, "str", 5];
            r = [];
            for (var t = 0; t < 3; t++) for (var i = 0; i < mixed.length; i++) r.push(String(readT(mixed[i])));
            out.push(r.join(","));
            // Method calls on absent properties throw TypeError.
            function callA(a) { try { return a.nope(); } catch (e) { return e.constructor.name; } }
            function callF(f) { try { return f.nope(); } catch (e) { return e.constructor.name; } }
            var cr = [];
            for (var i = 0; i < 4; i++) { cr.push(callA([i])); cr.push(callF(f1)); }
            Array.prototype.nope = function () { return "arr-nope"; };
            Function.prototype.nope = function () { return "fn-nope"; };
            cr.push(callA([1])); cr.push(callF(f1));
            delete Array.prototype.nope; delete Function.prototype.nope;
            cr.push(callA([1])); cr.push(callF(f1));
            out.push(cr.join(","));
            // GC: many temporary arrays and closures between cached reads.
            var acc = 0;
            for (var i = 0; i < 3000; i++) {
              var tmp = [i, "s" + i];
              var fn = function () { return i; };
              if (readType(tmp) === undefined) acc++;
              if (readDP(fn) === undefined) acc++;
            }
            out.push(acc);
            out.join("|")
            """##
        try expectInterpreterScriptMatches(
            arraysAndFunctions,
            expected: "undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined|obj-type,obj-type,obj-type,obj-type,obj-type|arr-type,arr-type,arr-type,arr-type,arr-type|undefined|own undefined|get-arr-3|get-obj|undefined|my-arr undefined|set-proto undefined|undefined undefined|undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined|fn-dp,fn-dp,fn-dp,fn-dp|obj-dp,obj-dp,obj-dp,obj-dp|{\"a\":1} undefined|custom undefined|static undefined|undefined undefined|undefined undefined|1,undefined,undefined,undefined,undefined,undefined,undefined,undefined,1,undefined,undefined,undefined,undefined,undefined,undefined,undefined,1,undefined,undefined,undefined,undefined,undefined,undefined,undefined|TypeError,TypeError,TypeError,TypeError,TypeError,TypeError,TypeError,TypeError,arr-nope,fn-nope,TypeError,TypeError|6000",
            moduleName: "absent_props_arrays_fns"
        )
        // Strings use CH_PIC_HOLDER_ABSENT with String.prototype as the holder. A site with more than
        // 4 receiver shapes (`p.ref` below) uses ChVmState.absentCache when its PIC has no room.
        let stringsAndManyShapes = ##"""
            var out = [];
            function readDP(t) { return t.defaultProps; }
            function readRef(p) { return p.ref; }
            function readFoo(s) { return s.foo; }
            // Strings: absent on String.prototype and Object.prototype.
            var types = ["View", "Text", "", "aé", "x".repeat(40)];
            var r = [];
            for (var i = 0; i < 15; i++) r.push(String(readDP(types[i % types.length])));
            out.push(r.join(","));
            String.prototype.defaultProps = "str-dp";
            out.push(readDP("View") + " " + readDP(""));
            delete String.prototype.defaultProps;
            Object.prototype.defaultProps = "obj-dp";
            out.push(readDP("View") + " " + readDP("Text"));
            delete Object.prototype.defaultProps;
            out.push(String(readDP("View")));
            Object.defineProperty(String.prototype, "defaultProps", { get: function () { return "get-" + this; }, configurable: true });
            out.push(readDP("View"));
            delete String.prototype.defaultProps;
            out.push(String(readDP("View")));
            // Data properties on String.prototype read through the holder entry.
            for (var i = 0; i < 5; i++) readFoo("s" + i);
            String.prototype.foo = 42;
            r = [];
            for (var i = 0; i < 4; i++) r.push(readFoo("s" + i));
            String.prototype.foo = "changed";
            r.push(readFoo("z"));
            delete String.prototype.foo;
            r.push(String(readFoo("z")));
            out.push(r.join(","));
            // String own properties at a site that also sees absent reads.
            function readLen(s) { return s.length; }
            function read0(s) { return s[0]; }
            out.push(readLen("abc") + " " + read0("abc") + " " + String(readDP("abc")) + " " + "abc".charAt(1));
            // Mixed strings, functions, arrays, and objects at one site.
            function C() {}
            var mixed = ["View", C, [1], { a: 1 }, "Text", function () {}, [], { b: 2 }];
            r = [];
            for (var t = 0; t < 3; t++) for (var i = 0; i < mixed.length; i++) r.push(String(readDP(mixed[i])));
            C.defaultProps = "c-dp";
            for (var i = 0; i < mixed.length; i++) r.push(String(readDP(mixed[i])));
            out.push(r.join(","));
            // Many shapes at one site (more than the 4 PIC entries).
            var objs = [];
            for (var i = 0; i < 10; i++) { var o = {}; o["k" + i] = i; o.children = null; objs.push(o); }
            r = [];
            for (var t = 0; t < 4; t++) for (var i = 0; i < objs.length; i++) r.push(String(readRef(objs[i])));
            out.push(r.join(","));
            Object.prototype.ref = "proto-ref";
            r = [];
            for (var i = 0; i < objs.length; i++) r.push(String(readRef(objs[i])));
            out.push(r.join(","));
            delete Object.prototype.ref;
            r = [];
            for (var t = 0; t < 2; t++) for (var i = 0; i < objs.length; i++) r.push(String(readRef(objs[i])));
            out.push(r.join(","));
            // An own property on one of the shapes, a changed prototype, and a null prototype.
            objs[2].ref = "own-2";
            var sp = { k0: 0, children: null }; Object.setPrototypeOf(sp, { ref: "via-proto" });
            var np = Object.create(null); np.k0 = 0; np.children = null;
            var deep = Object.create({ mid: 1 }); deep.k0 = 0; deep.children = null;
            r = [];
            for (var t = 0; t < 2; t++) {
              for (var i = 0; i < objs.length; i++) r.push(String(readRef(objs[i])));
              r.push(readRef(sp), String(readRef(np)), String(readRef(deep)));
            }
            Object.getPrototypeOf(deep).ref = "deep-ref";
            r.push(readRef(deep));
            out.push(r.join(","));
            // The same shapes with a getter added to Object.prototype later.
            Object.defineProperty(Object.prototype, "ref", { get: function () { return "getter"; }, configurable: true });
            r = [];
            for (var i = 0; i < 4; i++) r.push(String(readRef(objs[i])));
            delete Object.prototype.ref;
            for (var i = 0; i < 4; i++) r.push(String(readRef(objs[i])));
            out.push(r.join(","));
            // Arguments objects at a megamorphic site.
            function argsRef() { return readRef(arguments); }
            out.push(String(argsRef(1, 2)));
            // GC: temporary objects with many shapes between cached reads.
            var acc = 0;
            for (var i = 0; i < 3000; i++) {
              var tmp = {}; tmp["p" + (i % 7)] = i; tmp.s = "x" + i;
              if (readRef(tmp) === undefined) acc++;
              if (readDP("t" + (i % 5)) === undefined) acc++;
            }
            out.push(acc);
            out.join("|")
            """##
        try expectInterpreterScriptMatches(
            stringsAndManyShapes,
            expected: "undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined|str-dp str-dp|obj-dp obj-dp|undefined|get-View|undefined|42,42,42,42,changed,undefined|3 a undefined b|undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,c-dp,undefined,undefined,undefined,undefined,undefined,undefined|undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined|proto-ref,proto-ref,proto-ref,proto-ref,proto-ref,proto-ref,proto-ref,proto-ref,proto-ref,proto-ref|undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined|undefined,undefined,own-2,undefined,undefined,undefined,undefined,undefined,undefined,undefined,via-proto,undefined,undefined,undefined,undefined,own-2,undefined,undefined,undefined,undefined,undefined,undefined,undefined,via-proto,undefined,undefined,deep-ref|getter,getter,own-2,getter,undefined,undefined,own-2,undefined|undefined|6000",
            moduleName: "absent_props_strings_mega"
        )
    }

    @Test("Hoisted var registers read undefined with any argument count when the interpreter skips their prologue")
    func undefPrologueSkipMatchesNode() throws {
        // chamois_interp_fuse writes CH_XOP_UNDEF_PROLOGUE over the run of LOAD_IMM undefined that
        // starts a function. The run is skipped when no argument went to one of its registers, so
        // these cases cover extra arguments, apply / call / bind / spread, builtin callbacks,
        // constructors, accessors, recursion, generators, and closures.
        let script = ##"""
            var out = [];
            function show(v) { return v === undefined ? "u" : String(v); }
            // Hoisted vars read before assignment, with fewer, equal, and more arguments than parameters.
            function f0() { var a, b, c; return show(a) + show(b) + show(c) + ":" + arguments.length; }
            function f2(x, y) { var a, b; var r = show(a) + show(b) + show(x) + show(y); a = 1; b = 2; return r; }
            out.push(f0(), f0(1), f0(1, 2, 3, 4, 5));
            out.push(f2(), f2(1), f2(1, 2), f2(1, 2, 3), f2(1, 2, 3, 4, 5, 6, 7));
            // Extra arguments land in the registers right after the parameters.
            function g(p) { var q, s, t; var res = [show(q), show(s), show(t), show(p)].join(""); q = 9; return res + arguments[1] + arguments[2]; }
            out.push(g(1, "A", "B"), g(1), g(), g(1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15, 16, 17, 18, 19, 20));
            // apply, call, bind, spread, and a callback from a builtin.
            var args300 = []; for (var i = 0; i < 300; i++) args300.push(i);
            out.push(f2.apply(null, args300), f2.call(null, "c"), f2.bind(null, "b1")("b2", "b3"), f2(...[7, 8, 9]));
            out.push([5, 6, 7].map(function (v, i, arr) { var x, y; var r = show(x) + show(y) + v; x = v; y = i; return r; }).join(","));
            out.push([1, 2].reduce(function (acc, v) { var z, w; var r = acc + show(z) + show(w) + v; z = 1; w = 2; return r; }, ""));
            // Constructors, getters, setters, methods, and recursion.
            function P(a) { var t, u; this.s = show(t) + show(u) + show(a); t = 1; u = 2; }
            out.push(new P().s, new P(1).s, new P(1, 2, 3).s);
            var o = {
              get gx() { var m, n; var r = show(m) + show(n); m = 1; n = 2; return r; },
              set sx(v) { var m, n; this.log = show(m) + show(n) + v; m = 3; n = 4; },
              meth: function (a) { var k, l; var r = show(k) + show(l) + show(a); k = 5; l = 6; return r; }
            };
            o.sx = "S";
            out.push(o.gx, o.log, o.meth(), o.meth(1, 2, 3));
            function rec(n) { var acc, tmp; if (n === 0) return "x"; var r = show(acc) + show(tmp) + rec(n - 1, n, n); acc = n; tmp = n; return r; }
            out.push(rec(4));
            // Loops at the start of a function (a jump back to an early instruction) and var in a loop.
            function lp(n) { var i, s, k; s = ""; for (i = 0; i < n; i++) { var k2; s += show(k2) + show(k); k = i; k2 = i; } return s; }
            out.push(lp(3), lp(0));
            // Sloppy functions whose parameters alias `arguments`, and a var that repeats a parameter.
            function al(a, b) { var a; var c; arguments[1] = "B"; return show(a) + show(b) + show(c); }
            out.push(al(1, 2), al(1), al(1, 2, 3));
            // Generators and async functions.
            function* gen(a) { var x, y; yield show(x) + show(y) + show(a); x = 1; y = 2; yield show(x) + show(y); }
            var it = gen(1, 2, 3); out.push(it.next().value, it.next().value);
            // Arrow functions and closures that capture vars.
            var mk = function (a) { var c1, c2; return function (b) { var d, e; var r = show(c1) + show(c2) + show(d) + show(e) + a + b; c1 = 1; d = 2; return r; }; };
            var cl = mk("A"); out.push(cl("B"), cl("C", "D", "E"));
            // Many calls with different argument counts at one site.
            function many(a, b, c) { var v1, v2, v3, v4; var r = show(v1) + show(v2) + show(v3) + show(v4); v1 = a; v2 = b; v3 = c; v4 = 4; return r; }
            var mr = [];
            for (var j = 0; j < 8; j++) mr.push(many.apply(null, args300.slice(0, j)));
            out.push(mr.join(","));
            // GC between calls.
            var acc = 0;
            for (var j = 0; j < 2000; j++) { var tmpObj = { j: j, s: "s" + j }; if (many(tmpObj, j) === "uuuu") acc++; }
            out.push(acc);
            out.join("|")
            """##
        try expectInterpreterScriptMatches(script, expected: "uuu:0|uuu:1|uuu:5|uuuu|uu1u|uu12|uu12|uu12|uuu1AB|uuu1undefinedundefined|uuuuundefinedundefined|uuu123|uu01|uucu|uub1b2|uu78|uu5,uu6,uu7|uu1uu2|uuu|uu1|uu1|uu|uuS|uuu|uu1|uuuuuuuux|uu0011||1Bu|1uu|1Bu|uu1|12|uuuuAB|1uuuAC|uuuu,uuuu,uuuu,uuuu,uuuu,uuuu,uuuu,uuuu|2000", moduleName: "undef_prologue")
    }

    @Test("super() with plain arguments passes them to the parent constructor directly")
    func superCallArgumentsMatchNode() throws {
        // `super(args)` with no spread compiles to __ch_construct_args(parent, new.target, ...args),
        // which the interpreter turns into a construct frame without an argument array. These
        // cases cover argument counts, evaluation order, new.target, overridden methods called from
        // the parent, parents that return values, native and bound parents, errors, arrows, and
        // spread.
        let script = ##"""
            var out = [];
            var log = [];
            // Plain parents with 0 to 4 arguments, fewer and more arguments than parameters, and defaults.
            class P0 { constructor() { this.n = arguments.length; this.t = new.target.name; } }
            class P2 { constructor(a, b = "d") { this.v = String(a) + "," + String(b) + "," + arguments.length; } }
            class C0 extends P0 { constructor() { super(); } }
            class C1 extends P0 { constructor(x) { super(x); } }
            class C2 extends P2 { constructor(a, b, c) { super(a, b, c); this.c = c; } }
            class C3 extends P2 { constructor(a) { super(a); } }
            class C4 extends P2 { constructor() { super(1, 2, 3, 4); } }
            out.push(new C0().n + new C0().t, new C1(5).n + new C1().t);
            out.push(new C2(1, 2, 3).v + "|" + new C2(1, 2, 3).c, new C3(7).v, new C3().v, new C4().v);
            // Argument order and side effects, with the parent reading the arguments it gets.
            function tick(v) { log.push(v); return v; }
            class C5 extends P2 { constructor() { super(tick("a"), tick("b")); log.push("after"); } }
            new C5(); out.push(log.join(""));
            // The parent calls an overridden method on `this`, so the object must already have the subclass prototype.
            class Base { constructor(v) { this.kind = this.describe(v); } describe(v) { return "base" + v; } }
            class Derived extends Base { constructor(v) { super(v * 2); this.extra = 1; } describe(v) { return "derived" + v; } }
            var d = new Derived(4);
            out.push(d.kind, d.extra, d instanceof Derived, d instanceof Base, Object.getPrototypeOf(d) === Derived.prototype);
            // Three levels, with new.target seen in the root.
            class A { constructor(x) { this.tag = new.target.name + x; } }
            class B extends A { constructor(x) { super(x + "b"); } }
            class Cc extends B { constructor(x) { super(x + "c"); } }
            out.push(new Cc("!").tag, new B("?").tag);
            // A parent that returns an object, and one that returns a primitive.
            class RetObj { constructor(v) { return { boxed: v }; } }
            class RO extends RetObj { constructor(v) { super(v); this.more = 2; } }
            var ro = new RO(9); out.push(JSON.stringify(ro));
            class RetPrim { constructor(v) { this.v = v; return 42; } }
            class RP extends RetPrim { constructor(v) { super(v); } }
            out.push(new RP(3).v);
            // Native parents.
            class MyArr extends Array { constructor(a, b) { super(a, b); } }
            var ma = new MyArr(1, 2); out.push(ma.length, ma[1], ma instanceof MyArr, Array.isArray(ma));
            class MyErr extends Error { constructor(m) { super(m); this.name = "MyErr"; } }
            var me = new MyErr("boom"); out.push(me.message, me instanceof Error, me instanceof MyErr, String(me));
            class MyMap extends Map { constructor() { super([[1, "one"]]); } }
            out.push(new MyMap().get(1));
            // Function parents (not classes), and a bound function parent.
            function FP(v) { this.fp = v; }
            class FC extends FP { constructor(v) { super(v + 1); } }
            out.push(new FC(1).fp);
            var BoundP = FP.bind(null, "bound"); BoundP.prototype = FP.prototype;
            class BC extends BoundP { constructor() { super("ignored"); } }
            out.push(new BC().fp);
            // A parent that is not a constructor, and extends null.
            try { var NotCtor = () => {}; NotCtor.prototype = {}; class NC extends NotCtor { constructor() { super(); } } new NC(); out.push("no error"); } catch (e) { out.push(e instanceof TypeError); }
            try { class EN extends null { constructor() { super(); } } new EN(); out.push("no error"); } catch (e) { out.push(e instanceof TypeError); }
            // super() inside an arrow function, and spread arguments.
            class AR extends P2 { constructor(a) { const f = () => super(a, "arrow"); f(); } }
            out.push(new AR(1).v);
            class SP extends P2 { constructor(...xs) { super(...xs); } }
            out.push(new SP(1, 2, 3).v, new SP().v);
            // Default derived constructors.
            class DD extends P2 {}
            out.push(new DD("x", "y").v);
            // Many iterations with allocation in between.
            class Pt { constructor(x, y) { this.x = x; this.y = y; } }
            class Pt3 extends Pt { constructor(x, y, z) { super(x, y); this.z = z; } }
            var s = 0, keep = [];
            for (var i = 0; i < 3000; i++) { var p = new Pt3(i, i * 2, "z" + i); s += p.x + p.y + p.z.length; if (i % 100 === 0) keep.push(p); }
            out.push(s, keep.length, keep[5].z, keep[5].y);
            out.join(";");
            """##
        try expectInterpreterScriptMatches(script, expected: ##"0C0;1C1;1,2,3|3;7,d,1;undefined,d,1;1,2,4;abafter;derived8;1;true;true;true;Cc!cb;B?b;{"boxed":9,"more":2};3;2;2;true;true;boom;true;true;MyErr: boom;one;2;bound;true;true;1,arrow,2;1,2,3;undefined,d,0;x,y,2;13509390;30;z500;1000"##, moduleName: "super_args")
    }

    @Test("Stores into array holes match Node, AOT, and GC stress")
    func arrayHoleStoresMatchNode() throws {
        // `Array(n)` followed by `a[i] = v` (React.createElement with two or more children) stores
        // into holes. The interpreter does this in C (ch_interp_set_elem_append) when the array is
        // extensible and Array.prototype and Object.prototype are pristine. These cases cover value
        // kinds, partial fills, a setter or a read-only index on a prototype, non-extensible,
        // sealed, and frozen arrays, named properties, subclasses, and many arrays across GCs.
        let script = ##"""
            var out = "";
            function put() { for (var i = 0; i < arguments.length; i++) out += (out ? ";" : "") + String(arguments[i]); }
            function show(a) { var r = ""; for (var i = 0; i < a.length; i++) r += (i ? "," : "") + (i in a ? String(a[i]) : "_"); return r; }
            // Array(n) filled in order, out of order, and in part, with every value kind.
            function children() { var n = arguments.length - 1; var c = Array(n); for (var i = 0; i < n; i++) c[i] = arguments[i + 1]; return c; }
            var c3 = children("p", 1, "two", { k: 3 });
            put(c3.length, show(c3), typeof c3[2], c3[2].k);
            var mix = Array(6); mix[5] = 1.5; mix[0] = 2 ** 40; mix[2] = null; mix[3] = undefined; mix[1] = true;
            put(show(mix), 4 in mix, 3 in mix, Object.keys(mix).join(""));
            var part = Array(4); part[1] = "b"; part[3] = -0;
            put(show(part), Object.is(part[3], -0), part.indexOf("b"), Object.keys(part).join(""));
            // Storing over a filled hole, then into the hole after a read.
            var re = Array(2); re[0] = 1; re[0] = 2; var before = re[1]; re[1] = 3; put(show(re), before);
            // A setter for an index on Array.prototype runs for holes, not for own elements.
            var log = "";
            Object.defineProperty(Array.prototype, 1, { set: function (v) { log += "set" + v; }, get: function () { return "inherited"; }, configurable: true });
            var sa = Array(3); sa[0] = "a"; sa[1] = "b"; sa[2] = "c";
            put(show(sa), sa.hasOwnProperty(1), log);
            delete Array.prototype[1];
            var sb = Array(2); sb[1] = "own"; put(show(sb), sb.hasOwnProperty(1));
            // A read-only index on Object.prototype blocks the store (silently in sloppy code, TypeError in strict code).
            Object.defineProperty(Object.prototype, 0, { value: "ro", writable: false, configurable: true });
            var ra = Array(2); ra[0] = "x"; ra[1] = "y"; put(show(ra), ra.hasOwnProperty(0));
            try { (function () { "use strict"; var rb = Array(1); rb[0] = "z"; })(); put("no error"); } catch (e) { put(e instanceof TypeError); }
            delete Object.prototype[0];
            // Non-extensible, sealed, and frozen arrays keep their holes.
            var ne = Object.preventExtensions(Array(2)); ne[0] = 1; put(show(ne), ne.hasOwnProperty(0));
            var se = Object.seal(Array(2)); se[1] = 1; put(show(se));
            var fr = Object.freeze(Array(2)); fr[0] = 1; put(show(fr));
            try { (function () { "use strict"; var x = Object.preventExtensions(Array(1)); x[0] = 1; })(); put("no error"); } catch (e) { put(e instanceof TypeError); }
            // An array with a named property, and a subclass instance.
            var np = Array(2); np.extra = 1; np[0] = "n"; put(show(np));
            class Sub extends Array {}
            var su = new Sub(2); su[1] = "s"; put(show(su), su instanceof Sub);
            // Many arrays with heap numbers and objects across GCs.
            var keep = [], sum = 0;
            for (var j = 0; j < 4000; j++) {
              var a = Array(3);
              a[2] = j + 0.5; a[0] = { j: j }; a[1] = "s" + j;
              sum += a[0].j + a[2] + a[1].length;
              if (j % 500 === 0) keep.push(a);
            }
            put(sum, keep.length, show(keep[3]).replace("[object Object]", "o"), keep[7][0].j);
            out;
            """##
        try expectInterpreterScriptMatches(script, expected: ##"3;1,two,[object Object];object;3;1099511627776,true,null,undefined,_,1.5;false;true;01235;_,b,_,0;true;1;13;2,3;undefined;a,inherited,c;false;setb;_,own;true;ro,y;false;true;_,_;false;_,_;_,_;true;n,_;_,s;true;16016890;8;o,s1500,1500.5;3500"##, moduleName: "array_holes")
    }

    @Test("Add-property caches check the prototype, and match Node, AOT, and GC stress")
    func addPropertyCacheChecksPrototypeMatchesNode() throws {
        // A store that adds a property is cached by the receiver's shape (CH_PIC_ADD_INLINE_PROTO and
        // the byValSet ADD_INLINE entries). Shapes do not record the prototype, so the entries also
        // check it: a setter or a read-only property on another prototype must not be skipped. These
        // cases cover setters and read-only properties on other prototypes and ones defined later
        // (also through the C Object.defineProperty path), frozen and changed prototypes, computed
        // keys, and a base constructor that runs for many subclasses. The allocation loop moves the
        // prototypes to the old generation, where the entries are recorded.
        let script = ##"""
            var out = '';
            function put(s) { out += s + ';'; }
            // The prototypes below move to the old generation in churn(), before the cases run.
            var log = '';
            class A { set x(v) { log += 'set' + v; } get x() { return 'getter'; } }
            var hits = '';
            class Base { constructor(v) { this.p = v; this.q = v + 1; } }
            var classes = [];
            for (var i = 0; i < 6; i++) classes.push(class extends Base {});
            class Watch extends Base {}
            Object.defineProperty(Watch.prototype, 'q', { set(v) { hits += 'q' + v; }, get() { return 'wq'; }, configurable: true });
            function Pt(x) { this.x = x; this.z = 0; }
            var p0 = new Pt(0);
            var fp = { k: 1 };
            var klog = '';
            var kp = {}; Object.defineProperty(kp, 'm', { set(v) { klog += 'm' + v; }, configurable: true });
            var sp = {};
            var rp = {};
            var keep = [];
            for (var i = 0; i < 300; i++) keep = new Array(1000).fill(i);

            // 1. A setter on another prototype, with the same receiver shape.
            function initX(o, v) { o.x = v; return o; }
            initX({}, 1); initX({}, 2);
            var a = initX(new A(), 3);
            put(log + ',' + a.x + ',' + Object.prototype.hasOwnProperty.call(a, 'x'));

            // 2. A read-only property defined later on Object.prototype.
            function setY(o, v) { o.y = v; return o; }
            setY({}, 1); setY({}, 2);
            Object.defineProperty(Object.prototype, 'y', { value: 'ro', writable: false, configurable: true });
            var b = setY({}, 3);
            put(b.y + ',' + Object.prototype.hasOwnProperty.call(b, 'y'));
            delete Object.prototype.y;
            var b2 = setY({}, 4);
            put(b2.y + ',' + Object.prototype.hasOwnProperty.call(b2, 'y'));

            // 3. Base constructor adds with many subclass prototypes, one with a setter.
            var sum = 0;
            for (var r = 0; r < 3; r++) {
              for (var i = 0; i < classes.length; i++) { var o = new classes[i](i); sum += o.p + o.q; }
              var w = new Watch(10);
              put(w.p + ',' + w.q + ',' + Object.prototype.hasOwnProperty.call(w, 'q'));
            }
            put(sum + ',' + hits);

            // 4. A setter added later to an old prototype.
            var pts = [new Pt(1), new Pt(2)];
            var zlog = '';
            Object.defineProperty(Pt.prototype, 'z', { set(v) { zlog += 'z' + v; }, configurable: true });
            var p3 = new Pt(3);
            put(zlog + ',' + Object.prototype.hasOwnProperty.call(p3, 'z') + ',' + pts[1].z);

            // 5. A frozen prototype that has the property.
            function setK(o, v) { o.k = v; return o; }
            setK(Object.create(fp), 5); setK(Object.create(fp), 6);
            Object.freeze(fp);
            var fk = setK(Object.create(fp), 7);
            put(fk.k + ',' + Object.prototype.hasOwnProperty.call(fk, 'k'));

            // 6. Computed-key stores with a setter on another prototype.
            function setKey(o, k, v) { o[k] = v; return o; }
            var key = 'm';
            setKey({}, key, 1); setKey({}, key, 2);
            var km = setKey(Object.create(kp), key, 3);
            put(klog + ',' + Object.prototype.hasOwnProperty.call(km, 'm'));

            // 7. A new prototype for an object on the chain.
            function setS(o, v) { o.s = v; return o; }
            setS(Object.create(sp), 1); setS(Object.create(sp), 2);
            var slog = '';
            Object.setPrototypeOf(sp, { set s(v) { slog += 's' + v; } });
            var so3 = setS(Object.create(sp), 3);
            put(slog + ',' + Object.prototype.hasOwnProperty.call(so3, 's'));

            // 8. A read-only data property defined later through the C Object.defineProperty path.
            function setN(o, v) { o.n = v; return o; }
            setN(Object.create(rp), 1); setN(Object.create(rp), 2);
            function defRo(o) { Object.defineProperty(o, 'n', { value: 1 }); return o; }
            defRo({}); defRo({});
            defRo(rp);
            var rn = setN(Object.create(rp), 3);
            put(rn.n + ',' + Object.prototype.hasOwnProperty.call(rn, 'n'));
            out;
            """##
        try expectInterpreterScriptMatches(script, expected: ##"set3,getter,false;ro,false;4,true;10,wq,false;10,wq,false;10,wq,false;108,q11q11q11;z0,false,0;1,false;m3,false;s3,false;1,false;"##, moduleName: "add_proto")
    }

    @Test("Accessor definitions on young objects keep caches correct, and match Node, AOT, and GC stress")
    func accessorDefinesOnYoungObjectsMatchNode() throws {
        // An accessor definition on a young plain object that changes its shape keeps picEpoch
        // (JSVM.invalidatePICsAfterAccessorDefine): an object literal getter, or the React test
        // renderer's `Object.defineProperty(element, "root", { get })`. These cases check the caches
        // that could see such an object: reads and adds at sites keyed by its old shape, absent
        // reads and adds through it as a prototype, data properties that become getters, getters
        // redefined in place, class accessors, and many objects with their own getter closures.
        let script = ##"""
            var out = '';
            function put(s) { out += s + ';'; }
            function rd(o) { return o.v; }
            function rdRoot(o) { return o.root; }
            function wr(o, x) { o.w = x; return o; }

            // 1. Same-shape objects: an accessor on one leaves cached reads of the others correct.
            var s1 = { v: 1, root: 'r1' }, s2 = { v: 2, root: 'r2' }, s3 = { v: 3, root: 'r3' };
            var acc = rd(s1) + rd(s2) + rdRoot(s1) + rdRoot(s2);
            Object.defineProperty(s2, 'root', { get: function () { return 'g' + this.v; }, configurable: true });
            put(acc + ',' + rd(s1) + rd(s2) + rd(s3) + ',' + rdRoot(s1) + rdRoot(s2) + rdRoot(s3));

            // 2. A getter on a young prototype after a cached absent read and a cached add.
            var yp = {};
            function rdMiss(o) { return o.miss; }
            function wrMiss(o, x) { o.miss = x; return o; }
            var ya = Object.create(yp), yb = Object.create(yp);
            var r2 = String(rdMiss(ya)) + String(rdMiss(yb));
            wrMiss(Object.create(yp), 1); wrMiss(Object.create(yp), 2);
            var ylog = '';
            Object.defineProperty(yp, 'miss', { get: function () { return 'got'; }, set: function (x) { ylog += 's' + x; }, configurable: true });
            var yc = wrMiss(Object.create(yp), 3);
            put(r2 + ',' + rdMiss(ya) + ',' + ylog + ',' + Object.prototype.hasOwnProperty.call(yc, 'miss'));

            // 3. A data property read through a cached site, then turned into a getter.
            var d1 = { v: 'data' }, d2 = { v: 'data2' };
            var r3 = rd(d1) + rd(d1) + rd(d2);
            Object.defineProperty(d1, 'v', { get: function () { return 'getter'; }, configurable: true });
            put(r3 + ',' + rd(d1) + ',' + rd(d2));

            // 4. An accessor redefined in place (same shape) with a new getter.
            var g1 = {};
            Object.defineProperty(g1, 'v', { get: function () { return 'one'; }, configurable: true });
            var r4 = rd(g1) + rd(g1);
            Object.defineProperty(g1, 'v', { get: function () { return 'two'; }, configurable: true });
            put(r4 + ',' + rd(g1));

            // 5. Object literal getters in a loop, each with its own closure.
            var lits = [];
            for (var i = 0; i < 50; i++) { (function (k) { lits.push({ get v() { return k * 2; }, root: k }); })(i); }
            var s5 = 0, s5r = 0;
            for (var i = 0; i < lits.length; i++) { s5 += rd(lits[i]); s5r += rdRoot(lits[i]); }
            put(s5 + ',' + s5r);

            // 6. The React test renderer pattern: elements get a `root` getter while other reads stay cached.
            function makeEl(type, props) {
              var el = { type: type, props: props, key: null };
              Object.defineProperty(el, 'root', { get: function () { return this.type + '!'; }, configurable: true });
              return el;
            }
            function typeOf(el) { return el.type; }
            function propsOf(el) { return el.props; }
            var r6 = '';
            for (var i = 0; i < 200; i++) {
              var el = makeEl('t' + (i % 3), { n: i });
              wr(el, i);
              if (i % 50 === 0) r6 += typeOf(el) + propsOf(el).n + rdRoot(el) + el.w + '|';
            }
            put(r6);

            // 7. Class getters and setters defined on new prototypes, and instances.
            class C { constructor(v) { this._v = v; } get v() { return this._v * 10; } set v(x) { this._v = x; } }
            var cs = [new C(1), new C(2)];
            var r7 = rd(cs[0]) + rd(cs[1]);
            cs[0].v = 5;
            class D extends C { get v() { return -this._v; } }
            var dd = new D(4);
            put(r7 + ',' + rd(cs[0]) + ',' + rd(dd) + ',' + rd(new C(7)));

            // 8. A getter added to a young object that is the prototype of objects read at a cached site.
            var mp = { v: 'proto' };
            var m1 = Object.create(mp), m2 = Object.create(mp);
            var r8 = rd(m1) + rd(m2);
            Object.defineProperty(mp, 'v', { get: function () { return 'pg'; }, configurable: true });
            put(r8 + ',' + rd(m1) + rd(m2));
            out;
            """##
        try expectInterpreterScriptMatches(script, expected: ##"3r1r2,123,r1g2r3;undefinedundefined,got,s3,false;datadatadata2,getter,data2;oneone,two;2450,1225;t00t0!0|t250t2!50|t1100t1!100|t0150t0!150|;30,50,-4,70;protoproto,pgpg;"##, moduleName: "young_accessors")
    }

    @Test("Set sites whose entry 0 has another shape use the other PIC entries, and match Node, AOT, and GC stress")
    func setFastPathsScanOtherPICEntriesMatchNode() throws {
        // The interpreter set fast paths (L_set_prop and the store-item runs) also try PIC entries 1
        // to 3 when entry 0 has another shape (ch_interp_set_scan). The first object of a constructor
        // with more than 8 properties has other shapes than the later ones, so sites that see it first
        // keep it in entry 0. These cases cover own stores and adds on later entries, adds that must
        // check the prototype (a setter or a read-only property on another prototype), non-extensible
        // and frozen objects, and sites with more shapes than entries.
        let script = ##"""
            var out = '';
            function put(s) { out += s + ';'; }
            // The first Node keeps the properties past its 8 inline slots in its overflow array, so it has other
            // shapes than the Nodes made after it. Each site below sees it first, so it fills PIC entry 0.
            function Node(t) {
              this.t = t; this.a = null; this.b = null; this.c = null; this.d = null; this.e = null;
              this.f = 0; this.g = 0; this.h = 0; this.i = 0; this.j = null; this.k = null; this.m = t;
            }
            var nodes = [];
            for (var n = 0; n < 40; n++) nodes.push(new Node(n));
            var log = '';
            function F() {} function G() {}
            Object.defineProperty(G.prototype, 'x', { set(v) { log += 'set' + v; }, get() { return 'gx'; }, configurable: true });
            function R() {}
            Object.defineProperty(R.prototype, 'x', { value: 'ro', writable: false, configurable: true });
            var keep = [];
            for (var n = 0; n < 300; n++) keep = new Array(1000).fill(n);

            // 1. Own stores (SET_PROP and the fused store-item runs) at sites that see the first Node first.
            function upd(o, v) { o.f = v; o.g = 7; o.h = null; o.a = 'str'; o.m = v * 2; o.b = o; return o; }
            for (var r = 0; r < 3; r++) for (var n = 0; n < nodes.length; n++) upd(nodes[n], n + r);
            var s1 = 0;
            for (var n = 0; n < nodes.length; n++) { var o = nodes[n]; s1 += o.f + o.g + o.m + (o.h === null ? 1 : 0) + (o.a === 'str' ? 1 : 0) + (o.b === o ? 1 : 0); }
            put(s1);
            function bump(o) { o.i = o.i + 1; o.k = o.t; }
            for (var r = 0; r < 5; r++) for (var n = nodes.length - 1; n >= 0; n--) bump(nodes[n]);
            put(nodes[0].i + ',' + nodes[39].i + ',' + nodes[0].k + ',' + nodes[39].k);

            // 2. Adds where entry 0 is another shape, and the add on entry 1 must check the prototype.
            function setX(o, v) { o.x = v; return o; }
            setX({ q: 1 }, 1);
            var f1 = setX(new F(), 2), f2 = setX(new F(), 3);
            var g1 = setX(new G(), 4);
            var r1 = setX(new R(), 5);
            var f3 = setX(new F(), 6);
            put(f1.x + ',' + f2.x + ',' + f3.x + ',' + log + ',' + g1.x + ',' + Object.prototype.hasOwnProperty.call(g1, 'x') + ',' + r1.x + ',' + Object.prototype.hasOwnProperty.call(r1, 'x'));

            // 3. Fused store-item adds: entry 0 is an object literal shape, then objects of other shapes.
            function fill(o) { o.p = 1; o.q2 = null; o.r = 'r'; o.s = o; return o; }
            fill({ z: 0 });
            var a1 = fill({}), a2 = fill(new F()), a3 = fill(new G()), a4 = fill({ z: 1 });
            put([a1, a2, a3, a4].map(function (o) { return o.p + o.q2 + o.r + (o.s === o) + Object.keys(o).join(''); }).join('|'));

            // 4. A non-extensible object and a frozen one with a shape that an entry past 0 holds.
            var ne = Object.preventExtensions(new F()), fz = Object.freeze({ q: 2 });
            setX(ne, 7);
            try { (function () { 'use strict'; setX(fz, 8); })(); } catch (e) { put('frozen-sloppy-site'); }
            put(ne.x + ',' + fz.x);

            // 5. More shapes than entries.
            var shapes = [];
            for (var n = 0; n < 7; n++) { var o = {}; o['k' + n] = n; shapes.push(o); }
            var s5 = '';
            for (var r = 0; r < 2; r++) for (var n = 0; n < shapes.length; n++) { setX(shapes[n], n * 10 + r); s5 += shapes[n].x + ','; }
            put(s5);
            out;
            """##
        try expectInterpreterScriptMatches(script, expected: ##"2980;5,5,0,39;2,3,6,set4,gx,false,ro,false;1rtruepq2rs|1rtruepq2rs|1rtruepq2rs|1rtruezpq2rs;undefined,undefined;0,10,20,30,40,50,60,1,11,21,31,41,51,61,;"##, moduleName: "set_scan")
    }

    @Test("Fused argument MOVEs before calls match Node, AOT, and GC stress")
    func fusedArgumentMovesMatchNode() throws {
        // chamois_interp_fuse writes CH_XOP_MOVE2, CH_XOP_MOVE_CALL, and CH_XOP_MOVE_CALL_METHOD over
        // the argument MOVEs before a call. These cases cover calls and method calls with 0 to 5
        // arguments, a jump to the second MOVE of a fused pair (a conditional argument), calls as
        // arguments, for-of loops (whose iterator steps keep their own fusion), MOVEs before store
        // items and returns, primitive receivers, call and apply, and a callee that throws.
        let script = ##"""
            var out = '';
            function put(s) { out += s + ';'; }
            function f0() { return 'z'; }
            function f1(a) { return '' + a; }
            function f2(a, b) { return a + '-' + b; }
            function f3(a, b, c) { return a + b + c; }
            function f5(a, b, c, d, e) { return [a, b, c, d, e].join(''); }
            var o = { m: function (a, b) { return this.k + a + b; }, k: 'K', n: function () { return this.k; } };

            // 1. Argument MOVEs before CALL and CALL_METHOD, with 0 to 5 arguments.
            var x = 1, y = 2, z = 3, u = 'u', v = 'v';
            var s1 = '';
            for (var i = 0; i < 50; i++) {
              s1 = f0() + f1(x) + f2(x, y) + f3(x, y, z) + f5(u, v, x, y, z) + o.m(u, v) + o.n();
            }
            put(s1);
            function callM(obj, a) { return obj.n() + obj.m(a, a) + obj.m(obj.n(), a); }
            var s1b = '';
            for (var i = 0; i < 20; i++) s1b = callM(o, i);
            put(s1b);

            // 2. A conditional argument: the true branch jumps to the second MOVE of a fused pair.
            function pick(c, a, b, d) { return f2(c ? a : b, d); }
            var s2 = '';
            for (var i = 0; i < 6; i++) s2 += pick(i % 2 === 0, 'a' + i, 'b' + i, 'd') + ',';
            put(s2);
            function pick3(c, a, b, d, e) { return f3(a, c ? b : d, e); }
            put(pick3(true, 1, 2, 3, 4) + ',' + pick3(false, 1, 2, 3, 4));

            // 3. Arguments that are themselves calls, and calls whose result is the next argument.
            put(f2(f1(x), f2(y, f1(z))) + ',' + o.m(f1(u), o.n()));

            // 4. for-of loops (fused iterator steps) next to argument MOVEs.
            var arr = [10, 20, 30];
            var s4 = 0, s4b = '';
            for (var e of arr) { s4 += e; s4b += f2(e, s4); }
            for (var [k, w] of [[1, 'a'], [2, 'b']]) s4b += f2(k, w);
            var m = new Map([['p', 1], ['q', 2]]);
            for (var [mkey, mval] of m) s4b += f3(mkey, mval, '|');
            put(s4 + ',' + s4b);

            // 5. MOVEs followed by store items and by returns.
            function mk(a, b) { var t = a, r = b; var obj = {}; obj.a = t; obj.b = r; return obj; }
            function sw(a, b) { var t = a; a = b; b = t; return a; }
            var mo = mk('A', 'B');
            put(mo.a + mo.b + ',' + sw(1, 2) + ',' + sw('p', 'q'));

            // 6. Method calls on primitives and through call/apply, and a throwing callee.
            var str = 'abc';
            var s6 = str.charAt(x) + str.slice(x, z) + [u, v].join(y) + f2.call(null, x, y) + f2.apply(null, [u, v]);
            try { var nf = null; nf(x, y); } catch (err) { s6 += ',' + (err instanceof TypeError); }
            put(s6);
            out;
            """##
        try expectInterpreterScriptMatches(script, expected: ##"z11-26uv123KuvK;KK1919KK19;a0-d,b1-d,a2-d,b3-d,a4-d,b5-d,;7,8;1-2-3,KuK;60,10-1020-3030-601-a2-bp1|q2|;AB,2,q;bbcu2v1-2u-v,true;"##, moduleName: "move_fuse")
    }

    @Test("Array literal push runs match Node, AOT, and GC stress")
    func arrayLiteralPushRunsMatchNode() throws {
        // chamois_interp_fuse writes CH_XOP_KI_ARRAY_PUSH (and the KC, MV, IMM, and STR items) over
        // a load that ARRAY_PUSH appends, and L_array_push appends a run of items and ARRAY_PUSHes on
        // one array in ch_interp_array_run. These cases cover packed SmallValue and packed double
        // arrays, every element kind, heap doubles, -0 and NaN, holes, spreads, a conditional
        // element (a jump to the ARRAY_PUSH of an item), literals longer than the initial capacity,
        // and calls between elements that can move the array to old gen.
        let script = ##"""
            var out = '';
            function put(s) { out += s + ';'; }
            function show(a) { return a.length + ':' + JSON.stringify(a); }

            // 1. Literals of every element kind, in a loop (packed SmallValue and packed double arrays).
            function lits(i, s, o) {
              var a = [i & 1, 1, 2, 3];
              var b = [1.5, 2, -0, 3.25, 1e300];
              var c = ['x', s, true, null, undefined, false, o, i];
              var d = [i, i + 0.5, 1 << 29, -(1 << 28), 268435455, 268435456];
              var e = [1, , 3];
              var f = [i, ...[7, 8], 'z', 9];
              var g = [[1, 2], [s, [3]], {k: i}];
              var h = [i > 2 ? 'big' : 'small', i, i ? 1 : 2];
              return show(a) + '|' + show(b) + '|' + show(c) + '|' + show(d) + '|' + (1 in e) + e.length + '|' + show(f) + '|' + show(g) + '|' + show(h);
            }
            for (var i = 0; i < 4; i++) put(lits(i, 's' + i, {n: i}));

            // 2. -0 and NaN in a double array, then a SmallValue array with a heap double.
            var dz = [-0, 0, NaN, 1.5];
            put((1 / dz[0]) + ',' + (1 / dz[1]) + ',' + isNaN(dz[2]) + ',' + dz[3] + ',' + show([1, 2.5, 's', 3]));

            // 3. Literals longer than the initial capacity (64).
            var big = [0,1,2,3,4,5,6,7,8,9,10,11,12,13,14,15,16,17,18,19,20,21,22,23,24,25,26,27,28,29,30,31,32,33,34,35,36,37,38,39,40,41,42,43,44,45,46,47,48,49,50,51,52,53,54,55,56,57,58,59,60,61,62,63,64,65,66,67,68,69,'a','b'];
            var bigd = [0.5,1,2,3,4,5,6,7,8,9,10,11,12,13,14,15,16,17,18,19,20,21,22,23,24,25,26,27,28,29,30,31,32,33,34,35,36,37,38,39,40,41,42,43,44,45,46,47,48,49,50,51,52,53,54,55,56,57,58,59,60,61,62,63,64,65,66,67,68,69.5];
            put(big.length + ',' + big[63] + ',' + big[64] + ',' + big[71] + ',' + bigd.length + ',' + bigd[64] + ',' + bigd[69]);

            // 4. A call between elements: the array can move to old gen before the next pushes.
            function alloc(n) { var t = []; for (var j = 0; j < n; j++) t.push({j: j, s: 'v' + j}); return t.length; }
            var keep = [];
            for (var r = 0; r < 3; r++) {
              var x = {r: r};
              keep.push(['p', alloc(200), x, 'q' + r, {f: r}, [r], alloc(10), x]);
            }
            alloc(300);
            put(keep.map(function (a) { return a.length + a[0] + a[1] + a[2].r + a[3] + a[4].f + a[5][0] + a[6] + (a[7] === a[2]); }).join('/'));

            // 5. The ibex3 m-alloc-arr4 kernel, and pushes after a literal.
            var lastA = null, s5 = 0;
            for (var k = 0; k < 1000; k++) { var aa = [k & 1, 1, 2, 3]; if (aa !== lastA) s5 += aa[0] + aa[3] - 3; lastA = aa; }
            var u = 5, w2 = [u, u, 'm', u];
            w2.push(6);
            put(s5 + ',' + show(w2));
            out;
            """##
        try expectInterpreterScriptMatches(script, expected: ##"4:[0,1,2,3]|5:[1.5,2,0,3.25,1e+300]|8:["x","s0",true,null,null,false,{"n":0},0]|6:[0,0.5,536870912,-268435456,268435455,268435456]|false3|5:[0,7,8,"z",9]|3:[[1,2],["s0",[3]],{"k":0}]|3:["small",0,2];4:[1,1,2,3]|5:[1.5,2,0,3.25,1e+300]|8:["x","s1",true,null,null,false,{"n":1},1]|6:[1,1.5,536870912,-268435456,268435455,268435456]|false3|5:[1,7,8,"z",9]|3:[[1,2],["s1",[3]],{"k":1}]|3:["small",1,1];4:[0,1,2,3]|5:[1.5,2,0,3.25,1e+300]|8:["x","s2",true,null,null,false,{"n":2},2]|6:[2,2.5,536870912,-268435456,268435455,268435456]|false3|5:[2,7,8,"z",9]|3:[[1,2],["s2",[3]],{"k":2}]|3:["small",2,1];4:[1,1,2,3]|5:[1.5,2,0,3.25,1e+300]|8:["x","s3",true,null,null,false,{"n":3},3]|6:[3,3.5,536870912,-268435456,268435455,268435456]|false3|5:[3,7,8,"z",9]|3:[[1,2],["s3",[3]],{"k":3}]|3:["big",3,1];-Infinity,Infinity,true,1.5,4:[1,2.5,"s",3];72,63,64,b,70,64,69.5;8p2000q00010true/8p2001q11110true/8p2002q22210true;500,5:[5,5,"m",5,6];"##, moduleName: "array_items")
    }

    @Test("await in switch cases and optional chains matches Node in the interpreter, AOT, and GC stress")
    func awaitInSwitchAndOptionalChainsMatchNode() throws {
        // A React Native bundle (bare-expo) had both forms; the async lowering left the await in place.
        let script = #"""
            var out = [];
            function P(v) { return Promise.resolve(v); }
            var obj = { a: { b: 5 }, f() { return this.a.b; }, n: null };
            async function chain() {
              out.push((await P(obj))?.a?.b);
              out.push((await P(null))?.a.b);
              out.push((await P(obj)).n?.x.y);
              out.push(obj?.[await P("a")]?.b);
              out.push(obj.n?.[await P("a")]);
              out.push(obj?.f(await P(1)));
              out.push(obj.n?.f(await P(1)));
              out.push(obj.f?.(await P(2)));
              out.push(obj.g?.(await P(2)));
              out.push(typeof (await P(undefined))?.());
              return "chain";
            }
            async function sw(t) {
              var r = [];
              switch (t) {
                case 1: { r.push("one"); await P(0); r.push("one-b"); }
                case 2: r.push("two"); break;
                case await P(3): r.push("three"); await 0; break;
                default: r.push("def"); await 0;
                case 4: r.push("four");
              }
              for (var i = 0; i < 4; i++) {
                switch (i % 2) {
                  case 0: await 0; continue;
                  case 1: r.push("odd" + i); break;
                }
                r.push("after" + i);
              }
              lbl: switch (t) { case 1: await 0; break lbl; default: r.push("lbl-def"); }
              try { switch (t) { case 2: await P(0); throw new Error("x" + t); } } catch (e) { r.push(e.message); }
              return r.join(",");
            }
            async function adestr() { var [a, b = await P(5)] = [1]; var { c = await P(7), d } = { d: 2 }; switch (a) { case 1: var [e] = [await P(3)]; } return a + b + c + d + e; }
            var done = [];
            adestr().then(v => done.push("ad:" + v));
            chain().then(v => done.push(v));
            [1, 2, 3, 4, 5].forEach(t => sw(t).then(v => done.push(t + ":" + v)));
            "setup";
            """#
        let post = #"JSON.stringify(out) + "|" + done.join("|")"#
        let expected = #"[5,null,null,5,null,5,null,5,null,"undefined"]|ad:18|2:two,odd1,after1,odd3,after3,lbl-def,x2|4:four,odd1,after1,odd3,after3,lbl-def|1:one,one-b,two,odd1,after1,odd3,after3|3:three,odd1,after1,odd3,after3,lbl-def|5:def,four,odd1,after1,odd3,after3,lbl-def|chain"#

        let interpVm = JSVM()
        #expect(interpVm.readString(try interpVm.evaluate(script)) == "setup")
        _ = try interpVm.drainMicrotasks()
        #expect(interpVm.readString(try interpVm.evaluate(post)) == expected)

        let aotVm = JSVM()
        let (aotVal, aotLib) = try aotVm.evaluateAOT(script, moduleName: "await_switch_chain_ubsan", ubsan: true)
        #expect(aotVm.readString(aotVal) == "setup")
        _ = try aotVm.drainMicrotasks()
        #expect(aotVm.readString(try aotVm.evaluate(post)) == expected)
        withExtendedLifetime(aotLib) {}

        let stressVm = JSVM(nurseryBytes: 32_768, oldSemiSpaceBytes: 1_048_576)
        stressVm.heap.gcStress = true
        #expect(stressVm.readString(try stressVm.evaluate(script)) == "setup")
        _ = try stressVm.drainMicrotasks()
        #expect(stressVm.readString(try stressVm.evaluate(post)) == expected)
        #expect(stressVm.heap.minorGCs > 10)
    }

    @Test("Destructuring declarations share their temporaries and fit in the registers, matching Node")
    func destructuringDeclarationsShareTemporariesMatchNode() throws {
        // `n` pairs of array and object patterns. Each pattern used to keep 8 or more registers of
        // temporaries for the whole function, so 12 pairs (like 12 `useState` hooks in one
        // component) ran out of registers.
        func big(_ n: Int) -> String {
            let decls = (0..<n).map { i in
                "  var [a\(i), b\(i) = 100, , ...r\(i)] = [\(i), undefined, 0, \(i) + 1, \(i) + 2]; var { x: x\(i), y: [y\(i)], [\"z\" + \(i)]: z\(i), ...o\(i) } = obj(\(i));"
            }.joined(separator: "\n")
            let sums = (0..<n).map { i in
                "  sum += a\(i) + b\(i) + r\(i)[1] + x\(i) + y\(i) + z\(i) + o\(i).k.length;"
            }.joined(separator: "\n")
            let l = n - 1
            return #"""
                function big() {
                \#(decls)
                  var fs = [() => a\#(l) + b\#(l) + r\#(l).length + x\#(l) + y\#(l) + z\#(l) + Object.keys(o\#(l)).join("/")];
                  var sum = 0;
                \#(sums)
                  return sum + ":" + fs[0]();
                }
                """#
        }
        let objFn = #"function obj(i) { var o = { x: i, y: [i + 1], k: "k" + i }; o["z" + i] = i * 3; return o; }"#

        // Register pressure. Only the interpreter runs this script: Clang needs most of a minute for
        // these long functions, and the AOT code runs the same bytecode that `script` below checks.
        let wideDecls = (0..<30).map { i in
            "  var { x: p\(i), k: q\(i), [\"z\" + \(i)]: s\(i), y: { 0: t\(i) }, ...u\(i) } = obj(\(i)); var { x: v\(i), k: w\(i) = \"d\" } = obj(\(i) + 1);"
        }.joined(separator: "\n")
        let wideSums = (0..<30).map { i in
            "  sum += p\(i) + q\(i).length + s\(i) + t\(i) + Object.keys(u\(i)).length + v\(i) + w\(i).length;"
        }.joined(separator: "\n")
        let pressure = #"""
            var out = [];
            \#(objFn)
            \#(big(12))
            function wide() {
            \#(wideDecls)
              var sum = 0;
            \#(wideSums)
              return sum;
            }
            out.push(big(), wide());
            out.join("|");
            """#
        let interpVm = JSVM()
        #expect(interpVm.readString(try interpVm.evaluate(pressure)) == "1724:169k|2831")
        let stressVm = JSVM(nurseryBytes: 32_768, oldSemiSpaceBytes: 1_048_576)
        stressVm.heap.gcStress = true
        #expect(stressVm.readString(try stressVm.evaluate(pressure)) == "1724:169k|2831")
        #expect(stressVm.heap.minorGCs > 10)

        let script = #"""
            var out = [];
            function pair(i) { return [i, i * 2]; }
            \#(objFn)
            \#(big(3))
            out.push(big());
            function nested() {
              var [[p, [q = 5]], { r: [s, ...t] = [9, 8, 7] }] = [[1, []], {}];
              const [u, v] = pair(3), { x: w } = obj(4);
              let [m = (() => { var [n1, n2] = pair(10); return n1 + n2; })()] = [];
              return [p, q, s, t.join(""), u, v, w, m].join(",");
            }
            out.push(nested());
            function* gen() { var [a, b = yield "need-b"] = [1]; var [c] = [yield a + b]; return c; }
            var g = gen(); out.push(g.next().value, g.next(2).value, g.next(9).value);
            for (var [k, v] of [[1, 2], [3, 4]]) { var [kk, vv] = [v, k]; out.push(k + v + kk + vv); }
            try { throw [1, [2, 3]]; } catch ([e1, [e2, e3]]) { var [f1, f2] = [e3, e2]; out.push(e1 + f1 + f2); }
            function params([a, b], { c, d: [e] = [6] }) { var [x, y] = [b, a]; return a + b + c + e + x + y; }
            out.push(params([1, 2], { c: 3 }));
            var closed = 0;
            var iter = { [Symbol.iterator]() { var i = 0; return { next() { return { value: i++, done: false }; }, return() { closed++; return {}; } }; } };
            function closeTest() { var [i0, i1] = iter; var [j0] = iter; return i0 + i1 + j0; }
            out.push(closeTest(), closed);
            var undefIter = { [Symbol.iterator]() { return { next() { return { value: undefined, done: false }; }, return() { closed += 10; return {}; } }; } };
            function throwing() { try { var [a, b = (() => { throw new Error("def"); })()] = undefIter; } catch (e) { return e.message + closed; } }
            out.push(throwing());
            out.join("|");
            """#
        try expectInterpreterScriptMatches(script, expected: "336:115k|1,5,9,87,3,6,4,30|need-b|3|9|6|14|6|15|1|2|def12", moduleName: "destructuring_temps")
    }

    @Test("Functions nested deeper than the registers allow compile through arrow functions, matching Node")
    func deepNestingCompilesThroughArrowsMatchNode() throws {
        // 30 levels of JSX-like calls, or 50 levels of simpler calls, need more registers than one
        // window has. The compiler retries such a function with every 32nd nesting level moved into
        // an arrow function.
        var inner = "x"
        for i in 0..<30 {
            inner = "(0, R.jsxs)(\"L\(i)\", { n: \(i), t: this.tag, c: count++, f: () => this.tag + \(i), children: [(0, R.jsx)(\"T\", { children: x + \(i) }), ...[\(inner)]] })"
        }
        var inner2 = "p.v"
        for i in 0..<50 {
            inner2 = "h(\"M\(i)\", { k: this.props.k + \(i), children: [\(inner2), new Box(\(i)).v] })"
        }
        let script = #"""
            var out = [];
            function h(tag, props) { var kids = props.children; var extra = props.f ? props.f() : ""; return tag + (props.c === undefined ? "" : props.c) + extra + "(" + (Array.isArray(kids) ? kids.join(",") : String(kids)) + ")"; }
            var R = { jsx: h, jsxs: h };
            function Box(v) { this.v = v; }
            function digest(s) { var sum = 0; for (var i = 0; i < s.length; i++) sum = (sum * 31 + s.charCodeAt(i)) % 1000000007; return s.length + ":" + sum; }
            function Deep(x) {
              var count = 0;
              var r = \#(inner);
              return digest(r) + ":" + count;
            }
            out.push(Deep.call({ tag: "o" }, 5));
            class Comp {
              constructor(k) { this.props = { k: k }; }
              render(p) { return \#(inner2); }
            }
            out.push(digest(new Comp(3).render({ v: "leaf" })));
            out.join("|");
            """#
        try expectInterpreterScriptMatches(script, expected: "446:301648772:30|384:64027895", moduleName: "deep_nesting")

        // Nesting that would overflow even the compile thread's stack throws a compile error.
        for source in [String(repeating: "[", count: 1_000_000) + String(repeating: "]", count: 1_000_000),
                       String(repeating: "-", count: 1_000_000) + "1",
                       String(repeating: "{", count: 1_000_000) + String(repeating: "}", count: 1_000_000)] {
            do {
                _ = try JSCompiler.compile(source)
                Issue.record("A source nested 1,000,000 levels deep compiled")
            } catch {
                #expect("\(error)".contains("nested too deeply"))
            }
        }
    }

    @Test("A module with more than 65,536 functions, and function ids above 65,536, match Node")
    func moreThan65536FunctionsMatchNode() throws {
        // 280 functions that each create 250 arrow functions: 70,281 functions in one module.
        // NEW_CLOSURE finds each arrow from the closure base of the function that creates it.
        let makers = (0..<280).map { i in
            "function mk\(i)(k) { return [" + (0..<250).map { j in "() => k * \(j) + \(i)" }.joined(separator: ", ") + "]; }"
        }.joined(separator: "\n")
        let big = """
            \(makers)
            var mks = [\((0..<280).map { "mk\($0)" }.joined(separator: ", "))];
            var total = 0;
            for (var i = 0; i < 280; i += 7) { var fs = mks[i](i); total += fs[0]() + fs[249]() + fs[i % 250](); }
            String(total);
            """
        // Loaded after `big`, so its functions have VM-wide ids above 70,000.
        let small = """
            (function () {
              class Point { constructor(x) { this.x = x; } get double() { return () => this.x * 2; } }
              function* gen(n) { for (var i = 0; i < n; i++) yield (m) => m + i; }
              var fs = [1, 2, 3].map((x) => () => new Point(x).double());
              var gs = Array.from(gen(3), (g) => g(10));
              return fs.map((f) => f()).join(",") + "|" + gs.join(",");
            })();
            """
        let bigExpected = "2119880"
        let smallExpected = "2,4,6|10,11,12"

        let vm = JSVM()
        #expect(vm.readString(try vm.evaluate(big)) == bigExpected)
        #expect(vm.readString(try vm.evaluate(small)) == smallExpected)
        // AOT code computes the global id from fp->fnId. Clang would need too long for `big`.
        let (aotVal, aotLib) = try vm.evaluateAOT(small, moduleName: "function_ids_ubsan", ubsan: true)
        _ = aotLib
        #expect(vm.readString(aotVal) == smallExpected)

        let stressVm = JSVM(nurseryBytes: 32_768, oldSemiSpaceBytes: 1_048_576)
        stressVm.heap.gcStress = true
        #expect(stressVm.readString(try stressVm.evaluate(big)) == bigExpected)
        #expect(stressVm.readString(try stressVm.evaluate(small)) == smallExpected)
        #expect(stressVm.heap.minorGCs > 10)

        // Property names still have 16-bit operands: a compile error, not a crash.
        let setters = (0..<70).map { f in
            "function set\(f)(o) { " + (0..<1_000).map { "o.p\(f * 1_000 + $0) = 1;" }.joined(separator: " ") + " }"
        }.joined(separator: "\n")
        do {
            _ = try JSCompiler.compile(setters)
            Issue.record("A script with 70,000 property names compiled")
        } catch {
            #expect("\(error)".contains("different property names"))
        }
    }

    @Test("Bytecode files round-trip and run like source in the interpreter, AOT, and GC stress, matching Node")
    func bytecodeFileRoundTripMatchesNode() throws {
        let script = #"""
            var out = [];
            class Shape { constructor(n) { this.n = n; } area() { return 0; } get label() { return "shape " + this.n; } }
            class Sq extends Shape { constructor(s) { super("sq"); this.s = s; } area() { return this.s * this.s; } }
            var o = { m() { return "method"; }, ["k" + 1]: 2.5, [Symbol.iterator]: function* () { yield 1; yield 2; } };
            async function af(x) { await null; return x * 2; }
            out.push(new Sq(3).area(), new Sq(2).label, o.m.toString(), o.k1, [...o].join("+"), "café \u{1F600}".length, 1 / -0, 0.1 + 0.2, NaN !== NaN);
            af(21).then((v) => out.push(v));
            "setup";
            """#
        let expected = #"9|shape sq|m() { return "method"; }|2.5|1+2|7|-Infinity|0.30000000000000004|true|42"#
        let compiled = try JSCompiler.compile(script, moduleName: "bytecode_file")
        let file = compiled.serialized()
        #expect(file.starts(with: BytecodeModule.fileMagic))
        let module = try file.withUnsafeBytes { try BytecodeModule(serialized: $0) }

        #expect(module.contentHash == compiled.contentHash)
        #expect(module.entryFunctionId == compiled.entryFunctionId)
        #expect(module.strings == compiled.strings)
        #expect(module.atoms == compiled.atoms)
        #expect(module.functions.count == compiled.functions.count)
        for (a, b) in zip(module.functions, compiled.functions) {
            #expect(a.name == b.name && a.code == b.code && a.sourceText == b.sourceText)
            #expect(a.consts.map(\.bitPattern) == b.consts.map(\.bitPattern))
            #expect(a.numRegs == b.numRegs && a.numParams == b.numParams && a.formalLength == b.formalLength)
            #expect(a.numUpvalues == b.numUpvalues && a.numICs == b.numICs && a.closureBase == b.closureBase)
            #expect(a.generatorKind == b.generatorKind && a.isStrict == b.isStrict && a.isTopLevel == b.isTopLevel)
            #expect(a.isClassConstructor == b.isClassConstructor && a.isDerivedConstructor == b.isDerivedConstructor)
            #expect(a.isNonConstructor == b.isNonConstructor && a.hasNonSimpleParams == b.hasNonSimpleParams)
        }
        #expect(module.serialized() == file)

        func run(_ vm: JSVM, aot: Bool) throws -> String? {
            var lib: CompiledAOTLibrary?
            let result = try vm.withBoundary {
                let loaded = try vm.loadModule(module)
                if aot {
                    lib = try ClangAOTDriver.compileAndLoad(module, options: AOTEmitOptions(), ubsan: true)
                    try vm.registerAOTModule(lib!.modulePointer, for: loaded)
                }
                return try vm.run(loaded)
            }
            #expect(vm.readString(result) == "setup")
            _ = try vm.drainMicrotasks()
            defer { _ = lib }
            return vm.readString(try vm.evaluate(#"out.join("|")"#))
        }
        #expect(try run(JSVM(), aot: false) == expected)
        #expect(try run(JSVM(), aot: true) == expected)
        let stressVm = JSVM(nurseryBytes: 32_768, oldSemiSpaceBytes: 1_048_576)
        stressVm.heap.gcStress = true
        #expect(try run(stressVm, aot: false) == expected)
        #expect(stressVm.heap.minorGCs > 10)

        // Damaged files throw.
        var flipped = file
        flipped[flipped.count / 2] ^= 0x40
        for bad in [Array(file.prefix(file.count / 2)), flipped, Array("var x = 1;".utf8)] {
            #expect(throws: BytecodeFileError.self) {
                _ = try bad.withUnsafeBytes { try BytecodeModule(serialized: $0) }
            }
        }
    }

    @Test("Functions fused on their first run work from every entry path, in the interpreter, AOT, GC stress, and with fuel, matching Node")
    func firstRunFusionMatchesNode() throws {
        // The loader fuses a function's code when the function first runs. Each function here
        // first runs through a different entry: an accessor, `new`, `super`, call, apply, bind,
        // callbacks from built-ins, ToPrimitive, recursion, a loop at pc 0, for-of, a generator,
        // and hoisted `var`s that arguments fill.
        let script = #"""
            var out = [];
            var acc = { _v: 1, get v() { var a, b; a = this._v; b = a + 1; return b; }, set v(x) { var t; t = x * 10; this._v = t; } };
            acc.v = 4; out.push(acc.v);
            function P(x) { var s; s = x + 1; this.s = s; }
            class Q extends P { constructor(x) { super(x * 2); this.q = this.s + 1; } }
            out.push(new P(1).s, new Q(2).q);
            function add3(a, b, c) { var u, v; u = a + b; v = u + c; return v; }
            function mul3(a, b, c) { return a * b * c; }
            function sub2(a, b) { return a - b; }
            out.push(add3.call(null, 1, 2, 3), mul3.apply(null, [2, 3, 4]), sub2.bind(null, 10)(4));
            out.push([1, 2, 3].map(function (x) { return x * x; }).join(","));
            out.push([3, 1, 2].sort(function (a, b) { return a - b; }).join(""));
            out.push("a-b".replace(/-/, function (m) { return "+" + m + "+"; }));
            out.push(String({ toString() { return "ts"; } }), { valueOf() { return 41; } } + 1);
            function fib(n) { return n < 2 ? n : fib(n - 1) + fib(n - 2); }
            out.push(fib(15));
            function countdown(n) { while (n > 0) n--; return n; }
            out.push(countdown(5));
            function sumIt(it) { var s = 0; for (var v of it) s += v; return s; }
            var it = { [Symbol.iterator]() { var i = 0; return { next() { i++; return { done: i > 4, value: i }; } }; } };
            out.push(sumIt(it), sumIt([5, 6]));
            function* g(n) { for (var i = 0; i < n; i++) yield i * 3; }
            out.push([...g(4)].join(","));
            function hoist(a, b) { var c, d, e; c = a; d = b; return [a, b, c, d, e].join("/"); }
            out.push(hoist(1), hoist(1, 2, 3));
            function neverCalled() { return missing.value; }
            out.join("|");
            """#
        try expectInterpreterScriptMatches(
            script, expected: "41|2|6|6|24|6|1,4,9|123|a+-+b|ts|42|610|0|10|11|0,3,6,9|1//1//|1/2/1/2/",
            moduleName: "first_run_fusion")

        // A second module has other local ids for the `done` and `value` atoms of its for-of loops.
        let second = """
            (function () {
              var pairs = "";
              for (const [k, v] of Object.entries({ x: 1, y: 2 })) pairs += k + v;
              function total(it) { var s = 0; for (var v of it) s += v.value; return s; }
              return pairs + "|" + total([{ value: 4 }, { value: 6 }]) + "|" + sumIt([7, 8]);
            })();
            """
        let vm = JSVM()
        _ = try vm.evaluate(script)
        #expect(vm.readString(try vm.evaluate(second)) == "x1y2|10|15")
        let stressVm = JSVM(nurseryBytes: 32_768, oldSemiSpaceBytes: 1_048_576)
        stressVm.heap.gcStress = true
        _ = try stressVm.evaluate(script)
        #expect(stressVm.readString(try stressVm.evaluate(second)) == "x1y2|10|15")
    }

    @Test("A set of a ByVal cache keeps two keys, updates a key in place, and keeps the newest two of three")
    func byValCacheSetsKeepTwoKeys() {
        var cache = [ChByValEntry](repeating: ChByValEntry(), count: 4)
        func store(_ idx: UInt32, shape: UInt32, key: UInt64, slot: UInt32, epoch: UInt32 = 1) {
            var e = ChByValEntry(keyLo: key, keyHi: 0, keyHi2: 0, keyHi3: 0, shapeId: shape, aux: 0, slot: slot,
                                 kindEpoch: (epoch << 8) | CH_PIC_OWN_INLINE, keyLen: 1, pad: 0)
            cache.withUnsafeMutableBufferPointer { ch_byval_store($0.baseAddress!, idx, &e) }
        }
        func find(_ idx: UInt32, shape: UInt32, key: UInt64, epoch: UInt32 = 1) -> UInt32? {
            cache.withUnsafeBufferPointer { ch_byval_find($0.baseAddress!, idx, shape, key, 0, 0, 0, 1, epoch)?.pointee.slot }
        }
        // Keys whose indices are 2 and 3 share a set. Each fills an empty slot, so both stay.
        store(2, shape: 10, key: 0x61, slot: 1)
        store(3, shape: 11, key: 0x62, slot: 2)
        #expect(find(2, shape: 10, key: 0x61) == 1 && find(3, shape: 11, key: 0x62) == 2)
        // Storing a key again replaces its entry, wherever it is.
        store(3, shape: 10, key: 0x61, slot: 3)
        #expect(cache.filter { $0.shapeId == 10 }.count == 1)
        store(2, shape: 10, key: 0x61, slot: 4)
        #expect(find(2, shape: 10, key: 0x61) == 4 && find(3, shape: 11, key: 0x62) == 2)
        // A third key goes to its own slot, and the entry that was there replaces the other one.
        store(2, shape: 12, key: 0x63, slot: 5)
        #expect(find(2, shape: 12, key: 0x63) == 5 && find(2, shape: 10, key: 0x61) == 4)
        #expect(find(3, shape: 11, key: 0x62) == nil)
        store(3, shape: 11, key: 0x62, slot: 6)
        #expect(find(3, shape: 11, key: 0x62) == 6 && find(2, shape: 10, key: 0x61) == 4)
        #expect(find(2, shape: 12, key: 0x63) == nil)
        // Entries of an old epoch are free slots, and lookups with a new epoch do not see them.
        #expect(find(3, shape: 11, key: 0x62, epoch: 2) == nil)
        store(2, shape: 13, key: 0x64, slot: 7, epoch: 2)
        store(3, shape: 14, key: 0x65, slot: 8, epoch: 2)
        #expect(find(2, shape: 13, key: 0x64, epoch: 2) == 7 && find(3, shape: 14, key: 0x65, epoch: 2) == 8)
        #expect(cache[0].kindEpoch == 0 && cache[1].kindEpoch == 0)
    }

    @Test("Arrow functions in field initializers of derived classes keep the instance as `this`, matching Node")
    func derivedClassFieldArrowsCaptureThis() throws {
        // A derived constructor runs its field initializers after `super()`. An arrow function there
        // must use the new instance as `this`, also when it is called without a receiver.
        let script = #"""
            var out = [];
            class Base { constructor(p) { this.p = p; } }
            class D extends Base {
              static s = 1;
              _a = () => this._m();
              _b = e => { if (this._m()) { return this.p + e; } return 0; };
              constructor(p) { super(p); this.x = this._a(); }
              _m() { return 42; }
            }
            var d = new D(5);
            out.push(d.x, d._a(), d._b(1));
            var f = d._b; out.push(f(2));
            class E extends Base { _g = () => this._h(); _h() { return "h" + this.p; } }
            var g = new E(7)._g; out.push(g());
            class F extends Base {
              _refs = { 1: 9 };
              _k = keys => keys.map(key => key != null && this._refs[key]).join(",");
            }
            var k = new F(1)._k; out.push(k([1, null]));
            class G extends Base {
              #n = 3;
              get = () => this.#n + this.p;
              constructor() { var run = () => super(10); run(); }
            }
            var gg = new G().get; out.push(gg());
            class H extends Base { self = () => this; nested = () => () => this.p; }
            var h = new H(4); var s = h.self, n = h.nested; out.push(s() === h, n()());
            class I extends H { more = () => this.p * 2; }
            var i = new I(6); var m = i.more, s2 = i.self; out.push(m(), s2() === i);
            out.join("|");
            """#
        try expectInterpreterScriptMatches(
            script, expected: "42|42|6|7|h7|9,false|13|true|4|12|true", moduleName: "derived_field_arrows")
    }

    @Test("atob, btoa, escape, and unescape match Node")
    func base64AndEscapeFunctionsMatchNode() throws {
        let script = #"""
            var out = [];
            function t(f) { try { return f(); } catch (e) { return "err"; } }
            out.push(btoa(""), btoa("f"), btoa("fo"), btoa("foo"), btoa("foob"), btoa("\xff\xfe\x00"), btoa(12345), btoa(null));
            out.push(t(() => btoa("Ā")), t(() => btoa("€")));
            out.push(atob(""), atob("Zg=="), atob("Zm8="), atob("Zm9v"), atob(" Zm9v\nYg== "), atob("Zm9vYg"), atob("Zh"), escape(atob("//79")));
            out.push(t(() => atob("Z")), t(() => atob("Zm9v=")), t(() => atob("Zg===")), t(() => atob("Z=g=")), t(() => atob("Zm9v!")), t(() => atob("éAAA")), t(() => atob(undefined)));
            var all = ""; for (var i = 0; i < 256; i++) all += String.fromCharCode(i);
            out.push(atob(btoa(all)) === all, btoa(all).length);
            out.push(escape("a b+c/d@e*f_g-h.i"), escape("é€\u0000\n😀"), unescape("%41%u20AC%zz%u12%4"), unescape(escape("é€😀 x")) === "é€😀 x");
            out.push(typeof atob, atob.length, btoa.length, escape.length, unescape.length, atob.name);
            out.join("|");
            """#
        try expectInterpreterScriptMatches(
            script,
            expected: "|Zg==|Zm8=|Zm9v|Zm9vYg==|//4A|MTIzNDU=|bnVsbA==|err|err||f|fo|foo|foob|foob|f|%FF%FE%FD"
                + "|err|err|err|err|err|err|err|true|344|a%20b+c/d@e*f_g-h.i|%E9%u20AC%00%0A%uD83D%uDE00"
                + "|A€%zz%u12%4|true|function|1|1|1|1|atob",
            moduleName: "base64_escape")
    }

    @Test("Shapes that share property tables and the 2-way ByVal caches match Node, AOT, and GC stress")
    func sharedPropertyTablesAndByValCachesMatchNode() throws {
        let script = #"""
            var out = [];
            // One object that gets 300 accessor properties one by one, and a plain object with 300 data properties.
            var acc = {};
            for (var i = 0; i < 300; i++) {
              (function (k) { Object.defineProperty(acc, "g" + k, { enumerable: k % 3 !== 0, configurable: true, get: function () { return k * 2; } }); })(i);
            }
            var plain = {};
            for (var i = 0; i < 300; i++) plain["p" + i] = i;
            out.push(Object.keys(acc).length, Object.getOwnPropertyNames(acc).length, acc.g299, acc.g150, Object.keys(acc).slice(0, 4).join(","));
            out.push(Object.keys(plain).length, plain.p0 + plain.p299, Object.keys(plain).slice(-3).join(","));
            // Branches from the middle of a chain share a prefix with the first chain.
            function build(n, last) { var o = {}; for (var i = 0; i < n; i++) o["p" + i] = i; o[last] = -1; return o; }
            var b1 = build(10, "x"), b2 = build(10, "y"), b3 = build(5, "x"), b4 = build(10, "x");
            out.push(Object.keys(b1).join(""), Object.keys(b2).slice(-2).join(""), Object.keys(b3).join(""), b1.x + b2.y + b3.x, b3.p9, "p9" in b3);
            // Delete, re-add, attribute changes, freeze.
            var d = { a: 1, b: 2, c: 3, d: 4 };
            delete d.b; d.e = 5; d.b = 6;
            Object.defineProperty(d, "c", { enumerable: false });
            out.push(Object.keys(d).join(""), Object.getOwnPropertyNames(d).join(""), JSON.stringify(d), d.c);
            var f = Object.freeze({ x: 1, y: 2 });
            "use strict";
            try { f.x = 9; } catch (e) {}
            out.push(f.x, Object.isFrozen(f), Object.getOwnPropertyDescriptor(f, "y").writable);
            // Objects that reach the same properties in another order have other shapes.
            var o1 = { m: 1, n: 2 }, o2 = { n: 2, m: 1 };
            out.push(Object.keys(o1).join(""), Object.keys(o2).join(""));
            // Dynamic keyed reads, writes and defines across many keys and shapes (fills the ByVal caches).
            var objs = [];
            for (var s = 0; s < 8; s++) { var o = {}; for (var j = 0; j <= s; j++) o["k" + j] = j; objs.push(o); }
            var sum = 0;
            for (var r = 0; r < 3; r++) {
              for (var k = 0; k < 2000; k++) {
                var key = "key" + (k % 1500);
                var o = objs[k & 7];
                if (r === 0) o[key] = k; else sum += o[key] | 0;
                var t = {};
                Object.defineProperty(t, key, { value: k, writable: true, enumerable: true, configurable: true });
                sum += t[key] & 1;
              }
            }
            out.push(sum, Object.keys(objs[3]).length, objs[5].key1499);
            out.join("|");
            """#
        try expectInterpreterScriptMatches(
            script,
            expected: "200|300|598|300|g1,g2,g4,g5|300|299|p297,p298,p299|p0p1p2p3p4p5p6p7p8p9x|p9y|p0p1p2p3p4x|-3||false"
                + "|adeb|acdeb|{\"a\":1,\"d\":4,\"e\":5,\"b\":6}|3|1|true|false|mn|nm|4001000|254|",
            moduleName: "shared_property_tables")
    }

    @Test("A chain of adds shares one property table, so shape memory grows linearly")
    func shapeChainsShareOnePropertyTable() {
        let table = ShapeTable()
        var chain: [UInt32] = [table.rootShapeId]
        for atom in 1...3000 {
            let next = table.transitionAdd(from: chain.last!, atomId: UInt32(atom), inlineCap: ShapeTable.allInline)
            #expect(Int(next.slot) == atom - 1)
            chain.append(next.nextShape)
        }
        // Before, every shape had its own slot map: 3000 shapes with 1500 entries on average.
        #expect(table.storedEntryCount == 3000)
        #expect(table.lookupSlot(shapeId: chain[3000], atomId: 2999) == 2998)
        #expect(table.lookupSlot(shapeId: chain[1000], atomId: 1000) == 999)
        #expect(table.lookupSlot(shapeId: chain[1000], atomId: 1001) == nil)
        #expect(table.lookupSlot(shapeId: chain[4], atomId: 5) == nil)

        // An add from the middle of the chain copies the prefix once.
        let branch = table.transitionAdd(from: chain[1000], atomId: 9999, inlineCap: ShapeTable.allInline)
        #expect(branch.slot == 1000)
        #expect(table.storedEntryCount == 3000 + 1001)
        #expect(table.lookupSlot(shapeId: branch.nextShape, atomId: 9999) == 1000)
        #expect(table.lookupSlot(shapeId: branch.nextShape, atomId: 1001) == nil)
        #expect(table.lookupSlot(shapeId: chain[3000], atomId: 9999) == nil)
        let keys = table.orderedEntries(of: branch.nextShape)
        #expect(keys.count == 1001 && keys.first?.atomId == 1 && keys.last?.atomId == 9999)

        // The same edge again gives the same shape and stores nothing.
        #expect(table.transitionAdd(from: chain[1000], atomId: 9999, inlineCap: ShapeTable.allInline) == branch)
        #expect(table.storedEntryCount == 3000 + 1001)

        // Delete and attribute changes keep the other slots and the insertion order.
        let deleted = table.transitionDelete(from: chain[5], atomId: 2)
        #expect(table.lookupSlot(shapeId: deleted, atomId: 2) == nil)
        #expect(table.lookupSlot(shapeId: deleted, atomId: 5) == 4)
        #expect(table.orderedEntries(of: deleted).map(\.atomId) == [1, 3, 4, 5])
        #expect(table.hasDefaultAttrsOnly(deleted))
        let readOnly = table.transitionSetAttrs(from: chain[5], atomId: 3, attrs: [.enumerable, .configurable])
        #expect(!table.hasDefaultAttrsOnly(readOnly))
        #expect(table.attrs(of: readOnly, atomId: 3) == [.enumerable, .configurable])
        #expect(table.attrs(of: readOnly, atomId: 4) == .defaultData)
        #expect(table.lookupSlot(shapeId: readOnly, atomId: 3) == 2)
        #expect(table.orderedEntries(of: readOnly).map(\.atomId) == [1, 2, 3, 4, 5])
        let hidden = table.transitionSetAttrs(from: chain[5], atomId: 4, attrs: [.writable, .configurable])
        #expect(table.orderedEntries(of: hidden, enumerableOnly: true).map(\.atomId) == [1, 2, 3, 5])
    }

    @Test("A loaded module keeps no copy of the function code, and its functions still run")
    func loadedModuleDropsBytecodeArrays() throws {
        let vm = JSVM()
        let bc = try JSCompiler.compile(
            "function add(a, b) { return a + b + 0.5; } var s = 'x'; String(add(1, 2)) + s + add.name + add.length;",
            moduleName: "drop_code")
        #expect(bc.functions.contains { !$0.code.isEmpty })
        let loaded = try vm.loadModule(bc)
        let loadedBc = try #require(loaded.bytecode)
        #expect(loadedBc.functions.count == bc.functions.count)
        #expect(loadedBc.functions.allSatisfy { $0.code.isEmpty && $0.consts.isEmpty })
        #expect(loadedBc.contentHash == bc.contentHash)
        #expect(loadedBc.functions.map(\.name) == bc.functions.map(\.name))
        #expect(vm.readString(try vm.run(loaded)) == "3.5xadd2")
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
        let errors = ChamoisLock<[String]>(initialState: [])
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
        let parallelResults = ChamoisLock<[Double]>(initialState: Array(repeating: -1, count: 4))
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
        let bgOk = ChamoisLock<Bool>(initialState: false)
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
                // Per ES2025 yield* on async iterators, inner Promise values are NOT unwrapped before yielding.
                if (r1.value !== 3 || !(r2.value instanceof Promise) || (await r2.value) !== 5 || !(r3.value instanceof Promise) || (await r3.value) !== 10 || r4.value !== 102 || r4.done !== true) {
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

    @Test("RegExp full built-in conformance (backward lookbehind, deep parens, UTF-16 surrogates, modifiers, /v emoji string properties) passes interpreter, AOT UBSan, and gcStress")
    func testRegExpFullConformance() throws {
        let script = """
            // 1. Variable-length backward lookbehind (captures, backrefs, nested lookaround, no backtracking)
            const lb1 = "ababc".match(/(?<=\\1(\\w+))c/);
            if (!lb1 || lb1[0] !== "c" || lb1[1] !== "ab") throw "lb-backref";
            const lb2 = /(?<=a(.\\2)b(\\1)).{4}/.exec("aabcacbc");
            if (!lb2 || lb2[0] !== "cacb" || lb2[1] !== "a" || lb2[2] !== "") throw "lb-mutual";
            if ("abcdbc".match(/(?<=([abc]+)).\\1/) !== null) throw "lb-no-backtrack";
            const lb3 = "faaao".match(/^faaao?(?<=^f[oa]+(?=o))/);
            if (!lb3 || lb3[0] !== "faaa") throw "lb-nested";
            const lb4 = "abcdef".match(/(?<=(?<a>\\w)+)f/u);
            if (!lb4 || lb4.groups.a !== "a") throw "lb-named";

            // 2. Deeply nested capturing and non-capturing parens (200 levels)
            const re200 = new RegExp("(".repeat(200) + "hello" + ")".repeat(200));
            const m200 = re200.exec("hello");
            if (!m200 || m200.length !== 201 || m200[200] !== "hello") throw "deep-cap";
            const re200nc = new RegExp("(?:".repeat(200) + "hello" + ")".repeat(200));
            const m200nc = re200nc.exec("hello");
            if (!m200nc || m200nc.length !== 1 || m200nc[0] !== "hello") throw "deep-nc";

            // 3. Non-unicode UTF-16 surrogate matching and Symbol.replace unicode coercion
            const rSur = /\\udf06/;
            Object.defineProperty(rSur, "unicode", { value: true });
            if (rSur[Symbol.match]("\\ud834\\udf06") === null) throw "sur-match";
            const rRep = /^|\\udf06/g;
            Object.defineProperty(rRep, "unicode", { writable: true, value: false });
            if (rRep[Symbol.replace]("\\ud834\\udf06", "XXX") !== "XXX\\ud834XXX") throw "sur-rep-0";
            rRep.unicode = true;
            if (rRep[Symbol.replace]("\\ud834\\udf06", "XXX") !== "XXX\\ud834\\udf06") throw "sur-rep-1";

            // 4. ES2025 RegExp modifiers (dotAll UTF-16, multiline $, ignoreCase \\P{Lu} & \\b/\\B)
            if (/(?s:^.$)/.test("\\u{10300}")) throw "mod-dotall-astral";
            if (!/(?s:^.$)/.test("\\n")) throw "mod-dotall-nl";
            if (/^a\\n(?m:^b$)\\nc$/.test("a\\nb\\nc\\n")) throw "mod-multiline-trail";
            if (!/(?i:\\P{Lu})/u.test("A")) throw "mod-icase-P";
            if (/(?-i:\\b)/ui.test("\\u017f")) throw "mod-icase-b";
            if (/(?-i:Z\\B\\u017f)/ui.test("Z\\u017f")) throw "mod-icase-B";

            // 5. Unicode 17.0 /v properties of strings (Basic_Emoji, RGI_Emoji*)
            if (!/^\\p{Basic_Emoji}+$/v.test("\\u00A9\\uFE0F\\u231A")) throw "emoji-basic";
            if (!/^\\p{RGI_Emoji_Flag_Sequence}+$/v.test("\\u{1F1E8}\\u{1F1F6}")) throw "emoji-flag";
            if (!/^\\p{RGI_Emoji_Tag_Sequence}+$/v.test("\\u{1F3F4}\\u{E0067}\\u{E0062}\\u{E0065}\\u{E006E}\\u{E0067}\\u{E007F}")) throw "emoji-tag";
            if (!/^\\p{RGI_Emoji}+$/v.test("\\u{1F468}\\u{1F3FB}\\u200D\\u{1F430}\\u200D\\u{1F468}\\u{1F3FC}\\u0023\\uFE0F\\u20E3")) throw "emoji-rgi17";

            100;
        """

        let vm = JSVM()
        #expect(try vm.evaluate(script).asNumber == 100.0)

        let aotVm = JSVM()
        let aot = try aotVm.evaluateAOT(script, ubsan: true)
        #expect(aot.result.asNumber == 100.0)

        let stressVm = JSVM()
        stressVm.heap.gcStress = true
        #expect(try stressVm.evaluate(script).asNumber == 100.0)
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
            // Each iteration has its own i, so the last closure sees 99 (as in Node).
            if (closureLoop(100) !== 50 || lastClosure() !== 1) throw "closure-flush:" + lastClosure();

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

        // 2. Full AOT (-O3) with small nursery to exercise mid-loop GC + gcEpoch invalidation
        let aotVm = JSVM(nurseryBytes: 32_768, oldSemiSpaceBytes: 2_097_152)
        let (aotRes, aotLib) = try aotVm.evaluateAOT(script, ubsan: false)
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

    @Test("Zero-copy mmap .chbc v2 loading, lazy per-function ICs/code/atoms/strings, pinned external strings, and lazy verification pass interpreter, AOT UBSan, and GC stress")
    func zeroCopyMmapChbcV2AndLazyICs() throws {
        // Build a Metro-style 300-module bundle (`__d(function(o) { ... }, id)`) where only 10
        // modules execute during startup. Includes short strings, long >64B strings
        // (CH_CELL_STRING_EXT), typeof comparisons, lone surrogates, property ICs, closures, and
        // Function.prototype.toString on both executed and never-executed functions.
        let longPayload = String(repeating: "chamois_zero_copy_mmap_segment_", count: 4) // 124 bytes > 64
        var parts: [String] = []
        parts.reserveCapacity(310)
        parts.append("var __mods = []; function __d(fn, id) { __mods[id] = fn; }")
        for i in 0..<300 {
            parts.append(
                """
                __d(function fn_\(i)(o) {
                    var s = "short_\(i)";
                    var big = "\(longPayload)\(i)";
                    var t = typeof s === "string" ? 1 : 0;
                    o.a_\(i) = (o.base || 0) + \(i);
                    o.b_\(i) = o.a_\(i) + t;
                    o.c_\(i) = o.b_\(i) + big.length;
                    return o.c_\(i);
                }, \(i));
                """
            )
        }
        parts.append(
            """
            var hotObj = { hotMethod() { return 1; } };
            var coldObj = { coldMethod() { return 2; } };
            function runStartup() {
                var acc = hotObj.hotMethod();
                var o = { base: 7 };
                for (var k = 0; k < 10; k++) {
                    acc += __mods[k](o);
                }
                var lone = "\\uD800x";
                return acc + "|" + (hotObj.hotMethod.toString().indexOf("hotMethod") >= 0) + "|" + (coldObj.coldMethod.toString().indexOf("coldMethod") >= 0) + "|" + lone.length + "|" + ("\(longPayload)0".length);
            }
            var startupOut = runStartup();
            var retainedLong = "\(longPayload)retained";
            startupOut;
            """
        )
        let script = parts.joined(separator: "\n")
        let compiled = try JSCompiler.compile(script, moduleName: "lazy_bundle.js")
        let chbcBytes = compiled.serialized()
        #expect(BytecodeModule.serializedVersion(chbcBytes.withUnsafeBytes { $0 }) == 2)
        var eagerICCount = 0
        for fn in compiled.functions { eagerICCount += Int(fn.numICs) }
        let eagerICBytes = eagerICCount * MemoryLayout<ChPic4>.stride

        // Write .chbc v2 to a temporary file and map it with mmap(PROT_READ, MAP_PRIVATE).
        let tmpPath = NSTemporaryDirectory() + "chamois_v2_test_\(UUID().uuidString).chbc"
        try Data(chbcBytes).write(to: URL(fileURLWithPath: tmpPath))
        defer { try? FileManager.default.removeItem(atPath: tmpPath) }

        // 1. Interpreter via mmap(2) file load: assert zero upfront preparation/ICs/code/strings/atoms.
        let vm = JSVM()
        let loaded = try vm.loadBytecodeFile(path: tmpPath, sourceURL: "lazy_bundle.chbc")
        #expect(loaded.isMappedZeroCopy)
        #expect(loaded.functionCount == compiled.functions.count)
        #expect(loaded.preparedFunctionCount == 0)
        #expect(loaded.allocatedICBytes == 0)
        #expect(loaded.allocatedCodeBytes == 0)
        #expect(loaded.materializedStringCount == 0)
        #expect(loaded.internedAtomCount == 0)

        let res = try vm.run(loaded)
        let refVm = JSVM()
        let expected = refVm.readString(try refVm.evaluate(script))
        #expect(vm.readString(res) == expected)
        #expect(expected?.contains("|true|true|2|125") == true)

        // Only top-level + __d + hotMethod + runStartup + fn_0..fn_9 (14 of 305 functions) should be prepared!
        #expect(loaded.preparedFunctionCount == 14)
        #expect(loaded.allocatedICBytes < eagerICBytes / 3)
        #expect(loaded.materializedStringCount < loaded.stringCount / 10)
        #expect(loaded.internedAtomCount < loaded.atomCount / 10)

        // Verify the >64B mapped string is stored as a pinned CH_CELL_STRING_EXT (not HOST_ARENA)
        // and survives major GC intact.
        let retainedVal = vm.getGlobal("retainedLong")
        #expect(vm.readString(retainedVal) == "\(longPayload)retained")
        if let ptr = retainedVal.asPtr {
            let hdr = vm.heap.rawPtr(ptr).load(as: ChCellHeader.self)
            #expect(UInt32(hdr.kind) == CH_CELL_STRING_EXT)
            #expect((hdr.flags & UInt8(CH_FLAG_HOST_ARENA)) == 0)
            #expect((hdr.flags & UInt8(CH_FLAG_OLD_GEN)) != 0)
        } else {
            Issue.record("Expected retainedLong to be a string cell")
        }
        try vm.collectMajorGC()
        #expect(vm.readString(vm.getGlobal("retainedLong")) == "\(longPayload)retained")

        // Uncalled closures in mapped .chbc v2 modules must NOT materialize dense ChFuncMeta entries.
        let uncalledClosure = try vm.evaluate("__mods[200];")
        if let clPtr = uncalledClosure.asPtr {
            let uncalledFnId = vm.heap.rawPtr(clPtr).load(as: ChCellHeader.self).extra
            #expect((uncalledFnId & CH_UNMAT_FN_BIT) != 0)
            let mappedIdx = Int(uncalledFnId & ~CH_UNMAT_FN_BIT)
            #expect(vm.statePtr.pointee.mappedFuncSlots[mappedIdx] == 0)
            // Dense funcMetaPtr only holds built-in + actually-executed functions (far below 300+).
            #expect(vm.statePtr.pointee.numFuncs < 80)
        } else {
            Issue.record("Expected __mods[200] to be a closure")
        }

        // Calling a previously cold function lazily prepares it in Cold tier (direct mmap code,
        // zero IC/code slab allocation); calls 1..3 stay Cold and the 4th call promotes it to Warm.
        let warmBeforeCold = loaded.warmFunctionCount
        let icBeforeCold = loaded.allocatedICBytes
        let codeBeforeCold = loaded.allocatedCodeBytes
        for step in 1...3 {
            let coldRes = try vm.evaluate("__mods[250]({ base: \(step + 2) });")
            #expect(coldRes.asNumber == Double(step + 2 + 250 + 1 + (longPayload.count + 3)))
            #expect(loaded.preparedFunctionCount == 15)
            #expect(loaded.warmFunctionCount == warmBeforeCold)
            #expect(loaded.allocatedICBytes == icBeforeCold)
            #expect(loaded.allocatedCodeBytes == codeBeforeCold)
        }

        // Calling the same cold function a 4th time promotes it to Warm tier.
        let warmRes = try vm.evaluate("__mods[250]({ base: 5 });")
        #expect(warmRes.asNumber == Double(5 + 250 + 1 + (longPayload.count + 3)))
        #expect(loaded.preparedFunctionCount == 15)
        #expect(loaded.warmFunctionCount == warmBeforeCold + 1)

        // A 1-shot mapped function with a loop OSR-promotes to Warm tier on its backward jump.
        let osrScript = """
            function sumLoop(n) {
                var acc = { total: 0 };
                for (var i = 1; i <= n; i++) {
                    acc.total += i;
                }
                return acc.total;
            }
            sumLoop(200);
            """
        let osrBc = try JSCompiler.compile(osrScript, moduleName: "osr_loop.js")
        let osrBytes = osrBc.serialized()
        let osrVm = JSVM()
        let osrLoaded = try osrBytes.withUnsafeBytes { try osrVm.loadSerializedModule($0) }
        #expect(try osrVm.run(osrLoaded).asNumber == 20100.0)
        // Top-level stays Cold (straight-line); sumLoop OSR-promotes to Warm on its loop back-edge.
        #expect(osrLoaded.preparedFunctionCount == 2)
        #expect(osrLoaded.warmFunctionCount == 1)

        // 2. GC stress mode on mmap'd .chbc v2 file.
        let stressVm = JSVM(nurseryBytes: 32_768, oldSemiSpaceBytes: 2_097_152)
        stressVm.heap.gcStress = true
        let stressLoaded = try stressVm.loadBytecodeFile(path: tmpPath)
        #expect(stressVm.readString(try stressVm.run(stressLoaded)) == expected)
        #expect(stressVm.heap.minorGCs > 10)
        try stressVm.collectMajorGC()
        #expect(stressVm.readString(stressVm.getGlobal("retainedLong")) == "\(longPayload)retained")

        // 3. C11 AOT with UBSan on a smaller mapped .chbc v2 module.
        let smallScript = """
            function addMul(a, b) {
                var tag = "\(longPayload)";
                return a * b + tag.length;
            }
            addMul(6, 7);
            """
        let smallBc = try JSCompiler.compile(smallScript, moduleName: "aot_mapped.js")
        let smallBytes = smallBc.serialized()
        let aotVm = JSVM()
        let aotLoaded = try smallBytes.withUnsafeBytes { try aotVm.loadSerializedModule($0) }
        #expect(aotLoaded.isMappedZeroCopy)
        let aotLib = try ClangAOTDriver.compileAndLoad(smallBc, options: AOTEmitOptions(), ubsan: true)
        try aotVm.registerAOTModule(aotLib.modulePointer, for: aotLoaded)
        #expect(try aotVm.run(aotLoaded).asNumber == Double(42 + longPayload.count))
        withExtendedLifetime(aotLib) {}

        // 4. Pinned buffer ownership: release callback fires exactly once for aligned, unaligned, and invalid buffers.
        do {
            var releaseCount = 0
            let alignedBuf = UnsafeMutableRawPointer.allocate(byteCount: smallBytes.count, alignment: 16)
            smallBytes.withUnsafeBytes { _ = memcpy(alignedBuf, $0.baseAddress!, $0.count) }
            do {
                let img = try MappedBytecodeImage(
                    pinnedBase: UnsafePointer(alignedBuf.assumingMemoryBound(to: UInt8.self)),
                    count: smallBytes.count,
                    verifyChecksum: true,
                    release: {
                        releaseCount += 1
                        alignedBuf.deallocate()
                    }
                )
                #expect(releaseCount == 0)
                let pvm = JSVM()
                let pl = try pvm.loadMappedModule(img)
                #expect(try pvm.run(pl).asNumber == Double(42 + longPayload.count))
            }
            #expect(releaseCount == 1)

            // Unaligned (+1 byte offset): copies into aligned storage and calls release immediately.
            var unalignedReleases = 0
            let rawPad = UnsafeMutableRawPointer.allocate(byteCount: smallBytes.count + 1, alignment: 16)
            let unalignedPtr = rawPad.advanced(by: 1)
            smallBytes.withUnsafeBytes { _ = memcpy(unalignedPtr, $0.baseAddress!, $0.count) }
            let unalignedImg = try MappedBytecodeImage(
                pinnedBase: UnsafePointer(unalignedPtr.assumingMemoryBound(to: UInt8.self)),
                count: smallBytes.count,
                verifyChecksum: true,
                release: {
                    unalignedReleases += 1
                    rawPad.deallocate()
                }
            )
            #expect(unalignedReleases == 1)
            let uvm = JSVM()
            #expect(try uvm.run(try uvm.loadMappedModule(unalignedImg)).asNumber == Double(42 + longPayload.count))

            // Invalid/damaged buffer: release still fires exactly once on error.
            var errorReleases = 0
            let badBuf = UnsafeMutableRawPointer.allocate(byteCount: 16, alignment: 16)
            memset(badBuf, 0x55, 16)
            #expect(throws: BytecodeFileError.self) {
                _ = try MappedBytecodeImage(
                    pinnedBase: UnsafePointer(badBuf.assumingMemoryBound(to: UInt8.self)),
                    count: 16,
                    verifyChecksum: true,
                    release: {
                        errorReleases += 1
                        badBuf.deallocate()
                    }
                )
            }
            #expect(errorReleases == 1)
        }

        // 5. skipBytecodeChecksum / verifyChecksum: false still lazily catches a bad opcode on first run.
        do {
            var badOp = smallBytes
            // Header offset 56 holds codeSectionOffset (u64 LE).
            let codeSecOff = badOp.withUnsafeBytes {
                Int(UInt64(littleEndian: $0.load(fromByteOffset: 56, as: UInt64.self)))
            }
            // Corrupt opcode byte of the entry function's first instruction to an invalid opcode 0xFE.
            let funcTableOff = MappedBytecodeImage.headerSize
            let entryId = Int(smallBc.entryFunctionId)
            let entryCodeWordOff = badOp.withUnsafeBytes {
                Int(UInt32(littleEndian: $0.load(fromByteOffset: funcTableOff + entryId * MappedBytecodeImage.funcDescSize, as: UInt32.self)))
            }
            badOp[codeSecOff + entryCodeWordOff * 4] = 0xFE
            // With verifyChecksum: true it fails immediately on checksumMismatch.
            #expect(throws: BytecodeFileError.checksumMismatch) {
                _ = try badOp.withUnsafeBytes { try MappedBytecodeImage(copying: $0, verifyChecksum: true) }
            }
            // With verifyChecksum: false it loads in O(1), then lazily throws SyntaxError on first execution!
            let uncheckedImg = try badOp.withUnsafeBytes { try MappedBytecodeImage(copying: $0, verifyChecksum: false) }
            let badVm = JSVM()
            let badLoaded = try badVm.loadMappedModule(uncheckedImg)
            do {
                _ = try badVm.run(badLoaded)
                Issue.record("Expected lazy verification to throw SyntaxError on invalid opcode")
            } catch VMError.jsException(let msg) {
                #expect(msg.contains("SyntaxError"))
            }
        }
    }

    @Test func startupCachesSymbolFastPathsAndRegExpFastPath() throws {
        let script = """
            const symA = Symbol('a');
            const symB = Symbol('b');
            const symMissing = Symbol('missing');
            function exercise() {
                // 1. Shared global / megaGet / megaSet caches across plain & overflow objects
                let sum = 0;
                const proto = { pVal: 10 };
                for (let i = 0; i < 6; i++) {
                    const o = Object.create(proto);
                    o.k0 = i; o.k1 = i + 1; o.k2 = i + 2; o.k3 = i + 3;
                    o.k4 = i + 4; o.k5 = i + 5; // overflow slots
                    o.k5 = o.k5 + 1;
                    o[symA] = i * 2;
                    o[symB] = i * 3;
                    o[symA] = o[symA] + 1;
                    const miss = o[symMissing] === undefined ? 1 : 0;
                    sum += o.k0 + o.k5 + o.pVal + o[symA] + o[symB] + miss;
                }
                // ByVal overflow update + null-proto absent cache
                const dict = Object.create(null);
                const keys = ['a0', 'a1', 'a2', 'a3', 'a4', 'a5'];
                for (let i = 0; i < keys.length; i++) dict[keys[i]] = i;
                for (let i = 0; i < keys.length; i++) dict[keys[i]] = dict[keys[i]] + 10;
                const absentNull = dict['nope'] === undefined && dict['nope'] === undefined;
                const plain = {};
                const absentPlain = plain['nope'] === undefined && plain['nope'] === undefined;

                // 2. Boolean / startsWith / endsWith / includes C fast paths + edge cases
                const bools = [
                    Boolean(), Boolean(0), Boolean(-0), Boolean(NaN), Boolean(''), Boolean(null), Boolean(undefined),
                    Boolean(1), Boolean(-1), Boolean('x'), Boolean({}), Boolean(0n), Boolean(1n)
                ].map(b => b ? '1' : '0').join('');
                const strChecks = [
                    'hello world'.startsWith('hello'),
                    'hello world'.startsWith('world', 6),
                    'hello world'.startsWith('hello', NaN),
                    'hello world'.startsWith('hello', -5),
                    'hello world'.startsWith('', 999),
                    'hello world'.startsWith('x', 999),
                    'hello world'.endsWith('world'),
                    'hello world'.endsWith('hello', 5),
                    'hello world'.endsWith('hello', NaN),
                    'hello world'.endsWith('', 0),
                    'hello world'.includes('lo wo'),
                    'hello world'.includes('lo wo', 3),
                    'hello world'.includes('lo wo', 4),
                    'hello world'.includes('z'),
                    'hello world'.includes('', 999)
                ].map(b => b ? '1' : '0').join('');
                let reErr = 0;
                try { 'abc'.startsWith(/a/); } catch (e) { if (e instanceof TypeError) reErr += 1; }
                try { 'abc'.endsWith(/c/); } catch (e) { if (e instanceof TypeError) reErr += 2; }
                try { 'abc'.includes(/b/); } catch (e) { if (e instanceof TypeError) reErr += 4; }

                // 3. Fast RegExp construction, lazy ICU compile, subclassing, syntax error, compile()
                const r1 = /foo(\\d+)/gi;
                const r2 = new RegExp('bar([a-z]+)', 'ig');
                const unused1 = /never_executed_1_[a-z]+/m;
                const unused2 = new RegExp('^unused_[0-9]+$', 'i');
                let synErr = false;
                try { new RegExp('[unterminated', 'g'); } catch (e) { synErr = e instanceof SyntaxError; }
                class SubRE extends RegExp {}
                const sub = new SubRE('hi(\\\\d+)', 'i');
                const m1 = r1.exec('xxFOO42yy');
                const m2 = r2.exec('BARbaz');
                const mSub = sub.exec('HI9');
                r2.compile('qux(\\\\d+)', 'g');
                const m3 = r2.exec('qux77');

                return [
                    sum, dict.a5, absentNull, absentPlain,
                    bools, strChecks, reErr,
                    r1.flags, unused1.source, unused2.flags, synErr,
                    sub instanceof SubRE, sub instanceof RegExp,
                    m1[1], m2[1], mSub[1], m3[1]
                ].join('|');
            }
            exercise();
            """
        let expected = "213|15|true|true|0000000111101|111110110111001|7|gi|never_executed_1_[a-z]+|i|true|true|true|42|baz|9|77"

        // 1. Interpreter + mapped .chbc v2 Cold tier execution
        let bc = try JSCompiler.compile(script, moduleName: "pass2.js")
        let bytes = bc.serialized()
        let vm = JSVM()
        let loaded = try bytes.withUnsafeBytes { try vm.loadSerializedModule($0) }
        #expect(vm.readString(try vm.run(loaded)) == expected)
        // Verify cached RegExp flag strings survive major GC intact
        try vm.collectMajorGC()
        #expect(vm.readString(try vm.evaluate("new RegExp('abc', 'ig').flags + ':' + /xyz/gi.test('XYZ')")) == "gi:true")

        // 2. Full AOT + Clang UBSan parity
        let aotVm = JSVM()
        let aot = try aotVm.evaluateAOT(script, ubsan: true)
        #expect(aotVm.readString(aot.result) == expected)

        // 3. GC stress mode (minor GC on every allocation) + major GC
        let stressVm = JSVM(nurseryBytes: 32_768, oldSemiSpaceBytes: 2_097_152)
        stressVm.heap.gcStress = true
        let stressLoaded = try bytes.withUnsafeBytes { try stressVm.loadSerializedModule($0) }
        #expect(stressVm.readString(try stressVm.run(stressLoaded)) == expected)
        try stressVm.collectMajorGC()
        #expect(stressVm.readString(try stressVm.evaluate("new RegExp('abc', 'ig').flags")) == "gi")
    }

    @Test("Inline JS accessors, own/proto-accessor PICs, dense ChFuncMeta, cold call/construct, and descriptor/rest fast paths pass interpreter, AOT UBSan, and GC stress")
    func pass3InlineAccessorsDenseFuncMetaAndColdPaths() throws {
        // Build a mapped module with 400 unused closures plus exercised Cold/Warm accessors,
        // apply/call/bind, new/Reflect.construct, array iteration, descriptors, and object rest.
        var unused = ""
        for i in 0..<400 {
            unused += "function __unused\(i)(a) { return a + \(i); }\n"
        }
        let script = """
            \(unused)
            function exercise() {
                // 1. Babel/Metro ES module own-property getters + setters (inline ChAccessorCell)
                var exports = {};
                var counter = 10;
                Object.defineProperty(exports, '__esModule', { value: true });
                Object.defineProperty(exports, 'val', {
                    enumerable: true,
                    configurable: true,
                    get: function () { return counter; },
                    set: function (v) { counter = v * 2; }
                });
                Object.defineProperty(exports, 'fn', {
                    enumerable: true,
                    get: function () { return function (k) { return this.tag + ':' + (counter + k); }; }
                });
                exports.tag = 'E';
                // Read via own-accessor PIC and megaGetCache, write via own-accessor setter PIC,
                // and invoke via CALL_METHOD on an own getter returning a function.
                var accSum = 0;
                for (var i = 0; i < 6; i++) {
                    accSum += exports.val;
                    exports.val = i + 1;
                }
                var methodRes = exports.fn(3) + '/' + exports.fn(5);

                // Prototype JS accessor via class getter/setter
                class Box {
                    constructor(n) { this._n = n; }
                    get doubled() { return this._n * 2; }
                    set doubled(v) { this._n = v / 2; }
                }
                var b1 = new Box(4);
                var b2 = new Box(7);
                b1.doubled = 20;
                var protoAcc = b1.doubled + b2.doubled;

                // 2. Cold & unmaterialized targets via apply, call, bind, forEach, map, new, Reflect.construct
                function coldAdd(a, b) { return this.base + a + b; }
                function coldCtor(x) { this.x = x + 1; }
                class ColdBase { constructor(v) { this.v = v; } }
                class ColdSub extends ColdBase { constructor(v) { super(v * 3); } }
                var ctx = { base: 100 };
                var c1 = coldAdd.call(ctx, 1, 2);
                var c2 = coldAdd.apply(ctx, [3, 4]);
                var bound = coldAdd.bind(ctx, 5);
                var c3 = bound(6);
                var c4 = coldAdd.call(ctx, 7, 8); // 4th call promotes Cold -> Warm
                var mapped = [1, 2, 3, 4, 5].map(function (v) { return v * 10; });
                var iterSum = 0;
                mapped.forEach(function (v) { iterSum += v; });
                var inst1 = new coldCtor(10);
                var inst2 = new coldCtor(20);
                var sub1 = new ColdSub(5);
                var rc = Reflect.construct(coldCtor, [30]);

                // 3. Object.getOwnPropertyDescriptor fast path (data, accessor, absent, String wrapper)
                var dData = Object.getOwnPropertyDescriptor(exports, '__esModule');
                var dAcc = Object.getOwnPropertyDescriptor(exports, 'val');
                var dMiss = Object.getOwnPropertyDescriptor(exports, 'missingKey');
                var dStr = Object.getOwnPropertyDescriptor(new String('hi'), '0');
                var descSummary = [
                    dData.value, dData.writable, dData.enumerable, dData.configurable,
                    typeof dAcc.get, typeof dAcc.set, dAcc.enumerable, dAcc.configurable,
                    dMiss === undefined,
                    dStr.value, dStr.writable
                ].join(',');

                // 4. Object rest destructuring fast path + fallback (indices, getters, symbols)
                var props = { a: 1, b: 2, c: 3, d: 4, e: 5, f: 6 };
                var { a, c, ...rest } = props;
                var restKeys = Object.keys(rest).join('');
                var restSum = rest.b + rest.d + rest.e + rest.f;
                var sym = Symbol('s');
                var complex = { 2: 'two', 0: 'zero', x: 9, [sym]: 42 };
                var { x, ...complexRest } = complex;
                var complexStr = Object.keys(complexRest).join('') + ':' + complexRest[sym];

                return [
                    accSum, methodRes, protoAcc,
                    c1, c2, c3, c4, iterSum,
                    inst1.x, inst2.x, sub1.v, rc.x,
                    descSummary,
                    a + c, restKeys, restSum, complexStr
                ].join('|');
            }
            exercise();
            """
        let expected = "40|E:15/E:17|34|103|107|111|115|150|11|21|15|31|true,false,false,false,function,function,true,true,true,h,false|4|bdef|17|02:42"

        // 1. Mapped .chbc v2 execution: verify dense ChFuncMeta stays compact and inline ChAccessorCell
        // stores JS getter/setter SmallValues directly without allocating Swift closures.
        let bc = try JSCompiler.compile(script, moduleName: "pass3.js")
        let bytes = bc.serialized()
        let vm = JSVM()
        let loaded = try bytes.withUnsafeBytes { try vm.loadSerializedModule($0) }
        #expect(vm.readString(try vm.run(loaded)) == expected)
        #expect(vm.statePtr.pointee.numFuncs < 120)
        // Verify inline ChAccessorCell JS callables survive major GC intact
        try vm.collectMajorGC()
        #expect(vm.readString(try vm.evaluate("exercise()")) == expected)

        // 2. Full AOT + Clang UBSan parity (compile the exercised function without 400 unused fns)
        let smallScript = String(script.dropFirst(unused.count))
        let aotVm = JSVM()
        let aot = try aotVm.evaluateAOT(smallScript, ubsan: true)
        #expect(aotVm.readString(aot.result) == expected)

        // 3. GC stress mode (minor GC on every allocation) + major GC
        let stressVm = JSVM(nurseryBytes: 32_768, oldSemiSpaceBytes: 2_097_152)
        stressVm.heap.gcStress = true
        let stressLoaded = try bytes.withUnsafeBytes { try stressVm.loadSerializedModule($0) }
        #expect(stressVm.readString(try stressVm.run(stressLoaded)) == expected)
        try stressVm.collectMajorGC()
        #expect(stressVm.readString(try stressVm.evaluate("exercise()")) == expected)
    }

    @Test("picPrototypeHolders preserves picEpoch across old-gen exports mutations while invalidating prototype mutations, and megaGetCache serves native-fn/overflow methods")
    func pass4PicPrototypeHoldersAndNativeFnMegaCache() throws {
        // 1. Verify old-gen non-prototype objects (e.g. promoted Metro `exports`) do NOT bump picEpoch
        //    on accessor define, non-writable define, or delete, while actual prototypes DO.
        let vm = JSVM()
        _ = try vm.evaluate("""
            globalThis.expObj = {};
            globalThis.baseProto = { a: 1, b: 2 };
            globalThis.child = Object.create(baseProto);
            function readA(o) { return o.a; }
            function writeX(o, v) { 'use strict'; o.x = v; }
            """)
        // Promote expObj and baseProto to old gen so both have CH_FLAG_OLD_GEN set.
        try vm.collectMinorGC()
        // Populate prototype PICs referencing baseProto.
        #expect(try vm.evaluate("readA(child) + readA(child)").asNumber == 2)
        _ = try vm.evaluate("writeX(child, 10); writeX(Object.create(baseProto), 20);")
        let epochBeforeExports = vm.statePtr.pointee.picEpoch
        _ = try vm.evaluate("""
            Object.defineProperty(expObj, '__esModule', { value: true });
            Object.defineProperty(expObj, 'Foo', { enumerable: true, configurable: true, get: function () { return 42; } });
            expObj.tmp = 1;
            delete expObj.tmp;
            """)
        // Defining non-writable/accessor/deleting on old-gen non-prototype `expObj` must NOT wipe PICs!
        #expect(vm.statePtr.pointee.picEpoch == epochBeforeExports)
        #expect(try vm.evaluate("expObj.Foo").asNumber == 42)

        // Mutating an actual prototype referenced by PICs (`baseProto`) MUST invalidate PICs and take effect!
        _ = try vm.evaluate("""
            Object.defineProperty(baseProto, 'a', { configurable: true, get: function () { return 99; } });
            """)
        #expect(vm.statePtr.pointee.picEpoch != epochBeforeExports)
        #expect(try vm.evaluate("readA(child)").asNumber == 99)

        let epochBeforeReadOnly = vm.statePtr.pointee.picEpoch
        _ = try vm.evaluate("""
            var c2 = Object.create(baseProto);
            writeX(c2, 1);
            Object.defineProperty(baseProto, 'x', { value: 7, writable: false, configurable: true });
            """)
        #expect(vm.statePtr.pointee.picEpoch != epochBeforeReadOnly)
        #expect(vm.readString(try vm.evaluate("""
            var c3 = Object.create(baseProto);
            (function () { try { writeX(c3, 5); return 'ok'; } catch (e) { return e.name; } })();
            """)) == "TypeError")

        let epochBeforeDelete = vm.statePtr.pointee.picEpoch
        _ = try vm.evaluate("function readB(o) { return o.b; } readB(child); readB(child); delete baseProto.b;")
        #expect(vm.statePtr.pointee.picEpoch != epochBeforeDelete)
        #expect(try vm.evaluate("readB(child)").isUndefined)

        // 2. Cold mapped .chbc v2 reads of CH_CELL_NATIVE_FN static methods (Object.defineProperty,
        //    Object.keys, Array.isArray) and overflow prototype methods (Array/String/Function) match AOT UBSan & GC stress.
        let coldScript = """
            function runCold() {
                var e = {};
                Object.defineProperty(e, 'k', { value: 7, enumerable: true });
                var ks = Object.keys(e).join(',');
                var arr = [1, 2];
                arr.push(3);
                var s = 'hello world'.replace('world', 'chamois');
                var fn = function (a, b) { return a + b; };
                return [ks, e.k, Array.isArray(arr), arr.join('-'), s, fn.apply(null, [4, 5]), fn.call(null, 6, 7)].join('|');
            }
            runCold();
            """
        let expected = "k|7|true|1-2-3|hello chamois|9|13"
        let bc = try JSCompiler.compile(coldScript, moduleName: "pass4.js")
        let bytes = bc.serialized()
        let mvm = JSVM()
        let loaded = try bytes.withUnsafeBytes { try mvm.loadSerializedModule($0) }
        #expect(mvm.readString(try mvm.run(loaded)) == expected)
        let aotVm = JSVM()
        let aot = try aotVm.evaluateAOT(coldScript, ubsan: true)
        #expect(aotVm.readString(aot.result) == expected)
        let stressVm = JSVM(nurseryBytes: 32_768, oldSemiSpaceBytes: 2_097_152)
        stressVm.heap.gcStress = true
        let stressLoaded = try bytes.withUnsafeBytes { try stressVm.loadSerializedModule($0) }
        #expect(stressVm.readString(try stressVm.run(stressLoaded)) == expected)
    }

    @Test("Pass 5: pristine RegExp fast paths, ASCII replace, fast defineProperty/Object ops, and Cold array runs pass interpreter, AOT UBSan, major GC, and GC stress")
    func pass5RegExpDescriptorsObjectOpsAndColdArrayRuns() throws {
        // 1. Core parity test across interpreter (.chbc v2 Cold + Warm), AOT UBSan, and GC stress
        let script = """
            function runSuite() {
                var out = [];

                // Pristine RegExp: flags, test, match, replace (ASCII non-$, $, functional, /gy, /u)
                var reG = /foo/gi;
                out.push(reG.flags);
                out.push(String(reG.test("xxFOOyy")) + ":" + reG.lastIndex);
                out.push(String(reG.test("xxFOOyy")) + ":" + reG.lastIndex);
                out.push(("aFooBfooc".match(/foo/gi) || []).join(","));
                out.push("aFooBfooc".replace(/foo/gi, "X"));
                out.push("noMatchHere".replace(/zzz/g, "X"));
                out.push("ab12cd34".replace(/([a-z]+)(\\d+)/g, "$2-$1-$$"));
                out.push("ab12cd34".replace(/([a-z]+)(\\d+)/g, function (m, a, b, pos) {
                    return a.toUpperCase() + ":" + b + "@" + pos;
                }));
                var reGY = /a/gy;
                out.push("aabaa".replace(reGY, "X") + ":" + reGY.lastIndex);
                var reY = /b/y;
                reY.lastIndex = 1;
                out.push("aba".replace(reY, "Z") + ":" + reY.lastIndex);
                // Unicode empty-match surrogate advancement
                out.push(("\u{1F600}a".match(/(?:)/gu) || []).length);

                // ASCII plain String.prototype.replace (1-byte memchr, multi-byte memmem, empty, miss, $)
                out.push("hello world".replace("o", "0"));
                out.push("hello world".replace("world", "chamois"));
                out.push("hello".replace("", "!"));
                out.push("hello".replace("zzz", "x"));
                out.push("hello".replace("ell", "[$&|$$]"));

                // Object.defineProperty brand-new plain-object accessors (inline + overflow > 4) + descShapeCache + getOwnPropertyDescriptor + hasOwnProperty
                var exp = {};
                var accSum = 0;
                for (var i = 0; i < 8; i++) {
                    (function (n) {
                        Object.defineProperty(exp, "k" + n, { enumerable: true, configurable: true, get: function () { return n * 10; } });
                    })(i);
                }
                for (var i = 0; i < 8; i++) accSum += exp["k" + i];
                var d0 = Object.getOwnPropertyDescriptor(exp, "k5");
                var dMiss = Object.getOwnPropertyDescriptor(exp, "nope");
                out.push(accSum + ":" + (typeof d0.get) + ":" + d0.enumerable + ":" + (dMiss === undefined));
                out.push(String(exp.hasOwnProperty("k7")) + ":" + String(exp.hasOwnProperty("nope")));

                // Object.assign / Object.keys / Object.entries / Object.values (plain, symbols, indices, mutating getter)
                var sym = Symbol("s");
                var src = { a: 1, b: 2 };
                src[sym] = 99;
                var assigned = Object.assign({}, null, undefined, src);
                out.push(assigned.a + "," + assigned.b + "," + assigned[sym]);
                out.push(Object.keys({ b: 1, a: 2, 10: 3, 2: 4 }).join(","));
                out.push(Object.entries({ x: 7, y: 8 }).map(function (p) { return p[0] + "=" + p[1]; }).join(","));
                out.push(Object.values({ x: 7, y: 8 }).join(","));

                // Getter changing enumerability of a subsequent property during Object.assign / Object.values
                var mut = {};
                Object.defineProperty(mut, "a", {
                    enumerable: true, configurable: true,
                    get: function () {
                        Object.defineProperty(mut, "b", { enumerable: true, configurable: true, value: 55 });
                        return 11;
                    }
                });
                Object.defineProperty(mut, "b", { enumerable: false, configurable: true, value: 22 });
                out.push(Object.values(mut).join(","));

                // Cold-tier unfused array literal runs (ints, floats, strings, bools, null, > initial cap)
                var coldInts = [0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15];
                var coldMix = [1, 2.5, "hi", true, false, null, undefined, 42];
                out.push(coldInts.length + ":" + coldInts[15] + ":" + coldMix.length + ":" + coldMix[2] + ":" + coldMix[7]);

                // Object.assign single-arg and null/undefined source C fast path
                var single = { z: 3 };
                out.push(String(Object.assign(single) === single) + ":" + String(Object.assign(single, undefined) === single));

                return out.join("|");
            }
            runSuite();
            """

        let expected = [
            "gi",
            "true:5",
            "false:0",
            "Foo,foo",
            "aXBXc",
            "noMatchHere",
            "12-ab-$34-cd-$",
            "AB:12@0CD:34@4",
            "XXbaa:0",
            "aZa:2",
            "3",
            "hell0 world",
            "hello chamois",
            "!hello",
            "hello",
            "h[ell|$]o",
            "280:function:true:true",
            "true:false",
            "1,2,99",
            "2,10,b,a",
            "x=7,y=8",
            "7,8",
            "11,55",
            "16:15:8:hi:42",
            "true:true",
        ].joined(separator: "|")

        // 1. Mapped .chbc v2 (Cold tier first run) + major GC + second run (Warm tier + oldGenRegExpCache invalidation)
        let bc = try JSCompiler.compile(script, moduleName: "pass5.js")
        let bytes = bc.serialized()
        let mvm = JSVM()
        let loaded = try bytes.withUnsafeBytes { try mvm.loadSerializedModule($0) }
        #expect(mvm.readString(try mvm.run(loaded)) == expected)
        try mvm.collectMajorGC()
        #expect(mvm.readString(try mvm.evaluate("runSuite()")) == expected)

        // 2. Full C11 AOT + Clang UBSan
        let aotVm = JSVM()
        let aot = try aotVm.evaluateAOT(script, ubsan: true)
        #expect(aotVm.readString(aot.result) == expected)

        // 3. Aggressive GC stress on mapped .chbc v2
        let stressVm = JSVM(nurseryBytes: 32_768, oldSemiSpaceBytes: 2_097_152)
        stressVm.heap.gcStress = true
        let stressLoaded = try bytes.withUnsafeBytes { try stressVm.loadSerializedModule($0) }
        #expect(stressVm.readString(try stressVm.run(stressLoaded)) == expected)

        // 4. Pristine RegExp deopt checks: overriding RegExp.prototype.exec or RegExp.prototype.global or lastIndex.valueOf
        let deoptVm = JSVM()
        let deoptRes = try deoptVm.evaluate("""
            var log = [];
            var r1 = /a/g;
            r1.lastIndex = { valueOf: function () { log.push("li"); return 0; } };
            r1.test("a");
            var origExec = RegExp.prototype.exec;
            RegExp.prototype.exec = function (s) { log.push("exec"); return origExec.call(this, s); };
            /b/.test("b");
            "bb".replace(/b/g, "x");
            RegExp.prototype.exec = origExec;
            Object.defineProperty(RegExp.prototype, "global", {
                configurable: true,
                get: function () { log.push("g"); return false; }
            });
            var fl = /c/g.flags;
            log.join(",") + "|" + fl;
            """)
        #expect(deoptVm.readString(deoptRes) == "li,exec,exec,exec,exec,g|")
    }

    @Test("RegExp literals use intrinsic %RegExp% when global or local RegExp is shadowed")
    func regExpLiteralIgnoresShadowedRegExp() throws {
        let script = """
            var RegExp = { notACtor: true };
            function check() {
                var r1 = /abc(\\d+)/gi;
                var m = r1.exec("xxABC42yy");
                var local = (function () {
                    var RegExp = 123;
                    return /foo/i.test("FOO");
                })();
                return (r1 instanceof Object) + ":" + (m ? m[1] : "null") + ":" + r1.flags + ":" + local + ":" + RegExp.notACtor;
            }
            check();
            """
        let expected = "true:42:gi:true:true"

        let ivm = JSVM()
        #expect(ivm.readString(try ivm.evaluate(script)) == expected)

        let avm = JSVM()
        let aot = try avm.evaluateAOT(script, ubsan: true)
        #expect(avm.readString(aot.result) == expected)

        let svm = JSVM(nurseryBytes: 32_768, oldSemiSpaceBytes: 2_097_152)
        svm.heap.gcStress = true
        #expect(svm.readString(try svm.evaluate(script)) == expected)
    }

    @Test("Native C RegExp engine: tiers, captures, UTF-8 replace, split, and gcStress")
    func nativeCRegExpEngineSemanticsAndGCStress() throws {
        let script = """
            function run() {
                var out = [];
                // Tier 0 literal + icase literal across > 32 bytes (NEON scan path)
                var longStr = "0123456789abcdefghijklmnopqrstuvwxyz_TARGET_tail";
                var mLit = /_target_/i.exec(longStr);
                out.push(mLit[0] + "@" + mLit.index + ":" + (mLit.input === longStr) + ":" + (mLit.groups === undefined) + ":" + Array.isArray(mLit));

                // Tier 0 class+ and never-match
                out.push(/[0-9]+/.exec("abc98765xyz")[0]);
                out.push(/a^b/.test("ab"));

                // Tier 1 DFA + Tier 2 captures, optional captures, backrefs, lookahead, capture reset
                var mCap = /([a-z]+)(?:_(\\d+))?_\\1(?=!)/.exec("xx foo_42_foo! yy");
                out.push(mCap[0] + "|" + mCap[1] + "|" + mCap[2] + "@" + mCap.index);
                var mReset = /(?:(a)|(b))+/.exec("ab");
                out.push(mReset[0] + "|" + mReset[1] + "|" + mReset[2]);
                var mEmpty = /(a*)*/.exec("aa");
                out.push(mEmpty[0] + "|" + mEmpty[1]);

                // Global & sticky lastIndex + zero-length advances
                var rg = /\\d*/g;
                var hits = [];
                for (var k = 0; k < 5; k++) {
                    var r = rg.exec("a1b");
                    if (!r) break;
                    hits.push(r[0] + "@" + r.index);
                    if (r[0].length === 0) rg.lastIndex++;
                }
                out.push(hits.join(","));

                // Replace with GetSubstitution ($$, $&, $`, $', $1, $2) on ASCII and BMP UTF-8
                out.push("a1b2".replace(/([a-z])(\\d)/g, "$2:$1[$&]$$"));
                var utf = "alpha \\u2014 **bold** \\u2030 *em* \\xa4 end";
                out.push(utf.replace(/\\*\\*([^*]+)\\*\\*/g, "<strong>$1</strong>").replace(/\\*([^*]+)\\*/g, "<em>$1</em>"));
                out.push("x--y".replace(/--/, "($`|$')"));

                // Split with captures and empty matches
                out.push("a1b22c".split(/(\\d+)/).join("/"));
                out.push("ab".split(/(?:)/).join(","));

                // Global match
                out.push("foo1 bar22 baz333".match(/[a-z]+\\d+/g).join(","));

                return out.join(" ; ");
            }
            run();
            """
        let expected = "_TARGET_@36:true:true:true ; 98765 ; false ; foo_42_foo|foo|42@3 ; ab|undefined|b ; aa|aa ; @0,1@1,@2,@3 ; 1:a[a1]$2:b[b2]$ ; alpha \u{2014} <strong>bold</strong> \u{2030} <em>em</em> \u{00a4} end ; x(x|y)y ; a/1/b/22/c ; a,b ; foo1,bar22,baz333"

        let ivm = JSVM()
        #expect(ivm.readString(try ivm.evaluate(script)) == expected)

        let avm = JSVM()
        let aot = try avm.evaluateAOT(script, ubsan: true)
        #expect(avm.readString(aot.result) == expected)

        let svm = JSVM(nurseryBytes: 32_768, oldSemiSpaceBytes: 2_097_152)
        svm.heap.gcStress = true
        #expect(svm.readString(try svm.evaluate(script)) == expected)

        // Lazy native C RegExp compilation: construction must not eagerly allocate a native regex;
        // first match lazily compiles and backfills the oldGenRegExpCache fast path.
        let compiled = try JSRegExpCompiler.compile(pattern: "^[a-z]+[0-9]+$", flags: "i")
        #expect(!compiled.isNativeRegexChecked)
        #expect(compiled.peekNativeRegex == nil)
        #expect(compiled.resolvedNativeRegex() != nil)
        #expect(compiled.isNativeRegexChecked)
        #expect(compiled.peekNativeRegex != nil)

        let lazyVm = JSVM()
        let lazyScript = """
            var unusedRe = /never_matched_[0-9]+/g;
            var hotRe = /^(foo|bar)_[0-9]+$/;
            var hits = 0;
            for (var i = 0; i < 4; i++) {
                if (hotRe.test(i % 2 === 0 ? "foo_123" : "bar_456")) hits++;
            }
            hits + ":" + unusedRe.flags;
            """
        #expect(lazyVm.readString(try lazyVm.evaluate(lazyScript)) == "4:g")
        try lazyVm.collectMajorGC()
        #expect(lazyVm.readString(try lazyVm.evaluate("hotRe.test('foo_99') + ':' + hotRe.test('baz_99')")) == "true:false")
    }

    @Test("Multi-hop prototype PICs, prototype overflow slots, absent chains, and shadowing invalidation")
    func multiHopPrototypePICsAndInvalidation() throws {
        let script = """
            function Base() {}
            for (var i = 0; i < 20; i++) {
                Base.prototype["m" + i] = (function (k) { return function () { return this.v + k; }; })(i);
            }
            Base.prototype.deep = function () { return this.v * 2; };

            function Mid() {}
            Mid.prototype = Object.create(Base.prototype);
            Mid.prototype.constructor = Mid;

            function SubA(v) { this.v = v; }
            SubA.prototype = Object.create(Mid.prototype);
            SubA.prototype.tag = function () { return "A:" + this.v; };

            function SubB(v) { this.a = 1; this.v = v; }
            SubB.prototype = Object.create(Mid.prototype);
            SubB.prototype.tag = function () { return "B:" + this.v; };

            // Force prototypes into old gen by triggering nursery churn
            for (var g = 0; g < 6000; g++) { var tmp = { a: g, b: g + 1, c: g + 2 }; }

            function callPoly(list) {
                var s = 0;
                for (var r = 0; r < 5; r++) {
                    for (var i = 0; i < list.length; i++) {
                        var o = list[i];
                        s += o.deep();     // 2-hop inline (CH_PIC_PROTO_DEEP_INLINE)
                        s += o.m18();      // 2-hop overflow (CH_PIC_PROTO_OVERFLOW)
                        s += o.m0();       // 2-hop inline
                        if (o.missingProp !== undefined) s += o.missingProp; // 3-hop absent
                    }
                }
                return s;
            }

            var items = [new SubA(10), new SubB(20)];
            var before = callPoly(items);

            // Now shadow `deep`, `m18`, and `missingProp` on Mid.prototype (must invalidate PICs!)
            Mid.prototype.deep = function () { return this.v * 3; };
            Mid.prototype.m18 = function () { return this.v + 100; };
            Mid.prototype.missingProp = 7;
            var afterShadow = callPoly(items);

            // Delete shadows and verify fallback back to Base.prototype + undefined
            delete Mid.prototype.deep;
            delete Mid.prototype.m18;
            delete Mid.prototype.missingProp;
            var afterDelete = callPoly(items);

            before + "|" + afterShadow + "|" + afterDelete;
            """
        // before: per iter: SubA(10): 20+28+10=58, SubB(20): 40+38+20=98 -> 156 * 5 = 780
        // afterShadow: SubA(10): 30+110+10+7=157, SubB(20): 60+120+20+7=207 -> 364 * 5 = 1820
        // afterDelete: 780
        let expected = "780|1820|780"

        let ivm = JSVM()
        #expect(ivm.readString(try ivm.evaluate(script)) == expected)

        let avm = JSVM()
        let aot = try avm.evaluateAOT(script, ubsan: true)
        #expect(avm.readString(aot.result) == expected)

        let svm = JSVM(nurseryBytes: 32_768, oldSemiSpaceBytes: 2_097_152)
        svm.heap.gcStress = true
        #expect(svm.readString(try svm.evaluate(script)) == expected)
    }

    @Test("AOT shared C fast-path helpers (construct, call/apply/bound, loose eq, instanceof, method PICs, arguments, append)")
    func aotSharedCFastPathHelpersAndUBSan() throws {
        let script = """
            function Base(x) {
                this.x = x;
            }
            Base.prototype.doubleX = function () { return this.x * 2; };

            function Sub(x, y) {
                Base.call(this, x);
                this.y = y;
            }
            Sub.prototype = Object.create(Base.prototype);
            Sub.prototype.constructor = Sub;
            Sub.prototype.sum = function (z) { return this.x + this.y + z; };

            function CustomReturn(v) {
                this.ignored = v;
                if (v > 0) return { custom: v * 10 };
                return 42; // primitive return must be ignored by `new`
            }

            function ManyArgs(a) {
                var s = a;
                for (var i = 0; i < arguments.length; i++) {
                    s += arguments[i];
                }
                return { total: s, len: arguments.length };
            }

            function run() {
                var out = [];

                // 1. new Ctor() fast path + instanceof + multi-hop method PICs + extra args
                var s1 = new Sub(3, 4);
                var b1 = new Base(5);
                var cObj = new CustomReturn(7);
                var cPrim = new CustomReturn(-2);
                var ma = new ManyArgs(1, 2, 3, 4, 5, 6);
                out.push([
                    s1.sum(5),
                    s1.doubleX(),
                    b1.doubleX(),
                    s1 instanceof Sub,
                    s1 instanceof Base,
                    b1 instanceof Sub,
                    ({} instanceof Base),
                    cObj.custom,
                    cPrim.ignored,
                    ma.total,
                    ma.len
                ].join(","));

                // 2. Loose equality (== / !=) across null/undefined/booleans/strings/objects
                var obj = {};
                out.push([
                    null == undefined,
                    undefined == null,
                    null == 0,
                    undefined == false,
                    "abc" == "abc",
                    "abc" == "def",
                    true == 1,
                    false == 0,
                    obj == obj,
                    obj != {},
                    "42" == 42,
                    NaN == NaN
                ].join(","));

                // 3. Array/String prototype method PICs + arr.push fast path + array append + str[i]
                var arr = [];
                for (var i = 0; i < 16; i++) {
                    if ((i & 1) === 0) arr.push(i);
                    else arr[arr.length] = i;
                }
                var mapped = arr.map(function (v) { return v + 1; });
                var filtered = mapped.filter(function (v) { return (v & 1) === 0; });
                var reduced = filtered.reduce(function (acc, v) { return acc + v; }, 0);
                var str = "ChamoisAOT";
                var codes = 0;
                var chars = "";
                for (var i = 0; i < str.length; i++) {
                    codes += str.charCodeAt(i);
                    chars += str[i];
                }
                out.push(arr.length + ":" + reduced + ":" + codes + ":" + chars);

                // 4. Function.prototype.call, apply, and bound functions
                function add3(a, b, c) { return this.base + a + b + c; }
                var ctx = { base: 100 };
                var bound = add3.bind(ctx, 10);
                out.push([
                    add3.call(ctx, 1, 2, 3),
                    add3.apply(ctx, [4, 5, 6]),
                    bound(20, 30)
                ].join(","));

                // 5. Megamorphic property reads & writes + JS getter
                var shapes = [];
                for (var i = 0; i < 8; i++) {
                    var o = {};
                    o["p" + i] = i;
                    o.val = i * 3;
                    shapes.push(o);
                }
                var getterObj = {
                    _v: 50,
                    get val() { return this._v + 5; }
                };
                shapes.push(getterObj);
                var mSum = 0;
                for (var r = 0; r < 3; r++) {
                    for (var i = 0; i < shapes.length; i++) {
                        mSum += shapes[i].val;
                    }
                }
                for (var i = 0; i < 8; i++) {
                    shapes[i].val = shapes[i].val + 1;
                }
                var mSum2 = 0;
                for (var i = 0; i < 8; i++) mSum2 += shapes[i].val;
                out.push(mSum + ":" + mSum2);

                return out.join(" | ");
            }
            run();
            """
        // 1: s1.sum(5)=12, s1.doubleX()=6, b1.doubleX()=10, true, true, false, false, 70, -2, 1+(1+2+3+4+5+6)=22, 6
        // 2: true,true,false,false,true,false,true,true,true,true,true,false
        // 3: arr=0..15, mapped=1..16, filtered=2,4,6,8,10,12,14,16 -> sum=72; "ChamoisAOT" charCodes=67+104+97+109+111+105+115+65+79+84=936
        // 4: 106,115,160
        // 5: sum(0..7)*3 = 84, +55 = 139, *3 = 417; after +1 on 0..7: 84+8 = 92
        let expected = "12,6,10,true,true,false,false,70,-2,22,6 | true,true,false,false,true,false,true,true,true,true,true,false | 16:72:936:ChamoisAOT | 106,115,160 | 417:92"

        let ivm = JSVM()
        #expect(ivm.readString(try ivm.evaluate(script)) == expected)

        let avm = JSVM()
        let aot = try avm.evaluateAOT(script, ubsan: true)
        #expect(avm.readString(aot.result) == expected)

        let avmStress = JSVM(nurseryBytes: 32_768, oldSemiSpaceBytes: 2_097_152)
        avmStress.heap.gcStress = true
        let aotStress = try avmStress.evaluateAOT(script, ubsan: true)
        #expect(avmStress.readString(aotStress.result) == expected)
    }

    @Test("Fast C generator next, pre-shaped generators, switch jump tables, and edge cases pass interpreter, AOT UBSan, and GC stress")
    func fastCGeneratorNextAndLoweringParity() throws {
        let script = """
            "use strict";
            function* pipeline(n) {
                let acc = 0;
                for (let i = 0; i < n; i++) {
                    const step = yield { tag: "inc", delta: (i & 7) + 1, idx: i };
                    acc += step;
                }
                return acc;
            }
            function* withContinue() {
                let sum = 0;
                for (let i = 0; i < 6; i++) {
                    if (i === 2 || i === 4) continue;
                    const v = yield i;
                    sum += v;
                }
                return sum;
            }
            function* nestedYields() {
                return (yield 10) + (yield 20);
            }
            function* throwingGen() {
                yield 1;
                throw new Error("boom");
            }
            function* catchThrowGen() {
                try {
                    const x = yield "a";
                    yield "no:" + x;
                } catch (e) {
                    yield "caught:" + e;
                } finally {
                    yield "fin";
                }
                return "end";
            }
            function* delegateOuter() {
                yield* [1, 2];
                const r = yield* nestedYields();
                return r;
            }
            function* reentrantGen(box) {
                yield "before";
                try {
                    box.g.next();
                    yield "bad";
                } catch (e) {
                    yield e.name;
                }
                return "ok";
            }
            function run() {
                var out = [];

                // 1. Pipeline + exhausted next() calls
                var g1 = pipeline(40);
                var nv = 0;
                var finalVal = 0;
                while (true) {
                    var r = g1.next(nv);
                    if (r.done) { finalVal = r.value; break; }
                    nv = r.value.delta + (r.value.idx & 1);
                }
                var after1 = g1.next(999);
                var after2 = g1.next();
                out.push(finalVal + ":" + after1.done + ":" + String(after1.value) + ":" + after2.done);

                // 2. for-loop with continue + inlined update
                var g2 = withContinue();
                var y2 = [];
                var r2 = g2.next();
                while (!r2.done) {
                    y2.push(r2.value);
                    r2 = g2.next(r2.value * 10);
                }
                out.push(y2.join(",") + "=" + r2.value);

                // 3. Nested yields in single expression
                var g3 = nestedYields();
                var a3 = g3.next().value;
                var b3 = g3.next(7).value;
                var c3 = g3.next(8);
                out.push(a3 + "," + b3 + "," + c3.value + ":" + c3.done);

                // 4. Uncaught throw inside generator sets state to completed (3)
                var g4 = throwingGen();
                var first4 = g4.next().value;
                var threw4 = "";
                try { g4.next(); } catch (e) { threw4 = e.message; }
                var post4 = g4.next();
                out.push(first4 + ":" + threw4 + ":" + post4.done + ":" + String(post4.value));

                // 5. throw() caught + finally + return()
                var g5 = catchThrowGen();
                out.push([
                    g5.next().value,
                    g5.throw("err1").value,
                    g5.next().value,
                    g5.next().value
                ].join(","));
                var g5r = catchThrowGen();
                out.push([
                    g5r.next().value,
                    g5r.return("early").value,
                    g5r.next().value
                ].join(","));

                // 6. yield* delegation
                var g6 = delegateOuter();
                out.push([
                    g6.next().value,
                    g6.next().value,
                    g6.next().value,
                    g6.next(3).value,
                    g6.next(4).value
                ].join(","));

                // 7. Re-entrant next() throws TypeError
                var box = {};
                box.g = reentrantGen(box);
                out.push([
                    box.g.next().value,
                    box.g.next().value,
                    box.g.next().value
                ].join(","));

                // 8. Adding own property to generator mid-stream falls back cleanly
                var g8 = pipeline(5);
                var s8 = 0;
                var r8 = g8.next(0);
                s8 += r8.value.delta;
                g8.extra = 123;
                while (!r8.done) {
                    r8 = g8.next(1);
                    if (!r8.done) s8 += r8.value.delta;
                }
                out.push(s8 + ":" + r8.value + ":" + g8.extra);

                // 9. Incompatible receiver throws TypeError
                var badRecv = "";
                try { g8.next.call({}); } catch (e) { badRecv = e.name; }
                out.push(badRecv);

                // 10. Object.prototype.done setter must not interfere with { value, done }
                var getterHit = 0;
                Object.defineProperty(Object.prototype, "done", {
                    get: function () { getterHit++; return true; },
                    set: function () { getterHit++; },
                    configurable: true
                });
                var g10 = nestedYields();
                var v10 = g10.next().value + g10.next(1).value + g10.next(2).value;
                delete Object.prototype.done;
                out.push(v10 + ":" + getterHit);

                return out.join(" | ");
            }
            run();
            """
        // 1: 40 iterations -> 5 blocks of 8; each block delta sum = 1..8 = 36, idx&1 sum = 4 -> 40/block * 5 = 200
        // 2: yielded 0,1,3,5 -> passed 0,10,30,50 -> sum=90
        // 3: 10,20,15:true
        // 4: 1:boom:true:undefined
        // 5: a,caught:err1,fin,end | a,fin,early
        // 6: 1,2,10,20,7
        // 7: before,TypeError,ok
        // 8: deltas for i=0..4: 1+2+3+4+5 = 15, return acc = 5 (five steps of 1), extra = 123
        // 9: TypeError
        // 10: 10+20+3=33:0
        let expected = "200:true:undefined:true | 0,1,3,5=90 | 10,20,15:true | 1:boom:true:undefined | a,caught:err1,fin,end | a,fin,early | 1,2,10,20,7 | before,TypeError,ok | 15:5:123 | TypeError | 33:0"

        let ivm = JSVM()
        #expect(ivm.readString(try ivm.evaluate(script)) == expected)

        let avm = JSVM()
        let aot = try avm.evaluateAOT(script, ubsan: true)
        #expect(avm.readString(aot.result) == expected)

        let svm = JSVM(nurseryBytes: 32_768, oldSemiSpaceBytes: 2_097_152)
        svm.heap.gcStress = true
        #expect(svm.readString(try svm.evaluate(script)) == expected)

        let asvm = JSVM(nurseryBytes: 32_768, oldSemiSpaceBytes: 2_097_152)
        asvm.heap.gcStress = true
        let aotStress = try asvm.evaluateAOT(script, ubsan: true)
        #expect(asvm.readString(aotStress.result) == expected)
    }

    @Test("AOT KnownNum, inline CONSTRUCT, zero-alloc apply(arguments), primitive/closure PICs, targeted inline leaves, and guarded devirtualization match interpreter, UBSan, and GC stress")
    func testAOTKnownNumConstructApplyDevirtAndWriteBarriers() throws {
        let script = """
            // 1. KnownNum arithmetic/bitwise/compare + BigInt TypeError, NaN, -0.0, try/catch
            function testKnownNum(x, y) {
                var a = 10;
                var b = 3;
                var sum = (a + b) + (a - b) + (a * b) + ((a << 2) ^ (b | 5)) + (a >>> 1) + (~b);
                var negZero = -0.0;
                var isNegZero = (1 / negZero) === -Infinity;
                var nanVal = 0 / 0;
                var nanCmp = (nanVal === nanVal) || (nanVal == nanVal) || (nanVal < 1) || (nanVal >= 0);
                var inc = 4;
                inc++;
                inc--;
                var biErr = 0;
                try { void (a - 1n); } catch (e) { if (e instanceof TypeError) biErr++; }
                try { void (a & 1n); } catch (e) { if (e instanceof TypeError) biErr++; }
                try { void (a + 1n); } catch (e) { if (e instanceof TypeError) biErr++; }
                // Catch preserves live scalar registers across throwing op
                var live = { v: 77 };
                var caught = 0;
                try {
                    void (x - 1n);
                } catch (e) {
                    caught = live.v;
                }
                return [sum, isNegZero, nanCmp, inc, biErr, caught, (a === x), (a !== y)].join(",");
            }

            // 2. Prototype/Class.create zero-alloc fn.apply(this, arguments) with floats, extra args, and monkey-patching
            var Class = {
                create: function() {
                    return function() {
                        this.initialize.apply(this, arguments);
                    };
                }
            };
            var Vec = Class.create();
            Vec.prototype = {
                initialize: function(x, y, z) {
                    this.x = x || 0;
                    this.y = y || 0;
                    this.z = z || 0;
                },
                dot: function(w) {
                    return this.x * w.x + this.y * w.y + this.z * w.z;
                }
            };
            Vec.prototype.add = function(v, w) {
                return new Vec(v.x + w.x, v.y + w.y, v.z + w.z);
            };
            // Forwarding wrapper with >numRegs args + 0 args
            function forwardAll() {
                return sumMany.apply(null, arguments);
            }
            function sumMany(a, b) {
                var s = (a || 0) + (b || 0);
                for (var i = 2; i < arguments.length; i++) s += arguments[i];
                return s;
            }

            // 3. Inline CONSTRUCT: normal, object return, primitive return, new.target, GC inside ctor
            function Node(key, val) {
                this.key = key;
                this.val = val;
                this.nt = (new.target === Node);
                // Trigger allocations inside constructor to test GC relocation of `this`
                var junk = [];
                for (var i = 0; i < 12; i++) junk.push({ k: i + 0.5 });
                this.extra = junk.length;
            }
            function OverrideObj(x) { this.x = x; return { custom: x * 2 }; }
            function OverridePrim(x) { this.x = x; return 999; }

            // 4. Targeted inline leaves (GET_ELEM, INSTANCEOF, GET_GLOBAL, == null, ===, BigInt ===)
            function Pair(car, cdr) { this.car = car; this.cdr = cdr; }
            function isPair(p) { return p instanceof Pair; }
            function isNullish(v) { return v == null; }
            function isStrictEq(a, b) { return a === b; }
            function atIdx(arr, i) { return arr[i]; }
            function bitNotDec(n) { var t = n; t--; return ~t; }

            // 5. Guarded direct call dynamic rebinding + monkey-patched Function.prototype.apply fallback
            function dynTarget(n) { return n + 1; }
            function callDyn(n) { return dynTarget(n); }

            // 6. Object.prototype non-index property vs index property + Array.prototype.pop + 4-way method PIC
            function runAll() {
                var out = [];
                out.push(testKnownNum(10, 20));

                var v1 = new Vec(1.5, 2.25, -0.5);
                var v2 = new Vec(2.0, -4.0, 6.0);
                var v3 = Vec.prototype.add(v1, v2);
                var dot = v3.dot(v2);
                out.push([v3.x, v3.y, v3.z, dot].join(","));
                out.push(forwardAll() + ":" + forwardAll(1.5, 2.5, 3.5, 4.5, 5.5));

                // Monkey-patch Function.prototype.apply and verify zero-alloc fusion falls back cleanly
                var origApply = Function.prototype.apply;
                var applyIntercepts = 0;
                Function.prototype.apply = function(t, a) {
                    applyIntercepts++;
                    return origApply.call(this, t, a);
                };
                var v4 = new Vec(3.5, 4.5, 5.5);
                Function.prototype.apply = origApply;
                out.push(v4.x + "," + v4.y + "," + v4.z + ":" + applyIntercepts);

                // Inline CONSTRUCT checks
                var nd = new Node("k", 42);
                var ov1 = new OverrideObj(7);
                var ov2 = new OverridePrim(9);
                out.push([nd.key, nd.val, nd.nt, nd.extra, ov1.custom, ov2.x].join(","));

                // Targeted inline leaf checks
                var p = new Pair(1, 2);
                var arr = [10, 20, 30];
                out.push([
                    isPair(p), isPair(arr),
                    isNullish(null), isNullish(undefined), isNullish(0), isNullish(false),
                    isStrictEq(1n, 1n), isStrictEq(1n, 2n), isStrictEq(1, 1n),
                    atIdx(arr, 1), bitNotDec(6)
                ].join(","));

                // Dynamic rebinding of devirtualized global
                var d1 = callDyn(5);
                dynTarget = function(n) { return n * 10; };
                var d2 = callDyn(5);
                out.push(d1 + ":" + d2);

                // Safe non-index Object.prototype mutation + Array.push/pop + write barrier survival
                Object.prototype.__chTestHelper = function() { return 1; };
                var stack = [];
                for (var i = 0; i < 40; i++) stack.push({ idx: i });
                var popped = stack.pop().idx;
                delete Object.prototype.__chTestHelper;
                // Index property on Object.prototype must still be observable on holes
                Object.prototype[1] = 777;
                var holeArr = [10, , 30];
                var holeRead = holeArr[1];
                delete Object.prototype[1];
                out.push(popped + ":" + stack.length + ":" + holeRead);

                // Closure/String/Array primitive PICs in AOT
                var str = "hello";
                out.push(str.charCodeAt(1) + ":" + str.slice(1, 4) + ":" + (Vec.prototype.dot === v1.dot));

                return out.join(" | ");
            }
            runAll();
            """
        // sum: 13 + 7 + 30 + (40 ^ 7 = 47) + 5 + (-4) = 98
        let expected = "98,true,false,4,3,77,true,true | 3.5,-1.75,5.5,47 | 0:17.5 | 3.5,4.5,5.5:1 | k,42,true,12,14,9 | true,false,true,true,false,false,true,false,false,20,-6 | 6:50 | 39:39:777 | 101:ell:true"

        let ivm = JSVM()
        #expect(ivm.readString(try ivm.evaluate(script)) == expected)

        let avm = JSVM()
        let aot = try avm.evaluateAOT(script, ubsan: true)
        #expect(avm.readString(aot.result) == expected)
        withExtendedLifetime(aot.library) {}

        let svm = JSVM(nurseryBytes: 32_768, oldSemiSpaceBytes: 2_097_152)
        svm.heap.gcStress = true
        #expect(svm.readString(try svm.evaluate(script)) == expected)

        let asvm = JSVM(nurseryBytes: 32_768, oldSemiSpaceBytes: 2_097_152)
        asvm.heap.gcStress = true
        let aotStress = try asvm.evaluateAOT(script, ubsan: true)
        #expect(asvm.readString(aotStress.result) == expected)
        withExtendedLifetime(aotStress.library) {}
    }

    @Test("TypeScript syntax, enums, namespaces, parameter properties, generics, and assertions pass interpreter, AOT UBSan, and GC stress")
    func typeScriptExecutionAOTAndGCStress() throws {
        #expect(SourceLanguage.infer(fromPath: "app/index.ts") == .typeScript)
        #expect(SourceLanguage.infer(fromPath: "mod.mts") == .typeScript)
        #expect(SourceLanguage.infer(fromPath: "mod.cts") == .typeScript)
        #expect(SourceLanguage.infer(fromPath: "app/index.js") == .javaScript)

        // Plain JS mode must still reject TypeScript-only syntax
        #expect(throws: Error.self) { _ = try JSCompiler.compile("let x: number = 1;") }
        #expect(throws: Error.self) { _ = try JSCompiler.compile("interface Foo { x: number; }") }
        #expect(throws: Error.self) { _ = try JSCompiler.compile("enum E { A, B }") }
        #expect(throws: Error.self) { _ = try JSCompiler.compile("const y = 1 as number;") }

        let tsScript = """
            // Ambient declarations, type aliases, interfaces, mapped/conditional/template types
            declare const __ambientOnly: number;
            declare function __ambientFn<T>(x: T): T;
            declare namespace AmbientNS {
                export interface Hidden { v: number }
            }
            type Prim = | string | number | boolean;
            type Pair<A, B = A> = readonly [first: A, second?: B];
            type DeepNested = Map<string, Array<Record<string, number>>>;
            type EventName<T extends string> = `on${T}`;
            type Conditional<T> = T extends { value: infer U } ? U : never;
            type Mapped<T> = { readonly [K in keyof T]-?: T[K] };
            type CtorType = abstract new <T>(x: T) => Box<T>;

            interface Identifiable {
                readonly id: number;
                label?: string;
                [key: string]: unknown;
            }
            interface BoxLike<T> extends Identifiable {
                get(): T;
            }

            // Overloaded generic function + fake `this` parameter + type predicate + asserts
            function combine(a: number, b: number): number;
            function combine(a: string, b: string): string;
            function combine(a: any, b: any): any {
                return a + b;
            }

            function readVal(this: { v: number }, mult: number = 2): number {
                return this.v * mult;
            }
            function readValReq(this: { v: number }, mult: number, extra?: number): number {
                return this.v * mult + (extra ?? 0);
            }

            function isString(x: unknown): x is string {
                return typeof x === "string";
            }

            function assertPositive(n: number): asserts n is number {
                if (!(n > 0)) throw new Error("non-positive");
            }

            // Generic & typed arrow functions, parenthesized return type, ternary disambiguation
            const id = <T, const U extends T = T>(x: T): T => x;
            const addTyped = (a: number, b?: number): (number | string) => a + (b ?? 10);
            const chooseFn = (flag: boolean): ((n: number) => number) =>
                flag ? (n) => n * 2 : (n) => n + 1;
            const ternaryVal = (true ? (5) : (n: number) => n + 1) as number;

            // Abstract base class, implements, parameter properties, declare fields, index signatures, overloads
            abstract class Base<T> {
                [k: string]: any;
                declare inheritedTag: string;
                public readonly baseTag: string = "base";
                abstract compute(x: T): number;
                constructor(public readonly id: number, protected scale: number = 1) {}
            }

            class Box<T extends number> extends Base<T> implements BoxLike<T> {
                declare baseTag: string; // must NOT overwrite Base's "base" with undefined!
                private #secret: number = 7;
                public static readonly kind: string = "Box";
                public get: number = 99; // property literally named `get`
                public async: boolean = true; // property literally named `async`
                optionalNote?: string;
                definiteVal!: number;

                constructor(id: number, public readonly value: T, private bonus: number = 3) {
                    super(id, 2);
                    this.definiteVal = (value as number) + this.#secret;
                }

                override compute(x: T): number;
                override compute(x: number): number {
                    return (x + this.value) * this.scale + this.bonus + this.#secret;
                }

                wrap<U>(extra: U): [T, U] {
                    return [this.value, extra];
                }
            }

            // Numeric, string, heterogeneous, computed, merged, and const enums
            enum Color { Red, Green = 5, Blue }
            enum Color { White = 10 }
            enum Dir { Up = "UP", Down = "DOWN" }
            enum Flags { None = 0, Read = 1 << 0, Write = 1 << 1, ReadWrite = Read | Write, Next }
            const enum ConstCode { Ok = 200, Created }

            // Dotted namespace with private + exported members and import alias
            namespace Geometry.Vec {
                const factor: number = 2;
                export interface Point { x: number; y: number }
                export const origin: Point = { x: 0, y: 0 } satisfies Point;
                export function normSq(p: Point): number {
                    return (p.x * p.x + p.y * p.y) * factor;
                }
                export enum Axis { X, Y }
                export class Pt {
                    constructor(public x: number, public y: number) {}
                }
            }
            import V = Geometry.Vec;

            function run(): string {
                const out: string[] = [];

                // Variable annotations, definite assignment, destructuring, `>=` splitting (`Array<number>=`)
                let nums: Array<number>=[1, 2, 3];
                let matrix: Array<Array<number>> = [[10, 20]];
                let defVar!: number;
                defVar = 42;
                const { a, b }: { a: number; b: string } = { a: 3, b: "ok" };
                const [first, second]: [number, number] = [nums[0]!, matrix[0]![1]!];
                out.push([defVar, a, b, first, second].join(","));

                // Overloads, fake `this` parameter length, predicates, arrows, ternary
                assertPositive(5);
                out.push([
                    combine(3, 4),
                    combine("a", "b"),
                    readVal.length,
                    readValReq.length,
                    readVal.call({ v: 6 }, 3),
                    isString("hi"),
                    isString(9),
                    id<Array<number>>([8, 9])[1],
                    addTyped(5),
                    chooseFn(true)(4),
                    chooseFn(false)(4),
                    ternaryVal,
                ].join(","));

                // Classes, parameter properties (base & derived), `declare` field preservation, member names
                const box = new Box<number>(11, 4);
                out.push([
                    box.id,
                    box.value,
                    box.baseTag,
                    box.definiteVal,
                    box.compute(6),
                    box.wrap<string>("z").join(":"),
                    Box.kind,
                    box.get,
                    box.async,
                ].join(","));

                // Enums & reverse mappings
                out.push([
                    Color.Red,
                    Color.Green,
                    Color.Blue,
                    Color.White,
                    Color[0],
                    Color[6],
                    Dir.Up,
                    typeof (Dir as any)["UP"],
                    Flags.ReadWrite,
                    Flags.Next,
                    Flags[3],
                    ConstCode.Created,
                ].join(","));

                // Namespaces & import alias
                const pt = new V.Pt(3, 4);
                out.push([V.origin.x, V.normSq(pt), V.Axis.Y].join(","));

                // Assertions (`as`, `as const`, `satisfies`, `<T>x`), non-null `!` + division vs regex,
                // generic calls/new/tagged templates, and comparison `<` / `>` disambiguation
                const maybeNum: number | null = 20;
                const divAfterBang = maybeNum! / 4;
                const regexAfterBang = !/xyz/.test("abc");
                let counter: { n: number | null } = { n: 10 };
                counter.n!++;
                let assignable: number | null = 1;
                assignable! = 9;
                const angleCast = 1 + <number>(<unknown>5);
                const asChain = ("7" as unknown as string).length;
                const asConstArr = [1, 2] as const;
                const optFn: (<T>(x: T) => T) | null = id;
                const optCall = optFn?.<number>(33);
                const m = new Map<string, Array<number>>();
                m.set("k", [1, 2]);
                const tag = <T>(s: TemplateStringsArray, v: T): string => s[0] + String(v);
                const tagged = tag<number>`v=${77}`;
                const cmpOk = (1 < 2 && 3 > 2) && ((1 < 2) > 0);
                const objMethod = { dup<T>(x: T): [T, T] { return [x, x]; } };
                out.push([
                    divAfterBang,
                    regexAfterBang,
                    counter.n,
                    assignable,
                    angleCast,
                    asChain,
                    asConstArr.length,
                    optCall,
                    m.get("k")!.length,
                    tagged,
                    cmpOk,
                    objMethod.dup<number>(5).join(":"),
                ].join(","));

                // Contextual TS keywords remain valid variable names + typed catch + typed for-loop
                let sum: number = 0;
                for (let i: number = 0; i < 4; i++) sum += i;
                let caught: string = "";
                try {
                    throw new Error("boom");
                } catch (e: unknown) {
                    caught = (e as Error).message;
                }
                const type = 1, as = 2, satisfies = 3, declare = 4, abstract = 5, namespace = 6, readonly = 7, override = 8;
                out.push([sum, caught, type + as + satisfies + declare + abstract + namespace + readonly + override].join(","));

                return out.join(" | ");
            }
            run();
            """

        let expected = [
            "42,3,ok,1,20",
            "7,ab,0,2,18,true,false,9,15,8,5,5",
            "11,4,base,11,30,4:z,Box,99,true",
            "0,5,6,10,Red,Blue,UP,undefined,3,4,ReadWrite,201",
            "0,50,1",
            "5,true,11,9,6,1,2,33,2,v=77,true,5:5",
            "6,boom,36",
        ].joined(separator: " | ")

        let ivm = JSVM()
        #expect(ivm.readString(try ivm.evaluate(tsScript, language: .typeScript)) == expected)

        let avm = JSVM()
        let aot = try avm.evaluateAOT(tsScript, ubsan: true, language: .typeScript)
        #expect(avm.readString(aot.result) == expected)
        withExtendedLifetime(aot.library) {}

        let svm = JSVM(nurseryBytes: 32_768, oldSemiSpaceBytes: 2_097_152)
        svm.heap.gcStress = true
        #expect(svm.readString(try svm.evaluate(tsScript, language: .typeScript)) == expected)
    }

    @Test("TypeScript ES modules strip type-only imports/exports and export enums, namespaces, and abstract classes")
    func typeScriptESModulesTypeOnlyImportsAndExports() throws {
        let modSrc = """
            import type { OnlyType } from "./only-types.ts";
            import type DefaultType from "./default-type.ts";
            import type * as TypesNS from "./ns-types.ts";
            import { type Stripped, keptValue, type AlsoStripped as AliasT } from "./mixed.ts";
            import { type AllTypesOnly } from "./erased-spec.ts";
            import "./side-effect.ts";

            export type Alias = OnlyType | DefaultType | TypesNS.X;
            export interface Widget { id: number }
            export declare const ambient: number;
            export type { Stripped };
            export type { Foo } from "./reexport-types.ts";
            export type * from "./reexport-star-types.ts";
            export { type Alias, keptValue as exportedVal };
            export { type OnlyReexportType } from "./erased-reexport.ts";
            export { type SkipMe, liveExport } from "./mixed-reexport.ts";

            export function helper(x: number): number;
            export function helper(x: number): number { return x + 1; }
            export abstract class Shape { constructor(public sides: number) {} }
            export enum Status { Active = 1, Done }
            export const enum Kind { A, B }
            export namespace Util {
                export const version: number = 2;
            }
            export default abstract class DefaultShape extends Shape {}
            """

        let compiled = try JSCompiler.compileModule(modSrc, moduleName: "widget.ts", language: .typeScript)

        // Only `./mixed.ts`, `./side-effect.ts`, and `./mixed-reexport.ts` should remain requested
        #expect(compiled.requestedModules.map(\.specifier) == ["./mixed.ts", "./side-effect.ts", "./mixed-reexport.ts"])
        #expect(compiled.imports.count == 2)
        #expect(compiled.imports[0].specifier == "./mixed.ts")
        #expect(compiled.imports[0].bindings.map(\.localName) == ["keptValue"])
        #expect(compiled.imports[1].specifier == "./side-effect.ts")
        #expect(compiled.imports[1].bindings.isEmpty)

        // Per ES2025 16.2.1.7.1 ParseModule step 10.a.ii, re-exporting an imported binding
        // (`import { keptValue } from "./mixed.ts"; export { keptValue as exportedVal }`) produces an indirect reexport.
        #expect(compiled.reexports.count == 2)
        #expect(compiled.reexports[0].specifier == "./mixed-reexport.ts")
        #expect(compiled.reexports[0].exportedName == "liveExport")
        #expect(compiled.reexports[0].importedName == "liveExport")
        #expect(compiled.reexports[1].specifier == "./mixed.ts")
        #expect(compiled.reexports[1].exportedName == "exportedVal")
        #expect(compiled.reexports[1].importedName == "keptValue")

        let exportedNames = compiled.localExports.map(\.exportedName)
        #expect(exportedNames == ["helper", "Shape", "Status", "Kind", "Util", "default"])
    }

    @Test("TypeScript Level 2 AOT: guarded KnownNum seeding, unboxed double calls, Math.*, recursion, and sound fallbacks")
    func typeScriptLevel2UnboxedNumericCallsAndKnownNum() throws {
        let tsSource = """
            function dot3(ax: number, ay: number, az: number, bx: number, by: number, bz: number): number {
                return ax * bx + ay * by + az * bz;
            }
            function clamp(v: number, lo: number, hi: number): number {
                return v < lo ? lo : (v > hi ? hi : v);
            }
            function shade(nx: number, ny: number, nz: number, lx: number, ly: number, lz: number): number {
                const len = Math.sqrt(nx * nx + ny * ny + nz * nz);
                const d = dot3(nx / len, ny / len, nz / len, lx, ly, lz);
                return clamp(d, 0, 1);
            }
            function mathChecks(a: number, b: number): number {
                return Math.abs(a) + Math.floor(b) + Math.ceil(a) + Math.trunc(b) + Math.round(b) + Math.min(a, b) + Math.max(a, b);
            }
            function bitMix(a: number, b: number): number {
                return ((a | 0) ^ (b << 2)) + ((a >>> 1) & 0xff) + (~b);
            }
            function evenCount(n: number): number {
                if (n <= 0) return 1;
                return oddCount(n - 1) + 1;
            }
            function oddCount(n: number): number {
                if (n <= 0) return 0;
                return evenCount(n - 1) + 1;
            }
            function isPositive(x: number): boolean {
                return x > 0;
            }
            function addNums(a: number, b: number): number {
                return a + b;
            }
            function negateZero(x: number): number {
                return Math.min(x, 0);
            }
            function loopShade(n: number): number {
                let acc = 0;
                for (let i = 0; i < n; i++) {
                    acc += shade(i + 1, 2, 3, 0.6, 0.8, 0);
                }
                return acc;
            }
            function dynTarget(x: number): number {
                return x + 10;
            }
            function callDyn(x: number): number {
                return dynTarget(x) * 2;
            }

            function run(): string {
                const out: string[] = [];
                // Warm + run unboxed multi-helper chain & hoisted loop
                let s0 = shade(3, 4, 0, 0.6, 0.8, 0);
                let s1 = shade(3, 4, 0, 0.6, 0.8, 0);
                out.push(s0.toFixed(6) + "," + s1.toFixed(6));
                out.push(loopShade(200).toFixed(6));

                // Math.* exactness including -0.0 and NaN
                out.push(String(mathChecks(-2.5, 3.5)) + "," + String(mathChecks(-2.5, 3.5)));
                out.push(String(Object.is(negateZero(-0), -0)) + "," + String(Object.is(negateZero(-0), -0)));
                out.push(String(Number.isNaN(negateZero(NaN))) + "," + String(Number.isNaN(negateZero(NaN))));
                out.push(String(Object.is(Math.round(-0.25), -0)) + "," + String(bitMix(12345, -7)));

                // Mutual recursion + stack overflow bailout
                out.push(String(evenCount(20)) + "," + String(evenCount(20)));
                let overflowed = "";
                try {
                    evenCount(20000);
                } catch (e) {
                    overflowed = "threw:" + (e === undefined ? "stack" : (e as Error).name);
                }
                out.push(overflowed);

                // Boolean-returning : number function must return actual boolean, not 1/0
                out.push(typeof isPositive(5) + ":" + String(isPositive(5)) + ":" + String(isPositive(-1)));

                // Soundness fallbacks: string, undefined, BigInt passed to `: number` function
                const dynAdd: any = addNums;
                out.push(String(dynAdd(3, 4)) + "," + String(dynAdd("hi", "!")) + "," + String(dynAdd(5)) + "," + String(dynAdd(10n, 20n)));

                // Soundness fallback: global callee reassignment after warming PIC
                const beforeReassign = callDyn(5) + callDyn(5);
                (globalThis as any).dynTarget = function(x: number): number { return x * 100; };
                const afterReassign = callDyn(5);
                out.push(String(beforeReassign) + "," + String(afterReassign));

                // Soundness fallback: Math.sqrt monkey-patch after warming PIC
                const origSqrt = Math.sqrt;
                const beforePatch = shade(3, 4, 0, 0.6, 0.8, 0);
                (Math as any).sqrt = function(_x: number): number { return 10; };
                const duringPatch = shade(3, 4, 0, 0.6, 0.8, 0);
                Math.sqrt = origSqrt;
                const afterRestore = shade(3, 4, 0, 0.6, 0.8, 0);
                out.push(beforePatch.toFixed(4) + "," + duringPatch.toFixed(4) + "," + afterRestore.toFixed(4));

                return out.join(" | ");
            }
            run();
            """

        // Verify Level 2 codegen actually emitted unboxed helpers, KnownNum entry guard, and hoisted call loop
        let bytecode = try JSCompiler.compile(tsSource, moduleName: "ts_l2_num.ts", language: .typeScript)
        let emittedC = try AOTEmitter.emitCModule(bytecode)
        #expect(emittedC.contains("_unboxed_"))
        #expect(emittedC.contains("TypeScript : number entry guard"))
        #expect(emittedC.contains("Specialized hoisted TypeScript UnboxedNumSpec call loop"))

        // Interpreter baseline
        let ivm = JSVM()
        let expected = ivm.readString(try ivm.evaluate(tsSource, language: .typeScript))
        #expect(expected != nil && expected!.contains("boolean:true:false"))
        #expect(expected!.contains("7,hi!,NaN,30"))
        #expect(expected!.contains("60,1000"))

        // Full AOT with Clang UBSan (reused across normal, gcStress, and mapped .chbc bailout)
        let lib = try ClangAOTDriver.compileAndLoad(bytecode, ubsan: true)
        let avm = JSVM()
        let aRes = try avm.withBoundary {
            let loaded = try avm.loadModule(bytecode)
            try avm.registerAOTModule(lib.modulePointer, for: loaded)
            return try avm.run(loaded)
        }
        #expect(avm.readString(aRes) == expected)

        // AOT + UBSan with gcStress = true
        let svm = JSVM(nurseryBytes: 32_768, oldSemiSpaceBytes: 2_097_152)
        svm.heap.gcStress = true
        let sRes = try svm.withBoundary {
            let loaded = try svm.loadModule(bytecode)
            try svm.registerAOTModule(lib.modulePointer, for: loaded)
            return try svm.run(loaded)
        }
        #expect(svm.readString(sRes) == expected)

        // Mapped .chbc v2 + AOT entry-guard bailout to interpreter (verifies warm prepare path)
        let chbcBytes = bytecode.serialized()
        let mapped = try chbcBytes.withUnsafeBytes { raw in
            try MappedBytecodeImage(copying: raw)
        }
        let mvm = JSVM()
        let mRes = try mvm.withBoundary {
            let loaded = try mvm.loadMappedModule(mapped)
            try mvm.registerAOTModule(lib.modulePointer, for: loaded)
            return try mvm.run(loaded)
        }
        #expect(mvm.readString(mRes) == expected)
        withExtendedLifetime(lib) {}

        // Fuel budget enforcement: unboxed guard must bail when hasFuelLimit is active
        let fuelSrc = """
            function spin(n: number): number {
                let s = 0;
                for (let i = 0; i < n; i++) s += i;
                return s;
            }
            spin(10000000);
            """
        let fvm = JSVM()
        fvm.setFuelBudget(500)
        var hitFuel = false
        do {
            let r = try fvm.evaluateAOT(fuelSrc, ubsan: false, language: .typeScript)
            withExtendedLifetime(r.library) {}
        } catch VMError.outOfFuel {
            hitFuel = true
        }
        #expect(hitFuel)
    }

    @Test("TypeScript Level 2 AOT: hoisted TypedArray pointer loops (SAXPY, dot, stencil, RGBA, Int32, branches) and soundness")
    func typeScriptLevel2TypedArrayKernelsAndSoundness() throws {
        let tsSource = """
            function saxpy(out: Float64Array, x: Float64Array, y: Float64Array, a: number): void {
                const n = out.length;
                for (let i = 0; i < n; i++) {
                    out[i] = a * x[i] + y[i];
                }
            }
            function dotF64(a: Float64Array, b: Float64Array): number {
                let sum = 0;
                for (let i = 0; i < a.length; i++) {
                    sum += a[i] * b[i];
                }
                return sum;
            }
            function blur3F32(dst: Float32Array, src: Float32Array): void {
                const n = src.length - 1;
                for (let i = 1; i < n; i++) {
                    dst[i] = 0.25 * src[i - 1] + 0.5 * src[i] + 0.25 * src[i + 1];
                }
            }
            function reluClampF32(dst: Float32Array, src: Float32Array, gain: number, cap: number): number {
                let kept = 0;
                for (let i = 0; i < dst.length; i++) {
                    const v = src[i] * gain;
                    if (v <= 0) {
                        dst[i] = 0;
                        continue;
                    }
                    dst[i] = v < cap ? v : cap;
                    kept += 1;
                }
                return kept;
            }
            function rgbaToGrayAffine(rgba: Uint8Array, gray: Uint8ClampedArray, pixels: number): void {
                for (let i = 0; i < pixels; i++) {
                    const base = i * 4;
                    gray[i] = 0.299 * rgba[base] + 0.587 * rgba[base + 1] + 0.114 * rgba[base + 2];
                }
            }
            function rgbaToGrayStride(rgba: Uint8Array, gray: Uint8ClampedArray): void {
                const n = rgba.length;
                for (let i = 0; i < n; i += 4) {
                    gray[i >> 2] = 0.299 * rgba[i] + 0.587 * rgba[i + 1] + 0.114 * rgba[i + 2];
                }
            }
            function clampedRound(dst: Uint8ClampedArray, src: Float64Array): void {
                for (let i = 0; i < dst.length; i++) {
                    dst[i] = src[i];
                }
            }
            function xorMixI32(out: Int32Array, a: Int32Array, b: Int32Array, mask: number): void {
                for (let i = 0; i < out.length; i++) {
                    out[i] = (a[i] ^ b[i]) & mask;
                }
            }
            function prefixSumInPlace(a: Float64Array): void {
                for (let i = 1; i < a.length; i++) {
                    a[i] = a[i] + a[i - 1];
                }
            }
            function copyWithOffset(dst: Float64Array, src: Float64Array, n: number): void {
                for (let i = 0; i < n; i++) {
                    dst[i] = src[i] + 1;
                }
            }
            function sumMasked(lut: Uint16Array, n: number): number {
                let s = 0;
                for (let i = 0; i < n; i++) {
                    s += lut[i & 3];
                }
                return s;
            }

            function run(): string {
                const out: string[] = [];

                // 1. Float64Array SAXPY + dot product
                const x = new Float64Array([1.5, -2.25, 3.0, 4.5, 5.125, -6.0, 7.25, 8.5]);
                const y = new Float64Array([0.5, 1.0, -1.5, 2.0, 0.25, 3.0, -0.75, 4.0]);
                const z = new Float64Array(8);
                saxpy(z, x, y, 2.5);
                out.push(Array.from(z).map(v => v.toFixed(4)).join(","));
                out.push(dotF64(x, z).toFixed(4));

                // 2. Float32Array 3-tap blur + conditional ReLU/clamp with continue
                const s32 = new Float32Array([-4, -1, 0, 1, 2, 5, 10, -2]);
                const b32 = new Float32Array(8);
                blur3F32(b32, s32);
                out.push(Array.from(b32).map(v => v.toFixed(3)).join(","));
                const r32 = new Float32Array(8);
                const kept = reluClampF32(r32, s32, 1.5, 6.0);
                out.push(String(kept) + ":" + Array.from(r32).map(v => v.toFixed(2)).join(","));

                // 3. RGBA -> Grayscale (both i*4 affine and i+=4 / i>>2 stride) + Uint8ClampedArray rounding
                const rgba = new Uint8Array([255, 0, 0, 255, 0, 255, 0, 255, 0, 0, 255, 255, 128, 128, 128, 255]);
                const g1 = new Uint8ClampedArray(4);
                const g2 = new Uint8ClampedArray(4);
                rgbaToGrayAffine(rgba, g1, 4);
                rgbaToGrayStride(rgba, g2);
                out.push(Array.from(g1).join(",") + "=" + Array.from(g2).join(","));

                const edgeDoubles = new Float64Array([-10, -0.0, 0.5, 1.5, 2.5, 3.5, 254.5, 255.5, 300, NaN, Infinity]);
                const clamped = new Uint8ClampedArray(edgeDoubles.length);
                clampedRound(clamped, edgeDoubles);
                out.push(Array.from(clamped).join(","));

                // 4. Int32Array bitwise transform + Uint16Array masked LUT + in-place prefix sum
                const ia = new Int32Array([0x12345678, -1, 42, 0x7fffffff]);
                const ib = new Int32Array([0x0f0f0f0f, 0x00ff00ff, 15, -100]);
                const io = new Int32Array(4);
                xorMixI32(io, ia, ib, 0x00ffff0f);
                out.push(Array.from(io).join(","));
                const lut = new Uint16Array([10, 20, 30, 40]);
                out.push(String(sumMasked(lut, 10)));
                const ps = new Float64Array([1, 2, 3, 4, 5]);
                prefixSumInPlace(ps);
                out.push(Array.from(ps).join(","));

                // 5. Zero-iteration loop soundness
                const empty = new Float64Array(0);
                out.push(String(dotF64(empty, empty)));

                // 6. Soundness bailout: overlapping aliased subarray views on SAME ArrayBuffer!
                const shared = new Float64Array([10, 0, 0, 0, 0, 0]);
                const dstAlias = shared.subarray(1, 6);
                const srcAlias = shared.subarray(0, 5);
                copyWithOffset(dstAlias, srcAlias, 5);
                out.push(Array.from(shared).join(","));

                // 7. Soundness bailout: plain JS Array & wrong TypedArray type passed to typed function
                const plainOut: any = [0, 0, 0];
                (saxpy as any)(plainOut, [1, 2, 3], [10, 20, 30], 2);
                out.push(plainOut.join(","));
                const f32Wrong = new Float32Array([1, 2, 3]);
                const f32Out = new Float32Array(3);
                (saxpy as any)(f32Out, f32Wrong, f32Wrong, 3);
                out.push(Array.from(f32Out).join(","));

                // 8. Soundness bailout: out-of-bounds `n` > arr.length
                const smallDst = new Float64Array([0, 0]);
                const smallSrc = new Float64Array([5, 6]);
                copyWithOffset(smallDst, smallSrc, 4);
                out.push(Array.from(smallDst).join(","));

                // 9. Soundness bailout: detached ArrayBuffer via transfer()
                const ab = new ArrayBuffer(16);
                const detView = new Float64Array(ab);
                detView[0] = 9; detView[1] = 8;
                ab.transfer();
                const detSum = dotF64(detView, detView);
                out.push(String(detSum));

                return out.join(" | ");
            }
            run();
            """

        // Verify TypedArrayLoopOpt actually specialized the kernels in emitted C
        let bytecode = try JSCompiler.compile(tsSource, moduleName: "ts_l2_ta.ts", language: .typeScript)
        let emittedC = try AOTEmitter.emitCModule(bytecode)
        #expect(emittedC.contains("Specialized hoisted TypedArray kernel"))
        #expect(emittedC.contains("ch_f64_to_u8_clamped"))

        // Interpreter baseline
        let ivm = JSVM()
        let expected = ivm.readString(try ivm.evaluate(tsSource, language: .typeScript))
        // Verify cascading overlap produced 10,11,12,13,14,15 (would be 10,11,1,1,1,1 if unsafely vectorized!)
        #expect(expected != nil && expected!.contains("10,11,12,13,14,15"))
        // Verify round-half-to-even on Uint8ClampedArray: 0.5->0, 1.5->2, 2.5->2, 3.5->4, 254.5->254
        #expect(expected!.contains("0,0,0,2,2,4,254,255,255,0,255"))

        // Full AOT with Clang UBSan
        let avm = JSVM()
        let aot = try avm.evaluateAOT(tsSource, ubsan: true, language: .typeScript)
        #expect(avm.readString(aot.result) == expected)
        withExtendedLifetime(aot.library) {}

        // AOT with gcStress = true
        let svm = JSVM(nurseryBytes: 32_768, oldSemiSpaceBytes: 2_097_152)
        svm.heap.gcStress = true
        let aotStress = try svm.evaluateAOT(tsSource, ubsan: false, language: .typeScript)
        #expect(svm.readString(aotStress.result) == expected)
        withExtendedLifetime(aotStress.library) {}

        // AOT with fuel budget + ternary RHS writes (`MOVE rTmp, rDst` array-ref aliasing & DAG idx intersection)
        // and >40-register shader liveness: fast hoisted kernel charges exact iterations when budget suffices,
        // and falls back cleanly to VMError.outOfFuel when budget is exhausted mid-loop.
        let fuelSrc = """
            function fill(dst: Uint8Array, k: number): number {
                const n: number = dst.length;
                for (let i = 0; i < n; i += 4) {
                    const r = (i + k) & 511;
                    const g = (i * 3 - k) & 511;
                    const b = ((i >> 2) ^ k) & 511;
                    dst[i] = r > 255 ? 255 : (r < 0 ? 0 : r);
                    dst[i + 1] = g > 255 ? 255 : (g < 0 ? 0 : g);
                    dst[i + 2] = b > 255 ? 255 : (b < 0 ? 0 : b);
                    dst[i + 3] = 255;
                }
                return dst[n - 4] + dst[n - 3] + dst[n - 2];
            }
            const buf = new Uint8Array(4096);
            fill(buf, 7);
            """
        let fuelBC = try JSCompiler.compile(fuelSrc, moduleName: "ts_l2_fuel.ts", language: .typeScript)
        let fuelC = try AOTEmitter.emitCModule(fuelBC)
        #expect(fuelC.contains("Specialized hoisted TypedArray kernel"))
        let fvmOk = JSVM()
        fvmOk.setFuelBudget(100_000)
        let fuelOk = try fvmOk.evaluateAOT(fuelSrc, ubsan: true, language: .typeScript)
        let fvmRef = JSVM()
        let fuelRef = try fvmRef.evaluate(fuelSrc, language: .typeScript)
        #expect(fuelOk.result == fuelRef)
        #expect(fvmOk.fuelSpent >= 1024)
        withExtendedLifetime(fuelOk.library) {}

        let fvmLow = JSVM()
        fvmLow.setFuelBudget(100)
        var hitOutOfFuel = false
        do {
            let low = try fvmLow.evaluateAOT(fuelSrc, ubsan: true, language: .typeScript)
            withExtendedLifetime(low.library) {}
        } catch let err as VMError {
            if case .outOfFuel = err { hitOutOfFuel = true }
        }
        #expect(hitOutOfFuel)
    }

    @Test("console methods, performance.now, RegExp groups/UTF-16/v-mode, and language semantics (Interpreter + AOT UBSan + gcStress)")
    func testPreLaunchErgonomicsAndLanguageFixes() throws {
        let vm = JSVM()
        var logs: [String] = []
        var warns: [String] = []
        var errs: [String] = []
        vm.onConsoleLog = { logs.append($0) }
        vm.onConsoleWarn = { warns.append($0) }
        vm.onConsoleError = { errs.append($0) }

        let perfRes = try vm.evaluate("""
            console.log("l", 1);
            console.info("i", 2);
            console.debug("d", 3);
            console.warn("w", 4);
            console.error("e", 5);
            const t0 = performance.now();
            let acc = 0;
            for (let i = 0; i < 1000; i++) acc += i;
            const t1 = performance.now();
            performance.timeOrigin > 1e12 && t0 >= 0 && t1 >= t0 && acc === 499500;
            """)
        #expect(perfRes == .bool(true))
        #expect(logs == ["l 1", "i 2", "d 3"])
        #expect(warns == ["w 4"])
        #expect(errs == ["e 5"])

        let src = """
            (function() {
                const out = [];

                // 1. Duplicate named capture groups + backrefs across iterations
                const m1 = /(?:(?:(?<x>a)|(?<x>b))\\k<x>){2}/.exec("aabb");
                out.push([m1[0], String(m1[1]), m1[2], m1.groups.x].join(","));
                const m2 = "aac".match(/(?:(?:(?<x>a)|(?<x>b)|c)\\k<x>){2}/);
                out.push(m2 !== null && m2.groups.x === undefined ? "ok" : "bad");

                // 2. Non-Unicode '.' matches single UTF-16 code unit (supplementary pair = 2 units)
                const supp = "\\u{1D306}";
                out.push(String(/^.$/.test(supp)) + "," + String(/^..$/.test(supp)) + "," + String(/^.$/s.test(supp)) + "," + String(/^..$/s.test(supp)));

                // 3. Unicode property escapes on PUA (U+E000) & /v Emoji_Keycap_Sequence
                out.push(String(/\\p{Private_Use}/u.test("\\uE000")) + "," + String(/\\p{Letter}/u.test("\\uE000")));
                out.push(String(/^[\\p{Emoji_Keycap_Sequence}--\\q{0|2|4|9\\uFE0F\\u20E3}]+$/v.test("#\\uFE0F\\u20E3")));
                out.push(String(/^[\\p{Emoji_Keycap_Sequence}&&\\q{0|2|4|9\\uFE0F\\u20E3}]+$/v.test("9\\uFE0F\\u20E3")));

                // 4. Optional call this preservation (including parenthesized chains & super)
                const obj = { _v: 42, get() { return this._v; } };
                out.push([obj?.get(), (obj?.get)(), obj.get?.(), (obj.get)?.(), obj?.get?.(), (obj?.get)?.()].join(","));
                class Base { who() { return this.tag; } }
                class Sub extends Base {
                    constructor() { super(); this.tag = "sub"; }
                    callSuper() { return super.who?.(); }
                }
                out.push(new Sub().callSuper());

                // 5. Prefix ++/-- precedence before ** and ** evaluation order
                let base = 4;
                const p1 = --base ** 2; // (--4) ** 2 === 9
                const p2 = ++base ** 2; // (++3) ** 2 === 16
                let trace = "";
                try {
                    ({ valueOf() { trace += "L"; return Symbol(); } }) ** ({ valueOf() { trace += "R"; return 2; } });
                } catch (e) {
                    trace += e.name;
                }
                out.push(p1 + "," + p2 + "," + trace);

                // 6. yield in template literal + yield* verbatim forwarding & 1-arg next(undefined)
                function* gTpl() { return `a${ yield }b`; }
                const itT = gTpl();
                const tStep1 = itT.next();
                const tStep2 = itT.next("X");
                let nextArgsLen = -1;
                const customIter = {
                    [Symbol.iterator]() {
                        let i = 0;
                        const items = [{ value: 11 }, { value: 99, done: true }];
                        return {
                            next() {
                                if (i === 0) nextArgsLen = arguments.length;
                                return items[i++];
                            }
                        };
                    }
                };
                function* gStar() { return yield* customIter; }
                const itS = gStar();
                const s1 = itS.next(123);
                const s2 = itS.next();
                out.push([String(tStep1.value), tStep2.value, nextArgsLen, s1.value, String(s1.done), s2.value, s2.done].join(","));

                // 7. #field in yield / await
                class PrivBox {
                    #x = 1;
                    *genCheck(o) { return #x in (yield o); }
                    async asyncCheck(p) { return #x in (await p); }
                }
                const pb = new PrivBox();
                const gPriv = pb.genCheck(pb);
                const gp1 = gPriv.next();
                const gp2 = gPriv.next(pb);
                out.push(String(gp1.value === pb) + "," + String(gp2.value));

                return out.join(" | ");
            })();
            """

        let expected = "aabb,undefined,b,b | ok | false,true,false,true | true,false | true | true | 42,42,42,42,42,42 | sub | 9,16,LTypeError | undefined,aXb,1,11,undefined,99,true | true,true"

        let ivm = JSVM()
        #expect(ivm.readString(try ivm.evaluate(src)) == expected)

        let avm = JSVM()
        let aot = try avm.evaluateAOT(src, ubsan: true)
        #expect(avm.readString(aot.result) == expected)
        withExtendedLifetime(aot.library) {}

        let svm = JSVM(nurseryBytes: 32_768, oldSemiSpaceBytes: 2_097_152)
        svm.heap.gcStress = true
        #expect(svm.readString(try svm.evaluate(src)) == expected)
    }

    @Test("Cross-thread SharedArrayBuffer sharing and Atomics.wait / Atomics.notify")
    func testMultiThreadedSharedArrayBufferAtomics() throws {
        let mainVM = JSVM()
        let sabVal = try mainVM.evaluate("const sab = new SharedArrayBuffer(16); sab;")
        let box = try #require(mainVM.extractSharedBufferBox(sabVal))

        let finished = DispatchGroup()
        finished.enter()
        let workerOutcome = ChamoisLock<String?>(initialState: nil)

        let thread = Thread {
            defer { finished.leave() }
            let workerVM = JSVM(nurseryBytes: 512 * 1024, oldSemiSpaceBytes: 4 * 1024 * 1024)
            do {
                let workerSab = try workerVM.wrapSharedBufferBox(box)
                try workerVM.setGlobal("sharedBuf", workerSab)
                let res = try workerVM.evaluate("""
                    const view = new Int32Array(sharedBuf);
                    Atomics.store(view, 1, 1); // signal ready
                    const status = Atomics.wait(view, 0, 0, 5000);
                    const val = Atomics.load(view, 2);
                    status + ":" + val;
                    """)
                let str = workerVM.readString(res)
                workerOutcome.withLock { $0 = str }
            } catch {
                workerOutcome.withLock { $0 = "error:\(error)" }
            }
        }
        thread.start()

        // Spin briefly until worker marks view[1] == 1, then publish payload in view[2] and wake view[0]
        let woken = try mainVM.evaluate("""
            const view = new Int32Array(sab);
            while (Atomics.load(view, 1) !== 1) {}
            Atomics.store(view, 2, 77);
            let n = 0;
            while (n === 0) { n = Atomics.notify(view, 0, 1); }
            n;
            """)
        finished.wait()

        #expect(woken == .number(1))
        #expect(workerOutcome.withLock { $0 } == "ok:77")
    }

    @Test("REPL inspection helpers: globalLexicalNames, getGlobalLexical, and inspectPromiseState")
    func testREPLHostHelpers() throws {
        let vm = JSVM()
        _ = try vm.evaluate("const alpha = 42; let beta = 'hi'; var gamma = 99;")
        let lexNames = vm.globalLexicalNames()
        #expect(lexNames.contains("alpha"))
        #expect(lexNames.contains("beta"))
        #expect(!lexNames.contains("gamma"))
        #expect(vm.getGlobalLexical("alpha") == .number(42))
        #expect(vm.readString(vm.getGlobalLexical("beta") ?? .undefined) == "hi")
        #expect(vm.getGlobalLexical("gamma") == nil)

        let pPending = try vm.evaluate("new Promise(() => {})")
        let pFulfilled = try vm.evaluate("Promise.resolve(123)")
        let pRejected = try vm.evaluate("const r = Promise.reject('err'); r.catch(() => {}); r;")
        let nonPromise = try vm.evaluate("({ a: 1 })")

        let sPending = try #require(vm.inspectPromiseState(pPending))
        #expect(sPending.state == 0)
        let sFulfilled = try #require(vm.inspectPromiseState(pFulfilled))
        #expect(sFulfilled.state == 1)
        #expect(sFulfilled.value == .number(123))
        let sRejected = try #require(vm.inspectPromiseState(pRejected))
        #expect(sRejected.state == 2)
        #expect(vm.readString(sRejected.value) == "err")
        #expect(vm.inspectPromiseState(nonPromise) == nil)
    }

    @Test("ClangAOTDriver resolves DispatchABI.h from env, standalone binary layouts, symlinks, and source fallback")
    func testAOTABIIncludeResolution() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("chamois-abi-res-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: root) }

        let fakeSource = "/nonexistent/repo/Sources/ChamoisAOT/ClangAOTDriver.swift"

        // 1. Explicit env override takes precedence
        let envResolved = ClangAOTDriver.resolveABIIncludePath(
            environment: ["CHAMOIS_ABI_INCLUDE": "/custom/abi/include"],
            executableURL: root.appendingPathComponent("bin/chamois"),
            sourceFilePath: fakeSource
        )
        #expect(envResolved == "/custom/abi/include")

        // 2. Packaged <exeDir>/../include (npm / release tarball / Homebrew), accessed via symlink
        let npmPkg = root.appendingPathComponent("npm-pkg", isDirectory: true)
        let npmBinDir = npmPkg.appendingPathComponent("bin", isDirectory: true)
        let npmIncDir = npmPkg.appendingPathComponent("include", isDirectory: true)
        try fm.createDirectory(at: npmBinDir, withIntermediateDirectories: true)
        try fm.createDirectory(at: npmIncDir, withIntermediateDirectories: true)
        let npmBin = npmBinDir.appendingPathComponent("chamois")
        try Data().write(to: npmBin)
        try Data().write(to: npmIncDir.appendingPathComponent("DispatchABI.h"))

        let symlinkDir = root.appendingPathComponent("symlinks", isDirectory: true)
        try fm.createDirectory(at: symlinkDir, withIntermediateDirectories: true)
        let symlinkBin = symlinkDir.appendingPathComponent("chamois")
        try fm.createSymbolicLink(at: symlinkBin, withDestinationURL: npmBin)

        let npmResolved = ClangAOTDriver.resolveABIIncludePath(
            environment: [:],
            executableURL: symlinkBin,
            sourceFilePath: fakeSource
        )
        #expect(npmResolved == npmIncDir.resolvingSymlinksInPath().path)

        // 3. Flat bundle <exeDir>/include
        let flatDir = root.appendingPathComponent("flat", isDirectory: true)
        let flatIncDir = flatDir.appendingPathComponent("include", isDirectory: true)
        try fm.createDirectory(at: flatIncDir, withIntermediateDirectories: true)
        let flatBin = flatDir.appendingPathComponent("chamois")
        try Data().write(to: flatBin)
        try Data().write(to: flatIncDir.appendingPathComponent("DispatchABI.h"))

        let flatResolved = ClangAOTDriver.resolveABIIncludePath(
            environment: [:],
            executableURL: flatBin,
            sourceFilePath: fakeSource
        )
        #expect(flatResolved == flatIncDir.resolvingSymlinksInPath().path)

        // 4. Share layout <exeDir>/../share/chamois/include
        let shareRoot = root.appendingPathComponent("prefix", isDirectory: true)
        let shareBinDir = shareRoot.appendingPathComponent("bin", isDirectory: true)
        let shareIncDir = shareRoot.appendingPathComponent("share/chamois/include", isDirectory: true)
        try fm.createDirectory(at: shareBinDir, withIntermediateDirectories: true)
        try fm.createDirectory(at: shareIncDir, withIntermediateDirectories: true)
        let shareBin = shareBinDir.appendingPathComponent("chamois")
        try Data().write(to: shareBin)
        try Data().write(to: shareIncDir.appendingPathComponent("DispatchABI.h"))

        let shareResolved = ClangAOTDriver.resolveABIIncludePath(
            environment: [:],
            executableURL: shareBin,
            sourceFilePath: fakeSource
        )
        #expect(shareResolved == shareIncDir.resolvingSymlinksInPath().path)

        // 5. Fallback to compile-time source path when no packaged headers exist
        let bareDir = root.appendingPathComponent("bare", isDirectory: true)
        try fm.createDirectory(at: bareDir, withIntermediateDirectories: true)
        let bareBin = bareDir.appendingPathComponent("chamois")
        try Data().write(to: bareBin)

        let fallbackResolved = ClangAOTDriver.resolveABIIncludePath(
            environment: [:],
            executableURL: bareBin,
            sourceFilePath: fakeSource
        )
        #expect(fallbackResolved == "/nonexistent/repo/Sources/CChamoisABI/include")
    }

    @Test("Intl built-ins (Locale, NumberFormat, DateTimeFormat, Collator, PluralRules, Segmenter, ListFormat, RelativeTimeFormat, DisplayNames) pass interpreter, AOT UBSan, and gcStress")
    func testIntlBuiltins() throws {
        let source = """
            (function() {
                const canon = Intl.getCanonicalLocales(["EN-us", "pl-pl", "en-US"]);
                if (canon.length !== 2 || canon[0] !== "en-US" || canon[1] !== "pl-PL") return "canon:" + canon.join(",");

                const tz = Intl.supportedValuesOf("timeZone");
                if (!tz.includes("UTC") || !tz.includes("Europe/Warsaw")) return "tz";

                const loc = new Intl.Locale("pl-PL", { hourCycle: "h23", firstDayOfWeek: "mon" });
                if (loc.language !== "pl" || loc.region !== "PL" || loc.hourCycle !== "h23") return "loc";
                if (loc.maximize().script !== "Latn") return "loc-max";
                if (loc.getTextInfo().direction !== "ltr") return "loc-dir";
                if (loc.getWeekInfo().firstDay !== 1) return "loc-week";

                const nf = new Intl.NumberFormat("en-US", { style: "currency", currency: "USD" });
                const detachedFormat = nf.format;
                if (nf.format !== detachedFormat) return "nf-bound";
                if (detachedFormat(1234.5) !== "$1,234.50") return "nf:" + detachedFormat(1234.5);
                if (detachedFormat(-Infinity) !== "-$∞" && detachedFormat(-Infinity) !== "-$\u{221E}") return "nf-inf:" + detachedFormat(-Infinity);
                const nfParts = nf.formatToParts(42.5);
                if (!nfParts.some(p => p.type === "currency" && p.value === "$")) return "nf-parts";

                const dtf = new Intl.DateTimeFormat("en-US", { timeZone: "UTC", year: "numeric", month: "2-digit", day: "2-digit" });
                const d = new Date(Date.UTC(2026, 0, 15, 12, 30, 0));
                const dStr = dtf.format(d);
                if (!dStr.includes("2026") || !dStr.includes("15")) return "dtf:" + dStr;
                const dParts = dtf.formatToParts(d);
                if (!dParts.some(p => p.type === "year" && p.value === "2026")) return "dtf-parts";

                const col = new Intl.Collator("en-US", { sensitivity: "base", numeric: true });
                if (col.compare("café", "CAFE") !== 0) return "col-base";
                if (!(col.compare("item2", "item10") < 0)) return "col-num";

                const prEn = new Intl.PluralRules("en-US", { type: "ordinal" });
                if (prEn.select(1) !== "one" || prEn.select(2) !== "two" || prEn.select(3) !== "few" || prEn.select(4) !== "other") return "pr-ord";
                const prPl = new Intl.PluralRules("pl-PL");
                if (prPl.select(1) !== "one" || prPl.select(2) !== "few" || prPl.select(5) !== "many") return "pr-pl";

                const seg = new Intl.Segmenter("en", { granularity: "word" });
                const words = Array.from(seg.segment("Hello, world! 👋")).filter(s => s.isWordLike).map(s => s.segment);
                if (words.join("|") !== "Hello|world") return "seg-word:" + words.join("|");
                const gSeg = new Intl.Segmenter("en", { granularity: "grapheme" });
                const gs = gSeg.segment("a👨‍👩‍👧‍👦b");
                if (Array.from(gs).length !== 3) return "seg-grapheme:" + Array.from(gs).length;
                if (gs.containing(1).index !== 1) return "seg-containing";

                const lf = new Intl.ListFormat("en-US", { style: "long", type: "conjunction" });
                if (lf.format(["a", "b", "c"]) !== "a, b, and c") return "lf:" + lf.format(["a", "b", "c"]);

                const rtf = new Intl.RelativeTimeFormat("en-US", { numeric: "auto" });
                if (rtf.format(-1, "day").toLowerCase() !== "yesterday") return "rtf:" + rtf.format(-1, "day");

                const dn = new Intl.DisplayNames(["en-US"], { type: "region" });
                if (dn.of("PL") !== "Poland") return "dn:" + dn.of("PL");

                if ((1234567n).toLocaleString("en-US") !== "1,234,567") return "bi-loc";
                if ((9876.5).toLocaleString("en-US") !== "9,876.5") return "num-loc";
                if ("I".toLocaleLowerCase("tr") !== "ı") return "tr-lower:" + "I".toLocaleLowerCase("tr");
                if ("a".localeCompare("b", "en-US") >= 0) return "str-cmp";

                return "ok";
            })();
            """

        let installEvalHandler: (JSVM) -> Void = { targetVm in
            targetVm.evalSourceHandler = { vm, src in
                let mod = try JSCompiler.compileEval(src, moduleName: "<ShadowRealm>", context: EvalCompileContext(isDirect: false, isGlobalVarEnv: true))
                let loaded = try vm.loadModule(mod)
                return try vm.runEval(loaded, thisVal: .object(vm.globalObject), envObj: .undefined)
            }
        }

        // 1. Interpreter
        let vm = JSVM()
        installEvalHandler(vm)
        let interpRes = try vm.evaluate(source)
        #expect(vm.readString(interpRes) == "ok")

        // 2. AOT + UBSan
        let aotVm = JSVM()
        installEvalHandler(aotVm)
        let (aotRes, aotLib) = try aotVm.evaluateAOT(source, ubsan: true)
        _ = aotLib
        #expect(aotVm.readString(aotRes) == "ok")

        // 3. gcStress = true
        let stressVm = JSVM()
        installEvalHandler(stressVm)
        stressVm.heap.gcStress = true
        let stressRes = try stressVm.evaluate(source)
        #expect(stressVm.readString(stressRes) == "ok")
    }

    @Test("CPU Profiler emits valid .cpuprofile JSON, ranks hot functions, builds PGO AOT masks, and supports live debug hooks")
    func testCPUProfilerAndDebugHooks() throws {
        let source = """
            function coldHelper(x) {
                return x + 1;
            }
            function hotLoop(n) {
                let s = 0;
                for (let i = 0; i < n; i++) {
                    s += (i * 3) & 255;
                }
                return s;
            }
            function runWork() {
                let acc = coldHelper(10);
                for (let k = 0; k < 4; k++) {
                    acc += hotLoop(20000);
                }
                return acc;
            }
            runWork();
            """

        let vm = JSVM()
        vm.startCPUProfile(samplingIntervalUs: 100)
        let interpVal = try vm.evaluate(source, moduleName: "bench.js")
        let report = vm.stopCPUProfile()

        // Verify valid V8 .cpuprofile JSON structure
        let jsonData = try report.profile.toJSONData()
        let parsed = try #require(try JSONSerialization.jsonObject(with: jsonData) as? [String: Any])
        let nodes = try #require(parsed["nodes"] as? [[String: Any]])
        let samples = try #require(parsed["samples"] as? [Int])
        let deltas = try #require(parsed["timeDeltas"] as? [Int])
        #expect(!nodes.isEmpty)
        #expect(!samples.isEmpty)
        #expect(samples.count == deltas.count)
        #expect(report.durationNs > 0)

        // Verify hotLoop is ranked and recommended for PGO AOT
        let hotEntry = try #require(report.hotFunctions.first { $0.functionName == "hotLoop" })
        #expect(hotEntry.calls == 4)
        #expect(hotEntry.loopBackEdges >= 80_000)
        #expect(hotEntry.aotRecommended)

        // Verify PGO-guided selective AOT mask matches interpreter under UBSan
        let bc = try JSCompiler.compile(source, moduleName: "bench.js")
        let pgoMask = report.buildPGOCompileMask(for: bc, sourceURL: "bench.js")
        #expect(pgoMask.contains(true))
        let aotVm = JSVM()
        let (aotVal, aotLib) = try aotVm.evaluateAOT(source, moduleName: "bench.js", compileMask: pgoMask, ubsan: true)
        _ = aotLib
        #expect(aotVal == interpVal)

        // Verify live debugger hook + captureCallFrames under gcStress
        let dbgVm = JSVM()
        dbgVm.heap.gcStress = true
        var observedHotLoopCall = false
        var maxStackDepth = 0
        dbgVm.onDebugEvent = { vm, kind, _, _ in
            if kind == .call {
                let frames = vm.captureCallFrames()
                maxStackDepth = max(maxStackDepth, frames.count)
                if frames.first?.functionName == "hotLoop" {
                    observedHotLoopCall = true
                }
            }
            return true
        }
        dbgVm.setDebuggerEnabled(true)
        let dbgRes = try dbgVm.evaluate("function hotLoop(n) { let s = 0; for (let i = 0; i < n; i++) s += i; return s; } hotLoop(50);")
        dbgVm.setDebuggerEnabled(false)
        #expect(dbgRes == .number(1225))
        #expect(observedHotLoopCall)
        #expect(maxStackDepth >= 2)
    }

    @Test("Intl extended APIs (resolvedOptions, formatRangeToParts, Locale info, Date/Array/TypedArray toLocale*, ShadowRealm) pass interpreter, AOT UBSan, and gcStress")
    func testIntlExtendedAndShadowRealm() throws {
        let source = """
            (function() {
                // 1. Intl.Locale ES2025 Locale Info methods + minimize/maximize
                const loc = new Intl.Locale("en-Latn-US-u-ca-gregory-hc-h12-nu-latn");
                if (loc.minimize().baseName !== "en") return "loc-min:" + loc.minimize().baseName;
                if (loc.getCalendars()[0] !== "gregory") return "loc-cals";
                if (!Array.isArray(loc.getCollations()) || loc.getCollations().length === 0) return "loc-cols";
                if (loc.getHourCycles()[0] !== "h12") return "loc-hc";
                if (loc.getNumberingSystems()[0] !== "latn") return "loc-nu";
                const tzs = loc.getTimeZones();
                if (!Array.isArray(tzs) || tzs.length === 0) return "loc-tz";
                const arLoc = new Intl.Locale("ar-EG");
                if (arLoc.getTextInfo().direction !== "rtl") return "loc-rtl";
                const wi = loc.getWeekInfo();
                if (wi.firstDay !== 7 || !Array.isArray(wi.weekend)) return "loc-wi";

                // 2. resolvedOptions() across all 8 formatters
                const nf = new Intl.NumberFormat("en-US", { style: "currency", currency: "EUR", minimumFractionDigits: 2 });
                const nfOpt = nf.resolvedOptions();
                if (nfOpt.locale !== "en-US" || nfOpt.style !== "currency" || nfOpt.currency !== "EUR" || nfOpt.minimumFractionDigits !== 2) return "nf-opt";
                const nfRange = nf.formatRange(10, 20);
                if (!nfRange.includes("10") || !nfRange.includes("20")) return "nf-range:" + nfRange;
                const nfRangeParts = nf.formatRangeToParts(10, 20);
                if (!nfRangeParts.some(p => p.source === "startRange") || !nfRangeParts.some(p => p.source === "endRange")) return "nf-range-parts";

                const dtf = new Intl.DateTimeFormat("en-US", { timeZone: "UTC", year: "numeric", month: "short", day: "numeric" });
                const dtfOpt = dtf.resolvedOptions();
                if (dtfOpt.timeZone !== "UTC" || dtfOpt.year !== "numeric" || dtfOpt.month !== "short") return "dtf-opt";
                const d1 = Date.UTC(2026, 0, 10, 12, 0, 0);
                const d2 = Date.UTC(2026, 0, 20, 12, 0, 0);
                const dRange = dtf.formatRange(d1, d2);
                if (!dRange.includes("10") || !dRange.includes("20")) return "dtf-range:" + dRange;
                const dRangeParts = dtf.formatRangeToParts(d1, d2);
                if (!dRangeParts.some(p => p.source === "startRange") || !dRangeParts.some(p => p.source === "endRange")) return "dtf-range-parts";

                const col = new Intl.Collator("en-US", { usage: "search", sensitivity: "accent", numeric: true });
                const colOpt = col.resolvedOptions();
                if (colOpt.usage !== "search" || colOpt.sensitivity !== "accent" || colOpt.numeric !== true) return "col-opt";

                const pr = new Intl.PluralRules("en-US", { type: "ordinal" });
                const prOpt = pr.resolvedOptions();
                if (prOpt.type !== "ordinal" || !prOpt.pluralCategories.includes("one")) return "pr-opt";

                const seg = new Intl.Segmenter("en-US", { granularity: "word" });
                const segOpt = seg.resolvedOptions();
                if (segOpt.granularity !== "word") return "seg-opt";

                const lf = new Intl.ListFormat("en-US", { type: "disjunction", style: "short" });
                const lfOpt = lf.resolvedOptions();
                if (lfOpt.type !== "disjunction" || lfOpt.style !== "short") return "lf-opt";
                const lfParts = lf.formatToParts(["x", "y"]);
                if (!lfParts.some(p => p.type === "element" && p.value === "x")) return "lf-parts";

                const rtf = new Intl.RelativeTimeFormat("en-US", { style: "short", numeric: "always" });
                const rtfOpt = rtf.resolvedOptions();
                if (rtfOpt.style !== "short" || rtfOpt.numeric !== "always") return "rtf-opt";
                const rtfParts = rtf.formatToParts(3, "day");
                if (!rtfParts.some(p => p.type === "integer" && p.value === "3" && p.unit === "day")) return "rtf-parts";

                const dn = new Intl.DisplayNames(["en-US"], { type: "currency", style: "long", fallback: "none" });
                const dnOpt = dn.resolvedOptions();
                if (dnOpt.type !== "currency" || dnOpt.style !== "long" || dnOpt.fallback !== "none") return "dn-opt";
                if (dn.of("USD") !== "US Dollar") return "dn-usd:" + dn.of("USD");

                // 3. supportedLocalesOf across constructors
                for (const Ctor of [Intl.NumberFormat, Intl.DateTimeFormat, Intl.Collator, Intl.PluralRules, Intl.Segmenter, Intl.ListFormat, Intl.RelativeTimeFormat, Intl.DisplayNames]) {
                    const sup = Ctor.supportedLocalesOf(["en-US", "pl-PL"]);
                    if (sup.length < 1 || sup[0] !== "en-US") return "sup:" + Ctor.name;
                }

                // 4. Prototype locale hooks (Date, Array, TypedArray, String)
                const dt = new Date(Date.UTC(2026, 5, 15, 14, 30, 0));
                if (!dt.toLocaleDateString("en-US", { timeZone: "UTC", year: "numeric" }).includes("2026")) return "date-loc-d";
                if (!dt.toLocaleTimeString("en-US", { timeZone: "UTC", hour: "2-digit", minute: "2-digit", hour12: false }).includes("30")) return "date-loc-t";
                if ([1000, 2000].toLocaleString("en-US") !== "1,000,2,000") return "arr-loc:" + [1000, 2000].toLocaleString("en-US");
                const f64 = new Float64Array([1500.5, 2500.5]);
                if (f64.toLocaleString("en-US") !== "1,500.5,2,500.5") return "ta-loc:" + f64.toLocaleString("en-US");
                if ("i".toLocaleUpperCase("tr") !== "İ") return "tr-upper:" + "i".toLocaleUpperCase("tr");

                // 5. ShadowRealm isolation with Intl
                const realm = new ShadowRealm();
                const realmOut = realm.evaluate('new Intl.NumberFormat("en-US", { style: "currency", currency: "USD" }).format(99.5)');
                if (realmOut !== "$99.50") return "realm:" + realmOut;

                return "ok";
            })();
            """

        let installEvalHandler: (JSVM) -> Void = { targetVm in
            targetVm.evalSourceHandler = { vm, src in
                let mod = try JSCompiler.compileEval(src, moduleName: "<ShadowRealm>", context: EvalCompileContext(isDirect: false, isGlobalVarEnv: true))
                let loaded = try vm.loadModule(mod)
                return try vm.runEval(loaded, thisVal: .object(vm.globalObject), envObj: .undefined)
            }
        }

        // 1. Interpreter
        let vm = JSVM()
        installEvalHandler(vm)
        let interpRes = try vm.evaluate(source)
        #expect(vm.readString(interpRes) == "ok")

        // 2. AOT + UBSan
        let aotVm = JSVM()
        installEvalHandler(aotVm)
        let (aotRes, aotLib) = try aotVm.evaluateAOT(source, ubsan: true)
        _ = aotLib
        #expect(aotVm.readString(aotRes) == "ok")

        // 3. gcStress = true
        let stressVm = JSVM()
        installEvalHandler(stressVm)
        stressVm.heap.gcStress = true
        let stressRes = try stressVm.evaluate(source)
        #expect(stressVm.readString(stressRes) == "ok")
    }

    private static func repoRootURL() -> URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
    }

    static var executableExtension: String {
        #if os(Windows)
        return ".exe"
        #else
        return ""
        #endif
    }

    static func builtChamoisCLIURL() -> URL? {
        let fm = FileManager.default
        let binName = "chamois" + executableExtension
        func isValidBin(_ url: URL) -> Bool {
            #if os(Windows)
            return fm.fileExists(atPath: url.path)
            #else
            return fm.isExecutableFile(atPath: url.path)
            #endif
        }
        if let curExe = ChamoisPlatform.currentExecutablePath(), !curExe.isEmpty {
            let exeDir = URL(fileURLWithPath: curExe).deletingLastPathComponent()
            let sibling = exeDir.appendingPathComponent(binName)
            if isValidBin(sibling) { return sibling }
            let parentSibling = exeDir.deletingLastPathComponent().appendingPathComponent(binName)
            if isValidBin(parentSibling) { return parentSibling }
        }
        if let xctestDir = Bundle.allBundles
            .first(where: { $0.bundlePath.hasSuffix(".xctest") })?
            .bundleURL.deletingLastPathComponent()
        {
            let sibling = xctestDir.appendingPathComponent(binName)
            if isValidBin(sibling) {
                return sibling
            }
        }
        let root = repoRootURL()
        let candidates = [
            root.appendingPathComponent(".build/out/Products/Debug/\(binName)"),
            root.appendingPathComponent(".build/debug/\(binName)"),
            root.appendingPathComponent(".build/out/Products/Release/\(binName)"),
            root.appendingPathComponent(".build/release/\(binName)"),
        ]
        return candidates.first { isValidBin($0) }
    }

    static func writeTextFile(_ content: String, to url: URL) throws {
        let data = Data(content.utf8)
        var lastError: Error?
        for attempt in 0..<8 {
            do {
                try data.write(to: url, options: [])
                return
            } catch {
                lastError = error
                if attempt < 7 {
                    ChamoisPlatform.sleepMicroseconds(25_000)
                }
            }
        }
        throw lastError!
    }

    static func removeTree(_ url: URL) throws {
        let fm = FileManager.default
        var lastError: Error?
        for attempt in 0..<10 {
            do {
                try fm.removeItem(at: url)
                return
            } catch {
                lastError = error
                if !fm.fileExists(atPath: url.path) { return }
                if attempt < 9 {
                    ChamoisPlatform.sleepMicroseconds(50_000)
                }
            }
        }
        throw lastError!
    }

    static func runCLI(
        _ executable: URL,
        arguments: [String],
        cwd: URL? = nil,
        envOverrides: [String: String] = [:]
    ) throws -> (exitCode: Int32, stdout: String, stderr: String) {
        let proc = Process()
        proc.executableURL = executable
        proc.arguments = arguments
        if let cwd {
            proc.currentDirectoryURL = cwd
        }
        var env = ProcessInfo.processInfo.environment
        for (k, v) in envOverrides {
            env[k] = v
        }
        proc.environment = env

        let outPipe = Pipe()
        let errPipe = Pipe()
        proc.standardOutput = outPipe
        proc.standardError = errPipe

        try proc.run()
        let outData = outPipe.fileHandleForReading.readDataToEndOfFile()
        let errData = errPipe.fileHandleForReading.readDataToEndOfFile()
        proc.waitUntilExit()

        return (
            proc.terminationStatus,
            String(decoding: outData, as: UTF8.self),
            String(decoding: errData, as: UTF8.self)
        )
    }

    @Test("chamois build produces signed standalone arm64 executables for TS bytecode, --aot, Intl, and multi-file ESM")
    func testStandaloneBinaryBuilderE2E() throws {
        let chamoisBin = try #require(Self.builtChamoisCLIURL())
        let fm = FileManager.default
        let tmp = fm.temporaryDirectory.appendingPathComponent("chamois-standalone-e2e-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: tmp, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: tmp) }

        let abiInclude = Self.repoRootURL().appendingPathComponent("Sources/CChamoisABI/include").path

        // 1. Single-file TS + Intl + Chamois.args + process.argv (bytecode standalone)
        let singleSrc = tmp.appendingPathComponent("intl_cli.ts")
        let singleOut = tmp.appendingPathComponent("intl_cli_bin" + Self.executableExtension)
        try """
        const nf = new Intl.NumberFormat("en-US", { style: "currency", currency: "USD" });
        const lf = new Intl.ListFormat("en-US", { style: "long", type: "conjunction" });
        console.log(
            Chamois.isStandalone,
            nf.format(1234.5),
            lf.format(Chamois.args),
            process.argv.slice(2).join("+")
        );
        """.write(to: singleSrc, atomically: false, encoding: .utf8)

        let build1 = try Self.runCLI(chamoisBin, arguments: ["build", singleSrc.path, "-o", singleOut.path], cwd: tmp)
        #expect(build1.exitCode == 0, "stderr: \(build1.stderr)")

        #if os(macOS)
        let cs1 = try Self.runCLI(URL(fileURLWithPath: "/usr/bin/codesign"), arguments: ["--verify", "--strict", singleOut.path])
        #expect(cs1.exitCode == 0, "codesign verify failed: \(cs1.stderr)")
        #endif

        let run1 = try Self.runCLI(singleOut, arguments: ["alpha", "beta", "gamma"], cwd: tmp)
        #expect(run1.exitCode == 0, "stderr: \(run1.stderr)")
        #expect(run1.stdout.trimmingCharacters(in: .whitespacesAndNewlines) == "true $1,234.50 alpha, beta, and gamma alpha+beta+gamma")

        // 2. Single-file TS with --aot embedded native library (runs from isolated dir without repo headers)
        let aotSrc = tmp.appendingPathComponent("aot_cli.ts")
        let aotOut = tmp.appendingPathComponent("aot_cli_bin" + Self.executableExtension)
        try """
        function sumSq(n: number): number {
            let acc = 0;
            for (let i = 1; i <= n; i++) acc += i * i;
            return acc;
        }
        const n = Number(Chamois.args[0] || "10");
        console.log("aot:" + sumSq(n));
        """.write(to: aotSrc, atomically: false, encoding: .utf8)

        let build2 = try Self.runCLI(
            chamoisBin,
            arguments: ["build", aotSrc.path, "-o", aotOut.path, "--aot"],
            cwd: tmp,
            envOverrides: ["CHAMOIS_ABI_INCLUDE": abiInclude]
        )
        #expect(build2.exitCode == 0, "stderr: \(build2.stderr)")

        #if os(macOS)
        let cs2 = try Self.runCLI(URL(fileURLWithPath: "/usr/bin/codesign"), arguments: ["--verify", "--strict", aotOut.path])
        #expect(cs2.exitCode == 0, "codesign verify failed: \(cs2.stderr)")
        #endif

        let run2 = try Self.runCLI(aotOut, arguments: ["20"], cwd: tmp)
        #expect(run2.exitCode == 0, "stderr: \(run2.stderr)")
        #expect(run2.stdout.trimmingCharacters(in: .whitespacesAndNewlines) == "aot:2870")

        // 3. Multi-file ES module graph (static import + JSON import + dynamic import() + top-level await)
        let esmDir = tmp.appendingPathComponent("esm", isDirectory: true)
        try fm.createDirectory(at: esmDir, withIntermediateDirectories: true)
        try """
        export function double(x: number): number { return x * 2; }
        """.write(to: esmDir.appendingPathComponent("math.ts"), atomically: false, encoding: .utf8)
        try """
        export const bonus: number = 7;
        """.write(to: esmDir.appendingPathComponent("lazy.ts"), atomically: false, encoding: .utf8)
        try """
        { "base": 15 }
        """.write(to: esmDir.appendingPathComponent("config.json"), atomically: false, encoding: .utf8)
        let esmMain = esmDir.appendingPathComponent("main.ts")
        try """
        import { double } from "./math.ts";
        import cfg from "./config.json";
        const lazy = await import("./lazy.ts");
        console.log("esm:" + (double(cfg.base) + lazy.bonus));
        """.write(to: esmMain, atomically: false, encoding: .utf8)

        let esmOut = tmp.appendingPathComponent("esm_cli_bin" + Self.executableExtension)
        let build3 = try Self.runCLI(chamoisBin, arguments: ["build", esmMain.path, "-o", esmOut.path], cwd: tmp)
        #expect(build3.exitCode == 0, "stderr: \(build3.stderr)")

        // Remove source files before executing to prove zero external source dependency
        try fm.removeItem(at: esmDir)
        let run3 = try Self.runCLI(esmOut, arguments: [], cwd: tmp)
        #expect(run3.exitCode == 0, "stderr: \(run3.stderr)")
        #expect(run3.stdout.trimmingCharacters(in: .whitespacesAndNewlines) == "esm:37")
    }

    @Test("chamois --profile and --profile-out emit valid V8 .cpuprofile JSON and hot-function summary")
    func testCLIProfileFlagAndCPUProfileOutput() throws {
        let chamoisBin = try #require(Self.builtChamoisCLIURL())
        let fm = FileManager.default
        let tmp = fm.temporaryDirectory.appendingPathComponent("chamois-prof-e2e-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: tmp, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: tmp) }

        let profFile = tmp.appendingPathComponent("out.cpuprofile")
        let script = """
        function hotKernel(n) {
            let s = 0;
            for (let i = 0; i < n; i++) s += (i * 7) & 1023;
            return s;
        }
        console.log(hotKernel(50000));
        """

        let res = try Self.runCLI(
            chamoisBin,
            arguments: ["--profile", "--profile-out", profFile.path, "-e", script],
            cwd: tmp
        )
        #expect(res.exitCode == 0, "stderr: \(res.stderr)")
        #expect(res.stderr.contains("Chamois CPU Profile Summary"))
        #expect(res.stderr.contains("hotKernel"))
        #expect(res.stderr.contains("HOT AOT"))

        let data = try Data(contentsOf: profFile)
        let obj = try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        let nodes = try #require(obj["nodes"] as? [[String: Any]])
        let samples = try #require(obj["samples"] as? [Int])
        let deltas = try #require(obj["timeDeltas"] as? [Int])
        #expect(nodes.count >= 2)
        #expect(!samples.isEmpty)
        #expect(samples.count == deltas.count)
        let fnNames = nodes.compactMap { ($0["callFrame"] as? [String: Any])?["functionName"] as? String }
        #expect(fnNames.contains("hotKernel"))
    }

    @Test("chamois --inspect-brk serves HTTP /json endpoints and live CDP WebSocket sessions (Runtime, Debugger, Profiler, HeapProfiler)")
    func testCDPInspectorE2E() async throws {
        let chamoisBin = try #require(Self.builtChamoisCLIURL())
        let fm = FileManager.default
        let tmp = fm.temporaryDirectory.appendingPathComponent("chamois-cdp-e2e-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: tmp, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: tmp) }

        let scriptURL = tmp.appendingPathComponent("target.js")
        try """
        function inner(x) {
            return x * 2 + 1;
        }
        function outer(n) {
            let acc = 0;
            for (let i = 0; i < n; i++) acc += inner(i);
            return acc;
        }
        globalThis.cdpFinal = outer(200);
        """.write(to: scriptURL, atomically: false, encoding: .utf8)

        let proc = Process()
        proc.executableURL = chamoisBin
        proc.arguments = ["--inspect-brk=127.0.0.1:0", scriptURL.path]
        let outPipe = Pipe()
        let errPipe = Pipe()
        proc.standardOutput = outPipe
        proc.standardError = errPipe

        // Drain stdout/stderr asynchronously and capture the announced ws:// URL
        final class StderrCapture: @unchecked Sendable {
            private let lock = NSLock()
            private var text = ""
            func append(_ data: Data) {
                guard !data.isEmpty, let chunk = String(data: data, encoding: .utf8) else { return }
                lock.lock()
                text += chunk
                lock.unlock()
            }
            func webSocketURLString() -> String? {
                lock.lock()
                defer { lock.unlock() }
                for line in text.split(separator: "\n") {
                    if let range = line.range(of: "Debugger listening on ") {
                        return String(line[range.upperBound...]).trimmingCharacters(in: .whitespacesAndNewlines)
                    }
                }
                return nil
            }
            func snapshot() -> String {
                lock.lock()
                defer { lock.unlock() }
                return text
            }
        }
        let errCapture = StderrCapture()
        outPipe.fileHandleForReading.readabilityHandler = { fh in _ = fh.availableData }
        errPipe.fileHandleForReading.readabilityHandler = { fh in errCapture.append(fh.availableData) }

        try proc.run()
        defer {
            outPipe.fileHandleForReading.readabilityHandler = nil
            errPipe.fileHandleForReading.readabilityHandler = nil
            if proc.isRunning {
                proc.terminate()
                let deadline = Date().addingTimeInterval(3.0)
                while proc.isRunning && Date() < deadline {
                    ch_sleep_us(20_000)
                }
                #if !os(Windows)
                if proc.isRunning {
                    kill(proc.processIdentifier, SIGKILL)
                }
                #endif
                proc.waitUntilExit()
            }
        }

        // Wait up to 15s for the ephemeral port announcement (resilient under loaded CI runners)
        var announcedWS: String?
        for _ in 0..<300 {
            if let urlStr = errCapture.webSocketURLString() {
                announcedWS = urlStr
                break
            }
            if !proc.isRunning { break }
            try await Task.sleep(nanoseconds: 50_000_000)
        }
        let wsURLStr = try #require(announcedWS, "Inspector did not announce URL. stderr: \(errCapture.snapshot())")
        let wsURL = try #require(URL(string: wsURLStr))
        let port = try #require(wsURL.port)

        // Portable HTTP GET helper over CChamoisABI TCP sockets (works identically on macOS, Linux, Windows)
        func httpGetJSON(_ path: String) throws -> (status: Int, body: Data) {
            var errBuf = [CChar](repeating: 0, count: 256)
            let fd = errBuf.withUnsafeMutableBufferPointer { ep in
                ch_sock_connect_tcp("127.0.0.1", UInt16(port), ep.baseAddress, ep.count)
            }
            guard fd >= 0 else { throw VMError.jsException("TCP connect failed") }
            defer { ch_sock_shutdown_close(fd) }
            let req = "GET \(path) HTTP/1.1\r\nHost: 127.0.0.1:\(port)\r\nConnection: close\r\n\r\n"
            let reqData = Data(req.utf8)
            reqData.withUnsafeBytes { raw in
                if let base = raw.baseAddress {
                    var sent = 0
                    while sent < raw.count {
                        let n = ch_sock_send(fd, base.advanced(by: sent), raw.count - sent)
                        if n <= 0 { break }
                        sent += Int(n)
                    }
                }
            }
            var resp = Data()
            var chunk = [UInt8](repeating: 0, count: 4096)
            while true {
                let n = chunk.withUnsafeMutableBytes { ch_sock_recv(fd, $0.baseAddress, $0.count) }
                if n <= 0 { break }
                resp.append(chunk, count: Int(n))
            }
            let delim = Data([13, 10, 13, 10])
            guard let range = resp.range(of: delim) else {
                throw VMError.jsException("Malformed HTTP response")
            }
            let hdr = String(decoding: resp[..<range.lowerBound], as: UTF8.self)
            let statusLine = hdr.components(separatedBy: "\r\n").first ?? ""
            let statusParts = statusLine.split(separator: " ")
            let code = statusParts.count >= 2 ? (Int(statusParts[1]) ?? 0) : 0
            return (code, resp.subdata(in: range.upperBound..<resp.count))
        }

        // 1. Verify HTTP /json/version and /json/list
        let (verCode, verData) = try httpGetJSON("/json/version")
        #expect(verCode == 200)
        let verJSON = try #require(try JSONSerialization.jsonObject(with: verData) as? [String: Any])
        #expect((verJSON["Browser"] as? String)?.hasPrefix("Chamois/") == true)

        let (listCode, listData) = try httpGetJSON("/json/list")
        #expect(listCode == 200)
        let listJSON = try #require(try JSONSerialization.jsonObject(with: listData) as? [[String: Any]])
        #expect(listJSON.first?["webSocketDebuggerUrl"] as? String == wsURLStr)

        // 2. Connect over RFC 6455 WebSocket via portable TCP sockets
        var wsErrBuf = [CChar](repeating: 0, count: 256)
        let wsFd = wsErrBuf.withUnsafeMutableBufferPointer { ep in
            ch_sock_connect_tcp("127.0.0.1", UInt16(port), ep.baseAddress, ep.count)
        }
        guard wsFd >= 0 else {
            throw VMError.jsException("WebSocket TCP connect failed")
        }
        defer { ch_sock_shutdown_close(wsFd) }

        func wsSendAll(_ data: Data) throws {
            try data.withUnsafeBytes { raw in
                guard let base = raw.baseAddress else { return }
                var sent = 0
                while sent < raw.count {
                    let n = ch_sock_send(wsFd, base.advanced(by: sent), raw.count - sent)
                    if n <= 0 { throw VMError.jsException("WebSocket send failed") }
                    sent += Int(n)
                }
            }
        }

        let wsPath = wsURL.path.isEmpty ? "/" : wsURL.path
        let upgradeReq =
            "GET \(wsPath) HTTP/1.1\r\n" +
            "Host: 127.0.0.1:\(port)\r\n" +
            "Upgrade: websocket\r\n" +
            "Connection: Upgrade\r\n" +
            "Sec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==\r\n" +
            "Sec-WebSocket-Version: 13\r\n\r\n"
        try wsSendAll(Data(upgradeReq.utf8))

        var wsBuf = Data()
        var tmpRecv = [UInt8](repeating: 0, count: 4096)
        let crlf2 = Data([13, 10, 13, 10])
        while wsBuf.range(of: crlf2) == nil {
            let n = tmpRecv.withUnsafeMutableBytes { ch_sock_recv(wsFd, $0.baseAddress, $0.count) }
            if n <= 0 { throw VMError.jsException("WebSocket handshake closed") }
            wsBuf.append(tmpRecv, count: Int(n))
        }
        let hsRange = wsBuf.range(of: crlf2)!
        let hsHdr = String(decoding: wsBuf[..<hsRange.lowerBound], as: UTF8.self)
        #expect(hsHdr.contains("101 Switching Protocols"))
        wsBuf = wsBuf.subdata(in: hsRange.upperBound..<wsBuf.count)

        var nextId = 1
        var bufferedEvents: [[String: Any]] = []

        func wsEnsure(_ needed: Int) throws {
            while wsBuf.count < needed {
                let n = tmpRecv.withUnsafeMutableBytes { ch_sock_recv(wsFd, $0.baseAddress, $0.count) }
                if n <= 0 { throw VMError.jsException("WebSocket closed unexpectedly") }
                wsBuf.append(tmpRecv, count: Int(n))
            }
        }

        func receiveMessage() async throws -> [String: Any] {
            try wsEnsure(2)
            let b1 = wsBuf[1]
            var payloadLen = Int(b1 & 0x7F)
            var hdrLen = 2
            if payloadLen == 126 {
                try wsEnsure(4)
                payloadLen = (Int(wsBuf[2]) << 8) | Int(wsBuf[3])
                hdrLen = 4
            } else if payloadLen == 127 {
                try wsEnsure(10)
                var u64: UInt64 = 0
                for i in 0..<8 { u64 = (u64 << 8) | UInt64(wsBuf[2 + i]) }
                payloadLen = Int(u64)
                hdrLen = 10
            }
            try wsEnsure(hdrLen + payloadLen)
            let payload = wsBuf.subdata(in: hdrLen..<(hdrLen + payloadLen))
            wsBuf.removeSubrange(0..<(hdrLen + payloadLen))
            guard let json = try JSONSerialization.jsonObject(with: payload) as? [String: Any] else {
                throw VMError.jsException("Invalid CDP JSON: \(String(decoding: payload, as: UTF8.self))")
            }
            return json
        }

        func sendCDP(_ method: String, params: [String: Any] = [:]) async throws -> [String: Any] {
            let id = nextId
            nextId += 1
            let payload: [String: Any] = ["id": id, "method": method, "params": params]
            let data = try JSONSerialization.data(withJSONObject: payload)
            // RFC 6455 masked client text frame
            var frame = Data()
            frame.append(0x81)
            let len = data.count
            if len < 126 {
                frame.append(0x80 | UInt8(len))
            } else if len <= 65535 {
                frame.append(0x80 | 126)
                frame.append(UInt8((len >> 8) & 0xFF))
                frame.append(UInt8(len & 0xFF))
            } else {
                frame.append(0x80 | 127)
                let u64 = UInt64(len)
                for shift in stride(from: 56, through: 0, by: -8) {
                    frame.append(UInt8((u64 >> shift) & 0xFF))
                }
            }
            let mask: [UInt8] = [0x12, 0x34, 0x56, 0x78]
            frame.append(contentsOf: mask)
            var masked = [UInt8](data)
            for i in 0..<masked.count { masked[i] ^= mask[i & 3] }
            frame.append(contentsOf: masked)
            try wsSendAll(frame)
            while true {
                let incoming = try await receiveMessage()
                if let respId = incoming["id"] as? Int, respId == id {
                    return incoming
                }
                bufferedEvents.append(incoming)
            }
        }

        func nextEvent(named method: String) async throws -> [String: Any] {
            if let idx = bufferedEvents.firstIndex(where: { ($0["method"] as? String) == method }) {
                return bufferedEvents.remove(at: idx)
            }
            while true {
                let incoming = try await receiveMessage()
                if (incoming["method"] as? String) == method {
                    return incoming
                }
                bufferedEvents.append(incoming)
            }
        }

        _ = try await sendCDP("Runtime.enable")
        _ = try await sendCDP("Debugger.enable")
        _ = try await sendCDP("Profiler.enable")
        _ = try await sendCDP("Profiler.setSamplingInterval", params: ["interval": 250])
        _ = try await sendCDP("Profiler.start")
        _ = try await sendCDP("HeapProfiler.enable")

        let scriptEv = try await nextEvent(named: "Debugger.scriptParsed")
        let scriptId = try #require((scriptEv["params"] as? [String: Any])?["scriptId"] as? String)
        let paused0 = try await nextEvent(named: "Debugger.paused")
        #expect(((paused0["params"] as? [String: Any])?["reason"] as? String) == "Break on start")

        let srcResp = try await sendCDP("Debugger.getScriptSource", params: ["scriptId": scriptId])
        let srcText = try #require((srcResp["result"] as? [String: Any])?["scriptSource"] as? String)
        #expect(srcText.contains("function inner"))

        // Evaluate primitive and inspect object properties while paused
        let evalObj = try await sendCDP("Runtime.evaluate", params: ["expression": "({ answer: 42, engine: 'chamois' })"])
        let objRemote = try #require((evalObj["result"] as? [String: Any])?["result"] as? [String: Any])
        let objectId = try #require(objRemote["objectId"] as? String)
        let propsResp = try await sendCDP("Runtime.getProperties", params: ["objectId": objectId])
        let propsArr = try #require((propsResp["result"] as? [String: Any])?["result"] as? [[String: Any]])
        let propNames = propsArr.compactMap { $0["name"] as? String }
        #expect(propNames.contains("answer"))
        #expect(propNames.contains("engine"))

        let heapResp = try await sendCDP("Runtime.getHeapUsage")
        #expect((((heapResp["result"] as? [String: Any])?["usedSize"] as? Int) ?? 0) > 0)
        _ = try await sendCDP("HeapProfiler.collectGarbage")

        // Step into outer(), step into inner(), step out back to outer(), then resume to completion
        _ = try await sendCDP("Debugger.stepInto")
        let paused1 = try await nextEvent(named: "Debugger.paused")
        let frames1 = try #require((paused1["params"] as? [String: Any])?["callFrames"] as? [[String: Any]])
        #expect((frames1.first?["functionName"] as? String) == "outer")

        _ = try await sendCDP("Debugger.stepInto")
        let paused2 = try await nextEvent(named: "Debugger.paused")
        let frames2 = try #require((paused2["params"] as? [String: Any])?["callFrames"] as? [[String: Any]])
        #expect(frames2.prefix(2).compactMap { $0["functionName"] as? String } == ["inner", "outer"])

        _ = try await sendCDP("Debugger.stepOut")
        let paused3 = try await nextEvent(named: "Debugger.paused")
        let frames3 = try #require((paused3["params"] as? [String: Any])?["callFrames"] as? [[String: Any]])
        #expect((frames3.first?["functionName"] as? String) == "outer")

        _ = try await sendCDP("Debugger.resume")
        try await Task.sleep(nanoseconds: 150_000_000)

        let profResp = try await sendCDP("Profiler.stop")
        let prof = try #require((profResp["result"] as? [String: Any])?["profile"] as? [String: Any])
        let profNodes = try #require(prof["nodes"] as? [[String: Any]])
        let profSamples = try #require(prof["samples"] as? [Int])
        #expect(profNodes.count >= 2)
        #expect(!profSamples.isEmpty)

        // Verify computed global after script completed
        let finalResp = try await sendCDP("Runtime.evaluate", params: ["expression": "globalThis.cdpFinal"])
        let finalVal = try #require(((finalResp["result"] as? [String: Any])?["result"] as? [String: Any])?["value"] as? Int)
        #expect(finalVal == 40_000)
    }

    @Test("Untyped JS array loop versioning (PACKED_DOUBLE & PACKED_SV int64) and automatic PACKED_DOUBLE promotion under UBSan + gcStress")
    func arrayLoopVersioningAndPackedDoublePromotion() throws {
        let script = #"""
            var out = [];

            // 1. Automatic PACKED_SV -> PACKED_DOUBLE promotion on new Array(n) filled with 0 then floats,
            //    plus boxed closure upvalues (`width`, `rowSize`) in a stencil loop.
            function runStencil(w, h) {
                var width = w;
                var height = h;
                var rowSize = width + 2;
                var size = rowSize * (height + 2);
                var x = new Array(size);
                var x0 = new Array(size);
                for (var k = 0; k < size; k++) { x[k] = 0; x0[k] = 0; }
                x0[1 + rowSize] = 10.5;
                x0[2 + 2 * rowSize] = -3.25;
                function relax(a, c) {
                    var invC = 1 / c;
                    for (var j = 1; j <= height; j++) {
                        var lastRow = (j - 1) * rowSize;
                        var currentRow = j * rowSize;
                        var nextRow = (j + 1) * rowSize;
                        var lastX = x[currentRow];
                        ++currentRow;
                        for (var i = 1; i <= width; i++) {
                            lastX = x[currentRow] = (x0[currentRow] + a * (lastX + x[++currentRow] + x[++lastRow] + x[++nextRow])) * invC;
                        }
                    }
                }
                relax(1, 4);
                relax(1, 4);
                var sum = 0;
                for (var k = 0; k < size; k++) sum += x[k];
                return Math.round(sum * 10000);
            }
            out.push(runStencil(8, 8));

            // 2. PACKED_SV int64 bitwise multiply-accumulate (am3 pattern), including aliased arrays (a === w)
            function am3(src, i, x, dst, j, c, n) {
                var xl = x & 0x3fff, xh = x >> 14;
                while (--n >= 0) {
                    var l = src[i] & 0x3fff;
                    var h = src[i++] >> 14;
                    var m = xh * l + h * xl;
                    l = xl * l + ((m & 0x3fff) << 14) + dst[j] + c;
                    c = (l >> 28) + (m >> 14) + xh * h;
                    dst[j++] = l & 0xfffffff;
                }
                return c;
            }
            var a1 = new Array();
            var w1 = new Array();
            for (var k = 0; k < 16; k++) { a1[k] = (k * 1234567 + 17) & 0xfffffff; w1[k] = (k * 99991) & 0xfffffff; }
            var c1 = am3(a1, 0, 0x7654321, w1, 0, 5, 16);
            // Aliased: src === dst
            var c2 = am3(w1, 0, 0x1234567, w1, 0, 3, 16);
            // Negative `x` with zero limb exercises -0.0 guards on interval-proven int64 multiplies
            var aNeg = [0, 1, 0, 16384, -16384, 0, 42, 0];
            var wNeg = [0, 0, 0, 0, 0, 0, 0, 0];
            var c3 = am3(aNeg, 0, -16384, wNeg, 0, 0, 8);
            // Pre-loop BigInt operand throws TypeError cleanly (must never enter int64 fast loop)
            var bigIntThrew = false;
            try { am3(a1, 0, 1n, w1, 0, 0, 4); } catch (e) { bigIntThrew = (e instanceof TypeError); }
            // Shift sign-wrap and negative mask inside PACKED_SV int64 loop must match IEEE-754 ToInt32
            function shiftWrap(arr, n) {
                var acc = 0;
                for (var i = 0; i < n; i++) {
                    var v = arr[i];
                    var s1 = (v << 14) + ((v & -1) >> 2);
                    var s2 = (v >>> 1) & 0x7fff;
                    acc = (acc + s1 + s2) & 0x3fffffff;
                }
                return acc;
            }
            var swArr = [0, 1, -1, 131071, 131072, -131072, 268435455, -268435456];
            out.push(c1, c2, c3, bigIntThrew, w1[0], w1[7], w1[15], wNeg[0], wNeg[4], shiftWrap(swArr, swArr.length));

            // 3. Mid-loop bailout: out-of-bounds growth, hole write, non-SMI write, boxed double read
            function copyWrite(src, dst, n) {
                var s = 0;
                for (var i = 0; i < n; i++) {
                    dst[i] = src[i] + 1;
                    s += dst[i];
                }
                return s;
            }
            var sArr = [1, 2, 3, 4, 5, 6, 7, 8, 9, 10];
            var dSmall = [0, 0, 0];
            out.push(copyWrite(sArr, dSmall, 10), dSmall.length, dSmall[9]);
            var dHoley = new Array(10);
            for (var k = 0; k < 10; k++) if (k !== 5) dHoley[k] = 0;
            out.push(copyWrite(sArr, dHoley, 10), dHoley[5]);
            // Non-SMI value in PACKED_SV write (triggers bailout from int64 SMI store)
            var dBig = [0, 0, 0, 0, 0, 0, 0, 0, 0, 0];
            var sBig = [1, 2, 3, 4, 300000000, 6, 7, 8, 9, 10];
            out.push(copyWrite(sBig, dBig, 10), dBig[4]);

            // 4. int64 overflow (> 2^52) and negative-zero product (-0.0) exact bailout
            function mulLoop(arr, mult, n) {
                var acc = 0;
                for (var i = 0; i < n; i++) {
                    var p = arr[i] * mult;
                    acc = p;
                }
                return Object.is(acc, -0) ? "neg0" : String(acc);
            }
            var nz = [1, 2, 3, 0];
            out.push(mulLoop(nz, -5, 4));
            var bigArr = [10000000, 20000000, 100000000];
            out.push(mulLoop(bigArr, 100000000, 3));

            // 5. -0.0 preservation & downgrade non-oscillation on promoted PACKED_DOUBLE array
            var pArr = new Array(12);
            for (var k = 0; k < 12; k++) pArr[k] = 0;
            pArr[3] = -0.0;
            pArr[4] = 2.5;
            out.push(Object.is(pArr[3], -0), pArr[4]);
            pArr[5] = "mix";
            pArr[6] = 3.25;
            out.push(pArr[5], pArr[6], Object.is(pArr[3], -0));

            // 6. Push promotion from empty []
            var pushed = [];
            for (var k = 0; k < 16; k++) pushed.push(k + 0.25);
            out.push(pushed.length, pushed[0], pushed[15]);

            // 7. TDZ boxed upvalue inside 0-iteration loop must NOT throw
            function tdzZeroIter() {
                var arr = [1, 2, 3, 4];
                function inner(n) {
                    var sum = 0;
                    for (var i = 0; i < n; i++) {
                        sum += arr[i] + later;
                    }
                    return sum;
                }
                var r0 = inner(0);
                var threw = false;
                try { inner(2); } catch (e) { threw = (e instanceof ReferenceError); }
                let later = 10;
                var r2 = inner(4);
                return r0 + ":" + threw + ":" + r2;
            }
            out.push(tdzZeroIter());

            out.join("|")
            """#

        // Verify ArrayLoopOpt actually emitted versioned loops in the AOT C module
        let bc = try JSCompiler.compile(script, moduleName: "array_loop_opt")
        let cSrc = try AOTEmitter.emitCModule(bc)
        #expect(cSrc.contains("Untyped JS ArrayLoopOpt"))

        let interpVm = JSVM()
        let interpVal = try interpVm.evaluate(script, moduleName: "array_loop_opt_interp")
        let interpStr = try #require(interpVm.readString(interpVal))

        let aotVm = JSVM()
        let (aotVal, aotLib) = try aotVm.evaluateAOT(script, moduleName: "array_loop_opt_ubsan", ubsan: true)
        _ = aotLib
        let aotStr = try #require(aotVm.readString(aotVal))
        #expect(aotStr == interpStr)

        let stressVm = JSVM()
        stressVm.heap.gcStress = true
        let (stressVal, stressLib) = try stressVm.evaluateAOT(script, moduleName: "array_loop_opt_stress", ubsan: true)
        _ = stressLib
        let stressStr = try #require(stressVm.readString(stressVal))
        #expect(stressStr == interpStr)
    }

    @Test("AOT terminal-SET_PROP mutating leaves, inline constructor leaves, and overflow prototype PICs under UBSan + gcStress")
    func aotInlineMutatingLeavesAndConstructors() throws {
        let script = #"""
            var out = [];

            // 1. Small constructor leaf (including optional args, if/else, float fields, and explicit object return)
            function Pair(car, cdr) {
                this.car = car;
                this.cdr = cdr;
            }
            function Vec3(x, y, z) {
                this.x = x ? x : 0.0;
                this.y = y ? y : 0.0;
                this.z = z ? z : 0.0;
            }
            // Add > 10 methods so prototype methods spill into CH_PIC_PROTO_OVERFLOW
            Vec3.prototype.m0 = function() { return 0; };
            Vec3.prototype.m1 = function() { return 1; };
            Vec3.prototype.m2 = function() { return 2; };
            Vec3.prototype.m3 = function() { return 3; };
            Vec3.prototype.m4 = function() { return 4; };
            Vec3.prototype.m5 = function() { return 5; };
            Vec3.prototype.m6 = function() { return 6; };
            Vec3.prototype.m7 = function() { return 7; };
            Vec3.prototype.m8 = function() { return 8; };
            Vec3.prototype.dot = function(w) { return this.x * w.x + this.y * w.y + this.z * w.z; };
            Vec3.prototype.setFlag = function(v) { this.flag = v; };

            function BoxReturn(v) {
                this.inner = v;
                if (v < 0) return { override: -v };
            }

            // 2. Terminal-SET_PROP mutating leaves (state bitmasks + conditional setter)
            function Task(state) {
                this.state = state;
            }
            Task.prototype.markHeld = function() { this.state = this.state | 4; };
            Task.prototype.markNotHeld = function() { this.state = this.state & ~4; };
            Task.prototype.isHeld = function() { return (this.state & 4) !== 0; };
            Task.prototype.setMode = function(hi) { if (hi) this.state = 99; else this.state = 11; };

            // 3. Polymorphic 3-way leaf method (`check`) with same arity
            function A(v) { this.v = v; }
            A.prototype.check = function() { return this.v > 0; };
            function B(v) { this.v = v; }
            B.prototype.check = function() { return this.v === 2; };
            function C(v) { this.v = v; }
            C.prototype.check = function() { return this.v < 0; };

            var head = null;
            for (var i = 0; i < 40; i++) {
                head = new Pair(i, head);
            }
            var pSum = 0;
            for (var cur = head; cur !== null; cur = cur.cdr) pSum += cur.car;
            out.push(pSum, (new Pair(7)).cdr === undefined);

            var v1 = new Vec3(1.25, -2.5, 3.75);
            var v2 = new Vec3(0.5, 4.0, -1.5);
            var dotSum = 0;
            for (var i = 0; i < 20; i++) dotSum += v1.dot(v2);
            v1.setFlag(42);
            out.push(Math.round(dotSum * 1000), v1.flag);

            var bPos = new BoxReturn(5);
            var bNeg = new BoxReturn(-9);
            out.push(bPos.inner, bNeg.override, bNeg.inner === undefined);

            var t = new Task(1);
            for (var i = 0; i < 10; i++) {
                t.markHeld();
                if (!t.isHeld()) throw new Error("expected held");
                t.markNotHeld();
                if (t.isHeld()) throw new Error("expected not held");
            }
            t.setMode(true);
            var m1 = t.state;
            t.setMode(false);
            out.push(m1, t.state);

            // Bailout on frozen object (non-strict ignores write, strict throws)
            var frozen = Object.freeze(new Task(7));
            frozen.markHeld();
            out.push(frozen.state);

            // Polymorphic 3-way leaf check
            var items = [new A(1), new B(2), new C(-1), new A(-1), new B(1), new C(1)];
            var trues = 0;
            for (var r = 0; r < 10; r++) {
                for (var k = 0; k < items.length; k++) {
                    if (items[k].check()) trues++;
                }
            }
            out.push(trues);

            out.join("|")
            """#

        let bc = try JSCompiler.compile(script, moduleName: "aot_inl_ctor_mut")
        let cSrc = try AOTEmitter.emitCModule(bc)
        #expect(cSrc.contains("_inlctor_"))
        #expect(cSrc.contains("_inl_"))

        let interpVm = JSVM()
        let interpVal = try interpVm.evaluate(script, moduleName: "aot_inl_ctor_mut_interp")
        let interpStr = try #require(interpVm.readString(interpVal))

        let aotVm = JSVM()
        let (aotVal, aotLib) = try aotVm.evaluateAOT(script, moduleName: "aot_inl_ctor_mut_ubsan", ubsan: true)
        _ = aotLib
        let aotStr = try #require(aotVm.readString(aotVal))
        #expect(aotStr == interpStr)

        let stressVm = JSVM()
        stressVm.heap.gcStress = true
        let (stressVal, stressLib) = try stressVm.evaluateAOT(script, moduleName: "aot_inl_ctor_mut_stress", ubsan: true)
        _ = stressLib
        let stressStr = try #require(stressVm.readString(stressVal))
        #expect(stressStr == interpStr)
    }

    @Test("Nursery prototype PICs invalidate on mutation, accessor shadowing, delete, and GC relocation")
    func nurseryPrototypePICInvalidationAndGCStress() throws {
        let script = #"""
            var out = [];

            // Fresh constructor whose prototype stays in the nursery during warm-up.
            function Widget(x) { this.x = x; }
            Widget.prototype.scale = 2;
            Widget.prototype.compute = function(k) { return this.x * this.scale + k; };

            function readScale(o) { return o.scale; }
            function callCompute(o, k) { return o.compute(k); }
            function readMissing(o) { return o.missing; }
            function setTag(o, v) { o.tag = v; return o.tag; }

            var w1 = new Widget(3);
            var w2 = new Widget(5);
            var sum = 0;
            for (var i = 0; i < 8; i++) {
                sum += readScale(w1) + callCompute(w2, i);
                if (readMissing(w1) !== undefined) throw new Error("expected undefined");
            }
            out.push(sum);

            // Mutate nursery prototype data property and method
            Widget.prototype.scale = 10;
            Widget.prototype.compute = function(k) { return this.x * this.scale - k; };
            out.push(readScale(w1), callCompute(w2, 4));

            // Add previously absent property to nursery prototype (must invalidate absentCache)
            Widget.prototype.missing = 77;
            out.push(readMissing(w1), readMissing(w2));

            // Warm ADD_INLINE_PROTO on fresh instances, then install a setter on nursery prototype
            var a1 = new Widget(1);
            var a2 = new Widget(2);
            out.push(setTag(a1, "first"), setTag(a2, "second"));
            var setterHits = [];
            Object.defineProperty(Widget.prototype, "tag", {
                set: function(v) { setterHits.push(this.x + ":" + v); },
                get: function() { return "fromSetter"; },
                configurable: true
            });
            var a3 = new Widget(3);
            out.push(setTag(a3, "third"), setterHits.join(","));

            // Delete property on nursery prototype
            delete Widget.prototype.scale;
            out.push(readScale(w1) === undefined);

            // Mutate prototype via Object.setPrototypeOf
            var altProto = { scale: 99, compute: function(k) { return this.x + k + 100; } };
            Object.setPrototypeOf(w2, altProto);
            out.push(readScale(w2), callCompute(w2, 1));

            // Force nursery pressure & GC relocation after warming nursery-proto PICs
            var trash = [];
            for (var j = 0; j < 200; j++) trash.push({ a: j, b: j + 0.5, c: "s" + j });
            out.push(readScale(w2), callCompute(w2, 2), readMissing(w1));

            // Megamorphic shapeId=0 prototype lookup (8 distinct prototypes sharing one constructor)
            function makeClass(tag) {
                var C = function() { return this.initialize.apply(this, arguments); };
                C.prototype = {
                    initialize: function(v) { this.val = v + tag; }
                };
                return C;
            }
            var classes = [];
            for (var c = 0; c < 8; c++) classes.push(makeClass(c * 10));
            var megaSum = 0;
            for (var r = 0; r < 6; r++) {
                for (var c = 0; c < 8; c++) {
                    var inst = new classes[c](r);
                    megaSum += inst.val;
                }
            }
            // Mutate one prototype's initialize after warming megaGetCache
            classes[3].prototype.initialize = function(v) { this.val = v + 1000; };
            var afterMut = new classes[3](5);
            out.push(megaSum, afterMut.val);

            out.join("|")
            """#

        let interpVm = JSVM()
        let interpVal = try interpVm.evaluate(script, moduleName: "nursery_proto_pic_interp")
        let interpStr = try #require(interpVm.readString(interpVal))
        #expect(interpStr == "124|10|46|77|77|first|second|fromSetter|3:third|true|99|106|99|107|77|1800|1005")

        let stressVm = JSVM()
        stressVm.heap.gcStress = true
        let stressVal = try stressVm.evaluate(script, moduleName: "nursery_proto_pic_stress")
        let stressStr = try #require(stressVm.readString(stressVal))
        #expect(stressStr == interpStr)

        let aotVm = JSVM()
        let (aotVal, aotLib) = try aotVm.evaluateAOT(script, moduleName: "nursery_proto_pic_aot", ubsan: true)
        _ = aotLib
        let aotStr = try #require(aotVm.readString(aotVal))
        #expect(aotStr == interpStr)
    }

    @Test("Tail-call interpreter superinstructions, boxed-double stores, constructors, and savedFm reallocation")
    func interpreterSuperinstructionsAndTailDispatchParity() throws {
        let script = #"""
            var out = [];

            // 1. DEC_KI_GE_JF / DEC_KI_GT_JF / JMP_DEC_LOOP_GE / JMP_DEC_LOOP_GT
            function decGe(n) {
                var s = 0;
                while (--n >= 0) s += n;
                return s;
            }
            function decGt(n) {
                var s = 0;
                while (--n > 0) s += n;
                return s;
            }
            out.push(decGe(10), decGt(10), decGe(0), decGt(1), decGe("4"));

            // 2. KI_GET_ELEM, INC_GET_ELEM, POSTINC_GET_ELEM on PACKED_SV and PACKED_DOUBLE arrays
            function sumPostInc(a) {
                var i = 0, s = 0, n = a.length;
                while (i < n) s += a[i++];
                return s;
            }
            function sumPreInc(a) {
                var i = -1, s = 0, n = a.length - 1;
                while (i < n) s += a[++i];
                return s;
            }
            function readConstIdx(a) { return a[0] + a[2] + a[4]; }
            var svArr = [1, 2, 3, 4, 5];
            var dblArr = [1.5, 2.25, 3.5, 4.75, 5.5];
            out.push(sumPostInc(svArr), sumPreInc(svArr), readConstIdx(svArr));
            out.push(Math.round(sumPostInc(dblArr) * 100), Math.round(sumPreInc(dblArr) * 100), Math.round(readConstIdx(dblArr) * 100));

            // 3. THIS_GET_PROP / THIS_SET_PROP / THIS_CALL_METHOD + non-object `this` fallback + boxed-double stores
            function Vec(x, y, z) {
                this.x = x;
                this.y = y;
                this.z = z;
            }
            Vec.prototype.normSq = function() {
                return this.x * this.x + this.y * this.y + this.z * this.z;
            };
            Vec.prototype.shift = function(dx, dy, dz) {
                var nx = this.x + dx;
                var ny = this.y + dy;
                var nz = this.z + dz;
                this.x = nx;
                this.y = ny;
                this.z = nz;
                return this.normSq();
            };
            var v = new Vec(1.5, -2.5, 3.25);
            out.push(Math.round(v.normSq() * 1000), Math.round(v.shift(0.5, 1.5, -0.25) * 1000));

            // Sloppy and strict `this` fallback with primitive / null / undefined receivers
            function sloppyThisLen() { return this.length; }
            function strictThisProp() { "use strict"; return this === undefined ? "undef" : this.x; }
            out.push(sloppyThisLen.call("hello"), strictThisProp.call(undefined), strictThisProp.call(v));

            // 4. Construct fast path + custom object return + derived class constructor
            function OverrideCtor(flag) {
                this.a = 1.25;
                if (flag) return { a: 9.75 };
            }
            class Base {
                constructor(a) { this.a = a; }
            }
            class Derived extends Base {
                constructor(a, b) {
                    super(a);
                    this.b = b;
                }
            }
            out.push((new OverrideCtor(false)).a, (new OverrideCtor(true)).a);
            var d = new Derived(2.5, 3.5);
            out.push(d.a + d.b);

            // 5. savedFm and fm survival across vm->funcs reallocation while deep JS frames are active
            //    (both from a direct call AND from inside a property getter + valueOf slow path).
            function deepRealloc(depth) {
                if (depth === 0) {
                    var a = growFuncTable(150);
                    var tricky = {
                        get p() { return growFuncTable(150); },
                        valueOf: function() { return growFuncTable(150); }
                    };
                    return a + tricky.p + (tricky + 1);
                }
                return deepRealloc(depth - 1) + depth;
            }
            out.push(deepRealloc(5));

            out.join("|")
            """#

        func installGrowHelper(_ vm: JSVM) throws {
            let fn = try vm.registerNativeFunction({ innerVm, _, args in
                let count = Int(args.first?.asNumber ?? 0)
                var src = ""
                for k in 0..<count {
                    src += "function __grow_\(k)(x) { return x + \(k); }\n"
                }
                src += "__grow_0(10)"
                return try innerVm.evaluate(src, moduleName: "grow_funcs")
            }, name: "growFuncTable", length: 1)
            try vm.setGlobal("growFuncTable", fn)
        }

        let interpVm = JSVM()
        try installGrowHelper(interpVm)
        let interpVal = try interpVm.evaluate(script, moduleName: "tail_dispatch_parity_interp")
        let interpStr = try #require(interpVm.readString(interpVal))
        #expect(interpStr == "45|45|0|0|6|15|15|9|1750|1750|1050|19063|14000|5|undef|2|1.25|9.75|6|46")

        let stressVm = JSVM()
        stressVm.heap.gcStress = true
        try installGrowHelper(stressVm)
        let stressVal = try stressVm.evaluate(script, moduleName: "tail_dispatch_parity_stress")
        let stressStr = try #require(stressVm.readString(stressVal))
        #expect(stressStr == interpStr)

        let fuelVm = JSVM()
        fuelVm.setFuelBudget(10_000_000)
        try installGrowHelper(fuelVm)
        let fuelVal = try fuelVm.evaluate(script, moduleName: "tail_dispatch_parity_fuel")
        let fuelStr = try #require(fuelVm.readString(fuelVal))
        #expect(fuelStr == interpStr)

        let aotVm = JSVM()
        try installGrowHelper(aotVm)
        let (aotVal, aotLib) = try aotVm.evaluateAOT(script, moduleName: "tail_dispatch_parity_aot", ubsan: true)
        _ = aotLib
        let aotStr = try #require(aotVm.readString(aotVal))
        #expect(aotStr == interpStr)
    }

    @Test("AOT deep recursion beyond CH_AOT_MAX_DEPTH spills cleanly to interpreter")
    func aotDeepRecursionSpillToInterpreter() throws {
        let script = #"""
            var out = [];

            // Direct recursion deeper than CH_AOT_MAX_DEPTH (256)
            function sumDown(n) {
                if (n <= 0) return 0;
                return n + sumDown(n - 1);
            }
            out.push(sumDown(500));

            // Mutual recursion across AOT -> interpreter spill boundary
            function ping(n) { return n <= 0 ? 1 : pong(n - 1) + 1; }
            function pong(n) { return n <= 0 ? 0 : ping(n - 1) + 2; }
            out.push(ping(400));

            // Class method DFS (like Havlak) recursing > 350 frames deep
            class Walker {
                constructor() { this.visits = 0; }
                walk(depth) {
                    this.visits += 1;
                    if (depth <= 0) return 1;
                    return this.walk(depth - 1) + (depth & 3);
                }
            }
            var w = new Walker();
            out.push(w.walk(420), w.visits);

            // Exception thrown past the spill boundary unwinds cleanly through both tiers
            function throwDeep(n) {
                if (n <= 0) throw new Error("deep-boom");
                return throwDeep(n - 1) + 1;
            }
            var caught = "";
            try { throwDeep(350); } catch (e) { caught = e.message; }
            out.push(caught);

            out.join("|")
            """#

        let interpVm = JSVM()
        let interpVal = try interpVm.evaluate(script, moduleName: "aot_deep_rec_interp")
        let interpStr = try #require(interpVm.readString(interpVal))
        #expect(interpStr == "125250|601|631|421|deep-boom")

        let aotVm = JSVM()
        let (aotVal, aotLib) = try aotVm.evaluateAOT(script, moduleName: "aot_deep_rec_aot", ubsan: true)
        _ = aotLib
        #expect(aotVm.readString(aotVal) == interpStr)

        let stressVm = JSVM()
        stressVm.heap.gcStress = true
        let (stressVal, stressLib) = try stressVm.evaluateAOT(script, moduleName: "aot_deep_rec_stress", ubsan: true)
        _ = stressLib
        #expect(stressVm.readString(stressVal) == interpStr)
    }

    @Test("String.prototype.substring, slice, and indexOf ASCII fast paths and edge cases")
    func asciiStringSliceSubstringIndexOfFastPath() throws {
        let script = #"""
            var out = [];
            var s = "0123456789abcdef";

            // 1-char and multi-char substring (including swapped, NaN, infinities, omitted)
            out.push(s.substring(0, 1), s.substring(15, 16), s.substring(4, 9), s.substring(9, 4));
            out.push(s.substring(-5, 3), s.substring(NaN, 2.9), s.substring(12), s.substring());
            out.push(s.substring(5, 5), s.substring(100, 200), s.substring(-Infinity, Infinity));

            // slice including negative indices, -0.5 truncation to 0, infinities, out-of-range
            out.push(s.slice(0, 1), s.slice(-1), s.slice(-4, -1), s.slice(-0.5, 2));
            out.push(s.slice(2, -0.5), s.slice(-Infinity, 3), s.slice(12, Infinity), s.slice(5, 3));
            out.push(s.slice(NaN, 3.8), s.slice(0, 16), s.slice(100));

            // indexOf including pos clamping, empty needle, not found, NaN, negatives
            out.push(s.indexOf("456"), s.indexOf("456", 4), s.indexOf("456", 5));
            out.push(s.indexOf("", 0), s.indexOf("", 999), s.indexOf("", -5), s.indexOf("z"));
            out.push(s.indexOf("f", 15), s.indexOf("f", 16), s.indexOf("01", NaN));

            // Fallback paths: non-ASCII UTF-16, custom valueOf (allocating inside coercion), boxed String
            var u = "a\u00e9\u2603b";
            out.push(u.substring(1, 3), u.slice(-2), u.indexOf("\u2603"));
            var box = new String("hello world");
            out.push(box.substring(0, 5), box.slice(-5), box.indexOf("world"));
            var log = [];
            var a = { valueOf: function() { log.push("a"); return 2; } };
            var b = { valueOf: function() { log.push("b"); return 6; } };
            out.push(s.substring(a, b), s.slice(a, b), log.join(","));

            out.join("|")
            """#

        let interpVm = JSVM()
        let interpVal = try interpVm.evaluate(script, moduleName: "str_slice_interp")
        let interpStr = try #require(interpVm.readString(interpVal))
        #expect(interpStr == "0|f|45678|45678|012|01|cdef|0123456789abcdef|||0123456789abcdef|0|f|cde|01||012|cdef||012|0123456789abcdef||4|4|-1|0|16|0|-1|15|-1|0|\u{00e9}\u{2603}|\u{2603}b|2|hello|world|6|2345|2345|a,b,a,b")

        let aotVm = JSVM()
        let (aotVal, aotLib) = try aotVm.evaluateAOT(script, moduleName: "str_slice_aot", ubsan: true)
        _ = aotLib
        #expect(aotVm.readString(aotVal) == interpStr)

        let stressVm = JSVM()
        stressVm.heap.gcStress = true
        let (stressVal, stressLib) = try stressVm.evaluateAOT(script, moduleName: "str_slice_stress", ubsan: true)
        _ = stressLib
        #expect(stressVm.readString(stressVal) == interpStr)
    }

    @Test("Array for-in cache, closure own-props mega cache, megamorphic AOT GET_PROP, and AOT derived class super() match interpreter, UBSan, and GC stress")
    func arrayForInClosureMegaAndDerivedCtorAOT() throws {
        let script = #"""
            var out = [];

            // 1. Dense array for-in cache + holes + expando + prototype mutation + non-enumerable index
            function keysOf(a) {
                var ks = [];
                for (var k in a) ks.push(k);
                return ks.join(",");
            }
            var a1 = [10, 20, 30];
            var a2 = [1.5, 2.5, 3.5]; // PACKED_DOUBLE
            out.push(keysOf(a1), keysOf(a1), keysOf(a2), keysOf([]));
            var holey = [1, 2, 3];
            delete holey[1];
            out.push(keysOf(holey));
            var expArr = [7, 8];
            expArr.extra = 99;
            out.push(keysOf(expArr));
            var nonEnum = [4, 5, 6];
            Object.defineProperty(nonEnum, 1, { enumerable: false });
            out.push(keysOf(nonEnum));
            Array.prototype.__forInTest = 1;
            out.push(keysOf(a1));
            delete Array.prototype.__forInTest;
            out.push(keysOf(a1));

            // 2. Megamorphic GET_PROP & CALL_METHOD across 8 subclasses + getter on one subclass
            class Base {
                constructor(x) { this.x = x; }
                tag() { return "B:" + this.x; }
            }
            class S1 extends Base { constructor(x) { super(x); this.p1 = 1; } tag() { return "S1:" + this.x; } }
            class S2 extends Base { constructor(x) { super(x); this.p2 = 2; } tag() { return "S2:" + this.x; } }
            class S3 extends Base { constructor(x) { super(x); this.p3 = 3; } tag() { return "S3:" + this.x; } }
            class S4 extends Base { constructor(x) { super(x); this.p4 = 4; } tag() { return "S4:" + this.x; } }
            class S5 extends Base { constructor(x) { super(x); this.p5 = 5; } tag() { return "S5:" + this.x; } }
            class S6 extends Base { constructor(x) { super(x); this.p6 = 6; } tag() { return "S6:" + this.x; } }
            class S7 extends Base {
                constructor(x) { super(x); this.p7 = 7; }
                get extra() { return this.x * 10; }
                tag() { return "S7:" + this.x; }
            }
            var objs = [new S1(1), new S2(2), new S3(3), new S4(4), new S5(5), new S6(6), new S7(7), { x: 8, tag() { return "O:8"; } }];
            var xSum = 0;
            var tags = [];
            for (var r = 0; r < 3; r++) {
                for (var i = 0; i < objs.length; i++) {
                    xSum += objs[i].x;
                    if (r === 2) tags.push(objs[i].tag());
                }
            }
            out.push(xSum, tags.join(","), objs[6].extra);

            // 3. Closure own properties megamorphic cache (6 constructors with distinct prop shapes) + mutation/delete
            function makeCtor(n) {
                function F() {}
                F["k" + n] = n;
                F.scale = function(v) { return v * n; };
                return F;
            }
            var ctors = [makeCtor(1), makeCtor(2), makeCtor(3), makeCtor(4), makeCtor(5), makeCtor(6)];
            var cSum = 0;
            for (var r = 0; r < 3; r++) {
                for (var i = 0; i < ctors.length; i++) {
                    cSum += ctors[i].scale(2);
                }
            }
            Object.defineProperty(ctors[2], "scale", { get() { return function(v) { return v + 100; }; } });
            out.push(cSum, ctors[2].scale(5));

            // 4. Derived constructor edge cases: Reflect.construct, object return override, primitive return TypeError, missing super ReferenceError
            class Deep extends S7 {
                constructor(x, y) {
                    super(x);
                    this.y = y;
                }
            }
            var d = new Deep(3, 4);
            var rd = Reflect.construct(Deep, [5, 6], Deep);
            out.push(d instanceof Deep, d instanceof Base, d.x + d.y + d.p7, rd.x + rd.y);

            class OverrideDerived extends Base {
                constructor(flag) {
                    super(1);
                    if (flag) return { overridden: 42 };
                    return undefined;
                }
            }
            out.push((new OverrideDerived(true)).overridden, (new OverrideDerived(false)).x);

            class BadPrimDerived extends Base {
                constructor() { super(1); return 99; }
            }
            class NoSuperDerived extends Base {
                constructor() {}
            }
            var err1 = "", err2 = "";
            try { new BadPrimDerived(); } catch (e) { err1 = e.name; }
            try { new NoSuperDerived(); } catch (e) { err2 = e.name; }
            out.push(err1, err2);

            // 5. AOT integer mod fast path & IEEE-754 edge cases (-0.0, negatives, fractions, 0, NaN)
            function modCase(a, b) { return a % b; }
            out.push(
                modCase(1000007, 10000),
                Object.is(modCase(-0, 5), -0),
                modCase(-7, 3),
                modCase(5.5, 2),
                Number.isNaN(modCase(5, 0)),
                Number.isNaN(modCase(Infinity, 2))
            );

            out.join("|")
            """#

        let interpVm = JSVM()
        let interpVal = try interpVm.evaluate(script, moduleName: "mega_forin_derived_interp")
        let interpStr = try #require(interpVm.readString(interpVal))
        #expect(interpStr == "0,1,2|0,1,2|0,1,2||0,2|0,1,extra|0,2|0,1,2,__forInTest|0,1,2|108|S1:1,S2:2,S3:3,S4:4,S5:5,S6:6,S7:7,O:8|70|126|105|true|true|14|11|42|1|TypeError|ReferenceError|7|true|-1|1.5|true|true")

        let aotVm = JSVM()
        let (aotVal, aotLib) = try aotVm.evaluateAOT(script, moduleName: "mega_forin_derived_aot", ubsan: true)
        _ = aotLib
        #expect(aotVm.readString(aotVal) == interpStr)

        let stressVm = JSVM()
        stressVm.heap.gcStress = true
        let (stressVal, stressLib) = try stressVm.evaluateAOT(script, moduleName: "mega_forin_derived_stress", ubsan: true)
        _ = stressLib
        #expect(stressVm.readString(stressVal) == interpStr)
    }

    @Test("Class field PIC define, C Map/Set object keys across GC, closure static method PIC backfill, and numeric ASCII array element reads pass interpreter, AOT UBSan, and gcStress")
    func testClassFieldPicMapObjectKeysAndClosureMethodPic() throws {
        let script = #"""
            var out = [];

            // 1. ES6 class fields compiled to CH_OP_SET_PROP (c=1): plain + float fields, prototype setter bypass,
            //    Proxy defineProperty trap, non-extensible and non-configurable rejections, static field prototype guard.
            class Node {
                parent = null;
                child = null;
                sibling = null;
                weight = 1.5;
                constructor(tag, value) {
                    this.tag = tag;
                    this.value = value;
                }
            }
            var nodeSum = 0;
            for (var i = 0; i < 40; i++) {
                var nd = new Node("n" + i, i);
                nodeSum += nd.value + nd.weight + (nd.parent === null ? 1 : 0);
            }
            out.push(nodeSum);

            var setterHits = 0;
            class BaseWithSetter {
                set x(v) { setterHits++; }
            }
            class SubWithField extends BaseWithSetter {
                x = 77;
                y = 2.25;
            }
            var sf1 = new SubWithField();
            var sf2 = new SubWithField();
            out.push(sf1.x, sf2.y, setterHits);

            class ReturnArgBase { constructor(o) { return o; } }
            var proxyDefs = [];
            class ProxyFieldSub extends ReturnArgBase {
                alpha = 123;
            }
            var px = new Proxy({}, {
                defineProperty(target, key, desc) {
                    proxyDefs.push(key + ":" + desc.value + ":" + desc.writable + ":" + desc.enumerable + ":" + desc.configurable);
                    return Reflect.defineProperty(target, key, desc);
                }
            });
            var pxInst = new ProxyFieldSub(px);
            out.push(pxInst.alpha, proxyDefs.join(","));

            class NonExtSub extends ReturnArgBase { fresh = 1; }
            var nonExtErr = "";
            try { new NonExtSub(Object.preventExtensions({})); } catch (e) { nonExtErr = e.name; }
            out.push(nonExtErr);

            class NonCfgSub extends ReturnArgBase { locked = 9; }
            var nonCfgObj = {};
            Object.defineProperty(nonCfgObj, "locked", { value: 1, writable: true, enumerable: true, configurable: false });
            var nonCfgErr = "";
            try { new NonCfgSub(nonCfgObj); } catch (e) { nonCfgErr = e.name; }
            out.push(nonCfgErr, nonCfgObj.locked);

            // 2. C Map/Set object, closure, and symbol keys across table growth and nursery/old-gen GC moves
            var objs = [];
            for (var i = 0; i < 64; i++) objs.push({ id: i });
            var fnKey = function() { return 1; };
            var symKey = Symbol("k");
            var m = new Map();
            var s = new Set();
            for (var i = 0; i < objs.length; i++) {
                m.set(objs[i], i * 3);
                s.add(objs[i]);
            }
            m.set(fnKey, 999);
            m.set(symKey, 777);
            s.add(fnKey);
            s.add(symKey);
            // Allocate churn to exercise nursery promotion / minor GC between set and get
            var churn = [];
            for (var i = 0; i < 128; i++) churn.push({ a: i, b: i + 1, c: "s" + i });
            var mapSum = 0;
            var setHits = 0;
            for (var i = 0; i < objs.length; i++) {
                mapSum += m.get(objs[i]);
                if (s.has(objs[i])) setHits++;
            }
            // Overwrite existing object key and insert a fresh nursery object key after GC churn
            m.set(objs[0], 500);
            var lateObj = { id: 999 };
            m.set(lateObj, 42);
            s.add(lateObj);
            out.push(mapSum, setHits, m.get(objs[0]), m.get(fnKey), m.get(symKey), m.get(lateObj), s.has(lateObj), m.size, s.size);

            // 3. Closure static methods/properties (inline + overflow slots) and megaGetCache PIC backfill across sites
            function Vec(x, y) { this.x = x; this.y = y; }
            Vec.p1 = 1; Vec.p2 = 2; Vec.p3 = 3; Vec.p4 = 4;
            Vec.add = function(a, b) { return new Vec(a.x + b.x, a.y + b.y); };
            Vec.scale = function(k, v) { return new Vec(k * v.x, k * v.y); };
            Vec.zero = new Vec(0, 0);
            function siteA(v) { return Vec.add(Vec.scale(2, v), Vec.zero); }
            function siteB(v) { return Vec.add(Vec.scale(3, v), Vec.zero); }
            var va = siteA(new Vec(3, 4));
            var vb = siteB(new Vec(3, 4));
            var vc = siteB(va);
            out.push(va.x + va.y, vb.x + vb.y, vc.x + vc.y);

            // 4. Canonical numeric ASCII string array indexing (`for (var k in arr) arr[k]`) and edge cases
            var denseArr = [10, 20, 30, 40, 50, 60, 70, 80, 90, 100, 110, 120];
            var forInSum = 0;
            for (var k in denseArr) {
                forInSum += denseArr[k];
            }
            var dblArr = [1.5, 2.5, 3.5];
            var dblSum = 0;
            for (var k in dblArr) {
                dblSum += dblArr[k];
            }
            // Non-canonical numeric strings ("01", "-1") and holes must not misread backing slots
            var sparse = [5, , 15];
            Array.prototype[1] = 88;
            var holeRead = sparse["1"];
            delete Array.prototype[1];
            out.push(forInSum, dblSum, denseArr["0"], denseArr["11"], denseArr["01"] === undefined, denseArr["-1"] === undefined, holeRead);

            out.join("|")
            """#

        let expected = "880|77|2.25|0|123|alpha:123:true:true:true|TypeError|TypeError|1|6048|64|500|999|777|42|true|67|67|14|21|42|780|7.5|10|120|true|true|88"

        let interpVm = JSVM()
        let interpVal = try interpVm.evaluate(script, moduleName: "class_field_map_closure_interp")
        #expect(interpVm.readString(interpVal) == expected)

        let aotVm = JSVM(nurseryBytes: 32_768, oldSemiSpaceBytes: 2_097_152)
        let (aotVal, aotLib) = try aotVm.evaluateAOT(script, moduleName: "class_field_map_closure_aot", ubsan: true)
        _ = aotLib
        #expect(aotVm.readString(aotVal) == expected)

        let stressVm = JSVM(nurseryBytes: 32_768, oldSemiSpaceBytes: 2_097_152)
        stressVm.heap.gcStress = true
        let (stressVal, stressLib) = try stressVm.evaluateAOT(script, moduleName: "class_field_map_closure_stress", ubsan: true)
        _ = stressLib
        #expect(stressVm.readString(stressVal) == expected)
    }

    @Test("Wave 2: owned boxed-double mutation, globalLexEnv, megamorphic PIC sentinel, AOT Math/Map/Set, C Array.join/push/includes pass interpreter, AOT UBSan, and gcStress")
    func testWave2FastPathsConformance() throws {
        let script = #"""
            // 25 top-level let bindings to exercise globalLexEnv inlineCap 64 + ch_aot_set_global
            let gl01 = 1, gl02 = 2, gl03 = 3, gl04 = 4, gl05 = 5;
            let gl06 = 6, gl07 = 7, gl08 = 8, gl09 = 9, gl10 = 10;
            let gl11 = 11, gl12 = 12, gl13 = 13, gl14 = 14, gl15 = 15;
            let gl16 = 16, gl17 = 17, gl18 = 18, gl19 = 19, gl20 = 0.5;
            let gl21 = 21, gl22 = 22, gl23 = 23, gl24 = 300000000, gl25 = 1.25;

            var out = [];

            // 1. Owned ChBoxedDoubleCell in-place mutation + unsharing soundness across inline, overflow, and GC
            function Body(x, y) {
                this.x = x; this.y = y;
                this.p3 = 0; this.p4 = 0; this.p5 = 0; this.p6 = 0;
                this.p7 = 0; this.p8 = 0; this.p9 = 0; this.p10 = 0.5;
            }
            function runOwnedDoubles() {
                var b = new Body(1.5, -2.5);
                for (var i = 0; i < 400; i++) {
                    b.x += 0.25;
                    b.y -= 0.125;
                    b.p10 += 0.5;
                    if (i === 200) {
                        var tmp = [];
                        for (var j = 0; j < 200; j++) tmp.push({ a: j, b: "s" + j });
                    }
                }
                var snapAssign = Object.assign({}, b);
                var snapSpread = { ...b };
                var descObj = { value: 3.75, writable: true, enumerable: true, configurable: true };
                var defTarget = {};
                Object.defineProperty(defTarget, "v", descObj);
                descObj.value = 99.5;
                var arrSnap = [b.x].concat([b.p10]);
                var iterCopy = 0;
                for (var iv of arrSnap) iterCopy += iv;
                b.x = 999.5;
                b.p10 = -888.5;
                var frz = { d: 4.5 };
                frz.d = 5.5;
                Object.freeze(frz);
                frz.d = 6.5;
                var tr = { v: 1 };
                tr.v = 1.5; tr.v = 2.5; tr.v = 7; tr.v = -0.0;
                var negZeroOk = Object.is(tr.v, -0);
                tr.v = NaN;
                var nanOk = Number.isNaN(tr.v);
                out.push(
                    snapAssign.x, snapAssign.y, snapAssign.p10,
                    snapSpread.x, defTarget.v, descObj.value,
                    iterCopy, b.x, frz.d, negZeroOk, nanOk
                );
            }

            // 2. Top-level lexical globals > 16 (inlineCap 64 + ch_aot_set_global owned double)
            function runGlobals() {
                for (var i = 0; i < 200; i++) {
                    gl20 += 0.5;
                    gl24 += 1000000;
                    gl25 += 0.25;
                }
                out.push(gl01 + gl19, gl20, gl24, gl25);
            }

            // 3. Megamorphic PIC sentinel (7 shapes) + picEpoch invalidation on prototype change
            function runMegaPic() {
                var protoBase = { tag: 100 };
                function makeMega(k) {
                    var o = Object.create(protoBase);
                    if (k === 0) { o.a = 1; o.x = 10; }
                    else if (k === 1) { o.b = 1; o.x = 20; }
                    else if (k === 2) { o.c = 1; o.x = 30; }
                    else if (k === 3) { o.d = 1; o.x = 40; }
                    else if (k === 4) { o.e = 1; o.x = 50; }
                    else if (k === 5) { o.f = 1; o.x = 60; }
                    else { o.g = 1; o.x = 70; }
                    return o;
                }
                var megaArr = [];
                for (var i = 0; i < 7; i++) megaArr.push(makeMega(i));
                function readMega(list) {
                    var s = 0;
                    for (var r = 0; r < 10; r++) {
                        for (var i = 0; i < list.length; i++) s += list[i].x + list[i].tag;
                    }
                    return s;
                }
                var megaBefore = readMega(megaArr);
                protoBase.tag = 200;
                var megaAfter = readMega(megaArr);
                out.push(megaBefore, megaAfter);
            }

            // 4. Zero-spill AOT Math.* (sqrt, abs, floor, ceil, trunc, round, min, max) + edge cases + monkey-patch
            function mathChecks(x, y) {
                return [
                    Math.sqrt(x), Math.abs(y), Math.floor(y), Math.ceil(y),
                    Math.trunc(y), Math.round(-0.5), Math.min(-0, 0), Math.max(-0, 0),
                    Math.sqrt(-1), Math.min(1, NaN), Math.sqrt("9"), Math.abs("-4.5")
                ];
            }
            function runMath() {
                var mc = mathChecks(16, -3.25);
                var origSqrt = Math.sqrt;
                Math.sqrt = function(v) { return v + 1000; };
                var patchedSqrt = mathChecks(5, 1)[0];
                Math.sqrt = origSqrt;
                out.push(
                    mc[0], mc[1], mc[2], mc[3], mc[4],
                    Object.is(mc[5], -0), Object.is(mc[6], -0), Object.is(mc[7], 0),
                    Number.isNaN(mc[8]), Number.isNaN(mc[9]), mc[10], mc[11],
                    patchedSqrt
                );
            }

            // 5. Zero-spill AOT Map/Set (objects, strings, empty string, -0/NaN, BigInt fallback, growth, GC)
            function runColl() {
                var m = new Map();
                var s = new Set();
                var kObjs = [];
                for (var i = 0; i < 40; i++) {
                    var ko = { i: i };
                    kObjs.push(ko);
                    m.set(ko, i * 2);
                    s.add(ko);
                    m.set("key_" + i, i + 100);
                    s.add("key_" + i);
                }
                m.set("", 11);
                m.set(-0, 22);
                m.set(NaN, 33);
                m.set(1n, 44);
                m.set(null, 55);
                m.set(undefined, 66);
                s.add("");
                s.add(-0);
                s.add(NaN);
                s.add(1n);
                var gcJunk = [];
                for (var i = 0; i < 200; i++) gcJunk.push({ z: i, s: "junk_" + i });
                var mSum = 0, sCnt = 0;
                for (var i = 0; i < 40; i++) {
                    mSum += m.get(kObjs[i]) + m.get("key_" + i);
                    if (m.has(kObjs[i]) && s.has(kObjs[i]) && s.has("key_" + i)) sCnt++;
                }
                m.set(kObjs[0], 777);
                out.push(
                    mSum, sCnt, m.get(kObjs[0]), m.get(""), m.get(0), m.get(NaN),
                    m.get(1n), m.get(null), m.get(undefined),
                    s.has(""), s.has(0), s.has(NaN), s.has(1n), m.has("missing"), s.has("missing")
                );
            }

            // 6. Fast C Array.prototype.join
            function runJoin() {
                var jEmpty = [].join(",");
                var jOneStr = ["hello"].join("-");
                var jOneUni = ["🎉"].join("-");
                var jOneNull = [null].join("-");
                var jMixed = ["a", 0, -42, 268435455, -268435456, true, false, null, undefined, "z"].join("|");
                var jEmptySep = ["<div>", 123, "</div>"].join("");
                var jDblInt = [1000000, -2147483648, -0];
                jDblInt[0] = 1000000.0;
                var jDblIntStr = jDblInt.join(",");
                var jDblFlt = [1.5, 2.5].join(",");
                var jNonAscii = ["a", "β"].join("-");
                var jHole = [1, , 3];
                Array.prototype[1] = "H";
                var jHoleStr = jHole.join(":");
                delete Array.prototype[1];
                var sepThrew = "";
                try { [].join({ toString() { throw new RangeError("sep"); } }); } catch (e) { sepThrew = e.name + ":" + e.message; }
                out.push(jEmpty, jOneStr, jOneUni, jOneNull, jMixed, jEmptySep, jDblIntStr, jDblFlt, jNonAscii, jHoleStr, sepThrew);
            }

            // 7. Fast C multi-arg Array.prototype.push (+ spread) and specialized Array.prototype.includes
            function runPushIncludes() {
                var pa = [];
                var p0 = pa.push();
                var p1 = pa.push("a");
                var p2 = pa.push("b", "c", "d", 10, 20.5);
                var spreadSrc = [];
                for (var i = 0; i < 24; i++) spreadSrc.push(i);
                var p3 = pa.push(...spreadSrc);
                var pd = [1.5, 2.5];
                var pdLen = pd.push(3.5, 4.5, 5.5, 6.5, 7.5);
                var frzArr = Object.freeze([1, 2]);
                var frzPushErr = "";
                try { (function() { "use strict"; frzArr.push(3, 4); })(); } catch (e) { frzPushErr = e.name; }

                var incObj = { k: 1 };
                var incFn = function() {};
                var incArr = [incObj, incFn, "alpha", "", 0, NaN, 1234567890.5, null, false, true];
                var incDbl = [1.5, -0, NaN, 4.5];
                var incHole = [1, , 3];
                Array.prototype[1] = 88;
                var incHoleHit = incHole.includes(88);
                delete Array.prototype[1];
                out.push(
                    p0, p1, p2, p3, pa[5], pa[pa.length - 1], pdLen, pd[6], frzPushErr,
                    incArr.includes(incObj), incArr.includes({ k: 1 }), incArr.includes(incFn),
                    incArr.includes("al" + "pha"), incArr.includes("beta"), incArr.includes(""),
                    incArr.includes(-0), incArr.includes(NaN), incArr.includes(1234567890.5),
                    incArr.includes(null), incArr.includes(undefined), incArr.includes(false), incArr.includes(true),
                    incDbl.includes(0), incDbl.includes(NaN), incDbl.includes(4.5), incDbl.includes(9.5),
                    incHoleHit
                );
            }

            runOwnedDoubles();
            runGlobals();
            runMegaPic();
            runMath();
            runColl();
            runJoin();
            runPushIncludes();
            out.join(";")
            """#

        let expected = [
            // 1. owned boxed doubles
            "101.5", "-52.5", "200.5", "101.5", "3.75", "99.5", "302", "999.5", "5.5", "true", "true",
            // 2. globals
            "20", "100.5", "500000000", "51.25",
            // 3. megamorphic PIC sentinel + epoch invalidation
            "9800", "16800",
            // 4. Math.*
            "4", "3.25", "-4", "-3", "-3", "true", "true", "true", "true", "true", "3", "4.5", "1005",
            // 5. Map/Set
            "6340", "40", "777", "11", "22", "33", "44", "55", "66",
            "true", "true", "true", "true", "false", "false",
            // 6. Array.join
            "", "hello", "🎉", "", "a|0|-42|268435455|-268435456|true|false|||z",
            "<div>123</div>", "1000000,-2147483648,0", "1.5,2.5", "a-β", "1:H:3", "RangeError:sep",
            // 7. Array.push + includes
            "0", "1", "6", "30", "20.5", "23", "7", "7.5", "TypeError",
            "true", "false", "true", "true", "false", "true",
            "true", "true", "true", "true", "false", "true", "true",
            "true", "true", "true", "false", "true",
        ].joined(separator: ";")

        // 1. Interpreter
        let interpVm = JSVM()
        let interpVal = try interpVm.evaluate(script, moduleName: "wave2_fast_paths_interp")
        #expect(interpVm.readString(interpVal) == expected)

        // 2. Full AOT (-O3) + small nursery (triggers minor + major GC)
        let aotVm = JSVM(nurseryBytes: 32_768, oldSemiSpaceBytes: 2_097_152)
        let (aotVal, aotLib) = try aotVm.evaluateAOT(script, moduleName: "wave2_fast_paths_aot", ubsan: false)
        _ = aotLib
        #expect(aotVm.readString(aotVal) == expected)

        // 3. Full C11 AOT with Clang UBSan + gcStress = true
        let stressVm = JSVM(nurseryBytes: 32_768, oldSemiSpaceBytes: 2_097_152)
        stressVm.heap.gcStress = true
        let (stressVal, stressLib) = try stressVm.evaluateAOT(script, moduleName: "wave2_fast_paths_stress", ubsan: true)
        _ = stressLib
        #expect(stressVm.readString(stressVal) == expected)
    }

    @Test("Wave 3: inline megaGetCache, cold-bailout & SET_GLOBAL FastLeaf, upvalue hints, C Object.entries, C Array.flatMap, and boxed-first stores pass interpreter, AOT UBSan, and gcStress")
    func testWave3FastPathsConformance() throws {
        let script = #"""
            let w3Res = 0;
            function w3Sum(o) {
                w3Res += o.x + o.y;
            }

            // 1. Inline CH_PIC_MEGA_SENTINEL (own props + proto methods) + terminal SET_GLOBAL FastLeaf
            function runMegaAndSumLeaf() {
                class Base {
                    x; y;
                    constructor(a, b) { this.x = a; this.y = b; }
                    compute() { return this.x * 2 + this.y; }
                }
                class S1 extends Base { p1 = 1; compute() { return this.x + 1; } }
                class S2 extends Base { p2 = 2; compute() { return this.x + 2; } }
                class S3 extends Base { p3 = 3; compute() { return this.x + 3; } }
                class S4 extends Base { p4 = 4; compute() { return this.x + 4; } }
                class S5 extends Base { p5 = 5; compute() { return this.x + 5; } }
                class S6 extends Base { p6 = 6; compute() { return this.x + 6; } }
                const arr = [new S1(10, 1), new S2(20, 2), new S3(30, 3), new S4(40, 4), new S5(50, 5), new S6(60, 6)];
                let mSum = 0;
                for (let r = 0; r < 15; r++) {
                    for (let i = 0; i < arr.length; i++) {
                        w3Sum(arr[i]);
                        mSum += arr[i].compute();
                    }
                }
                // Mutate prototype method -> bumps picEpoch -> invalidates megamorphic method sentinel
                S6.prototype.compute = function() { return this.x + 100; };
                const afterMut = arr[5].compute();
                return w3Res + ":" + mSum + ":" + afterMut;
            }

            // 2. IIFE upvalue callee hints + cold-branch bailout FastLeaf (`invariant`) + NEW_ARRAY ctor leaves
            const runIIFE = (function() {
                let idCounter = 1;
                function invariant(cond, msg) {
                    if (!cond) {
                        throw new RangeError(msg);
                    }
                }
                function slowPath(x) { return x * 100; }
                function allocThenMaybeBail(x) {
                    const box = { v: x + 1 };
                    if (x > 0) return box;
                    return slowPath(x);
                }
                class Ctx {
                    constructor(k) { this.key = k; this.counter = 0; }
                }
                class Node {
                    constructor(key, id, ch) {
                        this.key = key;
                        this.id = id;
                        this.children = ch || [];
                    }
                }
                function makeNode(parent, ch) {
                    invariant(parent !== null, "bad parent");
                    const ctx = new Ctx(parent.key + "_" + parent.counter++);
                    return new Node(ctx.key, idCounter++, ch);
                }
                return function() {
                    const root = new Ctx("r");
                    let totalId = 0, emptyCh = 0;
                    for (let i = 0; i < 40; i++) {
                        const n = makeNode(root, i % 2 === 0 ? null : [i]);
                        totalId += n.id;
                        if (n.children.length === 0) emptyCh++;
                    }
                    let invErr = "";
                    try { invariant(false, "boom"); } catch (e) { invErr = e.name + ":" + e.message; }
                    const b1 = allocThenMaybeBail(5);
                    const b2 = allocThenMaybeBail(-3);
                    return totalId + ":" + emptyCh + ":" + invErr + ":" + b1.v + ":" + b2;
                };
            })();

            // 3. Fast C Object.entries (empty, inline, overflow, boxed-double unsharing, getter, non-enum, deleted, index order)
            function runObjectEntries() {
                const emptyLen = Object.entries({}).length;
                const p1 = { a: "hi", b: 1.5, c: true, d: null };
                // Warm cache + hit C fast path
                let last = null;
                for (let i = 0; i < 10; i++) last = Object.entries(p1);
                // Mutate owned boxed double after Object.entries; snapshot must NOT change!
                p1.b = 999.5;
                const snapB = last[1][1];
                // Overflow object (6 props)
                const ov = { k1: 1, k2: 2, k3: 3, k4: 4, k5: 5, k6: 6 };
                let ovE = null;
                for (let i = 0; i < 5; i++) ovE = Object.entries(ov);
                // Getter, non-enumerable, deleted, index-key ordering fallbacks
                const gObj = { a: 1, get b() { return 42; } };
                const neObj = { a: 1 };
                Object.defineProperty(neObj, "hidden", { value: 9, enumerable: false });
                const delObj = { a: 1, b: 2, c: 3 };
                delete delObj.b;
                const idxObj = { z: 1, "2": 2, a: 3, "0": 4 };
                return [
                    emptyLen, last[0].join("="), snapB, p1.b, ovE.length, ovE[5].join("="),
                    Object.entries(gObj).map(e => e.join("=")).join(","),
                    Object.entries(neObj).map(e => e.join("=")).join(","),
                    Object.entries(delObj).map(e => e.join("=")).join(","),
                    Object.entries(idxObj).map(e => e.join("=")).join(",")
                ].join("|");
            }

            // 4. Fast C Array.prototype.flatMap (empty, nested dense, scalar, PACKED_DOUBLE, holes, Proxy, revoked Proxy, species)
            function runFlatMap() {
                const fEmpty = [].flatMap(x => [x]);
                const fNested = [1, 2, 3].flatMap(x => x === 2 ? [] : [x, x * 10]);
                const fScalar = [1, 2, 3].flatMap(x => x + 100);
                const fDbl = [1, 2].flatMap(x => [x + 0.5, x + 0.25]);
                const fHoles = [1, , 3].flatMap(x => [x, , x + 1]);
                const fProxy = [1, 2].flatMap(x => new Proxy([x, x + 10], {}));
                const rev = Proxy.revocable([1], {});
                rev.revoke();
                let revErr = "";
                try { [1].flatMap(() => rev.proxy); } catch (e) { revErr = e.name; }
                const fThis = [2, 3].flatMap(function(x) { return [x * this.k]; }, { k: 5 });
                class SubArr extends Array {}
                const fSub = new SubArr(1, 2).flatMap(x => [x, x + 1]);
                return [
                    fEmpty.length, fNested.join(","), fScalar.join(","), fDbl.join(","),
                    fHoles.join(","), fProxy.join(","), revErr, fThis.join(","),
                    (fSub instanceof SubArr), fSub.join(",")
                ].join("|");
            }

            // 5. Boxed-double-first transitions & array method PIC + monkey-patch
            function runBoxedTransitionsAndArrProto() {
                const o = { v: 1.5, s: "ok", f: function() { return 7; }, u: undefined };
                o.v = 2.5;
                o.v = 4;      // integer into owned boxed double
                o.v = -0.0;
                const negZ = Object.is(o.v, -0);
                o.v = NaN;
                const isN = Number.isNaN(o.v);
                o.v = "str";  // non-number overwrites boxed double slot
                const asStr = o.v;
                o.v = 3.25;   // back to owned boxed double
                const a = [1, 2, 3];
                const origPush = Array.prototype.push;
                let patchSum = 0;
                for (let i = 0; i < 4; i++) patchSum += a.push(i + 10);
                Array.prototype.push = function(x) { return x + 900; };
                const patched = a.push(5);
                Array.prototype.push = origPush;
                return [negZ, isN, asStr, o.v, o.s, o.f(), o.u === undefined, patchSum, patched].join("|");
            }

            [
                runMegaAndSumLeaf(),
                runIIFE(),
                runObjectEntries(),
                runFlatMap(),
                runBoxedTransitionsAndArrProto()
            ].join(";;")
            """#

        let expected = [
            "3465:3465:160",
            "820:20:RangeError:boom:6:-300",
            "0|a=hi|1.5|999.5|6|k6=6|a=1,b=42|a=1|a=1,c=3|0=4,2=2,z=1,a=3",
            "0|1,10,3,30|101,102,103|1.5,1.25,2.5,2.25|1,2,3,4|1,11,2,12|TypeError|10,15|true|1,2,2,3",
            "true|true|str|3.25|ok|7|true|22|905",
        ].joined(separator: ";;")

        // 1. Interpreter
        let interpVm = JSVM()
        let interpVal = try interpVm.evaluate(script, moduleName: "wave3_fast_paths_interp")
        #expect(interpVm.readString(interpVal) == expected)

        // 2. Full AOT (-O3) + small nursery
        let aotVm = JSVM(nurseryBytes: 32_768, oldSemiSpaceBytes: 2_097_152)
        let (aotVal, aotLib) = try aotVm.evaluateAOT(script, moduleName: "wave3_fast_paths_aot", ubsan: false)
        _ = aotLib
        #expect(aotVm.readString(aotVal) == expected)

        // 3. Full C11 AOT with Clang UBSan + gcStress = true
        let stressVm = JSVM(nurseryBytes: 32_768, oldSemiSpaceBytes: 2_097_152)
        stressVm.heap.gcStress = true
        let (stressVal, stressLib) = try stressVm.evaluateAOT(script, moduleName: "wave3_fast_paths_stress", ubsan: true)
        _ = stressLib
        #expect(stressVm.readString(stressVal) == expected)
    }

    @Test("Cold startup fast paths (trusted .chbc v2 lazy atoms & regex literals, Array.from string, for-in plain chain, lazy method/accessor names) match interpreter, AOT UBSan, and GC stress")
    func testColdStartupFastPaths() throws {
        let script = #"""
            // 1. RegExp literals (empty, canonical flags, unsorted flags, repeated calls, lazy exec/test/source/flags, functional replace)
            function testRegexLiterals() {
                const r0 = /abc/;
                const r1 = /foo(\d+)/gi;
                const r2 = /bar/ig; // unsorted flags must still normalize to "gi"
                const r3 = /(?:)/;
                const unused = /never_executed_[a-z]{2,4}/gmy;
                const m = r1.exec("xxFOO42yy");
                // Functional replace via native C engine (ASCII + captures + non-ASCII return + sticky + zero-len)
                const uuid = "xx-4x-yx".replace(/[xy]/g, (c, idx) => c === "x" ? String(idx) : "Y");
                const capRep = "ab a".replace(/(a)(b)?/g, (all, g1, g2, pos) => (g2 ? g2 + g1 : g1.toUpperCase()) + "@" + pos);
                const uniRep = "hi!".replace(/i/g, () => "😀");
                const stickyRe = /[a-z]/y;
                stickyRe.lastIndex = 1;
                const stickyRep = "0ab".replace(stickyRe, (c) => c.toUpperCase());
                const zeroRep = "ab".replace(/c*/g, () => ".");
                return [
                    r0.source, r0.flags, r0.test("zabc"),
                    r1.flags, m ? m[1] : "null", r1.lastIndex,
                    r2.flags, r2.test("BAR"),
                    r3.source, unused.flags,
                    uuid, capRep, uniRep, stickyRep, stickyRe.lastIndex, zeroRep
                ].join("|");
            }

            // 2. Array.from on ASCII, Unicode, surrogate pairs, mapFn + thisArg, throw -> IteratorClose, and mutated iterator bailout
            function testArrayFromString() {
                const a1 = Array.from("hello");
                const a2 = Array.from("abcd", function(ch, i) { return ch.charCodeAt(0) + i + this.bias; }, { bias: 10 });
                const a3 = Array.from("A😀é\uD83D\uDE80");
                const a4 = Array.from("😀x", (ch, i) => ch + ":" + i);
                // Spec IteratorClose on mapFn throw
                let closed = 0;
                const strIterProto = Object.getPrototypeOf(""[Symbol.iterator]());
                strIterProto.return = function() { closed++; return { value: undefined, done: true }; };
                let caught = "";
                try {
                    Array.from("abc", (ch, i) => { if (i === 1) throw new Error("stop"); return ch; });
                } catch (e) {
                    caught = e.message;
                }
                delete strIterProto.return;
                // Mutated String.prototype[Symbol.iterator] must bail out to general path
                const origIter = String.prototype[Symbol.iterator];
                String.prototype[Symbol.iterator] = function* () { yield "X"; yield "Y"; };
                const a5 = Array.from("ignored", (c, i) => c + i);
                String.prototype[Symbol.iterator] = origIter;
                return [
                    a1.join("-"), a2.join(","), a3.length, a3.join("|"), a4.join(","),
                    closed, caught, a5.join(",")
                ].join("|");
            }

            // 3. __ch_for_in_keys plain chain walker (null proto, pristine Object.prototype, shadowing, non-enumerable shadowing, indices, Proxy)
            function testForInChains() {
                const collect = (o) => { const ks = []; for (const k in o) ks.push(k); return ks.join(","); };
                const oNull = Object.create(null);
                oNull.b = 1; oNull[2] = 2; oNull[0] = 3; oNull.a = 4;
                const oPlain = { z: 1, 1: 2, a: 3 };
                Object.defineProperty(oPlain, "hidden", { value: 9, enumerable: false });
                const grand = { g: 1, shared: 2, shadowedByNonEnum: 3 };
                const parent = Object.create(grand);
                parent.p = 10;
                Object.defineProperty(parent, "shadowedByNonEnum", { value: 99, enumerable: false });
                const child = Object.create(parent);
                child.c = 20;
                child.shared = 30;
                child[1] = 40;
                const proxy = new Proxy({ px: 1, py: 2 }, {
                    ownKeys() { return ["py", "px"]; },
                    getOwnPropertyDescriptor(t, k) { return { enumerable: true, configurable: true, value: t[k] }; }
                });
                // Object.entries on plain object with mixed array-index + string keys + non-enum + getter
                const entObj = { z: 1, 10: "ten", 2: "two", a: 3, 0: "zero" };
                Object.defineProperty(entObj, "skip", { value: 99, enumerable: false });
                Object.defineProperty(entObj, "g", { get() { return 42; }, enumerable: true });
                const entStr = Object.entries(entObj).map(([k, v]) => k + "=" + v).join(",");
                // Long literal (> 64 bytes) to exercise C mapped external string cell + minor GC promotion
                const longLit = "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef_TAIL";
                return [
                    collect(oNull),
                    collect(oPlain),
                    collect(child),
                    collect(proxy),
                    collect(Object.prototype),
                    entStr,
                    longLit.length + ":" + longLit.endsWith("_TAIL")
                ].join("|");
            }

            // 4. __ch_def_method and __ch_def_accessor lazy closure .name, descriptors, getter+setter merge, computed & symbol keys
            function testMethodsAndAccessors() {
                const sym = Symbol("mySym");
                const sym2 = Symbol("mySym2");
                const dyn = "compKey";
                class Box {
                    constructor(v) { this._v = v; }
                    double() { return this._v * 2; }
                    get val() { return this._v; }
                    set val(x) { this._v = x; }
                    [dyn]() { return this._v + 1; }
                    [sym]() { return this._v + 2; }
                    get [sym2]() { return this._v + 3; }
                    static make(v) { return new Box(v); }
                }
                const lit = {
                    _x: 5,
                    get x() { return this._x; },
                    set x(v) { this._x = v * 10; }
                };
                const b = Box.make(4);
                b.val = 7;
                lit.x = 3;
                const dMethod = Object.getOwnPropertyDescriptor(Box.prototype.double, "name");
                const dVal = Object.getOwnPropertyDescriptor(Box.prototype, "val");
                const dLit = Object.getOwnPropertyDescriptor(lit, "x");
                return [
                    Box.prototype.double.name,
                    dMethod.value, dMethod.writable, dMethod.enumerable, dMethod.configurable,
                    dVal.get.name, dVal.set.name, dVal.enumerable, dVal.configurable,
                    Box.prototype[dyn].name, Box.prototype[sym].name,
                    Object.getOwnPropertyDescriptor(Box.prototype, sym2).get.name,
                    Box.make.name,
                    dLit.get.name, dLit.set.name, dLit.enumerable,
                    b.double(), b[dyn](), b[sym](), b[sym2], lit.x
                ].join("|");
            }

            // Exercise cold -> warm promotion as well
            var out = "";
            for (let iter = 0; iter < 5; iter++) {
                out = [
                    testRegexLiterals(),
                    testArrayFromString(),
                    testForInChains(),
                    testMethodsAndAccessors()
                ].join(";;");
            }
            out;
            """#

        let expected = [
            "abc||true|gi|42|7|gi|true|(?:)|gmy|01-44-Y7|ba@0 A@3|h😀!|0Ab|2|.a.b.",
            "h-e-l-l-o|107,109,111,113|4|A|😀|é|🚀|😀:0,x:1|1|stop|X0,Y1",
            "0,2,b,a|1,z,a|1,c,shared,p,g|py,px||0=zero,2=two,10=ten,z=1,a=3,g=42|69:true",
            "double|double|false|false|true|get val|set val|false|true|compKey|[mySym]|get [mySym2]|make|get x|set x|true|14|8|9|10|30",
        ].joined(separator: ";;")

        // 1. Standard interpreter
        let interpVm = JSVM()
        let interpVal = try interpVm.evaluate(script, moduleName: "cold_startup_interp")
        #expect(interpVm.readString(interpVal) == expected)

        // 2. Trusted Release .chbc v2 (skipBytecodeChecksum: true) with small nursery (real minor + major GC
        //    while C cold materialization & C mapped string loader are active!)
        let bc = try JSCompiler.compile(script, moduleName: "cold_startup_mapped")
        let bytes = bc.serialized()
        let mappedImg = try bytes.withUnsafeBytes { try MappedBytecodeImage(copying: $0, verifyChecksum: false) }
        let trustedVm = JSVM(
            nurseryBytes: 16_384,
            oldSemiSpaceBytes: 2_097_152,
            configuration: JSVMConfiguration(skipBytecodeChecksum: true)
        )
        let trustedMod = try trustedVm.loadMappedModule(mappedImg)
        let trustedVal = try trustedVm.run(trustedMod)
        #expect(trustedVm.readString(trustedVal) == expected)
        #expect(trustedVm.heap.minorGCs >= 1)
        try trustedVm.collectMajorGC()
        let trustedVal2 = try trustedVm.run(trustedMod)
        #expect(trustedVm.readString(trustedVal2) == expected)

        // 2b. Trusted Release .chbc v2 under gcStress = true
        let trustedStressVm = JSVM(
            nurseryBytes: 32_768,
            oldSemiSpaceBytes: 2_097_152,
            configuration: JSVMConfiguration(skipBytecodeChecksum: true)
        )
        trustedStressVm.heap.gcStress = true
        let trustedStressMod = try trustedStressVm.loadMappedModule(mappedImg)
        let trustedStressVal = try trustedStressVm.run(trustedStressMod)
        #expect(trustedStressVm.readString(trustedStressVal) == expected)
        #expect(trustedStressVm.heap.minorGCs > 10)

        // 3. Full C11 AOT with Clang UBSan + gcStress = true
        let stressVm = JSVM(nurseryBytes: 32_768, oldSemiSpaceBytes: 2_097_152)
        stressVm.heap.gcStress = true
        let (stressVal, stressLib) = try stressVm.evaluateAOT(script, moduleName: "cold_startup_aot_ubsan", ubsan: true)
        _ = stressLib
        #expect(stressVm.readString(stressVal) == expected)
    }

    @Test("JSTimerScheduler and chamois CLI timers (setTimeout, clearTimeout, setInterval, clearInterval, args, microtask order, top-level await) pass interpreter, AOT UBSan, and GC stress")
    func testTimersSchedulerAndCLI() throws {
        let script = #"""
            const log = [];

            // Invalid callback throws TypeError
            let badCbThrew = false;
            try { setTimeout("not-a-fn", 0); } catch (e) { badCbThrew = e instanceof TypeError; }
            if (!badCbThrew) throw new Error("expected TypeError for non-callable callback");

            // Non-numeric / null / undefined / out-of-range cancel ids are safe no-ops
            clearTimeout();
            clearTimeout(undefined);
            clearTimeout(null);
            clearTimeout("abc");
            clearTimeout(1e30);
            clearTimeout(Infinity);
            clearTimeout(NaN);
            clearInterval(-1);

            // Microtask draining between equal-deadline timers + extra args + valueOf delay coercion
            let cancelSiblingId = 0;
            const t1 = setTimeout((a, b) => {
                log.push("t1:" + a + ":" + b);
                clearTimeout(cancelSiblingId);
                Promise.resolve().then(() => log.push("m1"));
            }, { valueOf() { const tmp = { pad: "gc" }; return tmp.pad ? 0 : 1; } }, "hi", 42);
            cancelSiblingId = setTimeout(() => {
                log.push("should-not-run");
            }, 0);
            const t3 = setTimeout((x) => {
                log.push("t3:" + x);
                Promise.resolve().then(() => log.push("m3"));
            }, 0, "ok");

            // Cross-clear: clearTimeout cancels an interval, clearInterval cancels a timeout
            const crossInt = setInterval(() => log.push("bad-int"), 0);
            clearTimeout(crossInt);
            const crossTo = setTimeout(() => log.push("bad-to"), 0);
            clearInterval(crossTo);

            // setInterval fires 3 times with args and self-cancels, then resolves a gate for async/await
            let ticks = 0;
            let resolveGate;
            const gate = new Promise((r) => { resolveGate = r; });
            const iv = setInterval((tag) => {
                ticks += 1;
                log.push(tag + ticks);
                if (ticks === 3) {
                    clearInterval(iv);
                    resolveGate();
                }
            }, 2, "iv");

            // async/await over setTimeout (starts after interval finishes, so order is 100% deterministic)
            (async () => {
                await gate;
                await new Promise((resolve) => setTimeout(resolve, 5));
                log.push("awaited:" + typeof t1 + ":" + (t3 > t1));
            })();

            globalThis.__timerLog = log;
            """#

        let expected = "t1:hi:42|m1|t3:ok|m3|iv1|iv2|iv3|awaited:number:true"

        // 1. Interpreter
        do {
            let vm = JSVM()
            let timers = try vm.installTimers()
            _ = try vm.evaluate(script, moduleName: "timers_interp")
            try timers.drain(on: vm)
            #expect(!timers.hasPending)
            let joined = try vm.evaluate("__timerLog.join('|')")
            #expect(vm.readString(joined) == expected)
        }

        // 2. Full C11 AOT (UBSan) + gcStress = true
        do {
            let vm = JSVM(nurseryBytes: 32_768, oldSemiSpaceBytes: 2_097_152)
            vm.heap.gcStress = true
            let timers = try vm.installTimers()
            let (_, lib) = try vm.evaluateAOT(script, moduleName: "timers_aot_ubsan", ubsan: true)
            try withExtendedLifetime(lib) {
                try timers.drain(on: vm)
            }
            #expect(!timers.hasPending)
            #expect(vm.heap.minorGCs > 10)
            let joined = try vm.evaluate("__timerLog.join('|')")
            #expect(vm.readString(joined) == expected)
        }

        // 3. End-to-end chamois CLI (`-e` and top-level `await` ESM file)
        if let chamoisBin = Self.builtChamoisCLIURL() {
            func runCLI(_ args: [String]) throws -> (Int32, String) {
                let proc = Process()
                proc.executableURL = chamoisBin
                proc.arguments = args
                let outPipe = Pipe()
                let errPipe = Pipe()
                proc.standardOutput = outPipe
                proc.standardError = errPipe
                try proc.run()
                let outData = outPipe.fileHandleForReading.readDataToEndOfFile()
                let errData = errPipe.fileHandleForReading.readDataToEndOfFile()
                proc.waitUntilExit()
                let stdout = String(data: outData, encoding: .utf8) ?? ""
                let stderr = String(data: errData, encoding: .utf8) ?? ""
                if proc.terminationStatus != 0 {
                    Issue.record("chamois CLI failed (\(proc.terminationStatus)): \(stderr)")
                }
                return (proc.terminationStatus, stdout.trimmingCharacters(in: .whitespacesAndNewlines))
            }

            let (st1, out1) = try runCLI([
                "-e",
                """
                const out = [];
                let n = 0;
                setTimeout((v) => out.push("t" + v), 0, 9);
                const id = setInterval(() => {
                    out.push("i" + (++n));
                    if (n === 2) { clearInterval(id); console.log(out.join(",")); }
                }, 2);
                """
            ])
            #expect(st1 == 0)
            #expect(out1 == "t9,i1,i2")

            let fm = FileManager.default
            let tmp = fm.temporaryDirectory.appendingPathComponent("chamois-timers-\(UUID().uuidString)", isDirectory: true)
            try fm.createDirectory(at: tmp, withIntermediateDirectories: true)
            defer { try? fm.removeItem(at: tmp) }
            let esmURL = tmp.appendingPathComponent("tla.mjs")
            try """
            await new Promise((r) => setTimeout(r, 5));
            console.log("tla-done");
            """.write(to: esmURL, atomically: false, encoding: .utf8)

            let (st2, out2) = try runCLI([esmURL.path])
            #expect(st2 == 0)
            #expect(out2 == "tla-done")

            let (st3, out3) = try runCLI([
                "--aot", "-e",
                "setTimeout((a, b) => console.log('aot:' + (a + b)), 3, 20, 22);"
            ])
            #expect(st3 == 0)
            #expect(out3 == "aot:42")
        }
    }

    @Test("Swift async/await <-> JS Promise bridge (JSEventLoop, asyncFunction, asyncMethod, LockedJSVM.awaitPromise/evaluateAsync) passes interpreter, AOT UBSan, and gcStress")
    func testAsyncPromiseBridgeAndEventLoop() async throws {
        final class AsyncWorker: @unchecked Sendable {
            let prefix: String
            init(prefix: String) { self.prefix = prefix }
            func compute(_ x: Int) async throws -> String {
                try await Task.sleep(for: .milliseconds(3))
                if x < 0 {
                    throw VMError.jsException("RangeError: negative input \(x)")
                }
                return "\(prefix):\(x * 3)"
            }
        }

        // 1. LockedJSVM + asyncFunction + asyncMethod + evaluateAsync
        let locked = LockedJSVM(nurseryBytes: 64 * 1024, oldSemiSpaceBytes: 2 * 1024 * 1024)
        _ = try locked.installEventLoop()

        try locked.withVM { vm in
            try vm.registerModule(named: "HostAsync") { mod in
                try mod.asyncFunction("addDelayed") { (a: Int, b: Int) async throws -> Int in
                    try await Task.sleep(for: .milliseconds(4))
                    return a + b
                }
                try mod.asyncFunction("failLater") { () async throws -> String in
                    try await Task.sleep(for: .milliseconds(2))
                    throw VMError.jsException("TypeError: boom-async")
                }
                try mod.asyncVoidFunction("ping") { () async throws in
                    try await Task.sleep(for: .milliseconds(2))
                }
            }
            try vm.registerClass(AsyncWorker.self, named: "AsyncWorker") { cls in
                cls.constructor { (prefix: String) in AsyncWorker(prefix: prefix) }
                try cls.asyncMethod("compute") { (worker: AsyncWorker, x: Int) async throws -> String in
                    try await worker.compute(x)
                }
            }
        }

        let combined: String = try await locked.evaluateAsync("""
            (async () => {
                const sum = await HostAsync.addDelayed(19, 23);
                await HostAsync.ping();
                const w = new AsyncWorker("job");
                const computed = await w.compute(7);
                let caught = "";
                try {
                    await HostAsync.failLater();
                } catch (e) {
                    caught = e.name + ":" + e.message;
                }
                let classCaught = "";
                try {
                    await w.compute(-1);
                } catch (e) {
                    classCaught = e.name + ":" + e.message;
                }
                const afterTimer = await new Promise((r) => setTimeout(() => r(sum + 100), 4));
                return computed + "|" + afterTimer + "|" + caught + "|" + classCaught;
            })()
            """, as: String.self)
        #expect(combined == "job:21|142|TypeError:boom-async|RangeError:negative input -1")

        // Rejected Promise surfaces as VMError.jsException in Swift async await
        var sawRejection = false
        do {
            let _: Int = try await locked.evaluateAsync(
                "Promise.reject(new RangeError('bad-val'))",
                as: Int.self
            )
        } catch let err as VMError {
            if case .jsException(let msg) = err {
                sawRejection = msg.contains("RangeError") && msg.contains("bad-val")
            }
        }
        #expect(sawRejection)

        // Never-settling Promise fails cleanly instead of hanging forever
        var sawPendingErr = false
        do {
            let _: Int = try await locked.evaluateAsync("new Promise(() => {})", as: Int.self)
        } catch {
            sawPendingErr = true
        }
        #expect(sawPendingErr)

        // 2. Synchronous JSVM.awaitPromise + createPromise + AOT UBSan + gcStress
        let aotVm = JSVM(nurseryBytes: 32_768, oldSemiSpaceBytes: 2_097_152)
        aotVm.heap.gcStress = true
        _ = try aotVm.installEventLoop()
        try aotVm.registerModule(named: "FastHost") { mod in
            try mod.asyncFunction("square") { (n: Int) async throws -> Int in
                try await Task.sleep(for: .milliseconds(2))
                return n * n
            }
        }
        let nativePromise = try aotVm.createPromise {
            try await Task.sleep(for: .milliseconds(2))
            return .number(11)
        }
        try aotVm.setGlobal("nativeSeed", nativePromise)

        let (aotPromise, aotLib) = try aotVm.evaluateAOT("""
            (async () => {
                const seed = await nativeSeed;
                const sq = await FastHost.square(seed);
                return sq + 1;
            })()
            """, moduleName: "async_bridge_aot", ubsan: true)
        let resolvedVal = try withExtendedLifetime(aotLib) {
            try aotVm.awaitPromise(aotPromise)
        }
        #expect(resolvedVal.asNumber == 122.0)
        #expect(aotVm.heap.minorGCs > 5)
    }

    @Test("Opt-in Web globals (atob/btoa, TextEncoder/TextDecoder, structuredClone, crypto, URL/URLSearchParams, Headers/Request/Response/fetch) pass interpreter, AOT UBSan, gcStress, and CLI")
    func testWebGlobalsAndCLI() throws {
        final class MockFetchProtocol: URLProtocol, @unchecked Sendable {
            override class func canInit(with request: URLRequest) -> Bool { true }
            override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
            override func startLoading() {
                guard let url = request.url else {
                    client?.urlProtocol(self, didFailWithError: URLError(.badURL))
                    return
                }
                let path = url.path
                let method = request.httpMethod ?? "GET"
                let status: Int
                let body: Data
                let headers: [String: String]
                if path == "/json" {
                    status = 200
                    body = Data("{\"ok\":true,\"method\":\"\(method)\",\"query\":\"\(url.query ?? "")\"}".utf8)
                    headers = ["Content-Type": "application/json", "X-Custom": "chamois-test"]
                } else if path == "/echo" {
                    status = 201
                    var reqBody = request.httpBody ?? Data()
                    if reqBody.isEmpty, let stream = request.httpBodyStream {
                        stream.open()
                        var buf = [UInt8](repeating: 0, count: 1024)
                        while stream.hasBytesAvailable {
                            let n = stream.read(&buf, maxLength: buf.count)
                            if n > 0 { reqBody.append(contentsOf: buf[0..<n]) }
                            else { break }
                        }
                        stream.close()
                    }
                    let xHeader = request.value(forHTTPHeaderField: "x-token") ?? ""
                    body = Data("\(method)|\(xHeader)|\(String(decoding: reqBody, as: UTF8.self))".utf8)
                    headers = ["Content-Type": "text/plain"]
                } else {
                    status = 404
                    body = Data("not found".utf8)
                    headers = ["Content-Type": "text/plain"]
                }
                let resp = HTTPURLResponse(url: url, statusCode: status, httpVersion: "HTTP/1.1", headerFields: headers)!
                client?.urlProtocol(self, didReceive: resp, cacheStoragePolicy: .notAllowed)
                client?.urlProtocol(self, didLoad: body)
                client?.urlProtocolDidFinishLoading(self)
            }
            override func stopLoading() {}
        }

        let cfg = URLSessionConfiguration.ephemeral
        cfg.protocolClasses = [MockFetchProtocol.self]
        let mockSession = URLSession(configuration: cfg)

        let script = #"""
            (async () => {
                // 1. atob / btoa
                if (btoa("Hello, Chamois!") !== "SGVsbG8sIENoYW1vaXMh") throw "btoa";
                if (atob("  SGVsbG8s\nIENoYW1vaXMh ") !== "Hello, Chamois!") throw "atob";
                let btoaThrew = false;
                try { btoa("😀"); } catch (e) { btoaThrew = true; }
                if (!btoaThrew) throw "btoa-unicode";

                // 2. TextEncoder / TextDecoder
                const enc = new TextEncoder();
                if (enc.encoding !== "utf-8") throw "te-enc";
                const utf8 = enc.encode("Hi 🚀!");
                if (!(utf8 instanceof Uint8Array) || utf8.length !== 8) throw "te-len:" + utf8.length;
                const dec = new TextDecoder("utf-8");
                if (dec.encoding !== "utf-8" || dec.decode(utf8) !== "Hi 🚀!") throw "td-roundtrip";
                const intoBuf = new Uint8Array(5);
                const intoRes = enc.encodeInto("Hi 🚀!", intoBuf);
                if (intoRes.read !== 3 || intoRes.written !== 3) throw "te-into:" + JSON.stringify(intoRes);
                const bomBytes = new Uint8Array([0xEF, 0xBB, 0xBF, 0x41, 0x42]);
                if (new TextDecoder().decode(bomBytes) !== "AB") throw "td-bom-strip";
                if (new TextDecoder("utf-8", { ignoreBOM: true }).decode(bomBytes).charCodeAt(0) !== 0xFEFF) throw "td-bom-keep";
                let fatalThrew = false;
                try { new TextDecoder("utf-8", { fatal: true }).decode(new Uint8Array([0xFF, 0xFE])); } catch (e) { fatalThrew = true; }
                if (!fatalThrew) throw "td-fatal";

                // 3. structuredClone (cycles, Date, RegExp, Map, Set, TypedArray shared buffer, transfer, DataCloneError)
                const sharedBuf = new ArrayBuffer(8);
                const v1 = new Uint8Array(sharedBuf, 0, 4);
                const v2 = new Uint8Array(sharedBuf, 4, 4);
                v1[0] = 77; v2[0] = 88;
                const orig = {
                    n: 42,
                    b: 12345678901234567890n,
                    d: new Date(1700000000000),
                    r: /abc+/gi,
                    m: new Map([["k", [1, 2]]]),
                    s: new Set(["x", "y"]),
                    v1,
                    v2,
                    err: new TypeError("oops", { cause: "root" }),
                };
                orig.self = orig;
                const copy = structuredClone(orig);
                if (copy === orig || copy.self !== copy) throw "sc-cycle";
                if (copy.b !== 12345678901234567890n || copy.d.getTime() !== 1700000000000 || copy.d === orig.d) throw "sc-date-bi";
                if (copy.r.source !== "abc+" || copy.r.flags !== "gi" || copy.r === orig.r) throw "sc-re";
                if (copy.m.get("k")[1] !== 2 || copy.m === orig.m || !copy.s.has("y")) throw "sc-coll";
                if (copy.v1.buffer !== copy.v2.buffer || copy.v1.buffer === orig.v1.buffer) throw "sc-shared-ab";
                copy.v1[0] = 99;
                if (orig.v1[0] !== 77 || copy.v2[0] !== 88) throw "sc-ab-iso";
                if (copy.err.name !== "TypeError" || copy.err.message !== "oops" || copy.err.cause !== "root") throw "sc-err";

                const xferBuf = new ArrayBuffer(4);
                new Uint8Array(xferBuf).set([1, 2, 3, 4]);
                const xferClone = structuredClone(xferBuf, { transfer: [xferBuf] });
                if (!xferBuf.detached || xferClone.byteLength !== 4 || new Uint8Array(xferClone)[3] !== 4) throw "sc-transfer";
                let fnCloneThrew = false;
                try { structuredClone(() => {}); } catch (e) { fnCloneThrew = true; }
                if (!fnCloneThrew) throw "sc-fn";

                // 4. crypto (getRandomValues, randomUUID, subtle.digest)
                const rnd = new Uint8Array(32);
                const ret = crypto.getRandomValues(rnd);
                if (ret !== rnd) throw "crypto-ret";
                let anyNonZero = false;
                for (let i = 0; i < rnd.length; i++) if (rnd[i] !== 0) anyNonZero = true;
                if (!anyNonZero) throw "crypto-zero";
                const uuid = crypto.randomUUID();
                if (!/^[0-9a-f]{8}-[0-9a-f]{4}-4[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$/.test(uuid)) throw "crypto-uuid:" + uuid;
                const digestBuf = await crypto.subtle.digest("SHA-256", enc.encode("abc"));
                const digestHex = Array.from(new Uint8Array(digestBuf)).map(x => x.toString(16).padStart(2, "0")).join("");
                if (digestHex !== "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad") throw "crypto-sha256:" + digestHex;

                // 5. URL & URLSearchParams
                const u = new URL("/api/v1?a=1&b=two#sec", "https://example.com:8443");
                if (u.origin !== "https://example.com:8443" || u.hostname !== "example.com" || u.port !== "8443" || u.pathname !== "/api/v1" || u.hash !== "#sec") throw "url-parts:" + u.href;
                if (u.searchParams.get("b") !== "two" || u.searchParams.size !== 2) throw "url-sp-get";
                u.searchParams.append("c", "hello world");
                if (u.search !== "?a=1&b=two&c=hello+world") throw "url-sp-live:" + u.search;
                u.search = "?x=9";
                if (u.searchParams.get("x") !== "9" || u.searchParams.has("a")) throw "url-search-sync";
                if (!URL.canParse("https://chamois.dev") || URL.canParse("not a url") || URL.parse("bad") !== null) throw "url-static";
                const sp = new URLSearchParams([["k", "1"], ["k", "2"]]);
                if (sp.getAll("k").join(",") !== "1,2") throw "sp-getAll";
                const spEntries = [];
                for (const [k, v] of sp) spEntries.push(k + "=" + v);
                if (spEntries.join("&") !== "k=1&k=2") throw "sp-iter";

                // 6. Headers, Response, Request, fetch (mock URLSession)
                const h = new Headers({ "Content-Type": "text/plain" });
                h.append("X-Test", "one");
                h.append("x-test", "two");
                if (h.get("X-TEST") !== "one, two" || !h.has("content-type")) throw "headers";

                const localResp = Response.json({ hello: "world" }, { status: 201 });
                if (!localResp.ok || localResp.status !== 201 || localResp.headers.get("content-type") !== "application/json") throw "resp-static";
                const clonedResp = localResp.clone();
                if ((await localResp.json()).hello !== "world" || !localResp.bodyUsed) throw "resp-json";
                if ((await clonedResp.text()) !== '{"hello":"world"}') throw "resp-clone";

                const r1 = await fetch("https://mock.test/json?ping=1");
                if (!r1.ok || r1.status !== 200 || r1.headers.get("x-custom") !== "chamois-test") throw "fetch-r1-hdr";
                const j1 = await r1.json();
                if (!j1.ok || j1.method !== "GET" || j1.query !== "ping=1") throw "fetch-r1-body";

                const r2 = await fetch("https://mock.test/echo", {
                    method: "POST",
                    headers: { "X-Token": "secret" },
                    body: "payload-42",
                });
                if (r2.status !== 201 || (await r2.text()) !== "POST|secret|payload-42") throw "fetch-r2";

                const r3 = await fetch("https://mock.test/missing");
                if (r3.ok || r3.status !== 404 || (await r3.text()) !== "not found") throw "fetch-r3";

                return "web-globals-ok";
            })()
            """#

        // 1. Interpreter
        do {
            let vm = JSVM()
            _ = try vm.installWebGlobals(options: WebGlobalsOptions(installTimers: true, enableFetch: true, urlSession: mockSession))
            let p = try vm.evaluate(script, moduleName: "web_globals_interp")
            let res = try vm.awaitPromise(p)
            #expect(vm.readString(res) == "web-globals-ok")
        }

        // 2. Full C11 AOT (UBSan) + gcStress = true
        do {
            let vm = JSVM(nurseryBytes: 32_768, oldSemiSpaceBytes: 2_097_152)
            vm.heap.gcStress = true
            _ = try vm.installWebGlobals(options: WebGlobalsOptions(installTimers: true, enableFetch: true, urlSession: mockSession))
            let (p, lib) = try vm.evaluateAOT(script, moduleName: "web_globals_aot_ubsan", ubsan: true)
            let res = try withExtendedLifetime(lib) {
                try vm.awaitPromise(p)
            }
            #expect(vm.readString(res) == "web-globals-ok")
            #expect(vm.heap.minorGCs > 15)
        }

        // 3. Sandboxed mode omits fetch while keeping non-network Web globals
        do {
            let vm = JSVM()
            _ = try vm.installWebGlobals(options: .sandboxed)
            let check = try vm.evaluate("typeof fetch === 'undefined' && typeof TextEncoder === 'function' && typeof URL === 'function' && typeof structuredClone === 'function'")
            #expect(check == .true)
        }

        // 4. End-to-end chamois CLI
        if let chamoisBin = Self.builtChamoisCLIURL() {
            let proc = Process()
            proc.executableURL = chamoisBin
            proc.arguments = [
                "-e",
                """
                const u = new URL("https://chamois.dev/docs?x=1");
                const enc = new TextEncoder().encode(u.hostname);
                const dec = new TextDecoder().decode(enc);
                const cl = structuredClone({ host: dec, b64: btoa("ok") });
                console.log(cl.host + ":" + atob(cl.b64) + ":" + (crypto.randomUUID().length === 36));
                """
            ]
            let outPipe = Pipe()
            let errPipe = Pipe()
            proc.standardOutput = outPipe
            proc.standardError = errPipe
            try proc.run()
            let outData = outPipe.fileHandleForReading.readDataToEndOfFile()
            let errData = errPipe.fileHandleForReading.readDataToEndOfFile()
            proc.waitUntilExit()
            let stderr = String(data: errData, encoding: .utf8) ?? ""
            #expect(proc.terminationStatus == 0, "CLI failed: \(stderr)")
            let stdout = (String(data: outData, encoding: .utf8) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            #expect(stdout == "chamois.dev:ok:true")
        }
    }

    @Test("Static AOT registry (zero-dlopen auto-attach, iOS arm64 archive), PGO selective AOT from .cpuprofile, and --aot-size mode work end-to-end")
    func testStaticAOTRegistryPGOAndSizeMode() throws {
        let script = """
            function hotSum(n) {
                let acc = 0;
                for (let i = 0; i < n; i++) {
                    acc += (i * 3) ^ (i >>> 1);
                }
                return acc;
            }
            function coldHelperA(x) { return { a: x + 1, b: x + 2, c: x + 3 }; }
            function coldHelperB(x) { return coldHelperA(x).a + coldHelperA(x).b + coldHelperA(x).c; }
            function coldNeverCalled(arr) {
                let s = 0;
                for (let i = 0; i < arr.length; i++) s += arr[i].x + arr[i].y;
                return s;
            }
            hotSum(40000) + coldHelperB(5);
            """

        let bytecode = try JSCompiler.compile(script, moduleName: "pgo_demo.js")

        // 1. Record CPU profile in interpreter and round-trip .cpuprofile JSON -> PGO compileMask
        let profVm = JSVM()
        profVm.startCPUProfile(samplingIntervalUs: 50)
        let loadedProf = try profVm.loadModule(bytecode, sourceURL: "pgo_demo.js")
        let expectedVal = try profVm.run(loadedProf)
        let report = profVm.stopCPUProfile()
        let jsonData = try report.profile.toJSONData()
        let reloadedProfile = try CPUProfile.fromJSONData(jsonData)
        let pgoMask = reloadedProfile.buildPGOCompileMask(for: bytecode, sourceURL: "pgo_demo.js")
        #expect(pgoMask.count == bytecode.functions.count)
        let hotIdx = bytecode.functions.firstIndex(where: { $0.name == "hotSum" })!
        let coldNeverIdx = bytecode.functions.firstIndex(where: { $0.name == "coldNeverCalled" })!
        #expect(pgoMask[hotIdx])
        #expect(!pgoMask[coldNeverIdx])
        let selectedCount = pgoMask.filter { $0 }.count
        #expect(selectedCount >= 1 && selectedCount < bytecode.functions.count)

        // 2. Mixed-mode PGO selective AOT + UBSan + gcStress parity
        let pgoLib = try ClangAOTDriver.compileAndLoad(
            bytecode,
            options: AOTEmitOptions(symbolPrefix: "pgo_demo", compileMask: pgoMask),
            ubsan: true
        )
        let pgoVm = JSVM(nurseryBytes: 32_768, oldSemiSpaceBytes: 2_097_152)
        pgoVm.heap.gcStress = true
        let pgoLoaded = try pgoVm.loadModule(bytecode, sourceURL: "pgo_demo.js")
        try pgoVm.registerAOTModule(pgoLib.modulePointer, for: pgoLoaded)
        #expect(pgoVm.aotFunctionCount(for: pgoLoaded) == selectedCount)
        let pgoRes = try withExtendedLifetime(pgoLib) { try pgoVm.run(pgoLoaded) }
        #expect(pgoRes.asNumber == expectedVal.asNumber)

        // 3. Process-wide static AOT registry: autoAttachStaticAOT on loadModule & loadMappedModule
        JSVM.registerStaticAOTModule(pgoLib.modulePointer)
        defer { JSVM.unregisterStaticAOTModule(pgoLib.modulePointer) }
        #expect(JSVM.findStaticAOTModule(contentHash: bytecode.contentHash, functionCount: bytecode.functions.count) != nil)

        // Auto-attach on loadModule (default autoAttachStaticAOT == true)
        let autoVm = JSVM()
        let autoLoaded = try autoVm.loadModule(bytecode, sourceURL: "pgo_demo.js")
        #expect(autoVm.aotFunctionCount(for: autoLoaded) == selectedCount)
        #expect(try autoVm.run(autoLoaded).asNumber == expectedVal.asNumber)

        // Auto-attach on zero-copy mmap loadMappedModule (.chbc v2)
        let fm = FileManager.default
        let tmpDir = fm.temporaryDirectory.appendingPathComponent("chamois-static-aot-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: tmpDir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: tmpDir) }
        let chbcURL = tmpDir.appendingPathComponent("pgo_demo.chbc")
        try Data(bytecode.serialized()).write(to: chbcURL)
        let mappedImg = try MappedBytecodeImage(contentsOfFile: chbcURL.path)
        let mappedVm = JSVM()
        let mappedLoaded = try mappedVm.loadMappedModule(mappedImg, sourceURL: "pgo_demo.js")
        #expect(mappedVm.aotFunctionCount(for: mappedLoaded) == selectedCount)
        #expect(try mappedVm.run(mappedLoaded).asNumber == expectedVal.asNumber)
        withExtendedLifetime(mappedImg) {}

        // Disabled autoAttachStaticAOT stays purely interpreted until manually attached
        let manualVm = JSVM(configuration: JSVMConfiguration(autoAttachStaticAOT: false))
        let manualLoaded = try manualVm.loadModule(bytecode, sourceURL: "pgo_demo.js")
        #expect(manualVm.aotFunctionCount(for: manualLoaded) == 0)
        #expect(try manualVm.attachStaticAOTIfAvailable(for: manualLoaded))
        #expect(manualVm.aotFunctionCount(for: manualLoaded) == selectedCount)
        #expect(try manualVm.run(manualLoaded).asNumber == expectedVal.asNumber)

        // 4. --aot-size (`sizeMode: true`) emits CH_AOT_SIZE_MODE, shrinks shared library, and matches interpreter
        let shExt = ClangAOTDriver.sharedLibraryExtension
        let fullDylib = tmpDir.appendingPathComponent("full.\(shExt)")
        let sizeDylib = tmpDir.appendingPathComponent("size.\(shExt)")
        let fullC = try ClangAOTDriver.compileDylib(
            bytecode,
            outputDylibURL: fullDylib,
            options: AOTEmitOptions(symbolPrefix: "sz_full", sizeMode: false)
        )
        let sizeC = try ClangAOTDriver.compileDylib(
            bytecode,
            outputDylibURL: sizeDylib,
            options: AOTEmitOptions(symbolPrefix: "sz_small", sizeMode: true)
        )
        #expect(sizeC.contains("#define CH_AOT_SIZE_MODE 1"))
        #expect(!fullC.contains("#define CH_AOT_SIZE_MODE 1"))
        let fullBytes = (try fm.attributesOfItem(atPath: fullDylib.path)[.size] as? NSNumber)?.intValue ?? 0
        let sizeBytes = (try fm.attributesOfItem(atPath: sizeDylib.path)[.size] as? NSNumber)?.intValue ?? 0
        #if os(Windows)
        #expect(sizeBytes > 0 && sizeBytes <= fullBytes)
        #else
        #expect(sizeBytes > 0 && sizeBytes < fullBytes)
        #endif

        let (sizeVal, sizeLib) = try JSVM().evaluateAOT(script, sizeMode: true)
        withExtendedLifetime(sizeLib) {}
        #expect(sizeVal.asNumber == expectedVal.asNumber)

        // 5. Static archive compilation for host + iOS arm64 (when iPhoneOS SDK is installed)
        let hostArchive = tmpDir.appendingPathComponent("libhost_demo.a")
        let hostC = try ClangAOTDriver.compileStaticArchive(
            bytecode,
            outputArchiveURL: hostArchive,
            options: AOTEmitOptions(symbolPrefix: "host_demo", compileMask: pgoMask, sizeMode: true, autoRegisterStatic: true),
            target: .host
        )
        #expect(hostC.contains("chamois_register_static_aot_module(&host_demo_module)"))
        #expect(fm.fileExists(atPath: hostArchive.path))
        #expect(fm.fileExists(atPath: tmpDir.appendingPathComponent("libhost_demo.h").path))

        #if os(macOS)
        // Verify iOS arm64 cross-compilation when Xcode iPhoneOS SDK is present
        let sdkCheck = Process()
        sdkCheck.executableURL = URL(fileURLWithPath: "/usr/bin/xcrun")
        sdkCheck.arguments = ["--sdk", "iphoneos", "--show-sdk-path"]
        sdkCheck.standardOutput = Pipe()
        sdkCheck.standardError = Pipe()
        try? sdkCheck.run()
        sdkCheck.waitUntilExit()
        if sdkCheck.terminationStatus == 0 {
            let iosArchive = tmpDir.appendingPathComponent("libios_demo.a")
            _ = try ClangAOTDriver.compileStaticArchive(
                bytecode,
                outputArchiveURL: iosArchive,
                options: AOTEmitOptions(symbolPrefix: "ios_demo", compileMask: pgoMask, sizeMode: true, autoRegisterStatic: true),
                target: .iOSArm64
            )
            #expect(fm.fileExists(atPath: iosArchive.path))
            let nmProc = Process()
            nmProc.executableURL = URL(fileURLWithPath: "/usr/bin/nm")
            nmProc.arguments = ["-gU", iosArchive.path]
            let nmPipe = Pipe()
            nmProc.standardOutput = nmPipe
            nmProc.standardError = Pipe()
            try nmProc.run()
            let nmOut = String(decoding: nmPipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
            nmProc.waitUntilExit()
            #expect(nmProc.terminationStatus == 0)
            #expect(nmOut.contains("_ios_demo_module"))
        }
        #endif

        // 6. End-to-end CLI: --profile-out -> compile-aot --pgo --aot-size --emit-chbc & build --aot --pgo --aot-size
        if let chamoisBin = Self.builtChamoisCLIURL() {
            func runCLI(_ args: [String]) throws -> (Int32, String, String) {
                let proc = Process()
                proc.executableURL = chamoisBin
                proc.arguments = args
                let outPipe = Pipe()
                let errPipe = Pipe()
                proc.standardOutput = outPipe
                proc.standardError = errPipe
                try proc.run()
                let outData = outPipe.fileHandleForReading.readDataToEndOfFile()
                let errData = errPipe.fileHandleForReading.readDataToEndOfFile()
                proc.waitUntilExit()
                return (
                    proc.terminationStatus,
                    String(decoding: outData, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines),
                    String(decoding: errData, as: UTF8.self)
                )
            }

            let srcURL = tmpDir.appendingPathComponent("app.js")
            try """
            function hotSum(n) {
                let acc = 0;
                for (let i = 0; i < n; i++) acc += (i * 3) ^ (i >>> 1);
                return acc;
            }
            function unusedCold(x) { return x * x + 1; }
            console.log(hotSum(40000));
            """.write(to: srcURL, atomically: false, encoding: .utf8)

            let profURL = tmpDir.appendingPathComponent("app.cpuprofile")
            let (stProf, outProf, errProf) = try runCLI(["--profile-out", profURL.path, srcURL.path])
            #expect(stProf == 0, "profile run failed: \(errProf)")
            #expect(fm.fileExists(atPath: profURL.path))

            let staticArchiveURL = tmpDir.appendingPathComponent("libapp_aot.a")
            let (stAot, outAot, errAot) = try runCLI([
                "compile-aot", srcURL.path,
                "-o", staticArchiveURL.path,
                "--pgo", profURL.path,
                "--aot-size",
                "--emit-chbc",
                "--symbol-prefix", "my_app"
            ])
            #expect(stAot == 0, "compile-aot failed: \(errAot)")
            #expect(outAot.contains("my_app_module"))
            #expect(fm.fileExists(atPath: staticArchiveURL.path))
            #expect(fm.fileExists(atPath: tmpDir.appendingPathComponent("libapp_aot.h").path))
            #expect(fm.fileExists(atPath: tmpDir.appendingPathComponent("libapp_aot.chbc").path))

            let builtBinURL = tmpDir.appendingPathComponent("app_pgo_bin" + Self.executableExtension)
            let (stBuild, _, errBuild) = try runCLI([
                "build", srcURL.path,
                "-o", builtBinURL.path,
                "--aot", "--pgo", profURL.path, "--aot-size"
            ])
            #expect(stBuild == 0, "build failed: \(errBuild)")
            let runBin = Process()
            runBin.executableURL = builtBinURL
            let binPipe = Pipe()
            runBin.standardOutput = binPipe
            runBin.standardError = Pipe()
            try runBin.run()
            let binOut = String(decoding: binPipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            runBin.waitUntilExit()
            #expect(runBin.terminationStatus == 0)
            #expect(binOut == outProf)
        }
    }

    @Test("Hashed string switch, 32-byte ByVal keys, terminal SET_ELEM leaf, and cached string hashes")
    func stringSwitchDynamicKeysAndCachedHashParity() throws {
        let script = #"""
            function classifyKey(k) {
                switch (k) {
                    case "alignmentBaseline": return 1;
                    case "backgroundColor": return 2;
                    case "borderBottomLeftRadius": return 3;
                    case "colorInterpolationFilters": return 4;
                    case "dominantBaseline": return 5;
                    case "alignmentBaseline": return 99;
                    case "": return 6;
                    case "caf\u00e9": return 7;
                    case "fallA":
                    case "fallB": return 8;
                    case "zIndex": return 9;
                    default: return -1;
                }
            }
            function setStyle(obj, prop, val) {
                obj[prop] = val;
            }
            function getStyle(obj, prop) {
                return obj[prop];
            }

            const dyn1 = "alignment" + "Baseline";
            const dyn2 = "colorInterpolation" + "Filters";
            const dynLong = "veryLongPropertyNameExceedingThirtyTwoBytes";
            const swRes = [
                classifyKey(dyn1),
                classifyKey("borderBottomLeftRadius"),
                classifyKey(dyn2),
                classifyKey(""),
                classifyKey("caf" + "\u00e9"),
                classifyKey("fallA"),
                classifyKey("fallB"),
                classifyKey("zIndex"),
                classifyKey("unknown"),
                classifyKey(1),
                classifyKey(null),
                classifyKey(undefined)
            ].join(",");

            const style = {};
            const keys = [
                "alignmentBaseline",
                "colorInterpolationFilters",
                "borderBottomLeftRadius",
                "backgroundColor",
                dynLong
            ];
            for (let i = 0; i < 60; i++) {
                const k = keys[i % keys.length];
                setStyle(style, k, i);
            }
            const got1 = keys.map(k => getStyle(style, k)).join(",");
            // Absent dynamic key read + prototype mutation invalidation
            const absentBefore = getStyle(style, "missingLongCssProperty") === undefined;
            Object.prototype.missingLongCssProperty = "protoHit";
            const absentAfter = getStyle(style, "missingLongCssProperty");
            delete Object.prototype.missingLongCssProperty;
            const absentRestored = getStyle(style, "missingLongCssProperty") === undefined;

            // Map and Set with cached string hashes across allocations / GC
            const map = new Map();
            const set = new Set();
            for (let i = 0; i < 40; i++) {
                const k = "key_" + i + "_long_suffix";
                map.set(k, i * 2);
                set.add(k);
            }
            let mapSum = 0;
            for (let i = 0; i < 40; i++) {
                const k = ("key_" + i) + "_long_suffix";
                if (set.has(k)) mapSum += map.get(k);
            }
            [swRes, got1, absentBefore, absentAfter, absentRestored, mapSum].join("|");
            """#

        let bytecode = try JSCompiler.compile(script, moduleName: "string_switch_byval.js")
        let emittedC = try AOTEmitter.emitCModule(bytecode, options: AOTEmitOptions(symbolPrefix: "sw_test"))
        #expect(emittedC.contains("ch_str_hash_cached_bytes"))
        #expect(emittedC.contains("switch ("))

        try expectInterpreterScriptMatches(
            script,
            expected: "1,3,4,6,7,8,8,9,-1,-1,-1,-1|55,56,57,58,59|true|protoHit|true|1560",
            moduleName: "string_switch_byval.js"
        )
    }

    @Test("Object rest, fused AOT for..of, inline builtins, array.length PIC, closure PICs, and derived constructors")
    func objectRestFusedIterAndClassPICParity() throws {
        let script = #"""
            // 1. Object rest: 0..8 inline keys, >8 keys, 0 excluded keys, boxed-double independence, accessor bailout
            function stripChildren(props) {
                const { children, ...rest } = props;
                return [children, rest];
            }
            const r0 = stripChildren({ children: "only" });
            const src = { a: 1.5, b: 2.25, children: "ch", c: "hi", d: true };
            const r1 = stripChildren(src);
            src.a = 99.5;
            r1[1].b = -4.5;
            const boxedIndep = [src.a, src.b, r1[1].a, r1[1].b].join(",");
            const big = { k0: 0, k1: 1, k2: 2, k3: 3, k4: 4, k5: 5, k6: 6, k7: 7, k8: 8, k9: 9, children: "big" };
            const rBig = stripChildren(big);
            const accObj = { children: "ac" };
            Object.defineProperty(accObj, "dyn", { get() { return 42; }, enumerable: true });
            const rAcc = stripChildren(accObj);
            const cloneAll = { ...{ x: 7, y: 8 } };
            const restSummary = [
                Object.keys(r0[1]).length,
                r1[0],
                Object.keys(r1[1]).join(""),
                boxedIndep,
                Object.keys(rBig[1]).length,
                rBig[1].k9,
                rAcc[1].dyn,
                cloneAll.x + cloneAll.y
            ].join(":");

            // 2. Fused AOT for..of + Array.isArray + __ch_to_numeric + __ch_to_str
            function sumForOf(arr, stopAt) {
                let total = 0;
                for (const v of arr) {
                    if (v === stopAt) break;
                    total += v;
                }
                return total;
            }
            const svArr = [1, 2, 3, 4, 5];
            const dblArr = [1.5, 2.5, 3.5];
            const holeArr = Array(3);
            holeArr[0] = 10;
            holeArr[2] = 20;
            let holeOut = [];
            for (const v of holeArr) holeOut.push(String(v));
            const customIter = {
                [Symbol.iterator]() {
                    let i = 0;
                    return { next() { return i < 3 ? { value: ++i * 10, done: false } : { value: undefined, done: true }; } };
                }
            };
            let iterSum = 0;
            for (const v of customIter) iterSum += v;
            const isArrRes = [Array.isArray(svArr), Array.isArray({}), Array.isArray(new Proxy([], {}))].join(",");
            const counter = { n: 5 };
            const postInc = counter.n++;
            const postDec = counter.n--;
            const strRes = `${postInc}/${postDec}/${counter.n}`;

            // 3. CH_PIC_ARRAY_LENGTH: truncation, no-op, strict non-writable length throw, non-configurable element
            function clearArr(a) { a.length = 0; return a.length; }
            function clearArrStrict(a) { "use strict"; a.length = 0; return a.length; }
            const a1 = [1, 2, 3, 4];
            const a2 = [];
            const a3 = [9, 8];
            const lenRes = [clearArr(a1), clearArr(a2), clearArrStrict(a3), a1.length];
            const frozenArr = Object.freeze([1, 2]);
            let frozenThrew = false;
            try { clearArrStrict(frozenArr); } catch (e) { frozenThrew = e instanceof TypeError; }
            const ncArr = [1, 2, 3];
            Object.defineProperty(ncArr, 1, { value: 2, configurable: false, writable: true });
            try { clearArrStrict(ncArr); } catch (e) {}
            const lenSummary = [lenRes.join(","), frozenThrew, ncArr.length].join(":");

            // 4. Closure .name PIC, static SET_PROP, __ch_construct_forward (with poisoned Array iterator), 6 same-shape subclasses
            class Base {
                static idCounter = 0;
                constructor(n, tag) {
                    this.num = n;
                    this.tag = tag;
                    this.id = Base.idCounter++;
                }
                kind() { return "Base"; }
            }
            class Sub1 extends Base { kind() { return "Sub1"; } }
            class Sub2 extends Base { kind() { return "Sub2"; } }
            class Sub3 extends Base { kind() { return "Sub3"; } }
            class Sub4 extends Base { kind() { return "Sub4"; } }
            class Sub5 extends Base { kind() { return "Sub5"; } }
            class Sub6 extends Base { kind() { return "Sub6"; } }
            class MidDefault extends Sub1 {}
            class LeafDefault extends MidDefault {}

            // Poison Array.prototype[Symbol.iterator] while calling default derived constructors
            const savedIter = Array.prototype[Symbol.iterator];
            Array.prototype[Symbol.iterator] = function () { throw new Error("should not iterate"); };
            const subs = [Sub1, Sub2, Sub3, Sub4, Sub5, Sub6];
            const instances = [];
            for (let r = 0; r < 3; r++) {
                for (let i = 0; i < subs.length; i++) {
                    instances.push(new subs[i](i + r, "t" + i));
                }
            }
            const multiLevel = new LeafDefault(42, "deep");
            Array.prototype[Symbol.iterator] = savedIter;

            function readCtorAndKind(inst) {
                return inst.constructor.name + ":" + inst.kind();
            }
            const polyNames = [];
            for (let i = 0; i < 6; i++) polyNames.push(readCtorAndKind(instances[i]));
            for (let i = 0; i < 6; i++) polyNames.push(readCtorAndKind(instances[6 + i]));

            // Overridden closure .name + frozen closure static write
            function namedFn() {}
            const nBefore = namedFn.name;
            Object.defineProperty(namedFn, "name", { value: "customName", configurable: true });
            const nAfter = namedFn.name;
            const frozenCls = Object.freeze(function () {});
            let frozenClsThrew = false;
            try { (function () { "use strict"; frozenCls.idCounter = 1; })(); } catch (e) { frozenClsThrew = e instanceof TypeError; }

            [
                restSummary,
                sumForOf(svArr, 4),
                sumForOf(dblArr, -1),
                holeOut.join(","),
                iterSum,
                isArrRes,
                strRes,
                lenSummary,
                Base.idCounter,
                multiLevel.num + ":" + multiLevel.tag + ":" + (multiLevel instanceof LeafDefault) + ":" + (multiLevel instanceof Base),
                polyNames.slice(6).join(","),
                nBefore + "->" + nAfter,
                frozenClsThrew
            ].join("|");
            """#

        let bytecode = try JSCompiler.compile(script, moduleName: "rest_iter_class_pic.js")
        let emittedC = try AOTEmitter.emitCModule(bytecode, options: AOTEmitOptions(symbolPrefix: "ric_test"))
        #expect(emittedC.contains("ch_obj_rest_fast"))
        #expect(emittedC.contains("ch_aot_array_iter_step"))

        try expectInterpreterScriptMatches(
            script,
            expected: "0:ch:abcd:99.5,2.25,1.5,-4.5:10:9:42:15|6|7.5|10,undefined,20|60|true,false,true|5/6/5|0,0,0,0:true:2|19|42:deep:true:true|Sub1:Sub1,Sub2:Sub2,Sub3:Sub3,Sub4:Sub4,Sub5:Sub5,Sub6:Sub6|namedFn->customName|true",
            moduleName: "rest_iter_class_pic.js"
        )
    }

    @Test("ObjLoopOpt monomorphic object-array numeric loops match interpreter with UBSan, gcStress, and bailouts")
    func objLoopOptNumericArrayVersioningParity() throws {
        let script = #"""
            function Body(x, y, vx, vy, mass) {
                this.x = x;
                this.y = y;
                this.vx = vx;
                this.vy = vy;
                this.mass = mass;
            }
            function advance(bodies, dt) {
                const n = bodies.length;
                for (let i = 0; i < n; i++) {
                    const bi = bodies[i];
                    for (let j = i + 1; j < n; j++) {
                        const bj = bodies[j];
                        const dx = bi.x - bj.x;
                        const dy = bi.y - bj.y;
                        const d2 = dx * dx + dy * dy;
                        const mag = dt / (d2 * Math.sqrt(d2));
                        bi.vx -= dx * bj.mass * mag;
                        bi.vy -= dy * bj.mass * mag;
                        bj.vx += dx * bi.mass * mag;
                        bj.vy += dy * bi.mass * mag;
                    }
                }
                for (let i = 0; i < n; i++) {
                    const b = bodies[i];
                    b.x += dt * b.vx;
                    b.y += dt * b.vy;
                }
            }
            function energy(bodies) {
                let e = 0.0;
                const n = bodies.length;
                for (let i = 0; i < n; i++) {
                    const bi = bodies[i];
                    e += 0.5 * bi.mass * (bi.vx * bi.vx + bi.vy * bi.vy);
                    for (let j = i + 1; j < n; j++) {
                        const bj = bodies[j];
                        const dx = bi.x - bj.x;
                        const dy = bi.y - bj.y;
                        e -= (bi.mass * bj.mass) / Math.sqrt(dx * dx + dy * dy);
                    }
                }
                return e;
            }

            const bodies = [
                new Body(0.0, 0.0, 0.0, 0.0, 39.47841760435743),
                new Body(4.8414314424647209, -1.16032004402742839, 0.606306765242718, 2.81198684491626, 0.03769367487038949),
                new Body(8.34336671824457987, 4.12479856412430479, -1.01053033432959, 1.82566237123041, 0.011286326131968767)
            ];
            for (let step = 0; step < 50; step++) advance(bodies, 0.01);
            const e1 = energy(bodies).toFixed(12);

            // Bailout 1: shared/unowned boxed double must NOT alias when mutated in-place
            const sharedSrc = new Body(1.25, 2.5, 0.5, 0.25, 1.0);
            const sharedCopy = { x: sharedSrc.x, y: sharedSrc.y };
            const pair = [sharedSrc, new Body(3.25, 4.5, -0.5, 0.75, 2.0)];
            advance(pair, 0.01);
            const noAlias = (sharedCopy.x === 1.25 && sharedCopy.y === 2.5 && sharedSrc.x !== 1.25);

            // Bailout 2: shape change mid-array (extra property on one body)
            const mixedShape = [
                new Body(1.0, 2.0, 0.1, 0.2, 1.0),
                new Body(3.0, 4.0, -0.1, 0.3, 1.5)
            ];
            mixedShape[1].extra = "changedShape";
            advance(mixedShape, 0.01);
            const eMixed = energy(mixedShape).toFixed(12);

            // Bailout 3: non-number property mid-loop (string coercion)
            function scaleX(arr, f) {
                for (let i = 0; i < arr.length; i++) {
                    const o = arr[i];
                    o.x = o.x * f + 1;
                }
            }
            const numArr = [{ x: 1.5 }, { x: 2.5 }, { x: 3.5 }];
            scaleX(numArr, 2);
            const strArr = [{ x: 1.5 }, { x: "4" }, { x: 3.5 }];
            scaleX(strArr, 2);

            // Bailout 4: frozen object in strict mode throws TypeError
            const frozenArr = [{ x: 1.5 }, Object.freeze({ x: 2.5 })];
            let frozenThrew = false;
            try {
                (function () {
                    "use strict";
                    for (let i = 0; i < frozenArr.length; i++) {
                        const o = frozenArr[i];
                        o.x = o.x + 1.5;
                    }
                })();
            } catch (e) {
                frozenThrew = e instanceof TypeError;
            }

            // Bailout 5: monkey-patched Math.sqrt invalidates fast Math.sqrt path
            const origSqrt = Math.sqrt;
            Math.sqrt = function (v) { return origSqrt(v) * 2; };
            const ePatched = energy(mixedShape).toFixed(12);
            Math.sqrt = origSqrt;

            [
                e1,
                noAlias,
                eMixed,
                numArr.map(o => o.x).join(","),
                strArr.map(o => o.x).join(","),
                frozenThrew,
                frozenArr[1].x,
                ePatched
            ].join("|");
            """#

        let bytecode = try JSCompiler.compile(script, moduleName: "objloop_opt.js")
        let emittedC = try AOTEmitter.emitCModule(bytecode, options: AOTEmitOptions(symbolPrefix: "olo_test"))
        #expect(emittedC.contains("ch_objloop_store_f64"))

        // Verify interpreter exact parity across AOT+UBSan, gcStress, fuel, and AOT+UBSan+gcStress
        let refVm = JSVM()
        let refLoaded = try refVm.loadModule(bytecode, sourceURL: "objloop_opt.js")
        let expected = refVm.readString(try refVm.run(refLoaded)) ?? ""
        #expect(expected.contains("|true|"))
        #expect(expected.contains("|4,6,8|4,9,8|true|2.5|"))

        try expectInterpreterScriptMatches(
            script,
            expected: expected,
            moduleName: "objloop_opt.js"
        )
    }

    @Test("Wave 4 AOT optimizations (virtual read-only arguments, equality/instanceof folding, int64 bitwise ArrayLoopOpt, Pass-2 nested leaves, 2-hop method PIC, apply init leaves, property CSE, compact literals) pass interpreter, AOT UBSan, and gcStress")
    func testWave4AOTOptimizationsParity() throws {
        let script = #"""
            // 1. Virtual read-only arguments (with local alias, OOB, non-index key fallback, and .apply forwarding)
            function sumArgsAlias() {
                var a = arguments;
                var total = 0;
                for (var i = 0; i < a.length; i++) {
                    total += a[i];
                }
                return total + (a[99] === undefined ? 1 : 0);
            }
            function readKeyedArg() {
                var a = arguments;
                return a.length + ":" + a[0] + ":" + a["1"] + ":" + (a["missing"] === undefined);
            }
            const rArgs1 = sumArgsAlias(10, 20, 30, 40);
            const rArgs2 = sumArgsAlias.apply(null, [1, 2, 3, 4, 5, 6, 7]);
            const rArgs3 = readKeyedArg("hi", 77);

            // 2. Equality constant folding, bool-branch folding, and 1-hop inline instanceof (+ Symbol.hasInstance)
            function checkEqAndInst(x, C) {
                var a = (x == null) ? 1 : 0;
                var b = (x != undefined) ? 2 : 0;
                var c = (x === null) ? 4 : 0;
                var d = (x !== undefined) ? 8 : 0;
                var isBool = (a === 1);
                var e = isBool ? 16 : 32;
                var inst = (x instanceof C) ? 64 : 0;
                return a + b + c + d + e + inst;
            }
            function Box(v) { this.v = v; }
            function SubBox(v) { this.v = v; }
            SubBox.prototype = Object.create(Box.prototype);
            const eqInst1 = checkEqAndInst(null, Box);
            const eqInst2 = checkEqAndInst(undefined, Box);
            const eqInst3 = checkEqAndInst(new Box(1), Box);
            const eqInst4 = checkEqAndInst(new SubBox(2), Box);
            const eqInst5 = checkEqAndInst(42, Box);
            const CustomInst = { [Symbol.hasInstance](v) { return v === 42; } };
            const eqInst6 = checkEqAndInst(42, CustomInst);

            // 3. ArrayLoopOpt pure int64 bitwise loop on PACKED_DOUBLE array + mid-loop >2^53 / NaN bailout
            function bitMix(arr) {
                var acc = 0;
                for (var i = 0; i < arr.length; i++) {
                    acc = (acc + ((arr[i] & 0xffff) ^ (arr[i] >>> 3))) | 0;
                }
                return acc;
            }
            const dblIntArr = [1.5, 2.5];
            dblIntArr.length = 0;
            for (let i = 0; i < 40; i++) dblIntArr.push(i * 13 + 7);
            const rBit1 = bitMix(dblIntArr);
            const dblBailArr = dblIntArr.slice();
            dblBailArr[20] = 1e20;
            dblBailArr[21] = NaN;
            const rBit2 = bitMix(dblBailArr);

            // 4. Pass-2 nested FastLeaf + 2-hop prototype method PIC + dynamic override bailout
            function BaseNode(v) { this.v = v; }
            BaseNode.prototype.p0 = 0;
            BaseNode.prototype.p1 = 1;
            BaseNode.prototype.p2 = 2;
            BaseNode.prototype.p3 = 3;
            BaseNode.prototype.p4 = 4;
            BaseNode.prototype.getVal = function() { return this.v; };
            BaseNode.prototype.getAt = function(i) { return this.v[i]; };
            function SubNode(v) { this.v = v; }
            SubNode.prototype = Object.create(BaseNode.prototype);
            SubNode.prototype.readFirst = function() { return this.getVal()[0]; };
            SubNode.prototype.readIdx = function(i) { return this.getAt(i); };
            function Wrapper(node) { this.node = node; }
            Wrapper.prototype.first = function() { return this.node.readFirst(); };
            Wrapper.prototype.at = function(i) { return this.node.readIdx(i); };
            const w = new Wrapper(new SubNode([10, 20, 30, 40]));
            let rNested = 0;
            for (let i = 0; i < 20; i++) {
                rNested += w.first() + w.at(i & 3);
            }
            // Monkey-patch deep inherited method to verify sound invalidation
            const origGetAt = BaseNode.prototype.getAt;
            BaseNode.prototype.getAt = function(i) { return this.v[i] * 10; };
            const rNestedPatched = w.at(2);
            BaseNode.prototype.getAt = origGetAt;

            // 5. Prototype.js Class.create() (`this.initialize.apply(this, arguments)`) inline init + rollback
            const ClassCreate = function() {
                return function() { this.initialize.apply(this, arguments); };
            };
            const Vec3 = ClassCreate();
            Vec3.prototype = {
                initialize: function(x, y, z) {
                    this.x = x ? x : 0;
                    this.y = y ? y : 0;
                    this.z = z ? z : 0;
                }
            };
            let vSum = 0;
            for (let i = 0; i < 30; i++) {
                const v = new Vec3(i + 0.5, i * 2, i === 25 ? 0 : -i);
                vSum += v.x + v.y + v.z;
            }
            // Non-new call through apply wrapper (must NOT take fresh-this newTarget fast path)
            const plainRecv = { initialize: Vec3.prototype.initialize, existing: 99 };
            Vec3.call(plainRecv, 3, 4, 5);
            const rPlainInit = plainRecv.existing + ":" + plainRecv.x + "," + plainRecv.y + "," + plainRecv.z;

            // 6. Bitmask-gated pure own-property load/store CSE soundness
            let getterHits = 0;
            function readRepeated(o, other) {
                let s = 0;
                for (let i = 0; i < 4; i++) {
                    if (o.cur != null) {
                        s += o.cur;
                        o.cur = o.cur + 1;
                        s += o.cur;
                        if (other != null) {
                            other.cur = o.cur + 10;
                            s += o.cur;
                        }
                    }
                }
                return s;
            }
            const plainObj = { cur: 1 };
            const rCseData = readRepeated(plainObj, null);
            const aliasObj = { cur: 1 };
            const rCseAlias = readRepeated(aliasObj, aliasObj);
            const getterObj = { get cur() { getterHits++; return 5; }, set cur(v) {} };
            const rCseGetter = readRepeated(getterObj, null);
            // Non-writable property must NOT forward the rejected store
            const roObj = {};
            Object.defineProperty(roObj, "cur", { value: 7, writable: false, enumerable: true, configurable: false });
            function writeReadRo(o) {
                o.cur = 999;
                return o.cur;
            }
            const rCseRo = writeReadRo(roObj);

            // 7. Compact 2-slot object literals (grown past 2 slots), SMI PACKED_SV array literals,
            //    -0 preservation, 16-element literal fusion, and 56..128B GC copy cells
            const twoSlot = { a: 1, b: 2 };
            twoSlot.c = 3;
            twoSlot.d = 4;
            const negZeroArr = [-0, 0, 1];
            const smiTen = [0, 1, 2, 3, 4, 5, 6, 7, 8, 9];
            const bigLit = [1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14];
            let gcCopyCheck = 0;
            const keep = [];
            for (let i = 0; i < 200; i++) {
                const pair = { left: i, right: "str-payload-of-around-sixty-four-bytes-" + i + "-end" };
                const a10 = [0, 1, 2, 3, 4, 5, 6, 7, 8, 9];
                if ((i & 7) === 0) keep.push({ p: pair, a: a10 });
                gcCopyCheck += pair.left + a10[9];
            }
            const rLiterals = [
                twoSlot.a + twoSlot.b + twoSlot.c + twoSlot.d,
                Object.is(negZeroArr[0], -0),
                Object.is(negZeroArr[1], 0),
                smiTen.reduce((x, y) => x + y, 0),
                bigLit.reduce((x, y) => x + y, 0),
                keep.length,
                keep[keep.length - 1].p.right.length > 40,
                gcCopyCheck
            ].join(",");

            [
                rArgs1, rArgs2, rArgs3,
                eqInst1, eqInst2, eqInst3, eqInst4, eqInst5, eqInst6,
                rBit1, rBit2,
                rNested, rNestedPatched,
                vSum, rPlainInit,
                rCseData, rCseAlias, rCseGetter, getterHits, rCseRo,
                rLiterals
            ].join("|");
            """#

        let bytecode = try JSCompiler.compile(script, moduleName: "wave4_aot.js")
        let emittedC = try AOTEmitter.emitCModule(bytecode, options: AOTEmitOptions(symbolPrefix: "w4_test"))
        #expect(emittedC.contains("ch_aot_instanceof_inline"))
        #expect(emittedC.contains("_propValidMask"))
        #expect(emittedC.contains("w4_test_inlinit_"))

        let refVm = JSVM()
        let refLoaded = try refVm.loadModule(bytecode, sourceURL: "wave4_aot.js")
        let expected = refVm.readString(try refVm.run(refLoaded)) ?? ""
        #expect(expected.contains("|101|29|2:hi:77:true|") || expected.hasPrefix("101|29|2:hi:77:true|"))
        #expect(expected.contains("|99:3,4,5|"))
        #expect(expected.contains("|10,true,true,45,105,25,true,"))

        try expectInterpreterScriptMatches(
            script,
            expected: expected,
            moduleName: "wave4_aot.js"
        )
    }

    @Test("Pure-C RegExp fast paths (exec, test, replace, cached literals, 2-way 4096 cache, and snapshot rollback/fork) match spec under AOT UBSan and gcStress")
    func testPureCRegExpFastPathsAndSnapshotIsolation() throws {
        let script = #"""
            // 1. Pristine exec/test with g, y, i, m, s flags, captures (including undefined), and lastIndex
            const reG = /([a-z]+)(\d+)?/gi;
            const matches = [];
            let m;
            while ((m = reG.exec("foo12 bar baz3")) !== null) {
                matches.push(m[0] + ":" + m[1] + ":" + (m[2] === undefined ? "_" : m[2]) + "@" + m.index + "/" + m.input.length + "/" + (m.groups === undefined));
            }
            const reY = /ab/y;
            reY.lastIndex = 2;
            const y1 = reY.test("xxabxx") + ":" + reY.lastIndex;
            const y2 = reY.test("xxabxx") + ":" + reY.lastIndex;

            // 2. Non-SMI lastIndex observable ToLength side effect
            let liSideEffect = 0;
            const reObs = /cd/g;
            reObs.lastIndex = { valueOf() { liSideEffect++; return 2; } };
            const obsHit = reObs.exec("abcd")[0] + ":" + liSideEffect + ":" + reObs.lastIndex;

            // 3. Pure-C String.prototype.replace (ASCII + UTF-8 + replacement templates)
            const rep1 = "hello 123 world 456".replace(/(\d+)/g, "[$1/$&/$$]");
            const rep2 = "alpha beta gamma".replace(/beta/, "<$`|$'>");
            const rep3 = "café 42 naïve 99".replace(/(\d+)/g, "#$1");
            const reNonG = /foo/;
            reNonG.lastIndex = 5;
            const rep4 = "foo bar foo".replace(reNonG, "baz") + ":" + reNonG.lastIndex;

            // 4. Cached regex literal fast path in hot loop + > 1024 distinct regexes (2-way 4096 cache)
            let litCount = 0;
            for (let i = 0; i < 40; i++) {
                const r = /item-(\d+)/g;
                if (r.test("x item-" + i)) litCount++;
            }
            let manyOk = 0;
            for (let i = 0; i < 1100; i++) {
                const rx = new RegExp("k" + i + "_(\\d+)");
                const hit = rx.exec("k" + i + "_7");
                if (hit && hit[1] === "7") manyOk++;
            }

            // 5. Mutating RegExp.prototype.exec / [Symbol.replace] must invalidate C fast paths
            const origExec = RegExp.prototype.exec;
            let customExecCalls = 0;
            RegExp.prototype.exec = function(s) {
                customExecCalls++;
                return origExec.call(this, s);
            };
            const mutTest = /xyz/.test("abcxyz") + ":" + customExecCalls;
            const mutRep = "abcxyz".replace(/xyz/, "!") + ":" + customExecCalls;
            RegExp.prototype.exec = origExec;

            [
                matches.join(";"),
                y1, y2, obsHit,
                rep1, rep2, rep3, rep4,
                litCount, manyOk,
                mutTest, mutRep
            ].join("|");
            """#

        let refVm = JSVM()
        let expected = refVm.readString(try refVm.evaluate(script)) ?? ""
        #expect(expected.contains("foo12:foo:12@0/14/true;bar:bar:_@6/14/true;baz3:baz:3@10/14/true"))
        #expect(expected.contains("|true:4|false:0|cd:1:4|"))
        #expect(expected.contains("|hello [123/123/$] world [456/456/$]|alpha <alpha | gamma> gamma|café #42 naïve #99|baz bar foo:5|"))
        #expect(expected.contains("|40|1100|true:1|abc!:2"))

        try expectInterpreterScriptMatches(
            script,
            expected: expected,
            moduleName: "regexp_fast.js"
        )

        // Verify regExpFastCache stays valid across VM checkpoint, rollback, and fork
        let snapVm = JSVM()
        _ = try snapVm.evaluate("const rx = /abc(\\d+)/g; rx.exec('abc1 abc2');")
        let cp = try snapVm.checkpoint()
        _ = try snapVm.evaluate("rx.lastIndex = 0; rx.exec('abc99');")
        try snapVm.rollback(to: cp)
        let afterRollback = snapVm.readString(try snapVm.evaluate("rx.exec('abc1 abc2')[1] + ':' + 'abc7'.replace(/(\\d+)/, '[$1]')"))
        #expect(afterRollback == "2:abc[7]")

        let forkedVm = try cp.fork()
        let afterFork = snapVm.readString(try snapVm.evaluate("'abc8'.replace(/(\\d+)/, '($1)')"))
        let forkedRes = forkedVm.readString(try forkedVm.evaluate("rx.exec('abc1 abc2')[1] + ':' + 'abc9'.replace(/(\\d+)/, '<$1>')"))
        #expect(afterFork == "abc(8)")
        #expect(forkedRes == "2:abc<9>")
    }

    @Test("Opt-in ARM64 runtime JIT parity, promoted loop bailouts, polymorphic/megamorphic PICs, GC stress, fuel limits, and VMCheckpoint rollback/fork")
    func testOptInRuntimeJITParityBailoutsGCAndCheckpoints() throws {
        // 1. Core parity script covering Tier A int64 loops, Tier B double + 4-array loops,
        //    hoisted upvalues, mid-loop bailouts (overflow, -0.0, holes, frozen, expando, OOB,
        //    non-int FJCVTZS key, early break live-out), polymorphic + megamorphic PICs,
        //    in-place CH_FLAG_BOXED_OWNED double writes, global inline/overflow/lex PICs,
        //    CONSTRUCT (default/custom/primitive/GC), try/catch unwind, BigInt/Symbol eq & truthiness.
        let script = #"""
            // 1a. Tier A int64_t loop + bitwise + Uint8Array + Int32Array + PACKED_SV
            function intSumAndBits(n) {
                let s = 0;
                for (let i = 0; i < n; i++) {
                    s += ((i & 15) ^ ((i << 2) & 63)) + (i >>> 1);
                }
                return s;
            }
            function sumU8(buf) {
                let s = 0;
                for (let i = 0; i < buf.length; i++) s += buf[i];
                return s;
            }
            function sumI32(buf) {
                let s = 0;
                for (let i = 0; i < buf.length; i++) s += buf[i];
                return s;
            }
            const u8 = new Uint8Array(64);
            for (let i = 0; i < 64; i++) u8[i] = (i * 7) & 255;
            const i32 = new Int32Array([-5, 10, -100, 42, 7]);
            let rInt = 0, rU8 = 0, rI32 = 0;
            for (let k = 0; k < 8; k++) {
                rInt = intSumAndBits(200);
                rU8 = sumU8(u8);
                rI32 = sumI32(i32);
            }

            // 1b. Tier A exact bailouts: 53-bit overflow, -0.0 from 0*-1 and -0, early-break live-out
            function overflowInt52(iters) {
                let x = 1125899906842624; // 2^50
                for (let i = 0; i < iters; i++) {
                    x = x + x;
                }
                return x;
            }
            function negZeroMul(a, b) {
                let r = 1;
                for (let i = 0; i < 4; i++) {
                    r = a * b;
                }
                return r;
            }
            function negZeroUnary(a) {
                let r = 1;
                for (let i = 0; i < 4; i++) {
                    r = -a;
                }
                return r;
            }
            function earlyBreakLiveOut(n) {
                let x = "keep";
                for (let i = 0; i < n; i++) {
                    if (i === 0) break;
                    x = i + 1;
                }
                return x;
            }
            let rOv = 0, rNz1 = false, rNz2 = false, rLive = "";
            for (let k = 0; k < 8; k++) {
                rOv = overflowInt52(5); // 2^55 > 2^52 -> bails cleanly to double
                rNz1 = Object.is(negZeroMul(0, -1), -0);
                rNz2 = Object.is(negZeroUnary(0), -0);
                rLive = earlyBreakLiveOut(10);
            }

            // 1c. Tier B 4-array double stencil + hoisted closure upvalues + Float64Array + FJCVTZS key bailouts
            let stencilWidth = 16;
            function stencil4(x, x0, y, y0, a, invC) {
                let acc = 0;
                for (let i = 1; i < stencilWidth - 1; i++) {
                    const vx = (x0[i] + a * (x[i - 1] + x[i + 1])) * invC;
                    const vy = (y0[i] + a * (y[i - 1] + y[i + 1])) * invC;
                    x[i] = vx;
                    y[i] = vy;
                    acc += vx + vy;
                }
                return acc;
            }
            const ax = new Array(16), ax0 = new Array(16), ay = new Array(16), ay0 = new Array(16);
            for (let i = 0; i < 16; i++) {
                ax[i] = i * 0.25 + 0.1;
                ax0[i] = i * 0.5 + 0.2;
                ay[i] = i * 0.125 + 0.3;
                ay0[i] = i * 0.75 + 0.4;
            }
            let rStencil = 0;
            for (let k = 0; k < 8; k++) {
                rStencil = stencil4(ax, ax0, ay, ay0, 0.25, 0.5);
            }
            const f64 = new Float64Array([1.5, NaN, -2.5, 4.0]);
            function sumF64Clean(arr) {
                let s = 0;
                for (let i = 0; i < arr.length; i++) {
                    const v = arr[i];
                    if (v === v) s += v;
                }
                return s;
            }
            let rF64 = 0;
            for (let k = 0; k < 8; k++) rF64 = sumF64Clean(f64);

            // Array bailout edge cases: fractional key, negative key, -0.0 key, OOB, hole, frozen, expando
            function readKey(arr, key) {
                let r = 0;
                for (let i = 0; i < 2; i++) r = arr[key];
                return r;
            }
            function writeKey(arr, key, val) {
                for (let i = 0; i < 2; i++) arr[key] = val;
                return arr[key];
            }
            const plainA = [10, 20, 30];
            plainA[1.5] = 99;
            const holey = [1, , 3];
            const frozenA = Object.freeze([7, 8, 9]);
            const expA = [100, 200];
            expA.extra = 55;
            let rEdge = "";
            for (let k = 0; k < 6; k++) {
                const e1 = readKey(plainA, 1.5);
                const e2 = readKey(plainA, -0);
                const e3 = readKey(plainA, -1);
                const e4 = readKey(plainA, 99);
                const e5 = readKey(holey, 1);
                const e6 = writeKey(frozenA, 0, 123);
                const e7 = readKey(expA, 0) + expA.extra;
                rEdge = [e1, e2, String(e3), String(e4), String(e5), e6, e7].join(",");
            }

            // 1d. Polymorphic (1..4) and megamorphic (6 shapes) GET_PROP / SET_PROP / CALL_METHOD + boxed double
            function getX(o) { return o.x; }
            function setX(o, v) { o.x = v; }
            function callVal(o) { return o.val(); }
            const shapes = [
                { x: 1.5 },
                { a: 1, x: 2.5 },
                { a: 1, b: 2, x: 3.5 },
                { a: 1, b: 2, c: 3, x: 4.5 },
                { a: 1, b: 2, c: 3, d: 4, x: 5.5 },
                { a: 1, b: 2, c: 3, d: 4, e: 5, x: 6.5 }
            ];
            class Base { val() { return this.x * 2; } }
            class Sub1 extends Base { constructor(x) { super(); this.x = x; } }
            class Sub2 extends Base { constructor(x) { super(); this.a = 1; this.x = x; } }
            class Sub3 extends Base { constructor(x) { super(); this.a = 1; this.b = 2; this.x = x; } }
            class Sub4 extends Base { constructor(x) { super(); this.a = 1; this.b = 2; this.c = 3; this.x = x; } }
            class Sub5 extends Base { constructor(x) { super(); this.a = 1; this.b = 2; this.c = 3; this.d = 4; this.x = x; } }
            const insts = [new Sub1(1), new Sub2(2), new Sub3(3), new Sub4(4), new Sub5(5)];
            let rMega = 0, rCallM = 0;
            for (let k = 0; k < 8; k++) {
                rMega = 0;
                for (let i = 0; i < shapes.length; i++) {
                    setX(shapes[i], shapes[i].x + 0.25);
                    rMega += getX(shapes[i]);
                }
                rCallM = 0;
                for (let i = 0; i < insts.length; i++) rCallM += callVal(insts[i]);
            }

            // Prototype overflow (>8 props on proto) + deep proto + absent proto
            const bigProto = {};
            for (let i = 0; i < 14; i++) bigProto["p" + i] = i * 10;
            bigProto.hit = function() { return this.tag + 7; };
            const midProto = Object.create(bigProto);
            const leafObj = Object.create(midProto);
            leafObj.tag = 35;
            function readProto(o) { return o.p12 + o.hit() + (o.missing === undefined ? 1 : 0); }
            let rProto = 0;
            for (let k = 0; k < 8; k++) rProto = readProto(leafObj);

            // 1e. Inline CONSTRUCT: default this, custom object return, primitive/BigInt/Symbol return
            function Point(x, y) { this.x = x; this.y = y; }
            function CustomRet(v) { this.ignored = 1; return { custom: v }; }
            function PrimRet(v) { this.v = v; return 123n; }
            function SymRet(v) { this.v = v; return Symbol("s"); }
            function buildAll(k) {
                const p = new Point(k, k + 0.5);
                const c = new CustomRet(k * 2);
                const pr = new PrimRet(k + 3);
                const sr = new SymRet(k + 4);
                return p.x + p.y + c.custom + pr.v + sr.v;
            }
            let rCtor = 0;
            for (let k = 0; k < 8; k++) rCtor = buildAll(k);

            // 1f. try/catch across JIT-to-JIT calls + BigInt/Symbol equality & truthiness + FJCVTZS bitwise
            function mayThrow(n) {
                if (n === 3) throw "boom:" + n;
                return n * 10;
            }
            function catchCaller(n) {
                try {
                    return mayThrow(n);
                } catch (e) {
                    return e;
                }
            }
            function checkEqAndTruth(a, b, sym) {
                let mask = 0;
                if (a === b) mask |= 1;
                if (a == 1) mask |= 2;
                if (a) mask |= 4;
                if (!0n) mask |= 8;
                if (sym === sym) mask |= 16;
                if (sym !== Symbol("x")) mask |= 32;
                if (sym) mask |= 64;
                if (null == undefined && !(null === undefined)) mask |= 128;
                return mask;
            }
            function bitEdge(x) {
                return ((x | 0) + (x >>> 0)) ^ (~x);
            }
            let rTry = "", rEq = 0, rBit = 0;
            const mySym = Symbol("x");
            for (let k = 0; k < 8; k++) {
                rTry = catchCaller(2) + "," + catchCaller(3);
                rEq = checkEqAndTruth(1n, 1n, mySym);
                rBit = bitEdge(2147483648.0) + bitEdge(-1.0) + bitEdge(NaN) + bitEdge(4294967296.5);
            }

            // 1g. Global var (overflow) + global let (lexical env)
            var gVar = 10;
            let gLet = 20;
            function bumpGlobals(d) {
                gVar = gVar + d;
                return gVar + gLet;
            }
            let rGlob = 0;
            for (let k = 0; k < 8; k++) rGlob = bumpGlobals(1.5);

            [
                rInt, rU8, rI32,
                rOv, rNz1, rNz2, rLive,
                rStencil.toFixed(6), rF64, rEdge,
                rMega.toFixed(2), rCallM, rProto, rCtor,
                rTry, rEq, rBit, rGlob
            ].join("|");
            """#

        let interpVm = JSVM()
        let expected = interpVm.readString(try interpVm.evaluate(script)) ?? ""
        #expect(!expected.isEmpty)
        #expect(expected.contains("|true|true|keep|"))
        #expect(expected.contains("|99,10,undefined,undefined,undefined,7,155|"))
        #expect(expected.contains("|20,boom:3|255|"))

        // JIT mode (low threshold so every function compiles quickly and runs in JIT)
        let jitVm = JSVM()
        jitVm.jitEnabled = true
        jitVm.jitThreshold = 2
        let jitActual = jitVm.readString(try jitVm.evaluate(script)) ?? ""
        #expect(jitActual == expected)

        // Trigger explicit Major GC mid-flight to advance picEpoch and relocate all old-gen cells,
        // then re-run JIT functions verifying baked + dynamic PICs and WB guards stay 100% sound.
        let gcScript = #"""
            function mutateOld(o, i) {
                o.a = "nursery_" + i;
                o.b = i + 0.125;
                o.c = { v: i };
                return o.a.length + o.b + o.c.v;
            }
            const oldObj = { a: "init", b: 1.5, c: { v: 0 } };
            let s1 = 0;
            for (let i = 0; i < 6; i++) s1 += mutateOld(oldObj, i);
            s1;
            """#
        let gcRef = try interpVm.evaluate(gcScript).asNumber
        let gcJit1 = try jitVm.evaluate(gcScript).asNumber
        #expect(gcJit1 == gcRef)
        try jitVm.collectMajorGC()
        let gcJitAfterMajor = try jitVm.evaluate("""
            let s2 = 0;
            for (let i = 0; i < 6; i++) s2 += mutateOld(oldObj, i);
            s2;
            """).asNumber
        #expect(gcJitAfterMajor == gcRef)
        try jitVm.collectMinorGC()
        let checkOldAfterMinor = jitVm.readString(try jitVm.evaluate("oldObj.a + ':' + oldObj.b + ':' + oldObj.c.v"))
        #expect(checkOldAfterMinor == "nursery_5:5.125:5")

        // 2. JIT under gcStress = true (minor GC on EVERY allocation!)
        let stressJitVm = JSVM(nurseryBytes: 32_768, oldSemiSpaceBytes: 2_097_152)
        stressJitVm.jitEnabled = true
        stressJitVm.jitThreshold = 2
        stressJitVm.heap.gcStress = true
        let stressActual = stressJitVm.readString(try stressJitVm.evaluate(script)) ?? ""
        #expect(stressActual == expected)
        #expect(stressJitVm.heap.minorGCs > 20)

        // 3. Fuel exhaustion inside JIT loops and recursive JIT calls
        let fuelVm = JSVM()
        fuelVm.jitEnabled = true
        fuelVm.jitThreshold = 2
        _ = try fuelVm.evaluate("""
            function spin(n) {
                let s = 0;
                for (let i = 0; i < n; i++) s += i & 1;
                return s;
            }
            for (let k = 0; k < 6; k++) spin(50);
            """)
        fuelVm.setFuelBudget(200)
        var hitBudget = false
        do {
            _ = try fuelVm.evaluate("spin(1000000);")
        } catch VMError.outOfFuel {
            hitBudget = true
        }
        #expect(hitBudget)
        fuelVm.setFuelBudget(nil)
        #expect(try fuelVm.evaluate("spin(100);").asNumber == 50.0)

        // 4. VMCheckpoint rollback & fork cleanly resets JIT state and re-tiers cleanly
        let snapJitVm = JSVM()
        snapJitVm.jitEnabled = true
        snapJitVm.jitThreshold = 2
        _ = try snapJitVm.evaluate("""
            let counter = 0;
            function step(n) {
                let s = 0;
                for (let i = 0; i < n; i++) s += i;
                counter += s;
                return counter;
            }
            for (let k = 0; k < 6; k++) step(10);
            """)
        let beforeCp = try snapJitVm.evaluate("counter").asNumber
        #expect(beforeCp == 270.0)
        let cp = try snapJitVm.checkpoint()
        _ = try snapJitVm.evaluate("step(20);")
        #expect(try snapJitVm.evaluate("counter").asNumber == 460.0)
        try snapJitVm.rollback(to: cp)
        #expect(try snapJitVm.evaluate("counter").asNumber == 270.0)
        // Re-tier after rollback
        for _ in 0..<6 {
            _ = try snapJitVm.evaluate("step(10);")
        }
        #expect(try snapJitVm.evaluate("counter").asNumber == 540.0)

        let forkedJit = try cp.fork()
        forkedJit.jitEnabled = true
        forkedJit.jitThreshold = 2
        #expect(try forkedJit.evaluate("counter").asNumber == 270.0)
        for _ in 0..<6 {
            _ = try forkedJit.evaluate("step(10);")
        }
        #expect(try forkedJit.evaluate("counter").asNumber == 540.0)

        // 5. jitThreshold = 1 lazy-prep guard + CH_FLAG_ARRAY_HAS_PROPS / CH_FLAG_TA_HAS_PROPS regressions
        let edgeVm = JSVM()
        edgeVm.jitEnabled = true
        edgeVm.jitThreshold = 1
        let edgeRes = edgeVm.readString(try edgeVm.evaluate("""
            // Fresh unprepared function called immediately at threshold=1 must NOT compile the 1-word prep stub
            function retConst(a, b) { return 42; }
            const lazy1 = retConst(10, 20);
            const lazy2 = retConst(10, 20);

            // Array with CH_FLAG_ARRAY_HAS_PROPS (non-configurable hole replaced during sort)
            function readElems(a) {
                let s = "";
                for (let i = 0; i < a.length; i++) s += (i ? "," : "") + a[i];
                return s;
            }
            readElems([1, 2]);
            readElems([3, 4]);
            const sortArr = new Array(3);
            sortArr[0] = 2;
            sortArr[1] = 1;
            try {
                sortArr.sort(function(a, b) {
                    Object.defineProperty(sortArr, "2", { value: -1, configurable: false, writable: true });
                    return a - b;
                });
            } catch (e) {}
            const sortStr = readElems(sortArr);

            // TypedArray with overridden length getter (CH_FLAG_TA_HAS_PROPS)
            function taLenGeneric(t) { return t.length; }
            function taLenLoop(t) {
                let s = 0;
                for (let i = 0; i < t.length; i++) s += 1;
                return s;
            }
            const plainU8 = new Uint8Array([1, 2]);
            taLenGeneric(plainU8); taLenGeneric(plainU8);
            taLenLoop(plainU8); taLenLoop(plainU8);
            const propU8 = new Uint8Array([1, 2]);
            Object.defineProperty(propU8, "length", { get() { return 5; } });
            const taG = taLenGeneric(propU8);
            const taL = taLenLoop(propU8);

            [lazy1, lazy2, sortStr, taG, taL].join("|");
            """))
        #expect(edgeRes == "42|42|1,2,-1|5|5")
    }

    @Test("Runtime JIT Wave 5: leaf/ctor/factory inlining, hot/cold PICs, BB cache, virt arguments, BCE, and GC rollback")
    func testRuntimeJITWave5OptimizationsBailoutsAndGC() throws {
        let script = #"""
            const out = [];

            // 1. 4-way polymorphic method dispatch + 5th shape fallback + nested leaf + mustThrow guard
            function A(v) { this.x = v; }
            A.prototype.val = function() { return this.x + 1; };
            function B(v) { this.b = 0; this.x = v; }
            B.prototype.val = function() { return this.x + 2; };
            function C(v) { this.c1 = 0; this.c2 = 0; this.x = v; }
            C.prototype.val = function() { return this.x + 3; };
            function D(v) { this.d1 = 0; this.d2 = 0; this.d3 = 0; this.x = v; }
            D.prototype.val = function() { return this.x + 4; };
            function E(v) { this.e1 = 0; this.e2 = 0; this.e3 = 0; this.e4 = 0; this.x = v; }
            E.prototype.val = function() { return this.x + 5; };

            function callPoly(o) { return o.val(); }
            const objs4 = [new A(10), new B(10), new C(10), new D(10)];
            let pSum = 0;
            for (let i = 0; i < 16; i++) pSum += callPoly(objs4[i & 3]);
            // 5th shape triggers megamorphic fallback; then mutate prototype method
            pSum += callPoly(new E(10));
            A.prototype.val = function() { return this.x + 100; };
            pSum += callPoly(objs4[0]);
            // Object.setPrototypeOf invalidation
            const sub = new B(10);
            Object.setPrototypeOf(sub, C.prototype);
            pSum += callPoly(sub);
            out.push("poly=" + pSum);

            // 2. Multi-branch terminal SET_PROP (in-place owned double + frozen bailout) + CH_PIC_FN_OWN_INLINE overflow
            function Box(x, y) { this.x = x; this.y = y; }
            Box.prototype.bump = function(flag, v) {
                if (flag) { this.x = v; return 1; }
                this.y = v; return 2;
            };
            const bx = new Box(1.5, 2.5);
            let bRes = 0;
            for (let i = 0; i < 10; i++) bRes += bx.bump((i & 1) === 0, i + 0.25);
            const frz = Object.freeze(new Box(3, 4));
            bx.bump(true, 9.5);
            frz.bump(true, 99);
            function FnHost() {}
            FnHost.p1 = 1; FnHost.p2 = 2; FnHost.p3 = 3; FnHost.p4 = 4;
            FnHost.p5 = function(k) { return k * 3; };
            FnHost.p6 = 60;
            function readFnHost(h, k) { return h.p5(k) + h.p6 + (h.prototype ? 1 : 0); }
            let fhSum = 0;
            for (let i = 0; i < 8; i++) fhSum += readFnHost(FnHost, i);
            out.push("box=" + bRes + "," + bx.x + "," + bx.y + "," + frz.x + "," + fhSum);

            // 3. Inline Array.prototype.push / pop + SET_ELEM append + prototype setter guard
            function pushPopTest(a, v) {
                a.push(v);
                return a.pop();
            }
            const dArr = [1.5, 2.5];
            const svArr = ["a", { v: 1 }];
            let ppSum = 0;
            for (let i = 0; i < 10; i++) {
                ppSum += pushPopTest(dArr, i + 0.5);
                const s = pushPopTest(svArr, "k" + i);
                ppSum += s.length;
            }
            const emptyArr = [];
            const emptyPop = pushPopTest(emptyArr, 7);
            const realEmptyPop = (function(a) { return a.pop(); })([]);
            const holeArr = [1, , ];
            const holePop = (function(a) { return a.pop(); })(holeArr);
            function appendElem(a, n) {
                for (let i = 0; i < n; i++) a[a.length] = i * 2;
                return a.length;
            }
            const appA = [];
            for (let i = 0; i < 6; i++) appendElem(appA, 4);
            // Redefine Array.prototype[0] setter temporarily to verify safeArrayProtoShape bailout
            let setterHits = 0;
            Object.defineProperty(Array.prototype, "0", {
                configurable: true,
                set(v) { setterHits += v; },
                get() { return 0; }
            });
            const setterArr = [];
            appendElem(setterArr, 1);
            delete Array.prototype[0];
            out.push("arr=" + ppSum + "," + emptyPop + "," + realEmptyPop + "," + holePop + "," + appA.length + "," + setterHits);

            // 4. Global CH_OP_CALL leaf inlining + self-recursive bl + global reassignment invalidation
            function leafAdd(a, b) { return a + b; }
            function fib(n) { return n <= 1 ? n : fib(n - 1) + fib(n - 2); }
            function callGlob(x) { return leafAdd(x, 5); }
            let gSum = 0;
            for (let i = 0; i < 8; i++) gSum += callGlob(i);
            const oldLeafAdd = leafAdd;
            leafAdd = function(a, b) { return a * b; };
            gSum += callGlob(4);
            leafAdd = oldLeafAdd;
            let fSum = 0;
            for (let i = 0; i < 6; i++) fSum += fib(8);
            out.push("call=" + gSum + "," + fSum);

            // 5. Inline INSTANCEOF + INSTANCEOF+JMP fusion (subclasses, primitives, Symbol.hasInstance, non-callable)
            function Base() {}
            function Derived() {}
            Derived.prototype = Object.create(Base.prototype);
            function checkInst(x, ctor) {
                if (x instanceof ctor) return 1;
                return 0;
            }
            const dInst = new Derived();
            let instSum = 0;
            for (let i = 0; i < 10; i++) {
                instSum += checkInst(dInst, Base) * 10 + checkInst(dInst, Derived) + checkInst(42, Base) + checkInst(null, Base);
            }
            const customHas = { [Symbol.hasInstance](x) { return x === 99; } };
            instSum += checkInst(99, customHas) * 100 + checkInst(1, customHas);
            let badInstErr = false;
            try { checkInst({}, 123); } catch (e) { badInstErr = (e instanceof TypeError); }
            out.push("inst=" + instSum + "," + badInstErr);

            // 6. Virtual read-only arguments + var a = arguments + strict params + fn.apply(this, arguments)
            function sumVirtArgs() {
                let s = arguments.length * 100;
                for (let i = 0; i < arguments.length; i++) s += arguments[i];
                if (arguments[99] !== undefined) s += 9999;
                return s;
            }
            function copyArgsAlias() {
                var a = arguments;
                return a.length + a[0] + a[1];
            }
            function strictArgs(x, y) {
                "use strict";
                return arguments.length + arguments[0] + arguments[1] + x + y;
            }
            let vaSum = 0;
            for (let i = 0; i < 10; i++) {
                vaSum += sumVirtArgs(1, 2, i) + copyArgsAlias(i, 3) + strictArgs(i, 2);
            }
            out.push("args=" + vaSum);

            // 7. Watermark-rollback constructor inlining (direct, nested, Class.create wrapper, factory, mustThrow, custom return, apply monkey-patch)
            function Pair(car, cdr) { this.car = car; this.cdr = cdr; }
            function cons(a, b) { return new Pair(a, b); }
            function Bag() { this.items = []; this.tag = 7; }
            function OuterCtor(v) { this.inner = new Pair(v, v + 1); this.k = 2; }
            function makeClass() {
                return function() { this.initialize.apply(this, arguments); };
            }
            const Vec = makeClass();
            Vec.prototype = {
                x: 0, y: 0, z: 0,
                initialize: function(x, y, z) {
                    this.x = x ? x : 0;
                    this.y = y ? y : 0;
                    this.z = z ? z : 0;
                },
                magnitude: function() { return Math.sqrt(this.x * this.x + this.y * this.y + this.z * this.z); },
                normalize: function() {
                    const m = this.magnitude();
                    return new Vec(this.x / m, this.y / m, this.z / m);
                },
                subtract: function(v, w) {
                    if (!w || !v) throw "missing " + v + "," + w;
                    return new Vec(v.x - w.x, v.y - w.y, v.z - w.z);
                }
            };
            const Col = makeClass();
            Col.prototype = {
                red: 0, green: 0, blue: 0,
                initialize: function(r, g, b) { this.red = r; this.green = g; this.blue = b; },
                add: function(c1, c2) {
                    const r = new Col(0, 0, 0);
                    r.red = c1.red + c2.red;
                    r.green = c1.green + c2.green;
                    r.blue = c1.blue + c2.blue;
                    return r;
                }
            };
            let customReturnFlag = false;
            const sentinelObj = { custom: 777 };
            function MaybeCustom(x) {
                this.x = x;
                if (customReturnFlag) return sentinelObj;
            }
            function buildAll(i) {
                const p = cons(i, i + 1);
                const bg = new Bag();
                const oc = new OuterCtor(i);
                const v1 = new Vec(3, 4, 0);
                const vn = v1.normalize();
                const vs = Vec.prototype.subtract(v1, vn);
                const c = Col.prototype.add(new Col(0.25, 0.5, 0.75), new Col(0.5, 0.25, 0.25));
                const mc = new MaybeCustom(i);
                return p.car + p.cdr + bg.items.length + bg.tag + oc.inner.cdr + vs.x + c.red + c.green + c.blue + (mc.custom || mc.x);
            }
            let ctorSum = 0;
            for (let i = 0; i < 12; i++) ctorSum += buildAll(i);
            customReturnFlag = true;
            ctorSum += buildAll(5);
            customReturnFlag = false;
            let throwCaught = "";
            try { Vec.prototype.subtract(null, new Vec(1, 2, 3)); } catch (e) { throwCaught = String(e); }
            // Monkey-patch Function.prototype.apply to verify wrapper guard invalidation
            const origApply = Function.prototype.apply;
            let applyIntercepts = 0;
            Function.prototype.apply = function(t, a) { applyIntercepts++; return origApply.call(this, t, a); };
            const vPatched = new Vec(5, 6, 7);
            Function.prototype.apply = origApply;
            out.push("ctor=" + Math.round(ctorSum * 100) + "," + throwCaught + "," + applyIntercepts + "," + vPatched.x);

            // 8. Inline 2-arg Math.min / Math.max (-0.0, NaN, non-number) + charCodeAt (ASCII + non-ASCII + OOB)
            function mathAndChar(a, b, s, idx) {
                return [
                    1 / Math.min(a, b),
                    1 / Math.max(a, b),
                    s.charCodeAt(idx)
                ].join(":");
            }
            let mcLast = "";
            for (let i = 0; i < 8; i++) mcLast = mathAndChar(i, 3, "ABCDE", i % 5);
            const negZeroCheck = mathAndChar(-0, 0, "hi", 1);
            const nanCheck = mathAndChar(NaN, 5, "\u00e9\u2603", 1);
            const oobCharCheck = mathAndChar(2, "10", "xy", 5);
            out.push("mc=" + mcLast + "|" + negZeroCheck + "|" + nanCheck + "|" + oobCharCheck);

            // 9. Peephole 1B (== null, != null, === undefined, === true/false, loose == false coercion)
            function cmpNullBool(x) {
                let r = 0;
                if (x == null) r += 1;
                if (x != null) r += 2;
                if (x === null) r += 4;
                if (x === undefined) r += 8;
                if (x === true) r += 16;
                if (x === false) r += 32;
                if (x == false) r += 64;
                return r;
            }
            const cmpVals = [null, undefined, true, false, 0, "", 1, {}];
            let cmpRes = [];
            for (let k = 0; k < 4; k++) {
                cmpRes = [];
                for (let i = 0; i < cmpVals.length; i++) cmpRes.push(cmpNullBool(cmpVals[i]));
            }
            out.push("cmp=" + cmpRes.join(","));

            // 10. Intra-BB object/shape/this caching under getter shape mutation, valueOf side effect, aliased SET_PROP, sloppy primitive this
            function bbGetterTest(o) {
                return o.a + o.b + o.a;
            }
            const plainBB = { a: 1, b: 2 };
            let bbSum = 0;
            for (let i = 0; i < 8; i++) bbSum += bbGetterTest(plainBB);
            const mutObj = { a: 10, c: 0 };
            Object.defineProperty(mutObj, "b", {
                get() { this.d = 99; this.a = 20; return 5; }
            });
            bbSum += bbGetterTest(mutObj);
            function bbValueOfTest(o, k) {
                return o.a + (k + 0) + o.a;
            }
            for (let i = 0; i < 8; i++) bbSum += bbValueOfTest(plainBB, i);
            const sneaky = { a: 3 };
            const mutKey = { valueOf() { sneaky.z = 1; sneaky.a = 30; return 1; } };
            bbSum += bbValueOfTest(sneaky, mutKey);
            function bbAliasSet(x, y) {
                const v1 = x.a;
                y.extra = 5;
                return v1 + x.a + x.extra;
            }
            const al1 = { a: 7 }, al2 = { a: 8, extra: 1 };
            for (let i = 0; i < 8; i++) bbSum += bbAliasSet({ a: 2, extra: 3 }, { a: 2 });
            bbSum += bbAliasSet(al1, al1);
            function sloppyThisTest() { return typeof this + ":" + (this === globalThis); }
            let stRes = "";
            for (let i = 0; i < 8; i++) stRes = sloppyThisTest.call(plainBB);
            stRes += "|" + sloppyThisTest.call(null) + "|" + sloppyThisTest.call(42);
            out.push("bb=" + bbSum + "|" + stRes);

            // 11. Tier A 26-reg integer loop + Dual-Domain Tier B + BCE bailout
            function tierA26(arr) {
                let a0=0,a1=1,a2=2,a3=3,a4=4,a5=5,a6=6,a7=7,a8=8,a9=9;
                let b0=10,b1=11,b2=12,b3=13,b4=14,b5=15;
                const n = arr.length;
                for (let i = 0; i < n; i++) {
                    const v = arr[i] | 0;
                    a0 = (a0 + v) | 0; a1 = (a1 ^ a0) | 0; a2 = (a2 + a1) | 0; a3 = (a3 ^ a2) | 0;
                    a4 = (a4 + a3) | 0; a5 = (a5 ^ a4) | 0; a6 = (a6 + a5) | 0; a7 = (a7 ^ a6) | 0;
                    a8 = (a8 + a7) | 0; a9 = (a9 ^ a8) | 0; b0 = (b0 + a9) | 0; b1 = (b1 ^ b0) | 0;
                    b2 = (b2 + b1) | 0; b3 = (b3 ^ b2) | 0; b4 = (b4 + b3) | 0; b5 = (b5 ^ b4) | 0;
                }
                return (a0 + a5 + a9 + b0 + b5) | 0;
            }
            function tierBWithBail(arr, n) {
                let s = 0.5;
                for (let i = 0; i < n; i++) s += arr[i] * 1.25 + (i & 3);
                return s;
            }
            const tArr = [1, 2, 3, 4, 5, 6, 7, 8];
            let lpSum = 0;
            for (let i = 0; i < 8; i++) lpSum += tierA26(tArr) + tierBWithBail(tArr, tArr.length);
            // Mid-loop BCE/hole bailout
            const holey = [1, 2, , 4];
            const holeSum = tierBWithBail(holey, 4);
            out.push("loop=" + lpSum + "," + isNaN(holeSum));

            out.join(" || ");
            """#

        let interpVm = JSVM()
        let expected = interpVm.readString(try interpVm.evaluate(script)) ?? ""
        #expect(!expected.isEmpty)
        #expect(expected.contains("inst=210,true"))
        #expect(expected.contains("missing null,[object Object],1,5"))

        // 1. Standard JIT parity (threshold = 2)
        let jitVm = JSVM()
        jitVm.jitEnabled = true
        jitVm.jitThreshold = 2
        let jitActual = jitVm.readString(try jitVm.evaluate(script)) ?? ""
        #expect(jitActual == expected)

        // 2. Small nursery (16 KiB) forces frequent nursery OOM rollbacks inside inlined constructors & factories
        let smallNurseryVm = JSVM(nurseryBytes: 16_384, oldSemiSpaceBytes: 2_097_152)
        smallNurseryVm.jitEnabled = true
        smallNurseryVm.jitThreshold = 2
        let smallActual = smallNurseryVm.readString(try smallNurseryVm.evaluate(script)) ?? ""
        #expect(smallActual == expected)
        #expect(smallNurseryVm.heap.minorGCs > 0)

        // 3. gcStress = true (minor GC on EVERY allocation)
        let stressVm = JSVM(nurseryBytes: 32_768, oldSemiSpaceBytes: 2_097_152)
        stressVm.jitEnabled = true
        stressVm.jitThreshold = 2
        stressVm.heap.gcStress = true
        let stressActual = stressVm.readString(try stressVm.evaluate(script)) ?? ""
        #expect(stressActual == expected)
        #expect(stressVm.heap.minorGCs > 50)

        // 4. Major GC + Minor GC mid-flight verifying hot/cold baked PICs, BB cache, and WB guards
        try jitVm.collectMajorGC()
        let afterMajor = try jitVm.evaluate("buildAll(3) + callPoly(objs4[1]) + bbGetterTest(plainBB);").asNumber
        let refAfterMajor = try interpVm.evaluate("buildAll(3) + callPoly(objs4[1]) + bbGetterTest(plainBB);").asNumber
        #expect(afterMajor == refAfterMajor)
        try jitVm.collectMinorGC()
        let afterMinor = try jitVm.evaluate("buildAll(4) + callGlob(6) + sumVirtArgs(1, 2, 3);").asNumber
        let refAfterMinor = try interpVm.evaluate("buildAll(4) + callGlob(6) + sumVirtArgs(1, 2, 3);").asNumber
        #expect(afterMinor == refAfterMinor)

        // 5. Fuel limit inside inlined leaf/constructor calls
        jitVm.setFuelBudget(50)
        var fuelThrown = false
        do {
            _ = try jitVm.evaluate("for (let i = 0; i < 1000; i++) buildAll(i);")
        } catch VMError.outOfFuel {
            fuelThrown = true
        }
        #expect(fuelThrown)
        jitVm.setFuelBudget(nil)
        #expect(try jitVm.evaluate("buildAll(1);").asNumber == (try interpVm.evaluate("buildAll(1);").asNumber))
    }

    @Test("JSX and TSX compilation and execution (tags, fragments, spreads, entities, generics, pragmas) pass interpreter, AOT UBSan, and GC stress")
    func testJSXAndTSXCompilationAndExecution() throws {
        // 1. SourceLanguage inference
        #expect(SourceLanguage.infer(fromPath: "App.tsx") == .tsx)
        #expect(SourceLanguage.infer(fromPath: "Widget.jsx") == .jsx)
        #expect(SourceLanguage.infer(fromPath: "util.ts") == .typeScript)
        #expect(SourceLanguage.infer(fromPath: "util.js") == .javaScript)
        #expect(SourceLanguage.tsx.isTypeScript && SourceLanguage.tsx.isJSX)
        #expect(!SourceLanguage.jsx.isTypeScript && SourceLanguage.jsx.isJSX)

        // 2. Comprehensive TSX program with pragma override, spreads, entities, comments, generics, and nesting
        let tsxSource = #"""
        /**
         * @jsx h
         * @jsxFrag Frag
         */
        const Frag = "__Frag";
        function h(tag: any, props: any, ...children: any[]): any {
            const name = typeof tag === "function" ? tag.name : tag;
            return { tag: name, props, children };
        }
        const UI = {
            Card: {
                Header(p: { title: string }) { return p.title; }
            }
        };
        function List<T>(p: { items: T[] }) { return p.items; }
        const identity = <T,>(x: T): T => x;
        const constrained = <T extends number>(x: T): number => x * 2;
        const withJsxDefault = (el: any = <span>don't ) break</span>) => el;
        const base = { role: "main", id: "old" };

        const tree = (
            <div {...base} id="root" disabled data-raw="a\nb &amp; &#65; &#x42;" icon=<my-icon name="star" />>
                <>
                    <UI.Card.Header title="Hi" />
                    <svg:path d="M0 0" />
                    <p>
                        Don't stop! 100% &amp; &lt;ok&gt;
                        /* not a comment */
                        {/* real comment */}
                        {identity(constrained(21))}
                    </p>
                    <List<number>>single</List>
                    <List<Array<number>>>nested</List>
                    {`tpl:${<em>a / b</em>.tag}:${/ok/.test("ok")}`}
                    {withJsxDefault()}
                </>
            </div>
        );
        JSON.stringify(tree);
        """#

        let vm = JSVM()
        let interpStr = vm.readString(try vm.evaluate(tsxSource, moduleName: "App.tsx", language: .tsx)) ?? ""
        #expect(interpStr.contains(#""tag":"div""#))
        #expect(interpStr.contains(#""role":"main","id":"root","disabled":true"#))
        #expect(interpStr.contains(#""data-raw":"a\\nb & A B""#))
        #expect(interpStr.contains(#""tag":"my-icon""#))
        #expect(interpStr.contains(#""tag":"__Frag""#))
        #expect(interpStr.contains(#""tag":"Header""#))
        #expect(interpStr.contains(#""tag":"svg:path""#))
        #expect(interpStr.contains(#"Don't stop! 100% & <ok> /* not a comment */"#))
        #expect(interpStr.contains(",42]"))
        #expect(interpStr.contains(#"{"tag":"List","props":null,"children":["single"]}"#))
        #expect(interpStr.contains(#"{"tag":"List","props":null,"children":["nested"]}"#))
        #expect(interpStr.contains(#""tpl:em:true""#))
        #expect(interpStr.contains(#"{"tag":"span","props":null,"children":["don't ) break"]}"#))

        // 3. C11 AOT with UBSan parity
        let aotVm = JSVM()
        let (aotRes, aotLib) = try aotVm.evaluateAOT(tsxSource, moduleName: "App.tsx", ubsan: true, language: .tsx)
        let aotStr = withExtendedLifetime(aotLib) { aotVm.readString(aotRes) ?? "" }
        #expect(aotStr == interpStr)

        // 4. gcStress parity
        let stressVm = JSVM(nurseryBytes: 32_768, oldSemiSpaceBytes: 2_097_152)
        stressVm.heap.gcStress = true
        let stressStr = stressVm.readString(try stressVm.evaluate(tsxSource, moduleName: "App.tsx", language: .tsx)) ?? ""
        #expect(stressStr == interpStr)
        #expect(stressVm.heap.minorGCs > 20)

        // 5. Explicit JSXOptions (classic custom factory/fragment) without pragmas
        let jsxOnly = #"""
        const F = "F";
        const mk = (t, p, ...c) => t + ":" + (p ? p.x : "null") + ":" + c.join(",");
        <><box x={7}>hi</box></>;
        """#
        let opts = JSXOptions(runtime: .classic, factory: "mk", fragment: "F")
        let customOut: String = try vm.evaluate(jsxOnly, as: String.self, moduleName: "a.jsx", language: .jsx, jsx: opts)
        #expect(customOut == "F:null:box:7:hi")

        // 6. Syntax error validation
        #expect(throws: CompileError.self) {
            _ = try JSCompiler.compile("const a = <div></span>;", language: .jsx)
        }
        #expect(throws: CompileError.self) {
            _ = try JSCompiler.compile("const a = <div>a > b</div>;", language: .jsx)
        }
        #expect(throws: CompileError.self) {
            _ = try JSCompiler.compile("const a = <div>a } b</div>;", language: .jsx)
        }
        #expect(throws: CompileError.self) {
            _ = try JSCompiler.compile("const a = <div x={} />;", language: .jsx)
        }
        #expect(throws: CompileError.self) {
            // Angle-bracket type assertion is disallowed in TSX
            _ = try JSCompiler.compile("const a = <number>42;", language: .tsx)
        }
        #expect(throws: CompileError.self) {
            // Automatic JSX runtime requires ES module mode
            _ = try JSCompiler.compile("const a = <div />;", language: .tsx, jsx: .automatic(importSource: "react"))
        }
    }

    @Test("Automatic JSX runtime emits jsx/jsxs/Fragment imports, handles key extraction, and skips unused imports")
    func testAutomaticJSXRuntimeAndPragmas() throws {
        // 1. File with @jsxImportSource pragma using jsx, jsxs, Fragment, and key rules
        let autoSrc = #"""
        /** @jsxImportSource my-ui */
        export const a = <div id="one" />;
        export const b = <div key="k1" id="two">only-child</div>;
        export const c = <div key="k2" id="three"><span>1</span><span>2</span></div>;
        export const d = <>{a}{b}</>;
        const extra = { key: "override", z: 9 };
        export const e = <div key="k0" {...extra} />;
        """#
        let mod = try JSCompiler.compileModule(autoSrc, moduleName: "auto.tsx", language: .tsx)
        let jsxImport = try #require(mod.imports.first(where: { $0.specifier == "my-ui/jsx-runtime" }))
        let importedNames = Set(jsxImport.bindings.compactMap(\.importedName))
        #expect(importedNames == ["jsx", "jsxs", "Fragment"])
        #expect(mod.requestedModules.contains(where: { $0.specifier == "my-ui/jsx-runtime" }))

        // Execute compiled module with a mock runtime namespace to verify exact call shapes
        let vm = JSVM()
        let driver = #"""
        const runtime = {
            Fragment: "__FRAG__",
            jsx(type, props, key) { return { fn: "jsx", type, props, key: key ?? null }; },
            jsxs(type, props, key) { return { fn: "jsxs", type, props, key: key ?? null }; },
        };
        const exportsObj = {};
        """#
        _ = try vm.evaluate(driver)
        let resultStr = try vm.withBoundary { () -> String in
            let loaded = try vm.loadModule(mod.bytecode, sourceURL: "auto.tsx")
            let execFn = try vm.run(loaded)
            let execPin = vm.pinRoot(execFn)
            defer { vm.unpinRoot(execPin) }
            let rtVal = vm.getGlobal("runtime")
            let rtPin = vm.pinRoot(rtVal)
            defer { vm.unpinRoot(rtPin) }
            let impArr = try vm.allocSVArray(capacity: 1)
            let impArrPin = vm.pinRoot(impArr)
            defer { vm.unpinRoot(impArrPin) }
            try vm.arrayPush(arrayVal: vm.getRoot(impArrPin), element: vm.getRoot(rtPin))
            let regFn = try vm.evaluate("(function(name, getter) { exportsObj[name] = getter; })")
            let regPin = vm.pinRoot(regFn)
            defer { vm.unpinRoot(regPin) }
            let noopFn = try vm.evaluate("(function() {})")
            let noopPin = vm.pinRoot(noopFn)
            defer { vm.unpinRoot(noopPin) }
            _ = try vm.call(vm.getRoot(execPin), thisVal: .undefined, args: [
                vm.getRoot(impArrPin), vm.getRoot(regPin), vm.getRoot(noopPin)
            ])
            let summary = try vm.evaluate("""
            JSON.stringify({
                a: exportsObj.a(),
                b: exportsObj.b(),
                c: exportsObj.c(),
                d: exportsObj.d(),
                e: exportsObj.e(),
            })
            """)
            return vm.readString(summary) ?? ""
        }
        #expect(resultStr.contains(#""a":{"fn":"jsx","type":"div","props":{"id":"one"},"key":null}"#))
        #expect(resultStr.contains(#""b":{"fn":"jsx","type":"div","props":{"id":"two","children":"only-child"},"key":"k1"}"#))
        #expect(resultStr.contains(#""c":{"fn":"jsxs","type":"div","props":{"id":"three","children":[{"fn":"jsx","type":"span","props":{"children":"1"},"key":null},{"fn":"jsx","type":"span","props":{"children":"2"},"key":null}]},"key":"k2"}"#))
        #expect(resultStr.contains(#""d":{"fn":"jsxs","type":"__FRAG__""#))
        // Spread after `key` preserves key inside props so spread can override it
        #expect(resultStr.contains(#""e":{"fn":"jsx","type":"div","props":{"key":"override","z":9},"key":null}"#))

        // 2. TSX file without JSX in automatic mode must NOT inject a jsx-runtime import
        let noJsx = try JSCompiler.compileModule(
            "export const add = (a: number, b: number): number => a + b;",
            moduleName: "helpers.tsx",
            language: .tsx,
            jsx: .automatic(importSource: "react")
        )
        #expect(noJsx.imports.isEmpty)
        #expect(noJsx.requestedModules.isEmpty)
    }

    @Test("ModuleResolver resolves node_modules, scoped packages, exports conditions/patterns, imports, self-ref, and symlinks")
    func testModuleResolverNodeModulesExportsAndImports() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("chamois-resolver-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: root) }

        func write(_ relPath: String, _ content: String) throws -> String {
            let url = root.appendingPathComponent(relPath)
            try fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Self.writeTextFile(content, to: url)
            return url.resolvingSymlinksInPath().path
        }

        // Root package with self-reference & `#` subpath imports
        _ = try write("package.json", """
        {
          "name": "my-app",
          "type": "module",
          "exports": {
            ".": "./src/public.ts"
          },
          "imports": {
            "#util": "./src/util.ts",
            "#sub/*": "./src/sub/*.tsx",
            "#ext": "dual-pkg"
          }
        }
        """)
        let appEntry = try write("src/nested/app.tsx", "export {};\n")
        let publicTS = try write("src/public.ts", "export const pub = 1;\n")
        let utilTS = try write("src/util.ts", "export const u = 2;\n")
        let subCardTSX = try write("src/sub/card.tsx", "export const c = 3;\n")

        // Dual ESM/CJS package with ordered conditional exports, wildcard patterns, null block, and trailing-slash prefix
        _ = try write("node_modules/dual-pkg/package.json", """
        {
          "name": "dual-pkg",
          "exports": {
            ".": {
              "types": "./dist/index.d.ts",
              "import": "./dist/index.mjs",
              "require": "./dist/index.cjs",
              "default": "./dist/fallback.js"
            },
            "./feat/*": "./dist/feat/*.mjs",
            "./internal": null,
            "./legacy/": "./dist/legacy/"
          }
        }
        """)
        let dualESM = try write("node_modules/dual-pkg/dist/index.mjs", "export const kind = 'esm';\n")
        let dualCJS = try write("node_modules/dual-pkg/dist/index.cjs", "module.exports = { kind: 'cjs' };\n")
        let dualFeat = try write("node_modules/dual-pkg/dist/feat/alpha.mjs", "export const alpha = 1;\n")
        let dualLegacy = try write("node_modules/dual-pkg/dist/legacy/old.js", "module.exports = 9;\n")

        // Scoped package with legacy `module` vs `main` fields (no `exports`)
        _ = try write("node_modules/@acme/lib/package.json", """
        {
          "name": "@acme/lib",
          "module": "./esm/entry.js",
          "main": "./cjs/entry.js"
        }
        """)
        let acmeESM = try write("node_modules/@acme/lib/esm/entry.js", "var a=1;export{a};\n")
        let acmeCJS = try write("node_modules/@acme/lib/cjs/entry.js", "exports.a = 1;\n")

        // Symlinked pnpm-style package whose transitive dependency lives beside its realpath
        let pnpmStorePkg = root.appendingPathComponent("store/linked-pkg")
        _ = try write("store/linked-pkg/package.json", """
        { "name": "linked-pkg", "main": "./index.js" }
        """)
        let linkedIndex = try write("store/linked-pkg/index.js", "module.exports = require('leaf-dep');\n")
        let leafIndex = try write("store/node_modules/leaf-dep/index.js", "module.exports = 77;\n")
        let symlinkPath = root.appendingPathComponent("node_modules/linked-pkg")
        try fm.createSymbolicLink(at: symlinkPath, withDestinationURL: pnpmStorePkg)

        let resolver = ModuleResolver()

        // Ancestor node_modules + conditional exports order (import vs require, skipping `types`)
        let resESM = try resolver.resolve(specifier: "dual-pkg", from: appEntry, isRequire: false)
        #expect(resESM.path == dualESM)
        #expect(resESM.format == .esm)

        let resCJS = try resolver.resolve(specifier: "dual-pkg", from: appEntry, isRequire: true)
        #expect(resCJS.path == dualCJS)
        #expect(resCJS.format == .commonJS)

        // Wildcard `*` export pattern
        let resFeat = try resolver.resolve(specifier: "dual-pkg/feat/alpha", from: appEntry)
        #expect(resFeat.path == dualFeat)

        // Legacy trailing-slash export
        let resLeg = try resolver.resolve(specifier: "dual-pkg/legacy/old.js", from: appEntry)
        #expect(resLeg.path == dualLegacy)

        // Explicitly null-blocked export fails with packageExportNotDefined
        #expect(throws: ModuleResolutionError.packageExportNotDefined(packageName: "dual-pkg", subpath: "./internal")) {
            _ = try resolver.resolve(specifier: "dual-pkg/internal", from: appEntry)
        }

        // Scoped package legacy `module` (ESM) vs `main` (CJS) + minified single-line ESM detection
        let resAcmeESM = try resolver.resolve(specifier: "@acme/lib", from: appEntry, isRequire: false)
        #expect(resAcmeESM.path == acmeESM)
        #expect(resAcmeESM.format == .esm)
        let resAcmeCJS = try resolver.resolve(specifier: "@acme/lib", from: appEntry, isRequire: true)
        #expect(resAcmeCJS.path == acmeCJS)
        #expect(resAcmeCJS.format == .commonJS)

        // Package `#` imports (exact, wildcard, and bare package target)
        #expect((try resolver.resolve(specifier: "#util", from: appEntry)).path == utilTS)
        #expect((try resolver.resolve(specifier: "#sub/card", from: appEntry)).path == subCardTSX)
        #expect((try resolver.resolve(specifier: "#ext", from: appEntry)).path == dualESM)

        // Package self-reference
        #expect((try resolver.resolve(specifier: "my-app", from: appEntry)).path == publicTS)

        // TypeScript `.js` -> `.ts` / `.jsx` -> `.tsx` relative specifier rewriting
        #expect((try resolver.resolve(specifier: "../util.js", from: appEntry)).path == utilTS)
        #expect((try resolver.resolve(specifier: "../sub/card.jsx", from: appEntry)).path == subCardTSX)

        // Symlinked pnpm-style package resolves its transitive dep from realpath ancestor node_modules
        let resLinked = try resolver.resolve(specifier: "linked-pkg", from: appEntry, isRequire: true)
        #expect(resLinked.path == linkedIndex)
        let resLeaf = try resolver.resolve(specifier: "leaf-dep", from: resLinked.path, isRequire: true)
        #expect(resLeaf.path == leafIndex)

        // Lexical ESM syntax detector (minified ESM vs CJS vs strings/comments)
        #expect(ModuleResolver.containsESModuleSyntax("var n=1;export{n};"))
        #expect(ModuleResolver.containsESModuleSyntax("/* c */ import x from 'y';"))
        #expect(!ModuleResolver.containsESModuleSyntax("const s = 'import x from \"y\"'; module.exports = s;"))
        #expect(!ModuleResolver.containsESModuleSyntax("const p = import('./dyn.js'); console.log(import.meta);"))
    }

    @Test("chamois CLI and standalone build resolve node_modules (ESM, CJS interop, automatic TSX runtime, #imports)")
    func testCLINodeModulesCommonJSInteropAndTSXStandaloneBuild() throws {
        let chamoisBin = try #require(Self.builtChamoisCLIURL())
        let fm = FileManager.default
        let tmp = fm.temporaryDirectory.appendingPathComponent("chamois-nm-e2e-\(UUID().uuidString)", isDirectory: true)
        let proj = tmp.appendingPathComponent("proj", isDirectory: true)
        try fm.createDirectory(at: proj, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: tmp) }

        func write(_ rel: String, _ body: String) throws -> URL {
            let u = proj.appendingPathComponent(rel)
            try fm.createDirectory(at: u.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Self.writeTextFile(body, to: u)
            return u
        }

        // Root package.json with `#` import
        _ = try write("package.json", """
        {
          "name": "demo-tsx-app",
          "type": "module",
          "imports": {
            "#brand": "./src/brand.ts"
          }
        }
        """)
        _ = try write("src/brand.ts", "export const BRAND = 'Chamois';\n")

        // 1. ESM JSX runtime package in node_modules (minified single-line ESM without `"type": "module"`, like Preact)
        _ = try write("node_modules/mini-jsx/package.json", """
        {
          "name": "mini-jsx",
          "exports": {
            ".": { "import": "./dist/index.module.js" },
            "./jsx-runtime": { "import": "./dist/jsx-runtime.module.js" }
          }
        }
        """)
        _ = try write("node_modules/mini-jsx/dist/jsx-runtime.module.js", """
        const Fragment="__F__";function jsx(t,p,k){return{t:typeof t==="function"?t(p):t,p,k:k??null}}const jsxs=jsx;export{Fragment,jsx,jsxs};
        """)
        _ = try write("node_modules/mini-jsx/dist/index.module.js", """
        function render(node){if(node==null||typeof node==="boolean")return"";if(typeof node!=="object")return String(node);if(Array.isArray(node))return node.map(render).join("");if(node.t&&typeof node.t==="object")return render(node.t);const c=render(node.p&&node.p.children);if(node.t==="__F__")return c;const attrs=Object.keys(node.p||{}).filter(k=>k!=="children").map(k=>` ${k}="${node.p[k]}"`).join("");return `<${node.t}${attrs}>${c}</${node.t}>`;}export{render};
        """)

        // 2. CommonJS package in node_modules with relative require(), JSON require(), and circular require()
        _ = try write("node_modules/cjs-math/package.json", """
        { "name": "cjs-math", "main": "./index.js" }
        """)
        _ = try write("node_modules/cjs-math/data.json", """
        { "offset": 10 }
        """)
        _ = try write("node_modules/cjs-math/helper.js", """
        const data = require('./data.json');
        exports.addOffset = function(x) { return x + data.offset; };
        """)
        _ = try write("node_modules/cjs-math/index.js", """
        const helper = require('./helper');
        function compute(n) { return helper.addOffset(n * 3); }
        module.exports = { compute, version: '1.0' };
        """)

        // 3. Scoped ESM package
        _ = try write("node_modules/@demo/badge/package.json", """
        { "name": "@demo/badge", "type": "module", "exports": "./index.js" }
        """)
        _ = try write("node_modules/@demo/badge/index.js", """
        export function formatBadge(label, val) { return `${label}:${val}`; }
        """)

        // Entry TSX file exercising automatic JSX runtime, CJS default+named imports, scoped package, and `#` imports
        let entryTSX = try write("src/app.tsx", """
        /** @jsxImportSource mini-jsx */
        import { render } from "mini-jsx";
        import cjsMath, { compute } from "cjs-math";
        import { formatBadge } from "@demo/badge";
        import { BRAND } from "#brand";

        function Pill({ text }: { text: string }) {
            return <span class="pill">{text}</span>;
        }

        const total = compute(7);
        const html = render(
            <div data-v={cjsMath.version}>
                <>
                    <Pill text={formatBadge(BRAND, total)} />
                    <b>done</b>
                </>
            </div>
        );
        console.log(html);
        """)

        let expectedHTML = #"<div data-v="1.0"><span class="pill">Chamois:31</span><b>done</b></div>"#

        // Run directly via CLI
        let runDirect = try Self.runCLI(chamoisBin, arguments: [entryTSX.path], cwd: proj)
        #expect(runDirect.exitCode == 0, "stderr: \(runDirect.stderr)")
        #expect(runDirect.stdout.trimmingCharacters(in: .whitespacesAndNewlines) == expectedHTML)

        // Build standalone executable, delete project & node_modules, and execute standalone binary
        let outBin = tmp.appendingPathComponent("tsx_nm_bin" + Self.executableExtension)
        let buildRes = try Self.runCLI(chamoisBin, arguments: ["build", entryTSX.path, "-o", outBin.path], cwd: proj)
        #expect(buildRes.exitCode == 0, "stderr: \(buildRes.stderr)")

        // Also test direct `.cjs` execution before deleting `proj`
        let entryCJS = try write("entry.cjs", """
        const m = require('cjs-math');
        console.log('cjs:' + m.compute(4) + ':' + (typeof require.resolve('cjs-math') === 'string'));
        """)
        let runCJS = try Self.runCLI(chamoisBin, arguments: [entryCJS.path], cwd: proj)
        #expect(runCJS.exitCode == 0, "stderr: \(runCJS.stderr)")
        #expect(runCJS.stdout.trimmingCharacters(in: .whitespacesAndNewlines) == "cjs:22:true")

        // Delete entire project + node_modules to verify standalone binary is 100% self-contained
        try Self.removeTree(proj)
        let runStandalone = try Self.runCLI(outBin, arguments: [], cwd: tmp)
        #expect(runStandalone.exitCode == 0, "stderr: \(runStandalone.stderr)")
        #expect(runStandalone.stdout.trimmingCharacters(in: .whitespacesAndNewlines) == expectedHTML)
    }

    @Test("Public JSModuleLoader: Swift evaluateModule with TSX, node_modules, CJS, JSON, virtual modules, AOT UBSan, gcStress, and LockedJSVM async")
    func testPublicJSModuleLoaderAPI() async throws {
        let fm = FileManager.default
        let tmp = fm.temporaryDirectory.appendingPathComponent("chamois_public_loader_\(UUID().uuidString)")
        try fm.createDirectory(at: tmp, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: tmp) }

        func write(_ rel: String, _ content: String) throws -> URL {
            let url = tmp.appendingPathComponent(rel)
            try fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Self.writeTextFile(content, to: url)
            return url
        }

        // Package with JSX automatic runtime
        _ = try write("node_modules/ui-rt/package.json", """
        { "name": "ui-rt", "type": "module", "exports": { ".": "./index.js", "./jsx-runtime": "./jsx-runtime.js" } }
        """)
        _ = try write("node_modules/ui-rt/jsx-runtime.js", """
        export function jsx(type, props) {
            return typeof type === 'function' ? type(props) : { type, props };
        }
        export const jsxs = jsx;
        export const Fragment = ({ children }) => children;
        """)
        _ = try write("node_modules/ui-rt/index.js", """
        export function render(node) {
            if (Array.isArray(node)) return node.map(render).join('');
            if (node == null) return '';
            if (typeof node !== 'object') return String(node);
            const children = node.props && node.props.children !== undefined ? render(node.props.children) : '';
            return `<${node.type}>${children}</${node.type}>`;
        }
        """)

        // CommonJS package
        _ = try write("node_modules/cjs-calc/package.json", """
        { "name": "cjs-calc", "main": "./index.js" }
        """)
        _ = try write("node_modules/cjs-calc/index.js", """
        let bias = 5;
        exports.addBias = (n) => n + bias;
        exports.bumpBias = (d) => { bias += d; return bias; };
        """)

        // JSON module + dynamic import target + live-binding ESM helper
        _ = try write("src/config.json", #"{"prefix":"ok"}"#)
        _ = try write("src/counter.ts", """
        export let count: number = 10;
        export function inc(by: number): number {
            count += by;
            return count;
        }
        """)
        _ = try write("src/lazy.ts", """
        export const tag: string = "lazy-loaded";
        """)
        let entryURL = try write("src/main.tsx", """
        /** @jsxImportSource ui-rt */
        import { render } from "ui-rt";
        import calc, { addBias } from "cjs-calc";
        import cfg from "./config.json";
        import { count, inc } from "./counter";

        export let liveCount = count;
        export function step(): number {
            liveCount = inc(3);
            return liveCount;
        }
        export function loadLazy(): Promise<string> {
            return import("./lazy").then(m => m.tag);
        }
        export const rendered: string = render(
            <div>{cfg.prefix}:{addBias(count)}:{calc.bumpBias(2)}</div>
        );
        """)

        // 1. Interpreter + gcStress + live bindings + lazy dynamic import after evaluateModule returns
        do {
            let vm = JSVM()
            vm.heap.gcStress = true
            let ns = try vm.evaluateModule(at: entryURL)
            let nsPin = vm.pinRoot(ns)
            defer { vm.unpinRoot(nsPin) }

            let rendered = try vm.withBoundary {
                let v = try vm.getPropertyThrowing(vm.getRoot(nsPin), atomId: vm.internAtom("rendered"))
                return vm.readString(v)
            }
            #expect(rendered == "<div>ok:15:7</div>")

            // Exercise live binding getter and exported function after evaluateModule returned
            let stepped: Int = try vm.withBoundary {
                let stepFn = try vm.getPropertyThrowing(vm.getRoot(nsPin), atomId: vm.internAtom("step"))
                let ret = try vm.call(stepFn, thisVal: .undefined, args: [])
                let liveVal = try vm.getPropertyThrowing(vm.getRoot(nsPin), atomId: vm.internAtom("liveCount"))
                #expect(ret.asNumber == 13)
                return Int(liveVal.asNumber ?? -1)
            }
            #expect(stepped == 13)

            // Exercise lazy dynamic import() via retained defaultModuleLoader
            let lazyTag: String? = try vm.withBoundary {
                let loadFn = try vm.getPropertyThrowing(vm.getRoot(nsPin), atomId: vm.internAtom("loadLazy"))
                let p = try vm.call(loadFn, thisVal: .undefined, args: [])
                let pPin = vm.pinRoot(p)
                defer { vm.unpinRoot(pPin) }
                var resolvedTag: String?
                let onFulfilled = try vm.registerNativeFunction({ vm, _, args in
                    resolvedTag = args.first.flatMap { vm.readString($0) }
                    return .undefined
                }, name: "", length: 1)
                let onPin = vm.pinRoot(onFulfilled)
                defer { vm.unpinRoot(onPin) }
                let thenFn = try vm.getPropertyThrowing(vm.getRoot(pPin), atomId: vm.internAtom("then"))
                let thenPin = vm.pinRoot(thenFn)
                defer { vm.unpinRoot(thenPin) }
                _ = try vm.call(vm.getRoot(thenPin), thisVal: vm.getRoot(pPin), args: [vm.getRoot(onPin)])
                try vm.drainMicrotasks()
                return resolvedTag
            }
            #expect(lazyTag == "lazy-loaded")

            // 2. Virtual modules registered on defaultModuleLoader + in-memory evaluateModule(_:virtualPath:)
            vm.defaultModuleLoader.registerVirtualModule(
                specifier: "host:env",
                source: "export const env = 'embedded'; export const factor = 6;"
            )
            let virtNs = try vm.evaluateModule("""
            import { env, factor } from "host:env";
            export const summary: string = `${env}:${factor * 7}`;
            """, virtualPath: "/virtual/entry.ts")
            let summary = try vm.withBoundary {
                let v = try vm.getPropertyThrowing(virtNs, atomId: vm.internAtom("summary"))
                return vm.readString(v)
            }
            #expect(summary == "embedded:42")
        }

        // 3. Full C11 AOT with UBSan enabled across the module graph
        do {
            let vm = JSVM()
            let ns = try vm.evaluateModule(
                at: entryURL,
                options: JSModuleLoaderOptions(aot: true, aotUBSan: true)
            )
            let rendered = try vm.withBoundary {
                let v = try vm.getPropertyThrowing(ns, atomId: vm.internAtom("rendered"))
                return vm.readString(v)
            }
            #expect(rendered == "<div>ok:15:7</div>")
        }

        // 4. LockedJSVM.evaluateModuleAsync with top-level await
        let tlaURL = try write("src/tla.ts", """
        import { inc } from "./counter";
        const waited: number = await Promise.resolve(inc(9));
        globalThis.__tlaTotal = waited;
        """)
        let locked = LockedJSVM()
        try await locked.evaluateModuleAsync(at: tlaURL)
        let tlaTotal: Int = locked.withVM { vm in
            vm.withBoundary {
                Int(vm.getGlobal("__tlaTotal").asNumber ?? -1)
            }
        }
        #expect(tlaTotal == 19)
    }

    @Test func testLanguageConformanceWave2() throws {
        // Early SyntaxErrors fixed in Wave 2
        let invalidSnippets = [
            "if (false) lbl: function f() {}",
            "var o = {}; o.'a';",
            "var o = {}; o?.123;",
            "function* g() { (x = yield) => {}; }",
            "({ __proto__: null, '__proto__': null });",
        ]
        for bad in invalidSnippets {
            #expect(throws: Error.self) {
                _ = try JSCompiler.compile(bad, moduleName: "invalid_wave2.js")
            }
        }

        let js = """
        (function() {
            const results = [];

            // 1. Division after function expression
            const divRes = (function(){ return 6; } / { valueOf() { return 2; } });
            results.push("div:" + divRes);

            // 2. Parenthesized identifier assignment does not infer function name
            let fn;
            (fn) = function() {};
            results.push("fnName:" + fn.name);

            // 3. Computed property ToPropertyKey before value evaluation
            const order1 = [];
            const obj1 = {
                [{ toString() { order1.push("key"); return "k"; } }]: (order1.push("val"), 42)
            };
            results.push("comp:" + order1.join(",") + ":" + obj1.k);

            // 4. Keyed destructuring target evaluation order
            const order2 = [];
            ({
                [{ toString() { order2.push("sk"); return "p"; } }]:
                (order2.push("tgt"), { set q(v) { order2.push("set:" + v); } })[
                    (order2.push("tk"), { toString() { order2.push("tk-str"); return "q"; } })
                ] = (order2.push("def"), 9)
            } = { get p() { order2.push("get"); return undefined; } });
            results.push("dstr:" + order2.join(","));

            // 5. Object rest on Proxy preserves single ownKeys order and skips excluded before gopd
            const traps = [];
            const sym = Symbol("s");
            const pTarget = { a: 1, [sym]: 2, b: 3 };
            const proxy = new Proxy(pTarget, {
                ownKeys(t) { traps.push("ownKeys"); return ["a", sym, "b"]; },
                getOwnPropertyDescriptor(t, k) {
                    traps.push("gopd:" + String(k));
                    return Reflect.getOwnPropertyDescriptor(t, k);
                }
            });
            const { a, ...rest } = proxy;
            results.push("rest:" + a + ":" + rest[sym] + ":" + rest.b + ":" + traps.join(","));

            // 6. for-in skips keys deleted before being visited
            const m = Object.create(null);
            m.aa = 1; m.ba = 2; m.ca = 3;
            let acc = "";
            for (var k in m) {
                delete m.ba;
                acc += k + m[k];
            }
            results.push("forin:" + acc);

            // 7. for-of head TDZ leaves closure in iterable permanently uninitialized
            let x = "outside";
            var probeExpr, probeDecl, probeBody;
            for (let [x, _ = (probeDecl = () => x)] of (probeExpr = () => typeof x, [["inside"]])) {
                probeBody = () => x;
            }
            let headTdzThrew = false;
            try { probeExpr(); } catch (e) { headTdzThrew = e instanceof ReferenceError; }
            results.push("forTdz:" + headTdzThrew + ":" + probeDecl() + ":" + probeBody());

            // 8. Generator preserves 'use strict' and closes destructuring iterator on return()
            let closeCount = 0;
            const innerIter = {
                next() { return { done: false, value: undefined }; },
                return() { closeCount += 1; return {}; }
            };
            const innerIterable = { [Symbol.iterator]() { return innerIter; } };
            const objM = {
                *m() {
                    'use strict';
                    return this;
                }
            };
            const strictThis = (0, objM.m)().next().value;
            function* gClose() {
                for ([{} = yield] of [innerIterable]) {}
            }
            const gc = gClose();
            gc.next();
            const r = gc.return(777);
            results.push("gen:" + (strictThis === undefined) + ":" + closeCount + ":" + r.value + ":" + r.done);

            // 9. Non-await async function hoists nested function declarations
            let awaitedVal = 0;
            async function noAwaitAsync() {
                function inner() { awaitedVal = 5; }
                inner();
            }
            noAwaitAsync();
            results.push("noAwait:" + awaitedVal);

            // 10. Async loop per-iteration lexical binding capture across await
            globalThis.__w2Async = "";
            (async function() {
                const fns = [];
                for (let item of [10, 20, 30]) {
                    await Promise.resolve();
                    let copy = item;
                    fns.push(() => copy);
                }
                globalThis.__w2Async = fns.map(f => f()).join(",");
            })();

            return results.join("|");
        })();
        """

        let expected = [
            "div:NaN",
            "fnName:",
            "comp:key,val:42",
            "dstr:sk,tgt,tk,get,def,tk-str,set:9",
            "rest:1:2:3:ownKeys,gopd:Symbol(s),gopd:b",
            "forin:aa1ca3",
            "forTdz:true:inside:inside",
            "gen:true:1:777:true",
            "noAwait:5",
        ].joined(separator: "|")

        // 1. Interpreter
        do {
            let vm = JSVM()
            let res = try vm.evaluate(js)
            let resPin = vm.pinRoot(res)
            defer { vm.unpinRoot(resPin) }
            try vm.drainMicrotasks()
            #expect(vm.readString(vm.getRoot(resPin)) == expected)
            #expect(vm.readString(vm.getGlobal("__w2Async")) == "10,20,30")
        }

        // 2. Full C11 AOT with UBSan
        do {
            let vm = JSVM()
            let (res, lib) = try vm.evaluateAOT(js, ubsan: true)
            let resPin = vm.pinRoot(res)
            defer { vm.unpinRoot(resPin) }
            try vm.drainMicrotasks()
            #expect(vm.readString(vm.getRoot(resPin)) == expected)
            #expect(vm.readString(vm.getGlobal("__w2Async")) == "10,20,30")
            withExtendedLifetime(lib) {}
        }

        // 3. gcStress = true
        do {
            let vm = JSVM()
            vm.heap.gcStress = true
            let res = try vm.evaluate(js)
            let resPin = vm.pinRoot(res)
            defer { vm.unpinRoot(resPin) }
            try vm.drainMicrotasks()
            #expect(vm.readString(vm.getRoot(resPin)) == expected)
            #expect(vm.readString(vm.getGlobal("__w2Async")) == "10,20,30")
        }
    }

    @Test func testLanguageConformanceWave3() throws {
        let js = """
        (function() {
            const out = [];

            // 1. try/catch/finally: catch throws still runs finally, finally overrides catch
            let finRan = 0;
            let caught1 = "";
            try {
                try { throw "e1"; } catch (e) { throw "e2"; } finally { finRan++; throw "e3"; }
            } catch (e) { caught1 = e; }
            out.push("tcf:" + finRan + ":" + caught1);

            // 2. Derived constructor: double super() throws ReferenceError after Base() runs and without re-running fields
            let baseCalls = 0, fieldInits = 0;
            class Base { constructor() { baseCalls++; } }
            class Sub extends Base {
                f = ++fieldInits;
                constructor() {
                    super();
                    let err = null;
                    try { super(); } catch (e) { err = e instanceof ReferenceError; }
                    this.doubleErr = err;
                }
            }
            const sub = new Sub();
            out.push("dbl:" + baseCalls + ":" + fieldInits + ":" + sub.doubleErr);

            // 4. Derived constructor return override runs finally { super(); } before checking `this`
            class RetFin extends Base {
                constructor() {
                    try { return; } finally { super(); }
                }
            }
            out.push("retfin:" + (typeof new RetFin()));

            // 5. super[key] evaluates GetThisBinding before key, and GetSuperBase before ToPropertyKey
            let uninitSuperErr = false;
            class BadBase { constructor() { throw new Error("should not run"); } }
            class UninitSub extends BadBase {
                constructor() { super[super()]; }
            }
            try { new UninitSub(); } catch (e) { uninitSuperErr = e instanceof ReferenceError; }

            const p1 = { p: 1 }, p2 = { p: -1 };
            const obj = { __proto__: p1, m() { return super[{ toString() { Object.setPrototypeOf(obj, p2); return "p"; } }] += 1; } };
            out.push("sup:" + uninitSuperErr + ":" + obj.m());

            // 6. Sloppy super.y = 9 on frozen receiver does not throw; null super evaluates RHS first
            const sloppyObj = { method() { super.x = 1; Object.freeze(sloppyObj); super.y = 2; } };
            sloppyObj.method();
            let rhsCount = 0, nullSupErr = false;
            class NullSup { static m() { super.x = (rhsCount += 1); } }
            Object.setPrototypeOf(NullSup, null);
            try { NullSup.m(); } catch (e) { nullSupErr = e instanceof TypeError; }
            out.push("sloppy:" + ("x" in sloppyObj) + ":" + ("y" in sloppyObj) + ":" + rhsCount + ":" + nullSupErr);

            // 7. Derived class restricted properties (caller/arguments) and strict extends expression
            class RBase {}
            class RSub extends RBase {}
            let subCallerSetErr = false;
            try { RSub.caller = {}; } catch (e) { subCallerSetErr = e instanceof TypeError; }
            const StrictExt = class extends function() { arguments.callee; } {};
            let strictExtErr = false;
            try { new StrictExt(); } catch (e) { strictExtErr = e instanceof TypeError; }
            out.push("restr:" + subCallerSetErr + ":" + strictExtErr);

            // 8. Class inner name lexical scope in heritage & TDZ
            let tdzExtErr = false;
            try { var x = (class x extends x {}); } catch (e) { tdzExtErr = e instanceof ReferenceError; }
            let probeH, setH;
            class HCls extends (probeH = () => HCls, setH = () => { HCls = null; }, Object) {}
            const origHCls = HCls;
            HCls = null;
            let setHErr = false;
            try { setH(); } catch (e) { setHErr = e instanceof TypeError; }
            out.push("heritage:" + tdzExtErr + ":" + (probeH() === origHCls) + ":" + setHErr);

            // 9. Static fields and static blocks run in interleaved source order with separate var scopes
            const seq = [];
            var outerV = "outer";
            let seenV = "";
            class StatOrder {
                static a = seq.push("f1");
                static { var outerV = "b1"; seq.push("b1"); }
                static b = seq.push("f2");
                static { seenV = outerV; seq.push("b2"); }
            }
            out.push("static:" + seq.join(",") + ":" + seenV);

            return out.join("|");
        })();
        """

        let expected = [
            "tcf:1:e3",
            "dbl:2:1:true",
            "retfin:object",
            "sup:true:2",
            "sloppy:true:false:1:true",
            "restr:true:true",
            "heritage:true:true:true",
            "static:f1,b1,f2,b2:outer",
        ].joined(separator: "|")

        let cvBreakVal = "99; do { -99; try { 39 } catch (e) { -1 } finally { 42; break; -2 }; } while (false);"
        let cvBreakEmpty = "99; do { -99; try { 39 } catch (e) { -1 } finally { break; -2 }; } while (false);"
        let cvNormal = "99; do { -99; try { 39 } catch (e) { -1 } finally { 42; }; } while (false);"

        // 1. Interpreter
        do {
            let vm = JSVM()
            let res = try vm.evaluate(js)
            #expect(vm.readString(res) == expected)
            #expect(try vm.evaluate(cvBreakVal).asNumber == 42)
            #expect(try vm.evaluate(cvBreakEmpty).isUndefined)
            #expect(try vm.evaluate(cvNormal).asNumber == 39)
        }

        // 2. Full C11 AOT with UBSan
        do {
            let vm = JSVM()
            let (res, lib) = try vm.evaluateAOT(js, ubsan: true)
            #expect(vm.readString(res) == expected)
            withExtendedLifetime(lib) {}
            let (r1, l1) = try vm.evaluateAOT(cvBreakVal, ubsan: true)
            #expect(r1.asNumber == 42)
            withExtendedLifetime(l1) {}
            let (r2, l2) = try vm.evaluateAOT(cvBreakEmpty, ubsan: true)
            #expect(r2.isUndefined)
            withExtendedLifetime(l2) {}
            let (r3, l3) = try vm.evaluateAOT(cvNormal, ubsan: true)
            #expect(r3.asNumber == 39)
            withExtendedLifetime(l3) {}
        }

        // 3. gcStress = true
        do {
            let vm = JSVM()
            vm.heap.gcStress = true
            let res = try vm.evaluate(js)
            #expect(vm.readString(res) == expected)
            #expect(try vm.evaluate(cvBreakVal).asNumber == 42)
            #expect(try vm.evaluate(cvBreakEmpty).isUndefined)
            #expect(try vm.evaluate(cvNormal).asNumber == 39)
        }
    }

    @Test("Test262 language conformance wave 4: async generators, ES modules, dynamic import, and TLA cycles")
    func testLanguageConformanceWave4() throws {
        let asyncGenJS = """
        (function() {
            const out = [];
            async function run() {
                // 1. Implicit vs explicit return undefined ticks in async generator
                const ticks = [];
                async function* gImplicit() { return; }
                async function* gExplicit() { return undefined; }
                let p1 = gImplicit().next().then(() => ticks.push("imp"));
                let p2 = gExplicit().next().then(() => ticks.push("exp"));
                Promise.resolve().then(() => ticks.push("t1")).then(() => ticks.push("t2"));
                await Promise.all([p1, p2]);
                out.push("ret:" + ticks.join(","));

                // 2. yield* in async generator preserves inner Promise and awaits return arg when no .return()
                const innerP = Promise.resolve(42);
                const innerIter = {
                    [Symbol.asyncIterator]() { return this; },
                    next() { return { value: innerP, done: false }; }
                };
                async function* gStar() { yield* innerIter; }
                const it = gStar();
                const first = await it.next();
                const retRes = await it.return(Promise.resolve(99));
                out.push("ys:" + (first.value === innerP) + ":" + retRes.value + ":" + retRes.done);

                // 3. for-await-of on sync iterator yielding Promise looks up constructor once (PromiseResolve), not twice (no species lookup)
                let ctorLookups = 0;
                const pVal = Promise.resolve(7);
                Object.defineProperty(pVal, "constructor", {
                    get() { ctorLookups++; return Promise; }
                });
                let got = 0;
                for await (const v of [pVal]) { got = v; }
                out.push("fao:" + got + ":" + ctorLookups);

                return out.join("|");
            }
            return run();
        })();
        """

        let expectedAsyncGen = "ret:imp,t1,exp,t2|ys:true:99:true|fao:7:1"

        func checkAsyncGen(vm: JSVM, aot: Bool) throws {
            let p: JSValue
            var keepLib: CompiledAOTLibrary? = nil
            if aot {
                let (res, lib) = try vm.evaluateAOT(asyncGenJS, ubsan: true)
                p = res
                keepLib = lib
            } else {
                p = try vm.evaluate(asyncGenJS)
            }
            defer { withExtendedLifetime(keepLib) {} }
            let pPin = vm.pinRoot(p)
            defer { vm.unpinRoot(pPin) }
            try vm.drainMicrotasks()
            var settled: String? = nil
            let thenFn = try vm.getPropertyThrowing(vm.getRoot(pPin), atomId: vm.internAtom("then"))
            let thenPin = vm.pinRoot(thenFn)
            defer { vm.unpinRoot(thenPin) }
            let onFulfill = try vm.registerNativeFunction({ vm, _, args in
                settled = vm.readString(args[0])
                return .undefined
            }, name: "", length: 1)
            let onFPin = vm.pinRoot(onFulfill)
            defer { vm.unpinRoot(onFPin) }
            _ = try vm.call(vm.getRoot(thenPin), thisVal: vm.getRoot(pPin), args: [vm.getRoot(onFPin)])
            try vm.drainMicrotasks()
            #expect(settled == expectedAsyncGen)
        }

        // 1. Interpreter
        try checkAsyncGen(vm: JSVM(), aot: false)
        // 2. AOT + UBSan
        try checkAsyncGen(vm: JSVM(), aot: true)
        // 3. gcStress = true
        do {
            let vm = JSVM()
            vm.heap.gcStress = true
            try checkAsyncGen(vm: vm, aot: false)
        }

        // 4. ES modules: hoisted default fn, re-export ambiguity, import.meta null proto, Proxy options.with, DFS, TLA cycles, raw thrown value
        func checkModules(gcStress: Bool) throws {
            let vm = JSVM()
            vm.heap.gcStress = gcStress
            let loader = JSModuleLoader()
            loader.attachDynamicImport(to: vm)

            // Hoisted anonymous export default function + self-import
            loader.registerVirtualModule(specifier: "/mod/hoist.js", source: """
            import defFn from "./hoist.js";
            export const earlyName = defFn.name;
            export const earlyVal = defFn();
            export default function() { return 123; }
            """)

            // Re-exported import & namespace ambiguity propagation
            loader.registerVirtualModule(specifier: "/mod/leaf.js", source: "export const foo = 2;")
            loader.registerVirtualModule(specifier: "/mod/re1.js", source: """
            export { foo } from "./leaf.js";
            export * as ns from "./leaf.js";
            """)
            loader.registerVirtualModule(specifier: "/mod/re2.js", source: """
            import { foo } from "./leaf.js";
            import * as ns from "./leaf.js";
            export { foo, ns };
            """)
            loader.registerVirtualModule(specifier: "/mod/merged.js", source: """
            export * from "./re1.js";
            export * from "./re2.js";
            """)

            // Poisoned module throwing a primitive string
            loader.registerVirtualModule(specifier: "/mod/poison.js", source: "throw 'raw-boom';")

            // TLA non-blocking sibling + async cycle root ordering
            loader.registerVirtualModule(specifier: "/mod/tla_a.js", source: """
            globalThis.__sibCheck = false;
            await 0;
            globalThis.__sibCheck = true;
            """)
            loader.registerVirtualModule(specifier: "/mod/tla_b.js", source: "export const seen = globalThis.__sibCheck;")
            loader.registerVirtualModule(specifier: "/mod/cyc_root.js", source: """
            import "./cyc_leaf.js";
            globalThis.__cycLog.push("root-start");
            await 1;
            globalThis.__cycLog.push("root-end");
            """)
            loader.registerVirtualModule(specifier: "/mod/cyc_leaf.js", source: """
            import "./cyc_root.js";
            globalThis.__cycLog.push("leaf-start");
            await 1;
            globalThis.__cycLog.push("leaf-end");
            """)
            loader.registerVirtualModule(specifier: "/mod/cyc_imp.js", source: """
            import "./cyc_leaf.js";
            globalThis.__cycLog.push("imp");
            """)
            loader.registerVirtualModule(specifier: "/mod/cyc_setup.js", source: "globalThis.__cycLog = [];")

            // Errored async cycle (B -> C -> A -> B where B throws after await)
            loader.registerVirtualModule(specifier: "/mod/err_a.js", source: """
            import "./err_b.js";
            await Promise.resolve(0);
            """)
            loader.registerVirtualModule(specifier: "/mod/err_b.js", source: """
            import "./err_c.js";
            await Promise.resolve(0);
            throw new Error("cycle-fail");
            """)
            loader.registerVirtualModule(specifier: "/mod/err_c.js", source: """
            import "./err_a.js";
            await Promise.resolve(0);
            """)
            loader.registerVirtualModule(specifier: "/mod/err_main.js", source: """
            import "./err_b.js";
            """)

            // Entry module checking everything
            loader.registerVirtualModule(specifier: "/mod/entry.js", source: """
            import { earlyName, earlyVal } from "./hoist.js";
            import { foo, ns } from "./merged.js";
            import "./tla_a.js";
            import { seen } from "./tla_b.js";
            import "./cyc_setup.js";
            import "./cyc_root.js";
            import "./cyc_imp.js";

            const metaNullProto = Object.getPrototypeOf(import.meta) === null;
            let metaErrIsType = false;
            try { await import(import.meta); } catch (e) { metaErrIsType = e instanceof TypeError; }

            let proxyGetCalls = 0;
            const sym = Symbol("s");
            const opt = {
                with: new Proxy({}, {
                    ownKeys() { return [sym, "nonEnum"]; },
                    getOwnPropertyDescriptor(_, k) {
                        if (k === sym) return { configurable: true, enumerable: true };
                        return { configurable: true, enumerable: false };
                    },
                    get() { proxyGetCalls++; return "bad"; }
                })
            };
            const impLeaf = await import("./leaf.js", opt);

            let pErr1 = null, pErr2 = null;
            try { await import("./poison.js"); } catch (e) { pErr1 = e; }
            try { await import("./poison.js"); } catch (e) { pErr2 = e; }

            let cErrMain = null, cErrC = null;
            try { await import("./err_main.js"); } catch (e) { cErrMain = e; }
            try { await import("./err_c.js"); } catch (e) { cErrC = e; }

            export const summary = [
                earlyName + ":" + earlyVal,
                foo + ":" + (ns.foo === 2),
                "sib:" + seen,
                "cyc:" + globalThis.__cycLog.join(","),
                "meta:" + metaNullProto + ":" + metaErrIsType,
                "proxy:" + proxyGetCalls + ":" + impLeaf.foo,
                "poison:" + pErr1 + ":" + pErr2,
                "errcyc:" + (cErrMain !== null && cErrMain === cErrC && cErrMain.message === "cycle-fail"),
            ].join("|");
            """)

            let res = try vm.withBoundary {
                try loader.loadAndEvaluate(on: vm, at: "/mod/entry.js")
            }
            let resPin = vm.pinRoot(res)
            defer { vm.unpinRoot(resPin) }
            try vm.drainMicrotasks()
            var summary: String? = nil
            try vm.withBoundary {
                let thenFn = try vm.getPropertyThrowing(vm.getRoot(resPin), atomId: vm.internAtom("then"))
                let thenPin = vm.pinRoot(thenFn)
                defer { vm.unpinRoot(thenPin) }
                let onF = try vm.registerNativeFunction({ vm, _, args in
                    let s = try vm.getPropertyThrowing(args[0], atomId: vm.internAtom("summary"))
                    summary = vm.readString(s)
                    return .undefined
                }, name: "", length: 1)
                let onFPin = vm.pinRoot(onF)
                defer { vm.unpinRoot(onFPin) }
                _ = try vm.call(vm.getRoot(thenPin), thisVal: vm.getRoot(resPin), args: [vm.getRoot(onFPin)])
            }
            try vm.drainMicrotasks()
            #expect(summary == "default:123|2:true|sib:false|cyc:leaf-start,leaf-end,root-start,root-end,imp|meta:true:true|proxy:0:2|poison:raw-boom:raw-boom|errcyc:true")
            loader.clearCache(on: vm)
        }

        try checkModules(gcStress: false)
        try checkModules(gcStress: true)
    }
}
