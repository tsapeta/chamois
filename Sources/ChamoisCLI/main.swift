import Chamois
import Foundation
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

private let usageText = """
Chamois - Zero-JIT Swift-native JavaScript & TypeScript engine

Usage:
  chamois [options] <file.js|ts|chbc>       Run a JS, TypeScript, or .chbc file
  chamois run [options] <file.js|ts|chbc>   Run a JS, TypeScript, or .chbc file
  chamois -e <code...> [options]            Evaluate inline JS or TypeScript
  chamois -p <code...> [options]            Evaluate inline code and print its result
  chamois eval [options] <code...>          Evaluate inline JS or TypeScript
  chamois compile <in.js|ts> -o <out.chbc>  Compile JS/TS source to .chbc bytecode
  chamois emit-c [options] <file.js|ts>     Emit generated C11 AOT source to stdout
  chamois repl [options]                    Start an interactive REPL (default with no args)

Options:
  --aot                  Compile functions to native C11 AOT before execution
  --ts, --typescript     Force TypeScript parsing (auto-detected for .ts/.mts/.cts)
  --js, --javascript     Force JavaScript parsing
  --module, --esm        Execute as an ES module (auto-detected for .mjs/.mts or import/export)
  -p, --print            Print the completion value of evaluated code
  --fuel <n>             Abort execution after <n> fuel ticks
  --nursery-mb <n>       Nursery size in MiB (default: 2)
  --old-mb <n>           Initial old-gen semi-space size in MiB (default: 6)
  --module-name <name>   Module name metadata for compile / eval
  -h, --help             Show this help message
"""

private func writeStderr(_ message: String) {
    FileHandle.standardError.write(Data(message.utf8))
}

private func fail(_ message: String) -> Never {
    writeStderr("chamois: \(message)\n")
    exit(1)
}

private struct CLIOptions {
    var aot = false
    var languageOverride: SourceLanguage?
    var forceModule = false
    var printResult = false
    var fuel: Int64?
    var nurseryMB = 2
    var oldMB = 6
    var moduleName: String?
    var outputPath: String?
}

private func makeVM(options: CLIOptions) throws -> JSVM {
    let vm = JSVM(
        nurseryBytes: max(1, options.nurseryMB) * 1024 * 1024,
        oldSemiSpaceBytes: max(2, options.oldMB) * 1024 * 1024
    )
    vm.onConsoleLog = { line in
        print(line)
        fflush(stdout)
    }
    vm.onConsoleWarn = { line in
        writeStderr("\(line)\n")
    }
    vm.onConsoleError = { line in
        writeStderr("\(line)\n")
    }
    try vm.withBoundary {
        let printFn = try vm.registerNativeFunction({ vm, _, args in
            let line = args.map { vm.toDisplayString($0) }.joined(separator: " ")
            print(line)
            fflush(stdout)
            return .undefined
        }, name: "print", length: 1)
        try vm.setGlobal("print", printFn)
    }
    if let fuel = options.fuel {
        vm.setFuelBudget(fuel)
    }
    return vm
}

private func parseLanguage(path: String?, override: SourceLanguage?) -> SourceLanguage {
    if let override { return override }
    if let path { return SourceLanguage.infer(fromPath: path) }
    return .javaScript
}

private func looksLikeESModule(path: String, source: String) -> Bool {
    let lower = path.lowercased()
    if lower.hasSuffix(".mjs") || lower.hasSuffix(".mts") { return true }
    for rawLine in source.split(separator: "\n", omittingEmptySubsequences: true) {
        let line = rawLine.trimmingCharacters(in: .whitespaces)
        if line.isEmpty || line.hasPrefix("//") || line.hasPrefix("/*") || line.hasPrefix("*") {
            continue
        }
        if line.hasPrefix("import ") || line.hasPrefix("import{") || line.hasPrefix("import*")
            || line.hasPrefix("import\"") || line.hasPrefix("import'")
            || line.hasPrefix("export ") || line.hasPrefix("export{") || line.hasPrefix("export*") {
            return true
        }
    }
    return false
}

