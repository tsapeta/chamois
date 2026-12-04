import Foundation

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
    case varKind, letKind, constKind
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

public indirect enum Expr: Sendable {
    case number(Double)
    case bigInt(String)
    case string(String)
    case bool(Bool)
    case null
    case undefined
    case this
    case newTarget
    case identifier(String)
    case array([Expr])
    case object([(String, Expr)])
    case objectRich([ObjectPropItem])
    case spread(Expr)
    case unary(UnaryOp, Expr)
    case awaitExpr(Expr)
    case yieldExpr(Expr?, delegate: Bool)
    case binary(BinaryOp, Expr, Expr)
    case ternary(Expr, Expr, Expr)
    case assign(Expr, AssignOp, Expr)
    case update(isPrefix: Bool, isIncrement: Bool, target: Expr)
    case member(Expr, String)
    case privateMember(Expr, String)
    case privateIn(String, Expr)
    case index(Expr, Expr)
    case optionalChain(base: Expr, ops: [OptionalOp])
    case sequence([Expr])
    case call(Expr, [Expr])
    case newExpr(Expr, [Expr])
    case superCall([Expr])
    case superMember(String)
    case superIndex(Expr)
    case functionExpr(name: String?, params: [String], formalLength: Int? = nil, restParam: String? = nil, body: [Stmt], isArrow: Bool = false)
    case classExpr(name: String?, superClass: Expr?, constructor: ClassMethod?, methods: [ClassMethod], fields: [ClassField] = [], staticBlocks: [[Stmt]] = [])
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

    public init(
        name: String?,
        keyExpr: Expr? = nil,
        isPrivate: Bool = false,
        kind: ClassMemberKind = .method,
        params: [String],
        formalLength: Int? = nil,
        restParam: String? = nil,
        body: [Stmt],
        isStatic: Bool = false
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
    }
}

public struct ClassField: Sendable {
    public let name: String?
    public let keyExpr: Expr?
    public let isPrivate: Bool
    public let isStatic: Bool
    public let initExpr: Expr?

    public init(name: String?, keyExpr: Expr? = nil, isPrivate: Bool = false, isStatic: Bool = false, initExpr: Expr?) {
        self.name = name
        self.keyExpr = keyExpr
        self.isPrivate = isPrivate
        self.isStatic = isStatic
        self.initExpr = initExpr
    }
}

public indirect enum Stmt: Sendable {
    case expr(Expr)
    case varDecl(kind: VarDeclKind = .varKind, name: String, initExpr: Expr?)
    case seq([Stmt])
    case block([Stmt])
    case labeled(label: String, body: Stmt)
    case ifStmt(cond: Expr, thenBranch: Stmt, elseBranch: Stmt?)
    case whileStmt(cond: Expr, body: Stmt)
    case doWhileStmt(body: Stmt, cond: Expr)
    case switchStmt(discriminant: Expr, cases: [SwitchCase])
    case forStmt(initStmt: Stmt?, cond: Expr?, update: Expr?, body: Stmt)
    case forInStmt(isDecl: Bool, declKind: VarDeclKind = .varKind, target: Expr, iterable: Expr, body: Stmt)
    case forOfStmt(isDecl: Bool, declKind: VarDeclKind = .varKind, target: Expr, iterable: Expr, body: Stmt)
    case breakStmt(String? = nil)
    case continueStmt(String? = nil)
    case returnStmt(Expr?)
    case throwStmt(Expr)
    case tryCatch(tryBody: [Stmt], catchVar: String?, catchBody: [Stmt]?, finallyBody: [Stmt]?, keepOuterScope: Bool = false)
    case debuggerStmt
    case funcDecl(name: String, params: [String], formalLength: Int? = nil, restParam: String? = nil, body: [Stmt])
    case classDecl(name: String, superClass: Expr?, constructor: ClassMethod?, methods: [ClassMethod], fields: [ClassField] = [], staticBlocks: [[Stmt]] = [])
}
