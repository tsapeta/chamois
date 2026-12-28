import Chamois
@testable import ChamoisVM
import Testing

// AOT code writes the registers of a function to its frame before a GC can run. It must write only the registers that
// are live there: the C variable of a dead register can hold a pointer from before an earlier GC, and a GC that follows
// the pointer changes other cells (`LLP 0002#c-rooting-and-initialization`).
//
// Each program makes an object that is dead soon, fills the nursery with strings of spaces, and then runs code that
// writes registers in one of the special ways. An old pointer nearly always points into such a string, and a GC that
// follows it changes the string. The runs use many nursery sizes, because the wrong write needs a GC at one exact place.
// The expected strings come from Node.js.
private let helpers = #"""
    const texts = [], errors = []; let made = 0;
    const fill = (n) => { for (let i = 0; i < n; i++) { texts[made % 24] = " ".repeat(40 + (made * 37) % 360); made++; } return n; };
    const intact = (what) => { for (const t of texts) if (t.trim() !== "" && errors.length < 5) errors.push(what + made); };
    const make = (v) => ({ v, name: "n" + v });
    """#

private let programs: [(name: String, source: String, expected: String)] = [
    ("caught exceptions", #"""
        function caught(n) {
          const first = make(n); let total = first.v + first.name.length;
          for (let i = 0; i < n; i++) { total += fill(3); try { total += missing(i); } catch (e) { total += e.name.length; } }
          const second = [first.name, make(n)]; total += second[1].v;
          for (let i = 0; i < n; i++) { total += fill(2); try { total += null.x; } catch (e) { total += 1; } intact("catch"); }
          return total;
        }
        let sum = 0; for (let k = 0; k < 40; k++) { sum += caught(k); intact("after"); }
        errors.join() + "|" + sum;
        """#, "|17270"),
    ("reads of a variable before its declaration", #"""
        function early(i) {
          const a = make(i); let s = a.v + a.name.length;
          const b = [make(s), a]; s += b[0].v + fill(4 + i % 5);
          const get = () => late;
          if (i % 4 !== 3) s += late;
          let late = s + 1;
          return s + get();
        }
        let sum = 0; for (let i = 0; i < 1200; i++) { try { sum += early(i); } catch (e) { sum += e.name.length; } intact("tdz"); fill(1); intact("later"); }
        errors.join() + "|" + sum;
        """#, "|742592"),
    ("loops that allocate", #"""
        var acc = 0;
        function step(i, n) {
          const t = make(i); let s = t.v + t.name.length + fill(1 + i % 6);
          for (let k = 0; k < n; k++) { const o = { a: k, b: k + 1 }; acc = acc + o.a * 0.1 + o.b; }
          const w = make(s); s += w.v + fill(3);
          for (let k = 0; k < n; k++) { const o = { a: k, b: k + 1 }; acc = acc + o.a * 0.1 + o.b; }
          return s;
        }
        let sum = 0; for (let i = 0; i < 1500; i++) { sum += step(i, 3 + i % 5); intact("loop"); fill(1); intact("later"); }
        errors.join() + "|" + sum + " " + acc.toFixed(3);
        """#, "|2276280 51300.000"),
    ("result objects of small functions", #"""
        function vNum(min, max) { return (v, path) => { if (typeof v !== "number" || v < min || v > max) return { ok: false, path }; return { ok: true, value: v }; }; }
        function vAny() { return (v, path) => { if (v === null) return { ok: false, path }; return { ok: true, value: v }; }; }
        const shape = { a: vNum(0, 1e9), b: vAny(), c: vNum(0, 5), d: vAny() }, keys = Object.keys(shape);
        function check(v, path, i) {
          const t = make(i); let s = t.v + t.name.length + fill(3 + i % 6);
          const out = {};
          for (let k = 0; k < keys.length; k++) { const key = keys[k]; const r = shape[key](v[key], path + "." + key); if (!r.ok) return r; out[key] = r.value; }
          const u = make(s); s += u.v + fill(3);
          for (let k = 0; k < keys.length; k++) { const key = keys[k]; const r = shape[key](v[key], path + "." + key); if (!r.ok) return r; out[key] = r.value; }
          return { ok: true, value: s + out.a };
        }
        let sum = 0; for (let i = 0; i < 1500; i++) { const r = check({ a: i, b: "b" + i, c: i % 7, d: [i] }, "p" + i, i); sum += r.ok ? r.value : r.path.length; intact("sunk"); fill(1); intact("later"); }
        errors.join() + "|" + sum;
        """#, "|2920594"),
    ("small objects with numbers", #"""
        function Pt(x, y) { this.x = x; this.y = y; }
        Pt.prototype.plus = function (o) { return new Pt(this.x + o.x, this.y + o.y); };
        Pt.prototype.times = function (k) { return new Pt(this.x * k, this.y * k); };
        const seen = [];
        function sink(o) { seen[0] = o; return o.x; }
        function vectors(i, a, b) {
          const t = make(i); let s = t.v + t.name.length + fill(1 + i % 6);
          const c = a.plus(b), d = c.times(2);
          s += d.x + c.y;
          const e = c.plus(d);
          s += sink(e) + fill(i % 3);
          const u = make(i + 1); s += u.v + fill(2);
          let f = a.times(3);
          for (let k = 0; k < 3; k++) f = f.plus(b);
          if (i % 3 === 0) s += sink(f);
          return s + f.x + f.y;
        }
        let sum = 0; const va = new Pt(1.5, 2), vb = new Pt(3, 4.25);
        for (let i = 0; i < 1500; i++) { sum += vectors(i, va, vb); intact("sra"); fill(1); intact("later"); }
        errors.join() + "|" + sum;
        """#, "|2364390"),
]

@Suite("Registers of AOT Code in a GC")
struct AOTRegisterRootTests {
    @Test("a GC does not follow the old pointers of dead registers", arguments: programs.map(\.name))
    func deadRegistersAreNoRoots(name: String) throws {
        let program = programs.first { $0.name == name }!
        let bytecode = try JSCompiler.compile(helpers + "\n" + program.source, moduleName: "registers.js")
        let library = try ClangAOTDriver.compileAndLoad(bytecode, ubsan: true)
        defer { withExtendedLifetime(library) {} }
        for useAOT in [false, true] {
            for nurseryBytes in Array(stride(from: 4096, through: 8192, by: useAOT ? 128 : 1024)) + [2 * 1024 * 1024] {
                for gcStress in [false, true] where !gcStress || nurseryBytes == 8192 {
                    let vm = JSVM(nurseryBytes: nurseryBytes, oldSemiSpaceBytes: 8 * 1024 * 1024)
                    vm.heap.gcStress = gcStress
                    let loaded = try vm.loadModule(bytecode, sourceURL: "registers.js")
                    if useAOT { try vm.registerAOTModule(library.modulePointer, for: loaded) }
                    let result = vm.readString(try vm.run(loaded))
                    #expect(result == program.expected, "AOT: \(useAOT), nursery: \(nurseryBytes), GC stress: \(gcStress)")
                }
            }
        }
    }
}
