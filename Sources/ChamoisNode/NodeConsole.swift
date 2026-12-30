import CChamoisABI
import ChamoisCore
@_spi(ChamoisInternal) import ChamoisVM

// `util.inspect`, `util.format`, and the functions of `console`. They use `NodeInspector` for the text of values.
// @ref LLP 0007#text-of-values

extension NodeUtil {
    private static let inspectKey = "__ch_node_util_inspect"
    private static let defaultOptionsKey = "__ch_node_util_inspectDefaults"
    private static let stylizeKeys = (plain: "__ch_node_util_stylizePlain", colors: "__ch_node_util_stylizeColors")

    /// The value of the hidden global `key`. The first call makes it.
    private static func hiddenGlobal(_ key: String, on vm: JSVM, make: () throws -> JSValue) throws -> JSValue {
        let existing = vm.getGlobal(key)
        if existing.isObject || vm.isCallable(existing) { return existing }
        let mark = vm.pushTempRoot(try make())
        defer { vm.popTempRoots(to: mark) }
        try vm.defineBuiltin(.object(vm.globalObject), name: key, value: vm.tempRoot(at: mark), attrs: .builtinMeta)
        return vm.tempRoot(at: mark)
    }

    /// `util.inspect`. Custom functions of objects get it too, also when the program does not load `node:util`.
    static func inspectFunction(on vm: JSVM) throws -> JSValue {
        try hiddenGlobal(inspectKey, on: vm) {
            let mark = vm.pushTempRoot(try vm.registerNativeFunction(inspectFn, name: "inspect", length: 2, snapshotKey: "chamois.node.util.inspect"))
            defer { vm.popTempRoots(to: mark) }
            func set(_ name: String, _ make: () throws -> JSValue) throws {
                let value = try make()
                try NodeHelper.setProp(on: vm.tempRoot(at: mark), name: name, value: value, vm: vm)
            }
            try set("custom") { try vm.symbolFor(NodeInspector.customSymbolName) }
            try set("colors") {
                let colors = vm.pushTempRoot(.object(try vm.allocObjectCell(inlineCap: 48, proto: .null)))
                defer { vm.popTempRoots(to: colors) }
                for (name, start, end) in Self.inspectColors {
                    let pair = vm.pushTempRoot(try vm.allocArray(capacity: 2))
                    try vm.arrayPush(arrayVal: vm.tempRoot(at: pair), element: .number(Double(start)))
                    try vm.arrayPush(arrayVal: vm.tempRoot(at: pair), element: .number(Double(end)))
                    try vm.setProperty(vm.tempRoot(at: colors), atomId: vm.internAtom(name), value: vm.tempRoot(at: pair))
                    vm.popTempRoots(to: pair)
                }
                return vm.tempRoot(at: colors)
            }
            try set("styles") {
                let styles = vm.pushTempRoot(.object(try vm.allocObjectCell(inlineCap: 12, proto: .null)))
                defer { vm.popTempRoots(to: styles) }
                for (name, color) in Self.inspectStyles {
                    try NodeHelper.setStringProp(on: vm.tempRoot(at: styles), name: name, value: color, vm: vm)
                }
                return vm.tempRoot(at: styles)
            }
            let getter = vm.pushTempRoot(try vm.registerNativeFunction(getDefaultOptionsFn, name: "get", snapshotKey: "chamois.node.util.inspect.defaults.get"))
            let setter = vm.pushTempRoot(try vm.registerNativeFunction(setDefaultOptionsFn, name: "set", length: 1, snapshotKey: "chamois.node.util.inspect.defaults.set"))
            try NodeHelper.defineAccessor(on: mark, name: "defaultOptions", getter: getter, setter: setter, vm: vm)
            return vm.tempRoot(at: mark)
        }
    }

    /// The function `options.stylize` for custom functions of objects.
    static func stylizeFunction(colors: Bool, on vm: JSVM) throws -> JSValue {
        try hiddenGlobal(colors ? stylizeKeys.colors : stylizeKeys.plain, on: vm) {
            colors
                ? try vm.registerNativeFunction(stylizeWithColorFn, name: "stylizeWithColor", length: 2, snapshotKey: "chamois.node.util.stylizeWithColor")
                : try vm.registerNativeFunction(stylizeNoColorFn, name: "stylizeNoColor", length: 1, snapshotKey: "chamois.node.util.stylizeNoColor")
        }
    }

