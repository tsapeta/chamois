import Chamois
import ChamoisCore
import ChamoisNode
import Foundation
import Testing

@Suite("Web Workers, MessageChannel, node:worker_threads, and VMCheckpoint Fork Acceleration")
struct WorkerTests {

    private func evalWorkerModule(
        source: String,
        workerOptions: JSWorkerOptions = .default,
        nodeOptions: NodeBuiltinsOptions = .default,
        installNode: Bool = true,
        gcStress: Bool = false
    ) throws -> String? {
        let vm = JSVM()
        vm.heap.gcStress = gcStress
        let loop = try vm.installWebGlobals()
        try vm.installWebWorkers(options: workerOptions)
        let loader = JSModuleLoader()
        loader.attachDynamicImport(to: vm)
        if installNode {
            try vm.installNodeBuiltins(loader: loader, options: nodeOptions)
        }

        let res = try vm.evaluateModule(source, virtualPath: "/worker-test/entry.mjs", loader: loader)
        let resPin = vm.pinRoot(res)
        defer { vm.unpinRoot(resPin) }

        var resultStr: String? = nil
        var rejectedErr: Error? = nil
        try vm.withBoundary {
            let cur = vm.getRoot(resPin)
            let thenFn = (try? vm.getPropertyThrowing(cur, atomId: vm.internAtom("then"))) ?? .undefined
            if vm.isCallable(thenFn) {
                let thenPin = vm.pinRoot(thenFn)
                defer { vm.unpinRoot(thenPin) }
                let onF = try vm.registerNativeFunction({ vm, _, args in
                    let s = try vm.getPropertyThrowing(args[0], atomId: vm.internAtom("summary"))
                    resultStr = vm.readString(s)
                    return .undefined
                }, name: "", length: 1)
                let fPin = vm.pinRoot(onF)
                defer { vm.unpinRoot(fPin) }
                let onR = try vm.registerNativeFunction({ vm, _, args in
                    rejectedErr = VMError.jsException(vm.toDisplayString(args[0]))
                    return .undefined
                }, name: "", length: 1)
                let rPin = vm.pinRoot(onR)
                defer { vm.unpinRoot(rPin) }
                _ = try vm.call(vm.getRoot(thenPin), thisVal: vm.getRoot(resPin), args: [vm.getRoot(fPin), vm.getRoot(rPin)])
            } else {
                let s = try vm.getPropertyThrowing(cur, atomId: vm.internAtom("summary"))
                resultStr = vm.readString(s)
            }
        }
        try loop.drain(on: vm)
        #expect(loop.inFlightHostOpCount == 0)
        loader.clearCache(on: vm)
        if let rejectedErr { throw rejectedErr }
        return resultStr
    }

