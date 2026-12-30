import ChamoisCore
@_spi(ChamoisInternal) import ChamoisVM

/// The options of `util.inspect`.
struct InspectOptions {
    enum Compact: Equatable {
        /// All entries on one line, when they are short enough.
        case all
        /// The entries of the innermost levels on one line. 0 is `false`.
        case levels(Int)
    }

    var showHidden = false
    /// `Double.infinity` for `null`, and NaN (no limit) for `undefined`.
    var depth = 2.0 { didSet { isDepthNull = false } }
    var isDepthNull = false
    var colors = false
    var customInspect = true
    var showProxy = false
    var maxArrayLength = 100.0
    var maxStringLength = 10_000.0
    var breakLength = 80.0
    var compact = Compact.levels(3)
    var sorted = false
    /// The temp root of a function that compares two entries.
    var comparator: Int?
    /// "get" or "set" for only these getters, "all" for all.
    var getters: String?
    var numericSeparator = false
    /// The temp root of the object with the options that are not in this list. Custom functions get them.
    var userOptions: Int?

    static let names = [
        "showHidden", "depth", "colors", "customInspect", "showProxy", "maxArrayLength", "maxStringLength", "breakLength", "compact", "sorted",
        "getters", "numericSeparator",
    ]

    /// Sets the options from the own enumerable properties of the object at the temp root `root`, which must stay a root.
    mutating func update(from root: Int, on vm: JSVM) throws {
        guard vm.tempRoot(at: root).isObject || vm.isCallable(vm.tempRoot(at: root)) else { return }
        for key in try vm.inspectedKeys(at: root, showHidden: false) where !key.isSymbol {
            let name = String(decoding: key.text, as: UTF8.self)
            guard Self.names.contains(name) else {
                if name != "stylize", userOptions == nil { userOptions = root }
                continue
            }
            let value = try vm.getPropertyThrowing(vm.tempRoot(at: root), atomId: key.atom)
            func number(_ old: Double) -> Double { value.isNull ? .infinity : value.asNumber ?? old }
            switch name {
            case "showHidden": showHidden = vm.isTruthy(value)
            case "depth": (depth, isDepthNull) = (number(value.isUndefined ? .nan : depth), value.isNull)
            case "colors": colors = vm.isTruthy(value)
            case "customInspect": customInspect = vm.isTruthy(value)
            case "showProxy": showProxy = vm.isTruthy(value)
            case "maxArrayLength": maxArrayLength = number(maxArrayLength)
            case "maxStringLength": maxStringLength = number(maxStringLength)
            case "breakLength": breakLength = number(breakLength)
            case "compact": compact = value.asBool == true ? .all : .levels(Int(max(0, min(value.asNumber ?? 0, 1_000_000))))
            case "sorted":
                sorted = vm.isTruthy(value)
                comparator = vm.isCallable(value) ? vm.pushTempRoot(value) : nil
            case "getters": getters = value.isString ? vm.readString(value) : vm.isTruthy(value) ? "all" : nil
            default: numericSeparator = vm.isTruthy(value)
            }
        }
    }
}

/// The text of values like `util.inspect` of Node.js.
///
/// The texts are WTF-8 bytes: a JavaScript string can have lone surrogates, and lengths are in UTF-16 code units.
/// All values are temp roots, because each allocation can start a GC.
// @ref LLP 0007#text-of-values -- the rules are the rules of Node.js, and the tests compare with it
final class NodeInspector {
    typealias Text = [UInt8]

    /// The names of the colors of Node.js for the kinds of values.
    enum Style: String {
        case special, number, bigint, boolean, undefined, null, string, symbol, date, regexp, name

        var codes: (String, String)? {
            switch self {
            case .special: return ("36", "39")
            case .number, .bigint, .boolean: return ("33", "39")
            case .undefined: return ("90", "39")
            case .null: return ("1", "22")
            case .string, .symbol: return ("32", "39")
            case .date: return ("35", "39")
            case .regexp: return ("31", "39")
            case .name: return nil
            }
        }
    }

    private enum EntryType { case object, array, arrayExtras }

    static let customSymbolName = "nodejs.util.inspect.custom"

    let vm: JSVM
    var options: InspectOptions
    var indentation = 0
    private var currentDepth = 0
    /// The objects that the text is inside of.
    private var seen: [Int] = []
    /// The objects that contain themselves, in the order of their numbers.
    private var circular: [HostRoot] = []
    /// The length of the texts at each indentation, for the limit of very large texts.
    private var budget: [Int: Int] = [:]

    init(vm: JSVM, options: InspectOptions) {
        self.vm = vm
        self.options = options
    }

    static func text(of value: JSValue, on vm: JSVM, options: InspectOptions = InspectOptions()) throws -> Text {
        let root = vm.pushTempRoot(value)
        defer { vm.popTempRoots(to: root) }
        return try text(at: root, on: vm, options: options)
    }

    static func text(at root: Int, on vm: JSVM, options: InspectOptions) throws -> Text {
        let inspector = NodeInspector(vm: vm, options: options)
        defer { inspector.circular.forEach { vm.unpinRoot($0) } }
        return try inspector.format(root, depth: 0)
    }

    func value(_ root: Int) -> JSValue { vm.tempRoot(at: root) }

    /// Runs `body` with a new temp root for `value`.
    private func rooted<R>(_ value: JSValue, _ body: (Int) throws -> R) rethrows -> R {
        let root = vm.pushTempRoot(value)
        defer { vm.popTempRoots(to: root) }
        return try body(root)
    }

    // MARK: Text

    static func stylize(_ text: Text, _ style: Style, colors: Bool) -> Text {
        guard colors, let (start, end) = style.codes else { return text }
        return Array("\u{1B}[\(start)m".utf8) + text + Array("\u{1B}[\(end)m".utf8)
    }

    func stylize(_ text: Text, _ style: Style) -> Text { Self.stylize(text, style, colors: options.colors) }
    func stylize(_ text: String, _ style: Style) -> Text { stylize(Text(text.utf8), style) }
    private func special(_ text: String) -> Text { stylize(text, .special) }

    /// The number of UTF-16 code units.
    static func length(_ text: Text) -> Int {
        text.reduce(into: 0) { $0 += ($1 & 0xC0) == 0x80 ? 0 : $1 >= 0xF0 ? 2 : 1 }
    }

    /// The length without the codes of colors.
    func plainLength(_ text: Text) -> Int { Self.length(options.colors ? Self.removeColors(text) : text) }

    private static func removeColors(_ text: Text) -> Text {
        guard text.contains(0x1B) else { return text }
        var out = Text(), i = 0
        while i < text.count {
            if text[i] == 0x1B, i + 1 < text.count, text[i + 1] == UInt8(ascii: "["),
               let end = text[(i + 2)...].firstIndex(where: { !($0 >= 0x30 && $0 <= 0x3B) }) {
                i = end + 1
            } else {
                out.append(text[i])
                i += 1
            }
        }
        return out
    }

    private static func contains(_ text: Text, _ part: Text) -> Bool { firstRange(of: part, in: text, from: 0) != nil }

    static func firstRange(of part: Text, in text: Text, from start: Int) -> Int? {
        guard !part.isEmpty else { return start }
        var i = start
        while i + part.count <= text.count {
            if text[i] == part[0], text[i..<(i + part.count)].elementsEqual(part) { return i }
            i += 1
        }
        return nil
    }

    static func join(_ parts: [Text], _ separator: Text) -> Text { Text(parts.joined(separator: separator)) }

    static func indented(_ text: Text, by count: Int) -> Text {
        guard count > 0, text.contains(10) else { return text }
        return text.reduce(into: Text()) { out, byte in
            out.append(byte)
            if byte == 10 { out.append(contentsOf: repeatElement(32, count: count)) }
        }
    }

