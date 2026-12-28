import CChamoisABI
import Chamois
import Foundation

/// Disassembles a compiled `BytecodeModule` into a readable, colorized listing for `.bc`.
enum REPLBytecodeDisassembler {
    static func disassemble(_ module: BytecodeModule, useColor: Bool) -> String {
        func c(_ code: String, _ text: String) -> String {
            useColor ? "\u{1B}[\(code)m\(text)\u{1B}[0m" : text
        }

        var lines: [String] = []
        lines.append(
            c("1;33", "BytecodeModule")
            + c("90", " (\(module.functions.count) fn, \(module.strings.count) strings, \(module.atoms.count) atoms)")
        )

        for (fnIdx, fn) in module.functions.enumerated() {
            let fnName = fn.name.isEmpty ? "<anonymous>" : fn.name
            var flags: [String] = []
            if fn.isStrict { flags.append("strict") }
            if fn.isClassConstructor { flags.append("class") }
            if fn.isDerivedConstructor { flags.append("derived") }
            if fn.generatorKind == 1 { flags.append("gen*") }
            else if fn.generatorKind == 2 { flags.append("async gen*") }
            let flagStr = flags.isEmpty ? "" : " [\(flags.joined(separator: ", "))]"
            var typeStr = ""
            if !fn.paramTypeHints.isEmpty || fn.returnTypeHint != .any {
                let ps = fn.paramTypeHints.map(typeHintName).joined(separator: ", ")
                typeStr = " : (\(ps)) -> \(typeHintName(fn.returnTypeHint))"
            }

            lines.append("")
            lines.append(
                c("1;36", "fn #\(fnIdx) \(fnName)")
                + c("36", typeStr)
                + c("90", " (regs=\(fn.numRegs), params=\(fn.numParams), upvals=\(fn.numUpvalues), ics=\(fn.numICs))\(flagStr)")
            )

            let code = fn.code
            var pc = 0
            while pc < code.count {
                let startPC = pc
                let w = code[pc]
                let op = w & 0xff
                let a = Int((w >> 8) & 0xff)
                let b = Int((w >> 16) & 0xff)
                let cOp = Int((w >> 24) & 0xff)
                let bx = Int(w >> 16)
                let sbx = Int(Int16(bitPattern: UInt16(w >> 16)))

                let name = opcodeName(op)
                var operand = ""

                switch op {
                case UInt32(CH_OP_NOP.rawValue):
                    operand = a == 0 ? "" : "marker=\(a)"
                case UInt32(CH_OP_LOAD_CONST.rawValue):
                    let valStr = bx < fn.consts.count ? formatDouble(fn.consts[bx]) : "?"
                    operand = "r\(a), \(c("33", valStr)) " + c("90", "; const[\(bx)]")
                case UInt32(CH_OP_LOAD_INT.rawValue):
                    operand = "r\(a), \(c("33", "\(sbx)"))"
                case UInt32(CH_OP_LOAD_IMM.rawValue):
                    let imm: String
                    switch b {
                    case 0: imm = "undefined"
                    case 1: imm = "null"
                    case 2: imm = "false"
                    case 3: imm = "true"
                    case 4: imm = "<empty/TDZ>"
                    default: imm = "imm(\(b))"
                    }
                    operand = "r\(a), \(c("33", imm))"
                case UInt32(CH_OP_LOAD_STR.rawValue):
                    let s = bx < module.strings.count ? quotePreview(module.strings[bx]) : "?"
                    operand = "r\(a), \(c("32", s)) " + c("90", "; str[\(bx)]")
                case UInt32(CH_OP_MOVE.rawValue), UInt32(CH_OP_NEG.rawValue),
                     UInt32(CH_OP_NOT.rawValue), UInt32(CH_OP_BIT_NOT.rawValue),
                     UInt32(CH_OP_GET_LENGTH.rawValue), UInt32(CH_OP_ARRAY_PUSH.rawValue),
                     UInt32(CH_OP_NEW_CELL.rawValue), UInt32(CH_OP_LOAD_CELL.rawValue),
                     UInt32(CH_OP_STORE_CELL.rawValue), UInt32(CH_OP_TYPEOF.rawValue),
                     UInt32(CH_OP_SET_PROTO.rawValue):
                    operand = "r\(a), r\(b)"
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
                     UInt32(CH_OP_SET_ELEM.rawValue), UInt32(CH_OP_INSTANCEOF.rawValue),
                     UInt32(CH_OP_SUPER_INIT.rawValue):
                    operand = "r\(a), r\(b), r\(cOp)"
                case UInt32(CH_OP_JMP.rawValue):
                    let target = pc + 1 + sbx
                    operand = c("35", String(format: "-> %04d", target))
                case UInt32(CH_OP_JMP_FALSE.rawValue), UInt32(CH_OP_JMP_TRUE.rawValue),
                     UInt32(CH_OP_ENTER_TRY.rawValue):
                    let target = pc + 1 + sbx
                    operand = "r\(a), \(c("35", String(format: "-> %04d", target)))"
                case UInt32(CH_OP_LEAVE_TRY.rawValue):
                    operand = ""
                case UInt32(CH_OP_NEW_OBJECT.rawValue):
                    operand = "r\(a), inlineCap=\(b)"
                case UInt32(CH_OP_NEW_ARRAY.rawValue):
                    operand = "r\(a), len=\(b), kind=\(cOp)"
                case UInt32(CH_OP_GET_PROP.rawValue):
                    if pc + 1 < code.count {
                        pc += 1
                        let ext = code[pc]
                        let atomIdx = Int(ext & 0xffff)
                        let icIdx = Int(ext >> 16)
                        let atom = atomIdx < module.atoms.count ? module.atoms[atomIdx] : "atom[\(atomIdx)]"
                        operand = "r\(a), r\(b).\(c("36", atom)) " + c("90", "; ic#\(icIdx)")
                    }
                case UInt32(CH_OP_SET_PROP.rawValue):
                    if pc + 1 < code.count {
                        pc += 1
                        let ext = code[pc]
                        let atomIdx = Int(ext & 0xffff)
                        let icIdx = Int(ext >> 16)
                        let atom = atomIdx < module.atoms.count ? module.atoms[atomIdx] : "atom[\(atomIdx)]"
                        let defTag = cOp != 0 ? " (define)" : ""
                        operand = "r\(a).\(c("36", atom)), r\(b)\(defTag) " + c("90", "; ic#\(icIdx)")
                    }
                case UInt32(CH_OP_CALL_METHOD.rawValue):
                    if pc + 1 < code.count {
                        pc += 1
                        let ext = code[pc]
                        let atomIdx = Int(ext & 0xffff)
                        let icIdx = Int(ext >> 16)
                        let atom = atomIdx < module.atoms.count ? module.atoms[atomIdx] : "atom[\(atomIdx)]"
                        operand = "r\(a), r\(b).\(c("94", atom))(argc=\(cOp)) " + c("90", "; ic#\(icIdx)")
                    }
                case UInt32(CH_OP_CALL.rawValue), UInt32(CH_OP_CONSTRUCT.rawValue):
                    operand = "r\(a), r\(b)(argc=\(cOp))"
                case UInt32(CH_OP_CALL_THIS.rawValue), UInt32(CH_OP_TAIL_CALL.rawValue):
                    operand = "r\(a), r\(b)(this=r\(b + 1), argc=\(cOp))"
                case UInt32(CH_OP_GET_GLOBAL.rawValue):
                    if pc + 1 < code.count {
                        pc += 1
                        let ext = code[pc]
                        let atomIdx = Int(ext & 0xffff)
                        let icIdx = Int(ext >> 16)
                        let atom = atomIdx < module.atoms.count ? module.atoms[atomIdx] : "atom[\(atomIdx)]"
                        operand = "r\(a), \(c("36", atom)) " + c("90", "; ic#\(icIdx)")
                    }
                case UInt32(CH_OP_SET_GLOBAL.rawValue):
                    if pc + 1 < code.count {
                        pc += 1
                        let ext = code[pc]
                        let atomIdx = Int(ext & 0xffff)
                        let icIdx = Int(ext >> 16)
                        let atom = atomIdx < module.atoms.count ? module.atoms[atomIdx] : "atom[\(atomIdx)]"
                        operand = "\(c("36", atom)), r\(a) " + c("90", "; ic#\(icIdx)")
                    }
                case UInt32(CH_OP_NEW_CLOSURE.rawValue):
                    let targetFn = Int(fn.closureBase) + bx
                    let targetName = targetFn < module.functions.count ? module.functions[targetFn].name : "?"
                    operand = "r\(a), fn#\(targetFn) " + c("90", "; \(targetName.isEmpty ? "<anon>" : targetName)")
                case UInt32(CH_OP_SET_CL_UPVAL.rawValue):
                    operand = "r\(a).up[\(b)], r\(cOp)"
                case UInt32(CH_OP_GET_UPVAL.rawValue):
                    operand = "r\(a), up[\(b)]"
                case UInt32(CH_OP_RET.rawValue), UInt32(CH_OP_THROW.rawValue),
                     UInt32(CH_OP_LOAD_THIS.rawValue):
                    operand = "r\(a)"
                case UInt32(CH_OP_INC_REG.rawValue), UInt32(CH_OP_DEC_REG.rawValue):
                    operand = cOp == Int(CH_UPDATE_KEEP_OLD) ? "r\(a), old=r\(b)" : "r\(a)"
                case UInt32(CH_OP_LOAD_ARGUMENTS.rawValue):
                    operand = bx == 0xffff ? "r\(a), arguments" : "r\(a), rest[\(bx)..]"
                case UInt32(CH_OP_NEW_OBJ_BUF.rawValue), UInt32(CH_OP_NEW_ARR_BUF.rawValue):
                    operand = "r\(a), lit#\(bx)"
                case UInt32(CH_OP_SWITCH_INT.rawValue):
                    let range = bx
                    let totalWords = 3 + range
                    let minVal = (pc + 1 < code.count) ? Int32(bitPattern: code[pc + 1]) : 0
                    operand = "r\(a), min=\(minVal), range=\(range)"
                    pc += max(0, totalWords - 1)
                case UInt32(CH_OP_SWITCH_STR.rawValue):
                    let log2Sz = bx
                    let totalWords = log2Sz <= 12 ? (2 + (2 << log2Sz)) : 2
                    operand = "r\(a), slots=\(1 << min(log2Sz, 12))"
                    pc += max(0, totalWords - 1)
                default:
                    operand = "a=\(a), b=\(b), c=\(cOp)"
                }

                let pcCol = c("90", String(format: "  %04d:", startPC))
                let opCol = c("1", name.padding(toLength: 15, withPad: " ", startingAt: 0))
                lines.append("\(pcCol) \(opCol) \(operand)")
                pc += 1
            }
        }

        return lines.joined(separator: "\n")
    }

