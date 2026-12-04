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

public indirect enum Expr: Sendable {
    case number(Double)
    case string(String)
    case bool(Bool)
    case null
    case undefined
    case this
    case identifier(String)
    case array([Expr])
    case object([(String, Expr)])
    case objectRich([ObjectPropItem])
    case spread(Expr)
    case unary(UnaryOp, Expr)
    case binary(BinaryOp, Expr, Expr)
    case ternary(Expr, Expr, Expr)
    case assign(Expr, AssignOp, Expr)
    case update(isPrefix: Bool, isIncrement: Bool, target: Expr)
    case member(Expr, String)
    case index(Expr, Expr)
    case sequence([Expr])
    case call(Expr, [Expr])
    case newExpr(Expr, [Expr])
    case superCall([Expr])
    case functionExpr(name: String?, params: [String], restParam: String? = nil, body: [Stmt], isArrow: Bool = false)
    case classExpr(name: String?, superClass: Expr?, constructor: ClassMethod?, methods: [ClassMethod])
}

public struct ClassMethod: Sendable {
    public let name: String
    public let params: [String]
    public let restParam: String?
    public let body: [Stmt]
    public let isStatic: Bool

    public init(name: String, params: [String], restParam: String? = nil, body: [Stmt], isStatic: Bool = false) {
        self.name = name
        self.params = params
        self.restParam = restParam
        self.body = body
        self.isStatic = isStatic
    }
}

public indirect enum Stmt: Sendable {
    case expr(Expr)
    case varDecl(name: String, initExpr: Expr?)
    case seq([Stmt])
    case block([Stmt])
    case ifStmt(cond: Expr, thenBranch: Stmt, elseBranch: Stmt?)
    case whileStmt(cond: Expr, body: Stmt)
    case doWhileStmt(body: Stmt, cond: Expr)
    case switchStmt(discriminant: Expr, cases: [SwitchCase])
    case forStmt(initStmt: Stmt?, cond: Expr?, update: Expr?, body: Stmt)
    case forInStmt(isDecl: Bool, target: Expr, iterable: Expr, body: Stmt)
    case forOfStmt(isDecl: Bool, target: Expr, iterable: Expr, body: Stmt)
    case breakStmt
    case continueStmt
    case returnStmt(Expr?)
    case throwStmt(Expr)
    case tryCatch(tryBody: [Stmt], catchVar: String?, catchBody: [Stmt]?, finallyBody: [Stmt]?)
    case funcDecl(name: String, params: [String], restParam: String? = nil, body: [Stmt])
    case classDecl(name: String, superClass: Expr?, constructor: ClassMethod?, methods: [ClassMethod])
}
