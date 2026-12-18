import Chamois
import Foundation

final class REPLSession {
    private struct UndoEntry {
        let checkpoint: VMCheckpoint
        let transcriptCount: Int
    }

    private struct NamedSnapshot {
        let name: String
        let checkpoint: VMCheckpoint
        let heapBytes: Int
        let captureUs: UInt64
        let transcriptCount: Int
    }

    private final class LoaderBox {
        var loader: CLIModuleLoader
        init(_ loader: CLIModuleLoader) { self.loader = loader }
    }

    private enum CompiledREPLPlan {
        case empty
        case script(BytecodeModule)
        case asyncWrapper(BytecodeModule)
    }

    private struct CachedCompile {
        let source: String
        let language: SourceLanguage
        let moduleName: String
        let plan: CompiledREPLPlan
    }

    private let baseOptions: CLIOptions
    private var tsMode: Bool
    private var aotMode: Bool
    private var jitMode: Bool
    private var previewEnabled: Bool
    private var showTiming: Bool
    private var fuelLimit: Int64?
    private var lastFuelSpent: UInt64 = 0
    private var heapLimitBytes: Int? = nil
    private var vm: JSVM
    private var timers: JSTimerScheduler
    private var moduleLoaderBox: LoaderBox
    private var moduleLoader: CLIModuleLoader { moduleLoaderBox.loader }
    private var inspector: REPLInspector
    private var keptAOTLibraries: [CompiledAOTLibrary] = []
    private let editor = REPLEditor()
    private var lineNumber = 0
    private var emptyCtrlCCount = 0

    // Time-travel checkpoints & transcript
    private let maxUndoSteps = 20
    private var undoStack: [UndoEntry] = []
    private var namedSnapshots: [String: NamedSnapshot] = [:]
    private var snapshotOrder: [String] = []
    private var autoSnapCounter = 0
    private var sessionTranscript: [String] = []

    // Cached quiescent checkpoint captured before each interactive prompt (reused for both
    // ~28 μs live preview rollbacks and pre-eval .undo history with zero duplicate GC).
    private var cachedBaseCheckpoint: VMCheckpoint? = nil
    private var lastCheckpointNs: UInt64 = 0
    // Reused between `needsMoreInput` (on Enter) and `evaluateAndPrint` so each line compiles once.
    private var cachedCompile: CachedCompile? = nil

    static let commandSpecs: [REPLCommandSpec] = [
        REPLCommandSpec(name: "aot",     takesArg: false, optionalArg: false, summary: "Toggle C11 native AOT execution"),
        REPLCommandSpec(name: "bc",      takesArg: true,  optionalArg: false, summary: "Disassemble Chamois register bytecode"),
        REPLCommandSpec(name: "bench",   takesArg: true,  optionalArg: false, summary: "Benchmark expression across Interp / JIT / AOT"),
        REPLCommandSpec(name: "c",       takesArg: true,  optionalArg: false, summary: "Emit generated C11 AOT source"),
        REPLCommandSpec(name: "clear",   takesArg: false, optionalArg: false, summary: "Reset the VM context and globals"),
        REPLCommandSpec(name: "exit",    takesArg: false, optionalArg: false, summary: "Exit the REPL"),
        REPLCommandSpec(name: "fuel",       takesArg: true,  optionalArg: true,  summary: "Set per-eval fuel limit (<n|10k|1m|off>)"),
        REPLCommandSpec(name: "gc",         takesArg: false, optionalArg: false, summary: "Run minor + major GC and show heap stats"),
        REPLCommandSpec(name: "heap-limit", takesArg: true,  optionalArg: true,  summary: "Set runtime heap limit (<512k|4m|off>)"),
        REPLCommandSpec(name: "help",       takesArg: false, optionalArg: false, summary: "Show commands and shortcuts"),
        REPLCommandSpec(name: "jit",     takesArg: false, optionalArg: false, summary: "Toggle opt-in ARM64 runtime JIT"),
        REPLCommandSpec(name: "load",    takesArg: true,  optionalArg: false, summary: "Load and run a JS, TS, ESM, or .chbc file"),
        REPLCommandSpec(name: "preview", takesArg: false, optionalArg: false, summary: "Toggle live checkpoint-isolated result preview"),
        REPLCommandSpec(name: "quit",    takesArg: false, optionalArg: false, summary: "Exit the REPL"),
        REPLCommandSpec(name: "reset",   takesArg: false, optionalArg: false, summary: "Reset the VM context and globals"),
        REPLCommandSpec(name: "restore", takesArg: true,  optionalArg: true,  summary: "Rollback heap to a saved /snap checkpoint"),
        REPLCommandSpec(name: "save",    takesArg: true,  optionalArg: false, summary: "Save evaluated session code to a file"),
        REPLCommandSpec(name: "snap",    takesArg: true,  optionalArg: true,  summary: "Capture a named VMCheckpoint snapshot"),
        REPLCommandSpec(name: "snaps",   takesArg: false, optionalArg: false, summary: "List saved named checkpoints"),
        REPLCommandSpec(name: "stats",   takesArg: false, optionalArg: false, summary: "Show heap usage, mode, and checkpoints"),
        REPLCommandSpec(name: "time",    takesArg: false, optionalArg: false, summary: "Toggle per-eval execution timing"),
        REPLCommandSpec(name: "ts",      takesArg: false, optionalArg: false, summary: "Toggle TypeScript mode"),
        REPLCommandSpec(name: "undo",    takesArg: false, optionalArg: false, summary: "Rewind VM heap to before the last eval"),
    ]

    private static let knownCommandNames: Set<String> = Set(commandSpecs.map(\.name))

    private static let previewBlockedIdents: Set<String> = [
        "console", "print", "fetch", "setTimeout", "setInterval", "setImmediate",
        "clearTimeout", "clearInterval", "process", "require", "import",
        "Atomics", "eval", "Function", "WebSocket", "XMLHttpRequest",
        "queueMicrotask", "Deno", "Bun",
    ]

    init(options: CLIOptions) throws {
        self.baseOptions = options
        self.tsMode = options.languageOverride == .typeScript
        self.aotMode = options.aot
        self.jitMode = options.jit && JSVM.isJITSupported
        self.previewEnabled = true
        self.showTiming = true
        self.fuelLimit = options.fuel
        let (vm, timers) = try makeVM(options: options)
        // Fuel is applied per user eval (never to internal REPL inspector / completion helpers).
        vm.setFuelBudget(nil)
        // Warm lazy global atomics registry before the first prompt so the first eval isn't penalized.
        _ = vm.hasPendingAtomicAsyncWaiters
        self.vm = vm
        self.timers = timers
        self.moduleLoaderBox = LoaderBox(CLIModuleLoader(options: options))
        self.inspector = try REPLInspector(vm: self.vm)
        try wireModuleSystem()
    }

    private static func currentREPLReferrer() -> String {
        URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
            .appendingPathComponent("<repl>")
            .path
    }

    private func currentLoaderOptions() -> CLIOptions {
        var opts = baseOptions
        opts.aot = aotMode
        opts.jit = jitMode
        return opts
    }

