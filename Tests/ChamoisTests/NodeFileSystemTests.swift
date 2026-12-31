#if !os(Windows)
@_spi(ChamoisInternal) import ChamoisCore
import Chamois
import ChamoisNode
import ChamoisVM
import Testing

// `node:fs` with files of all kinds: options, results, and the texts and properties of errors. `$D` in the results is a
// temporary directory, which the test puts in the constant `dir`. The expected string comes from Node.js.
private let fileSystemScript = #"""
    import fs from "node:fs";
    import { pathToFileURL, fileURLToPath } from "node:url";
    const out = [];
    const show = (e) => [e.name, e.message, e.code, e.errno < 0 ? "negative" : e.errno, e.syscall, e.path, e.dest].join(", ");
    const t = (name, f) => { let r; try { r = f(); } catch (e) { r = "throws " + show(e); } out.push(name + ": " + String(r).split(dir).join("$D")); };
    const p = (name) => dir + "/" + name;
    const text = (name) => fs.readFileSync(p(name), "utf8");
    const mode = (name) => (fs.statSync(p(name)).mode & 0o777).toString(8);

    t("mkdir parents", () => fs.mkdirSync(p("a/b/c"), { recursive: true }));
    t("mkdir parents again", () => fs.mkdirSync(p("a/b/c"), { recursive: true }));
    t("mkdir exists", () => fs.mkdirSync(p("a")));
    t("mkdir no parent", () => fs.mkdirSync(p("q/w")));
    t("mkdir mode", () => { fs.mkdirSync(p("m"), 0o700); fs.mkdirSync(p("m2"), { mode: 0o750 }); return mode("m") + " " + mode("m2"); });
    fs.writeFileSync(p("f"), "one");
    t("flag a", () => { fs.writeFileSync(p("f"), "two", { flag: "a" }); return text("f"); });
    t("flag w", () => { fs.writeFileSync(p("f"), "3", { flag: "w" }); return text("f"); });
    t("flag wx", () => fs.writeFileSync(p("f"), "x", { flag: "wx" }));
    t("flag ax", () => fs.appendFileSync(p("f"), "x", { flag: "ax" }));
    t("append", () => { fs.appendFileSync(p("h"), "x"); fs.appendFileSync(p("h"), "é"); return text("h"); });
    t("mode", () => { fs.writeFileSync(p("private"), "", { mode: 0o600 }); return mode("private"); });
    t("encodings", () => { fs.writeFileSync(p("e"), "00ff10", "hex"); return fs.readFileSync(p("e")).toString("base64") + fs.readFileSync(p("e"), "latin1").length; });
    t("read directory", () => fs.readFileSync(p("a")));
    t("read missing", () => fs.readFileSync(p("no")));
    t("write directory", () => fs.writeFileSync(p("a"), "x"));
    t("write missing directory", () => fs.writeFileSync(p("no/x"), "x"));
    t("append missing directory", () => fs.appendFileSync(p("no/x"), "x"));
    t("unlink missing", () => fs.unlinkSync(p("no")));
    t("rmdir full", () => fs.rmdirSync(p("a")));
    t("rmdir file", () => fs.rmdirSync(p("f")));
    t("rmdir missing", () => fs.rmdirSync(p("no")));
    t("rename missing", () => fs.renameSync(p("no"), p("x")));
    t("copy missing", () => fs.copyFileSync(p("no"), p("x")));
    t("copy exclusive", () => fs.copyFileSync(p("f"), p("h"), fs.constants.COPYFILE_EXCL));
    t("copy", () => { fs.copyFileSync(p("private"), p("copy")); fs.copyFileSync(p("f"), p("copy")); return text("copy") + mode("copy"); });
    t("rm directory", () => { try { fs.rmSync(p("a")); } catch (e) { return [e.message, e.code, e.syscall, e.path].join(", "); } });
    t("rm missing", () => fs.rmSync(p("no")));
    t("rm missing force", () => fs.rmSync(p("no"), { force: true }));
    t("access missing", () => fs.accessSync(p("no")));
    t("access execute", () => fs.accessSync(p("f"), fs.constants.X_OK));
    t("access read write", () => fs.accessSync(p("f"), fs.constants.R_OK | fs.constants.W_OK));
    t("readdir missing", () => fs.readdirSync(p("no")));
    t("readdir file", () => fs.readdirSync(p("f")));
    t("readdir", () => fs.readdirSync(dir).join() + " " + fs.readdirSync(dir, { withFileTypes: true }).filter((d) => d.isDirectory()).map((d) => d.name));
    t("rename over a file", () => { fs.renameSync(p("h"), p("f")); return text("f") + fs.existsSync(p("h")); });
    t("rename directory", () => { fs.renameSync(p("a"), p("a2")); return fs.readdirSync(p("a2")).join(); });
    t("symlink", () => { fs.symlinkSync("a2", p("link")); return fs.readlinkSync(p("link")) + fs.statSync(p("link")).isDirectory() + fs.lstatSync(p("link")).isSymbolicLink() + fs.realpathSync(p("link/b")); });
    t("symlink exists", () => fs.symlinkSync("a2", p("link")));
    t("realpath missing", () => fs.realpathSync(p("no/x/y")));
    t("stat missing", () => fs.statSync(p("no")));
    t("stat missing without error", () => fs.statSync(p("no"), { throwIfNoEntry: false }));
    t("cp", () => { fs.writeFileSync(p("a2/b/k"), "k"); fs.cpSync(p("a2"), p("b2"), { recursive: true }); return text("b2/b/k"); });
    t("truncate", () => { fs.truncateSync(p("f"), 1); return fs.statSync(p("f")).size; });
    t("rm link", () => { fs.rmSync(p("link")); return fs.existsSync(p("a2")); });
    t("rm recursive", () => { fs.rmSync(p("b2"), { recursive: true }); return fs.existsSync(p("b2")); });
    t("mkdtemp missing directory", () => fs.mkdtempSync(p("no/x")).length);
    t("file URL", () => { const url = pathToFileURL(p("é #?%.txt")); fs.writeFileSync(url, "u"); return url.href + " " + text("é #?%.txt") + fs.existsSync(url) + fileURLToPath(url); });
    await fs.promises.readFile(p("no")).catch((e) => out.push("promise: " + show(e).split(dir).join("$D")));
    await new Promise((resolve) => fs.readFile(p("no"), (e) => { out.push("callback: " + show(e).split(dir).join("$D")); resolve(); }));
    export const summary = out.join("\n");
    """#

private let fileSystemExpected = #"""
    mkdir parents: $D/a
    mkdir parents again: undefined
    mkdir exists: throws Error, EEXIST: file already exists, mkdir '$D/a', EEXIST, negative, mkdir, $D/a, 
    mkdir no parent: throws Error, ENOENT: no such file or directory, mkdir '$D/q/w', ENOENT, negative, mkdir, $D/q/w, 
    mkdir mode: 700 750
    flag a: onetwo
    flag w: 3
    flag wx: throws Error, EEXIST: file already exists, open '$D/f', EEXIST, negative, open, $D/f, 
    flag ax: throws Error, EEXIST: file already exists, open '$D/f', EEXIST, negative, open, $D/f, 
    append: xé
    mode: 600
    encodings: AP8Q3
    read directory: throws Error, EISDIR: illegal operation on a directory, read, EISDIR, negative, read, , 
    read missing: throws Error, ENOENT: no such file or directory, open '$D/no', ENOENT, negative, open, $D/no, 
    write directory: throws Error, EISDIR: illegal operation on a directory, open '$D/a', EISDIR, negative, open, $D/a, 
    write missing directory: throws Error, ENOENT: no such file or directory, open '$D/no/x', ENOENT, negative, open, $D/no/x, 
    append missing directory: throws Error, ENOENT: no such file or directory, open '$D/no/x', ENOENT, negative, open, $D/no/x, 
    unlink missing: throws Error, ENOENT: no such file or directory, unlink '$D/no', ENOENT, negative, unlink, $D/no, 
    rmdir full: throws Error, ENOTEMPTY: directory not empty, rmdir '$D/a', ENOTEMPTY, negative, rmdir, $D/a, 
    rmdir file: throws Error, ENOTDIR: not a directory, rmdir '$D/f', ENOTDIR, negative, rmdir, $D/f, 
    rmdir missing: throws Error, ENOENT: no such file or directory, rmdir '$D/no', ENOENT, negative, rmdir, $D/no, 
    rename missing: throws Error, ENOENT: no such file or directory, rename '$D/no' -> '$D/x', ENOENT, negative, rename, $D/no, $D/x
    copy missing: throws Error, ENOENT: no such file or directory, copyfile '$D/no' -> '$D/x', ENOENT, negative, copyfile, $D/no, $D/x
    copy exclusive: throws Error, EEXIST: file already exists, copyfile '$D/f' -> '$D/h', EEXIST, negative, copyfile, $D/f, $D/h
    copy: 3644
    rm directory: Path is a directory: rm returned EISDIR (is a directory) $D/a, ERR_FS_EISDIR, rm, $D/a
    rm missing: throws Error, ENOENT: no such file or directory, lstat '$D/no', ENOENT, negative, lstat, $D/no, 
    rm missing force: undefined
    access missing: throws Error, ENOENT: no such file or directory, access '$D/no', ENOENT, negative, access, $D/no, 
    access execute: throws Error, EACCES: permission denied, access '$D/f', EACCES, negative, access, $D/f, 
    access read write: undefined
    readdir missing: throws Error, ENOENT: no such file or directory, scandir '$D/no', ENOENT, negative, scandir, $D/no, 
    readdir file: throws Error, ENOTDIR: not a directory, scandir '$D/f', ENOTDIR, negative, scandir, $D/f, 
    readdir: a,copy,e,f,h,m,m2,private a,m,m2
    rename over a file: xéfalse
    rename directory: b
    symlink: a2truetrue$D/a2/b
    symlink exists: throws Error, EEXIST: file already exists, symlink 'a2' -> '$D/link', EEXIST, negative, symlink, a2, $D/link
    realpath missing: throws Error, ENOENT: no such file or directory, lstat '$D/no', ENOENT, negative, lstat, $D/no, 
    stat missing: throws Error, ENOENT: no such file or directory, stat '$D/no', ENOENT, negative, stat, $D/no, 
    stat missing without error: undefined
    cp: k
    truncate: 1
    rm link: true
    rm recursive: false
    mkdtemp missing directory: throws Error, ENOENT: no such file or directory, mkdtemp '$D/no/xXXXXXX', ENOENT, negative, mkdtemp, $D/no/xXXXXXX, 
    file URL: file://$D/%C3%A9%20%23%3F%25.txt utrue$D/é #?%.txt
    promise: Error, ENOENT: no such file or directory, open '$D/no', ENOENT, negative, open, $D/no, 
    callback: Error, ENOENT: no such file or directory, open '$D/no', ENOENT, negative, open, $D/no, 
    """#

@Suite("Files of Node.js")
struct NodeFileSystemTests {
    @Test("node:fs gives the results and errors of Node.js", arguments: [false, true])
    func matchesNode(gcStress: Bool) throws {
        let directory = try #require(HostPath.realPath(try HostFiles.makeTemporaryDirectory(prefix: "chamois-node-fs-")))
        defer { try? HostFiles.remove(directory) }
        let summary = try nodeModuleSummary(fileSystemScript.replacingText("const out = [];", with: "const dir = \"\(directory)\"; const out = [];"), gcStress: gcStress)
        let difference = textDifference(summary, fileSystemExpected)
        #expect(difference == nil)
    }

    @Test("Brotli data that ends too early is an error", arguments: [false, true])
    func brotli(gcStress: Bool) throws {
        #if canImport(Darwin)
        let summary = try nodeModuleSummary("""
        import zlib from "node:zlib";
        const data = zlib.brotliCompressSync("abc".repeat(100000)), codes = [];
        for (const n of [0, 1, data.length >> 1, data.length - 1]) { try { zlib.brotliDecompressSync(data.subarray(0, n)); codes.push("no error"); } catch (e) { codes.push(e.code); } }
        export const summary = [zlib.brotliDecompressSync(data).length, ...codes].join();
        """, gcStress: gcStress)
        #expect(summary == "300000,ERR_ZLIB_BROTLI,ERR_ZLIB_BROTLI,ERR_ZLIB_BROTLI,ERR_ZLIB_BROTLI")
        #endif
    }

    @Test("A closed server accepts no connections while other threads start child processes")
    func closedServer() throws {
        #if os(macOS) || os(Linux)
        let isDone = ChamoisLock(initialState: false)
        for index in 0..<3 {
            HostThread.start(name: "chamois.test.spawn.\(index)") {
                while !isDone.withLock({ $0 }) { _ = try? HostProcess.run("/bin/sh", ["-c", ":"]) }
            }
        }
        defer { isDone.withLock { $0 = true } }
        let summary = try nodeModuleSummary("""
        import net from "node:net";
        const codes = new Set();
        const start = performance.now();
        for (let i = 0; i < 300; i++) {
            const server = net.createServer(() => {});
            await new Promise((resolve) => server.listen(0, "127.0.0.1", resolve));
            const { port } = server.address();
            await new Promise((resolve) => server.close(resolve));
            codes.add(await new Promise((resolve) => {
                const socket = net.connect({ host: "127.0.0.1", port });
                socket.once("connect", () => { socket.destroy(); resolve("connected"); });
                socket.once("error", (e) => resolve(e.code));
            }));
        }
        export const summary = [...codes].join();
        """, gcStress: false)
        #expect(summary == "ECONNREFUSED")
        #endif
    }
}

/// Runs a module with the Node.js library until its event loop ends. Returns the string that it exports as `summary`.
private func nodeModuleSummary(_ source: String, gcStress: Bool) throws -> String? {
    let vm = JSVM()
    vm.heap.gcStress = gcStress
    let loop = try vm.installWebGlobals()
    let loader = JSModuleLoader()
    try vm.installNodeBuiltins(loader: loader)
    let module = vm.pinRoot(try vm.evaluateModule(source, virtualPath: "/node-test/entry.mjs", loader: loader))
    defer { vm.unpinRoot(module) }
    try vm.setGlobal("module", vm.getRoot(module))
    _ = try vm.evaluate("Promise.resolve(module).then((m) => { globalThis.summary = m.summary; }, (e) => { globalThis.summary = String(e?.stack ?? e); })")
    try loop.drain(on: vm)
    let summary = vm.readString(vm.getGlobal("summary"))
    loader.clearCache(on: vm)
    return summary
}
#endif