    static func registerInspectSnapshotFunctions(into map: inout [String: NativeFunction]) {
        map["chamois.node.util.format"] = formatFn
        map["chamois.node.util.formatWithOptions"] = formatWithOptionsFn
        map["chamois.node.util.inspect"] = inspectFn
        map["chamois.node.util.inspect.defaults.get"] = getDefaultOptionsFn
        map["chamois.node.util.inspect.defaults.set"] = setDefaultOptionsFn
        map["chamois.node.util.stylizeWithColor"] = stylizeWithColorFn
        map["chamois.node.util.stylizeNoColor"] = stylizeNoColorFn
    }

    static let inspectColors: [(String, Int, Int)] = {
        var colors = [
            ("reset", 0, 0), ("bold", 1, 22), ("dim", 2, 22), ("italic", 3, 23), ("underline", 4, 24), ("blink", 5, 25), ("inverse", 7, 27),
            ("hidden", 8, 28), ("strikethrough", 9, 29), ("doubleunderline", 21, 24),
        ]
        let names = ["black", "red", "green", "yellow", "blue", "magenta", "cyan", "white"]
        func capitalized(_ name: String) -> String { name.prefix(1).uppercased() + name.dropFirst() }
        for (i, name) in names.enumerated() { colors.append((name, 30 + i, 39)) }
        for (i, name) in names.enumerated() { colors.append(("bg" + capitalized(name), 40 + i, 49)) }
        colors += [("framed", 51, 54), ("overlined", 53, 55)]
        for (i, name) in names.enumerated() { colors.append((i == 0 ? "gray" : name + "Bright", 90 + i, 39)) }
        for (i, name) in names.enumerated() { colors.append((i == 0 ? "bgGray" : "bg" + capitalized(name) + "Bright", 100 + i, 49)) }
        return colors
    }()

    private static let inspectStyles = [
        ("special", "cyan"), ("number", "yellow"), ("bigint", "yellow"), ("boolean", "yellow"), ("undefined", "grey"), ("null", "bold"),
        ("string", "green"), ("symbol", "green"), ("date", "magenta"), ("regexp", "red"), ("module", "underline"),
    ]

    // MARK: Options

    /// The options that calls without options use. The temp roots of the options stay: the caller removes them.
    static func defaultInspectOptions(on vm: JSVM) throws -> InspectOptions {
        var options = InspectOptions()
        let object = vm.getGlobal(defaultOptionsKey)
        if object.isObject {
            try options.update(from: vm.pushTempRoot(object), on: vm)
            options.userOptions = nil
        }
        return options
    }

    private nonisolated(unsafe) static let getDefaultOptionsFn: NativeFunction = { vm, _, _ in
        try hiddenGlobal(defaultOptionsKey, on: vm) { try NodeInspector.object(with: InspectOptions(), on: vm) }
    }

    private nonisolated(unsafe) static let setDefaultOptionsFn: NativeFunction = { vm, this, args in
        guard let first = args.first, first.isObject else {
            try NodeHelper.throwNodeError(vm: vm, code: "ERR_INVALID_ARG_TYPE", message: "The \"options\" argument must be of type object", ctorName: "TypeError")
        }
        let source = vm.pushTempRoot(first)
        defer { vm.popTempRoots(to: source) }
        let target = vm.pushTempRoot(try getDefaultOptionsFn(vm, this, args))
        for key in try vm.inspectedKeys(at: source, showHidden: false) {
            let value = try vm.getPropertyThrowing(vm.tempRoot(at: source), atomId: key.atom)
            try vm.setProperty(vm.tempRoot(at: target), atomId: key.atom, value: value)
        }
        return .undefined
    }

    // MARK: Functions

    /// Runs `body` with the temp roots of the arguments.
    static func withRoots<R>(_ args: UnsafeBufferPointer<JSValue>, on vm: JSVM, _ body: (Range<Int>) throws -> R) rethrows -> R {
        let mark = vm.pushTempRoot(.undefined)
        defer { vm.popTempRoots(to: mark) }
        for arg in args { _ = vm.pushTempRoot(arg) }
        return try body(mark + 1..<mark + 1 + args.count)
    }

    nonisolated(unsafe) static let inspectFn: NativeFunction = { vm, _, args in
        try withRoots(args, on: vm) { roots in
            var options = try defaultInspectOptions(on: vm)
            func argument(_ index: Int) -> JSValue { index < roots.count ? vm.tempRoot(at: roots.lowerBound + index) : .undefined }
            if !argument(2).isUndefined { (options.depth, options.isDepthNull) = (argument(2).asNumber ?? .infinity, argument(2).isNull) }
            if !argument(3).isUndefined { options.colors = vm.isTruthy(argument(3)) }
            if let showHidden = argument(1).asBool {
                options.showHidden = showHidden
            } else if roots.count > 1 {
                try options.update(from: roots.lowerBound + 1, on: vm)
            }
            let value = roots.isEmpty ? vm.pushTempRoot(.undefined) : roots.lowerBound
            return try vm.allocString(bytes: try NodeInspector.text(at: value, on: vm, options: options))
        }
    }

