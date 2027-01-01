@_spi(ChamoisInternal) import Chamois
import ChamoisAOT
import ChamoisCompile
import ChamoisCore
import ChamoisNode
@testable @_spi(ChamoisInternal) import ChamoisVM
@testable import ChamoisWeb
import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import Testing

// The classes of the Web globals (LLP 0007, Web Classes): events and signals, `Blob`, `File`, `FormData`, compression, the
// bodies of `Request` and `Response`, `fetch`, `WebSocket`, and the text of the objects. The expected strings come from
// Node.js. The programs do not contain the few operations where Node.js is different from the standards.

private let eventScript = #"""
    const lines = [];
    globalThis.result = () => lines.join("\n");
    const log = (...a) => { lines.push(a.map((x) => typeof x === "string" ? x : typeof x === "symbol" ? String(x) : JSON.stringify(x) ?? String(x)).join(" ")); };
    const attempt = (name, f) => { try { const r = f(); log(name, "->", r === undefined ? "undefined" : r); } catch (e) { log(name, "threw", e.constructor.name, e.name, e.code ?? "", e instanceof DOMException); } };
    const ev = new Event("tick", { bubbles: true, cancelable: true });
    log(ev.type, ev.bubbles, ev.cancelable, ev.composed, ev.defaultPrevented, ev.returnValue, ev.cancelBubble, ev.eventPhase, String(ev.target), String(ev.currentTarget), String(ev.srcElement), ev.isTrusted, typeof ev.timeStamp, ev.composedPath());
    const t = new EventTarget(), order = [];
    t.addEventListener("tick", function (e) { order.push("a", this === t, e === ev, e.target === t, e.currentTarget === t, e.eventPhase, e.composedPath().length); });
    const obj = { handleEvent(e) { order.push("obj", this === obj, e.type); } };
    t.addEventListener("tick", obj); t.addEventListener("tick", obj); t.addEventListener("tick", obj, { capture: false });
    const once = () => order.push("once"); t.addEventListener("tick", once, { once: true });
    t.addEventListener("tick", (e) => { e.preventDefault(); order.push("prevent", e.defaultPrevented); });
    t.addEventListener("tick", (e) => { order.push("passive", e.defaultPrevented); }, { passive: true });
    log(t.dispatchEvent(ev), order.splice(0), ev.defaultPrevented, ev.returnValue, String(ev.currentTarget), ev.target === t, ev.eventPhase);
    log(t.dispatchEvent(new Event("tick")), order.splice(0)); log(t.dispatchEvent(new Event("other")), order);
    t.removeEventListener("tick", obj); t.removeEventListener("tick", obj); t.removeEventListener("tick", () => 1); t.dispatchEvent(new Event("tick")); log(order.splice(0));
    { const p = new EventTarget(), e = new Event("x", { cancelable: true }); let r = []; p.addEventListener("x", (e) => { e.preventDefault(); r.push(e.defaultPrevented); e.returnValue = false; r.push(e.defaultPrevented) }, { passive: true }); p.dispatchEvent(e); log("passive", r, e.defaultPrevented); }
    { const p = new EventTarget(), r = []; const second = () => r.push("second"); p.addEventListener("x", () => { r.push("first"); p.removeEventListener("x", second); }); p.addEventListener("x", second); p.addEventListener("x", () => r.push("third")); p.dispatchEvent(new Event("x")); p.dispatchEvent(new Event("x")); log("remove in dispatch", r); }
    { const p = new EventTarget(), r = []; p.addEventListener("x", (e) => { r.push(1); e.stopImmediatePropagation(); }); p.addEventListener("x", () => r.push(2)); p.dispatchEvent(new Event("x")); log("stop", r); }
    { const p = new EventTarget(), r = []; p.addEventListener("x", (e) => { r.push(1); e.stopPropagation(); r.push(e.cancelBubble); }); p.addEventListener("x", () => r.push(2)); p.dispatchEvent(new Event("x")); log("stopPropagation", r); }
    { const p = new EventTarget(), c = new AbortController(), r = []; p.addEventListener("x", () => r.push(1), { signal: c.signal }); p.dispatchEvent(new Event("x")); c.abort(); p.dispatchEvent(new Event("x")); p.addEventListener("x", () => r.push(2), { signal: c.signal }); p.dispatchEvent(new Event("x")); log("signal", r); }
    { const p = new EventTarget(); let depth = 0; p.addEventListener("x", (e) => { if (depth++ < 3) p.dispatchEvent(new Event("x")); }); p.dispatchEvent(new Event("x")); log("nested", depth); }
    { class Store extends EventTarget { #n = 0; add() { this.#n++; return this.dispatchEvent(new CustomEvent("add", { detail: this.#n })); } } const s = new Store(), r = []; s.addEventListener("add", (e) => r.push(e.detail, e instanceof CustomEvent, e.target === s)); log("subclass", s.add(), r, s instanceof Store, s instanceof EventTarget, Object.keys(s), Object.prototype.toString.call(s)); }
    { class My extends Event { constructor(x) { super("my", { cancelable: true }); this.x = x; } get twice() { return this.x * 2; } } const m = new My(4), p = new EventTarget(); let got; p.addEventListener("my", (e) => { got = e.twice; e.preventDefault(); }); log("event subclass", p.dispatchEvent(m), got, m.defaultPrevented, m instanceof My, Object.keys(m)); }
    attempt("Event()", () => Event("a")); attempt("new Event()", () => new Event()); attempt("options", () => new Event("a", 5)); attempt("null options", () => new Event("a", null).type); attempt("type", () => new Event(12).type + new Event(null).type + new Event(undefined).type);
    attempt("symbol type", () => new Event(Symbol("a"))); attempt("dispatch nothing", () => t.dispatchEvent()); attempt("dispatch object", () => t.dispatchEvent({ type: "tick" })); attempt("add 1 arg", () => t.addEventListener("a")); attempt("add number", () => t.addEventListener("a", 5));
    attempt("bad signal", () => t.addEventListener("a", () => 1, { signal: {} })); attempt("wrong this", () => EventTarget.prototype.addEventListener.call({}, "a", () => 1)); attempt("wrong this event", () => Object.getOwnPropertyDescriptor(Event.prototype, "type").get.call({})); attempt("instance getter", () => Object.getOwnPropertyDescriptor(Event.prototype, "type").get.call(ev));
    { const e = new Event("a", { bubbles: true }); e.initEvent("b", false, true); log("initEvent", e.type, e.bubbles, e.cancelable); }
    { const e = new CustomEvent("c"); log("custom", e.detail, new CustomEvent("c", { detail: undefined }).detail, new CustomEvent("c", { detail: 0 }).detail, new CustomEvent("c", { detail: { a: [1] } }).detail, e.type); }
    { const e = new MessageEvent("message", { data: { a: 1 }, origin: "http://a", lastEventId: "7", ports: [] }), d = new MessageEvent("m"); log("message", e.data, e.origin, e.lastEventId, e.source, e.ports, Object.isFrozen(e.ports), d.data, d.origin, d.ports, d instanceof Event); }
    { const e = new CloseEvent("close", { wasClean: true, code: 1000, reason: "bye" }), d = new CloseEvent("close"); log("close", e.wasClean, e.code, e.reason, d.wasClean, d.code, d.reason); }
    { const e = new ErrorEvent("error", { message: "m", filename: "f", lineno: 3, colno: 4, error: 5 }), d = new ErrorEvent("error"); log("error", e.message, e.filename, e.lineno, e.colno, e.error, d.message, d.filename, d.lineno, d.colno, String(d.error)); }
    // DOMException
    const x = new DOMException("text", "AbortError"); log("exception", x.name, x.message, x.code, String(x), x instanceof Error, x instanceof DOMException, Object.keys(x), Object.prototype.toString.call(x), typeof x.stack, x.stack.split("\n")[0], Error.isError(x));
    log(new DOMException().name, new DOMException().message, new DOMException().code, new DOMException("a").name, new DOMException("a", "Nope").code, new DOMException("a", "DataCloneError").code, DOMException.ABORT_ERR, x.TIMEOUT_ERR, DOMException.prototype.DATA_CLONE_ERR, Object.getOwnPropertyNames(DOMException).length);
    { const c = new DOMException("a", { name: "NotFoundError", cause: 7 }); log("cause", c.name, c.code, c.cause, Object.getOwnPropertyNames(c).filter(k => k !== "stack")); log("no cause", "cause" in new DOMException("a", { name: "b" }), new DOMException("a", {}).name); }
    { class E2 extends DOMException { constructor(m) { super(m, "TimeoutError"); } get extra() { return 1; } } const e = new E2("q"); log("sub", e.name, e.message, e.extra, e instanceof E2, e instanceof DOMException, e.constructor.name); }
    attempt("DOMException()", () => DOMException("a")); attempt("exception this", () => DOMException.prototype.name);
    // AbortSignal
    const c = new AbortController(), s = c.signal; const seen = [];
    s.onabort = function (e) { seen.push("on", this === s, e.type, e.isTrusted, e.target === s); }; s.addEventListener("abort", () => seen.push("listener", s.aborted, s.reason.name)); s.addEventListener("abort", () => seen.push("never")); 
    log("signal", s.aborted, String(s.reason), s === c.signal, s instanceof EventTarget, typeof s.onabort); attempt("throwIfAborted", () => s.throwIfAborted()); c.abort(); c.abort("again"); log(seen, s.aborted, s.reason.name, s.reason.message, s.reason.code, s.reason instanceof DOMException); attempt("throwIfAborted", () => s.throwIfAborted());
    { const c = new AbortController(); c.abort("why"); log(c.signal.reason); const d = new AbortController(); d.abort(null); log(d.signal.reason, d.signal.aborted); const e = new AbortController(); e.abort(undefined); log(e.signal.reason.name); const o = {}; const f = new AbortController(); f.abort(o); log(f.signal.reason === o); }
    attempt("new AbortSignal", () => new AbortSignal()); { const a = AbortSignal.abort(), b = AbortSignal.abort(5); log("abort()", a.aborted, a.reason.name, b.reason, a instanceof AbortSignal); }
    { const c = new AbortController(); c.signal.onabort = 5; log("handler 5", c.signal.onabort); c.signal.onabort = null; log(c.signal.onabort); const r = []; c.signal.onabort = () => r.push(1); c.signal.addEventListener("abort", () => r.push(2)); c.signal.onabort = () => r.push(3); c.abort(); log(r); }
    { const a = new AbortController(), b = new AbortController(), r = []; const any = AbortSignal.any([a.signal, b.signal]), late = AbortSignal.any([any]); any.addEventListener("abort", () => r.push("any", any.reason, late.aborted)); late.addEventListener("abort", () => r.push("late", late.reason)); b.signal.addEventListener("abort", () => r.push("b", any.aborted)); log("any", any.aborted, late.aborted); b.abort("B"); a.abort("A"); log(r, any.reason, late.reason, any.aborted); }
    { const a = new AbortController(); const any = AbortSignal.any([a.signal]); a.abort(1); let n = 0; any.addEventListener("abort", () => n++); log("any late", any.aborted, any.reason, n, AbortSignal.any([]).aborted, AbortSignal.any([AbortSignal.abort(3), a.signal]).reason, AbortSignal.any(new Set([a.signal])).reason); }
    attempt("any 5", () => AbortSignal.any(5)); attempt("any [5]", () => AbortSignal.any([5])); attempt("timeout -1", () => AbortSignal.timeout(-1)); attempt("timeout nothing", () => { try { AbortSignal.timeout(); } catch (e) { return e.name; } });
    const ts = AbortSignal.timeout(5); ts.addEventListener("abort", () => log("timeout", ts.reason.name, ts.reason.message, ts.reason.code, ts.reason instanceof DOMException)); log("before", ts.aborted); const composite = AbortSignal.any([AbortSignal.timeout(8), new AbortController().signal]); composite.onabort = () => log("composite", composite.reason.name);
    AbortSignal.timeout(60000); setTimeout(() => log("end"), 30);
    """#

private let eventExpected = #"""
    tick true true false false true false 0 null null null false number []
    false ["a",true,true,true,true,2,1,"obj",true,"tick","once","prevent",true,"passive",true] true false null true 0
    true ["a",true,false,true,true,2,1,"obj",true,"tick","prevent",false,"passive",false]
    true []
    ["a",true,false,true,true,2,1,"prevent",false,"passive",false]
    passive [false,false] false
    remove in dispatch ["first","third","first","third"]
    stop [1]
    stopPropagation [1,true,2]
    signal [1]
    nested 4
    subclass true [1,true,true] true true [] [object EventTarget]
    event subclass false 8 true true ["x"]
    Event() threw TypeError TypeError  false
    new Event() threw TypeError TypeError ERR_MISSING_ARGS false
    options threw TypeError TypeError ERR_INVALID_ARG_TYPE false
    null options -> a
    type -> 12nullundefined
    symbol type threw TypeError TypeError  false
    dispatch nothing threw TypeError TypeError ERR_MISSING_ARGS false
    dispatch object threw TypeError TypeError ERR_INVALID_ARG_TYPE false
    add 1 arg threw TypeError TypeError ERR_MISSING_ARGS false
    add number threw TypeError TypeError ERR_INVALID_ARG_TYPE false
    bad signal threw TypeError TypeError ERR_INVALID_ARG_TYPE false
    wrong this threw TypeError TypeError ERR_INVALID_THIS false
    wrong this event threw TypeError TypeError ERR_INVALID_THIS false
    instance getter -> tick
    initEvent b false true
    custom null null 0 {"a":[1]} c
    message {"a":1} http://a 7 null [] true null  [] true
    close true 1000 bye false 0 
    error m f 3 4 5   0 0 undefined
    exception AbortError text 20 AbortError: text true true [] [object DOMException] string AbortError: text true
    Error  0 Error 0 25 20 23 25 28
    cause NotFoundError 8 7 ["cause"]
    no cause false undefined
    sub TimeoutError q 1 true true E2
    DOMException() threw TypeError TypeError  false
    exception this threw TypeError TypeError ERR_INVALID_THIS false
    signal false undefined true true function
    throwIfAborted -> undefined
    ["on",true,"abort",true,true,"listener",true,"AbortError","never"] true AbortError This operation was aborted 20 true
    throwIfAborted threw DOMException AbortError 20 true
    why
    null true
    AbortError
    true
    new AbortSignal threw TypeError TypeError ERR_ILLEGAL_CONSTRUCTOR false
    abort() true AbortError 5 true
    handler 5 null
    null
    [3,2]
    any false false
    ["b",true,"any","B",true,"late","B"] B B true
    any late true 1 0 false 3 1
    any 5 threw TypeError TypeError ERR_INVALID_ARG_TYPE false
    any [5] threw TypeError TypeError ERR_INVALID_ARG_TYPE false
    timeout -1 threw RangeError RangeError ERR_OUT_OF_RANGE false
    timeout nothing -> TypeError
    before false
    timeout TimeoutError The operation was aborted due to timeout 23 true
    composite TimeoutError
    end
    """#

private let blobScript = #"""
    const lines = [];
    globalThis.result = () => lines.join("\n");
    const log = (...a) => { lines.push(a.map((x) => typeof x === "string" ? x : typeof x === "symbol" ? String(x) : JSON.stringify(x) ?? String(x)).join(" ").replace(/[^ -~]/g, (c) => "\\u" + c.charCodeAt(0).toString(16).padStart(4, "0"))); };
    const attempt = async (name, f) => { try { const r = await f(); log(name, "->", r === undefined ? "undefined" : r); } catch (e) { log(name, "threw", e instanceof DOMException ? "DOMException" : e.constructor.name, e.name, e instanceof DOMException ? e.code : ""); } };
    (async () => {
    const bytes = new Uint8Array([104, 105, 255, 0]);
    const b = new Blob(["héllo\ud800", bytes, bytes.buffer, new DataView(bytes.buffer, 1, 2), new Blob(["in"]), 12, null, { toString() { return "obj"; } }], { type: "Text/PLAIN;Charset=UTF-8" });
    log(b.size, b.type, b instanceof Blob, Object.keys(b), Object.prototype.toString.call(b)); log(await b.text()); log([...new Uint8Array(await b.arrayBuffer())]); log([...await b.bytes()].length, (await b.bytes()) instanceof Uint8Array);
    const s = b.slice(1, 5, "A/B"); log(s.size, s.type, [...await s.bytes()]); log([...await b.slice(-4).bytes()], b.slice(-4, -1).size, b.slice(3, 1).size, b.slice(100).size, b.slice(0, 1e9).size, b.slice(1.5, 3.5).size, b.slice(NaN, 2).size, b.slice("1", "3").size, b.slice().type, b.slice(undefined, 4).size);
    log(await s.slice(1, 3).slice(0, 1).bytes().then(x => [...x]));
    log(new Blob().size, new Blob([]).type, new Blob(undefined).size, new Blob(new Set(["a", "bc"])).size, new Blob([], { type: "é" }).type, new Blob([], { type: undefined }).type, new Blob([], null).size, new Blob([], { type: null }).type, new Blob([], {type: "a\nb"}).type);
    // Native line endings are "\r\n" on Windows.
    log([...await new Blob(["a\r\nb\rc\nd\n\r"], { endings: "native" }).bytes()].filter((byte) => byte !== 13), new Blob(["a\r\nb"], { endings: "transparent" }).size);
    for (const v of [5, "abc", null, {}, true]) await attempt("Blob(" + String(v) + ")", () => new Blob(v)); await attempt("Blob options", () => new Blob([], 5)); await attempt("endings", () => new Blob([], { endings: "x" })); await attempt("Blob()", () => Blob([])); await attempt("symbol part", () => new Blob([Symbol("a")])); await attempt("detached", () => { const a = new ArrayBuffer(4); structuredClone(a, { transfer: [a] }); return new Blob([a]).size; });
    await attempt("text this", () => Blob.prototype.text.call({})); await attempt("size this", () => Blob.prototype.size); log(Blob.prototype.text.call({}) .catch(() => 0) instanceof Promise);
    const parts = []; for await (const c of new Blob(["x".repeat(100000)]).stream()) parts.push(c); log(parts.every(c => c instanceof Uint8Array), parts.reduce((n, c) => n + c.length, 0)); const none = []; for await (const c of new Blob([]).stream()) none.push(c); log(none.length);
    let text = ""; for await (const c of new Blob(["aé€😀".repeat(10)]).textStream()) text += c; log(text.length, typeof text); log(await new Blob([new Uint8Array([0xef, 0xbb, 0xbf, 65])]).text(), (await new Blob(["\ufeffA"]).text()).length);
    { const a = new Uint8Array([1, 2, 3]); const c = new Blob([a]); a[0] = 9; log([...await c.bytes()]); const d = await c.bytes(); d[0] = 7; log([...await c.bytes()]); }
    { class Pic extends Blob { constructor(p) { super(p, { type: "image/x" }); this.kind = "pic"; } get big() { return this.size > 2; } } const p = new Pic(["abc"]); log(p.big, p.kind, p.type, p instanceof Blob, p.slice(1) instanceof Pic, await p.text(), Object.keys(p)); }
    const f = new File(["abc"], "a/b\ud800.txt", { type: "text/x", lastModified: 5 }); log(f.name.length, f.name.charCodeAt(3), f.size, f.type, f.lastModified, f instanceof File, f instanceof Blob, await f.text(), f.slice(1) instanceof File, Object.prototype.toString.call(f));
    log(typeof new File([], "x").lastModified, Math.abs(new File([], "x").lastModified - Date.now()) < 1000, new File([], "x", { lastModified: "12" }).lastModified, new File([], "x", { lastModified: NaN }).lastModified, new File([], "x", { lastModified: new Date(3) }).lastModified, new File([], 5).name, new File([], undefined).name);
    await attempt("File()", () => new File([])); await attempt("File call", () => File([], "a")); await attempt("File 5", () => new File(5, "a"));
    // FormData
    const d = new FormData(); d.append("a", "1"); d.append("b", 2); d.append("a", { toString() { return "3"; } }); d.append("f", new Blob(["xyz"], { type: "t/y" })); d.append("g", f); d.append("h", f, "new.txt"); d.append("i", new Blob(["q"]), "q.bin");
    const show = (v) => typeof v === "string" ? v : [v.constructor.name, v.name, v.size, v.type, v === f]; log([...d].map(([k, v]) => [k, show(v)])); log(d.get("a"), d.getAll("a"), d.get("zz"), d.getAll("zz"), d.has("a"), d.has("zz"), d.get("g") === f, d.get("h").lastModified, d.get("f") === d.get("f"));
    d.set("a", "new"); log([...d.keys()]); d.set("zz", "end"); d.delete("b"); d.delete("nothing"); log([...d.keys()], [...d.values()].map(show).length, [...d.entries()].length, d.get("a")); const each = []; d.forEach(function (v, k, o) { each.push(k, o === d, this.x); }, { x: 1 }); log(each);
    await attempt("FormData(5)", () => new FormData(5)); await attempt("append 1", () => d.append("a")); await attempt("append string name", () => d.append("a", "b", "c")); await attempt("forEach nothing", () => d.forEach()); await attempt("FormData()", () => FormData()); log(d.append("x", "y"), d.set("x", "z"), d.delete("x"));
    { const it = d.entries(); log(typeof it.next, it[Symbol.iterator]() === it, Object.prototype.toString.call(it), Object.keys(it), typeof it.map); const live = new FormData(); live.append("1", "a"); const li = live.keys(); log(li.next(), live.append("2", "b"), li.next(), li.next(), li.next()); }
    { const u = new URLSearchParams("a=1&b=2&a=3"), it = u.entries(); log(Object.prototype.toString.call(it), it.next().value, [...it], it.next().done); const l = u.keys(); l.next(); u.append("z", "9"); log([...l]); const w = []; u.forEach(function (v, k, o) { w.push(v, k, o === u, this === undefined || this === globalThis); }); log(w); }
    { const h = new Headers({ b: "2", a: "1" }), it = h.values(); log(Object.prototype.toString.call(it), [...h], [...it], [...h.keys()], it.next()); await attempt("wrong next", () => h.entries().next.call({})); await attempt("other next", () => h.entries().next.call(new URLSearchParams("a=1").entries())); log([...new Map(h)], Object.fromEntries(h), new URLSearchParams(new FormData()).size); }
    // multipart
    const form = new FormData(); form.append("plain", "a\nb\r\nc"); form.append('quo"te\n', "v"); form.append("fi", new File([new Uint8Array([0, 1, 13, 10, 45, 45, 255])], 'n"a.bin', { type: "x/y" })); form.append("e", new Blob([])); const res = new Response(form), type = res.headers.get("content-type"); log(type.replace(/[0-9]+$/, "N").replace(/formdata-\w+-/, "formdata-X-")); const clone = await res.clone().formData(); const list = []; for (const [k, v] of clone) list.push(k, typeof v === "string" ? v : [v.name, v.type, [...await v.bytes()]]); log(list);
    const raw = (await res.text()).split(type.split("boundary=")[1]).join("BOUND"); log(raw.split("\r\n"));
    const parse = (t, b) => new Response(t, { headers: { "content-type": b } }).formData().then(async (f) => { const r = []; for (const [k, v] of f) r.push(k, typeof v === "string" ? v : [v.name, v.type, await v.text()]); return r; });
    await attempt("url", () => parse("a=1&b=%20x+y&a=", "application/x-www-form-urlencoded;charset=UTF-8")); await attempt("bad type", () => parse("a", "text/plain")); await attempt("no type", () => new Response(new Uint8Array(1)).formData()); await attempt("no boundary", () => parse("--x--", "multipart/form-data")); await attempt("broken", () => parse("--x\r\nfoo", "multipart/form-data; boundary=x"));
    await attempt("minimal", () => parse('--x\r\nContent-Disposition: form-data; name="k"\r\n\r\nval\r\n--x\r\ncontent-disposition: form-data; name="f"; filename="z.txt"\r\n\r\nbody\r\n--x--\r\n', "multipart/form-data; boundary=x")); await attempt("quoted", () => parse('--x\r\nContent-Disposition: form-data; name="k"\r\n\r\n\r\n--x--', 'multipart/form-data; boundary="x"')); await attempt("empty", () => parse("--x--\r\n", "multipart/form-data; boundary=x"));
    const rb = await new Response(new Blob(["blob body"], { type: "a/b" })); log(rb.headers.get("content-type")); const back = await rb.blob(); log(back.type, back.size, await back.text()); log((await new Response("s").blob()).type, (await new Response(new Uint8Array(3)).blob()).type, (await new Response("x", { headers: { "content-type": "Q/R" } }).blob()).type);
    const rq = new Request("http://a/", { method: "POST", body: form }); log(rq.headers.get("content-type").startsWith("multipart/form-data; boundary="), [...(await rq.formData()).keys()]); log((await new Request("http://a/", { method: "POST", body: new Blob(["1"], { type: "t/t" }) }).blob()).type);
    // compression
    for (const kind of ["gzip", "deflate", "deflate-raw"]) { const src = "abc".repeat(50000) + Math.PI; const zipped = await new Response(new Blob([src]).stream().pipeThrough(new CompressionStream(kind))).bytes(); const out = await new Response(new Blob([zipped]).stream().pipeThrough(new DecompressionStream(kind))).text(); log(kind, zipped.length < 2000, out === src, kind === "gzip" ? zipped[0] : ""); await attempt("cut", () => new Response(new Blob([zipped.slice(0, -3)]).stream().pipeThrough(new DecompressionStream(kind))).text()); await attempt("junk", () => new Response(new Blob([zipped, "zz"]).stream().pipeThrough(new DecompressionStream(kind))).text()); }
    await attempt("format", () => new CompressionStream("zip")); await attempt("no format", () => new CompressionStream());
    { const c = new CompressionStream("gzip"); log(c.readable instanceof ReadableStream, c.writable instanceof WritableStream, c.readable === c.readable, Object.keys(c)); const w = c.writable.getWriter(); w.write(new Uint8Array([1, 2])); w.write(new Uint8Array([3]).buffer); w.write(new DataView(new ArrayBuffer(2))); w.close(); const o = await new Response(c.readable.pipeThrough(new DecompressionStream("gzip"))).bytes(); log([...o]); }
    { const z = await new Response(new Blob([]).stream().pipeThrough(new CompressionStream("gzip"))).bytes(); log((await new Response(new Blob([z]).stream().pipeThrough(new DecompressionStream("gzip"))).bytes()).length); }
    // clones
    { const c = structuredClone(b), g = structuredClone(f), m = structuredClone({ e: new DOMException("m", "AbortError"), list: [f, f] }); log(c instanceof Blob, c.size, c.type, await c.text() === await b.text(), g instanceof File, g.name === f.name, g.lastModified, m.e instanceof DOMException, m.e.name, m.e.message, m.e.code, m.list[0] === m.list[1]); }
    await attempt("clone function", () => structuredClone(() => 1)); await attempt("clone symbol", () => structuredClone(Symbol("a"))); await attempt("atob", () => atob("*")); await attempt("btoa", () => btoa("é€")); await attempt("clone twice", () => { const a = new ArrayBuffer(1); return structuredClone(a, { transfer: [a, a] }); }); await attempt("random", () => crypto.getRandomValues(new Uint8Array(70000)));
    // headers, bodies, and pipes
    const sleep = (ms) => new Promise((r) => setTimeout(r, ms)), err = (e) => e instanceof DOMException ? "DOMException " + e.name : e instanceof Error ? e.constructor.name : "value " + String(e);
    { const h = new Headers(); h.append("set-cookie", "a=1"); h.append("Set-Cookie", "b=2"); h.append("x", "1"); h.append("X", "2"); log(h.getSetCookie(), h.get("set-cookie"), [...h], h.has("SET-COOKIE")); h.set("set-cookie", "c"); log([...h]); h.delete("set-cookie"); log([...h]); }
    { const r = new Response("x"); log(r.headers === r.headers, Reflect.ownKeys(r), new Response("\ufeffabc").headers.get("content-type"), (await new Response("\ufeffabc").text()).length, await new Response("\ufeff[1]").json()); r.headers.set("a", "b"); log([...r.clone().headers]); const s = new Response(new Blob(["ab"]).stream()); const s2 = s.clone(); log(await s.text(), (await s2.blob()).size, s.bodyUsed); await attempt("used", () => s.text()); await attempt("used clone", () => s.clone()); const n = new Response(null); log(await n.text(), await n.text(), n.bodyUsed, n.body); await attempt("stream form", async () => { const f = new Response(new Blob(["a=1&a=2"]).stream(), { headers: { "content-type": "application/x-www-form-urlencoded" } }); return (await f.formData()).getAll("a"); }); }
    log(new URLSearchParams(new Map([["a", "b"]])).toString(), new URLSearchParams([["x", "y"]]).toString(), new URLSearchParams(new Headers({ q: "1" })).toString(), [...new Headers(new Map([["A", "b"]]))]); await attempt("bad tuple", () => new URLSearchParams([["a"]])); await attempt("bad tuple 2", () => new Headers([["a", "b", "c"]])); await attempt("status", () => new Response("", { status: 100 })); await attempt("redirect", () => Response.redirect("http://a/", 200)); log(Response.redirect("http://a/b").headers.get("location"), Response.json([1], { status: 201 }).status, Response.error().type);
    // pipes
    const src = (n, ms, extra = {}) => { let i = 0; return new ReadableStream({ async pull(c) { if (ms) await sleep(ms); if (i++ < n) c.enqueue("c" + i); else c.close(); }, ...extra }); };
    { const c = new AbortController(), seen = []; await attempt("pipe abort", () => src(100, 1, { cancel(r) { seen.push("cancel " + err(r)); } }).pipeTo(new WritableStream({ write(x) { seen.push(x); if (x === "c4") c.abort(); }, abort(r) { seen.push("abort " + err(r)); } }), { signal: c.signal })); log(seen.sort()); }
    { const c = new AbortController(), seen = []; c.abort("early"); const s = src(2, 0, { cancel(r) { seen.push("cancel " + r); } }), w = new WritableStream({ abort(r) { seen.push("abort " + r); } }); await attempt("pipe aborted before", () => s.pipeTo(w, { signal: c.signal })); log(seen.sort(), s.locked, w.locked); }
    { const c = new AbortController(), seen = []; const never = new ReadableStream({ cancel(r) { seen.push("cancel " + r); } }), w = new WritableStream({ abort(r) { seen.push("abort " + r); } }); setTimeout(() => c.abort("idle"), 20); await attempt("pipe idle", () => never.pipeTo(w, { signal: c.signal, preventCancel: true })); log(seen, never.locked, w.locked); await sleep(5); log(seen); }
    { const c = new AbortController(), seen = []; await attempt("pipe end", () => src(3, 0).pipeTo(new WritableStream({ write(x) { seen.push(x); }, close() { seen.push("close"); } }), { signal: c.signal })); c.abort(); await sleep(1); log(seen); } await attempt("pipe bad signal", () => src(1, 0).pipeTo(new WritableStream(), { signal: "x" }));
    { const c = new AbortController(); const t = src(100, 1).pipeThrough(new TransformStream(), { signal: c.signal }); await attempt("through", async () => { let n = 0; for await (const x of t) if (++n === 5) c.abort("thru"); return n; }); }
    { let ctl; const seen = [], w = new WritableStream({ start(c) { ctl = c; }, abort(r) { seen.push("abort " + r, ctl.signal.aborted, ctl.signal.reason); } }); log(ctl.signal instanceof AbortSignal, ctl.signal === ctl.signal, ctl.signal.aborted); ctl.signal.onabort = () => seen.push("event"); await w.abort("w"); log(seen); }
    })().catch((e) => log("FAILED", String(e), e.stack));
    """#

private let blobExpected = #"""
    30 text/plain;charset=utf-8 true [] [object Blob]
    h\u00e9llo\ufffdhi\ufffd\u0000hi\ufffd\u0000i\ufffdin12nullobj
    [104,195,169,108,108,111,239,191,189,104,105,255,0,104,105,255,0,105,255,105,110,49,50,110,117,108,108,111,98,106]
    30 true
    4 a/b [195,169,108,108]
    [108,111,98,106] 3 0 0 30 2 2 2  4
    [169]
    0  0 3   0 null 
    [97,10,98,10,99,10,100,10,10] 4
    Blob(5) threw TypeError TypeError 
    Blob(abc) threw TypeError TypeError 
    Blob(null) threw TypeError TypeError 
    Blob([object Object]) threw TypeError TypeError 
    Blob(true) threw TypeError TypeError 
    Blob options threw TypeError TypeError 
    endings threw TypeError TypeError 
    Blob() threw TypeError TypeError 
    symbol part threw TypeError TypeError 
    detached threw TypeError TypeError 
    text this threw TypeError TypeError 
    size this threw TypeError TypeError 
    true
    true 100000
    0
    50 string
    A 1
    [1,2,3]
    [1,2,3]
    true pic image/x true false abc ["kind"]
    8 65533 3 text/x 5 true true abc false [object File]
    number true 12 0 3 5 undefined
    File() threw TypeError TypeError 
    File call threw TypeError TypeError 
    File 5 threw TypeError TypeError 
    [["a","1"],["b","2"],["a","3"],["f",["File","blob",3,"t/y",false]],["g",["File","a/b\ufffd.txt",3,"text/x",true]],["h",["File","new.txt",3,"text/x",false]],["i",["File","q.bin",1,"",false]]]
    1 ["1","3"] null [] true false true 5 true
    ["a","b","f","g","h","i"]
    ["a","f","g","h","i","zz"] 6 6 new
    ["a",true,1,"f",true,1,"g",true,1,"h",true,1,"i",true,1,"zz",true,1]
    FormData(5) threw TypeError TypeError 
    append 1 threw TypeError TypeError 
    append string name threw TypeError TypeError 
    forEach nothing threw TypeError TypeError 
    FormData() threw TypeError TypeError 
    undefined undefined undefined
    function true [object FormData Iterator] [] function
    {"value":"1","done":false} undefined {"value":"2","done":false} {"done":true} {"done":true}
    [object URLSearchParams Iterator] ["a","1"] [["b","2"],["a","3"]] true
    ["b","a","z"]
    ["1","a",true,true,"2","b",true,true,"3","a",true,true,"9","z",true,true]
    [object Headers Iterator] [["a","1"],["b","2"]] ["1","2"] ["a","b"] {"done":true}
    wrong next threw TypeError TypeError 
    other next threw TypeError TypeError 
    [["a","1"],["b","2"]] {"a":"1","b":"2"} 0
    multipart/form-data; boundary=----formdata-X-N
    ["plain","a\r\nb\r\nc","quo\"te\r\n","v","fi",["n\"a.bin","x/y",[0,1,13,10,45,45,255]],"e",["blob","application/octet-stream",[]]]
    ["--BOUND","Content-Disposition: form-data; name=\"plain\"","","a","b","c","--BOUND","Content-Disposition: form-data; name=\"quo%22te%0D%0A\"","","v","--BOUND","Content-Disposition: form-data; name=\"fi\"; filename=\"n%22a.bin\"","Content-Type: x/y","","\u0000\u0001","--\ufffd","--BOUND","Content-Disposition: form-data; name=\"e\"; filename=\"blob\"","Content-Type: application/octet-stream","","","--BOUND--",""]
    url -> ["a","1","b"," x y","a",""]
    bad type threw TypeError TypeError 
    no type threw TypeError TypeError 
    no boundary threw TypeError TypeError 
    broken threw TypeError TypeError 
    minimal -> ["k","val","f",["z.txt","text/plain","body"]]
    quoted -> ["k",""]
    empty -> []
    a/b
    a/b 9 blob body
    text/plain;charset=utf-8  q/r
    true ["plain","quo\"te\r\n","fi","e"]
    t/t
    gzip true true 31
    cut threw TypeError TypeError 
    junk threw TypeError TypeError 
    deflate true true 
    cut threw TypeError TypeError 
    junk threw TypeError TypeError 
    deflate-raw true true 
    cut threw TypeError TypeError 
    junk threw TypeError TypeError 
    format threw TypeError TypeError 
    no format threw TypeError TypeError 
    true true true []
    [1,2,3,0,0]
    0
    true 30 text/plain;charset=utf-8 true true true 5 true AbortError m 20 true
    clone function threw DOMException DataCloneError 25
    clone symbol threw DOMException DataCloneError 25
    atob threw DOMException InvalidCharacterError 5
    btoa threw DOMException InvalidCharacterError 5
    clone twice threw DOMException DataCloneError 25
    random threw DOMException QuotaExceededError 22
    ["a=1","b=2"] a=1, b=2 [["set-cookie","a=1"],["set-cookie","b=2"],["x","1, 2"]] true
    [["set-cookie","c"],["x","1, 2"]]
    [["x","1, 2"]]
    true [] text/plain;charset=UTF-8 3 [1]
    [["a","b"],["content-type","text/plain;charset=UTF-8"]]
    ab 2 true
    used threw TypeError TypeError 
    used clone threw TypeError TypeError 
      false null
    stream form -> ["1","2"]
    a=b x=y q=1 [["a","b"]]
    bad tuple threw TypeError TypeError 
    bad tuple 2 threw TypeError TypeError 
    status threw RangeError RangeError 
    redirect threw RangeError RangeError 
    http://a/b 201 error
    pipe abort threw DOMException AbortError 20
    ["abort DOMException AbortError","c1","c2","c3","c4","cancel DOMException AbortError"]
    pipe aborted before threw String undefined 
    ["abort early","cancel early"] false false
    pipe idle threw String undefined 
    ["abort idle"] false false
    ["abort idle"]
    pipe end -> undefined
    ["c1","c2","c3","close"]
    pipe bad signal threw TypeError TypeError 
    through threw String undefined 
    true true false
    ["event","abort w",true,"w"]
    """#

private let networkScript = #"""
    import http from "node:http";
    import { createHash } from "node:crypto";
    const lines = [], show = (x) => typeof x === "string" ? x : JSON.stringify(x) ?? String(x);
    globalThis.result = () => lines.join("\n");
    const log = (...a) => { lines.push(a.map(show).join(" ")); };
    const err = (e) => e instanceof DOMException ? `DOMException ${e.name} ${e.code}` : e instanceof Error ? e.constructor.name : "value " + String(e);
    const attempt = async (n, f) => { try { log(n, "->", await f()); } catch (e) { log(n, "threw", err(e)); } };
    const sleep = (ms) => new Promise((r) => setTimeout(r, ms));
    const server = http.createServer((q, r) => {
      if (q.url === "/slow") { r.writeHead(200, { "content-type": "application/octet-stream" }); r.write("first"); const t = setTimeout(() => r.end("second"), 3000); r.on("close", () => clearTimeout(t)); return; }
      if (q.url === "/never") return;
      if (q.url === "/cookies") { r.writeHead(200, { "set-cookie": ["a=1", "b=2"], "x-a": "1" }); return r.end("ok"); }
      if (q.url === "/form") { const b = new FormData(); b.append("k", "v"); b.append("f", new File(["data"], "n.txt", { type: "t/x" })); const res = new Response(b); return res.arrayBuffer().then((a) => { r.writeHead(200, { "content-type": res.headers.get("content-type") }); r.end(Buffer.from(a)); }); }
      const parts = []; q.on("data", (c) => parts.push(c)); q.on("end", () => { r.writeHead(200, { "content-type": "application/json" }); r.end(JSON.stringify({ method: q.method, type: (q.headers["content-type"] ?? "").replace(/boundary=.*/, "boundary=X"), text: Buffer.concat(parts).toString("latin1").replace(/-+formdata-\S+?(--)?\r\n/g, "BOUND$1\r\n") })); });
    });
    server.on("upgrade", (q, s) => {
      s.write("HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Accept: " + createHash("sha1").update(q.headers["sec-websocket-key"] + "258EAFA5-E914-47DA-95CA-C5AB0DC85B11").digest("base64") + "\r\n\r\n");
      let buf = Buffer.alloc(0); const frame = (op, p) => s.write(Buffer.concat([Buffer.from([0x80 | op, p.length]), p]));
      s.on("error", () => 0); s.on("data", (d) => { buf = Buffer.concat([buf, d]); for (;;) { if (buf.length < 6) return; const len = buf[1] & 127; if (len > 125 || buf.length < 6 + len) return; const op = buf[0] & 15, m = buf.subarray(2, 6), p = Buffer.from(buf.subarray(6, 6 + len)); buf = buf.subarray(6 + len); for (let i = 0; i < len; i++) p[i] ^= m[i & 3]; if (op === 8) { frame(8, p); s.end(); return; } if (p.toString() === "burst") { s.write(Buffer.concat(["a", "b", "c"].map((x) => Buffer.from([0x81, 1, x.charCodeAt(0)])).concat(Buffer.from([0x88, 2, 0x0f, 0xa2])))); for (const end = Date.now() + 60; Date.now() < end;); continue; } if (p.toString() === "bye") { frame(8, Buffer.from([0x0f, 0xa1, 0x6f, 0x6b])); continue; } frame(op, p); } });
    });
    await new Promise((done) => server.listen(0, "127.0.0.1", done));
    const base = "http://127.0.0.1:" + server.address().port;
    // signals of fetch
    await attempt("aborted before", () => fetch(base + "/x", { signal: AbortSignal.abort() })); await attempt("aborted with value", () => fetch(base + "/x", { signal: AbortSignal.abort("why") }));
    await attempt("abort in flight", () => { const c = new AbortController(); setTimeout(() => c.abort(), 50); return fetch(base + "/never", { signal: c.signal }); }); await attempt("abort now", () => { const c = new AbortController(); const p = fetch(base + "/never", { signal: c.signal }); c.abort(new RangeError("r")); return p; });
    await attempt("timeout", () => fetch(base + "/never", { signal: AbortSignal.timeout(60) })); await attempt("any", () => { const c = new AbortController(); setTimeout(() => c.abort("one"), 30); return fetch(base + "/never", { signal: AbortSignal.any([c.signal, AbortSignal.timeout(5000)]) }); });
    // A host session, and all sessions on Linux and Windows, give the body at its end.
    if (globalThis.bodyHasParts !== false) {
      await attempt("body abort", async () => { const c = new AbortController(); const r = await fetch(base + "/slow", { signal: c.signal }); const reader = r.body.getReader(); const first = await reader.read(); log(new TextDecoder().decode(first.value)); setTimeout(() => c.abort(), 20); await reader.read(); });
      await attempt("text abort", async () => { const c = new AbortController(); const r = await fetch(base + "/slow", { signal: c.signal }); setTimeout(() => c.abort("stop"), 20); return r.text(); });
    }
    await attempt("abort after end", async () => { const c = new AbortController(); const r = await fetch(base + "/x", { signal: c.signal }); const t = await r.json(); c.abort(); return t.method; });
    await attempt("no signal", async () => (await (await fetch(base + "/x", { signal: null })).json()).method); await attempt("bad signal", () => fetch(base + "/x", { signal: {} })); await attempt("bad Request", () => new Request(base, { signal: 5 }));
    { const c = new AbortController(), r = new Request(base + "/never", { signal: c.signal }); log(r.signal === c.signal, r.signal === r.signal, r.signal.aborted, r.signal instanceof AbortSignal); const p = attempt("request signal", () => fetch(r)); const k = r.clone(); const seen = []; r.signal.onabort = () => seen.push("r"); k.signal.addEventListener("abort", () => seen.push("k")); c.abort(); await p; log(r.signal.aborted, r.signal.reason === c.signal.reason, k.signal.aborted, seen.sort(), new Request(r).signal.aborted, new Request(r, { signal: null }).signal.aborted, new Request(base).signal.aborted); }
    await attempt("override", () => { const r = new Request(base + "/x", { signal: AbortSignal.abort() }); return fetch(r, { signal: null }).then((x) => x.status); });
    // bodies
    const form = new FormData(); form.append("a", "1"); form.append("f", new File(["xyz"], "q.txt", { type: "t/y" })); await attempt("form", async () => (await fetch(base + "/f", { method: "POST", body: form })).json()); await attempt("blob", async () => (await fetch(base + "/f", { method: "PUT", body: new Blob(["blob"], { type: "b/c" }) })).json()); await attempt("params", async () => (await fetch(base + "/f", { method: "POST", body: new URLSearchParams({ a: "b c" }) })).json());
    await attempt("formData()", async () => { const f = await (await fetch(base + "/form")).formData(); return [f.get("k"), f.get("f").name, f.get("f").type, await f.get("f").text()]; }); await attempt("blob()", async () => { const b = await (await fetch(base + "/form")).blob(); return [b.size > 100, b.type.startsWith("multipart/form-data")]; });
    await attempt("cookies", async () => { const r = await fetch(base + "/cookies"); return [r.headers === r.headers, r.headers.get("x-a")]; });
    // sockets
    const url = base.replace("http", "ws") + "/"; await new Promise((done) => { const w = new WebSocket(url), out = []; log(w.readyState, w.binaryType, w.onopen, w instanceof EventTarget, Object.prototype.toString.call(w), w.url === url, WebSocket.OPEN, w.CLOSED, Object.keys(w), w.bufferedAmount); const see = (e) => out.push([e.type, e.constructor.name, e.target === w, e.bubbles]); w.onopen = function (e) { see(e); out.push(this === w); w.send("text é"); w.send(new Uint8Array([1, 2])); w.binaryType = "arraybuffer"; }; let n = 0;
      w.addEventListener("message", async (e) => { see(e); n++; if (typeof e.data === "string") out.push(e.data, e.origin === base.replace("http", "ws"), e.lastEventId, e.ports.length); else if (e.data instanceof ArrayBuffer) out.push("buffer", e.data.byteLength); else out.push("other"); if (n === 2) { w.binaryType = "blob"; w.send(new Blob(["bl"])); w.binaryType = "wrong"; } if (n === 3) { out.push(e.data instanceof Blob, await e.data.text()); w.close(3001, "fin"); out.push(w.readyState); } }); w.onclose = (e) => { see(e); out.push(e.code, e.reason, e.wasClean, w.readyState); log(...out); done(); }; w.onerror = (e) => { see(e); }; });
    await new Promise((done) => { const w = new WebSocket(url); w.addEventListener("open", { handleEvent() { w.send("bye"); } }, { once: true }); w.addEventListener("close", (e) => { log("closed by server", e.code, e.reason, e.wasClean); done(); }); }); await new Promise((done) => { const w = new WebSocket("ws://127.0.0.1:1/"), o = []; w.onerror = (e) => o.push(e.constructor.name, e.type); w.onclose = (e) => { log(...o, e.code, e.wasClean); done(); }; });
    // The connection is closed before the event loop runs again. The socket still gets all events, one after the other.
    await new Promise((done) => { const w = new WebSocket(url), seen = []; w.onopen = () => w.send("burst"); w.onmessage = (e) => { seen.push(e.data, w.readyState); w.send("more"); }; w.onclose = (e) => { log("burst", seen, e.code, w.readyState); done(); }; });
    await attempt("no url", () => new WebSocket()); await attempt("bad url", () => new WebSocket("nope:")); await attempt("send early", () => { const w = new WebSocket("ws://127.0.0.1:1/"); w.onerror = () => 0; w.send("a"); }); await attempt("bad code", () => { const w = new WebSocket("ws://127.0.0.1:1/"); w.onerror = () => 0; w.close(5); }); await attempt("this", () => WebSocket.prototype.url);
    server.closeAllConnections?.(); server.close();
    """#

private let networkExpected = #"""
    aborted before threw DOMException AbortError 20
    aborted with value threw value why
    abort in flight threw DOMException AbortError 20
    abort now threw RangeError
    timeout threw DOMException TimeoutError 23
    any threw value one
    first
    body abort threw DOMException AbortError 20
    text abort threw value stop
    abort after end -> GET
    no signal -> GET
    bad signal threw TypeError
    bad Request threw TypeError
    false true false true
    request signal threw DOMException AbortError 20
    true true true ["k","r"] true false false
    override -> 200
    form -> {"method":"POST","type":"multipart/form-data; boundary=X","text":"BOUND\r\nContent-Disposition: form-data; name=\"a\"\r\n\r\n1\r\nBOUND\r\nContent-Disposition: form-data; name=\"f\"; filename=\"q.txt\"\r\nContent-Type: t/y\r\n\r\nxyz\r\nBOUND--\r\n"}
    blob -> {"method":"PUT","type":"b/c","text":"blob"}
    params -> {"method":"POST","type":"application/x-www-form-urlencoded;charset=UTF-8","text":"a=b+c"}
    formData() -> ["v","n.txt","t/x","data"]
    blob() -> [true,true]
    cookies -> [true,"1"]
    0 blob null true [object WebSocket] true 1 3 [] 0
    ["open","Event",true,false] true ["message","MessageEvent",true,false] text é true  0 ["message","MessageEvent",true,false] buffer 2 ["message","MessageEvent",true,false] other true bl 2 ["close","CloseEvent",true,false] 3001 fin true 3
    closed by server 4001 ok true
    ErrorEvent error 1006 false
    burst ["a",1,"b",1,"c",1] 4002 3
    no url threw TypeError
    bad url threw DOMException SyntaxError 12
    send early threw DOMException InvalidStateError 11
    bad code threw DOMException InvalidAccessError 15
    this threw TypeError
    """#

private let textScript = #"""
    import util from "node:util";
    const lines = [];
    globalThis.result = () => lines.join("\n");
    const show = (n, v, o) => lines.push(n + ":" + util.inspect(v, o).replace(/(timeStamp|lastModified): [\d.]+/g, "$1: N").replace(/\n +at .*/g, ""));
    const controller = new AbortController(), target = new EventTarget(), event = new Event("click", { bubbles: true, cancelable: true });
    const form = new FormData(); form.append("a", "1"); form.append("f", new Blob(["x"]));
    const values = {
      event, custom: new CustomEvent("c", { detail: { a: 1 } }), message: new MessageEvent("m", { data: [1], origin: "o" }),
      close: new CloseEvent("close", { code: 3, reason: "r" }), error: new ErrorEvent("err", { message: "m", error: 5 }), target, controller, signal: controller.signal,
      exception: new DOMException("msg", "AbortError"), empty: new DOMException(""), cause: new DOMException("x", { name: "N", cause: 1 }),
      blob: new Blob(["ab"], { type: "a/b" }), file: new File(["abc"], "n.txt"), noForm: new FormData(), form, formEntries: form.entries(), formKeys: form.keys(),
      params: new URLSearchParams("a=1&b=2").entries(), names: new URLSearchParams("a=1&b=2").keys(), headerValues: new Headers({ a: "1" }).values(), headers: new Headers({ a: "1" }).entries(),
    };
    for (const [n, v] of Object.entries(values)) { show(n, v); show(n + " in object", { v }); show(n + " too deep", { x: { v } }, { depth: 1 }); show(n + " not compact", v, { compact: false }); }
    for (const v of [new CompressionStream("gzip"), new DecompressionStream("deflate")]) { show("stream", v); show("stream in object", { v }); show("stream not compact", v, { compact: false }); }
    controller.abort("because"); show("aborted", controller.signal); show("aborted controller", controller); show("any", AbortSignal.any([controller.signal]));
    class Store extends EventTarget { x = 1; } class Tick extends Event { constructor() { super("z"); this.q = 1; } } class Part extends Blob { k = 2; }
    event.extra = 1; for (const v of [new Store(), new Tick(), new Part(), event]) show("subclass", v);
    const socket = new WebSocket("ws://127.0.0.1:1/"); socket.onerror = () => 0; show("socket", socket); show("crypto", [crypto, crypto.subtle]);
    """#

private let textExpected = #"""
    event:Event {
      type: 'click',
      defaultPrevented: false,
      cancelable: true,
      timeStamp: N
    }
    event in object:{
      v: Event {
        type: 'click',
        defaultPrevented: false,
        cancelable: true,
        timeStamp: N
      }
    }
    event too deep:{ x: { v: Event } }
    event not compact:Event {
      type: 'click',
      defaultPrevented: false,
      cancelable: true,
      timeStamp: N
    }
    custom:CustomEvent {
      type: 'c',
      defaultPrevented: false,
      cancelable: false,
      timeStamp: N
    }
    custom in object:{
      v: CustomEvent {
        type: 'c',
        defaultPrevented: false,
        cancelable: false,
        timeStamp: N
      }
    }
    custom too deep:{ x: { v: CustomEvent } }
    custom not compact:CustomEvent {
      type: 'c',
      defaultPrevented: false,
      cancelable: false,
      timeStamp: N
    }
    message:MessageEvent {
      type: 'm',
      defaultPrevented: false,
      cancelable: false,
      timeStamp: N
    }
    message in object:{
      v: MessageEvent {
        type: 'm',
        defaultPrevented: false,
        cancelable: false,
        timeStamp: N
      }
    }
    message too deep:{ x: { v: MessageEvent } }
    message not compact:MessageEvent {
      type: 'm',
      defaultPrevented: false,
      cancelable: false,
      timeStamp: N
    }
    close:CloseEvent {
      type: 'close',
      defaultPrevented: false,
      cancelable: false,
      timeStamp: N
    }
    close in object:{
      v: CloseEvent {
        type: 'close',
        defaultPrevented: false,
        cancelable: false,
        timeStamp: N
      }
    }
    close too deep:{ x: { v: CloseEvent } }
    close not compact:CloseEvent {
      type: 'close',
      defaultPrevented: false,
      cancelable: false,
      timeStamp: N
    }
    error:ErrorEvent {
      type: 'err',
      defaultPrevented: false,
      cancelable: false,
      timeStamp: N
    }
    error in object:{
      v: ErrorEvent {
        type: 'err',
        defaultPrevented: false,
        cancelable: false,
        timeStamp: N
      }
    }
    error too deep:{ x: { v: ErrorEvent } }
    error not compact:ErrorEvent {
      type: 'err',
      defaultPrevented: false,
      cancelable: false,
      timeStamp: N
    }
    target:EventTarget {}
    target in object:{ v: EventTarget {} }
    target too deep:{ x: { v: EventTarget } }
    target not compact:EventTarget {}
    controller:AbortController { signal: AbortSignal { aborted: false } }
    controller in object:{ v: AbortController { signal: AbortSignal { aborted: false } } }
    controller too deep:{ x: { v: AbortController {} } }
    controller not compact:AbortController {
      signal: AbortSignal {
        aborted: false
      }
    }
    signal:AbortSignal { aborted: false }
    signal in object:{ v: AbortSignal { aborted: false } }
    signal too deep:{ x: { v: [AbortSignal] } }
    signal not compact:AbortSignal {
      aborted: false
    }
    exception:DOMException [AbortError]: msg
    exception in object:{
      v: DOMException [AbortError]: msg
    }
    exception too deep:{
      x: {
        v: DOMException [AbortError]: msg
      }
    }
    exception not compact:DOMException [AbortError]: msg
    empty:DOMException [Error]
    empty in object:{
      v: DOMException [Error]
    }
    empty too deep:{
      x: {
        v: DOMException [Error]
      }
    }
    empty not compact:DOMException [Error]
    cause:N: x
      [cause]: 1
    }
    cause in object:{
      v: N: x
        [cause]: 1
      }
    }
    cause too deep:{ x: { v: [DOMException] } }
    cause not compact:N: x
      [cause]: 1
    }
    blob:Blob { size: 2, type: 'a/b' }
    blob in object:{ v: Blob { size: 2, type: 'a/b' } }
    blob too deep:{ x: { v: [Blob] } }
    blob not compact:Blob {
      size: 2,
      type: 'a/b'
    }
    file:File { size: 3, type: '', name: 'n.txt', lastModified: N }
    file in object:{
      v: File { size: 3, type: '', name: 'n.txt', lastModified: N }
    }
    file too deep:{ x: { v: [File] } }
    file not compact:File {
      size: 3,
      type: '',
      name: 'n.txt',
      lastModified: N
    }
    noForm:FormData {}
    noForm in object:{ v: FormData {} }
    noForm too deep:{ x: { v: FormData {} } }
    noForm not compact:FormData {}
    form:FormData {
      a: '1',
      f: File { size: 1, type: '', name: 'blob', lastModified: N }
    }
    form in object:{
      v: FormData {
        a: '1',
        f: File { size: 1, type: '', name: 'blob', lastModified: N }
      }
    }
    form too deep:{
      x: {
        v: FormData {
          a: '1',
          f: File { size: 1, type: '', name: 'blob', lastModified: N }
        }
      }
    }
    form not compact:FormData {
      a: '1',
      f: File {
        size: 1,
        type: '',
        name: 'blob',
        lastModified: N
      }
    }
    formEntries:Object [FormData Iterator] {}
    formEntries in object:{ v: Object [FormData Iterator] {} }
    formEntries too deep:{ x: { v: Object [FormData Iterator] {} } }
    formEntries not compact:Object [FormData Iterator] {}
    formKeys:Object [FormData Iterator] {}
    formKeys in object:{ v: Object [FormData Iterator] {} }
    formKeys too deep:{ x: { v: Object [FormData Iterator] {} } }
    formKeys not compact:Object [FormData Iterator] {}
    params:URLSearchParams Iterator { [ 'a', '1' ], [ 'b', '2' ] }
    params in object:{ v: URLSearchParams Iterator { [ 'a', '1' ], [ 'b', '2' ] } }
    params too deep:{ x: { v: [Object] } }
    params not compact:URLSearchParams Iterator {
      [
      'a',
      '1'
    ],
      [
      'b',
      '2'
    ] }
    names:URLSearchParams Iterator { 'a', 'b' }
    names in object:{ v: URLSearchParams Iterator { 'a', 'b' } }
    names too deep:{ x: { v: [Object] } }
    names not compact:URLSearchParams Iterator {
      'a',
      'b' }
    headerValues:Object [Headers Iterator] {}
    headerValues in object:{ v: Object [Headers Iterator] {} }
    headerValues too deep:{ x: { v: Object [Headers Iterator] {} } }
    headerValues not compact:Object [Headers Iterator] {}
    headers:Object [Headers Iterator] {}
    headers in object:{ v: Object [Headers Iterator] {} }
    headers too deep:{ x: { v: Object [Headers Iterator] {} } }
    headers not compact:Object [Headers Iterator] {}
    stream:CompressionStream {
      readable: ReadableStream { locked: false, state: 'readable', supportsBYOB: false },
      writable: WritableStream { locked: false, state: 'writable' }
    }
    stream in object:{
      v: CompressionStream {
        readable: ReadableStream { locked: false, state: 'readable', supportsBYOB: false },
        writable: WritableStream { locked: false, state: 'writable' }
      }
    }
    stream not compact:CompressionStream {
      readable: ReadableStream {
        locked: false,
        state: 'readable',
        supportsBYOB: false
      },
      writable: WritableStream {
        locked: false,
        state: 'writable'
      }
    }
    stream:DecompressionStream {
      readable: ReadableStream { locked: false, state: 'readable', supportsBYOB: false },
      writable: WritableStream { locked: false, state: 'writable' }
    }
    stream in object:{
      v: DecompressionStream {
        readable: ReadableStream { locked: false, state: 'readable', supportsBYOB: false },
        writable: WritableStream { locked: false, state: 'writable' }
      }
    }
    stream not compact:DecompressionStream {
      readable: ReadableStream {
        locked: false,
        state: 'readable',
        supportsBYOB: false
      },
      writable: WritableStream {
        locked: false,
        state: 'writable'
      }
    }
    aborted:AbortSignal { aborted: true }
    aborted controller:AbortController { signal: AbortSignal { aborted: true } }
    any:AbortSignal { aborted: true }
    subclass:Store {}
    subclass:Tick {
      type: 'z',
      defaultPrevented: false,
      cancelable: false,
      timeStamp: N
    }
    subclass:Blob { size: 0, type: '' }
    subclass:Event {
      type: 'click',
      defaultPrevented: false,
      cancelable: true,
      timeStamp: N
    }
    socket:WebSocket {}
    crypto:[ Crypto {}, SubtleCrypto {} ]
    """#

private let firstUseScript = #"""
    const programs = [
      async () => new Blob(["a", new Uint8Array([98])]).text(),
      async () => new Response(new Blob(["abc"]).stream()).text(),
      async () => { let n = 0; for await (const c of new Blob(["x".repeat(70000)]).stream()) n += c.length; return n; },
      async () => (await new Response("a=1&b=2", { headers: { "content-type": "application/x-www-form-urlencoded" } }).formData()).get("b"),
      async () => new Response(new URLSearchParams("a=b")).text(),
      async () => { const f = new FormData(); f.append("k", "v"); return (await new Response(f).formData()).get("k"); },
      async () => (await new Request("http://a/b", { method: "POST", body: "text" }).blob()).size,
      async () => { const r = new Response("abc"), k = r.clone(); return [await r.text(), await k.text()].join(); },
      async () => { const r = new Request("http://a/", { method: "POST", body: new Blob(["abc"]).stream(), duplex: "half" }), k = r.clone(); return [await r.text(), await k.text()].join(); },
      async () => new Response(new Blob(["packed"]).stream().pipeThrough(new CompressionStream("gzip")).pipeThrough(new DecompressionStream("gzip"))).text(),
      async () => { const t = new TransformStream(), w = t.writable.getWriter(); w.write("q"); w.close(); let s = ""; for await (const c of t.readable) s += c; return s; },
      async () => { let s = ""; for await (const c of new Blob(["h\u00e9"]).stream().pipeThrough(new TextDecoderStream())) s += c; return s; },
      async () => { const c = new AbortController(); c.abort(); return fetch("http://127.0.0.1:1/", { signal: c.signal }).catch((e) => e.name); },
      async () => fetch("http://127.0.0.1:1/", { method: "POST", body: new Blob(["abc"]) }).catch((e) => e.name),
      async () => fetch("nothing").catch((e) => e.name),
      async () => new Headers([["a", "1"], ["B", "2"]]).get("b") + [...new Headers({ x: "1" })].join(),
      async () => new URL("b?c=1", "http://a/").href + new URL("http://a/?q=1&q=2").searchParams.getAll("q"),
      async () => [...new URLSearchParams({ a: 1, b: "x y" })].join(";") + new URLSearchParams([["a", "b"]]),
      async () => { try { new URL("bad"); } catch (e) { return e.name; } },
      async () => structuredClone(new File(["abc"], "n.txt", { type: "a/b" })).name + structuredClone(new DOMException("m", "AbortError")).code,
      async () => { try { atob("*"); } catch (e) { return e.name + (e instanceof DOMException); } },
      async () => { try { structuredClone(() => 1); } catch (e) { return e.name + e.code; } },
      async () => { let s = ""; const t = new EventTarget(); t.addEventListener("a", (e) => { s += e.type + e.detail; }); t.dispatchEvent(new CustomEvent("a", { detail: 3 })); return s; },
      async () => AbortSignal.any([AbortSignal.abort("x"), new AbortController().signal]).reason,
      async () => { try { AbortSignal.abort().throwIfAborted(); } catch (e) { return e.name; } },
      async () => new Promise((done) => { AbortSignal.timeout(1).onabort = (e) => done(e.target.reason.name); setTimeout(() => done("late"), 1000); }),
      async () => new Promise((done) => { new WebSocket("ws://127.0.0.1:1/").onclose = (e) => done(e.type + e.code); }),
      async () => { try { new WebSocket("nothing:"); } catch (e) { return e.name; } },
      async () => { const r = new ReadableStream({ start(c) { c.enqueue(1); c.close(); } }), [a, b] = r.tee(); let n = 0; for await (const x of a) n += x; for await (const x of b) n += x; return n; },
      async () => { let s = ""; await new Blob(["ab"]).stream().pipeTo(new WritableStream({ write(c) { s += c.length; }, close() { s += "end"; } })); return s; },
      async () => { let s = ""; for await (const c of ReadableStream.from(["a", "b"])) s += c; return s + new CountQueuingStrategy({ highWaterMark: 4 }).highWaterMark; },
      async () => { const e = new TextEncoderStream(), w = e.writable.getWriter(); w.write("h\u00e9"); w.close(); let n = 0; for await (const c of e.readable) n += c.length; return n; },
    ];
    let answer;
    globalThis.run = (i) => { programs[i]().then((x) => { answer = String(x); }, (e) => { answer = "failed " + e; }); };
    globalThis.result = () => answer;
    """#

private let firstUseExpected = #"""
    ab
    abc
    70000
    2
    a=b
    v
    4
    abc,abc
    abc,abc
    packed
    q
    hé
    AbortError
    TypeError
    TypeError
    2x,1
    http://a/b?c=11,2
    a,1;b,x ya=b
    TypeError
    n.txt20
    InvalidCharacterErrortrue
    DataCloneError25
    a3
    x
    AbortError
    TimeoutError
    close1006
    SyntaxError
    2
    2end
    ab4
    3
    """#

/// Objects with state, and a function that uses all of them. The copies of a VM must give the same log.
private let savedScript = #"""
    var log = [];
    var controller = new AbortController(), signal = controller.signal, any = AbortSignal.any([signal]), target = new EventTarget();
    target.addEventListener("x", (e) => log.push("x" + e.detail));
    target.addEventListener("x", () => log.push("once"), { once: true });
    target.addEventListener("x", () => log.push("until abort"), { signal });
    signal.addEventListener("abort", () => log.push("abort " + signal.reason));
    any.onabort = function (e) { log.push("any " + any.reason + " " + (this === any) + " " + e.type); };
    var blob = new Blob(["h\u00e9", new Uint8Array([33, 34])], { type: "A/B" }), file = new File([blob, "."], "f.txt", { lastModified: 5 });
    var form = new FormData(); form.append("f", file); form.append("a", "1"); form.append("a", "2");
    var formEntries = form.entries(), params = new URLSearchParams("a=1&b=2&c=3").keys(), headers = new Headers({ a: "1", b: "2" }).values();
    formEntries.next(); params.next(); headers.next();
    var error = new DOMException("message", "TimeoutError"), url = new URL("http://a/b?c=1"), text = "", output = [];
    var zip = new CompressionStream("gzip"), writer = zip.writable.getWriter(), unzip = new DecompressionStream("gzip"), unzipped = "";
    (async () => { const decoder = new TextDecoder(); for await (const part of unzip.readable) unzipped += decoder.decode(part, { stream: true }); })();
    (async () => { const w = unzip.writable.getWriter(); for await (const part of zip.readable) for (const byte of part) await w.write(new Uint8Array([byte])); await w.close(); log.push(unzipped.length + unzipped.slice(-6)); })();
    for (let i = 0; i < 20; i++) writer.write(new TextEncoder().encode("line " + i + "\n"));
    async function use() {
      target.dispatchEvent(new CustomEvent("x", { detail: 1 })); controller.abort("reason"); target.dispatchEvent(new CustomEvent("x", { detail: 2 }));
      log.push(form.get("f") === file, [...formEntries].join(), [...params].join(), [...headers].join(), error.name + error.code + (error instanceof DOMException), url.searchParams.get("c"));
      log.push(blob.type, file.size, await file.text(), file.lastModified, file instanceof File, structuredClone(file).name, await new Response(form).formData().then((f) => f.getAll("a").join()));
      writer.write(new TextEncoder().encode("end\n")); await writer.close();
    }
    """#

private let savedExpected = "x1|once|until abort|abort reason|any reason true abort|x2|true|a,1,a,2|b,c|2|TimeoutError23true|1|a/b|6|h\u{e9}!\".|5|true|f.txt|1,2|1549\nend\n"

@Suite("Web classes")
struct WebClassesTests {
    private static let nurseries = [(2 * 1024 * 1024, false), (4096, false), (32_768, true)]

    private func result(_ vm: JSVM) throws -> String? {
        try vm.drainEventLoop()
        return vm.readString(try vm.evaluate("result()"))
    }

    /// Records an issue for each line that is different.
    private func expectLines(_ actual: String?, _ expected: [String], _ label: String) {
        let lines = (actual ?? "").split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        #expect(lines.count == expected.count, "\(label)")
        for (line, expectedLine) in zip(lines, expected) where line != expectedLine {
            Issue.record("\(label): got «\(line)», expected «\(expectedLine)»")
        }
    }

    private func lines(_ expected: String) -> [String] { expected.split(separator: "\n", omittingEmptySubsequences: false).map(String.init) }

    @Test("events, signals, blobs, forms, bodies, and compression are the same as in Node.js", arguments: ["interpreter", "mapped image", "JIT", "AOT with UBSan"])
    func matchesNode(mode: String) throws {
        for (name, script, expected) in [("events", eventScript, eventExpected), ("blobs", blobScript, blobExpected)] {
            let bytecode = try JSCompiler.compile(script, moduleName: name)
            let aotLib = mode == "AOT with UBSan" ? try ClangAOTDriver.compileAndLoad(bytecode, ubsan: true) : nil
            defer { withExtendedLifetime(aotLib) {} }
            let image = bytecode.serialized()
            for (nurseryBytes, gcStress) in Self.nurseries {
                let vm = JSVM(nurseryBytes: nurseryBytes, oldSemiSpaceBytes: 8 * 1024 * 1024)
                try vm.installWebGlobals()
                vm.jitEnabled = mode == "JIT"
                vm.heap.gcStress = gcStress
                let loaded = mode == "mapped image"
                    ? try vm.loadMappedModule(image.withUnsafeBytes { try MappedBytecodeImage(copying: $0, verifyChecksum: true) }, sourceURL: name)
                    : try vm.loadModule(bytecode, sourceURL: name)
                if let aotLib { try vm.registerAOTModule(aotLib.modulePointer, for: loaded) }
                _ = try vm.run(loaded)
                expectLines(try result(vm), lines(expected), "\(name), \(mode), nursery: \(nurseryBytes), GC stress: \(gcStress)")
            }
        }
    }

    private func runModule(_ source: String, nurseryBytes: Int, gcStress: Bool, jit: Bool, session: URLSession? = nil, setup: String? = nil) throws -> JSVM {
        let vm = JSVM(nurseryBytes: nurseryBytes, oldSemiSpaceBytes: 8 * 1024 * 1024)
        vm.dynamicCodeCompiler = .javaScript
        try vm.installWebGlobals(options: WebGlobalsOptions(urlSession: session))
        try vm.installNodeBuiltins()
        vm.jitEnabled = jit
        vm.heap.gcStress = gcStress
        if let setup { _ = try vm.evaluate(setup) }
        _ = try vm.evaluateModule(source)
        return vm
    }

    @Test("signals and bodies of fetch, and WebSocket, with a local server", arguments: [
        (2 * 1024 * 1024, false, false, true), (4096, false, true, true), (32_768, true, false, true), (2 * 1024 * 1024, false, false, false), (32_768, true, false, false),
    ])
    func network(nurseryBytes: Int, gcStress: Bool, jit: Bool, streams: Bool) throws {
        #if canImport(FoundationNetworking)
        let streams = false
        #endif
        let vm = try runModule(
            networkScript, nurseryBytes: nurseryBytes, gcStress: gcStress, jit: jit, session: streams ? nil : URLSession.shared,
            setup: "globalThis.bodyHasParts = \(streams)")
        let expected = lines(networkExpected).filter { line in streams || !["first", "body abort", "text abort"].contains { line.hasPrefix($0) } }
        expectLines(try result(vm), expected, "nursery: \(nurseryBytes), GC stress: \(gcStress), body in parts: \(streams)")
    }

    @Test("the text of the objects is the text of Node.js")
    func text() throws {
        for (nurseryBytes, gcStress) in Self.nurseries {
            let vm = try runModule(textScript, nurseryBytes: nurseryBytes, gcStress: gcStress, jit: false)
            expectLines(vm.readString(try vm.evaluate("result()")), lines(textExpected), "nursery: \(nurseryBytes), GC stress: \(gcStress)")
        }
    }

    @Test("each class can be the first one that a program uses")
    func firstUse() throws {
        let expected = firstUseExpected.split(separator: "\n").map(String.init)
        for (nurseryBytes, gcStress) in Self.nurseries.dropFirst() {
            for (index, text) in expected.enumerated() {
                let vm = JSVM(nurseryBytes: nurseryBytes, oldSemiSpaceBytes: 8 * 1024 * 1024)
                try vm.installWebGlobals()
                vm.heap.gcStress = gcStress
                _ = try vm.evaluate(firstUseScript)
                _ = try vm.evaluate("run(\(index))")
                #expect(try result(vm) == text, "program \(index), nursery: \(nurseryBytes), GC stress: \(gcStress)")
            }
        }
    }

    @Test("forks, rollbacks, and snapshots have copies of the state")
    func savedState() throws {
        for gcStress in [false, true] {
            let vm = JSVM()
            try vm.installWebGlobals()
            _ = try vm.evaluate(savedScript)
            vm.heap.gcStress = gcStress
            try vm.drainEventLoop()
            let checkpoint = try vm.checkpoint()
            let snapshot = try vm.serializeSnapshot()
            func finish(_ vm: JSVM) throws -> String? {
                vm.heap.gcStress = gcStress
                _ = try vm.evaluate("use()")
                try vm.drainEventLoop()
                return vm.readString(try vm.evaluate("log.join('|')"))
            }
            #expect(textDifference(try finish(vm), savedExpected) == nil, "GC stress: \(gcStress)")
            try vm.rollback(to: checkpoint)
            for (label, other) in [("rollback", vm), ("fork", try checkpoint.fork()), ("snapshot", try JSVM(snapshotData: snapshot))] {
                let difference = textDifference(try finish(other), savedExpected)
                #expect(difference == nil, "\(label), GC stress: \(gcStress): \(difference ?? "")")
            }
        }
    }

    @Test("the behavior of the standards where Node.js is different")
    func standards() throws {
        let vm = JSVM()
        try vm.installWebGlobals()
        _ = try vm.evaluate(#"""
            var log = [], name = (f) => { try { return String(f()); } catch (e) { return e.name; } };
            log.push([new Event("a"), new EventTarget(), new AbortController().signal, new AbortController(), new FormData(), new URL("http://a"), new Headers()].map((x) => name(() => structuredClone(x))).join());
            log.push(new Blob([], { type: "TEXT/Plain" }).type, new File([], "a", { type: "\u00e9" }).type.length);
            { const c = new AbortController(), r = new Request("http://a", { signal: c.signal }), order = []; r.signal.onabort = () => order.push(1); r.clone().signal.onabort = () => order.push(2); c.signal.onabort = () => order.push(3); c.abort(); log.push(order.join()); }
            // Script code cannot see or change the state.
            { const b = new Blob(["abc"]); log.push(Reflect.ownKeys(b).length, JSON.stringify(b), JSON.stringify({ ...b }), name(() => new Proxy(b, {}).size), Object.getOwnPropertyNames(new Event("a")).join()); Object.freeze(b); log.push(b.size, name(() => { b.x = 1; return b.x; })); }
            { const t = Object.freeze(new EventTarget()); let n = 0; t.addEventListener("a", () => n++); t.dispatchEvent(new Event("a")); log.push(n); }
            { const e = Object.freeze(new Event("a", { cancelable: true })), t = new EventTarget(); t.addEventListener("a", (e) => e.preventDefault()); log.push(t.dispatchEvent(e), e.defaultPrevented); }
            { const e = new Event("a"), t = new EventTarget(); t.addEventListener("a", () => log.push(name(() => t.dispatchEvent(e)))); t.dispatchEvent(e); }
            log.push(Object.prototype.toString.call(crypto), Object.prototype.toString.call(performance), Object.prototype.toString.call(console), typeof Crypto, name(() => new Performance()));
            """#)
        #expect(vm.readString(try vm.evaluate("log.join('|')")) == "DataCloneError,DataCloneError,DataCloneError,DataCloneError,DataCloneError,DataCloneError,DataCloneError"
            + "|text/plain|0|3,1,2|0|{}|{}|TypeError||3|undefined|1|false|true|InvalidStateError|[object Crypto]|[object Performance]|[object console]|function|TypeError")
    }

    private final class ErrorLog: UncaughtErrorHandler {
        var all: [String] = []
        func unhandledRejection(_ vm: JSVM, promise: JSValue, reason: JSValue) throws { all.append("rejected " + vm.toDisplayString(reason)) }
        func rejectionHandled(_ vm: JSVM, promise: JSValue) throws {}
        func uncaughtException(_ vm: JSVM, error: JSValue) throws { all.append(vm.toDisplayString(error)) }
    }

    @Test("an error in a listener goes to the host, and the other listeners run")
    func errorsInListeners() throws {
        for gcStress in [false, true] {
            let vm = JSVM(), errors = ErrorLog()
            try vm.installWebGlobals()
            vm.uncaughtErrorHandler = errors
            vm.heap.gcStress = gcStress
            _ = try vm.evaluate(#"""
                var log = [], target = new EventTarget(), controller = new AbortController();
                target.addEventListener("a", () => { throw 1; }); target.addEventListener("a", { get handleEvent() { throw 2; } }); target.addEventListener("a", {}); target.addEventListener("a", () => log.push("last"));
                controller.signal.onabort = () => { throw 3; }; controller.signal.addEventListener("abort", () => log.push("signal"));
                log.push(target.dispatchEvent(new Event("a"))); controller.abort(); log.push("end");
                """#)
            try vm.drainEventLoop()
            #expect(vm.readString(try vm.evaluate("log.join()")) == "last,true,signal,end")
            #expect(errors.all.count == 4 && errors.all[0] == "1" && errors.all[1] == "2" && errors.all[2].contains("TypeError") && errors.all[3] == "3", "\(errors.all)")
        }
    }

    @Test("the classes are lazy, and a second installation keeps them")
    func installation() throws {
        let vm = JSVM()
        try vm.installWebGlobals(options: .sandboxed)
        #expect(!vm.builtinInstallLog.contains { $0.key.hasPrefix("chamois.lazy.web.") })
        _ = try vm.evaluate("var B = Blob, U = URL; URLSearchParams = 5; ReadableStream = 6;")
        try vm.installWebGlobals()
        try vm.installWebGlobals()
        #expect(vm.readString(try vm.evaluate("[B === Blob, U === URL, URLSearchParams, ReadableStream, typeof WritableStream, typeof fetch, typeof File, 'WebSocket' in globalThis, new U('http://a?b=1').searchParams.get('b')].join()"))
            == "true,true,5,6,function,function,function,true,1")
        let names = "CloseEvent,CompressionStream,CustomEvent,ErrorEvent,EventTarget,FormData,Headers,MessageEvent,TransformStream"
        #expect(vm.readString(try vm.evaluate("Object.keys(globalThis).filter((k) => /Event|Stream|Form|Head|chamois|__ch/.test(k)).join() + '\(names)'.split(',').every((k) => typeof globalThis[k] === 'function')")) == "true")
    }

    @Test("a signal with a time limit does not keep the event loop running")
    func timeouts() throws {
        let vm = JSVM()
        try vm.installWebGlobals()
        _ = try vm.evaluate("var log = [], long = AbortSignal.timeout(100000), short = AbortSignal.timeout(1); long.onabort = short.onabort = (e) => log.push(e.target.reason.name);")
        let start = Date()
        try vm.drainEventLoop()
        #expect(Date().timeIntervalSince(start) < 50)
        _ = try vm.evaluate("setTimeout(() => log.push('timer'), 20)")
        try vm.drainEventLoop()
        #expect(vm.readString(try vm.evaluate("log.join()")) == "TimeoutError,timer")
    }

    @Test("compression streams with chunks of many sizes, and node:zlib")
    func compression() throws {
        let vm = try runModule(#"""
            import zlib from "node:zlib";
            const lines = []; globalThis.result = () => lines.join("\n");
            let seed = 9; const random = () => (seed = (seed * 1103515245 + 12345) & 0x7fffffff) >>> 8;
            const words = Array.from({ length: 300 }, () => random().toString(36)), parts = [];
            while (parts.length < 30000) parts.push(words[random() % 300]);
            const noise = new Uint8Array(150000).map(random), inputs = [new Uint8Array(0), new Uint8Array([1]), new TextEncoder().encode(parts.join(" ")), noise, new Uint8Array(400000)];
            const all = async (stream) => new Uint8Array(await new Response(stream).arrayBuffer());
            const chunks = (bytes, size) => { let at = 0; return new ReadableStream({ pull(c) { if (at >= bytes.length) return c.close(); c.enqueue(bytes.slice(at, at += size)); } }); };
            const same = (a, b) => a.length === b.length && Buffer.compare(a, b) === 0;
            const nodeNames = { gzip: ["gzipSync", "gunzipSync"], deflate: ["deflateSync", "inflateSync"], "deflate-raw": ["deflateRawSync", "inflateRawSync"] };
            for (const [format, [pack, unpack]] of Object.entries(nodeNames)) for (const input of inputs) {
              const line = [format, input.length];
              for (const size of [1000, 70000, 1000000]) {
                const packed = await all(chunks(input, size).pipeThrough(new CompressionStream(format)));
                line.push(same(zlib[unpack](packed), input), packed.length < input.length + 200);
              }
              const packed = zlib[pack](input);
              for (const size of [packed.length > 5000 ? 777 : 1, 40000, 1000000]) line.push(same(await all(chunks(packed, size).pipeThrough(new DecompressionStream(format))), input));
              for (const bad of [packed.subarray(0, -1), Buffer.concat([packed, Buffer.from([0])])]) line.push(await all(chunks(bad, 5000).pipeThrough(new DecompressionStream(format))).then(() => "no error", (e) => e.name));
              lines.push(line.join());
            }
            """#, nurseryBytes: 2 * 1024 * 1024, gcStress: false, jit: false)
        let expected = ["gzip", "deflate", "deflate-raw"].flatMap { format in
            [0, 1, nil, 150_000, 400_000].map { (length: Int?) in (format, length) }
        }
        let lines = try #require(try result(vm)).split(separator: "\n").map(String.init)
        #expect(lines.count == expected.count)
        for (line, (format, length)) in zip(lines, expected) {
            let end = String(repeating: ",true", count: 9) + ",TypeError,TypeError"
            #expect(line.hasPrefix(length.map { "\(format),\($0)," } ?? format) && line.hasSuffix(end), "\(line)")
        }
    }

    private final class FixedResponse: URLProtocol, @unchecked Sendable {
        override class func canInit(with request: URLRequest) -> Bool { true }
        override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
        override func startLoading() {
            client?.urlProtocol(self, didReceive: HTTPURLResponse(url: request.url!, statusCode: 201, httpVersion: "HTTP/1.1", headerFields: [:])!, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: Data("fixed".utf8))
            client?.urlProtocolDidFinishLoading(self)
        }
        override func stopLoading() {}
    }

    @Test("fetch uses the session of the last installation, also in a fork")
    func session() throws {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [FixedResponse.self]
        let vm = JSVM()
        try vm.installWebGlobals()
        _ = try vm.evaluate("var f = fetch;")
        try vm.installWebGlobals(options: WebGlobalsOptions(urlSession: URLSession(configuration: configuration)))
        for (label, vm) in [("VM", vm), ("fork", try vm.fork())] {
            let text = try vm.awaitPromise(try vm.evaluate("f('http://127.0.0.1:1/').then(async (r) => r.status + await r.text() + (f === fetch))"))
            #expect(vm.readString(text) == "201fixedtrue", "\(label)")
        }
    }

    #if canImport(FoundationNetworking) && !os(Windows)
    /// On Linux and Windows, the library stopped the process when a request ended while a `cancel()` waited for the cache of the
    /// session (LLP 0007, Web Classes, item 10). Nothing listens on the port, so each request ends at once. The error needs a
    /// busy computer, so other threads use all processors for this time. All threads stop at a fixed time and do not wait for the
    /// thread pool, because hundreds of other tests use it. The test does not run on Windows: many sockets that close at the same
    /// time can stop the process there (swift-corelibs-libdispatch, pull requests 772 and 979).
    @Test("a request can be cancelled directly after its start", arguments: [false, true])
    func cancelAfterStart(hasHostSession: Bool) async {
        struct Session: @unchecked Sendable { let value: AnyObject? }
        let session = Session(value: hasHostSession ? HTTPTask.session(for: URLSession(configuration: .default)) : nil)
        let counts = ChamoisLock(initialState: (started: 0, ended: 0, running: 4))
        let last = Date().addingTimeInterval(2)
        await withCheckedContinuation { continuation in
            for _ in 0..<2 * ProcessInfo.processInfo.activeProcessorCount {
                Thread.detachNewThread { while Date() < last {} }
            }
            for _ in 0..<4 {
                Thread.detachNewThread {
                    let request = HTTPRequest(url: "http://127.0.0.1:1/", method: "GET", headers: [], body: nil)
                    while Date() < last {
                        let end = DispatchSemaphore(value: 0)
                        counts.withLock { $0.started += 1 }
                        let task = HTTPTask.start(request, session: session.value, onResponse: { _ in }, onData: { _ in }, onEnd: { _ in end.signal() })
                        task?.cancel()
                        guard end.wait(timeout: .now() + 60) == .success else { break }
                        counts.withLock { $0.ended += 1 }
                    }
                    let isLast = counts.withLock { $0.running -= 1; return $0.running == 0 }
                    if isLast { continuation.resume() }
                }
            }
        }
        let result = counts.withLock { $0 }
        #expect(result.started > 0 && result.ended == result.started)
    }
    #endif

    /// A late abort of `fetch` throws its reason in the function that makes the result.
    @Test("a promise of the host gets the same value that the host function throws", arguments: [false, true])
    func thrownValue(gcStress: Bool) throws {
        let vm = JSVM(nurseryBytes: 32_768, oldSemiSpaceBytes: 8 * 1024 * 1024)
        vm.heap.gcStress = gcStress
        _ = try vm.evaluate("""
            var reasons = [{ a: 1 }, "text", new RangeError("r"), undefined], seen = [];
            var throwIt = (i) => { throw reasons[i]; };
            """)
        let loop = vm.ensureEventLoop()
        for i in 0..<5 {
            let (promise, handle) = try loop.makeAsyncPromise(on: vm)
            try vm.setGlobal("promise", promise)
            _ = try vm.evaluate("promise.then(() => seen.push('fulfilled'), (e) => seen.push(\(i) < 4 ? e === reasons[\(i)] : e instanceof RangeError && e.message));")
            handle.resolve { vm in
                // An error with only a text becomes a new error object.
                if i == 4 { throw VMError.jsException("RangeError: host") }
                // Both ways to throw a value: from script code, and from Swift code.
                if i % 2 == 0 { return try vm.evaluate("throwIt(\(i))") }
                throw vm.throwJSValue(try vm.evaluate("reasons[\(i)]"))
            }
            try vm.drainEventLoop()
            #expect(vm.peekPendingExceptionValue() == nil)
        }
        let difference = textDifference(vm.readString(try vm.evaluate("seen.join()")), "true,true,true,true,host")
        #expect(difference == nil, "\(difference ?? "")")
    }

    #if !os(Windows) // See `cancelAfterStart`.
    @Test("a signal can abort a fetch at each moment", arguments: [false, true])
    func abortMoments(hasHostSession: Bool) throws {
        let vm = try runModule(#"""
            import http from "node:http";
            const counts = { ok: 0, AbortError: 0, TypeError: 0 }, wrong = [];
            globalThis.result = () => [counts.ok + counts.AbortError + counts.TypeError, counts.AbortError >= 150, wrong.length, wrong[0]].join();
            // The servers answer at once, refuse the connection, or close it.
            const server = http.createServer((q, r) => { if (q.url === "/close") q.socket.destroy(); else r.end("ok"); });
            await new Promise((done) => server.listen(0, "127.0.0.1", done));
            const base = "http://127.0.0.1:" + server.address().port, urls = [base + "/", "http://127.0.0.1:1/", base + "/close"];
            const moments = [
              (c) => c.abort(),
              (c) => queueMicrotask(() => c.abort()),
              (c) => setTimeout(() => c.abort(), 0),
              (c, i) => setTimeout(() => c.abort(), i % 7),
              (c, i, end) => end.then(() => c.abort(), () => c.abort()),
            ];
            const one = async (i) => {
              const c = new AbortController(), url = i % urls.length, moment = i % moments.length;
              const end = fetch(urls[url], { signal: c.signal }).then((r) => r.text());
              moments[moment](c, i, end);
              try {
                const text = await end;
                if (text === "ok" && url === 0 && moment > 1) counts.ok++; else wrong.push([i, text]);
              } catch (e) {
                const isExpected = e.name === "AbortError" ? moment !== 4 : e.name === "TypeError" && url > 0 && moment > 0;
                if (isExpected) counts[e.name]++; else wrong.push([i, String(e)]);
              }
            };
            let next = 0;
            await Promise.all(Array.from({ length: 25 }, async () => { while (next < 750) await one(next++); }));
            server.close();
            """#, nurseryBytes: 2 * 1024 * 1024, gcStress: false, jit: false, session: hasHostSession ? URLSession(configuration: .default) : nil)
        #expect(try result(vm) == "750,true,0,")
    }
    #endif
}
