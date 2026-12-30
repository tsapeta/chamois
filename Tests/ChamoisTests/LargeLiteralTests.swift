import CChamoisABI
import Chamois
@testable import ChamoisVM
import Foundation
import Testing

// Object literals with more constant properties than inline slots (LLP 0007#constant-literal-buffers).
// The expected output comes from Node.js: it runs the text of `largeLiteralScript()`.

// begin generator
/// Object literals with 2 to 1,100 properties, and operations on the objects.
func largeLiteralScript() -> String {
    var seed: UInt32 = 12345
    func random(_ n: Int) -> Int {
        seed = seed &* 1_664_525 &+ 1_013_904_223
        return Int(seed >> 8) % n
    }
    func name(_ i: Int) -> String {
        switch i % 11 {
        case 3: return "'icon-\(i)'"
        case 5: return "'zażółć\(i)'"
        case 7: return "\(i * 3)"
        case 8: return "'-\(i)'"
        case 9: return "'😀\(i)'"
        default: return "key\(i)"
        }
    }
    /// `undefined` is a name and not a constant for the compiler, so it ends the constant part of a literal.
    func value(_ i: Int, constant: Bool) -> String {
        switch random(12) {
        case 0: return "\(random(1000))"
        case 1: return "-\(random(1_000_000))"
        case 2: return "\(random(1000)).5"
        case 3: return "2147483648"
        case 4: return "-0"
        case 5: return "'text\(random(50))'"
        case 6: return "'żółw 😀 \(random(50))'"
        case 7: return "true"
        case 8: return "false"
        case 9: return "null"
        case 10: return constant ? "\(i).125" : "undefined"
        default: return "\(61440 + i)"
        }
    }
    func entries(_ range: Range<Int>, constant: Bool = true) -> String {
        range.map { "\(name($0)): \(value($0, constant: constant))" }.joined(separator: ", ")
    }
    var functions: [String] = []
    for n in [2, 16, 17, 254, 255, 256, 257, 262, 300, 700, 1100] {
        functions.append("function (x) { return { \(entries(0..<n)) }; }")
    }
    // The same names as the literals above, with other values.
    for n in [257, 700] {
        functions.append("function (x) { return { \(entries(0..<n)) }; }")
    }
    // Only the first properties are constants.
    functions.append("function (x) { return { \(entries(0..<300)), x, y: [x], \(entries(300..<320, constant: false)) }; }")
    functions.append("function (x) { return { \(entries(0..<255)), x, \(entries(255..<600, constant: false)) }; }")
    functions.append("function (x) { return { \(entries(0..<400)), key1: x, key400: 1 }; }")
    functions.append("function (x) { return { \(entries(0..<270)), m() { return super.toString === Object.prototype.toString; }, get g() { return x; } }; }")
    functions.append("function (x) { return { \(entries(0..<280)), ...{ a: x, key2: x }, ['c' + x]: 1 }; }")
    functions.append("function (x) { return { \(entries(0..<290)), __proto__: { inherited: x }, z: 1 }; }")
    functions.append("function (x) { return { __proto__: null, \(entries(0..<310)) }; }")
    functions.append("function (x) { return { ...x, \(entries(0..<310)) }; }")
    // Nested literals, and a literal in a default value.
    functions.append("function (x) { return { outer: { \(entries(0..<258)) }, list: [{ \(entries(0..<261)) }] }; }")
    functions.append("function (x, o = { \(entries(0..<259)) }) { return o; }")
    return """
        const makers = [
        \(functions.joined(separator: ",\n"))
        ];
        const out = [];
        function hash(text) {
          let h = 0x811c9dc5;
          for (let i = 0; i < text.length; i++) h = Math.imul(h ^ text.charCodeAt(i), 0x01000193);
          return (h >>> 0).toString(36);
        }
        function show(v) {
          if (Object.is(v, -0)) return '-0';
          if (typeof v === 'object' && v !== null) return '{' + Object.keys(v).map((k) => k + ':' + show(v[k])).join() + '}';
          return typeof v + ':' + String(v);
        }
        function reads(o) {
          let text = '';
          for (const k in o) text += k + '=' + show(o[k]) + ';';
          return text;
        }
        makers.forEach((make, index) => {
          const line = [index];
          const first = make(7), keys = Object.keys(first);
          line.push(keys.length, hash(keys.join()), hash(reads(first)), hash(JSON.stringify(first)));
          // Each call makes a new object, also of its numbers.
          for (let i = 0; i < 6; i++) {
            const o = make(7);
            for (const k of keys) if (typeof o[k] === 'number') o[k] += 0.25;
            o.key0 = i;
          }
          const second = make(7);
          line.push(reads(second) === reads(first), second !== first, show(second.key0), show(second['icon-256']), show(second[273 * 3]));
          line.push('key1' in second, 'key999' in second, Object.hasOwn(second, 'key253'), second.inherited, typeof second.m === 'function' && second.m(), second.g);
          // New, changed, and deleted properties.
          second.added = 1;
          second['icon-3'] = 'changed';
          second.key255 = { deep: [1] };
          delete second.key1;
          delete second.key260;
          second.key1 = 'again';
          line.push(hash(reads(second)), Object.keys(second).length);
          for (let i = 0; i < 40; i++) second['more' + i] = i / 4;
          line.push(hash(reads(second)));
          // Copies.
          const spread = { ...first, last: 1 }, assigned = Object.assign({ start: 1 }, first);
          const { key0, key2, ...rest } = first;
          line.push(hash(reads(spread)), hash(reads(assigned)), hash(reads(rest)), hash(show(Object.entries(first))));
          line.push(hash(show(Object.values(Object.freeze(make(8))))), Object.isFrozen(Object.freeze(make(8))));
          const child = Object.create(first);
          line.push(show(child.key256), show(child['żółw']), show(child.key0));
          out.push(line.join(' '));
        });
        // One place in the code sees objects of all literals.
        let sum = 0;
        for (let round = 0; round < 3; round++) {
          for (const make of makers) {
            const o = make(round);
            sum += (o.key256 === undefined ? 1 : 2) + (typeof o.key12 === 'number' ? o.key12 : 3) + (o.key299 ? 4 : 5);
          }
        }
        out.push(sum);
        out.join('\\n');
        """
}
// end generator

