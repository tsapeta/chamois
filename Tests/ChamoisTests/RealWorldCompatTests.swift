import Chamois
import ChamoisCore
import ChamoisNode
import Foundation
import Testing

@Suite("Real-World JS/TS, npm Ecosystem, and node:async_hooks Compatibility")
struct RealWorldCompatTests {
    @Test("node:async_hooks AsyncLocalStorage and AsyncResource propagate across sync, Promises, microtasks, timers, and sandboxed mode")
    func testNodeAsyncHooks() throws {
        let js = """
        import {
            AsyncLocalStorage,
            AsyncResource,
            executionAsyncId,
            triggerAsyncId,
            executionAsyncResource,
            createHook,
        } from "node:async_hooks";
        import bareHooks from "async_hooks";

        const als = new AsyncLocalStorage({ defaultValue: "none", name: "req" });
        const log = [];

        // 1. Basic run, nested run, exit, throw restoration, defaultValue, disable.
        log.push("init:" + als.getStore() + ":" + als.name + ":" + (bareHooks.AsyncLocalStorage === AsyncLocalStorage));
        als.run("req-1", () => {
            log.push("in1:" + als.getStore());
            als.run("req-2", () => {
                log.push("in2:" + als.getStore());
                als.exit(() => {
                    log.push("exit:" + als.getStore());
                });
                log.push("afterExit:" + als.getStore());
            });
            log.push("after2:" + als.getStore());
            try {
                als.run("req-err", () => { throw new Error("boom"); });
            } catch (e) {
                log.push("caught:" + als.getStore());
            }
        });
        log.push("outside:" + als.getStore());

        // 2. Snapshot and bind.
        let snapRunner;
        let boundFn;
        als.run("snap-val", () => {
            snapRunner = AsyncLocalStorage.snapshot();
            boundFn = AsyncLocalStorage.bind((x) => als.getStore() + ":" + x);
        });
        log.push("snap:" + snapRunner(() => als.getStore()));
        log.push("bind:" + boundFn(42));

        // 3. AsyncResource + executionAsyncId / triggerAsyncId / createHook.
        let res;
        als.run("res-ctx", () => {
            res = new AsyncResource("CustomJob");
        });
        const resOut = res.runInAsyncScope((a, b) => {
            return [
                als.getStore(),
                executionAsyncId() === res.asyncId(),
                triggerAsyncId() === res.triggerAsyncId(),
                executionAsyncResource() === res,
                a + b,
            ].join(",");
        }, null, 3, 4);
        log.push("res:" + resOut);
        const h = createHook({ init() {} }).enable().disable();
        log.push("hook:" + (typeof h.enable === "function"));

        // 4. Interleaved async/await + queueMicrotask + setTimeout isolation.
        async function handleRequest(id, delayMs) {
            return als.run(id, async () => {
                const s0 = als.getStore();
                await Promise.resolve();
                const s1 = als.getStore();
                const s2 = await new Promise((resolve) => {
                    queueMicrotask(() => {
                        setTimeout(() => resolve(als.getStore()), delayMs);
                    });
                });
                return s0 + "/" + s1 + "/" + s2;
            });
        }

        const [rA, rB] = await Promise.all([
            handleRequest("A", 10),
            handleRequest("B", 2),
        ]);
        log.push("async:" + rA + ";" + rB);
        log.push("afterAsync:" + als.getStore());

        // 5. disable() clears store.
        const als2 = new AsyncLocalStorage();
        als2.run("live", () => {
            als2.disable();
            log.push("disabled:" + String(als2.getStore()));
        });

        globalThis.__asyncHooksResult = log.join("|");
        """

        let expected = [
            "init:none:req:true",
            "in1:req-1",
            "in2:req-2",
            "exit:none",
            "afterExit:req-2",
            "after2:req-1",
            "caught:req-1",
            "outside:none",
            "snap:snap-val",
            "bind:snap-val:42",
            "res:res-ctx,true,true,true,7",
            "hook:true",
            "async:A/A/A;B/B/B",
            "afterAsync:none",
            "disabled:undefined",
        ].joined(separator: "|")

        for (sandboxed, gcStress) in [(false, false), (true, false), (false, true)] {
            let vm = JSVM()
            vm.heap.gcStress = gcStress
            let loop = vm.ensureEventLoop()
            try vm.installWebGlobals(options: sandboxed ? .sandboxed : .default)
            _ = try vm.installTimers()
            let loader = JSModuleLoader()
            loader.attachDynamicImport(to: vm)
            let opts: NodeBuiltinsOptions = sandboxed ? .sandboxed : .default
            try vm.installNodeBuiltins(loader: loader, options: opts)
            _ = try vm.evaluateModule(js, virtualPath: "/compat-test/async_hooks_test.mjs", loader: loader)
            try loop.drain(on: vm)
            loader.clearCache(on: vm)
            #expect(vm.readString(vm.getGlobal("__asyncHooksResult")) == expected)
        }
    }