    /// The code points of WTF-8 text with their bytes. A lone surrogate is one code point.
    private static func forEachCodePoint(_ text: Text, _ body: (UInt32, Range<Int>) -> Void) {
        var i = 0
        while i < text.count {
            let b = UInt32(text[i])
            let size = b < 0x80 ? 1 : b < 0xE0 ? 2 : b < 0xF0 ? 3 : 4
            let end = min(i + size, text.count)
            var code = size == 1 ? b : b & (0xFF >> UInt32(size + 1))
            for j in (i + 1)..<max(end, i + 1) { code = code << 6 | UInt32(text[j] & 0x3F) }
            body(code, i..<end)
            i = end
        }
    }

    /// The number of columns in a terminal.
    static func width(_ text: Text) -> Int {
        let text = removeColors(text)
        if !text.contains(where: { $0 < 32 || $0 > 126 }) { return text.count }
        var width = 0
        forEachCodePoint(text) { code, _ in
            let isZero = code <= 0x1F || (0x7F...0x9F).contains(code) || (0x300...0x36F).contains(code) || (0x200B...0x200F).contains(code)
                || (0x20D0...0x20FF).contains(code) || (0xFE00...0xFE0F).contains(code) || (0xFE20...0xFE2F).contains(code) || (0xE0100...0xE01EF).contains(code)
            let isWide = code >= 0x1100 && (code <= 0x115F || code == 0x2329 || code == 0x232A || ((0x2E80...0x3247).contains(code) && code != 0x303F)
                || (0x3250...0x4DBF).contains(code) || (0x4E00...0xA4C6).contains(code) || (0xA960...0xA97C).contains(code) || (0xAC00...0xD7A3).contains(code)
                || (0xF900...0xFAFF).contains(code) || (0xFE10...0xFE19).contains(code) || (0xFE30...0xFE6B).contains(code) || (0xFF01...0xFF60).contains(code)
                || (0xFFE0...0xFFE6).contains(code) || (0x1B000...0x1B001).contains(code) || (0x1F200...0x1F251).contains(code)
                || (0x1F300...0x1F64F).contains(code) || (0x1F680...0x1F6FF).contains(code) || (0x1F900...0x1F9FF).contains(code) || (0x20000...0x3FFFD).contains(code))
            width += isZero ? 0 : isWide ? 2 : 1
        }
        return width
    }

    // MARK: Primitive values

    /// Replaces control characters, lone surrogates, backslashes, and the quote `quote`.
    static func escaped(_ text: Text, quote: UInt8?) -> Text {
        guard text.contains(where: { $0 < 0x20 || $0 == quote || $0 == 0x5C || $0 >= 0x7F }) else { return text }
        var out = Text()
        out.reserveCapacity(text.count + 8)
        func hex(_ value: UInt32, _ digits: Int) -> String {
            let text = String(value, radix: 16, uppercase: digits == 2)
            return String(repeating: "0", count: max(0, digits - text.count)) + text
        }
        forEachCodePoint(text) { code, range in
            switch code {
            case 8: out += Text("\\b".utf8)
            case 9: out += Text("\\t".utf8)
            case 10: out += Text("\\n".utf8)
            case 12: out += Text("\\f".utf8)
            case 13: out += Text("\\r".utf8)
            case 0x5C: out += Text("\\\\".utf8)
            case 0..<0x20, 0x7F..<0xA0: out += Text("\\x\(hex(code, 2))".utf8)
            case 0xD800...0xDFFF: out += Text("\\u\(hex(code, 4))".utf8)
            case let code where quote != nil && code == UInt32(quote!): out += [0x5C, quote!]
            default: out += text[range]
            }
        }
        return out
    }

    /// The text in the quotes that need the fewest escapes.
    static func quoted(_ text: Text) -> Text {
        var quote = UInt8(ascii: "'")
        if text.contains(quote) {
            if !text.contains(UInt8(ascii: "\"")) {
                quote = UInt8(ascii: "\"")
            } else if !text.contains(UInt8(ascii: "`")), !contains(text, Text("${".utf8)) {
                quote = UInt8(ascii: "`")
            }
        }
        return [quote] + escaped(text, quote: quote == UInt8(ascii: "'") ? quote : nil) + [quote]
    }

    static func numberText(_ number: Double, separator: Bool, on vm: JSVM) -> String {
        if number == 0, number.sign == .minus { return "-0" }
        let text = vm.toDisplayString(.number(number))
        guard separator, number.isFinite, !text.contains("e") else { return text }
        let parts = text.split(separator: ".", maxSplits: 1)
        let fraction = parts.count > 1 ? "." + grouped(Array(parts[1].utf8), fromEnd: false) : ""
        return grouped(Array(parts[0].utf8), fromEnd: true) + fraction
    }

    /// Digits with `_` between groups of three.
    private static func grouped(_ digits: Text, fromEnd: Bool) -> String {
        let sign = digits.first == UInt8(ascii: "-") ? 1 : 0
        let count = digits.count - sign
        // Node.js makes groups only for four digits and more.
        guard count > 3 else { return String(decoding: digits, as: UTF8.self) }
        var out = Text(digits[..<sign])
        for i in 0..<count {
            if i > 0, (fromEnd ? count - i : i) % 3 == 0 { out.append(UInt8(ascii: "_")) }
            out.append(digits[sign + i])
        }
        return String(decoding: out, as: UTF8.self)
    }

    static func bigIntText(_ value: JSValue, separator: Bool, on vm: JSVM) -> String {
        let text = vm.toDisplayString(value)
        return (separator ? grouped(Array(text.utf8), fromEnd: true) : text) + "n"
    }

    private func formatPrimitive(_ value: JSValue, colors: Bool = true) -> Text {
        func style(_ text: String, _ style: Style) -> Text { colors ? stylize(text, style) : Text(text.utf8) }
        if value.isNull { return style("null", .null) }
        if value.isUndefined || value.isEmpty { return style("undefined", .undefined) }
        if let number = value.asNumber { return style(Self.numberText(number, separator: options.numericSeparator, on: vm), .number) }
        if let bool = value.asBool { return style(bool ? "true" : "false", .boolean) }
        if vm.isSymbolValue(value) { return style("Symbol(\(vm.symbolDescription(value) ?? ""))", .symbol) }
        if vm.isBigIntValue(value) { return style(Self.bigIntText(value, separator: options.numericSeparator, on: vm), .bigint) }
        var text = vm.stringBytes(value), trailer = Text()
        let length = Self.length(text)
        if Double(length) > options.maxStringLength {
            let limit = Int(max(0, options.maxStringLength))
            text = Self.prefix(text, codeUnits: limit)
            trailer = Text("... \(length - limit) more character\(length - limit > 1 ? "s" : "")".utf8)
        }
        let shown = min(length, Int(max(0, min(options.maxStringLength, 1e15))))
        func quoted(_ text: Text) -> Text { colors ? stylize(Self.quoted(text), .string) : Self.quoted(text) }
        guard options.compact != .all, shown > 16, Double(shown) > options.breakLength - Double(indentation) - 4, text.contains(10) else {
            return quoted(text) + trailer
        }
        var lines: [Text] = [], line = Text()
        for byte in text {
            line.append(byte)
            if byte == 10 {
                lines.append(line)
                line = []
            }
        }
        if !line.isEmpty { lines.append(line) }
        return Self.join(lines.map(quoted), Text(" +\n".utf8) + Text(repeating: 32, count: indentation + 2)) + trailer
    }

    /// The first code units of a text. When a surrogate pair is at the end, only its first half stays.
    private static func prefix(_ text: Text, codeUnits limit: Int) -> Text {
        var units = 0, out = Text()
        forEachCodePoint(text) { code, range in
            guard units < limit else { return }
            if code > 0xFFFF, units + 1 == limit {
                let high = 0xD800 + ((code - 0x10000) >> 10)
                out += [0xED, UInt8(0x80 | ((high >> 6) & 0x3F)), UInt8(0x80 | (high & 0x3F))]
            } else {
                out += text[range]
            }
            units += code > 0xFFFF ? 2 : 1
        }
        return out
    }

    // MARK: Objects

    private func isPrimitive(_ value: JSValue) -> Bool { !value.isObject && !value.isClosure }

