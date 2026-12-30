import CChamoisABI
import ChamoisCore

/// The code of the private names of classes (`#x`).
///
/// A private field has two keys, which the class code makes when it runs: `obj.#x` is GET_ELEM and SET_ELEM with the
/// first key, and the definition of the field is SET_ELEM with the second key. Private methods and accessors are
/// closures in constant variables of the class code. An object that has them has one more private field, the brand, and
/// each use of a method reads the brand first, which throws when the object does not have it.
/// @ref LLP 0003#private-names -- the keys, the brands, and the functions of the VM
enum PrivateName {
    case field(key: Expr, define: Expr)
    case method(brand: Expr, function: Expr)
    case accessor(brand: Expr, getter: Expr?, setter: Expr?)
    /// A name of a class around direct `eval` code. Only the VM knows its kind.
    case dynamic(Expr)

    /// The key that `#x in obj` looks for.
    var presenceKey: Expr {
        switch self {
        case .field(let key, _), .dynamic(let key): return key
        case .method(let brand, _), .accessor(let brand, _, _): return brand
        }
    }

    var defineKey: Expr? {
        if case .field(_, let define) = self { return define }
        return nil
    }

    /// If `expr` is the key for the definition of a field or a brand. It is a constant, so the value can run first,
    /// and the key is then in the instruction before the SET_ELEM (which the interpreter and AOT code expect).
    static func isDefineKey(_ expr: Expr) -> Bool {
        switch expr {
        case .identifier(let name): return name.hasPrefix("__ch_pd_") || name.hasPrefix("__ch_pbd")
        case .index(.identifier(let name), .number): return name.hasPrefix("__ch_pks_")
        default: return false
        }
    }

    /// The value from which direct `eval` code makes its `.dynamic` name (`installPrivateNameHelpers`).
    func dynamicKey(name: String) -> Expr {
        switch self {
        case .field(let key, _), .dynamic(let key): return key
        case .method(let brand, let function): return .array([brand, .string(name), function, .undefined, .undefined])
        case .accessor(let brand, let getter, let setter):
            return .array([brand, .string(name), .undefined, getter ?? .undefined, setter ?? .undefined])
        }
    }
}

/// The private names of one class.
struct ClassPrivateNames {
    var names: [String: PrivateName] = [:]
    /// The keys with which the class code gives the brands to the instances and to the constructor.
    var instanceBrandDefinition: Expr?
    var staticBrandDefinition: Expr?
    /// The closure of each private method, by the index of the method in the class.
    fileprivate var functions: [Int: Expr] = [:]
}

extension JSCompiler {
    /// Classes with more names than this keep the keys or the closures in an array instead of one register for each.
    private static let maxPrivateRegisters = 16

    func resolvePrivateName(_ name: String) throws -> PrivateName {
        for scope in privateScopes.reversed() {
            if let member = scope[name] { return member }
        }
        throw CompileError.codegenError("Private field '\(name)' must be declared in an enclosing class")
    }

