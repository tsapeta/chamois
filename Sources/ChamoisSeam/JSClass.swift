import CChamoisABI
import ChamoisCore
@_spi(ChamoisInternal) import ChamoisVM
import Foundation

/// Opt-in zero-boilerplate conformance allowing any Swift class to be used directly
/// as a parameter, return value, or property type in `JSConvertible` APIs while
/// preserving 1:1 reference identity (`===`) across Swift and JS.
public protocol JSObjectBridgeable: AnyObject, JSConvertible {}

public extension JSObjectBridgeable {
    func toJSValue(in vm: JSVM) throws -> JSValue {
        try vm.bridgeObject(self)
    }

    static func fromJSValue(_ val: JSValue, in vm: JSVM) throws -> Self {
        guard let inst = vm.unwrapHostObject(val, as: Self.self) else {
            throw SeamError.typeMismatch(expected: String(describing: Self.self), got: vm.toDisplayString(val))
        }
        return inst
    }
}

/// Builder mapping a Swift class directly onto a JS constructor + prototype chain
/// (methods, KeyPath-backed live getters/setters, and `inherits:` superclass wiring).
public final class JSClassBuilder<T: AnyObject> {
    public let vm: JSVM
    private let protoRoot: HostRoot
    public var protoPtr: HeapPtr32 { vm.getRoot(protoRoot).asPtr ?? .null }
    public let shapeId: UInt32
    var constructorFn: NativeFunction?

    init(vm: JSVM, protoPtr: HeapPtr32, shapeId: UInt32) {
        self.vm = vm
        self.protoRoot = vm.pinRoot(.object(protoPtr))
        self.shapeId = shapeId
    }

    deinit {
        vm.unpinRoot(protoRoot)
    }

    // MARK: - Constructors

    public func constructor(_ body: @escaping () throws -> T) {
        let shape = shapeId
        self.constructorFn = { vm, _, _ in
            let inst = try body()
            let proto = vm.swiftClassMetadata(for: T.self)?.protoPtr ?? vm.objectProto
            return try vm.allocHostObject(inst, shapeId: shape, proto: proto)
        }
    }

    public func constructor<A: JSConvertible>(_ body: @escaping (A) throws -> T) {
        let shape = shapeId
        self.constructorFn = { vm, _, args in
            let a = try A.fromJSValue(args.count > 0 ? args[0] : .undefined, in: vm)
            let inst = try body(a)
            let proto = vm.swiftClassMetadata(for: T.self)?.protoPtr ?? vm.objectProto
            return try vm.allocHostObject(inst, shapeId: shape, proto: proto)
        }
    }

    public func constructor<A: JSConvertible, B: JSConvertible>(_ body: @escaping (A, B) throws -> T) {
        let shape = shapeId
        self.constructorFn = { vm, _, args in
            let a = try A.fromJSValue(args.count > 0 ? args[0] : .undefined, in: vm)
            let b = try B.fromJSValue(args.count > 1 ? args[1] : .undefined, in: vm)
            let inst = try body(a, b)
            let proto = vm.swiftClassMetadata(for: T.self)?.protoPtr ?? vm.objectProto
            return try vm.allocHostObject(inst, shapeId: shape, proto: proto)
        }
    }

    public func constructor<A: JSConvertible, B: JSConvertible, C: JSConvertible>(_ body: @escaping (A, B, C) throws -> T) {
        let shape = shapeId
        self.constructorFn = { vm, _, args in
            let a = try A.fromJSValue(args.count > 0 ? args[0] : .undefined, in: vm)
            let b = try B.fromJSValue(args.count > 1 ? args[1] : .undefined, in: vm)
            let c = try C.fromJSValue(args.count > 2 ? args[2] : .undefined, in: vm)
            let inst = try body(a, b, c)
            let proto = vm.swiftClassMetadata(for: T.self)?.protoPtr ?? vm.objectProto
            return try vm.allocHostObject(inst, shapeId: shape, proto: proto)
        }
    }

    // MARK: - Live Properties (Prototype Accessors with CH_PIC_PROTO_ACCESSOR Fast Path)

