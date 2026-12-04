import Chamois
import Dispatch
import Foundation

struct Test262Metadata {
    var includes: [String] = []
    var flags: Set<String> = []
    var features: [String] = []
    var negativePhase: String? = nil
    var negativeType: String? = nil
}

func parseFrontmatter(_ src: String) -> Test262Metadata {
    var meta = Test262Metadata()
    guard let startRange = src.range(of: "/*---"),
          let endRange = src.range(of: "---*/", range: startRange.upperBound..<src.endIndex) else {
        return meta
    }
    let yaml = src[startRange.upperBound..<endRange.lowerBound]
    var inSection: String? = nil
    for rawLine in yaml.split(separator: "\n", omittingEmptySubsequences: false) {
        let trimmed = rawLine.trimmingCharacters(in: .whitespaces)
        if trimmed.isEmpty || trimmed.hasPrefix("#") { continue }
        let isIndented = rawLine.first == " " || rawLine.first == "\t"

        if !isIndented {
            inSection = nil
            if trimmed.hasPrefix("includes:") {
                let rest = trimmed.dropFirst("includes:".count).trimmingCharacters(in: .whitespaces)
                if rest.hasPrefix("[") && rest.hasSuffix("]") {
                    let inner = rest.dropFirst().dropLast()
                    meta.includes = inner.split(separator: ",").map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
                } else {
                    inSection = "includes"
                }
            } else if trimmed.hasPrefix("flags:") {
                let rest = trimmed.dropFirst("flags:".count).trimmingCharacters(in: .whitespaces)
                if rest.hasPrefix("[") && rest.hasSuffix("]") {
                    let inner = rest.dropFirst().dropLast()
                    for item in inner.split(separator: ",") {
                        let s = item.trimmingCharacters(in: .whitespacesAndNewlines)
                        if !s.isEmpty { meta.flags.insert(s) }
                    }
                } else {
                    inSection = "flags"
                }
            } else if trimmed.hasPrefix("features:") {
                let rest = trimmed.dropFirst("features:".count).trimmingCharacters(in: .whitespaces)
                if rest.hasPrefix("[") && rest.hasSuffix("]") {
                    let inner = rest.dropFirst().dropLast()
                    meta.features = inner.split(separator: ",").map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
                } else {
                    inSection = "features"
                }
            } else if trimmed.hasPrefix("negative:") {
                inSection = "negative"
            }
        } else if let sec = inSection {
            if sec == "includes", trimmed.hasPrefix("-") {
                let v = trimmed.dropFirst().trimmingCharacters(in: .whitespaces)
                if !v.isEmpty { meta.includes.append(v) }
            } else if sec == "flags", trimmed.hasPrefix("-") {
                let v = trimmed.dropFirst().trimmingCharacters(in: .whitespaces)
                if !v.isEmpty { meta.flags.insert(v) }
            } else if sec == "features", trimmed.hasPrefix("-") {
                let v = trimmed.dropFirst().trimmingCharacters(in: .whitespaces)
                if !v.isEmpty { meta.features.append(v) }
            } else if sec == "negative" {
                if trimmed.hasPrefix("phase:") {
                    meta.negativePhase = trimmed.dropFirst("phase:".count).trimmingCharacters(in: .whitespaces)
                } else if trimmed.hasPrefix("type:") {
                    meta.negativeType = trimmed.dropFirst("type:".count).trimmingCharacters(in: .whitespaces)
                }
            }
        }
    }
    return meta
}

enum TestOutcome: Sendable {
    case pass
    case skip(String)
    case fail(String)
}

final class AsyncTestState: @unchecked Sendable {
    var done: Bool = false
    var error: String? = nil
}