    private func format(_ value: JSValue, depth: Int, isInTypedArray: Bool = false) throws -> Text {
        isPrimitive(value) ? formatPrimitive(value) : try rooted(value) { try format($0, depth: depth, isInTypedArray: isInTypedArray) }
    }

    /// `depth` is the number of objects that the value is inside of.
    private func format(_ root: Int, depth: Int, isInTypedArray: Bool = false) throws -> Text {
        if isPrimitive(value(root)) { return formatPrimitive(value(root)) }
        let mark = vm.pushTempRoot(value(root))
        defer { vm.popTempRoots(to: mark) }
        var object = mark, proxies = 0
        func inProxies(_ text: Text) -> Text {
            (0..<proxies).reduce(text) { text, _ in special("Proxy(") + text + special(")") }
        }
        while let proxy = vm.inspectedProxy(value(object)) {
            if proxy.target.isNull { return inProxies(special("<Revoked Proxy>")) }
            if options.showProxy {
                let handler = vm.pushTempRoot(proxy.handler)
                return try formatProxy(target: vm.pushTempRoot(vm.inspectedProxy(value(object))!.target), handler: handler, depth: depth)
            }
            object = vm.pushTempRoot(proxy.target)
            proxies += 1
        }
        if options.customInspect {
            if let text = try formatWithCustomFunction(object, original: mark, depth: depth) { return text }
            if let text = try hostObjectText(object, depth: depth) { return text }
        }
        if seen.contains(where: { value($0) == value(object) }) {
            var index = circular.firstIndex { vm.getRoot($0) == value(object) }
            if index == nil {
                index = circular.count
                circular.append(vm.pinRoot(value(object)))
            }
            return special("[Circular *\(index! + 1)]")
        }
        return inProxies(try formatObject(object, depth: depth, isInTypedArray: isInTypedArray))
    }

    private func formatProxy(target: Int, handler: Int, depth: Int) throws -> Text {
        if Double(depth) > options.depth { return special("Proxy [Array]") }
        indentation += 2
        let parts = [try format(target, depth: depth + 1), try format(handler, depth: depth + 1)]
        indentation -= 2
        return try layOut(parts, base: [], braces: (Text("Proxy [".utf8), Text("]".utf8)), type: .arrayExtras, depth: depth + 1, array: nil)
    }

    /// The result of the method `[util.inspect.custom]`, or nil when the object has none.
    private func formatWithCustomFunction(_ object: Int, original: Int, depth: Int) throws -> Text? {
        guard let atom = vm.registeredSymbolAtom(Self.customSymbolName) else { return nil }
        let function = vm.pushTempRoot(try vm.getPropertyThrowing(value(object), atomId: atom))
        guard vm.isCallable(value(function)) else { return nil }
        let inspect = vm.pushTempRoot(try NodeUtil.inspectFunction(on: vm))
        guard value(function) != value(inspect) else { return nil }
        // Not for the prototype object that has the method.
        if case .data(let constructor, _)? = try vm.inspectedProperty(at: object, atom: vm.internAtom("constructor")), constructor.isObject || constructor.isClosure,
           try vm.getPropertyThrowing(constructor, atomId: vm.internAtom("prototype")) == value(object) {
            return nil
        }
        let left = options.depth - Double(depth)
        let argument = vm.pushTempRoot(try optionsObject())
        let result = try vm.call(value(function), thisVal: value(original), args: [options.isDepthNull ? .null : .number(left), value(argument), value(inspect)])
        if result == value(original) { return nil }
        guard result.isString, !vm.isSymbolValue(result) else { return try format(result, depth: depth) }
        return Self.indented(vm.stringBytes(result), by: indentation)
    }

    /// The options as an object for a custom function, which can give them to `util.inspect`.
    private func optionsObject() throws -> JSValue {
        let stylize = vm.pushTempRoot(try NodeUtil.stylizeFunction(colors: options.colors, on: vm))
        let object = vm.pushTempRoot(try Self.object(with: options, stylize: stylize, on: vm))
        if let user = options.userOptions {
            for key in try vm.inspectedKeys(at: user, showHidden: false) {
                let option = try vm.getPropertyThrowing(value(user), atomId: key.atom)
                try vm.setProperty(value(object), atomId: key.atom, value: option)
            }
        }
        return value(object)
    }

    static func object(with options: InspectOptions, stylize: Int? = nil, on vm: JSVM) throws -> JSValue {
        let object = vm.pushTempRoot(.object(try vm.allocObjectCell(inlineCap: 14)))
        defer { vm.popTempRoots(to: object) }
        func set(_ name: String, _ value: JSValue) throws { try vm.setProperty(vm.tempRoot(at: object), atomId: vm.internAtom(name), value: value) }
        if let stylize { try set("stylize", vm.tempRoot(at: stylize)) }
        try set("showHidden", .bool(options.showHidden))
        try set("depth", options.isDepthNull ? .null : .number(options.depth))
        try set("colors", .bool(options.colors))
        try set("customInspect", .bool(options.customInspect))
        try set("showProxy", .bool(options.showProxy))
        try set("maxArrayLength", .number(options.maxArrayLength))
        try set("maxStringLength", .number(options.maxStringLength))
        try set("breakLength", .number(options.breakLength))
        switch options.compact {
        case .all: try set("compact", .bool(true))
        case .levels(let count): try set("compact", count == 0 ? .bool(false) : .number(Double(count)))
        }
        try set("sorted", options.comparator.map { vm.tempRoot(at: $0) } ?? .bool(options.sorted))
        try set("getters", options.getters.map { $0 == "all" ? .bool(true) : try vm.allocString($0) } ?? .bool(false))
        try set("numericSeparator", .bool(options.numericSeparator))
        return vm.tempRoot(at: object)
    }

    // MARK: Constructor names

    /// The name of the constructor, or nil for an object without a prototype.
    func constructorName(_ object: Int, depth: Int, prototypeProperties: inout [Text]?) throws -> Text? {
        let mark = vm.pushTempRoot(value(object))
        defer { vm.popTempRoots(to: mark) }
        let constructorAtom = vm.internAtom("constructor")
        var current = mark, first: Int?
        for step in 0..<10_000 {
            guard !isPrimitive(value(current)) else { break }
            if step > 0, let name = vm.builtinPrototypeName(value(current)) {
                if prototypeProperties != nil, first != current { try addPrototypeProperties(object, from: first ?? object, depth: depth, to: &prototypeProperties) }
                return Text(name.utf8)
            }
            if case .data(let constructor, _)? = try vm.inspectedProperty(at: current, atom: constructorAtom), vm.isCallable(constructor) {
                let function = vm.pushTempRoot(constructor)
                let name = vm.pushTempRoot(try vm.getPropertyThrowing(value(function), atomId: vm.internAtom("name")))
                let isEmpty = value(name).isString && vm.stringBytes(value(name)).isEmpty
                if !isEmpty, vm.instanceOf(value(object), value(function)) {
                    let text = value(name).isString ? vm.stringBytes(value(name)) : Text(vm.toDisplayString(value(name)).utf8)
                    if prototypeProperties != nil, first != current || !Self.builtinNames.contains(String(decoding: text, as: UTF8.self)) {
                        try addPrototypeProperties(object, from: first ?? object, depth: depth, to: &prototypeProperties)
                    }
                    return text
                }
            }
            current = vm.pushTempRoot(try vm.getPrototypeOfThrowing(value(current)))
            if first == nil { first = current }
        }
        guard let first, !value(first).isNull else { return nil }
        let own = Text(kindName(at: object).utf8)
        if Double(depth) > options.depth { return own + Text(" <Complex prototype>".utf8) }
        if let name = try constructorName(first, depth: depth + 1, prototypeProperties: &prototypeProperties) {
            return own + Text(" <".utf8) + name + Text(">".utf8)
        }
        var inner = options
        inner.customInspect = false
        inner.depth = -1
        return own + Text(" <".utf8) + (try Self.text(at: first, on: vm, options: inner)) + Text(">".utf8)
    }