    @Test("Structured wire clone, ArrayBuffer transfer, DataCloneError, and same-VM MessageChannel (normal + gcStress)")
    func testStructuredWireAndMessageChannel() throws {
        let src = """
        import { MessageChannel, receiveMessageOnPort, markAsUntransferable } from "node:worker_threads";

        // 1. Queued messages delivered via receiveMessageOnPort and async onmessage
        const ch = new MessageChannel();
        const circ = { tag: "root" };
        circ.self = circ;
        const ab = new ArrayBuffer(8);
        const u8 = new Uint8Array(ab);
        for (let i = 0; i < 8; i++) u8[i] = i + 10;
        const viewA = new Uint8Array(ab, 2, 4);
        const dv = new DataView(ab, 0, 4);

        const payload = {
            negZero: -0,
            nanVal: NaN,
            big: 98765432109876543210n,
            date: new Date(1700000000000),
            re: /chamois\\d+/gi,
            map: new Map([["k", 7]]),
            set: new Set(["x", "y"]),
            err: new TypeError("bad-arg", { cause: "inner" }),
            circ,
            ab,
            viewA,
            dv,
            dbls: [1.5, 2.5, 3.5],
        };

        ch.port1.postMessage(payload, [ab]);
        const detachedAfterTransfer = (ab.byteLength === 0);

        const syncRec = receiveMessageOnPort(ch.port2);
        const m = syncRec.message;
        const graphOk = Object.is(m.negZero, -0)
            && Number.isNaN(m.nanVal)
            && m.big === 98765432109876543210n
            && m.date instanceof Date && m.date.getTime() === 1700000000000
            && m.re instanceof RegExp && m.re.source === "chamois\\\\d+" && m.re.flags === "gi"
            && m.map instanceof Map && m.map.get("k") === 7
            && m.set instanceof Set && m.set.has("x") && m.set.size === 2
            && m.err instanceof Error && m.err.name === "TypeError" && m.err.message === "bad-arg" && m.err.cause === "inner"
            && m.circ.self === m.circ && m.circ.tag === "root"
            && m.ab.byteLength === 8
            && m.viewA.buffer === m.ab && m.viewA[0] === 12 && m.viewA[3] === 15
            && m.dv.buffer === m.ab && m.dv.getUint8(0) === 10
            && m.dbls.join(",") === "1.5,2.5,3.5";

        // 2. Async delivery once onmessage attaches
        ch.port1.postMessage("async-queued");
        const asyncMsg = await new Promise((resolve) => {
            ch.port2.onmessage = (ev) => {
                ch.port2.close();
                ch.port1.close();
                resolve(ev.data);
            };
        });

        // 3. DataCloneError checks
        const chErr = new MessageChannel();
        let fnThrew = false;
        try { chErr.port1.postMessage(() => {}); } catch (e) { fnThrew = String(e).includes("DataCloneError"); }
        let symThrew = false;
        try { chErr.port1.postMessage(Symbol("s")); } catch (e) { symThrew = String(e).includes("DataCloneError"); }
        let sabTransferThrew = false;
        const sab = new SharedArrayBuffer(4);
        try { chErr.port1.postMessage(sab, [sab]); } catch (e) { sabTransferThrew = String(e).includes("DataCloneError"); }
        let untransThrew = false;
        const pinned = markAsUntransferable(new ArrayBuffer(4));
        try { chErr.port1.postMessage(pinned, [pinned]); } catch (e) { untransThrew = String(e).includes("DataCloneError"); }
        chErr.port1.close();
        chErr.port2.close();

        export const summary = [
            "det:" + detachedAfterTransfer,
            "graph:" + graphOk,
            "async:" + asyncMsg,
            "errs:" + fnThrew + ":" + symThrew + ":" + sabTransferThrew + ":" + untransThrew,
        ].join("|");
        """

        let expected = "det:true|graph:true|async:async-queued|errs:true:true:true:true"
        let normal = try evalWorkerModule(source: src, gcStress: false)
        #expect(normal == expected)
        let stress = try evalWorkerModule(source: src, gcStress: true)
        #expect(stress == expected)
    }

