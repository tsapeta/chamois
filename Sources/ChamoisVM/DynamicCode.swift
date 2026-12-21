import CChamoisABI
import ChamoisCore

// `eval` and the `Function` constructors (code from strings).
//
// The VM does not depend on the compiler, so a host attaches one: `JSVM.dynamicCodeCompiler`.
// `JSVMConfiguration.allowsDynamicCode` turns the feature off for a VM. Each call is limited by
// `JSVMConfiguration.maxDynamicCodeBytes` and pays fuel for each byte of source, so a script with
// a fuel budget cannot use the compiler for unlimited work.

extension JSVM {
    /// The fuel that `eval` and the `Function` constructors pay for each UTF-8 byte of source,
    /// when the VM has a fuel budget (`setFuelBudget`). The code that they make pays for its own
    /// execution as all code does.
    public static let dynamicCodeFuelPerSourceByte: Int64 = 1

    /// The most entries in the cache of compiled `eval` and `Function` sources, and the longest
    /// source (UTF-8 bytes) that the cache keeps.
    static let dynamicCodeCacheMaxEntries = 1024
    static let dynamicCodeCacheMaxSourceBytes = 64 * 1024

    /// What a `compileDynamicCode` call compiles.
    enum DynamicCodeKind: Hashable {
        case script
        case eval(EvalCompileContext)
    }

    /// The key of a cached module. The source is compared as bytes: `String` equality treats
    /// canonically equivalent texts (U+00C5 and U+212B, for example) as equal, and they are
    /// different programs. A module belongs to one realm.
    struct DynamicCodeCacheKey: Hashable {
        let realmId: UInt32
        let kind: DynamicCodeKind
        /// The module name is in the compiled code (the referrer of `import()`, `import.meta`).
        let moduleName: String
        let source: [UInt8]
    }

    /// Compiles `source` with the attached compiler and loads the module.
    ///
    /// A loaded module stays in the VM, so the modules of small sources are kept in a cache: a
    /// program that evaluates one string many times (`new Function("return this")`, a template
    /// engine) does not load a new module each time. Running a module again makes new function
    /// objects, as a new compilation does. A source with a template literal is never cached:
    /// each evaluation of the source must give its tagged templates new template objects
    /// (ECMA-262 GetTemplateObject keeps one object for each parse of a template).
    func compileDynamicCode(_ source: String, moduleName: String, kind: DynamicCodeKind) throws -> LoadedModule {
        // @ref LLP 0000#dynamic-code-is-a-configuration-switch -- sandbox hosts rely on this switch
        guard configuration.allowsDynamicCode else {
            throw VMError.jsException("EvalError: Code generation from strings is disallowed for this VM (JSVMConfiguration.allowsDynamicCode is false)")
        }
        guard let compiler = dynamicCodeCompiler else {
            throw VMError.jsException("EvalError: Code generation from strings needs a compiler, and this VM has none (set JSVM.dynamicCodeCompiler)")
        }
        let byteCount = source.utf8.count
        guard byteCount <= configuration.maxDynamicCodeBytes else {
            throw VMError.jsException("RangeError: Source of \(byteCount) bytes is larger than the limit of \(configuration.maxDynamicCodeBytes) bytes for eval and Function")
        }
        if statePtr.pointee.hasFuelLimit != 0 {
            let cost = Int64(byteCount) &* Self.dynamicCodeFuelPerSourceByte
            statePtr.pointee.fuelSpent &+= UInt64(cost)
            let (left, overflow) = statePtr.pointee.fuelBudgetLeft.subtractingReportingOverflow(cost)
            statePtr.pointee.fuelBudgetLeft = overflow ? 0 : left
            if statePtr.pointee.fuelBudgetLeft <= 0 {
                throw VMError.outOfFuel
            }
        }

        var sourceBytes = Array(source.utf8)
        let cacheable = byteCount <= Self.dynamicCodeCacheMaxSourceBytes && !sourceBytes.contains(UInt8(ascii: "`"))
        if !cacheable { sourceBytes = [] }
        let key = DynamicCodeCacheKey(realmId: activeRealmId, kind: kind, moduleName: moduleName, source: sourceBytes)
        if cacheable, let cached = dynamicCodeCache[key] {
            // A rollback removes the modules that were loaded after its checkpoint.
            if resolveFunctionOrigin(cached.baseFnId &+ cached.entryFunctionId)?.mod === cached {
                return cached
            }
            dynamicCodeCache[key] = nil
        }

        let module: BytecodeModule
        do {
            switch kind {
            case .script: module = try compiler.compileScript(source, moduleName)
            case .eval(let context): module = try compiler.compileEval(source, moduleName, context)
            }
        } catch {
            throw VMError.jsException("SyntaxError: \(error)")
        }
        let loaded = try loadModule(module)
        if cacheable && dynamicCodeCache.count < Self.dynamicCodeCacheMaxEntries {
            dynamicCodeCache[key] = loaded
        }
        return loaded
    }

