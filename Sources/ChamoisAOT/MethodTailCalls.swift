import CChamoisABI
import ChamoisCore

/// The arguments that a tail call of a method can have when AOT code reads the method after them.
enum MethodCallArguments {
    /// Arguments that cannot run other code, cannot throw, and do not read a value that the read of the
    /// method can change (a getter or a proxy can run any code). The order makes no difference for them.
    case independent
    /// Also reads of properties and variables, arithmetic, and comparisons. This is correct only for code
    /// that has no effects before it knows that all these steps run no other code (inline leaves).
    case speculative
}

/// Strict code calls a method in return position with `GET_PROP base, base+1`, the arguments, and
/// `TAIL_CALL base, base`. Sloppy code has one `CALL_METHOD` for the same source text. AOT code runs both as
/// normal calls, so this pass gives strict code the form of sloppy code: all optimizations then see one form.
///
/// The `TAIL_CALL` becomes a `CALL_METHOD` with one word, and the `GET_PROP` becomes a `NOP` with two words. The
/// pc of each instruction stays the same. A call that keeps its `TAIL_CALL` gets the name of the method and the
/// property cache of the `GET_PROP` (`methodPc`).
// @ref LLP 0004#tail-calls-of-methods -- the read of the method moves only past arguments that cannot see it
func joinMethodTailCalls(_ insts: inout [DecodedInst], arguments: MethodCallArguments) {
    let tailCall = UInt32(CH_OP_TAIL_CALL.rawValue)
    guard insts.contains(where: { $0.op == tailCall }) else { return }
    // Only jumps from one argument to a later part of the arguments may arrive between the read and the call.
    var jumps: [(from: Int, to: Int)] = []
    var otherTargets: Set<Int> = []
    for ins in insts {
        switch ins.op {
        case UInt32(CH_OP_JMP.rawValue), UInt32(CH_OP_JMP_FALSE.rawValue), UInt32(CH_OP_JMP_TRUE.rawValue):
            jumps.append((ins.pc, ins.pc + ins.len + ins.sbx))
        case UInt32(CH_OP_ENTER_TRY.rawValue):
            otherTargets.insert(ins.pc + ins.len + ins.sbx)
        default:
            otherTargets.formUnion(ins.switchTargets)
        }
    }

    for callIdx in insts.indices where insts[callIdx].op == tailCall && insts[callIdx].a == insts[callIdx].b {
        let call = insts[callIdx]
        let base = call.b
        guard let readIdx = methodRead(insts, callIdx: callIdx, base: base) else { continue }
        let read = insts[readIdx]
        let isClosed = !otherTargets.contains { $0 > read.pc && $0 <= call.pc } && jumps.allSatisfy { jump in
            let startsInside = jump.from > read.pc && jump.from < call.pc
            let endsInside = jump.to > read.pc && jump.to <= call.pc
            return startsInside == endsInside && (!startsInside || jump.to > jump.from)
        }
        guard isClosed else { continue }
        if insts[(readIdx + 1)..<callIdx].allSatisfy({ canRunBeforeRead($0, arguments) && !reads($0, base) }) {
            insts[callIdx] = DecodedInst(
                pc: call.pc, len: call.len, op: UInt32(CH_OP_CALL_METHOD.rawValue),
                a: call.a, b: base + 1, c: call.c, bx: call.bx, sbx: call.sbx,
                extAtom: read.extAtom, extIC: read.extIC, methodPc: read.pc
            )
            insts[readIdx] = DecodedInst(
                pc: read.pc, len: read.len, op: UInt32(CH_OP_NOP.rawValue), a: 0, b: 0, c: 0, bx: 0, sbx: 0,
                extAtom: 0, extIC: 0
            )
        } else {
            insts[callIdx] = DecodedInst(
                pc: call.pc, len: call.len, op: call.op, a: call.a, b: call.b, c: call.c, bx: call.bx, sbx: call.sbx,
                extAtom: read.extAtom, extIC: read.extIC, methodPc: read.pc
            )
        }
    }
}

/// The `GET_PROP base, base+1` before the arguments of the call. Nothing between writes these two registers.
private func methodRead(_ insts: [DecodedInst], callIdx: Int, base: Int) -> Int? {
    var i = callIdx - 1
    while i >= 0 {
        let ins = insts[i]
        if ins.op == UInt32(CH_OP_GET_PROP.rawValue), ins.a == base { return ins.b == base + 1 ? i : nil }
        switch ins.op {
        case UInt32(CH_OP_NOP.rawValue), UInt32(CH_OP_JMP.rawValue),
             UInt32(CH_OP_JMP_FALSE.rawValue), UInt32(CH_OP_JMP_TRUE.rawValue),
             UInt32(CH_OP_SET_PROP.rawValue), UInt32(CH_OP_SET_ELEM.rawValue), UInt32(CH_OP_ARRAY_PUSH.rawValue),
             UInt32(CH_OP_SET_CL_UPVAL.rawValue), UInt32(CH_OP_STORE_CELL.rawValue), UInt32(CH_OP_SET_GLOBAL.rawValue),
             UInt32(CH_OP_SET_PROTO.rawValue):
            break // These do not write the register A.
        case UInt32(CH_OP_RET.rawValue), UInt32(CH_OP_THROW.rawValue), UInt32(CH_OP_ENTER_TRY.rawValue),
             UInt32(CH_OP_LEAVE_TRY.rawValue), UInt32(CH_OP_SWITCH_INT.rawValue), UInt32(CH_OP_SWITCH_STR.rawValue):
            return nil
        default:
            if ins.a == base || ins.a == base + 1 { return nil }
            let keepsOld = ins.op == UInt32(CH_OP_INC_REG.rawValue) || ins.op == UInt32(CH_OP_DEC_REG.rawValue)
            if keepsOld && ins.c == Int(CH_UPDATE_KEEP_OLD) && (ins.b == base || ins.b == base + 1) { return nil }
        }
        i -= 1
    }
    return nil
}

