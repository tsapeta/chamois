import CChamoisABI
import ChamoisCore

/// The private names of classes (`#x`).
///
/// The class code makes a key for each private field when it runs, so two evaluations of a class have different keys.
/// A key is a symbol cell that script code cannot get (`CH_SYMBOL_PRIVATE`), and the atom of the key starts with
/// `JSVM.privPrefix`, which hides the property from all functions that list names. `obj.#x` is GET_ELEM and
/// `obj.#x = v` is SET_ELEM with this key: the C code finds plain objects in its property caches, and the functions
/// here do all other objects and throw the errors. Private methods and accessors are not properties: the object has a
/// brand, a private field with no name, and the class code uses the functions directly.
// @ref LLP 0003#private-names -- the keys, the brands, and the caches
extension JSVM {
    private struct PrivateName {
        let atom: UInt32
        /// `#x`, or the name of the class for a brand.
        let text: String
        let bits: UInt32

        var isBrand: Bool { bits & CH_SYMBOL_BRAND != 0 }

        func missing(_ verb: String) -> VMError {
            if bits & CH_SYMBOL_STATIC_BRAND != 0 { return .jsException("TypeError: Receiver must be class \(text)") }
            if isBrand { return .jsException("TypeError: Receiver must be an instance of class \(text)") }
            return .jsException("TypeError: Cannot \(verb) an object whose class did not declare it")
        }
    }

    /// A key for the private name `text`. `target` is the atom of the field for a key with `CH_SYMBOL_PRIVATE_DEFINE`.
    private func makePrivateKey(_ text: String, bits: UInt32, target: UInt32 = 0) throws -> JSValue {
        // The C code fills these caches only when they exist.
        _ = ensureMegaGetCache()
        _ = ensureMegaSetCache()
        let id = nextPrivateKeyId
        nextPrivateKeyId &+= 1
        let mark = pushTempRoot(try allocString(text))
        defer { popTempRoots(to: mark) }
        return try allocSymbolCell(
            atomId: internAtom("\(JSVM.privPrefix)#\(id)_\(text)"), aux: CH_SYMBOL_PRIVATE | bits, extra: target,
            descriptionRoot: mark, oldGen: false
        )
    }

    private func makeDefineKey(for key: JSValue) throws -> JSValue {
        let name = try privateName(key)
        return try makePrivateKey(name.text, bits: CH_SYMBOL_PRIVATE_DEFINE | (name.bits & ~CH_SYMBOL_PRIVATE), target: name.atom)
    }

    func isPrivateKey(_ key: JSValue) -> Bool {
        ch_private_key_bits(statePtr.pointee.cageBase, key.raw) != 0
    }

    /// The name of a key. Bytecode of old versions has strings with the text of the atom as keys.
    private func privateName(_ key: JSValue) throws -> PrivateName {
        guard isPrivateKey(key), let ptr = key.asPtr else {
            let atomText = try toPropertyKey(key)
            let text = atomText.firstIndex(of: "_").map { String(atomText[atomText.index(after: $0)...]) } ?? ""
            return PrivateName(atom: internAtom(atomText), text: text, bits: CH_SYMBOL_PRIVATE)
        }
        let cell = heap.rawPtr(ptr).load(as: ChSymbolCell.self)
        return PrivateName(atom: cell.atomId, text: symbolDescription(key) ?? "", bits: UInt32(cell.header.aux))
    }

    /// The object that has the private fields of `target`. A proxy keeps them in its expando object, and no trap runs.
    private func privateHolder(_ target: JSValue) -> JSValue? {
        guard target.isObject || target.isClosure else { return nil }
        guard isProxyValue(target) else { return target }
        return target.asPtr.flatMap { arrayExpandos[$0.raw] }
    }

    private func privateMember(_ target: JSValue, _ name: PrivateName) throws -> OwnPropertyInfo? {
        guard let holder = privateHolder(target) else { return nil }
        return try getOwnPropertyDescriptorInfo(holder, key: atomName(name.atom))
    }

    /// `target.#x`
    func privateGet(_ target: JSValue, key: JSValue) throws -> JSValue {
        let name = try privateName(key)
        if (target.isUndefined || target.isNull) && name.bits & CH_SYMBOL_STATIC_BRAND == 0 {
            throw VMError.jsException("TypeError: Cannot read properties of \(target.isNull ? "null" : "undefined") (reading '\(name.text)')")
        }
        let mark = pushTempRoot(target)
        defer { popTempRoots(to: mark) }
        switch try privateMember(target, name) {
        case .data(let value, _):
            // This read fills the caches of the C code.
            return isProxyValue(tempRoot(at: mark)) ? value : try getPropertyThrowing(tempRoot(at: mark), atomId: name.atom)
        case .accessor(let getter, _, _):
            return try callPrivateGetter(getter, name: name.text, on: tempRoot(at: mark))
        case nil:
            throw name.missing("read private member \(name.text) from")
        }
    }