    /// The module name for `eval` code: the URL of the script or module that calls `eval`. So an
    /// `import()` in the evaluated code resolves its specifier from that script
    /// (ECMA-262 GetActiveScriptOrModule). The loaded module itself has no source URL: the lines
    /// of the evaluated code are not lines of the calling file, so a breakpoint in the file must
    /// not match them (`resolveBreakpointLocations`). `activeScriptOrModuleName` reads the name
    /// of such a module from its entry function, so a function from `eval` code that runs later still
    /// gives the script.
    func dynamicCodeReferrerName() -> String {
        activeScriptOrModuleName() ?? "<eval>"
    }

    /// The source text of an `eval` argument. A JS string can hold lone surrogates, which a Swift
    /// `String` cannot; the lexer reads U+E004 and 4 hex digits as one lone surrogate.
    func readDynamicCodeSource(_ val: JSValue) -> String {
        let units = readStringUTF16(val)
        var hasLoneSurrogate = false
        var i = 0
        while i < units.count {
            let u = units[i]
            if u >= 0xD800 && u <= 0xDBFF {
                if i + 1 < units.count && units[i + 1] >= 0xDC00 && units[i + 1] <= 0xDFFF {
                    i += 2
                    continue
                }
                hasLoneSurrogate = true
                break
            } else if u >= 0xDC00 && u <= 0xDFFF {
                hasLoneSurrogate = true
                break
            }
            i += 1
        }
        if !hasLoneSurrogate {
            return readString(val) ?? ""
        }
        var out = ""
        out.reserveCapacity(units.count + 8)
        let hexDigits = Array("0123456789ABCDEF")
        i = 0
        while i < units.count {
            let u = units[i]
            if u >= 0xD800 && u <= 0xDBFF && i + 1 < units.count && units[i + 1] >= 0xDC00 && units[i + 1] <= 0xDFFF {
                let cp = 0x10000 + ((UInt32(u) - 0xD800) << 10) + (UInt32(units[i + 1]) - 0xDC00)
                if let sc = Unicode.Scalar(cp) { out.unicodeScalars.append(sc) }
                i += 2
            } else if u >= 0xD800 && u <= 0xDFFF {
                out.append("\u{E004}")
                for shift in stride(from: 12, through: 0, by: -4) {
                    out.append(hexDigits[Int((u >> UInt16(shift)) & 0xF)])
                }
                i += 1
            } else if let sc = Unicode.Scalar(u) {
                out.unicodeScalars.append(sc)
                i += 1
            } else {
                i += 1
            }
        }
        return out
    }

    /// The id of a native function value (its index in `nativeFunctions`), or nil.
    private func nativeFunctionId(_ val: JSValue) -> UInt32? {
        guard val.isObject, let ptr = val.asPtr, !ptr.isNull else { return nil }
        let hdr = heap.rawPtr(ptr).load(as: ChCellHeader.self)
        return UInt32(hdr.kind) == CH_CELL_NATIVE_FN ? hdr.extra : nil
    }

