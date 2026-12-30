import ChamoisCore
@_spi(ChamoisInternal) import ChamoisVM

/// The text of `Buffer` and of the objects of the Web globals. Node.js has `[util.inspect.custom]` methods for them.
extension NodeInspector {
    /// Nil for all other objects. `depth` is the number of objects that the value is inside of.
    func hostObjectText(_ object: Int, depth: Int) throws -> Text? {
        let kind = vm.inspectedKind(of: value(object))
        if kind == .typedArray(name: "Uint8Array"), try NodeBuffer.isBufferValue(value(object), vm: vm) { return try bufferText(object) }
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

    /// The text of the plain object at the temp root `root` as a text of its own, with the name of a class before it.
    private func objectText(_ root: Int, name: Text) throws -> Text {
        Self.indented(name + [32] + (try Self.text(at: root, on: vm, options: options)), by: indentation)
    }

    /// The object with the values of these getters. A property that Chamois does not have is not in the text.
    private func propertiesText(_ object: Int, name: Text, _ names: [String]) throws -> Text {
        let copy = vm.pushTempRoot(.object(try vm.allocObjectCell(inlineCap: UInt16(names.count))))
        for name in names where vm.hasPropertyIn(value(object), key: name) {
            let property = try vm.getPropertyThrowing(value(object), atomId: vm.internAtom(name))
            try vm.setProperty(value(copy), atomId: vm.internAtom(name), value: property)
        }
        return try objectText(copy, name: name)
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
