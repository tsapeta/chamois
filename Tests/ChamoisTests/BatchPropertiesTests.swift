import CChamoisABI
import ChamoisAOT
import ChamoisCompile
import ChamoisCore
@_spi(ChamoisInternal) import ChamoisVM
import Foundation
import Testing

private final class FastBoxCounter {
    var count: Double
    init(_ count: Double) { self.count = count }
}

private final class BatchTestTracker {
    var lazyCount: Int = 0
    var replacedLazyCalled: Int = 0
    var accessorBacking: Double = 10
    var releasedCount: Int = 0
}

@Suite("Batched Property Installation")
struct BatchPropertiesTests {
    private func installBatchFixtures(in vm: JSVM) throws -> BatchTestTracker {
        let tracker = BatchTestTracker()

        // 1. Base prototype created via batched `createObject`
        let proto = try vm.createObject(properties: [
            .data("protoTag", value: try vm.allocString("from-proto")),
            .method("addTo", length: 1) { vm, thisVal, args in
                let mark = vm.pushTempRoot(thisVal)
                defer { vm.popTempRoots(to: mark) }
                let base = try vm.getPropertyThrowing(vm.tempRoot(at: mark), atomId: vm.internAtom("base")).asNumber ?? 0
                let delta = args.count > 0 ? (args[0].asNumber ?? 0) : 0
                return .number(base + delta)
            },
        ])
        let protoIdx = vm.pushTempRoot(proto)
        defer { vm.popTempRoots(to: protoIdx) }

        // 2. Module object inheriting `proto`, with mixed data, methods, accessors, lazy, and duplicate keys
        let strVal = try vm.allocString("hello-batch")
        let strIdx = vm.pushTempRoot(strVal)
        let roVal = try vm.allocString("immutable")
        let roIdx = vm.pushTempRoot(roVal)
        let mod = try vm.createObject(
            prototype: vm.tempRoot(at: protoIdx),
            properties: [
                .data("base", value: .number(100)),
                .data("greeting", value: vm.tempRoot(at: strIdx)),
                .data("ro", value: vm.tempRoot(at: roIdx), attrs: [.enumerable]),
                .data("hidden", value: .number(7), attrs: [.writable, .configurable]),
                // Duplicate key: later data overrides earlier lazy without triggering lazy
                .lazy("dupKey"),
                .data("dupKey", value: .number(555)),
                // Duplicate method: later wins
                .method("mul", length: 1) { _, _, _ in .number(-1) },
                .method("mul", length: 2) { _, _, args in
                    let a = args.count > 0 ? (args[0].asNumber ?? 0) : 0
                    let b = args.count > 1 ? (args[1].asNumber ?? 0) : 0
                    return .number(a * b)
                },
                .accessor(
                    "counter",
                    get: { _, _, _ in .number(tracker.accessorBacking) },
                    set: { _, _, args in
                        tracker.accessorBacking = args.count > 0 ? (args[0].asNumber ?? 0) : 0
                        return .undefined
                    }
                ),
                .accessor(
                    "roAcc",
                    get: { _, _, _ in .number(tracker.accessorBacking * 2) }
                ),
                .lazy("lazyVal"),
                .lazy("lazyHidden", attrs: [.writable, .configurable]),
                .lazy("untouchedLazy"),
            ],
            onLazyRelease: { tracker.releasedCount += 1 },
            lazyResolver: { vm, _, atomId in
                tracker.lazyCount += 1
                let name = vm.atomName(atomId)
                if name == "lazyVal" {
                    return try vm.allocString("resolved-lazy")
                }
                if name == "lazyHidden" {
                    return .number(99)
                }
                return .number(-999)
            }
        )
        try vm.setGlobal("BatchMod", mod)

        // 3. Null-prototype batched object
        let nullObj = try vm.createObject(
            prototype: .null,
            properties: [
                .data("k", value: .number(12)),
            ]
        )
        try vm.setGlobal("NullBatch", nullObj)

        // 4. Large batched object (>64 eager properties, single pre-allocated overflow)
        var bigProps: [BatchPropertyDescriptor] = []
        bigProps.reserveCapacity(76)
        for i in 0..<75 {
            bigProps.append(.data("p\(i)", value: .number(Double(i * 3))))
        }
        bigProps.append(.lazy("bigLazy"))
        let bigObj = try vm.createObject(
            properties: bigProps,
            lazyResolver: { _, _, _ in .number(777) }
        )
        try vm.setGlobal("BigBatch", bigObj)

        // 5. Existing object with a pending lazy property that gets overwritten by `defineProperties`
        let existing = try vm.allocObjectCell(inlineCap: 4)
        let existingIdx = vm.pushTempRoot(.object(existing))
        try vm.defineLazyProperties(
            on: vm.tempRoot(at: existingIdx),
            descriptors: [.init(name: "willBeOverwritten"), .init(name: "staysLazy")]
        ) { _, _, atomId in
            let name = vm.atomName(atomId)
            if name == "willBeOverwritten" {
                tracker.replacedLazyCalled += 1
            }
            return .number(321)
        }
        try vm.defineProperties(
            on: vm.tempRoot(at: existingIdx),
            properties: [
                .data("willBeOverwritten", value: .number(123)),
                .method("ping", length: 0) { vm, _, _ in try vm.allocString("pong") },
            ]
        )
        try vm.setGlobal("ExistingBatch", vm.tempRoot(at: existingIdx))

        // 6. Native class decorated with `defineProperties` on its prototype
        let widgetCls = try vm.createClass(name: "Widget", length: 1) { vm, thisVal, args in
            let mark = vm.pushTempRoot(thisVal)
            let v = args.count > 0 ? args[0] : .number(0)
            let vIdx = vm.pushTempRoot(v)
            defer { vm.popTempRoots(to: mark) }
            try vm.setProperty(vm.tempRoot(at: mark), atomId: vm.internAtom("v"), value: vm.tempRoot(at: vIdx))
            return .undefined
        }
        let widgetIdx = vm.pushTempRoot(widgetCls)
        let widgetProto = try vm.getPropertyThrowing(widgetCls, atomId: vm.internAtom("prototype"))
        let widgetProtoIdx = vm.pushTempRoot(widgetProto)
        try vm.defineProperties(
            on: vm.tempRoot(at: widgetProtoIdx),
            properties: [
                .method("doubleV", length: 0) { vm, thisVal, _ in
                    let mark = vm.pushTempRoot(thisVal)
                    defer { vm.popTempRoots(to: mark) }
                    let v = try vm.getPropertyThrowing(vm.tempRoot(at: mark), atomId: vm.internAtom("v")).asNumber ?? 0
                    return .number(v * 2)
                },
                .accessor("tripleV", get: { vm, thisVal, _ in
                    let mark = vm.pushTempRoot(thisVal)
                    defer { vm.popTempRoots(to: mark) }
                    let v = try vm.getPropertyThrowing(vm.tempRoot(at: mark), atomId: vm.internAtom("v")).asNumber ?? 0
                    return .number(v * 3)
                }),
                .lazy("widgetKind"),
            ],
            lazyResolver: { vm, _, _ in try vm.allocString("batched-widget") }
        )
        try vm.setGlobal("Widget", vm.tempRoot(at: widgetIdx))

        return tracker
    }