    /// Installs `eval`, the direct-eval helpers that compiled code calls (`__ch_direct_eval`,
    /// `__ch_direct_eval_spread`), and the `Function`, `GeneratorFunction`, `AsyncFunction`, and
    /// `AsyncGeneratorFunction` constructors in the active realm. `installBuiltins` calls it last,
    /// so it replaces the earlier `Function` and direct-eval definitions.
    func installDynamicCodeBuiltins() throws {
        // Indirect eval (ECMA-262 19.2.1): global code in the global environment.
        let evalFn = try registerNativeFunction({ vm, _, args in
            guard !args.isEmpty else { return .undefined }
            let arg = args[0]
            guard arg.isString else { return arg }
            let src = vm.readDynamicCodeSource(arg)
            let loaded = try vm.compileDynamicCode(
                src,
                moduleName: vm.dynamicCodeReferrerName(),
                kind: .eval(EvalCompileContext(isDirect: false, isStrictCaller: false, isGlobalVarEnv: true))
            )
            return try vm.runEval(loaded, thisVal: .object(vm.globalObject), envObj: .undefined)
        }, name: "eval", length: 1)
        // The realm's `eval` is known by its native function id: an id stays the same in a
        // checkpoint and in a fork, and a pinned value does not.
        let evalNativeId = nativeFunctionId(evalFn)
        try defineBuiltin(.object(globalObject), name: "eval", value: evalFn, attrs: .builtinMethod)
        try defineBuiltin(.object(globalObject), name: "__ch_orig_eval", value: evalFn, attrs: .builtinMethod)

        let evalFlagsAtom = internAtom("__flags")
        let evalForbidAtom = internAtom("__forbid")
        let evalPrivAtom = internAtom("__priv")
        let evalThisAtom = internAtom("__this")
        let evalEvarsAtom = internAtom("__evars")
        let evalParentAtom = internAtom("__parent")
        let evalLenAtom = internAtom("length")

        // `eval(...)` written as a call of the name `eval` (ECMA-262 13.3.6.1). The compiler emits
        // a call of `__ch_direct_eval(callee, this, env, ...args)`. It is a direct eval only when
        // the callee is this realm's `eval`; any other value gets a normal call.
        func executeDirectEval(
            vm: JSVM,
            callee: JSValue,
            nonEvalThis: JSValue,
            envObj: JSValue,
            callArgs: [JSValue]
        ) throws -> JSValue {
            guard let evalNativeId, vm.nativeFunctionId(callee) == evalNativeId else {
                return try vm.call(callee, thisVal: nonEvalThis, args: callArgs)
            }
            guard !callArgs.isEmpty else { return .undefined }
            let arg = callArgs[0]
            guard arg.isString else { return arg }
            let envPin = vm.pinRoot(envObj)
            defer { vm.unpinRoot(envPin) }
            let src = vm.readDynamicCodeSource(arg)
            let env = vm.getRoot(envPin)
            let flags = env.isObject ? Int(vm.getProperty(env, atomId: evalFlagsAtom).asNumber ?? 0) : 0
            var forbidSet: Set<String> = []
            let baseEvars = env.isObject ? vm.getProperty(env, atomId: evalEvarsAtom) : .undefined
            var curEnv = env
            while curEnv.isObject {
                if let fStr = vm.readString(vm.getProperty(curEnv, atomId: evalForbidAtom)), !fStr.isEmpty {
                    for part in fStr.split(separator: ",") {
                        forbidSet.insert(String(part))
                    }
                }
                let pEnv = vm.getProperty(curEnv, atomId: evalParentAtom)
                if pEnv.isObject && baseEvars.isObject && vm.getProperty(pEnv, atomId: evalEvarsAtom) == baseEvars {
                    curEnv = pEnv
                } else {
                    break
                }
            }
            var privSet: Set<String> = []
            if env.isObject {
                let privObj = vm.getProperty(env, atomId: evalPrivAtom)
                if privObj.isObject {
                    privSet = Set(try vm.ownEnumerableKeys(privObj))
                }
            }
            let ctx = EvalCompileContext(
                isDirect: true,
                isStrictCaller: (flags & 1) != 0,
                isGlobalVarEnv: (flags & 2) != 0,
                allowSuperProp: (flags & 4) != 0,
                allowSuperCall: (flags & 8) != 0,
                allowNewTarget: (flags & 16) != 0,
                inClassField: (flags & 32) != 0,
                isDerivedCtor: (flags & 64) != 0,
                forbiddenVarNames: forbidSet,
                privateNames: privSet
            )
            let loaded = try vm.compileDynamicCode(src, moduleName: vm.dynamicCodeReferrerName(), kind: .eval(ctx))
            let liveEnv = vm.getRoot(envPin)
            let callerThis = liveEnv.isObject ? vm.getProperty(liveEnv, atomId: evalThisAtom) : .object(vm.globalObject)
            return try vm.runEval(loaded, thisVal: callerThis, envObj: liveEnv)
        }

        let directEvalFn = try registerNativeFunction({ vm, _, args in
            guard !args.isEmpty else { return .undefined }
            let callee = args[0]
            let nonEvalThis = args.count > 1 ? args[1] : .undefined
            let envObj = args.count > 2 ? args[2] : .undefined
            let callArgs = args.count > 3 ? Array(args[3...]) : []
            return try executeDirectEval(vm: vm, callee: callee, nonEvalThis: nonEvalThis, envObj: envObj, callArgs: callArgs)
        }, name: "__ch_direct_eval", length: 3)
        try defineBuiltin(.object(globalObject), name: "__ch_direct_eval", value: directEvalFn, attrs: .builtinMethod)

        let directEvalSpreadFn = try registerNativeFunction({ vm, _, args in
            guard args.count >= 4 else { return .undefined }
            let calleePin = vm.pinRoot(args[0])
            let thisPin = vm.pinRoot(args[1])
            let envPin = vm.pinRoot(args[2])
            let arrPin = vm.pinRoot(args[3])
            defer {
                vm.unpinRoot(arrPin)
                vm.unpinRoot(envPin)
                vm.unpinRoot(thisPin)
                vm.unpinRoot(calleePin)
            }
            let arr = vm.getRoot(arrPin)
            let len = Int(vm.getProperty(arr, atomId: evalLenAtom).asNumber ?? 0)
            var callArgs: [JSValue] = []
            callArgs.reserveCapacity(max(0, len))
            for i in 0..<max(0, len) {
                callArgs.append(vm.getProperty(vm.getRoot(arrPin), atomId: vm.internAtom(String(i))))
            }
            return try executeDirectEval(
                vm: vm,
                callee: vm.getRoot(calleePin),
                nonEvalThis: vm.getRoot(thisPin),
                envObj: vm.getRoot(envPin),
                callArgs: callArgs
            )
        }, name: "__ch_direct_eval_spread", length: 4)
        try defineBuiltin(.object(globalObject), name: "__ch_direct_eval_spread", value: directEvalSpreadFn, attrs: .builtinMethod)

        // `Function(p1, ..., body)` and the generator and async forms (ECMA-262 20.2.1.1.1,
        // CreateDynamicFunction). The parameters are compiled alone first: a parameter text such
        // as `a) { } function x(` must be a syntax error, not a way to close the function early.
        func makeDynamicFnImpl(prefix: String) -> NativeFunction {
            { vm, _, args in
                var argRoots: [HostRoot] = []
                argRoots.reserveCapacity(args.count)
                for i in 0..<args.count {
                    argRoots.append(vm.pinRoot(args[i]))
                }
                defer {
                    for r in argRoots { vm.unpinRoot(r) }
                }

                var paramParts: [String] = []
                var bodyStr = ""
                if args.count >= 1 {
                    for i in 0..<(args.count - 1) {
                        paramParts.append(try vm.toJSString(vm.getRoot(argRoots[i])))
                    }
                    bodyStr = try vm.toJSString(vm.getRoot(argRoots[args.count - 1]))
                }
                let paramsJoined = paramParts.joined(separator: ",")
                _ = try vm.compileDynamicCode(
                    "(\(prefix) _(\(paramsJoined)\n) {})", moduleName: "<Function-params>", kind: .script)
                let loaded = try vm.compileDynamicCode(
                    "(\(prefix) anonymous(\(paramsJoined)\n) {\n\(bodyStr)\n})", moduleName: "<Function>", kind: .script)
                return try vm.run(loaded)
            }
        }
        let dynamicFnImpl = makeDynamicFnImpl(prefix: "function")
        let fnCtor = try registerNativeFunction(
            dynamicFnImpl,
            name: "Function",
            length: 1,
            isConstructor: true,
            constructor: dynamicFnImpl,
            prototype: functionProto
        )
        registerCtorProtoKind(fnCtor, kind: .function)
        try defineBuiltin(.object(functionProto), name: "constructor", value: fnCtor, attrs: .builtinMethod)
        try defineBuiltin(.object(globalObject), name: "Function", value: fnCtor, attrs: .builtinMethod)

        let dynamicGenFnImpl = makeDynamicFnImpl(prefix: "function*")
        let genFnCtor = try registerNativeFunction(
            dynamicGenFnImpl,
            name: "GeneratorFunction",
            length: 1,
            isConstructor: true,
            constructor: dynamicGenFnImpl,
            prototype: generatorFunctionProto
        )
        registerCtorProtoKind(genFnCtor, kind: .generatorFunction)
        setNativeFunctionProto(genFnCtor, proto: fnCtor)
        try defineBuiltin(.object(generatorFunctionProto), name: "constructor", value: genFnCtor, attrs: .builtinMeta)

        let dynamicAsyncFnImpl = makeDynamicFnImpl(prefix: "async function")
        let asyncFnCtor = try registerNativeFunction(
            dynamicAsyncFnImpl,
            name: "AsyncFunction",
            length: 1,
            isConstructor: true,
            constructor: dynamicAsyncFnImpl,
            prototype: asyncFunctionProto
        )
        registerCtorProtoKind(asyncFnCtor, kind: .asyncFunction)
        setNativeFunctionProto(asyncFnCtor, proto: fnCtor)
        try defineBuiltin(.object(asyncFunctionProto), name: "constructor", value: asyncFnCtor, attrs: .builtinMeta)

        let dynamicAsyncGenFnImpl = makeDynamicFnImpl(prefix: "async function*")
        let asyncGenFnCtor = try registerNativeFunction(
            dynamicAsyncGenFnImpl,
            name: "AsyncGeneratorFunction",
            length: 1,
            isConstructor: true,
            constructor: dynamicAsyncGenFnImpl,
            prototype: asyncGeneratorFunctionProto
        )
        registerCtorProtoKind(asyncGenFnCtor, kind: .asyncGeneratorFunction)
        setNativeFunctionProto(asyncGenFnCtor, proto: fnCtor)
        try defineBuiltin(.object(asyncGeneratorFunctionProto), name: "constructor", value: asyncGenFnCtor, attrs: .builtinMeta)
    }
}