private let largeLiteralExpected = """
0 2 10pb9xu 5gja8h 1jthcv7 true true number:626 undefined:undefined undefined:undefined true false false  false  1wf3v7n 5 1lo6dqv 1sbm4jd 1pugdbz 1k2e70j gj3qsy kgk0tj true undefined:undefined undefined:undefined number:626
1 16 lwjs3c 1r6eo83 1j1xaij true true number:761.5 undefined:undefined undefined:undefined true false false  false  kx0gmo 18 1h8v90s d0xhtn 1apoddd kf3iib 1912qvx 1legzxa true undefined:undefined undefined:undefined number:761.5
2 17 65udn8 1vgboey 1824dt2 true true boolean:true undefined:undefined undefined:undefined true false false  false  1y02zyk 19 e6w6x4 p6xk5a 1a0ag0o o0paqf jvnitv 1xl5taw true undefined:undefined undefined:undefined boolean:true
3 254 1ar0em2 5o15fu 1b2y65e true true number:2147483648 undefined:undefined undefined:undefined true false true  false  1m69rrv 256 1p9ay8f 9j620e 1qd4xog 1pd4zoc l3xyi9 1vf6rn4 true undefined:undefined undefined:undefined number:2147483648
4 255 v44cm0 1sc9254 b05o22 true true number:2147483648 undefined:undefined undefined:undefined true false true  false  14e9ii6 257 1g66w82 1hdmtuc clsqoi k55gvv y2007a vc7iul true undefined:undefined undefined:undefined number:2147483648
5 256 170pxbh 1cfrcef 1wuqb9 true true boolean:true undefined:undefined undefined:undefined true false true  false  1orubl3 257 h2zi8b 1hp1atz 1vo5ma9 h23xg7 p5vnup 16dvfzj true undefined:undefined undefined:undefined boolean:true
6 257 139c0m2 1b35t8o 1w5nn33 true true number:175.5 number:-468722 undefined:undefined true false true  false  13i39p1 258 qci2pd 1kge7b8 mdkftk 13avreu 1ojk0gb 1uu54le true undefined:undefined undefined:undefined number:175.5
7 262 pwodcl cv5x87 1ioh9nf true true number:355 number:2147483648 undefined:undefined true false true  false  9lrznv 263 z92hof 18bbp8n asi0yf i6psp3 qpo708 phqspa true undefined:undefined undefined:undefined number:355
8 300 vc152u 1eak0ak 15971e4 true true number:0.125 boolean:false undefined:undefined true false true  false  1ppr8uq 301 16a8qba 1nfsfgg 31cfnw jluo1h 5sqd8k 1pjnohx true undefined:undefined undefined:undefined number:0.125
9 700 1k9qvjl 1rb2pi9 1yk80op true true string:text32 number:256.125 undefined:undefined true false true  false  13ccktr 701 6z1fqr 11rbikp 1b0pb0h tt6vlp 17ze9tx zm5ywn true undefined:undefined undefined:undefined string:text32
10 1100 13axh8u 1r9mjm5 hskkxh true true string:text49 -0 undefined:undefined true false true  false  1cl5ilg 1101 gg51k0 1oc3h0t 7v85wd l4qkz8 ug993j 1fgvkfw true undefined:undefined undefined:undefined string:text49
11 257 139c0m2 14a61hd rr6ljd true true boolean:true string:text26 undefined:undefined true false true  false  98fyqx 258 18qxgw5 a0yvqh zoj2fj fq4keu cksabe 1gsgm0p true undefined:undefined undefined:undefined boolean:true
12 700 1k9qvjl s3mi29 1r3eg27 true true number:2147483648 -0 undefined:undefined true false true  false  1u4ooak 701 j9gnzs v0jbyx 1ebnn0r 155ym8c 1lcdyjr 1cmacih true undefined:undefined undefined:undefined number:2147483648
13 322 13kjcrp 16z8uoj m51n7p true true number:387 string:żółw 😀 47 undefined:undefined true false true  false  qi6ahv 323 qkt1x3 1ogihrf w7fj4z b491cp 1p3h94k 1o3q9va true undefined:undefined undefined:undefined number:387
14 601 1tudvbv 14v96vx 3sedk true true number:721.5 object:null undefined:undefined true false true  false  1cea4op 602 1xpvdn9 1uowm65 136dqnx 1id9kdb hzypop en94cm true undefined:undefined undefined:undefined number:721.5
15 401 1sstcu ook7e7 1b164z true true string:text12 number:990 undefined:undefined true false true  false  e9yeze 402 edqvj2 3q2iv3 1nljo8f svrym7 epdm4d z8mr99 true undefined:undefined undefined:undefined string:text12
16 272 1wb9b36 14dydlw dum0af true true -0 boolean:false undefined:undefined true false true  true 7 1upfnsr 273 15gkfn3 gx9ujs mxb1wk 1h3dk4y 2rl446 1xn193w true undefined:undefined undefined:undefined -0
17 282 b147yg 1kn17xz j6qiz0 true true number:0.125 string:text42 undefined:undefined true false true  false  s9g299 283 jret61 1t5rwjr zbn4af 1egfm6u 1i33cxm 3gwdb true undefined:undefined undefined:undefined number:0.125
18 291 1epys8m d5cepj 1iqo8st true true string:text4 number:540.5 undefined:undefined true false true 7 false  1qewkup 292 k6isnp 1jldo25 evntb7 1t6reyh 12cxgu7 1ctnow4 true undefined:undefined undefined:undefined string:text4
19 310 1ib5v1y r9ic0m 1az7kmh true true number:0.125 number:61696 undefined:undefined true false true  false  1ae9ia 311 oio5xi 1n9thlu 1pud6pg 1faxst5 11rekdl 1fb0oso true undefined:undefined undefined:undefined number:0.125
20 310 1ib5v1y 13yajra homj2n true true number:810.5 number:61696 undefined:undefined true false true  false  citb0p 311 vry3vp nbiouq jx19t4 ss3sxj 12etlc1 8o0jlw true undefined:undefined undefined:undefined number:810.5
21 2 ovw4nk 5xruef xf5zic true true undefined:undefined undefined:undefined undefined:undefined false false false  false  1byn5f3 6 18na08j kpfwhj 418o1 5xruef 1lqul26 1gsdyzz true undefined:undefined undefined:undefined undefined:undefined
22 259 i4quiv 151rm67 b59szf true true boolean:false number:150 undefined:undefined true false true  false  21z4tv 260 1f3di13 1msnnin 16o8tb1 15dcd3f 1hfv2kf 1trmfd1 true undefined:undefined undefined:undefined boolean:false
32209847792.625
"""