func installTest262HostHelpers(on vm: JSVM, asyncState: AsyncTestState, isAsync: Bool) throws {
    // Runner-only dynamic `eval(src)` (keeps core ChamoisVM zero-JIT)
    let evalFn = try vm.registerNativeFunction({ vm, _, args in
        guard !args.isEmpty else { return .undefined }
        let arg = args[0]
        guard arg.isString else { return arg }
        let src = vm.readString(arg) ?? ""
        let mod: BytecodeModule
        do {
            mod = try JSCompiler.compile(src, moduleName: "<eval>")
        } catch {
            throw VMError.jsException("SyntaxError: \(error)")
        }
        let loaded = try vm.loadModule(mod)
        return try vm.run(loaded)
    }, name: "eval", length: 1)
    try vm.defineBuiltin(.object(vm.globalObject), name: "eval", value: evalFn, attrs: .builtinMethod)

    // Runner-only dynamic `Function(...params, body)` (keeps core ChamoisVM zero-JIT)
    let dynamicFnImpl: NativeFunction = { vm, _, args in
        var argRoots: [HostRoot] = []
        argRoots.reserveCapacity(args.count)
        for i in 0..<args.count {
            argRoots.append(vm.pinRoot(args[i]))
        }
        defer {
            for r in argRoots { vm.unpinRoot(r) }
        }

        var paramParts: [String] = []
        var bodyStr = ""
        if args.count >= 1 {
            for i in 0..<(args.count - 1) {
                paramParts.append(try vm.toJSString(vm.getRoot(argRoots[i])))
            }
            bodyStr = try vm.toJSString(vm.getRoot(argRoots[args.count - 1]))
        }
        let paramsJoined = paramParts.joined(separator: ",")
        let paramCheck = "function _(\(paramsJoined)\n) {}"
        do {
            _ = try JSCompiler.compile(paramCheck, moduleName: "<Function-params>")
        } catch {
            throw VMError.jsException("SyntaxError: \(error)")
        }
        let fullSrc = "(function anonymous(\(paramsJoined)\n) {\n\(bodyStr)\n})"
        let mod: BytecodeModule
        do {
            mod = try JSCompiler.compile(fullSrc, moduleName: "<Function>")
        } catch {
            throw VMError.jsException("SyntaxError: \(error)")
        }
        let loaded = try vm.loadModule(mod)
        return try vm.run(loaded)
    }
    let fnCtor = try vm.registerNativeFunction(
        dynamicFnImpl,
        name: "Function",
        length: 1,
        isConstructor: true,
        constructor: dynamicFnImpl,
        prototype: vm.functionProto
    )
    try vm.defineBuiltin(.object(vm.functionProto), name: "constructor", value: fnCtor, attrs: .builtinMethod)
    try vm.defineBuiltin(.object(vm.globalObject), name: "Function", value: fnCtor, attrs: .builtinMethod)

    // Test262 `$262` host harness object
    let obj262 = try vm.allocObjectCell(inlineCap: 8, oldGen: true)
    let r262 = vm.pinRoot(.object(obj262))
    defer { vm.unpinRoot(r262) }

    try vm.defineBuiltin(vm.getRoot(r262), name: "global", value: .object(vm.globalObject), attrs: .builtinMethod)
    let gcFn = try vm.registerNativeFunction({ vm, _, _ in
        try vm.collectMinorGC()
        try vm.collectMajorGC()
        return .undefined
    }, name: "gc", length: 0)
    try vm.defineBuiltin(vm.getRoot(r262), name: "gc", value: gcFn, attrs: .builtinMethod)

    let detachFn = try vm.registerNativeFunction({ vm, _, args in
        if !args.isEmpty {
            vm.detachArrayBuffer(args[0])
        }
        return .undefined
    }, name: "detachArrayBuffer", length: 1)
    try vm.defineBuiltin(vm.getRoot(r262), name: "detachArrayBuffer", value: detachFn, attrs: .builtinMethod)

    let evalScriptFn = try vm.registerNativeFunction({ vm, _, args in
        let src = args.isEmpty ? "" : (try vm.toJSString(args[0]))
        let mod: BytecodeModule
        do {
            mod = try JSCompiler.compile(src, moduleName: "<evalScript>")
        } catch {
            throw VMError.jsException("SyntaxError: \(error)")
        }
        let loaded = try vm.loadModule(mod)
        return try vm.run(loaded)
    }, name: "evalScript", length: 1)
    try vm.defineBuiltin(vm.getRoot(r262), name: "evalScript", value: evalScriptFn, attrs: .builtinMethod)

    let createRealmFn = try vm.registerNativeFunction({ _, _, _ in
        throw VMError.jsException("Error: $262.createRealm is not supported")
    }, name: "createRealm", length: 0)
    try vm.defineBuiltin(vm.getRoot(r262), name: "createRealm", value: createRealmFn, attrs: .builtinMethod)

    try vm.defineBuiltin(.object(vm.globalObject), name: "$262", value: vm.getRoot(r262), attrs: .builtinMethod)

    // `print` + `$DONE` for async tests (`flags: [async]`)
    let printFn = try vm.registerNativeFunction({ _, _, _ in .undefined }, name: "print", length: 1)
    try vm.defineBuiltin(.object(vm.globalObject), name: "print", value: printFn, attrs: .builtinMethod)

    if isAsync {
        let doneFn = try vm.registerNativeFunction({ vm, _, args in
            let errVal = args.isEmpty ? .undefined : args[0]
            if vm.isTruthy(errVal) {
                let msg: String
                if errVal.isObject || errVal.isClosure {
                    let r = vm.pinRoot(errVal)
                    defer { vm.unpinRoot(r) }
                    let nameV = (try? vm.getPropertyThrowing(vm.getRoot(r), atomId: vm.internAtom("name"))) ?? .undefined
                    let msgV = (try? vm.getPropertyThrowing(vm.getRoot(r), atomId: vm.internAtom("message"))) ?? .undefined
                    if !nameV.isUndefined {
                        let nStr = (try? vm.toJSString(nameV)) ?? "Error"
                        let mStr = msgV.isUndefined ? "" : ((try? vm.toJSString(msgV)) ?? "")
                        msg = mStr.isEmpty ? nStr : "\(nStr): \(mStr)"
                    } else {
                        msg = (try? vm.toJSString(vm.getRoot(r))) ?? "AsyncTestFailure"
                    }
                } else {
                    msg = (try? vm.toJSString(errVal)) ?? "AsyncTestFailure"
                }
                if asyncState.error == nil {
                    asyncState.error = msg
                }
            }
            asyncState.done = true
            return .undefined
        }, name: "$DONE", length: 1)
        try vm.defineBuiltin(.object(vm.globalObject), name: "$DONE", value: doneFn, attrs: .builtinMethod)
    }
}