    nonisolated(unsafe) static let formatFn: NativeFunction = { vm, _, args in
        try withRoots(args, on: vm) { roots in
            try vm.allocString(bytes: try format(roots, options: try defaultInspectOptions(on: vm), on: vm))
        }
    }

    nonisolated(unsafe) static let formatWithOptionsFn: NativeFunction = { vm, _, args in
        guard let first = args.first, first.isObject else {
            try NodeHelper.throwNodeError(vm: vm, code: "ERR_INVALID_ARG_TYPE", message: "The \"inspectOptions\" argument must be of type object", ctorName: "TypeError")
        }
        return try withRoots(args, on: vm) { roots in
            var options = try defaultInspectOptions(on: vm)
            try options.update(from: roots.lowerBound, on: vm)
            return try vm.allocString(bytes: try format(roots.dropFirst(), options: options, on: vm))
        }
    }

    private nonisolated(unsafe) static let stylizeNoColorFn: NativeFunction = { _, _, args in args.first ?? .undefined }

    private nonisolated(unsafe) static let stylizeWithColorFn: NativeFunction = { vm, _, args in
        guard args.count > 1, let style = vm.readString(args[1]).flatMap(NodeInspector.Style.init), style.codes != nil else { return args.first ?? .undefined }
        return try withRoots(args, on: vm) { roots in
            try vm.allocString(bytes: NodeInspector.stylize(try vm.stringText(at: roots.lowerBound), style, colors: true))
        }
    }

    // MARK: Format

    /// The text of `util.format(...)` for the temp roots `args`.
    static func format(_ args: Range<Int>, options: InspectOptions, on vm: JSVM) throws -> [UInt8] {
        func value(_ root: Int) -> JSValue { vm.tempRoot(at: root) }
        func isText(_ value: JSValue) -> Bool { value.isString && !vm.isSymbolValue(value) }
        var next = args.lowerBound, output: [UInt8] = [], isFirst = true
        if let first = args.first, isText(value(first)) {
            let text = vm.stringBytes(value(first))
            if args.count == 1 { return text }
            let percent = UInt8(ascii: "%")
            var last = 0, i = 0
            while i < text.count - 1 {
                defer { i += 1 }
                guard text[i] == percent else { continue }
                i += 1
                if text[i] == percent {
                    output += text[last..<i]
                    last = i + 1
                    continue
                }
                guard next + 1 != args.upperBound, let part = try formatPlaceholder(text[i], at: next + 1, options: options, on: vm) else { continue }
                next += 1
                output += text[last..<(i - 1)] + part
                last = i + 1
            }
            if last != 0 {
                next += 1
                isFirst = false
                output += text[last...]
            }
        }
        while next < args.upperBound {
            if !isFirst { output.append(32) }
            isFirst = false
            output += isText(value(next)) ? vm.stringBytes(value(next)) : try NodeInspector.text(at: next, on: vm, options: options)
            next += 1
        }
        return output
    }

    /// The text for `%s` and the other placeholders, or nil when the character is not a placeholder.
    private static func formatPlaceholder(_ character: UInt8, at root: Int, options: InspectOptions, on vm: JSVM) throws -> [UInt8]? {
        let value = vm.tempRoot(at: root)
        func number(_ number: Double) -> [UInt8] { Array(NodeInspector.numberText(number, separator: options.numericSeparator, on: vm).utf8) }
        func bigInt() -> [UInt8] { Array(NodeInspector.bigIntText(value, separator: options.numericSeparator, on: vm).utf8) }
        let nan = Array("NaN".utf8)
        var options = options
        switch character {
        case UInt8(ascii: "s"):
            if let double = value.asNumber { return number(double) }
            if vm.isBigIntValue(value) { return bigInt() }
            if !value.isObject || vm.inspectedKind(of: value) == .function { return try vm.stringText(at: root) }
            if try !hasBuiltinToString(root, on: vm) { return try vm.stringText(at: root) }
            (options.compact, options.colors, options.depth) = (.levels(3), false, 0)
            return try NodeInspector.text(at: root, on: vm, options: options)
        case UInt8(ascii: "d"):
            if vm.isBigIntValue(value) { return bigInt() }
            return vm.isSymbolValue(value) ? nan : number(try vm.toNumberThrowing(value))
        case UInt8(ascii: "i"), UInt8(ascii: "f"):
            let isInteger = character == UInt8(ascii: "i")
            if isInteger, vm.isBigIntValue(value) { return bigInt() }
            if vm.isSymbolValue(value) { return nan }
            return number(vm.parseNumberPrefix(String(decoding: try vm.stringText(at: root), as: UTF8.self), isInteger: isInteger))
        case UInt8(ascii: "j"):
            return try json(root, on: vm)
        case UInt8(ascii: "O"):
            return try NodeInspector.text(at: root, on: vm, options: options)
        case UInt8(ascii: "o"):
            (options.showHidden, options.showProxy, options.depth) = (true, true, 4)
            return try NodeInspector.text(at: root, on: vm, options: options)
        case UInt8(ascii: "c"):
            return []
        default:
            return nil
        }
    }

