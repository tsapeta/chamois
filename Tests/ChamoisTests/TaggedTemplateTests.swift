import Foundation
import Testing
@testable import Chamois
@testable import ChamoisAOT
@testable import ChamoisCompile
@testable import ChamoisCore
@testable import ChamoisVM

// Tagged templates (LLP 0007#tagged-templates): one template object for each template of a parse.
// The output of the script shows which uses share one object. The expected string comes from Node.js.
private let templateScript = #"""
    function taggedTemplates() {
      const out = [];
      // Each template object gets a number at its first use, so the output shows which uses share one object.
      const seen = new Map();
      let log = "";
      const tag = (s, ...v) => {
        if (!seen.has(s)) seen.set(s, seen.size);
        log += " " + seen.get(s) + ":" + s.join("|") + (v.length ? "/" + v.map(x => typeof x === "string" ? x : typeof x).join() : "");
        return "T";
      };
      const run = (name, f) => {
        log = "";
        seen.clear();
        let end = "";
        try { const r = f(); end = r === undefined ? "" : " = " + String(r); } catch (e) { end = " ! " + (e.message || e); }
        out.push(name + ":" + log + end);
      };

      run("one site in a loop", () => { for (let i = 0; i < 4; i++) tag`a${i}b`; });
      run("equal texts in one expression", () => { for (let i = 0; i < 2; i++) [tag`x`, tag`x`, tag`x`]; });
      run("equal texts in two functions", () => {
        function a() { return tag`same${1}`; }
        function b() { return tag`same${1}`; }
        a(); b(); a(); b();
      });
      run("closures of one site", () => {
        const make = () => () => tag`m`;
        const f = make(), g = make();
        f(); g(); f();
      });
      run("equal cooked, different raw", () => { tag`\u0061`; tag`a`; tag`\x61`; });
      run("parts with the same joined text", () => { tag`a${1}b${2}`; tag`a${1}${2}b`; tag`${1}ab${2}`; tag`ab${1}${2}`; });
      run("invalid escapes", () => { const s = (x => x)`\u{q}${1}\9`; return [s[0], s[1], s.raw[0], s.raw[1], s.length].join(); });
      run("nested templates", () => { for (let i = 0; i < 2; i++) tag`a${tag`b`}c${tag`b`}d${`e${tag`b`}`}`; });
      run("tag of a tag", () => { const t = s => { tag(s); return t; }; for (let i = 0; i < 2; i++) t`q``q``r`; });
      run("members and calls as tags", () => {
        const o = { m(s) { tag(s); return this === o; }, get n() { return this.m; }, list: [tag] };
        const r = [];
        for (let i = 0; i < 2; i++) r.push(o.m`k`, o["m"]`k`, o.n`k`, (0, o.list[0])`k`);
        return r.length;
      });

      const abrupt = (kind) => {
        for (let i = 0; i < 3; i++) {
          try {
            tag`t`;
            if (kind === "break") break;
            if (kind === "continue") continue;
            if (kind === "return") return "r";
            if (kind === "throw") throw new Error("e");
          } finally {
            tag`fin`;
            try { if (i === 1) continue; tag`fin`; } finally { tag`inner${i}`; }
          }
          tag`after`;
        }
        return "end";
      };
      for (const kind of ["none", "break", "continue", "return", "throw"]) run("finally with " + kind, () => abrupt(kind));
      run("finally with all kinds", () => {
        const r = [];
        for (const kind of ["none", "break", "continue", "return", "throw"]) { try { r.push(abrupt(kind)); } catch (e) { r.push(e.message); } }
        return r.join();
      });

      run("heads of loops", () => {
        let i = 0;
        for (tag`init`; tag`test`, i < 2; tag`update`, i++) tag`body`;
        while (tag`test`, i < 4) i++;
        do { i++; } while (tag`test`, i < 7);
        for (const x of (tag`list`, [1, 2])) tag`list`;
        switch (tag`s`) { case tag`s`: tag`s`; }
      });
      run("conditions", () => {
        for (let i = 0; i < 3; i++) {
          (i ? tag`c` : tag`c`) && (i > 1 || tag`c`);
          if (tag`c` && i) tag`d`; else tag`d`;
        }
      });
      run("default values", () => {
        const f = (a = tag`p`, { b = tag`p`, c: [d = tag`p`] = [] } = {}) => a + b + d;
        const g = function (a = tag`p`) { return a; };
        f(); f(1, {}); f(1, { b: 2, c: [] }); g(); g();
      });
      run("parentheses that are not parameters", () => {
        const f = (a = tag`p`) => a;
        for (let i = 0; i < 2; i++) { (tag`p`); (tag`p`, tag`p`); f(); [i] = [(tag`p`, i)]; ({ x: i } = { x: (tag`p`, i) }); }
      });
      run("classes", () => {
        const make = () => class {
          x = tag`f`; static y = tag`f`; [tag`f`] = tag`f`; static { tag`f`; }
          m() { return tag`f`; } get g() { return tag`f`; } #p = tag`f`;
        };
        const A = make(), B = make();
        for (const C of [A, B, A]) { const c = new C(); c.m(); c.g; }
      });
      run("generators", () => {
        function* g(n) { for (let i = 0; i < n; i++) { try { yield tag`y`; } finally { tag`y`; } } }
        for (const x of g(3)) if (x !== "T") break;
        for (const x of g(3)) break;
        [...g(1), ...g(1)];
      });
      run("recursion", () => { const f = n => { tag`r${n}`; if (n) f(n - 1); tag`r${n}`; }; f(3); });

      run("eval of equal texts", () => { for (let i = 0; i < 3; i++) eval("tag`x`"); tag`x`; (0, eval)("(t => t`x`)")(tag); });
      run("eval inside a function", () => { const f = () => { tag`x`; eval("tag`x`; tag`x`"); }; f(); f(); });
      run("functions of eval", () => { const f = eval("() => tag`x`"), g = eval("() => tag`x`"); f(); g(); f(); g(); });
      run("Function", () => {
        const f = new Function("t", "return t`x`"), g = new Function("t", "return t`x`");
        f(tag); g(tag); f(tag); g(tag);
      });
      run("many texts", () => {
        const list = [];
        for (let i = 0; i < 60; i++) list.push(new Function("t", "t`n" + (i % 7) + "`; t`n" + (i % 7) + "`"));
        let calls = 0;
        const objects = new Set(), t = s => { calls++; objects.add(s); };
        for (let k = 0; k < 3; k++) for (const f of list) f(t);
        return calls + " calls, " + objects.size + " objects";
      });

      run("the objects", () => {
        const f = () => (s => s)`a${1}\n`;
        const s = f();
        const junk = [];
        for (let i = 0; i < 3000; i++) junk.push({ i: i + 0.5 });
        const d = Object.getOwnPropertyDescriptor(s, "raw");
        return [s === f(), s.raw === f().raw, Object.isFrozen(s), Object.isFrozen(s.raw), Array.isArray(s), Array.isArray(s.raw), d.writable, d.enumerable, d.configurable,
          Object.keys(s).join("."), JSON.stringify(s), JSON.stringify(s.raw), junk.length].join();
      });
      return out.join("\n");
    }
    taggedTemplates();
    """#

private let templateExpected = #"""
    one site in a loop: 0:a|b/number 0:a|b/number 0:a|b/number 0:a|b/number
    equal texts in one expression: 0:x 1:x 2:x 0:x 1:x 2:x
    equal texts in two functions: 0:same|/number 1:same|/number 0:same|/number 1:same|/number
    closures of one site: 0:m 0:m 0:m
    equal cooked, different raw: 0:a 1:a 2:a
    parts with the same joined text: 0:a|b|/number,number 1:a||b/number,number 2:|ab|/number,number 3:ab||/number,number
    invalid escapes: = ,,\u{q},\9,2
    nested templates: 0:b 1:b 2:b 3:a|c|d|/T,T,eT 0:b 1:b 2:b 3:a|c|d|/T,T,eT
    tag of a tag: 0:q 1:q 2:r 0:q 1:q 2:r
    members and calls as tags: 0:k 1:k 2:k 3:k 0:k 1:k 2:k 3:k = 8
    finally with none: 0:t 1:fin 2:fin 3:inner|/number 4:after 0:t 1:fin 3:inner|/number 0:t 1:fin 2:fin 3:inner|/number 4:after = end
    finally with break: 0:t 1:fin 2:fin 3:inner|/number = end
    finally with continue: 0:t 1:fin 2:fin 3:inner|/number 0:t 1:fin 3:inner|/number 0:t 1:fin 2:fin 3:inner|/number = end
    finally with return: 0:t 1:fin 2:fin 3:inner|/number = r
    finally with throw: 0:t 1:fin 2:fin 3:inner|/number ! e
    finally with all kinds: 0:t 1:fin 2:fin 3:inner|/number 4:after 0:t 1:fin 3:inner|/number 0:t 1:fin 2:fin 3:inner|/number 4:after 0:t 1:fin 2:fin 3:inner|/number 0:t 1:fin 2:fin 3:inner|/number 0:t 1:fin 3:inner|/number 0:t 1:fin 2:fin 3:inner|/number 0:t 1:fin 2:fin 3:inner|/number 0:t 1:fin 2:fin 3:inner|/number = end,end,end,r,e
    heads of loops: 0:init 1:test 2:body 3:update 1:test 2:body 3:update 1:test 4:test 4:test 4:test 5:test 5:test 5:test 6:list 7:list 7:list 8:s 9:s 10:s
    conditions: 0:c 1:c 2:c 3:d 4:c 1:c 2:c 5:d 4:c 2:c 5:d
    default values: 0:p 1:p 2:p 1:p 2:p 2:p 3:p 3:p
    parentheses that are not parameters: 0:p 1:p 2:p 3:p 4:p 5:p 0:p 1:p 2:p 3:p 4:p 5:p
    classes: 0:f 1:f 2:f 0:f 1:f 2:f 3:f 4:f 5:f 6:f 7:f 3:f 4:f 5:f 6:f 7:f 3:f 4:f 5:f 6:f 7:f
    generators: 0:y 1:y 0:y 1:y 0:y 1:y 0:y 1:y 0:y 1:y 0:y 1:y
    recursion: 0:r|/number 0:r|/number 0:r|/number 0:r|/number 1:r|/number 1:r|/number 1:r|/number 1:r|/number
    eval of equal texts: 0:x 1:x 2:x 3:x 4:x
    eval inside a function: 0:x 1:x 2:x 0:x 3:x 4:x
    functions of eval: 0:x 1:x 0:x 1:x
    Function: 0:x 1:x 0:x 1:x
    many texts: = 360 calls, 120 objects
    the objects: = true,true,true,true,true,true,false,false,false,0.1,["a","\n"],["a","\\n"],3000
    """#

@Suite("Tagged Templates")
struct TaggedTemplateTests {
    @Test("tagged templates match Node.js", arguments: ["interpreter", "mapped image", "lazy", "JIT", "AOT with UBSan", "debugger statements"])
    func matchesNode(mode: String) throws {
        let bytecode = try JSCompiler.compile(
            templateScript, moduleName: "templates.js", debugStatements: mode == "debugger statements", lazy: mode == "lazy")
        let aotLib = mode == "AOT with UBSan" ? try ClangAOTDriver.compileAndLoad(bytecode, ubsan: true) : nil
        defer { withExtendedLifetime(aotLib) {} }
        for (nurseryBytes, gcStress) in [(2 * 1024 * 1024, false), (4096, false), (32_768, true)] {
            let vm = JSVM(nurseryBytes: nurseryBytes, oldSemiSpaceBytes: 8 * 1024 * 1024)
            vm.dynamicCodeCompiler = .javaScript
            vm.jitEnabled = mode == "JIT"
            vm.heap.gcStress = gcStress
            let loaded = mode == "mapped image"
                ? try vm.loadMappedModule(image(of: bytecode), sourceURL: "templates.js")
                : try vm.loadModule(bytecode, sourceURL: "templates.js")
            if let aotLib { try vm.registerAOTModule(aotLib.modulePointer, for: loaded) }
            let difference = textDifference(vm.readString(try vm.run(loaded)), templateExpected)
            #expect(difference == nil, "\(mode), nursery: \(nurseryBytes), GC stress: \(gcStress)")
        }
    }

    private func image(of bytecode: BytecodeModule) throws -> MappedBytecodeImage {
        try bytecode.serialized().withUnsafeBytes { try MappedBytecodeImage(copying: $0, verifyChecksum: true) }
    }

    /// The function `name` returns the template object of its own site.
    private func siteModule(_ name: String) throws -> BytecodeModule {
        try JSCompiler.compile("var \(name) = () => (s => s)`text${1}end`; \(name)();", moduleName: "\(name).js")
    }

    @Test("equal templates of different modules have different objects")
    func modules() throws {
        for gcStress in [false, true] {
            let vm = JSVM()
            vm.dynamicCodeCompiler = .javaScript
            vm.heap.gcStress = gcStress
            // The names are not part of a template, so all modules give their site the same id.
            let names = ["a", "b", "c", "d"]
            for (i, name) in names.enumerated() {
                let bytecode = try siteModule(name)
                _ = try vm.run(i % 2 == 0 ? vm.loadModule(bytecode) : vm.loadMappedModule(image(of: bytecode)))
            }
            // A second load of the same code is a different module.
            _ = try vm.evaluate("var first = a;")
            _ = try vm.run(vm.loadMappedModule(image(of: siteModule("a"))))
            _ = try vm.evaluate("var e = eval('() => (s => s)`text${1}end`');")
            let result = try vm.evaluate("""
                const functions = [a, b, c, d, e, first];
                [new Set(functions.map(f => f())).size, functions.every(f => f() === f()), functions.every(f => f().join() === "text,end")].join();
                """)
            #expect(vm.readString(result) == "6,true,true", "GC stress: \(gcStress)")
        }
    }

    @Test("lazily compiled functions with equal templates have different objects")
    func lazyFunctions() throws {
        let source = (0..<4).map { "function f\($0)(tag) { return tag`x`; }\n" }.joined() + """
            const own = s => s, list = [f0, f1, f2, f3];
            [new Set(list.map(f => f(own))).size, list.every(f => f(own) === f(own))].join();
            """
        let bytecode = try JSCompiler.compile(source, moduleName: "lazy.js", lazy: true)
        #expect(bytecode.functions.contains { $0.lazyDesc != nil })
        let vm = JSVM()
        vm.dynamicCodeCompiler = .javaScript
        #expect(vm.readString(try vm.run(vm.loadModule(bytecode))) == "4,true")
    }

    @Test("a second realm, forks, rollback, and snapshots")
    func otherVMs() throws {
        for mapped in [false, true] {
            let vm = JSVM()
            vm.dynamicCodeCompiler = .javaScript
            let early = try vm.checkpoint()
            let bytecode = try siteModule("a")
            _ = try vm.run(mapped ? vm.loadMappedModule(image(of: bytecode)) : vm.loadModule(bytecode))
            _ = try vm.evaluate("var saved = a(); var b = eval('() => (s => s)`text${1}end`'); var savedB = b();")

            // New code can come after the checkpoint, the fork, or the snapshot.
            let check = "var n = eval('() => (s => s)`text${1}end`'); [a() === saved, b() === savedB, saved !== savedB, n() !== saved, n() !== savedB, n() === n()].join();"
            let expected = "true,true,true,true,true,true"
            let checkpoint = try vm.checkpoint()
            let snapshot = try vm.serializeSnapshot()
            #expect(vm.readString(try vm.evaluate(check)) == expected)
            let fork = try checkpoint.fork()
            fork.dynamicCodeCompiler = .javaScript
            #expect(fork.readString(try fork.evaluate(check)) == expected)
            let restored = try JSVM(snapshotData: snapshot)
            restored.dynamicCodeCompiler = .javaScript
            #expect(restored.readString(try restored.evaluate(check)) == expected)
            #expect(restored.readString(try restored.evaluate(check)) == expected)
            try vm.rollback(to: checkpoint)
            #expect(vm.readString(try vm.evaluate(check)) == expected)

            // The modules after a rollback use the indexes of the modules that it removed.
            try vm.rollback(to: early)
            #expect(vm.templateSites.isEmpty)
            _ = try vm.run(vm.loadModule(siteModule("a")))
            #expect(vm.readString(try vm.evaluate("var saved = a(); var b = eval('() => (s => s)`text${1}end`'); var savedB = b(); " + check)) == expected)

            let (realmId, _) = try vm.createRealm()
            let count = vm.templateSites.count
            try vm.withRealm(realmId) { _ = try vm.run(vm.loadModule(siteModule("a"))) }
            #expect(vm.templateSites.count == count + 1)
            #expect(vm.readString(try vm.evaluate("String(a() === saved)")) == "true")
        }
    }

    @Test("the bytecode of a source does not depend on earlier compilations")
    func stableBytecode() throws {
        let first = try JSCompiler.compile(templateScript, moduleName: "templates.js").serialized()
        _ = try siteModule("a")
        #expect(try JSCompiler.compile(templateScript, moduleName: "templates.js").serialized() == first)
        // The ids are exact integers, also after the conversion to a number constant.
        let ids = try JSCompiler.compile("var f = t => [t`a`, t`a`, t`b${1}`, t``]", moduleName: "ids.js").functions
            .flatMap(\.consts).filter { $0 > 4_294_967_296 }
        #expect(Set(ids).count == 4 && ids.allSatisfy { $0 < 9_007_199_254_740_992 && $0 == $0.rounded() })
    }
}