    /// `target.#x = value`, or the definition of the field for a key with `CH_SYMBOL_PRIVATE_DEFINE`.
    func privateSet(_ target: JSValue, key: JSValue, value: JSValue) throws {
        let name = try privateName(key)
        if name.bits & CH_SYMBOL_PRIVATE_DEFINE != 0, let ptr = key.asPtr {
            let atom = heap.rawPtr(ptr).load(as: ChCellHeader.self).extra
            return try privateDefine(target, name: PrivateName(atom: atom, text: name.text, bits: name.bits), value: value, attrs: [.writable])
        }
        if target.isUndefined || target.isNull {
            throw VMError.jsException("TypeError: Cannot set properties of \(target.isNull ? "null" : "undefined") (setting '\(name.text)')")
        }
        let mark = pushTempRoot(target)
        let valueIdx = pushTempRoot(value)
        defer { popTempRoots(to: mark) }
        switch try privateMember(target, name) {
        case .data(_, let attrs):
            guard attrs.contains(.writable) else {
                throw VMError.jsException("TypeError: Private method '\(name.text)' is not writable")
            }
            guard let holder = privateHolder(tempRoot(at: mark)) else { return }
            try setProperty(holder, atomId: name.atom, value: tempRoot(at: valueIdx))
        case .accessor(_, let setter, _):
            try callPrivateSetter(setter, name: name.text, on: tempRoot(at: mark), value: tempRoot(at: valueIdx))
        case nil:
            throw name.missing("write private member \(name.text) to")
        }
    }

    private func privateDefine(_ target: JSValue, name: PrivateName, value: JSValue, attrs: PropAttrs) throws {
        guard target.isObject || target.isClosure else {
            throw VMError.jsException("TypeError: Cannot define private member on non-object")
        }
        let mark = pushTempRoot(target)
        let valueIdx = pushTempRoot(value)
        defer { popTempRoots(to: mark) }
        let holder: JSValue = isProxyValue(target) ? .object(try ensureGenericExpando(target)) : target
        guard !hasOwnProperty(holder, key: atomName(name.atom)) else {
            let what = name.isBrand ? "private methods of class \(name.text)" : name.text
            throw VMError.jsException("TypeError: Cannot initialize \(what) twice on the same object")
        }
        try defineOwnProperty(holder, atomId: name.atom, value: tempRoot(at: valueIdx), attrs: attrs)
    }

    /// `#x in target`
    private func privateIn(_ target: JSValue, key: JSValue) throws -> Bool {
        let name = try privateName(key)
        guard target.isObject || target.isClosure else {
            let text = isSymbolValue(target) ? "Symbol(\(symbolDescription(target) ?? ""))" : toDisplayString(target)
            throw VMError.jsException("TypeError: Cannot use 'in' operator to search for '\(name.text)' in \(text)")
        }
        guard let holder = privateHolder(target) else { return false }
        return hasOwnProperty(holder, key: atomName(name.atom))
    }

    private func callPrivateGetter(_ getter: JSValue, name: String, on target: JSValue) throws -> JSValue {
        guard !getter.isUndefined else {
            throw VMError.jsException("TypeError: '\(name)' was defined without a getter")
        }
        return try call(getter, thisVal: target, args: [])
    }

    private func callPrivateSetter(_ setter: JSValue, name: String, on target: JSValue, value: JSValue) throws {
        guard !setter.isUndefined else {
            throw VMError.jsException("TypeError: '\(name)' was defined without a setter")
        }
        _ = try call(setter, thisVal: target, args: [value])
    }