    private static func json(_ root: Int, on vm: JSVM) throws -> [UInt8] {
        let mark = vm.pushTempRoot(vm.getGlobal("JSON"))
        defer { vm.popTempRoots(to: mark) }
        let stringify = vm.pushTempRoot(try vm.getPropertyThrowing(vm.tempRoot(at: mark), atomId: vm.internAtom("stringify")))
        do {
            let result = try vm.call(vm.tempRoot(at: stringify), thisVal: vm.tempRoot(at: mark), args: [vm.tempRoot(at: root)])
            return result.isString ? vm.stringBytes(result) : Array("undefined".utf8)
        } catch VMError.jsException(let message) where message.hasPrefix("TypeError: Converting circular structure to JSON") {
            _ = vm.takePendingExceptionValue()
            return Array("[Circular]".utf8)
        }
    }

    /// Does `String(object)` use a function of the engine? Then `%s` shows the properties of the object.
    private static func hasBuiltinToString(_ root: Int, on vm: JSVM) throws -> Bool {
        let mark = vm.pushTempRoot(vm.tempRoot(at: root))
        defer { vm.popTempRoots(to: mark) }
        var object = mark
        while let proxy = vm.inspectedProxy(vm.tempRoot(at: object)) {
            if proxy.target.isNull { return true }
            object = vm.pushTempRoot(proxy.target)
        }
        let names = [vm.internAtom("toString"), vm.toPrimitiveAtom]
        let found = try names.filter { vm.isCallable(try vm.getPropertyThrowing(vm.tempRoot(at: object), atomId: $0)) }
        if found.isEmpty { return true }
        func hasOwn(_ object: Int) throws -> Bool { try found.contains { try vm.inspectedProperty(at: object, atom: $0) != nil } }
        while try !hasOwn(object) {
            object = vm.pushTempRoot(try vm.getPrototypeOfThrowing(vm.tempRoot(at: object)))
            if vm.tempRoot(at: object).isNull { return true }
        }
        if vm.tempRoot(at: object) == vm.tempRoot(at: mark) { return false }
        guard case .data(let constructor, _)? = try vm.inspectedProperty(at: object, atom: vm.internAtom("constructor")), vm.isCallable(constructor) else { return false }
        return vm.readString(try vm.getPropertyThrowing(constructor, atomId: vm.internAtom("name"))).map(NodeInspector.builtinNames.contains) ?? false
    }
}

/// The functions of the global `console`. Their state (groups, counters, timers) is a hidden object, so that forks and
/// snapshots have it too.
enum NodeConsole {
    private static let stateKey = "__ch_node_console"

    private nonisolated(unsafe) static let functions: [(name: String, function: NativeFunction)] = [
        ("log", { try print($2, .log, on: $0) }),
        ("info", { try print($2, .log, on: $0) }),
        ("debug", { try print($2, .log, on: $0) }),
        ("warn", { try print($2, .warn, on: $0) }),
        ("error", { try print($2, .error, on: $0) }),
        ("dir", dir),
        ("time", time),
        ("timeEnd", { try logTime($2, on: $0, isEnd: true) }),
        ("timeLog", { try logTime($2, on: $0, isEnd: false) }),
        ("trace", trace),
        ("assert", assert),
        ("clear", clear),
        ("count", count),
        ("countReset", countReset),
        ("group", group),
        ("groupEnd", groupEnd),
        ("table", table),
        ("dirxml", { try print($2, .log, on: $0) }),
        ("groupCollapsed", group),
    ]

    private static func snapshotKey(_ name: String) -> String { "chamois.node.console.\(name)" }

    static func registerSnapshotFunctions(into map: inout [String: NativeFunction]) {
        for (name, function) in functions { map[snapshotKey(name)] = function }
    }