@Suite("Large object literals")
struct LargeLiteralTests {
    @Test("large literals match Node.js", arguments: ["interpreter", "mapped image", "JIT", "AOT with UBSan", "debugger statements"])
    func matchesNode(mode: String) throws {
        let bytecode = try JSCompiler.compile(largeLiteralScript(), moduleName: "literals.js", debugStatements: mode == "debugger statements")
        #expect(bytecode.literalObjects.filter { $0.count > 255 }.count >= 15)
        #expect(bytecode.literalObjects.contains { $0.count == 1100 && $0.inlineCap == 255 })
        let aotLib = mode == "AOT with UBSan" ? try ClangAOTDriver.compileAndLoad(bytecode, ubsan: true) : nil
        defer { withExtendedLifetime(aotLib) {} }
        let image = bytecode.serialized()
        for (nurseryBytes, gcStress) in [(2 * 1024 * 1024, false), (4096, false), (32_768, false), (32_768, true)] {
            let vm = JSVM(nurseryBytes: nurseryBytes, oldSemiSpaceBytes: 8 * 1024 * 1024)
            vm.jitEnabled = mode == "JIT"
            vm.heap.gcStress = gcStress
            let loaded = mode == "mapped image"
                ? try vm.loadMappedModule(image.withUnsafeBytes { try MappedBytecodeImage(copying: $0, verifyChecksum: true) }, sourceURL: "literals.js")
                : try vm.loadModule(bytecode, sourceURL: "literals.js")
            if let aotLib { try vm.registerAOTModule(aotLib.modulePointer, for: loaded) }
            let difference = textDifference(vm.readString(try vm.run(loaded)), largeLiteralExpected)
            #expect(difference == nil, "\(mode), nursery: \(nurseryBytes), GC stress: \(gcStress)")
        }
    }