    private static func typeHintName(_ hint: TypeHint) -> String {
        switch hint {
        case .any: return "any"
        case .number: return "number"
        case .boolean: return "boolean"
        case .string: return "string"
        case .uint8Array: return "Uint8Array"
        case .int8Array: return "Int8Array"
        case .uint8ClampedArray: return "Uint8ClampedArray"
        case .int16Array: return "Int16Array"
        case .uint16Array: return "Uint16Array"
        case .int32Array: return "Int32Array"
        case .uint32Array: return "Uint32Array"
        case .float32Array: return "Float32Array"
        case .float64Array: return "Float64Array"
        }
    }

    private static func formatDouble(_ d: Double) -> String {
        if d.isFinite && d.rounded() == d && abs(d) < 9_007_199_254_740_992.0 {
            return String(Int64(d))
        }
        return String(d)
    }

    private static func quotePreview(_ s: String) -> String {
        var out = "\""
        var count = 0
        for ch in s {
            if count >= 32 {
                out += "..."
                break
            }
            switch ch {
            case "\n": out += "\\n"
            case "\r": out += "\\r"
            case "\t": out += "\\t"
            case "\"": out += "\\\""
            case "\\": out += "\\\\"
            default: out.append(ch)
            }
            count += 1
        }
        out += "\""
        return out
    }