    /// Replaces the functions of `console`. With `lazily`, the first read of a function makes it.
    static func install(on vm: JSVM, lazily: Bool) throws {
        let mark = vm.pushTempRoot(vm.getGlobal("console"))
        defer { vm.popTempRoots(to: mark) }
        guard vm.tempRoot(at: mark).isObject else { return }
        if lazily {
            try vm.defineLazyProperties(on: vm.tempRoot(at: mark), descriptors: functions.map { LazyPropertyDescriptor(name: $0.name) }) { vm, console, atom in
                let name = vm.atomName(atom)
                guard let index = functions.firstIndex(where: { $0.name == name }) else { return .undefined }
                if index > 4 { try ensureState(console: console, on: vm) }
                return try vm.registerNativeFunction(functions[index].function, name: name, snapshotKey: snapshotKey(name))
            }
        } else {
            try ensureState(console: vm.tempRoot(at: mark), on: vm)
            for (name, function) in functions {
                try NodeHelper.defineMethod(on: vm.tempRoot(at: mark), name: name, snapshotKey: snapshotKey(name), vm: vm, function)
            }
        }
    }

    // MARK: State

    private static func ensureState(console: JSValue, on vm: JSVM) throws {
        guard !vm.getGlobal(stateKey).isObject else { return }
        let mark = vm.pushTempRoot(console)
        defer { vm.popTempRoots(to: mark) }
        let state = vm.pushTempRoot(.object(try vm.allocObjectCell(inlineCap: 4, proto: .null)))
        func set(_ name: String, _ value: JSValue) throws { try vm.setProperty(vm.tempRoot(at: state), atomId: vm.internAtom(name), value: value) }
        // The functions call the functions of this object, which the program can replace.
        try set("console", vm.tempRoot(at: mark))
        try set("indentation", .number(0))
        try set("counts", .object(try vm.allocObjectCell(proto: .null)))
        try set("times", .object(try vm.allocObjectCell(proto: .null)))
        try vm.defineBuiltin(.object(vm.globalObject), name: stateKey, value: vm.tempRoot(at: state), attrs: .builtinMeta)
    }

    private static func state(_ name: String, on vm: JSVM) -> JSValue {
        let state = vm.getGlobal(stateKey)
        return state.isObject ? vm.getProperty(state, atomId: vm.internAtom(name)) : .undefined
    }

    private static func setState(_ name: String, _ value: JSValue, on vm: JSVM) throws {
        try vm.setProperty(vm.getGlobal(stateKey), atomId: vm.internAtom(name), value: value)
    }

    /// Calls a function of the console object with the temp roots `args`.
    private static func callConsole(_ name: String, _ args: [Int], on vm: JSVM) throws {
        let console = vm.pushTempRoot(state("console", on: vm))
        defer { vm.popTempRoots(to: console) }
        let function = vm.pushTempRoot(try vm.getPropertyThrowing(vm.tempRoot(at: console), atomId: vm.internAtom(name)))
        _ = try vm.call(vm.tempRoot(at: function), thisVal: vm.tempRoot(at: console), args: args.map { vm.tempRoot(at: $0) })
    }

    private static func callConsole(_ name: String, text: [UInt8], on vm: JSVM) throws {
        let mark = vm.pushTempRoot(try vm.allocString(bytes: text))
        defer { vm.popTempRoots(to: mark) }
        try callConsole(name, [mark], on: vm)
    }

    /// The label of a counter or a timer: `String(args[0])`, or "default".
    private static func label(_ roots: Range<Int>, on vm: JSVM) throws -> String {
        guard let first = roots.first, !vm.tempRoot(at: first).isUndefined else { return "default" }
        return try vm.toJSString(vm.tempRoot(at: first))
    }

    // MARK: Lines

    private static func write(_ text: [UInt8], _ level: ConsoleLevel, on vm: JSVM) {
        var text = text
        if let indentation = state("indentation", on: vm).asNumber, indentation > 0 {
            let space = [UInt8](repeating: 32, count: Int(indentation))
            text = text.reduce(into: space) { line, byte in
                line.append(byte)
                if byte == 10 { line += space }
            }
        }
        vm.writeConsoleLine(String(decoding: text, as: UTF8.self), level: level)
    }

    private static func options(isError: Bool, on vm: JSVM) throws -> InspectOptions {
        var options = try NodeUtil.defaultInspectOptions(on: vm)
        if vm.consoleHasColors?(isError) ?? false { options.colors = true }
        return options
    }

