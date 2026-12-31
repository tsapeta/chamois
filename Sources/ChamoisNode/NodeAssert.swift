@_spi(ChamoisInternal) import ChamoisCore
@_spi(ChamoisInternal) import ChamoisVM

/// Implements `node:assert` and `node:assert/strict`.
/// Pure in-memory (enabled in `NodeBuiltinsOptions.sandboxed`) and 100% snapshot-safe.
enum NodeAssert {
    private static let cacheKey = "__ch_node_assert_mod"

    static func buildModule(on vm: JSVM, strict: Bool) throws -> JSValue {
        let mod = try ensureAssertModule(on: vm)
        if !strict { return mod }
        let mark = vm.pushTempRoot(mod)
        defer { vm.popTempRoots(to: mark) }
        return try vm.getPropertyThrowing(vm.tempRoot(at: mark), atomId: vm.internAtom("strict"))
    }

    private static func ensureAssertModule(on vm: JSVM) throws -> JSValue {
        let existing = vm.getGlobal(cacheKey)
        if existing.isObject || vm.isCallable(existing) { return existing }

        let deepEqFn = try NodeUtil.ensureDeepStrictEqualFn(on: vm)
        let eqMark = vm.pushTempRoot(deepEqFn)
        defer { vm.popTempRoots(to: eqMark) }

        let factory = try vm.evaluate("""
        (function buildAssert(deepStrictEq) {
            function formatVal(v) {
                if (v === undefined) return "undefined";
                if (v === null) return "null";
                if (typeof v === "string") return JSON.stringify(v);
                if (typeof v === "symbol" || typeof v === "bigint") return String(v);
                if (typeof v === "function") return "[Function" + (v.name ? ": " + v.name : "") + "]";
                if (typeof v === "object") {
                    try { return JSON.stringify(v); } catch (_) { return Object.prototype.toString.call(v); }
                }
                return String(v);
            }

            class AssertionError extends Error {
                constructor(options) {
                    var opts = options || {};
                    var generated = false;
                    var msg;
                    if (opts.message !== undefined) {
                        msg = String(opts.message);
                    } else {
                        generated = true;
                        msg = formatVal(opts.actual) + " " + (opts.operator || "==") + " " + formatVal(opts.expected);
                    }
                    super(msg);
                    this.name = "AssertionError";
                    this.code = "ERR_ASSERTION";
                    this.actual = opts.actual;
                    this.expected = opts.expected;
                    this.operator = opts.operator || "==";
                    this.generatedMessage = generated;
                }
            }

            function failWith(actual, expected, message, operator) {
                if (message instanceof Error) throw message;
                throw new AssertionError({
                    actual: actual,
                    expected: expected,
                    message: message,
                    operator: operator
                });
            }

            function deepLooseEq(a, b, seen) {
                if (a == b) return true;
                if (typeof a === "number" && typeof b === "number" && a !== a && b !== b) return true;
                if (typeof a !== "object" || typeof b !== "object" || a === null || b === null) return false;
                if (a instanceof Date && b instanceof Date) return Object.is(a.getTime(), b.getTime());
                if (a instanceof RegExp && b instanceof RegExp) return a.source === b.source && a.flags === b.flags;
                if (Array.isArray(a) !== Array.isArray(b)) return false;
                if (ArrayBuffer.isView(a) && ArrayBuffer.isView(b)) {
                    if (a.byteLength !== b.byteLength) return false;
                    var ua = new Uint8Array(a.buffer, a.byteOffset, a.byteLength);
                    var ub = new Uint8Array(b.buffer, b.byteOffset, b.byteLength);
                    for (var i = 0; i < ua.length; i++) if (ua[i] !== ub[i]) return false;
                    return true;
                }
                if (!seen) seen = new Map();
                if (seen.get(a) === b) return true;
                seen.set(a, b);
                if (a instanceof Set && b instanceof Set) {
                    if (a.size !== b.size) return false;
                    var bItems = Array.from(b);
                    var used = new Array(bItems.length);
                    for (var item of a) {
                        var found = false;
                        for (var si = 0; si < bItems.length; si++) {
                            if (!used[si] && deepLooseEq(item, bItems[si], seen)) {
                                used[si] = true; found = true; break;
                            }
                        }
                        if (!found) return false;
                    }
                    return true;
                }
                if (a instanceof Map && b instanceof Map) {
                    if (a.size !== b.size) return false;
                    for (var entry of a) {
                        if (!b.has(entry[0]) || !deepLooseEq(entry[1], b.get(entry[0]), seen)) return false;
                    }
                    return true;
                }
                var ka = Object.keys(a), kb = Object.keys(b);
                if (ka.length !== kb.length) return false;
                for (var k = 0; k < ka.length; k++) {
                    var key = ka[k];
                    if (!Object.prototype.hasOwnProperty.call(b, key)) return false;
                    if (!deepLooseEq(a[key], b[key], seen)) return false;
                }
                return true;
            }

            function matchesError(actual, expected) {
                if (expected === undefined || expected === null) return true;
                if (expected instanceof RegExp) {
                    return expected.test(String(actual));
                }
                if (typeof expected === "function") {
                    if (actual instanceof expected) return true;
                    if (expected.prototype !== undefined && actual instanceof expected) return true;
                    // Validation predicate (only if not a built-in Error constructor)
                    if (expected !== Error && !(expected.prototype instanceof Error)) {
                        try {
                            return Boolean(expected(actual));
                        } catch (_) {
                            return false;
                        }
                    }
                    return false;
                }
                if (typeof expected === "object") {
                    if (actual === null || typeof actual !== "object") return false;
                    var keys = Object.keys(expected);
                    for (var i = 0; i < keys.length; i++) {
                        var k = keys[i];
                        var expVal = expected[k];
                        var actVal = actual[k];
                        if (expVal instanceof RegExp) {
                            if (typeof actVal !== "string" || !expVal.test(actVal)) return false;
                        } else if (!deepStrictEq(actVal, expVal)) {
                            return false;
                        }
                    }
                    return true;
                }
                return false;
            }

            function ok(value, message) {
                if (arguments.length === 0) {
                    failWith(undefined, true, "No value argument passed to `assert.ok()`", "==");
                }
                if (!value) {
                    failWith(value, true, message !== undefined ? message : "The expression evaluated to a falsy value", "==");
                }
            }

            function equal(actual, expected, message) {
                if (actual != expected && !(actual !== actual && expected !== expected)) {
                    failWith(actual, expected, message, "==");
                }
            }

            function notEqual(actual, expected, message) {
                if (actual == expected || (actual !== actual && expected !== expected)) {
                    failWith(actual, expected, message, "!=");
                }
            }

            function strictEqual(actual, expected, message) {
                if (!Object.is(actual, expected)) {
                    failWith(actual, expected, message, "strictEqual");
                }
            }

            function notStrictEqual(actual, expected, message) {
                if (Object.is(actual, expected)) {
                    failWith(actual, expected, message, "notStrictEqual");
                }
            }

            function deepEqual(actual, expected, message) {
                if (!deepLooseEq(actual, expected)) {
                    failWith(actual, expected, message, "deepEqual");
                }
            }

            function notDeepEqual(actual, expected, message) {
                if (deepLooseEq(actual, expected)) {
                    failWith(actual, expected, message, "notDeepEqual");
                }
            }

            function deepStrictEqual(actual, expected, message) {
                if (!deepStrictEq(actual, expected)) {
                    failWith(actual, expected, message, "deepStrictEqual");
                }
            }

            function notDeepStrictEqual(actual, expected, message) {
                if (deepStrictEq(actual, expected)) {
                    failWith(actual, expected, message, "notDeepStrictEqual");
                }
            }

            function throws(block, error, message) {
                if (typeof block !== "function") {
                    var e = new TypeError('The "fn" argument must be of type function');
                    e.code = "ERR_INVALID_ARG_TYPE";
                    throw e;
                }
                if (typeof error === "string") {
                    message = error;
                    error = undefined;
                }
                var threw = false;
                var caught;
                try {
                    block();
                } catch (err) {
                    threw = true;
                    caught = err;
                }
                if (!threw) {
                    failWith(undefined, error, message || "Missing expected exception", "throws");
                }
                if (error !== undefined && !matchesError(caught, error)) {
                    if (typeof message === "string" || message instanceof Error) {
                        failWith(caught, error, message, "throws");
                    }
                    throw caught;
                }
            }

            function doesNotThrow(block, error, message) {
                if (typeof block !== "function") {
                    var e = new TypeError('The "fn" argument must be of type function');
                    e.code = "ERR_INVALID_ARG_TYPE";
                    throw e;
                }
                if (typeof error === "string") {
                    message = error;
                    error = undefined;
                }
                try {
                    block();
                } catch (err) {
                    if (error === undefined || matchesError(err, error)) {
                        failWith(err, undefined, message || ("Got unwanted exception: " + String(err)), "doesNotThrow");
                    }
                    throw err;
                }
            }

            function rejects(asyncFn, error, message) {
                if (typeof error === "string") {
                    message = error;
                    error = undefined;
                }
                var promise;
                try {
                    promise = typeof asyncFn === "function" ? Promise.resolve(asyncFn()) : Promise.resolve(asyncFn);
                } catch (syncErr) {
                    promise = Promise.reject(syncErr);
                }
                return promise.then(
                    function() {
                        failWith(undefined, error, message || "Missing expected rejection", "rejects");
                    },
                    function(err) {
                        if (error !== undefined && !matchesError(err, error)) {
                            if (typeof message === "string" || message instanceof Error) {
                                failWith(err, error, message, "rejects");
                            }
                            throw err;
                        }
                    }
                );
            }

            function doesNotReject(asyncFn, error, message) {
                if (typeof error === "string") {
                    message = error;
                    error = undefined;
                }
                var promise;
                try {
                    promise = typeof asyncFn === "function" ? Promise.resolve(asyncFn()) : Promise.resolve(asyncFn);
                } catch (syncErr) {
                    promise = Promise.reject(syncErr);
                }
                return promise.then(
                    function() {},
                    function(err) {
                        if (error === undefined || matchesError(err, error)) {
                            failWith(err, undefined, message || ("Got unwanted rejection: " + String(err)), "doesNotReject");
                        }
                        throw err;
                    }
                );
            }

            function match(str, regexp, message) {
                if (!(regexp instanceof RegExp)) {
                    var e = new TypeError('The "regexp" argument must be an instance of RegExp');
                    e.code = "ERR_INVALID_ARG_TYPE";
                    throw e;
                }
                if (typeof str !== "string" || !regexp.test(str)) {
                    failWith(str, regexp, message || ("The input did not match the regular expression " + String(regexp)), "match");
                }
            }

            function doesNotMatch(str, regexp, message) {
                if (!(regexp instanceof RegExp)) {
                    var e = new TypeError('The "regexp" argument must be an instance of RegExp');
                    e.code = "ERR_INVALID_ARG_TYPE";
                    throw e;
                }
                if (typeof str === "string" && regexp.test(str)) {
                    failWith(str, regexp, message || ("The input was expected to not match the regular expression " + String(regexp)), "doesNotMatch");
                }
            }

            function ifError(err) {
                if (err !== null && err !== undefined) {
                    if (err instanceof Error) throw err;
                    failWith(err, null, "ifError got unwanted exception: " + formatVal(err), "ifError");
                }
            }

            function fail(message) {
                if (message instanceof Error) throw message;
                throw new AssertionError({
                    message: message !== undefined ? String(message) : "Failed",
                    operator: "fail"
                });
            }

            function assert(value, message) {
                if (arguments.length === 0) ok();
                else ok(value, message);
            }

            function strictAssert(value, message) {
                if (arguments.length === 0) ok();
                else ok(value, message);
            }

            assert.AssertionError = AssertionError;
            assert.ok = ok;
            assert.equal = equal;
            assert.notEqual = notEqual;
            assert.strictEqual = strictEqual;
            assert.notStrictEqual = notStrictEqual;
            assert.deepEqual = deepEqual;
            assert.notDeepEqual = notDeepEqual;
            assert.deepStrictEqual = deepStrictEqual;
            assert.notDeepStrictEqual = notDeepStrictEqual;
            assert.throws = throws;
            assert.doesNotThrow = doesNotThrow;
            assert.rejects = rejects;
            assert.doesNotReject = doesNotReject;
            assert.match = match;
            assert.doesNotMatch = doesNotMatch;
            assert.ifError = ifError;
            assert.fail = fail;

            strictAssert.AssertionError = AssertionError;
            strictAssert.ok = ok;
            strictAssert.equal = strictEqual;
            strictAssert.notEqual = notStrictEqual;
            strictAssert.strictEqual = strictEqual;
            strictAssert.notStrictEqual = notStrictEqual;
            strictAssert.deepEqual = deepStrictEqual;
            strictAssert.notDeepEqual = notDeepStrictEqual;
            strictAssert.deepStrictEqual = deepStrictEqual;
            strictAssert.notDeepStrictEqual = notDeepStrictEqual;
            strictAssert.throws = throws;
            strictAssert.doesNotThrow = doesNotThrow;
            strictAssert.rejects = rejects;
            strictAssert.doesNotReject = doesNotReject;
            strictAssert.match = match;
            strictAssert.doesNotMatch = doesNotMatch;
            strictAssert.ifError = ifError;
            strictAssert.fail = fail;
            strictAssert.strict = strictAssert;

            assert.strict = strictAssert;
            return assert;
        })
        """, moduleName: "<node:assert>")
        let fIdx = vm.pushTempRoot(factory)
        let mod = try vm.call(vm.tempRoot(at: fIdx), thisVal: .undefined, args: [vm.tempRoot(at: eqMark)])
        let mIdx = vm.pushTempRoot(mod)
        try vm.defineBuiltin(.object(vm.globalObject), name: cacheKey, value: vm.tempRoot(at: mIdx), attrs: .builtinMethod)
        return vm.tempRoot(at: mIdx)
    }
}