/// The instructions that `canRunBeforeRead` accepts: does one read the register?
private func reads(_ ins: DecodedInst, _ register: Int) -> Bool {
    switch ins.op {
    case UInt32(CH_OP_NOP.rawValue), UInt32(CH_OP_JMP.rawValue),
         UInt32(CH_OP_LOAD_CONST.rawValue), UInt32(CH_OP_LOAD_INT.rawValue), UInt32(CH_OP_LOAD_IMM.rawValue),
         UInt32(CH_OP_LOAD_STR.rawValue), UInt32(CH_OP_LOAD_THIS.rawValue), UInt32(CH_OP_GET_UPVAL.rawValue),
         UInt32(CH_OP_GET_GLOBAL.rawValue), UInt32(CH_OP_NEW_CLOSURE.rawValue), UInt32(CH_OP_NEW_OBJECT.rawValue),
         UInt32(CH_OP_NEW_ARRAY.rawValue), UInt32(CH_OP_NEW_OBJ_BUF.rawValue), UInt32(CH_OP_NEW_ARR_BUF.rawValue):
        return false
    case UInt32(CH_OP_JMP_FALSE.rawValue), UInt32(CH_OP_JMP_TRUE.rawValue):
        return ins.a == register
    case UInt32(CH_OP_SET_CL_UPVAL.rawValue):
        return ins.a == register || ins.c == register
    case UInt32(CH_OP_MOVE.rawValue), UInt32(CH_OP_NOT.rawValue), UInt32(CH_OP_NEG.rawValue),
         UInt32(CH_OP_BIT_NOT.rawValue), UInt32(CH_OP_TYPEOF.rawValue), UInt32(CH_OP_LOAD_CELL.rawValue),
         UInt32(CH_OP_GET_PROP.rawValue), UInt32(CH_OP_GET_LENGTH.rawValue):
        return ins.b == register
    default:
        return ins.b == register || ins.c == register
    }
}

private func canRunBeforeRead(_ ins: DecodedInst, _ arguments: MethodCallArguments) -> Bool {
    switch ins.op {
    case UInt32(CH_OP_NOP.rawValue):
        return ins.a == 0 // Not a marker of the debugger.
    case UInt32(CH_OP_LOAD_CONST.rawValue), UInt32(CH_OP_LOAD_INT.rawValue), UInt32(CH_OP_LOAD_IMM.rawValue),
         UInt32(CH_OP_LOAD_STR.rawValue), UInt32(CH_OP_LOAD_THIS.rawValue), UInt32(CH_OP_MOVE.rawValue),
         UInt32(CH_OP_GET_UPVAL.rawValue), UInt32(CH_OP_NEW_CLOSURE.rawValue), UInt32(CH_OP_SET_CL_UPVAL.rawValue),
         UInt32(CH_OP_NEW_OBJECT.rawValue), UInt32(CH_OP_NEW_ARRAY.rawValue),
         UInt32(CH_OP_NEW_OBJ_BUF.rawValue), UInt32(CH_OP_NEW_ARR_BUF.rawValue),
         UInt32(CH_OP_NOT.rawValue), UInt32(CH_OP_TYPEOF.rawValue),
         UInt32(CH_OP_STRICT_EQ.rawValue), UInt32(CH_OP_STRICT_NEQ.rawValue),
         UInt32(CH_OP_JMP.rawValue), UInt32(CH_OP_JMP_FALSE.rawValue), UInt32(CH_OP_JMP_TRUE.rawValue):
        return true
    case UInt32(CH_OP_LOAD_CELL.rawValue), UInt32(CH_OP_GET_GLOBAL.rawValue), UInt32(CH_OP_GET_PROP.rawValue),
         UInt32(CH_OP_GET_ELEM.rawValue), UInt32(CH_OP_GET_LENGTH.rawValue),
         UInt32(CH_OP_ADD.rawValue), UInt32(CH_OP_SUB.rawValue), UInt32(CH_OP_MUL.rawValue),
         UInt32(CH_OP_DIV.rawValue), UInt32(CH_OP_MOD.rawValue), UInt32(CH_OP_NEG.rawValue),
         UInt32(CH_OP_BIT_NOT.rawValue), UInt32(CH_OP_BIT_AND.rawValue), UInt32(CH_OP_BIT_OR.rawValue),
         UInt32(CH_OP_BIT_XOR.rawValue), UInt32(CH_OP_SHL.rawValue), UInt32(CH_OP_SHR.rawValue),
         UInt32(CH_OP_USHR.rawValue), UInt32(CH_OP_LT.rawValue), UInt32(CH_OP_LE.rawValue),
         UInt32(CH_OP_GT.rawValue), UInt32(CH_OP_GE.rawValue), UInt32(CH_OP_EQ.rawValue), UInt32(CH_OP_NEQ.rawValue):
        return arguments == .speculative
    default:
        return false
    }
}