func runSingleTest(
    path: String,
    relPath: String,
    compiledHarness: [String: BytecodeModule],
    useAOT: Bool,
    fuelLimit: Int64
) -> TestOutcome {
    guard let src = try? String(contentsOfFile: path, encoding: .utf8) else {
        return .fail("IOError: failed to read file")
    }
    let meta = parseFrontmatter(src)
    if meta.flags.contains("module") {
        return .skip("module")
    }

    let isAsync = meta.flags.contains("async")
    let testSource = meta.flags.contains("onlyStrict") ? "\"use strict\";\n" + src : src
    let expectParseError = (meta.negativePhase == "parse" || meta.negativePhase == "early")
    let expectRuntimeError = (meta.negativePhase == "runtime")

    let bc: BytecodeModule
    do {
        bc = try JSCompiler.compile(testSource, moduleName: relPath)
    } catch {
        if expectParseError {
            return .pass
        }
        return .fail("CompileError: \(error)")
    }

    if expectParseError {
        return .fail("Expected parse/early \(meta.negativeType ?? "Error"), but compiled cleanly")
    }

    let vm = JSVM(nurseryBytes: 4 * 1024 * 1024, oldSemiSpaceBytes: 32 * 1024 * 1024)
    vm.setFuelBudget(fuelLimit)
    let asyncState = AsyncTestState()

    do {
        try installTest262HostHelpers(on: vm, asyncState: asyncState, isAsync: isAsync)
        if !meta.flags.contains("raw") {
            if let staMod = compiledHarness["sta.js"] {
                let l = try vm.loadModule(staMod)
                _ = try vm.run(l)
            }
            if let assertMod = compiledHarness["assert.js"] {
                let l = try vm.loadModule(assertMod)
                _ = try vm.run(l)
            }
            for inc in meta.includes {
                if inc == "sta.js" || inc == "assert.js" { continue }
                if let hMod = compiledHarness[inc] {
                    let l = try vm.loadModule(hMod)
                    _ = try vm.run(l)
                } else {
                    return .fail("Missing harness file: \(inc)")
                }
            }
        }
        let loaded = try vm.loadModule(bc)
        if useAOT {
            let sym = "t262_" + String(abs(relPath.hashValue))
            let lib = try ClangAOTDriver.compileAndLoad(bc, options: AOTEmitOptions(symbolPrefix: sym))
            try vm.registerAOTModule(lib.modulePointer, for: loaded)
            _ = try vm.run(loaded)
            _ = lib
        } else {
            _ = try vm.run(loaded)
        }
        try vm.drainMicrotasks()
        if isAsync {
            if let asyncErr = asyncState.error {
                if expectRuntimeError {
                    if let expectedType = meta.negativeType {
                        return asyncErr.contains(expectedType)
                            ? .pass
                            : .fail("Wrong async error (expected \(expectedType)): \(asyncErr)")
                    }
                    return .pass
                }
                return .fail("VMError: JSException: \(asyncErr)")
            }
            if !asyncState.done {
                return .fail("AsyncError: $DONE was never called")
            }
        }
        if expectRuntimeError {
            return .fail("Expected runtime \(meta.negativeType ?? "Error"), but finished cleanly")
        }
        return .pass
    } catch let err as VMError {
        if expectRuntimeError {
            if let expectedType = meta.negativeType {
                if case .jsException(let msg) = err, msg.contains(expectedType) {
                    return .pass
                }
                return .fail("Wrong runtime error (expected \(expectedType)): \(err)")
            }
            return .pass
        }
        return .fail("VMError: \(err)")
    } catch {
        return .fail("Error: \(error)")
    }
}