    @Test("Deep class getter, super, and Array.prototype.reduce AST recursion (Ajv pattern) succeeds without hitting hostCallDepth")
    func testDeepGetterSuperReduceRecursion() throws {
        let js = """
        "use strict";
        class ParentNode {
            constructor(nodes) { this.nodes = nodes; }
            get names() {
                return this.nodes.reduce((acc, n) => acc + n.names, 0);
            }
        }
        class BlockNode extends ParentNode {}
        class IfNode extends BlockNode {
            constructor(nodes) { super(nodes); }
            get names() {
                return super.names + 1;
            }
        }
        class LeafNode {
            get names() { return 1; }
        }
        // Build a 60-level nested IfNode AST (exceeds old debug 48 / release 96 2x-depth caps).
        let cur = new LeafNode();
        for (let i = 0; i < 60; i++) {
            cur = new IfNode([cur]);
        }
        String(cur.names);
        """
        final class ResultBox: @unchecked Sendable {
            var out: String?
            var err: Error?
        }
        for gcStress in [false, true] {
            for jit in [false, true] {
                let box = ResultBox()
                let ran = ChamoisPlatform.runOnLargeStack(stackBytes: 8 << 20) {
                    do {
                        let vm = JSVM()
                        vm.heap.gcStress = gcStress
                        vm.jitEnabled = jit
                        let out = try vm.evaluate(js)
                        box.out = vm.readString(out)
                    } catch {
                        box.err = error
                    }
                }
                #expect(ran)
                if let err = box.err { throw err }
                #expect(box.out == "61")
            }
        }
    }