    private func wireModuleSystem() throws {
        let box = self.moduleLoaderBox
        vm.dynamicImportHandler = { vm, referrer, specifier, _, _ in
            let effectiveReferrer = (referrer.isEmpty || referrer.hasPrefix("<repl"))
                ? Self.currentREPLReferrer()
                : referrer
            let resolved = try box.loader.resolveModule(referrer: effectiveReferrer, specifier: specifier, isRequire: false)
            return try box.loader.loadAndEvaluate(vm: vm, path: resolved.path, formatOverride: resolved.format)
        }

        // Install global `require(specifier)` + `require.resolve(specifier)` anchored to cwd.
        try vm.withBoundary {
            let requireFn = try vm.registerNativeFunction({ vm, _, args in
                guard let first = args.first, let spec = vm.readString(first), !spec.isEmpty else {
                    throw VMError.jsException("TypeError: require() expects a non-empty string specifier")
                }
                return try box.loader.inner.requireModule(
                    on: vm,
                    specifier: spec,
                    from: Self.currentREPLReferrer()
                )
            }, name: "require", length: 1)
            let requirePin = vm.pinRoot(requireFn)
            defer { vm.unpinRoot(requirePin) }

            let resolveFn = try vm.registerNativeFunction({ vm, _, args in
                guard let first = args.first, let spec = vm.readString(first), !spec.isEmpty else {
                    throw VMError.jsException("TypeError: require.resolve() expects a non-empty string specifier")
                }
                let resolved = try box.loader.resolveModule(
                    referrer: Self.currentREPLReferrer(),
                    specifier: spec,
                    isRequire: true
                )
                return try vm.allocString(resolved.path)
            }, name: "resolve", length: 1)
            let resolvePin = vm.pinRoot(resolveFn)
            defer { vm.unpinRoot(resolvePin) }
            try vm.setProperty(vm.getRoot(requirePin), atomId: vm.internAtom("resolve"), value: vm.getRoot(resolvePin))
            try vm.setGlobal("require", vm.getRoot(requirePin))
        }
    }

    /// Replaces the cached module loader after `vm.rollback(to:)` so no post-checkpoint `HostRoot`
    /// cached inside `JSModuleLoader` can be dereferenced on the rewound VM.
    private func resetModuleCacheAfterRollback() {
        keptAOTLibraries.append(contentsOf: moduleLoaderBox.loader.keptAOTLibraries)
        moduleLoaderBox.loader = CLIModuleLoader(options: currentLoaderOptions())
    }

    private func resetContext() throws {
        let opts = currentLoaderOptions()
        let (newVM, newTimers) = try makeVM(options: opts)
        newVM.setFuelBudget(nil)
        if let limit = heapLimitBytes {
            _ = newVM.setHeapLimit(limit)
        }
        let newBox = LoaderBox(CLIModuleLoader(options: opts))
        let newInspector = try REPLInspector(vm: newVM)
        self.timers.clearAll(on: self.vm)
        self.inspector = newInspector
        self.timers = newTimers
        self.vm = newVM
        self.moduleLoaderBox = newBox
        self.keptAOTLibraries.removeAll()
        self.undoStack.removeAll()
        self.namedSnapshots.removeAll()
        self.snapshotOrder.removeAll()
        self.sessionTranscript.removeAll()
        self.cachedBaseCheckpoint = nil
        self.cachedCompile = nil
        self.lastCheckpointNs = 0
        self.lastFuelSpent = 0
        self.lineNumber = 0
        try wireModuleSystem()
    }

    private var currentLanguage: SourceLanguage {
        tsMode ? .typeScript : .javaScript
    }

    private var execTierLabel: String {
        if aotMode { return "C11 AOT" }
        if jitMode { return "ARM64 JIT" }
        return "Interpreter"
    }

    private func primaryPrompt() -> String {
        if editor.useColor {
            return "\u{1B}[90m>\u{1B}[0m "
        }
        return "> "
    }

    private func continuationPrompt() -> String {
        if editor.useColor {
            return "\u{1B}[90m|\u{1B}[0m "
        }
        return "| "
    }

    private func color(_ code: String, _ text: String) -> String {
        editor.useColor ? "\u{1B}[\(code)m\(text)\u{1B}[0m" : text
    }

    private func formatHeaderLines(maxWidth: Int) -> [String] {
        let lang = tsMode ? "TypeScript" : "JavaScript"
        let tier = execTierLabel
        let heapBytes = vm.heap.nurseryUsedBytes + vm.heap.oldUsedBytes
        let heapText = heapLimitBytes.map { "\(formatBytes(heapBytes)) / \(formatBytes($0))" } ?? formatBytes(heapBytes)
        var metaParts = [heapText]
        if let limit = fuelLimit {
            metaParts.append("fuel:\(formatCompactCount(UInt64(limit)))")
        }
        if !undoStack.isEmpty {
            metaParts.append("undo:\(undoStack.count)")
        }
        if !snapshotOrder.isEmpty {
            metaParts.append("snaps:\(snapshotOrder.count)")
        }
        let metaText = metaParts.joined(separator: " \u{00B7} ")
        let leftPlain = " Chamois v\(chamoisVersion) \u{00B7} \(lang) \u{00B7} \(tier) \u{00B7} \(metaText)"

        let barWidth = max(20, maxWidth)
        let rightCandidates = [
            "/ commands  Tab  ^R  ^J  ^D quit ",
            "/ cmds  Tab  ^R  ^J ",
            "/help ",
            "",
        ]
        let rightPlain = rightCandidates.first(where: { barWidth - leftPlain.count - $0.count >= 2 }) ?? ""

        let styledLeft: String
        if editor.useColor {
            let dot = "\u{1B}[90m \u{00B7} \u{1B}[0m"
            styledLeft = " \u{1B}[1;33mChamois v\(chamoisVersion)\u{1B}[0m\(dot)\u{1B}[36m\(lang)\u{1B}[0m\(dot)\u{1B}[33m\(tier)\u{1B}[0m\(dot)\u{1B}[90m\(metaText)\u{1B}[0m"
        } else {
            styledLeft = leftPlain
        }

        let statusLine: String
        if !rightPlain.isEmpty {
            let pad = String(repeating: " ", count: barWidth - leftPlain.count - rightPlain.count)
            statusLine = styledLeft + pad + color("90", rightPlain)
        } else {
            statusLine = styledLeft
        }

        let rule = color("90", String(repeating: "\u{2500}", count: barWidth))
        return [statusLine, rule]
    }

    /// Distinguishes REPL `/cmd` (and legacy `.cmd`) inputs from JS regex literals (`/foo/g`,
    /// `/hello world/i`), comments (`//`, `/*`), and decimal literals (`.5`).
    private func isREPLCommand(_ raw: String) -> Bool {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !trimmed.contains("\n") else { return false }
        guard let first = trimmed.first, first == "/" || first == "." else { return false }

        if first == "/" {
            if trimmed.hasPrefix("//") || trimmed.hasPrefix("/*") { return false }
            let parts = trimmed.split(maxSplits: 1, whereSeparator: { $0 == " " || $0 == "\t" })
            let tok = String(parts[0].dropFirst())
            guard !tok.isEmpty, tok.allSatisfy({ $0.isASCII && ($0.isLetter || $0 == "-") }) else { return false }
            if Self.knownCommandNames.contains(tok) {
                return true
            }
            // Unknown `/word ...`: if the line compiles as valid JS (e.g. `/hello world/i.test(s)`),
            // execute it as JS rather than reporting an unknown command.
            if (try? JSCompiler.compile(trimmed, moduleName: "<repl:probe>", language: currentLanguage)) != nil {
                return false
            }
            return true
        } else {
            let parts = trimmed.split(maxSplits: 1, whereSeparator: { $0 == " " || $0 == "\t" })
            let tok = String(parts[0].dropFirst())
            guard !tok.isEmpty, tok.allSatisfy({ $0.isASCII && ($0.isLetter || $0 == "-") }) else { return false }
            return Self.knownCommandNames.contains(tok)
        }
    }

    private func refreshBaseCheckpoint() {
        // Skip auto-checkpoint if the heap grew very large (> 16 MiB) so prompts stay instantaneous.
        guard vm.heap.oldUsedBytes <= 16 * 1024 * 1024 else {
            cachedBaseCheckpoint = nil
            return
        }
        let t0 = ChamoisPlatform.monotonicNanoseconds()
        if let cp = try? vm.checkpoint(drainMicrotasks: true) {
            cachedBaseCheckpoint = cp
            lastCheckpointNs = ChamoisPlatform.monotonicNanoseconds() &- t0
        } else {
            cachedBaseCheckpoint = nil
        }
    }

    private func pushUndoCheckpoint(_ cp: VMCheckpoint, transcriptCount: Int) {
        undoStack.append(UndoEntry(checkpoint: cp, transcriptCount: transcriptCount))
        if undoStack.count > maxUndoSteps {
            undoStack.removeFirst(undoStack.count - maxUndoSteps)
        }
    }