func normalizeReason(_ msg: String) -> String {
    // Group similar parse/runtime errors by stripping line/col numbers and test-specific payloads
    if msg.hasPrefix("CompileError: ParseError(") {
        if let close = msg.range(of: "): ") {
            return "ParseError: " + String(msg[close.upperBound...])
        }
    }
    if msg.hasPrefix("CompileError: LexError(") {
        if let close = msg.range(of: "): ") {
            return "LexError: " + String(msg[close.upperBound...])
        }
    }
    if msg.hasPrefix("VMError: JSException: ") {
        let rest = String(msg.dropFirst("VMError: JSException: ".count))
        if rest.count > 90 { return "JSException: " + String(rest.prefix(90)) + "..." }
        return "JSException: " + rest
    }
    if msg.count > 100 { return String(msg.prefix(100)) + "..." }
    return msg
}

// MARK: - CLI

var test262Root = ".test262"
var suites: [String] = []
var filterSubstr: String? = nil
var showTopFailures = 15
var showSampleFails = 0
var useAOT = false
var fuelLimit: Int64 = 5_000_000

let args = CommandLine.arguments
var argIdx = 1
while argIdx < args.count {
    switch args[argIdx] {
    case "--root":
        argIdx += 1; if argIdx < args.count { test262Root = args[argIdx] }
    case "--suite":
        argIdx += 1; if argIdx < args.count { suites.append(args[argIdx]) }
    case "--filter":
        argIdx += 1; if argIdx < args.count { filterSubstr = args[argIdx] }
    case "--failures":
        argIdx += 1; if argIdx < args.count { showTopFailures = Int(args[argIdx]) ?? 15 }
    case "--samples":
        argIdx += 1; if argIdx < args.count { showSampleFails = Int(args[argIdx]) ?? 10 }
    case "--aot":
        useAOT = true
    case "--fuel":
        argIdx += 1; if argIdx < args.count { fuelLimit = Int64(args[argIdx]) ?? 5_000_000 }
    default:
        suites.append(args[argIdx])
    }
    argIdx += 1
}

if suites.isEmpty {
    suites = ["built-ins/JSON", "language/types", "built-ins/Math"]
}

let fm = FileManager.default
let harnessDir = (test262Root as NSString).appendingPathComponent("harness")
guard fm.fileExists(atPath: harnessDir) else {
    fputs("Error: test262 not found at '\(test262Root)'. Run scripts/fetch-test262.sh first.\n", stderr)
    exit(1)
}

