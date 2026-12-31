import ChamoisCore

public enum BinaryOp: Equatable, Sendable {
    case add, sub, mul, div, mod, exp
    case bitAnd, bitOr, bitXor, shl, shr, ushr
    case lt, le, gt, ge, eq, neq, strictEq, strictNeq, instanceOf, inOp
    case logicalAnd, logicalOr, nullish
}

public enum UnaryOp: Equatable, Sendable {
    case neg, pos, not, bitNot, typeOf, voidOp, deleteOp
}

public enum AssignOp: Equatable, Sendable {
    case assign, addAssign, subAssign, mulAssign, expAssign, divAssign, modAssign
    case bitAndAssign, bitOrAssign, bitXorAssign, shlAssign, shrAssign, ushrAssign
    case andAssign, orAssign, nullishAssign
}

public enum VarDeclKind: Equatable, Sendable {
    case varKind, letKind, constKind, usingKind, awaitUsingKind

    public var isLexical: Bool {
        self != .varKind
    }

    public var isConstLike: Bool {
        self == .constKind || self == .usingKind || self == .awaitUsingKind
    }

    public var isUsing: Bool {
        self == .usingKind || self == .awaitUsingKind
    }
}

public enum ClassMemberKind: Equatable, Sendable {
    case method, getter, setter
}

public struct SwitchCase: Sendable {
    public let test: Expr? // nil for default
    public let body: [Stmt]
}

public enum ObjectPropItem: Sendable {
    case staticProp(String, Expr)
    case setProto(Expr) // `{ __proto__: expr }`
    case computedProp(Expr, Expr)
    case spread(Expr)
    case getter(Expr, Expr) // keyExpr, fnExpr
    case setter(Expr, Expr) // keyExpr, fnExpr
}

public enum OptionalOp: Sendable {
    case member(String, isOptional: Bool)
    case privateMember(String, isOptional: Bool)
    case index(Expr, isOptional: Bool)
    case call([Expr], isOptional: Bool)
}

public enum Expr: Sendable {
    case number(Double)
    case bigInt(String)
    case string(String)
    case bool(Bool)
    case null
    case undefined
    case hole
    case this
    case newTarget
    case importMeta
    case identifier(String)
    case array([Expr])
    case object([(String, Expr)])
    case objectRich([ObjectPropItem])
    indirect case spread(Expr)
    indirect case unary(UnaryOp, Expr)
    indirect case awaitExpr(Expr)
    indirect case yieldExpr(Expr?, delegate: Bool)
    indirect case binary(BinaryOp, Expr, Expr)
    indirect case ternary(Expr, Expr, Expr)
    indirect case assign(Expr, AssignOp, Expr)
    indirect case update(isPrefix: Bool, isIncrement: Bool, target: Expr)
    indirect case member(Expr, String)
    indirect case privateMember(Expr, String)
    indirect case privateIn(String, Expr)
    indirect case index(Expr, Expr)
    indirect case optionalChain(base: Expr, ops: [OptionalOp])
    case sequence([Expr])
    indirect case call(Expr, [Expr])
    indirect case dynamicImport(specifier: Expr, options: Expr?, phase: String)
    indirect case newExpr(Expr, [Expr])
    case superCall([Expr])
    case superMember(String)
    indirect case superIndex(Expr)
    indirect case functionExpr(name: String?, params: [String], formalLength: Int? = nil, restParam: String? = nil, body: [Stmt], isArrow: Bool = false, isNonConstructor: Bool = false, isMethod: Bool = false, hasExplicitName: Bool = false, hasNonSimpleParams: Bool = false, generatorKind: UInt8 = 0, source: SourceSpan? = nil, typeHints: FunctionTypeHints? = nil)
    indirect case classExpr(name: String?, superClass: Expr?, constructor: ClassMethod?, methods: [ClassMethod], fields: [ClassField] = [], staticBlocks: [[Stmt]] = [], source: SourceSpan? = nil)
}

/// The place of a function or class in the source text, as UTF-8 offsets, for `Function.prototype.toString`.
public struct SourceSpan: Equatable, Sendable {
    public let start: UInt32
    public let end: UInt32
    /// The 1-based position of `start`, or 0 when the parser records no positions.
    public let line: UInt32
    public let column: UInt32
}

public struct ClassMethod: Sendable {
    public let name: String?
    public let keyExpr: Expr?
    public let isPrivate: Bool
    public let kind: ClassMemberKind
    public let params: [String]
    public let formalLength: Int
    public let restParam: String?
    public let body: [Stmt]
    public let isStatic: Bool
    public let hasNonSimpleParams: Bool
    public let generatorKind: UInt8
    public let typeHints: FunctionTypeHints?
    public let source: SourceSpan?

