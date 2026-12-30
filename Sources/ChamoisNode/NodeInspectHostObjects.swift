import ChamoisCore
@_spi(ChamoisInternal) import ChamoisVM
@_spi(ChamoisInternal) import ChamoisWeb

/// The text of `Buffer` and of the objects of the Web globals. Node.js has `[util.inspect.custom]` methods for them.
extension NodeInspector {
    /// Nil for all other objects. `depth` is the number of objects that the value is inside of.
    func hostObjectText(_ object: Int, depth: Int) throws -> Text? {
        let kind = vm.inspectedKind(of: value(object))
        if kind == .typedArray(name: "Uint8Array"), try NodeBuffer.isBufferValue(value(object), vm: vm) { return try bufferText(object) }
        if kind == .plain { return try webObjectText(object, depth: depth) }
        guard kind == .host, let host = vm.inspectedHostObject(value(object)) else { return nil }
        if Double(depth) > options.depth {
            switch host {
            case .url, .textDecoder, .textEncoder: return nil
            case .searchParams: return stylize("[Object]", .special)
            case .response, .request, .headers: break // Node.js has no check for these.
            }
        }
        var unused: [Text]?
        let name = try constructorName(object, depth: depth, prototypeProperties: &unused) ?? Text("Object".utf8)
        switch host {
        case .url:
            return try propertiesText(object, name: name, [
                "href", "origin", "protocol", "username", "password", "host", "hostname", "port", "pathname", "search", "searchParams", "hash",
            ])
        case .response:
            return try propertiesText(object, name: Text("Response".utf8), ["status", "statusText", "headers", "body", "bodyUsed", "ok", "redirected", "type", "url"])
        case .request:
            return try propertiesText(object, name: Text("Request".utf8), [
                "method", "url", "headers", "destination", "referrer", "referrerPolicy", "mode", "credentials", "cache", "redirect", "integrity", "keepalive", "signal",
            ])
        case .textDecoder:
            return try propertiesText(object, name: name, ["encoding", "fatal", "ignoreBOM"])
        case .textEncoder:
            return try propertiesText(object, name: name, ["encoding"])
        case .searchParams(let pairs):
            return Self.indented(searchParamsText(pairs, name: name), by: indentation)
        case .headers(let entries):
            let headers = vm.pushTempRoot(.object(try vm.allocObjectCell()))
            for (name, value) in entries {
                let text = try vm.allocString(value)
                try vm.setProperty(self.value(headers), atomId: vm.internAtom(name), value: text)
            }
            return try objectText(headers, name: Text("Headers".utf8))
        }
    }

    /// The text of an object of a Web class. For an object that is too deep, Node.js gives the name or the text of a plain object.
    private func webObjectText(_ object: Int, depth: Int) throws -> Text? {
        guard let kind = vm.inspectedWebObject(value(object)) else { return nil }
        let isTooDeep = Double(depth) > options.depth
        var unused: [Text]?
        let name = try constructorName(object, depth: depth, prototypeProperties: &unused) ?? Text("Object".utf8)
        switch kind {
        case .event:
            return isTooDeep ? name : try propertiesText(object, name: name, ["type", "defaultPrevented", "cancelable", "timeStamp"], isNested: true)
        case .eventTarget:
            return isTooDeep ? name : name + Text(" {}".utf8)
        case .abortController:
            return isTooDeep ? name + Text(" {}".utf8) : try propertiesText(object, name: name, ["signal"], isNested: true)
        case .abortSignal:
            return isTooDeep ? special("[AbortSignal]") : try propertiesText(object, name: name, ["aborted"], isNested: true)
        case .blob:
            return isTooDeep ? special("[Blob]") : try propertiesText(object, name: Text("Blob".utf8), ["size", "type"], isNested: true)
        case .file:
            return isTooDeep ? special("[File]") : try propertiesText(object, name: Text("File".utf8), ["size", "type", "name", "lastModified"], isNested: true)
        case .compressionStream:
            return isTooDeep ? special("[\(String(decoding: name, as: UTF8.self))]") : try propertiesText(object, name: name, ["readable", "writable"], isNested: true)
        case .readableStream(let isLocked, let state):
            return isTooDeep ? special("[ReadableStream]") : try streamText(name, [("locked", .bool(isLocked)), ("state", try vm.allocString(state)), ("supportsBYOB", .bool(false))])
        case .writableStream(let isLocked, let state):
            return isTooDeep ? special("[WritableStream]") : try streamText(name, [("locked", .bool(isLocked)), ("state", try vm.allocString(state))])
        case .formData:
            let entries = vm.pushTempRoot(vm.formEntries(at: object)), copy = vm.pushTempRoot(.object(try vm.allocObjectCell()))
            for i in stride(from: 0, to: vm.arrayLength(at: entries), by: 2) {
                guard let name = vm.readString(vm.getIndexedElement(value(entries), index: i)) else { continue }
                let atom = vm.internAtom(name), item = vm.pushTempRoot(vm.getIndexedElement(value(entries), index: i + 1))
                defer { vm.popTempRoots(to: item) }
                if case .data(let old, _)? = try vm.inspectedProperty(at: copy, atom: atom) {
                    let values = vm.pushTempRoot(old)
                    if vm.inspectedKind(of: old) != .array {
                        let list = vm.pushTempRoot(try vm.allocSVArray(capacity: 2))
                        try vm.arrayPush(arrayVal: value(list), element: value(values))
                        try vm.arrayPush(arrayVal: value(list), element: value(item))
                        try vm.defineOwnProperty(value(copy), atomId: atom, value: value(list), attrs: .defaultData)
                    } else {
                        try vm.arrayPush(arrayVal: value(values), element: value(item))
                    }
                } else {
                    try vm.defineOwnProperty(value(copy), atomId: atom, value: value(item), attrs: .defaultData)
                }
            }
            return try objectText(copy, name: Text("FormData".utf8))
        case .searchParamsIterator:
            if isTooDeep { return special("[Object]") }
            var inner = options
            inner.depth -= Double(depth) + 1
            let rest = vm.pushTempRoot(try vm.remainingSearchParams(ofIteratorAt: object))
            let texts = try (0..<vm.arrayLength(at: rest)).map { i in
                let item = vm.pushTempRoot(vm.getIndexedElement(value(rest), index: i))
                defer { vm.popTempRoots(to: item) }
                return try Self.text(at: item, on: vm, options: inner)
            }
            let hasLines = try Self.text(at: rest, on: vm, options: inner).contains(10)
            let text = Text(hasLines ? "\n  ".utf8 : " ".utf8) + Self.join(texts, Text(hasLines ? ",\n  ".utf8 : ", ".utf8))
            return Self.indented(Text("URLSearchParams Iterator {".utf8) + text + Text(" }".utf8), by: indentation)
        }
    }