    func run() throws {
        defer {
            editor.endPinnedHeader()
            editor.saveHistory()
        }

        if editor.isInteractive {
            editor.beginPinnedHeader(formatHeaderLines(maxWidth: editor.terminalSize().cols))
        }

        var pipedBufferLines: [String] = []

        while true {
            if editor.isInteractive {
                refreshBaseCheckpoint()
                editor.updatePinnedHeader(formatHeaderLines(maxWidth: editor.terminalSize().cols))

                let callbacks = REPLEditorCallbacks(
                    isCommand: { [weak self] text in
                        guard let self else { return false }
                        return self.isREPLCommand(text)
                    },
                    isComplete: { [weak self] text in
                        guard let self else { return true }
                        return !self.needsMoreInput(text, language: self.currentLanguage)
                    },
                    highlight: { [weak self] text, cursor in
                        guard let self else {
                            return text.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
                        }
                        return REPLHighlighter.highlight(
                            text,
                            cursor: cursor >= 0 ? cursor : nil,
                            tsMode: self.tsMode,
                            useColor: self.editor.useColor
                        )
                    },
                    complete: { [weak self] text, cursor in
                        guard let self else {
                            return REPLCompletionResult(replaceStart: cursor, items: [])
                        }
                        return self.inspector.complete(
                            line: text,
                            cursor: cursor,
                            commands: Self.commandSpecs,
                            snapshotNames: self.snapshotOrder,
                            tsMode: self.tsMode
                        )
                    },
                    preview: { [weak self] text, maxWidth in
                        guard let self else { return nil }
                        return self.computeLivePreview(text, maxWidth: maxWidth)
                    },
                    headerLines: { [weak self] maxWidth in
                        guard let self else { return [] }
                        return self.formatHeaderLines(maxWidth: maxWidth)
                    }
                )

                let readResult = editor.readInput(
                    prompt: primaryPrompt(),
                    continuationPrompt: continuationPrompt(),
                    callbacks: callbacks
                )

                switch readResult {
                case .eof:
                    return
                case .interrupted:
                    emptyCtrlCCount += 1
                    if emptyCtrlCCount >= 2 {
                        return
                    }
                    print(color("90", "(Press Ctrl+C again, Ctrl+D, or type /exit to quit)"))
                    continue
                case .line(let source):
                    emptyCtrlCCount = 0
                    let trimmed = source.trimmingCharacters(in: .whitespacesAndNewlines)
                    if trimmed.isEmpty { continue }
                    if isREPLCommand(trimmed) {
                        editor.addHistory(trimmed)
                        if handleCommand(trimmed) {
                            return
                        }
                        continue
                    }
                    editor.addHistory(source)
                    evaluateAndPrint(source)
                }
            } else {
                // Non-interactive / piped mode: read line-by-line and accumulate incomplete multi-line blocks.
                let prompt = pipedBufferLines.isEmpty ? primaryPrompt() : continuationPrompt()
                let readResult = editor.readInput(
                    prompt: prompt,
                    continuationPrompt: continuationPrompt(),
                    callbacks: REPLEditorCallbacks()
                )
                switch readResult {
                case .eof:
                    if !pipedBufferLines.isEmpty {
                        let leftover = pipedBufferLines.joined(separator: "\n")
                        pipedBufferLines.removeAll()
                        evaluateAndPrint(leftover)
                    }
                    return
                case .interrupted:
                    pipedBufferLines.removeAll()
                    continue
                case .line(let line):
                    let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
                    if pipedBufferLines.isEmpty {
                        if trimmed.isEmpty { continue }
                        if isREPLCommand(trimmed) {
                            if handleCommand(trimmed) {
                                return
                            }
                            continue
                        }
                    } else if trimmed.isEmpty {
                        let joined = pipedBufferLines.joined(separator: "\n")
                        if !hasUnclosedDelimiters(joined) {
                            pipedBufferLines.removeAll()
                            evaluateAndPrint(joined)
                            continue
                        }
                    }
                    pipedBufferLines.append(line)
                    let candidate = pipedBufferLines.joined(separator: "\n")
                    if needsMoreInput(candidate, language: currentLanguage) {
                        continue
                    }
                    pipedBufferLines.removeAll()
                    evaluateAndPrint(candidate)
                }
            }
        }
    }

    // MARK: - Live Speculative Preview (VMCheckpoint-Isolated)

    private func computeLivePreview(_ text: String, maxWidth: Int) -> String? {
        guard previewEnabled,
              editor.isInteractive,
              let baseCP = cachedBaseCheckpoint,
              lastCheckpointNs < 5_000_000 else {
            return nil
        }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              !isREPLCommand(trimmed),
              !containsTopLevelAwait(trimmed),
              isSafeForLivePreview(trimmed),
              !hasUnclosedDelimiters(trimmed) else {
            return nil
        }

        let evalSource: String
        if trimmed.hasPrefix("{") && trimmed.hasSuffix("}") {
            evalSource = "(\(trimmed))"
        } else {
            evalSource = trimmed
        }

        // Compile once as a valid expression before rolling the VM forward for preview.
        guard let bc = try? JSCompiler.compile(evalSource, moduleName: "<repl:preview>", language: currentLanguage) else {
            return nil
        }

        let prevLog = vm.onConsoleLog
        let prevWarn = vm.onConsoleWarn
        let prevErr = vm.onConsoleError
        let prevJit = vm.jitEnabled

        vm.onConsoleLog = { _ in }
        vm.onConsoleWarn = { _ in }
        vm.onConsoleError = { _ in }
        vm.jitEnabled = false
        let previewFuel = fuelLimit.map { min($0, 25_000) } ?? 25_000
        vm.setFuelBudget(previewFuel)

        defer {
            _ = try? vm.rollback(to: baseCP)
            vm.jitEnabled = prevJit
            vm.onConsoleLog = prevLog
            vm.onConsoleWarn = prevWarn
            vm.onConsoleError = prevErr
            vm.setFuelBudget(nil)
        }

        do {
            let val = try vm.withBoundary {
                let loaded = try vm.loadModule(bc, sourceURL: "<repl:preview>")
                return try vm.run(loaded)
            }
            if val.isUndefined { return nil }
            return inspector.formatCompact(val, maxWidth: maxWidth, useColor: editor.useColor)
        } catch {
            return nil
        }
    }

    /// Conservative syntactic guard so live preview only runs on side-effect-free expressions
    /// (on top of the VMCheckpoint rollback + 25k fuel cap + silenced console).
    private func isSafeForLivePreview(_ source: String) -> Bool {
        let forbiddenPrefixes = [
            "const ", "let ", "var ", "function ", "class ", "for ", "for(",
            "while ", "while(", "do ", "do{", "switch ", "switch(",
            "try ", "try{", "throw ", "import ", "export ", "return ",
            "delete ", "debugger", "using ", "interface ", "type ", "enum ",
        ]
        for pfx in forbiddenPrefixes {
            if source.hasPrefix(pfx) { return false }
        }

        let chars = Array(source)
        let n = chars.count
        var i = 0
        while i < n {
            let c = chars[i]
            // Skip strings and comments
            if c == "'" || c == "\"" || c == "`" {
                let q = c
                i += 1
                while i < n {
                    if chars[i] == "\\" { i += 2; continue }
                    if chars[i] == q { i += 1; break }
                    i += 1
                }
                continue
            }
            if c == "/" && i + 1 < n && chars[i + 1] == "/" {
                while i < n && chars[i] != "\n" { i += 1 }
                continue
            }
            if c == "/" && i + 1 < n && chars[i + 1] == "*" {
                i += 2
                while i + 1 < n && !(chars[i] == "*" && chars[i + 1] == "/") { i += 1 }
                i += 2
                continue
            }
            // Reject ++ / --
            if (c == "+" || c == "-") && i + 1 < n && chars[i + 1] == c {
                return false
            }
            // Reject assignment `=` (allow `==`, `===`, `!=`, `!==`, `<=`, `>=`, `=>`)
            if c == "=" {
                let prev: Character? = i > 0 ? chars[i - 1] : nil
                let next: Character? = i + 1 < n ? chars[i + 1] : nil
                if next == "=" || next == ">" {
                    i += 2
                    continue
                }
                if prev == "=" || prev == "!" || prev == "<" || prev == ">" {
                    i += 1
                    continue
                }
                return false
            }
            // Reject host side-effect identifiers
            if c.isLetter || c == "_" || c == "$" {
                let start = i
                while i < n && (chars[i].isLetter || chars[i].isNumber || chars[i] == "_" || chars[i] == "$") {
                    i += 1
                }
                let word = String(chars[start..<i])
                if Self.previewBlockedIdents.contains(word) {
                    return false
                }
                continue
            }
            i += 1
        }
        return true
    }