    private static func opcodeName(_ op: UInt32) -> String {
        switch op {
        case UInt32(CH_OP_NOP.rawValue): return "NOP"
        case UInt32(CH_OP_LOAD_CONST.rawValue): return "LOAD_CONST"
        case UInt32(CH_OP_LOAD_INT.rawValue): return "LOAD_INT"
        case UInt32(CH_OP_LOAD_IMM.rawValue): return "LOAD_IMM"
        case UInt32(CH_OP_LOAD_STR.rawValue): return "LOAD_STR"
        case UInt32(CH_OP_MOVE.rawValue): return "MOVE"
        case UInt32(CH_OP_ADD.rawValue): return "ADD"
        case UInt32(CH_OP_SUB.rawValue): return "SUB"
        case UInt32(CH_OP_MUL.rawValue): return "MUL"
        case UInt32(CH_OP_DIV.rawValue): return "DIV"
        case UInt32(CH_OP_MOD.rawValue): return "MOD"
        case UInt32(CH_OP_NEG.rawValue): return "NEG"
        case UInt32(CH_OP_NOT.rawValue): return "NOT"
        case UInt32(CH_OP_BIT_AND.rawValue): return "BIT_AND"
        case UInt32(CH_OP_BIT_OR.rawValue): return "BIT_OR"
        case UInt32(CH_OP_BIT_XOR.rawValue): return "BIT_XOR"
        case UInt32(CH_OP_SHL.rawValue): return "SHL"
        case UInt32(CH_OP_SHR.rawValue): return "SHR"
        case UInt32(CH_OP_USHR.rawValue): return "USHR"
        case UInt32(CH_OP_LT.rawValue): return "LT"
        case UInt32(CH_OP_LE.rawValue): return "LE"
        case UInt32(CH_OP_GT.rawValue): return "GT"
        case UInt32(CH_OP_GE.rawValue): return "GE"
        case UInt32(CH_OP_EQ.rawValue): return "EQ"
        case UInt32(CH_OP_NEQ.rawValue): return "NEQ"
        case UInt32(CH_OP_STRICT_EQ.rawValue): return "STRICT_EQ"
        case UInt32(CH_OP_STRICT_NEQ.rawValue): return "STRICT_NEQ"
        case UInt32(CH_OP_JMP.rawValue): return "JMP"
        case UInt32(CH_OP_JMP_FALSE.rawValue): return "JMP_FALSE"
        case UInt32(CH_OP_JMP_TRUE.rawValue): return "JMP_TRUE"
        case UInt32(CH_OP_NEW_OBJECT.rawValue): return "NEW_OBJECT"
        case UInt32(CH_OP_NEW_ARRAY.rawValue): return "NEW_ARRAY"
        case UInt32(CH_OP_GET_PROP.rawValue): return "GET_PROP"
        case UInt32(CH_OP_SET_PROP.rawValue): return "SET_PROP"
        case UInt32(CH_OP_GET_ELEM.rawValue): return "GET_ELEM"
        case UInt32(CH_OP_SET_ELEM.rawValue): return "SET_ELEM"
        case UInt32(CH_OP_GET_LENGTH.rawValue): return "GET_LENGTH"
        case UInt32(CH_OP_ARRAY_PUSH.rawValue): return "ARRAY_PUSH"
        case UInt32(CH_OP_NEW_CLOSURE.rawValue): return "NEW_CLOSURE"
        case UInt32(CH_OP_SET_CL_UPVAL.rawValue): return "SET_CL_UPVAL"
        case UInt32(CH_OP_GET_UPVAL.rawValue): return "GET_UPVAL"
        case UInt32(CH_OP_NEW_CELL.rawValue): return "NEW_CELL"
        case UInt32(CH_OP_LOAD_CELL.rawValue): return "LOAD_CELL"
        case UInt32(CH_OP_STORE_CELL.rawValue): return "STORE_CELL"
        case UInt32(CH_OP_GET_GLOBAL.rawValue): return "GET_GLOBAL"
        case UInt32(CH_OP_SET_GLOBAL.rawValue): return "SET_GLOBAL"
        case UInt32(CH_OP_CALL.rawValue): return "CALL"
        case UInt32(CH_OP_CALL_METHOD.rawValue): return "CALL_METHOD"
        case UInt32(CH_OP_CONSTRUCT.rawValue): return "CONSTRUCT"
        case UInt32(CH_OP_TYPEOF.rawValue): return "TYPEOF"
        case UInt32(CH_OP_RET.rawValue): return "RET"
        case UInt32(CH_OP_THROW.rawValue): return "THROW"
        case UInt32(CH_OP_ENTER_TRY.rawValue): return "ENTER_TRY"
        case UInt32(CH_OP_LEAVE_TRY.rawValue): return "LEAVE_TRY"
        case UInt32(CH_OP_INC_REG.rawValue): return "INC_REG"
        case UInt32(CH_OP_LOAD_THIS.rawValue): return "LOAD_THIS"
        case UInt32(CH_OP_INSTANCEOF.rawValue): return "INSTANCEOF"
        case UInt32(CH_OP_SET_PROTO.rawValue): return "SET_PROTO"
        case UInt32(CH_OP_SUPER_INIT.rawValue): return "SUPER_INIT"
        case UInt32(CH_OP_LOAD_ARGUMENTS.rawValue): return "LOAD_ARGUMENTS"
        case UInt32(CH_OP_BIT_NOT.rawValue): return "BIT_NOT"
        case UInt32(CH_OP_DEC_REG.rawValue): return "DEC_REG"
        case UInt32(CH_OP_CALL_THIS.rawValue): return "CALL_THIS"
        case UInt32(CH_OP_SWITCH_INT.rawValue): return "SWITCH_INT"
        case UInt32(CH_OP_SWITCH_STR.rawValue): return "SWITCH_STR"
        case UInt32(CH_OP_NEW_OBJ_BUF.rawValue): return "NEW_OBJ_BUF"
        case UInt32(CH_OP_NEW_ARR_BUF.rawValue): return "NEW_ARR_BUF"
        case UInt32(CH_OP_TAIL_CALL.rawValue): return "TAIL_CALL"
        default: return "OP_\(op)"
        }
    }
}

