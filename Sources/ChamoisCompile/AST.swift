import Foundation

public enum BinaryOp: Equatable, Sendable {
    case add, sub, mul, div, mod
    case bitAnd, bitOr, bitXor, shl, shr, ushr
    case lt, le, gt, ge, eq, neq, strictEq, strictNeq, instanceOf
    case logicalAnd, logicalOr, nullish
}

public enum UnaryOp: Equatable, Sendable {
    case neg, not, typeOf
}

public enum AssignOp: Equatable, Sendable {
    case assign, addAssign, subAssign, mulAssign, divAssign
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
    case unary(UnaryOp, Expr)
    case binary(BinaryOp, Expr, Expr)
    case ternary(Expr, Expr, Expr)
    case assign(Expr, AssignOp, Expr)
    case update(isPrefix: Bool, isIncrement: Bool, target: Expr)
    case member(Expr, String)
    case index(Expr, Expr)
    case call(Expr, [Expr])
    case newExpr(Expr, [Expr])
    case superCall([Expr])
    case functionExpr(name: String?, params: [String], body: [Stmt])
}

public struct ClassMethod: Sendable {
    public let name: String
    public let params: [String]
    public let body: [Stmt]
}

public indirect enum Stmt: Sendable {
    case expr(Expr)
    case varDecl(name: String, initExpr: Expr?)
    case block([Stmt])
    case ifStmt(cond: Expr, thenBranch: Stmt, elseBranch: Stmt?)
    case whileStmt(cond: Expr, body: Stmt)
    case forStmt(initStmt: Stmt?, cond: Expr?, update: Expr?, body: Stmt)
    case breakStmt
    case continueStmt
    case returnStmt(Expr?)
    case throwStmt(Expr)
    case tryCatch(tryBody: [Stmt], catchVar: String?, catchBody: [Stmt])
    case funcDecl(name: String, params: [String], body: [Stmt])
    case classDecl(name: String, superClass: Expr?, constructor: ClassMethod?, methods: [ClassMethod])
}