private final class CLIModuleLoader {
    final class ModuleState {
        let path: String
        let cacheKey: String
        let isJSON: Bool
        var source: String
        var language: SourceLanguage
        var compiled: CompiledESModule?
        var nsRoot: HostRoot?
        var liveGetters: [String: HostRoot] = [:]
        var linked = false
        var evaluating = false
        var evaluated = false
        var evalPromiseRoot: HostRoot?

        init(path: String, cacheKey: String, isJSON: Bool, source: String, language: SourceLanguage) {
            self.path = path
            self.cacheKey = cacheKey
            self.isJSON = isJSON
            self.source = source
            self.language = language
        }
    }

    private enum ResolvedExport: Equatable {
        case notFound
        case ambiguous
        case local(cacheKey: String, exportName: String)
        case namespace(cacheKey: String)
    }

    private let options: CLIOptions
    private var states: [String: ModuleState] = [:]
    var keptAOTLibraries: [CompiledAOTLibrary] = []

    init(options: CLIOptions) {
        self.options = options
    }

    func resolvePath(referrer: String, specifier: String) -> String {
        let baseDir: String
        if referrer.isEmpty {
            baseDir = FileManager.default.currentDirectoryPath
        } else {
            baseDir = URL(fileURLWithPath: referrer).deletingLastPathComponent().path
        }
        let rawURL = URL(fileURLWithPath: specifier, relativeTo: URL(fileURLWithPath: baseDir, isDirectory: true))
            .standardizedFileURL
        let fm = FileManager.default
        var isDir: ObjCBool = false
        if fm.fileExists(atPath: rawURL.path, isDirectory: &isDir), !isDir.boolValue {
            return rawURL.path
        }
        // Support TS-style .js -> .ts specifier rewriting and extensionless imports
        let path = rawURL.path
        if path.hasSuffix(".js") {
            let tsCandidate = String(path.dropLast(3)) + ".ts"
            if fm.fileExists(atPath: tsCandidate) { return tsCandidate }
        } else if path.hasSuffix(".mjs") {
            let mtsCandidate = String(path.dropLast(4)) + ".mts"
            if fm.fileExists(atPath: mtsCandidate) { return mtsCandidate }
        }
        for ext in [".ts", ".mts", ".js", ".mjs", ".json", "/index.ts", "/index.js"] {
            let candidate = path + ext
            if fm.fileExists(atPath: candidate, isDirectory: &isDir), !isDir.boolValue {
                return candidate
            }
        }
        return path
    }

    private func loadState(vm: JSVM, path: String, isJSON: Bool) throws -> ModuleState {
        let key = isJSON ? "json:\(path)" : "js:\(path)"
        if let existing = states[key] { return existing }
        let src: String
        do {
            src = try String(contentsOfFile: path, encoding: .utf8)
        } catch {
            throw VMError.jsException("SyntaxError: Cannot find module '\(path)'")
        }
        let lang = parseLanguage(path: path, override: options.languageOverride)
        let st = ModuleState(path: path, cacheKey: key, isJSON: isJSON, source: src, language: lang)
        states[key] = st
        if isJSON {
            let jsonObj = try vm.getPropertyThrowing(.object(vm.globalObject), atomId: vm.internAtom("JSON"))
            let parseFn = try vm.getPropertyThrowing(jsonObj, atomId: vm.internAtom("parse"))
            let srcVal = try vm.allocString(src)
            let parsed = try vm.call(parseFn, thisVal: jsonObj, args: [srcVal])
            let valPin = vm.pinRoot(parsed)
            let getter = try vm.registerNativeFunction({ vm, _, _ in vm.getRoot(valPin) }, name: "", length: 0)
            let ns = try vm.buildModuleNamespace(exports: [("default", getter)])
            st.nsRoot = vm.pinRoot(ns)
            st.linked = true
            st.evaluated = true
        } else {
            st.compiled = try JSCompiler.compileModule(src, moduleName: path, language: lang)
        }
        return st
    }

    private func depState(vm: JSVM, for st: ModuleState, specifier: String, attributes: [String: String]) throws -> ModuleState {
        let resolved = resolvePath(referrer: st.path, specifier: specifier)
        let isJSON = attributes["type"] == "json" || resolved.lowercased().hasSuffix(".json")
        return try loadState(vm: vm, path: resolved, isJSON: isJSON)
    }