/// Formats compile and runtime errors in the REPL with a highlighted source line and caret (`^`).
enum REPLErrorFormatter {
    static func format(
        _ error: Error,
        source: String?,
        moduleName: String,
        tsMode: Bool,
        useColor: Bool
    ) -> String {
        func c(_ code: String, _ text: String) -> String {
            useColor ? "\u{1B}[\(code)m\(text)\u{1B}[0m" : text
        }

        var header: String
        var loc: (line: Int, col: Int)? = nil
        var stackLines: [String] = []

        if let ce = error as? CompileError {
            switch ce {
            case .lexError(let msg, let line, let col):
                header = "SyntaxError: \(msg)"
                loc = (line, col)
            case .parseError(let msg, let line, let col):
                header = "SyntaxError: \(msg)"
                loc = (line, col)
            case .codegenError(let msg):
                header = "CompileError: \(msg)"
            }
        } else if case let VMError.jsException(msg) = error {
            let parts = msg.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
            header = "Uncaught \(parts.first ?? msg)"
            if parts.count > 1 {
                stackLines = Array(parts.dropFirst())
                loc = extractLocation(fromStack: stackLines, moduleName: moduleName)
            }
        } else if case VMError.outOfFuel = error {
            header = "OutOfFuel: Execution exceeded the fuel budget"
        } else if case VMError.outOfMemory = error {
            header = "OutOfMemory: Heap limit reached"
        } else {
            let raw = "\(error)"
            if raw.hasPrefix("VMError.jsException(\"") && raw.hasSuffix("\")") {
                header = String(raw.dropFirst("VMError.jsException(\"".count).dropLast(2))
            } else {
                header = raw
            }
        }

        var out: [String] = []

        if let source, let (lineNo, colNo) = loc, lineNo >= 1 {
            let srcLines = source.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
            if lineNo <= srcLines.count {
                let highlighted = REPLHighlighter.highlight(source, cursor: nil, tsMode: tsMode, useColor: useColor)
                let gutterWidth = max(2, String(lineNo).count)
                let numStr = String(lineNo).padding(toLength: gutterWidth, withPad: " ", startingAt: 0)
                let blankGutter = String(repeating: " ", count: gutterWidth)
                let renderedLine = (lineNo - 1 < highlighted.count) ? highlighted[lineNo - 1] : srcLines[lineNo - 1]
                let clampedCol = max(1, min(colNo, srcLines[lineNo - 1].count + 1))
                let caretPad = String(repeating: " ", count: clampedCol - 1)

                out.append("\(c("90", " \(numStr) | "))\(renderedLine)")
                out.append("\(c("90", " \(blankGutter) | "))\(caretPad)\(c("1;31", "^"))")
            }
        }

        out.append(c("1;31", header))
        for frame in stackLines.prefix(8) {
            out.append(c("90", frame))
        }
        return out.joined(separator: "\n")
    }

    private static func extractLocation(fromStack lines: [String], moduleName: String) -> (Int, Int)? {
        let needle = "\(moduleName):"
        for line in lines {
            guard let range = line.range(of: needle) else { continue }
            let rest = line[range.upperBound...]
            let comps = rest.split(separator: ":", maxSplits: 2)
            guard comps.count >= 2,
                  let ln = Int(comps[0]) else { continue }
            let colDigits = comps[1].prefix(while: { $0.isNumber })
            let col = Int(colDigits) ?? 1
            return (ln, col)
        }
        return nil
    }
}
