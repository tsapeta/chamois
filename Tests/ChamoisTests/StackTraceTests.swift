import Chamois
import ChamoisAOT
import ChamoisCompile
import ChamoisCore
import ChamoisVM
import Foundation
import Testing

// The lines of stack traces (LLP 0001, Source Positions and Debugger Markers): errors in parameters, class fields,
// constructors, async functions, and generators, also after the code is warm. The expected string has the function and
// the line of each frame and comes from Node.js.
private let stackScript = #"""
    var out = [];
    function note(name, e) { out.push(name + "\n" + e.stack); }
    function run(name, f) { try { const r = f(); if (r && r.then) r.then(undefined, (e) => note(name, e)); } catch (e) { note(name, e); } }

    // Errors in parameters.
    function defaultValue(
      a,
      b = missing) { return a + b; }
    run("default value", () => defaultValue());
    function pattern(
      { user: { name } }
    ) { return name; }
    run("pattern", () => pattern({}));
    const arrow = ([first]) =>
      first;
    run("arrow", () => arrow());
    function rest(a,
      ...[{ b }]) { return b; }
    run("rest", () => rest(1));
    function* generator(
      x = missing) { yield x; }
    run("generator parameter", () => generator());
    const literal = {
      method(
        x = missing) { return x; },
      get value() {
        return missing; },
    };
    run("method", () => literal.method());
    run("getter", () => literal.value);
    function defaultFunction(f = () => {
      missing;
    }) { f(); }
    run("function in a default value", () => defaultFunction());

    // Errors in classes.
    class Fields {
      one = 1;
      two =
        missing;
      three = 3; }
    run("field", () => new Fields());
    class NoConstructor
      extends Fields { }
    run("no constructor", () => new NoConstructor());
    class Derived extends Fields { constructor() {
      super(); } }
    run("super", () => new Derived());
    class Works { constructor(x) { this.x = x; } }
    class AfterFields extends Works {
      y = 2;
      constructor() {
        super(1);
        this.y();
      } }
    run("after super", () => new AfterFields());
    class SameStatement extends Works {
      y = 2;
      constructor() {
        super(1).z.z;
      } }
    run("statement of super", () => new SameStatement());
    class Private {
      #p =
        missing;
      read() { return this.#p; } }
    run("private field", () => new Private());
    class Constructor {
      constructor({ a }) { this.a = a; } }
    run("constructor", () => new Constructor());
    run("static field", () => class {
      static a = 1;
      static b =
        missing; });
    class Base extends null { }
    run("extends null", () => new Base());

    // Async functions and generators.
    async function early() {
      missing;
      await 1; }
    run("async", () => early());
    const named = async () => {
      await 1;
      missing; };
    run("after await", () => named());
    function take(f) { return f(); }
    function outer() { return take(async () => {
      missing;
      await 1; }); }
    run("async without a name", () => outer());
    async function parameter(
      x = missing) { await x; }
    run("async parameter", () => parameter());
    async function noAwait() {
      missing; }
    run("no await", () => noAwait());
    async function caller() {
      const r = early();
      return await r; }
    run("two async functions", () => caller());
    async function callsSync() { await 1;
      defaultValue(); }
    run("sync function after await", () => callsSync());
    class Methods {
      static async one() {
        missing; await 1; }
      two = async () => {
        missing; await 1; };
      async *three() { yield 1;
        missing; } }
    run("static async method", () => Methods.one());
    run("async field", () => new Methods().two());
    run("async generator", () => { const g = new Methods().three(); return g.next().then(() => g.next()); });
    run("generator", () => { function* values() { yield 1;
      missing; }
      for (const v of values()); });
    run("call and apply", () => { early.call(1).catch((e) => note("call", e));
      early.apply(1, []).catch((e) => note("apply", e)); });
    run("callback", () => { [early].forEach((f) => {
      f().catch((e) => note("forEach", e)); }); });
    run("executor", () => new Promise((resolve, reject) => {
      early().then(resolve, reject); }));
    async function twoArguments(a, b) {
      try { switch (a) { case 1: missing; case 2: await b; case 3: await a; } } finally { await 1; } }
    run("two parameters", () => twoArguments(1));
    function noArguments(a, b) {
      missing; }
    run("two parameters, no arguments", () => noArguments());
    const target = {};
    async function capture() {
      Error.captureStackTrace(target, capture); await 1; }
    function capturesHere() { capture();
      note("captureStackTrace", target); }
    capturesHere();

    // Code that is warm.
    let last;
    function warm() { for (let i = 0; i < 400; i++) { early().catch((e) => { last = e; }); try { new NoConstructor(); } catch (e) { last = e; } try { pattern({}); } catch (e) { last = e; } } }
    warm();
    run("warm async", () => early());
    run("warm class", () => new NoConstructor());
    run("warm pattern", () => pattern({}));
    """#

private let stackExpected = #"""
    default value: defaultValue@8 @9 run@3 @9
    pattern: pattern@11 @13 run@3 @13
    arrow: arrow@14 @16 run@3 @16
    rest: rest@18 @19 run@3 @19
    generator parameter: generator@21 @22 run@3 @22
    method: method@25 @29 run@3 @29
    getter: get value@27 @30 run@3 @30
    function in a default value: f@32 defaultFunction@33 @34 run@3 @34
    field: Fields@40 @42 run@3 @42
    no constructor: Fields@40 NoConstructor@43 @45 run@3 @45
    super: Fields@40 Derived@47 @48 run@3 @48
    after super: AfterFields@54 @56 run@3 @56
    statement of super: SameStatement@60 @62 run@3 @62
    private field: Private@65 @67 run@3 @67
    constructor: Constructor@69 @70 run@3 @70
    static field: <static>@74 @71 run@3 @71
    extends null: Base@75 @76 run@3 @76
    generator: values@116 @117 run@3 @115
    two parameters, no arguments: noArguments@128 @129 run@3 @129
    captureStackTrace: capturesHere@133 @135
    warm class: Fields@40 NoConstructor@43 @142 run@3 @142
    warm pattern: pattern@11 @143 run@3 @143
    async: early@80 @82 run@3 @82
    async without a name: @89 take@87 outer@88 @91 run@3 @91
    async parameter: parameter@93 @94 run@3 @94
    no await: noAwait@96 @97 run@3 @97
    static async method: one@107 @112 run@3 @112
    async field: two@109 @113 run@3 @113
    call: early@80 @118 run@3 @118
    apply: early@80 @119 run@3 @118
    forEach: early@80 @121 @120 run@3 @120
    warm async: early@80 @141 run@3 @141
    after await: named@85
    two async functions: early@80 caller@99 @101 run@3 @101
    sync function after await: defaultValue@8 callsSync@103
    executor: early@80 @123 @122 run@3 @122
    two parameters: twoArguments@125 @126 run@3 @126
    async generator: three@111 @114
    """#

/// The function and line of each frame in `text`, one line for each stack. A frame without a line has `?`.
private func frameLines(_ text: String) -> String {
    var out: [String] = []
    for line in text.split(separator: "\n") {
        guard line.hasPrefix("    at ") else {
            if line.prefixMatch(of: /\w*Error\b/) == nil { out.append(line + ":") }
            continue
        }
        guard let m = line.wholeMatch(of: /\ {4}at (?:(.*) \()?stack\.js(?::(\d+):\d+)?\)?/) else { continue }
        let name = m.1.map { $0 == "<anonymous>" ? "" : String($0) } ?? ""
        out[out.count - 1] += " \(name)@\(m.2.map(String.init) ?? "?")"
    }
    return out.joined(separator: "\n")
}

/// The segments of a source map with one generated line, as (address, line, column). The line is 0 when the segment
/// has no source.
private func mapSegments(_ json: String) throws -> [(address: Int, line: Int, column: Int)] {
    let object = try JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: Any]
    let digits = Dictionary(uniqueKeysWithValues: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/".enumerated().map { ($1, $0) })
    var out: [(address: Int, line: Int, column: Int)] = []
    var state = [0, 0, 0, 0]
    for segment in try #require(object?["mappings"] as? String).split(separator: ",") {
        var fields: [Int] = []
        var value = 0, shift = 0
        for c in segment {
            let digit = try #require(digits[c])
            value |= (digit & 31) << shift
            shift += 5
            if digit & 32 == 0 {
                fields.append(value & 1 == 1 ? -(value >> 1) : value >> 1)
                (value, shift) = (0, 0)
            }
        }
        #expect(fields.count == 1 || fields.count == 4)
        for i in fields.indices { state[i] += fields[i] }
        out.append((state[0], fields.count == 1 ? 0 : state[2] + 1, state[3] + 1))
    }
    return out
}

private func run(_ load: (JSVM) throws -> LoadedModule, nurseryBytes: Int = 2 * 1024 * 1024, gcStress: Bool = false, jit: Bool = false) throws -> String {
    let vm = JSVM(nurseryBytes: nurseryBytes, oldSemiSpaceBytes: 8 * 1024 * 1024)
    vm.jitEnabled = jit
    vm.heap.gcStress = gcStress
    _ = try vm.run(try load(vm))
    #expect(try vm.drainMicrotasks())
    return try #require(vm.readString(try vm.evaluate("out.join('\\n')")))
}

private let gcModes: [(nurseryBytes: Int, gcStress: Bool)] = [(2 * 1024 * 1024, false), (4096, false), (32_768, true)]

@Suite("Lines of stack traces")
struct StackTraceTests {
    @Test("frames have the lines of Node.js in the interpreter")
    func interpreter() throws {
        let module = try JSCompiler.compile(stackScript, moduleName: "stack.js")
        let image = module.serialized()
        let lazy = try JSCompiler.compile(stackScript, moduleName: "stack.js", lazy: true)
        let debug = try JSCompiler.compile(stackScript, moduleName: "stack.js", debugStatements: true)
        for (nurseryBytes, gcStress) in gcModes {
            for mode in ["module", "mapped image", "lazy", "debugger statements"] {
                let text = try run({ vm in
                    switch mode {
                    case "mapped image":
                        return try vm.loadMappedModule(image.withUnsafeBytes { try MappedBytecodeImage(copying: $0) }, sourceURL: "stack.js")
                    case "lazy":
                        vm.dynamicCodeCompiler = .javaScript
                        return try vm.loadModule(lazy, sourceURL: "stack.js")
                    case "debugger statements": return try vm.loadModule(debug, sourceURL: "stack.js")
                    default: return try vm.loadModule(module, sourceURL: "stack.js")
                    }
                }, nurseryBytes: nurseryBytes, gcStress: gcStress)
                #expect(textDifference(frameLines(text), stackExpected) == nil, "\(mode), nursery: \(nurseryBytes), GC stress: \(gcStress)")
            }
        }
    }

    @Test("the source map gives the same lines for code without positions")
    func sourceMap() throws {
        let module = try JSCompiler.compile(stackScript, moduleName: "stack.js")
        let segments = try mapSegments(module.sourceMapJSON(file: "stack.chbc", source: "stack.js"))
        #expect(zip(segments, segments.dropFirst()).allSatisfy { $0.address < $1.address })
        // Each instruction has the same position in the map and in the tables, also before the first statement.
        let codeLength = module.functions.reduce(0) { $0 + $1.code.count }
        var next = 0
        for address in 0..<codeLength {
            while next < segments.count && segments[next].address <= address { next += 1 }
            let segment = segments[next - 1]
            let position = module.sourcePosition(atCodeAddress: address)
            #expect(segment.line == position?.line ?? 0 && (position == nil || segment.column == position?.column), "address \(address)")
        }
        let stripped = module.withoutSourcePositions()
        let image = stripped.serialized(functionHashes: [])
        for (nurseryBytes, gcStress) in gcModes {
            for mapped in [false, true] {
                let text = try run({ vm in
                    mapped
                        ? try vm.loadMappedModule(image.withUnsafeBytes { try MappedBytecodeImage(copying: $0) }, sourceURL: "stack.js")
                        : try vm.loadModule(stripped, sourceURL: "stack.js")
                }, nurseryBytes: nurseryBytes, gcStress: gcStress)
                let symbolicated = text.replacing(/stack\.js:1:(\d+)/) { match in
                    let segment = segments.last { $0.address <= Int(match.1)! - 1 }!
                    return segment.line == 0 ? "stack.js" : "stack.js:\(segment.line):\(segment.column)"
                }
                #expect(textDifference(frameLines(symbolicated), stackExpected) == nil, "mapped: \(mapped), nursery: \(nurseryBytes), GC stress: \(gcStress)")
            }
        }
    }

    // AOT and JIT code has no lines and can run functions without frames. Each frame that a trace has must be in the
    // expected trace, in the same order, with the same line or no line.
    @Test("AOT and JIT code adds no frames and no wrong lines")
    func compiledCode() throws {
        let module = try JSCompiler.compile(stackScript, moduleName: "stack.js")
        let library = try ClangAOTDriver.compileAndLoad(module, ubsan: true)
        defer { withExtendedLifetime(library) {} }
        let expected = Dictionary(uniqueKeysWithValues: stackExpected.split(separator: "\n").map { ($0.prefix(while: { $0 != ":" }), $0.split(separator: " ")) })
        for aot in [true, false] {
            for (nurseryBytes, gcStress) in gcModes {
                let text = try run({ vm in
                    let loaded = try vm.loadModule(module, sourceURL: "stack.js")
                    if aot { try vm.registerAOTModule(library.modulePointer, for: loaded) }
                    return loaded
                }, nurseryBytes: nurseryBytes, gcStress: gcStress, jit: !aot)
                let traces = frameLines(text).split(separator: "\n")
                #expect(traces.count == expected.count)
                for trace in traces {
                    var rest = try #require(expected[trace.prefix(while: { $0 != ":" })])[...]
                    for frame in trace.split(separator: " ") {
                        let index = rest.firstIndex { $0 == frame || (frame.hasSuffix("@?") && $0.prefix(while: { $0 != "@" }) == frame.dropLast(2)) }
                        #expect(index != nil, "AOT: \(aot), nursery: \(nurseryBytes), GC stress: \(gcStress): \(trace)")
                        rest = index.map { rest[($0 + 1)...] } ?? rest
                    }
                }
            }
        }
    }
}