    // MARK: - Slash Commands (with silent legacy `.cmd` aliases)

    /// Returns `true` if the REPL should exit.
    private func handleCommand(_ commandLine: String) -> Bool {
        let parts = commandLine.split(maxSplits: 1, whereSeparator: { $0 == " " || $0 == "\t" })
        let rawCmd = String(parts[0])
        let cmd = String(rawCmd.dropFirst()) // normalize `/cmd` and `.cmd` to `cmd`
        let arg = parts.count > 1 ? String(parts[1]).trimmingCharacters(in: .whitespaces) : ""

        switch cmd {
        case "exit", "quit":
            return true

        case "help":
            print("""
            \(color("1;33", "Execution & Inspection:"))
              /ts              Toggle TypeScript mode (currently \(tsMode ? "on" : "off"))
              /aot             Toggle C11 native AOT mode (currently \(aotMode ? "on" : "off"))
              /jit             Toggle opt-in ARM64 JIT (currently \(jitMode ? "on" : "off")\(JSVM.isJITSupported ? "" : ", unavailable on this host"))
              /fuel [n|off]    Set per-eval fuel limit (currently \(fuelLimit.map { "\(formatWithCommas(UInt64($0)))" } ?? "unlimited"))
              /heap-limit [n]  Set runtime heap ceiling (currently \(heapLimitBytes.map { formatBytes($0) } ?? "\(formatBytes(vm.heap.oldReservedBytes)) default"))
              /bench <expr>    Benchmark expression across Interpreter, JIT, and C11 AOT
              /bc <code|file>  Disassemble Chamois register bytecode
              /c <code|file>   Print generated C11 AOT source for code or a file
              /load <file>     Load and run a JS, TS, ESM, or .chbc file
              /save <file>     Save evaluated session code to a file

            \(color("1;33", "Time-Travel Checkpoints & Session:"))
              /undo            Rewind heap and globals to before the last eval (\(undoStack.count) available)
              /snap [name]     Capture a named VMCheckpoint snapshot
              /restore [name]  Restore a saved checkpoint (defaults to latest)
              /snaps           List saved checkpoints
              /preview         Toggle live checkpoint-isolated preview (currently \(previewEnabled ? "on" : "off"))
              /time            Toggle eval duration output (currently \(showTiming ? "on" : "off"))
              /gc              Run minor + major GC and show heap stats
              /stats           Show heap usage, execution tier, and checkpoints
              /clear, /reset   Reset the VM context and globals
              /exit, /quit     Exit the REPL  \(color("90", "(dot aliases like .help / .exit also work)"))

            \(color("1;33", "Shortcuts & Variables:"))
              /                Open inline command palette (filter live as you type)
              Tab / Shift+Tab  Interactive completion menu (arrows/Enter to accept, Esc to close)
              Right / Ctrl+E   Accept inline ghost autosuggestion (Opt+Right accepts next word)
              Ctrl+R           Interactive reverse history search (~/.chamois_history)
              Ctrl+J / Opt+Ret Insert newline inside multi-line editor (Up/Down moves across lines)
              Ctrl+A / E / K / U / W / L   Line editing and screen clear
              _ / _error       Last evaluated result / last thrown error
            """)

        case "ts":
            tsMode.toggle()
            print("TypeScript mode: \(color("33", tsMode ? "on" : "off"))")

        case "aot":
            aotMode.toggle()
            moduleLoader.options.aot = aotMode
            print("C11 AOT mode: \(color("33", aotMode ? "on" : "off"))")

        case "jit":
            if !JSVM.isJITSupported {
                writeStderr("\(color("33", "JIT is not available on this platform/architecture (macOS/Linux arm64 only)."))\n")
                return false
            }
            jitMode.toggle()
            vm.jitEnabled = jitMode
            print("ARM64 JIT mode: \(color("33", jitMode ? "on" : "off"))")

        case "fuel":
            if arg.isEmpty {
                if let limit = fuelLimit {
                    let spentSuffix = lastFuelSpent > 0 ? " \(color("90", "(last eval: \(formatWithCommas(lastFuelSpent)) spent)"))" : ""
                    print("Fuel limit: \(color("33", "\(formatWithCommas(UInt64(limit))) ticks / eval"))\(spentSuffix)")
                } else {
                    print("Fuel limit: \(color("90", "unlimited")) (use /fuel <n|10k|1m> to set)")
                }
            } else if let parsed = Self.parseFuelLimit(arg) {
                switch parsed {
                case .unlimited:
                    fuelLimit = nil
                    lastFuelSpent = 0
                    vm.setFuelBudget(nil)
                    print("Fuel limit: \(color("33", "off")) (unlimited)")
                case .limit(let ticks):
                    fuelLimit = ticks
                    lastFuelSpent = 0
                    print("Fuel limit: \(color("33", "\(formatWithCommas(UInt64(ticks))) ticks / eval"))")
                }
            } else {
                writeStderr("Usage: /fuel <n|10k|1m|off>\n")
            }

        case "heap-limit":
            if arg.isEmpty {
                let usedOld = formatBytes(vm.heap.oldUsedBytes)
                let usedExt = formatBytes(vm.heap.externalBytes)
                if let limit = heapLimitBytes {
                    print("Heap limit: \(color("33", formatBytes(limit))) \(color("90", "(old used: \(usedOld), external: \(usedExt))"))")
                } else {
                    print("Heap limit: \(color("90", "\(formatBytes(vm.heap.oldReservedBytes)) (default reservation; use /heap-limit <512k|4m|off> to change)"))")
                }
            } else if let parsed = Self.parseByteLimit(arg) {
                switch parsed {
                case .defaultReservation:
                    _ = vm.setHeapLimit(nil)
                    heapLimitBytes = nil
                    cachedBaseCheckpoint = nil
                    print("Heap limit: \(color("33", formatBytes(vm.heap.oldReservedBytes))) (default reservation)")
                case .bytes(let requested):
                    if requested > vm.heap.oldReservedBytes {
                        writeStderr("Heap limit cannot exceed VM reservation (\(formatBytes(vm.heap.oldReservedBytes))). Start with --max-old-mb to reserve more.\n")
                    } else if vm.setHeapLimit(requested) {
                        heapLimitBytes = vm.heap.oldHardLimitBytes
                        cachedBaseCheckpoint = nil
                        print("Heap limit: \(color("33", formatBytes(vm.heap.oldHardLimitBytes)))")
                    } else {
                        writeStderr("Cannot set heap limit to \(formatBytes(requested)): live usage is \(formatBytes(vm.heap.oldUsedBytes)) (external: \(formatBytes(vm.heap.externalBytes))).\n")
                    }
                }
            } else {
                writeStderr("Usage: /heap-limit <512k|4m|64m|off>\n")
            }

        case "preview":
            previewEnabled.toggle()
            print("Live preview: \(color("33", previewEnabled ? "on" : "off"))")

        case "time":
            showTiming.toggle()
            print("Eval timing: \(color("33", showTiming ? "on" : "off"))")

        case "undo":
            guard let prev = undoStack.popLast() else {
                print(color("90", "Nothing to undo."))
                return false
            }
            do {
                timers.clearAll(on: vm)
                let t0 = ChamoisPlatform.monotonicNanoseconds()
                try vm.rollback(to: prev.checkpoint)
                let dtUs = (ChamoisPlatform.monotonicNanoseconds() &- t0) / 1_000
                resetModuleCacheAfterRollback()
                if sessionTranscript.count > prev.transcriptCount {
                    sessionTranscript.removeLast(sessionTranscript.count - prev.transcriptCount)
                }
                cachedBaseCheckpoint = nil
                print("\(color("32", "Rewound 1 step")) in \(formatMicros(dtUs)) (\(undoStack.count) undo step\(undoStack.count == 1 ? "" : "s") remaining).")
            } catch {
                writeStderr("\(color("31", "Undo error")): \(error)\n")
            }

        case "snap":
            let name: String
            if arg.isEmpty {
                autoSnapCounter += 1
                name = "snap\(autoSnapCounter)"
            } else {
                name = arg
            }
            do {
                let t0 = ChamoisPlatform.monotonicNanoseconds()
                let cp = try vm.checkpoint(drainMicrotasks: true)
                let dtUs = (ChamoisPlatform.monotonicNanoseconds() &- t0) / 1_000
                let heapBytes = vm.heap.oldUsedBytes
                let entry = NamedSnapshot(
                    name: name,
                    checkpoint: cp,
                    heapBytes: heapBytes,
                    captureUs: dtUs,
                    transcriptCount: sessionTranscript.count
                )
                if namedSnapshots[name] == nil {
                    snapshotOrder.append(name)
                }
                namedSnapshots[name] = entry
                cachedBaseCheckpoint = cp
                lastCheckpointNs = dtUs * 1_000
                print("\(color("32", "Saved checkpoint")) '\(color("1;33", name))' in \(formatMicros(dtUs)) (\(formatBytes(heapBytes)) compacted heap).")
            } catch {
                writeStderr("\(color("31", "Checkpoint error")): \(error)\n")
            }

        case "restore":
            let targetName: String
            if arg.isEmpty {
                guard let latest = snapshotOrder.last else {
                    print(color("90", "No saved checkpoints. Use /snap [name] to create one."))
                    return false
                }
                targetName = latest
            } else {
                targetName = arg
            }
            guard let snap = namedSnapshots[targetName] else {
                writeStderr("\(color("31", "Unknown checkpoint")) '\(targetName)'. Use /snaps to list saved checkpoints.\n")
                return false
            }
            do {
                if let before = cachedBaseCheckpoint ?? (try? vm.checkpoint(drainMicrotasks: true)) {
                    pushUndoCheckpoint(before, transcriptCount: sessionTranscript.count)
                }
                timers.clearAll(on: vm)
                let t0 = ChamoisPlatform.monotonicNanoseconds()
                try vm.rollback(to: snap.checkpoint)
                let dtUs = (ChamoisPlatform.monotonicNanoseconds() &- t0) / 1_000
                resetModuleCacheAfterRollback()
                if sessionTranscript.count > snap.transcriptCount {
                    sessionTranscript.removeLast(sessionTranscript.count - snap.transcriptCount)
                }
                cachedBaseCheckpoint = snap.checkpoint
                print("\(color("32", "Restored checkpoint")) '\(color("1;33", targetName))' in \(formatMicros(dtUs)).")
            } catch {
                writeStderr("\(color("31", "Restore error")): \(error)\n")
            }

        case "snaps":
            if snapshotOrder.isEmpty {
                print(color("90", "No saved checkpoints. Use /snap [name] to create one."))
                return false
            }
            print(color("1;33", "Saved checkpoints:"))
            for name in snapshotOrder {
                if let s = namedSnapshots[name] {
                    print("  \(color("33", name.padding(toLength: 16, withPad: " ", startingAt: 0))) \(formatBytes(s.heapBytes))  \(color("90", "(captured in \(formatMicros(s.captureUs)))"))")
                }
            }

        case "bench":
            guard !arg.isEmpty else {
                writeStderr("Usage: /bench <expression or statement>\n")
                return false
            }
            runInlineBenchmark(arg)

        case "bc":
            guard !arg.isEmpty else {
                writeStderr("Usage: /bc <code|file>\n")
                return false
            }
            do {
                let (src, lang, modName) = try resolveCodeOrFile(arg, defaultModuleName: "<repl:bc>")
                let bc = try JSCompiler.compile(src, moduleName: modName, language: lang)
                print(REPLBytecodeDisassembler.disassemble(bc, useColor: editor.useColor))
            } catch {
                writeStderr("\(REPLErrorFormatter.format(error, source: arg, moduleName: "<repl:bc>", tsMode: tsMode, useColor: editor.useColor))\n")
            }

        case "c":
            guard !arg.isEmpty else {
                writeStderr("Usage: /c <code|file>\n")
                return false
            }
            do {
                let (src, lang, modName) = try resolveCodeOrFile(arg, defaultModuleName: "<repl:emit-c>")
                let bc = try JSCompiler.compile(src, moduleName: modName, language: lang)
                let cSrc = try AOTEmitter.emitCModule(bc)
                print(cSrc)
            } catch {
                writeStderr("\(REPLErrorFormatter.format(error, source: arg, moduleName: "<repl:emit-c>", tsMode: tsMode, useColor: editor.useColor))\n")
            }

        case "save":
            guard !arg.isEmpty else {
                writeStderr("Usage: /save <file>\n")
                return false
            }
            let outPath = Self.expandTildePath(arg)
            let body = sessionTranscript.joined(separator: "\n") + (sessionTranscript.isEmpty ? "" : "\n")
            do {
                #if os(Windows)
                try body.write(toFile: outPath, atomically: false, encoding: .utf8)
                #else
                try body.write(toFile: outPath, atomically: true, encoding: .utf8)
                #endif
                print("\(color("32", "Saved")) \(sessionTranscript.count) entr\(sessionTranscript.count == 1 ? "y" : "ies") to \(outPath)")
            } catch {
                writeStderr("\(color("31", "Save error")): \(error)\n")
            }

        case "clear", "reset":
            do {
                try resetContext()
                print(color("90", "VM context cleared."))
            } catch {
                writeStderr("\(color("31", "Error")): \(error)\n")
            }

        case "gc":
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

        case "stats":
            let nurseryUsed = formatBytes(vm.heap.nurseryUsedBytes)
            let nurseryCap = formatBytes(vm.heap.nurseryCapacityBytes)
            let oldUsed = formatBytes(vm.heap.oldUsedBytes)
            let oldCap = formatBytes(vm.heap.oldCapacityBytes)
            let extBytes = formatBytes(vm.heap.externalBytes)
            let aotCount = keptAOTLibraries.count + moduleLoader.keptAOTLibraries.count
            let fuelText = fuelLimit.map { "\(formatWithCommas(UInt64($0))) ticks / eval" } ?? "unlimited"
            print("""
            Mode:        \(tsMode ? "TypeScript" : "JavaScript") / \(execTierLabel)
            Fuel limit:  \(fuelText)
            Nursery:     \(nurseryUsed) / \(nurseryCap)
            Old gen:     \(oldUsed) / \(oldCap) (limit \(formatBytes(vm.heap.oldMaxCapacityBytes)))
            External:    \(extBytes) (limit \(formatBytes(vm.heap.externalHardLimitBytes)))
            AOT libs:    \(aotCount) loaded
            Undo stack:  \(undoStack.count) / \(maxUndoSteps)
            Checkpoints: \(snapshotOrder.count) saved
            """)

        case "load":
            guard !arg.isEmpty else {
                writeStderr("Usage: /load <file>\n")
                return false
            }
            loadFileIntoSession(path: arg)

        default:
            writeStderr("Unknown REPL command '\(rawCmd)'. Type /help for available commands.\n")
        }
        return false
    }