    /// `{ a0: 0.5, a1: 1.5, ... }`
    private func literal(_ count: Int, prefix: String = "a", add: Int = 0) -> String {
        "{" + (0..<count).map { "\(prefix)\($0): \($0 + add).5" }.joined(separator: ",") + "}"
    }

    @Test("Literals with the same names have the same shape, in C and in Swift")
    func shapes() throws {
        let source = """
            var make = [() => (\(literal(400))), () => (\(literal(400, add: 7))), () => (\(literal(400, prefix: "b"))), () => (\(literal(399)))];
            """
        for swiftFirst in [false, true] {
            let vm = JSVM()
            _ = try vm.evaluate(source)
            func shape(_ i: Int, inSwift: Bool) throws -> UInt32 {
                vm.heap.gcStress = inSwift
                defer { vm.heap.gcStress = false }
                let object = try #require(try vm.evaluate("make[\(i)]()").asPtr)
                return vm.heap.rawPtr(object).load(as: ChCellHeader.self).extra
            }
            let first = try shape(0, inSwift: swiftFirst)
            let count = vm.shapes.shapes.count
            #expect(try shape(0, inSwift: !swiftFirst) == first)
            #expect(try shape(1, inSwift: !swiftFirst) == first)
            #expect(vm.shapes.shapes.count == count)
            let other = try shape(2, inSwift: false)
            #expect(other != first)
            #expect(try shape(3, inSwift: true) != first)
            // One shape for each list of names.
            #expect(vm.shapes.shapes.count == count + 2)
            #expect(vm.shapes.liveCount(of: first) == 400)
        }
    }

