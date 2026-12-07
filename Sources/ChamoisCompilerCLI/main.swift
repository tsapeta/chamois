import ChamoisCompile
import ChamoisCore
import Foundation

// chamoisc: compiles a JavaScript file (for example a React Native bundle) to a `.chbc` bytecode
// file at build time, so the app loads bytecode instead of parsing and compiling at launch.
//
//     chamoisc <input.js> -o <output.chbc> [--module-name <name>]

func fail(_ message: String) -> Never {
    FileHandle.standardError.write(Data("chamoisc: \(message)\n".utf8))
    exit(1)
}

var input: String?
var output: String?
var moduleName = "<main>"
var args = CommandLine.arguments.dropFirst()
while let arg = args.popFirst() {
    switch arg {
    case "-o":
        guard let path = args.popFirst() else { fail("-o needs a path") }
        output = path
    case "--module-name":
        guard let name = args.popFirst() else { fail("--module-name needs a name") }
        moduleName = name
    case "-h", "--help":
        print("usage: chamoisc <input.js> -o <output.chbc> [--module-name <name>]")
        exit(0)
    default:
        guard input == nil else { fail("unexpected argument '\(arg)'") }
        input = arg
    }
}
guard let input, let output else { fail("usage: chamoisc <input.js> -o <output.chbc> [--module-name <name>]") }

let source: String
do {
    source = try String(contentsOfFile: input, encoding: .utf8)
} catch {
    fail("cannot read \(input): \(error.localizedDescription)")
}
do {
    let module = try JSCompiler.compile(source, moduleName: moduleName)
    try Data(module.serialized()).write(to: URL(fileURLWithPath: output))
} catch {
    fail("\(input): \(error)")
}
