@testable import ChamoisCompile
@testable import ChamoisCore
import Foundation
import Testing

// The engine library for React Native has no reflection metadata (LLP 0008, Size of the Library). There, the text of a
// value without a `description` is only the name of its type. This build has the metadata, so the tests compare each
// `description` with the text that Swift makes for an enum with the same cases.
private enum Reflected {
    case invalidFunctionId(Int), invalidRegisterCount(String), invalidOpcode(String, Int, UInt32)
    case registerOutOfBounds(String, Int, Int, Int), constOutOfBounds(String, Int, Int), stringOutOfBounds(String, Int, Int)
    case atomOutOfBounds(String, Int, Int), icOutOfBounds(String, Int, Int), jumpOutOfBounds(String, Int, Int)
    case truncatedInstruction(String, Int), literalTemplateOutOfBounds(String, Int, Int)
    case outOfMemory, externalBufferNotSnapshotable, incompatibleSnapshotLayout, snapshotIOError(String)
    case number(Double), bigInt(String), string(String), regex(String, String), identifier(String), privateIdent(String)
    case templateNoSub(cooked: String?, raw: String), templateHead(cooked: String?, raw: String)
    case templateMiddle(cooked: String?, raw: String), templateTail(cooked: String?, raw: String)
    case lazyBody(fnStart: Int, fnEnd: Int, fnLine: Int, fnCol: Int, fnEndLine: Int, hasUseStrict: Bool)
}

@Suite("Descriptions of values")
struct ValueDescriptionTests {
    private let texts = ["", "f", "a \"b\" \\ c", "line\nend\t\0", "żółć 😀 e\u{301}"]

    private func check(_ value: Any, _ reflected: Reflected) {
        #expect("\(value)" == "\(reflected)")
        #expect(String(describing: value) == String(describing: reflected))
    }

    @Test("The texts of errors are the texts that Swift makes from metadata")
    func errors() {
        for name in texts {
            for (a, b) in [(0, 1), (-7, 65_536), (Int.max, Int.min)] {
                check(BytecodeVerifyError.invalidFunctionId(a), .invalidFunctionId(a))
                check(BytecodeVerifyError.invalidRegisterCount(name), .invalidRegisterCount(name))
                check(BytecodeVerifyError.invalidOpcode(name, a, UInt32.max), .invalidOpcode(name, a, UInt32.max))
                check(BytecodeVerifyError.registerOutOfBounds(name, a, b, 3), .registerOutOfBounds(name, a, b, 3))
                check(BytecodeVerifyError.constOutOfBounds(name, a, b), .constOutOfBounds(name, a, b))
                check(BytecodeVerifyError.stringOutOfBounds(name, a, b), .stringOutOfBounds(name, a, b))
                check(BytecodeVerifyError.atomOutOfBounds(name, a, b), .atomOutOfBounds(name, a, b))
                check(BytecodeVerifyError.icOutOfBounds(name, a, b), .icOutOfBounds(name, a, b))
                check(BytecodeVerifyError.jumpOutOfBounds(name, a, b), .jumpOutOfBounds(name, a, b))
                check(BytecodeVerifyError.truncatedInstruction(name, a), .truncatedInstruction(name, a))
                check(BytecodeVerifyError.literalTemplateOutOfBounds(name, a, b), .literalTemplateOutOfBounds(name, a, b))
            }
            check(HeapError.snapshotIOError(name), .snapshotIOError(name))
        }
        check(HeapError.outOfMemory, .outOfMemory)
        check(HeapError.externalBufferNotSnapshotable, .externalBufferNotSnapshotable)
        check(HeapError.incompatibleSnapshotLayout, .incompatibleSnapshotLayout)
    }

    @Test("The texts of tokens with a value are the texts that Swift makes from metadata")
    func tokensWithValues() {
        for value in [0, -0.0, 1.5, 1e21, 5e-324, .nan, .infinity] { check(TokenKind.number(value), .number(value)) }
        for text in texts {
            check(TokenKind.bigInt(text), .bigInt(text))
            check(TokenKind.string(text), .string(text))
            check(TokenKind.regex(text, "gi"), .regex(text, "gi"))
            check(TokenKind.identifier(text), .identifier(text))
            check(TokenKind.privateIdent(text), .privateIdent(text))
            for cooked in [nil, text] {
                check(TokenKind.templateNoSub(cooked: cooked, raw: text), .templateNoSub(cooked: cooked, raw: text))
                check(TokenKind.templateHead(cooked: cooked, raw: text), .templateHead(cooked: cooked, raw: text))
                check(TokenKind.templateMiddle(cooked: cooked, raw: text), .templateMiddle(cooked: cooked, raw: text))
                check(TokenKind.templateTail(cooked: cooked, raw: text), .templateTail(cooked: cooked, raw: text))
            }
        }
        for strict in [false, true] {
            check(TokenKind.lazyBody(fnStart: 1, fnEnd: 20, fnLine: 3, fnCol: 4, fnEndLine: 5, hasUseStrict: strict),
                  .lazyBody(fnStart: 1, fnEnd: 20, fnLine: 3, fnCol: 4, fnEndLine: 5, hasUseStrict: strict))
        }
    }

    @Test("Messages of the parser contain the text of the token")
    func parserMessages() {
        for (source, token) in [("let x = (1 ;", "semicolon"), ("foo(1 2)", "number(2.0)"), ("x = [1 \"a\"]", "string(\"a\")"),
                                ("switch (1) { default_ }", "identifier(\"default_\")"), ("if (1", "eof"), ("a.+b", "plus")] {
            do {
                _ = try JSCompiler.compile(source)
                Issue.record("no error for \(source)")
            } catch {
                #expect("\(error)".contains(token), "\(source): \(error)")
            }
        }
    }

    @Test("Each error type of the engine has a description")
    func errorTypesHaveDescriptions() throws {
        // Errors that the function which throws them also catches: nobody reads their text.
        let internalTypes: Set<String> = ["StepNeedsLongJumps", "InvalidOperand"]
        let sources = URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("../../Sources").standardizedFileURL
        let declaration = try NSRegularExpression(pattern: #"\b(?:enum|struct|class|extension) +([A-Za-z.]+) *: *([A-Za-z@, ]+)"#)
        var errors: Set<String> = [], described: Set<String> = []
        for module in ["ChamoisCore", "ChamoisVM", "ChamoisCompile", "ChamoisJSI", "ChamoisInspector"] {
            let files = FileManager.default.enumerator(at: sources.appendingPathComponent(module), includingPropertiesForKeys: nil)
            for case let file as URL in files ?? .init() where file.pathExtension == "swift" {
                let text = try String(contentsOf: file, encoding: .utf8)
                for match in declaration.matches(in: text, range: NSRange(text.startIndex..., in: text)) {
                    let name = (text as NSString).substring(with: match.range(at: 1))
                    let protocols = (text as NSString).substring(with: match.range(at: 2)).split(whereSeparator: { ", ".contains($0) })
                    if protocols.contains("Error") { errors.insert(name) }
                    if protocols.contains("CustomStringConvertible") { described.insert(name) }
                }
            }
        }
        #expect(errors.isSuperset(of: ["VMError", "CompileError", "BytecodeVerifyError", "HeapError"]))
        #expect(errors.subtracting(described) == internalTypes)
    }
}