    @Test("Literals keep their shapes in checkpoints, forks, and snapshots")
    func snapshots() throws {
        let program = "JSON.stringify([make(), other()]) + Object.keys(make()).length"
        let vm = JSVM()
        _ = try vm.evaluate("var make = () => (\(literal(500))), other = () => (\(literal(500, add: 3)));")
        let expected = try #require(vm.readString(try vm.evaluate(program)))
        #expect(expected.hasSuffix("500"))
        let checkpoint = try vm.checkpoint()
        let fork = try checkpoint.fork()
        #expect(fork.readString(try fork.evaluate(program)) == expected)
        _ = try vm.evaluate("make = () => (\(literal(600)))")
        _ = try vm.evaluate(program)
        try vm.rollback(to: checkpoint)
        #expect(vm.readString(try vm.evaluate(program)) == expected)
        let restored = try JSVM(snapshotData: vm.serializeSnapshot())
        #expect(restored.readString(try restored.evaluate(program)) == expected)
    }

    @Test("65,535 properties are in the literal, and an object can have more")
    func largest() throws {
        for (count, nurseryBytes) in [(65_535, 64 * 1024), (65_535, 4 * 1024 * 1024), (65_540, 64 * 1024)] {
            // 65,536 different names are the limit of a script, so the object gets the last ones from eval.
            let inLiteral = min(count, 65_500)
            let names = "Object.keys(o).length + ',' + o.a0 + ',' + o.a255 + ',' + o.a65499 + ',' + o.a\(count - 1) + ',' + (o.a\(count - 1) === \(count - 1).5)"
            let source = "var o = \(literal(inLiteral)); for (var i = \(inLiteral); i < \(count); i++) o['a' + i] = i + 0.5; \(names)"
            let vm = JSVM(nurseryBytes: nurseryBytes)
            #expect(vm.readString(try vm.evaluate(source)) == "\(count),0.5,255.5,65499.5,\(count - 1).5,true")
            try vm.collectMajorGC()
            #expect(try vm.evaluate("var s = 0; for (var k in o) s += o[k]; s").asNumber == Double(count) * Double(count) / 2)
        }
    }

    /// 70 arrays with 1,000 strings and 700 objects with 10 strings. Some of the strings are also in expressions and in
    /// a `switch`, which have only 16 bits for the index of a string.
    private static func manyStringsScript() -> String {
        var source = "const lists = [], maps = [];\n"
        for i in 0..<70 {
            source += "lists.push(() => [" + (0..<1000).map { "\"s\(i * 1000 + $0)\"" }.joined(separator: ",") + "]);\n"
        }
        for i in 0..<700 {
            source += "maps.push(() => ({" + (0..<10).map { "k\($0): \"\($0 % 2 == 0 ? "t" : "żółw ")\(i * 10 + $0)\"" }.joined(separator: ",") + "}));\n"
        }
        source += "const first = [" + (0..<300).map { "() => \"e\($0)\" + \"s\($0 * 233)\"" }.joined(separator: ",") + "];\n"
        return source + """
            const pick = (x) => { switch (x) { \((0..<40).map { "case \"s\($0 * 1750)\": return \($0);" }.joined(separator: " ")) case "only": return 40; default: return -1; } };
            let h = 0;
            const add = (s) => { for (let i = 0; i < s.length; i++) h = (h * 31 + s.charCodeAt(i)) | 0; };
            function work(step) {
              h = 0;
              for (let i = 0; i < 70; i += step) { const list = lists[i](); list.forEach(add); add(String(pick(list[250]) + pick(list[500]) + pick(list[0]))); }
              for (let i = 0; i < 700; i += step) { const map = maps[i](); for (const k in map) add(k + map[k]); }
              for (let i = 0; i < 300; i += step) add(first[i]());
              return [h, lists[69]()[999] === "s" + 69999, lists[69]()[999] === "s69999", maps[699]().k9 === "żółw 6999", maps[3]().k8 === "t38", pick("only"), pick("s68250"), pick("s1")].join();
            }

            """
    }