    /// Makes the keys of the class, and the variables for the closures of its private methods.
    func emitPrivateNames(
        className: String, classId: Int, methods: [ClassMethod], fields: [ClassField], fb: FuncBuilder
    ) throws -> ClassPrivateNames {
        var result = ClassPrivateNames()
        func constant(_ name: String, _ value: Expr?) throws -> Expr {
            let reg = try fb.allocReg()
            if let value { try emitExpr(value, into: reg, fb: fb) }
            fb.addLocal(.init(name: name, reg: reg, isBoxed: false, isConst: true, declKind: .constKind, depth: fb.scopeDepth))
            return .identifier(name)
        }

        var fieldNames: [String] = []
        for field in fields where field.isPrivate {
            if let name = field.name, !fieldNames.contains(name) { fieldNames.append(name) }
        }
        if fieldNames.count <= Self.maxPrivateRegisters {
            for (index, name) in fieldNames.enumerated() {
                let key = try constant("__ch_pk_\(classId)_\(index)", .call(.identifier("__ch_priv_name"), [.string(name)]))
                let define = try constant("__ch_pd_\(classId)_\(index)", .call(.identifier("__ch_priv_define_key"), [key]))
                result.names[name] = .field(key: key, define: define)
            }
        } else {
            let keys = try constant(
                "__ch_pks_\(classId)", .call(.identifier("__ch_priv_names"), [.array(fieldNames.map { .string($0) })]))
            for (index, name) in fieldNames.enumerated() {
                result.names[name] = .field(
                    key: .index(keys, .number(Double(2 * index))), define: .index(keys, .number(Double(2 * index + 1))))
            }
        }

        let privateMethods = methods.enumerated().filter { $0.element.isPrivate }
        guard !privateMethods.isEmpty else { return result }
        func brand(isStatic: Bool) throws -> (key: Expr, define: Expr)? {
            guard privateMethods.contains(where: { $0.element.isStatic == isStatic }) else { return nil }
            let suffix = isStatic ? "s_\(classId)" : "i_\(classId)"
            let key = try constant("__ch_pb\(suffix)", .call(.identifier("__ch_priv_brand"), [.string(className), .bool(isStatic)]))
            return (key, try constant("__ch_pbd\(suffix)", .call(.identifier("__ch_priv_define_key"), [key])))
        }
        let instanceBrand = try brand(isStatic: false)
        let staticBrand = try brand(isStatic: true)
        result.instanceBrandDefinition = instanceBrand?.define
        result.staticBrandDefinition = staticBrand?.define

        // The elements exist from the start, so the writes of the closures never look at the prototype of the array.
        let list = privateMethods.count > 2 * Self.maxPrivateRegisters
            ? try constant("__ch_pms_\(classId)", .array(privateMethods.map { _ in .undefined })) : nil
        for (position, (index, method)) in privateMethods.enumerated() {
            guard let name = method.name, let brandKey = (method.isStatic ? staticBrand : instanceBrand)?.key else { continue }
            let function: Expr
            if let list {
                function = .index(list, .number(Double(position)))
            } else {
                function = try constant("__ch_pm_\(classId)_\(index)", nil)
            }
            result.functions[index] = function
            var getter: Expr?, setter: Expr?
            if case .accessor(_, let g, let s)? = result.names[name] { (getter, setter) = (g, s) }
            switch method.kind {
            case .method: result.names[name] = .method(brand: brandKey, function: function)
            case .getter: result.names[name] = .accessor(brand: brandKey, getter: function, setter: setter)
            case .setter: result.names[name] = .accessor(brand: brandKey, getter: getter, setter: function)
            }
        }
        return result
    }

    /// Makes the closures of the private methods. This runs before all code of the class that can capture one.
    func emitPrivateMethods(_ methods: [ClassMethod], of members: ClassPrivateNames, constructorName: String, fb: FuncBuilder) throws {
        var functionIds: [(functionId: Int, target: Expr)] = []
        for (index, method) in methods.enumerated() {
            guard let target = members.functions[index], let name = method.name else { continue }
            let displayName = method.kind == .getter ? "get \(name)" : (method.kind == .setter ? "set \(name)" : name)
            let functionId = try compileFunction(
                name: displayName,
                params: method.params,
                formalLength: method.formalLength,
                restParam: method.restParam,
                body: method.body,
                parent: fb,
                isTopLevel: false,
                isNonConstructor: true,
                hasNonSimpleParams: method.hasNonSimpleParams,
                generatorKind: method.generatorKind,
                forceStrict: true,
                homeObjectExpr: method.isStatic ? .identifier(constructorName) : .member(.identifier(constructorName), "prototype"),
                source: method.source,
                typeHints: method.typeHints
            )
            functionIds.append((functionId, target))
        }
        // The methods capture each other as constants. So all closures exist before the first one gets its variables.
        var registers: [UInt8] = []
        for (functionId, target) in functionIds {
            if case .identifier(let name) = target, let local = fb.lookupLocal(name) {
                try emitClosureCell(fnId: functionId, into: local.reg, fb: fb)
                registers.append(local.reg)
            } else if case .index(let list, let position) = target {
                let mark = fb.nextReg
                let closureReg = try fb.allocReg()
                try emitNewClosure(fnId: functionId, into: closureReg, fb: fb)
                let listReg = try emitExprRead(list, fb: fb, allowDirectLocal: true)
                let positionReg = try emitExprRead(position, fb: fb, allowDirectLocal: true)
                fb.emit(Insn.abc(CH_OP_SET_ELEM, a: listReg, b: positionReg, c: closureReg))
                fb.nextReg = mark
            }
        }
        for (register, (functionId, _)) in zip(registers, functionIds) {
            try emitClosureUpvalues(fnId: functionId, closure: register, fb: fb)
        }
    }