    /// With `showHidden`: the properties of the prototypes that script code made.
    private func addPrototypeProperties(_ main: Int, from start: Int, depth: Int, to output: inout [Text]?) throws {
        let mark = vm.pushTempRoot(value(start))
        defer { vm.popTempRoots(to: mark) }
        var object = mark
        var names: Set<UInt32> = []
        for level in 0..<3 {
            if level != 0 || value(main) == value(object) {
                object = vm.pushTempRoot(try vm.getPrototypeOfThrowing(value(object)))
                if value(object).isNull { return }
                if case .data(let constructor, _)? = try vm.inspectedProperty(at: object, atom: vm.internAtom("constructor")), vm.isCallable(constructor),
                   let name = vm.readString(try vm.getPropertyThrowing(constructor, atomId: vm.internAtom("name"))), Self.builtinNames.contains(name) {
                    return
                }
            }
            let keys = try vm.inspectedKeys(at: object, showHidden: true)
            seen.append(main)
            defer { seen.removeLast() }
            for key in keys where key.atom != vm.internAtom("constructor") && !names.contains(key.atom) {
                guard try vm.inspectedProperty(at: main, atom: key.atom) == nil, let property = try vm.inspectedProperty(at: object, atom: key.atom) else { continue }
                if case .data(let value, _) = property, vm.isCallable(value) { continue }
                let text = try formatProperty(object, key: key, property: property, depth: depth, type: .object, receiver: main)
                output?.append(options.colors ? Text("\u{1B}[2m".utf8) + text + Text("\u{1B}[22m".utf8) : text)
            }
            names.formUnion(keys.map(\.atom))
        }
    }

    /// The name that V8 has for an object without a constructor.
    private func kindName(at object: Int) -> String {
        let kind = vm.inspectedKind(of: value(object))
        guard kind == .plain, let tag = try? vm.inspectedDataProperty(at: object, atom: vm.toStringTagAtom), tag.isString, !vm.isSymbolValue(tag) else {
            return kindName(kind)
        }
        return String(decoding: vm.stringBytes(tag), as: UTF8.self)
    }

    private func kindName(_ kind: InspectedKind) -> String {
        switch kind {
        case .plain, .arguments, .proxy, .host: return "Object"
        case .function: return "Function"
        case .array: return "Array"
        case .regExp: return "RegExp"
        case .date: return "Date"
        case .error: return "Error"
        case .promise: return "Promise"
        case .moduleNamespace: return "Module"
        case .map: return "Map"
        case .set: return "Set"
        case .weakMap: return "WeakMap"
        case .weakSet: return "WeakSet"
        case .mapIterator: return "Map Iterator"
        case .setIterator: return "Set Iterator"
        case .typedArray(let name), .boxed(let name): return name
        case .arrayBuffer: return "ArrayBuffer"
        case .sharedArrayBuffer: return "SharedArrayBuffer"
        case .dataView: return "DataView"
        }
    }

    static let builtinNames: Set<String> = [
        "Object", "Function", "Array", "Number", "Boolean", "String", "Symbol", "Date", "Promise", "RegExp", "Error", "AggregateError", "EvalError", "RangeError",
        "ReferenceError", "SyntaxError", "TypeError", "URIError", "SuppressedError", "JSON", "Math", "Intl", "ArrayBuffer", "Atomics", "Uint8Array", "Int8Array",
        "Uint16Array", "Int16Array", "Uint32Array", "Int32Array", "Float16Array", "Float32Array", "Float64Array", "Uint8ClampedArray", "BigUint64Array",
        "BigInt64Array", "DataView", "Map", "BigInt", "Set", "Iterator", "WeakMap", "WeakSet", "WeakRef", "Proxy", "Reflect", "FinalizationRegistry",
        "WebAssembly", "DisposableStack", "AsyncDisposableStack",
    ]

    private func prefix(_ constructor: Text?, _ tag: Text, fallback: String, size: String = "") -> Text {
        guard let constructor else {
            return Text("[\(fallback)\(size): null prototype] ".utf8) + (tag.isEmpty || tag == Text(fallback.utf8) ? [] : [0x5B] + tag + Text("] ".utf8))
        }
        if tag.isEmpty { return constructor + Text("\(size) ".utf8) }
        let last = tag.lastIndex(of: UInt8(ascii: ".")).flatMap { $0 >= 1 ? Text(tag[($0 + 1)...]) : nil } ?? tag
        if constructor == last { return tag + Text("\(size) ".utf8) }
        return constructor + Text("\(size) [".utf8) + tag + Text("] ".utf8)
    }

    /// The text before the braces of an object without a special format.
    private func contextPrefix(_ object: Int, _ constructor: Text?, _ tag: Text) -> Text {
        var fallback = ""
        if constructor == nil {
            fallback = kindName(at: object)
            if Text(fallback.utf8) == tag { fallback = "Object" }
        }
        return prefix(constructor, tag, fallback: fallback)
    }

    // MARK: Contents of objects