    @Test("Hermetic multi-package ESM/CJS/TSX ecosystem: dual exports, automatic JSX SSR, Proxy drafts, dynamic Function, and HTTP+zlib+AsyncLocalStorage")
    func testHermeticEcosystemPatterns() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("chamois-compat-\(UUID().uuidString)")
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: root) }

        // 1. Mini automatic JSX runtime package (`node_modules/mini-jsx`) with subpath exports.
        let jsxPkg = root.appendingPathComponent("node_modules/mini-jsx")
        try fm.createDirectory(at: jsxPkg, withIntermediateDirectories: true)
        try """
        {
          "name": "mini-jsx",
          "type": "module",
          "exports": {
            ".": "./index.js",
            "./jsx-runtime": "./jsx-runtime.js"
          }
        }
        """.write(to: jsxPkg.appendingPathComponent("package.json"), atomically: false, encoding: .utf8)
        try """
        export const Fragment = Symbol.for("mini.fragment");
        export function jsx(type, props) {
          return { type, props: props || {} };
        }
        export const jsxs = jsx;
        export function render(node) {
          if (node == null || typeof node === "boolean") return "";
          if (typeof node === "string" || typeof node === "number") return String(node);
          if (Array.isArray(node)) return node.map(render).join("");
          if (node.type === Fragment) return render(node.props.children);
          if (typeof node.type === "function") return render(node.type(node.props));
          const attrs = Object.entries(node.props)
            .filter(([k, v]) => k !== "children" && v != null && v !== false)
            .map(([k, v]) => ` ${k}="${String(v)}"`)
            .join("");
          return `<${node.type}${attrs}>${render(node.props.children)}</${node.type}>`;
        }
        """.write(to: jsxPkg.appendingPathComponent("jsx-runtime.js"), atomically: false, encoding: .utf8)
        try """
        export { render, Fragment } from "./jsx-runtime.js";
        """.write(to: jsxPkg.appendingPathComponent("index.js"), atomically: false, encoding: .utf8)

        // 2. Dual CJS/ESM utility package (`node_modules/dual-util`) using conditional exports.
        let dualPkg = root.appendingPathComponent("node_modules/dual-util")
        try fm.createDirectory(at: dualPkg, withIntermediateDirectories: true)
        try """
        {
          "name": "dual-util",
          "exports": {
            ".": {
              "import": "./index.mjs",
              "require": "./index.cjs"
            }
          }
        }
        """.write(to: dualPkg.appendingPathComponent("package.json"), atomically: false, encoding: .utf8)
        try """
        export const mode = "esm";
        export function compileChecker(field) {
          return new Function("obj", "return typeof obj." + field + " === 'number' && obj." + field + " > 0;");
        }
        """.write(to: dualPkg.appendingPathComponent("index.mjs"), atomically: false, encoding: .utf8)
        try """
        module.exports = { mode: "cjs", double: (n) => n * 2 };
        """.write(to: dualPkg.appendingPathComponent("index.cjs"), atomically: false, encoding: .utf8)

        // 3. Entry TSX module exercising automatic JSX, dual CJS/ESM, Proxy immutable draft, and HTTP + zlib + AsyncLocalStorage.
        let entryURL = root.appendingPathComponent("app.tsx")
        try """
        /** @jsxImportSource mini-jsx */
        import { render } from "mini-jsx";
        import { mode as esmMode, compileChecker } from "dual-util";
        import { createRequire } from "node:module";
        import http from "node:http";
        import zlib from "node:zlib";
        import { AsyncLocalStorage } from "node:async_hooks";

        const req = createRequire(import.meta.url);
        const cjsMod = req("dual-util");

        interface Item { id: number; label: string; }
        function List({ title, items }: { title: string; items: Item[] }) {
          return (
            <section class="box">
              <h1>{title}</h1>
              <ul>{items.map((it) => <li>{it.label}</li>)}</ul>
            </section>
          );
        }

        const html = render(<List title="Chamois" items={[{ id: 1, label: "A" }, { id: 2, label: "B" }]} />);
        const check = compileChecker("score");
        const checkOk = check({ score: 5 }) && !check({ score: -1 });

        // Proxy structural-sharing draft (Immer pattern)
        function produce(base, recipe) {
          const copy = Object.assign({}, base);
          const proxy = new Proxy(copy, {
            set(t, k, v) { t[k] = v; return true; },
          });
          recipe(proxy);
          return Object.freeze(copy);
        }
        const st0 = { count: 1, tag: "a" };
        const st1 = produce(st0, (d) => { d.count += 9; });

        // Local HTTP JSON-RPC endpoint with AsyncLocalStorage request ID and gzip body
        const als = new AsyncLocalStorage();
        const srv = http.createServer((req, res) => {
          const reqId = req.headers["x-req-id"] || "missing";
          als.run(reqId, () => {
            const chunks = [];
            req.on("data", (c) => chunks.push(c));
            req.on("end", AsyncLocalStorage.bind(async () => {
              await Promise.resolve();
              const payload = JSON.parse(Buffer.concat(chunks).toString("utf8"));
              const reply = JSON.stringify({
                jsonrpc: "2.0",
                id: payload.id,
                result: { reqId: als.getStore(), sum: payload.params.a + payload.params.b },
              });
              const gz = zlib.gzipSync(reply);
              res.writeHead(200, { "content-type": "application/json", "content-encoding": "gzip" });
              res.end(gz);
            }));
          });
        });

        await new Promise((resolve) => srv.listen(0, "127.0.0.1", resolve));
        const port = srv.address().port;
        const rpcRes = await new Promise((resolve, reject) => {
          const r = http.request({
            hostname: "127.0.0.1",
            port,
            path: "/rpc",
            method: "POST",
            headers: { "content-type": "application/json", "x-req-id": "trace-99" },
          }, (res) => {
            const parts = [];
            res.on("data", (c) => parts.push(c));
            res.on("end", () => {
              const raw = zlib.gunzipSync(Buffer.concat(parts)).toString("utf8");
              resolve(JSON.parse(raw));
            });
          });
          r.on("error", reject);
          r.end(JSON.stringify({ jsonrpc: "2.0", id: 7, method: "add", params: { a: 19, b: 23 } }));
        });
        await new Promise((resolve) => srv.close(resolve));

        globalThis.__compatResult = [
          html,
          esmMode,
          cjsMod.mode,
          cjsMod.double(21),
          checkOk,
          st0.count,
          st1.count,
          Object.isFrozen(st1),
          rpcRes.id,
          rpcRes.result.reqId,
          rpcRes.result.sum,
        ].join("|");
        """.write(to: entryURL, atomically: false, encoding: .utf8)

        let vm = JSVM()
        let loop = vm.ensureEventLoop()
        try vm.installWebGlobals()
        _ = try vm.installTimers()
        let loader = JSModuleLoader()
        loader.attachDynamicImport(to: vm)
        try vm.installNodeBuiltins(loader: loader)
        let res = try vm.evaluateModule(atPath: entryURL.path, loader: loader)
        let resPin = vm.pinRoot(res)
        defer { vm.unpinRoot(resPin) }
        var rejectedErr: Error? = nil
        try vm.withBoundary {
            let cur = vm.getRoot(resPin)
            let thenFn = (try? vm.getPropertyThrowing(cur, atomId: vm.internAtom("then"))) ?? .undefined
            if vm.isCallable(thenFn) {
                let thenPin = vm.pinRoot(thenFn)
                defer { vm.unpinRoot(thenPin) }
                let onR = try vm.registerNativeFunction({ vm, _, args in
                    rejectedErr = VMError.jsException(vm.toDisplayString(args[0]))
                    return .undefined
                }, name: "", length: 1)
                let rPin = vm.pinRoot(onR)
                defer { vm.unpinRoot(rPin) }
                _ = try vm.call(vm.getRoot(thenPin), thisVal: vm.getRoot(resPin), args: [.undefined, vm.getRoot(rPin)])
            }
        }
        try loop.drain(on: vm)
        loader.clearCache(on: vm)
        if let rejectedErr { throw rejectedErr }

        let expected = "<section class=\"box\"><h1>Chamois</h1><ul><li>A</li><li>B</li></ul></section>|esm|cjs|42|true|1|10|true|7|trace-99|42"
        #expect(vm.readString(vm.getGlobal("__compatResult")) == expected)
    }
}