    private func resolveCodeOrFile(_ arg: String, defaultModuleName: String) throws -> (source: String, lang: SourceLanguage, moduleName: String) {
        let expanded = Self.expandTildePath(arg)
        var isDir: ObjCBool = false
        if FileManager.default.fileExists(atPath: expanded, isDirectory: &isDir), !isDir.boolValue {
            let src = try String(contentsOfFile: expanded, encoding: .utf8)
            let lang = parseLanguage(path: expanded, override: tsMode ? .typeScript : nil)
            return (src, lang, expanded)
        }
        return (arg, currentLanguage, defaultModuleName)
    }

    // MARK: - Inline Multi-Tier Benchmark (.bench)

    private func runInlineBenchmark(_ rawSnippet: String) {
        let lang = currentLanguage
        let wrappedBody: String
        let exprTest = "function __ch_repl_bench() { return (\(rawSnippet)); }\n__ch_repl_bench;"
        let stmtTest = "function __ch_repl_bench() { \(rawSnippet)\n}\n__ch_repl_bench;"

        if (try? JSCompiler.compile(exprTest, moduleName: "<repl:bench>", language: lang)) != nil {
            wrappedBody = exprTest
        } else if (try? JSCompiler.compile(stmtTest, moduleName: "<repl:bench>", language: lang)) != nil {
            wrappedBody = stmtTest
        } else {
            do {
                _ = try JSCompiler.compile(rawSnippet, moduleName: "<repl:bench>", language: lang)
            } catch {
                writeStderr("\(REPLErrorFormatter.format(error, source: rawSnippet, moduleName: "<repl:bench>", tsMode: tsMode, useColor: editor.useColor))\n")
            }
            return
        }

        guard let baseCP = cachedBaseCheckpoint ?? (try? vm.checkpoint(drainMicrotasks: true)) else {
            writeStderr("\(color("31", "Benchmark error")): unable to capture VM checkpoint.\n")
            return
        }

        let prevJit = vm.jitEnabled
        let prevJitThresh = vm.jitThreshold
        defer {
            _ = try? vm.rollback(to: baseCP)
            resetModuleCacheAfterRollback()
            vm.jitEnabled = prevJit
            vm.jitThreshold = prevJitThresh
        }

        struct BenchRow {
            let tier: String
            let medianNs: UInt64
            let itersPerSample: Int
        }

        func measureCurrentVM(fnVal: JSValue) throws -> (medianNs: UInt64, iters: Int, sampleResult: JSValue) {
            let fnPin = vm.pinRoot(fnVal)
            defer { vm.unpinRoot(fnPin) }

            // Warmup & calibrate iterations to ~20 ms per sample (clamped 1..200_000).
            var lastVal = try vm.call(vm.getRoot(fnPin), thisVal: .undefined, args: [])
            let firstPin = vm.pinRoot(lastVal)
            defer { vm.unpinRoot(firstPin) }

            let warmStart = ChamoisPlatform.monotonicNanoseconds()
            var warmCount = 0
            while warmCount < 10_000 && (ChamoisPlatform.monotonicNanoseconds() &- warmStart) < 30_000_000 {
                lastVal = try vm.call(vm.getRoot(fnPin), thisVal: .undefined, args: [])
                warmCount += 1
            }
            let warmElapsed = max(1, ChamoisPlatform.monotonicNanoseconds() &- warmStart)
            let estPerIter = max(1, warmElapsed / UInt64(max(1, warmCount)))
            let targetSampleNs: UInt64 = 20_000_000 // 20 ms
            let iters = max(1, min(200_000, Int(targetSampleNs / estPerIter)))

            var samples: [UInt64] = []
            samples.reserveCapacity(7)
            for _ in 0..<7 {
                let s0 = ChamoisPlatform.monotonicNanoseconds()
                for _ in 0..<iters {
                    _ = try vm.call(vm.getRoot(fnPin), thisVal: .undefined, args: [])
                }
                let s1 = ChamoisPlatform.monotonicNanoseconds()
                samples.append((s1 &- s0) / UInt64(iters))
            }
            samples.sort()
            return (samples[samples.count / 2], iters, vm.getRoot(firstPin))
        }

        var rows: [BenchRow] = []
        var sampleResultStr = ""

        // 1. Interpreter
        do {
            try vm.rollback(to: baseCP)
            vm.jitEnabled = false
            let fn = try vm.evaluate(wrappedBody, moduleName: "<repl:bench:interp>", language: lang)
            let m = try measureCurrentVM(fnVal: fn)
            rows.append(BenchRow(tier: "Interpreter", medianNs: m.medianNs, itersPerSample: m.iters))
            sampleResultStr = inspector.formatCompact(m.sampleResult, maxWidth: 60, useColor: editor.useColor)
        } catch {
            writeStderr("\(REPLErrorFormatter.format(error, source: rawSnippet, moduleName: "<repl:bench:interp>", tsMode: tsMode, useColor: editor.useColor))\n")
            return
        }

        // 2. Opt-in ARM64 JIT (if supported)
        if JSVM.isJITSupported {
            do {
                try vm.rollback(to: baseCP)
                vm.jitEnabled = true
                vm.jitThreshold = 2
                let fn = try vm.evaluate(wrappedBody, moduleName: "<repl:bench:jit>", language: lang)
                let m = try measureCurrentVM(fnVal: fn)
                rows.append(BenchRow(tier: "ARM64 JIT", medianNs: m.medianNs, itersPerSample: m.iters))
            } catch {
                // Non-fatal; skip JIT row if unavailable
            }
        }

        // 3. Native C11 AOT (if Clang is available)
        do {
            try vm.rollback(to: baseCP)
            vm.jitEnabled = false
            let out = try vm.evaluateAOT(wrappedBody, moduleName: "<repl:bench:aot>", language: lang)
            defer { _ = out.library }
            let m = try measureCurrentVM(fnVal: out.result)
            rows.append(BenchRow(tier: "C11 AOT", medianNs: m.medianNs, itersPerSample: m.iters))
        } catch {
            // Clang may not be installed; skip AOT row quietly.
        }

        let baseNs = Double(max(1, rows.first?.medianNs ?? 1))
        print("\(color("1;33", "Benchmark")) \(color("90", "(median of 7 calibrated runs, all times in ns)"))")
        for row in rows {
            let tierPad = row.tier.padding(toLength: 13, withPad: " ", startingAt: 0)
            let nsStr = formatWithCommas(row.medianNs) + " ns"
            let nsPad = String(repeating: " ", count: max(0, 16 - nsStr.count)) + nsStr
            let ratio = baseNs / Double(max(1, row.medianNs))
            let ratioStr: String
            if row.tier == "Interpreter" {
                ratioStr = color("90", "baseline")
            } else {
                let mult = String(format: "%.2fx", ratio)
                ratioStr = ratio >= 1.05 ? color("1;32", "\(mult) vs Interp") : color("90", "\(mult) vs Interp")
            }
            print("  \(color("1", tierPad)) \(color("33", nsPad))   \(ratioStr)")
        }
        if !sampleResultStr.isEmpty {
            print("  \(color("90", "Result:")) \(sampleResultStr)")
        }
    }