    /// `object.#name`. `dst` can be the register of the object.
    func emitPrivateRead(_ name: String, object: UInt8, into dst: UInt8, fb: FuncBuilder) throws {
        let mark = fb.nextReg
        defer { fb.nextReg = mark }
        switch try resolvePrivateName(name) {
        case .field(let key, _):
            let keyReg = try emitExprRead(key, fb: fb, allowDirectLocal: true)
            fb.emit(Insn.abc(CH_OP_GET_ELEM, a: dst, b: object, c: keyReg))
        case .method(let brand, let function):
            try emitBrandCheck(brand, object: object, fb: fb)
            try emitExpr(function, into: dst, fb: fb)
        case .accessor(let brand, let getter, _):
            try emitBrandCheck(brand, object: object, fb: fb)
            guard let getter else {
                try emitExpr(.call(.identifier("__ch_priv_fail"), [.number(0), .string(name)]), into: dst, fb: fb)
                return
            }
            let base = try fb.allocContiguous(2)
            try emitExpr(getter, into: base, fb: fb)
            fb.emit(Insn.abc(CH_OP_MOVE, a: base &+ 1, b: object))
            fb.emit(Insn.abc(CH_OP_CALL_THIS, a: dst, b: base, c: 0))
        case .dynamic(let key):
            let base = try fb.allocContiguous(3)
            try emitExpr(.identifier("__ch_priv_get"), into: base, fb: fb)
            fb.emit(Insn.abc(CH_OP_MOVE, a: base &+ 1, b: object))
            try emitExpr(key, into: base &+ 2, fb: fb)
            fb.emit(Insn.abc(CH_OP_CALL, a: dst, b: base, c: 2))
        }
    }

    /// `object.#name = value`
    func emitPrivateWrite(_ name: String, object: UInt8, value: UInt8, fb: FuncBuilder) throws {
        let mark = fb.nextReg
        defer { fb.nextReg = mark }
        switch try resolvePrivateName(name) {
        case .field(let key, _):
            let keyReg = try emitExprRead(key, fb: fb, allowDirectLocal: true)
            fb.emit(Insn.abc(CH_OP_SET_ELEM, a: object, b: keyReg, c: value))
        case .method(let brand, _):
            try emitBrandCheck(brand, object: object, fb: fb)
            try emitExpr(.call(.identifier("__ch_priv_fail"), [.number(2), .string(name)]), into: try fb.allocReg(), fb: fb)
        case .accessor(let brand, _, let setter):
            try emitBrandCheck(brand, object: object, fb: fb)
            guard let setter else {
                try emitExpr(.call(.identifier("__ch_priv_fail"), [.number(1), .string(name)]), into: try fb.allocReg(), fb: fb)
                return
            }
            let result = try fb.allocReg()
            let base = try fb.allocContiguous(3)
            try emitExpr(setter, into: base, fb: fb)
            fb.emit(Insn.abc(CH_OP_MOVE, a: base &+ 1, b: object))
            fb.emit(Insn.abc(CH_OP_MOVE, a: base &+ 2, b: value))
            fb.emit(Insn.abc(CH_OP_CALL_THIS, a: result, b: base, c: 1))
        case .dynamic(let key):
            let result = try fb.allocReg()
            let base = try fb.allocContiguous(4)
            try emitExpr(.identifier("__ch_priv_set"), into: base, fb: fb)
            fb.emit(Insn.abc(CH_OP_MOVE, a: base &+ 1, b: object))
            try emitExpr(key, into: base &+ 2, fb: fb)
            fb.emit(Insn.abc(CH_OP_MOVE, a: base &+ 3, b: value))
            fb.emit(Insn.abc(CH_OP_CALL, a: result, b: base, c: 3))
        }
    }

    /// Reads the brand of the class, which throws when the object does not have it.
    private func emitBrandCheck(_ brand: Expr, object: UInt8, fb: FuncBuilder) throws {
        let mark = fb.nextReg
        let keyReg = try emitExprRead(brand, fb: fb, allowDirectLocal: true)
        let result = try fb.allocReg()
        fb.emit(Insn.abc(CH_OP_GET_ELEM, a: result, b: object, c: keyReg))
        fb.nextReg = mark
    }
}
