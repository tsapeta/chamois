import CChamoisABI
@_spi(ChamoisInternal) import ChamoisCore

extension DynamicCodeCompiler {
    /// The Chamois JavaScript compiler, for `JSVM.dynamicCodeCompiler` (`eval`, `Function`, and lazy dev functions).
    public static let javaScript = DynamicCodeCompiler(
        compileScript: { source, moduleName in
            try JSCompiler.compile(source, moduleName: moduleName)
        },
        compileEval: { source, moduleName, context in
            try JSCompiler.compileEval(source, moduleName: moduleName, context: context)
        },
        compileLazyFunction: { source, desc, name, moduleName in
            try JSCompiler.compileLazyFunction(source: source, desc: desc, name: name, moduleName: moduleName)
        }
    )
}

/// Pure-Swift ahead-of-time compiler lowering JS source -> verified `BytecodeModule`.
/// The names that each function uses from the code around it. `findCapturedNames` runs for each function and needs these names
/// for all functions in it, also for the functions in those. With the summaries it does not read the code of a function again
/// for each function around it.
// @ref LLP 0007#time-for-nested-code -- each function has one summary; the array of its body is the key and must stay alive
private final class NestedNameSummaries {
    struct Names {
        let params: [String]
        let restParam: String?
        /// The array of the syntax tree. It stays alive here, so no other array can get its address.
        let body: [Stmt]
        let used: [String]
        /// The names in `nestedMutated` and `mutatedIdents` of `findCapturedNames`.
        let written: [String]
        let mutated: [String]
    }
    private var names: [UnsafeRawPointer: Names] = [:]

    private static func address(_ body: [Stmt]) -> UnsafeRawPointer? {
        body.withUnsafeBufferPointer { $0.count == 0 ? nil : UnsafeRawPointer($0.baseAddress) }
    }
    func find(_ body: [Stmt], params: [String], restParam: String?) -> Names? {
        guard let address = Self.address(body), let found = names[address], found.body.count == body.count,
              found.params == params, found.restParam == restParam else { return nil }
        return found
    }
    func add(_ value: Names) {
        if let address = Self.address(value.body) { names[address] = value }
    }
}

public final class JSCompiler {
    private let nestedNameSummaries = NestedNameSummaries()
    /// The number of functions around a function from which `findCapturedNames` uses summaries. Each summary needs sets of its
    /// own, so they make the compile of usual code slower.
    private static let summaryDepth = 8
    private var functions: [FunctionBytecode] = []
    private var strings: [String] = []
    private var stringMap: [UTF8Key: UInt16] = [:]
    /// The strings of the literal buffers, whose entries have 29 bits for the index. `placeLiteralStrings` adds
    /// them to `strings` after the strings with 16-bit operands.
    private var literalStrings: [String] = []
    private var literalStringMap: [UTF8Key: UInt32] = [:]
    private var atoms: [String] = []
    private var atomMap: [UTF8Key: UInt16] = [:]
    private var literalObjects: [LiteralObjectDesc] = []
    private var literalArrays: [LiteralArrayDesc] = []
    private var literalObjEntries: [LiteralObjEntry] = []
    private var literalArrEntries: [UInt32] = []
    private var literalDoubles: [Double] = []
    private var litDoubleMap: [UInt64: UInt32] = [:]
    private struct LitObjKey: Hashable {
        let inlineCap: UInt8
        let entries: [LiteralObjEntry]
    }
    private struct LitArrKey: Hashable {
        let elemKind: UInt8
        let packedEntries: [UInt32]
        let doubleBits: [UInt64]
    }
    private var litObjMap: [LitObjKey: UInt16] = [:]
    private var litArrMap: [LitArrKey: UInt16] = [:]
    private var nextClassId: Int = 1
    var privateScopes: [[String: PrivateName]] = []
    private var currentModuleName: String = "<main>"
    /// The script's top-level lexical names (`let`, `const`, `class`), which __ch_script_init binds
    /// before any code of the script runs. A `typeof` of such a name that no inner scope binds is a
    /// plain global read (GET_GLOBAL, which throws in the TDZ as `typeof` must), not __ch_typeof_global.
    private var scriptLexNames: Set<String> = []
    /// Created on the thread that runs the compile.
    private let stackGuard: StackGuard
    /// When true, each statement starts with a debugger marker (`CH_OP_NOP` with operand
    /// `CH_NOP_STATEMENT`), so that a debugger can stop on a line and step by statement.
    /// The markers make the interpreter slower. Use them only for code that you debug.
    var emitDebugStatements = false
    /// When true, each function emits a cold `DebugScopeTable` (local registers + upvalue names)
    /// into `FunctionBytecode.debugLocals`. Enabled when `debugStatements` is true or a `debugger`
    /// statement is present; zero cost in production builds.
    var emitDebugLocals = false
    /// Parameter names that should be treated as `const` during `compileDebugEval`.
    private var debugEvalConstParams: Set<String> = []
    /// The text of which the functions keep parts (`FunctionBytecode.source`). Without it, they have no source text.
    var sourceText: SourceSlice.Text?
    /// Retained original source string when `lazy: true` defers top-level function bodies.
    private var lazySource: String? = nil
    private var hasLazyFunctions = false
    /// The byte offsets of functions that the lexer skipped, but that can use variables of the code around
    /// them. `compile` then parses the source again and keeps the bodies of these functions.
    private var undeferrableFunctions: Set<Int> = []

    public init() {
        stackGuard = StackGuard()
    }

    init(stackGuard: StackGuard) {
        self.stackGuard = stackGuard
    }

    /// - Parameter debugStatements: Emit a debugger marker at the start of each statement. A
    ///   debugger needs the markers for line breakpoints and statement steps. They make the
    ///   interpreter slower, so the default is `false`.
    /// - Parameter lazy: Skip lexing, parsing, and compiling top-level plain function bodies until
    ///   first invocation (ideal for large uncompiled dev bundles such as Metro `__d(...)` scripts).
    ///   Requires `JSVM.dynamicCodeCompiler = .javaScript` at runtime. Default is `false`.
    public static func compile(
        _ source: String,
        moduleName: String = "<main>",
        language: SourceLanguage = .javaScript,
        jsx: JSXOptions = .classic,
        debugStatements: Bool = false,
        lazy: Bool = false
    ) throws -> BytecodeModule {
        try CompileStack.run { stack in
            let isTS = language.isTypeScript
            let enableLazy = lazy && !isTS && !language.isJSX
            // @ref LLP 0007#lazy-dev-function-compilation -- the analyses must see each body that is not deferred
            // The byte offsets of the functions that the lexer must not skip.
            var eagerFunctions: Set<Int> = []
            while true {
                var parser: Parser
                if language.isJSX {
                    let effectiveJSX = JSXOptions.resolvingPragmas(in: source, defaults: jsx)
                    let stream = JSXTokenStream(source, isTypeScript: isTS)
                    parser = Parser(
                        jsxStream: stream,
                        isModule: false,
                        isTypeScript: isTS,
                        jsxOptions: effectiveJSX,
                        source: source,
                        stackGuard: stack
                    )
                } else {
                    var lexer = Lexer(source, isTypeScript: isTS, lazySkipFunctions: enableLazy, eagerFunctions: eagerFunctions, stackGuard: stack)
                    let tokens = try lexer.tokenize()
                    parser = Parser(tokens, isTypeScript: isTS, source: source, stackGuard: stack)
                }
                let stmts = try parser.parseProgram()
                let compiler = JSCompiler(stackGuard: stack)
                compiler.sourceText = SourceSlice.Text(parser.sourceText)
                compiler.emitDebugStatements = debugStatements
                compiler.emitDebugLocals = debugStatements || parser.sawDebuggerStmt
                if enableLazy {
                    compiler.lazySource = source
                }
                let result = Result { try compiler.compileProgram(stmts, moduleName: moduleName) }
                if compiler.undeferrableFunctions.isEmpty { return try result.get() }
                eagerFunctions.formUnion(compiler.undeferrableFunctions)
            }
        }
    }

    private static func sliceUTF8(_ source: String, start: Int, end: Int) -> String {
        if let sliced: String = source.utf8.withContiguousStorageIfAvailable({ buf in
            guard start >= 0, end >= start, end <= buf.count else { return "" }
            return String(decoding: UnsafeBufferPointer(rebasing: buf[start..<end]), as: UTF8.self)
        }) {
            return sliced
        }
        let bytes = Array(source.utf8)
        guard start >= 0, end >= start, end <= bytes.count else { return "" }
        return String(decoding: bytes[start..<end], as: UTF8.self)
    }

    /// Compiles a single deferred top-level function previously skipped during `compile(..., lazy: true)`.
    public static func compileLazyFunction(
        source: String,
        desc: LazyFunctionDesc,
        name: String,
        moduleName: String = "<lazy>"
    ) throws -> BytecodeModule {
        try CompileStack.run { stack in
            let fnSlice = sliceUTF8(source, start: Int(desc.fnByteStart), end: Int(desc.fnByteEnd))
            var lexer = Lexer(
                fnSlice,
                isTypeScript: desc.isTypeScript,
                lazySkipFunctions: false,
                initialLine: Int(desc.startLine),
                initialCol: Int(desc.startCol),
                stackGuard: stack
            )
            let tokens = try lexer.tokenize()
            var parser = Parser(tokens, isTypeScript: desc.isTypeScript, source: fnSlice, stackGuard: stack)
            parser.inStrictMode = desc.isStrictEnclosing
            let compiler = JSCompiler(stackGuard: stack)
            compiler.sourceText = SourceSlice.Text(parser.sourceText)
            compiler.currentModuleName = moduleName
            compiler.emitDebugStatements = desc.debugStatements
            compiler.emitDebugLocals = desc.debugStatements || parser.sawDebuggerStmt
            let entryId: Int
            if desc.isFuncDecl {
                let stmt = try parser.parseFuncDecl(isAsync: false)
                guard case .funcDecl(let fnName, let params, let formalLength, let restParam, let body, let isNonCtor, let hasNonSimple, let genKind, let typeHints, let source) = stmt else {
                    throw CompileError.codegenError("Expected function declaration for lazy compilation")
                }
                entryId = try compiler.compileFunction(
                    name: name.isEmpty ? fnName : name,
                    params: params,
                    formalLength: formalLength,
                    restParam: restParam,
                    body: body,
                    parent: nil,
                    isTopLevel: false,
                    isNonConstructor: isNonCtor,
                    hasNonSimpleParams: hasNonSimple,
                    generatorKind: genKind,
                    forceStrict: desc.isStrictEnclosing,
                    source: source,
                    typeHints: typeHints
                )
            } else {
                let expr = try parser.parseFuncExpr(isAsync: false)
                guard case .functionExpr(let fnName, let params, let formalLength, let restParam, let body, let isArrow, let isNonCtor, let isMethod, let hasExplicitName, let hasNonSimple, let genKind, let source, let typeHints) = expr else {
                    throw CompileError.codegenError("Expected function expression for lazy compilation")
                }
                let effectiveName = name.isEmpty ? (fnName ?? "<anonymous>") : name
                entryId = try compiler.compileFunction(
                    name: effectiveName,
                    params: params,
                    formalLength: formalLength,
                    restParam: restParam,
                    body: body,
                    parent: nil,
                    isTopLevel: false,
                    isArrow: isArrow,
                    isNonConstructor: isNonCtor,
                    hasNonSimpleParams: hasNonSimple,
                    generatorKind: genKind,
                    forceStrict: desc.isStrictEnclosing,
                    selfBindingName: (!isMethod && !isArrow && hasExplicitName) ? fnName : nil,
                    source: source,
                    typeHints: typeHints
                )
            }
            return try compiler.finishModule(entryId: entryId)
        }
    }

    public static func compileEval(
        _ source: String,
        moduleName: String = "<eval>",
        context: EvalCompileContext = EvalCompileContext(),
        language: SourceLanguage = .javaScript,
        jsx: JSXOptions = .classic
    ) throws -> BytecodeModule {
        try CompileStack.run { stack in
            let isTS = language.isTypeScript
            var parser: Parser
            if language.isJSX {
                let effectiveJSX = JSXOptions.resolvingPragmas(in: source, defaults: jsx)
                let stream = JSXTokenStream(source, isTypeScript: isTS)
                parser = Parser(
                    jsxStream: stream,
                    isModule: false,
                    isTypeScript: isTS,
                    jsxOptions: effectiveJSX,
                    source: source,
                    stackGuard: stack
                )
            } else {
                var lexer = Lexer(source, isTypeScript: isTS, stackGuard: stack)
                let tokens = try lexer.tokenize()
                parser = Parser(tokens, isTypeScript: isTS, source: source, stackGuard: stack)
            }
            let parseCtx = EvalParseContext(
                isStrict: context.isStrictCaller,
                allowSuperProp: context.allowSuperProp,
                allowSuperCall: context.allowSuperCall,
                allowNewTarget: context.allowNewTarget,
                inClassField: context.inClassField
            )
            let stmts = try parser.parseProgram(evalContext: parseCtx)
            let compiler = JSCompiler(stackGuard: stack)
            compiler.sourceText = SourceSlice.Text(parser.sourceText)
            return try compiler.compileEvalProgram(stmts, moduleName: moduleName, context: context)
        }
    }

    /// Compiles a debugger watch/console expression for `Debugger.evaluateOnCallFrame`.
    /// The returned module's entry function takes `paramNames` (in-scope locals and closure
    /// variables of the paused frame) and returns `[result, param0, param1, ...]` so the caller
    /// can read the completion value and write back any mutated non-const bindings.
    public static func compileDebugEval(
        _ expression: String,
        paramNames: [String],
        constParams: Set<String> = [],
        isStrict: Bool = false,
        moduleName: String = "<devtools>",
        language: SourceLanguage = .javaScript
    ) throws -> BytecodeModule {
        try CompileStack.run { stack in
            let isTS = language.isTypeScript
            func parseInput(_ text: String) throws -> [Stmt] {
                var lexer = Lexer(text, isTypeScript: isTS, stackGuard: stack)
                let tokens = try lexer.tokenize()
                var parser = Parser(tokens, isTypeScript: isTS, source: text, stackGuard: stack)
                parser.recordSourcePositions = false
                return try parser.parseProgram()
            }
            // Prefer parenthesized expression parse (handles `{ a: 1 }` object literals and
            // assignments like `x = 10` as expressions), falling back to full statement list.
            let stmts: [Stmt]
            if let exprStmts = try? parseInput("(\(expression))"),
               exprStmts.count == 1,
               case .expr = exprStmts[0] {
                stmts = exprStmts
            } else {
                stmts = try parseInput(expression)
            }
            let compiler = JSCompiler(stackGuard: stack)
            compiler.currentModuleName = moduleName
            compiler.debugEvalConstParams = constParams
            let entryId = try compiler.compileFunction(
                name: moduleName,
                params: paramNames,
                body: stmts,
                parent: nil,
                isTopLevel: false,
                forceStrict: isStrict,
                debugEvalWriteback: true
            )
            return try compiler.finishModule(entryId: entryId)
        }
    }

    /// Strings and atoms have 16-bit operands. Past 65,536 the ids wrap, and `finishModule`
    /// throws before anything uses them.
    private func internString(_ s: String) -> UInt16 {
        let key = UTF8Key(s)
        if let idx = stringMap[key] { return idx }
        let idx = UInt16(truncatingIfNeeded: strings.count)
        strings.append(s)
        stringMap[key] = idx
        return idx
    }

    private func internLiteralString(_ s: String) -> UInt32 {
        let key = UTF8Key(s)
        if let idx = literalStringMap[key] { return idx }
        let idx = UInt32(literalStrings.count)
        literalStrings.append(s)
        literalStringMap[key] = idx
        return idx
    }

    func internAtom(_ s: String) -> UInt16 {
        let key = UTF8Key(s)
        if let idx = atomMap[key] { return idx }
        let idx = UInt16(truncatingIfNeeded: atoms.count)
        atoms.append(s)
        atomMap[key] = idx
        return idx
    }

    func compileProgram(_ stmts: [Stmt], moduleName: String) throws -> BytecodeModule {
        self.currentModuleName = moduleName
        let entryId = try compileFunction(
            name: moduleName,
            params: [],
            body: stmts,
            parent: nil,
            isTopLevel: true
        )
        return try finishModule(entryId: entryId)
    }

    private func compileEvalProgram(
        _ stmts: [Stmt],
        moduleName: String,
        context: EvalCompileContext
    ) throws -> BytecodeModule {
        self.currentModuleName = moduleName
        let isEvalStrict = context.isStrictCaller || Self.hasUseStrictDirective(stmts)
        if !isEvalStrict && !context.forbiddenVarNames.isEmpty {
            for v in Self.collectHoistedVars(in: stmts) where !v.hasPrefix("__ch_") && !v.hasPrefix("$ch_") {
                if context.forbiddenVarNames.contains(v) {
                    throw CompileError.codegenError("SyntaxError: Identifier '\(v)' has already been declared")
                }
            }
            for stmt in stmts {
                if case .funcDecl(let fnName, _, _, _, _, _, _, _, _, _) = stmt,
                   !fnName.hasPrefix("__ch_") && !fnName.hasPrefix("$ch_") {
                    if context.forbiddenVarNames.contains(fnName) {
                        throw CompileError.codegenError("SyntaxError: Identifier '\(fnName)' has already been declared")
                    }
                }
            }
        }
        if !context.privateNames.isEmpty {
            var privMap: [String: PrivateName] = [:]
            for pName in context.privateNames {
                privMap[pName] = .dynamic(.member(.member(.identifier("__ch_eval_env"), "__priv"), pName))
            }
            privateScopes.append(privMap)
        }
        defer {
            if !context.privateNames.isEmpty {
                privateScopes.removeLast()
            }
        }
        let entryId = try compileFunction(
            name: moduleName,
            params: ["__ch_eval_env"],
            body: stmts,
            parent: nil,
            isTopLevel: false,
            forceStrict: isEvalStrict,
            homeObjectExpr: context.allowSuperProp ? .member(.identifier("__ch_eval_env"), "__home") : nil,
            evalContext: context
        )
        return try finishModule(entryId: entryId)
    }

    private func finishModule(entryId: Int) throws -> BytecodeModule {
        for (count, what) in [(strings.count, "strings outside of constant literals"), (atoms.count, "property names")] where count > 65_536 {
            throw CompileError.codegenError("The script has \(count) different \(what): the limit is 65,536")
        }
        placeLiteralStrings()
        let module = BytecodeModule(
            functions: try orderFunctionsByCreator(entryId: entryId),
            strings: strings,
            atoms: atoms,
            entryFunctionId: 0,
            literalObjects: literalObjects,
            literalArrays: literalArrays,
            literalObjEntries: literalObjEntries,
            literalArrEntries: literalArrEntries,
            literalDoubles: literalDoubles,
            lazySource: hasLazyFunctions ? lazySource : nil
        )
        for id in 0..<module.functions.count {
            try module.verifyFunction(id: id)
        }
        return module
    }

    /// Adds the strings that only literal buffers contain to the string table, and gives the entries of the buffers
    /// their final indexes.
    /// @ref LLP 0007#constant-literal-buffers -- only the strings of LOAD_STR and SWITCH_STR must have a 16-bit index
    private func placeLiteralStrings() {
        guard !literalStrings.isEmpty else { return }
        let indexes = literalStrings.map { string in
            if let index = stringMap[UTF8Key(string)] { return UInt32(index) }
            strings.append(string)
            return UInt32(strings.count - 1)
        }
        func place(_ packed: UInt32) -> UInt32 {
            packed & 7 == UInt32(CH_LIT_STR_IDX) ? (indexes[Int(packed >> 3)] << 3) | UInt32(CH_LIT_STR_IDX) : packed
        }
        for i in literalObjEntries.indices {
            literalObjEntries[i] = LiteralObjEntry(atomIdx: literalObjEntries[i].atomIdx, packed: place(literalObjEntries[i].packed))
        }
        for i in literalArrEntries.indices { literalArrEntries[i] = place(literalArrEntries[i]) }
    }

    /// Numbers the functions so that the functions each function creates (its closure targets)
    /// have adjacent ids, and sets every function's `closureBase` to the id of its first target.
    /// NEW_CLOSURE then finds its function at `closureBase + bx`, so a module can hold any number
    /// of functions while one function can create up to 65,536. The order is breadth-first from
    /// the entry function, which gets id 0. When a function is visited, its targets get the next
    /// ids, in closure-list order.
    private func orderFunctionsByCreator(entryId: Int) throws -> [FunctionBytecode] {
        let count = functions.count
        var newId = [Int](repeating: -1, count: count)
        var bases = [UInt32](repeating: 0, count: count)
        var order: [Int] = []
        order.reserveCapacity(count)
        // A function that no closure creates starts its own walk (the entry function first).
        for root in [entryId] + Array(0..<count) where newId[root] < 0 {
            newId[root] = order.count
            order.append(root)
            var head = order.count - 1
            while head < order.count {
                let creator = order[head]
                head += 1
                let targets = closureTargets[creator] ?? []
                guard !targets.isEmpty else { continue }
                bases[creator] = UInt32(order.count)
                for target in targets {
                    // The compiler creates each nested function from one place only.
                    guard newId[target] < 0 else {
                        throw CompileError.codegenError("Function '\(functions[target].name)' is created by more than one function")
                    }
                    newId[target] = order.count
                    order.append(target)
                }
            }
        }
        return order.map { functions[$0].withClosureBase(bases[$0]) }
    }

    // MARK: - Per-Function Codegen Context

    enum EvalVarMode {
        case none
        case globalSloppy
        case localSloppy
    }

    final class FuncBuilder {
        struct Local {
            let name: String
            let reg: UInt8
            let isBoxed: Bool
            let isConst: Bool
            let declKind: VarDeclKind
            let depth: Int
            var isUninitialized: Bool = false
            var withDepthAtDecl: Int = -1
            var evalVarDepthAtDecl: Int = -1
            var isSelfFnName: Bool = false
            var isSimpleCatchParam: Bool = false
            var isParam: Bool = false
            var isKnownPrimitive: Bool = false
            var debugLocalIdx: Int = -1
        }
        struct UpvalueRef {
            let name: String
            let fromParentLocalReg: UInt8?  // non-nil if captured directly from parent local
                                            // (both nil: a cell in the parent's environment array)
            let fromParentUpvalIdx: UInt8?  // non-nil if forwarded from parent upvalue
            let isBoxed: Bool               // false for read-only captures (stored directly in ChClosureCell!)
            let withDepthAtDecl: Int
            let evalVarDepthAtDecl: Int
            let isConst: Bool
            let isSelfFnName: Bool
        }
        struct LoopPatch {
            let isSwitch: Bool
            let isBlock: Bool
            let label: String?
            var iterReg: UInt8? = nil
            /// `for await`: the code that closes the iterator awaits the result of `return()`.
            var isAsyncIter = false
            /// Unique in the function (`StepState.ReturnKey`).
            var id = 0
            var breakJumps: [Int] = []
            var continueJumps: [Int] = []
        }
        /// A `try` whose handler is active in the code that the compiler emits now.
        struct TryContext {
            /// Unique in the function (`StepState.ReturnKey`).
            let id: Int
            let finallyBody: [Stmt]?
            /// Array destructuring: the iterator to close when `generator.return(v)` ends the
            /// pattern, and the register that is true when the iterator is done.
            let pendingIter: (iterReg: UInt8, doneReg: UInt8)?
            // The scope of the `try` statement. Each jump out of the `try` gets a copy of the
            // `finally` block, and the copy must see this scope and not the scope of the jump.
            let loopDepth: Int
            let localsCount: Int
            let scopeDepth: Int
            let localWithDepth: Int
            let activeLabels: Set<String>
            /// The handler is a `catch` or `finally` block, so script code runs after an exception.
            let hasScriptHandler: Bool
        }

        let name: String
        let parent: FuncBuilder?
        let isTopLevel: Bool
        var isStrict: Bool
        let isArrow: Bool
        let entryTotalWithDepth: Int
        var localWithDepth: Int = 0
        var totalWithDepth: Int { entryTotalWithDepth + localWithDepth }
        var hasActiveWith: Bool { totalWithDepth > 0 }
        let entryTotalEvalVarDepth: Int
        var localEvalVarDepth: Int = 0
        var totalEvalVarDepth: Int { entryTotalEvalVarDepth + localEvalVarDepth }
        var hasActiveEvar: Bool { totalEvalVarDepth > 0 }
        /// Set when the function, or a function in it, has a direct `eval`.
        var forceBoxAllLocals: Bool = false
        /// The number of functions around this function.
        var depth = 0
        /// Registers that closures captured directly (one entry per capture), in emission order.
        var capturedLocalRegs: [UInt8] = []
        var inParamEvalScope: Bool = false
        var hasParamBodySplit: Bool = false
        var inClassFieldScope: Bool = false
        var isDirectEval: Bool = false
        var evalVarMode: EvalVarMode = .none
        var evalNewTargetExpr: Expr? = nil
        var isEvalDerivedCtor: Bool = false
        var allowEvalSuperCall: Bool = false
        var evalIsGlobalVarEnv: Bool = false
        var currentEvarObjReg: UInt8? = nil
        var topLevelConsts: Set<String> = []
        var topLevelTdzNames: Set<String> = []
        var code: [UInt32] = []
        var consts: [Double] = []
        var constMap: [UInt64: UInt16] = [:]
        /// The functions that this function's NEW_CLOSURE instructions create, in first-use
        /// order. The BX operand of NEW_CLOSURE is an index into this list.
        var closureTargets: [Int] = []
        var closureIndex: [Int: Int] = [:]
        var numICs: UInt16 = 0
        var locals = LocalTable()
        var upvalues: [UpvalueRef] = []
        var trackDebugLocals: Bool = false
        var debugLocals: [DebugScopeTable.LocalEntry] = []
        var scopeDepth: Int = 0
        var nextReg: UInt8 = 0
        var maxRegs: UInt8 = 0
        /// Functions with more declarations than registers keep some of them as cells in an
        /// environment array: the register `envReg` holds the array, and `spillSlots` maps each
        /// spilled name to its slot. Nested functions capture these cells like any other
        /// boxed local, so only this function's own accesses go through the array.
        var envReg: UInt8? = nil
        var spillSlots: [String: Int] = [:]

        /// The environment array slot of a spilled binding: its local's register is `envReg`,
        /// which no other local uses.
        func spillSlot(of local: Local) -> Int? {
            guard let envReg, local.reg == envReg else { return nil }
            return spillSlots[local.name]
        }

        /// True when `local` lives directly in its own register `local.reg` (neither boxed nor spilled).
        func isDirectReg(_ local: Local) -> Bool {
            !local.isBoxed && spillSlot(of: local) == nil
        }

        /// Declares `name` as a spilled binding if `planSpill` chose it, and returns whether it did.
        @inline(never)
        func addSpilledLocal(_ name: String) -> Bool {
            guard let envReg, spillSlots[name] != nil, lookupLocal(name) == nil else { return false }
            let boxed = shouldBox(name) || trackDebugLocals
            addLocal(.init(name: name, reg: envReg, isBoxed: boxed, isConst: false, declKind: .varKind, depth: 0))
            return true
        }
        var loopStack: [LoopPatch] = []
        var tryStack: [TryContext] = []
        private var nextContextId = 1

        func pushLoop(_ loop: LoopPatch) {
            var loop = loop
            loop.id = nextContextId
            nextContextId += 1
            loopStack.append(loop)
        }

        /// Call it right after the ENTER_TRY instruction.
        func pushTry(finallyBody: [Stmt]? = nil, pendingIter: (iterReg: UInt8, doneReg: UInt8)? = nil, hasScriptHandler: Bool = false) {
            tryStack.append(TryContext(
                id: nextContextId, finallyBody: finallyBody, pendingIter: pendingIter,
                loopDepth: loopStack.count, localsCount: locals.count, scopeDepth: scopeDepth,
                localWithDepth: localWithDepth, activeLabels: activeLabels, hasScriptHandler: hasScriptHandler
            ))
            nextContextId += 1
            // The VM ignores a handler above this limit, so the code would not catch the error.
            if tryStack.count > Int(CH_MAX_TRY_DEPTH) && operandOverflow == nil {
                operandOverflow = "nested try blocks"
            }
        }
        var finallyCompStack: [(outer: UInt8, inner: UInt8)] = []
        var pendingLabel: String? = nil
        var activeLabels: Set<String> = []
        var capturedNames: Set<String>
        var selfBoundVarFuncs: Set<String> = []
        var derivedThisReg: UInt8? = nil
        var cachedThisReg: UInt8? = nil
        var derivedClassName: String? = nil
        var superClassExpr: Expr? = nil
        var homeObjectExpr: Expr? = nil
        /// Set while the compiler emits the step function of an async function or generator.
        var step: StepState? = nil
        /// This function has a step function that uses its parameters directly (`beginStep`).
        var sharesParamsWithStep = false
        /// Parameters of the outer function that `var` and function declarations of this step
        /// function name. They are not new variables.
        var sharedParams: Set<String> = []
        /// The body of an `async` function without `await`: `return` makes a promise.
        var returnsPromise = false
        var derivedFieldInitStmts: [Stmt] = []
        var currentClassCtorName: String? = nil

        init(name: String, parent: FuncBuilder?, isTopLevel: Bool, isStrict: Bool, isArrow: Bool, capturedNames: Set<String>) {
            self.name = name
            self.parent = parent
            self.isTopLevel = isTopLevel
            self.isStrict = isStrict
            self.isArrow = isArrow
            self.entryTotalWithDepth = parent?.totalWithDepth ?? 0
            self.entryTotalEvalVarDepth = parent?.totalEvalVarDepth ?? 0
            self.capturedNames = capturedNames
        }

        var hasEnclosingDirectEval: Bool {
            isDirectEval || (parent?.hasEnclosingDirectEval ?? false)
        }

#if DEBUG
        /// The names that nested functions refer to, from `findCapturedNames`.
        var nestedNames: Set<String> = []

        /// Whether the analysis knew that a nested function uses the local `name` of this function.
        func expectsCapture(of name: String, by nested: FuncBuilder) -> Bool {
            nestedNames.contains(name) || name.hasPrefix("__ch_") || name.hasPrefix("$ch_") || forceBoxAllLocals
                || ResumableFunctions.Kind(stepName: nested.name) != nil
        }
#endif

        func shouldBox(_ name: String) -> Bool {
            if capturedNames.contains(name) { return true }
            if name.hasPrefix("__ch_") || name.hasPrefix("$ch_") { return false }
            return forceBoxAllLocals
        }

        func evalNewTargetInScope() -> Expr? {
            if let e = evalNewTargetExpr { return e }
            if isArrow { return parent?.evalNewTargetInScope() }
            return nil
        }

        func isEvalDerivedCtorInScope() -> Bool {
            if isEvalDerivedCtor { return true }
            if isArrow { return parent?.isEvalDerivedCtorInScope() ?? false }
            return false
        }

        func allowEvalSuperCallInScope() -> Bool {
            if allowEvalSuperCall { return true }
            if isArrow { return parent?.allowEvalSuperCallInScope() ?? false }
            return false
        }

        func isInClassFieldInScope() -> Bool {
            if inClassFieldScope { return true }
            if isArrow { return parent?.isInClassFieldInScope() ?? false }
            return false
        }

        func hasNewTargetInScope() -> Bool {
            if isInClassFieldInScope() || evalNewTargetInScope() != nil { return true }
            if isTopLevel || isDirectEval { return false }
            if isArrow { return parent?.hasNewTargetInScope() ?? false }
            return true
        }

        func withMinDepth(for name: String) -> Int? {
            guard hasActiveWith else { return nil }
            if name.hasPrefix("__ch_") || name.hasPrefix("$ch_") { return nil }
            if let local = lookupLocal(name) {
                return local.withDepthAtDecl < totalWithDepth ? local.withDepthAtDecl : nil
            }
            if let uv = resolveUpvalue(name) {
                return uv.withDepthAtDecl < totalWithDepth ? uv.withDepthAtDecl : nil
            }
            return 0
        }

        func needsWithLookup(_ name: String) -> Bool {
            withMinDepth(for: name) != nil
        }

        func evarMinDepth(for name: String) -> Int? {
            guard hasActiveEvar else { return nil }
            if name.hasPrefix("__ch_") || name.hasPrefix("$ch_") { return nil }
            if let local = lookupLocal(name) {
                return local.evalVarDepthAtDecl < totalEvalVarDepth ? local.evalVarDepthAtDecl : nil
            }
            if let uv = resolveUpvalue(name) {
                return uv.evalVarDepthAtDecl < totalEvalVarDepth ? uv.evalVarDepthAtDecl : nil
            }
            return 0
        }

        func needsEvarLookup(_ name: String) -> Bool {
            evarMinDepth(for: name) != nil
        }

        func addLocal(_ local: Local) {
            var copy = local
            if copy.withDepthAtDecl == -1 {
                copy.withDepthAtDecl = totalWithDepth
            }
            if copy.evalVarDepthAtDecl == -1 {
                copy.evalVarDepthAtDecl = totalEvalVarDepth
            }
            if trackDebugLocals && !copy.name.isEmpty && (copy.name == "__ch_this" || (!copy.name.hasPrefix("__ch_") && !copy.name.hasPrefix("$ch_"))) {
                var flags: UInt8 = 0
                if copy.isBoxed { flags |= DebugScopeTable.flagBoxed }
                if copy.isConst { flags |= DebugScopeTable.flagConst }
                if copy.isParam { flags |= DebugScopeTable.flagParam }
                var spillIdx: UInt32 = 0
                if let slot = self.spillSlot(of: copy) {
                    flags |= DebugScopeTable.flagSpilled
                    spillIdx = UInt32(clamping: slot)
                }
                let startPc = UInt32(clamping: code.count)
                copy.debugLocalIdx = debugLocals.count
                debugLocals.append(DebugScopeTable.LocalEntry(
                    name: copy.name,
                    reg: copy.reg,
                    startPc: startPc,
                    endPc: UInt32.max,
                    flags: flags,
                    spillSlot: spillIdx
                ))
            }
            locals.append(copy)
        }

        func popLocals(to count: Int) {
            guard locals.count > count else { return }
            if trackDebugLocals {
                let endPc = UInt32(clamping: code.count)
                for i in count..<locals.count {
                    let idx = locals[i].debugLocalIdx
                    if idx >= 0 && idx < debugLocals.count && debugLocals[idx].endPc == UInt32.max {
                        debugLocals[idx].endPc = endPc
                    }
                }
            }
            locals.truncate(to: count)
        }

        func isTopLevelConst(_ name: String) -> Bool {
            var cur: FuncBuilder? = self
            while let p = cur?.parent { cur = p }
            return cur?.topLevelConsts.contains(name) ?? false
        }

        func allocReg() throws -> UInt8 {
            guard nextReg < 250 else {
                throw CompileError.codegenError("Register overflow in function '\(name)'")
            }
            let r = nextReg
            nextReg &+= 1
            if nextReg > maxRegs { maxRegs = nextReg }
            return r
        }

        func allocContiguous(_ count: Int) throws -> UInt8 {
            guard Int(nextReg) + count <= 250 else {
                throw CompileError.codegenError("Register overflow in function '\(name)'")
            }
            let base = nextReg
            nextReg &+= UInt8(count)
            if nextReg > maxRegs { maxRegs = nextReg }
            return base
        }

        /// Set when an operand of the function does not fit: more than 65,536 numeric constants,
        /// 65,535 inline caches, or 256 captured variables, or a jump longer than 32,767
        /// instructions. The value wraps, and the compiler throws when the function is finished.
        var operandOverflow: String? = nil

        func addConst(_ d: Double) -> UInt16 {
            let bits = d.bitPattern
            if let idx = constMap[bits] { return idx }
            if consts.count > Int(UInt16.max) { operandOverflow = "numeric constants" }
            let idx = UInt16(truncatingIfNeeded: consts.count)
            consts.append(d)
            constMap[bits] = idx
            return idx
        }

        func allocIC() -> UInt16 {
            if numICs == UInt16.max { operandOverflow = "property access sites" }
            let ic = numICs
            numICs &+= 1
            return ic
        }

        @discardableResult
        func emit(_ w: UInt32) -> Int {
            let pc = code.count
            code.append(w)
            return pc
        }

        /// The source positions of the statements, in ascending pc order (the code only grows).
        var positions: [SourcePositionTable.Entry] = []
        /// The position of a `Stmt.sourcePos` that waits for the statement after it.
        var pendingStatementPosition: (line: UInt32, column: UInt32)?

        /// Records that the code of the statement at `line:column` starts at the current pc.
        func notePosition(line: UInt32, column: UInt32) {
            let pc = UInt32(clamping: code.count)
            if let last = positions.last {
                if last.line == line && last.column == column { return }
                if last.pc == pc {
                    // The previous statement emitted no code.
                    positions[positions.count - 1] = .init(pc: pc, line: line, column: column)
                    return
                }
            }
            positions.append(.init(pc: pc, line: line, column: column))
        }

        func patchJump(at pc: Int, target: Int) {
            let rel = target - (pc + 1)
            if rel < Int(Int16.min) || rel > Int(Int16.max) { operandOverflow = "instructions in one jump" }
            let w = code[pc]
            let op = w & 0xff
            let a = (w >> 8) & 0xff
            let sbx = UInt32(UInt16(bitPattern: Int16(truncatingIfNeeded: rel)))
            code[pc] = op | (a << 8) | (sbx << 16)
        }

        func lookupLocal(_ name: String) -> Local? {
            locals.index(of: name).map { locals[$0] }
        }

        func lookupLocalIndexAtCurrentDepth(_ name: String) -> Int? {
            // Variables of inner scopes are gone, so the innermost one is the only candidate.
            locals.index(of: name).flatMap { locals[$0].depth == scopeDepth ? $0 : nil }
        }

        private func nextUpvalueIndex() -> UInt8 {
            if upvalues.count > Int(UInt8.max) { operandOverflow = "captured variables" }
            return UInt8(truncatingIfNeeded: upvalues.count)
        }

        func resolveUpvalue(_ name: String) -> (index: UInt8, isBoxed: Bool, withDepthAtDecl: Int, evalVarDepthAtDecl: Int, isConst: Bool, isSelfFnName: Bool)? {
            if let existing = upvalues.firstIndex(where: { $0.name == name }) {
                let u = upvalues[existing]
                return (UInt8(truncatingIfNeeded: existing), u.isBoxed, u.withDepthAtDecl, u.evalVarDepthAtDecl, u.isConst, u.isSelfFnName)
            }
            guard let parent else { return nil }
            if let pl = parent.lookupLocal(name) {
#if DEBUG
                assert(pl.isBoxed || parent.expectsCapture(of: name, by: self), "findCapturedNames did not find a use of '\(name)'")
#endif
                let idx = nextUpvalueIndex()
                upvalues.append(UpvalueRef(name: name, fromParentLocalReg: parent.spillSlot(of: pl) == nil ? pl.reg : nil, fromParentUpvalIdx: nil, isBoxed: pl.isBoxed, withDepthAtDecl: pl.withDepthAtDecl, evalVarDepthAtDecl: pl.evalVarDepthAtDecl, isConst: pl.isConst, isSelfFnName: pl.isSelfFnName))
                return (idx, pl.isBoxed, pl.withDepthAtDecl, pl.evalVarDepthAtDecl, pl.isConst, pl.isSelfFnName)
            }
            if let pu = parent.resolveUpvalue(name) {
                let idx = nextUpvalueIndex()
                upvalues.append(UpvalueRef(name: name, fromParentLocalReg: nil, fromParentUpvalIdx: pu.index, isBoxed: pu.isBoxed, withDepthAtDecl: pu.withDepthAtDecl, evalVarDepthAtDecl: pu.evalVarDepthAtDecl, isConst: pu.isConst, isSelfFnName: pu.isSelfFnName))
                return (idx, pu.isBoxed, pu.withDepthAtDecl, pu.evalVarDepthAtDecl, pu.isConst, pu.isSelfFnName)
            }
            return nil
        }
    }

    private static func isQualifyingSelfBoundFuncExpr(_ expr: Expr) -> Bool {
        if case .functionExpr(_, _, _, _, _, let isArrow, _, let isMethod, let hasExplicitName, _, let genKind, _, _) = expr {
            return !isArrow && !isMethod && !hasExplicitName && genKind == 0
        }
        return false
    }

    // Identify local `var`/`let`/`const` bindings in the current function that are assigned
    // exactly once to an unnamed plain `function(...) { ... }` expression, never mutated in any
    // nested function, never shadowed inside the current function, and executed at most once per
    // invocation (either outside loops or on a branch that unconditionally exits the function
    // without an enclosing `try`). Such functions can bind their own name via `CH_OP_LOAD_THIS (b=2)`
    // instead of boxing the outer variable in a `ChUpvalCell`.
    private static func findSelfBoundVarFuncs(in stmts: [Stmt], paramNames: Set<String>) -> Set<String> {
        var varDeclared: Set<String> = []
        var lexDeclCounts: [String: Int] = [:]
        var disqualified: Set<String> = paramNames
        disqualified.insert("eval")
        disqualified.insert("arguments")
        var writeCounts: [String: Int] = [:]
        var candidates: Set<String> = []
        var hasWithOrEval = false

        // Whether a statement always leaves the function, and whether it can have a `break` or `continue`. One pass over the
        // statement gives both, so that the time does not grow with the square of the depth of nested blocks.
        func exitOf(_ s: Stmt) -> (always: Bool, mayJump: Bool) {
            switch s {
            case .returnStmt, .throwStmt:
                return (true, false)
            case .breakStmt, .continueStmt:
                return (false, true)
            case .block(let bs), .seq(let bs):
                return exitOf(bs)
            case .ifStmt(_, let t, let e):
                let then = exitOf(t)
                let other: (always: Bool, mayJump: Bool) = e.map { exitOf($0) } ?? (false, false)
                return (then.always && other.always, then.mayJump || other.mayJump)
            case .labeled(_, let b), .withStmt(_, let b), .whileStmt(_, let b), .doWhileStmt(let b, _), .forStmt(_, _, _, let b),
                 .forInStmt(_, _, _, _, let b), .forOfStmt(_, _, _, _, let b), .forAwaitOfStmt(_, _, _, _, let b):
                return (false, exitOf(b).mayJump)
            case .switchStmt(_, let cases):
                return (false, cases.contains { exitOf($0.body).mayJump })
            case .tryCatch(let tb, _, let cb, let fb, _):
                return (false, exitOf(tb).mayJump || (cb.map { exitOf($0).mayJump } ?? false) || (fb.map { exitOf($0).mayJump } ?? false))
            default:
                return (false, false)
            }
        }
        func exitOf(_ list: [Stmt]) -> (always: Bool, mayJump: Bool) {
            var always = false, mayJump = false
            for s in list {
                let exit = exitOf(s)
                if exit.always && !mayJump { always = true }
                mayJump = mayJump || exit.mayJump
            }
            return (always, mayJump)
        }
        // The lists of statements around the current position, with the index of the current statement. Only an assignment
        // of a function in a loop needs to know if the code after it always leaves the function (`exits`).
        var lists: [(list: [Stmt], index: Int, after: Int)] = []
        let never = -1, always = -2
        func exits(_ after: Int) -> Bool {
            var after = after
            while after >= 0 {
                let (list, index, outer) = lists[after]
                for s in list[(index + 1)...] {
                    let exit = exitOf(s)
                    if exit.always { return true }
                    if exit.mayJump { return false }
                }
                after = outer
            }
            return after == always
        }
        // The code of nested functions, which matters only if there are candidates.
        var nestedBodies: [[Stmt]] = []
        var nestedExprs: [Expr] = []

        func markDisqualTarget(_ e: Expr) {
            switch e {
            case .identifier(let n): disqualified.insert(n)
            case .array(let xs): xs.forEach { markDisqualTarget($0) }
            case .object(let ps): ps.forEach { markDisqualTarget($0.1) }
            case .objectRich(let items):
                for it in items {
                    switch it {
                    case .staticProp(_, let v), .computedProp(_, let v), .spread(let v):
                        markDisqualTarget(v)
                    default: break
                    }
                }
            case .spread(let inner): markDisqualTarget(inner)
            case .assign(let subL, _, _): markDisqualTarget(subL)
            default: break
            }
        }

        // Scan nested function/class bodies only for mutations (any write to a name disqualifies it).
        func scanNestedExpr(_ e: Expr) {
            switch e {
            case .identifier: break
            case .array(let xs): xs.forEach { scanNestedExpr($0) }
            case .object(let ps): ps.forEach { scanNestedExpr($0.1) }
            case .objectRich(let items):
                for it in items {
                    switch it {
                    case .staticProp(_, let v), .setProto(let v), .spread(let v): scanNestedExpr(v)
                    case .computedProp(let k, let v), .getter(let k, let v), .setter(let k, let v):
                        scanNestedExpr(k); scanNestedExpr(v)
                    }
                }
            case .spread(let x), .unary(_, let x), .awaitExpr(let x), .member(let x, _),
                 .privateMember(let x, _), .privateIn(_, let x), .superIndex(let x):
                scanNestedExpr(x)
            case .yieldExpr(let x, _): if let x { scanNestedExpr(x) }
            case .binary(_, let l, let r), .index(let l, let r):
                scanNestedExpr(l); scanNestedExpr(r)
            case .ternary(let c, let t, let f):
                scanNestedExpr(c); scanNestedExpr(t); scanNestedExpr(f)
            case .assign(let l, _, let r):
                markDisqualTarget(l)
                scanNestedExpr(l); scanNestedExpr(r)
            case .update(_, _, let t):
                if case .identifier(let n) = t { disqualified.insert(n) }
                scanNestedExpr(t)
            case .optionalChain(let base, let ops):
                scanNestedExpr(base)
                for op in ops {
                    switch op {
                    case .member, .privateMember: break
                    case .index(let k, _): scanNestedExpr(k)
                    case .call(let args, _): args.forEach { scanNestedExpr($0) }
                    }
                }
            case .sequence(let es): es.forEach { scanNestedExpr($0) }
            case .call(let c, let args):
                if case .identifier("eval") = c { hasWithOrEval = true }
                scanNestedExpr(c); args.forEach { scanNestedExpr($0) }
            case .newExpr(let c, let args):
                scanNestedExpr(c); args.forEach { scanNestedExpr($0) }
            case .dynamicImport(let s, let o, _):
                scanNestedExpr(s); if let o { scanNestedExpr(o) }
            case .superCall(let args): args.forEach { scanNestedExpr($0) }
            case .functionExpr(_, _, _, _, let body, _, _, _, _, _, _, _, _):
                body.forEach { scanNestedStmt($0) }
            case .classExpr(_, let sc, let ctor, let methods, let fields, let sbs, _):
                if let sc { scanNestedExpr(sc) }
                ctor?.body.forEach { scanNestedStmt($0) }
                methods.forEach { m in
                    if let ke = m.keyExpr { scanNestedExpr(ke) }
                    m.body.forEach { scanNestedStmt($0) }
                }
                fields.forEach { f in
                    if let ke = f.keyExpr { scanNestedExpr(ke) }
                    if let ie = f.initExpr { scanNestedExpr(ie) }
                }
                sbs.forEach { b in b.forEach { scanNestedStmt($0) } }
            default: break
            }
        }

        func scanNestedStmt(_ s: Stmt) {
            switch s {
            case .expr(let e), .throwStmt(let e): scanNestedExpr(e)
            case .returnStmt(let e): if let e { scanNestedExpr(e) }
            case .varDecl(_, _, let initE): if let initE { scanNestedExpr(initE) }
            case .block(let bs), .seq(let bs): bs.forEach { scanNestedStmt($0) }
            case .labeled(_, let b): scanNestedStmt(b)
            case .ifStmt(let c, let t, let e):
                scanNestedExpr(c); scanNestedStmt(t); if let e { scanNestedStmt(e) }
            case .whileStmt(let c, let b), .doWhileStmt(let b, let c):
                scanNestedExpr(c); scanNestedStmt(b)
            case .switchStmt(let d, let cases):
                scanNestedExpr(d)
                for c in cases {
                    if let t = c.test { scanNestedExpr(t) }
                    c.body.forEach { scanNestedStmt($0) }
                }
            case .forStmt(let i, let c, let u, let b):
                if let i { scanNestedStmt(i) }
                if let c { scanNestedExpr(c) }
                if let u { scanNestedExpr(u) }
                scanNestedStmt(b)
            case .forInStmt(let isDecl, _, let target, let iterable, let b),
                 .forOfStmt(let isDecl, _, let target, let iterable, let b),
                 .forAwaitOfStmt(let isDecl, _, let target, let iterable, let b):
                if !isDecl { markDisqualTarget(target) }
                scanNestedExpr(target); scanNestedExpr(iterable); scanNestedStmt(b)
            case .tryCatch(let tb, _, let cb, let fb, _):
                tb.forEach { scanNestedStmt($0) }
                cb?.forEach { scanNestedStmt($0) }
                fb?.forEach { scanNestedStmt($0) }
            case .withStmt(let obj, let b):
                scanNestedExpr(obj); scanNestedStmt(b)
            case .funcDecl(_, _, _, _, let body, _, _, _, _, _):
                body.forEach { scanNestedStmt($0) }
            case .classDecl(_, let sc, let ctor, let methods, let fields, let sbs, _):
                if let sc { scanNestedExpr(sc) }
                ctor?.body.forEach { scanNestedStmt($0) }
                methods.forEach { m in
                    if let ke = m.keyExpr { scanNestedExpr(ke) }
                    m.body.forEach { scanNestedStmt($0) }
                }
                fields.forEach { f in
                    if let ke = f.keyExpr { scanNestedExpr(ke) }
                    if let ie = f.initExpr { scanNestedExpr(ie) }
                }
                sbs.forEach { b in b.forEach { scanNestedStmt($0) } }
            case .breakStmt, .continueStmt, .debuggerStmt, .sourcePos, .lazyBody: break
            }
        }

        func recordWrite(_ name: String, rhs: Expr, op: AssignOp, loopDepth: Int, tryDepth: Int, exitsAfter: Int) {
            let count = (writeCounts[name] ?? 0) + 1
            writeCounts[name] = count
            if count == 1 && op == .assign && !name.hasPrefix("__ch_") && !name.hasPrefix("$ch_") &&
               tryDepth == 0 && isQualifyingSelfBoundFuncExpr(rhs) &&
               (loopDepth == 0 || exits(exitsAfter)) {
                candidates.insert(name)
            } else {
                disqualified.insert(name)
            }
        }

        func visitExpr(_ e: Expr, loopDepth: Int, tryDepth: Int, exitsAfter: Int) {
            switch e {
            case .identifier: break
            case .array(let xs): xs.forEach { visitExpr($0, loopDepth: loopDepth, tryDepth: tryDepth, exitsAfter: never) }
            case .object(let ps): ps.forEach { visitExpr($0.1, loopDepth: loopDepth, tryDepth: tryDepth, exitsAfter: never) }
            case .objectRich(let items):
                for it in items {
                    switch it {
                    case .staticProp(_, let v), .setProto(let v), .spread(let v):
                        visitExpr(v, loopDepth: loopDepth, tryDepth: tryDepth, exitsAfter: never)
                    case .computedProp(let k, let v), .getter(let k, let v), .setter(let k, let v):
                        visitExpr(k, loopDepth: loopDepth, tryDepth: tryDepth, exitsAfter: never)
                        visitExpr(v, loopDepth: loopDepth, tryDepth: tryDepth, exitsAfter: never)
                    }
                }
            case .spread(let x), .unary(_, let x), .awaitExpr(let x), .member(let x, _),
                 .privateMember(let x, _), .privateIn(_, let x), .superIndex(let x):
                visitExpr(x, loopDepth: loopDepth, tryDepth: tryDepth, exitsAfter: never)
            case .yieldExpr(let x, _):
                if let x { visitExpr(x, loopDepth: loopDepth, tryDepth: tryDepth, exitsAfter: never) }
            case .binary(_, let l, let r), .index(let l, let r):
                visitExpr(l, loopDepth: loopDepth, tryDepth: tryDepth, exitsAfter: never)
                visitExpr(r, loopDepth: loopDepth, tryDepth: tryDepth, exitsAfter: never)
            case .ternary(let c, let t, let f):
                visitExpr(c, loopDepth: loopDepth, tryDepth: tryDepth, exitsAfter: never)
                visitExpr(t, loopDepth: loopDepth, tryDepth: tryDepth, exitsAfter: exitsAfter)
                visitExpr(f, loopDepth: loopDepth, tryDepth: tryDepth, exitsAfter: exitsAfter)
            case .assign(let l, let op, let r):
                if case .identifier(let n) = l {
                    recordWrite(n, rhs: r, op: op, loopDepth: loopDepth, tryDepth: tryDepth, exitsAfter: exitsAfter)
                } else {
                    markDisqualTarget(l)
                    visitExpr(l, loopDepth: loopDepth, tryDepth: tryDepth, exitsAfter: never)
                }
                visitExpr(r, loopDepth: loopDepth, tryDepth: tryDepth, exitsAfter: never)
            case .update(_, _, let t):
                if case .identifier(let n) = t { disqualified.insert(n) }
                visitExpr(t, loopDepth: loopDepth, tryDepth: tryDepth, exitsAfter: never)
            case .optionalChain(let base, let ops):
                visitExpr(base, loopDepth: loopDepth, tryDepth: tryDepth, exitsAfter: never)
                for op in ops {
                    switch op {
                    case .member, .privateMember: break
                    case .index(let k, _): visitExpr(k, loopDepth: loopDepth, tryDepth: tryDepth, exitsAfter: never)
                    case .call(let args, _): args.forEach { visitExpr($0, loopDepth: loopDepth, tryDepth: tryDepth, exitsAfter: never) }
                    }
                }
            case .sequence(let es):
                for sub in es { visitExpr(sub, loopDepth: loopDepth, tryDepth: tryDepth, exitsAfter: exitsAfter) }
            case .call(let c, let args):
                if case .identifier("eval") = c { hasWithOrEval = true }
                visitExpr(c, loopDepth: loopDepth, tryDepth: tryDepth, exitsAfter: never)
                args.forEach { visitExpr($0, loopDepth: loopDepth, tryDepth: tryDepth, exitsAfter: never) }
            case .newExpr(let c, let args):
                visitExpr(c, loopDepth: loopDepth, tryDepth: tryDepth, exitsAfter: never)
                args.forEach { visitExpr($0, loopDepth: loopDepth, tryDepth: tryDepth, exitsAfter: never) }
            case .dynamicImport(let s, let o, _):
                visitExpr(s, loopDepth: loopDepth, tryDepth: tryDepth, exitsAfter: never)
                if let o { visitExpr(o, loopDepth: loopDepth, tryDepth: tryDepth, exitsAfter: never) }
            case .superCall(let args):
                args.forEach { visitExpr($0, loopDepth: loopDepth, tryDepth: tryDepth, exitsAfter: never) }
            case .functionExpr(_, _, _, _, let body, _, _, _, _, _, _, _, _):
                nestedBodies.append(body)
            case .classExpr(_, let sc, let ctor, let methods, let fields, let sbs, _):
                if let sc { visitExpr(sc, loopDepth: loopDepth, tryDepth: tryDepth, exitsAfter: never) }
                if let ctor { nestedBodies.append(ctor.body) }
                methods.forEach { m in
                    if let ke = m.keyExpr { visitExpr(ke, loopDepth: loopDepth, tryDepth: tryDepth, exitsAfter: never) }
                    nestedBodies.append(m.body)
                }
                fields.forEach { f in
                    if let ke = f.keyExpr { visitExpr(ke, loopDepth: loopDepth, tryDepth: tryDepth, exitsAfter: never) }
                    if let ie = f.initExpr { nestedExprs.append(ie) }
                }
                nestedBodies.append(contentsOf: sbs)
            default: break
            }
        }

        func visitStmtList(_ list: [Stmt], loopDepth: Int, tryDepth: Int, exitsAfter: Int) {
            let position = lists.count
            lists.append((list, 0, exitsAfter))
            for (i, s) in list.enumerated() {
                lists[position].index = i
                visitStmt(s, loopDepth: loopDepth, tryDepth: tryDepth, exitsAfter: position)
            }
            lists.removeLast()
        }

        func visitStmt(_ s: Stmt, loopDepth: Int, tryDepth: Int, exitsAfter: Int) {
            switch s {
            case .expr(let e):
                visitExpr(e, loopDepth: loopDepth, tryDepth: tryDepth, exitsAfter: exitsAfter)
            case .varDecl(let kind, let name, let initE):
                if kind == .varKind {
                    varDeclared.insert(name)
                } else {
                    lexDeclCounts[name, default: 0] += 1
                    if kind.isUsing { disqualified.insert(name) }
                }
                if let initE {
                    recordWrite(name, rhs: initE, op: .assign, loopDepth: loopDepth, tryDepth: tryDepth, exitsAfter: exitsAfter)
                    visitExpr(initE, loopDepth: loopDepth, tryDepth: tryDepth, exitsAfter: never)
                } else if kind.isLexical {
                    writeCounts[name, default: 0] += 1
                    disqualified.insert(name)
                }
            case .block(let bs), .seq(let bs):
                visitStmtList(bs, loopDepth: loopDepth, tryDepth: tryDepth, exitsAfter: exitsAfter)
            case .labeled(_, let b):
                visitStmt(b, loopDepth: loopDepth, tryDepth: tryDepth, exitsAfter: never)
            case .ifStmt(let c, let t, let e):
                visitExpr(c, loopDepth: loopDepth, tryDepth: tryDepth, exitsAfter: never)
                visitStmt(t, loopDepth: loopDepth, tryDepth: tryDepth, exitsAfter: exitsAfter)
                if let e { visitStmt(e, loopDepth: loopDepth, tryDepth: tryDepth, exitsAfter: exitsAfter) }
            case .whileStmt(let c, let b):
                visitExpr(c, loopDepth: loopDepth + 1, tryDepth: tryDepth, exitsAfter: never)
                visitStmt(b, loopDepth: loopDepth + 1, tryDepth: tryDepth, exitsAfter: never)
            case .doWhileStmt(let b, let c):
                visitStmt(b, loopDepth: loopDepth + 1, tryDepth: tryDepth, exitsAfter: never)
                visitExpr(c, loopDepth: loopDepth + 1, tryDepth: tryDepth, exitsAfter: never)
            case .switchStmt(let d, let cases):
                visitExpr(d, loopDepth: loopDepth, tryDepth: tryDepth, exitsAfter: never)
                for c in cases {
                    if let t = c.test { visitExpr(t, loopDepth: loopDepth, tryDepth: tryDepth, exitsAfter: never) }
                    visitStmtList(c.body, loopDepth: loopDepth, tryDepth: tryDepth, exitsAfter: never)
                }
            case .forStmt(let i, let c, let u, let b):
                if let i { visitStmt(i, loopDepth: loopDepth, tryDepth: tryDepth, exitsAfter: never) }
                if let c { visitExpr(c, loopDepth: loopDepth + 1, tryDepth: tryDepth, exitsAfter: never) }
                if let u { visitExpr(u, loopDepth: loopDepth + 1, tryDepth: tryDepth, exitsAfter: never) }
                visitStmt(b, loopDepth: loopDepth + 1, tryDepth: tryDepth, exitsAfter: never)
            case .forInStmt(_, _, let target, let iterable, let b),
                 .forOfStmt(_, _, let target, let iterable, let b),
                 .forAwaitOfStmt(_, _, let target, let iterable, let b):
                markDisqualTarget(target)
                visitExpr(iterable, loopDepth: loopDepth, tryDepth: tryDepth, exitsAfter: never)
                visitStmt(b, loopDepth: loopDepth + 1, tryDepth: tryDepth, exitsAfter: never)
            case .returnStmt(let e):
                if let e { visitExpr(e, loopDepth: loopDepth, tryDepth: tryDepth, exitsAfter: tryDepth == 0 ? always : never) }
            case .throwStmt(let e):
                visitExpr(e, loopDepth: loopDepth, tryDepth: tryDepth, exitsAfter: tryDepth == 0 ? always : never)
            case .tryCatch(let tb, let catchVar, let cb, let fb, _):
                if let cv = catchVar { disqualified.insert(cv) }
                visitStmtList(tb, loopDepth: loopDepth, tryDepth: tryDepth + 1, exitsAfter: never)
                if let cb { visitStmtList(cb, loopDepth: loopDepth, tryDepth: tryDepth + 1, exitsAfter: never) }
                if let fb { visitStmtList(fb, loopDepth: loopDepth, tryDepth: tryDepth + 1, exitsAfter: never) }
            case .withStmt(let obj, let b):
                hasWithOrEval = true
                visitExpr(obj, loopDepth: loopDepth, tryDepth: tryDepth, exitsAfter: never)
                visitStmt(b, loopDepth: loopDepth, tryDepth: tryDepth, exitsAfter: never)
            case .funcDecl(let fname, _, _, _, let body, _, _, _, _, _):
                disqualified.insert(fname)
                nestedBodies.append(body)
            case .classDecl(let cname, let sc, let ctor, let methods, let fields, let sbs, _):
                disqualified.insert(cname)
                if let sc { visitExpr(sc, loopDepth: loopDepth, tryDepth: tryDepth, exitsAfter: never) }
                if let ctor { nestedBodies.append(ctor.body) }
                methods.forEach { m in
                    if let ke = m.keyExpr { visitExpr(ke, loopDepth: loopDepth, tryDepth: tryDepth, exitsAfter: never) }
                    nestedBodies.append(m.body)
                }
                fields.forEach { f in
                    if let ke = f.keyExpr { visitExpr(ke, loopDepth: loopDepth, tryDepth: tryDepth, exitsAfter: never) }
                    if let ie = f.initExpr { nestedExprs.append(ie) }
                }
                nestedBodies.append(contentsOf: sbs)
            case .breakStmt, .continueStmt, .debuggerStmt, .sourcePos: break
            case .lazyBody: hasWithOrEval = true
            }
        }

        visitStmtList(stmts, loopDepth: 0, tryDepth: 0, exitsAfter: always)
        candidates.subtract(disqualified)
        if hasWithOrEval || candidates.isEmpty { return [] }
        for body in nestedBodies { body.forEach { scanNestedStmt($0) } }
        nestedExprs.forEach { scanNestedExpr($0) }
        if hasWithOrEval { return [] }
        var result: Set<String> = []
        for name in candidates where !disqualified.contains(name) {
            let lexCount = lexDeclCounts[name] ?? 0
            if (varDeclared.contains(name) && lexCount == 0) || (!varDeclared.contains(name) && lexCount == 1) {
                result.insert(name)
            }
        }
        return result
    }

    // Collect identifiers that are BOTH referenced inside nested functions AND mutated anywhere,
    // so read-only captures (e.g. `min`, `max`, `shape`, `keys` in validators, and single
    // non-mutated hoisted helper functions) are stored directly in `ChClosureCell` slots
    // without `ChUpvalCell` heap allocation or `LOAD_CELL` indirection!
    // When `allowAfterLastWriteUnboxing` is true, also unbox variables that are never mutated
    // inside nested functions and never written after any closure capturing them can be created.
    private static func findCapturedNames(
        in stmts: [Stmt],
        paramNames: Set<String> = [],
        selfBoundVars: Set<String> = [],
        allowAfterLastWriteUnboxing: Bool = false,
        allowTwoPhaseHoistFuncs: Bool = false,
        summaries: NestedNameSummaries, usesSummaries: Bool
    ) -> (captured: Set<String>, nested: Set<String>) {
        var nestedIdents: Set<String> = []
        var mutatedIdents: Set<String> = []
        var nestedMutated: Set<String> = []
        var hasWithOrLazy = false
        // Loop head bindings whose writes in the loop head do not count as mutations (see the
        // `.forStmt` and `.forInStmt` / `.forOfStmt` cases).
        var perIterationWrites: Set<String> = []

        // @ref LLP 0007#captured-variables -- a name that a nested function declares is a different variable
        // The names that the nested functions and blocks around the current position declare, with the
        // number of these scopes. It is empty outside of nested functions.
        var hidden: [String: Int] = [:]
        var hiddenStack: [String] = []

        func hide(_ name: String) {
            hidden[name, default: 0] += 1
            hiddenStack.append(name)
        }

        func leaveScope(_ mark: Int) {
            while hiddenStack.count > mark {
                let name = hiddenStack.removeLast()
                if let n = hidden[name], n > 1 { hidden[name] = n - 1 } else { hidden[name] = nil }
            }
        }

        // The declarations of a block, the same as `preRegisterLexDecls` and `hoistBlockFuncDecls` find.
        func hideBlockDecls(_ list: [Stmt]) {
            for s in list {
                switch s {
                case .varDecl(let kind, let name, _): if kind.isLexical { hide(name) }
                case .classDecl(let name, _, _, _, _, _, _), .funcDecl(let name, _, _, _, _, _, _, _, _, _): hide(name)
                case .seq(let sub), .tryCatch(let sub, _, _, _, keepOuterScope: true): hideBlockDecls(sub)
                default: break
                }
            }
        }

        func scanBlock(_ list: [Stmt], inNested: Bool, catchVar: String? = nil, skipSelfBoundName: String?) {
            let mark = hiddenStack.count
            if inNested {
                if let catchVar { hide(catchVar) }
                hideBlockDecls(list)
            }
            list.forEach { scanStmt($0, inNested: inNested, skipSelfBoundName: skipSelfBoundName) }
            leaveScope(mark)
        }

        // The nested function around the current position.
        var outer: (params: [String], restParam: String?, body: [Stmt])?
        var usesSummaries = usesSummaries
        func scanNestedFunction(name: String? = nil, params: [String], restParam: String?, body: [Stmt], skipSelfBoundName: String?) {
            // The step function of an `async` function or generator uses the parameters of its outer function,
            // also when its body has a `var` with the same name (`beginStep`). So its names depend on the outer function.
            if let name, ResumableFunctions.Kind(stepName: name) != nil {
                let shared = (outer.map { Set($0.params).union($0.restParam.map { [$0] } ?? []) } ?? paramNames)
                    .union(collectHoistedVars(in: outer?.body ?? stmts)).union(["arguments"])
                scanFunctionCode(params: params, restParam: restParam, body: body, shared: shared, skipSelfBoundName: skipSelfBoundName)
                return
            }
            if body.isEmpty { return }
            let savedOuter = outer
            defer { outer = savedOuter }
            outer = (params, restParam, body)
            guard usesSummaries else {
                scanFunctionCode(params: params, restParam: restParam, body: body, shared: [], skipSelfBoundName: skipSelfBoundName)
                return
            }
            let names: NestedNameSummaries.Names
            if let known = summaries.find(body, params: params, restParam: restParam) {
                names = known
            } else {
                let saved = (nestedIdents, mutatedIdents, nestedMutated, hidden, hiddenStack, perIterationWrites)
                (nestedIdents, mutatedIdents, nestedMutated, hidden, hiddenStack, perIterationWrites) = ([], [], [], [:], [], [])
                scanFunctionCode(params: params, restParam: restParam, body: body, shared: [], skipSelfBoundName: nil)
                names = .init(params: params, restParam: restParam, body: body,
                              used: Array(nestedIdents), written: Array(nestedMutated), mutated: Array(mutatedIdents))
                (nestedIdents, mutatedIdents, nestedMutated, hidden, hiddenStack, perIterationWrites) = saved
                summaries.add(names)
            }
            for name in names.used where name != skipSelfBoundName && hidden[name] == nil { nestedIdents.insert(name) }
            for name in names.written where hidden[name] == nil { nestedMutated.insert(name) }
            for name in names.mutated where hidden[name] == nil { mutatedIdents.insert(name) }
        }
        func scanFunctionCode(params: [String], restParam: String?, body: [Stmt], shared: Set<String>, skipSelfBoundName: String?) {
            let mark = hiddenStack.count
            func hideFunctionDecls(_ list: [Stmt]) {
                let blockMark = hiddenStack.count
                for name in collectHoistedVars(in: list) { hide(name) }
                hideBlockDecls(list)
                guard !shared.isEmpty else { return }
                let names = hiddenStack[blockMark...].filter { !shared.contains($0) }
                leaveScope(blockMark)
                names.forEach(hide)
            }
            params.forEach(hide)
            if let restParam { hide(restParam) }
            // The default values of parameters do not see the declarations of the body.
            var rest = body[...]
            if let split = body.firstIndex(where: { if case .varDecl(.varKind, "__ch_param_body_split", nil) = $0 { return true } else { return false } }) {
                let preamble = Array(body[..<split])
                hideFunctionDecls(preamble)
                preamble.forEach { scanStmt($0, inNested: true, skipSelfBoundName: skipSelfBoundName) }
                rest = body[(split + 1)...]
            }
            hideFunctionDecls(Array(rest))
            rest.forEach { scanStmt($0, inNested: true, skipSelfBoundName: skipSelfBoundName) }
            leaveScope(mark)
        }

        func scanMethod(_ m: ClassMethod, skipSelfBoundName: String?) {
            scanNestedFunction(params: m.params, restParam: m.restParam, body: m.body, skipSelfBoundName: skipSelfBoundName)
        }

        func markAssignTarget(_ e: Expr, inNested: Bool) {
            switch e {
            case .identifier(let n):
                if hidden[n] != nil { return }
                if inNested { nestedMutated.insert(n) }
                if !perIterationWrites.contains(n) { mutatedIdents.insert(n) }
            case .array(let xs):
                for x in xs { markAssignTarget(x, inNested: inNested) }
            case .object(let ps):
                for (_, v) in ps { markAssignTarget(v, inNested: inNested) }
            case .objectRich(let items):
                for it in items {
                    switch it {
                    case .staticProp(_, let v), .computedProp(_, let v), .spread(let v):
                        markAssignTarget(v, inNested: inNested)
                    default:
                        break
                    }
                }
            case .spread(let inner):
                markAssignTarget(inner, inNested: inNested)
            case .assign(let subL, _, _):
                markAssignTarget(subL, inNested: inNested)
            default:
                break
            }
        }

        func scanExpr(_ e: Expr, inNested: Bool, skipSelfBoundName: String? = nil) {
            switch e {
            case .identifier(let s):
                if inNested && s != skipSelfBoundName && hidden[s] == nil { nestedIdents.insert(s) }
            case .array(let xs):
                xs.forEach { scanExpr($0, inNested: inNested, skipSelfBoundName: skipSelfBoundName) }
            case .object(let ps):
                ps.forEach { scanExpr($0.1, inNested: inNested, skipSelfBoundName: skipSelfBoundName) }
            case .objectRich(let items):
                for it in items {
                    switch it {
                    case .staticProp(_, let v), .setProto(let v):
                        scanExpr(v, inNested: inNested, skipSelfBoundName: skipSelfBoundName)
                    case .computedProp(let k, let v):
                        scanExpr(k, inNested: inNested, skipSelfBoundName: skipSelfBoundName)
                        scanExpr(v, inNested: inNested, skipSelfBoundName: skipSelfBoundName)
                    case .spread(let e):
                        scanExpr(e, inNested: inNested, skipSelfBoundName: skipSelfBoundName)
                    case .getter(let k, let f), .setter(let k, let f):
                        scanExpr(k, inNested: inNested, skipSelfBoundName: skipSelfBoundName)
                        scanExpr(f, inNested: inNested, skipSelfBoundName: skipSelfBoundName)
                    }
                }
            case .spread(let e):
                scanExpr(e, inNested: inNested, skipSelfBoundName: skipSelfBoundName)
            case .unary(_, let x), .awaitExpr(let x):
                scanExpr(x, inNested: inNested, skipSelfBoundName: skipSelfBoundName)
            case .yieldExpr(let x, _):
                if let x { scanExpr(x, inNested: inNested, skipSelfBoundName: skipSelfBoundName) }
            case .binary(_, let l, let r):
                scanExpr(l, inNested: inNested, skipSelfBoundName: skipSelfBoundName)
                scanExpr(r, inNested: inNested, skipSelfBoundName: skipSelfBoundName)
            case .ternary(let c, let t, let f):
                scanExpr(c, inNested: inNested, skipSelfBoundName: skipSelfBoundName)
                scanExpr(t, inNested: inNested, skipSelfBoundName: skipSelfBoundName)
                scanExpr(f, inNested: inNested, skipSelfBoundName: skipSelfBoundName)
            case .assign(let l, let op, let r):
                markAssignTarget(l, inNested: inNested)
                scanExpr(l, inNested: inNested, skipSelfBoundName: skipSelfBoundName)
                if !inNested, op == .assign, case .identifier(let n) = l,
                   selfBoundVars.contains(n), isQualifyingSelfBoundFuncExpr(r) {
                    scanExpr(r, inNested: false, skipSelfBoundName: n)
                } else {
                    scanExpr(r, inNested: inNested, skipSelfBoundName: skipSelfBoundName)
                }
            case .update(_, _, let t):
                if case .identifier(let n) = t, hidden[n] == nil {
                    if inNested { nestedMutated.insert(n) }
                    if !perIterationWrites.contains(n) { mutatedIdents.insert(n) }
                }
                scanExpr(t, inNested: inNested, skipSelfBoundName: skipSelfBoundName)
            case .member(let o, _), .privateMember(let o, _):
                scanExpr(o, inNested: inNested, skipSelfBoundName: skipSelfBoundName)
            case .privateIn(_, let o):
                scanExpr(o, inNested: inNested, skipSelfBoundName: skipSelfBoundName)
            case .index(let o, let k):
                scanExpr(o, inNested: inNested, skipSelfBoundName: skipSelfBoundName)
                scanExpr(k, inNested: inNested, skipSelfBoundName: skipSelfBoundName)
            case .optionalChain(let base, let ops):
                scanExpr(base, inNested: inNested, skipSelfBoundName: skipSelfBoundName)
                for op in ops {
                    switch op {
                    case .member, .privateMember: break
                    case .index(let k, _): scanExpr(k, inNested: inNested, skipSelfBoundName: skipSelfBoundName)
                    case .call(let args, _): args.forEach { scanExpr($0, inNested: inNested, skipSelfBoundName: skipSelfBoundName) }
                    }
                }
            case .superIndex(let k):
                scanExpr(k, inNested: inNested, skipSelfBoundName: skipSelfBoundName)
            case .sequence(let es):
                es.forEach { scanExpr($0, inNested: inNested, skipSelfBoundName: skipSelfBoundName) }
            case .call(let c, let args), .newExpr(let c, let args):
                scanExpr(c, inNested: inNested, skipSelfBoundName: skipSelfBoundName)
                args.forEach { scanExpr($0, inNested: inNested, skipSelfBoundName: skipSelfBoundName) }
            case .dynamicImport(let spec, let opt, _):
                scanExpr(spec, inNested: inNested, skipSelfBoundName: skipSelfBoundName)
                if let opt { scanExpr(opt, inNested: inNested, skipSelfBoundName: skipSelfBoundName) }
            case .superCall(let args):
                args.forEach { scanExpr($0, inNested: inNested, skipSelfBoundName: skipSelfBoundName) }
            case .functionExpr(let name, let params, _, let restParam, let body, _, _, _, _, _, _, _, _):
                scanNestedFunction(name: name, params: params, restParam: restParam, body: body, skipSelfBoundName: skipSelfBoundName)
            case .classExpr(_, let superClass, let ctor, let methods, let fields, let staticBlocks, _):
                if let superClass { scanExpr(superClass, inNested: inNested, skipSelfBoundName: skipSelfBoundName) }
                if let ctor { scanMethod(ctor, skipSelfBoundName: skipSelfBoundName) }
                methods.forEach { m in
                    if let ke = m.keyExpr { scanExpr(ke, inNested: inNested, skipSelfBoundName: skipSelfBoundName) }
                    scanMethod(m, skipSelfBoundName: skipSelfBoundName)
                }
                fields.forEach { f in
                    if let ke = f.keyExpr { scanExpr(ke, inNested: inNested, skipSelfBoundName: skipSelfBoundName) }
                    if let ie = f.initExpr { scanExpr(ie, inNested: true, skipSelfBoundName: skipSelfBoundName) }
                }
                staticBlocks.forEach { scanNestedFunction(params: [], restParam: nil, body: $0, skipSelfBoundName: skipSelfBoundName) }
            default:
                break
            }
        }

        func scanStmt(_ s: Stmt, inNested: Bool, skipSelfBoundName: String? = nil) {
            switch s {
            case .expr(let e): scanExpr(e, inNested: inNested, skipSelfBoundName: skipSelfBoundName)
            case .varDecl(let kind, let name, let initE):
                if kind == .varKind && initE != nil && hidden[name] == nil { mutatedIdents.insert(name) }
                // Scan the initializer BEFORE checking `nestedIdents.contains(name)` so a closure
                // created inside `name`'s own initializer (e.g. `const r = make(() => r)` or a
                // recursive arrow `const f = (n) => f(n - 1)`) boxes `name` in an UpvalCell rather
                // than capturing its pre-initialization TDZ/undefined register value.
                if let initE {
                    if !inNested, selfBoundVars.contains(name), isQualifyingSelfBoundFuncExpr(initE) {
                        scanExpr(initE, inNested: false, skipSelfBoundName: name)
                    } else {
                        scanExpr(initE, inNested: inNested, skipSelfBoundName: skipSelfBoundName)
                    }
                }
                if kind.isLexical && (!name.hasPrefix("__ch_") || name.hasPrefix("__ch_def")) && nestedIdents.contains(name) && hidden[name] == nil {
                    mutatedIdents.insert(name)
                }
            case .block(let bs):
                scanBlock(bs, inNested: inNested, skipSelfBoundName: skipSelfBoundName)
            case .seq(let bs):
                bs.forEach { scanStmt($0, inNested: inNested, skipSelfBoundName: skipSelfBoundName) }
            case .labeled(_, let body):
                scanStmt(body, inNested: inNested, skipSelfBoundName: skipSelfBoundName)
            case .ifStmt(let c, let t, let e):
                scanExpr(c, inNested: inNested, skipSelfBoundName: skipSelfBoundName)
                scanStmt(t, inNested: inNested, skipSelfBoundName: skipSelfBoundName)
                if let e { scanStmt(e, inNested: inNested, skipSelfBoundName: skipSelfBoundName) }
            case .whileStmt(let c, let b):
                scanExpr(c, inNested: inNested, skipSelfBoundName: skipSelfBoundName)
                scanStmt(b, inNested: inNested, skipSelfBoundName: skipSelfBoundName)
            case .doWhileStmt(let b, let c):
                scanStmt(b, inNested: inNested, skipSelfBoundName: skipSelfBoundName)
                scanExpr(c, inNested: inNested, skipSelfBoundName: skipSelfBoundName)
            case .switchStmt(let d, let cases):
                scanExpr(d, inNested: inNested, skipSelfBoundName: skipSelfBoundName)
                let mark = hiddenStack.count
                if inNested { for c in cases { hideBlockDecls(c.body) } }
                for c in cases {
                    if let t = c.test { scanExpr(t, inNested: inNested, skipSelfBoundName: skipSelfBoundName) }
                    c.body.forEach { scanStmt($0, inNested: inNested, skipSelfBoundName: skipSelfBoundName) }
                }
                leaveScope(mark)
            case .forStmt(let i, let c, let u, let b):
                // A `let` of the head that only the update expression writes keeps one value for
                // all of an iteration's body: CreatePerIterationEnvironment copies the binding
                // before the update, and the update writes the copy. Closures in the body can then
                // capture the value, with no cell per iteration. A closure in the head itself
                // can see the update's write, so its names keep the cell.
                var headLets: Set<String> = []
                if let i { collectLetNames(i, into: &headLets) }
                // The functions in the head are read two times. Without summaries, heads inside heads double the time at each level.
                let savedUse = usesSummaries
                if !headLets.isEmpty {
                    usesSummaries = true
                    headLets.subtract(namesInNestedFunctions {
                        if let i { scanStmt(i, inNested: false) }
                        if let c { scanExpr(c, inNested: false) }
                        if let u { scanExpr(u, inNested: false) }
                    })
                }
                let mark = hiddenStack.count
                if let i {
                    if inNested { hideBlockDecls([i]) }
                    scanStmt(i, inNested: inNested, skipSelfBoundName: skipSelfBoundName)
                }
                if let c { scanExpr(c, inNested: inNested, skipSelfBoundName: skipSelfBoundName) }
                if let u {
                    let saved = perIterationWrites
                    perIterationWrites.formUnion(headLets)
                    scanExpr(u, inNested: inNested, skipSelfBoundName: skipSelfBoundName)
                    perIterationWrites = saved
                }
                usesSummaries = savedUse
                scanStmt(b, inNested: inNested, skipSelfBoundName: skipSelfBoundName)
                leaveScope(mark)
            case .forInStmt(let isDecl, let declKind, let target, let iterable, let b),
                 .forOfStmt(let isDecl, let declKind, let target, let iterable, let b),
                 .forAwaitOfStmt(let isDecl, let declKind, let target, let iterable, let b):
                // `for (let/const x of ...)` writes a fresh binding at the start of each iteration,
                // before the body runs, so that write alone does not stop a by-value capture. A
                // closure in the iterable expression refers to the head's TDZ binding instead.
                let mark = hiddenStack.count
                scanExpr(iterable, inNested: inNested, skipSelfBoundName: skipSelfBoundName)
                if inNested, isDecl, declKind.isLexical, case .identifier(let n) = target { hide(n) }
                if case .identifier(let n) = target {
                    let fresh = isDecl && declKind.isLexical
                        && !namesInNestedFunctions { scanExpr(iterable, inNested: false) }.contains(n)
                    if !fresh && hidden[n] == nil {
                        if inNested { nestedMutated.insert(n) }
                        mutatedIdents.insert(n)
                    }
                } else if !isDecl {
                    markAssignTarget(target, inNested: inNested)
                }
                scanExpr(target, inNested: inNested, skipSelfBoundName: skipSelfBoundName)
                scanStmt(b, inNested: inNested, skipSelfBoundName: skipSelfBoundName)
                leaveScope(mark)
            case .returnStmt(let e):
                if let e { scanExpr(e, inNested: inNested, skipSelfBoundName: skipSelfBoundName) }
            case .throwStmt(let e):
                scanExpr(e, inNested: inNested, skipSelfBoundName: skipSelfBoundName)
            case .tryCatch(let tb, let catchVar, let cb, let fb, let keepOuterScope):
                if keepOuterScope {
                    (tb + (cb ?? []) + (fb ?? [])).forEach { scanStmt($0, inNested: inNested, skipSelfBoundName: skipSelfBoundName) }
                } else {
                    scanBlock(tb, inNested: inNested, skipSelfBoundName: skipSelfBoundName)
                    if let cb { scanBlock(cb, inNested: inNested, catchVar: catchVar, skipSelfBoundName: skipSelfBoundName) }
                    if let fb { scanBlock(fb, inNested: inNested, skipSelfBoundName: skipSelfBoundName) }
                }
            case .withStmt(let obj, let b):
                if !inNested { hasWithOrLazy = true }
                scanExpr(obj, inNested: inNested, skipSelfBoundName: skipSelfBoundName)
                scanStmt(b, inNested: inNested, skipSelfBoundName: skipSelfBoundName)
            case .funcDecl(let fname, let params, _, let restParam, let body, _, _, _, _, _):
                if hidden[fname] == nil { mutatedIdents.insert(fname) }
                scanNestedFunction(params: params, restParam: restParam, body: body, skipSelfBoundName: skipSelfBoundName)
            case .classDecl(let cname, let superClass, let ctor, let methods, let fields, let staticBlocks, _):
                if hidden[cname] == nil { mutatedIdents.insert(cname) }
                if let superClass { scanExpr(superClass, inNested: inNested, skipSelfBoundName: skipSelfBoundName) }
                if let ctor { scanMethod(ctor, skipSelfBoundName: skipSelfBoundName) }
                methods.forEach { m in
                    if let ke = m.keyExpr { scanExpr(ke, inNested: inNested, skipSelfBoundName: skipSelfBoundName) }
                    scanMethod(m, skipSelfBoundName: skipSelfBoundName)
                }
                fields.forEach { f in
                    if let ke = f.keyExpr { scanExpr(ke, inNested: inNested, skipSelfBoundName: skipSelfBoundName) }
                    if let ie = f.initExpr { scanExpr(ie, inNested: true, skipSelfBoundName: skipSelfBoundName) }
                }
                staticBlocks.forEach { scanNestedFunction(params: [], restParam: nil, body: $0, skipSelfBoundName: skipSelfBoundName) }
            case .lazyBody:
                if !inNested { hasWithOrLazy = true }
            case .breakStmt, .continueStmt, .debuggerStmt, .sourcePos:
                break
            }
        }

        // The names that nested functions in `scan` refer to. It leaves the analysis state as it was.
        func namesInNestedFunctions(_ scan: () -> Void) -> Set<String> {
            let savedNested = nestedIdents, savedMutated = mutatedIdents, savedNestedMut = nestedMutated
            nestedIdents = []
            scan()
            let names = nestedIdents
            nestedIdents = savedNested
            mutatedIdents = savedMutated
            nestedMutated = savedNestedMut
            return names
        }

        func collectLetNames(_ s: Stmt, into names: inout Set<String>) {
            switch s {
            case .varDecl(let kind, let name, _):
                if kind == .letKind { names.insert(name) }
            case .seq(let bs), .block(let bs):
                for b in bs { collectLetNames(b, into: &names) }
            default:
                break
            }
        }

        let hasParamSplit = stmts.contains {
            if case .varDecl(.varKind, "__ch_param_body_split", nil) = $0 { return true }
            return false
        }
        var seenTopFuncDecls: Set<String> = []
        // 1. Pre-scan direct top-level hoisted function declarations in exact hoisting order.
        // With two-phase hoisting (all direct `funcDecl` closures allocated before any upvalues
        // are populated), a top-level `funcDecl` that is declared once, does not shadow a parameter,
        // and is not reassigned elsewhere is initialized before every closure captures it, even for
        // self-recursive or mutually recursive functions, so it needs no UpvalCell.
        for s in stmts {
            if case .funcDecl(let fname, let params, _, let restParam, let body, _, _, _, _, _) = s {
                scanNestedFunction(params: params, restParam: restParam, body: body, skipSelfBoundName: nil)
                let canUnbox = !hasParamSplit
                    && !paramNames.contains(fname)
                    && seenTopFuncDecls.insert(fname).inserted
                    && (allowTwoPhaseHoistFuncs || !nestedIdents.contains(fname))
                if !canUnbox {
                    mutatedIdents.insert(fname)
                }
            }
        }
        // 2. Pre-scan nested hoisted function declarations inside blocks/control flow so lexical
        // bindings declared later in those scopes stay boxed.
        func prescanHoistedFuncs(_ list: [Stmt], skipTopFuncDecls: Bool) {
            func visit(_ s: Stmt) {
                switch s {
                case .funcDecl(let fname, let params, _, let restParam, let body, _, _, _, _, _):
                    if skipTopFuncDecls { return }
                    mutatedIdents.insert(fname)
                    scanNestedFunction(params: params, restParam: restParam, body: body, skipSelfBoundName: nil)
                case .block(let sub), .seq(let sub):
                    prescanHoistedFuncs(sub, skipTopFuncDecls: false)
                case .labeled(_, let body), .withStmt(_, let body):
                    visit(body)
                case .ifStmt(_, let t, let e):
                    visit(t)
                    if let e { visit(e) }
                case .whileStmt(_, let b), .doWhileStmt(let b, _):
                    visit(b)
                case .forStmt(_, _, _, let b), .forInStmt(_, _, _, _, let b),
                     .forOfStmt(_, _, _, _, let b), .forAwaitOfStmt(_, _, _, _, let b):
                    visit(b)
                case .switchStmt(_, let cases):
                    for c in cases { prescanHoistedFuncs(c.body, skipTopFuncDecls: false) }
                case .tryCatch(let tb, _, let cb, let fb, _):
                    prescanHoistedFuncs(tb, skipTopFuncDecls: false)
                    if let cb { prescanHoistedFuncs(cb, skipTopFuncDecls: false) }
                    if let fb { prescanHoistedFuncs(fb, skipTopFuncDecls: false) }
                default:
                    break
                }
            }
            for s in list { visit(s) }
        }
        prescanHoistedFuncs(stmts, skipTopFuncDecls: true)
        // Only the bodies of hoisted functions were scanned until here.
        let hoistedFuncReferenced = nestedIdents
        for s in stmts {
            if case .funcDecl = s { continue }
            scanStmt(s, inNested: false)
        }
        var captured = nestedIdents.intersection(mutatedIdents)
        if allowAfterLastWriteUnboxing && !hasWithOrLazy && !hasParamSplit && !captured.isEmpty {
            let candidates = captured.subtracting(nestedMutated).subtracting(hoistedFuncReferenced)
            if !candidates.isEmpty {
                let bad = mayWriteAfterCapture(in: stmts, candidates: candidates, selfBoundVars: selfBoundVars)
                captured.subtract(candidates.subtracting(bad))
            }
        }
        return (captured, nestedIdents)
    }

    // Conservative forward dataflow over the enclosing function's AST: returns the subset of
    // `candidates` that MAY be written after a closure/class capturing that identifier has been
    // created. Identifiers NOT in the returned set are immutable after their first capture and
    // can be captured by value in `ChClosureCell` slots without a `ChUpvalCell`.
    private static func mayWriteAfterCapture(
        in stmts: [Stmt],
        candidates: Set<String>,
        selfBoundVars: Set<String>
    ) -> Set<String> {
        var bad: Set<String> = []
        var loopRevisitBudget = 64

        func markWrite(_ name: String, state: Set<String>) {
            if candidates.contains(name) && state.contains(name) {
                bad.insert(name)
            }
        }

        func markTargetWrites(_ e: Expr, state: Set<String>) {
            switch e {
            case .identifier(let n): markWrite(n, state: state)
            case .array(let xs): xs.forEach { markTargetWrites($0, state: state) }
            case .object(let ps): ps.forEach { markTargetWrites($0.1, state: state) }
            case .objectRich(let items):
                for it in items {
                    switch it {
                    case .staticProp(_, let v), .computedProp(_, let v), .spread(let v):
                        markTargetWrites(v, state: state)
                    default: break
                    }
                }
            case .spread(let inner): markTargetWrites(inner, state: state)
            case .assign(let subL, _, _): markTargetWrites(subL, state: state)
            default: break
            }
        }

        func collectIdentsExpr(_ e: Expr, excluding: String?, into out: inout Set<String>) {
            switch e {
            case .identifier(let s):
                if s != excluding && candidates.contains(s) { out.insert(s) }
            case .array(let xs): xs.forEach { collectIdentsExpr($0, excluding: excluding, into: &out) }
            case .object(let ps): ps.forEach { collectIdentsExpr($0.1, excluding: excluding, into: &out) }
            case .objectRich(let items):
                for it in items {
                    switch it {
                    case .staticProp(_, let v), .setProto(let v), .spread(let v):
                        collectIdentsExpr(v, excluding: excluding, into: &out)
                    case .computedProp(let k, let v), .getter(let k, let v), .setter(let k, let v):
                        collectIdentsExpr(k, excluding: excluding, into: &out)
                        collectIdentsExpr(v, excluding: excluding, into: &out)
                    }
                }
            case .spread(let x), .unary(_, let x), .awaitExpr(let x), .member(let x, _),
                 .privateMember(let x, _), .privateIn(_, let x), .superIndex(let x), .update(_, _, let x):
                collectIdentsExpr(x, excluding: excluding, into: &out)
            case .yieldExpr(let x, _): if let x { collectIdentsExpr(x, excluding: excluding, into: &out) }
            case .binary(_, let l, let r), .index(let l, let r), .assign(let l, _, let r):
                collectIdentsExpr(l, excluding: excluding, into: &out)
                collectIdentsExpr(r, excluding: excluding, into: &out)
            case .ternary(let c, let t, let f):
                collectIdentsExpr(c, excluding: excluding, into: &out)
                collectIdentsExpr(t, excluding: excluding, into: &out)
                collectIdentsExpr(f, excluding: excluding, into: &out)
            case .optionalChain(let base, let ops):
                collectIdentsExpr(base, excluding: excluding, into: &out)
                for op in ops {
                    switch op {
                    case .member, .privateMember: break
                    case .index(let k, _): collectIdentsExpr(k, excluding: excluding, into: &out)
                    case .call(let args, _): args.forEach { collectIdentsExpr($0, excluding: excluding, into: &out) }
                    }
                }
            case .sequence(let es): es.forEach { collectIdentsExpr($0, excluding: excluding, into: &out) }
            case .call(let c, let args), .newExpr(let c, let args):
                collectIdentsExpr(c, excluding: excluding, into: &out)
                args.forEach { collectIdentsExpr($0, excluding: excluding, into: &out) }
            case .dynamicImport(let s, let o, _):
                collectIdentsExpr(s, excluding: excluding, into: &out)
                if let o { collectIdentsExpr(o, excluding: excluding, into: &out) }
            case .superCall(let args): args.forEach { collectIdentsExpr($0, excluding: excluding, into: &out) }
            case .functionExpr(_, _, _, _, let body, _, _, _, _, _, _, _, _):
                body.forEach { collectIdentsStmt($0, excluding: excluding, into: &out) }
            case .classExpr(_, let sc, let ctor, let methods, let fields, let sbs, _):
                if let sc { collectIdentsExpr(sc, excluding: excluding, into: &out) }
                ctor?.body.forEach { collectIdentsStmt($0, excluding: excluding, into: &out) }
                methods.forEach { m in
                    if let ke = m.keyExpr { collectIdentsExpr(ke, excluding: excluding, into: &out) }
                    m.body.forEach { collectIdentsStmt($0, excluding: excluding, into: &out) }
                }
                fields.forEach { f in
                    if let ke = f.keyExpr { collectIdentsExpr(ke, excluding: excluding, into: &out) }
                    if let ie = f.initExpr { collectIdentsExpr(ie, excluding: excluding, into: &out) }
                }
                sbs.forEach { b in b.forEach { collectIdentsStmt($0, excluding: excluding, into: &out) } }
            default: break
            }
        }

        func collectIdentsStmt(_ s: Stmt, excluding: String?, into out: inout Set<String>) {
            switch s {
            case .expr(let e), .throwStmt(let e): collectIdentsExpr(e, excluding: excluding, into: &out)
            case .returnStmt(let e): if let e { collectIdentsExpr(e, excluding: excluding, into: &out) }
            case .varDecl(_, _, let initE): if let initE { collectIdentsExpr(initE, excluding: excluding, into: &out) }
            case .block(let bs), .seq(let bs): bs.forEach { collectIdentsStmt($0, excluding: excluding, into: &out) }
            case .labeled(_, let b): collectIdentsStmt(b, excluding: excluding, into: &out)
            case .ifStmt(let c, let t, let e):
                collectIdentsExpr(c, excluding: excluding, into: &out)
                collectIdentsStmt(t, excluding: excluding, into: &out)
                if let e { collectIdentsStmt(e, excluding: excluding, into: &out) }
            case .whileStmt(let c, let b), .doWhileStmt(let b, let c):
                collectIdentsExpr(c, excluding: excluding, into: &out)
                collectIdentsStmt(b, excluding: excluding, into: &out)
            case .switchStmt(let d, let cases):
                collectIdentsExpr(d, excluding: excluding, into: &out)
                for c in cases {
                    if let t = c.test { collectIdentsExpr(t, excluding: excluding, into: &out) }
                    c.body.forEach { collectIdentsStmt($0, excluding: excluding, into: &out) }
                }
            case .forStmt(let i, let c, let u, let b):
                if let i { collectIdentsStmt(i, excluding: excluding, into: &out) }
                if let c { collectIdentsExpr(c, excluding: excluding, into: &out) }
                if let u { collectIdentsExpr(u, excluding: excluding, into: &out) }
                collectIdentsStmt(b, excluding: excluding, into: &out)
            case .forInStmt(_, _, let target, let iterable, let b),
                 .forOfStmt(_, _, let target, let iterable, let b),
                 .forAwaitOfStmt(_, _, let target, let iterable, let b):
                collectIdentsExpr(target, excluding: excluding, into: &out)
                collectIdentsExpr(iterable, excluding: excluding, into: &out)
                collectIdentsStmt(b, excluding: excluding, into: &out)
            case .tryCatch(let tb, _, let cb, let fb, _):
                tb.forEach { collectIdentsStmt($0, excluding: excluding, into: &out) }
                cb?.forEach { collectIdentsStmt($0, excluding: excluding, into: &out) }
                fb?.forEach { collectIdentsStmt($0, excluding: excluding, into: &out) }
            case .withStmt(let obj, let b):
                collectIdentsExpr(obj, excluding: excluding, into: &out)
                collectIdentsStmt(b, excluding: excluding, into: &out)
            case .funcDecl(_, _, _, _, let body, _, _, _, _, _):
                body.forEach { collectIdentsStmt($0, excluding: excluding, into: &out) }
            case .classDecl(_, let sc, let ctor, let methods, let fields, let sbs, _):
                if let sc { collectIdentsExpr(sc, excluding: excluding, into: &out) }
                ctor?.body.forEach { collectIdentsStmt($0, excluding: excluding, into: &out) }
                methods.forEach { m in
                    if let ke = m.keyExpr { collectIdentsExpr(ke, excluding: excluding, into: &out) }
                    m.body.forEach { collectIdentsStmt($0, excluding: excluding, into: &out) }
                }
                fields.forEach { f in
                    if let ke = f.keyExpr { collectIdentsExpr(ke, excluding: excluding, into: &out) }
                    if let ie = f.initExpr { collectIdentsExpr(ie, excluding: excluding, into: &out) }
                }
                sbs.forEach { b in b.forEach { collectIdentsStmt($0, excluding: excluding, into: &out) } }
            case .breakStmt, .continueStmt, .debuggerStmt, .sourcePos, .lazyBody: break
            }
        }

        // Collect all candidate names captured by any nested function/class inside `stmts` (for `try` throw edges).
        func collectAllCapturesInStmts(_ list: [Stmt], into out: inout Set<String>) {
            func scanE(_ e: Expr) {
                switch e {
                case .array(let xs): xs.forEach(scanE)
                case .object(let ps): ps.forEach { scanE($0.1) }
                case .objectRich(let items):
                    for it in items {
                        switch it {
                        case .staticProp(_, let v), .setProto(let v), .spread(let v): scanE(v)
                        case .computedProp(let k, let v), .getter(let k, let v), .setter(let k, let v): scanE(k); scanE(v)
                        }
                    }
                case .spread(let x), .unary(_, let x), .awaitExpr(let x), .member(let x, _),
                     .privateMember(let x, _), .privateIn(_, let x), .superIndex(let x), .update(_, _, let x): scanE(x)
                case .yieldExpr(let x, _): if let x { scanE(x) }
                case .binary(_, let l, let r), .index(let l, let r), .assign(let l, _, let r): scanE(l); scanE(r)
                case .ternary(let c, let t, let f): scanE(c); scanE(t); scanE(f)
                case .optionalChain(let b, let ops):
                    scanE(b)
                    for op in ops {
                        if case .index(let k, _) = op { scanE(k) }
                        else if case .call(let args, _) = op { args.forEach(scanE) }
                    }
                case .sequence(let es): es.forEach(scanE)
                case .call(let c, let args), .newExpr(let c, let args): scanE(c); args.forEach(scanE)
                case .dynamicImport(let s, let o, _): scanE(s); if let o { scanE(o) }
                case .superCall(let args): args.forEach(scanE)
                case .functionExpr(_, _, _, _, let body, _, _, _, _, _, _, _, _):
                    body.forEach { collectIdentsStmt($0, excluding: nil, into: &out) }
                case .classExpr(_, let sc, let ctor, let methods, let fields, let sbs, _):
                    if let sc { scanE(sc) }
                    ctor?.body.forEach { collectIdentsStmt($0, excluding: nil, into: &out) }
                    methods.forEach { m in
                        if let ke = m.keyExpr { scanE(ke) }
                        m.body.forEach { collectIdentsStmt($0, excluding: nil, into: &out) }
                    }
                    fields.forEach { f in
                        if let ke = f.keyExpr { scanE(ke) }
                        if let ie = f.initExpr { collectIdentsExpr(ie, excluding: nil, into: &out) }
                    }
                    sbs.forEach { b in b.forEach { collectIdentsStmt($0, excluding: nil, into: &out) } }
                default: break
                }
            }
            func scanS(_ s: Stmt) {
                switch s {
                case .expr(let e), .throwStmt(let e): scanE(e)
                case .returnStmt(let e): if let e { scanE(e) }
                case .varDecl(_, _, let ie): if let ie { scanE(ie) }
                case .block(let bs), .seq(let bs): bs.forEach(scanS)
                case .labeled(_, let b): scanS(b)
                case .ifStmt(let c, let t, let e): scanE(c); scanS(t); if let e { scanS(e) }
                case .whileStmt(let c, let b), .doWhileStmt(let b, let c): scanE(c); scanS(b)
                case .switchStmt(let d, let cases):
                    scanE(d)
                    for c in cases {
                        if let t = c.test { scanE(t) }
                        c.body.forEach(scanS)
                    }
                case .forStmt(let i, let c, let u, let b):
                    if let i { scanS(i) }; if let c { scanE(c) }; if let u { scanE(u) }; scanS(b)
                case .forInStmt(_, _, let t, let it, let b), .forOfStmt(_, _, let t, let it, let b), .forAwaitOfStmt(_, _, let t, let it, let b):
                    scanE(t); scanE(it); scanS(b)
                case .tryCatch(let tb, _, let cb, let fb, _):
                    tb.forEach(scanS); cb?.forEach(scanS); fb?.forEach(scanS)
                case .withStmt(let o, let b): scanE(o); scanS(b)
                case .funcDecl(_, _, _, _, let body, _, _, _, _, _):
                    body.forEach { collectIdentsStmt($0, excluding: nil, into: &out) }
                case .classDecl(_, let sc, let ctor, let methods, let fields, let sbs, _):
                    if let sc { scanE(sc) }
                    ctor?.body.forEach { collectIdentsStmt($0, excluding: nil, into: &out) }
                    methods.forEach { m in
                        if let ke = m.keyExpr { scanE(ke) }
                        m.body.forEach { collectIdentsStmt($0, excluding: nil, into: &out) }
                    }
                    fields.forEach { f in
                        if let ke = f.keyExpr { scanE(ke) }
                        if let ie = f.initExpr { collectIdentsExpr(ie, excluding: nil, into: &out) }
                    }
                    sbs.forEach { b in b.forEach { collectIdentsStmt($0, excluding: nil, into: &out) } }
                case .breakStmt, .continueStmt, .debuggerStmt, .sourcePos, .lazyBody: break
                }
            }
            list.forEach(scanS)
        }

        enum ControlKind {
            case loop
            case switchStmt
            case block
        }
        struct ControlCtx {
            let kind: ControlKind
            let labels: Set<String>
            var breakState: Set<String> = []
            var contState: Set<String> = []
            var canBreak: Bool = false
            var canCont: Bool = false
        }
        var controlStack: [ControlCtx] = []

        func visitExpr(_ e: Expr, state: inout Set<String>, selfBoundName: String? = nil) {
            switch e {
            case .identifier, .number, .bigInt, .string, .bool, .null, .undefined, .hole, .this, .newTarget, .importMeta, .superMember:
                break
            case .array(let xs): xs.forEach { visitExpr($0, state: &state) }
            case .object(let ps): ps.forEach { visitExpr($0.1, state: &state) }
            case .objectRich(let items):
                for it in items {
                    switch it {
                    case .staticProp(_, let v), .setProto(let v), .spread(let v): visitExpr(v, state: &state)
                    case .computedProp(let k, let v), .getter(let k, let v), .setter(let k, let v):
                        visitExpr(k, state: &state); visitExpr(v, state: &state)
                    }
                }
            case .spread(let x), .unary(_, let x), .awaitExpr(let x), .member(let x, _),
                 .privateMember(let x, _), .privateIn(_, let x), .superIndex(let x):
                visitExpr(x, state: &state)
            case .yieldExpr(let x, _): if let x { visitExpr(x, state: &state) }
            case .binary(_, let l, let r), .index(let l, let r):
                visitExpr(l, state: &state); visitExpr(r, state: &state)
            case .ternary(let c, let t, let f):
                visitExpr(c, state: &state)
                var s1 = state; visitExpr(t, state: &s1)
                var s2 = state; visitExpr(f, state: &s2)
                state = s1.union(s2)
            case .assign(let l, let op, let r):
                if case .identifier(let n) = l {
                    if op == .assign && selfBoundVars.contains(n) && isQualifyingSelfBoundFuncExpr(r) {
                        visitExpr(r, state: &state, selfBoundName: n)
                    } else {
                        visitExpr(r, state: &state)
                    }
                    markWrite(n, state: state)
                } else {
                    visitExpr(l, state: &state)
                    visitExpr(r, state: &state)
                    markTargetWrites(l, state: state)
                }
            case .update(_, _, let t):
                visitExpr(t, state: &state)
                if case .identifier(let n) = t { markWrite(n, state: state) }
            case .optionalChain(let base, let ops):
                visitExpr(base, state: &state)
                for op in ops {
                    switch op {
                    case .member, .privateMember: break
                    case .index(let k, _): visitExpr(k, state: &state)
                    case .call(let args, _): args.forEach { visitExpr($0, state: &state) }
                    }
                }
            case .sequence(let es): es.forEach { visitExpr($0, state: &state) }
            case .call(let c, let args), .newExpr(let c, let args):
                visitExpr(c, state: &state)
                args.forEach { visitExpr($0, state: &state) }
            case .dynamicImport(let s, let o, _):
                visitExpr(s, state: &state); if let o { visitExpr(o, state: &state) }
            case .superCall(let args): args.forEach { visitExpr($0, state: &state) }
            case .functionExpr(_, _, _, _, let body, _, _, _, _, _, _, _, _):
                body.forEach { collectIdentsStmt($0, excluding: selfBoundName, into: &state) }
            case .classExpr(_, let sc, let ctor, let methods, let fields, let sbs, _):
                if let sc { visitExpr(sc, state: &state) }
                ctor?.body.forEach { collectIdentsStmt($0, excluding: nil, into: &state) }
                methods.forEach { m in
                    if let ke = m.keyExpr { visitExpr(ke, state: &state) }
                    m.body.forEach { collectIdentsStmt($0, excluding: nil, into: &state) }
                }
                fields.forEach { f in
                    if let ke = f.keyExpr { visitExpr(ke, state: &state) }
                    if let ie = f.initExpr { collectIdentsExpr(ie, excluding: nil, into: &state) }
                }
                sbs.forEach { b in b.forEach { collectIdentsStmt($0, excluding: nil, into: &state) } }
            }
        }

        // Returns `true` if control CANNOT fall through normally to the next statement.
        func visitStmtList(_ list: [Stmt], state: inout Set<String>) -> Bool {
            for s in list {
                if visitStmt(s, state: &state) { return true }
            }
            return false
        }

        func visitStmt(_ s: Stmt, state: inout Set<String>, labels: Set<String> = []) -> Bool {
            switch s {
            case .expr(let e):
                visitExpr(e, state: &state)
                return false
            case .varDecl(let kind, let name, let initE):
                if let initE {
                    if selfBoundVars.contains(name) && isQualifyingSelfBoundFuncExpr(initE) {
                        visitExpr(initE, state: &state, selfBoundName: name)
                    } else {
                        visitExpr(initE, state: &state)
                    }
                    markWrite(name, state: state)
                } else if kind.isLexical {
                    markWrite(name, state: state)
                }
                return false
            case .block(let bs), .seq(let bs):
                if !labels.isEmpty {
                    controlStack.append(ControlCtx(kind: .block, labels: labels))
                    var bodyState = state
                    let bodyExits = visitStmtList(bs, state: &bodyState)
                    let ctx = controlStack.removeLast()
                    if bodyExits && !ctx.canBreak {
                        return true
                    }
                    var exitState: Set<String> = bodyExits ? [] : bodyState
                    if ctx.canBreak { exitState.formUnion(ctx.breakState) }
                    state = exitState
                    return false
                }
                return visitStmtList(bs, state: &state)
            case .labeled(let lbl, let body):
                var accLabels = labels
                accLabels.insert(lbl)
                var cur = body
                while case .labeled(let nextLbl, let nextBody) = cur {
                    accLabels.insert(nextLbl)
                    cur = nextBody
                }
                switch cur {
                case .whileStmt, .doWhileStmt, .forStmt, .forInStmt, .forOfStmt, .forAwaitOfStmt, .switchStmt, .block, .seq:
                    return visitStmt(cur, state: &state, labels: accLabels)
                default:
                    controlStack.append(ControlCtx(kind: .block, labels: accLabels))
                    var bodyState = state
                    let bodyExits = visitStmt(cur, state: &bodyState)
                    let ctx = controlStack.removeLast()
                    if bodyExits && !ctx.canBreak {
                        return true
                    }
                    var exitState: Set<String> = bodyExits ? [] : bodyState
                    if ctx.canBreak { exitState.formUnion(ctx.breakState) }
                    state = exitState
                    return false
                }
            case .ifStmt(let c, let t, let e):
                visitExpr(c, state: &state)
                var sT = state
                let tExits = visitStmt(t, state: &sT)
                var sE = state
                let eExits = e.map { visitStmt($0, state: &sE) } ?? false
                if tExits && eExits {
                    return true
                } else if tExits {
                    state = sE
                    return false
                } else if eExits {
                    state = sT
                    return false
                } else {
                    state = sT.union(sE)
                    return false
                }
            case .whileStmt(let c, let b):
                let entryState = state
                var condState = entryState
                visitExpr(c, state: &condState)
                var exitState = condState
                controlStack.append(ControlCtx(kind: .loop, labels: labels))
                var bodyState = condState
                let bodyExits = visitStmt(b, state: &bodyState)
                let ctx1 = controlStack.removeLast()
                if ctx1.canBreak { exitState.formUnion(ctx1.breakState) }
                var backState: Set<String> = []
                if !bodyExits { backState.formUnion(bodyState) }
                if ctx1.canCont { backState.formUnion(ctx1.contState) }
                if !backState.isSubset(of: entryState) {
                    if loopRevisitBudget > 0 {
                        loopRevisitBudget -= 1
                        var condState2 = entryState.union(backState)
                        visitExpr(c, state: &condState2)
                        exitState.formUnion(condState2)
                        controlStack.append(ControlCtx(kind: .loop, labels: labels))
                        var bodyState2 = condState2
                        _ = visitStmt(b, state: &bodyState2)
                        let ctx2 = controlStack.removeLast()
                        if ctx2.canBreak { exitState.formUnion(ctx2.breakState) }
                    } else {
                        bad.formUnion(candidates)
                    }
                }
                state = exitState
                return false
            case .doWhileStmt(let b, let c):
                let entryState = state
                controlStack.append(ControlCtx(kind: .loop, labels: labels))
                var bodyState = entryState
                let bodyExits = visitStmt(b, state: &bodyState)
                let ctx1 = controlStack.removeLast()
                var exitState: Set<String> = ctx1.canBreak ? ctx1.breakState : []
                var condIn: Set<String> = []
                if !bodyExits { condIn.formUnion(bodyState) }
                if ctx1.canCont { condIn.formUnion(ctx1.contState) }
                let reachesCond = !bodyExits || ctx1.canCont
                if reachesCond {
                    visitExpr(c, state: &condIn)
                    exitState.formUnion(condIn)
                    if !condIn.isSubset(of: entryState) {
                        if loopRevisitBudget > 0 {
                            loopRevisitBudget -= 1
                            controlStack.append(ControlCtx(kind: .loop, labels: labels))
                            var bodyState2 = entryState.union(condIn)
                            let bodyExits2 = visitStmt(b, state: &bodyState2)
                            let ctx2 = controlStack.removeLast()
                            if ctx2.canBreak { exitState.formUnion(ctx2.breakState) }
                            var condIn2: Set<String> = []
                            if !bodyExits2 { condIn2.formUnion(bodyState2) }
                            if ctx2.canCont { condIn2.formUnion(ctx2.contState) }
                            if !bodyExits2 || ctx2.canCont {
                                visitExpr(c, state: &condIn2)
                                exitState.formUnion(condIn2)
                            }
                        } else {
                            bad.formUnion(candidates)
                        }
                    }
                }
                state = exitState
                return !reachesCond && !ctx1.canBreak
            case .forStmt(let initS, let c, let u, let b):
                if let initS { _ = visitStmt(initS, state: &state) }
                let entryState = state
                var condState = entryState
                if let c { visitExpr(c, state: &condState) }
                var exitState = condState
                controlStack.append(ControlCtx(kind: .loop, labels: labels))
                var bodyState = condState
                let bodyExits = visitStmt(b, state: &bodyState)
                let ctx1 = controlStack.removeLast()
                if ctx1.canBreak { exitState.formUnion(ctx1.breakState) }
                var backState: Set<String> = []
                if !bodyExits { backState.formUnion(bodyState) }
                if ctx1.canCont { backState.formUnion(ctx1.contState) }
                let reachesBack = !bodyExits || ctx1.canCont
                if reachesBack, let u {
                    visitExpr(u, state: &backState)
                }
                if reachesBack && !backState.isSubset(of: entryState) {
                    if loopRevisitBudget > 0 {
                        loopRevisitBudget -= 1
                        var condState2 = entryState.union(backState)
                        if let c { visitExpr(c, state: &condState2) }
                        exitState.formUnion(condState2)
                        controlStack.append(ControlCtx(kind: .loop, labels: labels))
                        var bodyState2 = condState2
                        let bodyExits2 = visitStmt(b, state: &bodyState2)
                        let ctx2 = controlStack.removeLast()
                        if ctx2.canBreak { exitState.formUnion(ctx2.breakState) }
                        var backState2: Set<String> = []
                        if !bodyExits2 { backState2.formUnion(bodyState2) }
                        if ctx2.canCont { backState2.formUnion(ctx2.contState) }
                        if (!bodyExits2 || ctx2.canCont), let u {
                            visitExpr(u, state: &backState2)
                        }
                    } else {
                        bad.formUnion(candidates)
                    }
                }
                state = exitState
                return false
            case .forInStmt(_, _, let target, let iterable, let b),
                 .forOfStmt(_, _, let target, let iterable, let b),
                 .forAwaitOfStmt(_, _, let target, let iterable, let b):
                visitExpr(iterable, state: &state)
                let entryState = state
                var exitState = entryState
                var iterState = entryState
                visitExpr(target, state: &iterState)
                markTargetWrites(target, state: iterState)
                controlStack.append(ControlCtx(kind: .loop, labels: labels))
                var bodyState = iterState
                let bodyExits = visitStmt(b, state: &bodyState)
                let ctx1 = controlStack.removeLast()
                if ctx1.canBreak { exitState.formUnion(ctx1.breakState) }
                var backState: Set<String> = []
                if !bodyExits { backState.formUnion(bodyState) }
                if ctx1.canCont { backState.formUnion(ctx1.contState) }
                exitState.formUnion(backState)
                if !backState.isSubset(of: entryState) {
                    if loopRevisitBudget > 0 {
                        loopRevisitBudget -= 1
                        var iterState2 = entryState.union(backState)
                        visitExpr(target, state: &iterState2)
                        markTargetWrites(target, state: iterState2)
                        controlStack.append(ControlCtx(kind: .loop, labels: labels))
                        var bodyState2 = iterState2
                        _ = visitStmt(b, state: &bodyState2)
                        let ctx2 = controlStack.removeLast()
                        if ctx2.canBreak { exitState.formUnion(ctx2.breakState) }
                        exitState.formUnion(bodyState2)
                    } else {
                        bad.formUnion(candidates)
                    }
                }
                state = exitState
                return false
            case .switchStmt(let d, let cases):
                visitExpr(d, state: &state)
                let baseState = state
                // Evaluate all `case` tests in source order; `default` is entered only after all tests fail.
                var testState = baseState
                var testStates: [Set<String>] = []
                testStates.reserveCapacity(cases.count)
                var hasDefault = false
                for c in cases {
                    if let t = c.test {
                        visitExpr(t, state: &testState)
                    } else {
                        hasDefault = true
                    }
                    testStates.append(testState)
                }
                let afterAllTests = testState
                controlStack.append(ControlCtx(kind: .switchStmt, labels: labels))
                var fallthroughState = baseState
                var prevFellThrough = false
                for (ci, c) in cases.enumerated() {
                    let entryForCase = (c.test == nil) ? afterAllTests : testStates[ci]
                    var caseState = prevFellThrough ? fallthroughState.union(entryForCase) : entryForCase
                    let exits = visitStmtList(c.body, state: &caseState)
                    fallthroughState = caseState
                    prevFellThrough = !exits
                }
                let ctx = controlStack.removeLast()
                var exitState: Set<String> = hasDefault ? [] : afterAllTests
                if ctx.canBreak { exitState.formUnion(ctx.breakState) }
                if prevFellThrough { exitState.formUnion(fallthroughState) }
                state = exitState
                return hasDefault && !ctx.canBreak && !prevFellThrough
            case .breakStmt(let lbl):
                if let lbl {
                    var matched = false
                    for i in stride(from: controlStack.count - 1, through: 0, by: -1) {
                        if controlStack[i].labels.contains(lbl) {
                            controlStack[i].canBreak = true
                            controlStack[i].breakState.formUnion(state)
                            matched = true
                            break
                        }
                    }
                    if !matched {
                        for i in 0..<controlStack.count {
                            controlStack[i].canBreak = true
                            controlStack[i].breakState.formUnion(state)
                        }
                    }
                } else {
                    for i in stride(from: controlStack.count - 1, through: 0, by: -1) {
                        if controlStack[i].kind == .loop || controlStack[i].kind == .switchStmt {
                            controlStack[i].canBreak = true
                            controlStack[i].breakState.formUnion(state)
                            break
                        }
                    }
                }
                return true
            case .continueStmt(let lbl):
                if let lbl {
                    var matched = false
                    for i in stride(from: controlStack.count - 1, through: 0, by: -1) {
                        if controlStack[i].kind == .loop && controlStack[i].labels.contains(lbl) {
                            controlStack[i].canCont = true
                            controlStack[i].contState.formUnion(state)
                            matched = true
                            break
                        }
                    }
                    if !matched {
                        for i in 0..<controlStack.count where controlStack[i].kind == .loop {
                            controlStack[i].canCont = true
                            controlStack[i].contState.formUnion(state)
                        }
                    }
                } else {
                    for i in stride(from: controlStack.count - 1, through: 0, by: -1) {
                        if controlStack[i].kind == .loop {
                            controlStack[i].canCont = true
                            controlStack[i].contState.formUnion(state)
                            break
                        }
                    }
                }
                return true
            case .returnStmt(let e):
                if let e { visitExpr(e, state: &state) }
                return true
            case .throwStmt(let e):
                visitExpr(e, state: &state)
                return true
            case .tryCatch(let tb, _, let cb, let fb, _):
                var sTry = state
                let tbExits = visitStmtList(tb, state: &sTry)
                var sThrow = state
                collectAllCapturesInStmts(tb, into: &sThrow)
                var sAfterTryCatch: Set<String> = tbExits ? [] : sTry
                var cbExits = false
                if let cb {
                    var sCatch = sThrow
                    cbExits = visitStmtList(cb, state: &sCatch)
                    if !cbExits { sAfterTryCatch.formUnion(sCatch) }
                    if fb != nil {
                        collectAllCapturesInStmts(cb, into: &sThrow)
                    }
                }
                var sFin = sAfterTryCatch.union(sThrow)
                var fbExits = false
                if let fb {
                    fbExits = visitStmtList(fb, state: &sFin)
                    // `finally` executes on abrupt `break`/`continue` from `try`/`catch` before
                    // control reaches the target loop/switch/label; propagate its captures there.
                    var fbCaptures: Set<String> = []
                    collectAllCapturesInStmts(fb, into: &fbCaptures)
                    if !fbCaptures.isEmpty {
                        for i in 0..<controlStack.count {
                            if controlStack[i].canBreak {
                                controlStack[i].breakState.formUnion(fbCaptures)
                            }
                            if controlStack[i].canCont {
                                controlStack[i].contState.formUnion(fbCaptures)
                            }
                        }
                    }
                }
                state = fb != nil ? sFin : sAfterTryCatch
                return fbExits || (tbExits && (cb == nil || cbExits))
            case .withStmt:
                bad.formUnion(candidates)
                return false
            case .funcDecl:
                return false
            case .classDecl(let cname, let sc, let ctor, let methods, let fields, let sbs, _):
                if let sc { visitExpr(sc, state: &state) }
                ctor?.body.forEach { collectIdentsStmt($0, excluding: nil, into: &state) }
                methods.forEach { m in
                    if let ke = m.keyExpr { visitExpr(ke, state: &state) }
                    m.body.forEach { collectIdentsStmt($0, excluding: nil, into: &state) }
                }
                fields.forEach { f in
                    if let ke = f.keyExpr { visitExpr(ke, state: &state) }
                    if let ie = f.initExpr { collectIdentsExpr(ie, excluding: nil, into: &state) }
                }
                sbs.forEach { b in b.forEach { collectIdentsStmt($0, excluding: nil, into: &state) } }
                markWrite(cname, state: state)
                return false
            case .debuggerStmt, .sourcePos:
                return false
            case .lazyBody:
                bad.formUnion(candidates)
                return false
            }
        }

        var initialState: Set<String> = []
        _ = visitStmtList(stmts, state: &initialState)
        return bad
    }

    static func usesArguments(in stmts: [Stmt]) -> Bool {
        func scanExpr(_ e: Expr) -> Bool {
            switch e {
            case .identifier(let s): return s == "arguments"
            case .array(let xs): return xs.contains(where: scanExpr)
            case .object(let ps): return ps.contains(where: { scanExpr($0.1) })
            case .objectRich(let items):
                return items.contains { it in
                    switch it {
                    case .staticProp(_, let v), .setProto(let v): return scanExpr(v)
                    case .computedProp(let k, let v): return scanExpr(k) || scanExpr(v)
                    case .spread(let e): return scanExpr(e)
                    case .getter(let k, let f), .setter(let k, let f): return scanExpr(k) || scanExpr(f)
                    }
                }
            case .spread(let e): return scanExpr(e)
            case .unary(_, let x), .awaitExpr(let x): return scanExpr(x)
            case .yieldExpr(let x, _): return x.map { scanExpr($0) } ?? false
            case .binary(_, let l, let r): return scanExpr(l) || scanExpr(r)
            case .ternary(let c, let t, let f): return scanExpr(c) || scanExpr(t) || scanExpr(f)
            case .assign(let l, _, let r): return scanExpr(l) || scanExpr(r)
            case .update(_, _, let t): return scanExpr(t)
            case .member(let o, _), .privateMember(let o, _), .privateIn(_, let o): return scanExpr(o)
            case .index(let o, let k): return scanExpr(o) || scanExpr(k)
            case .superIndex(let k): return scanExpr(k)
            case .optionalChain(let base, let ops):
                if scanExpr(base) { return true }
                for op in ops {
                    switch op {
                    case .member, .privateMember: break
                    case .index(let k, _): if scanExpr(k) { return true }
                    case .call(let args, _): if args.contains(where: scanExpr) { return true }
                    }
                }
                return false
            case .sequence(let es): return es.contains(where: scanExpr)
            case .call(let c, let args):
                if case .identifier("eval") = c { return true }
                return scanExpr(c) || args.contains(where: scanExpr)
            case .newExpr(let c, let args):
                return scanExpr(c) || args.contains(where: scanExpr)
            case .dynamicImport(let spec, let opt, _):
                return scanExpr(spec) || (opt.map(scanExpr) ?? false)
            case .superCall(let args): return args.contains(where: scanExpr)
            case .functionExpr(_, _, _, _, let body, let isArrow, _, _, _, _, _, _, _):
                return isArrow ? body.contains(where: scanStmt) : false
            case .classExpr(_, let superClass, _, let methods, let fields, _, _):
                if let superClass, scanExpr(superClass) { return true }
                if methods.contains(where: { $0.keyExpr.map(scanExpr) ?? false }) { return true }
                return fields.contains(where: { $0.keyExpr.map(scanExpr) ?? false })
            default:
                return false
            }
        }
        func scanStmt(_ s: Stmt) -> Bool {
            switch s {
            case .expr(let e): return scanExpr(e)
            case .varDecl(_, _, let initE): return initE.map(scanExpr) ?? false
            case .block(let bs), .seq(let bs): return bs.contains(where: scanStmt)
            case .labeled(_, let body): return scanStmt(body)
            case .ifStmt(let c, let t, let e):
                return scanExpr(c) || scanStmt(t) || (e.map(scanStmt) ?? false)
            case .whileStmt(let c, let b): return scanExpr(c) || scanStmt(b)
            case .doWhileStmt(let b, let c): return scanStmt(b) || scanExpr(c)
            case .switchStmt(let d, let cases):
                if scanExpr(d) { return true }
                for c in cases {
                    if let t = c.test, scanExpr(t) { return true }
                    if c.body.contains(where: scanStmt) { return true }
                }
                return false
            case .forStmt(let i, let c, let u, let b):
                return (i.map(scanStmt) ?? false) || (c.map(scanExpr) ?? false) || (u.map(scanExpr) ?? false) || scanStmt(b)
            case .forInStmt(_, _, let target, let iterable, let b),
                 .forOfStmt(_, _, let target, let iterable, let b),
                 .forAwaitOfStmt(_, _, let target, let iterable, let b):
                return scanExpr(target) || scanExpr(iterable) || scanStmt(b)
            case .returnStmt(let e): return e.map(scanExpr) ?? false
            case .throwStmt(let e): return scanExpr(e)
            case .tryCatch(let tb, _, let cb, let fb, _):
                return tb.contains(where: scanStmt) || (cb?.contains(where: scanStmt) ?? false) || (fb?.contains(where: scanStmt) ?? false)
            case .withStmt(let obj, let b):
                return scanExpr(obj) || scanStmt(b)
            case .classDecl(_, let superClass, _, let methods, let fields, _, _):
                if let superClass, scanExpr(superClass) { return true }
                if methods.contains(where: { $0.keyExpr.map(scanExpr) ?? false }) { return true }
                return fields.contains(where: { $0.keyExpr.map(scanExpr) ?? false })
            case .funcDecl, .breakStmt, .continueStmt, .debuggerStmt, .sourcePos, .lazyBody:
                return false
            }
        }
        return stmts.contains(where: scanStmt)
    }

    /// The name that stack traces and profiles show for a function. The step function of an async
    /// function or generator (ResumableFunctions.swift) gets the name of the user's function that it
    /// implements, which is always its parent. Script code cannot read the name of a step function.
    private static func traceName(_ name: String, parent: FuncBuilder?) -> String {
        guard ResumableFunctions.Kind(stepName: name) != nil else { return name }
        guard let parent, !parent.isTopLevel, parent.name != "<anonymous>" else { return "" }
        return parent.name
    }

    private static func hasUseStrictDirective(_ stmts: [Stmt]) -> Bool {
        for s in stmts {
            if case .sourcePos = s { continue }
            if case .expr(.string(let str)) = s {
                if str == "use strict" { return true }
                continue
            }
            break
        }
        return false
    }

    private static func isSyntheticScopeMarker(_ name: String) -> Bool {
        switch name {
        case "__ch_param_body_split", "__ch_param_scope_start", "__ch_param_scope_end",
             "__ch_field_scope_start", "__ch_field_scope_end":
            return true
        default:
            return false
        }
    }

    static func collectHoistedVars(in stmts: [Stmt]) -> [String] {
        var result: [String] = []
        var seen: Set<String> = []
        func visit(_ s: Stmt) {
            switch s {
            case .varDecl(let kind, let name, _):
                if kind == .varKind && !isSyntheticScopeMarker(name) {
                    if seen.insert(name).inserted { result.append(name) }
                }
            case .block(let bs), .seq(let bs):
                for b in bs { visit(b) }
            case .labeled(_, let body):
                visit(body)
            case .ifStmt(_, let t, let e):
                visit(t)
                if let e { visit(e) }
            case .whileStmt(_, let b), .doWhileStmt(let b, _):
                visit(b)
            case .switchStmt(_, let cases):
                for c in cases {
                    for b in c.body { visit(b) }
                }
            case .forStmt(let initS, _, _, let b):
                if let initS { visit(initS) }
                visit(b)
            case .forInStmt(let isDecl, let kind, let target, _, let b),
                 .forOfStmt(let isDecl, let kind, let target, _, let b),
                 .forAwaitOfStmt(let isDecl, let kind, let target, _, let b):
                if isDecl && kind == .varKind, case .identifier(let name) = target, !name.hasPrefix("__ch_") {
                    if seen.insert(name).inserted { result.append(name) }
                }
                visit(b)
            case .tryCatch(let tb, _, let cb, let fb, _):
                for x in tb { visit(x) }
                if let cb { for x in cb { visit(x) } }
                if let fb { for x in fb { visit(x) } }
            case .withStmt(_, let b):
                visit(b)
            case .funcDecl, .classDecl, .expr, .returnStmt, .throwStmt, .breakStmt, .continueStmt, .debuggerStmt, .sourcePos, .lazyBody:
                break
            }
        }
        for s in stmts { visit(s) }
        return result
    }

    private static func usesThisInArrow(in stmts: [Stmt]) -> Bool {
        func scanExpr(_ e: Expr, inArrow: Bool) -> Bool {
            switch e {
            case .this, .superMember, .superIndex, .superCall, .newTarget:
                return inArrow
            case .array(let xs):
                return xs.contains { scanExpr($0, inArrow: inArrow) }
            case .object(let ps):
                return ps.contains { scanExpr($0.1, inArrow: inArrow) }
            case .objectRich(let items):
                return items.contains { it in
                    switch it {
                    case .staticProp(_, let v), .setProto(let v): return scanExpr(v, inArrow: inArrow)
                    case .computedProp(let k, let v): return scanExpr(k, inArrow: inArrow) || scanExpr(v, inArrow: inArrow)
                    case .spread(let e): return scanExpr(e, inArrow: inArrow)
                    case .getter(let k, let f), .setter(let k, let f): return scanExpr(k, inArrow: inArrow) || scanExpr(f, inArrow: inArrow)
                    }
                }
            case .spread(let e), .unary(_, let e), .awaitExpr(let e), .update(_, _, let e), .member(let e, _), .privateMember(let e, _), .privateIn(_, let e):
                return scanExpr(e, inArrow: inArrow)
            case .yieldExpr(let e, _):
                return e.map { scanExpr($0, inArrow: inArrow) } ?? false
            case .binary(_, let l, let r), .assign(let l, _, let r), .index(let l, let r):
                return scanExpr(l, inArrow: inArrow) || scanExpr(r, inArrow: inArrow)
            case .ternary(let c, let t, let f):
                return scanExpr(c, inArrow: inArrow) || scanExpr(t, inArrow: inArrow) || scanExpr(f, inArrow: inArrow)
            case .optionalChain(let base, let ops):
                if scanExpr(base, inArrow: inArrow) { return true }
                for op in ops {
                    switch op {
                    case .member, .privateMember: break
                    case .index(let k, _): if scanExpr(k, inArrow: inArrow) { return true }
                    case .call(let args, _): if args.contains(where: { scanExpr($0, inArrow: inArrow) }) { return true }
                    }
                }
                return false
            case .sequence(let es):
                return es.contains { scanExpr($0, inArrow: inArrow) }
            case .call(let c, let args):
                if inArrow, case .identifier("eval") = c { return true }
                return scanExpr(c, inArrow: inArrow) || args.contains { scanExpr($0, inArrow: inArrow) }
            case .newExpr(let c, let args):
                return scanExpr(c, inArrow: inArrow) || args.contains { scanExpr($0, inArrow: inArrow) }
            case .dynamicImport(let spec, let opt, _):
                return scanExpr(spec, inArrow: inArrow) || (opt.map { scanExpr($0, inArrow: inArrow) } ?? false)
            case .functionExpr(_, _, _, _, let body, let isArrowFn, _, _, _, _, _, _, _):
                return isArrowFn ? body.contains { scanStmt($0, inArrow: true) } : false
            case .classExpr(_, let superClass, _, let methods, let fields, _, _):
                if let superClass, scanExpr(superClass, inArrow: inArrow) { return true }
                if methods.contains(where: { $0.keyExpr.map { scanExpr($0, inArrow: inArrow) } ?? false }) { return true }
                return fields.contains(where: { $0.keyExpr.map { scanExpr($0, inArrow: inArrow) } ?? false })
            default:
                return false
            }
        }
        func scanStmt(_ s: Stmt, inArrow: Bool) -> Bool {
            switch s {
            case .expr(let e): return scanExpr(e, inArrow: inArrow)
            case .varDecl(_, _, let initE): return initE.map { scanExpr($0, inArrow: inArrow) } ?? false
            case .block(let bs), .seq(let bs): return bs.contains { scanStmt($0, inArrow: inArrow) }
            case .labeled(_, let body): return scanStmt(body, inArrow: inArrow)
            case .ifStmt(let c, let t, let e):
                return scanExpr(c, inArrow: inArrow) || scanStmt(t, inArrow: inArrow) || (e.map { scanStmt($0, inArrow: inArrow) } ?? false)
            case .whileStmt(let c, let b): return scanExpr(c, inArrow: inArrow) || scanStmt(b, inArrow: inArrow)
            case .doWhileStmt(let b, let c): return scanStmt(b, inArrow: inArrow) || scanExpr(c, inArrow: inArrow)
            case .switchStmt(let d, let cases):
                if scanExpr(d, inArrow: inArrow) { return true }
                for c in cases {
                    if let t = c.test, scanExpr(t, inArrow: inArrow) { return true }
                    if c.body.contains(where: { scanStmt($0, inArrow: inArrow) }) { return true }
                }
                return false
            case .forStmt(let i, let c, let u, let b):
                return (i.map { scanStmt($0, inArrow: inArrow) } ?? false) ||
                       (c.map { scanExpr($0, inArrow: inArrow) } ?? false) ||
                       (u.map { scanExpr($0, inArrow: inArrow) } ?? false) ||
                       scanStmt(b, inArrow: inArrow)
            case .forInStmt(_, _, let target, let iterable, let b),
                 .forOfStmt(_, _, let target, let iterable, let b),
                 .forAwaitOfStmt(_, _, let target, let iterable, let b):
                return scanExpr(target, inArrow: inArrow) || scanExpr(iterable, inArrow: inArrow) || scanStmt(b, inArrow: inArrow)
            case .returnStmt(let e): return e.map { scanExpr($0, inArrow: inArrow) } ?? false
            case .throwStmt(let e): return scanExpr(e, inArrow: inArrow)
            case .tryCatch(let tb, _, let cb, let fb, _):
                return tb.contains { scanStmt($0, inArrow: inArrow) } ||
                       (cb?.contains { scanStmt($0, inArrow: inArrow) } ?? false) ||
                       (fb?.contains { scanStmt($0, inArrow: inArrow) } ?? false)
            case .withStmt(let obj, let b):
                return scanExpr(obj, inArrow: inArrow) || scanStmt(b, inArrow: inArrow)
            case .classDecl(_, let superClass, _, let methods, let fields, _, _):
                if let superClass, scanExpr(superClass, inArrow: inArrow) { return true }
                if methods.contains(where: { $0.keyExpr.map { scanExpr($0, inArrow: inArrow) } ?? false }) { return true }
                return fields.contains(where: { $0.keyExpr.map { scanExpr($0, inArrow: inArrow) } ?? false })
            case .funcDecl, .breakStmt, .continueStmt, .debuggerStmt, .sourcePos, .lazyBody:
                return false
            }
        }
        return stmts.contains { scanStmt($0, inArrow: false) }
    }

    /// Returns true when the current function body references `this` at least twice (or at least
    /// once inside a loop), making a single function-entry `LOAD_THIS` into a local register a win
    /// (enabling `GET_PROP2`, constructor `SET_PROP` store-run fusion, and loop-invariant `this`).
    private static func shouldCacheThis(in stmts: [Stmt]) -> Bool {
        var score = 0
        func scanExpr(_ e: Expr, inLoop: Bool) {
            if score >= 2 { return }
            switch e {
            case .this:
                score += inLoop ? 2 : 1
            case .array(let xs):
                for x in xs { scanExpr(x, inLoop: inLoop) }
            case .object(let ps):
                for p in ps { scanExpr(p.1, inLoop: inLoop) }
            case .objectRich(let items):
                for it in items {
                    switch it {
                    case .staticProp(_, let v), .setProto(let v): scanExpr(v, inLoop: inLoop)
                    case .computedProp(let k, let v): scanExpr(k, inLoop: inLoop); scanExpr(v, inLoop: inLoop)
                    case .spread(let x): scanExpr(x, inLoop: inLoop)
                    case .getter(let k, let f), .setter(let k, let f): scanExpr(k, inLoop: inLoop); scanExpr(f, inLoop: inLoop)
                    }
                }
            case .spread(let x), .unary(_, let x), .awaitExpr(let x), .update(_, _, let x),
                 .member(let x, _), .privateMember(let x, _), .privateIn(_, let x):
                scanExpr(x, inLoop: inLoop)
            case .yieldExpr(let x, _):
                if let x { scanExpr(x, inLoop: inLoop) }
            case .binary(_, let l, let r), .assign(let l, _, let r), .index(let l, let r):
                scanExpr(l, inLoop: inLoop); scanExpr(r, inLoop: inLoop)
            case .ternary(let c, let t, let f):
                scanExpr(c, inLoop: inLoop); scanExpr(t, inLoop: inLoop); scanExpr(f, inLoop: inLoop)
            case .optionalChain(let base, let ops):
                scanExpr(base, inLoop: inLoop)
                for op in ops {
                    switch op {
                    case .member, .privateMember: break
                    case .index(let k, _): scanExpr(k, inLoop: inLoop)
                    case .call(let args, _): for a in args { scanExpr(a, inLoop: inLoop) }
                    }
                }
            case .sequence(let es):
                for x in es { scanExpr(x, inLoop: inLoop) }
            case .call(let c, let args), .newExpr(let c, let args):
                scanExpr(c, inLoop: inLoop)
                for a in args { scanExpr(a, inLoop: inLoop) }
            case .dynamicImport(let spec, let opt, _):
                scanExpr(spec, inLoop: inLoop)
                if let opt { scanExpr(opt, inLoop: inLoop) }
            case .classExpr(_, let superClass, _, let methods, let fields, _, _):
                if let superClass { scanExpr(superClass, inLoop: inLoop) }
                for m in methods { if let k = m.keyExpr { scanExpr(k, inLoop: inLoop) } }
                for f in fields { if let k = f.keyExpr { scanExpr(k, inLoop: inLoop) } }
            default:
                break
            }
        }
        func scanStmt(_ s: Stmt, inLoop: Bool) {
            if score >= 2 { return }
            switch s {
            case .expr(let e): scanExpr(e, inLoop: inLoop)
            case .varDecl(_, _, let initE): if let initE { scanExpr(initE, inLoop: inLoop) }
            case .block(let bs), .seq(let bs): for b in bs { scanStmt(b, inLoop: inLoop) }
            case .labeled(_, let body): scanStmt(body, inLoop: inLoop)
            case .ifStmt(let c, let t, let e):
                scanExpr(c, inLoop: inLoop); scanStmt(t, inLoop: inLoop)
                if let e { scanStmt(e, inLoop: inLoop) }
            case .whileStmt(let c, let b):
                scanExpr(c, inLoop: true); scanStmt(b, inLoop: true)
            case .doWhileStmt(let b, let c):
                scanStmt(b, inLoop: true); scanExpr(c, inLoop: true)
            case .switchStmt(let d, let cases):
                scanExpr(d, inLoop: inLoop)
                for c in cases {
                    if let t = c.test { scanExpr(t, inLoop: inLoop) }
                    for b in c.body { scanStmt(b, inLoop: inLoop) }
                }
            case .forStmt(let i, let c, let u, let b):
                if let i { scanStmt(i, inLoop: inLoop) }
                if let c { scanExpr(c, inLoop: true) }
                if let u { scanExpr(u, inLoop: true) }
                scanStmt(b, inLoop: true)
            case .forInStmt(_, _, let target, let iterable, let b),
                 .forOfStmt(_, _, let target, let iterable, let b),
                 .forAwaitOfStmt(_, _, let target, let iterable, let b):
                scanExpr(iterable, inLoop: inLoop)
                scanExpr(target, inLoop: true)
                scanStmt(b, inLoop: true)
            case .returnStmt(let e): if let e { scanExpr(e, inLoop: inLoop) }
            case .throwStmt(let e): scanExpr(e, inLoop: inLoop)
            case .tryCatch(let tb, _, let cb, let fb, _):
                for x in tb { scanStmt(x, inLoop: inLoop) }
                if let cb { for x in cb { scanStmt(x, inLoop: inLoop) } }
                if let fb { for x in fb { scanStmt(x, inLoop: inLoop) } }
            case .withStmt(let obj, let b):
                scanExpr(obj, inLoop: inLoop); scanStmt(b, inLoop: inLoop)
            case .classDecl(_, let superClass, _, let methods, let fields, _, _):
                if let superClass { scanExpr(superClass, inLoop: inLoop) }
                for m in methods { if let k = m.keyExpr { scanExpr(k, inLoop: inLoop) } }
                for f in fields { if let k = f.keyExpr { scanExpr(k, inLoop: inLoop) } }
            case .funcDecl, .breakStmt, .continueStmt, .debuggerStmt, .sourcePos, .lazyBody:
                break
            }
        }
        for s in stmts {
            scanStmt(s, inLoop: false)
            if score >= 2 { return true }
        }
        return false
    }

    private static func containsDirectEval(in stmts: [Stmt], recurseIntoFunctions: Bool) -> Bool {
        func scanExpr(_ e: Expr) -> Bool {
            switch e {
            case .call(let c, let args):
                if case .identifier("eval") = c { return true }
                return scanExpr(c) || args.contains(where: scanExpr)
            case .newExpr(let c, let args):
                return scanExpr(c) || args.contains(where: scanExpr)
            case .array(let xs), .sequence(let xs):
                return xs.contains(where: scanExpr)
            case .object(let ps):
                return ps.contains { scanExpr($0.1) }
            case .objectRich(let items):
                return items.contains { it in
                    switch it {
                    case .staticProp(_, let v), .setProto(let v): return scanExpr(v)
                    case .computedProp(let k, let v): return scanExpr(k) || scanExpr(v)
                    case .spread(let s): return scanExpr(s)
                    case .getter(let k, let f), .setter(let k, let f):
                        return scanExpr(k) || (recurseIntoFunctions && scanExpr(f))
                    }
                }
            case .spread(let x), .unary(_, let x), .awaitExpr(let x), .update(_, _, let x),
                 .member(let x, _), .privateMember(let x, _), .privateIn(_, let x), .superIndex(let x):
                return scanExpr(x)
            case .yieldExpr(let x, _):
                return x.map(scanExpr) ?? false
            case .binary(_, let l, let r), .assign(let l, _, let r), .index(let l, let r):
                return scanExpr(l) || scanExpr(r)
            case .ternary(let c, let t, let f):
                return scanExpr(c) || scanExpr(t) || scanExpr(f)
            case .optionalChain(let base, let ops):
                if scanExpr(base) { return true }
                for op in ops {
                    switch op {
                    case .member, .privateMember: break
                    case .index(let k, _): if scanExpr(k) { return true }
                    case .call(let args, _): if args.contains(where: scanExpr) { return true }
                    }
                }
                return false
            case .dynamicImport(let spec, let opt, _):
                return scanExpr(spec) || (opt.map(scanExpr) ?? false)
            case .superCall(let args):
                return args.contains(where: scanExpr)
            case .functionExpr(_, _, _, _, let body, _, _, _, _, _, _, _, _):
                return recurseIntoFunctions && body.contains(where: scanStmt)
            case .classExpr(_, let superClass, let ctor, let methods, let fields, let staticBlocks, _):
                if let superClass, scanExpr(superClass) { return true }
                if methods.contains(where: { $0.keyExpr.map(scanExpr) ?? false }) { return true }
                if fields.contains(where: { $0.keyExpr.map(scanExpr) ?? false }) { return true }
                if recurseIntoFunctions {
                    if let ctor, ctor.body.contains(where: scanStmt) { return true }
                    if methods.contains(where: { $0.body.contains(where: scanStmt) }) { return true }
                    if fields.contains(where: { $0.initExpr.map(scanExpr) ?? false }) { return true }
                    if staticBlocks.contains(where: { $0.contains(where: scanStmt) }) { return true }
                }
                return false
            default:
                return false
            }
        }
        func scanStmt(_ s: Stmt) -> Bool {
            switch s {
            case .expr(let e), .throwStmt(let e):
                return scanExpr(e)
            case .returnStmt(let e):
                return e.map(scanExpr) ?? false
            case .varDecl(_, _, let initE):
                return initE.map(scanExpr) ?? false
            case .block(let bs), .seq(let bs):
                return bs.contains(where: scanStmt)
            case .labeled(_, let body):
                return scanStmt(body)
            case .ifStmt(let c, let t, let e):
                return scanExpr(c) || scanStmt(t) || (e.map(scanStmt) ?? false)
            case .whileStmt(let c, let b):
                return scanExpr(c) || scanStmt(b)
            case .doWhileStmt(let b, let c):
                return scanStmt(b) || scanExpr(c)
            case .switchStmt(let d, let cases):
                if scanExpr(d) { return true }
                for c in cases {
                    if let t = c.test, scanExpr(t) { return true }
                    if c.body.contains(where: scanStmt) { return true }
                }
                return false
            case .forStmt(let i, let c, let u, let b):
                return (i.map(scanStmt) ?? false) || (c.map(scanExpr) ?? false) || (u.map(scanExpr) ?? false) || scanStmt(b)
            case .forInStmt(_, _, let target, let iterable, let b),
                 .forOfStmt(_, _, let target, let iterable, let b),
                 .forAwaitOfStmt(_, _, let target, let iterable, let b):
                return scanExpr(target) || scanExpr(iterable) || scanStmt(b)
            case .tryCatch(let tb, _, let cb, let fb, _):
                return tb.contains(where: scanStmt) || (cb?.contains(where: scanStmt) ?? false) || (fb?.contains(where: scanStmt) ?? false)
            case .withStmt(let obj, let b):
                return scanExpr(obj) || scanStmt(b)
            case .funcDecl(_, _, _, _, let body, _, _, _, _, _):
                return recurseIntoFunctions && body.contains(where: scanStmt)
            case .classDecl(_, let superClass, let ctor, let methods, let fields, let staticBlocks, _):
                if let superClass, scanExpr(superClass) { return true }
                if methods.contains(where: { $0.keyExpr.map(scanExpr) ?? false }) { return true }
                if fields.contains(where: { $0.keyExpr.map(scanExpr) ?? false }) { return true }
                if recurseIntoFunctions {
                    if let ctor, ctor.body.contains(where: scanStmt) { return true }
                    if methods.contains(where: { $0.body.contains(where: scanStmt) }) { return true }
                    if fields.contains(where: { $0.initExpr.map(scanExpr) ?? false }) { return true }
                    if staticBlocks.contains(where: { $0.contains(where: scanStmt) }) { return true }
                }
                return false
            case .breakStmt, .continueStmt, .debuggerStmt, .sourcePos, .lazyBody:
                return false
            }
        }
        return stmts.contains(where: scanStmt)
    }

    private func emitPushEvarEnv(fb: FuncBuilder) throws {
        let evObjReg = try fb.allocReg()
        try emitExpr(.call(.identifier("__ch_new_null_obj"), []), into: evObjReg, fb: fb)
        let prevReg = try fb.allocReg()
        if fb.hasActiveEvar {
            try emitExpr(.identifier("__ch_evar_env"), into: prevReg, fb: fb)
        } else {
            fb.emit(Insn.abc(CH_OP_LOAD_IMM, a: prevReg, b: 0))
        }
        let envReg = try fb.allocReg()
        let newDepth = fb.totalEvalVarDepth + 1
        let base = try fb.allocContiguous(5)
        try emitExpr(.identifier("__ch_evar_push"), into: base, fb: fb)
        fb.emit(Insn.abc(CH_OP_MOVE, a: base &+ 1, b: prevReg))
        fb.emit(Insn.abc(CH_OP_MOVE, a: base &+ 2, b: evObjReg))
        try emitExpr(.number(Double(newDepth)), into: base &+ 3, fb: fb)
        try emitExpr(.number(Double(fb.totalWithDepth)), into: base &+ 4, fb: fb)
        fb.emit(Insn.abc(CH_OP_CALL, a: envReg, b: base, c: 4))
        fb.nextReg = envReg &+ 1
        fb.localEvalVarDepth += 1
        fb.currentEvarObjReg = evObjReg
        fb.addLocal(.init(name: "__ch_evar_env", reg: envReg, isBoxed: false, isConst: true, declKind: .constKind, depth: fb.scopeDepth, withDepthAtDecl: fb.totalWithDepth, evalVarDepthAtDecl: fb.totalEvalVarDepth))
    }

    /// Compiles one function. When the function needs more than 250 registers, it compiles the
    /// function again with deep sub-expressions moved into arrow functions (RegisterOutlining.swift),
    /// first every 32 nesting levels, then every 16, 8, and 4. Functions that fit compile once.
    func compileFunction(
        name: String,
        params: [String],
        formalLength: Int? = nil,
        restParam: String? = nil,
        body: [Stmt],
        parent: FuncBuilder?,
        isTopLevel: Bool,
        isArrow: Bool = false,
        isClassConstructor: Bool = false,
        isNonConstructor: Bool = false,
        hasNonSimpleParams: Bool = false,
        generatorKind: UInt8 = 0,
        forceStrict: Bool = false,
        derivedClassName: String? = nil,
        superClassExpr: Expr? = nil,
        homeObjectExpr: Expr? = nil,
        derivedFieldInitStmts: [Stmt] = [],
        currentClassCtorName: String? = nil,
        selfBindingName: String? = nil,
        inClassField: Bool = false,
        evalContext: EvalCompileContext? = nil,
        source: SourceSpan? = nil,
        typeHints: FunctionTypeHints? = nil,
        debugEvalWriteback: Bool = false
    ) throws -> Int {
        if body.count == 1, case .lazyBody(let desc) = body[0] {
            let canDefer = (parent != nil && parent!.isTopLevel && parent!.scopeDepth == 0 &&
                parent!.totalWithDepth == 0 && parent!.locals.isEmpty &&
                !isTopLevel && !isArrow && !isClassConstructor &&
                generatorKind == 0 && evalContext == nil && lazySource != nil)
            if !canDefer { undeferrableFunctions.insert(Int(desc.fnByteStart)) }
            let fnId = functions.count
            let stubRegs = UInt16(max(params.count, 1))
            let effectiveDesc = LazyFunctionDesc(
                fnByteStart: desc.fnByteStart,
                fnByteEnd: desc.fnByteEnd,
                startLine: desc.startLine,
                startCol: desc.startCol,
                endLine: desc.endLine,
                isStrictEnclosing: desc.isStrictEnclosing,
                bodyHasUseStrict: desc.bodyHasUseStrict,
                isFuncDecl: desc.isFuncDecl,
                isTypeScript: desc.isTypeScript,
                debugStatements: emitDebugStatements
            )
            functions.append(FunctionBytecode(
                name: name,
                numRegs: stubRegs,
                numParams: UInt16(params.count),
                formalLength: UInt16(formalLength ?? params.count),
                isStrict: desc.isStrictEnclosing || desc.bodyHasUseStrict || forceStrict || (parent?.isStrict ?? false),
                isClassConstructor: false,
                isDerivedConstructor: false,
                isTopLevel: false,
                isNonConstructor: false,
                hasNonSimpleParams: hasNonSimpleParams,
                generatorKind: 0,
                numUpvalues: 0,
                numICs: 0,
                code: [],
                consts: [],
                positions: [],
                paramTypeHints: typeHints?.params ?? [],
                returnTypeHint: typeHints?.returnType ?? .any,
                lazyDesc: effectiveDesc
            ))
            hasLazyFunctions = true
            return fnId
        }
        let functionsAtStart = functions.count
        /// Drops the functions of a failed attempt, so this function keeps its id.
        func discardAttempt() {
            for id in functionsAtStart..<functions.count {
                upvalueTables[id] = nil
                closureTargets[id] = nil
            }
            functions.removeSubrange(functionsAtStart...)
        }
        func attempt(_ body: [Stmt], reservesLongJumps: Bool = false) throws -> Int {
            do {
                return try compileFunctionOnce(
                    name: name,
                    params: params,
                    formalLength: formalLength,
                    restParam: restParam,
                    body: body,
                    parent: parent,
                    isTopLevel: isTopLevel,
                    isArrow: isArrow,
                    isClassConstructor: isClassConstructor,
                    isNonConstructor: isNonConstructor,
                    hasNonSimpleParams: hasNonSimpleParams,
                    generatorKind: generatorKind,
                    forceStrict: forceStrict,
                    derivedClassName: derivedClassName,
                    superClassExpr: superClassExpr,
                    homeObjectExpr: homeObjectExpr,
                    derivedFieldInitStmts: derivedFieldInitStmts,
                    currentClassCtorName: currentClassCtorName,
                    selfBindingName: selfBindingName,
                    inClassField: inClassField,
                    evalContext: evalContext,
                    source: source,
                    typeHints: typeHints,
                    debugEvalWriteback: debugEvalWriteback,
                    reservesLongJumps: reservesLongJumps
                )
            } catch is StepNeedsLongJumps where !reservesLongJumps {
                discardAttempt()
                return try attempt(body, reservesLongJumps: true)
            }
        }
        do {
            return try attempt(body)
        } catch CompileError.codegenError(let msg) where msg == "Register overflow in function '\(name)'" && evalContext == nil {
            var lastError: Error = CompileError.codegenError(msg)
            for levels in [32, 16, 8, 4] {
                guard let outlined = RegisterOutlining.outline(body, levels: levels, allowThis: derivedClassName == nil) else { continue }
                discardAttempt()
                do {
                    return try attempt(outlined)
                } catch CompileError.codegenError(let m) where m == msg {
                    lastError = CompileError.codegenError(m)
                }
            }
            throw lastError
        }
    }

    private func compileFunctionOnce(
        name: String,
        params: [String],
        formalLength: Int? = nil,
        restParam: String? = nil,
        body: [Stmt],
        parent: FuncBuilder?,
        isTopLevel: Bool,
        isArrow: Bool = false,
        isClassConstructor: Bool = false,
        isNonConstructor: Bool = false,
        hasNonSimpleParams: Bool = false,
        generatorKind: UInt8 = 0,
        forceStrict: Bool = false,
        derivedClassName: String? = nil,
        superClassExpr: Expr? = nil,
        homeObjectExpr: Expr? = nil,
        derivedFieldInitStmts: [Stmt] = [],
        currentClassCtorName: String? = nil,
        selfBindingName: String? = nil,
        inClassField: Bool = false,
        evalContext: EvalCompileContext? = nil,
        source: SourceSpan? = nil,
        typeHints: FunctionTypeHints? = nil,
        debugEvalWriteback: Bool = false,
        reservesLongJumps: Bool = false
    ) throws -> Int {
        try stackGuard.check()
        // The step function of an async function or generator, and the parameters of its outer
        // function, which are in scope in the body like its own parameters.
        let stepKind = isArrow ? ResumableFunctions.Kind(stepName: name) : nil
        let outerParams = stepKind == nil ? [] : (parent.map { Self.outerParamNames($0) } ?? [])
        let isStrict = forceStrict || (parent?.isStrict ?? false) || Self.hasUseStrictDirective(body)
        var body = body
        if !isStrict, let exposed = BlockFunctions.expose(
            in: body, params: Set(params + outerParams + (restParam.map { [$0] } ?? [])),
            conflicts: isTopLevel || evalContext != nil || (isArrow && stepKind == nil) ? evalContext?.forbiddenVarNames ?? [] : ["arguments"]) {
            body = exposed
        }
        // A function that is in a function without a direct `eval` has none, so most programs need one scan.
        let mayHaveEval = parent?.forceBoxAllLocals ?? true
        let bodyHasEval = mayHaveEval && Self.containsDirectEval(in: body, recurseIntoFunctions: true)
        // Scalar replacement of object literals that never escape (ScalarReplacement.swift). Not for
        // top-level code (its bindings are global), eval code, direct eval, debug builds (keep local
        // objects inspectable), or constructors with field initializers.
        body = (isTopLevel || evalContext != nil || !derivedFieldInitStmts.isEmpty
            || emitDebugLocals || debugEvalWriteback || bodyHasEval)
            ? body
            : Self.scalarReplaceObjectLiterals(in: body, params: params + outerParams, restParam: restParam)
        if isStrict && !debugEvalWriteback {
            var seenParams: Set<String> = []
            for p in params {
                if !p.hasPrefix("__ch_") {
                    if p == "eval" || p == "arguments" {
                        throw CompileError.codegenError("SyntaxError: Unexpected eval or arguments in strict mode")
                    }
                    if !seenParams.insert(p).inserted {
                        throw CompileError.codegenError("SyntaxError: Duplicate parameter name not allowed in this context")
                    }
                }
            }
            if let restParam, !restParam.hasPrefix("__ch_") {
                if restParam == "eval" || restParam == "arguments" {
                    throw CompileError.codegenError("SyntaxError: Unexpected eval or arguments in strict mode")
                }
                if !seenParams.insert(restParam).inserted {
                    throw CompileError.codegenError("SyntaxError: Duplicate parameter name not allowed in this context")
                }
            }
        }

        let fnId = functions.count
        let actualFormalLen = UInt16(formalLength ?? params.count)
        // Reserve slot immediately so recursive functions get their own fnId
        let isDerivedCtor = derivedClassName != nil && !isArrow
        functions.append(FunctionBytecode(
            name: name, numRegs: 0, numParams: UInt16(params.count), formalLength: actualFormalLen,
            isStrict: isStrict, isClassConstructor: isClassConstructor, isDerivedConstructor: isDerivedCtor,
            isTopLevel: isTopLevel, isNonConstructor: isNonConstructor,
            hasNonSimpleParams: hasNonSimpleParams, generatorKind: generatorKind,
            numUpvalues: 0, numICs: 0, code: [], consts: []
        ))

        let hasDescendantEval = bodyHasEval
            || mayHaveEval && Self.containsDirectEval(in: derivedFieldInitStmts, recurseIntoFunctions: true)
        let hasLocalEval = bodyHasEval && Self.containsDirectEval(in: body, recurseIntoFunctions: false)
        var allParamNames = Set(params + outerParams)
        if let restParam { allParamNames.insert(restParam) }
        let needsArguments = !isTopLevel && evalContext == nil && !debugEvalWriteback && !isArrow && !params.contains("arguments") && restParam != "arguments" && Self.usesArguments(in: body)
        // @ref LLP 0007#links-of-arguments -- without links, the parameters need no cells and `arguments` can stay lazy
        let mapsArguments = needsArguments && !isStrict && !hasNonSimpleParams && restParam == nil && !params.isEmpty
            && (hasDescendantEval || generatorKind != 0 || emitDebugLocals || ResumableFunctions.stepStatement(in: body) != nil
                || ArgumentsLinkAnalysis.needsLinks(params: params, body: body))
        // An async function or generator gives the values of its parameters to its step function when
        // no other code can see them. Then the step function does not capture them as variables.
        var bodyWithoutStep = body
        var sharesParamsWithStep = false
        if let stepIdx = ResumableFunctions.stepStatement(in: body) {
            bodyWithoutStep.remove(at: stepIdx)
            sharesParamsWithStep = hasDescendantEval || mapsArguments || !ResumableFunctions.namesInNestedFunctions(bodyWithoutStep)
                .isDisjoint(with: allParamNames.union(Self.collectHoistedVars(in: bodyWithoutStep)).union(["arguments"]))
            if sharesParamsWithStep { bodyWithoutStep = body }
        }
        let canUnboxCaptures = !isTopLevel && evalContext == nil && !hasDescendantEval
            && !debugEvalWriteback && !emitDebugLocals && !hasNonSimpleParams
        let canTwoPhaseHoistFuncs = canUnboxCaptures && stepKind == nil
        let selfBoundVars: Set<String> = canUnboxCaptures
            ? Self.findSelfBoundVarFuncs(in: body, paramNames: allParamNames)
            : []
        let depth = parent.map { $0.depth + 1 } ?? 0
        let analysis = Self.findCapturedNames(
            in: bodyWithoutStep,
            paramNames: allParamNames,
            selfBoundVars: selfBoundVars,
            allowAfterLastWriteUnboxing: canUnboxCaptures,
            allowTwoPhaseHoistFuncs: canTwoPhaseHoistFuncs,
            summaries: nestedNameSummaries, usesSummaries: depth >= Self.summaryDepth
        )
        let fb = FuncBuilder(
            name: name,
            parent: parent,
            isTopLevel: isTopLevel,
            isStrict: isStrict,
            isArrow: isArrow,
            capturedNames: analysis.captured
        )
#if DEBUG
        fb.nestedNames = analysis.nested
#endif
        fb.selfBoundVarFuncs = selfBoundVars
        fb.sharesParamsWithStep = sharesParamsWithStep
        fb.forceBoxAllLocals = hasDescendantEval
        fb.depth = depth
        fb.trackDebugLocals = emitDebugLocals && !debugEvalWriteback
        fb.inClassFieldScope = inClassField
        if let ec = evalContext {
            fb.isDirectEval = ec.isDirect
            fb.evalIsGlobalVarEnv = ec.isGlobalVarEnv
            fb.evalNewTargetExpr = ec.allowNewTarget ? .member(.identifier("__ch_eval_env"), "__nt") : nil
            fb.isEvalDerivedCtor = ec.isDerivedCtor
            fb.allowEvalSuperCall = ec.allowSuperCall
            if !isStrict {
                fb.evalVarMode = ec.isGlobalVarEnv ? .globalSloppy : .localSloppy
            }
        }
        fb.derivedClassName = derivedClassName
        fb.superClassExpr = superClassExpr
        fb.homeObjectExpr = homeObjectExpr
        fb.derivedFieldInitStmts = derivedFieldInitStmts
        fb.currentClassCtorName = currentClassCtorName

        var mappedParamIndices: Set<Int> = []
        if mapsArguments {
            var lastIdxByName: [String: Int] = [:]
            for (i, p) in params.enumerated() where !p.hasPrefix("__ch_") {
                lastIdxByName[p] = i
            }
            mappedParamIndices = Set(lastIdxByName.values)
        }

        // Allocate parameter registers 0..<params.count
        var paramRegs: [UInt8] = []
        paramRegs.reserveCapacity(params.count)
        for (i, p) in params.enumerated() {
            let r = try fb.allocReg()
            paramRegs.append(r)
            let boxed = fb.shouldBox(p) || mappedParamIndices.contains(i)
            let isConstParam = debugEvalWriteback && debugEvalConstParams.contains(p)
            fb.addLocal(.init(name: p, reg: r, isBoxed: boxed, isConst: isConstParam, declKind: isConstParam ? .constKind : .varKind, depth: 0, isParam: true))
        }
        var argsReg: UInt8? = nil
        if needsArguments {
            let ar = try fb.allocReg()
            fb.emit(Insn.abx(CH_OP_LOAD_ARGUMENTS, a: ar, bx: 0xFFFF))
            argsReg = ar
            let boxed = fb.shouldBox("arguments")
            fb.addLocal(.init(name: "arguments", reg: ar, isBoxed: boxed, isConst: false, declKind: .varKind, depth: 0))
        }
        if let restParam {
            let rr = try fb.allocReg()
            if let ar = argsReg {
                let base = try fb.allocContiguous(3)
                try emitExpr(.identifier("__ch_rest_from_args"), into: base, fb: fb)
                fb.emit(Insn.abc(CH_OP_MOVE, a: base &+ 1, b: ar))
                fb.emit(Insn.asbx(CH_OP_LOAD_INT, a: base &+ 2, sbx: Int16(params.count)))
                fb.emit(Insn.abc(CH_OP_CALL, a: rr, b: base, c: 2))
                fb.nextReg = rr &+ 1
            } else {
                fb.emit(Insn.abx(CH_OP_LOAD_ARGUMENTS, a: rr, bx: UInt16(params.count)))
            }
            let boxed = fb.shouldBox(restParam)
            fb.addLocal(.init(name: restParam, reg: rr, isBoxed: boxed, isConst: false, declKind: .varKind, depth: 0, isParam: true))
        }
        if isDerivedCtor {
            let tr = try fb.allocReg()
            fb.emit(Insn.abc(CH_OP_LOAD_IMM, a: tr, b: 4)) // CH_ETAG_EMPTY (uninitialized `this`)
            fb.derivedThisReg = tr
        }
        // A derived constructor always boxes `this` in a cell initialized to CH_ETAG_EMPTY so every
        // `this` read checks TDZ, double `super()` throws ReferenceError, and arrow/eval share the cell.
        if !isArrow && (isDerivedCtor || Self.usesThisInArrow(in: body) || Self.usesThisInArrow(in: derivedFieldInitStmts)) {
            let thisLocalReg = try fb.allocReg()
            if let tr = fb.derivedThisReg {
                fb.emit(Insn.abc(CH_OP_NEW_CELL, a: thisLocalReg, b: tr))
                fb.addLocal(.init(name: "__ch_this", reg: thisLocalReg, isBoxed: true, isConst: false, declKind: .varKind, depth: 0))
            } else {
                fb.emit(Insn.abc(CH_OP_LOAD_THIS, a: thisLocalReg, b: isStrict ? 1 : 0))
                fb.addLocal(.init(name: "__ch_this", reg: thisLocalReg, isBoxed: false, isConst: true, declKind: .constKind, depth: 0))
                fb.cachedThisReg = thisLocalReg
            }
            let ntLocalReg = try fb.allocReg()
            fb.emit(Insn.abc(CH_OP_LOAD_THIS, a: ntLocalReg, b: 3))
            fb.addLocal(.init(name: "__ch_new_target", reg: ntLocalReg, isBoxed: false, isConst: true, declKind: .constKind, depth: 0))
        }
        // Box captured/mapped formal parameters FIRST (before binding mapped `arguments`)
        for i in 0..<params.count {
            let l = fb.locals[i]
            if l.isBoxed {
                let tmp = try fb.allocReg()
                fb.emit(Insn.abc(CH_OP_NEW_CELL, a: tmp, b: l.reg))
                fb.emit(Insn.abc(CH_OP_MOVE, a: l.reg, b: tmp))
                fb.nextReg -= 1
            }
        }
        // Link mapped `arguments` slots to boxed parameter cells while `ar` is still unboxed
        if let ar = argsReg, !mappedParamIndices.isEmpty {
            let preBind = fb.nextReg
            let tmpRet = try fb.allocReg()
            for i in mappedParamIndices.sorted() {
                let base = try fb.allocContiguous(4)
                try emitExpr(.identifier("__ch_bind_mapped_arg"), into: base, fb: fb)
                fb.emit(Insn.abc(CH_OP_MOVE, a: base &+ 1, b: ar))
                fb.emit(Insn.asbx(CH_OP_LOAD_INT, a: base &+ 2, sbx: Int16(i)))
                fb.emit(Insn.abc(CH_OP_MOVE, a: base &+ 3, b: paramRegs[i]))
                fb.emit(Insn.abc(CH_OP_CALL, a: tmpRet, b: base, c: 3))
                fb.nextReg = tmpRet &+ 1
            }
            fb.nextReg = preBind
        }
        // Box remaining captured parameter-region locals (`arguments`, restParam)
        for idx in params.count..<fb.locals.count {
            let l = fb.locals[idx]
            if l.isBoxed && l.name != "__ch_this" && l.name != "__ch_new_target" {
                let tmp = try fb.allocReg()
                fb.emit(Insn.abc(CH_OP_NEW_CELL, a: tmp, b: l.reg))
                fb.emit(Insn.abc(CH_OP_MOVE, a: l.reg, b: tmp))
                fb.nextReg -= 1
            }
        }

        // Check if function has separate parameter-expression and body variable environments (ES 10.2.11 step 27)
        let paramSplitIdx: Int? = (isTopLevel || evalContext != nil) ? nil : body.firstIndex(where: {
            if case .varDecl(.varKind, "__ch_param_body_split", nil) = $0 { return true }
            return false
        })

        if let splitIdx = paramSplitIdx {
            let paramPreamble = Array(body[..<splitIdx])
            let bodyStmts = Array(body[(splitIdx + 1)...])
            try Self.validateLexicalScope(bodyStmts, paramNames: Set(params + (restParam.map { [$0] } ?? [])))

            if !isStrict && Self.containsDirectEval(in: paramPreamble, recurseIntoFunctions: false) {
                try emitPushEvarEnv(fb: fb)
                for idx in 0..<fb.locals.count {
                    fb.locals[idx].evalVarDepthAtDecl = fb.totalEvalVarDepth
                }
            }

            // Bind named function expression identifier BEFORE param defaults so defaults can see it
            if let selfName = selfBindingName, fb.lookupLocal(selfName) == nil {
                let r = try fb.allocReg()
                let boxed = fb.shouldBox(selfName)
                if boxed {
                    let tmp = try fb.allocReg()
                    fb.emit(Insn.abc(CH_OP_LOAD_THIS, a: tmp, b: 2))
                    fb.emit(Insn.abc(CH_OP_NEW_CELL, a: r, b: tmp))
                    fb.nextReg -= 1
                } else {
                    fb.emit(Insn.abc(CH_OP_LOAD_THIS, a: r, b: 2))
                }
                fb.addLocal(.init(name: selfName, reg: r, isBoxed: boxed, isConst: true, declKind: .constKind, depth: 0, isSelfFnName: true))
            }

            // Hoist only preamble-local vars (e.g. destructuring temps / param bindings) at depth 0
            for vName in Self.collectHoistedVars(in: paramPreamble) {
                if fb.lookupLocal(vName) == nil {
                    let r = try fb.allocReg()
                    let boxed = fb.shouldBox(vName)
                    if boxed {
                        let undefR = try fb.allocReg()
                        fb.emit(Insn.abc(CH_OP_LOAD_IMM, a: undefR, b: 0))
                        fb.emit(Insn.abc(CH_OP_NEW_CELL, a: r, b: undefR))
                        fb.nextReg -= 1
                    } else {
                        fb.emit(Insn.abc(CH_OP_LOAD_IMM, a: r, b: 0))
                    }
                    fb.addLocal(.init(name: vName, reg: r, isBoxed: boxed, isConst: false, declKind: .varKind, depth: 0))
                }
            }
            fb.inParamEvalScope = true
            for stmt in paramPreamble {
                try emitStmt(stmt, fb: fb)
            }
            fb.inParamEvalScope = false

            // Enter separate body VariableEnvironment (depth 1) so closures created in param defaults
            // never see body `var` or `function` declarations (and body mutations don't affect param bindings).
            fb.scopeDepth = 1
            fb.hasParamBodySplit = true
            if !isStrict && Self.containsDirectEval(in: bodyStmts, recurseIntoFunctions: false) {
                try emitPushEvarEnv(fb: fb)
            }
            var bodyDeclaredAtDepth1: Set<String> = []
            for vName in Self.collectHoistedVars(in: bodyStmts) {
                if vName == "__ch_param_body_split" { continue }
                if isStrict && (vName == "eval" || vName == "arguments") {
                    throw CompileError.codegenError("SyntaxError: Unexpected eval or arguments in strict mode")
                }
                if !bodyDeclaredAtDepth1.insert(vName).inserted { continue }
                let existingParam = fb.lookupLocal(vName)
                let r = try fb.allocReg()
                let boxed = fb.shouldBox(vName)
                if let pLocal = existingParam {
                    let initReg = boxed ? try fb.allocReg() : r
                    if pLocal.isBoxed {
                        fb.emit(Insn.abc(CH_OP_LOAD_CELL, a: initReg, b: pLocal.reg))
                    } else if initReg != pLocal.reg {
                        fb.emit(Insn.abc(CH_OP_MOVE, a: initReg, b: pLocal.reg))
                    }
                    if boxed {
                        fb.emit(Insn.abc(CH_OP_NEW_CELL, a: r, b: initReg))
                        fb.nextReg -= 1
                    }
                } else if boxed {
                    let undefR = try fb.allocReg()
                    fb.emit(Insn.abc(CH_OP_LOAD_IMM, a: undefR, b: 0))
                    fb.emit(Insn.abc(CH_OP_NEW_CELL, a: r, b: undefR))
                    fb.nextReg -= 1
                } else {
                    fb.emit(Insn.abc(CH_OP_LOAD_IMM, a: r, b: 0))
                }
                fb.addLocal(.init(name: vName, reg: r, isBoxed: boxed, isConst: false, declKind: .varKind, depth: 1))
            }
            try preRegisterLexDecls(in: bodyStmts, fb: fb)
            for stmt in bodyStmts {
                if case .funcDecl(let fnName, _, _, _, _, _, _, _, _, _) = stmt {
                    if isStrict && (fnName == "eval" || fnName == "arguments") {
                        throw CompileError.codegenError("SyntaxError: Unexpected eval or arguments in strict mode")
                    }
                    if bodyDeclaredAtDepth1.insert(fnName).inserted {
                        let r = try fb.allocReg()
                        let boxed = fb.shouldBox(fnName)
                        fb.addLocal(.init(name: fnName, reg: r, isBoxed: boxed, isConst: false, declKind: .varKind, depth: 1))
                        if boxed {
                            let undefR = try fb.allocReg()
                            fb.emit(Insn.abc(CH_OP_LOAD_IMM, a: undefR, b: 0))
                            fb.emit(Insn.abc(CH_OP_NEW_CELL, a: r, b: undefR))
                            fb.nextReg -= 1
                        }
                    }
                }
            }
            for stmt in bodyStmts {
                if case .funcDecl = stmt {
                    try emitStmt(stmt, fb: fb)
                }
            }
            for stmt in bodyStmts {
                if case .funcDecl = stmt { continue }
                try emitStmt(stmt, fb: fb)
            }
            fb.scopeDepth = 0
            let retUndef = try fb.allocReg()
            fb.emit(Insn.abc(CH_OP_LOAD_IMM, a: retUndef, b: 0))
            fb.emit(Insn.abc(CH_OP_RET, a: retUndef))
        } else {
        // Check duplicate lexical (`let`/`const`/`class`) declarations at function/top-level body scope
        try Self.validateLexicalScope(body, paramNames: (isTopLevel || evalContext != nil) ? [] : allParamNames.subtracting(outerParams.contains("arguments") ? ["arguments"] : []))
        if let stepKind { try beginStep(stepKind, body: body, reservesLongJumps: reservesLongJumps, fb: fb) }

        if !isTopLevel && evalContext == nil && !isStrict && hasLocalEval {
            try emitPushEvarEnv(fb: fb)
            for idx in 0..<fb.locals.count {
                fb.locals[idx].evalVarDepthAtDecl = fb.totalEvalVarDepth
            }
        }

        // Hoist `var` declarations across nested blocks/loops/if/switch/try/labeled
        let hoistedVars = Self.collectHoistedVars(in: body)
        if isTopLevel {
            var topLexNames: [String] = []
            var topConstNames: [String] = []
            var topFuncNames: [String] = []
            var seenFunc: Set<String> = []
            for (lexName, kind) in collectImmediateLexDecls(in: body) {
                if !lexName.hasPrefix("__ch_") && !lexName.hasPrefix("$ch_") {
                    topLexNames.append(lexName)
                    if kind.isConstLike { topConstNames.append(lexName) }
                }
                fb.topLevelTdzNames.insert(lexName)
            }
            for stmt in body {
                if case .funcDecl(let fnName, _, _, _, _, _, _, _, _, _) = stmt {
                    if isStrict && (fnName == "eval" || fnName == "arguments") {
                        throw CompileError.codegenError("SyntaxError: Unexpected eval or arguments in strict mode")
                    }
                    if !fnName.hasPrefix("__ch_") && !fnName.hasPrefix("$ch_") && seenFunc.insert(fnName).inserted {
                        topFuncNames.append(fnName)
                    }
                }
            }
            var topVarNames: [String] = []
            for vName in hoistedVars {
                if isStrict && (vName == "eval" || vName == "arguments") {
                    throw CompileError.codegenError("SyntaxError: Unexpected eval or arguments in strict mode")
                }
                if !vName.hasPrefix("__ch_") && !vName.hasPrefix("$ch_") {
                    topVarNames.append(vName)
                }
            }
            if evalContext == nil {
                scriptLexNames.formUnion(topLexNames)
            }
            if !topLexNames.isEmpty || !topVarNames.isEmpty || !topFuncNames.isEmpty {
                let tmp = try fb.allocReg()
                try emitExpr(.call(.identifier("__ch_script_init"), [
                    .string(topLexNames.joined(separator: ",")),
                    .string(topConstNames.joined(separator: ",")),
                    .string(topVarNames.joined(separator: ",")),
                    .string(topFuncNames.joined(separator: ",")),
                ]), into: tmp, fb: fb)
                fb.nextReg -= 1
            }
        } else if fb.evalVarMode != .none {
            var evalFuncNames: [String] = []
            var seenFunc: Set<String> = []
            for stmt in body {
                if case .funcDecl(let fnName, _, _, _, _, _, _, _, _, _) = stmt {
                    if !fnName.hasPrefix("__ch_") && !fnName.hasPrefix("$ch_") && seenFunc.insert(fnName).inserted {
                        evalFuncNames.append(fnName)
                    }
                }
            }
            var evalVarNames: [String] = []
            for vName in hoistedVars where !vName.hasPrefix("__ch_") && !vName.hasPrefix("$ch_") {
                evalVarNames.append(vName)
            }
            if !evalVarNames.isEmpty || !evalFuncNames.isEmpty {
                let tmp = try fb.allocReg()
                if fb.evalVarMode == .globalSloppy {
                    try emitExpr(.call(.identifier("__ch_eval_global_init"), [
                        .string(evalVarNames.joined(separator: ",")),
                        .string(evalFuncNames.joined(separator: ",")),
                    ]), into: tmp, fb: fb)
                } else {
                    try emitExpr(.call(.identifier("__ch_eval_local_init"), [
                        .identifier("__ch_eval_env"),
                        .string(evalVarNames.joined(separator: ",")),
                        .string(evalFuncNames.joined(separator: ",")),
                    ]), into: tmp, fb: fb)
                }
                fb.nextReg -= 1
            }
            try preRegisterLexDecls(in: body, fb: fb)
        } else {
            if evalContext == nil && !fb.forceBoxAllLocals {
                try planSpill(hoistedVars: hoistedVars, body: body, fb: fb)
            }
            for vName in hoistedVars {
                if isStrict && (vName == "eval" || vName == "arguments") {
                    throw CompileError.codegenError("SyntaxError: Unexpected eval or arguments in strict mode")
                }
                if !fb.addSpilledLocal(vName), fb.lookupLocal(vName) == nil, !fb.sharedParams.contains(vName) {
                    let r = try fb.allocReg()
                    let boxed = fb.shouldBox(vName)
                    if boxed {
                        let undefR = try fb.allocReg()
                        fb.emit(Insn.abc(CH_OP_LOAD_IMM, a: undefR, b: 0))
                        fb.emit(Insn.abc(CH_OP_NEW_CELL, a: r, b: undefR))
                        fb.nextReg -= 1
                    } else {
                        fb.emit(Insn.abc(CH_OP_LOAD_IMM, a: r, b: 0))
                    }
                    fb.addLocal(.init(name: vName, reg: r, isBoxed: boxed, isConst: false, declKind: .varKind, depth: 0))
                }
            }
            try preRegisterLexDecls(in: body, fb: fb)
        }

        // Hoist function declarations at this level
        try declareHoistedFunctions(in: body, isStrict: isStrict, isTopLevel: isTopLevel, fb: fb)

        // Bind named function expression identifier inside its own body (if not shadowed by params/vars/hoisted funcs/lex)
        // Must happen BEFORE emitting hoisted function declarations so inner hoisted functions can capture it.
        if let selfName = selfBindingName, !isTopLevel, evalContext == nil, fb.lookupLocal(selfName) == nil {
            var shadowedLexically = false
            for stmt in body {
                if case .varDecl(let k, let n, _) = stmt, k != .varKind, n == selfName {
                    shadowedLexically = true; break
                }
                if case .classDecl(let n, _, _, _, _, _, _) = stmt, n == selfName {
                    shadowedLexically = true; break
                }
            }
            if !shadowedLexically {
                let r = try fb.allocReg()
                let boxed = fb.shouldBox(selfName)
                if boxed {
                    let tmp = try fb.allocReg()
                    fb.emit(Insn.abc(CH_OP_LOAD_THIS, a: tmp, b: 2))
                    fb.emit(Insn.abc(CH_OP_NEW_CELL, a: r, b: tmp))
                    fb.nextReg -= 1
                } else {
                    fb.emit(Insn.abc(CH_OP_LOAD_THIS, a: r, b: 2))
                }
                fb.addLocal(.init(name: selfName, reg: r, isBoxed: boxed, isConst: true, declKind: .constKind, depth: 0, isSelfFnName: true))
            }
        }

        // Emit hoisted function declarations before executable statements
        try emitHoistedFuncDecls(in: body, twoPhase: canTwoPhaseHoistFuncs, fb: fb)

        if !isTopLevel, evalContext == nil, !isArrow || stepKind != nil, !isDerivedCtor,
           fb.cachedThisReg == nil, !fb.isEvalDerivedCtorInScope(),
           fb.nextReg < 200, Self.shouldCacheThis(in: body) {
            if !isArrow {
                let tr = try fb.allocReg()
                fb.emit(Insn.abc(CH_OP_LOAD_THIS, a: tr, b: isStrict ? 1 : 0))
                fb.cachedThisReg = tr
            } else if let uv = fb.resolveUpvalue("__ch_this"), !uv.isBoxed {
                let tr = try fb.allocReg()
                fb.emit(Insn.abc(CH_OP_GET_UPVAL, a: tr, b: uv.index))
                fb.cachedThisReg = tr
            }
        }

        let isCompletionMode = isTopLevel || (evalContext != nil) || debugEvalWriteback
        var lastExprReg: UInt8 = 0
        if isCompletionMode {
            lastExprReg = try fb.allocReg()
            fb.emit(Insn.abc(CH_OP_LOAD_IMM, a: lastExprReg, b: 0)) // undefined
        }

        // Determine the last unconditional top-level expression statement so earlier
        // setup loops (e.g. benchmark kernels followed by a trailing result expression)
        // avoid unnecessary completion-register writes while try/catch, if, blocks, etc.
        // preserve ES6 script completion values.
        var lastUncondExprIdx = -1
        if isTopLevel {
            for (idx, stmt) in body.enumerated() {
                if case .expr = stmt {
                    lastUncondExprIdx = idx
                }
            }
        }

        for (idx, stmt) in body.enumerated() {
            if case .funcDecl = stmt { continue }
            let compReg: UInt8? = (isCompletionMode && (lastUncondExprIdx < 0 || idx >= lastUncondExprIdx)) ? lastExprReg : nil
            try emitStmt(stmt, fb: fb, completionReg: compReg)
        }

        if debugEvalWriteback {
            let arrReg = try fb.allocReg()
            fb.emit(Insn.abx(CH_OP_NEW_ARRAY, a: arrReg, bx: UInt16(1 + params.count)))
            fb.emit(Insn.abc(CH_OP_ARRAY_PUSH, a: arrReg, b: lastExprReg))
            for i in 0..<params.count {
                let l = fb.locals[i]
                if l.isBoxed {
                    let pvReg = try fb.allocReg()
                    fb.emit(Insn.abc(CH_OP_LOAD_CELL, a: pvReg, b: l.reg))
                    fb.emit(Insn.abc(CH_OP_ARRAY_PUSH, a: arrReg, b: pvReg))
                    fb.nextReg -= 1
                } else {
                    fb.emit(Insn.abc(CH_OP_ARRAY_PUSH, a: arrReg, b: l.reg))
                }
            }
            fb.emit(Insn.abc(CH_OP_RET, a: arrReg))
        } else if isCompletionMode {
            fb.emit(Insn.abc(CH_OP_RET, a: lastExprReg))
        } else if stepKind != nil {
            try endStep(fb: fb)
        } else {
            let retUndef = try fb.allocReg()
            fb.emit(Insn.abc(CH_OP_LOAD_IMM, a: retUndef, b: 0))
            fb.emit(Insn.abc(CH_OP_RET, a: retUndef))
        }
        }

        if fb.trackDebugLocals {
            let endPc = UInt32(clamping: fb.code.count)
            for i in 0..<fb.debugLocals.count where fb.debugLocals[i].endPc == UInt32.max {
                fb.debugLocals[i].endPc = endPc
            }
        }
        if fb.operandOverflow == nil && !fb.code.isEmpty {
            Self.peepholeOptimize(fb: fb, numParams: params.count)
        }
        if stepKind != nil, fb.operandOverflow == nil, let parent {
            try finishStep(fb: fb, outer: parent)
        }
        try checkOperands(fb)
        var encodedDebugLocals: [UInt8] = []
        if fb.trackDebugLocals {
            var dbgUpvals: [DebugScopeTable.UpvalEntry] = []
            dbgUpvals.reserveCapacity(fb.upvalues.count)
            for (idx, u) in fb.upvalues.enumerated() {
                if u.name.isEmpty { continue }
                // Keep `__ch_this` so arrow functions resolve lexical `this`; skip other internals.
                if (u.name.hasPrefix("__ch_") && u.name != "__ch_this") || u.name.hasPrefix("$ch_") {
                    continue
                }
                var flags: UInt8 = 0
                if u.isBoxed { flags |= DebugScopeTable.flagBoxed }
                if u.isConst { flags |= DebugScopeTable.flagConst }
                dbgUpvals.append(DebugScopeTable.UpvalEntry(
                    name: u.name,
                    index: UInt16(truncatingIfNeeded: idx),
                    flags: flags
                ))
            }
            encodedDebugLocals = DebugScopeTable.encode(locals: fb.debugLocals, upvalues: dbgUpvals)
        }
        functions[fnId] = FunctionBytecode(
            name: Self.traceName(name, parent: parent),
            numRegs: max(UInt16(fb.maxRegs), UInt16(params.count) + 1),
            numParams: UInt16(params.count),
            formalLength: actualFormalLen,
            isStrict: fb.isStrict,
            isClassConstructor: isClassConstructor,
            isDerivedConstructor: isDerivedCtor,
            isTopLevel: isTopLevel || (evalContext != nil),
            isNonConstructor: isNonConstructor,
            hasNonSimpleParams: hasNonSimpleParams,
            generatorKind: generatorKind,
            numUpvalues: UInt16(fb.upvalues.count),
            numICs: fb.numICs,
            code: fb.code,
            consts: fb.consts,
            positions: SourcePositionTable.encode(fb.positions),
            debugLocals: encodedDebugLocals,
            paramTypeHints: typeHints?.params ?? [],
            returnTypeHint: typeHints?.returnType ?? .any
        )

        if let source, let sourceText {
            functions[fnId].source = SourceSlice(sourceText, start: Int(source.start), end: Int(source.end))
        }

        upvalueTables[fnId] = fb.upvalues
        closureTargets[fnId] = fb.closureTargets
        return fnId
    }

    /// Emits direct body `funcDecl` statements. When `twoPhase` is true, allocates every closure
    /// cell and binds its local first, then populates all closure upvalues so self-recursive and
    /// mutually recursive hoisted functions capture each other by value without `ChUpvalCell`s.
    @inline(never)
    private func emitHoistedFuncDecls(in body: [Stmt], twoPhase: Bool, fb: FuncBuilder) throws {
        guard twoPhase else {
            for stmt in body {
                if case .funcDecl = stmt {
                    try emitStmt(stmt, fb: fb)
                }
            }
            return
        }
        var lastIdxByName: [String: Int] = [:]
        for (idx, stmt) in body.enumerated() {
            if case .funcDecl(let name, _, _, _, _, _, _, _, _, _) = stmt {
                lastIdxByName[name] = idx
            }
        }
        guard !lastIdxByName.isEmpty else { return }

        var pending: [(fnId: Int, local: FuncBuilder.Local)] = []
        pending.reserveCapacity(lastIdxByName.count)
        for (idx, stmt) in body.enumerated() {
            guard case .funcDecl(let name, let params, let formalLength, let restParam, let fbody, let isNonConstructor, let hasNonSimpleParams, let generatorKind, let typeHints, let source) = stmt else {
                continue
            }
            if fb.isStrict && (name == "eval" || name == "arguments") {
                throw CompileError.codegenError("SyntaxError: Unexpected eval or arguments in strict mode")
            }
            let fnDisplayName = name.hasPrefix("__ch_def") ? "default" : name
            let fnId = try compileFunction(
                name: fnDisplayName,
                params: params,
                formalLength: formalLength,
                restParam: restParam,
                body: fbody,
                parent: fb,
                isTopLevel: false,
                isNonConstructor: isNonConstructor,
                hasNonSimpleParams: hasNonSimpleParams,
                generatorKind: generatorKind,
                homeObjectExpr: name.hasPrefix("$ch_") ? fb.homeObjectExpr : nil,
                source: source,
                typeHints: typeHints
            )
            let savedReg = fb.nextReg
            if lastIdxByName[name] == idx, let local = fb.lookupLocal(name) {
                if fb.isDirectReg(local) {
                    try emitClosureCell(fnId: fnId, into: local.reg, fb: fb)
                } else {
                    let clReg = try fb.allocReg()
                    try emitClosureCell(fnId: fnId, into: clReg, fb: fb)
                    try emitStoreLocal(local, from: clReg, fb: fb)
                    fb.nextReg = savedReg
                }
                pending.append((fnId: fnId, local: local))
            } else {
                let clReg = try fb.allocReg()
                try emitNewClosure(fnId: fnId, into: clReg, fb: fb)
                if let local = fb.lookupLocal(name) {
                    try emitStoreLocal(local, from: clReg, fb: fb)
                }
                fb.nextReg = savedReg
            }
        }
        for (fnId, local) in pending {
            guard let upvals = upvalueTables[fnId], !upvals.isEmpty else { continue }
            if fb.isDirectReg(local) {
                try emitClosureUpvalues(fnId: fnId, closure: local.reg, fb: fb)
            } else {
                let savedReg = fb.nextReg
                let clReg = try fb.allocReg()
                try emitLoadLocal(local, into: clReg, fb: fb)
                try emitClosureUpvalues(fnId: fnId, closure: clReg, fb: fb)
                fb.nextReg = savedReg
            }
        }
    }

    /// Declares the bindings of a function body's own function declarations, before any statement
    /// runs. It is out of line to keep the frame of `compileFunction`, which recurses through nested
    /// functions, small.
    @inline(never)
    private func declareHoistedFunctions(in body: [Stmt], isStrict: Bool, isTopLevel: Bool, fb: FuncBuilder) throws {
        for stmt in body {
            if case .funcDecl(let fnName, _, _, _, _, _, _, _, _, _) = stmt {
                if isStrict && (fnName == "eval" || fnName == "arguments") {
                    throw CompileError.codegenError("SyntaxError: Unexpected eval or arguments in strict mode")
                }
                if !isTopLevel && fb.evalVarMode == .none {
                    if !fb.addSpilledLocal(fnName), fb.lookupLocal(fnName) == nil, !fb.sharedParams.contains(fnName) {
                        let r = try fb.allocReg()
                        let boxed = fb.shouldBox(fnName)
                        fb.addLocal(.init(name: fnName, reg: r, isBoxed: boxed, isConst: false, declKind: .varKind, depth: 0))
                        if boxed {
                            let undefR = try fb.allocReg()
                            fb.emit(Insn.abc(CH_OP_LOAD_IMM, a: undefR, b: 0))
                            fb.emit(Insn.abc(CH_OP_NEW_CELL, a: r, b: undefR))
                            fb.nextReg -= 1
                        }
                    }
                }
            }
        }
    }

    /// A function body whose bindings need more than `spillThreshold` registers keeps enough of its
    /// declarations in an environment array to bring that down to `spillTarget`.
    /// The rest of the 250 registers stay free for temporaries.
    static let spillThreshold = 192
    static let spillTarget = 128

    /// Decides which declarations of a function body (not of its blocks) live as cells in an
    /// environment array instead of in registers, so that a function with hundreds of declarations
    /// (a bundled CommonJS module such as React's renderer) fits the 8-bit register operands. It
    /// prefers bindings that nested functions capture: those are cells already, so nested functions
    /// read them exactly as before, and only this function's own accesses load the cell from the
    /// array first.
    private func planSpill(hoistedVars: [String], body: [Stmt], fb: FuncBuilder) throws {
        var candidates: [String] = []
        var seen: Set<String> = []
        func consider(_ name: String) {
            guard fb.lookupLocal(name) == nil, !name.hasPrefix("__ch_"), !name.hasPrefix("$ch_"),
                  name != "arguments", name != "undefined", seen.insert(name).inserted else { return }
            candidates.append(name)
        }
        hoistedVars.forEach(consider)
        for stmt in body {
            if case .funcDecl(let name, _, _, _, _, _, _, _, _, _) = stmt { consider(name) }
        }
        // Compiler temporaries (`__ch_`, `$ch_`) stay in registers, but they still count.
        var temps: Set<String> = []
        for v in hoistedVars where (v.hasPrefix("__ch_") || v.hasPrefix("$ch_")) && fb.lookupLocal(v) == nil {
            temps.insert(v)
        }
        let lexical = collectImmediateLexDecls(in: body).map(\.name)
        let needed = Int(fb.nextReg) + candidates.count + temps.count + lexical.count
        guard needed > Self.spillThreshold else { return }
        candidates += lexical
        let captured = candidates.filter { fb.capturedNames.contains($0) }
        let others = candidates.filter { !fb.capturedNames.contains($0) }
        let spilled = (captured + others).prefix(needed - Self.spillTarget)
        let uninitialized = Set(lexical)

        let envReg = try fb.allocReg()
        fb.envReg = envReg
        fb.emit(Insn.abc(CH_OP_NEW_ARRAY, a: envReg, b: UInt8(min(spilled.count, 64)), c: UInt8(CH_ELEM_PACKED_SV)))
        let undefReg = try fb.allocReg()
        let emptyReg = try fb.allocReg()
        let cellReg = try fb.allocReg()
        fb.emit(Insn.abc(CH_OP_LOAD_IMM, a: undefReg, b: 0))
        fb.emit(Insn.abc(CH_OP_LOAD_IMM, a: emptyReg, b: 4))
        for (slot, name) in spilled.enumerated() {
            if fb.shouldBox(name) || fb.trackDebugLocals {
                fb.emit(Insn.abc(CH_OP_NEW_CELL, a: cellReg, b: uninitialized.contains(name) ? emptyReg : undefReg))
                fb.emit(Insn.abc(CH_OP_ARRAY_PUSH, a: envReg, b: cellReg))
            } else {
                // Keep the environment array hole-free PACKED_SV; unboxed TDZ reads are caught at compile time.
                fb.emit(Insn.abc(CH_OP_ARRAY_PUSH, a: envReg, b: undefReg))
            }
            fb.spillSlots[name] = slot
        }
        fb.nextReg = undefReg
    }

    private func collectImmediateLexDecls(in stmts: [Stmt]) -> [(name: String, kind: VarDeclKind)] {
        var out: [(name: String, kind: VarDeclKind)] = []
        var seen: Set<String> = []
        func visit(_ s: Stmt) {
            switch s {
            case .varDecl(let k, let name, _):
                if k.isLexical && (!name.hasPrefix("__ch_") || name.hasPrefix("__ch_def")) && !name.hasPrefix("$ch_") {
                    if seen.insert(name).inserted { out.append((name, k)) }
                }
            case .classDecl(let name, _, _, _, _, _, _):
                if (!name.hasPrefix("__ch_") || name.hasPrefix("__ch_def")) && !name.hasPrefix("$ch_") {
                    if seen.insert(name).inserted { out.append((name, .letKind)) }
                }
            case .seq(let list):
                for sub in list { visit(sub) }
            case .tryCatch(let tb, _, _, _, let keepOuter) where keepOuter:
                for sub in tb { visit(sub) }
            default:
                break
            }
        }
        for s in stmts { visit(s) }
        return out
    }

    /// `emptyInitUnboxed: false` skips the EMPTY store for unboxed bindings. That is safe where
    /// control flow cannot reach code after a declaration without running it (a plain block): reads
    /// before the declaration are compile-time TDZ errors, and only a closure, which would box the
    /// binding, could read it at another time. Switch cases share one scope and can jump past a
    /// declaration, so they keep the store. `boxesAll` makes a cell for each binding.
    private func preRegisterLexDecls(in stmts: [Stmt], fb: FuncBuilder, emptyInitUnboxed: Bool = true, boxesAll: Bool = false) throws {
        let decls = collectImmediateLexDecls(in: stmts)
        for (name, kind) in decls {
            if fb.lookupLocalIndexAtCurrentDepth(name) != nil { continue }
            if let envReg = fb.envReg, fb.scopeDepth == 0, fb.spillSlots[name] != nil {
                let boxed = boxesAll || fb.shouldBox(name) || fb.trackDebugLocals
                fb.addLocal(.init(name: name, reg: envReg, isBoxed: boxed, isConst: kind.isConstLike, declKind: kind, depth: 0, isUninitialized: true))
                continue
            }
            let r = try fb.allocReg()
            let boxed = boxesAll || fb.shouldBox(name)
            if boxed {
                let emptyR = try fb.allocReg()
                fb.emit(Insn.abc(CH_OP_LOAD_IMM, a: emptyR, b: 4))
                fb.emit(Insn.abc(CH_OP_NEW_CELL, a: r, b: emptyR))
                fb.nextReg -= 1
            } else if emptyInitUnboxed {
                fb.emit(Insn.abc(CH_OP_LOAD_IMM, a: r, b: 4))
            }
            fb.addLocal(.init(
                name: name,
                reg: r,
                isBoxed: boxed,
                isConst: kind.isConstLike,
                declKind: kind,
                depth: fb.scopeDepth,
                isUninitialized: true
            ))
        }
    }

    private func hoistBlockFuncDecls(in stmts: [Stmt], fb: FuncBuilder) throws {
        let isGlobalScope = (fb.isTopLevel || fb.evalVarMode == .globalSloppy || fb.evalVarMode == .localSloppy) && fb.scopeDepth == 0
        if !isGlobalScope {
            for s in stmts {
                if case .funcDecl(let fnName, _, _, _, _, _, _, _, _, _) = s {
                    if fb.lookupLocalIndexAtCurrentDepth(fnName) == nil {
                        let r = try fb.allocReg()
                        let boxed = fb.shouldBox(fnName)
                        if boxed {
                            let undefR = try fb.allocReg()
                            fb.emit(Insn.abc(CH_OP_LOAD_IMM, a: undefR, b: 0))
                            fb.emit(Insn.abc(CH_OP_NEW_CELL, a: r, b: undefR))
                            fb.nextReg -= 1
                        } else {
                            fb.emit(Insn.abc(CH_OP_LOAD_IMM, a: r, b: 0))
                        }
                        fb.addLocal(.init(name: fnName, reg: r, isBoxed: boxed, isConst: false, declKind: .letKind, depth: fb.scopeDepth))
                    }
                }
            }
        }
        for s in stmts {
            if case .funcDecl = s {
                try emitStmt(s, fb: fb)
            }
        }
    }

    private static func validateLexicalScope(_ stmts: [Stmt], paramNames: Set<String> = []) throws {
        var lexNames: Set<String> = []
        var varNames: Set<String> = []
        func checkStmt(_ s: Stmt) throws {
            switch s {
            case .varDecl(let kind, let name, _):
                if name.hasPrefix("__ch_") { return }
                if kind == .letKind || kind == .constKind {
                    if !lexNames.insert(name).inserted || varNames.contains(name) || paramNames.contains(name) {
                        throw CompileError.codegenError("SyntaxError: Identifier '\(name)' has already been declared")
                    }
                } else {
                    if lexNames.contains(name) {
                        throw CompileError.codegenError("SyntaxError: Identifier '\(name)' has already been declared")
                    }
                    varNames.insert(name)
                }
            case .classDecl(let name, _, _, _, _, _, _):
                if !lexNames.insert(name).inserted || varNames.contains(name) || paramNames.contains(name) {
                    throw CompileError.codegenError("SyntaxError: Identifier '\(name)' has already been declared")
                }
            case .seq(let list):
                for item in list { try checkStmt(item) }
            default:
                break
            }
        }
        for s in stmts { try checkStmt(s) }
    }

    private var upvalueTables: [Int: [FuncBuilder.UpvalueRef]] = [:]
    /// FuncBuilder.closureTargets of every finished function, by function id.
    private var closureTargets: [Int: [Int]] = [:]

    // MARK: - Statement Emission

    /// Emits what `break`, `continue`, and `return` do before they jump: leave the active `try`
    /// handlers, run the `finally` blocks, and close the iterators of `for...of` loops, from the
    /// innermost one to the target. `targetLoopIdx` is -1 for `return`.
    func emitAbruptTryCleanup(targetLoopIdx: Int, isContinue: Bool = false, fb: FuncBuilder) throws {
        let savedTryStack = fb.tryStack
        // `continue` does not close the iterator of its own loop.
        let minCloseIdx = targetLoopIdx < 0 ? 0 : (isContinue ? targetLoopIdx + 1 : targetLoopIdx)
        var loopIdx = fb.loopStack.count - 1
        func closeIterators(downTo minIdx: Int) throws {
            while loopIdx >= max(minIdx, minCloseIdx) {
                let loop = fb.loopStack[loopIdx]
                if let iterReg = loop.iterReg {
                    if loop.isAsyncIter {
                        try emitAsyncIterClose(iterReg: iterReg, fb: fb)
                    } else {
                        try emitIterClose(iterReg: iterReg, fb: fb)
                    }
                }
                loopIdx -= 1
            }
        }
        for idx in savedTryStack.indices.reversed() {
            let ctx = savedTryStack[idx]
            if targetLoopIdx >= 0 && ctx.loopDepth <= targetLoopIdx { break }
            // The loops inside this `try` come first.
            fb.tryStack = Array(savedTryStack[...idx])
            try closeIterators(downTo: ctx.loopDepth)
            fb.tryStack.removeLast()
            fb.emit(Insn.abc(CH_OP_LEAVE_TRY))
            if let (iterReg, doneReg) = ctx.pendingIter {
                let jmpDone = fb.emit(Insn.asbx(CH_OP_JMP_TRUE, a: doneReg, sbx: 0))
                try emitIterClose(iterReg: iterReg, fb: fb)
                fb.patchJump(at: jmpDone, target: fb.code.count)
            }
            if let fin = ctx.finallyBody { try emitFinallyCopy(fin, scope: ctx, fb: fb) }
        }
        try closeIterators(downTo: minCloseIdx)
        fb.tryStack = savedTryStack
    }

    /// Emits a copy of the `finally` block of `scope` for a jump out of its `try`. The code sees
    /// the variables, loops, and labels of the `try` statement.
    private func emitFinallyCopy(_ body: [Stmt], scope: FuncBuilder.TryContext, fb: FuncBuilder) throws {
        let saved = (locals: fb.locals, loops: fb.loopStack, scopeDepth: fb.scopeDepth, withDepth: fb.localWithDepth, labels: fb.activeLabels)
        fb.locals.truncate(to: scope.localsCount)
        fb.loopStack.removeSubrange(scope.loopDepth...)
        fb.scopeDepth = scope.scopeDepth
        fb.localWithDepth = scope.localWithDepth
        fb.activeLabels = scope.activeLabels
        try emitFinallyBlock(body, completionReg: nil, fb: fb)
        fb.locals = saved.locals
        // Jumps in the `finally` block to the loops around the `try` need their targets later.
        fb.loopStack += saved.loops[scope.loopDepth...]
        fb.scopeDepth = saved.scopeDepth
        fb.localWithDepth = saved.withDepth
        fb.activeLabels = saved.labels
    }

    /// Throws if the function needs an operand that the bytecode cannot hold.
    private func checkOperands(_ fb: FuncBuilder) throws {
        guard let what = fb.operandOverflow else { return }
        let isStep = fb.isArrow && ResumableFunctions.Kind(stepName: fb.name) != nil
        throw CompileError.codegenError("Function '\(isStep ? fb.parent?.name ?? fb.name : fb.name)' has too many \(what) for the bytecode operands")
    }

    private func emitFinallyBlock(_ body: [Stmt], completionReg: UInt8?, fb: FuncBuilder) throws {
        // The code has two or more copies of each `finally` block, so blocks inside each other double the code at each level.
        // Stop when the function is too large already.
        try checkOperands(fb)
        fb.scopeDepth += 1
        let localsBefore = fb.locals.count
        var innerCompletion: UInt8? = nil
        if let completionReg {
            let r = try fb.allocReg()
            fb.emit(Insn.abc(CH_OP_LOAD_IMM, a: r, b: 0))
            fb.finallyCompStack.append((outer: completionReg, inner: r))
            innerCompletion = r
        }
        try preRegisterLexDecls(in: body, fb: fb)
        try hoistBlockFuncDecls(in: body, fb: fb)
        for s in body {
            if case .funcDecl = s { continue }
            try emitStmt(s, fb: fb, completionReg: innerCompletion)
        }
        if innerCompletion != nil { fb.finallyCompStack.removeLast() }
        fb.popLocals(to: localsBefore)
        fb.scopeDepth -= 1
    }

    private func emitIterClose(iterReg: UInt8, fb: FuncBuilder) throws {
        let saved = fb.nextReg
        try emitHelperCall("__ch_iter_close", [.reg(iterReg)], into: try fb.allocReg(), fb: fb)
        fb.nextReg = saved
    }

    /// `f = __ch_block_fn(f)`: copies the function in the block variable `f` to the `var` with that name.
    private func emitBlockFunctionCopy(_ name: String, fb: FuncBuilder) throws {
        let valueReg = try emitExprRead(.identifier(name), fb: fb, allowDirectLocal: true)
        // The store must not see the block variable, or a `catch` parameter with this name.
        let locals = fb.locals
        var index = fb.locals.index(of: name)
        while let i = index {
            fb.locals.truncate(to: i)
            index = fb.locals.index(of: name)
            if let outer = index, fb.locals[outer].declKind == .varKind { break }
        }
        try emitStore(target: .identifier(name), valueReg: valueReg, fb: fb, skipWithLookup: true)
        fb.locals = locals
    }

    @inline(never)
    private func emitExprStmt(_ e: Expr, fb: FuncBuilder, completionReg: UInt8?, savedReg: UInt8) throws {
        if let name = BlockFunctions.copiedName(e) {
            try emitBlockFunctionCopy(name, fb: fb)
            fb.nextReg = savedReg
            return
        }
        if let cr = completionReg {
            try emitExpr(e, into: cr, fb: fb)
            fb.nextReg = savedReg
            return
        }
        if fb.inClassFieldScope && !fb.isDirectEval,
           case .call(.identifier("__ch_def_field"), let args) = e,
           args.count == 3,
           case .string(let propName) = args[1] {
            let objReg = try emitExprRead(args[0], fb: fb, allowDirectLocal: true)
            let valReg = try emitExprRead(args[2], fb: fb, allowDirectLocal: true)
            let atom = internAtom(propName)
            let ic = fb.allocIC()
            fb.emit(Insn.abc(CH_OP_SET_PROP, a: objReg, b: valReg, c: 1))
            fb.emit(Insn.propExt(atomId: atom, icIdx: ic))
            fb.nextReg = savedReg
            return
        }
        if case .update(_, let isInc, .identifier(let name)) = e,
           !fb.needsWithLookup(name), !fb.needsEvarLookup(name),
           let local = fb.lookupLocal(name), fb.isDirectReg(local), !local.isConst, !local.isUninitialized,
           !(fb.isStrict && (name == "eval" || name == "arguments")) {
            fb.emit(Insn.abc(isInc ? CH_OP_INC_REG : CH_OP_DEC_REG, a: local.reg))
            fb.nextReg = savedReg
            return
        }
        if case .update(false, let isInc, let target) = e {
            let tmp = try fb.allocReg()
            try emitUpdateExpr(isPrefix: true, isIncrement: isInc, target: target, into: tmp, fb: fb, savedReg: savedReg, resultUnused: true)
            fb.nextReg = savedReg
            return
        }
        if case .assign(.identifier(let name), let op, let rhs) = e,
           !fb.needsWithLookup(name), !fb.needsEvarLookup(name),
           let local = fb.lookupLocal(name), fb.isDirectReg(local), !local.isConst, !local.isUninitialized,
           !(fb.isStrict && (name == "eval" || name == "arguments")),
           op != .andAssign && op != .orAssign && op != .nullishAssign {
            if op == .assign && canEmitIntoLocal(name, rhs, fb: fb) {
                try emitExprForLocalBinding(name: name, expr: rhs, into: local.reg, fb: fb)
                fb.nextReg = savedReg
                return
            } else if op != .assign && op != .expAssign && (Self.isSideEffectFree(rhs) || !Self.mayAssignLocal(name, in: rhs)) {
                // `x op= rhs` reads x before rhs, but rhs cannot change an unboxed local that it does
                // not assign, so reading x after rhs gives the same value and needs no copy.
                let rr = try emitExprRead(rhs, fb: fb, allowDirectLocal: true)
                fb.emit(Insn.abc(Self.compoundOpcode(op), a: local.reg, b: local.reg, c: rr))
                fb.nextReg = savedReg
                return
            }
        }
        if case .assign(.member(let obj, let prop), .assign, let rhs) = e {
            let objAllowDirect: Bool
            if case .identifier(let objName) = obj {
                objAllowDirect = Self.isSideEffectFree(rhs) || !Self.mayAssignLocal(objName, in: rhs)
            } else {
                objAllowDirect = Self.isSideEffectFree(rhs)
            }
            let objReg = try emitExprRead(obj, fb: fb, allowDirectLocal: objAllowDirect)
            let valReg = try emitExprRead(rhs, fb: fb, allowDirectLocal: true)
            let atom = internAtom(prop)
            let ic = fb.allocIC()
            fb.emit(Insn.abc(CH_OP_SET_PROP, a: objReg, b: valReg))
            fb.emit(Insn.propExt(atomId: atom, icIdx: ic))
            fb.nextReg = savedReg
            return
        }
        if case .assign(.index(let obj, let idx), .assign, let rhs) = e {
            let objAllowDirect: Bool
            if case .identifier(let objName) = obj {
                objAllowDirect = (Self.isSideEffectFree(idx) || !Self.mayAssignLocal(objName, in: idx)) &&
                                 (Self.isSideEffectFree(rhs) || !Self.mayAssignLocal(objName, in: rhs))
            } else {
                objAllowDirect = Self.isSideEffectFree(idx) && Self.isSideEffectFree(rhs)
            }
            let idxAllowDirect: Bool
            if case .identifier(let idxName) = idx {
                idxAllowDirect = Self.isSideEffectFree(rhs) || !Self.mayAssignLocal(idxName, in: rhs)
            } else {
                idxAllowDirect = Self.isSideEffectFree(rhs)
            }
            let objReg = try emitExprRead(obj, fb: fb, allowDirectLocal: objAllowDirect)
            let idxReg = try emitExprRead(idx, fb: fb, allowDirectLocal: idxAllowDirect)
            let valReg = try emitExprRead(rhs, fb: fb, allowDirectLocal: true)
            fb.emit(Insn.abc(CH_OP_SET_ELEM, a: objReg, b: idxReg, c: valReg))
            fb.nextReg = savedReg
            return
        }
        let tmp = try fb.allocReg()
        try emitExpr(e, into: tmp, fb: fb)
        fb.nextReg = savedReg
    }

    func emitStmt(_ stmt: Stmt, fb: FuncBuilder, completionReg: UInt8? = nil) throws {
        try stackGuard.check()
        if let position = fb.pendingStatementPosition {
            switch stmt {
            case .sourcePos, .lazyBody, .funcDecl:
                break
            default:
                fb.pendingStatementPosition = nil
                fb.notePosition(line: position.line, column: position.column)
                if emitDebugStatements {
                    // One marker for each statement, at the pc that the position table records.
                    // @ref LLP 0001#source-positions-and-debugger-markers -- breakpoints find the marker at the pc of the table entry
                    fb.emit(Insn.abc(CH_OP_NOP, a: UInt8(CH_NOP_STATEMENT)))
                }
            }
        }
        let savedReg = fb.nextReg
        switch stmt {
        case .expr(let e):
            try emitExprStmt(e, fb: fb, completionReg: completionReg, savedReg: savedReg)

        case .varDecl(let kind, let name, let initExpr):
            try emitVarDeclStmt(kind: kind, name: name, initExpr: initExpr, fb: fb, savedReg: savedReg)

        case .seq(let stmts):
            // Declarations, also with patterns: they have no completion value.
            if let pattern = ArrayPatternDeclaration(stmts), try emitArrayPatternDeclaration(pattern, fb: fb) { break }
            for s in stmts {
                try emitStmt(s, fb: fb)
            }

        case .block(let stmts):
            try Self.validateLexicalScope(stmts)
            fb.scopeDepth += 1
            let localCount = fb.locals.count
            try preRegisterLexDecls(in: stmts, fb: fb, emptyInitUnboxed: false)
            try hoistBlockFuncDecls(in: stmts, fb: fb)
            for s in stmts {
                if case .funcDecl = s { continue }
                try emitStmt(s, fb: fb, completionReg: completionReg)
            }
            fb.popLocals(to: localCount)
            fb.scopeDepth -= 1
            fb.nextReg = savedReg

        case .labeled(let label, let body):
            guard fb.activeLabels.insert(label).inserted else {
                throw CompileError.codegenError("SyntaxError: Label '\(label)' has already been declared")
            }
            defer { fb.activeLabels.remove(label) }
            switch body {
            case .whileStmt, .doWhileStmt, .forStmt, .forInStmt, .forOfStmt, .forAwaitOfStmt, .switchStmt:
                let prevPending = fb.pendingLabel
                fb.pendingLabel = label
                try emitStmt(body, fb: fb, completionReg: completionReg)
                fb.pendingLabel = prevPending
            default:
                fb.pushLoop(.init(isSwitch: false, isBlock: true, label: label))
                try emitStmt(body, fb: fb, completionReg: completionReg)
                let exitTarget = fb.code.count
                let patch = fb.loopStack.removeLast()
                for j in patch.breakJumps { fb.patchJump(at: j, target: exitTarget) }
            }

        case .withStmt(let objExpr, let body):
            let objReg = try fb.allocReg()
            try emitExpr(objExpr, into: objReg, fb: fb)
            let prevReg = try fb.allocReg()
            if fb.hasActiveWith {
                try emitExpr(.identifier("__ch_with_env"), into: prevReg, fb: fb)
            } else {
                fb.emit(Insn.abc(CH_OP_LOAD_IMM, a: prevReg, b: 0)) // undefined
            }
            let envReg = try fb.allocReg()
            let newDepth = fb.totalWithDepth + 1
            let base = try fb.allocContiguous(4)
            try emitExpr(.identifier("__ch_with_push"), into: base, fb: fb)
            fb.emit(Insn.abc(CH_OP_MOVE, a: base &+ 1, b: prevReg))
            fb.emit(Insn.abc(CH_OP_MOVE, a: base &+ 2, b: objReg))
            try emitExpr(.number(Double(newDepth)), into: base &+ 3, fb: fb)
            fb.emit(Insn.abc(CH_OP_CALL, a: envReg, b: base, c: 3))
            fb.nextReg = envReg &+ 1

            fb.scopeDepth += 1
            fb.localWithDepth += 1
            let localCount = fb.locals.count
            fb.addLocal(.init(name: "__ch_with_env", reg: envReg, isBoxed: false, isConst: true, declKind: .constKind, depth: fb.scopeDepth, withDepthAtDecl: fb.totalWithDepth))
            if let cr = completionReg {
                fb.emit(Insn.abc(CH_OP_LOAD_IMM, a: cr, b: 0))
            }
            try emitStmt(body, fb: fb, completionReg: completionReg)
            fb.popLocals(to: localCount)
            fb.localWithDepth -= 1
            fb.scopeDepth -= 1
            fb.nextReg = savedReg

        case .debuggerStmt:
            // The interpreter reports this marker to the debugger hook. Without a debugger it
            // does nothing (see CH_NOP_DEBUGGER_STMT).
            fb.emit(Insn.abc(CH_OP_NOP, a: UInt8(CH_NOP_DEBUGGER_STMT)))

        case .sourcePos(let line, let col):
            // The position goes to the next statement that emits code here. A function
            // declaration is hoisted and emits its code at the start of its scope, so it gets
            // no position and no marker: a debugger does not stop on it.
            fb.pendingStatementPosition = (line, col)

        case .lazyBody:
            break

        case .ifStmt(let cond, let thenBranch, let elseBranch):
            let falseJumps: [Int]
            if let cr = completionReg {
                let condReg = try fb.allocReg()
                try emitExpr(cond, into: condReg, fb: fb)
                fb.emit(Insn.abc(CH_OP_LOAD_IMM, a: cr, b: 0))
                falseJumps = [fb.emit(Insn.asbx(CH_OP_JMP_FALSE, a: condReg, sbx: 0))]
            } else {
                falseJumps = try emitBranchIf(cond, jumpIfTrue: false, fb: fb)
            }
            fb.nextReg = savedReg
            try emitStmt(thenBranch, fb: fb, completionReg: completionReg)
            if let elseBranch {
                let jmpEnd = fb.emit(Insn.asbx(CH_OP_JMP, a: 0, sbx: 0))
                let elseStart = fb.code.count
                for j in falseJumps { fb.patchJump(at: j, target: elseStart) }
                try emitStmt(elseBranch, fb: fb, completionReg: completionReg)
                fb.patchJump(at: jmpEnd, target: fb.code.count)
            } else {
                let afterIf = fb.code.count
                for j in falseJumps { fb.patchJump(at: j, target: afterIf) }
            }

        case .whileStmt(let cond, let body):
            let lbl = fb.pendingLabel; fb.pendingLabel = nil
            if let cr = completionReg {
                fb.emit(Insn.abc(CH_OP_LOAD_IMM, a: cr, b: 0))
            }
            let loopStart = fb.code.count
            fb.pushLoop(.init(isSwitch: false, isBlock: false, label: lbl))
            let exitJumps = try emitBranchIf(cond, jumpIfTrue: false, fb: fb)
            fb.nextReg = savedReg
            try emitStmt(body, fb: fb, completionReg: completionReg)
            let continueTarget = loopStart
            let backJmp = fb.emit(Insn.asbx(CH_OP_JMP, a: 0, sbx: 0))
            fb.patchJump(at: backJmp, target: loopStart)
            let exitTarget = fb.code.count
            for j in exitJumps { fb.patchJump(at: j, target: exitTarget) }
            let patch = fb.loopStack.removeLast()
            for j in patch.breakJumps { fb.patchJump(at: j, target: exitTarget) }
            for j in patch.continueJumps { fb.patchJump(at: j, target: continueTarget) }

        case .doWhileStmt(let body, let cond):
            let lbl = fb.pendingLabel; fb.pendingLabel = nil
            if let cr = completionReg {
                fb.emit(Insn.abc(CH_OP_LOAD_IMM, a: cr, b: 0))
            }
            let loopStart = fb.code.count
            fb.pushLoop(.init(isSwitch: false, isBlock: false, label: lbl))
            try emitStmt(body, fb: fb, completionReg: completionReg)
            let continueTarget = fb.code.count
            let backJumps = try emitBranchIf(cond, jumpIfTrue: true, fb: fb)
            for j in backJumps { fb.patchJump(at: j, target: loopStart) }
            fb.nextReg = savedReg
            let exitTarget = fb.code.count
            let patch = fb.loopStack.removeLast()
            for j in patch.breakJumps { fb.patchJump(at: j, target: exitTarget) }
            for j in patch.continueJumps { fb.patchJump(at: j, target: continueTarget) }

        case .switchStmt(let discriminant, let cases):
            try emitSwitchStmt(discriminant: discriminant, cases: cases, fb: fb, completionReg: completionReg, savedReg: savedReg)

        case .forStmt(let initStmt, let cond, let update, let body):
            let lbl = fb.pendingLabel; fb.pendingLabel = nil
            if let cr = completionReg {
                fb.emit(Insn.abc(CH_OP_LOAD_IMM, a: cr, b: 0))
            }
            fb.scopeDepth += 1
            let localCount = fb.locals.count
            let initCaptureStart = fb.capturedLocalRegs.count
            if let initStmt {
                try preRegisterLexDecls(in: [initStmt], fb: fb)
                try emitStmt(initStmt, fb: fb)
            }
            // ES6 per-iteration bindings (CreatePerIterationEnvironment): a `let` of the head that a
            // closure captures gets a fresh cell with the current value before the first test and
            // after each iteration, so every iteration's closures see their own binding.
            let perIterationCells = fb.locals[localCount...].filter {
                $0.isBoxed && $0.declKind == .letKind && $0.depth == fb.scopeDepth
            }.map(\.reg)
            func emitPerIterationCopy(_ regs: [UInt8]) throws {
                for reg in regs {
                    let tmp = try fb.allocReg()
                    fb.emit(Insn.abc(CH_OP_LOAD_CELL, a: tmp, b: reg))
                    fb.emit(Insn.abc(CH_OP_NEW_CELL, a: reg, b: tmp))
                    fb.nextReg -= 1
                }
            }
            // The copy before the first test only matters for closures made in the head itself.
            let initCaptures = Set(fb.capturedLocalRegs[initCaptureStart...])
            try emitPerIterationCopy(fb.forceBoxAllLocals ? perIterationCells : perIterationCells.filter { initCaptures.contains($0) })
            let loopStart = fb.code.count
            fb.pushLoop(.init(isSwitch: false, isBlock: false, label: lbl))
            var exitJumps: [Int] = []
            if let cond {
                exitJumps = try emitBranchIf(cond, jumpIfTrue: false, fb: fb)
            }
            try emitStmt(body, fb: fb, completionReg: completionReg)
            let continueTarget = fb.code.count
            try emitPerIterationCopy(perIterationCells)
            if let update {
                try emitStmt(.expr(update), fb: fb)
            }
            let backJmp = fb.emit(Insn.asbx(CH_OP_JMP, a: 0, sbx: 0))
            fb.patchJump(at: backJmp, target: loopStart)
            let exitTarget = fb.code.count
            for j in exitJumps { fb.patchJump(at: j, target: exitTarget) }
            let patch = fb.loopStack.removeLast()
            for j in patch.breakJumps { fb.patchJump(at: j, target: exitTarget) }
            for j in patch.continueJumps { fb.patchJump(at: j, target: continueTarget) }
            fb.popLocals(to: localCount)
            fb.scopeDepth -= 1
            fb.nextReg = savedReg

        case .forInStmt(let isDecl, let declKind, let target, let iterable, let body):
            try emitIterLoop(isForIn: true, isDecl: isDecl, declKind: declKind, target: target, iterable: iterable, body: body, fb: fb, savedReg: savedReg, completionReg: completionReg)

        case .forOfStmt(let isDecl, let declKind, let target, let iterable, let body):
            try emitIterLoop(isForIn: false, isDecl: isDecl, declKind: declKind, target: target, iterable: iterable, body: body, fb: fb, savedReg: savedReg, completionReg: completionReg)

        case .forAwaitOfStmt(let isDecl, let declKind, let target, let iterable, let body):
            guard let kind = fb.step?.kind, kind != .generator else {
                throw CompileError.codegenError("SyntaxError: for await is only valid in async functions")
            }
            try emitIterLoop(isForIn: false, isAwait: true, isDecl: isDecl, declKind: declKind, target: target, iterable: iterable, body: body, fb: fb, savedReg: savedReg, completionReg: completionReg)

        case .breakStmt(let label):
            let targetIdx: Int
            if let label {
                guard let idx = fb.loopStack.lastIndex(where: { $0.label == label }) else {
                    throw CompileError.codegenError("SyntaxError: Undefined label '\(label)'")
                }
                targetIdx = idx
            } else {
                guard let idx = fb.loopStack.lastIndex(where: { !$0.isBlock }) else {
                    throw CompileError.codegenError("'break' outside loop or switch")
                }
                targetIdx = idx
            }
            if let finTop = fb.finallyCompStack.last, let rootOuter = fb.finallyCompStack.first?.outer {
                fb.emit(Insn.abc(CH_OP_MOVE, a: rootOuter, b: finTop.inner))
            }
            try emitAbruptTryCleanup(targetLoopIdx: targetIdx, fb: fb)
            let j = fb.emit(Insn.asbx(CH_OP_JMP, a: 0, sbx: 0))
            fb.loopStack[targetIdx].breakJumps.append(j)

        case .continueStmt(let label):
            let targetIdx: Int
            if let label {
                guard let idx = fb.loopStack.lastIndex(where: { $0.label == label && !$0.isSwitch && !$0.isBlock }) else {
                    throw CompileError.codegenError("SyntaxError: Undefined loop label '\(label)'")
                }
                targetIdx = idx
            } else {
                guard let idx = fb.loopStack.lastIndex(where: { !$0.isSwitch && !$0.isBlock }) else {
                    throw CompileError.codegenError("'continue' outside loop")
                }
                targetIdx = idx
            }
            if let finTop = fb.finallyCompStack.last, let rootOuter = fb.finallyCompStack.first?.outer {
                fb.emit(Insn.abc(CH_OP_MOVE, a: rootOuter, b: finTop.inner))
            }
            try emitAbruptTryCleanup(targetLoopIdx: targetIdx, isContinue: true, fb: fb)
            let j = fb.emit(Insn.asbx(CH_OP_JMP, a: 0, sbx: 0))
            fb.loopStack[targetIdx].continueJumps.append(j)

        case .returnStmt(let expr) where fb.step != nil:
            try emitStepReturn(expr, fb: fb)

        case .returnStmt(let expr):
            if fb.tryStack.isEmpty && fb.derivedThisReg == nil, let expr {
                if fb.isStrict && !fb.isTopLevel && !fb.isDirectEval && Self.hasTailCallCandidate(expr) {
                    try emitTailReturn(expr, fb: fb, savedReg: savedReg)
                    fb.nextReg = savedReg
                    break
                }
                let r = try emitExprRead(expr, fb: fb, allowDirectLocal: true)
                fb.emit(Insn.abc(CH_OP_RET, a: r))
                fb.nextReg = savedReg
                break
            }
            let r = try fb.allocReg()
            if let expr {
                try emitExpr(expr, into: r, fb: fb)
            } else {
                fb.emit(Insn.abc(CH_OP_LOAD_IMM, a: r, b: 0))
            }
            // Run `finally` blocks and `for-of` IteratorClose BEFORE checking derived constructor `this`
            // so `finally { super(); }`, `finally { return {}; }`, or iterator return() can initialize/override `this`.
            try emitAbruptTryCleanup(targetLoopIdx: -1, fb: fb)
            if fb.returnsPromise {
                try emitHelperCall("__ch_promise_resolve", [.reg(r)], into: r, fb: fb)
            }
            if let tr = fb.derivedThisReg {
                if expr != nil {
                    let undefR = try fb.allocReg()
                    let isUndefR = try fb.allocReg()
                    fb.emit(Insn.abc(CH_OP_LOAD_IMM, a: undefR, b: 0))
                    fb.emit(Insn.abc(CH_OP_STRICT_EQ, a: isUndefR, b: r, c: undefR))
                    let jmpKeep = fb.emit(Insn.asbx(CH_OP_JMP_FALSE, a: isUndefR, sbx: 0))
                    // @ref LLP 0007#es2025-class-super-and-tryfinally-lowerings -- Peek boxed __ch_this without throwing in callee so caller realm throws ReferenceError
                    if let localThis = fb.lookupLocal("__ch_this"), localThis.isBoxed {
                        let peekBase = try fb.allocContiguous(2)
                        try emitExpr(.identifier("__ch_peek_this_cell"), into: peekBase, fb: fb)
                        fb.emit(Insn.abc(CH_OP_MOVE, a: peekBase &+ 1, b: localThis.reg))
                        fb.emit(Insn.abc(CH_OP_CALL, a: r, b: peekBase, c: 1))
                    } else if tr != r {
                        fb.emit(Insn.abc(CH_OP_MOVE, a: r, b: tr))
                    }
                    fb.patchJump(at: jmpKeep, target: fb.code.count)
                } else {
                    if let localThis = fb.lookupLocal("__ch_this"), localThis.isBoxed {
                        let peekBase = try fb.allocContiguous(2)
                        try emitExpr(.identifier("__ch_peek_this_cell"), into: peekBase, fb: fb)
                        fb.emit(Insn.abc(CH_OP_MOVE, a: peekBase &+ 1, b: localThis.reg))
                        fb.emit(Insn.abc(CH_OP_CALL, a: r, b: peekBase, c: 1))
                    } else if tr != r {
                        fb.emit(Insn.abc(CH_OP_MOVE, a: r, b: tr))
                    }
                }
            }
            fb.emit(Insn.abc(CH_OP_RET, a: r))
            fb.nextReg = savedReg

        case .throwStmt(let expr):
            let r = try emitExprRead(expr, fb: fb, allowDirectLocal: true)
            fb.emit(Insn.abc(CH_OP_THROW, a: r))
            fb.nextReg = savedReg

        case .tryCatch(let tryBody, let catchVar, let catchBody, let finallyBody, let keepOuterScope):
            try emitTryCatchStmt(tryBody: tryBody, catchVar: catchVar, catchBody: catchBody, finallyBody: finallyBody, keepOuterScope: keepOuterScope, fb: fb, completionReg: completionReg, savedReg: savedReg)

        case .funcDecl(let name, let params, let formalLength, let restParam, let body, let isNonConstructor, let hasNonSimpleParams, let generatorKind, let typeHints, let source):
            if fb.isStrict && (name == "eval" || name == "arguments") {
                throw CompileError.codegenError("SyntaxError: Unexpected eval or arguments in strict mode")
            }
            let fnDisplayName = name.hasPrefix("__ch_def") ? "default" : name
            let fnId = try compileFunction(
                name: fnDisplayName,
                params: params,
                formalLength: formalLength,
                restParam: restParam,
                body: body,
                parent: fb,
                isTopLevel: false,
                isNonConstructor: isNonConstructor,
                hasNonSimpleParams: hasNonSimpleParams,
                generatorKind: generatorKind,
                homeObjectExpr: name.hasPrefix("$ch_") ? fb.homeObjectExpr : nil,
                source: source,
                typeHints: typeHints
            )
            let clReg = try fb.allocReg()
            try emitNewClosure(fnId: fnId, into: clReg, fb: fb)
            if fb.isTopLevel && fb.scopeDepth == 0 {
                let tmp = try fb.allocReg()
                let base = try fb.allocContiguous(4)
                try emitExpr(.identifier("__ch_decl_func"), into: base, fb: fb)
                try emitExpr(.string(name), into: base &+ 1, fb: fb)
                fb.emit(Insn.abc(CH_OP_MOVE, a: base &+ 2, b: clReg))
                fb.emit(Insn.abc(CH_OP_LOAD_IMM, a: base &+ 3, b: 2))
                fb.emit(Insn.abc(CH_OP_CALL, a: tmp, b: base, c: 3))
            } else if fb.evalVarMode == .globalSloppy && fb.scopeDepth == 0 {
                let tmp = try fb.allocReg()
                let base = try fb.allocContiguous(4)
                try emitExpr(.identifier("__ch_decl_func"), into: base, fb: fb)
                try emitExpr(.string(name), into: base &+ 1, fb: fb)
                fb.emit(Insn.abc(CH_OP_MOVE, a: base &+ 2, b: clReg))
                fb.emit(Insn.abc(CH_OP_LOAD_IMM, a: base &+ 3, b: 3)) // configurable = true
                fb.emit(Insn.abc(CH_OP_CALL, a: tmp, b: base, c: 3))
            } else if fb.evalVarMode == .localSloppy && fb.scopeDepth == 0 {
                let tmp = try fb.allocReg()
                let base = try fb.allocContiguous(4)
                try emitExpr(.identifier("__ch_eval_decl_func"), into: base, fb: fb)
                try emitExpr(.identifier("__ch_eval_env"), into: base &+ 1, fb: fb)
                try emitExpr(.string(name), into: base &+ 2, fb: fb)
                fb.emit(Insn.abc(CH_OP_MOVE, a: base &+ 3, b: clReg))
                fb.emit(Insn.abc(CH_OP_CALL, a: tmp, b: base, c: 3))
            } else if let local = fb.lookupLocal(name) {
                try emitStoreLocal(local, from: clReg, fb: fb)
            } else if fb.sharedParams.contains(name) {
                try emitStore(target: .identifier(name), valueReg: clReg, fb: fb)
            }
            fb.nextReg = savedReg

        case .classDecl(let name, let superClass, let ctor, let methods, let fields, let staticBlocks, let source):
            if fb.isStrict && (name == "eval" || name == "arguments") {
                throw CompileError.codegenError("SyntaxError: Unexpected eval or arguments in strict mode")
            }
            let ctorReg = try fb.allocReg()
            try emitClassValue(name: name, superClass: superClass, ctor: ctor, methods: methods, fields: fields, staticBlocks: staticBlocks, source: source, into: ctorReg, fb: fb)
            if fb.isTopLevel && fb.scopeDepth == 0 {
                let tmp = try fb.allocReg()
                let base = try fb.allocContiguous(4)
                try emitExpr(.identifier("__ch_decl_lex"), into: base, fb: fb)
                try emitExpr(.string(name), into: base &+ 1, fb: fb)
                fb.emit(Insn.abc(CH_OP_MOVE, a: base &+ 2, b: ctorReg))
                fb.emit(Insn.abc(CH_OP_LOAD_IMM, a: base &+ 3, b: 2))
                fb.emit(Insn.abc(CH_OP_CALL, a: tmp, b: base, c: 3))
                fb.topLevelTdzNames.remove(name)
                fb.nextReg = savedReg
            } else if let idx = fb.lookupLocalIndexAtCurrentDepth(name), fb.locals[idx].isUninitialized {
                let local = fb.locals[idx]
                try emitStoreLocal(local, from: ctorReg, fb: fb)
                fb.locals[idx].isUninitialized = false
                fb.nextReg = savedReg
            } else {
                let boxed = fb.shouldBox(name)
                if boxed {
                    let cellReg = try fb.allocReg()
                    fb.emit(Insn.abc(CH_OP_NEW_CELL, a: cellReg, b: ctorReg))
                    fb.emit(Insn.abc(CH_OP_MOVE, a: ctorReg, b: cellReg))
                    fb.nextReg = ctorReg &+ 1
                } else {
                    fb.nextReg = ctorReg &+ 1
                }
                fb.addLocal(.init(name: name, reg: ctorReg, isBoxed: boxed, isConst: false, declKind: .letKind, depth: fb.scopeDepth))
            }
        }
    }

    private func emitClassValue(
        name: String?,
        superClass: Expr?,
        ctor: ClassMethod?,
        methods: [ClassMethod],
        fields: [ClassField],
        staticBlocks: [[Stmt]],
        source: SourceSpan?,
        into ctorReg: UInt8,
        fb: FuncBuilder
    ) throws {
        try stackGuard.check()
        let saved = fb.nextReg
        let savedLocalCount = fb.locals.count
        let classId = nextClassId
        nextClassId += 1

        let prevStrict = fb.isStrict
        fb.isStrict = true
        fb.scopeDepth += 1
        var pushedPrivScope = false
        defer {
            if pushedPrivScope {
                privateScopes.removeLast()
            }
            if fb.locals.count > savedLocalCount {
                fb.popLocals(to: savedLocalCount)
            }
            fb.scopeDepth -= 1
            fb.isStrict = prevStrict
            fb.nextReg = saved
        }

        // ES 15.7.14 ClassDefinitionEvaluation: open inner immutable class-name binding in TDZ
        // BEFORE evaluating the ClassHeritage (`extends`) expression.
        let clsBinding = "__ch_cls_\(classId)"
        let clsCellReg = try fb.allocReg()
        let uninitClsReg = try fb.allocReg()
        fb.emit(Insn.abc(CH_OP_LOAD_IMM, a: uninitClsReg, b: 4)) // CH_ETAG_EMPTY (TDZ)
        fb.emit(Insn.abc(CH_OP_NEW_CELL, a: clsCellReg, b: uninitClsReg))
        fb.nextReg -= 1
        fb.addLocal(.init(name: clsBinding, reg: clsCellReg, isBoxed: true, isConst: false, declKind: .letKind, depth: fb.scopeDepth))
        if let name, !name.isEmpty {
            fb.addLocal(.init(name: name, reg: clsCellReg, isBoxed: true, isConst: true, declKind: .constKind, depth: fb.scopeDepth))
        }

        // Evaluate superClass inside strict class scope (with inner class name in TDZ, before private scope)
        var superLocalName: String? = nil
        var superCtorReg: UInt8? = nil
        if let superClass {
            let sReg = try fb.allocReg()
            try emitExpr(superClass, into: sReg, fb: fb)
            let sName = "__ch_sup_\(classId)"
            fb.addLocal(.init(name: sName, reg: sReg, isBoxed: false, isConst: true, declKind: .constKind, depth: fb.scopeDepth))
            superLocalName = sName
            superCtorReg = sReg
        }
        let privateMembers = try emitPrivateNames(className: name ?? "", classId: classId, methods: methods, fields: fields, fb: fb)
        privateScopes.append(privateMembers.names)
        pushedPrivScope = true
        try emitPrivateMethods(methods, of: privateMembers, constructorName: clsBinding, fb: fb)

        // The computed names of fields run before the constructor function is created, because that
        // function captures them. The computed names of methods that come before such a field in the
        // source text run here too, so that all computed names run in source order (ES 15.7.14).
        var computedFieldKeyNames: [Int: String] = [:]
        var methodKeyRegs: [Int: UInt8] = [:]
        func emitComputedKey(_ ke: Expr) throws -> UInt8 {
            let kReg = try fb.allocReg()
            try emitExpr(ke, into: kReg, fb: fb)
            try emitToPropKey(from: kReg, expr: ke, into: kReg, fb: fb)
            return kReg
        }
        var methodsWithKeys = 0
        for (idx, f) in fields.enumerated() {
            guard let ke = f.keyExpr else { continue }
            while methodsWithKeys < min(f.methodsBefore, methods.count) {
                if let mke = methods[methodsWithKeys].keyExpr {
                    methodKeyRegs[methodsWithKeys] = try emitComputedKey(mke)
                }
                methodsWithKeys += 1
            }
            let kReg = try emitComputedKey(ke)
            let kName = "__ch_fk_\(classId)_\(idx)"
            fb.addLocal(.init(name: kName, reg: kReg, isBoxed: false, isConst: true, declKind: .constKind, depth: fb.scopeDepth))
            computedFieldKeyNames[idx] = kName
        }

        // Prepare instance initialization statements (the brand of the private methods + instance fields).
        var instInitStmts: [Stmt] = []
        let instHomeObj = Expr.member(.identifier(clsBinding), "prototype")
        let staticHomeObj = Expr.identifier(clsBinding)
        if let brandKey = privateMembers.instanceBrandDefinition {
            instInitStmts.append(.expr(.assign(.index(.this, brandKey), .assign, .bool(true))))
        }
        for (idx, f) in fields.enumerated() where !f.isStatic {
            if let position = f.position { instInitStmts.append(position) }
            let valExpr = f.initExpr ?? .undefined
            if f.isPrivate, let pName = f.name, let defineKey = privateMembers.names[pName]?.defineKey {
                instInitStmts.append(.expr(.assign(.index(.this, defineKey), .assign, valExpr)))
            } else if let kName = computedFieldKeyNames[idx] {
                instInitStmts.append(.expr(.call(.identifier("__ch_def_field"), [.this, .identifier(kName), valExpr])))
            } else if let fName = f.name {
                instInitStmts.append(.expr(.call(.identifier("__ch_def_field"), [.this, .string(fName), valExpr])))
            }
        }
        if !instInitStmts.isEmpty {
            instInitStmts = [.varDecl(kind: .varKind, name: "__ch_field_scope_start", initExpr: nil)]
                + instInitStmts
                + [.varDecl(kind: .varKind, name: "__ch_field_scope_end", initExpr: nil)]
        }

        let displayName = name ?? ""
        let ctorParams = ctor?.params ?? []
        let ctorFormalLen = ctor?.formalLength ?? 0
        var ctorBody: [Stmt]
        if let ctor {
            ctorBody = superClass != nil ? ctor.body : (instInitStmts + ctor.body)
        } else if superClass != nil {
            // Default derived constructor forwards all incoming arguments directly to the superclass
            // constructor without allocating `arguments` or consulting @@iterator (ECMA-262 15.7.14).
            ctorBody = [.expr(.superCall([.spread(.identifier("__ch_forward_args"))]))]
        } else {
            ctorBody = instInitStmts
        }
        if ctor == nil, let source, source.line > 0 {
            // The code of a constructor that the class does not have belongs to the class.
            ctorBody.insert(.sourcePos(line: source.line, col: source.column), at: 0)
        }
        ctorBody.append(superClass != nil ? .returnStmt(nil) : .returnStmt(.this))

        let ctorFnId = try compileFunction(
            name: displayName,
            params: ctorParams,
            formalLength: ctorFormalLen,
            restParam: ctor?.restParam,
            body: ctorBody,
            parent: fb,
            isTopLevel: false,
            isClassConstructor: true,
            forceStrict: true,
            derivedClassName: superClass != nil ? clsBinding : nil,
            superClassExpr: superLocalName.map { .identifier($0) },
            homeObjectExpr: instHomeObj,
            derivedFieldInitStmts: superClass != nil ? instInitStmts : [],
            currentClassCtorName: clsBinding,
            source: source,
            typeHints: ctor?.typeHints
        )
        try emitNewClosure(fnId: ctorFnId, into: ctorReg, fb: fb)
        fb.emit(Insn.abc(CH_OP_STORE_CELL, a: clsCellReg, b: ctorReg))

        // Build prototype object (allocate directly in old gen via closure's default prototype)
        let protoReg = try fb.allocReg()
        let protoAtom = internAtom("prototype")
        let icGP = fb.allocIC()
        fb.emit(Insn.abc(CH_OP_GET_PROP, a: protoReg, b: ctorReg))
        fb.emit(Insn.propExt(atomId: protoAtom, icIdx: icGP))
        if let superCtorReg {
            let tmpExt = try fb.allocReg()
            let extBase = try fb.allocContiguous(4)
            try emitExpr(.identifier("__ch_class_extends"), into: extBase, fb: fb)
            fb.emit(Insn.abc(CH_OP_MOVE, a: extBase &+ 1, b: ctorReg))
            fb.emit(Insn.abc(CH_OP_MOVE, a: extBase &+ 2, b: protoReg))
            fb.emit(Insn.abc(CH_OP_MOVE, a: extBase &+ 3, b: superCtorReg))
            fb.emit(Insn.abc(CH_OP_CALL, a: tmpExt, b: extBase, c: 3))
            fb.nextReg = protoReg &+ 1
        }

        // Install public methods/accessors (non-enumerable)
        for (mIdx, m) in methods.enumerated() where !m.isPrivate {
            let targetReg = m.isStatic ? ctorReg : protoReg
            let homeObj = m.isStatic ? staticHomeObj : instHomeObj
            let mDisplayName: String
            if let n = m.name {
                switch m.kind {
                case .method: mDisplayName = n
                case .getter: mDisplayName = "get \(n)"
                case .setter: mDisplayName = "set \(n)"
                }
            } else {
                mDisplayName = m.kind == .getter ? "get" : (m.kind == .setter ? "set" : "")
            }
            let mFnId = try compileFunction(
                name: mDisplayName,
                params: m.params,
                formalLength: m.formalLength,
                restParam: m.restParam,
                body: m.body,
                parent: fb,
                isTopLevel: false,
                isNonConstructor: true,
                hasNonSimpleParams: m.hasNonSimpleParams,
                generatorKind: m.generatorKind,
                forceStrict: true,
                homeObjectExpr: homeObj,
                source: m.source,
                typeHints: m.typeHints
            )
            let mReg = try fb.allocReg()
            try emitNewClosure(fnId: mFnId, into: mReg, fb: fb)

            let keyReg = try fb.allocReg()
            if let evaluated = methodKeyRegs[mIdx] {
                fb.emit(Insn.abc(CH_OP_MOVE, a: keyReg, b: evaluated))
            } else if let ke = m.keyExpr {
                try emitExpr(ke, into: keyReg, fb: fb)
            } else {
                try emitExpr(.string(m.name ?? ""), into: keyReg, fb: fb)
            }
            let tmpRet = try fb.allocReg()
            switch m.kind {
            case .method:
                let base = try fb.allocContiguous(4)
                try emitExpr(.identifier("__ch_def_method"), into: base, fb: fb)
                fb.emit(Insn.abc(CH_OP_MOVE, a: base &+ 1, b: targetReg))
                fb.emit(Insn.abc(CH_OP_MOVE, a: base &+ 2, b: keyReg))
                fb.emit(Insn.abc(CH_OP_MOVE, a: base &+ 3, b: mReg))
                fb.emit(Insn.abc(CH_OP_CALL, a: tmpRet, b: base, c: 3))
            case .getter:
                let base = try fb.allocContiguous(6)
                try emitExpr(.identifier("__ch_def_accessor"), into: base, fb: fb)
                fb.emit(Insn.abc(CH_OP_MOVE, a: base &+ 1, b: targetReg))
                fb.emit(Insn.abc(CH_OP_MOVE, a: base &+ 2, b: keyReg))
                fb.emit(Insn.abc(CH_OP_MOVE, a: base &+ 3, b: mReg))
                fb.emit(Insn.abc(CH_OP_LOAD_IMM, a: base &+ 4, b: 0))
                fb.emit(Insn.abc(CH_OP_LOAD_IMM, a: base &+ 5, b: 2)) // enumerable = false
                fb.emit(Insn.abc(CH_OP_CALL, a: tmpRet, b: base, c: 5))
            case .setter:
                let base = try fb.allocContiguous(6)
                try emitExpr(.identifier("__ch_def_accessor"), into: base, fb: fb)
                fb.emit(Insn.abc(CH_OP_MOVE, a: base &+ 1, b: targetReg))
                fb.emit(Insn.abc(CH_OP_MOVE, a: base &+ 2, b: keyReg))
                fb.emit(Insn.abc(CH_OP_LOAD_IMM, a: base &+ 3, b: 0))
                fb.emit(Insn.abc(CH_OP_MOVE, a: base &+ 4, b: mReg))
                fb.emit(Insn.abc(CH_OP_LOAD_IMM, a: base &+ 5, b: 2)) // enumerable = false
                fb.emit(Insn.abc(CH_OP_CALL, a: tmpRet, b: base, c: 5))
            }
            fb.nextReg = mReg
        }
        if let brandKey = privateMembers.staticBrandDefinition {
            let mark = fb.nextReg
            let keyReg = try emitExprRead(brandKey, fb: fb, allowDirectLocal: true)
            let flagReg = try fb.allocReg()
            fb.emit(Insn.abc(CH_OP_LOAD_IMM, a: flagReg, b: 3))
            fb.emit(Insn.abc(CH_OP_SET_ELEM, a: ctorReg, b: keyReg, c: flagReg))
            fb.nextReg = mark
        }

        // Run static field initializers & static initialization blocks in exact source-text order,
        // with each static block in its own variable environment (`this === ctor`).
        func emitStaticChunk(_ chunkStmts: [Stmt]) throws {
            guard !chunkStmts.isEmpty else { return }
            let sFnId = try compileFunction(
                name: "<static>",
                params: [],
                body: chunkStmts,
                parent: fb,
                isTopLevel: false,
                forceStrict: true,
                homeObjectExpr: staticHomeObj,
                inClassField: true
            )
            let sFnReg = try fb.allocReg()
            try emitNewClosure(fnId: sFnId, into: sFnReg, fb: fb)
            let tmpRet = try fb.allocReg()
            let base = try fb.allocContiguous(2)
            fb.emit(Insn.abc(CH_OP_MOVE, a: base, b: sFnReg))
            fb.emit(Insn.abc(CH_OP_MOVE, a: base &+ 1, b: ctorReg))
            let callAtom = internAtom("call")
            let icC = fb.allocIC()
            fb.emit(Insn.abc(CH_OP_CALL_METHOD, a: tmpRet, b: base, c: 1))
            fb.emit(Insn.propExt(atomId: callAtom, icIdx: icC))
            fb.nextReg = sFnReg
        }
        var pendingFieldStmts: [Stmt] = []
        var emittedBlocks = Set<Int>()
        for (idx, f) in fields.enumerated() where f.isStatic {
            if let sbIdx = f.staticBlockIndex {
                try emitStaticChunk(pendingFieldStmts)
                pendingFieldStmts.removeAll(keepingCapacity: true)
                if sbIdx >= 0 && sbIdx < staticBlocks.count {
                    emittedBlocks.insert(sbIdx)
                    try emitStaticChunk(staticBlocks[sbIdx])
                }
                continue
            }
            if let position = f.position { pendingFieldStmts.append(position) }
            let valExpr = f.initExpr ?? .undefined
            if f.isPrivate, let pName = f.name, let defineKey = privateMembers.names[pName]?.defineKey {
                pendingFieldStmts.append(.expr(.assign(.index(.this, defineKey), .assign, valExpr)))
            } else if let kName = computedFieldKeyNames[idx] {
                pendingFieldStmts.append(.expr(.call(.identifier("__ch_def_field"), [.this, .identifier(kName), valExpr])))
            } else if let fName = f.name {
                pendingFieldStmts.append(.expr(.call(.identifier("__ch_def_field"), [.this, .string(fName), valExpr])))
            }
        }
        try emitStaticChunk(pendingFieldStmts)
        for (sbIdx, sb) in staticBlocks.enumerated() where !emittedBlocks.contains(sbIdx) {
            try emitStaticChunk(sb)
        }
    }

    private func emitIterLoop(
        isForIn: Bool,
        isAwait: Bool = false,
        isDecl: Bool,
        declKind: VarDeclKind = .varKind,
        target: Expr,
        iterable: Expr,
        body: Stmt,
        fb: FuncBuilder,
        savedReg: UInt8,
        completionReg: UInt8? = nil
    ) throws {
        let lbl = fb.pendingLabel; fb.pendingLabel = nil
        if let cr = completionReg {
            fb.emit(Insn.abc(CH_OP_LOAD_IMM, a: cr, b: 0))
        }
        fb.scopeDepth += 1
        let localCount = fb.locals.count

        // Pre-register lexical loop binding for TDZ during iterable evaluation (`for (let x of [x]) {}`)
        if isDecl && (declKind == .letKind || declKind == .constKind),
           case .identifier(let name) = target, !name.hasPrefix("__ch_") {
            try preRegisterLexDecls(in: [.varDecl(kind: declKind, name: name, initExpr: nil)], fb: fb)
        }

        if !isForIn {
            // ES6 for-of iterator protocol: GetIterator -> cached next() -> IteratorClose on break/return/throw
            let iterReg = try fb.allocReg()
            try emitExpr(.call(.identifier(isAwait ? "__ch_get_async_iter" : "__ch_get_iter"), [iterable]), into: iterReg, fb: fb)
            let nextFnReg = try fb.allocReg()
            let nextAtom = internAtom("next")
            let icNext = fb.allocIC()
            fb.emit(Insn.abc(CH_OP_GET_PROP, a: nextFnReg, b: iterReg))
            fb.emit(Insn.propExt(atomId: nextAtom, icIdx: icNext))
            let stepHelperReg = try fb.allocReg()
            if !isAwait { try emitExpr(.identifier("__ch_iter_step"), into: stepHelperReg, fb: fb) }

            if isDecl, case .identifier(let name) = target {
                try emitStmt(.varDecl(kind: declKind, name: name, initExpr: nil), fb: fb)
            }

            let loopStart = fb.code.count
            fb.pushLoop(.init(isSwitch: false, isBlock: false, label: lbl, iterReg: iterReg, isAsyncIter: isAwait))

            let stepReg = try fb.allocReg()
            if isAwait {
                try emitAsyncIterStep(iterReg: iterReg, nextReg: nextFnReg, into: stepReg, fb: fb)
            } else {
                let callBase = try fb.allocContiguous(3)
                fb.emit(Insn.abc(CH_OP_MOVE, a: callBase, b: stepHelperReg))
                fb.emit(Insn.abc(CH_OP_MOVE, a: callBase &+ 1, b: iterReg))
                fb.emit(Insn.abc(CH_OP_MOVE, a: callBase &+ 2, b: nextFnReg))
                fb.emit(Insn.abc(CH_OP_CALL, a: stepReg, b: callBase, c: 2))
            }
            fb.nextReg = stepReg &+ 1

            let doneReg = try fb.allocReg()
            let doneAtom = internAtom("done")
            let icDone = fb.allocIC()
            fb.emit(Insn.abc(CH_OP_GET_PROP, a: doneReg, b: stepReg))
            fb.emit(Insn.propExt(atomId: doneAtom, icIdx: icDone))
            let jmpExit = fb.emit(Insn.asbx(CH_OP_JMP_TRUE, a: doneReg, sbx: 0))
            fb.nextReg -= 1

            let elemReg = try fb.allocReg()
            let valAtom = internAtom("value")
            let icVal = fb.allocIC()
            fb.emit(Insn.abc(CH_OP_GET_PROP, a: elemReg, b: stepReg))
            fb.emit(Insn.propExt(atomId: valAtom, icIdx: icVal))

            let excReg = try fb.allocReg()
            let enterTryPc = fb.emit(Insn.asbx(CH_OP_ENTER_TRY, a: excReg, sbx: 0))
            fb.pushTry()

            if isDecl && declKind.isLexical,
               case .identifier(let name) = target,
               let local = fb.lookupLocal(name), local.isBoxed {
                // ES6 per-iteration lexical binding for closures capturing `for (let/const x of ...)`
                fb.emit(Insn.abc(CH_OP_NEW_CELL, a: local.reg, b: elemReg))
            } else {
                try emitStore(target: target, valueReg: elemReg, fb: fb, allowConstInit: isDecl)
            }
            try emitStmt(body, fb: fb, completionReg: completionReg)

            fb.tryStack.removeLast()
            fb.emit(Insn.abc(CH_OP_LEAVE_TRY))
            let continueTarget = fb.code.count
            let backJmp = fb.emit(Insn.asbx(CH_OP_JMP, a: 0, sbx: 0))
            fb.patchJump(at: backJmp, target: loopStart)

            // Exception handler: close iterator quietly and rethrow original error
            let catchTarget = fb.code.count
            fb.patchJump(at: enterTryPc, target: catchTarget)
            if isAwait {
                try emitAsyncIterCloseQuiet(iterReg: iterReg, fb: fb)
            } else {
                let closeSaved = fb.nextReg
                try emitHelperCall("__ch_iter_close_quiet", [.reg(iterReg)], into: try fb.allocReg(), fb: fb)
                fb.nextReg = closeSaved
            }
            fb.emit(Insn.abc(CH_OP_THROW, a: excReg))

            let exitTarget = fb.code.count
            fb.patchJump(at: jmpExit, target: exitTarget)
            let patch = fb.loopStack.removeLast()
            for j in patch.breakJumps { fb.patchJump(at: j, target: exitTarget) }
            for j in patch.continueJumps { fb.patchJump(at: j, target: continueTarget) }

            fb.popLocals(to: localCount)
            fb.scopeDepth -= 1
            fb.nextReg = savedReg
            return
        }

        let objReg = try fb.allocReg()
        try emitExpr(iterable, into: objReg, fb: fb)
        let arrReg = try fb.allocReg()
        let keysBase = try fb.allocContiguous(2)
        try emitExpr(.identifier("__ch_for_in_keys"), into: keysBase, fb: fb)
        fb.emit(Insn.abc(CH_OP_MOVE, a: keysBase &+ 1, b: objReg))
        fb.emit(Insn.abc(CH_OP_CALL, a: arrReg, b: keysBase, c: 1))
        fb.nextReg = arrReg &+ 1
        let hasFnReg = try fb.allocReg()
        try emitExpr(.identifier("__ch_for_in_has"), into: hasFnReg, fb: fb)
        let lenReg = try fb.allocReg()
        fb.emit(Insn.abc(CH_OP_GET_LENGTH, a: lenReg, b: arrReg))
        let idxReg = try fb.allocReg()
        fb.emit(Insn.asbx(CH_OP_LOAD_INT, a: idxReg, sbx: 0))
        let oneReg = try fb.allocReg()
        fb.emit(Insn.asbx(CH_OP_LOAD_INT, a: oneReg, sbx: 1))

        if isDecl, case .identifier(let name) = target {
            try emitStmt(.varDecl(kind: declKind, name: name, initExpr: nil), fb: fb)
        }

        let loopStart = fb.code.count
        fb.pushLoop(.init(isSwitch: false, isBlock: false, label: lbl))
        let cmpReg = try fb.allocReg()
        fb.emit(Insn.abc(CH_OP_LT, a: cmpReg, b: idxReg, c: lenReg))
        let jmpExit = fb.emit(Insn.asbx(CH_OP_JMP_FALSE, a: cmpReg, sbx: 0))
        fb.nextReg -= 1

        let elemReg = try fb.allocReg()
        fb.emit(Insn.abc(CH_OP_GET_ELEM, a: elemReg, b: arrReg, c: idxReg))
        let aliveReg = try fb.allocReg()
        let hasBase = try fb.allocContiguous(3)
        fb.emit(Insn.abc(CH_OP_MOVE, a: hasBase, b: hasFnReg))
        fb.emit(Insn.abc(CH_OP_MOVE, a: hasBase &+ 1, b: objReg))
        fb.emit(Insn.abc(CH_OP_MOVE, a: hasBase &+ 2, b: elemReg))
        fb.emit(Insn.abc(CH_OP_CALL, a: aliveReg, b: hasBase, c: 2))
        let jmpSkipDeleted = fb.emit(Insn.asbx(CH_OP_JMP_FALSE, a: aliveReg, sbx: 0))
        fb.nextReg = elemReg &+ 1
        if isDecl && declKind.isLexical,
           case .identifier(let name) = target,
           let local = fb.lookupLocal(name), local.isBoxed {
            // ES6 per-iteration lexical binding for closures capturing `for (let/const x in ...)`
            fb.emit(Insn.abc(CH_OP_NEW_CELL, a: local.reg, b: elemReg))
        } else {
            try emitStore(target: target, valueReg: elemReg, fb: fb, allowConstInit: isDecl)
        }
        fb.nextReg -= 1

        try emitStmt(body, fb: fb, completionReg: completionReg)

        let continueTarget = fb.code.count
        fb.patchJump(at: jmpSkipDeleted, target: continueTarget)
        fb.emit(Insn.abc(CH_OP_ADD, a: idxReg, b: idxReg, c: oneReg))
        let backJmp = fb.emit(Insn.asbx(CH_OP_JMP, a: 0, sbx: 0))
        fb.patchJump(at: backJmp, target: loopStart)

        let exitTarget = fb.code.count
        fb.patchJump(at: jmpExit, target: exitTarget)
        let patch = fb.loopStack.removeLast()
        for j in patch.breakJumps { fb.patchJump(at: j, target: exitTarget) }
        for j in patch.continueJumps { fb.patchJump(at: j, target: continueTarget) }

        fb.popLocals(to: localCount)
        fb.scopeDepth -= 1
        fb.nextReg = savedReg
    }

    private func emitWithFind(name: String, minDepth: Int, into objReg: UInt8, fb: FuncBuilder) throws {
        let saved = fb.nextReg
        let base = try fb.allocContiguous(4)
        try emitExpr(.identifier("__ch_with_find"), into: base, fb: fb)
        try emitExpr(.identifier("__ch_with_env"), into: base &+ 1, fb: fb)
        try emitExpr(.number(Double(minDepth)), into: base &+ 2, fb: fb)
        try emitExpr(.string(name), into: base &+ 3, fb: fb)
        fb.emit(Insn.abc(CH_OP_CALL, a: objReg, b: base, c: 3))
        fb.nextReg = saved
    }

    private func emitEvarFind(name: String, minDepth: Int, into objReg: UInt8, fb: FuncBuilder) throws {
        let saved = fb.nextReg
        let base = try fb.allocContiguous(4)
        try emitExpr(.identifier("__ch_evar_find"), into: base, fb: fb)
        try emitExpr(.identifier("__ch_evar_env"), into: base &+ 1, fb: fb)
        try emitExpr(.number(Double(minDepth)), into: base &+ 2, fb: fb)
        try emitExpr(.string(name), into: base &+ 3, fb: fb)
        fb.emit(Insn.abc(CH_OP_CALL, a: objReg, b: base, c: 3))
        fb.nextReg = saved
    }

    private func emitWithGet(objReg: UInt8, name: String, into dst: UInt8, fb: FuncBuilder) throws {
        let saved = fb.nextReg
        let base = try fb.allocContiguous(4)
        try emitExpr(.identifier("__ch_with_get"), into: base, fb: fb)
        fb.emit(Insn.abc(CH_OP_MOVE, a: base &+ 1, b: objReg))
        try emitExpr(.string(name), into: base &+ 2, fb: fb)
        fb.emit(Insn.abc(CH_OP_LOAD_IMM, a: base &+ 3, b: fb.isStrict ? 3 : 2))
        fb.emit(Insn.abc(CH_OP_CALL, a: dst, b: base, c: 3))
        fb.nextReg = saved
    }

    private func emitWithSet(objReg: UInt8, name: String, valReg: UInt8, fb: FuncBuilder) throws {
        let saved = fb.nextReg
        let tmpRet = try fb.allocReg()
        let base = try fb.allocContiguous(5)
        try emitExpr(.identifier("__ch_with_set"), into: base, fb: fb)
        fb.emit(Insn.abc(CH_OP_MOVE, a: base &+ 1, b: objReg))
        try emitExpr(.string(name), into: base &+ 2, fb: fb)
        fb.emit(Insn.abc(CH_OP_MOVE, a: base &+ 3, b: valReg))
        fb.emit(Insn.abc(CH_OP_LOAD_IMM, a: base &+ 4, b: fb.isStrict ? 3 : 2))
        fb.emit(Insn.abc(CH_OP_CALL, a: tmpRet, b: base, c: 4))
        fb.nextReg = saved
    }

    private func emitPlainIdentifierLoad(_ name: String, into dst: UInt8, fb: FuncBuilder, savedReg: UInt8) throws {
        if let minEvar = fb.evarMinDepth(for: name) {
            let evReg = try fb.allocReg()
            try emitEvarFind(name: name, minDepth: minEvar, into: evReg, fb: fb)
            let jFallback = fb.emit(Insn.asbx(CH_OP_JMP_FALSE, a: evReg, sbx: 0))
            let atom = internAtom(name)
            let ic = fb.allocIC()
            fb.emit(Insn.abc(CH_OP_GET_PROP, a: dst, b: evReg))
            fb.emit(Insn.propExt(atomId: atom, icIdx: ic))
            let jDone = fb.emit(Insn.asbx(CH_OP_JMP, a: 0, sbx: 0))
            fb.patchJump(at: jFallback, target: fb.code.count)
            try emitStaticOrGlobalIdentifierLoad(name, into: dst, fb: fb, savedReg: fb.nextReg)
            fb.patchJump(at: jDone, target: fb.code.count)
            fb.nextReg = savedReg
            return
        }
        try emitStaticOrGlobalIdentifierLoad(name, into: dst, fb: fb, savedReg: savedReg)
    }

    private func emitStaticOrGlobalIdentifierLoad(_ name: String, into dst: UInt8, fb: FuncBuilder, savedReg: UInt8) throws {
        if let local = fb.lookupLocal(name) {
            if local.isUninitialized {
                try emitExpr(.call(.identifier("__ch_tdz_err"), [.string(name)]), into: dst, fb: fb)
            } else {
                try emitLoadLocal(local, into: dst, fb: fb)
            }
        } else if let uv = fb.resolveUpvalue(name) {
            // Each new name goes through all functions around this one, so stop at the first name that does not fit.
            // @ref LLP 0007#time-for-nested-code -- a function with too many captured variables must end early
            try checkOperands(fb)
            if uv.isBoxed {
                let cellReg = (fb.tryStack.isEmpty && !fb.trackDebugLocals) ? dst : try fb.allocReg()
                fb.emit(Insn.abc(CH_OP_GET_UPVAL, a: cellReg, b: uv.index))
                fb.emit(Insn.abc(CH_OP_LOAD_CELL, a: dst, b: cellReg))
                fb.nextReg = savedReg
            } else {
                fb.emit(Insn.abc(CH_OP_GET_UPVAL, a: dst, b: uv.index))
            }
        } else if fb.hasEnclosingDirectEval && !name.hasPrefix("__ch_") && !name.hasPrefix("$ch_") {
            try emitExpr(.call(.identifier("__ch_eval_get"), [.identifier("__ch_eval_env"), .string(name)]), into: dst, fb: fb)
        } else if fb.isTopLevel && fb.topLevelTdzNames.contains(name) {
            try emitExpr(.call(.identifier("__ch_tdz_err"), [.string(name)]), into: dst, fb: fb)
        } else if name == "undefined" {
            fb.emit(Insn.abc(CH_OP_LOAD_IMM, a: dst, b: 0))
        } else {
            let atom = internAtom(name)
            let ic = fb.allocIC()
            fb.emit(Insn.abc(CH_OP_GET_GLOBAL, a: dst))
            fb.emit(Insn.propExt(atomId: atom, icIdx: ic))
        }
    }

    func emitNewClosure(fnId: Int, into dst: UInt8, fb: FuncBuilder) throws {
        try emitClosureCell(fnId: fnId, into: dst, fb: fb)
        try emitClosureUpvalues(fnId: fnId, closure: dst, fb: fb)
    }

    /// Makes the closure without its captured variables. `emitClosureUpvalues` must follow before a call of it.
    func emitClosureCell(fnId: Int, into dst: UInt8, fb: FuncBuilder) throws {
        let index: Int
        if let known = fb.closureIndex[fnId] {
            index = known
        } else {
            index = fb.closureTargets.count
            guard index <= Int(UInt16.max) else {
                throw CompileError.codegenError("Function '\(fb.name)' creates more than 65,536 different functions")
            }
            fb.closureTargets.append(fnId)
            fb.closureIndex[fnId] = index
        }
        fb.emit(Insn.abx(CH_OP_NEW_CLOSURE, a: dst, bx: UInt16(index)))
    }

    func emitClosureUpvalues(fnId: Int, closure dst: UInt8, fb: FuncBuilder) throws {
        if let upvals = upvalueTables[fnId] {
            for (idx, uv) in upvals.enumerated() {
                if let localReg = uv.fromParentLocalReg {
                    fb.capturedLocalRegs.append(localReg)
                    fb.emit(Insn.abc(CH_OP_SET_CL_UPVAL, a: dst, b: UInt8(idx), c: localReg))
                } else if let parentUv = uv.fromParentUpvalIdx {
                    let tmp = try fb.allocReg()
                    fb.emit(Insn.abc(CH_OP_GET_UPVAL, a: tmp, b: parentUv))
                    fb.emit(Insn.abc(CH_OP_SET_CL_UPVAL, a: dst, b: UInt8(idx), c: tmp))
                    fb.nextReg -= 1
                } else if let slot = fb.spillSlots[uv.name] {
                    let mark = fb.nextReg
                    let cell = try emitLoadEnvCell(slot: slot, fb: fb)
                    fb.emit(Insn.abc(CH_OP_SET_CL_UPVAL, a: dst, b: UInt8(idx), c: cell))
                    fb.nextReg = mark
                }
            }
        }
    }

    /// Loads the cell of a spilled binding from the function's environment array into a new
    /// temporary register. The caller frees the temporaries.
    private func emitLoadEnvCell(slot: Int, fb: FuncBuilder) throws -> UInt8 {
        guard let envReg = fb.envReg, slot <= Int(Int16.max) else {
            throw CompileError.codegenError("Register overflow in function '\(fb.name)'")
        }
        let idx = try fb.allocReg()
        let cell = try fb.allocReg()
        fb.emit(Insn.asbx(CH_OP_LOAD_INT, a: idx, sbx: Int16(slot)))
        fb.emit(Insn.abc(CH_OP_GET_ELEM, a: cell, b: envReg, c: idx))
        return cell
    }

    /// The register that holds the cell of the boxed local `local`: its own register, or for a
    /// spilled binding a temporary loaded from the environment array. The caller frees temporaries.
    private func localCellReg(_ local: FuncBuilder.Local, fb: FuncBuilder) throws -> UInt8 {
        if let slot = fb.spillSlot(of: local) { return try emitLoadEnvCell(slot: slot, fb: fb) }
        return local.reg
    }

    // The boxed local accessors below stay out of line: the emitters that call them recurse deeply,
    // and in debug builds every statement they contain makes each recursion level's frame bigger.

    /// Loads a spilled binding slot from the function's environment array into `dst`.
    @inline(never)
    private func emitLoadEnvSlot(slot: Int, into dst: UInt8, fb: FuncBuilder) throws {
        guard let envReg = fb.envReg, slot <= Int(Int16.max) else {
            throw CompileError.codegenError("Register overflow in function '\(fb.name)'")
        }
        let mark = fb.nextReg
        let idx = try fb.allocReg()
        fb.emit(Insn.asbx(CH_OP_LOAD_INT, a: idx, sbx: Int16(slot)))
        fb.emit(Insn.abc(CH_OP_GET_ELEM, a: dst, b: envReg, c: idx))
        fb.nextReg = mark
    }

    /// Stores `src` into an unboxed spilled binding slot of the function's environment array.
    @inline(never)
    private func emitStoreEnvSlot(slot: Int, from src: UInt8, fb: FuncBuilder) throws {
        guard let envReg = fb.envReg, slot <= Int(Int16.max) else {
            throw CompileError.codegenError("Register overflow in function '\(fb.name)'")
        }
        let mark = fb.nextReg
        let idx = try fb.allocReg()
        fb.emit(Insn.asbx(CH_OP_LOAD_INT, a: idx, sbx: Int16(slot)))
        fb.emit(Insn.abc(CH_OP_SET_ELEM, a: envReg, b: idx, c: src))
        fb.nextReg = mark
    }

    /// Copies the local `local` into `dst`, whether direct, spilled, or boxed.
    @inline(never)
    private func emitLoadLocal(_ local: FuncBuilder.Local, into dst: UInt8, fb: FuncBuilder) throws {
        if local.isBoxed {
            try emitLoadBoxedLocal(local, into: dst, fb: fb)
        } else if let slot = fb.spillSlot(of: local) {
            try emitLoadEnvSlot(slot: slot, into: dst, fb: fb)
        } else if local.reg != dst {
            fb.emit(Insn.abc(CH_OP_MOVE, a: dst, b: local.reg))
        }
    }

    /// Emits `LOAD_CELL dst` from the cell of the boxed local `local`.
    @inline(never)
    private func emitLoadBoxedLocal(_ local: FuncBuilder.Local, into dst: UInt8, fb: FuncBuilder) throws {
        let mark = fb.nextReg
        fb.emit(Insn.abc(CH_OP_LOAD_CELL, a: dst, b: try localCellReg(local, fb: fb)))
        fb.nextReg = mark
    }

    /// Copies `src` into the local `local`, whether direct, spilled, or boxed.
    @inline(never)
    private func emitStoreLocal(_ local: FuncBuilder.Local, from src: UInt8, checkTdz: Bool = false, fb: FuncBuilder) throws {
        if local.isBoxed {
            try emitStoreBoxedLocal(local, from: src, checkTdz: checkTdz, fb: fb)
        } else if let slot = fb.spillSlot(of: local) {
            try emitStoreEnvSlot(slot: slot, from: src, fb: fb)
        } else if local.reg != src {
            fb.emit(Insn.abc(CH_OP_MOVE, a: local.reg, b: src))
        }
    }

    /// Emits `STORE_CELL` of `src` into the cell of the boxed local `local`. `checkTdz` makes the
    /// store throw on an uninitialized lexical binding.
    @inline(never)
    private func emitStoreBoxedLocal(_ local: FuncBuilder.Local, from src: UInt8, checkTdz: Bool = false, fb: FuncBuilder) throws {
        let mark = fb.nextReg
        fb.emit(Insn.abc(CH_OP_STORE_CELL, a: try localCellReg(local, fb: fb), b: src, c: checkTdz ? 1 : 0))
        fb.nextReg = mark
    }

    // MARK: - Expression Emission

    /// Whether evaluating `expr` may assign the unboxed local `name`. Only an assignment or update
    /// in this function's own code can write an unboxed local: a nested function that writes it
    /// would have boxed it, and direct eval boxes every local. Class expressions count as writes
    /// because their computed keys run in this scope.
    private static func mayAssignLocal(_ name: String, in expr: Expr) -> Bool {
        // Whether an assignment target binds `name` (directly or through a destructuring pattern).
        func mentions(_ e: Expr) -> Bool {
            switch e {
            case .identifier(let n): return n == name
            case .member, .privateMember, .index, .superIndex, .superMember, .hole: return false
            case .array(let xs): return xs.contains(where: mentions)
            case .object(let ps): return ps.contains { mentions($0.1) }
            case .spread(let x): return mentions(x)
            case .assign(let l, _, _): return mentions(l)
            default: return true
            }
        }
        func scan(_ e: Expr) -> Bool {
            switch e {
            case .number, .bigInt, .string, .bool, .null, .undefined, .hole, .this, .newTarget, .importMeta,
                 .identifier, .superMember, .functionExpr:
                return false
            case .classExpr:
                return true
            case .assign(let l, _, let r):
                return mentions(l) || scan(l) || scan(r)
            case .update(_, _, let t):
                return mentions(t) || scan(t)
            case .array(let xs), .sequence(let xs), .superCall(let xs):
                return xs.contains(where: scan)
            case .object(let ps):
                return ps.contains { scan($0.1) }
            case .objectRich(let items):
                return items.contains { item in
                    switch item {
                    case .staticProp(_, let v), .setProto(let v), .spread(let v): return scan(v)
                    case .computedProp(let k, let v): return scan(k) || scan(v)
                    case .getter(let k, _), .setter(let k, _): return scan(k)
                    }
                }
            case .spread(let x), .unary(_, let x), .awaitExpr(let x), .member(let x, _), .privateMember(let x, _),
                 .privateIn(_, let x), .superIndex(let x):
                return scan(x)
            case .yieldExpr(let x, _):
                return x.map(scan) ?? false
            case .binary(_, let l, let r), .index(let l, let r):
                return scan(l) || scan(r)
            case .ternary(let c, let t, let f):
                return scan(c) || scan(t) || scan(f)
            case .call(let c, let args), .newExpr(let c, let args):
                return scan(c) || args.contains(where: scan)
            case .dynamicImport(let spec, let opt, _):
                return scan(spec) || (opt.map(scan) ?? false)
            case .optionalChain(let base, let ops):
                return scan(base) || ops.contains { op in
                    switch op {
                    case .member, .privateMember: return false
                    case .index(let k, _): return scan(k)
                    case .call(let args, _): return args.contains(where: scan)
                    }
                }
            }
        }
        return scan(expr)
    }

    /// Whether `rhs` can be emitted straight into the register of the unboxed local `name`. That
    /// needs every read of `name` in `rhs` to come before the first write to the destination.
    /// Operators, member reads and calls evaluate their operands into temporaries and write the
    /// destination last. Object and array literals, `&&`, `||`, `??`, conditionals and sequences
    /// write the destination before they evaluate every operand, so `x = { type: x.type }` would
    /// read `type` from the new object.
    /// The value of `rhs` can go directly into the register of the variable `name`.
    private func canEmitIntoLocal(_ name: String, _ rhs: Expr, fb: FuncBuilder) -> Bool {
        // `try { x = [f(), g()] } catch {}`: when `g` throws, `x` must keep its old value.
        if !Self.writesTargetLast(rhs), let index = fb.locals.index(of: name),
           fb.tryStack.contains(where: { $0.hasScriptHandler && index < $0.localsCount }) {
            return false
        }
        switch rhs {
        case .number, .bigInt, .string, .bool, .null, .undefined, .this, .identifier, .member, .index,
             .call, .functionExpr:
            return true
        case .binary(let op, _, _) where op != .logicalAnd && op != .logicalOr && op != .nullish:
            return true
        case .classExpr:
            return false
        default:
            return !ResumableFunctions.usesIdentifier(name, in: rhs)
        }
    }

    /// The code of `expr` writes its target register only after the last operation that can throw.
    /// @ref LLP 0007#assignments-in-try-blocks -- a wrong entry shows incomplete values after an exception
    private static func writesTargetLast(_ expr: Expr) -> Bool {
        switch expr {
        case .number, .bigInt, .string, .bool, .null, .undefined, .this, .identifier, .member, .index,
             .functionExpr, .unary, .newExpr:
            return true
        case .call(.identifier("__ch_require_obj"), _):
            return false
        case .call(.identifier("__ch_tpl_prim"), let args):
            return args.allSatisfy(writesTargetLast)
        case .call:
            return true
        case .binary(let op, _, _):
            return op != .logicalAnd && op != .logicalOr && op != .nullish
        case .ternary(_, let then, let otherwise):
            return writesTargetLast(then) && writesTargetLast(otherwise)
        case .sequence(let list):
            return list.last.map(writesTargetLast) ?? true
        case .array(let items):
            return items.allSatisfy(isConstantLiteralExpr)
        case .object(let props):
            return props.allSatisfy { isConstantLiteralExpr($0.1) }
        default:
            return false
        }
    }

    private static func constantNumericValue(_ expr: Expr) -> Double? {
        switch expr {
        case .number(let d):
            return d
        case .unary(.neg, .number(let d)):
            return -d
        case .unary(.pos, .number(let d)):
            return d
        default:
            return nil
        }
    }

    static func isConstantLiteralExpr(_ expr: Expr) -> Bool {
        switch expr {
        case .undefined, .null, .bool, .number, .string:
            return true
        case .unary(.neg, .number), .unary(.pos, .number):
            return true
        default:
            return false
        }
    }

    private static func isSmiDouble(_ d: Double) -> Bool {
        d.isFinite && d == d.rounded(.towardZero) &&
            d >= -268_435_456.0 && d <= 268_435_455.0 &&
            d.bitPattern != 0x8000_0000_0000_0000
    }

    private static func isSafeLiteralPropKey(_ key: String) -> Bool {
        key != "__proto__" &&
            !key.hasPrefix("__ch_") &&
            !key.hasPrefix("__sym_") &&
            !key.hasPrefix("__priv_")
    }

    private func internLiteralDouble(_ d: Double) -> UInt32? {
        let bits = d.isNaN ? CH_CANONICAL_NAN_BITS : d.bitPattern
        if let existing = litDoubleMap[bits] { return existing }
        guard literalDoubles.count < (1 << 29) else { return nil }
        let idx = UInt32(literalDoubles.count)
        literalDoubles.append(Double(bitPattern: bits))
        litDoubleMap[bits] = idx
        return idx
    }

    private func packLiteralValue(_ expr: Expr) -> (packed: UInt32, isDouble: Bool)? {
        switch expr {
        case .undefined:
            return (UInt32(CH_LIT_UNDEFINED), false)
        case .null:
            return (UInt32(CH_LIT_NULL), false)
        case .bool(let b):
            return (UInt32(b ? CH_LIT_TRUE : CH_LIT_FALSE), false)
        case .string(let s):
            let sIdx = internLiteralString(s)
            guard sIdx < (1 << 29) else { return nil }
            return ((sIdx << 3) | UInt32(CH_LIT_STR_IDX), false)
        default:
            let d = Self.constantNumericValue(expr) ?? 0.0
            if Self.isSmiDouble(d) {
                let sv = (UInt32(bitPattern: Int32(d)) << 3) | UInt32(CH_LIT_SMI)
                return (sv, false)
            }
            guard let dIdx = internLiteralDouble(d) else { return nil }
            return ((dIdx << 3) | UInt32(CH_LIT_DOUBLE), true)
        }
    }

    /// The most properties that one object of the literal buffer can have: the slots of a shared shape.
    private static let maxLiteralProperties = 65_535

    private func internLiteralObjectTemplate(pairs: [(String, Expr)], inlineCap: UInt16) -> UInt16? {
        guard pairs.count >= 2 && pairs.count <= Self.maxLiteralProperties && inlineCap <= 255 &&
            (Int(inlineCap) >= pairs.count || inlineCap == 255) else {
            return nil
        }
        var entries: [LiteralObjEntry] = []
        entries.reserveCapacity(pairs.count)
        var hasDouble = false
        for (k, v) in pairs {
            let atom = UInt32(internAtom(k))
            guard let (packed, isD) = packLiteralValue(v) else { return nil }
            if isD { hasDouble = true }
            entries.append(LiteralObjEntry(atomIdx: atom, packed: packed))
        }
        let cap8 = UInt8(inlineCap)
        let key = LitObjKey(inlineCap: cap8, entries: entries)
        if let existing = litObjMap[key] { return existing }
        guard literalObjects.count < 65_536 else { return nil }
        let idx = UInt16(literalObjects.count)
        let entryOffset = UInt32(literalObjEntries.count)
        literalObjEntries.append(contentsOf: entries)
        literalObjects.append(LiteralObjectDesc(
            entryOffset: entryOffset,
            count: UInt16(entries.count),
            inlineCap: cap8,
            flags: hasDouble ? UInt8(CH_LIT_OBJ_HAS_DOUBLE) : 0
        ))
        litObjMap[key] = idx
        return idx
    }

    private func internLiteralDoubleArrayTemplate(_ values: [Double]) -> UInt16? {
        guard values.count <= 4096 else { return nil }
        var bits: [UInt64] = []
        bits.reserveCapacity(values.count)
        for d in values {
            bits.append(d.isNaN ? CH_CANONICAL_NAN_BITS : d.bitPattern)
        }
        let key = LitArrKey(elemKind: UInt8(CH_ELEM_PACKED_DOUBLE), packedEntries: [], doubleBits: bits)
        if let existing = litArrMap[key] { return existing }
        guard literalArrays.count < 65_536 else { return nil }
        let idx = UInt16(literalArrays.count)
        let entryOffset = UInt32(literalDoubles.count)
        for b in bits {
            if litDoubleMap[b] == nil && literalDoubles.count < (1 << 29) {
                litDoubleMap[b] = UInt32(literalDoubles.count)
            }
            literalDoubles.append(Double(bitPattern: b))
        }
        literalArrays.append(LiteralArrayDesc(
            entryOffset: entryOffset,
            count: UInt16(values.count),
            elemKind: UInt8(CH_ELEM_PACKED_DOUBLE),
            flags: 0
        ))
        litArrMap[key] = idx
        return idx
    }

    private func internLiteralSVArrayTemplate(_ elems: [Expr]) -> UInt16? {
        guard elems.count <= 4096 else { return nil }
        var packedList: [UInt32] = []
        packedList.reserveCapacity(elems.count)
        var hasDouble = false
        var allSmi = true
        for e in elems {
            guard let (packed, isD) = packLiteralValue(e) else { return nil }
            if isD { hasDouble = true }
            if (packed & 7) != UInt32(CH_LIT_SMI) { allSmi = false }
            packedList.append(packed)
        }
        let key = LitArrKey(elemKind: UInt8(CH_ELEM_PACKED_SV), packedEntries: packedList, doubleBits: [])
        if let existing = litArrMap[key] { return existing }
        guard literalArrays.count < 65_536 else { return nil }
        let idx = UInt16(literalArrays.count)
        let entryOffset = UInt32(literalArrEntries.count)
        literalArrEntries.append(contentsOf: packedList)
        let arrFlags: UInt8 = (hasDouble ? UInt8(CH_LIT_ARR_HAS_DOUBLE) : 0)
            | (allSmi ? UInt8(CH_LIT_ARR_ALL_SMI) : 0)
        literalArrays.append(LiteralArrayDesc(
            entryOffset: entryOffset,
            count: UInt16(packedList.count),
            elemKind: UInt8(CH_ELEM_PACKED_SV),
            flags: arrFlags
        ))
        litArrMap[key] = idx
        return idx
    }

    /// Emits an array literal. It is out of line to keep the frame of `emitExpr` small (see
    /// `emitLoadBoxedLocal`).
    @inline(never)
    private func emitArrayLiteral(_ elems: [Expr], into dst: UInt8, fb: FuncBuilder) throws {
        if elems.count >= 3 && elems.count <= 4096 && elems.allSatisfy(Self.isConstantLiteralExpr) {
            var numVals: [Double] = []
            var allNum = true
            var allSmi = true
            numVals.reserveCapacity(elems.count)
            for e in elems {
                if let d = Self.constantNumericValue(e) {
                    numVals.append(d)
                    if !Self.isSmiDouble(d) { allSmi = false }
                } else {
                    allNum = false
                    break
                }
            }
            if allNum && !allSmi {
                if let tplIdx = internLiteralDoubleArrayTemplate(numVals) {
                    fb.emit(Insn.abx(CH_OP_NEW_ARR_BUF, a: dst, bx: tplIdx))
                    return
                }
            } else {
                if let tplIdx = internLiteralSVArrayTemplate(elems) {
                    fb.emit(Insn.abx(CH_OP_NEW_ARR_BUF, a: dst, bx: tplIdx))
                    return
                }
            }
        }
        let hasSpread = elems.contains { if case .spread = $0 { return true }; return false }
        let allNumeric = !hasSpread && !elems.isEmpty && elems.allSatisfy {
            Self.constantNumericValue($0) != nil
        }
        let allSmiInt = allNumeric && elems.allSatisfy {
            if let d = Self.constantNumericValue($0) {
                return Self.isSmiDouble(d)
            }
            return false
        }
        let elemKind: UInt8 = (allNumeric && !allSmiInt) ? UInt8(CH_ELEM_PACKED_DOUBLE) : UInt8(CH_ELEM_PACKED_SV)
        // The elements after the current one that are not spreads. The helpers make space for them.
        var others = elems.reduce(into: 0) { if case .spread = $1 {} else { $0 += 1 } }
        var rest = elems[...]
        if case .spread(let source)? = elems.first {
            try emitSpreadHelper("__ch_spread_new", target: nil, source: source, reserve: others, into: dst, fb: fb)
            rest = elems.dropFirst()
        } else {
            let initCap = UInt8(min(max(others, 4), 64))
            fb.emit(Insn.abc(CH_OP_NEW_ARRAY, a: dst, b: initCap, c: elemKind))
        }
        if rest.isEmpty { return }
        let valReg = try fb.allocReg()
        for e in rest {
            if case .spread(let source) = e {
                try emitSpreadHelper("__ch_spread_into", target: dst, source: source, reserve: others, into: valReg, fb: fb)
            } else {
                try emitExpr(e, into: valReg, fb: fb)
                fb.emit(Insn.abc(CH_OP_ARRAY_PUSH, a: dst, b: valReg))
                others -= 1
            }
        }
    }

    /// `__ch_spread_new(source, reserve)` or `__ch_spread_into(target, source, reserve)`.
    private func emitSpreadHelper(_ name: String, target: UInt8?, source: Expr, reserve: Int, into dst: UInt8, fb: FuncBuilder) throws {
        let savedReg = fb.nextReg
        let count = target == nil ? 2 : 3
        let base = try fb.allocContiguous(1 + count)
        let reserveReg = base &+ UInt8(count)
        try emitExpr(.identifier(name), into: base, fb: fb)
        if let target { fb.emit(Insn.abc(CH_OP_MOVE, a: base &+ 1, b: target)) }
        try emitExpr(source, into: reserveReg &- 1, fb: fb)
        fb.emit(Insn.asbx(CH_OP_LOAD_INT, a: reserveReg, sbx: Int16(min(reserve, Int(Int16.max)))))
        fb.emit(Insn.abc(CH_OP_CALL, a: dst, b: base, c: UInt8(count)))
        fb.nextReg = savedReg
    }

    /// Emits a long left-nested chain such as `s + a + b + ... + z` left to right through one
    /// accumulator, and returns false for shorter chains. Recursing on the left operand would hold
    /// one temporary per level; the fold runs the same operations in the same order with a constant
    /// number of registers. It is a separate function so that `emitExpr`, which recurses deeply,
    /// keeps its stack frame small.
    @inline(never)
    private func emitLongBinaryChain(op: BinaryOp, lhs: Expr, rhs: Expr, into dst: UInt8, fb: FuncBuilder) throws -> Bool {
        var spine: [(BinaryOp, Expr)] = [(op, rhs)]
        var leftmost = lhs
        while case .binary(let innerOp, let innerLhs, let innerRhs) = leftmost, Self.binaryOpcode(innerOp) != CH_OP_NOP {
            spine.append((innerOp, innerRhs))
            leftmost = innerLhs
        }
        guard spine.count > 16 else { return false }
        spine.reverse()
        let acc = try fb.allocReg()
        for (i, (stepOp, stepRhs)) in spine.enumerated() {
            let mark = fb.nextReg
            let lr = i == 0
                ? try emitExprRead(leftmost, fb: fb, allowDirectLocal: Self.isSideEffectFree(stepRhs))
                : acc
            let rr = try emitExprRead(stepRhs, fb: fb, allowDirectLocal: true)
            fb.emit(Insn.abc(Self.binaryOpcode(stepOp), a: i == spine.count - 1 ? dst : acc, b: lr, c: rr))
            fb.nextReg = mark
        }
        return true
    }

    /// The opcode of a binary operator that evaluates both operands and applies one instruction,
    /// or `CH_OP_NOP` for the operators with their own emission (`in`, `&&`, `||`, `??`, `**`).
    private static func binaryOpcode(_ op: BinaryOp) -> ChOpcode {
        switch op {
        case .add: return CH_OP_ADD
        case .sub: return CH_OP_SUB
        case .mul: return CH_OP_MUL
        case .div: return CH_OP_DIV
        case .mod: return CH_OP_MOD
        case .bitAnd: return CH_OP_BIT_AND
        case .bitOr: return CH_OP_BIT_OR
        case .bitXor: return CH_OP_BIT_XOR
        case .shl: return CH_OP_SHL
        case .shr: return CH_OP_SHR
        case .ushr: return CH_OP_USHR
        case .lt: return CH_OP_LT
        case .le: return CH_OP_LE
        case .gt: return CH_OP_GT
        case .ge: return CH_OP_GE
        case .eq: return CH_OP_EQ
        case .neq: return CH_OP_NEQ
        case .strictEq: return CH_OP_STRICT_EQ
        case .strictNeq: return CH_OP_STRICT_NEQ
        case .instanceOf: return CH_OP_INSTANCEOF
        default: return CH_OP_NOP
        }
    }

    private static func isSideEffectFree(_ expr: Expr) -> Bool {
        switch expr {
        case .number, .bigInt, .string, .bool, .null, .undefined, .this, .identifier:
            return true
        case .unary(let op, let inner):
            return op != .deleteOp && isSideEffectFree(inner)
        case .binary(let op, let lhs, let rhs):
            return op != .inOp && isSideEffectFree(lhs) && isSideEffectFree(rhs)
        case .member(let obj, _):
            return isSideEffectFree(obj)
        case .index(let obj, let idx):
            return isSideEffectFree(obj) && isSideEffectFree(idx)
        default:
            return false
        }
    }

    /// Method call arguments that `CALL_METHOD` may evaluate before it reads the method
    /// (ES 13.3.6.1 reads the method first). A new function, RegExp, array, or object is not visible
    /// to the code that finds the method, so the order makes no difference for these literals.
    private static func isEffectFreeArgument(_ expr: Expr) -> Bool {
        switch expr {
        case .functionExpr, .hole:
            return true
        case .call(.identifier("__ch_regexp"), let args):
            return args.allSatisfy { if case .string = $0 { return true } else { return false } }
        case .array(let items):
            return items.allSatisfy(isEffectFreeArgument)
        case .object(let props):
            return props.allSatisfy { isEffectFreeArgument($0.1) }
        case .ternary(let condition, let then, let otherwise):
            return isEffectFreeArgument(condition) && isEffectFreeArgument(then) && isEffectFreeArgument(otherwise)
        default:
            return isSideEffectFree(expr)
        }
    }

    private static func compoundOpcode(_ op: AssignOp) -> ChOpcode {
        switch op {
        case .addAssign: return CH_OP_ADD
        case .subAssign: return CH_OP_SUB
        case .mulAssign: return CH_OP_MUL
        case .divAssign: return CH_OP_DIV
        case .modAssign: return CH_OP_MOD
        case .bitAndAssign: return CH_OP_BIT_AND
        case .bitOrAssign: return CH_OP_BIT_OR
        case .bitXorAssign: return CH_OP_BIT_XOR
        case .shlAssign: return CH_OP_SHL
        case .shrAssign: return CH_OP_SHR
        case .ushrAssign: return CH_OP_USHR
        case .assign, .expAssign, .andAssign, .orAssign, .nullishAssign: return CH_OP_NOP
        }
    }

    /// Emits direct conditional branches for `if`, `while`, `do-while`, `for`, and ternary
    /// conditions without materializing `!`, `&&`, `||`, or local copies into temporary registers.
    /// Returns the PCs of jump instructions whose target should be patched to the branch destination.
    func emitBranchIf(_ expr: Expr, jumpIfTrue: Bool, fb: FuncBuilder) throws -> [Int] {
        switch expr {
        case .unary(.not, let inner):
            return try emitBranchIf(inner, jumpIfTrue: !jumpIfTrue, fb: fb)
        case .binary(.logicalAnd, let lhs, let rhs):
            if !jumpIfTrue {
                let j1 = try emitBranchIf(lhs, jumpIfTrue: false, fb: fb)
                let j2 = try emitBranchIf(rhs, jumpIfTrue: false, fb: fb)
                return j1 + j2
            } else {
                let jSkip = try emitBranchIf(lhs, jumpIfTrue: false, fb: fb)
                let jHit = try emitBranchIf(rhs, jumpIfTrue: true, fb: fb)
                let fallTarget = fb.code.count
                for j in jSkip { fb.patchJump(at: j, target: fallTarget) }
                return jHit
            }
        case .binary(.logicalOr, let lhs, let rhs):
            if jumpIfTrue {
                let j1 = try emitBranchIf(lhs, jumpIfTrue: true, fb: fb)
                let j2 = try emitBranchIf(rhs, jumpIfTrue: true, fb: fb)
                return j1 + j2
            } else {
                let jThen = try emitBranchIf(lhs, jumpIfTrue: true, fb: fb)
                let jElse = try emitBranchIf(rhs, jumpIfTrue: false, fb: fb)
                let thenStart = fb.code.count
                for j in jThen { fb.patchJump(at: j, target: thenStart) }
                return jElse
            }
        default:
            let saved = fb.nextReg
            let r = try emitExprRead(expr, fb: fb, allowDirectLocal: true)
            let j = fb.emit(Insn.asbx(jumpIfTrue ? CH_OP_JMP_TRUE : CH_OP_JMP_FALSE, a: r, sbx: 0))
            fb.nextReg = saved
            return [j]
        }
    }

    private static func peepholeInsnWords(_ w: UInt32) -> Int {
        Int(ch_insn_word_count(w))
    }

    private static func peepholeInsnReadsReg(_ w: UInt32, _ reg: UInt32) -> Bool {
        let op = w & 0xff
        let a = (w >> 8) & 0xff
        let b = (w >> 16) & 0xff
        let c = (w >> 24) & 0xff
        switch op {
        case UInt32(CH_OP_NOP.rawValue), UInt32(CH_OP_LOAD_CONST.rawValue),
             UInt32(CH_OP_LOAD_INT.rawValue), UInt32(CH_OP_LOAD_IMM.rawValue),
             UInt32(CH_OP_LOAD_STR.rawValue), UInt32(CH_OP_JMP.rawValue),
             UInt32(CH_OP_NEW_OBJECT.rawValue), UInt32(CH_OP_NEW_ARRAY.rawValue),
             UInt32(CH_OP_NEW_OBJ_BUF.rawValue), UInt32(CH_OP_NEW_ARR_BUF.rawValue),
             UInt32(CH_OP_NEW_CLOSURE.rawValue), UInt32(CH_OP_GET_UPVAL.rawValue),
             UInt32(CH_OP_GET_GLOBAL.rawValue), UInt32(CH_OP_ENTER_TRY.rawValue),
             UInt32(CH_OP_LEAVE_TRY.rawValue), UInt32(CH_OP_LOAD_THIS.rawValue),
             UInt32(CH_OP_LOAD_ARGUMENTS.rawValue):
            return false
        case UInt32(CH_OP_MOVE.rawValue), UInt32(CH_OP_NEG.rawValue),
             UInt32(CH_OP_NOT.rawValue), UInt32(CH_OP_BIT_NOT.rawValue),
             UInt32(CH_OP_GET_PROP.rawValue), UInt32(CH_OP_GET_LENGTH.rawValue),
             UInt32(CH_OP_NEW_CELL.rawValue), UInt32(CH_OP_LOAD_CELL.rawValue),
             UInt32(CH_OP_TYPEOF.rawValue):
            return reg == b
        case UInt32(CH_OP_ADD.rawValue), UInt32(CH_OP_SUB.rawValue),
             UInt32(CH_OP_MUL.rawValue), UInt32(CH_OP_DIV.rawValue),
             UInt32(CH_OP_MOD.rawValue), UInt32(CH_OP_BIT_AND.rawValue),
             UInt32(CH_OP_BIT_OR.rawValue), UInt32(CH_OP_BIT_XOR.rawValue),
             UInt32(CH_OP_SHL.rawValue), UInt32(CH_OP_SHR.rawValue),
             UInt32(CH_OP_USHR.rawValue), UInt32(CH_OP_LT.rawValue),
             UInt32(CH_OP_LE.rawValue), UInt32(CH_OP_GT.rawValue),
             UInt32(CH_OP_GE.rawValue), UInt32(CH_OP_EQ.rawValue),
             UInt32(CH_OP_NEQ.rawValue), UInt32(CH_OP_STRICT_EQ.rawValue),
             UInt32(CH_OP_STRICT_NEQ.rawValue), UInt32(CH_OP_GET_ELEM.rawValue),
             UInt32(CH_OP_INSTANCEOF.rawValue), UInt32(CH_OP_SUPER_INIT.rawValue):
            return reg == b || reg == c
        case UInt32(CH_OP_SET_ELEM.rawValue):
            return reg == a || reg == b || reg == c
        case UInt32(CH_OP_SET_PROP.rawValue), UInt32(CH_OP_ARRAY_PUSH.rawValue),
             UInt32(CH_OP_STORE_CELL.rawValue), UInt32(CH_OP_SET_PROTO.rawValue):
            return reg == a || reg == b
        case UInt32(CH_OP_SET_CL_UPVAL.rawValue):
            return reg == a || reg == c
        case UInt32(CH_OP_JMP_FALSE.rawValue), UInt32(CH_OP_JMP_TRUE.rawValue),
             UInt32(CH_OP_SET_GLOBAL.rawValue), UInt32(CH_OP_RET.rawValue),
             UInt32(CH_OP_THROW.rawValue), UInt32(CH_OP_INC_REG.rawValue),
             UInt32(CH_OP_DEC_REG.rawValue):
            return reg == a
        case UInt32(CH_OP_CALL.rawValue), UInt32(CH_OP_CALL_METHOD.rawValue),
             UInt32(CH_OP_CONSTRUCT.rawValue):
            return reg >= b && reg <= b &+ c
        case UInt32(CH_OP_CALL_THIS.rawValue), UInt32(CH_OP_TAIL_CALL.rawValue):
            return reg >= b && reg <= b &+ c &+ 1
        case UInt32(CH_OP_SWITCH_INT.rawValue), UInt32(CH_OP_SWITCH_STR.rawValue):
            return reg == a
        default:
            return true
        }
    }

    private static func peepholeIsDestinationLastProducer(_ op: UInt32) -> Bool {
        switch op {
        case UInt32(CH_OP_LOAD_CONST.rawValue), UInt32(CH_OP_LOAD_INT.rawValue),
             UInt32(CH_OP_LOAD_IMM.rawValue), UInt32(CH_OP_LOAD_STR.rawValue),
             UInt32(CH_OP_MOVE.rawValue),
             UInt32(CH_OP_ADD.rawValue), UInt32(CH_OP_SUB.rawValue),
             UInt32(CH_OP_MUL.rawValue), UInt32(CH_OP_DIV.rawValue),
             UInt32(CH_OP_MOD.rawValue), UInt32(CH_OP_NEG.rawValue),
             UInt32(CH_OP_NOT.rawValue), UInt32(CH_OP_BIT_NOT.rawValue),
             UInt32(CH_OP_BIT_AND.rawValue), UInt32(CH_OP_BIT_OR.rawValue),
             UInt32(CH_OP_BIT_XOR.rawValue), UInt32(CH_OP_SHL.rawValue),
             UInt32(CH_OP_SHR.rawValue), UInt32(CH_OP_USHR.rawValue),
             UInt32(CH_OP_LT.rawValue), UInt32(CH_OP_LE.rawValue),
             UInt32(CH_OP_GT.rawValue), UInt32(CH_OP_GE.rawValue),
             UInt32(CH_OP_EQ.rawValue), UInt32(CH_OP_NEQ.rawValue),
             UInt32(CH_OP_STRICT_EQ.rawValue), UInt32(CH_OP_STRICT_NEQ.rawValue),
             UInt32(CH_OP_NEW_OBJECT.rawValue), UInt32(CH_OP_NEW_ARRAY.rawValue),
             UInt32(CH_OP_NEW_OBJ_BUF.rawValue), UInt32(CH_OP_NEW_ARR_BUF.rawValue),
             UInt32(CH_OP_GET_PROP.rawValue), UInt32(CH_OP_GET_ELEM.rawValue),
             UInt32(CH_OP_GET_LENGTH.rawValue), UInt32(CH_OP_NEW_CLOSURE.rawValue),
             UInt32(CH_OP_GET_UPVAL.rawValue), UInt32(CH_OP_NEW_CELL.rawValue),
             UInt32(CH_OP_LOAD_CELL.rawValue), UInt32(CH_OP_GET_GLOBAL.rawValue),
             UInt32(CH_OP_CALL.rawValue), UInt32(CH_OP_CALL_METHOD.rawValue),
             UInt32(CH_OP_CALL_THIS.rawValue), UInt32(CH_OP_TAIL_CALL.rawValue), UInt32(CH_OP_CONSTRUCT.rawValue),
             UInt32(CH_OP_TYPEOF.rawValue), UInt32(CH_OP_INSTANCEOF.rawValue),
             UInt32(CH_OP_LOAD_THIS.rawValue), UInt32(CH_OP_LOAD_ARGUMENTS.rawValue):
            return true
        default:
            return false
        }
    }

    private static func peepholeIsPureKill(_ op: UInt32) -> Bool {
        switch op {
        case UInt32(CH_OP_LOAD_CONST.rawValue), UInt32(CH_OP_LOAD_INT.rawValue),
             UInt32(CH_OP_LOAD_IMM.rawValue), UInt32(CH_OP_MOVE.rawValue),
             UInt32(CH_OP_GET_UPVAL.rawValue), UInt32(CH_OP_LOAD_THIS.rawValue):
            return true
        default:
            return false
        }
    }

    /// Post-emission bytecode peephole pass: eliminates self-moves and coalesces trailing
    /// `OP tmp, ...; MOVE dst, tmp` when `tmp` is provably dead, then compacts `numRegs`
    /// while preserving all jump targets, `try` handlers, `SourcePositionTable` pcs, and
    /// `CH_OP_NOP` debugger markers (`LLP 0001#source-positions-and-debugger-markers`).
    @inline(never)
    private static func peepholeOptimize(fb: FuncBuilder, numParams: Int) {
        let codeLen = fb.code.count
        guard codeLen > 1 else { return }

        var pinned = [Bool](repeating: false, count: codeLen)
        var hasTry = false
        var pc = 0
        while pc < codeLen {
            let w = fb.code[pc]
            let op = w & 0xff
            switch op {
            case UInt32(CH_OP_JMP.rawValue), UInt32(CH_OP_JMP_FALSE.rawValue),
                 UInt32(CH_OP_JMP_TRUE.rawValue):
                let sbx = Int(Int16(bitPattern: UInt16(w >> 16)))
                let target = pc + 1 + sbx
                if target >= 0 && target < codeLen { pinned[target] = true }
            case UInt32(CH_OP_ENTER_TRY.rawValue):
                hasTry = true
                let sbx = Int(Int16(bitPattern: UInt16(w >> 16)))
                let target = pc + 1 + sbx
                if target >= 0 && target < codeLen { pinned[target] = true }
            case UInt32(CH_OP_NOP.rawValue):
                if ((w >> 8) & 0xff) != 0 { pinned[pc] = true }
            case UInt32(CH_OP_SWITCH_INT.rawValue):
                let range = Int(w >> 16)
                let total = 3 + range
                if pc + total <= codeLen {
                    let basePc = pc + total
                    let defT = basePc + Int(Int32(bitPattern: fb.code[pc + 2]))
                    if defT >= 0 && defT < codeLen { pinned[defT] = true }
                    for si in 0..<range {
                        let t = basePc + Int(Int32(bitPattern: fb.code[pc + 3 + si]))
                        if t >= 0 && t < codeLen { pinned[t] = true }
                    }
                }
            case UInt32(CH_OP_SWITCH_STR.rawValue):
                let log2Sz = Int(w >> 16)
                if log2Sz <= 12 {
                    let sz = 1 << log2Sz
                    let total = 2 + 2 * sz
                    if pc + total <= codeLen {
                        let basePc = pc + total
                        let defT = basePc + Int(Int32(bitPattern: fb.code[pc + 1]))
                        if defT >= 0 && defT < codeLen { pinned[defT] = true }
                        for si in 0..<sz {
                            if fb.code[pc + 2 + 2 * si] != 0xFFFF_FFFF {
                                let t = basePc + Int(Int32(bitPattern: fb.code[pc + 3 + 2 * si]))
                                if t >= 0 && t < codeLen { pinned[t] = true }
                            }
                        }
                    }
                }
            default:
                break
            }
            pc += peepholeInsnWords(w)
        }
        for pos in fb.positions {
            let p = Int(pos.pc)
            if p >= 0 && p < codeLen { pinned[p] = true }
        }

        // The jump at a suspension point also returns the value in its result register.
        var suspensionResults: [Int: UInt8] = [:]
        for s in fb.step?.suspensions ?? [] { suspensionResults[s.jumpPc] = s.result }

        func isDeadInBlock(from startPc: Int, reg: UInt32) -> Bool {
            var p = startPc
            var steps = 0
            while p < codeLen && steps < 32 {
                let w = fb.code[p]
                let op = w & 0xff
                if peepholeInsnReadsReg(w, reg) { return false }
                let a = (w >> 8) & 0xff
                if a == reg && (peepholeIsPureKill(op) || (!hasTry && peepholeIsDestinationLastProducer(op))) {
                    return true
                }
                if op == UInt32(CH_OP_RET.rawValue) { return true }
                if op == UInt32(CH_OP_JMP.rawValue) {
                    if let result = suspensionResults[p], UInt32(result) == reg { return false }
                    let sbx = Int(Int16(bitPattern: UInt16(w >> 16)))
                    let target = p + 1 + sbx
                    if target <= p || target >= codeLen { return false }
                    p = target
                    steps += 1
                    continue
                }
                if op == UInt32(CH_OP_JMP_FALSE.rawValue) || op == UInt32(CH_OP_JMP_TRUE.rawValue) ||
                   op == UInt32(CH_OP_ENTER_TRY.rawValue) || op == UInt32(CH_OP_THROW.rawValue) ||
                   op == UInt32(CH_OP_SWITCH_INT.rawValue) || op == UInt32(CH_OP_SWITCH_STR.rawValue) {
                    return false
                }
                if hasTry && !peepholeIsPureKill(op) && op != UInt32(CH_OP_NOP.rawValue) {
                    return false
                }
                p += peepholeInsnWords(w)
                steps += 1
            }
            return false
        }

        var deleted = [Bool](repeating: false, count: codeLen)
        var anyDeleted = false
        pc = 0
        while pc < codeLen {
            let w = fb.code[pc]
            let op = w & 0xff
            let words = peepholeInsnWords(w)
            let nextPc = pc + words

            // 1. Delete unpinned self-move `MOVE r, r`.
            if op == UInt32(CH_OP_MOVE.rawValue) && !pinned[pc] && pc + 1 < codeLen {
                let a = (w >> 8) & 0xff
                let b = (w >> 16) & 0xff
                if a == b {
                    deleted[pc] = true
                    anyDeleted = true
                    pc = nextPc
                    continue
                }
            }

            // 2. Coalesce `OP tmp, ...; MOVE dst, tmp` -> `OP dst, ...` when `tmp` is dead.
            if nextPc < codeLen && !pinned[nextPc] && peepholeIsDestinationLastProducer(op) {
                let w2 = fb.code[nextPc]
                if (w2 & 0xff) == UInt32(CH_OP_MOVE.rawValue) {
                    let tmp = (w >> 8) & 0xff
                    let dst = (w2 >> 8) & 0xff
                    let src = (w2 >> 16) & 0xff
                    if src == tmp && dst != tmp && isDeadInBlock(from: nextPc + 1, reg: tmp) {
                        if op == UInt32(CH_OP_MOVE.rawValue) && ((w >> 16) & 0xff) == dst && !pinned[pc] && nextPc + 1 < codeLen {
                            // `MOVE tmp, dst; MOVE dst, tmp` -> both dead.
                            deleted[pc] = true
                            deleted[nextPc] = true
                            anyDeleted = true
                            pc = nextPc + 1
                            continue
                        }
                        fb.code[pc] = (w & ~UInt32(0xff00)) | (dst << 8)
                        deleted[nextPc] = true
                        anyDeleted = true
                        pc = nextPc + 1
                        continue
                    }
                }
            }
            pc = nextPc
        }

        if anyDeleted {
            var oldToNew = [Int](repeating: 0, count: codeLen + 1)
            var newCode: [UInt32] = []
            newCode.reserveCapacity(codeLen)
            var i = 0
            while i < codeLen {
                oldToNew[i] = newCode.count
                let w = fb.code[i]
                let words = peepholeInsnWords(w)
                if !deleted[i] {
                    for k in 0..<words {
                        newCode.append(fb.code[i + k])
                    }
                }
                for k in 1..<words where i + k < codeLen {
                    oldToNew[i + k] = newCode.count
                }
                i += words
            }
            oldToNew[codeLen] = newCode.count

            // Patch relative jump, switch-table, and try-handler offsets against the compacted PCs.
            var oldPc = 0
            while oldPc < codeLen {
                let w = fb.code[oldPc]
                let op = w & 0xff
                let words = peepholeInsnWords(w)
                if !deleted[oldPc] {
                    let newPc = oldToNew[oldPc]
                    if op == UInt32(CH_OP_JMP.rawValue) || op == UInt32(CH_OP_JMP_FALSE.rawValue) ||
                       op == UInt32(CH_OP_JMP_TRUE.rawValue) || op == UInt32(CH_OP_ENTER_TRY.rawValue) {
                        let sbx = Int(Int16(bitPattern: UInt16(w >> 16)))
                        let oldTarget = oldPc + 1 + sbx
                        let newTarget = oldToNew[oldTarget]
                        let newRel = newTarget - (newPc + 1)
                        let a = (w >> 8) & 0xff
                        let encSbx = UInt32(UInt16(bitPattern: Int16(truncatingIfNeeded: newRel)))
                        newCode[newPc] = op | (a << 8) | (encSbx << 16)
                    } else if op == UInt32(CH_OP_SWITCH_INT.rawValue) {
                        let range = Int(w >> 16)
                        let oldBase = oldPc + words
                        let newBase = newPc + words
                        let oldDef = oldBase + Int(Int32(bitPattern: fb.code[oldPc + 2]))
                        newCode[newPc + 2] = UInt32(bitPattern: Int32(oldToNew[oldDef] - newBase))
                        for si in 0..<range {
                            let oldT = oldBase + Int(Int32(bitPattern: fb.code[oldPc + 3 + si]))
                            newCode[newPc + 3 + si] = UInt32(bitPattern: Int32(oldToNew[oldT] - newBase))
                        }
                    } else if op == UInt32(CH_OP_SWITCH_STR.rawValue) {
                        let sz = 1 << Int(w >> 16)
                        let oldBase = oldPc + words
                        let newBase = newPc + words
                        let oldDef = oldBase + Int(Int32(bitPattern: fb.code[oldPc + 1]))
                        newCode[newPc + 1] = UInt32(bitPattern: Int32(oldToNew[oldDef] - newBase))
                        for si in 0..<sz {
                            if fb.code[oldPc + 2 + 2 * si] != 0xFFFF_FFFF {
                                let oldT = oldBase + Int(Int32(bitPattern: fb.code[oldPc + 3 + 2 * si]))
                                newCode[newPc + 3 + 2 * si] = UInt32(bitPattern: Int32(oldToNew[oldT] - newBase))
                            }
                        }
                    }
                }
                oldPc += words
            }

            // Remap SourcePositionTable entries in ascending order (deduplicating collapsed pcs).
            if !fb.positions.isEmpty {
                var remapped: [SourcePositionTable.Entry] = []
                remapped.reserveCapacity(fb.positions.count)
                for entry in fb.positions {
                    let oldIdx = min(Int(entry.pc), codeLen)
                    let mappedPc = UInt32(clamping: oldToNew[oldIdx])
                    if let last = remapped.last {
                        if last.line == entry.line && last.column == entry.column { continue }
                        if last.pc == mappedPc {
                            remapped[remapped.count - 1] = .init(pc: mappedPc, line: entry.line, column: entry.column)
                            continue
                        }
                    }
                    remapped.append(.init(pc: mappedPc, line: entry.line, column: entry.column))
                }
                fb.positions = remapped
            }
            if !fb.debugLocals.isEmpty {
                for j in 0..<fb.debugLocals.count {
                    let sIdx = min(Int(fb.debugLocals[j].startPc), codeLen)
                    let eIdx = min(Int(fb.debugLocals[j].endPc), codeLen)
                    fb.debugLocals[j].startPc = UInt32(clamping: oldToNew[sIdx])
                    fb.debugLocals[j].endPc = UInt32(clamping: oldToNew[eIdx])
                }
            }
            if var step = fb.step {
                step.bodyStart = oldToNew[step.bodyStart]
                for i in step.suspensions.indices { step.suspensions[i].jumpPc = oldToNew[step.suspensions[i].jumpPc] }
                fb.step = step
            }
            fb.code = newCode
        }

        // Tighten `fb.maxRegs` to the highest register operand actually referenced in `fb.code`.
        var maxUsed = max(numParams, 0)
        for dl in fb.debugLocals {
            if Int(dl.reg) + 1 > maxUsed { maxUsed = Int(dl.reg) + 1 }
        }
        var scanPc = 0
        let finalLen = fb.code.count
        while scanPc < finalLen {
            let w = fb.code[scanPc]
            let op = w & 0xff
            let a = Int((w >> 8) & 0xff)
            let b = Int((w >> 16) & 0xff)
            let c = Int((w >> 24) & 0xff)
            switch op {
            case UInt32(CH_OP_NOP.rawValue), UInt32(CH_OP_JMP.rawValue), UInt32(CH_OP_LEAVE_TRY.rawValue):
                break
            case UInt32(CH_OP_LOAD_CONST.rawValue), UInt32(CH_OP_LOAD_INT.rawValue),
                 UInt32(CH_OP_LOAD_IMM.rawValue), UInt32(CH_OP_LOAD_STR.rawValue),
                 UInt32(CH_OP_JMP_FALSE.rawValue), UInt32(CH_OP_JMP_TRUE.rawValue),
                 UInt32(CH_OP_ENTER_TRY.rawValue), UInt32(CH_OP_NEW_OBJECT.rawValue),
                 UInt32(CH_OP_NEW_ARRAY.rawValue), UInt32(CH_OP_NEW_OBJ_BUF.rawValue),
                 UInt32(CH_OP_NEW_ARR_BUF.rawValue), UInt32(CH_OP_NEW_CLOSURE.rawValue),
                 UInt32(CH_OP_GET_UPVAL.rawValue), UInt32(CH_OP_GET_GLOBAL.rawValue),
                 UInt32(CH_OP_SET_GLOBAL.rawValue), UInt32(CH_OP_RET.rawValue),
                 UInt32(CH_OP_THROW.rawValue), UInt32(CH_OP_LOAD_THIS.rawValue),
                 UInt32(CH_OP_LOAD_ARGUMENTS.rawValue),
                 UInt32(CH_OP_SWITCH_INT.rawValue), UInt32(CH_OP_SWITCH_STR.rawValue):
                if a + 1 > maxUsed { maxUsed = a + 1 }
            case UInt32(CH_OP_MOVE.rawValue), UInt32(CH_OP_NEG.rawValue),
                 UInt32(CH_OP_NOT.rawValue), UInt32(CH_OP_BIT_NOT.rawValue),
                 UInt32(CH_OP_INC_REG.rawValue), UInt32(CH_OP_DEC_REG.rawValue),
                 UInt32(CH_OP_GET_PROP.rawValue), UInt32(CH_OP_SET_PROP.rawValue),
                 UInt32(CH_OP_GET_LENGTH.rawValue), UInt32(CH_OP_ARRAY_PUSH.rawValue),
                 UInt32(CH_OP_NEW_CELL.rawValue), UInt32(CH_OP_LOAD_CELL.rawValue),
                 UInt32(CH_OP_STORE_CELL.rawValue), UInt32(CH_OP_TYPEOF.rawValue),
                 UInt32(CH_OP_SET_PROTO.rawValue):
                let hi = max(a, b) + 1
                if hi > maxUsed { maxUsed = hi }
            case UInt32(CH_OP_SET_CL_UPVAL.rawValue):
                let hi = max(a, c) + 1
                if hi > maxUsed { maxUsed = hi }
            case UInt32(CH_OP_CALL.rawValue), UInt32(CH_OP_CALL_METHOD.rawValue),
                 UInt32(CH_OP_CONSTRUCT.rawValue):
                let hi = max(a, b + c) + 1
                if hi > maxUsed { maxUsed = hi }
            case UInt32(CH_OP_CALL_THIS.rawValue), UInt32(CH_OP_TAIL_CALL.rawValue):
                let hi = max(a, b + 1 + c) + 1
                if hi > maxUsed { maxUsed = hi }
            default:
                let hi = max(a, max(b, c)) + 1
                if hi > maxUsed { maxUsed = hi }
            }
            scanPc += peepholeInsnWords(w)
        }
        if maxUsed < Int(fb.maxRegs) {
            fb.maxRegs = UInt8(min(maxUsed, Int(UInt8.max)))
        }
    }

    func emitExprRead(_ expr: Expr, fb: FuncBuilder, allowDirectLocal: Bool) throws -> UInt8 {
        if case .this = expr, let tr = fb.cachedThisReg, !fb.isEvalDerivedCtorInScope() {
            return tr
        }
        if allowDirectLocal, case .identifier(let name) = expr,
           !fb.needsWithLookup(name), !fb.needsEvarLookup(name),
           let local = fb.lookupLocal(name), fb.isDirectReg(local), !local.isUninitialized {
            return local.reg
        }
        if allowDirectLocal, case .update(true, let isIncrement, .identifier(let name)) = expr,
           !fb.needsWithLookup(name), !fb.needsEvarLookup(name),
           !(fb.isStrict && (name == "eval" || name == "arguments")),
           let local = fb.lookupLocal(name), fb.isDirectReg(local), !local.isConst, !local.isUninitialized {
            fb.emit(Insn.abc(isIncrement ? CH_OP_INC_REG : CH_OP_DEC_REG, a: local.reg))
            return local.reg
        }
        let r = try fb.allocReg()
        try emitExpr(expr, into: r, fb: fb)
        return r
    }

    /// Destructuring's RequireObjectCoercible(value): calls the throwing __ch_require_obj helper only
    /// when the value is null or undefined (`value == null`), then copies the value into `dst`.
    private func emitRequireObjectCoercible(valueReg: UInt8, into dst: UInt8?, fb: FuncBuilder) throws {
        let saved = fb.nextReg
        let nullReg = try fb.allocReg()
        let cmpReg = try fb.allocReg()
        fb.emit(Insn.abc(CH_OP_LOAD_IMM, a: nullReg, b: 1))
        fb.emit(Insn.abc(CH_OP_EQ, a: cmpReg, b: valueReg, c: nullReg))
        let jOk = fb.emit(Insn.asbx(CH_OP_JMP_FALSE, a: cmpReg, sbx: 0))
        let reqBase = try fb.allocContiguous(2)
        try emitExpr(.identifier("__ch_require_obj"), into: reqBase, fb: fb)
        fb.emit(Insn.abc(CH_OP_MOVE, a: reqBase &+ 1, b: valueReg))
        fb.emit(Insn.abc(CH_OP_CALL, a: cmpReg, b: reqBase, c: 1))
        fb.patchJump(at: jOk, target: fb.code.count)
        if let dst, dst != valueReg {
            fb.emit(Insn.abc(CH_OP_MOVE, a: dst, b: valueReg))
        }
        fb.nextReg = saved
    }

    private static func isGuaranteedNumOrStringKey(_ expr: Expr) -> Bool {
        func isNumLit(_ e: Expr) -> Bool {
            switch e {
            case .number: return true
            case .unary(.neg, .number), .unary(.pos, .number): return true
            default: return false
            }
        }
        switch expr {
        case .number, .string:
            return true
        case .unary(.pos, _), .unary(.typeOf, _):
            return true
        case .binary(let bop, let l, let r):
            switch bop {
            case .ushr:
                return true
            case .add:
                if case .string = l { return true }
                if case .string = r { return true }
                return false
            case .sub, .mul, .div, .mod, .bitAnd, .bitOr, .bitXor, .shl, .shr:
                return isNumLit(l) || isNumLit(r)
            default:
                return false
            }
        default:
            return false
        }
    }

    private func emitToPropKey(from rawReg: UInt8, expr: Expr, into keyReg: UInt8, fb: FuncBuilder, requireObjReg: UInt8? = nil) throws {
        if Self.isGuaranteedNumOrStringKey(expr) {
            if let reqObj = requireObjReg {
                try emitRequireObjectCoercible(valueReg: reqObj, into: nil, fb: fb)
            }
            if keyReg != rawReg { fb.emit(Insn.abc(CH_OP_MOVE, a: keyReg, b: rawReg)) }
            return
        }
        let saved = fb.nextReg
        if let reqObj = requireObjReg {
            try emitRequireObjectCoercible(valueReg: reqObj, into: nil, fb: fb)
        }
        let base = try fb.allocContiguous(2)
        try emitExpr(.identifier("__ch_to_prop_key"), into: base, fb: fb)
        fb.emit(Insn.abc(CH_OP_MOVE, a: base &+ 1, b: rawReg))
        fb.emit(Insn.abc(CH_OP_CALL, a: keyReg, b: base, c: 1))
        fb.nextReg = saved
    }

    private func emitObjMethodOrExpr(_ expr: Expr, into dst: UInt8, homeObjExpr: Expr?, fb: FuncBuilder) throws {
        if let homeObjExpr,
           case .functionExpr(let name, let params, let formalLength, let restParam, let body, let isArrow, let isNonCtor, true, _, let hasNonSimple, let genKind, let source, let typeHints) = expr {
            let fnId = try compileFunction(
                name: name ?? "<anonymous>",
                params: params,
                formalLength: formalLength,
                restParam: restParam,
                body: body,
                parent: fb,
                isTopLevel: false,
                isArrow: isArrow,
                isNonConstructor: isNonCtor,
                hasNonSimpleParams: hasNonSimple,
                generatorKind: genKind,
                homeObjectExpr: homeObjExpr,
                selfBindingName: nil,
                source: source,
                typeHints: typeHints
            )
            try emitNewClosure(fnId: fnId, into: dst, fb: fb)
            return
        }
        try emitExpr(expr, into: dst, fb: fb)
    }

    func emitExpr(_ expr: Expr, into dst: UInt8, fb: FuncBuilder) throws {
        try stackGuard.check()
        let savedReg = fb.nextReg
        switch expr {
        case .number(let n):
            if n >= -32768.0 && n <= 32767.0 {
                let i = Int16(n)
                if Double(i) == n && !(i == 0 && n.sign == .minus) {
                    fb.emit(Insn.asbx(CH_OP_LOAD_INT, a: dst, sbx: i))
                    return
                }
            }
            let idx = fb.addConst(n)
            fb.emit(Insn.abx(CH_OP_LOAD_CONST, a: dst, bx: idx))

        case .bigInt(let lit):
            try emitExpr(.call(.identifier("__ch_bigint"), [.string(lit)]), into: dst, fb: fb)

        case .string(let s):
            let idx = internString(s)
            fb.emit(Insn.abx(CH_OP_LOAD_STR, a: dst, bx: idx))

        case .bool(let b):
            fb.emit(Insn.abc(CH_OP_LOAD_IMM, a: dst, b: b ? 3 : 2))

        case .null:
            fb.emit(Insn.abc(CH_OP_LOAD_IMM, a: dst, b: 1))

        case .hole:
            fb.emit(Insn.abc(CH_OP_LOAD_IMM, a: dst, b: 4))

        case .undefined:
            if let local = fb.lookupLocal("undefined") {
                try emitLoadLocal(local, into: dst, fb: fb)
            } else if let uv = fb.resolveUpvalue("undefined") {
                if uv.isBoxed {
                    let cellReg = try fb.allocReg()
                    fb.emit(Insn.abc(CH_OP_GET_UPVAL, a: cellReg, b: uv.index))
                    fb.emit(Insn.abc(CH_OP_LOAD_CELL, a: dst, b: cellReg))
                    fb.nextReg = savedReg
                } else {
                    fb.emit(Insn.abc(CH_OP_GET_UPVAL, a: dst, b: uv.index))
                }
            } else if fb.hasEnclosingDirectEval {
                try emitExpr(.call(.identifier("__ch_eval_get"), [.identifier("__ch_eval_env"), .string("undefined")]), into: dst, fb: fb)
            } else {
                fb.emit(Insn.abc(CH_OP_LOAD_IMM, a: dst, b: 0))
            }

        case .this:
            if fb.isEvalDerivedCtorInScope() {
                try emitExpr(.call(.identifier("__ch_eval_get_this"), [.identifier("__ch_eval_env")]), into: dst, fb: fb)
            } else if let localThis = fb.lookupLocal("__ch_this"), localThis.isBoxed {
                fb.emit(Insn.abc(CH_OP_LOAD_CELL, a: dst, b: localThis.reg))
            } else if let tr = fb.derivedThisReg {
                if tr != dst { fb.emit(Insn.abc(CH_OP_MOVE, a: dst, b: tr)) }
            } else if let tr = fb.cachedThisReg {
                if tr != dst { fb.emit(Insn.abc(CH_OP_MOVE, a: dst, b: tr)) }
            } else if fb.isArrow, let uv = fb.resolveUpvalue("__ch_this") {
                if uv.isBoxed {
                    let cellReg = try fb.allocReg()
                    fb.emit(Insn.abc(CH_OP_GET_UPVAL, a: cellReg, b: uv.index))
                    fb.emit(Insn.abc(CH_OP_LOAD_CELL, a: dst, b: cellReg))
                    fb.nextReg = savedReg
                } else {
                    fb.emit(Insn.abc(CH_OP_GET_UPVAL, a: dst, b: uv.index))
                }
            } else {
                fb.emit(Insn.abc(CH_OP_LOAD_THIS, a: dst, b: fb.isStrict ? 1 : 0))
            }

        case .newTarget:
            if let evalNt = fb.evalNewTargetInScope() {
                try emitExpr(evalNt, into: dst, fb: fb)
            } else if fb.isInClassFieldInScope() {
                fb.emit(Insn.abc(CH_OP_LOAD_IMM, a: dst, b: 0))
            } else if fb.isArrow, let uv = fb.resolveUpvalue("__ch_new_target") {
                fb.emit(Insn.abc(CH_OP_GET_UPVAL, a: dst, b: uv.index))
            } else {
                fb.emit(Insn.abc(CH_OP_LOAD_THIS, a: dst, b: 3))
            }

        case .superCall(let args):
            try emitSuperCallExpr(args: args, into: dst, fb: fb, savedReg: savedReg)

        case .superMember(let prop):
            guard let homeObj = fb.homeObjectExpr else {
                throw CompileError.codegenError("'super' property access used outside class/method")
            }
            let recvReg = try fb.allocReg()
            try emitExpr(.this, into: recvReg, fb: fb)
            let base = try fb.allocContiguous(4)
            try emitExpr(.identifier("__ch_super_get"), into: base, fb: fb)
            try emitExpr(homeObj, into: base &+ 1, fb: fb)
            fb.emit(Insn.abc(CH_OP_MOVE, a: base &+ 2, b: recvReg))
            try emitExpr(.string(prop), into: base &+ 3, fb: fb)
            fb.emit(Insn.abc(CH_OP_CALL, a: dst, b: base, c: 3))
            fb.nextReg = savedReg

        case .superIndex(let idx):
            guard let homeObj = fb.homeObjectExpr else {
                throw CompileError.codegenError("'super' property access used outside class/method")
            }
            // ES 13.3.7.1: GetThisBinding() MUST run BEFORE evaluating `idx`, and GetSuperBase BEFORE ToPropertyKey
            let recvReg = try fb.allocReg()
            try emitExpr(.this, into: recvReg, fb: fb)
            let keyReg = try fb.allocReg()
            try emitExpr(idx, into: keyReg, fb: fb)
            let base = try fb.allocContiguous(4)
            try emitExpr(.identifier("__ch_super_get"), into: base, fb: fb)
            try emitExpr(homeObj, into: base &+ 1, fb: fb)
            fb.emit(Insn.abc(CH_OP_MOVE, a: base &+ 2, b: recvReg))
            fb.emit(Insn.abc(CH_OP_MOVE, a: base &+ 3, b: keyReg))
            fb.emit(Insn.abc(CH_OP_CALL, a: dst, b: base, c: 3))
            fb.nextReg = savedReg

        case .importMeta:
            try emitExpr(.call(.identifier("__ch_import_meta"), [.string(currentModuleName)]), into: dst, fb: fb)

        case .identifier(let name):
            if let minDepth = fb.withMinDepth(for: name) {
                let objReg = try fb.allocReg()
                try emitWithFind(name: name, minDepth: minDepth, into: objReg, fb: fb)
                let jFallback = fb.emit(Insn.asbx(CH_OP_JMP_FALSE, a: objReg, sbx: 0))
                try emitWithGet(objReg: objReg, name: name, into: dst, fb: fb)
                let jDone = fb.emit(Insn.asbx(CH_OP_JMP, a: 0, sbx: 0))
                fb.patchJump(at: jFallback, target: fb.code.count)
                try emitPlainIdentifierLoad(name, into: dst, fb: fb, savedReg: fb.nextReg)
                fb.patchJump(at: jDone, target: fb.code.count)
                fb.nextReg = savedReg
            } else {
                try emitPlainIdentifierLoad(name, into: dst, fb: fb, savedReg: savedReg)
            }

        case .array(let elems):
            try emitArrayLiteral(elems, into: dst, fb: fb)
            fb.nextReg = savedReg

        case .object(let entries):
            try emitObjectExpr(entries: entries, into: dst, fb: fb, savedReg: savedReg)

        case .objectRich(let items):
            try emitObjectRichExpr(items: items, into: dst, fb: fb, savedReg: savedReg)

        case .spread(let inner):
            try emitExpr(inner, into: dst, fb: fb)

        case .awaitExpr(let operand):
            try emitAwaitExpr(operand, into: dst, fb: fb)

        case .yieldExpr(let operand, let delegate):
            try emitYieldExpr(operand, delegate: delegate, into: dst, fb: fb)

        case .unary(let op, let inner):
            try emitUnaryExpr(op: op, inner: inner, into: dst, fb: fb, savedReg: savedReg)

        case .binary(let op, let lhs, let rhs):
            if op == .inOp {
                try emitExpr(.call(.identifier("__ch_in"), [lhs, rhs]), into: dst, fb: fb)
                return
            }
            if op == .logicalAnd {
                try emitExpr(lhs, into: dst, fb: fb)
                let j = fb.emit(Insn.asbx(CH_OP_JMP_FALSE, a: dst, sbx: 0))
                try emitExpr(rhs, into: dst, fb: fb)
                fb.patchJump(at: j, target: fb.code.count)
                return
            }
            if op == .logicalOr {
                try emitExpr(lhs, into: dst, fb: fb)
                let j = fb.emit(Insn.asbx(CH_OP_JMP_TRUE, a: dst, sbx: 0))
                try emitExpr(rhs, into: dst, fb: fb)
                fb.patchJump(at: j, target: fb.code.count)
                return
            }
            if op == .nullish {
                try emitExpr(lhs, into: dst, fb: fb)
                let nullReg = try fb.allocReg()
                let cmpReg = try fb.allocReg()
                fb.emit(Insn.abc(CH_OP_LOAD_IMM, a: nullReg, b: 1)) // null
                fb.emit(Insn.abc(CH_OP_EQ, a: cmpReg, b: dst, c: nullReg)) // null == undefined is true
                let j = fb.emit(Insn.asbx(CH_OP_JMP_FALSE, a: cmpReg, sbx: 0))
                try emitExpr(rhs, into: dst, fb: fb)
                fb.patchJump(at: j, target: fb.code.count)
                fb.nextReg = savedReg
                return
            }
            if try emitLongBinaryChain(op: op, lhs: lhs, rhs: rhs, into: dst, fb: fb) {
                fb.nextReg = savedReg
                return
            }
            let lhsAllowDirect: Bool
            if case .identifier(let lhsName) = lhs {
                lhsAllowDirect = Self.isSideEffectFree(rhs) || !Self.mayAssignLocal(lhsName, in: rhs)
            } else {
                lhsAllowDirect = Self.isSideEffectFree(rhs)
            }
            let lr = try emitExprRead(lhs, fb: fb, allowDirectLocal: lhsAllowDirect)
            let rr = try emitExprRead(rhs, fb: fb, allowDirectLocal: true)
            fb.emit(Insn.abc(Self.binaryOpcode(op), a: dst, b: lr, c: rr))
            fb.nextReg = savedReg

        case .ternary(let cond, let t, let f):
            let falseJumps = try emitBranchIf(cond, jumpIfTrue: false, fb: fb)
            fb.nextReg = savedReg
            try emitExpr(t, into: dst, fb: fb)
            let jEnd = fb.emit(Insn.asbx(CH_OP_JMP, a: 0, sbx: 0))
            let elseStart = fb.code.count
            for j in falseJumps { fb.patchJump(at: j, target: elseStart) }
            try emitExpr(f, into: dst, fb: fb)
            fb.patchJump(at: jEnd, target: fb.code.count)

        case .assign(let target, let op, let rhs):
            try emitAssignExpr(target: target, op: op, rhs: rhs, into: dst, fb: fb, savedReg: savedReg)

        case .update(let isPrefix, let isIncrement, let target):
            try emitUpdateExpr(isPrefix: isPrefix, isIncrement: isIncrement, target: target, into: dst, fb: fb, savedReg: savedReg)

        case .member(let obj, let prop):
            let objReg = try emitExprRead(obj, fb: fb, allowDirectLocal: true)
            if prop == "length" {
                fb.emit(Insn.abc(CH_OP_GET_LENGTH, a: dst, b: objReg))
            } else {
                let atom = internAtom(prop)
                let ic = fb.allocIC()
                fb.emit(Insn.abc(CH_OP_GET_PROP, a: dst, b: objReg))
                fb.emit(Insn.propExt(atomId: atom, icIdx: ic))
            }
            fb.nextReg = savedReg

        case .privateMember(let obj, let pName):
            let objReg = try emitExprRead(obj, fb: fb, allowDirectLocal: true)
            try emitPrivateRead(pName, object: objReg, into: dst, fb: fb)
            fb.nextReg = savedReg

        case .privateIn(let pName, let obj):
            let key = try resolvePrivateName(pName).presenceKey
            try emitExpr(.call(.identifier("__ch_priv_in"), [obj, key]), into: dst, fb: fb)

        case .index(let obj, let idx):
            let objAllowDirect: Bool
            if case .identifier(let objName) = obj {
                objAllowDirect = Self.isSideEffectFree(idx) || !Self.mayAssignLocal(objName, in: idx)
            } else {
                objAllowDirect = Self.isSideEffectFree(idx)
            }
            let objReg = try emitExprRead(obj, fb: fb, allowDirectLocal: objAllowDirect)
            let idxReg = try emitExprRead(idx, fb: fb, allowDirectLocal: true)
            fb.emit(Insn.abc(CH_OP_GET_ELEM, a: dst, b: objReg, c: idxReg))
            fb.nextReg = savedReg

        case .optionalChain(let base, let ops):
            try emitOptionalChainExpr(base: base, ops: ops, into: dst, fb: fb, savedReg: savedReg)

        case .sequence(let exprs):
            for (i, e) in exprs.enumerated() {
                if i == exprs.count - 1 {
                    try emitExpr(e, into: dst, fb: fb)
                } else {
                    let tmp = try fb.allocReg()
                    try emitExpr(e, into: tmp, fb: fb)
                    fb.nextReg = savedReg
                }
            }

        case .call(.identifier("__ch_require_obj"), let args) where args.count == 1 && fb.lookupLocal("__ch_require_obj") == nil:
            // Pattern desugaring (Parser): the helper only throws, so test `value == null` inline.
            try emitExpr(args[0], into: dst, fb: fb)
            try emitRequireObjectCoercible(valueReg: dst, into: nil, fb: fb)
            fb.nextReg = savedReg

        case .call(.identifier("__ch_array_push"), let args) where args.count == 2:
            // The rest element of an array pattern (Parser). It is no call of `push`, which scripts can change.
            let array = try fb.allocReg()
            try emitExpr(args[0], into: array, fb: fb)
            try emitExpr(args[1], into: dst, fb: fb)
            fb.emit(Insn.abc(CH_OP_ARRAY_PUSH, a: array, b: dst))
            fb.nextReg = savedReg

        case .call(let callee, let args):
            try emitCallExpr(callee: callee, args: args, into: dst, fb: fb, savedReg: savedReg)

        case .dynamicImport(let spec, let opt, let phase):
            try emitExpr(.call(.identifier("__ch_dynamic_import"), [
                spec,
                opt ?? .undefined,
                .bool(opt != nil),
                .string(phase),
                .string(currentModuleName)
            ]), into: dst, fb: fb)

        case .newExpr(let callee, let args):
            let hasSpread = args.contains { if case .spread = $0 { return true }; return false }
            if hasSpread {
                try emitExpr(.call(.identifier("__ch_construct"), [callee, Self.argumentList(args)]), into: dst, fb: fb)
            } else {
                let base = try fb.allocContiguous(1 + args.count)
                try emitExpr(callee, into: base, fb: fb)
                for (i, arg) in args.enumerated() {
                    try emitExpr(arg, into: base &+ UInt8(1 + i), fb: fb)
                }
                fb.emit(Insn.abc(CH_OP_CONSTRUCT, a: dst, b: base, c: UInt8(args.count)))
                fb.nextReg = savedReg
            }

        case .functionExpr:
            try emitFunctionExpr(expr, overrideSelfBindingName: nil, into: dst, fb: fb)

        case .classExpr(let name, let superClass, let ctor, let methods, let fields, let staticBlocks, let source):
            try emitClassValue(name: name, superClass: superClass, ctor: ctor, methods: methods, fields: fields, staticBlocks: staticBlocks, source: source, into: dst, fb: fb)
        }
    }

    private func emitFunctionExpr(_ expr: Expr, overrideSelfBindingName: String?, into dst: UInt8, fb: FuncBuilder) throws {
        guard case .functionExpr(let name, let params, let formalLength, let restParam, let body, let isArrow, let isNonConstructor, let isMethod, let hasExplicitName, let hasNonSimpleParams, let generatorKind, let source, let typeHints) = expr else {
            try emitExpr(expr, into: dst, fb: fb)
            return
        }
        let savedReg = fb.nextReg
        let isSynthLower = (name?.hasPrefix("$ch_") == true) || (params.first?.hasPrefix("$ch_") == true)
        let selfName: String? = overrideSelfBindingName ?? ((!isMethod && !isArrow && hasExplicitName) ? name : nil)
        let fnId = try compileFunction(
            name: name ?? "<anonymous>",
            params: params,
            formalLength: formalLength,
            restParam: restParam,
            body: body,
            parent: fb,
            isTopLevel: false,
            isArrow: isArrow,
            isNonConstructor: isNonConstructor,
            hasNonSimpleParams: hasNonSimpleParams,
            generatorKind: generatorKind,
            derivedClassName: isArrow ? fb.derivedClassName : nil,
            superClassExpr: isArrow ? fb.superClassExpr : nil,
            homeObjectExpr: (isArrow || isMethod || isSynthLower) ? fb.homeObjectExpr : nil,
            derivedFieldInitStmts: isArrow ? fb.derivedFieldInitStmts : [],
            currentClassCtorName: isArrow ? fb.currentClassCtorName : nil,
            selfBindingName: selfName,
            source: source,
            typeHints: typeHints
        )
        try emitNewClosure(fnId: fnId, into: dst, fb: fb)
        // `finishStep` puts the cells of a step function in temporaries.
        fb.nextReg = savedReg
    }

    private func emitExprForLocalBinding(name: String, expr: Expr, into dst: UInt8, fb: FuncBuilder) throws {
        if fb.selfBoundVarFuncs.contains(name), Self.isQualifyingSelfBoundFuncExpr(expr) {
            try emitFunctionExpr(expr, overrideSelfBindingName: name, into: dst, fb: fb)
        } else {
            try emitExpr(expr, into: dst, fb: fb)
        }
    }

    @inline(never)
    private func emitVarDeclStmt(kind: VarDeclKind, name: String, initExpr: Expr?, fb: FuncBuilder, savedReg: UInt8) throws {
        if kind == .varKind && initExpr == nil {
            switch name {
            case "__ch_param_scope_start": fb.inParamEvalScope = true; return
            case "__ch_param_scope_end": fb.inParamEvalScope = false; return
            case "__ch_field_scope_start": fb.inClassFieldScope = true; return
            case "__ch_field_scope_end": fb.inClassFieldScope = false; return
            case "__ch_param_body_split": return
            default: break
            }
        }
        if fb.isStrict && !name.hasPrefix("__ch_") && (name == "eval" || name == "arguments") {
            throw CompileError.codegenError("SyntaxError: Unexpected eval or arguments in strict mode")
        }
        if kind == .varKind {
            let isSynth = name.hasPrefix("__ch_") || name.hasPrefix("$ch_")
            if !isSynth {
                if let initExpr, fb.needsWithLookup(name) {
                    let tmp = try fb.allocReg()
                    try emitAssignExpr(target: .identifier(name), op: .assign, rhs: initExpr, into: tmp, fb: fb, savedReg: savedReg)
                    return
                }
                if fb.evalVarMode != .none {
                    if let initExpr {
                        let tmp = try fb.allocReg()
                        try emitAssignExpr(target: .identifier(name), op: .assign, rhs: initExpr, into: tmp, fb: fb, savedReg: savedReg)
                    }
                    return
                }
                // `catch (e) { var e = 1 }` writes to the `catch` parameter.
                if fb.isTopLevel, fb.lookupLocal(name) == nil {
                    if let initExpr {
                        let tmp = try fb.allocReg()
                        try emitExpr(initExpr, into: tmp, fb: fb)
                        let atom = internAtom(name)
                        let ic = fb.allocIC()
                        fb.emit(Insn.abc(CH_OP_SET_GLOBAL, a: tmp))
                        fb.emit(Insn.propExt(atomId: atom, icIdx: ic))
                        fb.nextReg = savedReg
                    }
                    return
                }
            }
            if fb.sharedParams.contains(name), fb.lookupLocal(name) == nil {
                if let initExpr {
                    let tmp = try fb.allocReg()
                    try emitExprForLocalBinding(name: name, expr: initExpr, into: tmp, fb: fb)
                    try emitStore(target: .identifier(name), valueReg: tmp, fb: fb)
                    fb.nextReg = savedReg
                }
            } else if let local = fb.lookupLocal(name) {
                if let initExpr {
                    if !fb.isDirectReg(local) || !canEmitIntoLocal(name, initExpr, fb: fb) {
                        let tmp = try fb.allocReg()
                        try emitExprForLocalBinding(name: name, expr: initExpr, into: tmp, fb: fb)
                        try emitStoreLocal(local, from: tmp, fb: fb)
                    } else {
                        try emitExprForLocalBinding(name: name, expr: initExpr, into: local.reg, fb: fb)
                    }
                    fb.nextReg = savedReg
                }
            } else {
                let r = try fb.allocReg()
                let boxed = fb.shouldBox(name)
                let valReg = boxed ? try fb.allocReg() : r
                if let initExpr {
                    try emitExprForLocalBinding(name: name, expr: initExpr, into: valReg, fb: fb)
                } else {
                    fb.emit(Insn.abc(CH_OP_LOAD_IMM, a: valReg, b: 0))
                }
                if boxed {
                    fb.emit(Insn.abc(CH_OP_NEW_CELL, a: r, b: valReg))
                    fb.nextReg = r &+ 1
                }
                fb.addLocal(.init(name: name, reg: r, isBoxed: boxed, isConst: false, declKind: .varKind, depth: fb.scopeDepth))
            }
        } else if fb.isTopLevel && fb.scopeDepth == 0 {
            if kind == .constKind { fb.topLevelConsts.insert(name) }
            let tmp = try fb.allocReg()
            if let initExpr {
                try emitExpr(initExpr, into: tmp, fb: fb)
            } else {
                fb.emit(Insn.abc(CH_OP_LOAD_IMM, a: tmp, b: 0))
            }
            if name.hasPrefix("__ch_") {
                let atom = internAtom(name)
                let ic = fb.allocIC()
                fb.emit(Insn.abc(CH_OP_SET_GLOBAL, a: tmp))
                fb.emit(Insn.propExt(atomId: atom, icIdx: ic))
            } else {
                let base = try fb.allocContiguous(4)
                try emitExpr(.identifier("__ch_decl_lex"), into: base, fb: fb)
                try emitExpr(.string(name), into: base &+ 1, fb: fb)
                fb.emit(Insn.abc(CH_OP_MOVE, a: base &+ 2, b: tmp))
                fb.emit(Insn.abc(CH_OP_LOAD_IMM, a: base &+ 3, b: kind.isConstLike ? 3 : 2))
                fb.emit(Insn.abc(CH_OP_CALL, a: tmp, b: base, c: 3))
                fb.topLevelTdzNames.remove(name)
            }
            fb.nextReg = savedReg
        } else if let idx = fb.lookupLocalIndexAtCurrentDepth(name), fb.locals[idx].isUninitialized {
            let local = fb.locals[idx]
            let direct = fb.isDirectReg(local)
            let valReg = direct ? local.reg : try fb.allocReg()
            if let initExpr {
                try emitExprForLocalBinding(name: name, expr: initExpr, into: valReg, fb: fb)
            } else {
                fb.emit(Insn.abc(CH_OP_LOAD_IMM, a: valReg, b: 0))
            }
            if !direct {
                try emitStoreLocal(local, from: valReg, fb: fb)
            }
            fb.locals[idx].isUninitialized = false
            if kind == .constKind && direct {
                if let initExpr {
                    fb.locals[idx].isKnownPrimitive = Self.isGuaranteedPrimitiveExpr(initExpr, fb: fb)
                } else {
                    fb.locals[idx].isKnownPrimitive = true
                }
            }
            fb.nextReg = savedReg
        } else {
            let r = try fb.allocReg()
            let boxed = fb.shouldBox(name)
            let valReg = boxed ? try fb.allocReg() : r
            let knownPrim = (kind == .constKind) && !boxed && (initExpr.map { Self.isGuaranteedPrimitiveExpr($0, fb: fb) } ?? true)
            if let initExpr {
                try emitExprForLocalBinding(name: name, expr: initExpr, into: valReg, fb: fb)
            } else {
                fb.emit(Insn.abc(CH_OP_LOAD_IMM, a: valReg, b: 0))
            }
            if boxed {
                fb.emit(Insn.abc(CH_OP_NEW_CELL, a: r, b: valReg))
                fb.nextReg = r &+ 1
            }
            fb.addLocal(.init(name: name, reg: r, isBoxed: boxed, isConst: kind.isConstLike, declKind: kind, depth: fb.scopeDepth, isKnownPrimitive: knownPrim))
        }
    }

    private static func extractSwitchInt32(_ expr: Expr) -> Int32? {
        let d: Double
        switch expr {
        case .number(let n):
            d = n
        case .unary(.neg, .number(let n)):
            d = -n
        case .unary(.pos, .number(let n)):
            d = n
        default:
            return nil
        }
        guard d.isFinite && d == d.rounded(.towardZero) && d >= Double(Int32.min) && d <= Double(Int32.max) else {
            return nil
        }
        return Int32(d)
    }

    @inline(never)
    private func emitSwitchStmt(discriminant: Expr, cases: [SwitchCase], fb: FuncBuilder, completionReg: UInt8?, savedReg: UInt8) throws {
        let lbl = fb.pendingLabel; fb.pendingLabel = nil
        if let cr = completionReg {
            fb.emit(Insn.abc(CH_OP_LOAD_IMM, a: cr, b: 0))
        }
        let discReg = try fb.allocReg()
        try emitExpr(discriminant, into: discReg, fb: fb)
        fb.scopeDepth += 1
        let switchLocalCount = fb.locals.count
        let allCaseStmts = cases.flatMap(\.body)
        // A register that can hold the TDZ value cannot stay live across an `await`: cells hold it.
        let suspends = fb.step != nil && ResumableFunctions.containsSuspension([.switchStmt(discriminant: .undefined, cases: cases)])
        try preRegisterLexDecls(in: allCaseStmts, fb: fb, boxesAll: suspends)
        try hoistBlockFuncDecls(in: allCaseStmts, fb: fb)
        let postLexReg = fb.nextReg
        fb.pushLoop(.init(isSwitch: true, isBlock: false, label: lbl))

        // Classify whether all non-default case expressions are pure Int32 or String literals.
        var defaultIdx: Int? = nil
        var allInts = true
        var allStrings = true
        var intCases: [Int32: Int] = [:]
        var minIntVal: Int32 = Int32.max
        var maxIntVal: Int32 = Int32.min
        var strSeen: Set<UTF8Key> = []
        var strCases: [(String, Int)] = []
        for (idx, c) in cases.enumerated() {
            if let test = c.test {
                if allInts, let iv = Self.extractSwitchInt32(test) {
                    if intCases[iv] == nil {
                        intCases[iv] = idx
                        if iv < minIntVal { minIntVal = iv }
                        if iv > maxIntVal { maxIntVal = iv }
                    }
                } else {
                    allInts = false
                }
                if allStrings, case .string(let sv) = test {
                    if strSeen.insert(UTF8Key(sv)).inserted {
                        strCases.append((sv, idx))
                    }
                } else {
                    allStrings = false
                }
            } else {
                defaultIdx = idx
            }
        }

        let intSpan: Int64 = (allInts && intCases.count >= 4) ? (Int64(maxIntVal) - Int64(minIntVal) + 1) : 0
        let useIntTable = allInts && intCases.count >= 4 && intSpan >= 4 && intSpan <= 1024 && intSpan <= Int64(intCases.count) * 4
        let useStrTable = !useIntTable && allStrings && strCases.count >= 4 && strCases.count <= 2048

        if useIntTable {
            let range = Int(intSpan)
            let switchPc = fb.emit(Insn.abx(CH_OP_SWITCH_INT, a: discReg, bx: UInt16(range)))
            fb.emit(UInt32(bitPattern: minIntVal))
            fb.emit(0) // defaultRel placeholder
            for _ in 0..<range { fb.emit(0) }
            fb.nextReg = postLexReg

            var caseTargets: [Int] = Array(repeating: 0, count: cases.count)
            for (idx, c) in cases.enumerated() {
                caseTargets[idx] = fb.code.count
                for stmt in c.body {
                    if case .funcDecl = stmt { continue }
                    try emitStmt(stmt, fb: fb, completionReg: completionReg)
                }
            }
            let exitTarget = fb.code.count
            let basePc = switchPc + 3 + range
            let defTarget = defaultIdx.map { caseTargets[$0] } ?? exitTarget
            fb.code[switchPc + 2] = UInt32(bitPattern: Int32(defTarget - basePc))
            for i in 0..<range {
                let v = Int32(Int64(minIntVal) + Int64(i))
                let tgt = intCases[v].map { caseTargets[$0] } ?? defTarget
                fb.code[switchPc + 3 + i] = UInt32(bitPattern: Int32(tgt - basePc))
            }
            let patch = fb.loopStack.removeLast()
            for j in patch.breakJumps { fb.patchJump(at: j, target: exitTarget) }
            fb.popLocals(to: switchLocalCount)
            fb.scopeDepth -= 1
            fb.nextReg = savedReg
            return
        }

        if useStrTable {
            var log2Sz = 3
            while (1 << log2Sz) < strCases.count * 2 && log2Sz < 12 { log2Sz += 1 }
            let tableSize = 1 << log2Sz
            let mask = tableSize - 1
            var slotStrIdx = [UInt32](repeating: 0xFFFF_FFFF, count: tableSize)
            var slotCaseIdx = [Int](repeating: -1, count: tableSize)
            for (s, cIdx) in strCases {
                let sIdx = internString(s)
                var h: UInt32 = 2166136261
                for byte in s.utf8 {
                    h ^= UInt32(byte)
                    h &*= 16777619
                }
                var slot = Int(h) & mask
                while slotStrIdx[slot] != 0xFFFF_FFFF { slot = (slot + 1) & mask }
                slotStrIdx[slot] = UInt32(sIdx)
                slotCaseIdx[slot] = cIdx
            }
            let switchPc = fb.emit(Insn.abx(CH_OP_SWITCH_STR, a: discReg, bx: UInt16(log2Sz)))
            fb.emit(0) // defaultRel placeholder
            for i in 0..<tableSize {
                fb.emit(slotStrIdx[i])
                fb.emit(0) // caseRel placeholder
            }
            fb.nextReg = postLexReg

            var caseTargets: [Int] = Array(repeating: 0, count: cases.count)
            for (idx, c) in cases.enumerated() {
                caseTargets[idx] = fb.code.count
                for stmt in c.body {
                    if case .funcDecl = stmt { continue }
                    try emitStmt(stmt, fb: fb, completionReg: completionReg)
                }
            }
            let exitTarget = fb.code.count
            let basePc = switchPc + 2 + 2 * tableSize
            let defTarget = defaultIdx.map { caseTargets[$0] } ?? exitTarget
            fb.code[switchPc + 1] = UInt32(bitPattern: Int32(defTarget - basePc))
            for i in 0..<tableSize {
                if slotCaseIdx[i] >= 0 {
                    fb.code[switchPc + 3 + 2 * i] = UInt32(bitPattern: Int32(caseTargets[slotCaseIdx[i]] - basePc))
                }
            }
            let patch = fb.loopStack.removeLast()
            for j in patch.breakJumps { fb.patchJump(at: j, target: exitTarget) }
            fb.popLocals(to: switchLocalCount)
            fb.scopeDepth -= 1
            fb.nextReg = savedReg
            return
        }

        var caseBodyJumps: [(caseIdx: Int, jmpPc: Int)] = []
        let testReg = try fb.allocReg()
        let cmpReg = try fb.allocReg()
        for (idx, c) in cases.enumerated() {
            if let test = c.test {
                try emitExpr(test, into: testReg, fb: fb)
                fb.emit(Insn.abc(CH_OP_STRICT_EQ, a: cmpReg, b: discReg, c: testReg))
                let j = fb.emit(Insn.asbx(CH_OP_JMP_TRUE, a: cmpReg, sbx: 0))
                caseBodyJumps.append((idx, j))
            }
        }
        let jmpDefaultOrEnd = fb.emit(Insn.asbx(CH_OP_JMP, a: 0, sbx: 0))
        fb.nextReg = postLexReg // release testReg & cmpReg while keeping discReg + switch lexicals reserved

        var caseTargets: [Int] = Array(repeating: 0, count: cases.count)
        for (idx, c) in cases.enumerated() {
            caseTargets[idx] = fb.code.count
            for stmt in c.body {
                if case .funcDecl = stmt { continue }
                try emitStmt(stmt, fb: fb, completionReg: completionReg)
            }
        }
        let exitTarget = fb.code.count
        for (cIdx, jPc) in caseBodyJumps {
            fb.patchJump(at: jPc, target: caseTargets[cIdx])
        }
        if let dIdx = defaultIdx {
            fb.patchJump(at: jmpDefaultOrEnd, target: caseTargets[dIdx])
        } else {
            fb.patchJump(at: jmpDefaultOrEnd, target: exitTarget)
        }
        let patch = fb.loopStack.removeLast()
        for j in patch.breakJumps { fb.patchJump(at: j, target: exitTarget) }
        fb.popLocals(to: switchLocalCount)
        fb.scopeDepth -= 1
        fb.nextReg = savedReg
    }

    @inline(never)
    private func emitTryCatchStmt(tryBody: [Stmt], catchVar: String?, catchBody: [Stmt]?, finallyBody: [Stmt]?, keepOuterScope: Bool, fb: FuncBuilder, completionReg: UInt8?, savedReg: UInt8) throws {
        // When both `catch` and `finally` exist, wrap `try/catch` inside an outer `try/finally` so
        // exceptions thrown from `catch` still execute `finally` (and abrupt completions in `finally` override).
        if let catchBody, let finallyBody {
            try emitTryCatchStmt(
                tryBody: [.tryCatch(tryBody: tryBody, catchVar: catchVar, catchBody: catchBody, finallyBody: nil, keepOuterScope: keepOuterScope)],
                catchVar: nil,
                catchBody: nil,
                finallyBody: finallyBody,
                keepOuterScope: true,
                fb: fb,
                completionReg: completionReg,
                savedReg: savedReg
            )
            return
        }
        let localsAtStart = fb.locals.count
        if let catchBody {
            let excReg = try fb.allocReg()
            let enterPc = fb.emit(Insn.asbx(CH_OP_ENTER_TRY, a: excReg, sbx: 0))
            fb.pushTry(hasScriptHandler: true)
            if !keepOuterScope { fb.scopeDepth += 1 }
            fb.returnsPromise = fb.returnsPromise || catchVar == ResumableFunctions.promiseBodyCatchName
            let preTryLocals = fb.locals.count
            if !keepOuterScope, let cr = completionReg {
                fb.emit(Insn.abc(CH_OP_LOAD_IMM, a: cr, b: 0))
            }
            if !keepOuterScope {
                try preRegisterLexDecls(in: tryBody, fb: fb)
            }
            try hoistBlockFuncDecls(in: tryBody, fb: fb)
            for s in tryBody {
                if case .funcDecl = s { continue }
                try emitStmt(s, fb: fb, completionReg: completionReg)
            }
            if !keepOuterScope {
                fb.popLocals(to: preTryLocals)
                fb.scopeDepth -= 1
            }
            if catchVar == ResumableFunctions.promiseBodyCatchName { fb.returnsPromise = false }
            fb.tryStack.removeLast()
            fb.emit(Insn.abc(CH_OP_LEAVE_TRY))
            let jmpAfter = fb.emit(Insn.asbx(CH_OP_JMP, a: 0, sbx: 0))

            fb.patchJump(at: enterPc, target: fb.code.count)
            fb.scopeDepth += 1
            let preCatchLocals = fb.locals.count
            if let catchVar {
                if fb.isStrict && (catchVar == "eval" || catchVar == "arguments") {
                    throw CompileError.codegenError("SyntaxError: Unexpected eval or arguments in strict mode")
                }
                let boxed = fb.shouldBox(catchVar)
                let isSimpleCatch = !catchVar.hasPrefix("__ch_")
                if boxed {
                    let cellReg = try fb.allocReg()
                    fb.emit(Insn.abc(CH_OP_NEW_CELL, a: cellReg, b: excReg))
                    fb.addLocal(.init(name: catchVar, reg: cellReg, isBoxed: true, isConst: false, declKind: .letKind, depth: fb.scopeDepth, isSimpleCatchParam: isSimpleCatch))
                } else {
                    fb.addLocal(.init(name: catchVar, reg: excReg, isBoxed: false, isConst: false, declKind: .letKind, depth: fb.scopeDepth, isSimpleCatchParam: isSimpleCatch))
                }
            }
            if let cr = completionReg {
                fb.emit(Insn.abc(CH_OP_LOAD_IMM, a: cr, b: 0))
            }
            try preRegisterLexDecls(in: catchBody, fb: fb)
            try hoistBlockFuncDecls(in: catchBody, fb: fb)
            for s in catchBody {
                if case .funcDecl = s { continue }
                try emitStmt(s, fb: fb, completionReg: completionReg)
            }
            fb.popLocals(to: preCatchLocals)
            fb.scopeDepth -= 1
            fb.patchJump(at: jmpAfter, target: fb.code.count)
        } else if let finallyBody {
            let excReg = try fb.allocReg()
            let enterPc = fb.emit(Insn.asbx(CH_OP_ENTER_TRY, a: excReg, sbx: 0))
            fb.pushTry(finallyBody: finallyBody, hasScriptHandler: true)
            if !keepOuterScope { fb.scopeDepth += 1 }
            let preTry = fb.locals.count
            if !keepOuterScope, let cr = completionReg {
                fb.emit(Insn.abc(CH_OP_LOAD_IMM, a: cr, b: 0))
            }
            if !keepOuterScope {
                try preRegisterLexDecls(in: tryBody, fb: fb)
            }
            try hoistBlockFuncDecls(in: tryBody, fb: fb)
            for s in tryBody {
                if case .funcDecl = s { continue }
                try emitStmt(s, fb: fb, completionReg: completionReg)
            }
            if !keepOuterScope {
                fb.popLocals(to: preTry)
                fb.scopeDepth -= 1
            }
            fb.tryStack.removeLast()
            fb.emit(Insn.abc(CH_OP_LEAVE_TRY))
            // Normal path: run finally
            try emitFinallyBlock(finallyBody, completionReg: completionReg, fb: fb)
            let jmpEnd = fb.emit(Insn.asbx(CH_OP_JMP, a: 0, sbx: 0))
            // Exception path: run finally then rethrow
            fb.patchJump(at: enterPc, target: fb.code.count)
            try emitFinallyBlock(finallyBody, completionReg: completionReg, fb: fb)
            fb.emit(Insn.abc(CH_OP_THROW, a: excReg))
            fb.patchJump(at: jmpEnd, target: fb.code.count)
        }
        // A try that keeps the outer scope (destructuring) frees its registers too, unless it left
        // a binding in a register above `savedReg`.
        if !keepOuterScope || fb.locals.count == localsAtStart { fb.nextReg = savedReg }
    }

    @inline(never)
    private func emitSuperCallExpr(args: [Expr], into dst: UInt8, fb: FuncBuilder, savedReg: UInt8) throws {
        if fb.allowEvalSuperCallInScope() {
            try emitExpr(.call(.identifier("__ch_eval_super_call"), [.identifier("__ch_eval_env"), .array(args)]), into: dst, fb: fb)
            fb.nextReg = savedReg
            return
        }
        guard let derivedClsName = fb.derivedClassName else {
            throw CompileError.codegenError("'super()' used outside derived class constructor")
        }
        // ES 13.3.7.1: GetSuperConstructor() reads live [[Prototype]] of the active class constructor
        // BEFORE evaluating arguments, and checks IsConstructor AFTER evaluating arguments.
        let liveSuperCtorExpr = Expr.call(.identifier("__ch_get_super_ctor"), [.identifier(derivedClsName)])
        let superInstReg = try fb.allocReg()
        if args.count == 1, case .spread(.identifier("__ch_forward_args")) = args[0] {
            try emitExpr(.call(.identifier("__ch_construct_forward"), [liveSuperCtorExpr, .newTarget]), into: superInstReg, fb: fb)
        } else {
            let hasSpread = args.contains { if case .spread = $0 { return true }; return false }
            if hasSpread || args.count > 200 {
                try emitExpr(.call(.identifier("__ch_construct"), [liveSuperCtorExpr, Self.argumentList(args), .newTarget]), into: superInstReg, fb: fb)
            } else {
                // The arguments go straight to the call, so no argument array is made.
                try emitExpr(.call(.identifier("__ch_construct_args"), [liveSuperCtorExpr, .newTarget] + args), into: superInstReg, fb: fb)
            }
        }
        let targetCtorReg = try fb.allocReg()
        try emitExpr(.newTarget, into: targetCtorReg, fb: fb)
        let initReg = try fb.allocReg()
        fb.emit(Insn.abc(CH_OP_SUPER_INIT, a: initReg, b: superInstReg, c: targetCtorReg))

        // ES 9.1.1.3.1 BindThisValue: throw ReferenceError if `this` was already initialized,
        // without mutating `this` or re-running instance field initializers.
        let thisCellReg: UInt8
        if let localThis = fb.lookupLocal("__ch_this"), localThis.isBoxed {
            thisCellReg = localThis.reg
        } else if fb.isArrow, let uv = fb.resolveUpvalue("__ch_this"), uv.isBoxed {
            let cr = try fb.allocReg()
            fb.emit(Insn.abc(CH_OP_GET_UPVAL, a: cr, b: uv.index))
            thisCellReg = cr
        } else {
            throw CompileError.codegenError("'super()' used outside derived class constructor")
        }
        let bindBase = try fb.allocContiguous(3)
        try emitExpr(.identifier("__ch_bind_this_cell"), into: bindBase, fb: fb)
        fb.emit(Insn.abc(CH_OP_MOVE, a: bindBase &+ 1, b: thisCellReg))
        fb.emit(Insn.abc(CH_OP_MOVE, a: bindBase &+ 2, b: initReg))
        let outThisReg = try fb.allocReg()
        fb.emit(Insn.abc(CH_OP_CALL, a: outThisReg, b: bindBase, c: 2))
        if let thisReg = fb.derivedThisReg, thisReg != outThisReg {
            fb.emit(Insn.abc(CH_OP_MOVE, a: thisReg, b: outThisReg))
        }
        if !fb.derivedFieldInitStmts.isEmpty {
            let postInitReg = fb.nextReg
            let position = fb.positions.last
            for initStmt in fb.derivedFieldInitStmts {
                try emitStmt(initStmt, fb: fb)
            }
            // The code after this belongs to the statement with the `super()` again.
            if let position { fb.notePosition(line: position.line, column: position.column) }
            fb.nextReg = postInitReg
        }
        if dst != outThisReg {
            fb.emit(Insn.abc(CH_OP_MOVE, a: dst, b: outThisReg))
        }
        fb.nextReg = savedReg
    }

    @inline(never)
    private func emitObjectExpr(entries: [(String, Expr)], into dst: UInt8, fb: FuncBuilder, savedReg: UInt8) throws {
        var prefixCount = 0
        if entries.count >= 2 {
            var seenKeys = Set<UTF8Key>()
            seenKeys.reserveCapacity(min(entries.count, 255))
            for (k, v) in entries {
                if prefixCount >= Self.maxLiteralProperties { break }
                guard Self.isSafeLiteralPropKey(k), Self.isConstantLiteralExpr(v) else { break }
                let rk = UTF8Key(k)
                if !seenKeys.insert(rk).inserted { break }
                prefixCount += 1
            }
        }
        var emittedStart = 0
        if prefixCount >= 2 {
            let tplCap: UInt16 = (entries.count == 2)
                ? 2
                : UInt16(min(max(entries.count, 4), 255))
            if let tplIdx = internLiteralObjectTemplate(pairs: Array(entries[0..<prefixCount]), inlineCap: tplCap) {
                fb.emit(Insn.abx(CH_OP_NEW_OBJ_BUF, a: dst, bx: tplIdx))
                emittedStart = prefixCount
            }
        }
        if emittedStart == 0 {
            let canDeferAlloc: Bool = {
                guard entries.count >= 2 && entries.count <= 6,
                      Int(fb.nextReg) + entries.count < 235 else { return false }
                var seenKeys = Set<UTF8Key>()
                seenKeys.reserveCapacity(entries.count)
                for (k, v) in entries {
                    guard Self.isSafeLiteralPropKey(k) else { return false }
                    if case .functionExpr(_, _, _, _, _, _, _, true, _, _, _, _, _) = v { return false }
                    if !seenKeys.insert(UTF8Key(k)).inserted { return false }
                }
                return true
            }()
            if canDeferAlloc {
                // Evaluate property value expressions before allocating the object so the object
                // stays in the nursery across child calls and back-to-back NEW_OBJECT + SET_PROP
                // instructions fuse cleanly in AOT (`detectFusedLiterals`).
                var valRegs: [UInt8] = []
                valRegs.reserveCapacity(entries.count)
                for (_, v) in entries {
                    let vr = try fb.allocReg()
                    try emitExpr(v, into: vr, fb: fb)
                    fb.nextReg = vr &+ 1
                    valRegs.append(vr)
                }
                let cap: UInt8 = (entries.count == 1 || entries.count == 2) ? 2 : UInt8(min(max(entries.count, 4), 64))
                fb.emit(Insn.abc(CH_OP_NEW_OBJECT, a: dst, b: cap))
                for (i, (k, _)) in entries.enumerated() {
                    let atom = internAtom(k)
                    let ic = fb.allocIC()
                    fb.emit(Insn.abc(CH_OP_SET_PROP, a: dst, b: valRegs[i], c: 1))
                    fb.emit(Insn.propExt(atomId: atom, icIdx: ic))
                }
                fb.nextReg = savedReg
                return
            }
            let cap: UInt8 = (entries.count == 1 || entries.count == 2) ? 2 : UInt8(min(max(entries.count, 4), 64))
            fb.emit(Insn.abc(CH_OP_NEW_OBJECT, a: dst, b: cap))
        }
        if emittedStart == entries.count {
            fb.nextReg = savedReg
            return
        }
        let tail = entries[emittedStart...]
        let hasMethod = tail.contains {
            if case .functionExpr(_, _, _, _, _, _, _, true, _, _, _, _, _) = $0.1 { return true }
            return false
        }
        var homeObjExpr: Expr? = nil
        let savedLocals = fb.locals.count
        if hasMethod {
            let homeName = "__ch_home_\(nextClassId)"
            nextClassId += 1
            let homeReg = try fb.allocReg()
            fb.emit(Insn.abc(CH_OP_MOVE, a: homeReg, b: dst))
            fb.addLocal(.init(name: homeName, reg: homeReg, isBoxed: false, isConst: true, declKind: .constKind, depth: fb.scopeDepth))
            homeObjExpr = .identifier(homeName)
        }
        defer {
            if fb.locals.count > savedLocals {
                fb.popLocals(to: savedLocals)
            }
        }
        let valReg = try fb.allocReg()
        for (k, v) in tail {
            try emitObjMethodOrExpr(v, into: valReg, homeObjExpr: homeObjExpr, fb: fb)
            let atom = internAtom(k)
            let ic = fb.allocIC()
            fb.emit(Insn.abc(CH_OP_SET_PROP, a: dst, b: valReg, c: 1))
            fb.emit(Insn.propExt(atomId: atom, icIdx: ic))
        }
        fb.nextReg = savedReg
    }

    @inline(never)
    private func emitObjectRichExpr(items: [ObjectPropItem], into dst: UInt8, fb: FuncBuilder, savedReg: UInt8) throws {
        let spreadCount = items.reduce(0) { acc, item in
            if case .spread = item { return acc + 1 }
            return acc
        }
        let hasSpreadItem = spreadCount > 0
        let spreadEstCap = hasSpreadItem ? min(max((items.count - spreadCount) + spreadCount * 8, 8), 32) : items.count
        var prefixPairs: [(String, Expr)] = []
        if items.count >= 2 {
            var seenKeys = Set<UTF8Key>()
            for item in items {
                if prefixPairs.count >= Self.maxLiteralProperties { break }
                guard case .staticProp(let k, let v) = item,
                      Self.isSafeLiteralPropKey(k),
                      Self.isConstantLiteralExpr(v) else { break }
                let rk = UTF8Key(k)
                if !seenKeys.insert(rk).inserted { break }
                prefixPairs.append((k, v))
            }
        }
        var emittedStart = 0
        if prefixPairs.count >= 2 {
            let tplCap: UInt16 = (!hasSpreadItem && items.count == 2)
                ? 2
                : UInt16(min(max(max(spreadEstCap, prefixPairs.count), 4), 255))
            if let tplIdx = internLiteralObjectTemplate(pairs: prefixPairs, inlineCap: tplCap) {
                fb.emit(Insn.abx(CH_OP_NEW_OBJ_BUF, a: dst, bx: tplIdx))
                emittedStart = prefixPairs.count
            }
        }
        if emittedStart == 0 {
            let cap: UInt8 = (!hasSpreadItem && (items.count == 1 || items.count == 2)) ? 2 : UInt8(min(max(spreadEstCap, 4), 64))
            fb.emit(Insn.abc(CH_OP_NEW_OBJECT, a: dst, b: cap))
        }
        if emittedStart == items.count {
            fb.nextReg = savedReg
            return
        }
        let tail = items[emittedStart...]
        let hasMethod = tail.contains { item in
            switch item {
            case .staticProp(_, let v), .computedProp(_, let v):
                if case .functionExpr(_, _, _, _, _, _, _, true, _, _, _, _, _) = v { return true }
                return false
            case .getter, .setter:
                return true
            case .spread, .setProto:
                return false
            }
        }
        var homeObjExpr: Expr? = nil
        let savedLocals = fb.locals.count
        if hasMethod {
            let homeName = "__ch_home_\(nextClassId)"
            nextClassId += 1
            let homeReg = try fb.allocReg()
            fb.emit(Insn.abc(CH_OP_MOVE, a: homeReg, b: dst))
            fb.addLocal(.init(name: homeName, reg: homeReg, isBoxed: false, isConst: true, declKind: .constKind, depth: fb.scopeDepth))
            homeObjExpr = .identifier(homeName)
        }
        defer {
            if fb.locals.count > savedLocals {
                fb.popLocals(to: savedLocals)
            }
        }
        let valReg = try fb.allocReg()
        for item in tail {
            switch item {
            case .staticProp(let k, let v):
                try emitObjMethodOrExpr(v, into: valReg, homeObjExpr: homeObjExpr, fb: fb)
                let atom = internAtom(k)
                let ic = fb.allocIC()
                fb.emit(Insn.abc(CH_OP_SET_PROP, a: dst, b: valReg, c: 1))
                fb.emit(Insn.propExt(atomId: atom, icIdx: ic))
            case .setProto(let protoExpr):
                let base = try fb.allocContiguous(3)
                try emitExpr(.identifier("__ch_set_proto_init"), into: base, fb: fb)
                fb.emit(Insn.abc(CH_OP_MOVE, a: base &+ 1, b: dst))
                try emitExpr(protoExpr, into: base &+ 2, fb: fb)
                fb.emit(Insn.abc(CH_OP_CALL, a: valReg, b: base, c: 2))
                fb.nextReg = valReg &+ 1
            case .computedProp(let ke, let v):
                let isAnonFn: Bool = {
                    switch v {
                    case .functionExpr(_, _, _, _, _, _, _, _, let hasExplicitName, _, _, _, _):
                        return !hasExplicitName
                    case .classExpr(let clsName, _, _, _, _, _, _):
                        return clsName == nil || clsName!.isEmpty
                    default:
                        return false
                    }
                }()
                let base = try fb.allocContiguous(5)
                try emitExpr(.identifier("__ch_def_computed_prop"), into: base, fb: fb)
                fb.emit(Insn.abc(CH_OP_MOVE, a: base &+ 1, b: dst))
                try emitExpr(ke, into: base &+ 2, fb: fb)
                try emitToPropKey(from: base &+ 2, expr: ke, into: base &+ 2, fb: fb)
                try emitObjMethodOrExpr(v, into: base &+ 3, homeObjExpr: homeObjExpr, fb: fb)
                fb.emit(Insn.abc(CH_OP_LOAD_IMM, a: base &+ 4, b: isAnonFn ? 3 : 2))
                fb.emit(Insn.abc(CH_OP_CALL, a: valReg, b: base, c: 4))
                fb.nextReg = valReg &+ 1
            case .spread(let srcExpr):
                let base = try fb.allocContiguous(3)
                try emitExpr(.identifier("__ch_obj_spread"), into: base, fb: fb)
                fb.emit(Insn.abc(CH_OP_MOVE, a: base &+ 1, b: dst))
                try emitExpr(srcExpr, into: base &+ 2, fb: fb)
                fb.emit(Insn.abc(CH_OP_CALL, a: valReg, b: base, c: 2))
                fb.nextReg = valReg &+ 1
            case .getter(let ke, let fnExpr):
                let base = try fb.allocContiguous(5)
                try emitExpr(.identifier("__ch_def_accessor"), into: base, fb: fb)
                fb.emit(Insn.abc(CH_OP_MOVE, a: base &+ 1, b: dst))
                try emitExpr(ke, into: base &+ 2, fb: fb)
                try emitToPropKey(from: base &+ 2, expr: ke, into: base &+ 2, fb: fb)
                try emitObjMethodOrExpr(fnExpr, into: base &+ 3, homeObjExpr: homeObjExpr, fb: fb)
                fb.emit(Insn.abc(CH_OP_LOAD_IMM, a: base &+ 4, b: 0))
                fb.emit(Insn.abc(CH_OP_CALL, a: valReg, b: base, c: 4))
                fb.nextReg = valReg &+ 1
            case .setter(let ke, let fnExpr):
                let base = try fb.allocContiguous(5)
                try emitExpr(.identifier("__ch_def_accessor"), into: base, fb: fb)
                fb.emit(Insn.abc(CH_OP_MOVE, a: base &+ 1, b: dst))
                try emitExpr(ke, into: base &+ 2, fb: fb)
                try emitToPropKey(from: base &+ 2, expr: ke, into: base &+ 2, fb: fb)
                fb.emit(Insn.abc(CH_OP_LOAD_IMM, a: base &+ 3, b: 0))
                try emitObjMethodOrExpr(fnExpr, into: base &+ 4, homeObjExpr: homeObjExpr, fb: fb)
                fb.emit(Insn.abc(CH_OP_CALL, a: valReg, b: base, c: 4))
                fb.nextReg = valReg &+ 1
            }
        }
        fb.nextReg = savedReg
    }

    @inline(never)
    private func emitUnaryExpr(op: UnaryOp, inner: Expr, into dst: UInt8, fb: FuncBuilder, savedReg: UInt8) throws {
        if op == .deleteOp {
            switch inner {
            case .member(let obj, let prop):
                try emitExpr(.call(.identifier("__ch_delete"), [obj, .string(prop), .bool(fb.isStrict)]), into: dst, fb: fb)
            case .index(let obj, let idx):
                try emitExpr(.call(.identifier("__ch_delete"), [obj, idx, .bool(fb.isStrict)]), into: dst, fb: fb)
            case .optionalChain(let base, let ops) where Self.endsWithProperty(ops):
                let curReg = try fb.allocReg()
                let recvReg = try fb.allocReg()
                try emitOptionalChainWithReceiver(base: base, ops: ops, curReg: curReg, recvReg: recvReg, fb: fb, deletesLast: true)
                fb.emit(Insn.abc(CH_OP_MOVE, a: dst, b: curReg))
                fb.nextReg = savedReg
            case .superMember:
                let thisReg = try fb.allocReg()
                try emitExpr(.this, into: thisReg, fb: fb)
                let errReg = try fb.allocReg()
                try emitExpr(.newExpr(.identifier("ReferenceError"), [.string("Unsupported reference to 'super'")]), into: errReg, fb: fb)
                fb.emit(Insn.abc(CH_OP_THROW, a: errReg))
                fb.nextReg = savedReg
            case .superIndex(let idx):
                // ES 13.5.1.2 + 13.3.7.1: GetThisBinding() before `idx`, and NO ToPropertyKey before throwing ReferenceError
                let thisReg = try fb.allocReg()
                try emitExpr(.this, into: thisReg, fb: fb)
                let kReg = try fb.allocReg()
                try emitExpr(idx, into: kReg, fb: fb)
                let errReg = try fb.allocReg()
                try emitExpr(.newExpr(.identifier("ReferenceError"), [.string("Unsupported reference to 'super'")]), into: errReg, fb: fb)
                fb.emit(Insn.abc(CH_OP_THROW, a: errReg))
                fb.nextReg = savedReg
            case .identifier(let name):
                if fb.isStrict {
                    throw CompileError.codegenError("SyntaxError: Delete of an unqualified identifier in strict mode.")
                }
                func emitDeletePlain() throws {
                    if let minEvar = fb.evarMinDepth(for: name) {
                        let evReg = try fb.allocReg()
                        try emitEvarFind(name: name, minDepth: minEvar, into: evReg, fb: fb)
                        let jFallback = fb.emit(Insn.asbx(CH_OP_JMP_FALSE, a: evReg, sbx: 0))
                        let base = try fb.allocContiguous(4)
                        try emitExpr(.identifier("__ch_delete"), into: base, fb: fb)
                        fb.emit(Insn.abc(CH_OP_MOVE, a: base &+ 1, b: evReg))
                        try emitExpr(.string(name), into: base &+ 2, fb: fb)
                        fb.emit(Insn.abc(CH_OP_LOAD_IMM, a: base &+ 3, b: 2))
                        fb.emit(Insn.abc(CH_OP_CALL, a: dst, b: base, c: 3))
                        let jDone = fb.emit(Insn.asbx(CH_OP_JMP, a: 0, sbx: 0))
                        fb.patchJump(at: jFallback, target: fb.code.count)
                        if fb.lookupLocal(name) != nil || fb.resolveUpvalue(name) != nil {
                            fb.emit(Insn.abc(CH_OP_LOAD_IMM, a: dst, b: 2)) // false
                        } else if fb.hasEnclosingDirectEval && !name.hasPrefix("__ch_") && !name.hasPrefix("$ch_") {
                            try emitExpr(.call(.identifier("__ch_eval_delete"), [.identifier("__ch_eval_env"), .string(name)]), into: dst, fb: fb)
                        } else {
                            try emitExpr(.call(.identifier("__ch_delete_global"), [.string(name)]), into: dst, fb: fb)
                        }
                        fb.patchJump(at: jDone, target: fb.code.count)
                    } else if fb.lookupLocal(name) != nil || fb.resolveUpvalue(name) != nil {
                        fb.emit(Insn.abc(CH_OP_LOAD_IMM, a: dst, b: 2)) // false
                    } else if fb.hasEnclosingDirectEval && !name.hasPrefix("__ch_") && !name.hasPrefix("$ch_") {
                        try emitExpr(.call(.identifier("__ch_eval_delete"), [.identifier("__ch_eval_env"), .string(name)]), into: dst, fb: fb)
                    } else {
                        try emitExpr(.call(.identifier("__ch_delete_global"), [.string(name)]), into: dst, fb: fb)
                    }
                }
                if let minDepth = fb.withMinDepth(for: name) {
                    let objReg = try fb.allocReg()
                    try emitWithFind(name: name, minDepth: minDepth, into: objReg, fb: fb)
                    let jFallback = fb.emit(Insn.asbx(CH_OP_JMP_FALSE, a: objReg, sbx: 0))
                    let base = try fb.allocContiguous(4)
                    try emitExpr(.identifier("__ch_delete"), into: base, fb: fb)
                    fb.emit(Insn.abc(CH_OP_MOVE, a: base &+ 1, b: objReg))
                    try emitExpr(.string(name), into: base &+ 2, fb: fb)
                    fb.emit(Insn.abc(CH_OP_LOAD_IMM, a: base &+ 3, b: 2)) // false
                    fb.emit(Insn.abc(CH_OP_CALL, a: dst, b: base, c: 3))
                    let jDone = fb.emit(Insn.asbx(CH_OP_JMP, a: 0, sbx: 0))
                    fb.patchJump(at: jFallback, target: fb.code.count)
                    try emitDeletePlain()
                    fb.patchJump(at: jDone, target: fb.code.count)
                    fb.nextReg = savedReg
                } else {
                    try emitDeletePlain()
                    fb.nextReg = savedReg
                }
            default:
                let tmp = try fb.allocReg()
                try emitExpr(inner, into: tmp, fb: fb)
                fb.emit(Insn.abc(CH_OP_LOAD_IMM, a: dst, b: 3)) // true
                fb.nextReg = savedReg
            }
            return
        }
        if op == .typeOf, case .identifier(let name) = inner {
            func emitTypeofPlain() throws {
                if let minEvar = fb.evarMinDepth(for: name) {
                    let evReg = try fb.allocReg()
                    try emitEvarFind(name: name, minDepth: minEvar, into: evReg, fb: fb)
                    let jFallback = fb.emit(Insn.asbx(CH_OP_JMP_FALSE, a: evReg, sbx: 0))
                    let valReg = try fb.allocReg()
                    let atom = internAtom(name)
                    let ic = fb.allocIC()
                    fb.emit(Insn.abc(CH_OP_GET_PROP, a: valReg, b: evReg))
                    fb.emit(Insn.propExt(atomId: atom, icIdx: ic))
                    fb.emit(Insn.abc(CH_OP_TYPEOF, a: dst, b: valReg))
                    let jDone = fb.emit(Insn.asbx(CH_OP_JMP, a: 0, sbx: 0))
                    fb.patchJump(at: jFallback, target: fb.code.count)
                    if fb.lookupLocal(name) != nil || fb.resolveUpvalue(name) != nil {
                        try emitStaticOrGlobalIdentifierLoad(name, into: valReg, fb: fb, savedReg: fb.nextReg)
                        fb.emit(Insn.abc(CH_OP_TYPEOF, a: dst, b: valReg))
                    } else if fb.hasEnclosingDirectEval && !name.hasPrefix("__ch_") && !name.hasPrefix("$ch_") {
                        try emitExpr(.call(.identifier("__ch_eval_typeof"), [.identifier("__ch_eval_env"), .string(name)]), into: dst, fb: fb)
                    } else if fb.isTopLevel && fb.topLevelTdzNames.contains(name) {
                        try emitExpr(.call(.identifier("__ch_tdz_err"), [.string(name)]), into: dst, fb: fb)
                    } else if scriptLexNames.contains(name) {
                        try emitStaticOrGlobalIdentifierLoad(name, into: valReg, fb: fb, savedReg: fb.nextReg)
                        fb.emit(Insn.abc(CH_OP_TYPEOF, a: dst, b: valReg))
                    } else {
                        try emitExpr(.call(.identifier("__ch_typeof_global"), [.string(name)]), into: dst, fb: fb)
                    }
                    fb.patchJump(at: jDone, target: fb.code.count)
                } else if let local = fb.lookupLocal(name), fb.isDirectReg(local), !local.isUninitialized {
                    fb.emit(Insn.abc(CH_OP_TYPEOF, a: dst, b: local.reg))
                } else if fb.lookupLocal(name) != nil || fb.resolveUpvalue(name) != nil {
                    let valReg = try fb.allocReg()
                    try emitStaticOrGlobalIdentifierLoad(name, into: valReg, fb: fb, savedReg: fb.nextReg)
                    fb.emit(Insn.abc(CH_OP_TYPEOF, a: dst, b: valReg))
                } else if fb.hasEnclosingDirectEval && !name.hasPrefix("__ch_") && !name.hasPrefix("$ch_") {
                    try emitExpr(.call(.identifier("__ch_eval_typeof"), [.identifier("__ch_eval_env"), .string(name)]), into: dst, fb: fb)
                } else if fb.isTopLevel && fb.topLevelTdzNames.contains(name) {
                    try emitExpr(.call(.identifier("__ch_tdz_err"), [.string(name)]), into: dst, fb: fb)
                } else if scriptLexNames.contains(name) {
                    let valReg = try fb.allocReg()
                    try emitStaticOrGlobalIdentifierLoad(name, into: valReg, fb: fb, savedReg: fb.nextReg)
                    fb.emit(Insn.abc(CH_OP_TYPEOF, a: dst, b: valReg))
                } else {
                    try emitExpr(.call(.identifier("__ch_typeof_global"), [.string(name)]), into: dst, fb: fb)
                }
            }
            if let minDepth = fb.withMinDepth(for: name) {
                let objReg = try fb.allocReg()
                try emitWithFind(name: name, minDepth: minDepth, into: objReg, fb: fb)
                let jFallback = fb.emit(Insn.asbx(CH_OP_JMP_FALSE, a: objReg, sbx: 0))
                let valReg = try fb.allocReg()
                try emitWithGet(objReg: objReg, name: name, into: valReg, fb: fb)
                fb.emit(Insn.abc(CH_OP_TYPEOF, a: dst, b: valReg))
                let jDone = fb.emit(Insn.asbx(CH_OP_JMP, a: 0, sbx: 0))
                fb.patchJump(at: jFallback, target: fb.code.count)
                try emitTypeofPlain()
                fb.patchJump(at: jDone, target: fb.code.count)
                fb.nextReg = savedReg
                return
            }
            if fb.evarMinDepth(for: name) != nil || (fb.lookupLocal(name) == nil && fb.resolveUpvalue(name) == nil) {
                try emitTypeofPlain()
                fb.nextReg = savedReg
                return
            }
        }
        // The operand of a read-only unary operator can stay in its local's register.
        let readsOnly = op == .neg || op == .pos || op == .not || op == .bitNot || op == .typeOf
        let r = try emitExprRead(inner, fb: fb, allowDirectLocal: readsOnly)
        switch op {
        case .neg:
            fb.emit(Insn.abc(CH_OP_NEG, a: dst, b: r))
        case .pos:
            let oneReg = try fb.allocReg()
            fb.emit(Insn.asbx(CH_OP_LOAD_INT, a: oneReg, sbx: 1))
            fb.emit(Insn.abc(CH_OP_MUL, a: dst, b: r, c: oneReg))
        case .not:
            fb.emit(Insn.abc(CH_OP_NOT, a: dst, b: r))
        case .bitNot:
            fb.emit(Insn.abc(CH_OP_BIT_NOT, a: dst, b: r))
        case .typeOf:
            fb.emit(Insn.abc(CH_OP_TYPEOF, a: dst, b: r))
        case .voidOp:
            fb.emit(Insn.abc(CH_OP_LOAD_IMM, a: dst, b: 0))
        case .deleteOp:
            break
        }
        fb.nextReg = savedReg
    }

    /// False for a chain that ends with a call: `delete a?.b()` only runs the call.
    private static func endsWithProperty(_ ops: [OptionalOp]) -> Bool {
        switch ops.last {
        case .member, .index: return true
        case .privateMember, .call, nil: return false
        }
    }

    /// With `deletesLast`, the last step of the chain deletes the property and does not read it
    /// (`delete a?.b`). The result is then the result of `delete`: `true` if the chain ends early.
    private func emitOptionalChainWithReceiver(
        base: Expr,
        ops: [OptionalOp],
        curReg: UInt8,
        recvReg: UInt8,
        fb: FuncBuilder,
        isTailCall: Bool = false,
        deletesLast: Bool = false
    ) throws {
        let chainScratch = fb.nextReg
        let nullReg = try fb.allocReg()
        let cmpReg = try fb.allocReg()
        let stepScratch = fb.nextReg
        fb.emit(Insn.abc(CH_OP_LOAD_IMM, a: nullReg, b: 1)) // null
        switch base {
        case .member(let o, let prop):
            try emitExpr(o, into: recvReg, fb: fb)
            fb.nextReg = stepScratch
            if prop == "length" {
                fb.emit(Insn.abc(CH_OP_GET_LENGTH, a: curReg, b: recvReg))
            } else {
                let atom = internAtom(prop)
                let ic = fb.allocIC()
                fb.emit(Insn.abc(CH_OP_GET_PROP, a: curReg, b: recvReg))
                fb.emit(Insn.propExt(atomId: atom, icIdx: ic))
            }
        case .privateMember(let o, let pName):
            try emitExpr(o, into: recvReg, fb: fb)
            fb.nextReg = stepScratch
            try emitPrivateRead(pName, object: recvReg, into: curReg, fb: fb)
        case .index(let o, let keyExpr):
            try emitExpr(o, into: recvReg, fb: fb)
            fb.nextReg = stepScratch
            let keyReg = try fb.allocReg()
            try emitExpr(keyExpr, into: keyReg, fb: fb)
            fb.emit(Insn.abc(CH_OP_GET_ELEM, a: curReg, b: recvReg, c: keyReg))
            fb.nextReg = stepScratch
        case .superMember(let prop):
            guard let homeObj = fb.homeObjectExpr else {
                throw CompileError.codegenError("'super' property access used outside class/method")
            }
            try emitExpr(.this, into: recvReg, fb: fb)
            fb.nextReg = stepScratch
            let callBase = try fb.allocContiguous(4)
            let callEnd = callBase &+ 4
            fb.nextReg = callEnd
            try emitExpr(.identifier("__ch_super_get"), into: callBase, fb: fb)
            fb.nextReg = callEnd
            try emitExpr(homeObj, into: callBase &+ 1, fb: fb)
            fb.nextReg = callEnd
            fb.emit(Insn.abc(CH_OP_MOVE, a: callBase &+ 2, b: recvReg))
            try emitExpr(.string(prop), into: callBase &+ 3, fb: fb)
            fb.emit(Insn.abc(CH_OP_CALL, a: curReg, b: callBase, c: 3))
            fb.nextReg = stepScratch
        case .superIndex(let keyExpr):
            guard let homeObj = fb.homeObjectExpr else {
                throw CompileError.codegenError("'super' property access used outside class/method")
            }
            try emitExpr(.this, into: recvReg, fb: fb)
            fb.nextReg = stepScratch
            let callBase = try fb.allocContiguous(4)
            let callEnd = callBase &+ 4
            fb.nextReg = callEnd
            try emitExpr(.identifier("__ch_super_get"), into: callBase, fb: fb)
            fb.nextReg = callEnd
            try emitExpr(homeObj, into: callBase &+ 1, fb: fb)
            fb.nextReg = callEnd
            fb.emit(Insn.abc(CH_OP_MOVE, a: callBase &+ 2, b: recvReg))
            try emitExpr(keyExpr, into: callBase &+ 3, fb: fb)
            fb.emit(Insn.abc(CH_OP_CALL, a: curReg, b: callBase, c: 3))
            fb.nextReg = stepScratch
        case .optionalChain(let innerBase, let innerOps):
            try emitOptionalChainWithReceiver(base: innerBase, ops: innerOps, curReg: curReg, recvReg: recvReg, fb: fb)
            fb.nextReg = stepScratch
        default:
            fb.emit(Insn.abc(CH_OP_LOAD_IMM, a: recvReg, b: 0)) // undefined
            try emitExpr(base, into: curReg, fb: fb)
            fb.nextReg = stepScratch
        }

        var shortJumps: [Int] = []
        for (opIdx, op) in ops.enumerated() {
            let isLastTail = isTailCall && (opIdx == ops.count - 1)
            let isOpt: Bool
            switch op {
            case .member(_, let o), .privateMember(_, let o), .index(_, let o), .call(_, let o): isOpt = o
            }
            if isOpt {
                fb.emit(Insn.abc(CH_OP_EQ, a: cmpReg, b: curReg, c: nullReg))
                shortJumps.append(fb.emit(Insn.asbx(CH_OP_JMP_TRUE, a: cmpReg, sbx: 0)))
            }
            if deletesLast, opIdx == ops.count - 1 {
                let callBase = try fb.allocContiguous(4)
                let callEnd = callBase &+ 4
                fb.nextReg = callEnd
                try emitExpr(.identifier("__ch_delete"), into: callBase, fb: fb)
                fb.nextReg = callEnd
                fb.emit(Insn.abc(CH_OP_MOVE, a: callBase &+ 1, b: curReg))
                switch op {
                case .member(let prop, _): try emitExpr(.string(prop), into: callBase &+ 2, fb: fb)
                case .index(let keyExpr, _): try emitExpr(keyExpr, into: callBase &+ 2, fb: fb)
                case .privateMember, .call: throw CompileError.codegenError("'delete' needs a property")
                }
                fb.nextReg = callEnd
                fb.emit(Insn.abc(CH_OP_LOAD_IMM, a: callBase &+ 3, b: fb.isStrict ? 3 : 2))
                fb.emit(Insn.abc(CH_OP_CALL, a: curReg, b: callBase, c: 3))
                fb.nextReg = stepScratch
                continue
            }
            switch op {
            case .member(let prop, _):
                fb.emit(Insn.abc(CH_OP_MOVE, a: recvReg, b: curReg))
                if prop == "length" {
                    fb.emit(Insn.abc(CH_OP_GET_LENGTH, a: curReg, b: recvReg))
                } else {
                    let atom = internAtom(prop)
                    let ic = fb.allocIC()
                    fb.emit(Insn.abc(CH_OP_GET_PROP, a: curReg, b: recvReg))
                    fb.emit(Insn.propExt(atomId: atom, icIdx: ic))
                }
            case .privateMember(let pName, _):
                fb.emit(Insn.abc(CH_OP_MOVE, a: recvReg, b: curReg))
                try emitPrivateRead(pName, object: recvReg, into: curReg, fb: fb)
            case .index(let keyExpr, _):
                fb.emit(Insn.abc(CH_OP_MOVE, a: recvReg, b: curReg))
                let keyReg = try fb.allocReg()
                try emitExpr(keyExpr, into: keyReg, fb: fb)
                fb.emit(Insn.abc(CH_OP_GET_ELEM, a: curReg, b: recvReg, c: keyReg))
                fb.nextReg = stepScratch
            case .call(let args, _):
                let hasSpread = args.contains { if case .spread = $0 { return true }; return false }
                if !hasSpread && args.count <= 200 {
                    let callBase = try fb.allocContiguous(2 + args.count)
                    let callEnd = callBase &+ UInt8(2 + args.count)
                    fb.nextReg = callEnd
                    fb.emit(Insn.abc(CH_OP_MOVE, a: callBase, b: curReg))
                    fb.emit(Insn.abc(CH_OP_MOVE, a: callBase &+ 1, b: recvReg))
                    for (i, arg) in args.enumerated() {
                        try emitExpr(arg, into: callBase &+ UInt8(2 + i), fb: fb)
                        fb.nextReg = callEnd
                    }
                    if isLastTail {
                        fb.emit(Insn.abc(CH_OP_TAIL_CALL, a: callBase, b: callBase, c: UInt8(args.count)))
                        fb.emit(Insn.abc(CH_OP_RET, a: callBase))
                    } else {
                        fb.emit(Insn.abc(CH_OP_CALL_THIS, a: curReg, b: callBase, c: UInt8(args.count)))
                    }
                } else {
                    let callBase = try emitListCallBase(fb: fb)
                    fb.emit(Insn.abc(CH_OP_MOVE, a: callBase &+ 1, b: curReg))
                    fb.emit(Insn.abc(CH_OP_MOVE, a: callBase &+ 2, b: recvReg))
                    try emitListCall(base: callBase, args: args, into: curReg, fb: fb, savedReg: fb.nextReg)
                    if isLastTail {
                        fb.emit(Insn.abc(CH_OP_RET, a: curReg))
                    }
                }
                if !isLastTail {
                    fb.emit(Insn.abc(CH_OP_LOAD_IMM, a: recvReg, b: 0))
                }
                fb.nextReg = stepScratch
            }
        }
        if isTailCall {
            if !shortJumps.isEmpty {
                let undefTarget = fb.code.count
                for j in shortJumps { fb.patchJump(at: j, target: undefTarget) }
                fb.emit(Insn.abc(CH_OP_LOAD_IMM, a: curReg, b: 0))
                fb.emit(Insn.abc(CH_OP_RET, a: curReg))
            }
        } else {
            let jmpDone = fb.emit(Insn.asbx(CH_OP_JMP, a: 0, sbx: 0))
            let undefTarget = fb.code.count
            for j in shortJumps { fb.patchJump(at: j, target: undefTarget) }
            fb.emit(Insn.abc(CH_OP_LOAD_IMM, a: curReg, b: deletesLast ? 3 : 0))
            fb.emit(Insn.abc(CH_OP_LOAD_IMM, a: recvReg, b: 0))
            fb.patchJump(at: jmpDone, target: fb.code.count)
        }
        fb.nextReg = chainScratch
    }

    @inline(never)
    private func emitOptionalChainExpr(base: Expr, ops: [OptionalOp], into dst: UInt8, fb: FuncBuilder, savedReg: UInt8) throws {
        let curReg = try fb.allocReg()
        let recvReg = try fb.allocReg()
        try emitOptionalChainWithReceiver(base: base, ops: ops, curReg: curReg, recvReg: recvReg, fb: fb)
        if dst != curReg {
            fb.emit(Insn.abc(CH_OP_MOVE, a: dst, b: curReg))
        }
        fb.nextReg = savedReg
    }

    /// ES6 14.6.1 Static Semantics: HasCallInTailPosition (fast pre-check).
    private static func hasTailCallCandidate(_ expr: Expr) -> Bool {
        switch expr {
        case .call(let callee, _):
            if case .identifier(let n) = callee, n.hasPrefix("__ch_") { return false }
            return true
        case .optionalChain(_, let ops):
            if case .call = ops.last { return true }
            return false
        case .sequence(let list):
            return list.last.map { hasTailCallCandidate($0) } ?? false
        case .ternary(_, let t, let f):
            return hasTailCallCandidate(t) || hasTailCallCandidate(f)
        case .binary(let op, _, let rhs) where op == .logicalAnd || op == .logicalOr || op == .nullish:
            return hasTailCallCandidate(rhs)
        default:
            return false
        }
    }

    /// Emits a strict-mode `return expr` with ES6 Proper Tail Call optimization (`CH_OP_TAIL_CALL` + `CH_OP_RET`).
    private func emitTailReturn(_ expr: Expr, fb: FuncBuilder, savedReg: UInt8) throws {
        switch expr {
        case .sequence(let exprs) where !exprs.isEmpty:
            for i in 0..<(exprs.count - 1) {
                try emitStmt(.expr(exprs[i]), fb: fb)
            }
            fb.nextReg = savedReg
            try emitTailReturn(exprs[exprs.count - 1], fb: fb, savedReg: savedReg)

        case .ternary(let cond, let thenExpr, let elseExpr):
            let cr = try emitExprRead(cond, fb: fb, allowDirectLocal: true)
            let jElse = fb.emit(Insn.asbx(CH_OP_JMP_FALSE, a: cr, sbx: 0))
            fb.nextReg = savedReg
            try emitTailReturn(thenExpr, fb: fb, savedReg: savedReg)
            fb.patchJump(at: jElse, target: fb.code.count)
            fb.nextReg = savedReg
            try emitTailReturn(elseExpr, fb: fb, savedReg: savedReg)

        case .binary(.logicalAnd, let lhs, let rhs):
            let lr = try fb.allocReg()
            try emitExpr(lhs, into: lr, fb: fb)
            let jRetLhs = fb.emit(Insn.asbx(CH_OP_JMP_FALSE, a: lr, sbx: 0))
            fb.nextReg = savedReg
            try emitTailReturn(rhs, fb: fb, savedReg: savedReg)
            fb.patchJump(at: jRetLhs, target: fb.code.count)
            fb.emit(Insn.abc(CH_OP_RET, a: lr))

        case .binary(.logicalOr, let lhs, let rhs):
            let lr = try fb.allocReg()
            try emitExpr(lhs, into: lr, fb: fb)
            let jRetLhs = fb.emit(Insn.asbx(CH_OP_JMP_TRUE, a: lr, sbx: 0))
            fb.nextReg = savedReg
            try emitTailReturn(rhs, fb: fb, savedReg: savedReg)
            fb.patchJump(at: jRetLhs, target: fb.code.count)
            fb.emit(Insn.abc(CH_OP_RET, a: lr))

        case .binary(.nullish, let lhs, let rhs):
            let lr = try fb.allocReg()
            try emitExpr(lhs, into: lr, fb: fb)
            let tmp = try fb.allocReg()
            let cmp = try fb.allocReg()
            fb.emit(Insn.abc(CH_OP_LOAD_IMM, a: tmp, b: 0)) // undefined
            fb.emit(Insn.abc(CH_OP_STRICT_EQ, a: cmp, b: lr, c: tmp))
            let jNullish1 = fb.emit(Insn.asbx(CH_OP_JMP_TRUE, a: cmp, sbx: 0))
            fb.emit(Insn.abc(CH_OP_LOAD_IMM, a: tmp, b: 1)) // null
            fb.emit(Insn.abc(CH_OP_STRICT_EQ, a: cmp, b: lr, c: tmp))
            let jRetLhs = fb.emit(Insn.asbx(CH_OP_JMP_FALSE, a: cmp, sbx: 0))
            fb.patchJump(at: jNullish1, target: fb.code.count)
            fb.nextReg = savedReg
            try emitTailReturn(rhs, fb: fb, savedReg: savedReg)
            fb.patchJump(at: jRetLhs, target: fb.code.count)
            fb.emit(Insn.abc(CH_OP_RET, a: lr))

        case .call(let callee, let args):
            try emitTailCallExpr(callee: callee, args: args, fb: fb, savedReg: savedReg)

        case .optionalChain(let optBase, let optOps) where !optOps.isEmpty:
            if case .call = optOps.last! {
                let curReg = try fb.allocReg()
                let recvReg = try fb.allocReg()
                try emitOptionalChainWithReceiver(base: optBase, ops: optOps, curReg: curReg, recvReg: recvReg, fb: fb, isTailCall: true)
                return
            }
            let r = try emitExprRead(expr, fb: fb, allowDirectLocal: true)
            fb.emit(Insn.abc(CH_OP_RET, a: r))

        default:
            let r = try emitExprRead(expr, fb: fb, allowDirectLocal: true)
            fb.emit(Insn.abc(CH_OP_RET, a: r))
        }
    }

    /// The array with the arguments of a call with spread, or of a call with very many arguments. For
    /// `f(...list)`, the helper gives `list` itself when that is a plain array, because the call reads the
    /// elements before it runs other code.
    private static func argumentList(_ args: [Expr]) -> Expr {
        guard args.count == 1, case .spread(let source) = args[0] else { return .array(args) }
        return .call(.identifier("__ch_spread_new"), [source, .number(-1)])
    }

    /// Starts a call with an argument list, `__ch_call_with_this(function, this, list)`. The caller puts the
    /// function and `this` into the registers `base + 1` and `base + 2`. A read of the property `apply` is
    /// not correct here: a program can change it.
    private func emitListCallBase(fb: FuncBuilder) throws -> UInt8 {
        let base = try fb.allocContiguous(4)
        try emitExpr(.identifier("__ch_call_with_this"), into: base, fb: fb)
        return base
    }

    private func emitListCall(base: UInt8, args: [Expr], into dst: UInt8, fb: FuncBuilder, savedReg: UInt8) throws {
        fb.nextReg = base &+ 4
        try emitExpr(Self.argumentList(args), into: base &+ 3, fb: fb)
        fb.emit(Insn.abc(CH_OP_CALL, a: dst, b: base, c: 3))
        fb.nextReg = savedReg
    }

    private func emitTailCallExpr(callee: Expr, args: [Expr], fb: FuncBuilder, savedReg: UInt8) throws {
        let hasSpread = args.contains { if case .spread = $0 { return true }; return false }
        if hasSpread || args.count > 200 {
            let r = try fb.allocReg()
            try emitCallExpr(callee: callee, args: args, into: r, fb: fb, savedReg: fb.nextReg)
            fb.emit(Insn.abc(CH_OP_RET, a: r))
            return
        }
        if case .identifier(let n) = callee, n.hasPrefix("__ch_") {
            let r = try fb.allocReg()
            try emitCallExpr(callee: callee, args: args, into: r, fb: fb, savedReg: fb.nextReg)
            fb.emit(Insn.abc(CH_OP_RET, a: r))
            return
        }
        if case .identifier("eval") = callee {
            let r = try fb.allocReg()
            try emitDirectEvalCall(args: args, hasSpread: false, into: r, fb: fb, savedReg: savedReg, isTailCall: true)
            fb.emit(Insn.abc(CH_OP_RET, a: r))
            return
        }
        if case .privateMember(let receiver, let pName) = callee {
            let base = try fb.allocContiguous(2 + args.count)
            let end = base &+ UInt8(2 + args.count)
            fb.nextReg = end
            try emitExpr(receiver, into: base &+ 1, fb: fb)
            fb.nextReg = end
            try emitPrivateRead(pName, object: base &+ 1, into: base, fb: fb)
            for (i, arg) in args.enumerated() {
                try emitExpr(arg, into: base &+ UInt8(2 + i), fb: fb)
                fb.nextReg = end
            }
            fb.emit(Insn.abc(CH_OP_TAIL_CALL, a: base, b: base, c: UInt8(args.count)))
            fb.emit(Insn.abc(CH_OP_RET, a: base))
            return
        }
        if case .superMember(let prop) = callee {
            try emitSuperMethodCall(key: .string(prop), args: args, into: savedReg, fb: fb, isTailCall: true)
            return
        }
        if case .superIndex(let idx) = callee {
            try emitSuperMethodCall(key: idx, args: args, into: savedReg, fb: fb, isTailCall: true)
            return
        }
        if case .member(let receiver, let method) = callee {
            let base = try fb.allocContiguous(2 + args.count)
            let end = base &+ UInt8(2 + args.count)
            fb.nextReg = end
            try emitExpr(receiver, into: base &+ 1, fb: fb)
            let atom = internAtom(method)
            let ic = fb.allocIC()
            fb.emit(Insn.abc(CH_OP_GET_PROP, a: base, b: base &+ 1))
            fb.emit(Insn.propExt(atomId: atom, icIdx: ic))
            fb.nextReg = end
            for (i, arg) in args.enumerated() {
                try emitExpr(arg, into: base &+ UInt8(2 + i), fb: fb)
                fb.nextReg = end
            }
            fb.emit(Insn.abc(CH_OP_TAIL_CALL, a: base, b: base, c: UInt8(args.count)))
            fb.emit(Insn.abc(CH_OP_RET, a: base))
            return
        }
        if case .index(let receiver, let idx) = callee {
            let base = try fb.allocContiguous(2 + args.count)
            let end = base &+ UInt8(2 + args.count)
            fb.nextReg = end
            try emitExpr(receiver, into: base &+ 1, fb: fb)
            let keyReg = try fb.allocReg()
            try emitExpr(idx, into: keyReg, fb: fb)
            fb.emit(Insn.abc(CH_OP_GET_ELEM, a: base, b: base &+ 1, c: keyReg))
            fb.nextReg = end
            for (i, arg) in args.enumerated() {
                try emitExpr(arg, into: base &+ UInt8(2 + i), fb: fb)
                fb.nextReg = end
            }
            fb.emit(Insn.abc(CH_OP_TAIL_CALL, a: base, b: base, c: UInt8(args.count)))
            fb.emit(Insn.abc(CH_OP_RET, a: base))
            return
        }
        if case .optionalChain(let optBase, let optOps) = callee {
            let base = try fb.allocContiguous(2 + args.count)
            let end = base &+ UInt8(2 + args.count)
            fb.nextReg = end
            try emitOptionalChainWithReceiver(base: optBase, ops: optOps, curReg: base, recvReg: base &+ 1, fb: fb)
            fb.nextReg = end
            for (i, arg) in args.enumerated() {
                try emitExpr(arg, into: base &+ UInt8(2 + i), fb: fb)
                fb.nextReg = end
            }
            fb.emit(Insn.abc(CH_OP_TAIL_CALL, a: base, b: base, c: UInt8(args.count)))
            fb.emit(Insn.abc(CH_OP_RET, a: base))
            return
        }
        if case .identifier(let name) = callee, let minDepth = fb.withMinDepth(for: name) {
            let base = try fb.allocContiguous(2 + args.count)
            let end = base &+ UInt8(2 + args.count)
            fb.nextReg = end
            try emitWithFind(name: name, minDepth: minDepth, into: base &+ 1, fb: fb)
            let jFallback = fb.emit(Insn.asbx(CH_OP_JMP_FALSE, a: base &+ 1, sbx: 0))
            try emitWithGet(objReg: base &+ 1, name: name, into: base, fb: fb)
            let jAfterFn = fb.emit(Insn.asbx(CH_OP_JMP, a: 0, sbx: 0))
            fb.patchJump(at: jFallback, target: fb.code.count)
            try emitPlainIdentifierLoad(name, into: base, fb: fb, savedReg: fb.nextReg)
            fb.emit(Insn.abc(CH_OP_LOAD_IMM, a: base &+ 1, b: 0))
            fb.patchJump(at: jAfterFn, target: fb.code.count)
            fb.nextReg = end
            for (i, arg) in args.enumerated() {
                try emitExpr(arg, into: base &+ UInt8(2 + i), fb: fb)
                fb.nextReg = end
            }
            fb.emit(Insn.abc(CH_OP_TAIL_CALL, a: base, b: base, c: UInt8(args.count)))
            fb.emit(Insn.abc(CH_OP_RET, a: base))
            return
        }
        // Standard direct / computed-callee tail call (`f(args)` or `getF()(args)`)
        let base = try fb.allocContiguous(2 + args.count)
        let end = base &+ UInt8(2 + args.count)
        fb.nextReg = end
        try emitExpr(callee, into: base, fb: fb)
        fb.emit(Insn.abc(CH_OP_LOAD_IMM, a: base &+ 1, b: 0)) // undefined
        fb.nextReg = end
        for (i, arg) in args.enumerated() {
            try emitExpr(arg, into: base &+ UInt8(2 + i), fb: fb)
            fb.nextReg = end
        }
        fb.emit(Insn.abc(CH_OP_TAIL_CALL, a: base, b: base, c: UInt8(args.count)))
        fb.emit(Insn.abc(CH_OP_RET, a: base))
    }

    /// `super.key(args)` or `super[key](args)` without spread: the method from __ch_super_get, called
    /// by CALL_THIS (or TAIL_CALL) with the current `this`, with no argument array and no Function.prototype.apply.
    private func emitSuperMethodCall(key: Expr, args: [Expr], into dst: UInt8, fb: FuncBuilder, isTailCall: Bool = false) throws {
        guard let homeObj = fb.homeObjectExpr else {
            throw CompileError.codegenError("'super' method call used outside class/method")
        }
        let base = try fb.allocContiguous(2 + args.count)
        let end = base &+ UInt8(2 + args.count)
        try emitExpr(.this, into: base &+ 1, fb: fb)
        fb.nextReg = end
        let keyReg = try fb.allocReg()
        try emitExpr(key, into: keyReg, fb: fb)
        let getBase = try fb.allocContiguous(4)
        try emitExpr(.identifier("__ch_super_get"), into: getBase, fb: fb)
        try emitExpr(homeObj, into: getBase &+ 1, fb: fb)
        fb.emit(Insn.abc(CH_OP_MOVE, a: getBase &+ 2, b: base &+ 1))
        fb.emit(Insn.abc(CH_OP_MOVE, a: getBase &+ 3, b: keyReg))
        fb.emit(Insn.abc(CH_OP_CALL, a: base, b: getBase, c: 3))
        fb.nextReg = end
        for (i, arg) in args.enumerated() {
            try emitExpr(arg, into: base &+ UInt8(2 + i), fb: fb)
            fb.nextReg = end
        }
        if isTailCall {
            fb.emit(Insn.abc(CH_OP_TAIL_CALL, a: base, b: base, c: UInt8(args.count)))
            fb.emit(Insn.abc(CH_OP_RET, a: base))
        } else {
            fb.emit(Insn.abc(CH_OP_CALL_THIS, a: dst, b: base, c: UInt8(args.count)))
        }
    }

    @inline(never)
    /// True when `expr` is guaranteed to evaluate to a non-Symbol JS primitive (number, string,
    /// boolean, null, undefined, or BigInt), so `ToString(expr)` cannot invoke user code or throw.
    private static func isGuaranteedPrimitiveExpr(_ expr: Expr, fb: FuncBuilder) -> Bool {
        switch expr {
        case .number, .bigInt, .string, .bool, .null, .undefined:
            return true
        case .identifier(let name):
            if let local = fb.lookupLocal(name), local.isKnownPrimitive, !local.isUninitialized {
                return true
            }
            return false
        case .unary:
            return true
        case .binary(let op, let lhs, let rhs):
            switch op {
            case .logicalAnd, .logicalOr, .nullish:
                return isGuaranteedPrimitiveExpr(lhs, fb: fb) && isGuaranteedPrimitiveExpr(rhs, fb: fb)
            default:
                return true
            }
        case .ternary(_, let t, let f):
            return isGuaranteedPrimitiveExpr(t, fb: fb) && isGuaranteedPrimitiveExpr(f, fb: fb)
        case .call(.identifier(let fnName), _):
            return fnName == "__ch_to_str" || fnName == "__ch_tpl_concat" || fnName == "__ch_tpl_prim"
        default:
            return false
        }
    }

    /// True when evaluating `expr` cannot throw or invoke user code (so an earlier template
    /// expression's `ToString` coercion does not need to run before `expr` is evaluated).
    private static func isPureTemplateRead(_ expr: Expr, fb: FuncBuilder) -> Bool {
        switch expr {
        case .number, .bigInt, .string, .bool, .null, .undefined:
            return true
        case .identifier(let name):
            if let local = fb.lookupLocal(name), !local.isUninitialized,
               !fb.needsWithLookup(name), !fb.needsEvarLookup(name) {
                return true
            }
            return false
        case .call(.identifier("__ch_tpl_prim"), let args) where args.count == 1:
            return isPureTemplateRead(args[0], fb: fb) && isGuaranteedPrimitiveExpr(args[0], fb: fb)
        default:
            return false
        }
    }

    private func emitCallExpr(callee: Expr, args: [Expr], into dst: UInt8, fb: FuncBuilder, savedReg: UInt8) throws {
        // Elide `__ch_tpl_prim(x)` whenever `x` is statically known to evaluate to a non-Symbol primitive.
        if case .identifier("__ch_tpl_prim") = callee, args.count == 1,
           fb.lookupLocal("__ch_tpl_prim") == nil,
           Self.isGuaranteedPrimitiveExpr(args[0], fb: fb) {
            try emitExpr(args[0], into: dst, fb: fb)
            fb.nextReg = savedReg
            return
        }
        // In `__ch_tpl_concat(...)`, also elide `__ch_tpl_prim(x)` when every following argument is
        // a pure read (so `__ch_tpl_concat`'s left-to-right coercion order is indistinguishable).
        if case .identifier("__ch_tpl_concat") = callee, !args.isEmpty,
           fb.lookupLocal("__ch_tpl_concat") == nil, fb.lookupLocal("__ch_tpl_prim") == nil {
            var rewritten = args
            var changed = false
            for i in 0..<args.count {
                if case .call(.identifier("__ch_tpl_prim"), let inner) = args[i], inner.count == 1 {
                    var tailPure = true
                    for j in (i + 1)..<args.count {
                        if !Self.isPureTemplateRead(args[j], fb: fb) {
                            tailPure = false
                            break
                        }
                    }
                    if tailPure {
                        rewritten[i] = inner[0]
                        changed = true
                    }
                }
            }
            if changed {
                try emitCallExpr(callee: callee, args: rewritten, into: dst, fb: fb, savedReg: savedReg)
                return
            }
        }
        let hasSpread = args.contains { if case .spread = $0 { return true }; return false }
        if case .privateMember(let receiver, let pName) = callee {
            let direct = !hasSpread && args.count <= 200
            let base = try fb.allocContiguous(direct ? 2 + args.count : 4)
            let end = fb.nextReg, fnReg = direct ? base : base &+ 1, recvReg = fnReg &+ 1
            if !direct { try emitExpr(.identifier("__ch_call_with_this"), into: base, fb: fb) }
            try emitExpr(receiver, into: recvReg, fb: fb)
            fb.nextReg = end
            try emitPrivateRead(pName, object: recvReg, into: fnReg, fb: fb)
            if direct {
                for (i, arg) in args.enumerated() {
                    try emitExpr(arg, into: base &+ UInt8(2 + i), fb: fb)
                    fb.nextReg = end
                }
                fb.emit(Insn.abc(CH_OP_CALL_THIS, a: dst, b: base, c: UInt8(args.count)))
                fb.nextReg = savedReg
            } else {
                try emitListCall(base: base, args: args, into: dst, fb: fb, savedReg: savedReg)
            }
        } else if case .superMember(let prop) = callee, !hasSpread && args.count <= 200 {
            try emitSuperMethodCall(key: .string(prop), args: args, into: dst, fb: fb)
            fb.nextReg = savedReg
        } else if case .superIndex(let idx) = callee, !hasSpread && args.count <= 200 {
            try emitSuperMethodCall(key: idx, args: args, into: dst, fb: fb)
            fb.nextReg = savedReg
        } else if case .superMember(let prop) = callee {
            guard let homeObj = fb.homeObjectExpr else {
                throw CompileError.codegenError("'super' method call used outside class/method")
            }
            let fnExpr = Expr.call(.identifier("__ch_super_get"), [homeObj, .this, .string(prop)])
            try emitExpr(.call(.identifier("__ch_call_with_this"), [fnExpr, .this, Self.argumentList(args)]), into: dst, fb: fb)
        } else if case .superIndex(let idx) = callee {
            guard let homeObj = fb.homeObjectExpr else {
                throw CompileError.codegenError("'super' method call used outside class/method")
            }
            let fnExpr = Expr.call(.identifier("__ch_super_get"), [homeObj, .this, idx])
            try emitExpr(.call(.identifier("__ch_call_with_this"), [fnExpr, .this, Self.argumentList(args)]), into: dst, fb: fb)
        } else if case .index(let receiver, let idx) = callee {
            if !hasSpread && args.count <= 200 {
                let base = try fb.allocContiguous(2 + args.count)
                try emitExpr(receiver, into: base &+ 1, fb: fb)
                let keyReg = try fb.allocReg()
                try emitExpr(idx, into: keyReg, fb: fb)
                fb.emit(Insn.abc(CH_OP_GET_ELEM, a: base, b: base &+ 1, c: keyReg))
                fb.nextReg = base &+ UInt8(2 + args.count)
                for (i, arg) in args.enumerated() {
                    try emitExpr(arg, into: base &+ UInt8(2 + i), fb: fb)
                }
                fb.emit(Insn.abc(CH_OP_CALL_THIS, a: dst, b: base, c: UInt8(args.count)))
                fb.nextReg = savedReg
            } else {
                let base = try emitListCallBase(fb: fb)
                try emitExpr(receiver, into: base &+ 2, fb: fb)
                let keyReg = try fb.allocReg()
                try emitExpr(idx, into: keyReg, fb: fb)
                fb.emit(Insn.abc(CH_OP_GET_ELEM, a: base &+ 1, b: base &+ 2, c: keyReg))
                try emitListCall(base: base, args: args, into: dst, fb: fb, savedReg: savedReg)
            }
        } else if case .optionalChain(let optBase, let optOps) = callee {
            if !hasSpread && args.count <= 200 {
                let callBase = try fb.allocContiguous(2 + args.count)
                let callEnd = callBase &+ UInt8(2 + args.count)
                fb.nextReg = callEnd
                try emitOptionalChainWithReceiver(base: optBase, ops: optOps, curReg: callBase, recvReg: callBase &+ 1, fb: fb)
                fb.nextReg = callEnd
                for (i, arg) in args.enumerated() {
                    try emitExpr(arg, into: callBase &+ UInt8(2 + i), fb: fb)
                    fb.nextReg = callEnd
                }
                fb.emit(Insn.abc(CH_OP_CALL_THIS, a: dst, b: callBase, c: UInt8(args.count)))
                fb.nextReg = savedReg
            } else {
                let base = try emitListCallBase(fb: fb)
                try emitOptionalChainWithReceiver(base: optBase, ops: optOps, curReg: base &+ 1, recvReg: base &+ 2, fb: fb)
                try emitListCall(base: base, args: args, into: dst, fb: fb, savedReg: savedReg)
            }
        } else if case .identifier("eval") = callee {
            try emitDirectEvalCall(args: args, hasSpread: hasSpread, into: dst, fb: fb, savedReg: savedReg)
        } else if case .identifier(let name) = callee, let minDepth = fb.withMinDepth(for: name) {
            let base = try emitListCallBase(fb: fb)
            let fnReg = base &+ 1, objReg = base &+ 2
            try emitWithFind(name: name, minDepth: minDepth, into: objReg, fb: fb)
            let jFallback = fb.emit(Insn.asbx(CH_OP_JMP_FALSE, a: objReg, sbx: 0))
            try emitWithGet(objReg: objReg, name: name, into: fnReg, fb: fb)
            let jAfterFn = fb.emit(Insn.asbx(CH_OP_JMP, a: 0, sbx: 0))
            fb.patchJump(at: jFallback, target: fb.code.count)
            try emitPlainIdentifierLoad(name, into: fnReg, fb: fb, savedReg: fb.nextReg)
            fb.patchJump(at: jAfterFn, target: fb.code.count)
            try emitListCall(base: base, args: args, into: dst, fb: fb, savedReg: savedReg)
        } else if hasSpread {
            let base = try emitListCallBase(fb: fb)
            if case .member(let receiver, let method) = callee {
                try emitExpr(receiver, into: base &+ 2, fb: fb)
                let atom = internAtom(method)
                let ic = fb.allocIC()
                fb.emit(Insn.abc(CH_OP_GET_PROP, a: base &+ 1, b: base &+ 2))
                fb.emit(Insn.propExt(atomId: atom, icIdx: ic))
            } else {
                try emitExpr(callee, into: base &+ 1, fb: fb)
                fb.emit(Insn.abc(CH_OP_LOAD_IMM, a: base &+ 2, b: 0))
            }
            try emitListCall(base: base, args: args, into: dst, fb: fb, savedReg: savedReg)
        } else if case .member(let receiver, let method) = callee {
            if !args.isEmpty && !args.allSatisfy({ Self.isEffectFreeArgument($0) }) {
                // ES 13.3.6.1: evaluate receiver & look up property BEFORE evaluating side-effecting arguments
                let base = try fb.allocContiguous(2 + args.count)
                try emitExpr(receiver, into: base &+ 1, fb: fb)
                let atom = internAtom(method)
                let ic = fb.allocIC()
                fb.emit(Insn.abc(CH_OP_GET_PROP, a: base, b: base &+ 1))
                fb.emit(Insn.propExt(atomId: atom, icIdx: ic))
                for (i, arg) in args.enumerated() {
                    try emitExpr(arg, into: base &+ UInt8(2 + i), fb: fb)
                }
                fb.emit(Insn.abc(CH_OP_CALL_THIS, a: dst, b: base, c: UInt8(args.count)))
                fb.nextReg = savedReg
            } else {
                let base: UInt8
                if args.isEmpty {
                    base = try emitExprRead(receiver, fb: fb, allowDirectLocal: true)
                } else {
                    base = try fb.allocContiguous(1 + args.count)
                    try emitExpr(receiver, into: base, fb: fb)
                    for (i, arg) in args.enumerated() {
                        try emitExpr(arg, into: base &+ UInt8(1 + i), fb: fb)
                    }
                }
                let atom = internAtom(method)
                let ic = fb.allocIC()
                fb.emit(Insn.abc(CH_OP_CALL_METHOD, a: dst, b: base, c: UInt8(args.count)))
                fb.emit(Insn.propExt(atomId: atom, icIdx: ic))
                fb.nextReg = savedReg
            }
        } else {
            let base: UInt8
            if args.isEmpty {
                base = try emitExprRead(callee, fb: fb, allowDirectLocal: true)
            } else {
                base = try fb.allocContiguous(1 + args.count)
                try emitExpr(callee, into: base, fb: fb)
                for (i, arg) in args.enumerated() {
                    try emitExpr(arg, into: base &+ UInt8(1 + i), fb: fb)
                }
            }
            fb.emit(Insn.abc(CH_OP_CALL, a: dst, b: base, c: UInt8(args.count)))
            fb.nextReg = savedReg
        }
    }

    @inline(never)
    private func emitDirectEvalCall(args: [Expr], hasSpread: Bool, into dst: UInt8, fb: FuncBuilder, savedReg: UInt8, isTailCall: Bool = false) throws {
        let base = try fb.allocContiguous(hasSpread ? 5 : (args.count + 4))
        try emitExpr(.identifier(hasSpread ? "__ch_direct_eval_spread" : "__ch_direct_eval"), into: base, fb: fb)

        // 1. Evaluate `eval` callee (and `with` base object if `eval` came from a `with` scope)
        if let minDepth = fb.withMinDepth(for: "eval") {
            let objReg = base &+ 2
            let fnReg = base &+ 1
            try emitWithFind(name: "eval", minDepth: minDepth, into: objReg, fb: fb)
            let jFallback = fb.emit(Insn.asbx(CH_OP_JMP_FALSE, a: objReg, sbx: 0))
            try emitWithGet(objReg: objReg, name: "eval", into: fnReg, fb: fb)
            let jAfter = fb.emit(Insn.asbx(CH_OP_JMP, a: 0, sbx: 0))
            fb.patchJump(at: jFallback, target: fb.code.count)
            try emitPlainIdentifierLoad("eval", into: fnReg, fb: fb, savedReg: fb.nextReg)
            fb.emit(Insn.abc(CH_OP_LOAD_IMM, a: objReg, b: 0)) // undefined
            fb.patchJump(at: jAfter, target: fb.code.count)
        } else {
            try emitPlainIdentifierLoad("eval", into: base &+ 1, fb: fb, savedReg: fb.nextReg)
            fb.emit(Insn.abc(CH_OP_LOAD_IMM, a: base &+ 2, b: 0)) // undefined
        }

        // 2. Evaluate call arguments strictly left-to-right BEFORE constructing envObj
        if hasSpread {
            try emitExpr(.array(args), into: base &+ 4, fb: fb)
        } else {
            for (i, a) in args.enumerated() {
                try emitExpr(a, into: base &+ UInt8(i + 4), fb: fb)
            }
        }

        // 2b. ES6 12.3.4.1: `eval(...)` in tail position is a Proper Tail Call when the resolved
        //     callee is not the realm's intrinsic %eval% (e.g. `var eval = f; return eval(n - 1);`).
        if isTailCall && !hasSpread && args.count <= 200 {
            let tcSaved = fb.nextReg
            let origEvalReg = try fb.allocReg()
            let cmpReg = try fb.allocReg()
            let origEvalAtom = internAtom("__ch_orig_eval")
            let origEvalIc = fb.allocIC()
            fb.emit(Insn.abc(CH_OP_GET_GLOBAL, a: origEvalReg))
            fb.emit(Insn.propExt(atomId: origEvalAtom, icIdx: origEvalIc))
            fb.emit(Insn.abc(CH_OP_STRICT_EQ, a: cmpReg, b: base &+ 1, c: origEvalReg))
            let jIsDirectEval = fb.emit(Insn.asbx(CH_OP_JMP_TRUE, a: cmpReg, sbx: 0))
            // Shift args down 1 register so [base+1, base+2, base+3..base+2+argc] is a contiguous TAIL_CALL frame.
            for i in 0..<args.count {
                fb.emit(Insn.abc(CH_OP_MOVE, a: base &+ UInt8(3 + i), b: base &+ UInt8(4 + i)))
            }
            fb.emit(Insn.abc(CH_OP_TAIL_CALL, a: base &+ 1, b: base &+ 1, c: UInt8(args.count)))
            fb.emit(Insn.abc(CH_OP_RET, a: base &+ 1))
            fb.patchJump(at: jIsDirectEval, target: fb.code.count)
            fb.nextReg = tcSaved
        }

        // 3. Build direct-eval environment snapshot `envObj` into `base &+ 3`
        let envReg = base &+ 3
        let envSaved = fb.nextReg
        try emitExpr(.call(.identifier("__ch_new_null_obj"), []), into: envReg, fb: fb)
        let tmpReg = try fb.allocReg()

        func setEnvProp(_ objReg: UInt8, _ prop: String, from valReg: UInt8) {
            let atom = internAtom(prop)
            let ic = fb.allocIC()
            fb.emit(Insn.abc(CH_OP_SET_PROP, a: objReg, b: valReg))
            fb.emit(Insn.propExt(atomId: atom, icIdx: ic))
        }

        let inField = fb.isInClassFieldInScope()
        let isGlobalVarEnv = fb.isTopLevel || (fb.isDirectEval && fb.evalIsGlobalVarEnv)
        let allowSuperProp = fb.homeObjectExpr != nil
        let isDerived = (fb.derivedClassName != nil && !inField) || fb.isEvalDerivedCtorInScope()
        let allowSuperCall = (fb.derivedClassName != nil && !inField) || fb.allowEvalSuperCallInScope()
        let allowNewTarget = fb.hasNewTargetInScope()

        var flags = 0
        if fb.isStrict { flags |= 1 }
        if isGlobalVarEnv { flags |= 2 }
        if allowSuperProp { flags |= 4 }
        if allowSuperCall { flags |= 8 }
        if allowNewTarget { flags |= 16 }
        if inField { flags |= 32 }
        if isDerived { flags |= 64 }
        try emitExpr(.number(Double(flags)), into: tmpReg, fb: fb)
        setEnvProp(envReg, "__flags", from: tmpReg)

        if isDerived {
            if fb.isEvalDerivedCtorInScope() {
                try emitExpr(.member(.identifier("__ch_eval_env"), "__thisCell"), into: tmpReg, fb: fb)
                setEnvProp(envReg, "__thisCell", from: tmpReg)
                try emitExpr(.member(.identifier("__ch_eval_env"), "__superCtor"), into: tmpReg, fb: fb)
                setEnvProp(envReg, "__superCtor", from: tmpReg)
                try emitExpr(.member(.identifier("__ch_eval_env"), "__fieldInit"), into: tmpReg, fb: fb)
                setEnvProp(envReg, "__fieldInit", from: tmpReg)
            } else {
                if let localThis = fb.lookupLocal("__ch_this"), localThis.isBoxed {
                    setEnvProp(envReg, "__thisCell", from: localThis.reg)
                } else if let uv = fb.resolveUpvalue("__ch_this"), uv.isBoxed {
                    fb.emit(Insn.abc(CH_OP_GET_UPVAL, a: tmpReg, b: uv.index))
                    setEnvProp(envReg, "__thisCell", from: tmpReg)
                }
                if let derivedClsName = fb.derivedClassName {
                    try emitExpr(.call(.identifier("__ch_get_super_ctor"), [.identifier(derivedClsName)]), into: tmpReg, fb: fb)
                    setEnvProp(envReg, "__superCtor", from: tmpReg)
                } else if let superExpr = fb.superClassExpr {
                    try emitExpr(superExpr, into: tmpReg, fb: fb)
                    setEnvProp(envReg, "__superCtor", from: tmpReg)
                }
                if !fb.derivedFieldInitStmts.isEmpty {
                    let fiFnId = try compileFunction(
                        name: "<fieldInit>",
                        params: [],
                        body: fb.derivedFieldInitStmts,
                        parent: fb,
                        isTopLevel: false,
                        isArrow: false,
                        forceStrict: true,
                        homeObjectExpr: fb.homeObjectExpr,
                        inClassField: true
                    )
                    try emitNewClosure(fnId: fiFnId, into: tmpReg, fb: fb)
                    setEnvProp(envReg, "__fieldInit", from: tmpReg)
                }
            }
        } else {
            try emitExpr(.this, into: tmpReg, fb: fb)
            setEnvProp(envReg, "__this", from: tmpReg)
        }

        if let homeObj = fb.homeObjectExpr {
            try emitExpr(homeObj, into: tmpReg, fb: fb)
            setEnvProp(envReg, "__home", from: tmpReg)
        }
        if allowNewTarget {
            if inField {
                fb.emit(Insn.abc(CH_OP_LOAD_IMM, a: tmpReg, b: 0))
            } else {
                try emitExpr(.newTarget, into: tmpReg, fb: fb)
            }
            setEnvProp(envReg, "__nt", from: tmpReg)
        }

        // Compute ES 19.2.1.3 forbidden var names & caller's own varEnv static names
        var forbidSet: Set<String> = []
        var ownVarSet: Set<String> = []
        if fb.inParamEvalScope {
            for l in fb.locals where !l.name.hasPrefix("__ch_") && !l.name.hasPrefix("$ch_") && l.depth == 0 {
                if !l.isSelfFnName {
                    forbidSet.insert(l.name)
                }
            }
            if !fb.isArrow {
                forbidSet.insert("arguments")
            }
        } else {
            let varDepth = fb.hasParamBodySplit ? 1 : 0
            for l in fb.locals where !l.name.hasPrefix("__ch_") && !l.name.hasPrefix("$ch_") && l.depth >= varDepth {
                if l.declKind.isLexical && !l.isSelfFnName && !l.isSimpleCatchParam {
                    forbidSet.insert(l.name)
                } else if l.declKind == .varKind && l.depth == varDepth {
                    ownVarSet.insert(l.name)
                }
            }
            // A step function and its outer function are one function for the code in `eval`.
            if fb.step != nil, let genOuter = fb.parent {
                let outerVarDepth = genOuter.hasParamBodySplit ? 1 : 0
                for l in genOuter.locals where !l.name.hasPrefix("__ch_") && !l.name.hasPrefix("$ch_") && l.depth >= outerVarDepth {
                    if l.declKind.isLexical && !l.isSelfFnName && !l.isSimpleCatchParam {
                        forbidSet.insert(l.name)
                    } else if l.declKind == .varKind && l.depth == outerVarDepth {
                        ownVarSet.insert(l.name)
                    }
                }
            }
        }
        if !forbidSet.isEmpty {
            try emitExpr(.string(forbidSet.sorted().joined(separator: ",")), into: tmpReg, fb: fb)
            setEnvProp(envReg, "__forbid", from: tmpReg)
        }
        if !ownVarSet.isEmpty {
            try emitExpr(.string(ownVarSet.sorted().joined(separator: ",")), into: tmpReg, fb: fb)
            setEnvProp(envReg, "__ownVars", from: tmpReg)
        }

        if let evObjReg = fb.currentEvarObjReg {
            setEnvProp(envReg, "__evars", from: evObjReg)
        } else if fb.isDirectEval && !fb.evalIsGlobalVarEnv {
            try emitExpr(.member(.identifier("__ch_eval_env"), "__evars"), into: tmpReg, fb: fb)
            setEnvProp(envReg, "__evars", from: tmpReg)
            if ownVarSet.isEmpty {
                try emitExpr(.member(.identifier("__ch_eval_env"), "__ownVars"), into: tmpReg, fb: fb)
                setEnvProp(envReg, "__ownVars", from: tmpReg)
            }
        }
        if fb.hasActiveEvar {
            try emitExpr(.identifier("__ch_evar_env"), into: tmpReg, fb: fb)
            setEnvProp(envReg, "__evarEnv", from: tmpReg)
        }
        if fb.hasActiveWith {
            try emitExpr(.identifier("__ch_with_env"), into: tmpReg, fb: fb)
            setEnvProp(envReg, "__with", from: tmpReg)
        }
        if fb.hasEnclosingDirectEval {
            try emitExpr(.identifier("__ch_eval_env"), into: tmpReg, fb: fb)
            setEnvProp(envReg, "__parent", from: tmpReg)
        }

        // Snapshot live ChUpvalCell pointers for all statically visible bindings (innermost-wins)
        var seenBinding: Set<String> = []
        var visibleBindings: [(name: String, local: FuncBuilder.Local, isCurrent: Bool)] = []
        var curOpt: FuncBuilder? = fb
        while let cur = curOpt {
            let isCur = (cur === fb)
            for l in cur.locals.reversed() {
                if l.name.hasPrefix("__ch_") || l.name.hasPrefix("$ch_") { continue }
                if !l.isBoxed { continue }
                if seenBinding.insert(l.name).inserted {
                    visibleBindings.append((l.name, l, isCur))
                }
            }
            curOpt = cur.parent
        }
        if !visibleBindings.isEmpty {
            let cellsReg = try fb.allocReg()
            let metaReg = try fb.allocReg()
            try emitExpr(.call(.identifier("__ch_new_null_obj"), []), into: cellsReg, fb: fb)
            try emitExpr(.call(.identifier("__ch_new_null_obj"), []), into: metaReg, fb: fb)
            for (bName, bLocal, isCur) in visibleBindings {
                if isCur {
                    setEnvProp(cellsReg, bName, from: bLocal.reg)
                } else if let uv = fb.resolveUpvalue(bName), uv.isBoxed {
                    fb.emit(Insn.abc(CH_OP_GET_UPVAL, a: tmpReg, b: uv.index))
                    setEnvProp(cellsReg, bName, from: tmpReg)
                } else {
                    continue
                }
                let metaBits = (bLocal.withDepthAtDecl & 0xFF)
                    | ((bLocal.evalVarDepthAtDecl & 0xFF) << 8)
                    | (bLocal.isConst ? 0x10000 : 0)
                    | (bLocal.isSelfFnName ? 0x20000 : 0)
                try emitExpr(.number(Double(metaBits)), into: tmpReg, fb: fb)
                setEnvProp(metaReg, bName, from: tmpReg)
            }
            setEnvProp(envReg, "__cells", from: cellsReg)
            setEnvProp(envReg, "__meta", from: metaReg)
        }

        // Snapshot enclosing class private brand keys
        if !privateScopes.isEmpty {
            let privReg = try fb.allocReg()
            try emitExpr(.call(.identifier("__ch_new_null_obj"), []), into: privReg, fb: fb)
            var seenPriv: Set<String> = []
            for scope in privateScopes.reversed() {
                for (pName, member) in scope {
                    if seenPriv.insert(pName).inserted {
                        try emitExpr(member.dynamicKey(name: pName), into: tmpReg, fb: fb)
                        setEnvProp(privReg, pName, from: tmpReg)
                    }
                }
            }
            setEnvProp(envReg, "__priv", from: privReg)
        }

        fb.nextReg = envSaved
        fb.emit(Insn.abc(CH_OP_CALL, a: dst, b: base, c: hasSpread ? 4 : UInt8(args.count + 3)))
        fb.nextReg = savedReg
    }

    @inline(never)
    private func emitAssignExpr(target: Expr, op: AssignOp, rhs: Expr, into dst: UInt8, fb: FuncBuilder, savedReg: UInt8) throws {
        let valReg = dst
        if op == .assign {
            switch target {
            case .member(let obj, let prop):
                let objAllowDirect: Bool
                if case .identifier(let objName) = obj,
                   let local = fb.lookupLocal(objName), local.reg != valReg {
                    objAllowDirect = Self.isSideEffectFree(rhs) || !Self.mayAssignLocal(objName, in: rhs)
                } else {
                    objAllowDirect = Self.isSideEffectFree(rhs)
                }
                let objReg = try emitExprRead(obj, fb: fb, allowDirectLocal: objAllowDirect)
                try emitExpr(rhs, into: valReg, fb: fb)
                let atom = internAtom(prop)
                let ic = fb.allocIC()
                fb.emit(Insn.abc(CH_OP_SET_PROP, a: objReg, b: valReg))
                fb.emit(Insn.propExt(atomId: atom, icIdx: ic))
            case .index(let obj, let idx):
                let objAllowDirect: Bool
                if case .identifier(let objName) = obj,
                   let local = fb.lookupLocal(objName), local.reg != valReg {
                    objAllowDirect = (Self.isSideEffectFree(idx) || !Self.mayAssignLocal(objName, in: idx)) &&
                                     (Self.isSideEffectFree(rhs) || !Self.mayAssignLocal(objName, in: rhs))
                } else {
                    objAllowDirect = Self.isSideEffectFree(idx) && Self.isSideEffectFree(rhs)
                }
                let idxAllowDirect: Bool
                if case .identifier(let idxName) = idx,
                   let local = fb.lookupLocal(idxName), local.reg != valReg {
                    idxAllowDirect = Self.isSideEffectFree(rhs) || !Self.mayAssignLocal(idxName, in: rhs)
                } else {
                    idxAllowDirect = Self.isSideEffectFree(rhs)
                }
                let objReg = try emitExprRead(obj, fb: fb, allowDirectLocal: objAllowDirect)
                if PrivateName.isDefineKey(idx) {
                    try emitExpr(rhs, into: valReg, fb: fb)
                    let keyReg = try emitExprRead(idx, fb: fb, allowDirectLocal: true)
                    fb.emit(Insn.abc(CH_OP_SET_ELEM, a: objReg, b: keyReg, c: valReg))
                    break
                }
                let idxReg = try emitExprRead(idx, fb: fb, allowDirectLocal: idxAllowDirect)
                try emitExpr(rhs, into: valReg, fb: fb)
                fb.emit(Insn.abc(CH_OP_SET_ELEM, a: objReg, b: idxReg, c: valReg))
            case .privateMember(let obj, let pName):
                let objAllowDirect: Bool
                if case .identifier(let objName) = obj, let local = fb.lookupLocal(objName), local.reg != valReg {
                    objAllowDirect = Self.isSideEffectFree(rhs) || !Self.mayAssignLocal(objName, in: rhs)
                } else {
                    objAllowDirect = Self.isSideEffectFree(rhs)
                }
                let objReg = try emitExprRead(obj, fb: fb, allowDirectLocal: objAllowDirect)
                try emitExpr(rhs, into: valReg, fb: fb)
                try emitPrivateWrite(pName, object: objReg, value: valReg, fb: fb)
            case .superMember(let prop):
                guard let homeObj = fb.homeObjectExpr else {
                    throw CompileError.codegenError("'super' property store used outside class/method")
                }
                let thisReg = try fb.allocReg()
                try emitExpr(.this, into: thisReg, fb: fb)
                let superBaseReg = try fb.allocReg()
                try emitExpr(.call(.identifier("__ch_super_base"), [homeObj]), into: superBaseReg, fb: fb)
                try emitExpr(rhs, into: valReg, fb: fb)
                let tmpRet = try fb.allocReg()
                let base = try fb.allocContiguous(6)
                try emitExpr(.identifier("__ch_super_set_base"), into: base, fb: fb)
                fb.emit(Insn.abc(CH_OP_MOVE, a: base &+ 1, b: superBaseReg))
                fb.emit(Insn.abc(CH_OP_MOVE, a: base &+ 2, b: thisReg))
                try emitExpr(.string(prop), into: base &+ 3, fb: fb)
                fb.emit(Insn.abc(CH_OP_MOVE, a: base &+ 4, b: valReg))
                fb.emit(Insn.abc(CH_OP_LOAD_IMM, a: base &+ 5, b: fb.isStrict ? 3 : 2))
                fb.emit(Insn.abc(CH_OP_CALL, a: tmpRet, b: base, c: 5))
            case .superIndex(let idx):
                guard let homeObj = fb.homeObjectExpr else {
                    throw CompileError.codegenError("'super' property store used outside class/method")
                }
                // ES 13.3.7.1: GetThisBinding() before `idx`, GetSuperBase before `rhs` and before ToPropertyKey
                let thisReg = try fb.allocReg()
                try emitExpr(.this, into: thisReg, fb: fb)
                let idxReg = try fb.allocReg()
                try emitExpr(idx, into: idxReg, fb: fb)
                let superBaseReg = try fb.allocReg()
                try emitExpr(.call(.identifier("__ch_super_base"), [homeObj]), into: superBaseReg, fb: fb)
                try emitExpr(rhs, into: valReg, fb: fb)
                let tmpRet = try fb.allocReg()
                let base = try fb.allocContiguous(6)
                try emitExpr(.identifier("__ch_super_set_base"), into: base, fb: fb)
                fb.emit(Insn.abc(CH_OP_MOVE, a: base &+ 1, b: superBaseReg))
                fb.emit(Insn.abc(CH_OP_MOVE, a: base &+ 2, b: thisReg))
                fb.emit(Insn.abc(CH_OP_MOVE, a: base &+ 3, b: idxReg))
                fb.emit(Insn.abc(CH_OP_MOVE, a: base &+ 4, b: valReg))
                fb.emit(Insn.abc(CH_OP_LOAD_IMM, a: base &+ 5, b: fb.isStrict ? 3 : 2))
                fb.emit(Insn.abc(CH_OP_CALL, a: tmpRet, b: base, c: 5))
            case .identifier(let name) where fb.needsWithLookup(name):
                let minDepth = fb.withMinDepth(for: name)!
                let objReg = try fb.allocReg()
                try emitWithFind(name: name, minDepth: minDepth, into: objReg, fb: fb)
                try emitExpr(rhs, into: valReg, fb: fb)
                let jFallback = fb.emit(Insn.asbx(CH_OP_JMP_FALSE, a: objReg, sbx: 0))
                try emitWithSet(objReg: objReg, name: name, valReg: valReg, fb: fb)
                let jDone = fb.emit(Insn.asbx(CH_OP_JMP, a: 0, sbx: 0))
                fb.patchJump(at: jFallback, target: fb.code.count)
                try emitStore(target: target, valueReg: valReg, fb: fb, skipWithLookup: true)
                fb.patchJump(at: jDone, target: fb.code.count)
            case .identifier(let name) where fb.needsEvarLookup(name):
                let minEvar = fb.evarMinDepth(for: name)!
                let evReg = try fb.allocReg()
                try emitEvarFind(name: name, minDepth: minEvar, into: evReg, fb: fb)
                try emitExpr(rhs, into: valReg, fb: fb)
                let jFallback = fb.emit(Insn.asbx(CH_OP_JMP_FALSE, a: evReg, sbx: 0))
                let atom = internAtom(name)
                let ic = fb.allocIC()
                fb.emit(Insn.abc(CH_OP_SET_PROP, a: evReg, b: valReg))
                fb.emit(Insn.propExt(atomId: atom, icIdx: ic))
                let jDone = fb.emit(Insn.asbx(CH_OP_JMP, a: 0, sbx: 0))
                fb.patchJump(at: jFallback, target: fb.code.count)
                try emitStore(target: target, valueReg: valReg, fb: fb, skipEvarLookup: true)
                fb.patchJump(at: jDone, target: fb.code.count)
            default:
                // ES 13.15.2: resolve strict global/eval LHS BEFORE evaluating RHS with side effects
                if case .identifier(let name) = target,
                   fb.isStrict, !name.hasPrefix("__ch_"),
                   !fb.needsWithLookup(name), !fb.needsEvarLookup(name),
                   fb.lookupLocal(name) == nil,
                   fb.resolveUpvalue(name) == nil,
                   !(fb.isTopLevel && fb.topLevelTdzNames.contains(name)),
                   !Self.isSideEffectFree(rhs) {
                    let chkReg = try fb.allocReg()
                    if fb.hasEnclosingDirectEval {
                        try emitExpr(.call(.identifier("__ch_eval_assert"), [.identifier("__ch_eval_env"), .string(name)]), into: chkReg, fb: fb)
                    } else {
                        try emitExpr(.call(.identifier("__ch_assert_global"), [.string(name)]), into: chkReg, fb: fb)
                    }
                    fb.nextReg = chkReg
                }
                if case .identifier(let name) = target,
                   fb.selfBoundVarFuncs.contains(name),
                   Self.isQualifyingSelfBoundFuncExpr(rhs) {
                    try emitFunctionExpr(rhs, overrideSelfBindingName: name, into: valReg, fb: fb)
                } else {
                    try emitExpr(rhs, into: valReg, fb: fb)
                }
                try emitStore(target: target, valueReg: valReg, fb: fb)
            }
            fb.nextReg = savedReg
            return
        }

        // Compound or logical assignment: evaluate target subexpressions and ToPropertyKey(idx) strictly ONCE.
        enum ResolvedTarget {
            case member(objReg: UInt8, prop: String)
            case index(objReg: UInt8, keyReg: UInt8)
            case priv(objReg: UInt8, name: String)
            case superIdx(baseReg: UInt8, thisReg: UInt8, keyReg: UInt8)
            case withIdent(objReg: UInt8, name: String)
            case evarIdent(evReg: UInt8, name: String)
            case other
        }
        let resolved: ResolvedTarget
        let curReg = (op == .andAssign || op == .orAssign || op == .nullishAssign) ? valReg : try fb.allocReg()
        switch target {
        case .member(let obj, let prop):
            let objReg = try emitExprRead(obj, fb: fb, allowDirectLocal: false)
            if prop == "length" {
                fb.emit(Insn.abc(CH_OP_GET_LENGTH, a: curReg, b: objReg))
            } else {
                let atom = internAtom(prop)
                let ic = fb.allocIC()
                fb.emit(Insn.abc(CH_OP_GET_PROP, a: curReg, b: objReg))
                fb.emit(Insn.propExt(atomId: atom, icIdx: ic))
            }
            resolved = .member(objReg: objReg, prop: prop)
        case .index(let obj, let idx):
            let objReg = try fb.allocReg()
            try emitExpr(obj, into: objReg, fb: fb)
            let keyReg = try fb.allocReg()
            try emitExpr(idx, into: keyReg, fb: fb)
            try emitToPropKey(from: keyReg, expr: idx, into: keyReg, fb: fb, requireObjReg: objReg)
            fb.emit(Insn.abc(CH_OP_GET_ELEM, a: curReg, b: objReg, c: keyReg))
            resolved = .index(objReg: objReg, keyReg: keyReg)
        case .privateMember(let obj, let pName):
            let objReg = try fb.allocReg()
            try emitExpr(obj, into: objReg, fb: fb)
            try emitPrivateRead(pName, object: objReg, into: curReg, fb: fb)
            resolved = .priv(objReg: objReg, name: pName)
        case .superIndex(let idx):
            guard let homeObj = fb.homeObjectExpr else {
                throw CompileError.codegenError("'super' property access used outside class/method")
            }
            let thisReg = try fb.allocReg()
            try emitExpr(.this, into: thisReg, fb: fb)
            let keyReg = try fb.allocReg()
            try emitExpr(idx, into: keyReg, fb: fb)
            let superBaseReg = try fb.allocReg()
            try emitExpr(.call(.identifier("__ch_super_base"), [homeObj]), into: superBaseReg, fb: fb)
            try emitToPropKey(from: keyReg, expr: idx, into: keyReg, fb: fb)
            let base = try fb.allocContiguous(4)
            try emitExpr(.identifier("__ch_super_get_base"), into: base, fb: fb)
            fb.emit(Insn.abc(CH_OP_MOVE, a: base &+ 1, b: superBaseReg))
            fb.emit(Insn.abc(CH_OP_MOVE, a: base &+ 2, b: thisReg))
            fb.emit(Insn.abc(CH_OP_MOVE, a: base &+ 3, b: keyReg))
            fb.emit(Insn.abc(CH_OP_CALL, a: curReg, b: base, c: 3))
            fb.nextReg = superBaseReg &+ 1
            resolved = .superIdx(baseReg: superBaseReg, thisReg: thisReg, keyReg: keyReg)
        case .identifier(let name) where fb.needsWithLookup(name):
            let minDepth = fb.withMinDepth(for: name)!
            let objReg = try fb.allocReg()
            try emitWithFind(name: name, minDepth: minDepth, into: objReg, fb: fb)
            let jFallback = fb.emit(Insn.asbx(CH_OP_JMP_FALSE, a: objReg, sbx: 0))
            try emitWithGet(objReg: objReg, name: name, into: curReg, fb: fb)
            let jDone = fb.emit(Insn.asbx(CH_OP_JMP, a: 0, sbx: 0))
            fb.patchJump(at: jFallback, target: fb.code.count)
            try emitPlainIdentifierLoad(name, into: curReg, fb: fb, savedReg: fb.nextReg)
            fb.patchJump(at: jDone, target: fb.code.count)
            resolved = .withIdent(objReg: objReg, name: name)
        case .identifier(let name) where fb.needsEvarLookup(name):
            let minEvar = fb.evarMinDepth(for: name)!
            let evReg = try fb.allocReg()
            try emitEvarFind(name: name, minDepth: minEvar, into: evReg, fb: fb)
            let jFallback = fb.emit(Insn.asbx(CH_OP_JMP_FALSE, a: evReg, sbx: 0))
            let atom = internAtom(name)
            let ic = fb.allocIC()
            fb.emit(Insn.abc(CH_OP_GET_PROP, a: curReg, b: evReg))
            fb.emit(Insn.propExt(atomId: atom, icIdx: ic))
            let jDone = fb.emit(Insn.asbx(CH_OP_JMP, a: 0, sbx: 0))
            fb.patchJump(at: jFallback, target: fb.code.count)
            try emitStaticOrGlobalIdentifierLoad(name, into: curReg, fb: fb, savedReg: fb.nextReg)
            fb.patchJump(at: jDone, target: fb.code.count)
            resolved = .evarIdent(evReg: evReg, name: name)
        default:
            try emitExpr(target, into: curReg, fb: fb)
            resolved = .other
        }

        func emitResolvedStore(_ srcReg: UInt8) throws {
            let sSaved = fb.nextReg
            switch resolved {
            case .member(let objReg, let prop):
                let atom = internAtom(prop)
                let ic = fb.allocIC()
                fb.emit(Insn.abc(CH_OP_SET_PROP, a: objReg, b: srcReg))
                fb.emit(Insn.propExt(atomId: atom, icIdx: ic))
            case .index(let objReg, let keyReg):
                fb.emit(Insn.abc(CH_OP_SET_ELEM, a: objReg, b: keyReg, c: srcReg))
            case .priv(let objReg, let pName):
                try emitPrivateWrite(pName, object: objReg, value: srcReg, fb: fb)
            case .superIdx(let superBaseReg, let thisReg, let keyReg):
                let tmpRet = try fb.allocReg()
                let base = try fb.allocContiguous(6)
                try emitExpr(.identifier("__ch_super_set_base"), into: base, fb: fb)
                fb.emit(Insn.abc(CH_OP_MOVE, a: base &+ 1, b: superBaseReg))
                fb.emit(Insn.abc(CH_OP_MOVE, a: base &+ 2, b: thisReg))
                fb.emit(Insn.abc(CH_OP_MOVE, a: base &+ 3, b: keyReg))
                fb.emit(Insn.abc(CH_OP_MOVE, a: base &+ 4, b: srcReg))
                fb.emit(Insn.abc(CH_OP_LOAD_IMM, a: base &+ 5, b: fb.isStrict ? 3 : 2))
                fb.emit(Insn.abc(CH_OP_CALL, a: tmpRet, b: base, c: 5))
            case .withIdent(let objReg, let name):
                let jFallback = fb.emit(Insn.asbx(CH_OP_JMP_FALSE, a: objReg, sbx: 0))
                try emitWithSet(objReg: objReg, name: name, valReg: srcReg, fb: fb)
                let jDone = fb.emit(Insn.asbx(CH_OP_JMP, a: 0, sbx: 0))
                fb.patchJump(at: jFallback, target: fb.code.count)
                try emitStore(target: target, valueReg: srcReg, fb: fb, skipWithLookup: true)
                fb.patchJump(at: jDone, target: fb.code.count)
            case .evarIdent(let evReg, let name):
                let jFallback = fb.emit(Insn.asbx(CH_OP_JMP_FALSE, a: evReg, sbx: 0))
                let atom = internAtom(name)
                let ic = fb.allocIC()
                fb.emit(Insn.abc(CH_OP_SET_PROP, a: evReg, b: srcReg))
                fb.emit(Insn.propExt(atomId: atom, icIdx: ic))
                let jDone = fb.emit(Insn.asbx(CH_OP_JMP, a: 0, sbx: 0))
                fb.patchJump(at: jFallback, target: fb.code.count)
                try emitStore(target: target, valueReg: srcReg, fb: fb, skipEvarLookup: true)
                fb.patchJump(at: jDone, target: fb.code.count)
            case .other:
                try emitStore(target: target, valueReg: srcReg, fb: fb)
            }
            fb.nextReg = sSaved
        }

        if op == .andAssign || op == .orAssign || op == .nullishAssign {
            let jSkip: Int
            if op == .andAssign {
                jSkip = fb.emit(Insn.asbx(CH_OP_JMP_FALSE, a: valReg, sbx: 0))
            } else if op == .orAssign {
                jSkip = fb.emit(Insn.asbx(CH_OP_JMP_TRUE, a: valReg, sbx: 0))
            } else {
                let preNull = fb.nextReg
                let nullReg = try fb.allocReg()
                let cmpReg = try fb.allocReg()
                fb.emit(Insn.abc(CH_OP_LOAD_IMM, a: nullReg, b: 1))
                fb.emit(Insn.abc(CH_OP_EQ, a: cmpReg, b: valReg, c: nullReg))
                jSkip = fb.emit(Insn.asbx(CH_OP_JMP_FALSE, a: cmpReg, sbx: 0))
                fb.nextReg = preNull
            }
            try emitExpr(rhs, into: valReg, fb: fb)
            try emitResolvedStore(valReg)
            fb.patchJump(at: jSkip, target: fb.code.count)
            fb.nextReg = savedReg
            return
        }

        if op == .expAssign {
            let rhsReg = try fb.allocReg()
            try emitExpr(rhs, into: rhsReg, fb: fb)
            let base = try fb.allocContiguous(3)
            try emitExpr(.identifier("__ch_pow"), into: base, fb: fb)
            fb.emit(Insn.abc(CH_OP_MOVE, a: base &+ 1, b: curReg))
            fb.emit(Insn.abc(CH_OP_MOVE, a: base &+ 2, b: rhsReg))
            fb.emit(Insn.abc(CH_OP_CALL, a: valReg, b: base, c: 2))
        } else {
            let rhsReg = try fb.allocReg()
            try emitExpr(rhs, into: rhsReg, fb: fb)
            let binOp = Self.compoundOpcode(op)
            fb.emit(Insn.abc(binOp, a: valReg, b: curReg, c: rhsReg))
        }
        try emitResolvedStore(valReg)
        fb.nextReg = savedReg
    }

    @inline(never)
    private func emitUpdateExpr(isPrefix: Bool, isIncrement: Bool, target: Expr, into dst: UInt8, fb: FuncBuilder, savedReg: UInt8, resultUnused: Bool = false) throws {
        if case .identifier(let name) = target, fb.isStrict && (name == "eval" || name == "arguments") {
            throw CompileError.codegenError("SyntaxError: Assignment to eval or arguments is not allowed in strict mode")
        }
        let op = isIncrement ? CH_OP_INC_REG : CH_OP_DEC_REG
        /// The update of a postfix expression whose value is in `old`, a copy of `reg`.
        /// @ref LLP 0007#postfix-updates -- the value is ToNumeric(old)
        func emitPostfixUpdate(_ reg: UInt8, old: UInt8) {
            fb.emit(Insn.abc(op, a: reg, b: old, c: UInt8(CH_UPDATE_KEEP_OLD)))
        }
        // Fast path for an unboxed non-const local register.
        if case .identifier(let name) = target,
           !fb.needsWithLookup(name), !fb.needsEvarLookup(name),
           let local = fb.lookupLocal(name), fb.isDirectReg(local), !local.isConst, !local.isUninitialized {
            if isPrefix || resultUnused {
                fb.emit(Insn.abc(op, a: local.reg))
                if !resultUnused && dst != local.reg {
                    fb.emit(Insn.abc(CH_OP_MOVE, a: dst, b: local.reg))
                }
            } else if dst != local.reg {
                fb.emit(Insn.abc(CH_OP_MOVE, a: dst, b: local.reg))
                emitPostfixUpdate(local.reg, old: dst)
            } else {
                // `x = x++`: the variable keeps the old value (as a number or BigInt).
                let newReg = try fb.allocReg()
                fb.emit(Insn.abc(CH_OP_MOVE, a: newReg, b: dst))
                emitPostfixUpdate(newReg, old: dst)
                fb.nextReg = savedReg
            }
            return
        }
        // A prefix update needs no copy of the old value: it is loaded into the register that is
        // incremented in place.
        let oldReg = try fb.allocReg()
        let newReg = isPrefix ? oldReg : try fb.allocReg()
        func emitUpdate() {
            if isPrefix {
                fb.emit(Insn.abc(op, a: newReg))
            } else {
                fb.emit(Insn.abc(CH_OP_MOVE, a: newReg, b: oldReg))
                emitPostfixUpdate(newReg, old: oldReg)
            }
        }
        switch target {
        case .member(let obj, let prop):
            let objReg = try emitExprRead(obj, fb: fb, allowDirectLocal: false)
            if prop == "length" {
                fb.emit(Insn.abc(CH_OP_GET_LENGTH, a: oldReg, b: objReg))
            } else {
                let atom = internAtom(prop)
                let ic = fb.allocIC()
                fb.emit(Insn.abc(CH_OP_GET_PROP, a: oldReg, b: objReg))
                fb.emit(Insn.propExt(atomId: atom, icIdx: ic))
            }
            emitUpdate()
            let atom = internAtom(prop)
            let ic = fb.allocIC()
            fb.emit(Insn.abc(CH_OP_SET_PROP, a: objReg, b: newReg))
            fb.emit(Insn.propExt(atomId: atom, icIdx: ic))
        case .index(let obj, let idx):
            let objReg = try fb.allocReg()
            try emitExpr(obj, into: objReg, fb: fb)
            let keyReg = try fb.allocReg()
            try emitExpr(idx, into: keyReg, fb: fb)
            try emitToPropKey(from: keyReg, expr: idx, into: keyReg, fb: fb, requireObjReg: objReg)
            fb.emit(Insn.abc(CH_OP_GET_ELEM, a: oldReg, b: objReg, c: keyReg))
            emitUpdate()
            fb.emit(Insn.abc(CH_OP_SET_ELEM, a: objReg, b: keyReg, c: newReg))
        case .privateMember(let obj, let pName):
            let objReg = try emitExprRead(obj, fb: fb, allowDirectLocal: false)
            try emitPrivateRead(pName, object: objReg, into: oldReg, fb: fb)
            emitUpdate()
            try emitPrivateWrite(pName, object: objReg, value: newReg, fb: fb)
        case .superIndex(let idx):
            guard let homeObj = fb.homeObjectExpr else {
                throw CompileError.codegenError("'super' property access used outside class/method")
            }
            let thisReg = try fb.allocReg()
            try emitExpr(.this, into: thisReg, fb: fb)
            let keyReg = try fb.allocReg()
            try emitExpr(idx, into: keyReg, fb: fb)
            let superBaseReg = try fb.allocReg()
            try emitExpr(.call(.identifier("__ch_super_base"), [homeObj]), into: superBaseReg, fb: fb)
            try emitToPropKey(from: keyReg, expr: idx, into: keyReg, fb: fb)
            let gBase = try fb.allocContiguous(4)
            try emitExpr(.identifier("__ch_super_get_base"), into: gBase, fb: fb)
            fb.emit(Insn.abc(CH_OP_MOVE, a: gBase &+ 1, b: superBaseReg))
            fb.emit(Insn.abc(CH_OP_MOVE, a: gBase &+ 2, b: thisReg))
            fb.emit(Insn.abc(CH_OP_MOVE, a: gBase &+ 3, b: keyReg))
            fb.emit(Insn.abc(CH_OP_CALL, a: oldReg, b: gBase, c: 3))
            fb.nextReg = superBaseReg &+ 1
            emitUpdate()
            let tmpRet = try fb.allocReg()
            let sBase = try fb.allocContiguous(6)
            try emitExpr(.identifier("__ch_super_set_base"), into: sBase, fb: fb)
            fb.emit(Insn.abc(CH_OP_MOVE, a: sBase &+ 1, b: superBaseReg))
            fb.emit(Insn.abc(CH_OP_MOVE, a: sBase &+ 2, b: thisReg))
            fb.emit(Insn.abc(CH_OP_MOVE, a: sBase &+ 3, b: keyReg))
            fb.emit(Insn.abc(CH_OP_MOVE, a: sBase &+ 4, b: newReg))
            fb.emit(Insn.abc(CH_OP_LOAD_IMM, a: sBase &+ 5, b: fb.isStrict ? 3 : 2))
            fb.emit(Insn.abc(CH_OP_CALL, a: tmpRet, b: sBase, c: 5))
        case .identifier(let name) where fb.needsWithLookup(name):
            let minDepth = fb.withMinDepth(for: name)!
            let objReg = try fb.allocReg()
            try emitWithFind(name: name, minDepth: minDepth, into: objReg, fb: fb)
            let jFallback1 = fb.emit(Insn.asbx(CH_OP_JMP_FALSE, a: objReg, sbx: 0))
            try emitWithGet(objReg: objReg, name: name, into: oldReg, fb: fb)
            let jAfterGet = fb.emit(Insn.asbx(CH_OP_JMP, a: 0, sbx: 0))
            fb.patchJump(at: jFallback1, target: fb.code.count)
            try emitPlainIdentifierLoad(name, into: oldReg, fb: fb, savedReg: fb.nextReg)
            fb.patchJump(at: jAfterGet, target: fb.code.count)
            emitUpdate()
            let jFallback2 = fb.emit(Insn.asbx(CH_OP_JMP_FALSE, a: objReg, sbx: 0))
            try emitWithSet(objReg: objReg, name: name, valReg: newReg, fb: fb)
            let jAfterSet = fb.emit(Insn.asbx(CH_OP_JMP, a: 0, sbx: 0))
            fb.patchJump(at: jFallback2, target: fb.code.count)
            try emitStore(target: target, valueReg: newReg, fb: fb, skipWithLookup: true)
            fb.patchJump(at: jAfterSet, target: fb.code.count)
        default:
            try emitExpr(target, into: oldReg, fb: fb)
            emitUpdate()
            try emitStore(target: target, valueReg: newReg, fb: fb)
        }
        let resultReg = isPrefix ? newReg : oldReg
        if !resultUnused && dst != resultReg {
            fb.emit(Insn.abc(CH_OP_MOVE, a: dst, b: resultReg))
        }
        fb.nextReg = savedReg
    }

    func emitStore(target: Expr, valueReg: UInt8, fb: FuncBuilder, allowConstInit: Bool = false, skipEvarLookup: Bool = false, skipWithLookup: Bool = false) throws {
        let savedReg = fb.nextReg
        switch target {
        case .identifier(let name):
            if fb.isStrict && !name.hasPrefix("__ch_") && (name == "eval" || name == "arguments") {
                throw CompileError.codegenError("SyntaxError: Assignment to eval or arguments is not allowed in strict mode")
            }
            if !skipWithLookup, let minDepth = fb.withMinDepth(for: name) {
                let objReg = try fb.allocReg()
                try emitWithFind(name: name, minDepth: minDepth, into: objReg, fb: fb)
                let jFallback = fb.emit(Insn.asbx(CH_OP_JMP_FALSE, a: objReg, sbx: 0))
                try emitWithSet(objReg: objReg, name: name, valReg: valueReg, fb: fb)
                let jDone = fb.emit(Insn.asbx(CH_OP_JMP, a: 0, sbx: 0))
                fb.patchJump(at: jFallback, target: fb.code.count)
                try emitStore(target: target, valueReg: valueReg, fb: fb, allowConstInit: allowConstInit, skipEvarLookup: skipEvarLookup, skipWithLookup: true)
                fb.patchJump(at: jDone, target: fb.code.count)
                fb.nextReg = savedReg
                return
            }
            func emitStaticOrGlobalStore() throws {
                if let local = fb.lookupLocal(name) {
                    if local.isUninitialized {
                        let tmp = try fb.allocReg()
                        try emitExpr(.call(.identifier("__ch_tdz_err"), [.string(name)]), into: tmp, fb: fb)
                        return
                    }
                    if local.isConst && !allowConstInit {
                        if local.isSelfFnName && !fb.isStrict {
                            return
                        }
                        let errReg = try fb.allocReg()
                        try emitExpr(.newExpr(.identifier("TypeError"), [.string("Assignment to constant variable.")]), into: errReg, fb: fb)
                        fb.emit(Insn.abc(CH_OP_THROW, a: errReg))
                        return
                    }
                    try emitStoreLocal(local, from: valueReg, checkTdz: !allowConstInit && local.declKind.isLexical, fb: fb)
                } else if let uv = fb.resolveUpvalue(name) {
                    try checkOperands(fb)
                    if uv.isConst && !allowConstInit {
                        if uv.isSelfFnName && !fb.isStrict {
                            return
                        }
                        let errReg = try fb.allocReg()
                        if uv.isBoxed {
                            // LOAD_CELL throws the ReferenceError for a constant before its declaration.
                            fb.emit(Insn.abc(CH_OP_GET_UPVAL, a: errReg, b: uv.index))
                            fb.emit(Insn.abc(CH_OP_LOAD_CELL, a: errReg, b: errReg))
                        }
                        try emitExpr(.newExpr(.identifier("TypeError"), [.string("Assignment to constant variable.")]), into: errReg, fb: fb)
                        fb.emit(Insn.abc(CH_OP_THROW, a: errReg))
                        return
                    }
                    if uv.isBoxed {
                        let cellReg = try fb.allocReg()
                        fb.emit(Insn.abc(CH_OP_GET_UPVAL, a: cellReg, b: uv.index))
                        fb.emit(Insn.abc(CH_OP_STORE_CELL, a: cellReg, b: valueReg, c: allowConstInit ? 0 : 1))
                    } else {
                        assertionFailure("findCapturedNames did not find a write of '\(name)'")
                    }
                } else if fb.hasEnclosingDirectEval && !name.hasPrefix("__ch_") && !name.hasPrefix("$ch_") {
                    let tmpRet = try fb.allocReg()
                    let base = try fb.allocContiguous(5)
                    try emitExpr(.identifier("__ch_eval_set"), into: base, fb: fb)
                    try emitExpr(.identifier("__ch_eval_env"), into: base &+ 1, fb: fb)
                    try emitExpr(.string(name), into: base &+ 2, fb: fb)
                    fb.emit(Insn.abc(CH_OP_MOVE, a: base &+ 3, b: valueReg))
                    fb.emit(Insn.abc(CH_OP_LOAD_IMM, a: base &+ 4, b: fb.isStrict ? 3 : 2))
                    fb.emit(Insn.abc(CH_OP_CALL, a: tmpRet, b: base, c: 4))
                } else if fb.isTopLevel && fb.topLevelTdzNames.contains(name) {
                    let tmp = try fb.allocReg()
                    try emitExpr(.call(.identifier("__ch_tdz_err"), [.string(name)]), into: tmp, fb: fb)
                    return
                } else {
                    if !allowConstInit && fb.isTopLevelConst(name) {
                        let errReg = try fb.allocReg()
                        try emitExpr(.newExpr(.identifier("TypeError"), [.string("Assignment to constant variable.")]), into: errReg, fb: fb)
                        fb.emit(Insn.abc(CH_OP_THROW, a: errReg))
                        return
                    }
                    let atom = internAtom(name)
                    let ic = fb.allocIC()
                    fb.emit(Insn.abc(CH_OP_SET_GLOBAL, a: valueReg))
                    fb.emit(Insn.propExt(atomId: atom, icIdx: ic))
                }
            }
            if !skipEvarLookup, let minEvar = fb.evarMinDepth(for: name) {
                let evReg = try fb.allocReg()
                try emitEvarFind(name: name, minDepth: minEvar, into: evReg, fb: fb)
                let jFallback = fb.emit(Insn.asbx(CH_OP_JMP_FALSE, a: evReg, sbx: 0))
                let atom = internAtom(name)
                let ic = fb.allocIC()
                fb.emit(Insn.abc(CH_OP_SET_PROP, a: evReg, b: valueReg))
                fb.emit(Insn.propExt(atomId: atom, icIdx: ic))
                let jDone = fb.emit(Insn.asbx(CH_OP_JMP, a: 0, sbx: 0))
                fb.patchJump(at: jFallback, target: fb.code.count)
                try emitStaticOrGlobalStore()
                fb.patchJump(at: jDone, target: fb.code.count)
            } else {
                try emitStaticOrGlobalStore()
            }
        case .member(let obj, let prop):
            let objReg = try fb.allocReg()
            try emitExpr(obj, into: objReg, fb: fb)
            let atom = internAtom(prop)
            let ic = fb.allocIC()
            fb.emit(Insn.abc(CH_OP_SET_PROP, a: objReg, b: valueReg))
            fb.emit(Insn.propExt(atomId: atom, icIdx: ic))
        case .privateMember(let obj, let pName):
            let objReg = try fb.allocReg()
            try emitExpr(obj, into: objReg, fb: fb)
            try emitPrivateWrite(pName, object: objReg, value: valueReg, fb: fb)
        case .superMember(let prop):
            guard let homeObj = fb.homeObjectExpr else {
                throw CompileError.codegenError("'super' property store used outside class/method")
            }
            let thisReg = try fb.allocReg()
            try emitExpr(.this, into: thisReg, fb: fb)
            let tmpRet = try fb.allocReg()
            let base = try fb.allocContiguous(6)
            try emitExpr(.identifier("__ch_super_set"), into: base, fb: fb)
            try emitExpr(homeObj, into: base &+ 1, fb: fb)
            fb.emit(Insn.abc(CH_OP_MOVE, a: base &+ 2, b: thisReg))
            try emitExpr(.string(prop), into: base &+ 3, fb: fb)
            fb.emit(Insn.abc(CH_OP_MOVE, a: base &+ 4, b: valueReg))
            fb.emit(Insn.abc(CH_OP_LOAD_IMM, a: base &+ 5, b: fb.isStrict ? 3 : 2))
            fb.emit(Insn.abc(CH_OP_CALL, a: tmpRet, b: base, c: 5))
        case .superIndex(let idx):
            guard let homeObj = fb.homeObjectExpr else {
                throw CompileError.codegenError("'super' property store used outside class/method")
            }
            let thisReg = try fb.allocReg()
            try emitExpr(.this, into: thisReg, fb: fb)
            let idxReg = try fb.allocReg()
            try emitExpr(idx, into: idxReg, fb: fb)
            let tmpRet = try fb.allocReg()
            let base = try fb.allocContiguous(6)
            try emitExpr(.identifier("__ch_super_set"), into: base, fb: fb)
            try emitExpr(homeObj, into: base &+ 1, fb: fb)
            fb.emit(Insn.abc(CH_OP_MOVE, a: base &+ 2, b: thisReg))
            fb.emit(Insn.abc(CH_OP_MOVE, a: base &+ 3, b: idxReg))
            fb.emit(Insn.abc(CH_OP_MOVE, a: base &+ 4, b: valueReg))
            fb.emit(Insn.abc(CH_OP_LOAD_IMM, a: base &+ 5, b: fb.isStrict ? 3 : 2))
            fb.emit(Insn.abc(CH_OP_CALL, a: tmpRet, b: base, c: 5))
        case .index(let obj, let idx):
            let objReg = try fb.allocReg()
            let idxReg = try fb.allocReg()
            try emitExpr(obj, into: objReg, fb: fb)
            try emitExpr(idx, into: idxReg, fb: fb)
            fb.emit(Insn.abc(CH_OP_SET_ELEM, a: objReg, b: idxReg, c: valueReg))
        case .array(let elems):
            // ES6 IteratorDestructuringAssignmentEvaluation for assignment `[a, , b = 1, ...rest] = rhs`
            let iterReg = try fb.allocReg()
            let endJump = try emitPlainArrayAssignment(elems, valueReg: valueReg, arrayReg: iterReg, fb: fb)
            defer { if let endJump { fb.patchJump(at: endJump, target: fb.code.count) } }
            let getIterBase = try fb.allocContiguous(2)
            try emitExpr(.identifier("__ch_get_iter"), into: getIterBase, fb: fb)
            fb.emit(Insn.abc(CH_OP_MOVE, a: getIterBase &+ 1, b: valueReg))
            fb.emit(Insn.abc(CH_OP_CALL, a: iterReg, b: getIterBase, c: 1))
            fb.nextReg = iterReg &+ 1

            let nextFnReg = try fb.allocReg()
            let nextAtom = internAtom("next")
            let icNext = fb.allocIC()
            fb.emit(Insn.abc(CH_OP_GET_PROP, a: nextFnReg, b: iterReg))
            fb.emit(Insn.propExt(atomId: nextAtom, icIdx: icNext))

            let stepHelperReg = try fb.allocReg()
            try emitExpr(.identifier("__ch_iter_step"), into: stepHelperReg, fb: fb)
            let doneReg = try fb.allocReg()
            fb.emit(Insn.abc(CH_OP_LOAD_IMM, a: doneReg, b: 2)) // false
            let itemReg = try fb.allocReg()
            let stepReg = try fb.allocReg()
            let excReg = try fb.allocReg()

            let enterTryPc = fb.emit(Insn.asbx(CH_OP_ENTER_TRY, a: excReg, sbx: 0))
            fb.pushTry(pendingIter: (iterReg, doneReg))

            let doneAtom = internAtom("done")
            let valAtom = internAtom("value")
            let stepRestoreReg = excReg &+ 1

            enum PreEvalTarget {
                case member(objReg: UInt8, prop: String)
                case index(objReg: UInt8, idxReg: UInt8)
                case priv(objReg: UInt8, name: String)
                case plain(Expr)
            }
            func preEvalAssignTarget(_ tgt: Expr) throws -> PreEvalTarget {
                switch tgt {
                case .member(let o, let p):
                    let oReg = try fb.allocReg()
                    try emitExpr(o, into: oReg, fb: fb)
                    return .member(objReg: oReg, prop: p)
                case .index(let o, let k):
                    let oReg = try fb.allocReg()
                    try emitExpr(o, into: oReg, fb: fb)
                    let kReg = try fb.allocReg()
                    try emitExpr(k, into: kReg, fb: fb)
                    return .index(objReg: oReg, idxReg: kReg)
                case .privateMember(let o, let pName):
                    let oReg = try fb.allocReg()
                    try emitExpr(o, into: oReg, fb: fb)
                    return .priv(objReg: oReg, name: pName)
                default:
                    return .plain(tgt)
                }
            }
            func storePreEvalTarget(_ pt: PreEvalTarget, from valReg: UInt8) throws {
                switch pt {
                case .member(let oReg, let prop):
                    let atom = internAtom(prop)
                    let ic = fb.allocIC()
                    fb.emit(Insn.abc(CH_OP_SET_PROP, a: oReg, b: valReg))
                    fb.emit(Insn.propExt(atomId: atom, icIdx: ic))
                case .index(let oReg, let kReg):
                    fb.emit(Insn.abc(CH_OP_SET_ELEM, a: oReg, b: kReg, c: valReg))
                case .priv(let oReg, let pName):
                    try emitPrivateWrite(pName, object: oReg, value: valReg, fb: fb)
                case .plain(let expr):
                    try emitStore(target: expr, valueReg: valReg, fb: fb)
                }
            }

            for el in elems {
                if case .spread(let restTarget) = el {
                    let preTarget = try preEvalAssignTarget(restTarget)
                    let restArrReg = try fb.allocReg()
                    fb.emit(Insn.abc(CH_OP_NEW_ARRAY, a: restArrReg, b: 0))
                    let loopTop = fb.code.count
                    let jDoneLoop = fb.emit(Insn.asbx(CH_OP_JMP_TRUE, a: doneReg, sbx: 0))
                    fb.emit(Insn.abc(CH_OP_LOAD_IMM, a: doneReg, b: 3)) // true during the step, also when `value` throws
                    let cBase = try fb.allocContiguous(3)
                    fb.emit(Insn.abc(CH_OP_MOVE, a: cBase, b: stepHelperReg))
                    fb.emit(Insn.abc(CH_OP_MOVE, a: cBase &+ 1, b: iterReg))
                    fb.emit(Insn.abc(CH_OP_MOVE, a: cBase &+ 2, b: nextFnReg))
                    fb.emit(Insn.abc(CH_OP_CALL, a: stepReg, b: cBase, c: 2))
                    fb.nextReg = restArrReg &+ 1
                    let dFlag = try fb.allocReg()
                    let icD = fb.allocIC()
                    fb.emit(Insn.abc(CH_OP_GET_PROP, a: dFlag, b: stepReg))
                    fb.emit(Insn.propExt(atomId: doneAtom, icIdx: icD))
                    let jBreak = fb.emit(Insn.asbx(CH_OP_JMP_TRUE, a: dFlag, sbx: 0))
                    let icV = fb.allocIC()
                    fb.emit(Insn.abc(CH_OP_GET_PROP, a: itemReg, b: stepReg))
                    fb.emit(Insn.propExt(atomId: valAtom, icIdx: icV))
                    fb.emit(Insn.abc(CH_OP_LOAD_IMM, a: doneReg, b: 2)) // false
                    fb.emit(Insn.abc(CH_OP_ARRAY_PUSH, a: restArrReg, b: itemReg))
                    let jBack = fb.emit(Insn.asbx(CH_OP_JMP, a: 0, sbx: 0))
                    fb.patchJump(at: jBack, target: loopTop)
                    let afterRestLoop = fb.code.count
                    fb.patchJump(at: jDoneLoop, target: afterRestLoop)
                    fb.patchJump(at: jBreak, target: afterRestLoop)
                    fb.nextReg = restArrReg &+ 1
                    try storePreEvalTarget(preTarget, from: restArrReg)
                    fb.nextReg = stepRestoreReg
                    break
                }
                let subT: Expr?
                let defExpr: Expr?
                if case .hole = el {
                    subT = nil; defExpr = nil
                } else if case .assign(let st, .assign, let df) = el {
                    subT = st; defExpr = df
                } else {
                    subT = el; defExpr = nil
                }
                // ES 13.15.5.5: evaluate DestructuringAssignmentTarget ref BEFORE IteratorStep
                let preTarget: PreEvalTarget? = try subT.map { try preEvalAssignTarget($0) }
                let afterPreReg = fb.nextReg
                // Advance iterator (including for elisions!)
                fb.emit(Insn.abc(CH_OP_LOAD_IMM, a: itemReg, b: 0)) // undefined
                let jSkipStep = fb.emit(Insn.asbx(CH_OP_JMP_TRUE, a: doneReg, sbx: 0))
                fb.emit(Insn.abc(CH_OP_LOAD_IMM, a: doneReg, b: 3)) // true during the step, also when `value` throws
                let cBase = try fb.allocContiguous(3)
                fb.emit(Insn.abc(CH_OP_MOVE, a: cBase, b: stepHelperReg))
                fb.emit(Insn.abc(CH_OP_MOVE, a: cBase &+ 1, b: iterReg))
                fb.emit(Insn.abc(CH_OP_MOVE, a: cBase &+ 2, b: nextFnReg))
                fb.emit(Insn.abc(CH_OP_CALL, a: stepReg, b: cBase, c: 2))
                fb.nextReg = afterPreReg
                let dFlag = try fb.allocReg()
                let icD = fb.allocIC()
                fb.emit(Insn.abc(CH_OP_GET_PROP, a: dFlag, b: stepReg))
                fb.emit(Insn.propExt(atomId: doneAtom, icIdx: icD))
                let jStepDone = fb.emit(Insn.asbx(CH_OP_JMP_TRUE, a: dFlag, sbx: 0))
                if preTarget != nil { // a hole does not read `value`
                    let icV = fb.allocIC()
                    fb.emit(Insn.abc(CH_OP_GET_PROP, a: itemReg, b: stepReg))
                    fb.emit(Insn.propExt(atomId: valAtom, icIdx: icV))
                }
                fb.emit(Insn.abc(CH_OP_LOAD_IMM, a: doneReg, b: 2)) // false
                let afterStep = fb.code.count
                fb.patchJump(at: jSkipStep, target: afterStep)
                fb.patchJump(at: jStepDone, target: afterStep)
                fb.nextReg = afterPreReg

                if let preTarget {
                    if let defExpr {
                        let undefReg = try fb.allocReg()
                        let cmpReg = try fb.allocReg()
                        fb.emit(Insn.abc(CH_OP_LOAD_IMM, a: undefReg, b: 0))
                        fb.emit(Insn.abc(CH_OP_STRICT_EQ, a: cmpReg, b: itemReg, c: undefReg))
                        let jSkip = fb.emit(Insn.asbx(CH_OP_JMP_FALSE, a: cmpReg, sbx: 0))
                        try emitExpr(defExpr, into: itemReg, fb: fb)
                        fb.patchJump(at: jSkip, target: fb.code.count)
                        fb.nextReg = afterPreReg
                    }
                    try storePreEvalTarget(preTarget, from: itemReg)
                }
                fb.nextReg = stepRestoreReg
            }

            fb.tryStack.removeLast()
            fb.emit(Insn.abc(CH_OP_LEAVE_TRY))
            let jAfterCatch = fb.emit(Insn.asbx(CH_OP_JMP, a: 0, sbx: 0))

            // Exception handler: IteratorClose quietly if !done, then rethrow
            fb.patchJump(at: enterTryPc, target: fb.code.count)
            let jSkipCloseCatch = fb.emit(Insn.asbx(CH_OP_JMP_TRUE, a: doneReg, sbx: 0))
            let cqBase = try fb.allocContiguous(2)
            try emitExpr(.identifier("__ch_iter_close_quiet"), into: cqBase, fb: fb)
            fb.emit(Insn.abc(CH_OP_MOVE, a: cqBase &+ 1, b: iterReg))
            let cqTmp = try fb.allocReg()
            fb.emit(Insn.abc(CH_OP_CALL, a: cqTmp, b: cqBase, c: 1))
            fb.patchJump(at: jSkipCloseCatch, target: fb.code.count)
            fb.emit(Insn.abc(CH_OP_THROW, a: excReg))

            // Normal completion: IteratorClose if !done
            fb.patchJump(at: jAfterCatch, target: fb.code.count)
            fb.nextReg = stepRestoreReg
            let jSkipCloseNorm = fb.emit(Insn.asbx(CH_OP_JMP_TRUE, a: doneReg, sbx: 0))
            let cnBase = try fb.allocContiguous(2)
            try emitExpr(.identifier("__ch_iter_close"), into: cnBase, fb: fb)
            fb.emit(Insn.abc(CH_OP_MOVE, a: cnBase &+ 1, b: iterReg))
            let cnTmp = try fb.allocReg()
            fb.emit(Insn.abc(CH_OP_CALL, a: cnTmp, b: cnBase, c: 1))
            fb.patchJump(at: jSkipCloseNorm, target: fb.code.count)
        case .object(let entries):
            let srcReg = try fb.allocReg()
            try emitRequireObjectCoercible(valueReg: valueReg, into: srcReg, fb: fb)
            fb.nextReg = srcReg &+ 1
            let itemReg = try fb.allocReg()
            for (k, t) in entries {
                let subT: Expr
                let defExpr: Expr?
                if case .assign(let st, .assign, let df) = t {
                    subT = st; defExpr = df
                } else {
                    subT = t; defExpr = nil
                }
                let preObjReg: UInt8?
                let preIdxReg: UInt8?
                let preProp: String?
                let prePrivName: String?
                switch subT {
                case .member(let o, let p):
                    let oReg = try fb.allocReg()
                    try emitExpr(o, into: oReg, fb: fb)
                    preObjReg = oReg; preIdxReg = nil; preProp = p; prePrivName = nil
                case .index(let o, let idx):
                    let oReg = try fb.allocReg()
                    try emitExpr(o, into: oReg, fb: fb)
                    let iReg = try fb.allocReg()
                    try emitExpr(idx, into: iReg, fb: fb)
                    preObjReg = oReg; preIdxReg = iReg; preProp = nil; prePrivName = nil
                case .privateMember(let o, let pName):
                    let oReg = try fb.allocReg()
                    try emitExpr(o, into: oReg, fb: fb)
                    preObjReg = oReg; preIdxReg = nil; preProp = nil; prePrivName = pName
                default:
                    preObjReg = nil; preIdxReg = nil; preProp = nil; prePrivName = nil
                }
                let afterPreReg = fb.nextReg
                let atom = internAtom(k)
                let ic = fb.allocIC()
                fb.emit(Insn.abc(CH_OP_GET_PROP, a: itemReg, b: srcReg))
                fb.emit(Insn.propExt(atomId: atom, icIdx: ic))
                if let defExpr {
                    let undefReg = try fb.allocReg()
                    let cmpReg = try fb.allocReg()
                    fb.emit(Insn.abc(CH_OP_LOAD_IMM, a: undefReg, b: 0))
                    fb.emit(Insn.abc(CH_OP_STRICT_EQ, a: cmpReg, b: itemReg, c: undefReg))
                    let jSkip = fb.emit(Insn.asbx(CH_OP_JMP_FALSE, a: cmpReg, sbx: 0))
                    try emitExpr(defExpr, into: itemReg, fb: fb)
                    fb.patchJump(at: jSkip, target: fb.code.count)
                    fb.nextReg = afterPreReg
                }
                if let oReg = preObjReg, let prop = preProp {
                    let pAtom = internAtom(prop)
                    let pIc = fb.allocIC()
                    fb.emit(Insn.abc(CH_OP_SET_PROP, a: oReg, b: itemReg))
                    fb.emit(Insn.propExt(atomId: pAtom, icIdx: pIc))
                } else if let oReg = preObjReg, let iReg = preIdxReg {
                    fb.emit(Insn.abc(CH_OP_SET_ELEM, a: oReg, b: iReg, c: itemReg))
                } else if let oReg = preObjReg, let pName = prePrivName {
                    try emitPrivateWrite(pName, object: oReg, value: itemReg, fb: fb)
                } else {
                    try emitStore(target: subT, valueReg: itemReg, fb: fb)
                }
                fb.nextReg = itemReg &+ 1
            }
        case .objectRich(let items):
            let srcReg = try fb.allocReg()
            try emitRequireObjectCoercible(valueReg: valueReg, into: srcReg, fb: fb)
            fb.nextReg = srcReg &+ 1
            let hasRest = items.contains { if case .spread = $0 { return true }; return false }
            let excludedArrReg: UInt8?
            if hasRest {
                let er = try fb.allocReg()
                fb.emit(Insn.abc(CH_OP_NEW_ARRAY, a: er, b: 4, c: UInt8(CH_ELEM_PACKED_SV)))
                excludedArrReg = er
            } else {
                excludedArrReg = nil
            }
            let itemReg = try fb.allocReg()
            func emitKeyedStore(t: Expr, fetchIntoItem: () throws -> Void) throws {
                let subT: Expr
                let defExpr: Expr?
                if case .assign(let st, .assign, let df) = t {
                    subT = st; defExpr = df
                } else {
                    subT = t; defExpr = nil
                }
                let preObjReg: UInt8?
                let preIdxReg: UInt8?
                let preProp: String?
                let prePrivName: String?
                switch subT {
                case .member(let o, let p):
                    let oReg = try fb.allocReg()
                    try emitExpr(o, into: oReg, fb: fb)
                    preObjReg = oReg; preIdxReg = nil; preProp = p; prePrivName = nil
                case .index(let o, let idx):
                    let oReg = try fb.allocReg()
                    try emitExpr(o, into: oReg, fb: fb)
                    let iReg = try fb.allocReg()
                    try emitExpr(idx, into: iReg, fb: fb)
                    preObjReg = oReg; preIdxReg = iReg; preProp = nil; prePrivName = nil
                case .privateMember(let o, let pName):
                    let oReg = try fb.allocReg()
                    try emitExpr(o, into: oReg, fb: fb)
                    preObjReg = oReg; preIdxReg = nil; preProp = nil; prePrivName = pName
                default:
                    preObjReg = nil; preIdxReg = nil; preProp = nil; prePrivName = nil
                }
                let afterPreReg = fb.nextReg
                try fetchIntoItem()
                if let defExpr {
                    let undefReg = try fb.allocReg()
                    let cmpReg = try fb.allocReg()
                    fb.emit(Insn.abc(CH_OP_LOAD_IMM, a: undefReg, b: 0))
                    fb.emit(Insn.abc(CH_OP_STRICT_EQ, a: cmpReg, b: itemReg, c: undefReg))
                    let jSkip = fb.emit(Insn.asbx(CH_OP_JMP_FALSE, a: cmpReg, sbx: 0))
                    try emitExpr(defExpr, into: itemReg, fb: fb)
                    fb.patchJump(at: jSkip, target: fb.code.count)
                    fb.nextReg = afterPreReg
                }
                if let oReg = preObjReg, let prop = preProp {
                    let pAtom = internAtom(prop)
                    let pIc = fb.allocIC()
                    fb.emit(Insn.abc(CH_OP_SET_PROP, a: oReg, b: itemReg))
                    fb.emit(Insn.propExt(atomId: pAtom, icIdx: pIc))
                } else if let oReg = preObjReg, let iReg = preIdxReg {
                    fb.emit(Insn.abc(CH_OP_SET_ELEM, a: oReg, b: iReg, c: itemReg))
                } else if let oReg = preObjReg, let pName = prePrivName {
                    try emitPrivateWrite(pName, object: oReg, value: itemReg, fb: fb)
                } else {
                    try emitStore(target: subT, valueReg: itemReg, fb: fb)
                }
                fb.nextReg = itemReg &+ 1
            }
            func emitObjDestructStatic(k: String, t: Expr) throws {
                if let er = excludedArrReg {
                    let kTmp = try fb.allocReg()
                    try emitExpr(.string(k), into: kTmp, fb: fb)
                    fb.emit(Insn.abc(CH_OP_ARRAY_PUSH, a: er, b: kTmp))
                    fb.nextReg = itemReg &+ 1
                }
                try emitKeyedStore(t: t) {
                    let atom = internAtom(k)
                    let ic = fb.allocIC()
                    fb.emit(Insn.abc(CH_OP_GET_PROP, a: itemReg, b: srcReg))
                    fb.emit(Insn.propExt(atomId: atom, icIdx: ic))
                }
            }
            for item in items {
                switch item {
                case .staticProp(let k, let t):
                    try emitObjDestructStatic(k: k, t: t)
                case .setProto(let t):
                    try emitObjDestructStatic(k: "__proto__", t: t)
                case .computedProp(let ke, let t):
                    let keyReg = try fb.allocReg()
                    try emitExpr(ke, into: keyReg, fb: fb)
                    try emitToPropKey(from: keyReg, expr: ke, into: keyReg, fb: fb)
                    if let er = excludedArrReg {
                        fb.emit(Insn.abc(CH_OP_ARRAY_PUSH, a: er, b: keyReg))
                    }
                    try emitKeyedStore(t: t) {
                        fb.emit(Insn.abc(CH_OP_GET_ELEM, a: itemReg, b: srcReg, c: keyReg))
                    }
                    fb.nextReg = itemReg &+ 1
                case .spread(let restTarget):
                    let base = try fb.allocContiguous(3)
                    try emitExpr(.identifier("__ch_obj_rest"), into: base, fb: fb)
                    fb.emit(Insn.abc(CH_OP_MOVE, a: base &+ 1, b: srcReg))
                    fb.emit(Insn.abc(CH_OP_MOVE, a: base &+ 2, b: excludedArrReg!))
                    fb.emit(Insn.abc(CH_OP_CALL, a: itemReg, b: base, c: 2))
                    fb.nextReg = itemReg &+ 1
                    try emitStore(target: restTarget, valueReg: itemReg, fb: fb)
                case .getter, .setter:
                    throw CompileError.codegenError("Invalid assignment target")
                }
            }
        default:
            throw CompileError.codegenError("Invalid assignment target")
        }
        fb.nextReg = savedReg
    }
}