    static func text(_ args: Range<Int>, isError: Bool, on vm: JSVM) throws -> [UInt8] {
        if args.count == 1, vm.tempRoot(at: args.lowerBound).isString, !vm.isSymbolValue(vm.tempRoot(at: args.lowerBound)) {
            return vm.stringBytes(vm.tempRoot(at: args.lowerBound))
        }
        return try NodeUtil.format(args, options: try options(isError: isError, on: vm), on: vm)
    }

    private static func print(_ args: UnsafeBufferPointer<JSValue>, _ level: ConsoleLevel, on vm: JSVM) throws -> JSValue {
        try NodeUtil.withRoots(args, on: vm) { roots in write(try text(roots, isError: level != .log, on: vm), level, on: vm) }
        return .undefined
    }

    private nonisolated(unsafe) static let dir: NativeFunction = { vm, _, args in
        try NodeUtil.withRoots(args, on: vm) { roots in
            var options = try options(isError: false, on: vm)
            options.customInspect = false
            if roots.count > 1 { try options.update(from: roots.lowerBound + 1, on: vm) }
            let value = roots.first ?? vm.pushTempRoot(.undefined)
            write(try NodeInspector.text(at: value, on: vm, options: options), .log, on: vm)
        }
        return .undefined
    }

    private nonisolated(unsafe) static let trace: NativeFunction = { vm, _, args in
        try NodeUtil.withRoots(args, on: vm) { roots in
            let message = String(decoding: try text(roots, isError: true, on: vm), as: UTF8.self)
            try callConsole("error", text: try vm.currentStackText(header: message.isEmpty ? "Trace" : "Trace: " + message), on: vm)
        }
        return .undefined
    }

    private nonisolated(unsafe) static let assert: NativeFunction = { vm, _, args in
        guard args.isEmpty || !vm.isTruthy(args[0]) else { return .undefined }
        try NodeUtil.withRoots(args, on: vm) { roots in
            var rest = Array(roots.dropFirst()), message = Array("Assertion failed".utf8)
            if let first = rest.first, vm.tempRoot(at: first).isString, !vm.isSymbolValue(vm.tempRoot(at: first)) {
                message += Array(": ".utf8) + vm.stringBytes(vm.tempRoot(at: first))
                rest.removeFirst()
            }
            try callConsole("warn", [vm.pushTempRoot(try vm.allocString(bytes: message))] + rest, on: vm)
        }
        return .undefined
    }

    private nonisolated(unsafe) static let clear: NativeFunction = { vm, _, _ in
        // Only for a terminal of the CLI.
        guard vm.consoleHasColors != nil, ch_fd_isatty(1) != 0 else { return .undefined }
        var error: Int32 = 0
        let codes = Array("\u{1B}[1;1H\u{1B}[0J".utf8)
        _ = codes.withUnsafeBytes { ch_fd_write(1, $0.baseAddress, $0.count, &error) }
        return .undefined
    }

    private nonisolated(unsafe) static let group: NativeFunction = { vm, _, args in
        if !args.isEmpty { try NodeUtil.withRoots(args, on: vm) { try callConsole("log", Array($0), on: vm) } }
        try setState("indentation", .number((state("indentation", on: vm).asNumber ?? 0) + 2), on: vm)
        return .undefined
    }

    private nonisolated(unsafe) static let groupEnd: NativeFunction = { vm, _, _ in
        try setState("indentation", .number(max(0, (state("indentation", on: vm).asNumber ?? 0) - 2)), on: vm)
        return .undefined
    }

    // MARK: Counters and timers

    private nonisolated(unsafe) static let count: NativeFunction = { vm, _, args in
        try NodeUtil.withRoots(args, on: vm) { roots in
            let label = try label(roots, on: vm), atom = vm.internAtom(label)
            let count = (vm.getProperty(state("counts", on: vm), atomId: atom).asNumber ?? 0) + 1
            try vm.setProperty(state("counts", on: vm), atomId: atom, value: .number(count))
            try callConsole("log", text: Array("\(label): \(Int(count))".utf8), on: vm)
        }
        return .undefined
    }

    private nonisolated(unsafe) static let countReset: NativeFunction = { vm, _, args in
        try NodeUtil.withRoots(args, on: vm) { roots in
            let label = try label(roots, on: vm), atom = vm.internAtom(label)
            if vm.getProperty(state("counts", on: vm), atomId: atom).asNumber == nil {
                NodeProcess.warn("Count for '\(label)' does not exist", on: vm)
            } else {
                try vm.setProperty(state("counts", on: vm), atomId: atom, value: .undefined)
            }
        }
        return .undefined
    }