    public init(
        name: String?,
        keyExpr: Expr? = nil,
        isPrivate: Bool = false,
        kind: ClassMemberKind = .method,
        params: [String],
        formalLength: Int? = nil,
        restParam: String? = nil,
        body: [Stmt],
        isStatic: Bool = false,
        hasNonSimpleParams: Bool = false,
        generatorKind: UInt8 = 0,
        typeHints: FunctionTypeHints? = nil,
        source: SourceSpan? = nil
    ) {
        self.name = name
        self.keyExpr = keyExpr
        self.isPrivate = isPrivate
        self.kind = kind
        self.params = params
        self.formalLength = formalLength ?? params.count
        self.restParam = restParam
        self.body = body
        self.isStatic = isStatic
        self.hasNonSimpleParams = hasNonSimpleParams
        self.generatorKind = generatorKind
        self.typeHints = typeHints
        self.source = source
    }
}

public struct ClassField: Sendable {
    public let name: String?
    public let keyExpr: Expr?
    public let isPrivate: Bool
    public let isStatic: Bool
    public let initExpr: Expr?
    public let staticBlockIndex: Int?
    /// The number of methods that come before this field in the class body. Computed names of
    /// fields and methods run in the order of the source text.
    public let methodsBefore: Int
    /// The `Stmt.sourcePos` marker for the code of the field.
    public let position: Stmt?

    public init(name: String?, keyExpr: Expr? = nil, isPrivate: Bool = false, isStatic: Bool = false, initExpr: Expr?, staticBlockIndex: Int? = nil, methodsBefore: Int = 0, position: Stmt? = nil) {
        self.position = position
        self.name = name
        self.keyExpr = keyExpr
        self.isPrivate = isPrivate
        self.isStatic = isStatic
        self.initExpr = initExpr
        self.staticBlockIndex = staticBlockIndex
        self.methodsBefore = methodsBefore
    }
}

public enum Stmt: Sendable {
    indirect case expr(Expr)
    indirect case varDecl(kind: VarDeclKind = .varKind, name: String, initExpr: Expr?)
    case seq([Stmt])
    case block([Stmt])
    indirect case labeled(label: String, body: Stmt)
    indirect case ifStmt(cond: Expr, thenBranch: Stmt, elseBranch: Stmt?)
    indirect case whileStmt(cond: Expr, body: Stmt)
    indirect case doWhileStmt(body: Stmt, cond: Expr)
    indirect case switchStmt(discriminant: Expr, cases: [SwitchCase])
    indirect case forStmt(initStmt: Stmt?, cond: Expr?, update: Expr?, body: Stmt)
    indirect case forInStmt(isDecl: Bool, declKind: VarDeclKind = .varKind, target: Expr, iterable: Expr, body: Stmt)
    indirect case forOfStmt(isDecl: Bool, declKind: VarDeclKind = .varKind, target: Expr, iterable: Expr, body: Stmt)
    indirect case forAwaitOfStmt(isDecl: Bool, declKind: VarDeclKind = .varKind, target: Expr, iterable: Expr, body: Stmt)
    case breakStmt(String? = nil)
    case continueStmt(String? = nil)
    indirect case returnStmt(Expr?)
    indirect case throwStmt(Expr)
    indirect case tryCatch(tryBody: [Stmt], catchVar: String?, catchBody: [Stmt]?, finallyBody: [Stmt]?, keepOuterScope: Bool = false)
    indirect case withStmt(object: Expr, body: Stmt)
    case debuggerStmt
    /// The source position of the statement that follows in the statement list. The parser adds
    /// it and the compiler turns it into a `SourcePositionTable` entry; it emits no code and has
    /// no completion value, like `debuggerStmt`.
    case sourcePos(line: UInt32, col: UInt32)
    /// Placeholder body emitted by the parser when `lazy: true` defers a top-level function body.
    case lazyBody(LazyFunctionDesc)
    indirect case funcDecl(name: String, params: [String], formalLength: Int? = nil, restParam: String? = nil, body: [Stmt], isNonConstructor: Bool = false, hasNonSimpleParams: Bool = false, generatorKind: UInt8 = 0, typeHints: FunctionTypeHints? = nil, source: SourceSpan? = nil)
    indirect case classDecl(name: String, superClass: Expr?, constructor: ClassMethod?, methods: [ClassMethod], fields: [ClassField] = [], staticBlocks: [[Stmt]] = [], source: SourceSpan? = nil)
}
