import Chamois
import Testing

// Sources with line terminators and characters of all kinds.

@Suite("Compiler Frontend")
struct CompilerFrontendTests {
    @Test("Function.prototype.toString of methods gives their source text")
    func methodSourceText() throws {
        for lineEnd in ["\n", "\r\n", "\r", "\u{2028}", "\u{2029}"] {
            let methods = [
                "a(x) { return x; }", "get b() {\(lineEnd)  return `é${1}\(lineEnd)  😀`; }", "'ü'(y,\(lineEnd)  z) { /* 😀\(lineEnd) */ return y + z; }",
                "async *g() { yield '\\u2028é\u{2028}'; }", "[`k${1}`]() {}", "5() { return 5 }",
            ]
            let source = """
                // é 😀\u{A0}first line\(lineEnd)\(lineEnd)function f(ü) { const é = ü,\u{A0}ñ = 1; return {\(lineEnd)\(methods.joined(separator: ",\(lineEnd) ")) }; }\(lineEnd)
                Object.values(Object.getOwnPropertyDescriptors(f(1))).map((d) => String(d.value || d.get)).join("|");
                """
            // An index key comes first.
            let expected = ([methods[5]] + methods[..<5]).joined(separator: "|")
            for language in [SourceLanguage.javaScript, .typeScript, .jsx, .tsx] {
                for lazy in [false, true] {
                    let vm = JSVM()
                    vm.dynamicCodeCompiler = .javaScript
                    let bytecode = try JSCompiler.compile(source, moduleName: "text.js", language: language, lazy: lazy)
                    #expect(vm.readString(try vm.run(try vm.loadModule(bytecode, sourceURL: "text.js"))) == expected, "\(language), lazy: \(lazy)")
                }
            }
        }
    }
}