    /// Expose a direct C-ABI fast property (zero SlowPaths, zero register spill, zero KeyPath dispatch).
    /// This is the exact pattern a `@JSClass` Swift macro emits for primitive Swift stored properties.
    public func fastProperty(
        _ name: String,
        get: @escaping ChFastGetterFn,
        set: ChFastSetterFn? = nil
    ) throws {
        func pointer(_ vm: JSVM, _ thisVal: JSValue) throws -> UnsafeMutableRawPointer {
            guard let inst = vm.unwrapHostObject(thisVal, as: T.self) else {
                throw SeamError.typeMismatch(expected: String(describing: T.self), got: vm.toDisplayString(thisVal))
            }
            return Unmanaged.passUnretained(inst).toOpaque()
        }
        try vm.defineFastAccessor(
            on: protoPtr,
            name: name,
            getter: { vm, thisVal, _ in JSValue(raw: get(try pointer(vm, thisVal))) },
            setter: set.map { set in
                { vm, thisVal, args in
                    set(try pointer(vm, thisVal), (args.first ?? .undefined).raw)
                    return .undefined
                }
            },
            fastGetter: get,
            fastSetter: set,
            accepts: { $0 is T }
        )
    }

    /// Expose a read-write Swift `var` property via KeyPath (live on both Swift and JS).
    public func property<V: JSConvertible>(_ name: String, keyPath: ReferenceWritableKeyPath<T, V>) throws {
        try vm.defineAccessor(
            on: protoPtr,
            name: name,
            getter: { vm, thisVal, _ in
                guard let inst = vm.unwrapHostObject(thisVal, as: T.self) else {
                    throw SeamError.typeMismatch(expected: String(describing: T.self), got: vm.toDisplayString(thisVal))
                }
                return try inst[keyPath: keyPath].toJSValue(in: vm)
            },
            setter: { vm, thisVal, args in
                guard let inst = vm.unwrapHostObject(thisVal, as: T.self) else {
                    throw SeamError.typeMismatch(expected: String(describing: T.self), got: vm.toDisplayString(thisVal))
                }
                let val = try V.fromJSValue(args.count > 0 ? args[0] : .undefined, in: vm)
                inst[keyPath: keyPath] = val
                return .undefined
            }
        )
    }

    /// Expose a read-only Swift `let` or computed property via KeyPath.
    public func property<V: JSConvertible>(_ name: String, readOnly keyPath: KeyPath<T, V>) throws {
        try vm.defineAccessor(
            on: protoPtr,
            name: name,
            getter: { vm, thisVal, _ in
                guard let inst = vm.unwrapHostObject(thisVal, as: T.self) else {
                    throw SeamError.typeMismatch(expected: String(describing: T.self), got: vm.toDisplayString(thisVal))
                }
                return try inst[keyPath: keyPath].toJSValue(in: vm)
            },
            setter: nil
        )
    }

    /// Expose a property backed by custom getter/setter closures.
    public func property<V: JSConvertible>(
        _ name: String,
        get: @escaping (T) throws -> V,
        set: ((T, V) throws -> Void)? = nil
    ) throws {
        let setterFn: NativeFunction? = set.map { setter in
            { vm, thisVal, args in
                guard let inst = vm.unwrapHostObject(thisVal, as: T.self) else {
                    throw SeamError.typeMismatch(expected: String(describing: T.self), got: vm.toDisplayString(thisVal))
                }
                let val = try V.fromJSValue(args.count > 0 ? args[0] : .undefined, in: vm)
                try setter(inst, val)
                return .undefined
            }
        }
        try vm.defineAccessor(
            on: protoPtr,
            name: name,
            getter: { vm, thisVal, _ in
                guard let inst = vm.unwrapHostObject(thisVal, as: T.self) else {
                    throw SeamError.typeMismatch(expected: String(describing: T.self), got: vm.toDisplayString(thisVal))
                }
                return try get(inst).toJSValue(in: vm)
            },
            setter: setterFn
        )
    }

    // MARK: - Prototype Methods

    public func method<R: JSConvertible>(_ name: String, _ body: @escaping (T) throws -> R) throws {
        let fn = try vm.registerNativeFunction { vm, thisVal, _ in
            guard let inst = vm.unwrapHostObject(thisVal, as: T.self) else {
                throw SeamError.typeMismatch(expected: String(describing: T.self), got: vm.toDisplayString(thisVal))
            }
            return try body(inst).toJSValue(in: vm)
        }
        try vm.setProperty(.object(protoPtr), atomId: vm.internAtom(name), value: fn)
    }

    public func method<A: JSConvertible, R: JSConvertible>(_ name: String, _ body: @escaping (T, A) throws -> R) throws {
        let fn = try vm.registerNativeFunction { vm, thisVal, args in
            guard let inst = vm.unwrapHostObject(thisVal, as: T.self) else {
                throw SeamError.typeMismatch(expected: String(describing: T.self), got: vm.toDisplayString(thisVal))
            }
            let a = try A.fromJSValue(args.count > 0 ? args[0] : .undefined, in: vm)
            return try body(inst, a).toJSValue(in: vm)
        }
        try vm.setProperty(.object(protoPtr), atomId: vm.internAtom(name), value: fn)
    }