    @Test("Batched createObject and defineProperties across interpreter, AOT/UBSan, GC stress, and JIT")
    func batchCreateAndDefineFullParity() throws {
        let script = #"""
            const out = [];

            // 1. Prototype inheritance, data, attributes, duplicate override
            const roDesc = Object.getOwnPropertyDescriptor(BatchMod, "ro");
            const hidDesc = Object.getOwnPropertyDescriptor(BatchMod, "hidden");
            const mulDesc = Object.getOwnPropertyDescriptor(BatchMod, "mul");
            out.push([
                BatchMod.protoTag,
                BatchMod.addTo(23),
                BatchMod.greeting,
                BatchMod.ro,
                roDesc.writable,
                roDesc.enumerable,
                roDesc.configurable,
                BatchMod.hidden,
                hidDesc.enumerable,
                BatchMod.dupKey,
                BatchMod.mul.name,
                BatchMod.mul.length,
                BatchMod.mul(6, 7),
                mulDesc.writable,
            ].join(","));

            // 2. Accessors (read/write and read-only)
            const c0 = BatchMod.counter;
            BatchMod.counter = 25;
            const c1 = BatchMod.counter;
            const roA = BatchMod.roAcc;
            const accDesc = Object.getOwnPropertyDescriptor(BatchMod, "counter");
            out.push([c0, c1, roA, typeof accDesc.get, typeof accDesc.set, accDesc.enumerable, accDesc.configurable].join(","));

            // 3. Object.keys sees enumerable pending lazy keys without materializing them
            const keys = Object.keys(BatchMod);
            out.push([
                keys.includes("lazyVal"),
                keys.includes("untouchedLazy"),
                keys.includes("lazyHidden"),
                keys.includes("hidden"),
            ].join(","));

            // 4. Materialize selected lazy keys
            out.push([BatchMod.lazyVal, BatchMod.lazyHidden].join(","));

            // 5. Null prototype
            out.push([NullBatch.k, Object.getPrototypeOf(NullBatch) === null].join(","));

            // 6. Large overflow batch (>64 properties)
            let bigSum = 0;
            for (let i = 0; i < 75; i++) {
                bigSum += BigBatch["p" + i];
            }
            out.push([bigSum, BigBatch.p0, BigBatch.p74, BigBatch.bigLazy].join(","));

            // 7. Existing object with overwritten lazy key + preserved lazy key + method
            out.push([ExistingBatch.willBeOverwritten, ExistingBatch.staysLazy, ExistingBatch.ping()].join(","));

            // 8. Native class prototype decorated in a single batch + hot PIC loop
            const w = new Widget(7);
            let wSum = 0;
            for (let i = 0; i < 150; i++) {
                wSum += w.doubleV() + w.tripleV;
            }
            out.push([w.doubleV(), w.tripleV, w.widgetKind, wSum].join(","));

            out.join("|");
            """#

        let expected = [
            "from-proto,123,hello-batch,immutable,false,true,false,7,false,555,mul,2,42,true",
            "10,25,50,function,function,true,true",
            "true,true,false,false",
            "resolved-lazy,99",
            "12,true",
            "8325,0,222,777",
            "123,321,pong",
            "14,21,batched-widget,5250",
        ].joined(separator: "|")

        let bytecode = try JSCompiler.compile(script, moduleName: "batch_props.js")

        // 1. Interpreter
        let interpVm = JSVM()
        let interpTracker = try installBatchFixtures(in: interpVm)
        let interpLoaded = try interpVm.loadModule(bytecode, sourceURL: "batch_props.js")
        let interpOut = interpVm.readString(try interpVm.run(interpLoaded))
        #expect(interpOut == expected)
        #expect(interpTracker.lazyCount == 2)
        #expect(interpTracker.replacedLazyCalled == 0)

        // 2. Full C11 AOT with UBSan
        let aotLib = try ClangAOTDriver.compileAndLoad(bytecode, ubsan: true)
        defer { withExtendedLifetime(aotLib) {} }
        let aotVm = JSVM()
        let aotTracker = try installBatchFixtures(in: aotVm)
        let aotLoaded = try aotVm.loadModule(bytecode, sourceURL: "batch_props.js")
        try aotVm.registerAOTModule(aotLib.modulePointer, for: aotLoaded)
        let aotOut = aotVm.readString(try aotVm.run(aotLoaded))
        #expect(aotOut == expected)
        #expect(aotTracker.lazyCount == 2)
        #expect(aotTracker.replacedLazyCalled == 0)

        // 3. GC stress with small nursery
        let stressVm = JSVM(nurseryBytes: 32_768, oldSemiSpaceBytes: 1_048_576)
        stressVm.heap.gcStress = true
        let stressTracker = try installBatchFixtures(in: stressVm)
        let stressLoaded = try stressVm.loadModule(bytecode, sourceURL: "batch_props.js")
        let stressOut = stressVm.readString(try stressVm.run(stressLoaded))
        #expect(stressOut == expected)
        #expect(stressTracker.lazyCount == 2)
        #expect(stressTracker.replacedLazyCalled == 0)
        #expect(stressVm.heap.minorGCs > 20)

        // 4. Runtime ARM64 JIT (when supported)
        if chamois_jit_is_supported() != 0 {
            let jitVm = JSVM()
            jitVm.jitEnabled = true
            jitVm.jitThreshold = 2
            let jitTracker = try installBatchFixtures(in: jitVm)
            let jitLoaded = try jitVm.loadModule(bytecode, sourceURL: "batch_props.js")
            let jitOut = jitVm.readString(try jitVm.run(jitLoaded))
            #expect(jitOut == expected)
            #expect(jitTracker.lazyCount == 2)
            #expect(jitTracker.replacedLazyCalled == 0)
        }
    }

    @Test("PIC invalidation, fastAccessor, closure prototype, validation errors, and checkpoint/fork")
    func batchEdgeCasesAndCheckpoint() throws {
        let vm = JSVM()

        // 1. PIC invalidation when decorating an active prototype holder + replacing an accessor in-place
        _ = try vm.evaluate(#"""
            const proto = { x: 1 };
            const child = Object.create(proto);
            function readX(o) { return o.x; }
            let warm = 0;
            for (let i = 0; i < 60; i++) warm += readX(child);
            globalThis.proto = proto;
            globalThis.child = child;
            globalThis.readX = readX;
            globalThis.warm = warm;
            """#)
        #expect(vm.getGlobal("warm").asNumber == 60)

        // Replace `proto.x` with an accessor in a batch, then replace that accessor in-place again
        try vm.defineProperties(
            on: vm.getGlobal("proto"),
            properties: [
                .accessor("x", get: { _, _, _ in .number(10) }),
            ]
        )
        let afterFirst: Double = try vm.evaluate("let s = 0; for (let i = 0; i < 40; i++) s += readX(child); s;", as: Double.self)
        #expect(afterFirst == 400)

        try vm.defineProperties(
            on: vm.getGlobal("proto"),
            properties: [
                .accessor("x", get: { _, _, _ in .number(25) }),
            ]
        )
        let afterSecond: Double = try vm.evaluate("let s2 = 0; for (let i = 0; i < 40; i++) s2 += readX(child); s2;", as: Double.self)
        #expect(afterSecond == 1000)

        // 2. Direct C-ABI fastAccessor installed via batch on a CH_CELL_HOST_OBJECT prototype
        let fastProto = try vm.createObject(properties: [
            .fastAccessor(
                "count",
                get: { rawObj in
                    let box = Unmanaged<FastBoxCounter>.fromOpaque(rawObj!).takeUnretainedValue()
                    return JSValue.number(box.count).raw
                },
                set: { rawObj, rawVal in
                    let box = Unmanaged<FastBoxCounter>.fromOpaque(rawObj!).takeUnretainedValue()
                    box.count = JSValue(raw: rawVal).asNumber ?? 0
                }
            ),
        ])
        let fastProtoIdx = vm.pushTempRoot(fastProto)
        let hostBox = FastBoxCounter(4)
        let hostShape = vm.shapes.transitionAdd(from: 0, atomId: vm.internAtom("__fastBoxTag"), inlineCap: 0, unique: true).nextShape
        let hostObj = try vm.allocHostObject(hostBox, shapeId: hostShape, proto: vm.tempRoot(at: fastProtoIdx).asPtr!)
        vm.popTempRoots(to: fastProtoIdx)
        try vm.setGlobal("fastBox", hostObj)
        let fastSum: Double = try vm.evaluate(#"""
            let total = 0;
            for (let i = 0; i < 100; i++) {
                fastBox.count = fastBox.count + 1;
                total += fastBox.count;
            }
            total;
            """#, as: Double.self)
        #expect(hostBox.count == 104)
        #expect(fastSum == 5450)

        // 3. Closure as prototype works cleanly even under gcStress
        vm.heap.gcStress = true
        let fnProto = try vm.evaluate("function fnProto() {} fnProto.tag = 'fn-proto'; fnProto;")
        let fnChild = try vm.createObject(prototype: fnProto, properties: [.data("own", value: .number(9))])
        try vm.setGlobal("fnChild", fnChild)
        let fnCheck: String = try vm.evaluate("fnChild.tag + ':' + fnChild.own + ':' + (typeof Object.getPrototypeOf(fnChild))", as: String.self)
        #expect(fnCheck == "fn-proto:9:function")
        vm.heap.gcStress = false

        // 4. Error handling: frozen object, missing lazyResolver, invalid prototype
        let frozen = try vm.evaluate("Object.freeze({ a: 1 })")
        var releaseFired = 0
        #expect(throws: Error.self) {
            try vm.defineProperties(
                on: frozen,
                properties: [.data("b", value: .number(2))],
                onLazyRelease: { releaseFired += 1 }
            )
        }
        #expect(releaseFired == 1)

        #expect(throws: Error.self) {
            _ = try vm.createObject(
                properties: [.lazy("x")],
                onLazyRelease: { releaseFired += 1 }
            )
        }
        #expect(releaseFired == 2)

        #expect(throws: Error.self) {
            _ = try vm.createObject(prototype: .number(42), properties: [])
        }

        // 5. VMCheckpoint rollback and fork preserve batched objects and pending lazy entries
        var cpLazyCalls = 0
        let cpObj = try vm.createObject(
            properties: [
                .data("v", value: .number(1)),
                .lazy("deferred"),
            ],
            lazyResolver: { _, _, _ in
                cpLazyCalls += 1
                return .number(88)
            }
        )
        try vm.setGlobal("cpObj", cpObj)
        let cp = try vm.checkpoint()
        let firstRead: Double = try vm.evaluate("cpObj.v = 9; cpObj.v + cpObj.deferred", as: Double.self)
        #expect(firstRead == 97)
        #expect(cpLazyCalls == 1)

        try vm.rollback(to: cp)
        let afterRollback: Double = try vm.evaluate("cpObj.v + cpObj.deferred", as: Double.self)
        #expect(afterRollback == 89)
        #expect(cpLazyCalls == 2)

        try vm.rollback(to: cp)
        let forked = try vm.fork()
        let forkedRead: Double = try forked.evaluate("cpObj.v + cpObj.deferred", as: Double.self)
        #expect(forkedRead == 89)
    }
}
