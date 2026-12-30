import Chamois
import ChamoisCore
import ChamoisNode
import Foundation
import Testing

@Suite("WHATWG Streams and Streaming Fetch")
struct WebStreamsTests {
    // Node.js gives the same results, but without tags for the text streams, which the web standard has.
    @Test("Object.prototype.toString gives the class of Web objects (interpreter, JIT, GC stress, fork, snapshot)")
    func tagsOfWebClasses() throws {
        let names = [
            "URL", "URLSearchParams", "Headers", "Response", "Request", "WebSocket", "ReadableStream", "ReadableStreamDefaultReader", "ReadableStreamDefaultController",
            "WritableStream", "WritableStreamDefaultWriter", "WritableStreamDefaultController", "TransformStream", "TransformStreamDefaultController",
            "ByteLengthQueuingStrategy", "CountQueuingStrategy", "TextEncoderStream", "TextDecoderStream", "TextEncoder", "TextDecoder",
        ]
        let workerNames = ["MessageEvent", "ErrorEvent", "MessagePort", "MessageChannel", "BroadcastChannel", "Worker"]
        func check(_ vm: JSVM, _ names: [String], _ mode: String) throws {
            let result = try vm.evaluate("""
                (() => {
                  const wrong = [];
                  for (const name of "\(names.joined(separator: " "))".split(" ")) {
                    const d = Object.getOwnPropertyDescriptor(globalThis[name].prototype, Symbol.toStringTag);
                    if (JSON.stringify(d) !== `{"value":"${name}","writable":false,"enumerable":false,"configurable":true}`) wrong.push(name);
                  }
                  const show = (v) => Object.prototype.toString.call(v);
                  return wrong.concat(show(new URL("http://a.b")), show(new (class Link extends URL {})("http://a.b")), show(crypto), show(crypto.subtle), show(new ReadableStream().getReader())).join();
                })()
                """)
            #expect(vm.readString(result) == "[object URL],[object URL],[object Crypto],[object SubtleCrypto],[object ReadableStreamDefaultReader]", "\(mode)")
        }
        for (mode, gcStress) in [("interpreter", false), ("JIT", false), ("GC stress", true)] {
            let vm = JSVM(nurseryBytes: 64 * 1024, oldSemiSpaceBytes: 8 * 1024 * 1024)
            vm.jitEnabled = mode == "JIT"
            vm.heap.gcStress = gcStress
            try vm.installWebGlobals()
            try check(vm, names, mode)
            try check(vm.checkpoint().fork(), names, "\(mode), fork")
            try check(JSVM(snapshotData: vm.serializeSnapshot()), names, "\(mode), snapshot")
            try JSWorkers.install(on: vm)
            try check(vm, names + workerNames, "\(mode), workers")
        }
    }