    private func formatWithCommas(_ value: UInt64) -> String {
        let s = String(value)
        var out = ""
        let count = s.count
        for (idx, ch) in s.enumerated() {
            if idx > 0 && (count - idx) % 3 == 0 {
                out.append(",")
            }
            out.append(ch)
        }
        return out
    }

    private func formatCompactCount(_ value: UInt64) -> String {
        func fmt(_ num: Double, _ suffix: String) -> String {
            let rounded = (num * 10.0).rounded() / 10.0
            if rounded == rounded.rounded() {
                return "\(UInt64(rounded))\(suffix)"
            }
            return String(format: "%.1f%@", rounded, suffix)
        }
        if value >= 1_000_000_000 { return fmt(Double(value) / 1_000_000_000.0, "B") }
        if value >= 1_000_000 { return fmt(Double(value) / 1_000_000.0, "M") }
        if value >= 1_000 { return fmt(Double(value) / 1_000.0, "k") }
        return "\(value)"
    }

    private enum ParsedFuelLimit {
        case unlimited
        case limit(Int64)
    }

    private static func parseFuelLimit(_ raw: String) -> ParsedFuelLimit? {
        let s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
            .replacingOccurrences(of: "_", with: "")
            .replacingOccurrences(of: ",", with: "")
        guard !s.isEmpty else { return nil }
        if s == "off" || s == "none" || s == "unlimited" || s == "0" {
            return .unlimited
        }
        var multiplier: Int64 = 1
        var numStr = s
        if let last = s.last {
            switch last {
            case "k":
                multiplier = 1_000
                numStr = String(s.dropLast())
            case "m":
                multiplier = 1_000_000
                numStr = String(s.dropLast())
            case "b", "g":
                multiplier = 1_000_000_000
                numStr = String(s.dropLast())
            default:
                break
            }
        }
        guard !numStr.isEmpty else { return nil }
        if let whole = Int64(numStr) {
            guard whole > 0 else { return nil }
            let (prod, overflow) = whole.multipliedReportingOverflow(by: multiplier)
            guard !overflow, prod > 0 else { return nil }
            return .limit(prod)
        }
        if multiplier > 1, let frac = Double(numStr), frac.isFinite, frac > 0 {
            let scaled = frac * Double(multiplier)
            guard scaled.isFinite, scaled >= 1.0, scaled < Double(Int64.max) else { return nil }
            return .limit(Int64(scaled.rounded()))
        }
        return nil
    }

