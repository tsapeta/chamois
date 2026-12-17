import CChamoisABI
import ChamoisAOT
import ChamoisCompile
import ChamoisCore
@_spi(ChamoisInternal) import ChamoisVM
import Foundation
import Testing

@Suite("Native Class Constructors")
struct NativeClassTests {
    private func installTestClasses(in vm: JSVM) throws {
        // 1. Base native class `Point(x, y)`
        let pointCls = try vm.createNativeClass(name: "Point", length: 2) { vm, thisVal, args in
            let x = args.count > 0 ? args[0] : .number(0)
            let y = args.count > 1 ? args[1] : .number(0)
            let mark = vm.pushTempRoot(thisVal)
            let xIdx = vm.pushTempRoot(x)
            let yIdx = vm.pushTempRoot(y)
            defer { vm.popTempRoots(to: mark) }
            try vm.setProperty(vm.tempRoot(at: mark), atomId: vm.internAtom("x"), value: vm.tempRoot(at: xIdx))
            try vm.setProperty(vm.tempRoot(at: mark), atomId: vm.internAtom("y"), value: vm.tempRoot(at: yIdx))
            return .undefined
        }
        let pointIdx = vm.pushTempRoot(pointCls)
        let pointProto = try vm.getPropertyThrowing(pointCls, atomId: vm.internAtom("prototype"))
        let pointProtoIdx = vm.pushTempRoot(pointProto)
        let sumFn = try vm.registerNativeFunction({ vm, thisVal, _ in
            let mark = vm.pushTempRoot(thisVal)
            defer { vm.popTempRoots(to: mark) }
            let x = try vm.getPropertyThrowing(vm.tempRoot(at: mark), atomId: vm.internAtom("x")).asNumber ?? 0
            let y = try vm.getPropertyThrowing(vm.tempRoot(at: mark), atomId: vm.internAtom("y")).asNumber ?? 0
            return .number(x + y)
        }, name: "sum", length: 0)
        try vm.setProperty(vm.tempRoot(at: pointProtoIdx), atomId: vm.internAtom("sum"), value: sumFn)
        try vm.setProperty(vm.tempRoot(at: pointIdx), atomId: vm.internAtom("kind"), value: try vm.allocString("PointBase"))
        try vm.setGlobal("Point", vm.tempRoot(at: pointIdx))

        // Lazy property on Point.prototype
        try vm.defineLazyProperties(on: vm.tempRoot(at: pointProtoIdx), descriptors: [.init(name: "lazyTag")]) { vm, _, _ in
            try vm.allocString("proto-lazy")
        }

        // 2. Native subclass `Point3D extends Point`
        let point3DCls = try vm.createNativeClass(
            name: "Point3D",
            length: 3,
            superClass: vm.tempRoot(at: pointIdx)
        ) { vm, thisVal, args in
            let x = args.count > 0 ? args[0] : .number(0)
            let y = args.count > 1 ? args[1] : .number(0)
            let z = args.count > 2 ? args[2] : .number(0)
            let mark = vm.pushTempRoot(thisVal)
            let xIdx = vm.pushTempRoot(x)
            let yIdx = vm.pushTempRoot(y)
            let zIdx = vm.pushTempRoot(z)
            defer { vm.popTempRoots(to: mark) }
            try vm.setProperty(vm.tempRoot(at: mark), atomId: vm.internAtom("x"), value: vm.tempRoot(at: xIdx))
            try vm.setProperty(vm.tempRoot(at: mark), atomId: vm.internAtom("y"), value: vm.tempRoot(at: yIdx))
            try vm.setProperty(vm.tempRoot(at: mark), atomId: vm.internAtom("z"), value: vm.tempRoot(at: zIdx))
            return .undefined
        }
        try vm.setGlobal("Point3D", point3DCls)

        // 3. Replacement-returning constructor
        let replacedCls = try vm.createNativeClass(name: "Replaced", length: 1) { vm, _, args in
            let tag = args.count > 0 ? args[0] : .number(0)
            let mark = vm.pushTempRoot(tag)
            defer { vm.popTempRoots(to: mark) }
            let obj = try vm.allocObjectCell(inlineCap: 4)
            let objIdx = vm.pushTempRoot(.object(obj))
            try vm.setProperty(vm.tempRoot(at: objIdx), atomId: vm.internAtom("replaced"), value: vm.tempRoot(at: mark))
            return vm.tempRoot(at: objIdx)
        }
        try vm.setGlobal("Replaced", replacedCls)

        // 4. Null-prototype native class (`class extends null`)
        let nullProtoCls = try vm.createNativeClass(name: "NullProto", nullPrototype: true) { vm, thisVal, _ in
            let mark = vm.pushTempRoot(thisVal)
            defer { vm.popTempRoots(to: mark) }
            try vm.setProperty(vm.tempRoot(at: mark), atomId: vm.internAtom("ok"), value: .bool(true))
            return .undefined
        }
        try vm.setGlobal("NullProto", nullProtoCls)

        // 5. Callable-without-new native class
        let dualCls = try vm.createNativeClass(name: "Dual", allowCallWithoutNew: true) { vm, thisVal, args in
            let v = args.count > 0 ? args[0] : .number(0)
            if thisVal.isObject && thisVal != .object(vm.globalObject) {
                let mark = vm.pushTempRoot(thisVal)
                let vIdx = vm.pushTempRoot(v)
                defer { vm.popTempRoots(to: mark) }
                try vm.setProperty(vm.tempRoot(at: mark), atomId: vm.internAtom("v"), value: vm.tempRoot(at: vIdx))
                return .undefined
            }
            return .number((v.asNumber ?? 0) + 1)
        }
        try vm.setGlobal("Dual", dualCls)

        vm.popTempRoots(to: pointIdx)
    }