    private func formatObject(_ object: Int, depth: Int, isInTypedArray: Bool) throws -> Text {
        let isTooDeep = Double(depth) > options.depth
        var prototypeProperties: [Text]? = options.showHidden && !isTooDeep ? [] : nil
        let constructor = try constructorName(object, depth: depth, prototypeProperties: &prototypeProperties)
        let extra = prototypeProperties ?? []
        let tagAtom = vm.toStringTagAtom
        var tag = Text()
        if let value = try? vm.getPropertyThrowing(value(object), atomId: tagAtom), value.isString, !vm.isSymbolValue(value) {
            tag = vm.stringBytes(value)
            // An own property is in the list of the properties.
            if !tag.isEmpty, let own = try vm.inspectedProperty(at: object, atom: tagAtom), options.showHidden || own.isEnumerable { tag = [] }
        }
        let kind = vm.inspectedKind(of: value(object))
        var keys = try vm.inspectedKeys(at: object, showHidden: options.showHidden)
        var base = Text(), braces = (Text("{".utf8), Text("}".utf8)), type = EntryType.object
        var extraKeys: [String] = [], isTypedArray = isInTypedArray
        var contents: () throws -> [Text] = { [] }
        var isBare: Bool { keys.isEmpty && extra.isEmpty }
        func opening(_ fallback: String, size: Int? = nil, brace: String = "{") -> Text {
            prefix(constructor, tag, fallback: fallback, size: size.map { "(\($0))" } ?? "") + Text(brace.utf8)
        }
        let isObject = constructor == Text("Object".utf8)

        switch kind {
        case .array:
            let length = vm.arrayLength(at: object)
            braces = (constructor != Text("Array".utf8) || !tag.isEmpty ? opening("Array", size: length, brace: "[") : Text("[".utf8), Text("]".utf8))
            if length == 0, isBare { return braces.0 + braces.1 }
            type = .arrayExtras
            contents = { try self.arrayEntries(object, length: length, depth: depth + 1) }
        case .typedArray(let name):
            let length = vm.typedArrayLength(value(object))
            braces = (opening(name, size: length, brace: "["), Text("]".utf8))
            if length == 0, keys.isEmpty, !options.showHidden { return braces.0 + braces.1 }
            type = .arrayExtras
            contents = { self.typedArrayEntries(object, length: length) }
            if options.showHidden {
                extraKeys = ["BYTES_PER_ELEMENT", "length", "byteLength", "byteOffset", "buffer"]
                isTypedArray = true
            }
        case .map, .set:
            let count = vm.pushInspectedEntries(at: object, limit: 0).count
            braces.0 = opening(kind == .map ? "Map" : "Set", size: count)
            if count == 0, isBare { return braces.0 + braces.1 }
            contents = { try self.collectionEntries(object, depth: depth + 1) }
        case .mapIterator, .setIterator:
            let name = kind == .mapIterator ? "Map Iterator" : "Set Iterator"
            var text = tag == Text(name.utf8) || tag.isEmpty ? name : String(decoding: tag, as: UTF8.self) + "] [" + name
            let mark = vm.pushTempRoot(.undefined)
            if vm.pushInspectedEntries(at: object, limit: 0).isKeyValue { text = String(text.dropLast("Iterator".count)) + "Entries" }
            vm.popTempRoots(to: mark)
            braces.0 = Text("[\(text)] {".utf8)
            contents = { try self.collectionEntries(object, depth: depth + 1) }
        case .function:
            base = try functionBase(object, constructor: constructor, tag: tag)
            if isBare { return stylize(base, .special) }
        case .arguments where isObject:
            braces.0 = Text("[Arguments] {".utf8)
            if isBare { return braces.0 + braces.1 }
        case _ where isObject:
            if !tag.isEmpty { braces.0 = opening("Object") }
            if isBare { return braces.0 + braces.1 }
        case .regExp:
            if constructor == nil {
                base = try vm.regExpText(at: object)
            } else {
                let source = try vm.getPropertyThrowing(value(object), atomId: vm.internAtom("source"))
                base = Text("/".utf8) + vm.stringBytes(source) + Text("/".utf8)
                base += vm.stringBytes(try vm.getPropertyThrowing(value(object), atomId: vm.internAtom("flags")))
            }
            let name = prefix(constructor, tag, fallback: "RegExp")
            if name != Text("RegExp ".utf8) { base = name + base }
            base = stylize(base, .regexp)
            if isBare || isTooDeep { return base }
        case .date:
            base = Text(Self.dateText(vm.inspectedPrimitive(value(object)).asNumber ?? .nan).utf8)
            let name = prefix(constructor, tag, fallback: "Date")
            if name != Text("Date ".utf8) { base = name + base }
            if isBare { return stylize(base, .date) }
        case .arrayBuffer, .sharedArrayBuffer:
            let name = kind == .arrayBuffer ? "ArrayBuffer" : "SharedArrayBuffer"
            if isInTypedArray, isBare {
                let length = vm.arrayBufferBytes(value(object), limit: 0)?.count ?? 0
                return prefix(constructor, tag, fallback: name) + Text("{ [byteLength]: ".utf8) + formatPrimitive(.number(Double(length))) + Text(" }".utf8)
            }
            if !isInTypedArray { contents = { self.bufferEntries(object) } }
            braces.0 = opening(name)
            extraKeys = ["byteLength"]
        case .dataView:
            braces.0 = opening("DataView")
            extraKeys = ["byteLength", "byteOffset", "buffer"]
        case .promise:
            braces.0 = opening("Promise")
            contents = { try self.promiseEntries(object, depth: depth + 1) }
        case .weakMap, .weakSet:
            braces.0 = opening(kind == .weakMap ? "WeakMap" : "WeakSet")
            contents = { self.options.showHidden ? try self.collectionEntries(object, depth: depth + 1) : [self.special("<items unknown>")] }
        case .moduleNamespace:
            braces.0 = opening("Module")
            let names = keys
            keys = []
            contents = { try names.map { try self.namespaceEntry(object, $0, depth: depth + 1) } }
        case .boxed(let name):
            let primitive = vm.inspectedPrimitive(value(object))
            if name == "String" {
                let length = Self.length(vm.stringBytes(primitive))
                keys.removeAll { key in Int(String(decoding: key.text, as: UTF8.self)).map { $0 >= 0 && $0 < length } ?? false }
            }
            base = Text("[\(name)".utf8)
            if constructor != Text(name.utf8) { base += Text(" (".utf8) + (constructor ?? Text("null prototype".utf8)) + Text(")".utf8) }
            base += Text(": ".utf8) + formatPrimitive(primitive, colors: false) + Text("]".utf8)
            if !tag.isEmpty, tag != constructor { base += Text(" [".utf8) + tag + Text("]".utf8) }
            if isBare { return stylize(base, Style(rawValue: name.lowercased()) ?? .special) }
        default:
            if kind == .error || vm.inheritsFromError(value(object)) {
                base = try errorBase(object, constructor: constructor, tag: tag, keys: &keys)
                if isBare { return base }
            } else if !isTooDeep, let href = try urlText(object, constructor: constructor) {
                base = href
                if isBare { return base }
            } else {
                braces.0 = contextPrefix(object, constructor, tag) + Text("{".utf8)
                if isBare { return braces.0 + braces.1 }
            }
        }

        if isTooDeep {
            let name = Text(contextPrefix(object, constructor, tag).dropLast())
            return stylize(constructor == nil ? name : [0x5B] + name + [0x5D], .special)
        }
        if vm.isNativeStackLow {
            let name = String(decoding: contextPrefix(object, constructor, tag).dropLast(), as: UTF8.self)
            return special("[\(name): Inspection interrupted prematurely. Maximum call stack size exceeded.]")
        }

        let depth = depth + 1
        seen.append(object)
        currentDepth = depth
        var output = try contents()
        for name in extraKeys {
            let value = try vm.getPropertyThrowing(value(object), atomId: vm.internAtom(name))
            indentation += 2
            let text = try format(value, depth: depth, isInTypedArray: isTypedArray)
            indentation -= 2
            output.append(stylize("[\(name)]", .string) + Text(": ".utf8) + text)
        }
        for key in keys {
            output.append(try formatProperty(object, key: key, property: nil, depth: depth, type: type, receiver: object))
        }
        output += extra
        if let index = circular.firstIndex(where: { vm.getRoot($0) == value(object) }) {
            let reference = special("<ref *\(index + 1)>")
            if options.compact == .all {
                braces.0 = reference + [32] + braces.0
            } else {
                base = base.isEmpty ? reference : reference + [32] + base
            }
        }
        seen.removeLast()
        if options.sorted { try sort(&output, from: type == .object ? 0 : output.count - keys.count) }
        let result = try layOut(output, base: base, braces: braces, type: type, depth: depth, array: type == .arrayExtras ? object : nil)
        let total = budget[indentation, default: 0] + Self.length(result)
        budget[indentation] = total
        if total > 1 << 27 { options.depth = -1 }
        return result
    }

    private func sort(_ output: inout [Text], from start: Int) throws {
        let entries = Array(output[start...])
        guard entries.count > 1 else { return }
        guard let comparator = options.comparator else {
            output.replaceSubrange(start..., with: entries.sorted { Self.isLess($0, $1) })
            return
        }
        // An insertion sort: the function of the script can be wrong in all ways.
        var sorted: [Text] = []
        for entry in entries {
            var position = sorted.count
            while position > 0 {
                let mark = vm.pushTempRoot(try vm.allocString(bytes: sorted[position - 1]))
                defer { vm.popTempRoots(to: mark) }
                let other = try vm.allocString(bytes: entry)
                guard let order = try vm.call(value(comparator), args: [value(mark), other]).asNumber, order > 0 else { break }
                position -= 1
            }
            sorted.insert(entry, at: position)
        }
        output.replaceSubrange(start..., with: sorted)
    }

    /// The order of strings in JavaScript: by UTF-16 code units.
    private static func isLess(_ a: Text, _ b: Text) -> Bool {
        String(decoding: a, as: UTF8.self).utf16.lexicographicallyPrecedes(String(decoding: b, as: UTF8.self).utf16)
    }

