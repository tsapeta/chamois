import Chamois
import Foundation

final class REPLSession {
    private let baseOptions: CLIOptions
    private var tsMode: Bool
    private var aotMode: Bool
    private var vm: JSVM
    private var timers: JSTimerScheduler
    private var moduleLoader: CLIModuleLoader
    private var inspector: REPLInspector
    private var keptAOTLibraries: [CompiledAOTLibrary] = []
    private let editor = REPLEditor()
    private var lineNumber = 0
    private var emptyCtrlCCount = 0

    static let dotCommands: [String] = [
        ".aot", ".c", ".clear", ".exit", ".gc", ".help", ".load", ".quit", ".reset", ".stats", ".ts",
    ]

    init(options: CLIOptions) throws {
        self.baseOptions = options
        self.tsMode = options.languageOverride == .typeScript
        self.aotMode = options.aot
        let (vm, timers) = try makeVM(options: options)
        self.vm = vm
        self.timers = timers
        self.moduleLoader = CLIModuleLoader(options: options)
        self.inspector = try REPLInspector(vm: self.vm)
        wireDynamicImport()
    }

    private func wireDynamicImport() {
        let loader = self.moduleLoader
        vm.dynamicImportHandler = { vm, referrer, specifier, _, _ in
            let resolved = try loader.resolveModule(referrer: referrer, specifier: specifier, isRequire: false)
            return try loader.loadAndEvaluate(vm: vm, path: resolved.path, formatOverride: resolved.format)
        }
    }

    private func resetContext() throws {
        var opts = baseOptions
        opts.aot = aotMode
        let (newVM, newTimers) = try makeVM(options: opts)
        let newLoader = CLIModuleLoader(options: opts)
        let newInspector = try REPLInspector(vm: newVM)
        // Release pinned timer roots before swapping out the old VM.
        self.timers.clearAll(on: self.vm)
        // Swap live references first so old VM tears down before its AOT dylibs close.
        self.inspector = newInspector
        self.timers = newTimers
        self.vm = newVM
        self.moduleLoader = newLoader
        self.keptAOTLibraries.removeAll()
        self.lineNumber = 0
        wireDynamicImport()
    }

    private var currentLanguage: SourceLanguage {
        tsMode ? .typeScript : .javaScript
    }

    private func primaryPrompt() -> String {
        let tag: String
        switch (tsMode, aotMode) {
        case (false, false): tag = "chamois> "
        case (true, false):  tag = "chamois:ts> "
        case (false, true):  tag = "chamois:aot> "
        case (true, true):   tag = "chamois:ts:aot> "
        }
        if editor.useColor {
            return "\u{1B}[33m\(tag)\u{1B}[0m"
        }
        return tag
    }

    private func continuationPrompt() -> String {
        if editor.useColor {
            return "\u{1B}[90m... \u{1B}[0m"
        }
        return "... "
    }

    private func color(_ code: String, _ text: String) -> String {
        editor.useColor ? "\u{1B}[\(code)m\(text)\u{1B}[0m" : text
    }