    @Test("more than 65,536 strings in literals", arguments: ["interpreter", "mapped image", "JIT", "AOT with UBSan", "linked AOT with UBSan"])
    func manyStrings(mode: String) throws {
        let bytecode = try JSCompiler.compile(Self.manyStringsScript(), moduleName: "strings.js")
        #expect(bytecode.strings.count > 77_000 && Set(bytecode.strings).count == bytecode.strings.count)
        let linked = mode == "linked AOT with UBSan"
        let aotLib = linked || mode == "AOT with UBSan"
            ? try ClangAOTDriver.compileAndLoad(bytecode, options: AOTEmitOptions(linked: linked), ubsan: true) : nil
        defer { withExtendedLifetime(aotLib) {} }
        let image = bytecode.serialized()
        for (nurseryBytes, gcStress, step, expected) in [
            (2 * 1024 * 1024, false, 1, "209239993,true,true,true,true,40,39,-1"),
            (32_768, false, 1, "209239993,true,true,true,true,40,39,-1"),
            (32_768, true, 23, "1926102359,true,true,true,true,40,39,-1"),
        ] {
            let vm = JSVM(nurseryBytes: nurseryBytes, oldSemiSpaceBytes: 8 * 1024 * 1024)
            vm.jitEnabled = mode == "JIT"
            let loaded = linked || mode == "mapped image"
                ? try vm.loadMappedModule(image.withUnsafeBytes { try MappedBytecodeImage(copying: $0, verifyChecksum: true) }, sourceURL: "strings.js")
                : try vm.loadModule(bytecode, sourceURL: "strings.js")
            if let aotLib { try vm.registerAOTModule(aotLib.modulePointer, for: loaded) }
            _ = try vm.run(loaded)
            vm.heap.gcStress = gcStress
            #expect(vm.readString(try vm.evaluate("work(\(step))")) == expected, "nursery: \(nurseryBytes), GC stress: \(gcStress)")
        }
    }

    @Test("Files with wrong literals are errors")
    func damagedFiles() throws {
        let good = try JSCompiler.compile("(\(literal(300))).a299", moduleName: "damaged.js")
        #expect(good.literalObjects.count == 1)
        func module(_ object: LiteralObjectDesc, _ entries: [LiteralObjEntry]) -> BytecodeModule {
            BytecodeModule(
                functions: good.functions, strings: good.strings, atoms: good.atoms, entryFunctionId: good.entryFunctionId,
                literalObjects: [object], literalArrays: good.literalArrays, literalObjEntries: entries,
                literalArrEntries: good.literalArrEntries, literalDoubles: good.literalDoubles)
        }
        let object = good.literalObjects[0]
        var twice = good.literalObjEntries
        twice[299] = twice[298]
        let wrong = [
            // Fewer inline slots than the other objects with this shape have.
            module(LiteralObjectDesc(entryOffset: 0, count: 300, inlineCap: 200, flags: object.flags), good.literalObjEntries),
            // More properties than the file has.
            module(LiteralObjectDesc(entryOffset: 1, count: 300, inlineCap: 255, flags: object.flags), good.literalObjEntries),
            // The same name two times.
            module(object, twice),
        ]
        for (i, bytecode) in wrong.enumerated() {
            let bytes = bytecode.serialized()
            if i < 2 {
                #expect(throws: (any Error).self) {
                    try bytes.withUnsafeBytes { try MappedBytecodeImage(copying: $0, verifyChecksum: true) }
                }
            }
            for gcStress in [false, true] {
                let vm = JSVM()
                vm.heap.gcStress = gcStress
                let image = try bytes.withUnsafeBytes { try MappedBytecodeImage(copying: $0, verifyChecksum: false) }
                #expect(throws: (any Error).self) {
                    try vm.run(vm.loadMappedModule(image))
                }
            }
        }
        let vm = JSVM()
        #expect(try vm.run(vm.loadModule(good)).asNumber == 299.5)
    }
}