    private func streamText(_ name: Text, _ properties: [(String, JSValue)]) throws -> Text {
        let roots = properties.map { vm.pushTempRoot($0.1) }
        let copy = vm.pushTempRoot(.object(try vm.allocObjectCell(inlineCap: 3)))
        for ((property, _), root) in zip(properties, roots) { try vm.setProperty(value(copy), atomId: vm.internAtom(property), value: value(root)) }
        return try objectText(copy, name: name)
    }

    /// The text of the plain object at the temp root `root` as a text of its own, with the name of a class before it.
    private func objectText(_ root: Int, name: Text, isNested: Bool = false) throws -> Text {
        var options = options
        if isNested { options.depth -= 1 }
        return Self.indented(name + [32] + (try Self.text(at: root, on: vm, options: options)), by: indentation)
    }

    /// The object with the values of these getters. A property that Chamois does not have is not in the text. `isNested` counts
    /// the object as a level of `depth`.
    private func propertiesText(_ object: Int, name: Text, _ names: [String], isNested: Bool = false) throws -> Text {
        let copy = vm.pushTempRoot(.object(try vm.allocObjectCell(inlineCap: UInt16(names.count))))
        for name in names where vm.hasPropertyIn(value(object), key: name) {
            let property = try vm.getPropertyThrowing(value(object), atomId: vm.internAtom(name))
            try vm.setProperty(value(copy), atomId: vm.internAtom(name), value: property)
        }
        return try objectText(copy, name: name, isNested: isNested)
    }

    private func searchParamsText(_ pairs: [(name: String, value: String)], name: Text) -> Text {
        let entries = pairs.map { pair in
            stylize(Self.quoted(Text(pair.name.utf8)), .string) + Text(" => ".utf8) + stylize(Self.quoted(Text(pair.value.utf8)), .string)
        }
        if entries.isEmpty { return name + Text(" {}".utf8) }
        let length = entries.reduce(-2) { $0 + plainLength($1) + 2 }
        if Double(length) > options.breakLength { return name + Text(" {\n  ".utf8) + Self.join(entries, Text(",\n  ".utf8)) + Text(" }".utf8) }
        return name + Text(" { ".utf8) + Self.join(entries, Text(", ".utf8)) + Text(" }".utf8)
    }

    /// `<Buffer 61 62>` with at most 50 bytes, and the properties that script code added.
    private func bufferText(_ object: Int) throws -> Text {
        let digits = Text("0123456789abcdef".utf8), length = vm.typedArrayLength(value(object))
        let bytes = (0..<min(length, 50)).map { UInt8(vm.typedArrayElement(at: object, index: $0).asNumber ?? 0) }
        var text = Self.join(bytes.map { [digits[Int($0 >> 4)], digits[Int($0 & 15)]] }, [32])
        if length > 50 { text += Text(" ... \(length - 50) more byte\(length > 51 ? "s" : "")".utf8) }
        let keys = try vm.inspectedKeys(at: object, showHidden: options.showHidden)
        if !keys.isEmpty {
            let properties = vm.pushTempRoot(.object(try vm.allocObjectCell(proto: .null)))
            for key in keys {
                let property = try vm.getPropertyThrowing(value(object), atomId: key.atom)
                try vm.setProperty(value(properties), atomId: key.atom, value: property)
            }
            var options = options
            (options.breakLength, options.compact) = (.infinity, .all)
            // Without "[Object: null prototype] { " and " }".
            text += (bytes.isEmpty ? [] : Text(", ".utf8)) + (try Self.text(at: properties, on: vm, options: options)).dropFirst(27).dropLast(2)
        }
        let constructor = vm.pushTempRoot(try vm.getPropertyThrowing(value(object), atomId: vm.internAtom("constructor")))
        let name = vm.isCallable(value(constructor)) ? vm.readString(try vm.getPropertyThrowing(value(constructor), atomId: vm.internAtom("name"))) : nil
        return Self.indented(Text("<\(name ?? "Buffer") ".utf8) + text + Text(">".utf8), by: indentation)
    }
}