    @Test("Web Worker: data URL, file + importScripts, module TS worker, onerror, and terminate() on infinite loop (normal + gcStress)")
    func testWebWorkerLifecycleAndTerminate() throws {
        let tmpRoot = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("chamois-web-worker-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tmpRoot, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmpRoot) }

        try "globalThis.IMPORTED_MULT = 7;\n".write(
            to: tmpRoot.appendingPathComponent("helper.js"),
            atomically: false,
            encoding: .utf8
        )
        try """
        importScripts("./helper.js");
        self.onmessage = (ev) => {
            self.postMessage(self.name + ":" + (ev.data * globalThis.IMPORTED_MULT));
            self.close();
        };
        """.write(
            to: tmpRoot.appendingPathComponent("classic_worker.js"),
            atomically: false,
            encoding: .utf8
        )
        try """
        const mult = (a: number, b: number): number => a * b;
        self.onmessage = (ev) => {
            self.postMessage("ts:" + mult(ev.data.a, ev.data.b));
            self.close();
        };
        """.write(
            to: tmpRoot.appendingPathComponent("mod_worker.ts"),
            atomically: false,
            encoding: .utf8
        )

        let dirEsc = tmpRoot.path.replacingOccurrences(of: "\\", with: "\\\\")

        let src = """
        // 1. data: URL classic Web Worker with self.postMessage + self.close()
        const dataSrc = "self.onmessage = (e) => { self.postMessage('hi:' + e.data + ':' + self.name); self.close(); };";
        const dataUrl = "data:application/javascript," + encodeURIComponent(dataSrc);
        const w1Res = await new Promise((resolve, reject) => {
            const w = new Worker(dataUrl, { name: "alpha" });
            w.onmessage = (ev) => resolve(ev.data + ":" + w._forkedFromCheckpoint);
            w.onerror = (ev) => reject(new Error(ev.message));
            w.postMessage("world");
        });

        // 2. Classic file worker using importScripts()
        const w2Res = await new Promise((resolve, reject) => {
            const w = new Worker("\(dirEsc)/classic_worker.js", { name: "beta" });
            w.onmessage = (ev) => resolve(ev.data);
            w.onerror = (ev) => reject(new Error(ev.message));
            w.postMessage(6);
        });

        // 3. ES module TypeScript worker
        const w3Res = await new Promise((resolve, reject) => {
            const w = new Worker("\(dirEsc)/mod_worker.ts", { type: "module" });
            w.addEventListener("message", (ev) => resolve(ev.data), { once: true });
            w.onerror = (ev) => reject(new Error(ev.message));
            w.postMessage({ a: 8, b: 9 });
        });

        // 4. Uncaught error surfaces through worker.onerror ErrorEvent
        const wErrMsg = await new Promise((resolve) => {
            const w = new Worker("throw new RangeError('worker-boom');", { eval: true });
            w.onerror = (ev) => resolve(ev.error.name + ":" + ev.message);
        });

        // 5. worker.terminate() kills an uncatchable infinite loop promptly
        const termOk = await new Promise((resolve) => {
            const w = new Worker("self.postMessage('looping'); try { while (true) {} } catch (_) { while (true) {} }", { eval: true });
            w.onmessage = (ev) => {
                if (ev.data === "looping") {
                    w.terminate();
                    resolve(true);
                }
            };
        });

        export const summary = [w1Res, w2Res, w3Res, wErrMsg, String(termOk)].join("|");
        """

        let expected = "hi:world:alpha:true|beta:42|ts:72|RangeError:worker-boom|true"
        let opts = JSWorkerOptions(baseDirectory: tmpRoot.path)
        let normal = try evalWorkerModule(source: src, workerOptions: opts, installNode: false, gcStress: false)
        #expect(normal == expected)
        let stress = try evalWorkerModule(source: src, workerOptions: opts, installNode: false, gcStress: true)
        #expect(stress == expected)
    }

    @Test("node:worker_threads: parallel SharedArrayBuffer Atomics, MessagePort transfer, BroadcastChannel, envData, and terminate() (normal + gcStress)")
    func testNodeWorkerThreadsParallelAtomicsAndPortTransfer() throws {
        let src = """
        import {
            Worker,
            isMainThread,
            threadId,
            workerData,
            parentPort,
            MessageChannel,
            BroadcastChannel,
            getEnvironmentData,
            setEnvironmentData,
            SHARE_ENV,
        } from "node:worker_threads";

        const mainMeta = isMainThread === true && threadId === 0 && workerData === null && parentPort === null && typeof SHARE_ENV === "symbol";
        setEnvironmentData("cluster-tag", { env: "prod", ver: 3 });

        // 1. 4 parallel workers incrementing a shared Int32Array via Atomics.add (4 * 4000 = 16000)
        //    and verifying CJS require('node:worker_threads'), workerData, argv, env, and getEnvironmentData
        const sab = new SharedArrayBuffer(16);
        const shared = new Int32Array(sab);
        const cjsWorkerCode = `
            const { isMainThread, threadId, workerData, parentPort, getEnvironmentData } = require("node:worker_threads");
            const arr = new Int32Array(workerData.sab);
            for (let i = 0; i < workerData.iters; i++) {
                Atomics.add(arr, 0, 1);
            }
            const tag = getEnvironmentData("cluster-tag");
            const doneCount = Atomics.add(arr, 1, 1) + 1;
            if (doneCount === workerData.totalWorkers) {
                Atomics.notify(arr, 1, 1);
            }
            parentPort.postMessage({
                isMain: isMainThread,
                tid: threadId,
                tag: tag.env + ":" + tag.ver,
                arg2: process.argv[2],
                envVal: process.env.WORKER_ROLE,
            });
        `;

        const workerCount = 4;
        const iters = 4000;
        const workerResults = await Promise.all(
            Array.from({ length: workerCount }, (_, idx) => new Promise((resolve, reject) => {
                const w = new Worker(cjsWorkerCode, {
                    eval: true,
                    workerData: { sab, iters, totalWorkers: workerCount },
                    argv: ["slot-" + idx],
                    env: { WORKER_ROLE: "adder" },
                });
                let sawOnline = false;
                let msg = null;
                w.on("online", () => { sawOnline = true; });
                w.on("message", (m) => { msg = m; });
                w.on("error", reject);
                w.on("exit", (code) => resolve({ code, sawOnline, msg, forked: w._forkedFromCheckpoint }));
            }))
        );
        const atomicsOk = Atomics.load(shared, 0) === workerCount * iters
            && Atomics.load(shared, 1) === workerCount
            && workerResults.every((r, i) => r.code === 0 && r.sawOnline && r.forked && r.msg.isMain === false && r.msg.tid > 0 && r.msg.tag === "prod:3" && r.msg.arg2 === ("slot-" + i) && r.msg.envVal === "adder");

        // 2. Direct worker-to-worker MessagePort transfer + ESM eval worker + node:crypto inside worker
        const directCh = new MessageChannel();
        const senderCode = `
            import { workerData } from "node:worker_threads";
            import { createHash } from "node:crypto";
            const digest = createHash("sha256").update("peer-msg").digest("hex").slice(0, 8);
            workerData.port.postMessage("from-A:" + digest);
            workerData.port.close();
        `;
        const receiverCode = `
            import { workerData, parentPort } from "node:worker_threads";
            workerData.port.on("message", (msg) => {
                parentPort.postMessage("B-got:" + msg);
                workerData.port.close();
                parentPort.close();
            });
        `;
        const peerResult = await new Promise((resolve, reject) => {
            const wB = new Worker(receiverCode, { eval: true, workerData: { port: directCh.port2 }, transferList: [directCh.port2] });
            const wA = new Worker(senderCode, { eval: true, workerData: { port: directCh.port1 }, transferList: [directCh.port1] });
            wA.on("error", reject);
            wB.on("error", reject);
            wB.on("message", resolve);
        });

        // 3. BroadcastChannel across main thread and a worker
        const bcMain = new BroadcastChannel("chamois-bc");
        const bcGot = await new Promise((resolve, reject) => {
            bcMain.onmessage = (ev) => {
                bcMain.close();
                resolve(ev.data);
            };
            const w = new Worker(`
                import { BroadcastChannel } from "node:worker_threads";
                const bc = new BroadcastChannel("chamois-bc");
                bc.postMessage("broadcast-ok");
                bc.close();
            `, { eval: true });
            w.on("error", reject);
        });

        // 4. worker.terminate() resolves with exit code 1 on a busy loop
        const termCode = await new Promise((resolve, reject) => {
            const w = new Worker(`
                const { parentPort } = require("node:worker_threads");
                parentPort.postMessage("ready");
                while (true) {}
            `, { eval: true });
            w.on("error", reject);
            w.on("message", async (m) => {
                if (m === "ready") {
                    const code = await w.terminate();
                    resolve(code);
                }
            });
        });

        // 5. Custom resourceLimits boots isolated worker cleanly
        const limRes = await new Promise((resolve, reject) => {
            const w = new Worker(`
                const { parentPort, workerData } = require("node:worker_threads");
                parentPort.postMessage("lim:" + workerData);
            `, { eval: true, workerData: 99, resourceLimits: { maxOldGenerationSizeMb: 4 } });
            w.on("error", reject);
            w.on("message", resolve);
        });

        export const summary = [
            "main:" + mainMeta,
            "atomics:" + atomicsOk,
            "peer:" + peerResult,
            "bc:" + bcGot,
            "term:" + termCode,
            "lim:" + limRes,
        ].join("|");
        """

        let expected = "main:true|atomics:true|peer:B-got:from-A:9add3951|bc:broadcast-ok|term:1|lim:lim:99"
        let normal = try evalWorkerModule(source: src, gcStress: false)
        #expect(normal == expected)
        let stress = try evalWorkerModule(source: src, gcStress: true)
        #expect(stress == expected)
    }

    @Test("Pre-warmed JSWorkerTemplate (VMCheckpoint.fork) shares warmed state with full CoW isolation across parallel workers")
    func testPreWarmedWorkerTemplateForkIsolation() throws {
        // Warm a reusable checkpoint containing a pre-built lookup table & helper function.
        let template = try JSWorkerTemplate.warm { vm, _ in
            _ = try vm.evaluate("""
            globalThis.PREWARMED_TABLE = {};
            for (let i = 0; i < 2000; i++) {
                globalThis.PREWARMED_TABLE["k" + i] = i * 3 + 1;
            }
            globalThis.MUTABLE_COUNTER = 100;
            globalThis.lookupWarmed = function(idx) {
                globalThis.MUTABLE_COUNTER += idx;
                return globalThis.PREWARMED_TABLE["k" + idx] + ":" + globalThis.MUTABLE_COUNTER;
            };
            """)
        }

        let src = """
        const workerCode = `
            self.onmessage = (ev) => {
                // Mutate warmed globals to verify CoW isolation between parallel forked workers
                const res = globalThis.lookupWarmed(ev.data);
                globalThis.PREWARMED_TABLE["k" + ev.data] = -999;
                self.postMessage(res);
                self.close();
            };
        `;

        const results = await Promise.all([10, 20, 30, 40].map((n) => new Promise((resolve, reject) => {
            const w = new Worker(workerCode, { eval: true });
            w.onmessage = (ev) => resolve(ev.data + ":" + w._forkedFromCheckpoint);
            w.onerror = (ev) => reject(new Error(ev.message));
            w.postMessage(n);
        })));

        // Re-check a 5th worker to prove earlier workers' mutations to PREWARMED_TABLE never leaked back into the checkpoint!
        const checkClean = await new Promise((resolve, reject) => {
            const w = new Worker(workerCode, { eval: true });
            w.onmessage = (ev) => resolve(ev.data);
            w.onerror = (ev) => reject(new Error(ev.message));
            w.postMessage(10);
        });

        export const summary = results.join(",") + "|" + checkClean;
        """

        let expected = "31:110:true,61:120:true,91:130:true,121:140:true|31:110"
        let opts = JSWorkerOptions(templateCheckpoint: template.checkpoint)
        let normal = try evalWorkerModule(source: src, workerOptions: opts, installNode: false, gcStress: false)
        #expect(normal == expected)
        let stress = try evalWorkerModule(source: src, workerOptions: opts, installNode: false, gcStress: true)
        #expect(stress == expected)
    }
}