    public func method<A: JSConvertible, B: JSConvertible, R: JSConvertible>(
        _ name: String,
        _ body: @escaping (T, A, B) throws -> R
    ) throws {
        let fn = try vm.registerNativeFunction { vm, thisVal, args in
            guard let inst = vm.unwrapHostObject(thisVal, as: T.self) else {
                throw SeamError.typeMismatch(expected: String(describing: T.self), got: vm.toDisplayString(thisVal))
            }
            let a = try A.fromJSValue(args.count > 0 ? args[0] : .undefined, in: vm)
            let b = try B.fromJSValue(args.count > 1 ? args[1] : .undefined, in: vm)
            return try body(inst, a, b).toJSValue(in: vm)
        }
        try vm.setProperty(.object(protoPtr), atomId: vm.internAtom(name), value: fn)
    }

    public func voidMethod(_ name: String, _ body: @escaping (T) throws -> Void) throws {
        let fn = try vm.registerNativeFunction { vm, thisVal, _ in
            guard let inst = vm.unwrapHostObject(thisVal, as: T.self) else {
                throw SeamError.typeMismatch(expected: String(describing: T.self), got: vm.toDisplayString(thisVal))
            }
            try body(inst)
            return .undefined
        }
        try vm.setProperty(.object(protoPtr), atomId: vm.internAtom(name), value: fn)
    }

    public func voidMethod<A: JSConvertible>(_ name: String, _ body: @escaping (T, A) throws -> Void) throws {
        let fn = try vm.registerNativeFunction { vm, thisVal, args in
            guard let inst = vm.unwrapHostObject(thisVal, as: T.self) else {
                throw SeamError.typeMismatch(expected: String(describing: T.self), got: vm.toDisplayString(thisVal))
            }
            let a = try A.fromJSValue(args.count > 0 ? args[0] : .undefined, in: vm)
            try body(inst, a)
            return .undefined
        }
        try vm.setProperty(.object(protoPtr), atomId: vm.internAtom(name), value: fn)
    }
}

public extension JSClassBuilder where T: Sendable {
    func asyncMethod<R: JSConvertible & Sendable>(
        _ name: String,
        eventLoop: JSEventLoop? = nil,
        _ body: @escaping @Sendable (T) async throws -> R
    ) throws {
        let fn = try vm.registerNativeFunction { vm, thisVal, _ in
            guard let inst = vm.unwrapHostObject(thisVal, as: T.self) else {
                throw SeamError.typeMismatch(expected: String(describing: T.self), got: vm.toDisplayString(thisVal))
            }
            let loop = eventLoop ?? vm.ensureEventLoop()
            let (promise, handle) = try loop.makeAsyncPromise(on: vm)
            Task.detached {
                do {
                    let result = try await body(inst)
                    handle.resolve { vm in try result.toJSValue(in: vm) }
                } catch {
                    handle.reject(error: error)
                }
            }
            return promise
        }
        try vm.setProperty(.object(protoPtr), atomId: vm.internAtom(name), value: fn)
    }

    func asyncMethod<A: JSConvertible & Sendable, R: JSConvertible & Sendable>(
        _ name: String,
        eventLoop: JSEventLoop? = nil,
        _ body: @escaping @Sendable (T, A) async throws -> R
    ) throws {
        let fn = try vm.registerNativeFunction { vm, thisVal, args in
            guard let inst = vm.unwrapHostObject(thisVal, as: T.self) else {
                throw SeamError.typeMismatch(expected: String(describing: T.self), got: vm.toDisplayString(thisVal))
            }
            let a = try A.fromJSValue(args.count > 0 ? args[0] : .undefined, in: vm)
            let loop = eventLoop ?? vm.ensureEventLoop()
            let (promise, handle) = try loop.makeAsyncPromise(on: vm)
            Task.detached {
                do {
                    let result = try await body(inst, a)
                    handle.resolve { vm in try result.toJSValue(in: vm) }
                } catch {
                    handle.reject(error: error)
                }
            }
            return promise
        }
        try vm.setProperty(.object(protoPtr), atomId: vm.internAtom(name), value: fn)
    }