    @Test("createNativeClass semantics, inheritance, JS extends, Reflect.construct, and AOT/GC-stress/JIT parity")
    func nativeClassFullSemanticsAndParity() throws {
        let script = #"""
            const out = [];

            // 1. Metadata & descriptors
            const pDesc = Object.getOwnPropertyDescriptor(Point, "prototype");
            const cDesc = Object.getOwnPropertyDescriptor(Point.prototype, "constructor");
            out.push([
                Point.name,
                Point.length,
                pDesc.writable,
                pDesc.enumerable,
                pDesc.configurable,
                cDesc.value === Point,
                cDesc.writable,
                cDesc.enumerable,
                cDesc.configurable,
            ].join(","));

            // 2. Direct construction + prototype methods + lazy proto property
            const p = new Point(10, 20);
            out.push([p.x, p.y, p.sum(), p instanceof Point, p.lazyTag].join(","));

            // 3. Calling without `new` throws TypeError by default; Dual allows it
            let threw = false;
            try { Point(1, 2); } catch (e) { threw = e instanceof TypeError; }
            out.push([threw, Dual(41), new Dual(7).v].join(","));

            // 4. Native -> Native inheritance + static inheritance
            const p3 = new Point3D(1, 2, 3);
            out.push([
                p3.x + p3.y + p3.z,
                p3.sum(),
                p3 instanceof Point3D,
                p3 instanceof Point,
                Object.getPrototypeOf(Point3D) === Point,
                Point3D.kind,
            ].join(","));

            // 5. JS `class extends` NativeClass (3-level chain + super + new.target + static inheritance)
            class LabeledPoint3D extends Point3D {
                constructor(x, y, z, label) {
                    super(x, y, z);
                    this.label = label;
                }
                describe() {
                    return this.label + ":" + (this.sum() + this.z);
                }
            }
            const lp = new LabeledPoint3D(3, 4, 5, "L");
            out.push([
                lp.describe(),
                lp instanceof LabeledPoint3D,
                lp instanceof Point3D,
                lp instanceof Point,
                Object.getPrototypeOf(lp) === LabeledPoint3D.prototype,
                LabeledPoint3D.kind,
                lp.lazyTag,
            ].join(","));

            // 6. Replacement object returned from constructor (including via Reflect.construct)
            const r1 = new Replaced(99);
            function AltTarget() {}
            const r2 = Reflect.construct(Replaced, [88], AltTarget);
            out.push([r1.replaced, r1 instanceof Replaced, r2.replaced, r2 instanceof AltTarget].join(","));

            // 7. Null-prototype class
            const np = new NullProto();
            out.push([np.ok, Object.getPrototypeOf(NullProto.prototype) === null, np instanceof NullProto].join(","));

            // 8. Reflect.construct + Function.prototype.bind
            function CustomTarget() {}
            const rc = Reflect.construct(Point, [5, 6], CustomTarget);
            const BoundPoint = Point.bind(null, 100);
            const bp = new BoundPoint(23);
            out.push([
                rc.x + rc.y,
                Object.getPrototypeOf(rc) === CustomTarget.prototype,
                bp.sum(),
                bp instanceof Point,
                bp instanceof BoundPoint,
            ].join(","));

            // 9. Hot loop verifying PIC stability across native class instances
            let acc = 0;
            for (let i = 0; i < 200; i++) {
                const pt = new Point(i, 1);
                acc += pt.x + pt.y;
            }
            out.push(String(acc));

            out.join("|");
            """#

        let expected = [
            "Point,2,false,false,false,true,true,false,true",
            "10,20,30,true,proto-lazy",
            "true,42,7",
            "6,3,true,true,true,PointBase",
            "L:12,true,true,true,true,PointBase,proto-lazy",
            "99,false,88,false",
            "true,true,true",
            "11,true,123,true,true",
            "20100",
        ].joined(separator: "|")

        let bytecode = try JSCompiler.compile(script, moduleName: "native_class.js")

        // Interpreter (also verifies works with allowsDynamicCode = false)
        let interpCfg = JSVMConfiguration(allowsDynamicCode: false)
        let interpVm = JSVM(configuration: interpCfg)
        try installTestClasses(in: interpVm)
        let interpLoaded = try interpVm.loadModule(bytecode, sourceURL: "native_class.js")
        let interpOut = interpVm.readString(try interpVm.run(interpLoaded))
        #expect(interpOut == expected)

        // Full C11 AOT with UBSan
        let aotLib = try ClangAOTDriver.compileAndLoad(bytecode, ubsan: true)
        defer { withExtendedLifetime(aotLib) {} }
        let aotVm = JSVM()
        try installTestClasses(in: aotVm)
        let aotLoaded = try aotVm.loadModule(bytecode, sourceURL: "native_class.js")
        try aotVm.registerAOTModule(aotLib.modulePointer, for: aotLoaded)
        let aotOut = aotVm.readString(try aotVm.run(aotLoaded))
        #expect(aotOut == expected)

        // GC stress with small nursery
        let stressVm = JSVM(nurseryBytes: 32_768, oldSemiSpaceBytes: 1_048_576)
        stressVm.heap.gcStress = true
        try installTestClasses(in: stressVm)
        let stressLoaded = try stressVm.loadModule(bytecode, sourceURL: "native_class.js")
        let stressOut = stressVm.readString(try stressVm.run(stressLoaded))
        #expect(stressOut == expected)
        #expect(stressVm.heap.minorGCs > 20)

        // Runtime ARM64 JIT (when supported)
        if chamois_jit_is_supported() != 0 {
            let jitVm = JSVM()
            jitVm.jitEnabled = true
            jitVm.jitThreshold = 2
            try installTestClasses(in: jitVm)
            let jitLoaded = try jitVm.loadModule(bytecode, sourceURL: "native_class.js")
            let jitOut = jitVm.readString(try jitVm.run(jitLoaded))
            #expect(jitOut == expected)
        }
    }

    @Test("Native class inheriting JS class, error validation, and VMCheckpoint rollback/fork")
    func nativeClassExtendsJSAndCheckpoint() throws {
        let vm = JSVM()
        _ = try vm.evaluate(#"""
            class JSBase {
                static origin = "js-base";
                greet() { return "hello " + this.tag; }
            }
            const arrow = () => {};
            globalThis.JSBase = JSBase;
            globalThis.arrow = arrow;
            """#)

        let jsBase = vm.getGlobal("JSBase")
        let nativeSub = try vm.createNativeClass(name: "NativeSub", superClass: jsBase) { vm, thisVal, args in
            let tag = args.count > 0 ? args[0] : .undefined
            let mark = vm.pushTempRoot(thisVal)
            let tagIdx = vm.pushTempRoot(tag)
            defer { vm.popTempRoots(to: mark) }
            try vm.setProperty(vm.tempRoot(at: mark), atomId: vm.internAtom("tag"), value: vm.tempRoot(at: tagIdx))
            return .undefined
        }
        try vm.setGlobal("NativeSub", nativeSub)

        let res: String = try vm.evaluate(#"""
            const inst = new NativeSub("chamois");
            [inst.greet(), inst instanceof NativeSub, inst instanceof JSBase, NativeSub.origin].join("|");
            """#, as: String.self)
        #expect(res == "hello chamois|true|true|js-base")

        // Non-constructor superclass throws TypeError
        let arrow = vm.getGlobal("arrow")
        #expect(throws: Error.self) {
            _ = try vm.createNativeClass(name: "Bad", superClass: arrow) { _, _, _ in .undefined }
        }

        // VMCheckpoint rollback and fork preserve native classes and prototypes
        let cp = try vm.checkpoint()
        _ = try vm.evaluate("NativeSub.origin = 'mutated';")
        try vm.rollback(to: cp)
        let afterRollback: String = try vm.evaluate("new NativeSub('rb').greet() + '|' + NativeSub.origin", as: String.self)
        #expect(afterRollback == "hello rb|js-base")

        let forked = try vm.fork()
        let forkedRes: String = try forked.evaluate("new NativeSub('fk').greet() + '|' + NativeSub.origin", as: String.self)
        #expect(forkedRes == "hello fk|js-base")
    }
}