    @Test("ReadableStream, WritableStream, TransformStream, tee, pipeTo/pipeThrough, queuing strategies, and TextEncoderStream/TextDecoderStream (normal + gcStress + sandboxed)")
    func testWhatwgStreamsCore() throws {
        let js = """
        "use strict";
        async function run() {
            const log = [];

            // 1. ReadableStream with pull, CountQueuingStrategy, desiredSize, and for-await.
            let pulled = 0;
            const rs = new ReadableStream({
                pull(controller) {
                    pulled++;
                    if (pulled <= 4) controller.enqueue(pulled * 10);
                    else controller.close();
                }
            }, new CountQueuingStrategy({ highWaterMark: 2 }));
            const got = [];
            for await (const v of rs) got.push(v);
            log.push("pull:" + got.join(",") + ":" + rs.locked);

            // 2. ReadableStream.from (sync + async iterable) and tee().
            async function* gen() {
                yield "alpha";
                await Promise.resolve();
                yield "beta";
                yield "gamma";
            }
            const [b1, b2] = ReadableStream.from(gen()).tee();
            const readAll = async (s) => {
                const r = s.getReader();
                const out = [];
                while (true) {
                    const { value, done } = await r.read();
                    if (done) break;
                    out.push(value);
                }
                await r.closed;
                return out;
            };
            const [t1, t2] = await Promise.all([readAll(b1), readAll(b2)]);
            log.push("tee:" + t1.join(",") + "=" + t2.join(","));

            // 3. WritableStream backpressure (ByteLengthQueuingStrategy) + TransformStream + pipeThrough/pipeTo.
            const sinkLog = [];
            let flushed = false;
            const upper = new TransformStream({
                transform(chunk, controller) {
                    controller.enqueue(chunk.toUpperCase());
                },
                flush(controller) {
                    flushed = true;
                    controller.enqueue("!");
                }
            });
            const ws = new WritableStream({
                async write(chunk) {
                    await Promise.resolve();
                    sinkLog.push(chunk);
                },
                close() {
                    sinkLog.push("END");
                }
            }, new CountQueuingStrategy({ highWaterMark: 1 }));
            await ReadableStream.from(["a", "b", "c"]).pipeThrough(upper).pipeTo(ws);
            log.push("pipe:" + flushed + ":" + sinkLog.join(","));

            // 4. TextEncoderStream + TextDecoderStream across split multi-byte UTF-8 and surrogate pairs.
            const emoji = "Hi \\u{1F680} café";
            const encSrc = new ReadableStream({
                start(c) {
                    // Split right inside the surrogate pair for U+1F680 (\\uD83D / \\uDE80)
                    c.enqueue("Hi \\uD83D");
                    c.enqueue("\\uDE80 caf");
                    c.enqueue("é");
                    c.close();
                }
            });
            const byteChunks = await readAll(encSrc.pipeThrough(new TextEncoderStream()));
            const totalBytes = byteChunks.reduce((n, b) => n + b.byteLength, 0);
            const flat = new Uint8Array(totalBytes);
            let off = 0;
            for (const b of byteChunks) { flat.set(b, off); off += b.byteLength; }
            // Re-chunk 1 byte at a time into TextDecoderStream to stress multi-byte UTF-8 tail buffering.
            const oneByOne = new ReadableStream({
                start(c) {
                    for (let i = 0; i < flat.length; i++) c.enqueue(flat.subarray(i, i + 1));
                    c.close();
                }
            });
            const decoded = (await readAll(oneByOne.pipeThrough(new TextDecoderStream()))).join("");
            log.push("codec:" + (decoded === emoji) + ":" + totalBytes);

            // 5. Error propagation + cancel + locking checks.
            let cancelReason = "";
            const cancellable = new ReadableStream({
                start(c) { c.enqueue(1); },
                cancel(r) { cancelReason = String(r); }
            });
            const rdr = cancellable.getReader();
            let lockThrew = false;
            try { cancellable.getReader(); } catch (e) { lockThrew = e instanceof TypeError; }
            const first = await rdr.read();
            await rdr.cancel("stop-now");
            log.push("cancel:" + lockThrew + ":" + first.value + ":" + cancelReason);

            // 6. ByteLengthQueuingStrategy size check.
            const blqs = new ByteLengthQueuingStrategy({ highWaterMark: 16 });
            log.push("blqs:" + blqs.highWaterMark + ":" + blqs.size(new Uint8Array(5)));

            globalThis.__streamsRes = log.join("|");
        }
        run().catch((e) => { globalThis.__streamsErr = String(e && e.stack ? e.stack : e); });
        """

        let expected = "pull:10,20,30,40:false|tee:alpha,beta,gamma=alpha,beta,gamma|pipe:true:A,B,C,!,END|codec:true:13|cancel:true:1:stop-now|blqs:16:5"
        for (sandboxed, gcStress) in [(false, false), (true, false), (false, true)] {
            let vm = JSVM()
            vm.heap.gcStress = gcStress
            let loop = try vm.installWebGlobals(options: sandboxed ? .sandboxed : .default)
            _ = try vm.evaluate(js)
            try loop.drain(on: vm)
            #expect(vm.getGlobal("__streamsErr").isUndefined)
            #expect(vm.readString(vm.getGlobal("__streamsRes")) == expected)
        }
    }