    func asyncMethod<A: JSConvertible & Sendable, B: JSConvertible & Sendable, R: JSConvertible & Sendable>(
        _ name: String,
        eventLoop: JSEventLoop? = nil,
        _ body: @escaping @Sendable (T, A, B) async throws -> R
    ) throws {
        let fn = try vm.registerNativeFunction { vm, thisVal, args in
            guard let inst = vm.unwrapHostObject(thisVal, as: T.self) else {
                throw SeamError.typeMismatch(expected: String(describing: T.self), got: vm.toDisplayString(thisVal))
            }
            let a = try A.fromJSValue(args.count > 0 ? args[0] : .undefined, in: vm)
            let b = try B.fromJSValue(args.count > 1 ? args[1] : .undefined, in: vm)
            let loop = eventLoop ?? vm.ensureEventLoop()
            let (promise, handle) = try loop.makeAsyncPromise(on: vm)
            Task.detached {
                do {
                    let result = try await body(inst, a, b)
                    handle.resolve { vm in try result.toJSValue(in: vm) }
                } catch {
                    handle.reject(error: error)
                }
            }
            return promise
        }
        try vm.setProperty(.object(protoPtr), atomId: vm.internAtom(name), value: fn)
    }

    func asyncVoidMethod(
        _ name: String,
        eventLoop: JSEventLoop? = nil,
        _ body: @escaping @Sendable (T) async throws -> Void
    ) throws {
        let fn = try vm.registerNativeFunction { vm, thisVal, _ in
            guard let inst = vm.unwrapHostObject(thisVal, as: T.self) else {
                throw SeamError.typeMismatch(expected: String(describing: T.self), got: vm.toDisplayString(thisVal))
            }
            let loop = eventLoop ?? vm.ensureEventLoop()
            let (promise, handle) = try loop.makeAsyncPromise(on: vm)
            Task.detached {
                do {
                    try await body(inst)
                    handle.resolveUndefined()
                } catch {
                    handle.reject(error: error)
                }
            }
            return promise
        }
        try vm.setProperty(.object(protoPtr), atomId: vm.internAtom(name), value: fn)
    }

    func asyncVoidMethod<A: JSConvertible & Sendable>(
        _ name: String,
        eventLoop: JSEventLoop? = nil,
        _ body: @escaping @Sendable (T, A) async throws -> Void
    ) throws {
        let fn = try vm.registerNativeFunction { vm, thisVal, args in
            guard let inst = vm.unwrapHostObject(thisVal, as: T.self) else {
                throw SeamError.typeMismatch(expected: String(describing: T.self), got: vm.toDisplayString(thisVal))
            }
            let a = try A.fromJSValue(args.count > 0 ? args[0] : .undefined, in: vm)
            let loop = eventLoop ?? vm.ensureEventLoop()
            let (promise, handle) = try loop.makeAsyncPromise(on: vm)
            Task.detached {
                do {
                    try await body(inst, a)
                    handle.resolveUndefined()
                } catch {
                    handle.reject(error: error)
                }
            }
            return promise
        }
        try vm.setProperty(.object(protoPtr), atomId: vm.internAtom(name), value: fn)
    }
}

public extension JSVM {
    /// Register any Swift class directly on the JS prototype chain (`globalThis[name]`).
    /// If `inherits` is provided, `Sub.prototype.__proto__` is linked to `Super.prototype`,
    /// enabling inherited methods/properties, `instanceof`, and JS `class Child extends Sub`.
    @discardableResult
    func registerClass<T: AnyObject>(
        _ type: T.Type,
        named name: String? = nil,
        inherits superType: AnyClass? = nil,
        installGlobal: Bool = true,
        _ configure: (JSClassBuilder<T>) throws -> Void
    ) throws -> JSValue {
        let className = name ?? String(describing: T.self)
        let parentProto: HeapPtr32
        if let superType, let superMeta = swiftClassMetadata(for: superType) {
            parentProto = superMeta.protoPtr
        } else {
            parentProto = objectProto
        }

        let protoPtr = try allocObjectCell(inlineCap: 16, proto: parentProto, oldGen: true)
        let markerAtom = internAtom("__swift_class_\(className)_\(ObjectIdentifier(T.self).hashValue)")
        let (classShapeId, _) = shapes.transitionAdd(from: shapes.rootShapeId, atomId: markerAtom, inlineCap: ShapeTable.allInline, unique: true)

        let builder = JSClassBuilder<T>(vm: self, protoPtr: protoPtr, shapeId: classShapeId)
        try configure(builder)

        let ctorFn: NativeFunction = builder.constructorFn ?? { _, _, _ in
            throw VMError.runtimeError("\(className) cannot be constructed directly from JS")
        }
        let ctorVal = try registerNativeFunction(ctorFn, isConstructor: true, prototype: builder.protoPtr)
        let ctorRoot = pinRoot(ctorVal)
        defer { unpinRoot(ctorRoot) }
        registerSwiftClassMetadata(for: T.self, name: className, protoPtr: builder.protoPtr, shapeId: classShapeId, ctorValue: getRoot(ctorRoot))
        if installGlobal {
            try setGlobal(className, getRoot(ctorRoot))
        }
        return getRoot(ctorRoot)
    }
}
