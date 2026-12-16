import ChamoisCompile
import ChamoisCore
import Foundation

// chamoisc: compiles a JavaScript or TypeScript file (for example a React Native bundle) to a
// `.chbc` bytecode file at build time, so the app loads bytecode instead of parsing and compiling at launch.
//
//     chamoisc <input.js|ts> -o <output.chbc> [--module-name <name>] [--ts]

func fail(_ message: String) -> Never {
    FileHandle.standardError.write(Data("chamoisc: \(message)\n".utf8))
    ChamoisPlatform.exitProcess(1)
}

var input: String?
var output: String?
var moduleName = "<main>"
var languageOverride: SourceLanguage?
var jsxOptions = JSXOptions.classic
var args = CommandLine.arguments.dropFirst()
while let arg = args.popFirst() {
    switch arg {
    case "-o":
        guard let path = args.popFirst() else { fail("-o needs a path") }
        output = path
    case "--module-name":
        guard let name = args.popFirst() else { fail("--module-name needs a name") }
        moduleName = name
    case "--ts", "--typescript":
        languageOverride = .typeScript
    case "--jsx":
        languageOverride = .jsx
    case "--tsx":
        languageOverride = .tsx
    case "--jsx-factory":
        guard let expr = args.popFirst() else { fail("--jsx-factory needs an expression") }
        jsxOptions.factory = expr
        jsxOptions.runtime = .classic
    case "--jsx-fragment":
        guard let expr = args.popFirst() else { fail("--jsx-fragment needs an expression") }
        jsxOptions.fragment = expr
    case "-h", "--help":
        print("usage: chamoisc <input.js|ts|jsx|tsx> -o <output.chbc> [--module-name <name>] [--ts|--jsx|--tsx]")
        ChamoisPlatform.exitProcess(0)
    default:
        guard input == nil else { fail("unexpected argument '\(arg)'") }
        input = arg
    }
}
guard let input, let output else { fail("usage: chamoisc <input.js|ts|jsx|tsx> -o <output.chbc> [--module-name <name>] [--ts|--jsx|--tsx]") }

let source: String
do {
    source = try String(contentsOfFile: input, encoding: .utf8)
} catch {
    fail("cannot read \(input): \(error.localizedDescription)")
}
let language: SourceLanguage = languageOverride ?? .infer(fromPath: input)
do {
    let module = try JSCompiler.compile(source, moduleName: moduleName, language: language, jsx: jsxOptions)
    try Data(module.serialized()).write(to: URL(fileURLWithPath: output))
} catch {
    fail("\(input): \(error)")
}
