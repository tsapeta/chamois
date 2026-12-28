import Chamois
import ChamoisAOT
import ChamoisCompile
import ChamoisCore
import ChamoisVM
import Testing

// Functions in blocks of sloppy code (LLP 0007, Functions in Blocks): the `var` with the name of the function, the
// cases without it, scripts, `eval`, and the declarations that are syntax errors. The expected string comes from Node.js.
private let blockFunctionsScript = #"""
    var out = [];
    function t(n, f) { var r; try { r = String(f()); } catch (e) { r = "throws " + e.name; } out.push(n + " " + r); }
    // Functions in blocks at the top level of a script.
    var before = typeof top1; { function top1() { return 1; } } out.push("script " + before + " " + typeof top1 + " " + typeof globalThis.top1);
    if (true) function top2() { return 2; } out.push("script if " + top2());
    try { throw 3; } catch (top3) { var top3 = 4; out.push("catch " + top3); } out.push("after catch " + top3);
    let top4 = 5; { function top4() { } } out.push("let " + top4);
    switch (1) { case 0: function top5() { return 5; } } out.push("switch " + typeof top5);
    for (var i = 0; i < 2; i++) { function top6() { return i; } } out.push("for " + top6());
    t("assigned", function () { var c; if (1) { function c() { return 1; } } return typeof c; });
    t("after a statement", function () { var c; if (1) { 5; function c() { return 1; } } return typeof c; });
    t("no var", function () { if (1) { function c() { return 1; } } return typeof c; });
    t("before the block", function () { var r = typeof c; { function c() { } } return r + typeof c; });
    t("block that does not run", function () { if (0) { function c() { return 1; } } return typeof c; });
    t("replaces a value", function () { var c = 3; if (1) { function c() { return 1; } } return typeof c; });
    t("loop", function () { var c; for (var i = 0; i < 2; i++) { function c() { return i; } } return c(); });
    t("try", function () { var c; try { function c() { return 1; } null.x; } catch (e) { return typeof c; } });
    t("catch", function () { try { null.x; } catch (e) { function c() { return typeof e; } } return c(); });
    t("finally", function () { try { } finally { function c() { return 4; } } return c(); });
    t("switch", function () { var c; switch (1) { case 1: function c() { return 1; } } return typeof c; });
    t("switch with an earlier function", function () { switch (2) { case 1: function c() { return 1; } case 2: return typeof c; } });
    t("parameter", function (c) { if (1) { function c() { return 1; } } return typeof c; });
    t("rest parameter", function (...c) { { function c() { return 1; } } return typeof c; });
    t("default value", function (a = 1) { { function a() { } function b() { } } return typeof a + typeof b; });
    t("closure", function () { if (1) { function c() { return 1; } } function g() { return typeof c; } return g(); });
    t("closure in the block", function () { { function c() { return d(); } function d() { return 6; } } return c() + d(); });
    t("var after the block", function () { if (1) { function c() { return 1; } } var c; return typeof c; });
    t("write in the block", function () { var c = 1; { c = 2; function c() { } c = 3; } return typeof c + String(c); });
    t("write before the function", function () { { c = 2; function c() { } } return typeof c; });
    t("write in the function", function () { { function c() { c = 5; } c(); var r = typeof c; } return r + typeof c; });
    t("outer function", function () { function c() { return 1; } { function c() { return 2; } } return c(); });
    t("strict", function () { "use strict"; var c; { function c() { return 2; } } return typeof c; });
    t("strict without var", function () { "use strict"; { function c() { return 2; } } return typeof c; });
    t("let of the function", function () { let c = 1; { function c() { } } return c; });
    t("const of the function", function () { const c = 1; if (1) { function c() { } } return c; });
    t("class of the function", function () { class c { } { function c() { } } return Object.getOwnPropertyNames(c).join(); });
    t("let of an outer block", function () { { let c = 1; { function c() { return 2; } } } return typeof c; });
    t("let of a loop", function () { for (let c = 0; c < 1; c++) { function c() { return 2; } } return typeof c; });
    t("name of a catch parameter", function () { try { throw 1; } catch (c) { { function c() { return 2; } } } return typeof c; });
    t("pattern in catch", function () { try { throw { c: 1 }; } catch ({ c }) { { function c() { return 2; } } } return typeof c; });
    t("label", function () { var c; L: function c() { return 2; } return typeof c; });
    t("if", function () { var c; if (1) function c() { return 2; } return typeof c; });
    t("else", function () { if (0); else function c() { return 2; } return typeof c; });
    t("async function", function () { if (1) { async function c() { return 2; } } return typeof c; });
    t("generator", function () { { function* c() { yield 2; } } return typeof c; });
    t("two blocks", function () { var r = []; { function c() { return 1; } } r.push(c()); { function c() { return 2; } } r.push(c()); return r; });
    t("same block", function () { { function c() { return 1; } function c() { return 2; } } return c(); });
    t("arrow function", function () { return (() => { { function c() { return 3; } } return c(); })(); });
    t("method", function () { return ({ m() { { function c() { return 3; } } return c(); } }).m(); });
    t("getter", function () { return ({ get m() { if (1) { function c() { return 3; } } return c(); } }).m; });
    t("class body", function () { return new (class { m() { { function c() { return 3; } } return typeof c; } })().m(); });
    t("in a generator", function () { return [...(function* () { { function c() { return 3; } yield c(); } yield c(); })()]; });
    t("in an async function", function () { var r = []; (async function () { { function c() { return 3; } } r.push(c()); await 0; })(); return r; });
    t("eval", function () { eval("{ function c() { return 7; } }"); return c(); });
    t("strict eval", function () { eval("'use strict'; { function c() { return 7; } }"); return typeof c; });
    t("Function", function () { return Function("{ function c() { return 8; } } return c();")(); });
    t("with", function () { return Function("with ({ c: 1 }) { { function c() { return 8; } } } return typeof c;")(); });
    t("name", function () { { function c() { return 8; } } return c.name + c.length; });
    t("recursion", function () { { function c(n) { return n ? n + c(n - 1) : 0; } } return c(5); });
    t("many calls", function () { var s = 0; for (var i = 0; i < 40; i++) { if (i % 2) { function c() { return i; } } s += c ? c() : 0; } return s; });
    t("let after the block in one scope", function () { try { return eval("let c = 1; { function c() { } } c"); } catch (e) { return e.name; } });
    for (var code of ["{ function c() { } let c; }", "{ let c; function c() { } }", "{ var c; function c() { } }", "{ function c() { } var c; }", "function c() { } let c;", "{ async function c() { } function c() { } }", "'use strict'; { function c() { } function c() { } }", "'use strict'; if (1) function c() { }", "if (1) async function c() { }", "if (1) function* c() { }", "while (0) function c() { }", "label: { function c() { } }", "let c; { var c; }", "let c; { function c() { } }", "switch (0) { case 0: let c; case 1: function c() { } }", "try { } catch (c) { function c() { } }", "try { } catch (c) { let c; }", "try { } catch ([c]) { var c; }", "try { } catch (c) { for (var c of []); }"])
      t(code, function () { new Function(code); return "ok"; });
    out.join("\n")
    """#

private let blockFunctionsExpected = #"""
    script undefined function function
    script if 2
    catch 4
    after catch undefined
    let 5
    switch undefined
    for 2
    assigned function
    after a statement function
    no var function
    before the block undefinedfunction
    block that does not run undefined
    replaces a value function
    loop 2
    try function
    catch object
    finally 4
    switch function
    switch with an earlier function function
    parameter undefined
    rest parameter object
    default value numberfunction
    closure function
    closure in the block 12
    var after the block function
    write in the block number2
    write before the function number
    write in the function numberfunction
    outer function 2
    strict undefined
    strict without var undefined
    let of the function 1
    const of the function 1
    class of the function length,name,prototype
    let of an outer block undefined
    let of a loop undefined
    name of a catch parameter function
    pattern in catch undefined
    label function
    if function
    else function
    async function undefined
    generator undefined
    two blocks 1,2
    same block 2
    arrow function 3
    method 3
    getter 3
    class body undefined
    in a generator 3,3
    in an async function 3
    eval 7
    strict eval undefined
    Function 8
    with function
    name c0
    recursion 15
    many calls 780
    let after the block in one scope 1
    { function c() { } let c; } throws SyntaxError
    { let c; function c() { } } throws SyntaxError
    { var c; function c() { } } throws SyntaxError
    { function c() { } var c; } throws SyntaxError
    function c() { } let c; throws SyntaxError
    { async function c() { } function c() { } } throws SyntaxError
    'use strict'; { function c() { } function c() { } } throws SyntaxError
    'use strict'; if (1) function c() { } throws SyntaxError
    if (1) async function c() { } throws SyntaxError
    if (1) function* c() { } throws SyntaxError
    while (0) function c() { } throws SyntaxError
    label: { function c() { } } ok
    let c; { var c; } throws SyntaxError
    let c; { function c() { } } ok
    switch (0) { case 0: let c; case 1: function c() { } } throws SyntaxError
    try { } catch (c) { function c() { } } throws SyntaxError
    try { } catch (c) { let c; } throws SyntaxError
    try { } catch ([c]) { var c; } throws SyntaxError
    try { } catch (c) { for (var c of []); } ok
    """#

@Suite("Block Functions")
struct BlockFunctionTests {
    @Test("functions in blocks match Node.js", arguments: ["interpreter", "mapped image", "JIT", "AOT with UBSan"])
    func blockFunctions(mode: String) throws {
        let bytecode = try JSCompiler.compile(blockFunctionsScript, moduleName: "blockFunctions.js")
        let aotLib = mode == "AOT with UBSan" ? try ClangAOTDriver.compileAndLoad(bytecode, ubsan: true) : nil
        defer { withExtendedLifetime(aotLib) {} }
        let image = bytecode.serialized()
        for (nurseryBytes, gcStress) in [(2 * 1024 * 1024, false), (4096, false), (32_768, true)] {
            let vm = JSVM(nurseryBytes: nurseryBytes, oldSemiSpaceBytes: 8 * 1024 * 1024)
            vm.dynamicCodeCompiler = .javaScript
            vm.jitEnabled = mode == "JIT"
            vm.heap.gcStress = gcStress
            let loaded = mode == "mapped image"
                ? try vm.loadMappedModule(image.withUnsafeBytes { try MappedBytecodeImage(copying: $0, verifyChecksum: true) }, sourceURL: "blockFunctions.js")
                : try vm.loadModule(bytecode, sourceURL: "blockFunctions.js")
            if let aotLib { try vm.registerAOTModule(aotLib.modulePointer, for: loaded) }
            let result = vm.readString(try vm.run(loaded))
            let difference = textDifference(result, blockFunctionsExpected)
            #expect(difference == nil, "\(mode), nursery: \(nurseryBytes), GC stress: \(gcStress)")
        }
    }
}
