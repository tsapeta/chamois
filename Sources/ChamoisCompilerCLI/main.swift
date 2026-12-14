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
var forceTypeScript = false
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
        forceTypeScript = true
    case "-h", "--help":
        print("usage: chamoisc <input.js|ts> -o <output.chbc> [--module-name <name>] [--ts]")
        ChamoisPlatform.exitProcess(0)
    default:
        guard input == nil else { fail("unexpected argument '\(arg)'") }
        input = arg
    }
}
guard let input, let output else { fail("usage: chamoisc <input.js|ts> -o <output.chbc> [--module-name <name>] [--ts]") }

let source: String
do {
    source = try String(contentsOfFile: input, encoding: .utf8)
} catch {
    fail("cannot read \(input): \(error.localizedDescription)")
}
let language: SourceLanguage = forceTypeScript ? .typeScript : .infer(fromPath: input)
do {
    let module = try JSCompiler.compile(source, moduleName: moduleName, language: language)
    try Data(module.serialized()).write(to: URL(fileURLWithPath: output))
} catch {
    fail("\(input): \(error)")
}
