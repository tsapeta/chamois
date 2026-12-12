import Chamois
import Foundation

/// Installs private (non-global) inspection and safe Tab-completion helpers on a REPL `JSVM`.
final class REPLInspector {
    private weak var vm: JSVM?
    private var inspectFnRoot: HostRoot?
    private var completeFnRoot: HostRoot?

    static let jsKeywords: [String] = [
        "async", "await", "break", "case", "catch", "class", "const", "continue",
        "debugger", "default", "delete", "do", "else", "export", "extends", "false",
        "finally", "for", "function", "globalThis", "if", "import", "in", "instanceof",
        "let", "new", "null", "of", "return", "super", "switch", "this", "throw",
        "true", "try", "typeof", "undefined", "using", "var", "void", "while", "with", "yield",
    ]

    static let tsKeywords: [String] = [
        "abstract", "as", "enum", "implements", "interface", "namespace", "private",
        "protected", "public", "readonly", "satisfies", "type",
    ]

    init(vm: JSVM) throws {
        self.vm = vm
        try installHelpers()
    }

    deinit {
        guard let vm else { return }
        if let r = inspectFnRoot { vm.unpinRoot(r) }
        if let r = completeFnRoot { vm.unpinRoot(r) }
    }

    private func installHelpers() throws {
        guard let vm else { return }
        let promiseHelper = try vm.withBoundary {
            try vm.registerNativeFunction({ vm, _, args in
                guard let first = args.first, let info = vm.inspectPromiseState(first) else {
                    return .null
                }
                let valPin = vm.pinRoot(info.value)
                defer { vm.unpinRoot(valPin) }
                let arr = try vm.allocArray(capacity: 2)
                let arrPin = vm.pinRoot(arr)
                defer { vm.unpinRoot(arrPin) }
                try vm.arrayPush(arrayVal: vm.getRoot(arrPin), element: .number(Double(info.state)))
                try vm.arrayPush(arrayVal: vm.getRoot(arrPin), element: vm.getRoot(valPin))
                return vm.getRoot(arrPin)
            }, name: "__repl_promise_state", length: 1)
        }
        let lexHelper = try vm.withBoundary {
            try vm.registerNativeFunction({ vm, _, args in
                guard let first = args.first, let name = vm.readString(first),
                      let val = vm.getGlobalLexical(name) else {
                    return .null
                }
                let valPin = vm.pinRoot(val)
                defer { vm.unpinRoot(valPin) }
                let arr = try vm.allocArray(capacity: 1)
                let arrPin = vm.pinRoot(arr)
                defer { vm.unpinRoot(arrPin) }
                try vm.arrayPush(arrayVal: vm.getRoot(arrPin), element: vm.getRoot(valPin))
                return vm.getRoot(arrPin)
            }, name: "__repl_get_lex", length: 1)
        }

        let factorySource = #"""
        (function(promiseState, getLex) {
            const _isArray = Array.isArray;
            const _ownKeys = Reflect.ownKeys;
            const _getOwnPropNames = Object.getOwnPropertyNames;
            const _getOwnPropDesc = Object.getOwnPropertyDescriptor;
            const _getProto = Object.getPrototypeOf;
            const _objProto = Object.prototype;
            const _objToString = Object.prototype.toString;
            const _fnToString = Function.prototype.toString;
            const _dateToISO = Date.prototype.toISOString;
            const _dateGetTime = Date.prototype.getTime;
            const _reToString = RegExp.prototype.toString;
            const _symToString = Symbol.prototype.toString;
            const _mapEntries = Map.prototype.entries;
            const _setValues = Set.prototype.values;
            const _abIsView = ArrayBuffer.isView;
            const _Uint8Array = Uint8Array;
            const _Date = Date;
            const _RegExp = RegExp;
            const _Error = Error;
            const _Map = Map;
            const _Set = Set;
            const _ArrayBuffer = ArrayBuffer;
            const _SharedArrayBuffer = typeof SharedArrayBuffer === "function" ? SharedArrayBuffer : null;
            const _DataView = DataView;
            const _globalThis = globalThis;
            const _isFinite = Number.isFinite;
            const _isNaN = Number.isNaN;
            const _identRe = /^[A-Za-z_$][A-Za-z0-9_$]*$/;

            function colorize(useColor, code, text) {
                return useColor ? ("\x1b[" + code + "m" + text + "\x1b[0m") : text;
            }

            function escapeString(str) {
                const useDouble = str.indexOf("'") !== -1 && str.indexOf('"') === -1;
                const quote = useDouble ? '"' : "'";
                let out = quote;
                for (let i = 0; i < str.length; i++) {
                    const ch = str[i];
                    const cc = str.charCodeAt(i);
                    if (ch === "\\") out += "\\\\";
                    else if (ch === quote) out += "\\" + quote;
                    else if (cc === 0x0A) out += "\\n";
                    else if (cc === 0x0D) out += "\\r";
                    else if (cc === 0x09) out += "\\t";
                    else if (cc === 0x08) out += "\\b";
                    else if (cc === 0x0C) out += "\\f";
                    else if (cc < 0x20 || cc === 0x7F) {
                        const hex = cc.toString(16);
                        out += "\\x" + (hex.length < 2 ? "0" + hex : hex);
                    } else {
                        out += ch;
                    }
                }
                return out + quote;
            }

            function formatKey(key, useColor) {
                if (typeof key === "symbol") {
                    return "[" + colorize(useColor, "32", _symToString.call(key)) + "]";
                }
                if (_identRe.test(key)) return key;
                return colorize(useColor, "32", escapeString(key));
            }

            function formatFunction(fn, useColor) {
                let src = "";
                try { src = _fnToString.call(fn); } catch (_) {}
                const name = typeof fn.name === "string" && fn.name.length > 0 ? fn.name : "";
                if (src.startsWith("class ") || src.startsWith("class{") || src.startsWith("class\n")) {
                    const label = name ? "[class " + name + "]" : "[class (anonymous)]";
                    return colorize(useColor, "36", label);
                }
                let kind = "Function";
                const tag = _objToString.call(fn);
                if (tag === "[object AsyncFunction]") kind = "AsyncFunction";
                else if (tag === "[object GeneratorFunction]") kind = "GeneratorFunction";
                else if (tag === "[object AsyncGeneratorFunction]") kind = "AsyncGeneratorFunction";
                const label = name ? "[" + kind + ": " + name + "]" : "[" + kind + " (anonymous)]";
                return colorize(useColor, "36", label);
            }

            function formatBytesPreview(buf, useColor) {
                try {
                    const u8 = new _Uint8Array(buf);
                    const limit = u8.length < 16 ? u8.length : 16;
                    let hex = "";
                    for (let i = 0; i < limit; i++) {
                        if (i > 0) hex += " ";
                        const h = u8[i].toString(16);
                        hex += h.length < 2 ? "0" + h : h;
                    }
                    if (u8.length > limit) hex += " ... " + (u8.length - limit) + " more bytes";
                    return "[Uint8Contents]: <" + hex + ">, byteLength: " + colorize(useColor, "33", String(u8.length));
                } catch (_) {
                    return "(detached)";
                }
            }

            function inspect(val, useColor) {
                const maxDepth = 4;
                const maxItems = 100;
                const seen = new _Set();
                const refIds = new _Map();
                let nextRef = 1;

                // Pre-scan for circular references so we can print `<ref *1>` like Node/Bun.
                function findCycles(v, depth, stack) {
                    if (v === null || (typeof v !== "object" && typeof v !== "function")) return;
                    if (depth > maxDepth + 1) return;
                    if (stack.has(v)) {
                        if (!refIds.has(v)) refIds.set(v, nextRef++);
                        return;
                    }
                    if (typeof v === "function") return;
                    stack.add(v);
                    try {
                        if (_isArray(v)) {
                            const lim = v.length < maxItems ? v.length : maxItems;
                            for (let i = 0; i < lim; i++) {
                                if (i in v) findCycles(v[i], depth + 1, stack);
                            }
                        } else if (v instanceof _Map) {
                            let n = 0;
                            for (const pair of _mapEntries.call(v)) {
                                if (n++ >= maxItems) break;
                                findCycles(pair[0], depth + 1, stack);
                                findCycles(pair[1], depth + 1, stack);
                            }
                        } else if (v instanceof _Set) {
                            let n = 0;
                            for (const item of _setValues.call(v)) {
                                if (n++ >= maxItems) break;
                                findCycles(item, depth + 1, stack);
                            }
                        } else if (!_abIsView(v) && !(v instanceof _Date) && !(v instanceof _RegExp) && !(v instanceof _Error)) {
                            const keys = _ownKeys(v);
                            const lim = keys.length < maxItems ? keys.length : maxItems;
                            for (let i = 0; i < lim; i++) {
                                const d = _getOwnPropDesc(v, keys[i]);
                                if (d && d.enumerable && "value" in d) {
                                    findCycles(d.value, depth + 1, stack);
                                }
                            }
                        }
                    } catch (_) {}
                    stack.delete(v);
                }

                findCycles(val, 0, new _Set());

                function stripAnsi(s) {
                    return s.replace(/\x1b\[[0-9;]*m/g, "");
                }

                function fmt(v, depth, indent) {
                    if (v === undefined) return colorize(useColor, "90", "undefined");
                    if (v === null) return colorize(useColor, "1", "null");
                    const t = typeof v;
                    if (t === "boolean") return colorize(useColor, "33", v ? "true" : "false");
                    if (t === "number") {
                        const s = (v === 0 && 1 / v < 0) ? "-0" : String(v);
                        return colorize(useColor, "33", s);
                    }
                    if (t === "bigint") return colorize(useColor, "33", String(v) + "n");
                    if (t === "string") return colorize(useColor, "32", escapeString(v));
                    if (t === "symbol") return colorize(useColor, "32", _symToString.call(v));
                    if (t === "function") return formatFunction(v, useColor);

                    if (seen.has(v)) {
                        const id = refIds.get(v);
                        return colorize(useColor, "36", id ? "[Circular *" + id + "]" : "[Circular]");
                    }

                    // Special built-in objects
                    if (v instanceof _Date) {
                        const ms = _dateGetTime.call(v);
                        const s = _isNaN(ms) ? "Invalid Date" : _dateToISO.call(v);
                        return colorize(useColor, "35", s);
                    }
                    if (v instanceof _RegExp) {
                        return colorize(useColor, "31", _reToString.call(v));
                    }
                    if (v instanceof _Error) {
                        const stack = typeof v.stack === "string" && v.stack.length > 0 ? v.stack : (v.name + ": " + v.message);
                        return stack;
                    }

                    const pInfo = promiseState(v);
                    if (pInfo !== null) {
                        const st = pInfo[0];
                        if (st === 0) {
                            return "Promise { " + colorize(useColor, "36", "<pending>") + " }";
                        }
                        if (st === 1) {
                            return "Promise { " + fmt(pInfo[1], depth + 1, indent) + " }";
                        }
                        return "Promise { " + colorize(useColor, "31", "<rejected>") + " " + fmt(pInfo[1], depth + 1, indent) + " }";
                    }

                    if (v instanceof _ArrayBuffer) {
                        return "ArrayBuffer { " + formatBytesPreview(v, useColor) + " }";
                    }
                    if (_SharedArrayBuffer !== null && v instanceof _SharedArrayBuffer) {
                        return "SharedArrayBuffer { " + formatBytesPreview(v, useColor) + " }";
                    }
                    if (v instanceof _DataView) {
                        return "DataView { byteLength: " + colorize(useColor, "33", String(v.byteLength)) +
                               ", byteOffset: " + colorize(useColor, "33", String(v.byteOffset)) + " }";
                    }
                    if (_abIsView(v)) {
                        const ctorName = (v.constructor && v.constructor.name) ? v.constructor.name : "TypedArray";
                        const len = v.length;
                        if (len === 0) return ctorName + "(0) []";
                        const lim = len < maxItems ? len : maxItems;
                        const items = [];
                        for (let i = 0; i < lim; i++) {
                            const el = v[i];
                            items.push(typeof el === "bigint"
                                ? colorize(useColor, "33", String(el) + "n")
                                : colorize(useColor, "33", String(el)));
                        }
                        if (len > lim) items.push(colorize(useColor, "90", "... " + (len - lim) + " more items"));
                        return ctorName + "(" + len + ") [ " + items.join(", ") + " ]";
                    }

                    if (depth >= maxDepth) {
                        if (_isArray(v)) return colorize(useColor, "36", "[Array]");
                        if (v instanceof _Map) return colorize(useColor, "36", "[Map]");
                        if (v instanceof _Set) return colorize(useColor, "36", "[Set]");
                        return colorize(useColor, "36", "[Object]");
                    }

                    const refPrefix = refIds.has(v) ? (colorize(useColor, "36", "<ref *" + refIds.get(v) + ">") + " ") : "";
                    seen.add(v);
                    try {
                        if (_isArray(v)) {
                            const len = v.length;
                            if (len === 0) return refPrefix + "[]";
                            const lim = len < maxItems ? len : maxItems;
                            const parts = [];
                            let emptyRun = 0;
                            for (let i = 0; i < lim; i++) {
                                if (!(i in v)) {
                                    emptyRun++;
                                } else {
                                    if (emptyRun > 0) {
                                        const label = emptyRun === 1 ? "<1 empty item>" : ("<" + emptyRun + " empty items>");
                                        parts.push(colorize(useColor, "90", label));
                                        emptyRun = 0;
                                    }
                                    parts.push(fmt(v[i], depth + 1, indent + 2));
                                }
                            }
                            if (emptyRun > 0) {
                                const label = emptyRun === 1 ? "<1 empty item>" : ("<" + emptyRun + " empty items>");
                                parts.push(colorize(useColor, "90", label));
                            }
                            if (len > lim) {
                                parts.push(colorize(useColor, "90", "... " + (len - lim) + " more items"));
                            }
                            const single = refPrefix + "[ " + parts.join(", ") + " ]";
                            if (stripAnsi(single).length <= 72 && single.indexOf("\n") === -1) {
                                return single;
                            }
                            const pad = " ".repeat(indent + 2);
                            const closePad = " ".repeat(indent);
                            return refPrefix + "[\n" + pad + parts.join(",\n" + pad) + "\n" + closePad + "]";
                        }

                        if (v instanceof _Map) {
                            const sz = v.size;
                            if (sz === 0) return refPrefix + "Map(0) {}";
                            const parts = [];
                            let n = 0;
                            for (const pair of _mapEntries.call(v)) {
                                if (n++ >= maxItems) {
                                    parts.push(colorize(useColor, "90", "... " + (sz - maxItems) + " more items"));
                                    break;
                                }
                                parts.push(fmt(pair[0], depth + 1, indent + 2) + " => " + fmt(pair[1], depth + 1, indent + 2));
                            }
                            const single = refPrefix + "Map(" + sz + ") { " + parts.join(", ") + " }";
                            if (stripAnsi(single).length <= 72 && single.indexOf("\n") === -1) return single;
                            const pad = " ".repeat(indent + 2);
                            const closePad = " ".repeat(indent);
                            return refPrefix + "Map(" + sz + ") {\n" + pad + parts.join(",\n" + pad) + "\n" + closePad + "}";
                        }

                        if (v instanceof _Set) {
                            const sz = v.size;
                            if (sz === 0) return refPrefix + "Set(0) {}";
                            const parts = [];
                            let n = 0;
                            for (const item of _setValues.call(v)) {
                                if (n++ >= maxItems) {
                                    parts.push(colorize(useColor, "90", "... " + (sz - maxItems) + " more items"));
                                    break;
                                }
                                parts.push(fmt(item, depth + 1, indent + 2));
                            }
                            const single = refPrefix + "Set(" + sz + ") { " + parts.join(", ") + " }";
                            if (stripAnsi(single).length <= 72 && single.indexOf("\n") === -1) return single;
                            const pad = " ".repeat(indent + 2);
                            const closePad = " ".repeat(indent);
                            return refPrefix + "Set(" + sz + ") {\n" + pad + parts.join(",\n" + pad) + "\n" + closePad + "}";
                        }

                        // Plain / class object
                        const proto = _getProto(v);
                        let tagPrefix = "";
                        if (proto === null) {
                            tagPrefix = "[Object: null prototype] ";
                        } else if (proto !== _objProto) {
                            let ctorName = "";
                            try {
                                const cDesc = _getOwnPropDesc(proto, "constructor");
                                if (cDesc && typeof cDesc.value === "function" && cDesc.value.name) {
                                    ctorName = cDesc.value.name;
                                }
                            } catch (_) {}
                            if (ctorName && ctorName !== "Object") {
                                tagPrefix = ctorName + " ";
                            }
                        }

                        const keys = _ownKeys(v);
                        const parts = [];
                        let shown = 0;
                        let totalEnum = 0;
                        for (let i = 0; i < keys.length; i++) {
                            const k = keys[i];
                            if (typeof k === "string" && (k.startsWith("__ch_") || k.startsWith("$ch_"))) continue;
                            let desc;
                            try { desc = _getOwnPropDesc(v, k); } catch (_) { continue; }
                            if (!desc || !desc.enumerable) continue;
                            totalEnum++;
                            if (shown >= maxItems) continue;
                            shown++;
                            const kStr = formatKey(k, useColor);
                            if ("get" in desc || "set" in desc) {
                                const acc = (desc.get && desc.set) ? "[Getter/Setter]" : (desc.get ? "[Getter]" : "[Setter]");
                                parts.push(kStr + ": " + colorize(useColor, "36", acc));
                            } else {
                                parts.push(kStr + ": " + fmt(desc.value, depth + 1, indent + 2));
                            }
                        }
                        if (totalEnum > shown) {
                            parts.push(colorize(useColor, "90", "... " + (totalEnum - shown) + " more properties"));
                        }
                        if (parts.length === 0) return refPrefix + tagPrefix + "{}";
                        const single = refPrefix + tagPrefix + "{ " + parts.join(", ") + " }";
                        if (stripAnsi(single).length <= 72 && single.indexOf("\n") === -1) {
                            return single;
                        }
                        const pad = " ".repeat(indent + 2);
                        const closePad = " ".repeat(indent);
                        return refPrefix + tagPrefix + "{\n" + pad + parts.join(",\n" + pad) + "\n" + closePad + "}";
                    } finally {
                        seen.delete(v);
                    }
                }

                return fmt(val, 0, 0);
            }

            // Safe property lookup for Tab completion (never invokes getters).
            function safeGetProp(obj, prop) {
                let cur = obj;
                let hops = 0;
                while (cur !== null && cur !== undefined && hops++ < 16) {
                    let d;
                    try { d = _getOwnPropDesc(cur, prop); } catch (_) { return [false, undefined]; }
                    if (d) {
                        if ("value" in d) return [true, d.value];
                        return [false, undefined];
                    }
                    try { cur = _getProto(cur); } catch (_) { return [false, undefined]; }
                }
                return [false, undefined];
            }

            function completeProps(chainStr, prefix) {
                const segs = chainStr.split(".");
                if (segs.length === 0) return [];
                let cur;
                const first = segs[0];
                const lex = getLex(first);
                if (lex !== null) {
                    cur = lex[0];
                } else {
                    const g = safeGetProp(_globalThis, first);
                    if (!g[0]) return [];
                    cur = g[1];
                }
                for (let i = 1; i < segs.length; i++) {
                    if (cur === null || cur === undefined) return [];
                    const r = safeGetProp(cur, segs[i]);
                    if (!r[0]) return [];
                    cur = r[1];
                }
                if (cur === null || cur === undefined) return [];
                const found = new _Set();
                let target = cur;
                try {
                    if (typeof target !== "object" && typeof target !== "function") {
                        target = _getProto(Object(target));
                    }
                } catch (_) { return []; }
                let hops = 0;
                while (target !== null && target !== undefined && hops++ < 16) {
                    let names;
                    try { names = _getOwnPropNames(target); } catch (_) { break; }
                    for (let i = 0; i < names.length; i++) {
                        const n = names[i];
                        if (n.startsWith("__ch_") || n.startsWith("$ch_")) continue;
                        if (n === "__proto__" && prefix.length === 0) continue;
                        if (_identRe.test(n) && n.startsWith(prefix)) {
                            found.add(n);
                        }
                    }
                    try { target = _getProto(target); } catch (_) { break; }
                }
                const out = [];
                for (const k of _setValues.call(found)) out.push(k);
                out.sort();
                return out.join("\n");
            }

            function completeGlobals(prefix) {
                const found = new _Set();
                let target = _globalThis;
                let hops = 0;
                while (target !== null && target !== undefined && hops++ < 8) {
                    let names;
                    try { names = _getOwnPropNames(target); } catch (_) { break; }
                    for (let i = 0; i < names.length; i++) {
                        const n = names[i];
                        if (n.startsWith("__ch_") || n.startsWith("$ch_")) continue;
                        if (_identRe.test(n) && n.startsWith(prefix)) {
                            found.add(n);
                        }
                    }
                    try { target = _getProto(target); } catch (_) { break; }
                }
                const out = [];
                for (const k of _setValues.call(found)) out.push(k);
                out.sort();
                return out.join("\n");
            }

            return { inspect, completeProps, completeGlobals };
        })
        """#

        let pair = try vm.withBoundary { () -> (HostRoot, HostRoot) in
            let pPin = vm.pinRoot(promiseHelper)
            let lPin = vm.pinRoot(lexHelper)
            defer {
                vm.unpinRoot(pPin)
                vm.unpinRoot(lPin)
            }
            let factory = try vm.evaluate(factorySource, moduleName: "<chamois:repl-inspector>")
            let fPin = vm.pinRoot(factory)
            defer { vm.unpinRoot(fPin) }
            let box = try vm.call(vm.getRoot(fPin), thisVal: .undefined, args: [vm.getRoot(pPin), vm.getRoot(lPin)])
            let boxPin = vm.pinRoot(box)
            let insp = vm.getProperty(vm.getRoot(boxPin), atomId: vm.internAtom("inspect"))
            let inspPin = vm.pinRoot(insp)
            return (inspPin, boxPin)
        }
        self.inspectFnRoot = pair.0
        self.completeFnRoot = pair.1
    }

    func format(_ value: JSValue, useColor: Bool) -> String {
        guard let vm else { return "" }
        guard let fnRoot = inspectFnRoot else {
            return vm.toDisplayString(value)
        }
        do {
            return try vm.withBoundary {
                let vPin = vm.pinRoot(value)
                defer { vm.unpinRoot(vPin) }
                let out = try vm.call(
                    vm.getRoot(fnRoot),
                    thisVal: .undefined,
                    args: [vm.getRoot(vPin), .bool(useColor)]
                )
                return vm.readString(out) ?? vm.toDisplayString(vm.getRoot(vPin))
            }
        } catch {
            return vm.toDisplayString(value)
        }
    }

    func complete(
        line: String,
        cursor: Int,
        dotCommands: [String],
        tsMode: Bool
    ) -> REPLCompletionResult {
        guard let vm else {
            return REPLCompletionResult(replaceStart: cursor, candidates: [])
        }
        let chars = Array(line)
        let safeCursor = min(max(0, cursor), chars.count)
        let beforeCursor = String(chars[0..<safeCursor])

        // 1. Dot-command completion at the start of a line
        let trimmedLeft = beforeCursor.drop(while: { $0 == " " || $0 == "\t" })
        if trimmedLeft.hasPrefix(".") && !trimmedLeft.contains(" ") {
            let prefix = String(trimmedLeft)
            let startIdx = safeCursor - prefix.count
            let matches = dotCommands.filter { $0.hasPrefix(prefix) }.sorted()
            return REPLCompletionResult(replaceStart: startIdx, candidates: matches)
        }

        // 2. Scan backwards from cursor for an identifier / member chain (`a.b.c`)
        var exprStart = safeCursor
        while exprStart > 0 {
            let ch = chars[exprStart - 1]
            if ch.isLetter || ch.isNumber || ch == "_" || ch == "$" || ch == "." {
                exprStart -= 1
            } else {
                break
            }
        }
        let expr = String(chars[exprStart..<safeCursor])

        if let dotIdx = expr.lastIndex(of: ".") {
            let chain = String(expr[..<dotIdx])
            let memberPrefix = String(expr[expr.index(after: dotIdx)...])
            let replaceStart = safeCursor - memberPrefix.count
            guard !chain.isEmpty, !chain.hasPrefix("."), !chain.contains("..") else {
                return REPLCompletionResult(replaceStart: replaceStart, candidates: [])
            }
            let props = queryPropertyCompletions(chain: chain, prefix: memberPrefix)
            return REPLCompletionResult(replaceStart: replaceStart, candidates: props)
        }

        // 3. Bare identifier completion (globals + lexical bindings + keywords)
        let replaceStart = exprStart
        guard !expr.isEmpty else {
            return REPLCompletionResult(replaceStart: safeCursor, candidates: [])
        }
        var merged = Set<String>()
        for g in queryGlobalCompletions(prefix: expr) { merged.insert(g) }
        for lex in vm.globalLexicalNames() where lex.hasPrefix(expr) { merged.insert(lex) }
        for kw in Self.jsKeywords where kw.hasPrefix(expr) { merged.insert(kw) }
        if tsMode {
            for kw in Self.tsKeywords where kw.hasPrefix(expr) { merged.insert(kw) }
        }
        return REPLCompletionResult(replaceStart: replaceStart, candidates: merged.sorted())
    }

    private func queryPropertyCompletions(chain: String, prefix: String) -> [String] {
        guard let vm, let boxRoot = completeFnRoot else { return [] }
        do {
            return try vm.withBoundary {
                let fn = vm.getProperty(vm.getRoot(boxRoot), atomId: vm.internAtom("completeProps"))
                let fnPin = vm.pinRoot(fn)
                defer { vm.unpinRoot(fnPin) }
                let s1 = try vm.allocString(chain)
                let s1Pin = vm.pinRoot(s1)
                defer { vm.unpinRoot(s1Pin) }
                let s2 = try vm.allocString(prefix)
                let s2Pin = vm.pinRoot(s2)
                defer { vm.unpinRoot(s2Pin) }
                let res = try vm.call(vm.getRoot(fnPin), thisVal: .undefined, args: [vm.getRoot(s1Pin), vm.getRoot(s2Pin)])
                guard let joined = vm.readString(res), !joined.isEmpty else { return [] }
                return joined.split(separator: "\n", omittingEmptySubsequences: true).map(String.init)
            }
        } catch {
            return []
        }
    }

    private func queryGlobalCompletions(prefix: String) -> [String] {
        guard let vm, let boxRoot = completeFnRoot else { return [] }
        do {
            return try vm.withBoundary {
                let fn = vm.getProperty(vm.getRoot(boxRoot), atomId: vm.internAtom("completeGlobals"))
                let fnPin = vm.pinRoot(fn)
                defer { vm.unpinRoot(fnPin) }
                let s1 = try vm.allocString(prefix)
                let s1Pin = vm.pinRoot(s1)
                defer { vm.unpinRoot(s1Pin) }
                let res = try vm.call(vm.getRoot(fnPin), thisVal: .undefined, args: [vm.getRoot(s1Pin)])
                guard let joined = vm.readString(res), !joined.isEmpty else { return [] }
                return joined.split(separator: "\n", omittingEmptySubsequences: true).map(String.init)
            }
        } catch {
            return []
        }
    }
}
