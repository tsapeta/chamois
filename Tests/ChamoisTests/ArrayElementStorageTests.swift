import CChamoisABI
import Chamois
import Testing

// Arrays with an expando object (named properties, accessors, read-only elements, `match` results) and
// arrays that are frozen, sealed, or not extensible (`LLP 0001#array-element-storage`): all ways to
// read an array must give the same elements after each operation. The named properties of these arrays
// use the caches of the VM. The expected string comes from Node.js.
private let arrayElementStorageScript = #"""
    (() => {
      const out = [];
      let bad = 0;
      // Slow runs set STEP and do each STEP-th case only.
      const step = globalThis.STEP ?? 1;
      let caseNo = 0;
      const show = (v) => typeof v === "string" ? JSON.stringify(v) : Object.is(v, -0) ? "-0" : v && typeof v === "object" && !Array.isArray(v) ? "{}" : String(v);
      // Reads the array in many ways. All ways must agree.
      const readers = [
        (a) => { const r = []; for (let i = 0; i < a.length; i++) r.push(show(a[i])); return r.join(); },
        (a) => { const r = []; for (const x of a) r.push(show(x)); return r.join(); },
        (a) => [...a].map(show).join(),
        (a) => { const r = []; const it = a[Symbol.iterator](); let n; while (!(n = it.next()).done) r.push(show(n.value)); return r.join(); },
        (a) => { const r = []; for (let i = 0; i < a.length; i++) r.push(show(a.at(i))); return r.join(); },
        (a) => Array.from(a, show).join(),
        (a) => ((...r) => r.map(show).join())(...a),
        (a) => ((...r) => r.map(show).join()).apply(null, a),
        (a) => { const r = []; for (const [, x] of a.entries()) r.push(show(x)); return r.join(); },
        (a) => { const [p, q, s, ...t] = a; return [p, q, s].slice(0, a.length).map(show).concat(t.map(show)).join(); },
      ];
      const holeReaders = [
        (a) => { const r = []; a.forEach((x, i) => r.push(i + ":" + show(x))); return r.join(); },
        (a) => { const r = []; a.map((x, i) => { r.push(i + ":" + show(x)); return x; }); return r.join(); },
        (a) => { const r = []; for (let i = 0; i < a.length; i++) if (i in a) r.push(i + ":" + show(a[i])); return r.join(); },
        (a) => Object.keys(a).filter((k) => /^\d+$/.test(k)).map((k) => k + ":" + show(a[k])).join(),
        (a) => Object.entries(a).filter((e) => /^\d+$/.test(e[0])).map((e) => e[0] + ":" + show(e[1])).join(),
        (a) => { const r = []; for (const k in a) if (/^\d+$/.test(k)) r.push(k + ":" + show(a[k])); return r.join(); },
      ];
      const read = (name, a) => {
        const v = readers.map((f) => f(a));
        if (v.some((x) => x !== v[0])) { bad++; out.push(name + " READERS " + v.join(" | ")); }
        const h = holeReaders.map((f) => f(a));
        if (h.slice(1, 3).some((x) => x !== h[0]) || h.slice(4).some((x) => x !== h[3])) { bad++; out.push(name + " HOLES " + h.join(" | ")); }
        const at = Object.getOwnPropertyNames(a).map((k) => { const d = Object.getOwnPropertyDescriptor(a, k); return (d.get || d.set ? "a" : "") + (d.writable ? "w" : "") + (d.enumerable ? "e" : "") + (d.configurable ? "c" : ""); }).join(".");
        return v[0] + "#" + a.length + "#" + at + (a.length && Object.isFrozen(a) ? "F" : "") + (Object.isSealed(a) ? "S" : "") + (Object.isExtensible(a) ? "" : "X");
      };
      const obj = { toString() { return "obj"; } };
      const bases = {
        smi: () => [5, 3, 9, 1],
        dbl: () => [1.5, -0, 2.25, 1e300],
        str: () => ["b", "a", "d", "c"],
        mix: () => [1, "x", 2.5, null],
        big: () => [4294967296, 7, 1.25, "s"],
        empty: () => [],
        hole: () => [1, , 3, , 5],
        match: () => /(\w)(\d)?(\w)/.exec("ab1c"),
      };
      const states = {
        plain: (a) => a,
        named: (a) => { a.foo = 1; return a; },
        symbol: (a) => { a[Symbol.for("q")] = 1; return a; },
        frozen: (a) => Object.freeze(a),
        namedFrozen: (a) => { a.foo = 1; return Object.freeze(a); },
        sealed: (a) => Object.seal(a),
        prevent: (a) => Object.preventExtensions(a),
        getter: (a) => { let n = 40; Object.defineProperty(a, 1, { get() { return n; }, set(v) { n = v; }, enumerable: true, configurable: true }); return a; },
        getterFrozen: (a) => { Object.defineProperty(a, 0, { get() { return 7; }, enumerable: true, configurable: true }); return Object.freeze(a); },
        readonly: (a) => { Object.defineProperty(a, 1, { value: 8.5, writable: false, enumerable: true, configurable: true }); return a; },
        fixed: (a) => { Object.defineProperty(a, 2, { value: 8, writable: true, enumerable: true, configurable: false }); return a; },
        redefined: (a) => { Object.defineProperty(a, 1, { value: 6, writable: true, enumerable: true, configurable: true }); return a; },
        hidden: (a) => { Object.defineProperty(a, 1, { enumerable: false }); return a; },
        far: (a) => { a[5000000] = 1; a.length = 4; return a; },
        fixedLength: (a) => { Object.defineProperty(a, "length", { writable: false }); return a; },
      };
      const ops = {
        none: (a) => 0,
        set: (a) => { a[1] = 77; },
        setD: (a) => { a[1] = 7.75; },
        setS: (a) => { a[2] = "zz"; },
        setO: (a) => { a[0] = obj; },
        strict: (a) => { "use strict"; a[0] = 33; },
        reflect: (a) => Reflect.set(a, "1", 34) + "," + Reflect.set(a, 9, 1),
        inc: (a) => { a[0]++; a[1] += 2; },
        end: (a) => { a[a.length] = 12; },
        gap: (a) => { a[a.length + 3] = 12; },
        push: (a) => a.push(1, 2.5, "p"),
        push1: (a) => { a.push(6); a.push(6.5); a.push(obj); },
        pop: (a) => show(a.pop()),
        shift: (a) => show(a.shift()),
        unshift: (a) => a.unshift("u", 1),
        splice: (a) => a.splice(1, 2, "s1", "s2", "s3").map(show).join(),
        sort: (a) => { a.sort(); },
        sortF: (a) => { a.sort((x, y) => (x > y ? 1 : x < y ? -1 : 0)); },
        reverse: (a) => { a.reverse(); },
        fill: (a) => { a.fill(3, 1); },
        copyWithin: (a) => { a.copyWithin(0, 2); },
        short: (a) => { a.length = 2; },
        shortPush: (a) => { a.length = 1; a.push(8, 9); },
        long: (a) => { a.length = 7; },
        del: (a) => delete a[1],
        delSet: (a) => { delete a[1]; a[1] = 21; },
        delStrict: (a) => { "use strict"; delete a[0]; },
        swap: (a) => { const t = a[0]; a[0] = a[1]; a[1] = t; },
        destr: (a) => { [a[0], a[1]] = [a[1], a[0]]; },
        loop: (a) => { for (let i = 0; i < a.length; i++) a[i] = i * 2; },
        loopD: (a) => { for (let i = 0; i < a.length; i++) a[i] = i * 0.5; },
        define: (a) => { Object.defineProperty(a, 0, { value: 50 }); },
        defineGet: (a) => { Object.defineProperty(a, 0, { get() { return 51; }, configurable: true, enumerable: true }); },
        defineNew: (a) => { Object.defineProperty(a, a.length, { value: 52, writable: true, enumerable: true, configurable: true }); },
        defineBack: (a) => { Object.defineProperty(a, 1, { get() { return 51; }, configurable: true }); Object.defineProperty(a, 1, { value: 53, writable: true, enumerable: true, configurable: true }); a[1]++; delete a[1]; a[1] = 54; },
        assign: (a) => { Object.assign(a, [91, 92]); },
        freeze: (a) => { Object.freeze(a); a[0] = 1; a.length = 0; },
        seal: (a) => { Object.seal(a); a[0] = 1; a[1] = 2.5; a[7] = 1; },
        sealFreeze: (a) => { Object.seal(a); a[0] = 1; Object.freeze(a); a[0] = 2; },
        named: (a) => { a.bar = 1; a[1] = 5; a.push(5.5); },
        concat: (a) => a.concat([1], a).map(show).join(),
        slice: (a) => a.slice(1).map(show).join() + a.slice(-2).length,
        search: (a) => [a.indexOf(9), a.lastIndexOf(3), a.includes(undefined), a.includes("a"), a.indexOf(1.5), a.includes(2.25), a.indexOf(undefined), a.findIndex((x) => x === 7), a.findLast((x) => x === 5)].join(),
        join: (a) => a.join("-") + JSON.stringify(a),
        flat: (a) => [a, [a]].flat(2).map(show).join(),
        reduce: (a) => a.length ? a.reduce((x, y) => show(x) + show(y)) + a.reduceRight((x, y) => show(x) + show(y)) : "",
        filter: (a) => a.filter((x) => x !== 3).map(show).join() + a.some((x) => x === undefined) + a.every((x) => x !== undefined),
        copies: (a) => a.toReversed().map(show) + "/" + a.toSorted().map(show) + "/" + (a.length ? a.with(0, 1.5).map(show) : "") + "/" + a.toSpliced(1, 1, 4).map(show),
        charCodes: (a) => String.fromCharCode(...a) === String.fromCharCode.apply(null, a),
        mapSet: (a) => new Set(a).size + "," + new Map(a.map((x) => [x, 1])).size,
        protoOf: (a) => { const o = Object.create(a); o[0] = 13; o[1] = 14; o[9] = 1; return show(o[0]) + show(o[1]) + show(o[2]) + Object.keys(o); },
        protoStrict: (a) => { "use strict"; const o = Object.create(a); o[0] = 13; o.foo = 2; return show(o[0]) + o.foo; },
      };
      const results = {};
      for (const [bn, base] of Object.entries(bases)) {
        for (const [sn, state] of Object.entries(states)) {
          // An empty array that is not extensible is frozen: V8 does not make its length read-only.
          const isSkipped = (n) => bn === "empty" && /^(seal|sealed|prevent|freeze|sealFreeze)$/.test(n);
          if (isSkipped(sn)) continue;
          const line = [];
          for (const [on, op] of Object.entries(ops)) {
            if (isSkipped(on) || caseNo++ % step) continue;
            let r = "", a;
            try { a = state(base()); r = show(op(a)); } catch (e) { r = e.name; }
            line.push(on + "=" + r + ":" + (a ? read(bn + "." + sn + "." + on, a) : ""));
          }
          results[bn + "." + sn] = line;
        }
      }
      // Named properties of arrays, read many times by the same code, before and after a change.
      const get = (a) => {
        const r = [];
        for (let i = 0; i < 4; i++) {
          r.length = 0;
          r.push(show(a.index), show(a.input), show(a.groups), show(a.raw), show(a.x9), typeof a.map, typeof a.slice, typeof a.nope, a.length, typeof a[Symbol.iterator]);
          const k = i & 1 ? "index" : "map";
          r.push(typeof a[k], a.concat === Array.prototype.concat, a.hasOwnProperty("index"));
          let seq = "";
          try { const [p, q, ...t] = a; seq = show(p) + show(q) + t.length + [...a].length + Math.max(0, ...a.slice(1).map(Number).filter((x) => x > 0)); } catch (e) { seq = e.name; }
          r.push(seq);
        }
        return r.join();
      };
      const change = {
        none: (a) => a,
        index: (a) => { a.index = 70; return a; },
        add: (a) => { a.raw = "raw"; return a; },
        many: (a) => { for (let i = 0; i < 12; i++) a["x" + i] = i; return a; },
        remove: (a) => { delete a.index; return a; },
        getter: (a) => { let n = 0; Object.defineProperty(a, "index", { get() { return this.length + 100; }, configurable: true }); return a; },
        dataAgain: (a) => { Object.defineProperty(a, "index", { get() { return 1; }, configurable: true }); get(a); Object.defineProperty(a, "index", { value: "again" }); return a; },
        ownMap: (a) => { a.map = Array.prototype.map; a.slice = 5; delete a.slice; return a; },
        iterator: (a) => { a[Symbol.iterator] = function* () { yield 1; yield 2; yield 30; }; return a; },
        noIterator: (a) => { a[Symbol.iterator] = undefined; return a; },
        ownIterator: (a) => { a[Symbol.iterator] = a[Symbol.iterator]; delete a[Symbol.iterator]; return a; },
        proto: (a) => { Object.setPrototypeOf(a, { __proto__: Array.prototype, nope: 1, index: 2, slice: (x) => ["9"] }); return a; },
        protoIterator: (a) => { Object.setPrototypeOf(a, { __proto__: Array.prototype, *[Symbol.iterator]() { yield 8; } }); return a; },
        noProto: (a) => { a.index = 3; return Object.assign(Object.setPrototypeOf(a, null), { hasOwnProperty: () => 0, slice: () => [], concat: 0 }); },
        freeze: (a) => { Object.freeze(a); a.index = 1; return a; },
        holes: (a) => { delete a[1]; a.length = 6; return a; },
        large: (a) => { for (let i = 0; i < 40; i++) a["y" + i] = i; for (let i = 0; i < 30; i++) delete a["y" + i]; a.raw = 6; return a; },
      };
      for (const [bn, base] of Object.entries(bases)) {
        const line = [];
        for (const [cn, f] of Object.entries(change)) {
          if (caseNo++ % step) continue;
          let r;
          try { const a = base(); r = get(a) + ";" + get(f(a)) + ";" + get(base()); } catch (e) { r = e.name; }
          line.push("names." + cn + "=" + r);
        }
        results[bn + ".names"] = line;
      }
      {
        const line = [], re = /(?<y>\d+)-(\d+)/, words = ["2026-12", "x", "1-2-3", "77-0"];
        let n = 0;
        for (let i = 0; i < 200; i++) {
          const m = re.exec(words[i & 3]) || [];
          const [all, y, d] = m;
          n = (n * 7 + (m.index ?? 5) + (all ? all.length + +y + +d : 1) + (m.groups ? +m.groups.y : 0) + (m.input ?? "").length) | 0;
          if (i === 100) Array.prototype.input = "proto";
          if (i === 150) delete Array.prototype.input;
          if (i % 50 === 0) line.push("exec" + i + "=" + n);
        }
        const tag = (s, ...v) => s.raw.map((x, i) => x + (v[i] ?? "")).join("") + s.length + s.raw.length + Object.isFrozen(s) + [...s].length;
        for (let i = 0; i < 3; i++) line.push("tag=" + tag`a${i}\n${2}`);
        results["match.loop"] = line;
      }
      let h = 0;
      for (const k of Object.keys(results)) {
        let l = 0;
        for (const s of results[k]) for (let i = 0; i < s.length; i++) l = (l * 31 + s.charCodeAt(i)) | 0;
        h = (h * 31 + l) | 0;
        out.push(k + " " + (l >>> 0).toString(36));
      }
      if (typeof FULL !== "undefined") return Object.keys(results).map((k) => k + "\n  " + results[k].join("\n  ")).join("\n") + "\n" + out.join("\n") + " " + bad;
      return bad + " " + (h >>> 0).toString(36) + "\n" + out.join("\n");
    })()
    """#

private let arrayElementStorageExpected = #"""
    0 1vib4bq
    smi.plain 8retbc
    smi.named 1510sbx
    smi.symbol 8retbc
    smi.frozen 1adjesv
    smi.namedFrozen 1bwwcfr
    smi.sealed f7heh
    smi.prevent akekbx
    smi.getter p5gp6v
    smi.getterFrozen phzszq
    smi.readonly 1ff8d0s
    smi.fixed qkx4es
    smi.redefined utgxh3
    smi.hidden 1f2jiq6
    smi.far 8retbc
    smi.fixedLength 1jhun18
    dbl.plain 1whx6zq
    dbl.named qq6ky3
    dbl.symbol 1whx6zq
    dbl.frozen b30v9a
    dbl.namedFrozen xcwszi
    dbl.sealed 1w9mtkz
    dbl.prevent 1vlf8k5
    dbl.getter 1a2pw6
    dbl.getterFrozen mx9uwx
    dbl.readonly 9pfbn
    dbl.fixed 17b4jop
    dbl.redefined wfo840
    dbl.hidden 121v5rg
    dbl.far 1whx6zq
    dbl.fixedLength 1v7533o
    str.plain ln9zwf
    str.named 1v729co
    str.symbol ln9zwf
    str.frozen 15wepxb
    str.namedFrozen jsjsef
    str.sealed ckqppz
    str.prevent o7has8
    str.getter 6hzb8v
    str.getterFrozen 1nodhw
    str.readonly 1lbbkr1
    str.fixed 1xdih71
    str.redefined ymhez7
    str.hidden 1giayyv
    str.far ln9zwf
    str.fixedLength 8n3g6k
    mix.plain p27599
    mix.named nq9neg
    mix.symbol p27599
    mix.frozen cqibxj
    mix.namedFrozen 96gs0p
    mix.sealed 8685y7
    mix.prevent 1y3jhlo
    mix.getter igdvpx
    mix.getterFrozen yzv80j
    mix.readonly ykcb7o
    mix.fixed 7c31qo
    mix.redefined 1i6t4ch
    mix.hidden s7rxn5
    mix.far p27599
    mix.fixedLength 1x0spjo
    big.plain 1377cif
    big.named 1czr61c
    big.symbol 1377cif
    big.frozen 1wpsv3x
    big.namedFrozen mowsmh
    big.sealed 1qlb11h
    big.prevent 1rv6ek8
    big.getter 1gcupg1
    big.getterFrozen syytyv
    big.readonly 1f3jbpc
    big.fixed butkx
    big.redefined 1nr5383
    big.hidden bptx65
    big.far 1377cif
    big.fixedLength 1i0qxfa
    empty.plain 4054ui
    empty.named qs578h
    empty.symbol 4054ui
    empty.frozen sejxm2
    empty.namedFrozen mb43qd
    empty.getter t0kzkk
    empty.getterFrozen 1ws0sa3
    empty.readonly 1ske033
    empty.fixed 11gqqo9
    empty.redefined oilxp9
    empty.hidden 90tue8
    empty.far xtmjt3
    empty.fixedLength 1x461ta
    hole.plain 1gjan48
    hole.named oacqw5
    hole.symbol 1gjan48
    hole.frozen 3kn09
    hole.namedFrozen lv18rp
    hole.sealed 1qof8rs
    hole.prevent guepym
    hole.getter 1kpc9o7
    hole.getterFrozen 1x0njdb
    hole.readonly iw093z
    hole.fixed 1i6fii5
    hole.redefined 1auxy9p
    hole.hidden z7idg0
    hole.far nxetsk
    hole.fixedLength 17bcy8n
    match.plain yeftga
    match.named auit1p
    match.symbol yeftga
    match.frozen 1d3thkg
    match.namedFrozen 1xqvocm
    match.sealed ygoiah
    match.prevent 1xvqmsp
    match.getter j07lqo
    match.getterFrozen 1di6o2k
    match.readonly 137ueph
    match.fixed 1szg3jq
    match.redefined 1phct2s
    match.hidden rp2k9w
    match.far yeftga
    match.fixedLength 1vka1ct
    smi.names 195nodn
    dbl.names sy0116
    str.names z9mjaq
    mix.names 1rpgq57
    big.names 1l5clv1
    empty.names bm0910
    hole.names 1ytiru
    match.names 1kx87tl
    match.loop qe7tam
    """#

private let arrayElementStorageStep11Expected = #"""
    0 19c04it
    smi.plain 137lu4z
    smi.named 1oy4gxs
    smi.symbol 81uphn
    smi.frozen feivm
    smi.namedFrozen fluaim
    smi.sealed 1aas942
    smi.prevent 1l6fe83
    smi.getter 1dcem1q
    smi.getterFrozen 1lmw4pm
    smi.readonly 1o3jin3
    smi.fixed 1epelsl
    smi.redefined 1yi3nkd
    smi.hidden 1m0h9d
    smi.far 81uphn
    smi.fixedLength 1gn9v4y
    dbl.plain 1b35vl1
    dbl.named vr9458
    dbl.symbol 1wcfy2e
    dbl.frozen 1dvuegq
    dbl.namedFrozen 8gbtl5
    dbl.sealed 1uz90gx
    dbl.prevent pxrgrr
    dbl.getter 18qzr4o
    dbl.getterFrozen 4q4fz0
    dbl.readonly 1eetj1n
    dbl.fixed aigcr0
    dbl.redefined 1bzr0x2
    dbl.hidden 1adqpj1
    dbl.far 1wcfy2e
    dbl.fixedLength ret38o
    str.plain 1cbqe7l
    str.named 1mpckxm
    str.symbol 1qoepgk
    str.frozen 1gycycp
    str.namedFrozen 19giz9e
    str.sealed 1cumcl2
    str.prevent 1q5ds0w
    str.getter 1k6tfmq
    str.getterFrozen 1xsr7by
    str.readonly 1p093pf
    str.fixed 10xiqo6
    str.redefined b0hmhy
    str.hidden 1did6q0
    str.far 1qoepgk
    str.fixedLength 194p9c6
    mix.plain 1t0g0g8
    mix.named 18x3ph9
    mix.symbol tx8neb
    mix.frozen 13obzn0
    mix.namedFrozen 154gfk
    mix.sealed 1fp3zy0
    mix.prevent 437pmi
    mix.getter p2ggjh
    mix.getterFrozen 67pble
    mix.readonly 5dt8u8
    mix.fixed 1f2pnc4
    mix.redefined 1kssfua
    mix.hidden hingbd
    mix.far tx8neb
    mix.fixedLength 5fuhcm
    big.plain kbik5m
    big.named 1sde6x6
    big.symbol 1ukxcw0
    big.frozen 12mleiw
    big.namedFrozen bmpidv
    big.sealed tyqpdj
    big.prevent noskkv
    big.getter 1ljqqib
    big.getterFrozen 1bb779i
    big.readonly pr1gfv
    big.fixed zokd6w
    big.redefined vrqc18
    big.hidden kw520y
    big.far 1ukxcw0
    big.fixedLength 107vtxz
    empty.plain wj3s5i
    empty.named f7hw4v
    empty.symbol 100elxd
    empty.frozen 1i7tkod
    empty.namedFrozen u6hjq
    empty.getter 1dyrp2q
    empty.getterFrozen 1bzjahp
    empty.readonly 1wh5swc
    empty.fixed 1wr31je
    empty.redefined tgw89c
    empty.hidden 1euvjwm
    empty.far 1o2d4zp
    empty.fixedLength ulbo5
    hole.plain ev7tck
    hole.named 1nrsv7e
    hole.symbol r46yd
    hole.frozen 1dsrn4h
    hole.namedFrozen vt6chi
    hole.sealed foz8mp
    hole.prevent 133ww5
    hole.getter 1xy9z36
    hole.getterFrozen 149t976
    hole.readonly npyvot
    hole.fixed 1sxm55s
    hole.redefined 3alyrs
    hole.hidden 1wv24xd
    hole.far u7myvu
    hole.fixedLength 1v623fd
    match.plain 1v5szxj
    match.named pb6o8b
    match.symbol 3n8ul7
    match.frozen 1qnoeov
    match.namedFrozen ewl6bp
    match.sealed 1din1le
    match.prevent 1jli3g1
    match.getter 1tzpd6a
    match.getterFrozen tun5lo
    match.readonly 1r68sqd
    match.fixed o4mb
    match.redefined 1fje0a3
    match.hidden dzlwu1
    match.far 3n8ul7
    match.fixedLength 9f8c1u
    smi.names 3lfwqs
    dbl.names 18y7ixp
    str.names ojn40b
    mix.names 1vra4p
    big.names 7yik9g
    empty.names amj15x
    hole.names 1aswygs
    match.names 4oxd5z
    match.loop qe7tam
    """#

@Suite("Array Element Storage")
struct ArrayElementStorageTests {
    @Test("elements of arrays with an expando object (interpreter, mapped image, JIT, AOT with UBSan, GC stress)")
    func matchesNode() throws {
        let bytecode = try JSCompiler.compile(arrayElementStorageScript, moduleName: "arrayelementstorage.js")
        let aotLib = try ClangAOTDriver.compileAndLoad(bytecode, ubsan: true)
        defer { withExtendedLifetime(aotLib) {} }
        let image = bytecode.serialized()
        for mode in ["interpreter", "mapped image", "JIT", "AOT"] {
            for (nurseryBytes, gcStress) in [(2 * 1024 * 1024, false), (4096, false), (32_768, true)] {
                let vm = JSVM(nurseryBytes: nurseryBytes, oldSemiSpaceBytes: 8 * 1024 * 1024)
                vm.jitEnabled = mode == "JIT"
                vm.heap.gcStress = gcStress
                // A run with a GC at each allocation is slow, so it does each 11th case only.
                if gcStress { try vm.setGlobal("STEP", .number(11)) }
                let loaded = mode == "mapped image"
                    ? try vm.loadMappedModule(image.withUnsafeBytes { try MappedBytecodeImage(copying: $0, verifyChecksum: true) }, sourceURL: "arrayelementstorage.js")
                    : try vm.loadModule(bytecode, sourceURL: "arrayelementstorage.js")
                if mode == "AOT" { try vm.registerAOTModule(aotLib.modulePointer, for: loaded) }
                let difference = textDifference(vm.readString(try vm.run(loaded)), (gcStress ? arrayElementStorageStep11Expected : arrayElementStorageExpected))
                #expect(difference == nil, "\(mode), nursery: \(nurseryBytes), GC stress: \(gcStress)")
            }
        }
    }

    @Test("fill puts fractions into arrays of integers, and later allocations keep them", arguments: [false, true])
    func fillWithFractions(gcStress: Bool) throws {
        let source = """
            const fill = () => {
              const before = ["x", 0.5], list = [1, 2, "s"].fill(2.5, 1), ints = [1, 2].fill(7.75);
              const after = [{ v: 7.25 }, 8.125, "é"];
              return [list, ints, before, after[0].v, after[1]].join();
            };
            const seen = new Set();
            for (let i = 0; i < 500; i++) seen.add(fill());
            [...seen].join("|");
            """
        let expected = "1,2.5,2.5,7.75,7.75,x,0.5,7.25,8.125"
        let bytecode = try JSCompiler.compile(source, moduleName: "fill.js")
        let aotLib = try ClangAOTDriver.compileAndLoad(bytecode, ubsan: true)
        defer { withExtendedLifetime(aotLib) {} }
        for mode in ["interpreter", "JIT", "AOT"] {
            let vm = JSVM(nurseryBytes: 64 * 1024, oldSemiSpaceBytes: 8 * 1024 * 1024)
            vm.jitEnabled = mode == "JIT"
            vm.heap.gcStress = gcStress
            let loaded = try vm.loadModule(bytecode, sourceURL: "fill.js")
            if mode == "AOT" { try vm.registerAOTModule(aotLib.modulePointer, for: loaded) }
            #expect(vm.readString(try vm.run(loaded)) == expected, "\(mode)")
        }
    }

    @Test("push of more than one value sees a property of a prototype at each new index", arguments: [false, true])
    func pushWithIndexOnPrototype(gcStress: Bool) throws {
        let source = """
            const pushes = [() => { const r = []; r.push(5, 6); return r; }, () => { const r = []; r.push(...[5, 6]); return r; }, () => { const r = [1]; r.push(5); return r; }, () => { const r = [1, 2]; r.push(5, 6); return r; }];
            const run = (f) => { try { return Object.keys(f()).join(""); } catch (e) { return e.name; } };
            const log = [];
            for (const o of [Object.prototype, Array.prototype]) for (const d of [{ get: () => 9 }, { value: 9 }]) for (const f of pushes) {
              const before = run(f);
              Object.defineProperty(o, 1, { configurable: true, ...d });
              const changed = run(f);
              delete o[1];
              log.push([before, changed, run(f)].join());
            }
            [...new Set(log)].join("|");
            """
        let expected = "01,TypeError,01|0123,0123,0123"
        let bytecode = try JSCompiler.compile(source, moduleName: "push.js")
        let aotLib = try ClangAOTDriver.compileAndLoad(bytecode, ubsan: true)
        defer { withExtendedLifetime(aotLib) {} }
        for mode in ["interpreter", "JIT", "AOT"] {
            let vm = JSVM(nurseryBytes: 64 * 1024, oldSemiSpaceBytes: 8 * 1024 * 1024)
            vm.jitEnabled = mode == "JIT"
            vm.heap.gcStress = gcStress
            let loaded = try vm.loadModule(bytecode, sourceURL: "push.js")
            if mode == "AOT" { try vm.registerAOTModule(aotLib.modulePointer, for: loaded) }
            #expect(vm.readString(try vm.run(loaded)) == expected, "\(mode)")
        }
    }
}
