/// What the compiler must know about the code that calls `eval` (ECMA-262 PerformEval).
public struct EvalCompileContext: Sendable, Hashable {
    public var isDirect: Bool
    public var isStrictCaller: Bool
    public var isGlobalVarEnv: Bool
    public var allowSuperProp: Bool
    public var allowSuperCall: Bool
    public var allowNewTarget: Bool
    public var inClassField: Bool
    public var isDerivedCtor: Bool
    public var forbiddenVarNames: Set<String>
    public var privateNames: Set<String>

    public init(
        isDirect: Bool = false,
        isStrictCaller: Bool = false,
        isGlobalVarEnv: Bool = true,
        allowSuperProp: Bool = false,
        allowSuperCall: Bool = false,
        allowNewTarget: Bool = false,
        inClassField: Bool = false,
        isDerivedCtor: Bool = false,
        forbiddenVarNames: Set<String> = [],
        privateNames: Set<String> = []
    ) {
        self.isDirect = isDirect
        self.isStrictCaller = isStrictCaller
        self.isGlobalVarEnv = isGlobalVarEnv
        self.allowSuperProp = allowSuperProp
        self.allowSuperCall = allowSuperCall
        self.allowNewTarget = allowNewTarget
        self.inClassField = inClassField
        self.isDerivedCtor = isDerivedCtor
        self.forbiddenVarNames = forbiddenVarNames
        self.privateNames = privateNames
    }
}

/// The compiler that a VM uses for `eval` and the `Function` constructors.
///
/// The VM (`ChamoisVM`) runs bytecode and does not depend on the compiler (`ChamoisCompile`), so
/// an app that ships only `.chbc` files links no parser. A host that wants `eval` and `Function`
/// gives the VM a compiler: `JSVM.dynamicCodeCompiler = .javaScript` (from `ChamoisCompile`).
/// The `Chamois` umbrella module, the CLI, and the JSI bridge do this for the VMs that they use.
public struct DynamicCodeCompiler: Sendable {
    /// Compiles a script (the body of a `Function` constructor call).
    public var compileScript: @Sendable (_ source: String, _ moduleName: String) throws -> BytecodeModule
    /// Compiles the source of a direct or indirect `eval` call.
    public var compileEval: @Sendable (_ source: String, _ moduleName: String, _ context: EvalCompileContext) throws -> BytecodeModule
    /// Compiles a single deferred top-level function on first invocation (`JSCompiler.compile(..., lazy: true)`).
    public var compileLazyFunction: (@Sendable (_ source: String, _ desc: LazyFunctionDesc, _ name: String, _ moduleName: String) throws -> BytecodeModule)?

    public init(
        compileScript: @escaping @Sendable (_ source: String, _ moduleName: String) throws -> BytecodeModule,
        compileEval: @escaping @Sendable (_ source: String, _ moduleName: String, _ context: EvalCompileContext) throws -> BytecodeModule,
        compileLazyFunction: (@Sendable (_ source: String, _ desc: LazyFunctionDesc, _ name: String, _ moduleName: String) throws -> BytecodeModule)? = nil
    ) {
        self.compileScript = compileScript
        self.compileEval = compileEval
        self.compileLazyFunction = compileLazyFunction
    }
}