    private func collectExportedNames(vm: JSVM, _ st: ModuleState, visited: inout Set<String>) throws -> Set<String> {
        if !visited.insert(st.cacheKey).inserted { return [] }
        if st.isJSON { return ["default"] }
        guard let compiled = st.compiled else { return [] }
        var names: Set<String> = []
        for e in compiled.localExports { names.insert(e.exportedName) }
        for re in compiled.reexports {
            if let expName = re.exportedName {
                names.insert(expName)
            } else {
                let dep = try depState(vm: vm, for: st, specifier: re.specifier, attributes: re.attributes)
                for n in try collectExportedNames(vm: vm, dep, visited: &visited) where n != "default" {
                    names.insert(n)
                }
            }
        }
        return names
    }

    private func resolveExport(vm: JSVM, _ st: ModuleState, exportName: String, resolveSet: inout Set<String>) throws -> ResolvedExport {
        let rk = "\(st.cacheKey)#\(exportName)"
        if !resolveSet.insert(rk).inserted { return .notFound }
        if st.isJSON {
            return exportName == "default" ? .local(cacheKey: st.cacheKey, exportName: "default") : .notFound
        }
        guard let compiled = st.compiled else { return .notFound }
        if compiled.localExports.contains(where: { $0.exportedName == exportName }) {
            return .local(cacheKey: st.cacheKey, exportName: exportName)
        }
        for re in compiled.reexports where re.exportedName == exportName {
            let dep = try depState(vm: vm, for: st, specifier: re.specifier, attributes: re.attributes)
            if let impName = re.importedName {
                return try resolveExport(vm: vm, dep, exportName: impName, resolveSet: &resolveSet)
            }
            return .namespace(cacheKey: dep.cacheKey)
        }
        if exportName == "default" { return .notFound }
        var starRes: ResolvedExport?
        for re in compiled.reexports where re.exportedName == nil {
            let dep = try depState(vm: vm, for: st, specifier: re.specifier, attributes: re.attributes)
            let res = try resolveExport(vm: vm, dep, exportName: exportName, resolveSet: &resolveSet)
            if res == .ambiguous { return .ambiguous }
            if res != .notFound {
                if let prev = starRes, prev != res { return .ambiguous }
                starRes = res
            }
        }
        return starRes ?? .notFound
    }

    private func linkGraph(vm: JSVM, _ st: ModuleState, visited: inout Set<String>) throws {
        if st.linked || !visited.insert(st.cacheKey).inserted { return }
        guard let compiled = st.compiled else { return }
        for req in compiled.requestedModules {
            let dep = try depState(vm: vm, for: st, specifier: req.specifier, attributes: req.attributes)
            try linkGraph(vm: vm, dep, visited: &visited)
        }
        var visNames: Set<String> = []
        let allNames = try collectExportedNames(vm: vm, st, visited: &visNames)
        var exportGetters: [(name: String, getter: HostRoot)] = []
        for name in allNames.sorted() {
            var rs: Set<String> = []
            let res = try resolveExport(vm: vm, st, exportName: name, resolveSet: &rs)
            switch res {
            case .notFound, .ambiguous:
                continue
            case .local(let targetKey, let targetExportName):
                let g = try vm.registerNativeFunction({ [weak self] vm, _, _ in
                    guard let target = self?.states[targetKey] else {
                        throw VMError.jsException("ReferenceError: Module not linked")
                    }
                    if target.isJSON, let nsR = target.nsRoot {
                        return try vm.getPropertyThrowing(vm.getRoot(nsR), atomId: vm.internAtom("default"))
                    }
                    guard let liveGetter = target.liveGetters[targetExportName] else {
                        throw VMError.jsException("ReferenceError: Cannot access '\(name)' before initialization")
                    }
                    return try vm.call(vm.getRoot(liveGetter), thisVal: .undefined, args: [])
                }, name: "", length: 0)
                exportGetters.append((name: name, getter: vm.pinRoot(g)))
            case .namespace(let targetKey):
                let g = try vm.registerNativeFunction({ [weak self] vm, _, _ in
                    guard let target = self?.states[targetKey], let nsR = target.nsRoot else {
                        throw VMError.jsException("ReferenceError: Module namespace not linked")
                    }
                    return vm.getRoot(nsR)
                }, name: "", length: 0)
                exportGetters.append((name: name, getter: vm.pinRoot(g)))
            }
        }
        let pairs = exportGetters.map { ($0.name, vm.getRoot($0.getter)) }
        let nsObj = try vm.buildModuleNamespace(exports: pairs)
        for eg in exportGetters { vm.unpinRoot(eg.getter) }
        st.nsRoot = vm.pinRoot(nsObj)
        st.linked = true
    }