    private func functionBase(_ object: Int, constructor: Text?, tag: Text) throws -> Text {
        let kind = vm.inspectedFunctionKind(of: value(object))
        let nameAtom = vm.internAtom("name")
        if kind.isClass {
            let hasName = try vm.inspectedProperty(at: object, atom: nameAtom) != nil
            let name = hasName ? vm.pushTempRoot(try vm.getPropertyThrowing(value(object), atomId: nameAtom)) : nil
            let text = name.map { value($0).isString ? vm.stringBytes(value($0)) : Text(vm.toDisplayString(value($0)).utf8) } ?? []
            var base = Text("[class ".utf8) + (text.isEmpty ? Text("(anonymous)".utf8) : text)
            if let constructor, constructor != Text("Function".utf8) { base += Text(" [".utf8) + constructor + Text("]".utf8) }
            if !tag.isEmpty, constructor != tag { base += Text(" [".utf8) + tag + Text("]".utf8) }
            if constructor == nil {
                base += Text(" extends [null prototype]".utf8)
            } else {
                let parent = try vm.getPrototypeOfThrowing(value(object))
                let name = isPrimitive(parent) ? .undefined : try vm.getPropertyThrowing(parent, atomId: nameAtom)
                if name.isString, !vm.stringBytes(name).isEmpty { base += Text(" extends ".utf8) + vm.stringBytes(name) }
            }
            return base + Text("]".utf8)
        }
        let type = (kind.isAsync ? "Async" : "") + (kind.isGenerator ? "Generator" : "") + "Function"
        var base = Text("[\(type)".utf8)
        if constructor == nil { base += Text(" (null prototype)".utf8) }
        let name = vm.pushTempRoot(try vm.getPropertyThrowing(value(object), atomId: nameAtom))
        if value(name).isString, vm.stringBytes(value(name)).isEmpty {
            base += Text(" (anonymous)".utf8)
        } else {
            base += Text(": ".utf8) + (value(name).isString ? vm.stringBytes(value(name)) : try format(name, depth: 0))
        }
        base += Text("]".utf8)
        if let constructor, constructor != Text(type.utf8) { base += Text(" ".utf8) + constructor }
        if !tag.isEmpty, constructor != tag { base += Text(" [".utf8) + tag + Text("]".utf8) }
        return base
    }

    /// The `href` of a URL object. Its class is a class of script code or of the host, so the names of the class count.
    private func urlText(_ object: Int, constructor: Text?) throws -> Text? {
        guard constructor == Text("URL".utf8) else { return nil }
        let href = vm.pushTempRoot(try vm.getPropertyThrowing(value(object), atomId: vm.internAtom("href")))
        let hasProtocol = try vm.getPropertyThrowing(value(object), atomId: vm.internAtom("protocol")).isString
        return value(href).isString && hasProtocol ? vm.stringBytes(value(href)) : nil
    }

    private static func dateText(_ time: Double) -> String {
        guard time.isFinite else { return "Invalid Date" }
        let total = Int(time)
        let day = Int((Double(total) / 86_400_000).rounded(.down)), rest = total - day * 86_400_000
        // The civil date of a day number (Howard Hinnant's algorithm).
        let z = day + 719_468, era = (z >= 0 ? z : z - 146_096) / 146_097, doe = z - era * 146_097
        let yoe = (doe - doe / 1460 + doe / 36_524 - doe / 146_096) / 365, doy = doe - (365 * yoe + yoe / 4 - yoe / 100)
        let mp = (5 * doy + 2) / 153, month = mp < 10 ? mp + 3 : mp - 9, year = yoe + era * 400 + (month <= 2 ? 1 : 0)
        func pad(_ value: Int, _ width: Int) -> String {
            let text = String(value)
            return String(repeating: "0", count: max(0, width - text.count)) + text
        }
        let yearText = (0...9999).contains(year) ? pad(year, 4) : (year < 0 ? "-" : "+") + pad(abs(year), 6)
        return "\(yearText)-\(pad(month, 2))-\(pad(doy - (153 * mp + 2) / 5 + 1, 2))T"
            + "\(pad(rest / 3_600_000, 2)):\(pad(rest / 60_000 % 60, 2)):\(pad(rest / 1000 % 60, 2)).\(pad(rest % 1000, 3))Z"
    }

    // MARK: Entries

    private func remaining(_ count: Int) -> Text { Text("... \(count) more item\(count > 1 ? "s" : "")".utf8) }

    private func limit(_ count: Int) -> Int { Double(count) <= options.maxArrayLength ? count : Int(max(0, options.maxArrayLength)) }

    private func arrayEntries(_ object: Int, length: Int, depth: Int) throws -> [Text] {
        let maximum = limit(length)
        var output: [Text] = [], index = 0
        while index < length, output.count < maximum {
            let next = try vm.nextElementIndex(at: object, from: index)
            if next > index {
                output.append(stylize("<\(next - index) empty item\(next - index > 1 ? "s" : "")>", .undefined))
                index = next
                continue
            }
            guard let property = try vm.inspectedElement(at: object, index: index) else { break }
            output.append(try formatProperty(object, key: nil, property: property, depth: depth, type: .array, receiver: object))
            index += 1
        }
        if index < length { output.append(remaining(length - index)) }
        return output
    }

    private func typedArrayEntries(_ object: Int, length: Int) -> [Text] {
        let maximum = limit(length)
        var output = (0..<maximum).map { formatPrimitive(vm.typedArrayElement(at: object, index: $0)) }
        if maximum < length { output.append(remaining(length - maximum)) }
        return output
    }

    private func bufferEntries(_ object: Int) -> [Text] {
        guard let (bytes, count) = vm.arrayBufferBytes(value(object), limit: limit(Int.max)) else { return [special("(detached)")] }
        let digits = Text("0123456789abcdef".utf8)
        var text = Text()
        for (i, byte) in bytes.enumerated() {
            if i > 0 { text.append(32) }
            text += [digits[Int(byte >> 4)], digits[Int(byte & 15)]]
        }
        let rest = count - bytes.count
        if rest > 0 { text += Text(" ... \(rest) more byte\(rest > 1 ? "s" : "")".utf8) }
        return [special("[Uint8Contents]") + Text(": <".utf8) + text + Text(">".utf8)]
    }

    /// The entries of a Map, a Set, a weak collection, or an iterator.
    private func collectionEntries(_ object: Int, depth: Int) throws -> [Text] {
        let kind = vm.inspectedKind(of: value(object))
        let isIterator = kind == .mapIterator || kind == .setIterator
        let first = vm.pushTempRoot(.undefined) + 1
        defer { vm.popTempRoots(to: first - 1) }
        let (count, pushed, isKeyValue) = vm.pushInspectedEntries(at: object, limit: limit(Int.max))
        var output: [Text] = []
        indentation += 2
        for i in 0..<pushed {
            guard isKeyValue else {
                output.append(try format(first + i, depth: depth))
                continue
            }
            let key = try format(first + 2 * i, depth: depth), value = try format(first + 2 * i + 1, depth: depth)
            output.append(isIterator
                ? try layOut([key, value], base: [], braces: (Text("[".utf8), Text("]".utf8)), type: .arrayExtras, depth: depth, array: nil)
                : key + Text(" => ".utf8) + value)
        }
        indentation -= 2
        // The order of the entries of a weak collection has no meaning.
        if kind == .weakMap || kind == .weakSet, !options.sorted { output.sort { Self.isLess($0, $1) } }
        if pushed < count { output.append(remaining(count - pushed)) }
        return output
    }

    private func promiseEntries(_ object: Int, depth: Int) throws -> [Text] {
        guard let (state, result) = vm.inspectPromiseState(value(object)), state != 0 else { return [special("<pending>")] }
        indentation += 2
        let text = try format(result, depth: depth)
        indentation -= 2
        return [state == 2 ? special("<rejected>") + [32] + text : text]
    }

    private func namespaceEntry(_ object: Int, _ key: InspectedKey, depth: Int) throws -> Text {
        do {
            let value = try vm.getPropertyThrowing(value(object), atomId: key.atom)
            return try rooted(value) { root in
                try formatProperty(object, key: key, property: .data(self.value(root), isEnumerable: true), depth: depth, type: .object, receiver: object)
            }
        } catch VMError.jsException {
            _ = vm.takePendingExceptionValue()
            return keyText(key, isEnumerable: true) + Text(": ".utf8) + special("<uninitialized>")
        }
    }

    // MARK: Properties

