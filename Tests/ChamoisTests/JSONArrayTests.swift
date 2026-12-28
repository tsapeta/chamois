import Chamois
import ChamoisAOT
import ChamoisCompile
import ChamoisCore
import ChamoisVM
import Testing

// `JSON.stringify` of arrays, which the C writer writes directly (`js_write_array_compact`): random trees with
// elements of all kinds, against a second writer in JavaScript, each place in the output buffer, cycles, arrays
// that `toJSON` methods change in the middle, and holes. The expected string comes from Node.js.
private let jsonArrayScript = #"""
    (function () {
    const out = [];
    let a = 123456789, b = 362436069;
    const next = () => { let t = a ^ (a << 11); a = b; b = (b ^ (b >>> 19) ^ t ^ (t >>> 8)) >>> 0; return b; };
    const pick = (n) => next() % n;
    const hashOf = (s) => { let h = 0; for (let i = 0; i < s.length; i++) h = (Math.imul(h, 31) + s.charCodeAt(i)) | 0; return s.length + ":" + h; };
    const t = (name, f) => { let r; try { r = f(); } catch (e) { r = "throws " + e.name; } out.push(name + " => " + r); };
    // A second writer for the same text. It uses JSON.stringify only for one string or one number.
    const model = (v, inArray) => {
      if (v === null) return "null";
      if (typeof v === "object" && typeof v.toJSON === "function") v = v.toJSON("");
      if (v === undefined || typeof v === "function" || typeof v === "symbol") return inArray ? "null" : undefined;
      if (typeof v === "string") return JSON.stringify(v);
      if (typeof v !== "object" || v === null) return typeof v === "number" && !isFinite(v) ? "null" : String(v);
      const parts = [];
      if (Array.isArray(v)) { for (let i = 0; i < v.length; i++) parts.push(model(v[i], true)); return "[" + parts.join(",") + "]"; }
      for (const k of Object.keys(v)) { const s = model(v[k], false); if (s !== undefined) parts.push(JSON.stringify(k) + ":" + s); }
      return "{" + parts.join(",") + "}";
    };
    const chars = ["a", "Z", " ", "7", "\"", "\\", "\n", "\u0001", "\u007f", "é", "漢", "😀", "\ud800", "\udc00", "\u2028"];
    const text = (n, plain) => { let s = ""; for (let i = 0; i < n; i++) s += plain ? String.fromCharCode(97 + pick(26)) : chars[pick(chars.length)]; return s; };
    const base = text(300, true);
    const string = () => {
      switch (pick(6)) {
        case 0: return text(pick(6), true);
        case 1: return text(28 + pick(10), true);
        case 2: return text(pick(12), false);
        case 3: { const at = pick(200); return base.slice(at, at + pick(90)); }
        case 4: return text(20, true) + chars[pick(chars.length)] + text(pick(20), true);
        default: return ["", "id", "active", "x".repeat(32), "y".repeat(33), "z".repeat(31)][pick(6)];
      }
    };
    const number = () => {
      switch (pick(7)) {
        case 0: return pick(10);
        case 1: return pick(4000000000) - 2000000000;
        case 2: return pick(100000) / 100;
        case 3: return -122.5 + pick(1000000) / 1e6;
        case 4: return pick(4000000000) / 4294967296;
        case 5: return [0, -0, NaN, Infinity, -Infinity, 1e21, 1e-7, 536870911, 536870912, -536870912, -536870913, 2 ** 53][pick(12)];
        default: return pick(1000) * 1e6 + 0.5;
      }
    };
    const fn = () => 1, sym = Symbol("s"), day = new Date(86400000);
    const value = (depth) => {
      const k = pick(depth > 5 ? 9 : 14);
      if (k < 3) return number();
      if (k < 6) return string();
      if (k < 8) return [true, false, null, undefined][pick(4)];
      if (k === 8) return [fn, sym, day, null][pick(4)];
      if (k < 12) return list(depth + 1);
      const o = {};
      for (let i = pick(6); i > 0; i--) o[["id", "name", "tags", "x", "y", "a key that is longer than the others"][pick(6)]] = value(depth + 1);
      return o;
    };
    const list = (depth) => {
      const r = [], n = pick(9), kind = pick(8);
      for (let i = 0; i < n; i++) r.push(kind === 0 ? pick(100) : kind === 1 ? pick(100) / 8 + 0.0625 : kind === 2 ? string() : value(depth));
      if (kind === 3) r.length = n + pick(3);
      if (kind === 4 && n > 1) delete r[pick(n)];
      if (kind === 5) r.name = "not an element";
      return r;
    };
    t("random trees", () => {
      let wrong = 0, all = 0;
      for (let i = 0; i < 260; i++) {
        const v = i % 3 ? list(0) : { v: list(0), w: list(1), i };
        const s = JSON.stringify(v);
        if (s !== model(v)) wrong++;
        if (JSON.stringify(JSON.parse(JSON.stringify(v, null, 1))) !== JSON.stringify(JSON.parse(s))) wrong++;
        all = (Math.imul(all, 31) + Number(hashOf(s).split(":")[1])) | 0;
      }
      return wrong + " " + all;
    });
    // Each length of the text before an element, so that each element is once at the end of the buffer.
    t("room", () => {
      const elements = [7, -536870912, 1.5, -122.41942, 1.7976931348623157e308, "", "x".repeat(32), "y".repeat(33), "é".repeat(20), "\n".repeat(32), true, false, null, [], [[]], {}, { id: 1 }, [1.5, 2.5]];
      let wrong = 0, all = 0;
      for (let n = 0; n < 150; n++) {
        const head = base.slice(0, n);
        for (const size of [1, 2]) {
          const v = [head];
          for (let i = 0; i < 36; i++) v.push(elements[(i * size + n) % elements.length]);
          const s = JSON.stringify(v);
          if (s !== model(v)) wrong++;
          all = (all + s.length * (n + 1)) | 0;
        }
      }
      return wrong + " " + all;
    });
    t("lengths", () => {
      const r = [];
      for (const make of [(i) => i, (i) => i + 0.25, (i) => "s" + i, (i) => [i], (i) => ({ i }), () => null, (i) => i % 2 ? i : "m" + i, (i) => [[i / 4]], () => base]) {
        let h = 0;
        for (const n of [0, 1, 2, 3, 7, 8, 9, 63, 64, 65, 500]) {
          const v = Array.from({ length: n }, (_, i) => make(i)), s = JSON.stringify(v);
          if (s !== model(v)) h = NaN;
          h = (h + Number(hashOf(s).split(":")[1])) | 0;
        }
        r.push(h);
      }
      return r.join(" ");
    });
    const nest = (depth, inner, kind) => { let v = inner; for (let i = 0; i < depth; i++) v = kind === 0 ? [v] : kind === 1 ? { v } : i % 2 ? [i, v] : { i, v }; return v; };
    t("cycles", () => {
      const r = [];
      for (let kind = 0; kind < 3; kind++) {
        for (let depth = 0; depth < 14; depth++) {
          for (const inner of [[], {}]) {
            const root = nest(depth, inner, kind);
            const before = JSON.stringify(root);
            const target = [root, inner][pick(2)];
            if (Array.isArray(inner)) inner.push(target); else inner.target = target;
            let e = "none"; try { JSON.stringify(root); } catch (x) { e = x.name; }
            if (Array.isArray(inner)) inner.pop(); else delete inner.target;
            r.push(e === "TypeError" && JSON.stringify(root) === before ? 1 : 0);
          }
        }
      }
      return r.join("");
    });
    t("one object at many places", () => {
      const o = { q: 1 }, l = [o], m = [l, o, l];
      const v = [o, l, m, [o, [l, [m, [o, [l, [m, [o, [l, [m, o], l], o], m]]]]]], { o, l, m }, o];
      return JSON.stringify(v) === model(v) ? hashOf(JSON.stringify(v)) : "different";
    });
    t("deep", () => [7, 8, 9, 31, 32, 33, 63, 64, 65, 300].map((n) => [0, 1, 2].map((k) => { const v = nest(n, [1, "a"], k); return JSON.stringify(v) === model(v) ? JSON.stringify(v).length : -1; }).join(",")).join(" "));
    class M { constructor(f) { this.f = f; } toJSON(k) { const junk = []; for (let i = 0; i < 20; i++) junk.push({ i, s: "x" + i }); return this.f(k); } }
    // Script code changes the array in the middle: the writer reads the next elements again.
    const changes = {
      truncate: (l) => { l.length = 3; }, empty: (l) => { l.length = 0; }, grow: (l) => { for (let i = 0; i < 200; i++) l.push(i); },
      doubles: (l) => { for (let i = 0; i < l.length; i++) l[i] = i + 0.5; }, strings: (l) => { for (let i = 0; i < l.length; i++) l[i] = "s" + i; },
      gap: (l) => { delete l[3]; }, far: (l) => { l[100000] = 1; }, named: (l) => { l.name = 1; },
      getter: (l) => { Object.defineProperty(l, 4, { get: () => "got" }); }, replace: (l) => { l[3] = { n: [1, [2]] }; },
      patch: () => { Array.prototype.toJSON = function () { return "P" + this.length; }; }, nothing: () => {},
    };
    for (const name in changes) {
      t("change " + name, () => {
        const r = [];
        for (const place of [0, 1, 2]) {
          const m = new M((k) => { changes[name](l); return k; }), l = [1, "b", 0, [2], { c: 3 }, 5.5, [[6], 7]];
          l[2] = place === 0 ? m : place === 1 ? [0, m, 8] : { z: [m, 9], y: 1 };
          try { r.push(JSON.stringify({ l, after: [1, 2] })); } catch (e) { r.push(e.name); } finally { delete Array.prototype.toJSON; }
        }
        return r.join(" ");
      });
    }
    t("throws in the middle", () => { const l = [1, [2, new M(() => { throw new RangeError("r"); })], 3]; const r = []; for (let i = 0; i < 3; i++) try { JSON.stringify(l); } catch (e) { r.push(e.message); } return r.join() + JSON.stringify([1, [2], 3]); });
    t("numbers", () => JSON.stringify([536870911, 536870912, -536870912, -536870913, 4294967296, -0, 0, 1e21, 1e-7, 123456.789, 99999999.999999, 1e8 + 0.5]));
    t("subclass and null prototype", () => { class L extends Array {} const p = Object.setPrototypeOf([1, [2]], null); return JSON.stringify([L.of(1, "a", [2]), p, new Array(3), Array(2).fill([])]); });
    t("frozen", () => JSON.stringify([Object.freeze([1, 2.5]), Object.seal(["a", [1]]), Object.freeze([1.5, 2.5])]));
    t("results of builtins", () => JSON.stringify(["a,b".split(","), "a1b2".match(/\d/g), "xay".match(/a/), [3, 1, 2].sort(), [1, 2, 3].map((x) => x / 2), Object.entries({ a: [1] }), [..."é😀"], Array.from(new Float64Array([1, 2.5]))]));
    t("holes and the prototype", () => { Array.prototype[1] = "p"; try { return JSON.stringify([[1, , 3], [1.5, , 3.5], new Array(2)]); } finally { delete Array.prototype[1]; } });
    return out.join("\n");
    })()
    """#

private let jsonArrayExpected = #"""
    random trees => 0 -1384027822
    room => 0 14214800
    lengths => 1790260192 839535434 675688706 -6087448 -1952987276 -215028748 -966422406 238850643 2077780532
    cycles => 111111111111111111111111111111111111111111111111111111111111111111111111111111111111
    one object at many places => 337:1723875178
    deep => 21,49,67 23,55,71 25,61,83 69,193,280 71,199,285 73,205,298 133,385,568 135,391,573 137,397,586 607,1807,2897
    change truncate => {"l":[1,"b","2",null,null,null,null],"after":[1,2]} {"l":[1,"b",[0,"1",8],null,null,null,null],"after":[1,2]} {"l":[1,"b",{"z":["0",9],"y":1},null,null,null,null],"after":[1,2]}
    change empty => {"l":[1,"b","2",null,null,null,null],"after":[1,2]} {"l":[1,"b",[0,"1",8],null,null,null,null],"after":[1,2]} {"l":[1,"b",{"z":["0",9],"y":1},null,null,null,null],"after":[1,2]}
    change grow => {"l":[1,"b","2",[2],{"c":3},5.5,[[6],7]],"after":[1,2]} {"l":[1,"b",[0,"1",8],[2],{"c":3},5.5,[[6],7]],"after":[1,2]} {"l":[1,"b",{"z":["0",9],"y":1},[2],{"c":3},5.5,[[6],7]],"after":[1,2]}
    change doubles => {"l":[1,"b","2",3.5,4.5,5.5,6.5],"after":[1,2]} {"l":[1,"b",[0,"1",8],3.5,4.5,5.5,6.5],"after":[1,2]} {"l":[1,"b",{"z":["0",9],"y":1},3.5,4.5,5.5,6.5],"after":[1,2]}
    change strings => {"l":[1,"b","2","s3","s4","s5","s6"],"after":[1,2]} {"l":[1,"b",[0,"1",8],"s3","s4","s5","s6"],"after":[1,2]} {"l":[1,"b",{"z":["0",9],"y":1},"s3","s4","s5","s6"],"after":[1,2]}
    change gap => {"l":[1,"b","2",null,{"c":3},5.5,[[6],7]],"after":[1,2]} {"l":[1,"b",[0,"1",8],null,{"c":3},5.5,[[6],7]],"after":[1,2]} {"l":[1,"b",{"z":["0",9],"y":1},null,{"c":3},5.5,[[6],7]],"after":[1,2]}
    change far => {"l":[1,"b","2",[2],{"c":3},5.5,[[6],7]],"after":[1,2]} {"l":[1,"b",[0,"1",8],[2],{"c":3},5.5,[[6],7]],"after":[1,2]} {"l":[1,"b",{"z":["0",9],"y":1},[2],{"c":3},5.5,[[6],7]],"after":[1,2]}
    change named => {"l":[1,"b","2",[2],{"c":3},5.5,[[6],7]],"after":[1,2]} {"l":[1,"b",[0,"1",8],[2],{"c":3},5.5,[[6],7]],"after":[1,2]} {"l":[1,"b",{"z":["0",9],"y":1},[2],{"c":3},5.5,[[6],7]],"after":[1,2]}
    change getter => {"l":[1,"b","2",[2],"got",5.5,[[6],7]],"after":[1,2]} {"l":[1,"b",[0,"1",8],[2],"got",5.5,[[6],7]],"after":[1,2]} {"l":[1,"b",{"z":["0",9],"y":1},[2],"got",5.5,[[6],7]],"after":[1,2]}
    change replace => {"l":[1,"b","2",{"n":[1,[2]]},{"c":3},5.5,[[6],7]],"after":[1,2]} {"l":[1,"b",[0,"1",8],{"n":[1,[2]]},{"c":3},5.5,[[6],7]],"after":[1,2]} {"l":[1,"b",{"z":["0",9],"y":1},{"n":[1,[2]]},{"c":3},5.5,[[6],7]],"after":[1,2]}
    change patch => {"l":[1,"b","2","P1",{"c":3},5.5,"P2"],"after":"P2"} {"l":[1,"b",[0,"1",8],"P1",{"c":3},5.5,"P2"],"after":"P2"} {"l":[1,"b",{"z":["0",9],"y":1},"P1",{"c":3},5.5,"P2"],"after":"P2"}
    change nothing => {"l":[1,"b","2",[2],{"c":3},5.5,[[6],7]],"after":[1,2]} {"l":[1,"b",[0,"1",8],[2],{"c":3},5.5,[[6],7]],"after":[1,2]} {"l":[1,"b",{"z":["0",9],"y":1},[2],{"c":3},5.5,[[6],7]],"after":[1,2]}
    throws in the middle => r,r,r[1,[2],3]
    numbers => [536870911,536870912,-536870912,-536870913,4294967296,0,0,1e+21,1e-7,123456.789,99999999.999999,100000000.5]
    subclass and null prototype => [[1,"a",[2]],[1,[2]],[null,null,null],[[],[]]]
    frozen => [[1,2.5],["a",[1]],[1.5,2.5]]
    results of builtins => [["a","b"],["1","2"],["a"],[1,2,3],[0.5,1,1.5],[["a",[1]]],["é","😀"],[1,2.5]]
    holes and the prototype => [[1,"p",3],[1.5,"p",3.5],[null,"p"]]
    """#

@Suite("JSON Arrays")
struct JSONArrayTests {
    @Test("JSON.stringify of arrays matches Node.js (interpreter, mapped image, JIT, AOT with UBSan, GC stress)")
    func matchesNode() throws {
        let bytecode = try JSCompiler.compile(jsonArrayScript, moduleName: "jsonarrays.js")
        let aotLib = try ClangAOTDriver.compileAndLoad(bytecode, ubsan: true)
        defer { withExtendedLifetime(aotLib) {} }
        let image = bytecode.serialized()
        for mode in ["interpreter", "mapped image", "JIT", "AOT"] {
            for (nurseryBytes, gcStress) in [(2 * 1024 * 1024, false), (4096, false), (32_768, true)] {
                let vm = JSVM(nurseryBytes: nurseryBytes, oldSemiSpaceBytes: 8 * 1024 * 1024)
                vm.jitEnabled = mode == "JIT"
                vm.heap.gcStress = gcStress
                let loaded = mode == "mapped image"
                    ? try vm.loadMappedModule(image.withUnsafeBytes { try MappedBytecodeImage(copying: $0, verifyChecksum: true) }, sourceURL: "jsonarrays.js")
                    : try vm.loadModule(bytecode, sourceURL: "jsonarrays.js")
                if mode == "AOT" { try vm.registerAOTModule(aotLib.modulePointer, for: loaded) }
                let difference = textDifference(vm.readString(try vm.run(loaded)), jsonArrayExpected)
                #expect(difference == nil, "\(mode), nursery: \(nurseryBytes), GC stress: \(gcStress)")
            }
        }
    }
}
