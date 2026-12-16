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
        let loader = JSModuleLoader()
        loader.attachDynamicImport(to: vm)
        try vm.installNodeBuiltins(loader: loader, options: options)
        let res = try vm.evaluateModule(source, virtualPath: "/node-test/entry.mjs", loader: loader)
        let resPin = vm.pinRoot(res)
        defer { vm.unpinRoot(resPin) }

        var resultStr: String? = nil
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
                    throw vm.throwJSValue(args[0])
                }, name: "", length: 1)
                let rPin = vm.pinRoot(onR)
                defer { vm.unpinRoot(rPin) }
                _ = try vm.call(vm.getRoot(thenPin), thisVal: vm.getRoot(resPin), args: [vm.getRoot(fPin), vm.getRoot(rPin)])
            } else {
                let s = try vm.getPropertyThrowing(cur, atomId: vm.internAtom("summary"))
                resultStr = vm.readString(s)
            }
        }
        try vm.drainMicrotasks()
        loader.clearCache(on: vm)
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

    @Test("Sandboxed NodeBuiltins preset blocks node:fs and node:os while allowing pure modules")
    func testSandboxedNodeBuiltins() throws {
        let pureSrc = """
        import path from "node:path";
        import { createHash } from "node:crypto";
        export const summary = path.posix.join("a", "b") + ":" + createHash("sha1").update("hi").digest("hex");
        """
        let res = try evalModuleSummary(source: pureSrc, options: .sandboxed)
        #expect(res == "a/b:c22b5f9178342609428d6f51b2c5af4c0bde6a42")

        // Attempting to import node:fs in sandboxed mode must throw
        let fsSrc = """
        import fs from "node:fs";
        export const summary = String(typeof fs);
        """
        #expect(throws: Error.self) {
            _ = try evalModuleSummary(source: fsSrc, options: .sandboxed)
        }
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

        const ee = new EventEmitter();
        let count = 0;
        ee.on("bump", (n) => { count += n; });
        ee.emit("bump", 5);

        globalThis.afterRestore = function(input) {
            ee.emit("bump", 3);
            const h = createHash("sha256").update(Buffer.from(input, "utf8")).digest("hex").slice(0, 8);
            return path.posix.join("/snap", input) + ":" + h + ":" + count + ":" + process.env.SNAP;
        };
        """, virtualPath: "/snap/entry.mjs", loader: loader1)
        loader1.clearCache(on: vm1)

        let snapBytes = try vm1.serializeSnapshot()
        let binder = NodeBuiltins.makeSnapshotHostBinder()
        let vm2 = try JSVM(snapshotData: snapBytes, options: SnapshotLoadOptions(verifyChecksum: true, hostBinder: binder))
        let out = try vm2.evaluate("globalThis.afterRestore('abc')")
        #expect(vm2.readString(out) == "/snap/abc:ba7816bf:8:ok")
    }
}