    private enum ParsedByteLimit {
        case defaultReservation
        case bytes(Int)
    }

    private static func parseByteLimit(_ raw: String) -> ParsedByteLimit? {
        let s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
            .replacingOccurrences(of: "_", with: "")
            .replacingOccurrences(of: ",", with: "")
        guard !s.isEmpty else { return nil }
        if s == "off" || s == "none" || s == "unlimited" || s == "default" || s == "0" {
            return .defaultReservation
        }
        let suffixes: [(String, Int)] = [
            ("gib", 1024 * 1024 * 1024),
            ("gb",  1024 * 1024 * 1024),
            ("g",   1024 * 1024 * 1024),
            ("mib", 1024 * 1024),
            ("mb",  1024 * 1024),
            ("m",   1024 * 1024),
            ("kib", 1024),
            ("kb",  1024),
            ("k",   1024),
            ("b",   1),
        ]
        var multiplier = 1
        var numStr = s
        for (sfx, mult) in suffixes where s.hasSuffix(sfx) {
            multiplier = mult
            numStr = String(s.dropLast(sfx.count))
            break
        }
        guard !numStr.isEmpty else { return nil }
        if let whole = Int(numStr) {
            guard whole > 0 else { return nil }
            let (prod, overflow) = whole.multipliedReportingOverflow(by: multiplier)
            guard !overflow, prod > 0 else { return nil }
            return .bytes(prod)
        }
        if multiplier > 1, let frac = Double(numStr), frac.isFinite, frac > 0 {
            let scaled = frac * Double(multiplier)
            guard scaled.isFinite, scaled >= 1.0, scaled < Double(Int.max) else { return nil }
            return .bytes(Int(scaled.rounded()))
        }
        return nil
    }

    private func formatMicros(_ us: UInt64) -> String {
        if us >= 1_000 {
            return String(format: "%.2f ms", Double(us) / 1_000.0)
        }
        return "\(us) μs"
    }