    private func hasAsyncSubgraph(vm: JSVM, _ st: ModuleState, visited: inout Set<String>) -> Bool {
        if !visited.insert(st.cacheKey).inserted { return false }
        guard let compiled = st.compiled else { return false }
        if compiled.hasTopLevelAwait { return true }
        for req in compiled.requestedModules {
            if let dep = try? depState(vm: vm, for: st, specifier: req.specifier, attributes: req.attributes),
               hasAsyncSubgraph(vm: vm, dep, visited: &visited) {
                return true
            }
        }
        return false
    }

    private func evaluateModule(vm: JSVM, _ st: ModuleState) throws -> JSValue {
        if st.evaluated || st.evaluating {
            if let p = st.evalPromiseRoot { return vm.getRoot(p) }
            return vm.getRoot(st.nsRoot!)
        }
        st.evaluating = true
        guard var compiled = st.compiled else {
            st.evaluated = true
            return vm.getRoot(st.nsRoot!)
        }
        var asyncVis: Set<String> = []
        if !compiled.hasTopLevelAwait && hasAsyncSubgraph(vm: vm, st, visited: &asyncVis) {
            compiled = try JSCompiler.compileModule(st.source, moduleName: st.path, forceAsync: true, language: st.language)
            st.compiled = compiled
        }

        let importsArr = try vm.allocSVArray(capacity: compiled.imports.count)
        let impArrPin = vm.pinRoot(importsArr)
        defer { vm.unpinRoot(impArrPin) }
        for imp in compiled.imports {
            let dep = try depState(vm: vm, for: st, specifier: imp.specifier, attributes: imp.attributes)
            try vm.arrayPush(arrayVal: vm.getRoot(impArrPin), element: vm.getRoot(dep.nsRoot!))
        }

        let loaded = try vm.loadModule(compiled.bytecode, sourceURL: st.path)
        if options.aot {
            let lib = try ClangAOTDriver.compileAndLoad(compiled.bytecode)
            try vm.registerAOTModule(lib.modulePointer, for: loaded)
            keptAOTLibraries.append(lib)
        }
        let execFn = try vm.run(loaded)
        let execPin = vm.pinRoot(execFn)
        defer { vm.unpinRoot(execPin) }

        let regExportFn = try vm.registerNativeFunction({ vm, _, args in
            guard args.count >= 2, let name = vm.readString(args[0]) else { return .undefined }
            st.liveGetters[name] = vm.pinRoot(args[1])
            return .undefined
        }, name: "__ch_mod_export", length: 2)
        let regPin = vm.pinRoot(regExportFn)
        defer { vm.unpinRoot(regPin) }

        let evalDepsFn = try vm.registerNativeFunction({ [weak self] vm, _, _ in
            guard let self else { return .undefined }
            var depPromises: [HostRoot] = []
            for req in compiled.requestedModules {
                let dep = try self.depState(vm: vm, for: st, specifier: req.specifier, attributes: req.attributes)
                let r = try self.evaluateModule(vm: vm, dep)
                if dep.evalPromiseRoot != nil {
                    depPromises.append(vm.pinRoot(r))
                }
            }
            if depPromises.isEmpty { return .undefined }
            let pArr = try vm.allocSVArray(capacity: depPromises.count)
            let pArrPin = vm.pinRoot(pArr)
            defer {
                vm.unpinRoot(pArrPin)
                for p in depPromises { vm.unpinRoot(p) }
            }
            for p in depPromises {
                try vm.arrayPush(arrayVal: vm.getRoot(pArrPin), element: vm.getRoot(p))
            }
            let promiseCtor = try vm.getPropertyThrowing(.object(vm.globalObject), atomId: vm.internAtom("Promise"))
            let allFn = try vm.getPropertyThrowing(promiseCtor, atomId: vm.internAtom("all"))
            return try vm.call(allFn, thisVal: promiseCtor, args: [vm.getRoot(pArrPin)])
        }, name: "__ch_mod_eval_deps", length: 0)
        let evalDepsPin = vm.pinRoot(evalDepsFn)
        defer { vm.unpinRoot(evalDepsPin) }

        let evalResult = try vm.call(vm.getRoot(execPin), thisVal: .undefined, args: [
            vm.getRoot(impArrPin),
            vm.getRoot(regPin),
            vm.getRoot(evalDepsPin)
        ])
        let resPin = vm.pinRoot(evalResult)
        defer { vm.unpinRoot(resPin) }
        st.evaluated = true

        if compiled.hasTopLevelAwait {
            let curRes = vm.getRoot(resPin)
            if curRes.isObject {
                let thenFn = try vm.getPropertyThrowing(curRes, atomId: vm.internAtom("then"))
                if vm.isCallable(thenFn), let nsPin = st.nsRoot {
                    let returnNs = try vm.registerNativeFunction({ vm, _, _ in vm.getRoot(nsPin) }, name: "", length: 0)
                    let chained = try vm.call(thenFn, thisVal: vm.getRoot(resPin), args: [returnNs])
                    st.evalPromiseRoot = vm.pinRoot(chained)
                    return chained
                }
            }
        }
        return vm.getRoot(st.nsRoot!)
    }

