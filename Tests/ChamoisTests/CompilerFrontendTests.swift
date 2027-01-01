import CChamoisABI
import Chamois
@testable import ChamoisCompile
import Testing

// Sources that are large, deep, or have line terminators and characters of all kinds. The expected
// results come from Node.js.

/// Makes the source of a function with many variables that hide each other in nested scopes.
private let scopeProgramGenerator = #"""
    // Makes a function with many variables that hide each other in nested scopes.
    function scopeProgram(seed, statements) {
      let state = seed;
      const rnd = (n) => { state = (state * 48271) % 2147483647; return state % n; };
      const pick = (list) => list[rnd(list.length)];
      const scopes = [], out = [];
      let left = statements, unique = 0;
      const open = (isFunction, names) => scopes.push({ isFunction, names: new Map(names), used: new Set(), vars: new Set() });
      const readable = () => { const all = new Map(); for (const s of scopes) for (const [n, k] of s.names) all.set(n, k); return [...all]; };
      const use = (name) => { for (let i = scopes.length - 1; i >= 0; i--) { scopes[i].used.add(name); if (scopes[i].names.has(name)) break; } return name; };
      const read = () => {
        const all = readable();
        if (!all.length || rnd(5) === 0) return String(rnd(100));
        const [name, kind] = pick(all);
        return kind === "object" ? use(name) + pick([".a", ".b"]) : use(name);
      };
      const expr = () => pick([() => read(), () => read() + " + " + read(), () => "(" + read() + " ^ " + read() + ")", () => read() + " % 7"])();
      const freeName = () => {
        const s = scopes[scopes.length - 1];
        for (let i = 0; i < 20; i++) {
          const name = rnd(4) && unique ? "v" + rnd(unique) : "n" + rnd(60);
          if (!s.names.has(name) && !s.used.has(name) && !s.vars.has(name)) return name;
        }
        return "u" + unique++;
      };
      const body = (depth) => { for (let n = 3 + rnd(12); n > 0 && left > 0; n--) statement(depth); };
      const statement = (depth) => {
        left--;
        const top = scopes[scopes.length - 1];
        const kind = rnd(depth > 5 ? 9 : 16);
        if (kind < 3) {
          const e = expr(), name = freeName(), k = pick(["let", "const"]);
          out.push(`${k} ${name} = ${e};`); top.names.set(name, k);
        } else if (kind === 3) {
          const e = expr(), name = "v" + unique++;
          out.push(`var ${name} = ${e};`);
          for (let i = scopes.length - 1; ; i--) { scopes[i].vars.add(name); if (scopes[i].isFunction) { scopes[i].names.set(name, "var"); break; } }
        } else if (kind === 4) {
          const a = expr(), b = expr(), name = freeName();
          out.push(`const ${name} = { a: ${a}, b: ${b} };`); top.names.set(name, "object");
        } else if (kind === 5) {
          const all = readable().filter(([, k]) => k === "let" || k === "var" || k === "object");
          if (all.length) { const [name, k] = pick(all); const e = expr(); out.push(`${use(name)}${k === "object" ? ".b" : ""} = ${e};`); }
        } else if (kind === 6) {
          out.push(`fs.push(() => ${expr()} + ":" + ${expr()});`);
        } else if (kind < 9) {
          const objects = readable().filter(([, k]) => k === "object");
          out.push(rnd(4) || !objects.length ? `log(${expr()});` : `log(JSON.stringify(${use(pick(objects)[0])}));`);
        } else if (kind < 11) {
          out.push("{"); open(false, []); body(depth + 1); scopes.pop(); out.push("}");
        } else if (kind === 11) {
          const name = "n" + rnd(60), k = rnd(50);
          out.push(`for (let ${name} = ${k}; ${name} < ${k + 2}; ${name}++) {`);
          open(false, [[name, "const"]]); body(depth + 2); scopes.pop(); out.push("}");
        } else if (kind === 12) {
          const e = expr(), name = "n" + rnd(60);
          out.push(`try { throw ${e}; } catch (${name}) {`);
          open(false, [[name, "let"]]); body(depth + 1); scopes.pop(); out.push(rnd(2) ? "}" : `} finally { log(${expr()}); }`);
        } else if (kind === 13) {
          out.push(`switch (${rnd(3)}) { case 0: case 1: case 2:`);
          open(false, []); body(depth + 1); scopes.pop(); out.push("}");
        } else {
          const p = "n" + rnd(60), q = "p" + rnd(9), name = "v" + unique++, a = expr(), b = expr();
          const isArrow = rnd(2);
          out.push(isArrow ? `const ${name} = (${p}, ${q}) => {` : `function ${name}(${p}, ${q}) {`);
          open(true, [[p, "let"], [q, "let"]]); body(depth + 2); out.push(`return ${expr()};`); scopes.pop();
          out.push(isArrow ? "};" : "}", `log(${name}(${a}, ${b}));`);
          for (const s of scopes) s.used.add(name);
        }
      };
      open(true, []);
      while (left > 0) statement(0);
      return `(function () {
    "use strict";
    let hash = 0, count = 0;
    const fs = [];
    const log = (x) => { x = String(x); count++; for (let i = 0; i < x.length; i++) hash = (hash * 31 + x.charCodeAt(i)) % 1000000007; };
    ${out.join("\n")}
    for (const f of fs) log(f());
    return hash + ":" + count;
    })()`;
    }
    """#

private let scopeProgramResults: [(statements: Int, seed: Int, expected: String)] = [
    (60, 1, "850917686:30"), (60, 2, "815071731:28"), (60, 3, "482107874:18"),
    (60, 4, "446439647:21"), (60, 5, "116896008:52"), (60, 6, "264408633:26"),
    (400, 1, "768534103:157"), (400, 2, "751836667:172"), (400, 3, "513538643:146"),
    (400, 4, "448311753:152"), (400, 5, "946201135:330"), (400, 6, "172973092:169"),
    (1500, 1, "580621531:556"), (1500, 2, "708385564:616"), (1500, 3, "755002668:706"),
]

/// Object literals that the compiler can replace with variables, and others that it must keep.
private let objectLiteralScript = #"""
    (function () {
      const out = [];
      const t = (f) => { let r; try { r = f(); } catch (e) { r = "throws " + e.name; } out.push(typeof r === "string" ? r : JSON.stringify(r)); };
      t(() => { const o = { a: 1, b: 2 }; o.a += 5; return o.a + o.b; });
      t(() => { const o = { a: 1 }; const p = { b: o }; p.b.a = 7; return o.a; });
      t(() => { const o = { a: 1 }; { const o = { a: 2 }; return o.a; } });
      t(() => { const o = { a: 1 }; const s = o.a; return s + (() => o.a)(); });
      t(() => { const s = o.a; const o = { a: 1 }; return s; });
      t(() => { const o = { a: 1, f: 3 }; delete o.a; return [o.a, o.f]; });
      t(() => { const o = { a: 1 }; return o.toString(); });
      t(() => { const o = { a: 1 }; return o?.a; });
      t(() => { const o = { a: { b: 2 } }; return o.a?.b; });
      t(() => { const o = { a: 1 }; o.c = 3; return o; });
      t(() => { let o = { a: 1 }; o = { a: 2 }; return o.a; });
      t(() => { const o = { a: 1 }; for (const k in o) return k; });
      t(() => { let r = 0; for (let i = 0; i < 4; i++) { const o = { a: i, b: i * 2 }; r += o.a * o.b; o.b = 1; r += o.b; } return r; });
      t(() => { const o = { a: 1, b: 2 }; switch (1) { case o.a: { const q = { z: o.b }; return q.z; } } });
      t(() => { const o = { a: 1 }; const [x, y] = [o.a, o]; return y.a + x; });
      t(() => { const o = { a: 1 }; ({ a: o.a } = { a: 9 }); return o.a; });
      t(() => { const o = { a: 1 }; const { a } = o; return a; });
      t(() => { const o = { a: 1 }; try { throw o.a; } catch (o) { return o + 1; } });
      t(() => { const a = { x: 1 }, b = { y: a.x + 1 }, c = { z: b.y + 1 }; return a.x + b.y * 10 + c.z * 100; });
      t(() => { const o = { a: 1 }; class C { static m() { return o; } } return C.m(); });
      t(() => { const o = { a: 1 }; function o2() { return typeof o; } return o2(); });
      t(() => { const o = {}; return 5; });
      t(() => { const o = { a: 1 }; return `${o.a}${o}`; });
      t(() => { const o = { a: 1 }; o.a++; ++o.a; o.a **= 2; return o.a; });
      t(() => { const o = { a: 1 }; const f = o.a ? o : null; return f; });
      t(() => { const o = { a: 1 }; label: { const o = { a: 5 }; if (o.a) break label; } return o.a; });
      return out.join("|");
    })()
    """#

private let objectLiteralExpected = #"8|7|2|2|throws ReferenceError|[null,3]|[object Object]|1|2|{"a":1,"c":3}|2|a|32|2|2|9|1|2|321|{"a":1}|object|5|1[object Object]|9|{"a":1}|1"#

@Suite("Compiler Frontend")
struct CompilerFrontendTests {
    private func check(_ bytecode: BytecodeModule, _ expected: String, _ name: String, aot: UnsafePointer<ChAotModule>? = nil) throws {
        for (mode, nurseryBytes, gcStress) in [("interpreter", 2 * 1024 * 1024, false), ("JIT", 4096, false), ("GC stress", 32_768, true)] {
            let vm = JSVM(nurseryBytes: nurseryBytes, oldSemiSpaceBytes: 8 * 1024 * 1024)
            vm.jitEnabled = mode == "JIT" && aot == nil
            vm.heap.gcStress = gcStress
            let loaded = try vm.loadModule(bytecode, sourceURL: "\(name).js")
            if let aot { try vm.registerAOTModule(aot, for: loaded) }
            let difference = textDifference(vm.readString(try vm.run(loaded)), expected)
            #expect(difference == nil, "\(name), \(mode), AOT: \(aot != nil)")
        }
    }

    @Test("Each token has the tag of its kind, and the parser can compare it with all tags")
    func tokenTags() throws {
        let source = """
            let const var function return if else while do for switch case default break continue true false null undefined
            new this typeof void delete in throw try catch finally class extends super instanceof debugger with
            ( ) { } [ ] , . ... ; : ? ?. => @ + - * ** x / % ++ -- = += -= *= **=
            x /= 2; x %= &= |= ^= <<= >>= >>>= &&= ||= ??= == != === !== < <= > >= && || ?? ! ~ & | ^ << >> >>>
            1.5; 10n; "text"; name; #field; `plain`; `a${1}b${2}c`; x = /a+/g;
            """
        var lexer = Lexer(source)
        let tokens = try lexer.tokenize()
        var seen: Set<UInt8> = [TokenTag.lazyBody.rawValue] // Only the lazy mode makes this token.
        for token in tokens {
            #expect(token.tag == token.kind.tag)
            #expect(token.is(token.kind.tag) && !token.is(.lazyBody))
            let name = String(describing: token.kind.tag), text = "\(token.kind)"
            #expect(text == name || text.hasPrefix(name + "("))
            seen.insert(token.tag.rawValue)
        }
        for value in UInt8.min...UInt8.max {
            guard let tag = TokenTag(rawValue: value) else { continue }
            #expect(seen.contains(value), "the source has no token \(tag)")
        }
    }

    @Test("variables that hide each other in nested scopes")
    func nestedScopes() throws {
        let vm = JSVM()
        _ = try vm.evaluate(scopeProgramGenerator)
        for (statements, seed, expected) in scopeProgramResults {
            let name = "scopes_\(statements)_\(seed)"
            let source = try #require(vm.readString(try vm.evaluate("scopeProgram(\(seed), \(statements))")))
            let bytecode = try JSCompiler.compile(source, moduleName: "\(name).js")
            try check(bytecode, expected, name)
            try check(try JSCompiler.compile(source, moduleName: "\(name).js", debugStatements: true), expected, name + " with debugger statements")
            // Clang needs seconds for each program.
            if statements < 100 && seed < 4 {
                let aotLib = try ClangAOTDriver.compileAndLoad(bytecode, ubsan: true)
                defer { withExtendedLifetime(aotLib) {} }
                try check(bytecode, expected, name, aot: aotLib.modulePointer)
            }
        }
    }

    @Test("object literals that become variables")
    func objectLiterals() throws {
        let bytecode = try JSCompiler.compile(objectLiteralScript, moduleName: "object_literals.js")
        try check(bytecode, objectLiteralExpected, "object literals")
        let aotLib = try ClangAOTDriver.compileAndLoad(bytecode, ubsan: true)
        defer { withExtendedLifetime(aotLib) {} }
        try check(bytecode, objectLiteralExpected, "object literals", aot: aotLib.modulePointer)
    }

    // The parser reads `a + b + c + ...` in a loop, but the tree is one level deeper for each operator.
    private static let chains: [(name: String, source: @Sendable (Int) -> String, result: @Sendable (Int) -> String)] = [
        ("+", { "result = (function (y) { return y\(String(repeating: " + y", count: $0)); })(1)" }, { "\($0 + 1)" }),
        ("+ of strings", { "result = ('a'\(String(repeating: " + 'b'", count: $0))).length" }, { "\($0 + 1)" }),
        ("- and *", { "result = (function (y) { return y\(String(repeating: " - y * 2", count: $0)); })(1)" }, { "\(1 - 2 * $0)" }),
        ("||", { "result = (function (y) { return y\(String(repeating: " || y", count: $0)) || 5; })(0)" }, { _ in "5" }),
        ("&&", { "result = (function (y) { return y\(String(repeating: " && y", count: $0)) && 5; })(1)" }, { _ in "5" }),
        ("&& and ||", { "result = (function (y) { return y\(String(repeating: " && y || y", count: $0 / 2)) || 5; })(0)" }, { _ in "5" }),
        ("&& after ||", { "result = (function (y) { return y || y\(String(repeating: " && y", count: min($0, 5000))) || 5; })(0)" }, { _ in "5" }),
        ("??", { "result = (function (y) { return y\(String(repeating: " ?? y", count: $0)) ?? 5; })(null)" }, { _ in "5" }),
        ("+ after await", { "(async function (y) { result = await y\(String(repeating: " + y", count: $0)); })(1)" }, { "\($0 + 1)" }),
        ("**", { "result = (function (y) { return y\(String(repeating: " ** y", count: min($0, 1000))); })(1)" }, { _ in "1" }),
        ("calls", { "result = (function (y) { return y\(String(repeating: ".m()", count: min($0, 1000))).n; })({ n: 5, m() { return this; } })" }, { _ in "5" }),
    ]

    @Test("very long chains of operators and calls", arguments: chains.indices)
    func longChains(index: Int) throws {
        let (name, source, result) = Self.chains[index]
        for count in [255, 256, 3000, 20_000] {
            let vm = JSVM()
            _ = try vm.evaluate("var result; " + source(count))
            #expect(try vm.drainMicrotasks())
            #expect(vm.readString(try vm.evaluate("String(result)")) == result(count), "\(name), \(count)")
        }
    }

    // The compiler first tries the stack of the thread, and then a thread with a stack of 256 MiB. The first
    // try must stop before the stack overflows, for all sizes (threads of GitHub runners have 16 MiB).
    @Test("long chains compile on threads with all stack sizes", arguments: [256, 1024, 3 << 10, 8 << 10, 16 << 10, 24 << 10, 48 << 10])
    func longChainsOnThreads(stackKiB: Int) {
        final class Results: @unchecked Sendable { var errors: [String] = [] }
        let results = Results()
        let ran = ChamoisPlatform.runOnLargeStack(stackBytes: stackKiB << 10) {
            for (name, source, _) in Self.chains {
                do { _ = try JSCompiler.compile(source(3000)) } catch { results.errors.append("\(name): \(error)") }
            }
            for depth in [40, 200, 320] {
                do { _ = try JSCompiler.compile("var f = \(String(repeating: "a => ", count: depth))1") } catch { results.errors.append("\(depth) functions: \(error)") }
            }
        }
        #expect(ran)
        #expect(results.errors == [])
    }

    @Test("a chain that is too long for the stack gives a compile error", arguments: [" + 1", " || 1", " && 1", " ?? 1", ".a"])
    func chainsWithoutLimit(link: String) {
        do {
            _ = try JSCompiler.compile("var x = {}; x\(String(repeating: link, count: 300_000));")
            Issue.record("the chain compiled")
        } catch {
            #expect("\(error)".contains("nested too deeply"))
        }
    }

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