    private func keyText(_ key: InspectedKey, isEnumerable: Bool) -> Text {
        var text: Text
        if key.isSymbol {
            text = stylize(Text("Symbol(".utf8) + Self.escaped(key.text, quote: UInt8(ascii: "'")) + Text(")".utf8), .symbol)
        } else if let first = key.text.first, !(0x30...0x39).contains(first),
                  key.text.allSatisfy({ (0x30...0x39).contains($0) || (0x41...0x5A).contains($0) || (0x61...0x7A).contains($0) || $0 == 0x5F }) {
            text = key.text == Text("__proto__".utf8) ? Text("['__proto__']".utf8) : stylize(key.text, .name)
        } else {
            text = stylize(Self.quoted(key.text), .string)
        }
        if !isEnumerable { text = [0x5B] + text + [0x5D] }
        return text
    }

    private func formatProperty(_ object: Int, key: InspectedKey?, property known: InspectedProperty?, depth: Int, type: EntryType, receiver: Int) throws -> Text {
        let mark = vm.pushTempRoot(.undefined)
        defer { vm.popTempRoots(to: mark) }
        guard let property = try known ?? key.flatMap({ try vm.inspectedProperty(at: object, atom: $0.atom) }) else {
            // A getter or a custom function deleted the property.
            return key.map { keyText($0, isEnumerable: true) + Text(": ".utf8) + stylize("undefined", .undefined) } ?? stylize("undefined", .undefined)
        }
        var text: Text, space: Text = [32]
        switch property {
        case .data(let value, _):
            let root = vm.pushTempRoot(value)
            let step = options.compact == .all && type == .object ? 3 : 2
            indentation += step
            text = try format(root, depth: depth)
            if step == 3, options.breakLength < Double(Self.width(text)) { space = [10] + Text(repeating: 32, count: indentation) }
            indentation -= step
        case .accessor(let get, let set, _):
            let hasSetter = !isPrimitive(set)
            if isPrimitive(get) {
                text = hasSetter ? special("[Setter]") : stylize("undefined", .undefined)
                break
            }
            let label = hasSetter ? "Getter/Setter" : "Getter"
            guard let mode = options.getters, mode == "all" || mode == (hasSetter ? "set" : "get") else {
                text = special("[\(label)]")
                break
            }
            let getter = vm.pushTempRoot(get), (outerObjects, outerIndentation) = (seen.count, indentation)
            indentation += 2
            defer { indentation = outerIndentation }
            do {
                let result = vm.pushTempRoot(try vm.call(value(getter), thisVal: value(receiver)))
                text = isPrimitive(value(result))
                    ? special("[\(label):") + [32] + formatPrimitive(value(result)) + special("]")
                    : special("[\(label)]") + [32] + (try format(result, depth: depth))
            } catch VMError.jsException(let message) {
                // The error can come from a function of an object inside of the value.
                seen.removeLast(seen.count - outerObjects)
                indentation = outerIndentation + 2
                let error = vm.pushTempRoot(try vm.takePendingExceptionValue() ?? vm.makeError(name: "Error", message: message))
                text = special("[\(label):") + Text(" <Inspection threw (".utf8) + (try format(error, depth: depth)) + Text(")>".utf8) + special("]")
            }
        }
        guard type != .array, let key else { return text }
        return keyText(key, isEnumerable: property.isEnumerable) + Text(":".utf8) + space + text
    }

    // MARK: Errors

    private func stackText(_ error: Int) throws -> Text {
        let stack = vm.pushTempRoot((try? vm.getPropertyThrowing(value(error), atomId: vm.internAtom("stack"))) ?? .undefined)
        if value(stack).isString, !vm.stringBytes(value(stack)).isEmpty { return vm.stringBytes(value(stack)) }
        // Error.prototype.toString
        func part(_ name: String, default text: String) throws -> Text {
            let part = vm.pushTempRoot(try vm.getPropertyThrowing(value(error), atomId: vm.internAtom(name)))
            return value(part).isUndefined ? Text(text.utf8) : try vm.stringText(at: part)
        }
        let name = try part("name", default: "Error"), message = try part("message", default: "")
        let header = name.isEmpty ? message : message.isEmpty ? name : name + Text(": ".utf8) + message
        guard vm.isTruthy(value(stack)) else { return header }
        seen.append(error)
        indentation += 4
        let text = try format(stack, depth: 0)
        indentation -= 4
        seen.removeLast()
        return header + Text("\n    ".utf8) + text
    }

    private func errorBase(_ error: Int, constructor: Text?, tag: Text, keys: inout [InspectedKey]) throws -> Text {
        var stack = try stackText(error)
        func own(_ name: String) throws -> Bool { try vm.inspectedProperty(at: error, atom: vm.internAtom(name)) != nil }
        func hide(_ name: String) { keys.removeAll { !$0.isSymbol && $0.text == Text(name.utf8) } }
        func read(_ name: String) -> Int? {
            do {
                return vm.pushTempRoot(try vm.getPropertyThrowing(value(error), atomId: vm.internAtom(name)))
            } catch {
                _ = vm.takePendingExceptionValue()
                return nil
            }
        }
        let message = read("message"), name = read("name")
        func text(_ root: Int?) -> Text? { root.flatMap { value($0).isString ? vm.stringBytes(value($0)) : nil } }
        if !options.showHidden, !keys.isEmpty {
            hide("stack")
            // These are already in the text of the stack.
            for (key, root) in [("message", message), ("name", name)] where root != nil {
                if text(root).map({ Self.contains(stack, $0) }) ?? true { hide(key) }
            }
        }
        func add(_ name: String) throws {
            if try own(name), !keys.contains(where: { !$0.isSymbol && $0.text == Text(name.utf8) }) {
                keys.append(InspectedKey(atom: vm.internAtom(name), text: Text(name.utf8), isSymbol: false))
            }
        }
        try add("cause")
        if let errors = read("errors"), vm.inspectedKind(of: value(errors)) == .array { try add("errors") }
        try add("error")
        try add("suppressed")

        stack = improved(stack, constructor: constructor, name: text(name) ?? Text("Error".utf8), tag: tag)
        // The message can contain the text of a stack.
        let frameStart = Text("\n    at".utf8)
        var position = 0
        if let message = text(message), !message.isEmpty, let start = Self.firstRange(of: message, in: stack, from: 0), start > 0 { position = start + message.count }
        guard let start = Self.firstRange(of: frameStart, in: stack, from: position) else {
            return Self.indented([0x5B] + stack + [0x5D], by: indentation)
        }
        let frames = try stackFrames(error, Text(stack[(start + 1)...]))
        return Self.indented(Text(stack[..<start]) + frames.reduce(into: Text()) { $0 += [10] + $1 }, by: indentation)
    }

    private static func lines(_ text: Text) -> [Text] { text.split(separator: 10, omittingEmptySubsequences: false).map(Text.init) }

    private func stackFrames(_ error: Int, _ stack: Text) throws -> [Text] {
        var frames = Self.lines(stack)
        let cause = vm.pushTempRoot((try? vm.getPropertyThrowing(value(error), atomId: vm.internAtom("cause"))) ?? .undefined)
        if !isPrimitive(value(cause)), vm.inspectedKind(of: value(cause)) == .error || vm.inheritsFromError(value(cause)) {
            let causeStack = try stackText(cause)
            if let start = Self.firstRange(of: Text("\n    at".utf8), in: causeStack, from: 0),
               let (offset, count) = Self.commonFrames(frames, Self.lines(Text(causeStack[(start + 1)...]))) {
                frames.replaceSubrange((offset + 1)..<(offset + count - 1), with: [stylize("    ... \(count - 2) lines matching cause stack trace ...", .undefined)])
            }
        }
        if frames.count > 10 {
            for (offset, length, times) in Self.repeatedFrames(frames).reversed() {
                let text = "    ... collapsed \(length * times) duplicate lines matching above " + (times > 1 ? "\(length) lines \(times) times..." : "lines ...")
                frames.replaceSubrange(offset..<(offset + length * times), with: [stylize(text, .undefined)])
            }
        }
        if options.colors {
            frames = frames.map { frame in Self.contains(frame, Text("node:".utf8)) ? stylize(frame, .undefined) : frame }
        }
        return frames
    }