    func loadAndEvaluate(vm: JSVM, path: String, isJSON: Bool = false) throws -> JSValue {
        let absPath = URL(fileURLWithPath: path).standardizedFileURL.path
        let st = try loadState(vm: vm, path: absPath, isJSON: isJSON)
        var vis: Set<String> = []
        try linkGraph(vm: vm, st, visited: &vis)
        return try evaluateModule(vm: vm, st)
    }
}

private func runSource(
    _ source: String,
    moduleName: String,
    language: SourceLanguage,
    options: CLIOptions,
    vm: JSVM
) throws -> JSValue {
    let result: JSValue
    if options.aot {
        let out = try vm.evaluateAOT(source, moduleName: moduleName, language: language)
        result = out.result
        withExtendedLifetime(out.library) {
            _ = try? vm.drainMicrotasks()
        }
    } else {
        result = try vm.evaluate(source, moduleName: moduleName, language: language)
        _ = try vm.drainMicrotasks()
    }
    return result
}

private func runFile(path: String, options: CLIOptions) throws {
    let data: Data
    do {
        data = try Data(contentsOf: URL(fileURLWithPath: path))
    } catch {
        fail("cannot read '\(path)': \(error.localizedDescription)")
    }

    let isBytecode = data.withUnsafeBytes { BytecodeModule.isSerialized($0) }
    let vm = try makeVM(options: options)
    let loader = CLIModuleLoader(options: options)
    vm.dynamicImportHandler = { vm, referrer, specifier, _, _ in
        let resolved = loader.resolvePath(referrer: referrer, specifier: specifier)
        return try loader.loadAndEvaluate(vm: vm, path: resolved)
    }
    let result: JSValue

    if isBytecode {
        if options.aot {
            let bytecode = try data.withUnsafeBytes { try BytecodeModule(serialized: $0) }
            let lib = try ClangAOTDriver.compileAndLoad(bytecode)
            result = try vm.withBoundary {
                let loaded = try vm.loadModule(bytecode, sourceURL: path)
                try vm.registerAOTModule(lib.modulePointer, for: loaded)
                let res = try vm.run(loaded)
                _ = try vm.drainMicrotasks()
                return res
            }
            withExtendedLifetime(lib) {}
        } else {
            let image = try MappedBytecodeImage(contentsOfFile: path)
            result = try vm.withBoundary {
                let loaded = try vm.loadMappedModule(image, sourceURL: path)
                let res = try vm.run(loaded)
                _ = try vm.drainMicrotasks()
                return res
            }
        }
    } else {
        guard let source = String(data: data, encoding: .utf8) else {
            fail("'\(path)' is not valid UTF-8")
        }
        if options.forceModule || looksLikeESModule(path: path, source: source) {
            result = try vm.withBoundary {
                let res = try loader.loadAndEvaluate(vm: vm, path: path)
                _ = try vm.drainMicrotasks()
                return res
            }
            withExtendedLifetime(loader.keptAOTLibraries) {}
        } else {
            let language = parseLanguage(path: path, override: options.languageOverride)
            result = try runSource(
                source,
                moduleName: options.moduleName ?? path,
                language: language,
                options: options,
                vm: vm
            )
        }
    }

    if options.printResult {
        print(vm.toDisplayString(result))
    }
}