    private nonisolated(unsafe) static let time: NativeFunction = { vm, _, args in
        try NodeUtil.withRoots(args, on: vm) { roots in
            let label = try label(roots, on: vm), atom = vm.internAtom(label)
            if vm.getProperty(state("times", on: vm), atomId: atom).asNumber != nil {
                NodeProcess.warn("Label '\(label)' already exists for console.time()", on: vm)
            } else {
                try vm.setProperty(state("times", on: vm), atomId: atom, value: .number(Double(ChamoisPlatform.monotonicNanoseconds())))
            }
        }
        return .undefined
    }

    private static func logTime(_ args: UnsafeBufferPointer<JSValue>, on vm: JSVM, isEnd: Bool) throws -> JSValue {
        try NodeUtil.withRoots(args, on: vm) { roots in
            let label = try label(roots, on: vm), atom = vm.internAtom(label)
            guard let start = vm.getProperty(state("times", on: vm), atomId: atom).asNumber else {
                NodeProcess.warn("No such label '\(label)' for console.\(isEnd ? "timeEnd" : "timeLog")()", on: vm)
                return
            }
            let time = timeText((Double(ChamoisPlatform.monotonicNanoseconds()) - start) / 1_000_000)
            var line = [vm.pushTempRoot(try vm.allocString("%s: %s"))]
            line.append(vm.pushTempRoot(try vm.allocString(label)))
            line.append(vm.pushTempRoot(try vm.allocString(time)))
            try callConsole("log", line + (isEnd ? [] : Array(roots.dropFirst())), on: vm)
            if isEnd { try vm.setProperty(state("times", on: vm), atomId: atom, value: .undefined) }
        }
        return .undefined
    }

    /// `1.234ms`, `1.234s`, `1:02.345 (m:ss.mmm)`, or `1:02:03.456 (h:mm:ss.mmm)`.
    static func timeText(_ milliseconds: Double) -> String {
        func pad(_ value: Int, _ width: Int) -> String {
            let text = String(value)
            return String(repeating: "0", count: max(0, width - text.count)) + text
        }
        guard milliseconds >= 1000 else {
            let micros = Int((milliseconds * 1000).rounded()), fraction = micros % 1000
            var text = "\(micros / 1000)"
            if fraction != 0 {
                text += "." + pad(fraction, 3)
                while text.hasSuffix("0") { text.removeLast() }
            }
            return text + "ms"
        }
        let total = Int(milliseconds.rounded()), (hours, minutes) = (total / 3_600_000, total / 60_000 % 60)
        let fraction = pad(total % 1000, 3), seconds = total / 1000 % 60
        if hours == 0, minutes == 0 { return "\(seconds).\(fraction)s" }
        return (hours != 0 ? "\(hours):\(pad(minutes, 2))" : "\(minutes)") + ":\(pad(seconds, 2)).\(fraction) (\(hours != 0 ? "h:m" : "")m:ss.mmm)"
    }

    // MARK: Tables

    private nonisolated(unsafe) static let table: NativeFunction = { vm, _, args in
        try NodeUtil.withRoots(args, on: vm) { roots in
            let data = roots.first ?? vm.pushTempRoot(.undefined)
            var properties: [InspectedKey]?
            if roots.count > 1, !vm.tempRoot(at: roots.lowerBound + 1).isUndefined {
                let list = roots.lowerBound + 1
                guard vm.inspectedKind(of: vm.tempRoot(at: list)) == .array else {
                    try NodeHelper.throwNodeError(vm: vm, code: "ERR_INVALID_ARG_TYPE", message: "The \"properties\" argument must be an instance of Array", ctorName: "TypeError")
                }
                properties = try (0..<vm.arrayLength(at: list)).map { i in
                    let mark = vm.pushTempRoot(try vm.getPropertyThrowing(vm.tempRoot(at: list), atomId: vm.internAtom(String(i))))
                    defer { vm.popTempRoots(to: mark) }
                    return InspectedKey(atom: vm.internAtom(try vm.toPropertyKey(vm.tempRoot(at: mark))), text: try vm.stringText(at: mark), isSymbol: false)
                }
            }
            guard vm.tempRoot(at: data).isObject, vm.inspectedKind(of: vm.tempRoot(at: data)) != .function else {
                return try callConsole("log", [data], on: vm)
            }
            try callConsole("log", text: try tableText(data, properties: properties, on: vm), on: vm)
        }
        return .undefined
    }