    func run() throws {
        defer { editor.saveHistory() }

        if editor.isInteractive {
            let langLabel = tsMode ? "TypeScript" : "JavaScript"
            let execLabel = aotMode ? "C11 AOT" : "Interpreter"
            let title = color("1;33", "Chamois REPL")
            let meta = color("90", "(\(langLabel), \(execLabel))")
            print("\(title) \(meta) - Type .help for commands, .exit or Ctrl+D to quit.")
        }

        var bufferLines: [String] = []

        while true {
            let prompt = bufferLines.isEmpty ? primaryPrompt() : continuationPrompt()
            let readResult = editor.readLine(prompt: prompt) { [weak self] line, cursor in
                guard let self else {
                    return REPLCompletionResult(replaceStart: cursor, candidates: [])
                }
                return self.inspector.complete(
                    line: line,
                    cursor: cursor,
                    dotCommands: Self.dotCommands,
                    tsMode: self.tsMode
                )
            }

            switch readResult {
            case .eof:
                return
            case .interrupted:
                if !bufferLines.isEmpty {
                    bufferLines.removeAll()
                    emptyCtrlCCount = 0
                } else {
                    emptyCtrlCCount += 1
                    if emptyCtrlCCount >= 2 {
                        return
                    }
                    print(color("90", "(To exit, press Ctrl+C again or Ctrl+D or type .exit)"))
                }
                continue
            case .line(let line):
                emptyCtrlCCount = 0
                let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)

                if bufferLines.isEmpty {
                    if trimmed.isEmpty { continue }
                    if trimmed.hasPrefix(".") {
                        editor.addHistory(trimmed)
                        if handleDotCommand(trimmed) {
                            return
                        }
                        continue
                    }
                } else if trimmed.isEmpty {
                    // Blank line inside multi-line input: if delimiters are balanced, evaluate now.
                    let joined = bufferLines.joined(separator: "\n")
                    if !hasUnclosedDelimiters(joined) {
                        bufferLines.removeAll()
                        editor.addHistory(joined)
                        evaluateAndPrint(joined)
                        continue
                    }
                }

                bufferLines.append(line)
                let candidate = bufferLines.joined(separator: "\n")
                if needsMoreInput(candidate, language: currentLanguage) {
                    continue
                }

                bufferLines.removeAll()
                editor.addHistory(candidate)
                evaluateAndPrint(candidate)
            }
        }
    }

    /// Returns `true` if the REPL should exit.
    private func handleDotCommand(_ commandLine: String) -> Bool {
        let parts = commandLine.split(maxSplits: 1, whereSeparator: { $0 == " " || $0 == "\t" })
        let cmd = String(parts[0])
        let arg = parts.count > 1 ? String(parts[1]).trimmingCharacters(in: .whitespaces) : ""

        switch cmd {
        case ".exit", ".quit":
            return true

        case ".help":
            print("""
            \(color("1", "REPL commands:"))
              .ts              Toggle TypeScript mode (currently \(tsMode ? "on" : "off"))
              .aot             Toggle C11 native AOT mode (currently \(aotMode ? "on" : "off"))
              .c <code|file>   Print generated C11 AOT source for code or a file
              .load <file>     Load and run a JS, TS, ESM, or .chbc file in this session
              .clear, .reset   Reset the VM context and globals
              .gc              Run minor + major GC and show heap stats
              .stats           Show heap usage, mode, and loaded AOT module count
              .help            Show this help message
              .exit, .quit     Exit the REPL

            \(color("1", "Shortcuts & variables:"))
              Tab              Complete globals, lexical bindings, properties, or .commands
              Up / Down        Navigate persistent history (~/.chamois_history)
              Ctrl+A / Ctrl+E  Move to start / end of line (Ctrl+K/U/W edit, Ctrl+L clear)
              _ / _error       Last evaluated result / last thrown error
            """)

        case ".ts":
            tsMode.toggle()
            print("TypeScript mode: \(color("33", tsMode ? "on" : "off"))")

        case ".aot":
            aotMode.toggle()
            moduleLoader.options.aot = aotMode
            print("C11 AOT mode: \(color("33", aotMode ? "on" : "off"))")

        case ".clear", ".reset":
            do {
                try resetContext()
                print(color("90", "VM context cleared."))
            } catch {
                writeStderr("\(color("31", "Error")): \(error)\n")
            }

        case ".gc":
            do {
                let beforeNursery = vm.heap.nurseryUsedBytes
                let beforeOld = vm.heap.oldUsedBytes
                try vm.collectMinorGC()
                try vm.collectMajorGC()
                let afterNursery = vm.heap.nurseryUsedBytes
                let afterOld = vm.heap.oldUsedBytes
                print("GC complete. Nursery: \(formatBytes(beforeNursery)) -> \(formatBytes(afterNursery)), Old: \(formatBytes(beforeOld)) -> \(formatBytes(afterOld))")
            } catch {
                writeStderr("\(color("31", "GC error")): \(error)\n")
            }

        case ".stats":
            let nurseryUsed = formatBytes(vm.heap.nurseryUsedBytes)
            let nurseryCap = formatBytes(vm.heap.nurseryCapacityBytes)
            let oldUsed = formatBytes(vm.heap.oldUsedBytes)
            let oldCap = formatBytes(vm.heap.oldCapacityBytes)
            let extBytes = formatBytes(vm.heap.externalBytes)
            let aotCount = keptAOTLibraries.count + moduleLoader.keptAOTLibraries.count
            print("""
            Mode:      \(tsMode ? "TypeScript" : "JavaScript") / \(aotMode ? "C11 AOT" : "Interpreter")
            Nursery:   \(nurseryUsed) / \(nurseryCap)
            Old gen:   \(oldUsed) / \(oldCap) (max \(formatBytes(vm.heap.oldMaxCapacityBytes)))
            External:  \(extBytes)
            AOT libs:  \(aotCount) loaded
            """)

        case ".c":
            guard !arg.isEmpty else {
                writeStderr("Usage: .c <code|file>\n")
                return false
            }
            do {
                let src: String
                let lang: SourceLanguage
                let modName: String
                var isDir: ObjCBool = false
                if FileManager.default.fileExists(atPath: arg, isDirectory: &isDir), !isDir.boolValue {
                    src = try String(contentsOfFile: arg, encoding: .utf8)
                    lang = parseLanguage(path: arg, override: tsMode ? .typeScript : nil)
                    modName = arg
                } else {
                    src = arg
                    lang = currentLanguage
                    modName = "<repl:emit-c>"
                }
                let bc = try JSCompiler.compile(src, moduleName: modName, language: lang)
                let cSrc = try AOTEmitter.emitCModule(bc)
                print(cSrc)
            } catch {
                writeStderr("\(color("31", "Error")): \(error)\n")
            }

        case ".load":
            guard !arg.isEmpty else {
                writeStderr("Usage: .load <file>\n")
                return false
            }
            loadFileIntoSession(path: arg)

        default:
            writeStderr("Unknown REPL command '\(cmd)'. Type .help for available commands.\n")
        }
        return false
    }

    private static func expandTildePath(_ path: String) -> String {
        guard path == "~" || path.hasPrefix("~/") || path.hasPrefix("~\\") else {
            return path
        }
        let env = ProcessInfo.processInfo.environment
        guard let home = env["HOME"] ?? env["USERPROFILE"], !home.isEmpty else {
            return path
        }
        if path == "~" { return home }
        return home + String(path.dropFirst())
    }

    private func loadFileIntoSession(path: String) {
        let resolvedPath = Self.expandTildePath(path)
        do {
            let data = try Data(contentsOf: URL(fileURLWithPath: resolvedPath))
            let isBytecode = data.withUnsafeBytes { BytecodeModule.isSerialized($0) }
            let result: JSValue
            if isBytecode {
                if aotMode {
                    let bc = try data.withUnsafeBytes { try BytecodeModule(serialized: $0) }
                    let lib = try ClangAOTDriver.compileAndLoad(bc)
                    keptAOTLibraries.append(lib)
                    result = try vm.withBoundary {
                        let loaded = try vm.loadModule(bc, sourceURL: resolvedPath)
                        try vm.registerAOTModule(lib.modulePointer, for: loaded)
                        let r = try vm.run(loaded)
                        let rPin = vm.pinRoot(r)
                        defer { vm.unpinRoot(rPin) }
                        _ = try? vm.drainMicrotasks()
                        _ = try? timers.fireDueTimers(on: vm, maxFires: 1024)
                        return vm.getRoot(rPin)
                    }
                } else {
                    let image = try MappedBytecodeImage(contentsOfFile: resolvedPath)
                    result = try vm.withBoundary {
                        let loaded = try vm.loadMappedModule(image, sourceURL: resolvedPath)
                        let r = try vm.run(loaded)
                        let rPin = vm.pinRoot(r)
                        defer { vm.unpinRoot(rPin) }
                        _ = try? vm.drainMicrotasks()
                        _ = try? timers.fireDueTimers(on: vm, maxFires: 1024)
                        return vm.getRoot(rPin)
                    }
                }
            } else {
                guard let source = String(data: data, encoding: .utf8) else {
                    writeStderr("\(color("31", "Error")): '\(path)' is not valid UTF-8\n")
                    return
                }
                if looksLikeESModule(path: resolvedPath, source: source) {
                    result = try vm.withBoundary {
                        let r = try moduleLoader.loadAndEvaluate(vm: vm, path: resolvedPath)
                        let rPin = vm.pinRoot(r)
                        defer { vm.unpinRoot(rPin) }
                        _ = try? vm.drainMicrotasks()
                        _ = try? timers.fireDueTimers(on: vm, maxFires: 1024)
                        return vm.getRoot(rPin)
                    }
                } else {
                    let lang = parseLanguage(path: resolvedPath, override: nil)
                    result = try executeScript(source, moduleName: resolvedPath, language: lang)
                }
            }
            try? vm.setGlobal("_", result)
            print(inspector.format(result, useColor: editor.useColor))
        } catch {
            recordError(error)
            writeStderr("\(formatError(error))\n")
        }
    }

    private func evaluateAndPrint(_ rawSource: String) {
        lineNumber += 1
        let modName = "<repl:\(lineNumber)>"
        let lang = currentLanguage

        do {
            let result = try evaluateREPLSource(rawSource, moduleName: modName, language: lang)
            try? vm.setGlobal("_", result)
            print(inspector.format(result, useColor: editor.useColor))
        } catch {
            recordError(error)
            writeStderr("\(formatError(error))\n")
        }
    }

    private func evaluateREPLSource(_ rawSource: String, moduleName: String, language: SourceLanguage) throws -> JSValue {
        let trimmed = rawSource.trimmingCharacters(in: .whitespacesAndNewlines)

        // 1. Bare object literal `{ a: 1, b: 2 }` -> auto-wrap as `({ a: 1, b: 2 })` if valid expression.
        if trimmed.hasPrefix("{") && trimmed.hasSuffix("}") && !containsTopLevelAwait(trimmed) {
            let wrapped = "(\(trimmed))"
            if (try? JSCompiler.compile(wrapped, moduleName: moduleName, language: language)) != nil {
                return try executeScript(wrapped, moduleName: moduleName, language: language)
            }
        }

        // 2. Top-level `await` support (e.g. `await Promise.resolve(42)` or `const m = await import('./x.ts')`).
        if containsTopLevelAwait(trimmed) {
            if (try? JSCompiler.compile(rawSource, moduleName: moduleName, language: language)) == nil {
                return try executeTopLevelAwait(trimmed, moduleName: moduleName, language: language)
            }
        }

        // 3. Standard JS/TS script execution (interpreter or C11 AOT with retained library).
        return try executeScript(rawSource, moduleName: moduleName, language: language)
    }

    private func executeScript(_ source: String, moduleName: String, language: SourceLanguage) throws -> JSValue {
        let result: JSValue
        if aotMode {
            let out = try vm.evaluateAOT(source, moduleName: moduleName, language: language)
            keptAOTLibraries.append(out.library)
            result = out.result
        } else {
            result = try vm.evaluate(source, moduleName: moduleName, language: language)
        }
        let resPin = vm.pinRoot(result)
        defer { vm.unpinRoot(resPin) }
        _ = try? vm.pollAtomicAsyncWaiters()
        _ = try? vm.drainMicrotasks()
        _ = try? timers.fireDueTimers(on: vm, maxFires: 1024)
        return vm.getRoot(resPin)
    }

    private func executeTopLevelAwait(_ source: String, moduleName: String, language: SourceLanguage) throws -> JSValue {
        let wrapped: String
        let exprCandidate = "(async () => { return (\(source)); })()"
        if (try? JSCompiler.compile(exprCandidate, moduleName: moduleName, language: language)) != nil {
            wrapped = exprCandidate
        } else {
            let hoisted = buildTopLevelAwaitBody(source)
            wrapped = "(async () => { \(hoisted) })()"
        }

        let promiseVal = try executeScript(wrapped, moduleName: moduleName, language: language)
        guard vm.inspectPromiseState(promiseVal) != nil else {
            return promiseVal
        }

        let pPin = vm.pinRoot(promiseVal)
        defer { vm.unpinRoot(pPin) }

        let deadline = ChamoisPlatform.monotonicNanoseconds() &+ 30_000_000_000 // 30s safety cap
        let loop = vm.attachedEventLoop
        while true {
            _ = try? loop?.drainHostCallbacks(on: vm)
            _ = try? vm.pollAtomicAsyncWaiters()
            _ = try? vm.drainMicrotasks()
            if let info = vm.inspectPromiseState(vm.getRoot(pPin)) {
                if info.state == 1 {
                    return info.value
                }
                if info.state == 2 {
                    let msg = inspector.format(info.value, useColor: false)
                    throw VMError.jsException(msg)
                }
            }
            if (try? timers.fireNextDueTimer(on: vm)) == true {
                continue
            }
            if loop?.hasPendingCallbacks == true || vm.hasPendingMicrotasks {
                continue
            }
            let now = ChamoisPlatform.monotonicNanoseconds()
            let hasHostOps = loop?.hasPendingHostOps ?? false
            if (!vm.hasPendingAtomicAsyncWaiters && !timers.hasPending && !hasHostOps) || now >= deadline {
                // Pending promise with no pending timers, host ops, or async waiters: return the Promise object itself.
                return vm.getRoot(pPin)
            }
            let maxSleepNs: UInt64 = 1_000_000 // 1 ms
            let sleepNs: UInt64
            if let nextDl = timers.nextDeadlineNanoseconds {
                sleepNs = nextDl > now ? min(nextDl - now, maxSleepNs) : 0
            } else {
                sleepNs = maxSleepNs
            }
            if sleepNs > 0 {
                let sleepUs = UInt32(min((sleepNs + 999) / 1_000, UInt64(UInt32.max)))
                if let loop {
                    if !loop.hasPendingCallbacks {
                        ChamoisPlatform.sleepMicroseconds(sleepUs)
                    }
                } else {
                    ChamoisPlatform.sleepMicroseconds(sleepUs)
                }
            }
        }
    }

    /// Rewrites top-level `const`/`let`/`var` declarations in an async-wrapped REPL snippet so
    /// newly bound variables persist on `globalThis` for subsequent REPL lines.
    private func buildTopLevelAwaitBody(_ source: String) -> String {
        let names = extractTopLevelDeclaredNames(source)
        if names.isEmpty {
            return source
        }
        let publishes = names.map { "globalThis.\($0) = \($0);" }.joined(separator: " ")
        return "\(source);\n\(publishes)"
    }

    private func extractTopLevelDeclaredNames(_ source: String) -> [String] {
        var names: [String] = []
        let trimmed = source.trimmingCharacters(in: .whitespacesAndNewlines)
        let prefixes = ["const ", "let ", "var "]
        guard let matchedPrefix = prefixes.first(where: { trimmed.hasPrefix($0) }) else {
            return []
        }
        let rest = String(trimmed.dropFirst(matchedPrefix.count)).trimmingCharacters(in: .whitespaces)
        if rest.hasPrefix("{") || rest.hasPrefix("[") {
            let openCh = rest.first!
            let closeCh: Character = openCh == "{" ? "}" : "]"
            var depth = 0
            var pattern = ""
            for ch in rest {
                if ch == openCh { depth += 1 }
                else if ch == closeCh {
                    depth -= 1
                    if depth == 0 {
                        pattern.append(ch)
                        break
                    }
                }
                pattern.append(ch)
            }
            if openCh == "{" {
                let inner = pattern.dropFirst().dropLast()
                for part in inner.split(separator: ",") {
                    var item = part.trimmingCharacters(in: .whitespaces)
                    if item.hasPrefix("...") { item = String(item.dropFirst(3)) }
                    if let eq = item.firstIndex(of: "=") { item = String(item[..<eq]).trimmingCharacters(in: .whitespaces) }
                    if let colon = item.firstIndex(of: ":") {
                        item = String(item[item.index(after: colon)...]).trimmingCharacters(in: .whitespaces)
                    }
                    if isValidIdent(item) { names.append(item) }
                }
            } else {
                let inner = pattern.dropFirst().dropLast()
                for part in inner.split(separator: ",") {
                    var item = part.trimmingCharacters(in: .whitespaces)
                    if item.hasPrefix("...") { item = String(item.dropFirst(3)) }
                    if let eq = item.firstIndex(of: "=") { item = String(item[..<eq]).trimmingCharacters(in: .whitespaces) }
                    if isValidIdent(item) { names.append(item) }
                }
            }
            return names
        }
        var ident = ""
        for ch in rest {
            if ch.isLetter || ch.isNumber || ch == "_" || ch == "$" {
                ident.append(ch)
            } else {
                break
            }
        }
        if isValidIdent(ident) { names.append(ident) }
        return names
    }

    private func isValidIdent(_ s: String) -> Bool {
        guard let first = s.first, first.isLetter || first == "_" || first == "$" else { return false }
        return s.allSatisfy { $0.isLetter || $0.isNumber || $0 == "_" || $0 == "$" }
    }

    private func recordError(_ error: Error) {
        let msg = "\(error)"
        if let str = try? vm.allocString(msg) {
            try? vm.setGlobal("_error", str)
        }
    }

    private func formatError(_ error: Error) -> String {
        let raw = "\(error)"
        if raw.hasPrefix("VMError.jsException(\"") && raw.hasSuffix("\")") {
            let inner = String(raw.dropFirst("VMError.jsException(\"".count).dropLast(2))
            return color("31", inner)
        }
        if case let VMError.jsException(msg) = error {
            return color("31", "Uncaught \(msg)")
        }
        return color("31", raw)
    }

    private func formatBytes(_ bytes: Int) -> String {
        if bytes >= 1024 * 1024 {
            return String(format: "%.2f MiB", Double(bytes) / (1024.0 * 1024.0))
        }
        if bytes >= 1024 {
            return String(format: "%.1f KiB", Double(bytes) / 1024.0)
        }
        return "\(bytes) B"
    }

    // MARK: - Lexical Analysis Helpers (Multi-line & Top-Level Await)

    private func needsMoreInput(_ source: String, language: SourceLanguage) -> Bool {
        if hasUnclosedDelimiters(source) {
            return true
        }
        let trimmed = source.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.hasPrefix("{") && trimmed.hasSuffix("}") {
            if (try? JSCompiler.compile("(\(trimmed))", moduleName: "<repl:probe>", language: language)) != nil {
                return false
            }
        }
        if containsTopLevelAwait(trimmed) {
            let exprCandidate = "(async () => { return (\(trimmed)); })()"
            if (try? JSCompiler.compile(exprCandidate, moduleName: "<repl:probe>", language: language)) != nil {
                return false
            }
            let stmtCandidate = "(async () => { \(trimmed) })()"
            if (try? JSCompiler.compile(stmtCandidate, moduleName: "<repl:probe>", language: language)) != nil {
                return false
            }
        }
        do {
            _ = try JSCompiler.compile(source, moduleName: "<repl:probe>", language: language)
            return false
        } catch {
            let desc = "\(error)".lowercased()
            return desc.contains("got eof")
                || desc.contains("unexpected eof")
                || desc.contains("unterminated")
                || desc.contains("unexpected end")
        }
    }

    private func hasUnclosedDelimiters(_ source: String) -> Bool {
        let chars = Array(source)
        let n = chars.count
        var i = 0
        var parens = 0
        var brackets = 0
        var braces = 0
        var templateBraceStack: [Int] = []
        var inTemplate = false

        while i < n {
            let c = chars[i]

            if inTemplate {
                if c == "\\" {
                    i += 2
                    continue
                }
                if c == "`" {
                    inTemplate = false
                    i += 1
                    continue
                }
                if c == "$" && i + 1 < n && chars[i + 1] == "{" {
                    templateBraceStack.append(braces)
                    braces += 1
                    inTemplate = false
                    i += 2
                    continue
                }
                i += 1
                continue
            }

            // Line comment
            if c == "/" && i + 1 < n && chars[i + 1] == "/" {
                i += 2
                while i < n && chars[i] != "\n" { i += 1 }
                continue
            }
            // Block comment
            if c == "/" && i + 1 < n && chars[i + 1] == "*" {
                i += 2
                var closed = false
                while i + 1 < n {
                    if chars[i] == "*" && chars[i + 1] == "/" {
                        i += 2
                        closed = true
                        break
                    }
                    i += 1
                }
                if !closed { return true }
                continue
            }
            // Single / double quoted string (only spans single line unless line-escaped)
            if c == "'" || c == "\"" {
                let quote = c
                i += 1
                while i < n {
                    if chars[i] == "\\" {
                        if i + 1 >= n { return true }
                        i += 2
                        continue
                    }
                    if chars[i] == quote {
                        i += 1
                        break
                    }
                    if chars[i] == "\n" {
                        break
                    }
                    i += 1
                }
                continue
            }
            if c == "`" {
                inTemplate = true
                i += 1
                continue
            }

            switch c {
            case "(": parens += 1
            case ")": parens -= 1
            case "[": brackets += 1
            case "]": brackets -= 1
            case "{": braces += 1
            case "}":
                braces -= 1
                if let expected = templateBraceStack.last, braces == expected {
                    templateBraceStack.removeLast()
                    inTemplate = true
                }
            default:
                break
            }
            i += 1
        }

        return inTemplate || parens > 0 || brackets > 0 || braces > 0
    }

    private func containsTopLevelAwait(_ source: String) -> Bool {
        let chars = Array(source)
        let n = chars.count
        var i = 0
        var braceDepth = 0
        var prevNonSpace: Character? = nil

        while i < n {
            let c = chars[i]
            if c == " " || c == "\t" || c == "\n" || c == "\r" {
                i += 1
                continue
            }
            if c == "/" && i + 1 < n && chars[i + 1] == "/" {
                i += 2
                while i < n && chars[i] != "\n" { i += 1 }
                continue
            }
            if c == "/" && i + 1 < n && chars[i + 1] == "*" {
                i += 2
                while i + 1 < n && !(chars[i] == "*" && chars[i + 1] == "/") { i += 1 }
                i += 2
                continue
            }
            if c == "'" || c == "\"" || c == "`" {
                let q = c
                i += 1
                while i < n {
                    if chars[i] == "\\" { i += 2; continue }
                    if chars[i] == q { i += 1; break }
                    i += 1
                }
                prevNonSpace = q
                continue
            }
            if c == "{" { braceDepth += 1; prevNonSpace = c; i += 1; continue }
            if c == "}" { braceDepth = max(0, braceDepth - 1); prevNonSpace = c; i += 1; continue }

            if c.isLetter || c == "_" || c == "$" {
                let start = i
                while i < n && (chars[i].isLetter || chars[i].isNumber || chars[i] == "_" || chars[i] == "$") {
                    i += 1
                }
                let word = String(chars[start..<i])
                if braceDepth == 0 && word == "await" && prevNonSpace != "." {
                    // Check not used as a property key (`await: 1`)
                    var j = i
                    while j < n && (chars[j] == " " || chars[j] == "\t") { j += 1 }
                    if j < n && chars[j] != ":" {
                        return true
                    }
                }
                prevNonSpace = chars[i - 1]
                continue
            }
            prevNonSpace = c
            i += 1
        }
        return false
    }
}