private func runEval(code: String, options: CLIOptions) throws {
    let vm = try makeVM(options: options)
    let loader = CLIModuleLoader(options: options)
    vm.dynamicImportHandler = { vm, referrer, specifier, _, _ in
        let resolved = loader.resolvePath(referrer: referrer, specifier: specifier)
        return try loader.loadAndEvaluate(vm: vm, path: resolved)
    }
    let language = options.languageOverride ?? .javaScript
    let result = try runSource(
        code,
        moduleName: options.moduleName ?? "<eval>",
        language: language,
        options: options,
        vm: vm
    )
    if options.printResult {
        print(vm.toDisplayString(result))
    }
}

private func runCompile(inputPath: String, outputPath: String, options: CLIOptions) throws {
    let source: String
    do {
        source = try String(contentsOfFile: inputPath, encoding: .utf8)
    } catch {
        fail("cannot read '\(inputPath)': \(error.localizedDescription)")
    }
    let language = parseLanguage(path: inputPath, override: options.languageOverride)
    let module = try JSCompiler.compile(
        source,
        moduleName: options.moduleName ?? inputPath,
        language: language
    )
    try Data(module.serialized()).write(to: URL(fileURLWithPath: outputPath))
}

private func runEmitC(inputPath: String, options: CLIOptions) throws {
    let source: String
    do {
        source = try String(contentsOfFile: inputPath, encoding: .utf8)
    } catch {
        fail("cannot read '\(inputPath)': \(error.localizedDescription)")
    }
    let language = parseLanguage(path: inputPath, override: options.languageOverride)
    let module = try JSCompiler.compile(
        source,
        moduleName: options.moduleName ?? inputPath,
        language: language
    )
    let cSource = try AOTEmitter.emitCModule(module)
    print(cSource)
}

private func runREPL(options: CLIOptions) throws {
    let vm = try makeVM(options: options)
    var tsMode = options.languageOverride == .typeScript
    let interactive = isatty(STDIN_FILENO) != 0

    if interactive {
        let langLabel = tsMode ? "TypeScript" : "JavaScript"
        print("Chamois REPL (\(langLabel) mode). Type .help for commands, .exit to quit.")
    }

    var lineNumber = 0
    while true {
        if interactive {
            fputs(tsMode ? "ts> " : "> ", stdout)
            fflush(stdout)
        }
        guard let line = readLine() else {
            if interactive { print("") }
            break
        }
        let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty { continue }

        switch trimmed {
        case ".exit", ".quit":
            return
        case ".help":
            print("""
            REPL commands:
              .ts     Toggle TypeScript mode (currently \(tsMode ? "on" : "off"))
              .gc     Run a full garbage collection cycle
              .help   Show this help message
              .exit   Exit the REPL
            """)
            continue
        case ".ts":
            tsMode.toggle()
            print("TypeScript mode: \(tsMode ? "on" : "off")")
            continue
        case ".gc":
            try vm.collectMajorGC()
            print("GC complete.")
            continue
        default:
            break
        }

        lineNumber += 1
        do {
            let result = try runSource(
                line,
                moduleName: "<repl:\(lineNumber)>",
                language: tsMode ? .typeScript : .javaScript,
                options: options,
                vm: vm
            )
            print(vm.toDisplayString(result))
        } catch {
            writeStderr("\(error)\n")
        }
    }
}

