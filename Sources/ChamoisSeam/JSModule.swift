import CChamoisABI
import ChamoisCore
import ChamoisVM
import Foundation

// MARK: - Expo Modules v2-Style Typed Module & SharedObject Builder

/// Marker protocol for Swift classes exposed directly to JS via `ChHostObjectCell`
/// (analogous to Expo Modules `SharedObject`, with zero JSI/ObjC++ wrapper overhead).
public protocol JSSharedObject: AnyObject {}

/// Builder for exposing a Swift `JSSharedObject` class's prototype methods & constructor to JS.
public final class JSSharedObjectBuilder<T: JSSharedObject> {
    public let vm: JSVM
    private let protoRoot: HostRoot
    public var protoPtr: HeapPtr32 { vm.getRoot(protoRoot).asPtr ?? .null }
    public let instanceShapeId: UInt32
    var constructorFn: NativeFunction?

    init(vm: JSVM, protoPtr: HeapPtr32, instanceShapeId: UInt32) {
        self.vm = vm
        self.protoRoot = vm.pinRoot(.object(protoPtr))
        self.instanceShapeId = instanceShapeId
    }

    deinit {
        vm.unpinRoot(protoRoot)
    }

    public func constructor(_ body: @escaping () throws -> T) {
        let shape = instanceShapeId
        self.constructorFn = { vm, _, _ in
            let obj = try body()
            let proto = vm.swiftClassMetadata(for: T.self)?.protoPtr ?? vm.objectProto
            return try vm.allocHostObject(obj, shapeId: shape, proto: proto)
        }
    }

    public func constructor<A: JSConvertible>(_ body: @escaping (A) throws -> T) {
        let shape = instanceShapeId
        self.constructorFn = { vm, _, args in
            let a = try A.fromJSValue(args.count > 0 ? args[0] : .undefined, in: vm)
            let obj = try body(a)
            let proto = vm.swiftClassMetadata(for: T.self)?.protoPtr ?? vm.objectProto
            return try vm.allocHostObject(obj, shapeId: shape, proto: proto)
        }
    }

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