    /// The first sequence of more than three frames of `a` that is also in `b`.
    private static func commonFrames(_ a: [Text], _ b: [Text]) -> (offset: Int, count: Int)? {
        for i in 0..<max(0, a.count - 3) {
            guard let start = b.firstIndex(of: a[i]), b.count - start > 3 else { continue }
            let limit = min(a.count - i, b.count - start)
            var count = 1
            while count < limit, a[i + count] == b[start + count] { count += 1 }
            if count > 3 { return (i, count) }
        }
        return nil
    }

    /// The ranges of frames that repeat the frames before them (recursion): the start, the length of one repeat, and the number
    /// of repeats.
    private static func repeatedFrames(_ frames: [Text]) -> [(offset: Int, length: Int, times: Int)] {
        var positions: [Text: [Int]] = [:]
        for (i, frame) in frames.enumerated() { positions[frame, default: []].append(i) }
        guard frames.count - positions.count > 3 else { return [] }
        var result: [(Int, Int, Int)] = [], i = 0
        while i < frames.count - 3 {
            defer { i += 1 }
            let later = positions[frames[i]]!.filter { $0 > i }
            guard let last = later.last, last - i >= 3 else { continue }
            // The distances of equal frames: first their greatest common divisor, then the other steps of its computation.
            var length = last - i, others: [Int] = []
            if later.count > 1 {
                var divisor = 0
                for position in later {
                    var distance = position - i
                    while distance != 0 {
                        let remainder = divisor % distance
                        if divisor != 0, !others.contains(divisor) { others.append(divisor) }
                        divisor = distance
                        distance = remainder
                    }
                    if divisor == 1 { break }
                }
                length = divisor
                others.removeAll { $0 == length }
            }
            var best = (length: length, times: 0), times = 0, next = i + length
            while true {
                if next + length <= frames.count, (0..<length).allSatisfy({ frames[i + $0] == frames[next + $0] }) {
                    times += 1
                    next += length
                    continue
                }
                guard let other = others.popLast() else { break }
                if times != 0, best.length * best.times < length * times { best = (length, times) }
                (length, times, next) = (other, 0, i + other)
            }
            if best.times != 0, best.length * best.times >= length * times { (length, times) = best }
            if times * length >= 3 {
                result.append((i + length, length, times))
                i += length * (times + 1) - 1
            }
        }
        return result
    }

    /// Adds the name of the class to the first line, when the property `name` does not have it.
    private func improved(_ stack: Text, constructor: Text?, name: Text, tag: Text) -> Text {
        let error = Text("Error".utf8)
        func isEnd(_ position: Int) -> Bool { stack.count == position || stack[position] == UInt8(ascii: ":") || stack[position] == 10 }
        guard constructor == nil || (name.reversed().starts(with: error.reversed()) && stack.starts(with: name) && isEnd(name.count)) else { return stack }
        var fallback = "Error", length = name.count
        if constructor == nil {
            // The name at the start of the stack.
            let start = stack.prefix { ($0 | 0x20) >= 0x61 && ($0 | 0x20) <= 0x7A || (0x30...0x39).contains($0) || Text(" _[]()-".utf8).contains($0) }
            let isName = start.count < stack.count
                ? start.count > 1 && (0x41...0x5A).contains(start[0]) && (stack[start.count] == UInt8(ascii: ":") || stack[start.count...].starts(with: Text("\n    at".utf8)))
                : start.reversed().starts(with: error.reversed())
            length = isName ? start.count : 0
            if isName { fallback = String(decoding: start, as: UTF8.self) }
        }
        let prefix = Text(prefix(constructor, tag, fallback: fallback).dropLast())
        guard name != prefix else { return stack }
        if Self.contains(prefix, name) { return length == 0 ? prefix + Text(": ".utf8) + stack : prefix + stack[length...] }
        return prefix + Text(" [".utf8) + name + Text("]".utf8) + stack[length...]
    }

    // MARK: Lines

    /// Puts the entries on one line, in columns, or on a line for each.
    private func layOut(_ entries: [Text], base: Text, braces: (Text, Text), type: EntryType, depth: Int, array: Int?) throws -> Text {
        var output = entries
        let start = base.isEmpty ? braces.0 : base + [32] + braces.0
        let separator = Text(",\n".utf8) + Text(repeating: 32, count: indentation + 2)
        guard case .levels(let levels) = options.compact else {
            if fits(output, start: 0, base: base) {
                return braces.0 + (base.isEmpty ? [] : [32] + base) + [32] + Self.join(output, Text(", ".utf8)) + [32] + braces.1
            }
            let line = base.isEmpty && braces.0.count == 1 ? [32] : (base.isEmpty ? [] : [32] + base) + [10] + Text(repeating: 32, count: indentation + 2)
            return braces.0 + line + Self.join(output, separator) + [32] + braces.1
        }
        if levels >= 1 {
            if type == .arrayExtras, entries.count > 6 { output = try inColumns(output, levels: levels, array: array) }
            if currentDepth - depth < levels, entries.count == output.count {
                let used = output.count + indentation + Self.length(braces.0) + Self.length(base) + 10
                if fits(output, start: used, base: base), !output.contains(where: { $0.contains(10) }) {
                    return start + [32] + Self.join(output, Text(", ".utf8)) + [32] + braces.1
                }
            }
        }
        let line = [10] + Text(repeating: 32, count: indentation)
        return start + line + [32, 32] + Self.join(output, separator) + line + braces.1
    }

    private func fits(_ output: [Text], start: Int, base: Text) -> Bool {
        if options.breakLength.isInfinite { return !base.contains(10) && !output.contains { $0.contains(10) } }
        var total = output.count + start
        guard Double(total + output.count) <= options.breakLength else { return false }
        for entry in output {
            total += plainLength(entry)
            if Double(total) > options.breakLength { return false }
        }
        return !base.contains(10)
    }

    /// Entries of an array with more than six entries: several on each line, below each other.
    private func inColumns(_ output: [Text], levels: Int, array: Int?) throws -> [Text] {
        // Without the text for the entries that are not in the list.
        let count = Double(output.count) > options.maxArrayLength ? output.count - 1 : output.count
        let widths = output.prefix(count).map { Self.width($0) }
        let longest = widths.max() ?? 0, total = widths.reduce(0) { $0 + $1 + 2 }
        let cell = longest + 2
        guard Double(cell * 3 + indentation) < options.breakLength, Double(total) / Double(cell) > 5 || longest <= 6 else { return output }
        let bias = (Double(cell) - Double(total) / Double(output.count)).squareRoot()
        let biased = max(Double(cell) - 3 - bias, 1)
        let columns = Int(min(
            ((2.5 * biased * Double(count)).squareRoot() / biased + 0.5).rounded(.down),
            ((options.breakLength - Double(indentation)) / Double(cell)).rounded(.down), Double(levels) * 4, 15))
        guard columns > 1 else { return output }
        let columnWidths = (0..<columns).map { column in
            stride(from: column, to: count, by: columns).reduce(0) { max($0, widths[$1]) } + 2
        }
        var alignsRight = false
        if let array {
            alignsRight = true
            for i in 0..<output.count {
                let element = vm.inspectedKind(of: value(array)) == .array ? elementValue(array, i) : vm.typedArrayElement(at: array, index: i)
                if !element.isNumber, !vm.isBigIntValue(element) {
                    alignsRight = false
                    break
                }
            }
        }
        var lines: [Text] = []
        for start in stride(from: 0, to: count, by: columns) {
            let end = min(start + columns, count)
            var line = Text()
            for i in start..<end {
                let isLast = i == end - 1
                let cell = isLast ? output[i] : output[i] + Text(", ".utf8)
                let space = Text(repeating: 32, count: max(0, columnWidths[i - start] - widths[i] - 2))
                line += alignsRight ? space + cell : isLast ? cell : cell + space
            }
            lines.append(line)
        }
        if count < output.count { lines.append(output[count]) }
        return lines
    }

    private func elementValue(_ array: Int, _ index: Int) -> JSValue {
        if case .data(let value, _)? = try? vm.inspectedElement(at: array, index: index) { return value }
        return .undefined
    }
}
