import CChamoisABI
import Chamois
import ChamoisNode
import Foundation
import Testing

@Suite("ChamoisNode Opt-In Built-in Modules")
struct ChamoisNodeTests {

    private func evalModuleSummary(
        source: String,
        options: NodeBuiltinsOptions = .default,
        gcStress: Bool = false
    ) throws -> String? {
        let vm = JSVM()
        vm.heap.gcStress = gcStress
        let loop = vm.ensureEventLoop()
        let loader = JSModuleLoader()
        loader.attachDynamicImport(to: vm)
        try vm.installNodeBuiltins(loader: loader, options: options)
        let res = try vm.evaluateModule(source, virtualPath: "/node-test/entry.mjs", loader: loader)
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

    @Test("node:path, node:buffer, node:crypto, node:events, node:url, node:util, node:os, node:process (normal + gcStress)")
    func testCoreNodeModules() throws {
        let modSrc = """
        import path, { join, dirname, basename, extname, parse, format, relative, posix, win32 } from "node:path";
        import barePath from "path";
        import { Buffer as ModBuffer } from "node:buffer";
        import crypto, { createHash, createHmac, timingSafeEqual, randomBytes, randomUUID, randomInt, getHashes } from "node:crypto";
        import EventEmitter, { EventEmitter as EE2 } from "node:events";
        import url, { URL, URLSearchParams, fileURLToPath, pathToFileURL } from "node:url";
        import util, { format as ufmt, promisify, callbackify, inherits, isDeepStrictEqual, types, TextEncoder, TextDecoder } from "node:util";
        import os from "node:os";
        import proc from "node:process";

        // 1. node:path (posix + win32 + bare specifier shares instance)
        const pathSame = path === barePath;
        const pJoin = posix.join("/a/b", "../c", "file.ts");
        const pParsed = posix.parse("/usr/local/bin/chamois.bin");
        const pFmt = posix.format({ dir: "/tmp", name: "hello", ext: ".txt" });
        const pRel = posix.relative("/a/b/c", "/a/d/e");
        const wJoin = win32.join("C:\\\\foo", "bar\\\\..", "baz.js");
        const wAbs = win32.isAbsolute("C:\\\\Windows") && !win32.isAbsolute("foo\\\\bar");

        // 2. node:buffer + global Buffer
        const bufSame = Buffer === ModBuffer;
        const b1 = Buffer.from("hello world", "utf8");
        const bHex = Buffer.from(b1.toString("hex"), "hex");
        const b64 = Buffer.from("chamois!", "utf8").toString("base64");
        const b64rt = Buffer.from(b64, "base64").toString("utf8");
        const b64u = Buffer.from([0xfb, 0xff, 0xfe]).toString("base64url");
        const bCat = Buffer.concat([Buffer.from("foo-"), Buffer.from("bar")]);
        const bBin = Buffer.alloc(16);
        bBin.writeUInt16BE(0x1234, 0);
        bBin.writeInt32LE(-42, 2);
        bBin.writeDoubleBE(3.5, 6);
        const ab = new ArrayBuffer(4);
        const bView = Buffer.from(ab, 1, 2);
        bView[0] = 0xAA; bView[1] = 0xBB;
        const viewZeroCopy = new Uint8Array(ab)[1] === 0xAA && new Uint8Array(ab)[2] === 0xBB;
        const bIdx = b1.indexOf("world") === 6 && b1.lastIndexOf("l") === 9 && b1.includes("llo");
        const bSwap = Buffer.from([1, 2, 3, 4]).swap16().toString("hex");
        const bBig = Buffer.alloc(8);
        bBig.writeBigUInt64BE(12345678901234567n, 0);
        const bigRt = bBig.readBigUInt64BE(0) === 12345678901234567n;

        // 3. node:crypto (NIST SHA-256 + RFC 4231 HMAC-SHA256 + timingSafeEqual + UUID)
        const sha256 = createHash("sha256").update("ab").update("c").digest("hex");
        const shaCopyBase = createHash("sha256").update("hello ");
        const shaCopy1 = shaCopyBase.copy().update("world").digest("hex");
        const shaCopy2 = shaCopyBase.update("chamois").digest("hex");
        const hmac = createHmac("sha256", "key").update("The quick brown fox jumps over the lazy dog").digest("hex");
        const tse1 = timingSafeEqual(Buffer.from("abcd"), Buffer.from("abcd"));
        const tse2 = timingSafeEqual(Buffer.from("abcd"), Buffer.from("abce"));
        const uuid = randomUUID();
        const uuidOk = /^[0-9a-f]{8}-[0-9a-f]{4}-4[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$/.test(uuid);
        const rInt = randomInt(10, 20);
        const rBytesLen = randomBytes(16).length;

        // 4. node:events
        class CustomEE extends EventEmitter {}
        const ee = new CustomEE();
        const evLog = [];
        const fnA = (v) => evLog.push("A:" + v);
        ee.on("msg", fnA);
        ee.prependListener("msg", (v) => evLog.push("P:" + v));
        ee.once("msg", (v) => evLog.push("O:" + v));
        ee.emit("msg", 1);
        ee.off("msg", fnA);
        ee.emit("msg", 2);
        const onceP = EventEmitter.once(ee, "done");
        ee.emit("done", "ok", 7);
        const onceRes = await onceP;

        // 5. node:url
        const fu = pathToFileURL("/tmp/hello world.txt");
        const fp = fileURLToPath(fu);
        const parsedUrl = new URL("https://chamois.dev/docs?a=1&b=2");
        const usp = new URLSearchParams(parsedUrl.search);

        // 6. node:util
        const fmtStr = ufmt("hi %s #%d %j %%", "chamois", 42, { ok: true });
        const cbFn = (x, cb) => cb(null, x * 3);
        const promVal = await promisify(cbFn)(14);
        const deepOk = isDeepStrictEqual({ a: [1, 2], b: new Set([3]) }, { a: [1, 2], b: new Set([3]) })
            && !isDeepStrictEqual({ a: 1 }, { a: "1" });
        const typesOk = types.isUint8Array(b1) && types.isArrayBuffer(ab) && types.isDate(new Date()) && types.isRegExp(/x/) && types.isMap(new Map()) && types.isSet(new Set());
        const teTd = new TextDecoder().decode(new TextEncoder().encode("alpine"));

        // 7. node:os & node:process
        const osOk = typeof os.platform() === "string" && os.cpus().length >= 1 && (os.endianness() === "LE" || os.endianness() === "BE") && os.tmpdir().length > 0 && os.hostname().length > 0;
        let tickRan = false;
        proc.nextTick((v) => { tickRan = (v === 99); }, 99);
        await Promise.resolve();
        const hrOk = typeof proc.hrtime.bigint() === "bigint" && proc.hrtime.bigint() > 0n;
        const procSame = proc === process && proc.env.CUSTOM_CHAMOIS_TEST === "yes" && proc.pid > 0;

        export const summary = [
            "path:" + pathSame + ":" + pJoin + ":" + pParsed.base + ":" + pParsed.ext + ":" + pFmt + ":" + pRel + ":" + wJoin + ":" + wAbs,
            "buf:" + bufSame + ":" + Buffer.isBuffer(b1) + ":" + (b1 instanceof Uint8Array) + ":" + b1.equals(bHex) + ":" + b64rt + ":" + b64u + ":" + bCat.toString() + ":" + bBin.readUInt16BE(0) + ":" + bBin.readInt32LE(2) + ":" + bBin.readDoubleBE(6) + ":" + viewZeroCopy + ":" + bIdx + ":" + bSwap + ":" + bigRt,
            "crypto:" + (sha256 === "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad") + ":" + (shaCopy1 !== shaCopy2) + ":" + (hmac === "f7bc83f430538424b13298e6aa6fb143ef4d59a14946175997479dbc2d1a3cd8") + ":" + tse1 + ":" + tse2 + ":" + uuidOk + ":" + (rInt >= 10 && rInt < 20) + ":" + rBytesLen + ":" + getHashes().includes("sha256"),
            "events:" + (EventEmitter === EE2) + ":" + evLog.join(",") + ":" + onceRes.join(","),
            "url:" + (fp === "/tmp/hello world.txt") + ":" + usp.get("a") + ":" + usp.get("b"),
            "util:" + fmtStr + ":" + promVal + ":" + deepOk + ":" + typesOk + ":" + teTd,
            "osproc:" + osOk + ":" + tickRan + ":" + hrOk + ":" + procSame,
        ].join("|");
        """

        let expected = [
            "path:true:/a/c/file.ts:chamois.bin:.bin:/tmp/hello.txt:../../d/e:C:\\foo\\baz.js:true",
            "buf:true:true:true:true:chamois!:--_-.foo-bar".replacingOccurrences(of: "--_-.foo-bar", with: "-__-:foo-bar") + ":4660:-42:3.5:true:true:02010403:true",
            "crypto:true:true:true:true:false:true:true:16:true",
            "events:true:P:1,A:1,O:1,P:2:ok,7",
            "url:true:1:2",
            "util:hi chamois #42 {\"ok\":true} %:42:true:true:alpine",
            "osproc:true:true:true:true",
        ].joined(separator: "|")

        let opts = NodeBuiltinsOptions(
            argv: ["chamois", "test.mjs"],
            env: ["CUSTOM_CHAMOIS_TEST": "yes"]
        )
        let s1 = try evalModuleSummary(source: modSrc, options: opts, gcStress: false)
        #expect(s1 == expected)

        let s2 = try evalModuleSummary(source: modSrc, options: opts, gcStress: true)
        #expect(s2 == expected)
    }

    @Test("node:fs and node:fs/promises end-to-end + error codes + CommonJS require interop")
    func testNodeFSAndCJSInterop() throws {
        let tmpRoot = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("chamois-node-fs-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tmpRoot, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmpRoot) }

        let dirEsc = tmpRoot.path.replacingOccurrences(of: "\\", with: "\\\\")

        let esmSrc = """
        import fs from "node:fs";
        import fsp from "node:fs/promises";
        import path from "node:path";

        const base = "\(dirEsc)";
        const sub = path.join(base, "nested", "dir");
        fs.mkdirSync(sub, { recursive: true });

        const f1 = path.join(sub, "hello.txt");
        fs.writeFileSync(f1, "hello ");
        fs.appendFileSync(f1, Buffer.from("chamois", "utf8"));
        const txt = fs.readFileSync(f1, "utf8");
        const raw = fs.readFileSync(f1);

        const st = fs.statSync(f1);
        const dirSt = fs.statSync(sub);
        const entries = fs.readdirSync(sub);
        const dirents = fs.readdirSync(sub, { withFileTypes: true });

        const f2 = path.join(sub, "copied.txt");
        fs.copyFileSync(f1, f2);
        const f3 = path.join(sub, "renamed.txt");
        fs.renameSync(f2, f3);

        // fs/promises
        const f4 = path.join(sub, "async.txt");
        await fsp.writeFile(f4, "async-ok");
        const asyncRead = await fsp.readFile(f4, "utf8");
        const asyncStat = await fsp.stat(f4);

        // Error codes
        let enoentCode = "";
        try { fs.readFileSync(path.join(base, "missing.txt")); } catch (e) { enoentCode = e.code; }
        let eisdirCode = "";
        try { fs.readFileSync(sub); } catch (e) { eisdirCode = e.code; }
        let asyncErrCode = "";
        try { await fsp.readFile(path.join(base, "nope.txt")); } catch (e) { asyncErrCode = e.code; }

        // Cleanup
        fs.unlinkSync(f3);
        const existsAfterUnlink = fs.existsSync(f3);
        fs.rmSync(path.join(base, "nested"), { recursive: true, force: true });
        const existsAfterRm = fs.existsSync(sub);

        export const summary = [
            txt,
            Buffer.isBuffer(raw) + ":" + raw.length,
            st.isFile() + ":" + (!st.isDirectory()) + ":" + st.size + ":" + dirSt.isDirectory(),
            entries.join(",") + ":" + dirents[0].name + ":" + dirents[0].isFile(),
            asyncRead + ":" + asyncStat.isFile(),
            enoentCode + ":" + eisdirCode + ":" + asyncErrCode,
            existsAfterUnlink + ":" + existsAfterRm,
        ].join("|");
        """

        let expected = "hello chamois|true:13|true:true:13:true|hello.txt:hello.txt:true|async-ok:true|ENOENT:EISDIR:ENOENT|false:false"
        #expect(try evalModuleSummary(source: esmSrc, gcStress: false) == expected)
        #expect(try evalModuleSummary(source: esmSrc, gcStress: true) == expected)

        // Verify CommonJS require("node:path") & require("path") & require("crypto")
        let vm = JSVM()
        let loader = JSModuleLoader()
        loader.attachDynamicImport(to: vm)
        try vm.installNodeBuiltins(loader: loader)
        let cjsSrc = """
        const p1 = require("node:path");
        const p2 = require("path");
        const crypto = require("crypto");
        module.exports = {
            same: p1 === p2,
            joined: p1.posix.join("/x", "y"),
            hash: crypto.createHash("sha256").update("abc").digest("hex"),
        };
        """
        let ns = try vm.evaluateModule(cjsSrc, virtualPath: "/node-test/mod.cjs", loader: loader, format: .commonJS)
        try vm.withBoundary {
            let nsPin = vm.pinRoot(ns)
            defer { vm.unpinRoot(nsPin) }
            let same = try vm.getPropertyThrowing(vm.getRoot(nsPin), atomId: vm.internAtom("same"))
            let joined = try vm.getPropertyThrowing(vm.getRoot(nsPin), atomId: vm.internAtom("joined"))
            let hash = try vm.getPropertyThrowing(vm.getRoot(nsPin), atomId: vm.internAtom("hash"))
            #expect(same.asBool == true)
            #expect(vm.readString(joined) == "/x/y")
            #expect(vm.readString(hash) == "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad")
        }
        loader.clearCache(on: vm)
    }

    @Test("Sandboxed NodeBuiltins preset blocks node:fs, node:child_process, and node:os while allowing pure modules")
    func testSandboxedNodeBuiltins() throws {
        let pureSrc = """
        import path from "node:path";
        import { createHash } from "node:crypto";
        import assert from "node:assert/strict";
        import { StringDecoder } from "node:string_decoder";
        import qs from "node:querystring";
        import mod from "node:module";
        import zlib from "node:zlib";
        import { Readable, Transform } from "node:stream";
        import { pipeline } from "node:stream/promises";
        import { text as streamText } from "node:stream/consumers";

        assert.strictEqual(path.posix.join("a", "b"), "a/b");
        const dec = new StringDecoder("utf8");
        const s = dec.write(Buffer.from("hi")) + dec.end();
        const parsed = qs.parse("k=v&k=2");
        const zOut = zlib.gunzipSync(zlib.gzipSync(s)).toString("utf8");
        const up = new Transform({ transform(c, _e, cb) { cb(null, c.toString().toUpperCase()); } });
        const streamOut = await streamText(Readable.from(["ab", "cd"], { objectMode: false }).pipe(up));
        const req = mod.createRequire("/virtual/entry.mjs");
        const reqPath = req("node:path");
        let fsReqBlocked = false;
        try { req("./secret.cjs"); } catch (e) { fsReqBlocked = (e.code === "MODULE_NOT_FOUND"); }

        export const summary = [
            path.posix.join("a", "b"),
            createHash("sha1").update(zOut).digest("hex"),
            parsed.k.join(","),
            streamOut,
            String(mod.isBuiltin("assert")),
            String(mod.isBuiltin("zlib")),
            String(mod.isBuiltin("stream")),
            String(mod.isBuiltin("fs")),
            String(mod.isBuiltin("child_process")),
            String(mod.isBuiltin("net")),
            String(mod.isBuiltin("http")),
            String(mod.isBuiltin("worker_threads")),
            String(reqPath === path),
            String(fsReqBlocked),
        ].join(":");
        """
        let res = try evalModuleSummary(source: pureSrc, options: .sandboxed)
        #expect(res == "a/b:c22b5f9178342609428d6f51b2c5af4c0bde6a42:v,2:ABCD:true:true:true:false:false:false:false:false:true:true")

        // Attempting to import node:fs, node:child_process, node:net, node:http, node:worker_threads, node:os, or node:process in sandboxed mode must throw
        for blocked in ["node:fs", "node:child_process", "node:net", "node:http", "node:worker_threads", "node:os", "node:process"] {
            let src = """
            import x from "\(blocked)";
            export const summary = String(typeof x);
            """
            #expect(throws: Error.self) {
                _ = try evalModuleSummary(source: src, options: .sandboxed)
            }
        }
    }

    @Test("node:assert, node:assert/strict, node:string_decoder, node:querystring, and node:util CLI helpers (normal + gcStress)")
    func testAssertStringDecoderQueryStringUtil() throws {
        let src = """
        import assert, { AssertionError, strict as assertStrict } from "node:assert";
        import strictMod from "node:assert/strict";
        import { StringDecoder } from "node:string_decoder";
        import qs from "node:querystring";
        import util, { parseArgs, stripVTControlCharacters, styleText, promisify } from "node:util";

        // 1. node:assert & node:assert/strict
        assert(true);
        assert.ok(1);
        assert.equal(1, "1");
        assert.strictEqual(NaN, NaN);
        assert.notStrictEqual(-0, +0);
        assert.deepEqual({ a: 1, b: [2] }, { a: "1", b: ["2"] });
        assert.deepStrictEqual({ a: 1, s: new Set([{ x: 2 }]), m: new Map([["k", 3]]) }, { a: 1, s: new Set([{ x: 2 }]), m: new Map([["k", 3]]) });

        let strictEqErrCode = "";
        try { strictMod.equal(1, "1"); } catch (e) {
            strictEqErrCode = (e instanceof AssertionError) + ":" + e.code;
        }
        assert.throws(() => { const e = new RangeError("bad-val"); e.code = "E_BAD"; throw e; }, { name: "RangeError", code: "E_BAD", message: /bad/ });
        assert.throws(() => { throw new TypeError("boom"); }, TypeError);
        assert.doesNotThrow(() => 123);
        await assert.rejects(async () => { throw new Error("async-fail"); }, /async-fail/);
        await assert.doesNotReject(Promise.resolve(42));
        assert.match("chamois-0.6", /^chamois-/);
        assert.doesNotMatch("chamois", /^node/);
        assert.ifError(null);
        assert.ifError(undefined);
        const strictSame = assertStrict === strictMod && strictMod.strict === strictMod;

        // 2. node:string_decoder (split UTF-8 4-byte emoji, split UTF-16LE surrogate pair, streaming base64)
        const dec8 = new StringDecoder("utf8");
        const emojiBytes = Buffer.from("😀€A", "utf8"); // 4 + 3 + 1 = 8 bytes
        const p1 = dec8.write(emojiBytes.subarray(0, 2));
        const p2 = dec8.write(emojiBytes.subarray(2, 5));
        const p3 = dec8.write(emojiBytes.subarray(5));
        const p4 = dec8.end();
        const utf8Out = p1 + p2 + p3 + p4;
        // Incomplete UTF-8 trailing sequence flushes to replacement char on end()
        const decBad = StringDecoder("utf-8");
        const badOut = decBad.write(Buffer.from([0xE2, 0x82])) + decBad.end();

        const dec16 = new StringDecoder("utf16le");
        const u16 = Buffer.from("😀!", "utf16le"); // 4 bytes surrogate pair + 2 bytes '!'
        const u16Out = dec16.write(u16.subarray(0, 3)) + dec16.write(u16.subarray(3, 5)) + dec16.end(u16.subarray(5));

        const decB64 = new StringDecoder("base64");
        const b64Out = decB64.write(Buffer.from("he")) + decB64.write(Buffer.from("ll")) + decB64.end(Buffer.from("o"));

        // 3. node:querystring
        const qParsed = qs.parse("a=1&b=hello+world&a=2&bad=%ZZ");
        const qNullProto = Object.getPrototypeOf(qParsed) === null;
        const qStr = qs.stringify({ foo: "bar baz", tag: ["x", "y"] });
        const qCustom = qs.parse("k:1;m:2", ";", ":");
        const qMax = Object.keys(qs.parse("a=1&b=2&c=3", "&", "=", { maxKeys: 2 })).length;

        // 4. node:util: parseArgs, stripVTControlCharacters, styleText, promisify.custom
        const pa = parseArgs({
            args: ["-v", "-f", "out.txt", "--tag=a", "--tag", "b", "--no-color", "--", "-pos"],
            options: {
                verbose: { type: "boolean", short: "v" },
                file: { type: "string", short: "f" },
                tag: { type: "string", multiple: true },
                color: { type: "boolean", default: true },
                mode: { type: "string", default: "fast" },
            },
            allowPositionals: true,
            allowNegative: true,
            tokens: true,
        });
        let paUnknownCode = "";
        try { parseArgs({ args: ["--nope"], options: {} }); } catch (e) { paUnknownCode = e.code; }
        let paPosCode = "";
        try { parseArgs({ args: ["extra"], options: {}, allowPositionals: false }); } catch (e) { paPosCode = e.code; }

        const styled = styleText(["bold", "red"], "alert", { validateStream: false });
        const stripped = stripVTControlCharacters(styled + "\\x1b]8;;https://chamois.dev\\x07link\\x1b]8;;\\x07");
        const noColorStyled = styleText("green", "plain", { stream: { isTTY: true } });

        function customCb(x, cb) { cb(null, x); }
        customCb[promisify.custom] = async (x) => x * 10;
        const customPromRes = await promisify(customCb)(7);

        export const summary = [
            "assert:" + strictSame + ":" + strictEqErrCode,
            "sd:" + (utf8Out === "😀€A") + ":" + (p1 === "") + ":" + (badOut === "\\uFFFD") + ":" + (u16Out === "😀!") + ":" + (b64Out === "aGVsbG8="),
            "qs:" + qNullProto + ":" + qParsed.a.join(",") + ":" + qParsed.b + ":" + qParsed.bad + ":" + qStr + ":" + qCustom.k + ":" + qCustom.m + ":" + qMax,
            "pa:" + (Object.getPrototypeOf(pa.values) === null) + ":" + pa.values.verbose + ":" + pa.values.file + ":" + pa.values.tag.join(",") + ":" + pa.values.color + ":" + pa.values.mode + ":" + pa.positionals.join(",") + ":" + (pa.tokens.length >= 6) + ":" + paUnknownCode + ":" + paPosCode,
            "vt:" + (styled === "\\x1b[1m\\x1b[31malert\\x1b[39m\\x1b[22m") + ":" + stripped + ":" + (noColorStyled === "\\x1b[32mplain\\x1b[39m") + ":" + customPromRes,
        ].join("|");
        """

        let expected = [
            "assert:true:true:ERR_ASSERTION",
            "sd:true:true:true:true:true",
            "qs:true:1,2:hello world:%ZZ:foo=bar%20baz&tag=x&tag=y:1:2:2",
            "pa:true:true:out.txt:a,b:false:fast:-pos:true:ERR_PARSE_ARGS_UNKNOWN_OPTION:ERR_PARSE_ARGS_UNEXPECTED_POSITIONAL",
            "vt:true:alertlink:true:70",
        ].joined(separator: "|")

        let opts = NodeBuiltinsOptions(env: [:])
        #expect(try evalModuleSummary(source: src, options: opts, gcStress: false) == expected)
        #expect(try evalModuleSummary(source: src, options: opts, gcStress: true) == expected)
    }

    @Test("node:fs symlinks/cp/truncate/callbacks and node:module createRequire (normal + gcStress)")
    func testNodeFSExtendedAndModuleCreateRequire() throws {
        let tmpRoot = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("chamois-node-fs-ext-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tmpRoot, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmpRoot) }

        // Create a real CJS module and JSON file on disk for createRequire(import.meta.url)
        let helperCjs = tmpRoot.appendingPathComponent("helper.cjs")
        try "module.exports = { greet(n) { return 'hi ' + n; } };\n".write(to: helperCjs, atomically: false, encoding: .utf8)
        let dataJson = tmpRoot.appendingPathComponent("cfg.json")
        try "{\"ver\":6}\n".write(to: dataJson, atomically: false, encoding: .utf8)

        let dirEsc = tmpRoot.path.replacingOccurrences(of: "\\", with: "\\\\")

        let src = """
        import fs from "node:fs";
        import fsp from "node:fs/promises";
        import path from "node:path";
        import { pathToFileURL } from "node:url";
        import { promisify } from "node:util";
        import Module, { createRequire, builtinModules, isBuiltin } from "node:module";

        const base = "\(dirEsc)";

        // 1. truncateSync & fsp.truncate
        const truncFile = path.join(base, "trunc.txt");
        fs.writeFileSync(truncFile, "abcdefghij");
        fs.truncateSync(truncFile, 4);
        const afterTrunc1 = fs.readFileSync(truncFile, "utf8");
        await fsp.truncate(truncFile, 2);
        const afterTrunc2 = fs.readFileSync(truncFile, "utf8");

        // 2. symlinkSync / readlinkSync / lstatSync
        const linkPath = path.join(base, "trunc-link.txt");
        fs.symlinkSync(truncFile, linkPath);
        const linkTarget = fs.readlinkSync(linkPath);
        const linkBuf = fs.readlinkSync(linkPath, "buffer");
        const lstatIsLink = fs.lstatSync(linkPath).isSymbolicLink();
        const linkContent = fs.readFileSync(linkPath, "utf8");

        // 3. cpSync (recursive + filter + errorOnExist + dereference)
        const srcDir = path.join(base, "src-tree");
        fs.mkdirSync(path.join(srcDir, "sub"), { recursive: true });
        fs.writeFileSync(path.join(srcDir, "keep.txt"), "kept");
        fs.writeFileSync(path.join(srcDir, "skip.txt"), "skipped");
        fs.writeFileSync(path.join(srcDir, "sub", "deep.txt"), "deep-val");

        const dstDir = path.join(base, "dst-tree");
        fs.cpSync(srcDir, dstDir, {
            recursive: true,
            filter: (s) => !s.endsWith("skip.txt"),
        });
        const cpKeep = fs.readFileSync(path.join(dstDir, "keep.txt"), "utf8");
        const cpSkipExists = fs.existsSync(path.join(dstDir, "skip.txt"));
        const cpDeep = fs.readFileSync(path.join(dstDir, "sub", "deep.txt"), "utf8");

        let cpExistErr = "";
        try {
            fs.cpSync(path.join(srcDir, "keep.txt"), path.join(dstDir, "keep.txt"), { force: false, errorOnExist: true });
        } catch (e) { cpExistErr = e.code; }
        let cpDirErr = "";
        try { fs.cpSync(srcDir, path.join(base, "nonrec")); } catch (e) { cpDirErr = e.code; }

        // 4. Callback variants + util.promisify(fs.readFile)
        const cbFile = path.join(base, "cb.txt");
        await new Promise((resolve, reject) => {
            fs.writeFile(cbFile, "cb-hello", (err) => err ? reject(err) : resolve());
        });
        const cbRead = await new Promise((resolve, reject) => {
            fs.readFile(cbFile, "utf8", (err, data) => err ? reject(err) : resolve(data));
        });
        const promRead = await promisify(fs.readFile)(cbFile, "utf8");
        const cbErrCode = await new Promise((resolve) => {
            fs.readFile(path.join(base, "no-such-file.txt"), (err) => resolve(err ? err.code : "NONE"));
        });

        // 5. node:module: builtinModules, isBuiltin, createRequire
        const hasBuiltins = builtinModules.includes("assert") && builtinModules.includes("child_process") && builtinModules.includes("module")
            && isBuiltin("node:assert/strict") && isBuiltin("querystring") && !isBuiltin("not-a-real-builtin")
            && Module.createRequire === createRequire;
        const reqFromURL = createRequire(pathToFileURL(path.join(base, "entry.mjs")));
        const helper = reqFromURL("./helper.cjs");
        const cfg = reqFromURL("./cfg.json");
        const resolvedHelper = reqFromURL.resolve("./helper.cjs");
        const reqPath = reqFromURL("node:path");

        // Clean symlink & dst before gcStress second pass
        fs.rmSync(linkPath, { force: true });
        fs.rmSync(srcDir, { recursive: true, force: true });
        fs.rmSync(dstDir, { recursive: true, force: true });

        export const summary = [
            "trunc:" + afterTrunc1 + ":" + afterTrunc2,
            "sym:" + (linkTarget === truncFile) + ":" + Buffer.isBuffer(linkBuf) + ":" + lstatIsLink + ":" + linkContent,
            "cp:" + cpKeep + ":" + cpSkipExists + ":" + cpDeep + ":" + cpExistErr + ":" + cpDirErr,
            "cb:" + cbRead + ":" + promRead + ":" + cbErrCode,
            "mod:" + hasBuiltins + ":" + helper.greet("chamois") + ":" + cfg.ver + ":" + resolvedHelper.endsWith("helper.cjs") + ":" + (reqPath === path),
        ].join("|");
        """

        let expected = [
            "trunc:abcd:ab",
            "sym:true:true:true:ab",
            "cp:kept:false:deep-val:ERR_FS_CP_EEXIST:ERR_FS_EISDIR",
            "cb:cb-hello:cb-hello:ENOENT",
            "mod:true:hi chamois:6:true:true",
        ].joined(separator: "|")

        let actualNormal = try evalModuleSummary(source: src, gcStress: false)
        #expect(actualNormal == expected)
        let actualStress = try evalModuleSummary(source: src, gcStress: true)
        #expect(actualStress == expected)
    }

    @Test("node:process EventEmitter/TTY/memoryUsage/exit lifecycle and node:child_process sync + async (normal + gcStress)")
    func testProcessAndChildProcess() throws {
        #if os(Windows)
        let echoCmd = "echo hello-chamois"
        let errExitCmd = "exit 7"
        let stdinCatCmd = "findstr /R ."
        let sleepCmd = "ping -n 4 127.0.0.1 >nul"
        #else
        let echoCmd = "echo hello-chamois"
        let errExitCmd = "exit 7"
        let stdinCatCmd = "cat"
        let sleepCmd = "exec sleep 5"
        #endif

        let src = """
        import EventEmitter from "node:events";
        import cp, { spawnSync, execSync, execFileSync, spawn, exec } from "node:child_process";
        import { promisify } from "node:util";

        // 1. process EventEmitter, memoryUsage, uptime, kill(pid, 0), stdout/stderr helpers
        const procIsEE = process instanceof EventEmitter;
        let customEv = 0;
        process.once("custom-tick", (n) => { customEv = n; });
        process.emit("custom-tick", 42);
        const mem = process.memoryUsage();
        const memOk = mem.rss >= 0 && mem.heapTotal > 0 && mem.heapUsed > 0 && mem.arrayBuffers >= 0 && process.memoryUsage.rss() >= 0;
        const uptimeOk = typeof process.uptime() === "number" && process.uptime() >= 0;
        const killSelf = process.kill(process.pid, 0);
        let killBadCode = "";
        try { process.kill(99999999, 0); } catch (e) { killBadCode = e.code; }
        const ttyColor = process.stdout.hasColors({ FORCE_COLOR: "1" }) === true
            && process.stdout.hasColors({ NO_COLOR: "1" }) === false
            && process.stdout.fd === 1 && process.stderr.fd === 2 && process.stdin.fd === 0;

        // 2. child_process sync: execSync, spawnSync with stdin input, non-zero status, timeout
        const execOut = execSync("\(echoCmd)", { encoding: "utf8" }).trim();
        const catRes = spawnSync("\(stdinCatCmd)", { shell: true, input: "piped-body\\n", encoding: "utf8" });
        let failStatus = -1;
        try { execSync("\(errExitCmd)"); } catch (e) { failStatus = e.status; }
        const timeoutRes = spawnSync("\(sleepCmd)", { shell: true, timeout: 80 });
        const timeoutCode = timeoutRes.error ? timeoutRes.error.code : "NONE";

        // 3. child_process async: spawn streaming + stdin.write/end + close, exec callback, promisify(exec)
        const spawnedOut = await new Promise((resolve, reject) => {
            const child = spawn("\(stdinCatCmd)", [], { shell: true });
            child.stdout.setEncoding("utf8");
            let buf = "";
            child.stdout.on("data", (chunk) => { buf += chunk; });
            child.on("error", reject);
            child.on("close", (code) => resolve(code + ":" + buf.trim()));
            child.stdin.write("async-");
            child.stdin.end("stream\\n");
        });

        const execCbOut = await new Promise((resolve, reject) => {
            exec("\(echoCmd)", (err, stdout, stderr) => {
                if (err) reject(err);
                else resolve(stdout.trim() + ":" + stderr.length);
            });
        });

        const execAsync = promisify(exec);
        const promRes = await execAsync("\(echoCmd)");

        // 4. process.exit soft mode emits 'exit' and throws ERR_PROCESS_EXIT
        let exitEventCode = -1;
        let exitErrCode = "";
        process.on("exit", (c) => { exitEventCode = c; });
        try { process.exit(9); } catch (e) { exitErrCode = e.code; }

        export const summary = [
            "proc:" + procIsEE + ":" + customEv + ":" + memOk + ":" + uptimeOk + ":" + killSelf + ":" + (killBadCode === "ESRCH" || killBadCode === "EPERM") + ":" + ttyColor,
            "sync:" + execOut + ":" + catRes.status + ":" + catRes.stdout.trim() + ":" + failStatus + ":" + timeoutCode,
            "async:" + spawnedOut + ":" + execCbOut + ":" + promRes.stdout.trim(),
            "exit:" + exitEventCode + ":" + process.exitCode + ":" + exitErrCode,
        ].join("|");
        """

        let expected = [
            "proc:true:42:true:true:true:true:true",
            "sync:hello-chamois:0:piped-body:7:ETIMEDOUT",
            "async:0:async-stream:hello-chamois:0:hello-chamois",
            "exit:9:9:ERR_PROCESS_EXIT",
        ].joined(separator: "|")

        let actualNormal = try evalModuleSummary(source: src, gcStress: false)
        #expect(actualNormal == expected)
        let actualStress = try evalModuleSummary(source: src, gcStress: true)
        #expect(actualStress == expected)

        #if !os(Windows)
        // Regression test for Linux /bin/sh (bash) deferring SIGTERM while waiting on a child:
        // timeout must escalate to SIGKILL and never trap on Process.terminationReason.
        // Use a 250ms timeout so /bin/sh finishes installing `trap '' TERM` even under heavy parallel load,
        // and `exec sleep 5` (SIG_IGN persists across execve) so SIGKILL reaps the process with no orphan.
        let stubbornSrc = """
        import { spawnSync, exec } from "node:child_process";

        const syncRes = spawnSync("trap '' TERM; exec sleep 5", { shell: true, timeout: 250 });
        const asyncRes = await new Promise((resolve) => {
            exec("trap '' TERM; exec sleep 5", { timeout: 250 }, (err) => {
                resolve(err ? (err.code + ":" + err.signal) : "NONE");
            });
        });

        export const summary = (syncRes.error ? syncRes.error.code : "NONE") + ":" + syncRes.signal + "|" + asyncRes;
        """
        let stubbornActual = try evalModuleSummary(source: stubbornSrc, gcStress: false)
        #expect(stubbornActual == "ETIMEDOUT:SIGKILL|ETIMEDOUT:SIGKILL")
        #endif

        // Verify NodeBuiltins.finishProcess emits beforeExit -> exit and returns process.exitCode
        let vm = JSVM()
        let loop = vm.ensureEventLoop()
        try vm.installNodeBuiltins()
        _ = try vm.evaluate("""
        globalThis.__events = [];
        process.on("beforeExit", (c) => {
            globalThis.__events.push("before:" + c);
            process.exitCode = 5;
        });
        process.on("exit", (c) => {
            globalThis.__events.push("exit:" + c);
        });
        """)
        let code = try NodeBuiltins.finishProcess(on: vm, timers: loop.timers)
        #expect(code == 5)
        let evRes = try vm.evaluate("globalThis.__events.join(',')")
        #expect(vm.readString(evRes) == "before:0,exit:5")
    }

    @Test("node:zlib gzip/deflate/raw/unzip/crc32/brotli + Node.js reference vectors (normal + gcStress)")
    func testNodeZlib() throws {
        #if canImport(Compression)
        let testBrotli = "true"
        #else
        let testBrotli = "false"
        #endif

        let src = """
        import zlib, {
            gzipSync, gunzipSync, deflateSync, inflateSync,
            deflateRawSync, inflateRawSync, unzipSync,
            brotliCompressSync, brotliDecompressSync,
            gzip, gunzip, deflate, inflate, crc32, constants
        } from "node:zlib";
        import { promisify } from "node:util";

        const refPayload = "Chamois zlib interop test! ".repeat(20) + "😀€";
        const nodeGzipHex = "1f8b080000000000001373ce48cccdcf2c56a8cac94c52c8cc2b492dca2f5028492d2e5154701e951ad9521fe6cf6878d4b4060066ce87ac23020000";
        const nodeDeflateHex = "789c73ce48cccdcf2c56a8cac94c52c8cc2b492dca2f5028492d2e5154701e951ad9521fe6cf6878d4b40600c8f0c984";
        const nodeRawHex = "73ce48cccdcf2c56a8cac94c52c8cc2b492dca2f5028492d2e5154701e951ad9521fe6cf6878d4b40600";
        const nodeBrotliHex = "1b2202f89d0976ac2f40e70f2d8700c553f093b530e1759bd73bef5341705019b9ab9285c350617695efe6e02f067894af2f942383d306";

        // 1. Decode real Node.js reference streams
        const decGzip = gunzipSync(Buffer.from(nodeGzipHex, "hex")).toString("utf8") === refPayload;
        const decDeflate = inflateSync(Buffer.from(nodeDeflateHex, "hex")).toString("utf8") === refPayload;
        const decRaw = inflateRawSync(Buffer.from(nodeRawHex, "hex")).toString("utf8") === refPayload;
        const decUnzipBoth = unzipSync(Buffer.from(nodeGzipHex, "hex")).toString("utf8") === refPayload
            && unzipSync(Buffer.from(nodeDeflateHex, "hex")).toString("utf8") === refPayload;

        // 2. Round-trip across levels 0, 1, 6, 9 + empty + RLE + incompressible + skewed Huffman (>15 bits) + multi-block
        const levels = [0, 1, 6, 9];
        let rtOk = true;
        const prngBuf = Buffer.alloc(4096);
        let seed = 0x12345678;
        for (let i = 0; i < prngBuf.length; i++) {
            seed = (Math.imul(seed, 1664525) + 1013904223) >>> 0;
            prngBuf[i] = (seed >>> 24) & 0xFF;
        }
        // Fibonacci-skewed byte frequencies (forces Huffman tree depth > 15 -> exercises Kraft length-limiting)
        const fibChunks = [];
        let fa = 1, fb = 1;
        for (let sym = 0; sym < 24; sym++) {
            const count = Math.min(fa, 6000);
            fibChunks.push(Buffer.alloc(count, sym));
            const next = fa + fb; fa = fb; fb = next;
        }
        const fibBuf = Buffer.concat(fibChunks);
        const multiBlock = Buffer.from(("{" + "\\"k\\":123,\\"v\\":\\"chamois-zlib-block\\"}\\n").repeat(3000), "utf8");

        const inputs = [
            Buffer.alloc(0),
            Buffer.from("x"),
            Buffer.from("A".repeat(8192)),
            Buffer.from(refPayload, "utf8"),
            prngBuf,
            fibBuf,
            multiBlock,
        ];
        for (const inp of inputs) {
            for (const level of levels) {
                const gz = gzipSync(inp, { level });
                if (!gunzipSync(gz).equals(inp)) rtOk = false;
                if (!unzipSync(gz).equals(inp)) rtOk = false;
                const df = deflateSync(inp, { level });
                if (!inflateSync(df).equals(inp)) rtOk = false;
                if (!unzipSync(df).equals(inp)) rtOk = false;
                const rw = deflateRawSync(inp, { level });
                if (!inflateRawSync(rw).equals(inp)) rtOk = false;
            }
        }
        const actuallyCompressed = gzipSync(multiBlock).length < multiBlock.length / 10;

        // 3. Concatenated multi-member gzip
        const multiGz = Buffer.concat([gzipSync("part-one|"), gzipSync("part-two")]);
        const multiGzOut = gunzipSync(multiGz).toString("utf8");

        // 4. CRC-32 (Node.js reference values)
        const crcOk = crc32("hello") === 907060870
            && crc32(" world", crc32("hello")) === 222957957
            && crc32(Buffer.from("hello world")) === 222957957;

        // 5. Options (info, maxOutputLength, invalid level) and error codes (Z_DATA_ERROR)
        const infoRes = gzipSync("hello", { info: true });
        const infoOk = Buffer.isBuffer(infoRes.buffer) && gunzipSync(infoRes.buffer).toString() === "hello" && typeof infoRes.engine === "object";
        let limitCode = "";
        try { gunzipSync(gzipSync("A".repeat(1000)), { maxOutputLength: 100 }); } catch (e) { limitCode = e.code; }
        let badDataCode = "";
        try { gunzipSync(Buffer.from([0x1f, 0x8b, 0x08, 0x00, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15, 16])); } catch (e) { badDataCode = e.code; }
        let badLvlCode = "";
        try { gzipSync("hi", { level: 42 }); } catch (e) { badLvlCode = e.code; }

        // 6. Async callback & util.promisify
        const promGz = await promisify(gzip)("async-zlib-ok");
        const promGunz = (await promisify(gunzip)(promGz)).toString("utf8");
        const cbDef = await new Promise((resolve, reject) => {
            deflate("cb-ok", (err, buf) => {
                if (err) return reject(err);
                inflate(buf, (err2, out) => err2 ? reject(err2) : resolve(out.toString("utf8")));
            });
        });

        // 7. Brotli (on Apple platforms) + constants check
        let brotliOk = true;
        if (\(testBrotli)) {
            const decNodeBr = brotliDecompressSync(Buffer.from(nodeBrotliHex, "hex")).toString("utf8") === refPayload;
            const brRt = brotliDecompressSync(brotliCompressSync(refPayload)).toString("utf8") === refPayload;
            const brEmpty = brotliDecompressSync(brotliCompressSync("")).length === 0;
            const brAsync = (await promisify(zlib.brotliDecompress)(await promisify(zlib.brotliCompress)("br-async"))).toString("utf8") === "br-async";
            let brLimit = "";
            try { brotliDecompressSync(brotliCompressSync("B".repeat(1000)), { maxOutputLength: 50 }); } catch (e) { brLimit = e.code; }
            brotliOk = decNodeBr && brRt && brEmpty && brAsync && brLimit === "ERR_BUFFER_TOO_LARGE";
        }
        const constOk = constants.Z_BEST_COMPRESSION === 9 && zlib.Z_NO_COMPRESSION === 0 && constants.BROTLI_MAX_QUALITY === 11;

        export const summary = [
            "ref:" + decGzip + ":" + decDeflate + ":" + decRaw + ":" + decUnzipBoth,
            "rt:" + rtOk + ":" + actuallyCompressed + ":" + multiGzOut,
            "crc:" + crcOk,
            "opts:" + infoOk + ":" + limitCode + ":" + badDataCode + ":" + badLvlCode,
            "async:" + promGunz + ":" + cbDef,
            "br:" + brotliOk + ":" + constOk,
        ].join("|");
        """

        let expected = [
            "ref:true:true:true:true",
            "rt:true:true:part-one|part-two",
            "crc:true",
            "opts:true:ERR_BUFFER_TOO_LARGE:Z_DATA_ERROR:ERR_OUT_OF_RANGE",
            "async:async-zlib-ok:cb-ok",
            "br:true:true",
        ].joined(separator: "|")

        let actualNormal = try evalModuleSummary(source: src, gcStress: false)
        #expect(actualNormal == expected)
        let actualStress = try evalModuleSummary(source: src, gcStress: true)
        #expect(actualStress == expected)
    }

    @Test("node:stream, stream/promises, stream/consumers, and fs/zlib stream pipelines (normal + gcStress)")
    func testNodeStreamAndPipelines() throws {
        let tmpRoot = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("chamois-node-stream-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tmpRoot, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmpRoot) }

        let dirEsc = tmpRoot.path.replacingOccurrences(of: "\\", with: "\\\\")

        let src = """
        import Stream, { Readable, Writable, Duplex, Transform, PassThrough, pipeline, finished } from "node:stream";
        import { pipeline as pipelineAsync, finished as finishedAsync } from "node:stream/promises";
        import * as consumers from "node:stream/consumers";
        import fs from "node:fs";
        import path from "node:path";
        import zlib from "node:zlib";

        const base = "\(dirEsc)";

        // 1. Subclassing Readable + setEncoding with split UTF-8 multi-byte emoji
        const emojiBytes = Buffer.from("hi 😀!", "utf8");
        let idx = 0;
        class ByteReadable extends Readable {
            _read() {
                if (idx >= emojiBytes.length) { this.push(null); return; }
                this.push(emojiBytes.subarray(idx, idx + 2));
                idx += 2;
            }
        }
        const utf8R = new ByteReadable();
        utf8R.setEncoding("utf8");
        let decodedStr = "";
        for await (const piece of utf8R) decodedStr += piece;

        // 2. Writable backpressure (highWaterMark + drain) + cork/uncork + _final
        let drainCount = 0;
        let finalRan = false;
        const writtenParts = [];
        const slowW = new Writable({
            highWaterMark: 4,
            write(chunk, _enc, cb) {
                writtenParts.push(chunk.toString("utf8"));
                Promise.resolve().then(() => cb(null));
            },
            final(cb) {
                finalRan = true;
                cb(null);
            }
        });
        slowW.on("drain", () => { drainCount++; });
        const bpOk = slowW.write("123456"); // 6 >= 4 -> returns false
        if (!bpOk) await new Promise((r) => slowW.once("drain", r));
        slowW.cork();
        slowW.write("ab");
        slowW.write("cd");
        const corkedLen = slowW.writableLength;
        slowW.uncork();
        await new Promise((r) => slowW.end("!", r));

        // 3. Duplex instanceof Readable & Writable + objectMode Transform + PassThrough
        const dup = new Duplex({ read() { this.push(null); }, write(_c, _e, cb) { cb(); } });
        const dupInstanceOk = (dup instanceof Stream) && (dup instanceof Readable) && (dup instanceof Writable);

        const doubleObj = new Transform({
            objectMode: true,
            transform(n, _e, cb) { cb(null, n * 2); },
            flush(cb) { cb(null, 99); }
        });
        const pt = new PassThrough({ objectMode: true });
        const objs = [];
        const collectObj = new Writable({
            objectMode: true,
            write(v, _e, cb) { objs.push(v); cb(null); }
        });
        async function* genNums() { yield 3; yield 5; yield 7; }
        await pipelineAsync(Readable.from(genNums()), doubleObj, pt, collectObj);

        // 4. stream/consumers (json, arrayBuffer) + pipeline error destruction
        const jsonVal = await consumers.json(Readable.from(['{"ok":', '42}'], { objectMode: false }));
        const ab = await consumers.arrayBuffer(Readable.from([Buffer.from([1, 2, 3])], { objectMode: false }));
        let pipeErrCaught = "";
        const badTr = new Transform({
            transform(_c, _e, cb) { cb(new Error("boom-tr")); }
        });
        try {
            await pipelineAsync(Readable.from(["x"], { objectMode: false }), badTr, new PassThrough());
        } catch (e) {
            pipeErrCaught = e.message + ":" + badTr.destroyed;
        }

        // 5. End-to-end fs.createReadStream -> zlib.createGzip -> fs.createWriteStream -> gunzip
        const rawPath = path.join(base, "payload.txt");
        const gzPath = path.join(base, "payload.txt.gz");
        const bigText = "Chamois stream+zlib+fs line!\\n".repeat(400);
        fs.writeFileSync(rawPath, bigText, "utf8");

        await pipelineAsync(
            fs.createReadStream(rawPath, { highWaterMark: 1024 }),
            zlib.createGzip(),
            fs.createWriteStream(gzPath)
        );
        const gzBytes = fs.readFileSync(gzPath);
        const restored = await consumers.text(
            fs.createReadStream(gzPath, { highWaterMark: 512 }).pipe(zlib.createGunzip())
        );
        const fsPipeOk = restored === bigText && gzBytes.length > 0 && gzBytes.length < bigText.length;

        // 6. finishedAsync on a simple Readable
        const finStream = Readable.from(["done"], { objectMode: false });
        finStream.resume();
        await finishedAsync(finStream);

        export const summary = [
            "utf8:" + decodedStr,
            "bp:" + bpOk + ":" + (drainCount >= 1) + ":" + (corkedLen >= 4) + ":" + finalRan + ":" + writtenParts.join(""),
            "dup:" + dupInstanceOk + ":" + objs.join(","),
            "cons:" + jsonVal.ok + ":" + ab.byteLength + ":" + pipeErrCaught,
            "fspipe:" + fsPipeOk + ":" + finStream.readableEnded,
        ].join("|");
        """

        let expected = [
            "utf8:hi 😀!",
            "bp:false:true:true:true:123456abcd!",
            "dup:true:6,10,14,99",
            "cons:42:3:boom-tr:true",
            "fspipe:true:true",
        ].joined(separator: "|")

        let actualNormal = try evalModuleSummary(source: src, gcStress: false)
        #expect(actualNormal == expected)
        let actualStress = try evalModuleSummary(source: src, gcStress: true)
        #expect(actualStress == expected)
    }

    @Test("node:net TCP Server/Socket echo, pre-connect writes, large binary transfer, and EADDRINUSE/ECONNREFUSED (normal + gcStress)")
    func testNodeNetTCPClientServer() throws {
        #if os(Windows)
        let holdChildCmd = "echo ready & findstr /R ."
        #else
        let holdChildCmd = "echo ready; cat"
        #endif

        let src = """
        import net from "node:net";
        import { createHash } from "node:crypto";
        import { spawn } from "node:child_process";

        // 1. isIP / isIPv4 / isIPv6
        const ipOk = net.isIP("127.0.0.1") === 4 && net.isIP("::1") === 6 && net.isIP("example.com") === 0
            && net.isIPv4("255.0.10.1") === true && net.isIPv4("256.0.0.1") === false && net.isIPv4("01.2.3.4") === false
            && net.isIPv6("2001:db8::1") === true && net.isIPv6("2001::db8::1") === false;

        // 2. TCP echo server on ephemeral port 0
        let connSeen = 0;
        const server = net.createServer((socket) => {
            connSeen++;
            socket.setNoDelay(true);
            socket.on("data", (chunk) => {
                socket.write(chunk);
            });
        });

        await new Promise((resolve, reject) => {
            server.once("error", reject);
            server.listen(0, "127.0.0.1", resolve);
        });
        const addr = server.address();
        const addrOk = addr && addr.address === "127.0.0.1" && addr.family === "IPv4" && addr.port > 0;

        // 3. Client with immediate write() + end() BEFORE 'connect' fires
        const echo1 = await new Promise((resolve, reject) => {
            const client = net.connect(addr.port, "127.0.0.1");
            client.setNoDelay(true);
            client.setKeepAlive(true);
            const parts = [];
            client.on("data", (c) => parts.push(c));
            client.on("error", reject);
            client.on("end", () => {
                const body = Buffer.concat(parts).toString("utf8");
                resolve(body + ":" + (client.bytesRead === 11) + ":" + (client.bytesWritten === 11) + ":" + (client.remotePort === addr.port));
            });
            client.write("hello ");
            client.end("world");
        });

        // 4. 64 KiB binary round-trip across multiple chunks + SHA-256 verification
        const bigBuf = Buffer.alloc(65536);
        for (let i = 0; i < bigBuf.length; i++) bigBuf[i] = (i * 31 + 7) & 0xFF;
        const expectedHash = createHash("sha256").update(bigBuf).digest("hex").slice(0, 12);
        const bigHash = await new Promise((resolve, reject) => {
            const c = net.createConnection({ host: "127.0.0.1", port: addr.port });
            const chunks = [];
            c.on("data", (d) => chunks.push(d));
            c.on("error", reject);
            c.on("end", () => {
                const got = Buffer.concat(chunks);
                resolve(got.length + ":" + createHash("sha256").update(got).digest("hex").slice(0, 12));
            });
            for (let off = 0; off < bigBuf.length; off += 4096) {
                c.write(bigBuf.subarray(off, off + 4096));
            }
            c.end();
        });

        // 5. EADDRINUSE when binding a second server to the same active port
        const dupErrCode = await new Promise((resolve) => {
            const s2 = net.createServer();
            s2.once("error", (err) => resolve(err.code));
            s2.once("listening", () => { s2.close(); resolve("UNEXPECTED_LISTEN"); });
            s2.listen(addr.port, "127.0.0.1");
        });

        // 6. Spawn a live child process while listening, close server, and verify ECONNREFUSED
        // while the child is still running (ensures listening sockets are not inherited across spawn).
        const holder = spawn("\(holdChildCmd)", [], { shell: true });
        holder.stdout.setEncoding("utf8");
        const holderClosed = new Promise((resolve) => holder.once("close", resolve));
        await new Promise((resolve, reject) => {
            let out = "";
            holder.once("error", reject);
            holder.stdout.on("data", (chunk) => {
                out += chunk;
                if (out.includes("ready")) resolve();
            });
        });

        const closedPort = addr.port;
        await new Promise((resolve) => server.close(resolve));
        const refusedCode = await new Promise((resolve) => {
            const bad = net.connect({ host: "127.0.0.1", port: closedPort });
            bad.once("error", (err) => resolve(err.code));
            bad.once("connect", () => { bad.destroy(); resolve("UNEXPECTED_CONNECT"); });
        });
        holder.stdin.end();
        await holderClosed;

        export const summary = [
            "ip:" + ipOk + ":" + addrOk,
            "echo1:" + echo1,
            "big:" + (bigHash === ("65536:" + expectedHash)),
            "conns:" + connSeen,
            "errs:" + dupErrCode + ":" + refusedCode,
        ].join("|");
        """

        let expected = [
            "ip:true:true",
            "echo1:hello world:true:true:true",
            "big:true",
            "conns:2",
            "errs:EADDRINUSE:ECONNREFUSED",
        ].joined(separator: "|")

        let actualNormal = try evalModuleSummary(source: src, gcStress: false)
        #expect(actualNormal == expected)
        let actualStress = try evalModuleSummary(source: src, gcStress: true)
        #expect(actualStress == expected)
    }

    @Test("node:http Server & Client: JSON, chunked streaming, HEAD, 204, gzip pipeline, keep-alive Agent, and errors (normal + gcStress)")
    func testNodeHTTPServerAndClient() throws {
        let src = """
        import http from "node:http";
        import zlib from "node:zlib";
        import { Readable } from "node:stream";
        import * as consumers from "node:stream/consumers";

        // 1. Metadata & header validation
        const metaOk = http.METHODS.includes("GET") && http.METHODS.includes("POST")
            && http.STATUS_CODES[200] === "OK" && http.STATUS_CODES[404] === "Not Found";
        let badHdrErr = "";
        try { http.validateHeaderName("Bad Header"); } catch (e) { badHdrErr = e.code; }
        let badProtoErr = "";
        try { http.get("https://127.0.0.1:443/"); } catch (e) { badProtoErr = e.code; }

        // 2. Multi-route HTTP/1.1 server
        let serverSockets = [];
        const server = http.createServer(async (req, res) => {
            serverSockets.push(req.socket);
            if (req.method === "GET" && req.url.startsWith("/json")) {
                res.setHeader("X-Custom", "chamois");
                res.appendHeader("Set-Cookie", "a=1");
                res.appendHeader("Set-Cookie", "b=2");
                res.writeHead(200, { "Content-Type": "application/json" });
                res.end(JSON.stringify({ url: req.url, agentHdr: req.headers["x-client"] || "" }));
            } else if (req.method === "POST" && req.url === "/chunked") {
                const chunks = [];
                for await (const c of req) chunks.push(c);
                const body = Buffer.concat(chunks).toString("utf8");
                res.writeHead(201, "Created", { "Content-Type": "text/plain" });
                res.write("echo:");
                res.write(body.toUpperCase());
                res.end("!");
            } else if (req.method === "HEAD" && req.url === "/head") {
                res.writeHead(200, { "Content-Length": "1234", "X-Head": "yes" });
                res.end();
            } else if (req.method === "GET" && req.url === "/empty") {
                res.writeHead(204);
                res.end();
            } else if (req.method === "GET" && req.url === "/gzip") {
                res.writeHead(200, { "Content-Encoding": "gzip", "Content-Type": "text/plain" });
                Readable.from(["gzipped ", "http ", "response!"], { objectMode: false })
                    .pipe(zlib.createGzip())
                    .pipe(res);
            } else {
                res.writeHead(404);
                res.end("not-found");
            }
        });

        await new Promise((resolve, reject) => {
            server.once("error", reject);
            server.listen(0, "127.0.0.1", resolve);
        });
        const port = server.address().port;

        // 3. GET /json (single-shot Content-Length + multi Set-Cookie)
        const jsonRes = await new Promise((resolve, reject) => {
            const req = http.get(`http://127.0.0.1:${port}/json?x=1`, { headers: { "X-Client": "test" } }, async (res) => {
                try {
                    const data = await consumers.json(res);
                    resolve({
                        status: res.statusCode,
                        custom: res.headers["x-custom"],
                        cookies: (res.headers["set-cookie"] || []).join(";"),
                        data,
                    });
                } catch (e) { reject(e); }
            });
            req.on("error", reject);
        });

        // 4. POST /chunked (chunked client request -> chunked server response)
        const chunkedRes = await new Promise((resolve, reject) => {
            const req = http.request({
                hostname: "127.0.0.1",
                port,
                path: "/chunked",
                method: "POST",
                headers: { "Content-Type": "text/plain" },
            }, async (res) => {
                try {
                    const txt = await consumers.text(res);
                    resolve(res.statusCode + ":" + res.statusMessage + ":" + res.headers["transfer-encoding"] + ":" + txt);
                } catch (e) { reject(e); }
            });
            req.on("error", reject);
            req.write("part1-");
            req.write("part2");
            req.end();
        });

        // 5. HEAD + 204 No Content
        const headRes = await new Promise((resolve, reject) => {
            const req = http.request(`http://127.0.0.1:${port}/head`, { method: "HEAD" }, async (res) => {
                const body = await consumers.text(res);
                resolve(res.statusCode + ":" + res.headers["content-length"] + ":" + res.headers["x-head"] + ":" + body.length);
            });
            req.on("error", reject);
            req.end();
        });
        const emptyRes = await new Promise((resolve, reject) => {
            const req = http.get(`http://127.0.0.1:${port}/empty`, async (res) => {
                const body = await consumers.text(res);
                resolve(res.statusCode + ":" + body.length);
            });
            req.on("error", reject);
        });

        // 6. Gzipped streaming HTTP response piped straight into zlib.createGunzip()
        const gzHttpOut = await new Promise((resolve, reject) => {
            const req = http.get(`http://127.0.0.1:${port}/gzip`, async (res) => {
                try {
                    const txt = await consumers.text(res.pipe(zlib.createGunzip()));
                    resolve(res.headers["content-encoding"] + ":" + txt);
                } catch (e) { reject(e); }
            });
            req.on("error", reject);
        });

        // 7. HTTP/1.1 Keep-Alive connection reuse via http.Agent({ keepAlive: true })
        const kaAgent = new http.Agent({ keepAlive: true });
        const kaStartIdx = serverSockets.length;
        const ka1 = await new Promise((resolve, reject) => {
            const r = http.get(`http://127.0.0.1:${port}/json?ka=1`, { agent: kaAgent }, async (res) => {
                await consumers.text(res);
                resolve(r.reusedSocket);
            });
            r.on("error", reject);
        });
        const ka2 = await new Promise((resolve, reject) => {
            const r = http.get(`http://127.0.0.1:${port}/json?ka=2`, { agent: kaAgent }, async (res) => {
                await consumers.text(res);
                resolve(r.reusedSocket);
            });
            r.on("error", reject);
        });
        const kaSameServerSock = serverSockets[kaStartIdx] === serverSockets[kaStartIdx + 1];
        kaAgent.destroy();

        // 8. Close server cleanly + verify ECONNREFUSED afterwards
        await new Promise((resolve) => server.close(resolve));
        const closedErr = await new Promise((resolve) => {
            const req = http.get(`http://127.0.0.1:${port}/json`);
            req.once("error", (err) => resolve(err.code));
        });

        export const summary = [
            "meta:" + metaOk + ":" + badHdrErr + ":" + badProtoErr,
            "json:" + jsonRes.status + ":" + jsonRes.custom + ":" + jsonRes.cookies + ":" + jsonRes.data.url + ":" + jsonRes.data.agentHdr,
            "chunk:" + chunkedRes,
            "head:" + headRes + ":" + emptyRes,
            "gz:" + gzHttpOut,
            "ka:" + ka1 + ":" + ka2 + ":" + kaSameServerSock,
            "err:" + closedErr,
        ].join("|");
        """

        let expected = [
            "meta:true:ERR_INVALID_HTTP_TOKEN:ERR_INVALID_PROTOCOL",
            "json:200:chamois:a=1;b=2:/json?x=1:test",
            "chunk:201:Created:chunked:echo:PART1-PART2!",
            "head:200:1234:yes:0:204:0",
            "gz:gzip:gzipped http response!",
            "ka:false:true:true",
            "err:ECONNREFUSED",
        ].joined(separator: "|")

        let actualNormal = try evalModuleSummary(source: src, gcStress: false)
        #expect(actualNormal == expected)
        let actualStress = try evalModuleSummary(source: src, gcStress: true)
        #expect(actualStress == expected)
    }

    @Test("node:http Server closes the socket after the last response, also when the client keeps its side open (normal + gcStress)")
    func testHTTPServerCloseWithOpenClient() throws {
        // An HTTP client with a connection pool (libcurl) does not answer the FIN of the server. The
        // server must not wait for that client, or close() never completes.
        let src = """
        import http from "node:http";
        import net from "node:net";
        const log = [];
        const run = (requestText, closeInHandler) => new Promise((resolve) => {
            let sock, timer, text = "", left = 2;
            const finish = () => { clearTimeout(timer); sock.destroy(); resolve(); };
            const step = (what) => { log.push(what); if (--left === 0) finish(); };
            const server = http.createServer((req, res) => {
                res.end("body");
                if (closeInHandler) server.close(() => step("closed"));
            });
            timer = setTimeout(() => { log.push("timeout"); finish(); }, 20000);
            server.listen(0, "127.0.0.1", () => {
                sock = new net.Socket({ allowHalfOpen: true });
                sock.on("data", (c) => { text += c; });
                sock.on("error", (e) => log.push("error:" + e.code));
                sock.on("end", () => {
                    step("end:" + (text.endsWith("body") || text.startsWith("HTTP/1.1 400")));
                    if (!closeInHandler) server.close(() => step("closed"));
                });
                sock.connect(server.address().port, "127.0.0.1", () => sock.write(requestText));
            });
        });
        await run("GET / HTTP/1.1\\r\\nHost: a\\r\\nConnection: close\\r\\n\\r\\n", false);
        await run("GET / HTTP/1.0\\r\\nHost: a\\r\\n\\r\\n", false);
        await run("BAD\\r\\n\\r\\n", false);
        // close() runs before the server finished the exchange, so the socket is not idle yet.
        await run("GET / HTTP/1.0\\r\\nHost: a\\r\\nConnection: keep-alive\\r\\n\\r\\n", true);
        export const summary = log.sort().join("|");
        """
        let expected = "closed|closed|closed|closed|end:true|end:true|end:true|end:true"
        for gcStress in [false, true] {
            let got = try evalModuleSummary(source: src, gcStress: gcStress)
            #expect(got == expected)
        }
    }

    @Test("util.format %i prints numbers above the Int64 range")
    func testUtilFormatLargeInteger() throws {
        let src = """
        import util from "node:util";
        export const summary = util.format("%i|%i|%i|%i", 903890466432176768, 2 ** 63, -(2 ** 64), -12.7);
        """
        #expect(try evalModuleSummary(source: src) == "903890466432176800|9223372036854776000|-18446744073709552000|-12")
    }

    @Test("ChamoisNode AOT UBSan parity and .chsnap snapshot save/restore round-trip")
    func testNodeAOTUBSanAndSnapshotRoundTrip() throws {
        // 1. AOT UBSan with global Buffer & process
        let aotScript = """
        (function() {
            const b = Buffer.from("chamois-aot", "utf8");
            const sub = b.subarray(0, 7);
            const cat = Buffer.concat([sub, Buffer.from("!")]);
            return cat.toString("utf8") + ":" + cat.length + ":" + Buffer.isBuffer(cat) + ":" + (typeof process.cwd());
        })();
        """
        do {
            let vm = JSVM()
            try vm.installNodeBuiltins()
            let (res, lib) = try vm.evaluateAOT(aotScript, ubsan: true)
            #expect(vm.readString(res) == "chamois!:8:true:string")
            withExtendedLifetime(lib) {}
        }

        // 2. .chsnap snapshot save & restore with NodeBuiltins.makeSnapshotHostBinder()
        let vm1 = JSVM()
        let loader1 = JSModuleLoader()
        loader1.attachDynamicImport(to: vm1)
        try vm1.installNodeBuiltins(loader: loader1, options: NodeBuiltinsOptions(argv: ["chamois", "snap.mjs"], env: ["SNAP": "ok"]))
        _ = try vm1.evaluateModule("""
        import path from "node:path";
        import { createHash } from "node:crypto";
        import EventEmitter from "node:events";
        import assert from "node:assert/strict";
        import qs from "node:querystring";
        import { StringDecoder } from "node:string_decoder";
        import { parseArgs, stripVTControlCharacters, styleText } from "node:util";
        import { createRequire, isBuiltin } from "node:module";
        import zlib from "node:zlib";
        import { Readable, Transform } from "node:stream";
        import net from "node:net";
        import http from "node:http";
        import wt from "node:worker_threads";

        const ee = new EventEmitter();
        let count = 0;
        ee.on("bump", (n) => { count += n; });
        ee.emit("bump", 5);
        const req = createRequire("/snap/entry.mjs");

        globalThis.afterRestore = function(input) {
            ee.emit("bump", 3);
            assert.strictEqual(isBuiltin("node:assert"), true);
            assert.strictEqual(isBuiltin("node:zlib"), true);
            assert.strictEqual(isBuiltin("node:stream"), true);
            assert.strictEqual(isBuiltin("node:net"), true);
            assert.strictEqual(isBuiltin("node:http"), true);
            assert.strictEqual(isBuiltin("node:worker_threads"), true);
            assert.strictEqual(net.isIP("127.0.0.1"), 4);
            assert.strictEqual(http.STATUS_CODES[200], "OK");
            assert.strictEqual(wt.isMainThread, true);
            assert.strictEqual(wt.threadId, 0);
            const ch = new wt.MessageChannel();
            ch.port1.postMessage("snap-port");
            const gotPort = wt.receiveMessageOnPort(ch.port2);
            assert.strictEqual(gotPort.message, "snap-port");
            ch.port1.close();
            ch.port2.close();
            const r = new Readable({ read() {} });
            r.push(input);
            r.push(null);
            const h = createHash("sha256").update(r.read()).digest("hex").slice(0, 8);
            const dec = new StringDecoder("utf8");
            const s = dec.write(Buffer.from(input)) + dec.end();
            const q = qs.parse("k=" + s).k;
            const pa = parseArgs({ args: ["--tag", q], options: { tag: { type: "string" } } });
            const clean = stripVTControlCharacters(styleText("red", pa.values.tag, { validateStream: false }));
            const zRt = zlib.gunzipSync(zlib.gzipSync(clean)).toString("utf8");
            const p = req("node:path");
            return p.posix.join("/snap", zRt) + ":" + h + ":" + count + ":" + process.env.SNAP + ":" + (process.memoryUsage().heapTotal > 0);
        };
        """, virtualPath: "/snap/entry.mjs", loader: loader1)
        loader1.clearCache(on: vm1)

        let snapBytes = try vm1.serializeSnapshot()
        let binder = NodeBuiltins.makeSnapshotHostBinder()
        let vm2 = try JSVM(snapshotData: snapBytes, options: SnapshotLoadOptions(verifyChecksum: true, hostBinder: binder))
        try vm2.installNodeBuiltins()
        let out = try vm2.evaluate("globalThis.afterRestore('abc')")
        #expect(vm2.readString(out) == "/snap/abc:ba7816bf:8:ok:true")
    }
}
