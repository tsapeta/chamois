import ChamoisCompile
@_spi(ChamoisInternal) import ChamoisCore
import Foundation

// chamoisc: compiles a JavaScript or TypeScript file (for example a React Native bundle) to a
// `.chbc` bytecode file at build time, so the app loads bytecode instead of parsing and compiling at launch.
//
//     chamoisc <input.js|ts|jsx|tsx> -o <output.chbc> [--module-name <name>] [--ts|--jsx|--tsx]
//              [--source-map <output.map>] [--source-name <name>] [--strip-debug] [--keep-source-text]
//              [--no-function-hashes]
//
// The bytecode file has a debug section with the source position of each statement, so stack
// traces give `file:line:column` of the input file. `--strip-debug` leaves the section out for a
// smaller file; stack traces then give code addresses as columns of line 1 (`file:1:column`), and
// the source map from `--source-map` maps them to the input file.
//
// With the function hashes in the file, the AOT code of an older bundle finds its functions in this one
// (over-the-air updates). Other files do not need them: `--no-function-hashes` leaves them out.
//
// The file does not have the source text of the functions, so `String(function)` gives
// `function name() { [native code] }`. `--keep-source-text` puts the text into the file.

func fail(_ message: String) -> Never {
    FileHandle.standardError.write(Data("chamoisc: \(message)\n".utf8))
    ChamoisPlatform.exitProcess(1)
}

var input: String?
var output: String?
var moduleName = "<main>"
var languageOverride: SourceLanguage?
var jsxOptions = JSXOptions.classic
var sourceMapPath: String?
var sourceName: String?
var stripDebug = false
var keepSourceText = false
var functionHashes = true
let usage = "usage: chamoisc <input.js|ts|jsx|tsx> -o <output.chbc> [--module-name <name>] [--ts|--jsx|--tsx] [--source-map <output.map>] [--source-name <name>] [--strip-debug] [--keep-source-text] [--no-function-hashes]"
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
    case "--source-map":
        guard let path = args.popFirst() else { fail("--source-map needs a path") }
        sourceMapPath = path
    case "--source-name":
        guard let name = args.popFirst() else { fail("--source-name needs a name") }
        sourceName = name
    case "--strip-debug":
        stripDebug = true
    case "--keep-source-text":
        keepSourceText = true
    case "--no-function-hashes":
        functionHashes = false
    case "-h", "--help":
        print(usage)
        ChamoisPlatform.exitProcess(0)
    default:
        guard input == nil else { fail("unexpected argument '\(arg)'") }
        input = arg
    }
}
guard let input, let output else { fail(usage) }

let source: String
do {
    source = try String(contentsOfFile: input, encoding: .utf8)
} catch {
    fail("cannot read \(input): \(error.localizedDescription)")
}
let language: SourceLanguage = languageOverride ?? .infer(fromPath: input)
do {
    let module = try JSCompiler.compile(source, moduleName: moduleName, language: language, jsx: jsxOptions)
    if let sourceMapPath {
        let map = module.sourceMapJSON(
            file: URL(fileURLWithPath: output).lastPathComponent,
            source: sourceName ?? URL(fileURLWithPath: input).lastPathComponent)
        try Data(map.utf8).write(to: URL(fileURLWithPath: sourceMapPath))
    }
    var shipped = stripDebug ? module.withoutSourcePositions() : module
    if !keepSourceText { shipped = shipped.withoutSourceText() }
    try Data(functionHashes ? shipped.serialized() : shipped.serialized(functionHashes: [])).write(to: URL(fileURLWithPath: output))
} catch {
    fail("\(input): \(error)")
}