    private func formatDuration(_ ns: UInt64) -> String {
        if ns >= 1_000_000_000 {
            return String(format: "%.2f s", Double(ns) / 1_000_000_000.0)
        }
        if ns >= 1_000_000 {
            return String(format: "%.2f ms", Double(ns) / 1_000_000.0)
        }
        if ns >= 1_000 {
            return "\(ns / 1_000) μs"
        }
        return "\(ns) ns"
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
        let preCP = cachedBaseCheckpoint ?? (try? vm.checkpoint(drainMicrotasks: true))
        do {
            let data = try Data(contentsOf: URL(fileURLWithPath: resolvedPath))
            let isBytecode = data.withUnsafeBytes { BytecodeModule.isSerialized($0) }
            let result: JSValue = try {
                vm.setFuelBudget(fuelLimit)
                defer {
                    lastFuelSpent = fuelLimit != nil ? vm.fuelSpent : 0
                    vm.setFuelBudget(nil)
                }
                if isBytecode {
                    if aotMode {
                        let bc = try data.withUnsafeBytes { try BytecodeModule(serialized: $0) }
                        let lib = try ClangAOTDriver.compileAndLoad(bc)
                        keptAOTLibraries.append(lib)
                        return try vm.withBoundary {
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
                        return try vm.withBoundary {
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
                        throw VMError.runtimeError("'\(path)' is not valid UTF-8")
                    }
                    if looksLikeESModule(path: resolvedPath, source: source) {
                        return try vm.withBoundary {
                            let r = try moduleLoader.loadAndEvaluate(vm: vm, path: resolvedPath)
                            let rPin = vm.pinRoot(r)
                            defer { vm.unpinRoot(rPin) }
                            _ = try? vm.drainMicrotasks()
                            _ = try? timers.fireDueTimers(on: vm, maxFires: 1024)
                            return vm.getRoot(rPin)
                        }
                    } else {
                        let lang = parseLanguage(path: resolvedPath, override: nil)
                        return try executeScript(source, moduleName: resolvedPath, language: lang)
                    }
                }
            }()
            if let preCP {
                pushUndoCheckpoint(preCP, transcriptCount: sessionTranscript.count)
            }
            cachedBaseCheckpoint = nil
            try? vm.setGlobal("_", result)
            print(inspector.format(result, useColor: editor.useColor))
        } catch {
            var recoveredOOM = false
            if vm.heap.isPoisoned, let preCP {
                timers.clearAll(on: vm)
                if (try? vm.rollback(to: preCP)) != nil {
                    resetModuleCacheAfterRollback()
                    if let limit = heapLimitBytes {
                        _ = vm.setHeapLimit(limit)
                    }
                    recoveredOOM = true
                }
            }
            if !vm.heap.isPoisoned {
                recordError(error)
            }
            let suffix = recoveredOOM ? " \(color("90", "(rolled back to pre-eval state)"))" : ""
            writeStderr("\(REPLErrorFormatter.format(error, source: nil, moduleName: resolvedPath, tsMode: tsMode, useColor: editor.useColor))\(suffix)\n")
        }
    }

    private func evaluateAndPrint(_ rawSource: String) {
        lineNumber += 1
        let modName = "<repl:\(lineNumber)>"
        let lang = currentLanguage

        // Capture/reuse pre-eval checkpoint for .undo
        let preCP: VMCheckpoint?
        if let cached = cachedBaseCheckpoint {
            preCP = cached
        } else if vm.heap.oldUsedBytes <= 16 * 1024 * 1024 {
            preCP = try? vm.checkpoint(drainMicrotasks: true)
        } else {
            preCP = nil
        }
        cachedBaseCheckpoint = nil

        do {
            let plan: CompiledREPLPlan
            if let cached = cachedCompile,
               cached.source == rawSource,
               cached.language == lang,
               cached.moduleName == modName {
                plan = cached.plan
                cachedCompile = nil
            } else {
                cachedCompile = nil
                plan = try compileREPLSource(rawSource, moduleName: modName, language: lang)
            }
            let (result, elapsedNs, spentFuel) = try executeCompiledPlan(plan, moduleName: modName)
            if let preCP {
                pushUndoCheckpoint(preCP, transcriptCount: sessionTranscript.count)
            }
            sessionTranscript.append(rawSource)
            try? vm.setGlobal("_", result)

            let formatted = inspector.format(result, useColor: editor.useColor)
            if showTiming && editor.isInteractive {
                let timingMeta: String
                if fuelLimit != nil {
                    timingMeta = "\(formatDuration(elapsedNs)) \u{00B7} \(formatWithCommas(spentFuel)) fuel"
                } else {
                    timingMeta = formatDuration(elapsedNs)
                }
                let badge = color("90", " (\(timingMeta))")
                if !formatted.contains("\n") {
                    print("\(formatted)\(badge)")
                } else {
                    print(formatted)
                    print(color("90", "  [\(timingMeta)]"))
                }
            } else {
                print(formatted)
            }
        } catch {
            var recoveredOOM = false
            if vm.heap.isPoisoned, let preCP {
                timers.clearAll(on: vm)
                if (try? vm.rollback(to: preCP)) != nil {
                    resetModuleCacheAfterRollback()
                    if let limit = heapLimitBytes {
                        _ = vm.setHeapLimit(limit)
                    }
                    recoveredOOM = true
                }
            }
            if !vm.heap.isPoisoned {
                recordError(error)
            }
            let suffix = recoveredOOM ? " \(color("90", "(rolled back to pre-eval state)"))" : ""
            writeStderr("\(REPLErrorFormatter.format(error, source: rawSource, moduleName: modName, tsMode: tsMode, useColor: editor.useColor))\(suffix)\n")
        }
    }

    private func compileREPLSource(_ rawSource: String, moduleName: String, language: SourceLanguage) throws -> CompiledREPLPlan {
        let trimmed = rawSource.trimmingCharacters(in: .whitespacesAndNewlines)

        // 0. Top-level static `import` declarations (`import path from 'node:path'`, `import { join } from '...'`).
        if let rewritten = REPLImports.rewrite(trimmed) {
            if rewritten.importStatements.isEmpty && rewritten.trailingCode.isEmpty {
                // Pure `import type ...` erasure
                return .empty
            }
            var bodyParts = rewritten.importStatements
            if !rewritten.trailingCode.isEmpty {
                let exprWrapped = "(async () => { \(bodyParts.joined(separator: "\n"))\nreturn (\(rewritten.trailingCode)); })()"
                if let bc = try? JSCompiler.compile(exprWrapped, moduleName: moduleName, language: language) {
                    return .asyncWrapper(bc)
                }
                bodyParts.append(buildTopLevelAwaitBody(rewritten.trailingCode))
            }
            let wrapped = "(async () => { \(bodyParts.joined(separator: "\n")) })()"
            let bc = try JSCompiler.compile(wrapped, moduleName: moduleName, language: language)
            return .asyncWrapper(bc)
        }

        // 1. Bare object literal `{ a: 1, b: 2 }` -> auto-wrap as `({ a: 1, b: 2 })` if valid expression.
        if trimmed.hasPrefix("{") && trimmed.hasSuffix("}") && !containsTopLevelAwait(trimmed) {
            let wrapped = "(\(trimmed))"
            if let bc = try? JSCompiler.compile(wrapped, moduleName: moduleName, language: language) {
                return .script(bc)
            }
        }

        // 2. Top-level `await` support (e.g. `await Promise.resolve(42)` or `const m = await import('./x.ts')`).
        if containsTopLevelAwait(trimmed) {
            if let bc = try? JSCompiler.compile(rawSource, moduleName: moduleName, language: language) {
                return .script(bc)
            }
            let exprWrapped = "(async () => { return (\(trimmed)); })()"
            if let bc = try? JSCompiler.compile(exprWrapped, moduleName: moduleName, language: language) {
                return .asyncWrapper(bc)
            }
            let hoisted = buildTopLevelAwaitBody(trimmed)
            let wrapped = "(async () => { \(hoisted) })()"
            let bc = try JSCompiler.compile(wrapped, moduleName: moduleName, language: language)
            return .asyncWrapper(bc)
        }

        // 3. Standard JS/TS script compilation.
        let bc = try JSCompiler.compile(rawSource, moduleName: moduleName, language: language)
        return .script(bc)
    }

    private func loadAndPrepare(_ bytecode: BytecodeModule, moduleName: String) throws -> LoadedModule {
        if aotMode {
            let lib = try ClangAOTDriver.compileAndLoad(bytecode)
            keptAOTLibraries.append(lib)
            return try vm.withBoundary {
                vm.attachDynamicCodeCompilerIfNeeded()
                let loaded = try vm.loadModule(bytecode, sourceURL: moduleName)
                try vm.registerAOTModule(lib.modulePointer, for: loaded)
                try vm.prepareEntry(loaded)
                return loaded
            }
        }
        return try vm.withBoundary {
            vm.attachDynamicCodeCompilerIfNeeded()
            let loaded = try vm.loadModule(bytecode, sourceURL: moduleName)
            try vm.prepareEntry(loaded)
            return loaded
        }
    }

    private func runAndDrain(_ loaded: LoadedModule) throws -> JSValue {
        let result = try vm.run(loaded)
        if !vm.hasPendingMicrotasks && !timers.hasPending && !vm.hasPendingAtomicAsyncWaiters {
            return result
        }
        let resPin = vm.pinRoot(result)
        defer { vm.unpinRoot(resPin) }
        _ = try? vm.pollAtomicAsyncWaiters()
        _ = try? vm.drainMicrotasks()
        _ = try? timers.fireDueTimers(on: vm, maxFires: 1024)
        return vm.getRoot(resPin)
    }

    private func executeCompiledPlan(_ plan: CompiledREPLPlan, moduleName: String) throws -> (result: JSValue, execNs: UInt64, fuelSpent: UInt64) {
        switch plan {
        case .empty:
            lastFuelSpent = 0
            return (.undefined, 0, 0)
        case .script(let bytecode):
            let loaded = try loadAndPrepare(bytecode, moduleName: moduleName)
            vm.setFuelBudget(fuelLimit)
            defer {
                lastFuelSpent = fuelLimit != nil ? vm.fuelSpent : 0
                vm.setFuelBudget(nil)
            }
            let t0 = ChamoisPlatform.monotonicNanoseconds()
            let result = try runAndDrain(loaded)
            let elapsedNs = ChamoisPlatform.monotonicNanoseconds() &- t0
            let spent = fuelLimit != nil ? vm.fuelSpent : 0
            return (result, elapsedNs, spent)
        case .asyncWrapper(let bytecode):
            let loaded = try loadAndPrepare(bytecode, moduleName: moduleName)
            vm.setFuelBudget(fuelLimit)
            defer {
                lastFuelSpent = fuelLimit != nil ? vm.fuelSpent : 0
                vm.setFuelBudget(nil)
            }
            let t0 = ChamoisPlatform.monotonicNanoseconds()
            let promiseVal = try runAndDrain(loaded)
            let resolved = try awaitPromiseIfNeeded(promiseVal)
            let elapsedNs = ChamoisPlatform.monotonicNanoseconds() &- t0
            let spent = fuelLimit != nil ? vm.fuelSpent : 0
            return (resolved, elapsedNs, spent)
        }
    }

    private func executeScript(_ source: String, moduleName: String, language: SourceLanguage) throws -> JSValue {
        let bytecode = try JSCompiler.compile(source, moduleName: moduleName, language: language)
        let loaded = try loadAndPrepare(bytecode, moduleName: moduleName)
        return try runAndDrain(loaded)
    }

    private func awaitPromiseIfNeeded(_ promiseVal: JSValue) throws -> JSValue {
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
                    vm.setFuelBudget(nil)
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
            let inner = pattern.dropFirst().dropLast()
            for part in inner.split(separator: ",") {
                var item = part.trimmingCharacters(in: .whitespaces)
                if item.hasPrefix("...") { item = String(item.dropFirst(3)) }
                if let eq = item.firstIndex(of: "=") { item = String(item[..<eq]).trimmingCharacters(in: .whitespaces) }
                if openCh == "{", let colon = item.firstIndex(of: ":") {
                    item = String(item[item.index(after: colon)...]).trimmingCharacters(in: .whitespaces)
                }
                if isValidIdent(item) { names.append(item) }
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
            cachedCompile = nil
            return true
        }
        let nextModName = "<repl:\(lineNumber + 1)>"
        do {
            let plan = try compileREPLSource(source, moduleName: nextModName, language: language)
            cachedCompile = CachedCompile(source: source, language: language, moduleName: nextModName, plan: plan)
            return false
        } catch {
            cachedCompile = nil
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

            if c == "/" && i + 1 < n && chars[i + 1] == "/" {
                i += 2
                while i < n && chars[i] != "\n" { i += 1 }
                continue
            }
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