    public func method<A: JSConvertible, B: JSConvertible, R: JSConvertible>(_ name: String, _ body: @escaping (T, A, B) throws -> R) throws {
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

public extension JSSharedObjectBuilder where T: Sendable {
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
}

/// Expo Modules v2-style module builder emitting direct-unboxing native thunks (zero `[Any]` boxing).
public final class JSModuleBuilder {
    public let vm: JSVM
    private let moduleObjRoot: HostRoot
    public var moduleObjPtr: HeapPtr32 { vm.getRoot(moduleObjRoot).asPtr ?? .null }

    init(vm: JSVM, moduleObjPtr: HeapPtr32) {
        self.vm = vm
        self.moduleObjRoot = vm.pinRoot(.object(moduleObjPtr))
    }

    deinit {
        vm.unpinRoot(moduleObjRoot)
    }

    public func constant<T: JSConvertible>(_ name: String, _ value: T) throws {
        let jsVal = try value.toJSValue(in: vm)
        try vm.setProperty(.object(moduleObjPtr), atomId: vm.internAtom(name), value: jsVal)
    }

    public func function<R: JSConvertible>(_ name: String, _ body: @escaping () throws -> R) throws {
        let fn = try vm.registerNativeFunction { vm, _, _ in
            try body().toJSValue(in: vm)
        }
        try vm.setProperty(.object(moduleObjPtr), atomId: vm.internAtom(name), value: fn)
    }

    public func function<A: JSConvertible, R: JSConvertible>(_ name: String, _ body: @escaping (A) throws -> R) throws {
        let fn = try vm.registerNativeFunction { vm, _, args in
            let a = try A.fromJSValue(args.count > 0 ? args[0] : .undefined, in: vm)
            return try body(a).toJSValue(in: vm)
        }
        try vm.setProperty(.object(moduleObjPtr), atomId: vm.internAtom(name), value: fn)
    }

    public func function<A: JSConvertible, B: JSConvertible, R: JSConvertible>(
        _ name: String,
        _ body: @escaping (A, B) throws -> R
    ) throws {
        let fn = try vm.registerNativeFunction { vm, _, args in
            let a = try A.fromJSValue(args.count > 0 ? args[0] : .undefined, in: vm)
            let b = try B.fromJSValue(args.count > 1 ? args[1] : .undefined, in: vm)
            return try body(a, b).toJSValue(in: vm)
        }
        try vm.setProperty(.object(moduleObjPtr), atomId: vm.internAtom(name), value: fn)
    }

    public func function<A: JSConvertible, B: JSConvertible, C: JSConvertible, R: JSConvertible>(
        _ name: String,
        _ body: @escaping (A, B, C) throws -> R
    ) throws {
        let fn = try vm.registerNativeFunction { vm, _, args in
            let a = try A.fromJSValue(args.count > 0 ? args[0] : .undefined, in: vm)
            let b = try B.fromJSValue(args.count > 1 ? args[1] : .undefined, in: vm)
            let c = try C.fromJSValue(args.count > 2 ? args[2] : .undefined, in: vm)
            return try body(a, b, c).toJSValue(in: vm)
        }
        try vm.setProperty(.object(moduleObjPtr), atomId: vm.internAtom(name), value: fn)
    }

    /// Raw zero-copy sync function receiving `JSReadView` + raw `JSValue` arguments.
    public func rawFunction(_ name: String, _ body: @escaping (JSVM, UnsafeBufferPointer<JSValue>) throws -> JSValue) throws {
        let fn = try vm.registerNativeFunction { vm, _, args in
            try body(vm, args)
        }
        try vm.setProperty(.object(moduleObjPtr), atomId: vm.internAtom(name), value: fn)
    }

    // MARK: - Async Functions (Swift Task <-> JS Promise)

    public func asyncFunction<R: JSConvertible & Sendable>(
        _ name: String,
        eventLoop: JSEventLoop? = nil,
        _ body: @escaping @Sendable () async throws -> R
    ) throws {
        let fn = try vm.registerNativeFunction { vm, _, _ in
            let loop = eventLoop ?? vm.ensureEventLoop()
            let (promise, handle) = try loop.makeAsyncPromise(on: vm)
            Task.detached {
                do {
                    let result = try await body()
                    handle.resolve { vm in try result.toJSValue(in: vm) }
                } catch {
                    handle.reject(error: error)
                }
            }
            return promise
        }
        try vm.setProperty(.object(moduleObjPtr), atomId: vm.internAtom(name), value: fn)
    }

    public func asyncFunction<A: JSConvertible & Sendable, R: JSConvertible & Sendable>(
        _ name: String,
        eventLoop: JSEventLoop? = nil,
        _ body: @escaping @Sendable (A) async throws -> R
    ) throws {
        let fn = try vm.registerNativeFunction { vm, _, args in
            let a = try A.fromJSValue(args.count > 0 ? args[0] : .undefined, in: vm)
            let loop = eventLoop ?? vm.ensureEventLoop()
            let (promise, handle) = try loop.makeAsyncPromise(on: vm)
            Task.detached {
                do {
                    let result = try await body(a)
                    handle.resolve { vm in try result.toJSValue(in: vm) }
                } catch {
                    handle.reject(error: error)
                }
            }
            return promise
        }
        try vm.setProperty(.object(moduleObjPtr), atomId: vm.internAtom(name), value: fn)
    }

    public func asyncFunction<A: JSConvertible & Sendable, B: JSConvertible & Sendable, R: JSConvertible & Sendable>(
        _ name: String,
        eventLoop: JSEventLoop? = nil,
        _ body: @escaping @Sendable (A, B) async throws -> R
    ) throws {
        let fn = try vm.registerNativeFunction { vm, _, args in
            let a = try A.fromJSValue(args.count > 0 ? args[0] : .undefined, in: vm)
            let b = try B.fromJSValue(args.count > 1 ? args[1] : .undefined, in: vm)
            let loop = eventLoop ?? vm.ensureEventLoop()
            let (promise, handle) = try loop.makeAsyncPromise(on: vm)
            Task.detached {
                do {
                    let result = try await body(a, b)
                    handle.resolve { vm in try result.toJSValue(in: vm) }
                } catch {
                    handle.reject(error: error)
                }
            }
            return promise
        }
        try vm.setProperty(.object(moduleObjPtr), atomId: vm.internAtom(name), value: fn)
    }

    public func asyncFunction<A: JSConvertible & Sendable, B: JSConvertible & Sendable, C: JSConvertible & Sendable, R: JSConvertible & Sendable>(
        _ name: String,
        eventLoop: JSEventLoop? = nil,
        _ body: @escaping @Sendable (A, B, C) async throws -> R
    ) throws {
        let fn = try vm.registerNativeFunction { vm, _, args in
            let a = try A.fromJSValue(args.count > 0 ? args[0] : .undefined, in: vm)
            let b = try B.fromJSValue(args.count > 1 ? args[1] : .undefined, in: vm)
            let c = try C.fromJSValue(args.count > 2 ? args[2] : .undefined, in: vm)
            let loop = eventLoop ?? vm.ensureEventLoop()
            let (promise, handle) = try loop.makeAsyncPromise(on: vm)
            Task.detached {
                do {
                    let result = try await body(a, b, c)
                    handle.resolve { vm in try result.toJSValue(in: vm) }
                } catch {
                    handle.reject(error: error)
                }
            }
            return promise
        }
        try vm.setProperty(.object(moduleObjPtr), atomId: vm.internAtom(name), value: fn)
    }

    public func asyncVoidFunction(
        _ name: String,
        eventLoop: JSEventLoop? = nil,
        _ body: @escaping @Sendable () async throws -> Void
    ) throws {
        let fn = try vm.registerNativeFunction { vm, _, _ in
            let loop = eventLoop ?? vm.ensureEventLoop()
            let (promise, handle) = try loop.makeAsyncPromise(on: vm)
            Task.detached {
                do {
                    try await body()
                    handle.resolveUndefined()
                } catch {
                    handle.reject(error: error)
                }
            }
            return promise
        }
        try vm.setProperty(.object(moduleObjPtr), atomId: vm.internAtom(name), value: fn)
    }

    public func asyncVoidFunction<A: JSConvertible & Sendable>(
        _ name: String,
        eventLoop: JSEventLoop? = nil,
        _ body: @escaping @Sendable (A) async throws -> Void
    ) throws {
        let fn = try vm.registerNativeFunction { vm, _, args in
            let a = try A.fromJSValue(args.count > 0 ? args[0] : .undefined, in: vm)
            let loop = eventLoop ?? vm.ensureEventLoop()
            let (promise, handle) = try loop.makeAsyncPromise(on: vm)
            Task.detached {
                do {
                    try await body(a)
                    handle.resolveUndefined()
                } catch {
                    handle.reject(error: error)
                }
            }
            return promise
        }
        try vm.setProperty(.object(moduleObjPtr), atomId: vm.internAtom(name), value: fn)
    }

    /// Register a `JSSharedObject` class on this module with its own old-gen prototype and dedicated shape.
    public func sharedObject<T: JSSharedObject>(
        _ type: T.Type,
        named name: String,
        _ configure: (JSSharedObjectBuilder<T>) throws -> Void
    ) throws {
        let protoPtr = try vm.allocObjectCell(inlineCap: 12, proto: vm.objectProto, oldGen: true)
        // Mint a unique shapeId for this SharedObject class so PICs can cache prototype methods in O(1)!
        let markerAtom = vm.internAtom("__host_class_\(name)")
        let (classShapeId, _) = vm.shapes.transitionAdd(from: vm.shapes.rootShapeId, atomId: markerAtom, inlineCap: ShapeTable.allInline, unique: true)
        let builder = JSSharedObjectBuilder<T>(vm: vm, protoPtr: protoPtr, instanceShapeId: classShapeId)
        try configure(builder)
        if let ctor = builder.constructorFn {
            let ctorVal = try vm.registerNativeFunction(ctor, isConstructor: true, prototype: builder.protoPtr)
            let ctorRoot = vm.pinRoot(ctorVal)
            defer { vm.unpinRoot(ctorRoot) }
            vm.registerSwiftClassMetadata(for: T.self, name: name, protoPtr: builder.protoPtr, shapeId: classShapeId, ctorValue: vm.getRoot(ctorRoot))
            try vm.setProperty(.object(moduleObjPtr), atomId: vm.internAtom(name), value: vm.getRoot(ctorRoot))
        }
    }
}

// MARK: - Ergonomic Dynamic Handle (`@dynamicMemberLookup` & `@dynamicCallable`)

/// Stack-allocated `~Copyable` GC-rooted dynamic handle for ergonomic Swift -> JS object access.
@dynamicMemberLookup
@dynamicCallable
public struct JSHandle: ~Copyable {
    public let vm: JSVM
    private let root: HostRoot

    public init(vm: JSVM, value: JSValue) {
        self.vm = vm
        self.root = vm.pinRoot(value)
    }

    deinit {
        vm.unpinRoot(root)
    }

    public var value: JSValue {
        vm.getRoot(root)
    }

    public subscript(dynamicMember member: String) -> JSHandle {
        borrowing get {
            let atom = vm.internAtom(member)
            let v = vm.getProperty(value, atomId: atom)
            return JSHandle(vm: vm, value: v)
        }
    }

    public borrowing func set(_ member: String, to newValue: JSValue) {
        let atom = vm.internAtom(member)
        try? vm.setProperty(value, atomId: atom, value: newValue)
    }

    @discardableResult
    public borrowing func dynamicallyCall(withArguments args: [JSValue]) throws -> JSHandle {
        let res = try vm.call(value, thisVal: .undefined, args: args)
        return JSHandle(vm: vm, value: res)
    }

    @discardableResult
    public borrowing func callMethod(_ name: String, _ args: [JSValue] = []) throws -> JSHandle {
        let receiver = value
        let callee = vm.getProperty(receiver, atomId: vm.internAtom(name))
        let res = try vm.call(callee, thisVal: receiver, args: args)
        return JSHandle(vm: vm, value: res)
    }
}

public extension JSVM {
    /// Register an Expo Modules v2-style native module on `globalThis[name]`.
    @discardableResult
    func registerModule(named name: String, _ configure: (JSModuleBuilder) throws -> Void) throws -> JSValue {
        let modPtr = try allocObjectCell(inlineCap: 16, proto: objectProto, oldGen: true)
        let builder = JSModuleBuilder(vm: self, moduleObjPtr: modPtr)
        try configure(builder)
        let modVal = JSValue.object(builder.moduleObjPtr)
        try setGlobal(name, modVal)
        return JSValue.object(builder.moduleObjPtr)
    }

    func handle(_ value: JSValue) -> JSHandle {
        JSHandle(vm: self, value: value)
    }
}