    /// The functions that the class code calls. Direct `eval` knows only the text of the private names in its scope.
    /// So it calls `__ch_priv_get`, `__ch_priv_set`, and `__ch_priv_in`, and the key of a method or an accessor is the
    /// array `[brand, name, method, getter, setter]` there.
    func installPrivateNameHelpers() throws {
        func isMemberList(_ vm: JSVM, _ key: JSValue) -> Bool { key.isObject && vm.isArrayValue(key) }
        try setGlobal("__ch_priv_name", try registerNativeFunction { vm, _, args in
            try vm.makePrivateKey(args.first.flatMap { vm.readString($0) } ?? "", bits: 0)
        })
        try setGlobal("__ch_priv_brand", try registerNativeFunction { vm, _, args in
            let name = args.first.flatMap { vm.readString($0) } ?? ""
            let isStatic = args.count > 1 && vm.isTruthy(args[1])
            return try vm.makePrivateKey(name.isEmpty ? "anonymous" : name, bits: CH_SYMBOL_BRAND | (isStatic ? CH_SYMBOL_STATIC_BRAND : 0))
        })
        try setGlobal("__ch_priv_define_key", try registerNativeFunction { vm, _, args in
            guard let key = args.first else { return .undefined }
            return try vm.makeDefineKey(for: key)
        })
        // [key of the first name, its key for the definition, key of the second name, ...]
        try setGlobal("__ch_priv_names", try registerNativeFunction { vm, _, args in
            guard let names = args.first, isMemberList(vm, names) else { return .undefined }
            let texts = (0..<vm.getArrayLikeLength(names)).map { vm.readString(vm.getIndexedElement(names, index: $0)) ?? "" }
            let result = vm.pushTempRoot(try vm.allocArray(capacity: 2 * texts.count, elementsKind: UInt16(CH_ELEM_PACKED_SV)))
            defer { vm.popTempRoots(to: result) }
            for text in texts {
                let key = vm.pushTempRoot(try vm.makePrivateKey(text, bits: 0))
                try vm.arrayPush(arrayVal: vm.tempRoot(at: result), element: vm.tempRoot(at: key))
                // The second key can move the array, so its address is read after that.
                let define = try vm.makeDefineKey(for: vm.tempRoot(at: key))
                try vm.arrayPush(arrayVal: vm.tempRoot(at: result), element: define)
                vm.popTempRoots(to: key)
            }
            return vm.tempRoot(at: result)
        })
        // `reason`: 0 = a read without a getter, 1 = a write without a setter, 2 = a write of a method.
        try setGlobal("__ch_priv_fail", try registerNativeFunction { vm, _, args in
            let name = args.count > 1 ? vm.readString(args[1]) ?? "" : ""
            switch args.first?.asNumber {
            case 0: return try vm.callPrivateGetter(.undefined, name: name, on: .undefined)
            case 1: try vm.callPrivateSetter(.undefined, name: name, on: .undefined, value: .undefined)
            default: throw VMError.jsException("TypeError: Private method '\(name)' is not writable")
            }
            return .undefined
        })

        try setGlobal("__ch_priv_get", try registerNativeFunction { vm, _, args in
            guard args.count >= 2 else { return .undefined }
            guard isMemberList(vm, args[1]) else { return try vm.privateGet(args[0], key: args[1]) }
            let mark = vm.pushTempRoot(args[0])
            let listIdx = vm.pushTempRoot(args[1])
            defer { vm.popTempRoots(to: mark) }
            _ = try vm.privateGet(args[0], key: vm.getIndexedElement(args[1], index: 0))
            let list = vm.tempRoot(at: listIdx)
            let method = vm.getIndexedElement(list, index: 2)
            if !method.isUndefined { return method }
            let name = vm.readString(vm.getIndexedElement(list, index: 1)) ?? ""
            return try vm.callPrivateGetter(vm.getIndexedElement(list, index: 3), name: name, on: vm.tempRoot(at: mark))
        })
        try setGlobal("__ch_priv_set", try registerNativeFunction { vm, _, args in
            guard args.count >= 3 else { return .undefined }
            let mark = vm.pushTempRoot(args[0])
            let listIdx = vm.pushTempRoot(args[1])
            let valueIdx = vm.pushTempRoot(args[2])
            defer { vm.popTempRoots(to: mark) }
            if isMemberList(vm, args[1]) {
                _ = try vm.privateGet(args[0], key: vm.getIndexedElement(args[1], index: 0))
                let list = vm.tempRoot(at: listIdx)
                let name = vm.readString(vm.getIndexedElement(list, index: 1)) ?? ""
                guard vm.getIndexedElement(list, index: 2).isUndefined else {
                    throw VMError.jsException("TypeError: Private method '\(name)' is not writable")
                }
                try vm.callPrivateSetter(vm.getIndexedElement(list, index: 4), name: name, on: vm.tempRoot(at: mark), value: vm.tempRoot(at: valueIdx))
            } else {
                try vm.privateSet(args[0], key: args[1], value: args[2])
            }
            return vm.tempRoot(at: valueIdx)
        })
        let privIn = try registerNativeFunction { vm, _, args in
            guard args.count >= 2 else { return .bool(false) }
            let key = isMemberList(vm, args[1]) ? vm.getIndexedElement(args[1], index: 0) : args[1]
            return .bool(try vm.privateIn(args[0], key: key))
        }
        try setGlobal("__ch_priv_in", privIn)
        setNativeFastKind(privIn, CH_NATIVE_FAST_PRIV_IN)

        // Only bytecode of old versions calls these two.
        try setGlobal("__ch_priv_key", try registerNativeFunction { vm, _, args in
            let name = args.first.flatMap { vm.readString($0) } ?? ""
            let id = vm.nextPrivateKeyId
            vm.nextPrivateKeyId &+= 1
            return try vm.allocString("\(JSVM.privPrefix)#\(id)_\(name)")
        })
        try setGlobal("__ch_def_priv", try registerNativeFunction { vm, _, args in
            guard args.count >= 3 else { return .undefined }
            let mark = vm.pushTempRoot(args[0])
            defer { vm.popTempRoots(to: mark) }
            let isWritable = args.count < 4 || vm.isTruthy(args[3])
            try vm.privateDefine(args[0], name: try vm.privateName(args[1]), value: args[2], attrs: isWritable ? [.writable] : [])
            return vm.tempRoot(at: mark)
        })
    }
}