    private static func tableText(_ data: Int, properties: [InspectedKey]?, on vm: JSVM) throws -> [UInt8] {
        let base = try options(isError: false, on: vm)
        func isPrimitive(_ root: Int) -> Bool { !vm.tempRoot(at: root).isObject && !vm.tempRoot(at: root).isClosure }
        func cell(_ root: Int) throws -> [UInt8] {
            var options = base
            (options.depth, options.maxArrayLength, options.breakLength) = (0, 3, .infinity)
            if !isPrimitive(root) {
                switch vm.inspectedKind(of: vm.tempRoot(at: root)) {
                case .array, .typedArray, .function: break
                default: if try vm.inspectedObjectKeys(at: root).count > 2 { options.depth = -1 }
                }
            }
            return try NodeInspector.text(at: root, on: vm, options: options)
        }
        func cell(_ value: JSValue) throws -> [UInt8] {
            let mark = vm.pushTempRoot(value)
            defer { vm.popTempRoots(to: mark) }
            return try cell(mark)
        }
        func text(_ string: String) -> [UInt8] { Array(string.utf8) }

        switch vm.inspectedKind(of: vm.tempRoot(at: data)) {
        case .map, .set, .mapIterator, .setIterator:
            let first = vm.pushTempRoot(.undefined) + 1
            let (_, count, isKeyValue) = vm.pushInspectedEntries(at: data, limit: .max)
            let indexes = try (0..<count).map { try cell(.number(Double($0))) }
            guard isKeyValue else {
                return grid([text("(iteration index)"), text("Values")], [indexes, try (0..<count).map { try cell(first + $0) }])
            }
            return grid(
                [text("(iteration index)"), text("Key"), text("Values")],
                [indexes, try (0..<count).map { try cell(first + 2 * $0) }, try (0..<count).map { try cell(first + 2 * $0 + 1) }])
        default:
            break
        }

        let rows = try vm.inspectedObjectKeys(at: data)
        var columns: [[UInt8]: [Int: [UInt8]]] = [:], order: [[UInt8]] = [], values: [Int: [UInt8]] = [:]
        for (i, row) in rows.enumerated() {
            let item = vm.pushTempRoot(try vm.getPropertyThrowing(vm.tempRoot(at: data), atomId: row.atom))
            defer { vm.popTempRoots(to: item) }
            let isPrimitive = isPrimitive(item)
            if isPrimitive, properties == nil {
                values[i] = try cell(item)
                continue
            }
            for key in try properties ?? vm.inspectedObjectKeys(at: item) {
                if columns[key.text] == nil {
                    columns[key.text] = [:]
                    order.append(key.text)
                }
                guard !isPrimitive, try vm.inspectedProperty(at: item, atom: key.atom) != nil else { continue }
                columns[key.text]![i] = try cell(try vm.getPropertyThrowing(vm.tempRoot(at: item), atomId: key.atom))
            }
        }
        // The order of the properties of an object: first the indexes.
        func index(_ key: [UInt8]) -> UInt32? { UInt32(String(decoding: key, as: UTF8.self)).flatMap { $0 != .max && Array(String($0).utf8) == key ? $0 : nil } }
        let keys = order.compactMap(index).sorted().map { Array(String($0).utf8) } + order.filter { index($0) == nil }
        var head = [text("(index)")] + keys, body = [rows.map(\.text)]
        body += keys.map { key in rows.indices.map { columns[key]![$0] ?? [] } }
        if !values.isEmpty {
            head.append(text("Values"))
            body.append(rows.indices.map { values[$0] ?? [] })
        }
        return grid(head, body)
    }

    /// The text of a table with a line for each row.
    private static func grid(_ head: [[UInt8]], _ columns: [[[UInt8]]]) -> [UInt8] {
        let widths = zip(head, columns).map { head, cells in cells.reduce(NodeInspector.width(head)) { max($0, NodeInspector.width($1)) } }
        func border(_ left: String, _ middle: String, _ right: String) -> [UInt8] {
            Array((left + widths.map { String(repeating: "─", count: $0 + 2) }.joined(separator: middle) + right).utf8)
        }
        func row(_ cells: [[UInt8]]) -> [UInt8] {
            let texts = zip(cells, widths).map { cell, width in cell + [UInt8](repeating: 32, count: width - NodeInspector.width(cell)) }
            return Array("│ ".utf8) + texts.joined(separator: Array(" │ ".utf8)) + Array(" │".utf8)
        }
        var lines = [border("┌", "┬", "┐"), row(head), border("├", "┼", "┤")]
        for i in 0..<(columns.first?.count ?? 0) { lines.append(row(columns.map { $0[i] })) }
        lines.append(border("└", "┴", "┘"))
        return Array(lines.joined(separator: [10]))
    }
}