var compiledHarness: [String: BytecodeModule] = [:]
if let hFiles = try? fm.contentsOfDirectory(atPath: harnessDir) {
    for f in hFiles where f.hasSuffix(".js") {
        let p = (harnessDir as NSString).appendingPathComponent(f)
        if let txt = try? String(contentsOfFile: p, encoding: .utf8),
           let mod = try? JSCompiler.compile(txt, moduleName: "harness/\(f)") {
            compiledHarness[f] = mod
        }
    }
}

let testBase = (test262Root as NSString).appendingPathComponent("test")
let finalHarness = compiledHarness
let finalUseAOT = useAOT
let finalFuel = fuelLimit

var grandTotal = 0
var grandPass = 0
var grandSkip = 0
var grandFail = 0
var globalReasons: [String: Int] = [:]
var sampleFailures: [(String, String)] = []

let tStart = DispatchTime.now().uptimeNanoseconds

for suite in suites {
    let suiteDir = (testBase as NSString).appendingPathComponent(suite)
    var files: [(full: String, rel: String)] = []
    if let enumerator = fm.enumerator(atPath: suiteDir) {
        for case let rel as String in enumerator {
            guard rel.hasSuffix(".js"), !rel.contains("_FIXTURE") else { continue }
            let fullRel = (suite as NSString).appendingPathComponent(rel)
            if let filterSubstr, !fullRel.contains(filterSubstr) { continue }
            files.append(((suiteDir as NSString).appendingPathComponent(rel), fullRel))
        }
    }
    files.sort { $0.rel < $1.rel }

    struct OutcomeBuffer: @unchecked Sendable {
        let ptr: UnsafeMutablePointer<TestOutcome>
    }

    let count = files.count
    let results = UnsafeMutablePointer<TestOutcome>.allocate(capacity: max(count, 1))
    results.initialize(repeating: .skip(""), count: max(count, 1))
    defer {
        results.deinitialize(count: max(count, 1))
        results.deallocate()
    }
    let outBuf = OutcomeBuffer(ptr: results)

    let snapshotFiles = files
    DispatchQueue.concurrentPerform(iterations: count) { i in
        outBuf.ptr[i] = runSingleTest(
            path: snapshotFiles[i].full,
            relPath: snapshotFiles[i].rel,
            compiledHarness: finalHarness,
            useAOT: finalUseAOT,
            fuelLimit: finalFuel
        )
    }

    var pass = 0, skip = 0, fail = 0
    for i in 0..<count {
        switch results[i] {
        case .pass:
            pass += 1
        case .skip:
            skip += 1
        case .fail(let reason):
            fail += 1
            let key = normalizeReason(reason)
            globalReasons[key, default: 0] += 1
            if sampleFailures.count < showSampleFails {
                sampleFailures.append((files[i].rel, reason))
            }
        }
    }

    let executed = pass + fail
    let pct = executed > 0 ? (Double(pass) * 100.0 / Double(executed)) : 0.0
    print(String(format: "%-28s  pass=%4d  fail=%4d  skip=%3d  (%.1f%% of %d)",
                 (suite as NSString).utf8String!, pass, fail, skip, pct, executed))
    grandTotal += count
    grandPass += pass
    grandSkip += skip
    grandFail += fail
}

let elapsedMs = Double(DispatchTime.now().uptimeNanoseconds - tStart) / 1_000_000.0
let grandExec = grandPass + grandFail
let grandPct = grandExec > 0 ? (Double(grandPass) * 100.0 / Double(grandExec)) : 0.0
print(String(format: "TOTAL: pass=%d fail=%d skip=%d (%.1f%% of %d) in %.0f ms",
             grandPass, grandFail, grandSkip, grandPct, grandExec, elapsedMs))

if showTopFailures > 0 && !globalReasons.isEmpty {
    print("\nTop failure reasons:")
    for (reason, cnt) in globalReasons.sorted(by: { $0.value > $1.value }).prefix(showTopFailures) {
        print(String(format: "  %5d  %s", cnt, (reason as NSString).utf8String!))
    }
}

if !sampleFailures.isEmpty {
    print("\nSample failures:")
    for (rel, reason) in sampleFailures {
        print("  \(rel): \(reason)")
    }
}