    @Test("Response.body, Request.body, Response.clone teeing, Hono middleware body re-wrap, and live chunked streaming fetch (normal + gcStress)")
    func testStreamingFetchAndResponseBody() throws {
        let js = """
        import http from "node:http";

        const log = [];

        // 1. Response.body stream + Hono middleware pattern: `new Response(res.body, res)` + clone() teeing.
        const origRes = Response.json({ id: 42, ok: true }, { status: 201, headers: { "x-orig": "yes" } });
        const wrapped = new Response(origRes.body, {
            status: origRes.status,
            headers: Object.assign(Object.fromEntries(origRes.headers.entries()), { "x-powered-by": "chamois" }),
        });
        const cloned = wrapped.clone();
        const j1 = await wrapped.json();
        const j2 = await cloned.json();
        const nullRes = new Response(null, { status: 204 });
        const redirRes = Response.redirect("https://expo.dev/home", 307);
        log.push("resp:" + wrapped.status + ":" + wrapped.headers.get("x-powered-by") + ":" + j1.id + ":" + j2.ok + ":" + (nullRes.body === null) + ":" + redirRes.status + ":" + redirRes.headers.get("location"));

        // 2. Request with ReadableStream body + Request.prototype.json() / clone().
        const reqStream = new ReadableStream({
            start(c) {
                const enc = new TextEncoder();
                c.enqueue(enc.encode('{"msg":'));
                c.enqueue(enc.encode('"hello"}'));
                c.close();
            }
        });
        const reqObj = new Request("http://localhost/echo", {
            method: "POST",
            headers: { "content-type": "application/json" },
            body: reqStream,
        });
        const reqClone = reqObj.clone();
        const rj1 = await reqObj.json();
        const rj2 = await reqClone.text();
        log.push("req:" + reqObj.bodyUsed + ":" + rj1.msg + ":" + rj2.length);

        // 3. Live chunked HTTP server + streaming fetch() (incremental chunks + streaming POST body + cancel).
        const srv = http.createServer((req, res) => {
            if (req.url === "/stream") {
                res.writeHead(200, { "content-type": "text/plain; charset=utf-8" });
                res.write("part1:");
                setTimeout(() => {
                    res.write("part2:");
                    setTimeout(() => {
                        res.end("part3");
                    }, 15);
                }, 15);
                return;
            }
            if (req.url === "/echo") {
                const chunks = [];
                req.on("data", (c) => chunks.push(c));
                req.on("end", () => {
                    const txt = Buffer.concat(chunks).toString("utf8");
                    res.writeHead(200, { "content-type": "application/json" });
                    res.end(JSON.stringify({ echoed: txt.toUpperCase() }));
                });
                return;
            }
            res.writeHead(404);
            res.end("not found");
        });

        await new Promise((resolve) => srv.listen(0, "127.0.0.1", resolve));
        const port = srv.address().port;

        // 3a. Live chunked response streamed through TextDecoderStream.
        const fetchRes = await fetch("http://127.0.0.1:" + port + "/stream");
        let received = "";
        let chunkCount = 0;
        for await (const text of fetchRes.body.pipeThrough(new TextDecoderStream())) {
            received += text;
            chunkCount++;
        }
        log.push("fetchStream:" + fetchRes.status + ":" + received + ":" + (chunkCount >= 1) + ":" + fetchRes.bodyUsed);

        // 3b. fetch POST with ReadableStream request body.
        const postBody = new ReadableStream({
            start(c) {
                c.enqueue(new TextEncoder().encode("stream-"));
                c.enqueue(new TextEncoder().encode("upload"));
                c.close();
            }
        });
        const echoRes = await fetch("http://127.0.0.1:" + port + "/echo", {
            method: "POST",
            body: postBody,
        });
        const echoJson = await echoRes.json();
        log.push("fetchPost:" + echoRes.status + ":" + echoJson.echoed);

        await new Promise((resolve) => srv.close(resolve));
        globalThis.__fetchStreamRes = log.join("|");
        """

        let expected = "resp:201:chamois:42:true:true:307:https://expo.dev/home|req:true:hello:15|fetchStream:200:part1:part2:part3:true:true|fetchPost:200:STREAM-UPLOAD"
        for gcStress in [false, true] {
            let vm = JSVM()
            vm.heap.gcStress = gcStress
            let loop = try vm.installWebGlobals()
            let loader = JSModuleLoader()
            loader.attachDynamicImport(to: vm)
            try vm.installNodeBuiltins(loader: loader)
            let res = try vm.evaluateModule(js, virtualPath: "/streams-test/fetch.mjs", loader: loader)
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
            #expect(vm.readString(vm.getGlobal("__fetchStreamRes")) == expected)
        }
    }
}