private enum Command {
    case run(path: String)
    case eval(code: String)
    case compile(input: String, output: String)
    case emitC(path: String)
    case repl
}

private func parseArguments(_ rawArgs: [String]) -> (Command, CLIOptions) {
    var options = CLIOptions()
    var args = ArraySlice(rawArgs)

    if args.isEmpty {
        return (.repl, options)
    }

    var subcommand: String?
    if let first = args.first, ["run", "eval", "compile", "emit-c", "repl"].contains(first) {
        subcommand = args.removeFirst()
    }

    var evalSnippet: String?
    var positionals: [String] = []

    while let arg = args.popFirst() {
        switch arg {
        case "-h", "--help":
            print(usageText)
            exit(0)
        case "--aot":
            options.aot = true
        case "--ts", "--typescript":
            options.languageOverride = .typeScript
        case "--js", "--javascript":
            options.languageOverride = .javaScript
        case "--module", "--esm":
            options.forceModule = true
        case "-p", "--print":
            options.printResult = true
            if subcommand == nil, evalSnippet == nil, let next = args.first, !next.hasPrefix("-") {
                evalSnippet = args.removeFirst()
            }
        case "-e", "--eval":
            guard let code = args.popFirst() else { fail("\(arg) requires a code string") }
            evalSnippet = code
        case "-o", "--output":
            guard let path = args.popFirst() else { fail("\(arg) requires an output path") }
            options.outputPath = path
        case "--module-name":
            guard let name = args.popFirst() else { fail("--module-name requires a name") }
            options.moduleName = name
        case "--fuel":
            guard let raw = args.popFirst(), let n = Int64(raw), n > 0 else {
                fail("--fuel requires a positive integer")
            }
            options.fuel = n
        case "--nursery-mb":
            guard let raw = args.popFirst(), let n = Int(raw), n > 0 else {
                fail("--nursery-mb requires a positive integer")
            }
            options.nurseryMB = n
        case "--old-mb":
            guard let raw = args.popFirst(), let n = Int(raw), n > 0 else {
                fail("--old-mb requires a positive integer")
            }
            options.oldMB = n
        case "--":
            positionals.append(contentsOf: args)
            args.removeAll()
        default:
            if arg.hasPrefix("-") {
                fail("unknown option '\(arg)' (try --help)")
            }
            positionals.append(arg)
        }
    }

    if let snippet = evalSnippet {
        return (.eval(code: snippet), options)
    }

    switch subcommand {
    case "repl":
        if !positionals.isEmpty { fail("repl does not accept positional arguments") }
        return (.repl, options)
    case "eval":
        guard !positionals.isEmpty else { fail("eval requires a code string") }
        return (.eval(code: positionals.joined(separator: " ")), options)
    case "compile":
        guard let input = positionals.first, positionals.count == 1 else {
            fail("usage: chamois compile <input.js|ts> -o <output.chbc>")
        }
        guard let output = options.outputPath else {
            fail("compile requires -o <output.chbc>")
        }
        return (.compile(input: input, output: output), options)
    case "emit-c":
        guard let input = positionals.first, positionals.count == 1 else {
            fail("usage: chamois emit-c <input.js|ts>")
        }
        return (.emitC(path: input), options)
    case "run", nil:
        guard let path = positionals.first, positionals.count == 1 else {
            if subcommand == nil && positionals.isEmpty {
                return (.repl, options)
            }
            fail("expected a single file path (try --help)")
        }
        return (.run(path: path), options)
    default:
        fail("unknown command '\(subcommand ?? "")'")
    }
}

private func runCLI() {
    let (command, options) = parseArguments(Array(CommandLine.arguments.dropFirst()))

    do {
        switch command {
        case .run(let path):
            try runFile(path: path, options: options)
        case .eval(let code):
            try runEval(code: code, options: options)
        case .compile(let input, let output):
            try runCompile(inputPath: input, outputPath: output, options: options)
        case .emitC(let path):
            try runEmitC(inputPath: path, options: options)
        case .repl:
            try runREPL(options: options)
        }
    } catch {
        fail("\(error)")
    }
}

runCLI()
