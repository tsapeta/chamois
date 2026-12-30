import CChamoisABI
import ChamoisCore
import Foundation
@_spi(ChamoisInternal) import ChamoisVM

// `Blob`, `File`, `FormData`, and the format `multipart/form-data`.

/// The names of the fields of blobs, files, and forms.
private struct BlobAtoms {
    /// The bytes of a blob are `size` bytes of the ArrayBuffer `buffer` from `offset`. A slice has the same buffer.
    let buffer, offset, size, type, name, lastModified: UInt32
    /// The entries of a form: a flat array with a name and a value for each entry
    let entries: UInt32

    init(_ vm: JSVM) {
        buffer = vm.internAtom("buffer")
        offset = vm.internAtom("offset")
        size = vm.internAtom("size")
        type = vm.internAtom("type")
        name = vm.internAtom("name")
        lastModified = vm.internAtom("lastModified")
        entries = vm.internAtom("entries")
    }
}

extension JSVM {
    static let webBlobGroupKey = "chamois.lazy.web.blob"
    /// The global with the classes of this file for Swift code. Script code cannot see it.
    private static let webBlobClassesGlobalName = "\(internalPrefix)web_blob"

    /// Makes `Blob`, `File`, and `FormData` lazy globals. The first use of one of them defines all of them.
    func installWebBlobGlobals() throws {
        let hidden = [JSVM.webBlobClassesGlobalName, JSVM.webCloneGlobalName("Blob"), JSVM.webCloneGlobalName("File")]
        try defineLazyGlobals(["Blob", "File", "FormData"] + hidden, key: JSVM.webBlobGroupKey) { try $0.defineWebBlobClasses() }
    }

    private func defineWebBlobClasses() throws {
        let atoms = BlobAtoms(self)
        let blob = try defineBlobClass(atoms)
        let file = try defineFileClass(atoms, blob)
        let form = try defineFormDataClass(atoms, file)
        for webClass in [blob, file, form] { try defineWebGlobal(webClass) }
        try defineWebClone(blob, "buffer", "offset", "size", "type")
        try defineWebClone(file, "buffer", "offset", "size", "type", "name", "lastModified")

        // Functions for Swift code: a blob of an ArrayBuffer, a form of an array with entries, and a file of a blob.
        let functions = pushTempRoot(.object(try allocObjectCell(inlineCap: 3, proto: .null, oldGen: true)))
        defer { popTempRoots(to: functions) }
        func define(_ name: String, _ body: @escaping (JSVM, Int) throws -> JSValue) throws {
            let function = try registerNativeFunction({ vm, _, arguments in
                let mark = vm.pushTempRoot(arguments[0])
                defer { vm.popTempRoots(to: mark) }
                for argument in arguments.dropFirst() { _ = vm.pushTempRoot(argument) }
                return try body(vm, mark)
            }, name: "", length: 0)
            try setProperty(tempRoot(at: functions), atomId: internAtom(name), value: function)
        }
        try define("blob") { vm, arguments in
            try vm.makeWebObject(blob, fields: 4) { _, state in
                let size = vm.arrayBufferBytes(vm.tempRoot(at: arguments)).count
                try vm.setBlobFields(state, atoms, buffer: arguments, offset: 0, size: size, type: arguments + 1)
            }
        }
        try define("form") { vm, arguments in
            try vm.makeWebObject(form, fields: 1) { _, state in try vm.setWebField(state, atoms.entries, vm.tempRoot(at: arguments)) }
        }
        try define("file") { vm, arguments in
            try vm.makeFile(file, atoms, from: arguments, name: arguments + 1, lastModified: vm.tempRoot(at: arguments + 2))
        }
        try defineBuiltin(.object(globalObject), name: JSVM.webBlobClassesGlobalName, value: tempRoot(at: functions), attrs: .builtinMeta)
    }

    private func callBlobFunction(_ name: String, _ arguments: [JSValue]) throws -> JSValue {
        let roots = arguments.map { pushTempRoot($0) }
        defer { if let first = roots.first { popTempRoots(to: first) } }
        let function = getProperty(getGlobal(JSVM.webBlobClassesGlobalName), atomId: internAtom(name))
        return try call(function, args: roots.map { tempRoot(at: $0) })
    }

    /// A new `Blob` with a copy of the bytes.
    func makeBlob(_ bytes: UnsafeBufferPointer<UInt8>, type: String) throws -> JSValue {
        let buffer = pushTempRoot(try allocArrayBuffer(copying: bytes))
        defer { popTempRoots(to: buffer) }
        let typeText = try allocString(type.lowercased())
        return try callBlobFunction("blob", [tempRoot(at: buffer), typeText])
    }

    // MARK: - Blob

    private func setBlobFields(_ state: Int, _ atoms: BlobAtoms, buffer: Int, offset: Int, size: Int, type: Int) throws {
        try setWebField(state, atoms.buffer, tempRoot(at: buffer))
        try setWebField(state, atoms.offset, .number(Double(offset)))
        try setWebField(state, atoms.size, .number(Double(size)))
        try setWebField(state, atoms.type, tempRoot(at: type))
    }

    /// The bytes of the blob with the state at the temp root. The pointer is valid only until the next allocation.
    private func blobBytes(_ state: Int, _ atoms: BlobAtoms) -> UnsafeBufferPointer<UInt8> {
        let bytes = arrayBufferBytes(webField(state, atoms.buffer))
        let offset = Int(webField(state, atoms.offset).asNumber ?? 0), size = Int(webField(state, atoms.size).asNumber ?? 0)
        guard size > 0, offset + size <= bytes.count else { return UnsafeBufferPointer(start: nil, count: 0) }
        return UnsafeBufferPointer(rebasing: bytes[offset..<(offset + size)])
    }

    /// The bytes and the type of a `Blob`, or nil for other values.
    func blobContents(_ value: JSValue) -> (bytes: Data, type: String)? {
        guard let value = webState(value, .blob) else { return nil }
        let atoms = BlobAtoms(self), state = pushTempRoot(value)
        defer { popTempRoots(to: state) }
        return (Data(blobBytes(state, atoms)), readString(webField(state, atoms.type)) ?? "")
    }

    /// The type of a blob: ASCII letters in lower case, or an empty string when it has other characters than U+0020 to U+007E.
    private func normalizedBlobType(_ value: JSValue) throws -> JSValue {
        let string = try toStringValue(value)
        guard let bytes = readStringBytes(string) else { return string }
        if bytes.contains(where: { $0 < 0x20 || $0 > 0x7E }) { return try allocString("") }
        guard bytes.contains(where: { $0 >= 0x41 && $0 <= 0x5A }) else { return string }
        return try allocString(bytes: bytes.map { $0 >= 0x41 && $0 <= 0x5A ? $0 + 0x20 : $0 })
    }

    /// The constructor steps `(parts, options)` of blobs and files.
    private func initializeBlob(_ call: WebCall, _ atoms: BlobAtoms, options: Int) throws {
        let parts = pushTempRoot(.undefined)
        defer { popTempRoots(to: parts) }
        if call.argument(0).isUndefined {
            setTempRoot(at: parts, to: try allocSVArray(capacity: 0))
        } else if let list = try listFromIterable(at: call.root(0)) {
            setTempRoot(at: parts, to: list)
        } else {
            throw try webError("TypeError", code: "ERR_INVALID_ARG_TYPE", "The \"sources\" argument must be a sequence.")
        }
        let count = getArrayLikeLength(tempRoot(at: parts))
        for i in 0..<count {
            let part = getIndexedElement(tempRoot(at: parts), index: i)
            if isBufferSource(part) || isWebObject(part, .blob) { continue }
            let text = try toWellFormedStringValue(part)
            try setProperty(tempRoot(at: parts), atomId: internAtom(String(i)), value: text)
        }

        try requireDictionary(call.argument(options), "options")
        var hasNativeEndings = false
        let type = pushTempRoot(try allocString(""))
        if call.count > options {
            let endings = try dictionaryMember(call.root(options), "endings")
            if !endings.isUndefined {
                let text = try toJSString(endings)
                guard text == "native" || text == "transparent" else {
                    throw try webError("TypeError", code: "ERR_INVALID_ARG_VALUE", "The property 'options.endings' is invalid. Received '\(text)'")
                }
                hasNativeEndings = text == "native"
            }
            let value = try dictionaryMember(call.root(options), "type")
            if !value.isUndefined { setTempRoot(at: type, to: try normalizedBlobType(value)) }
        }

        // No script code runs from here on, so the sizes of the parts do not change.
        if hasNativeEndings {
            for i in 0..<count {
                let part = getIndexedElement(tempRoot(at: parts), index: i)
                guard part.isString, let bytes = readStringBytes(part), bytes.contains(where: { $0 == 0x0A || $0 == 0x0D }) else { continue }
                let text = try allocString(bytes: Self.withNativeEndings(bytes))
                try setProperty(tempRoot(at: parts), atomId: internAtom(String(i)), value: text)
            }
        }
        var size = 0
        for i in 0..<count { size += try withBlobPart(at: parts, i, atoms) { $0.count } }
        guard size <= Int(Int32.max) else { throw VMError.jsException("RangeError: The blob is too large") }
        let buffer = pushTempRoot(try allocArrayBuffer(byteLength: size))
        var offset = 0
        for i in 0..<count {
            offset += try withBlobPart(at: parts, i, atoms) { bytes in
                if let base = bytes.baseAddress, !bytes.isEmpty { memcpy(arrayBufferBytes(tempRoot(at: buffer)).baseAddress! + offset, base, bytes.count) }
                return bytes.count
            }
        }
        try setBlobFields(call.state, atoms, buffer: buffer, offset: 0, size: size, type: type)
    }

    private static func withNativeEndings(_ bytes: UnsafeBufferPointer<UInt8>) -> [UInt8] {
        #if os(Windows)
        let ending: [UInt8] = [0x0D, 0x0A]
        #else
        let ending: [UInt8] = [0x0A]
        #endif
        return withLineEndings(bytes, ending)
    }

    /// The text with `ending` for each CR LF, CR, and LF.
    private static func withLineEndings(_ bytes: UnsafeBufferPointer<UInt8>, _ ending: [UInt8]) -> [UInt8] {
        var result: [UInt8] = []
        result.reserveCapacity(bytes.count)
        for (i, byte) in bytes.enumerated() {
            if byte == 0x0A, i > 0, bytes[i - 1] == 0x0D { continue }
            if byte == 0x0A || byte == 0x0D { result += ending } else { result.append(byte) }
        }
        return result
    }

    func isBufferSource(_ value: JSValue) -> Bool {
        switch inspectedKind(of: value) {
        case .arrayBuffer, .sharedArrayBuffer, .typedArray, .dataView: return true
        default: return false
        }
    }

    /// Calls `body` with the bytes of an element of the array at the temp root: a string, a buffer, or a blob.
    private func withBlobPart<T>(at parts: Int, _ index: Int, _ atoms: BlobAtoms, _ body: (UnsafeBufferPointer<UInt8>) throws -> T) throws -> T {
        let part = getIndexedElement(tempRoot(at: parts), index: index)
        if part.isString { return try body(readStringBytes(part) ?? UnsafeBufferPointer(start: nil, count: 0)) }
        guard let value = webState(part, .blob) else { return try withBufferSourceBytes(part, body) }
        let state = pushTempRoot(value)
        defer { popTempRoots(to: state) }
        return try body(blobBytes(state, atoms))
    }

    private func defineBlobClass(_ atoms: BlobAtoms) throws -> WebClass {
        let blob = try defineWebClass("Blob", .blob, fields: 4) { try $0.vm.initializeBlob($0, atoms, options: 1) }

        try defineWebFields(blob, "size", "type")
        try defineWebMethod(blob, "slice") { call in
            let vm = call.vm
            let size = Int(vm.webField(call.state, atoms.size).asNumber ?? 0)
            func position(_ index: Int, _ initial: Int) throws -> Int {
                if call.argument(index).isUndefined { return initial }
                let number = try vm.toNumberThrowing(call.argument(index))
                let value = number.isNaN ? 0 : min(max(number, -9_007_199_254_740_991), 9_007_199_254_740_991).rounded(.toNearestOrEven)
                return value < 0 ? max(size + Int(value), 0) : min(Int(value), size)
            }
            let start = try position(0, 0), end = try position(1, size)
            let type = vm.pushTempRoot(call.argument(2).isUndefined ? try vm.allocString("") : try vm.normalizedBlobType(call.argument(2)))
            let buffer = vm.pushTempRoot(vm.webField(call.state, atoms.buffer))
            let offset = Int(vm.webField(call.state, atoms.offset).asNumber ?? 0) + start
            return try vm.makeWebObject(blob, fields: 4) { _, state in
                try vm.setBlobFields(state, atoms, buffer: buffer, offset: offset, size: max(end - start, 0), type: type)
            }
        }
        try defineWebPromiseMethod(blob, "arrayBuffer") { try $0.vm.copyOfBlob($0.state, atoms).buffer }
        try defineWebPromiseMethod(blob, "text") { call in
            let vm = call.vm
            var bytes = vm.blobBytes(call.state, atoms)
            if bytes.starts(with: [0xEF, 0xBB, 0xBF]) { bytes = UnsafeBufferPointer(rebasing: bytes[3...]) }
            return try vm.allocStringFromUTF8(Array(bytes))
        }
        try defineWebPromiseMethod(blob, "bytes") { try $0.vm.copyOfBlob($0.state, atoms).array }
        try defineWebMethod(blob, "stream") { try $0.vm.streamOfBlob($0.state, atoms) }
        try defineWebMethod(blob, "textStream") { call in
            let vm = call.vm
            let stream = vm.pushTempRoot(try vm.streamOfBlob(call.state, atoms))
            let decoder = vm.pushTempRoot(try vm.constructValue(vm.getGlobal("TextDecoderStream"), args: UnsafeBufferPointer(start: nil, count: 0)))
            let pipeThrough = try vm.getPropertyThrowing(vm.tempRoot(at: stream), atomId: vm.internAtom("pipeThrough"))
            return try vm.call(pipeThrough, thisVal: vm.tempRoot(at: stream), args: [vm.tempRoot(at: decoder)])
        }
        return blob
    }

    private func copyOfBlob(_ state: Int, _ atoms: BlobAtoms) throws -> (array: JSValue, buffer: JSValue) {
        let copy = try allocTypedArray(kind: UInt16(CH_TA_UINT8), length: Int(webField(state, atoms.size).asNumber ?? 0))
        let source = blobBytes(state, atoms)
        if let base = source.baseAddress, !source.isEmpty { memcpy(arrayBufferBytes(copy.arrayBuffer).baseAddress!, base, source.count) }
        return (copy.typedArray, copy.arrayBuffer)
    }

    private func streamOfBlob(_ state: Int, _ atoms: BlobAtoms) throws -> JSValue {
        let bytes = pushTempRoot(try copyOfBlob(state, atoms).array)
        defer { popTempRoots(to: bytes) }
        // The first read of this global defines the classes of the streams.
        let function = getGlobal("__ch_stream_from_bytes")
        return try call(function, args: [tempRoot(at: bytes)])
    }

    // MARK: - File

    private func defineFileClass(_ atoms: BlobAtoms, _ blob: WebClass) throws -> WebClass {
        let file = try defineWebClass("File", length: 2, .file, extends: blob, fields: 6) { call in
            let vm = call.vm
            try call.requireArguments("fileBits", "fileName")
            try vm.initializeBlob(call, atoms, options: 2)
            try vm.setWebField(call.state, atoms.name, try vm.toWellFormedStringValue(call.argument(1)))
            var lastModified = Date().timeIntervalSince1970 * 1_000
            if call.count > 2 {
                let value = try vm.dictionaryMember(call.root(2), "lastModified")
                if !value.isUndefined { lastModified = vm.isBigIntValue(value) ? Double(try vm.toJSString(value)) ?? 0 : try vm.toNumberThrowing(value) }
            }
            try vm.setWebField(call.state, atoms.lastModified, .number(lastModified.isFinite ? lastModified.rounded(.towardZero) + 0 : 0))
        }
        try defineWebFields(file, "name", "lastModified")
        return file
    }

    /// A `File` with the bytes and the type of the blob at the temp root.
    private func makeFile(_ file: WebClass, _ atoms: BlobAtoms, from blob: Int, name: Int, lastModified: JSValue) throws -> JSValue {
        let time = pushTempRoot(lastModified)
        defer { popTempRoots(to: time) }
        let source = pushTempRoot(webState(tempRoot(at: blob), .blob) ?? .undefined)
        return try makeWebObject(file, fields: 6) { _, state in
            for field in [atoms.buffer, atoms.offset, atoms.size, atoms.type] { try setWebField(state, field, webField(source, field)) }
            try setWebField(state, atoms.name, tempRoot(at: name))
            let now = (Date().timeIntervalSince1970 * 1_000).rounded(.down)
            try setWebField(state, atoms.lastModified, tempRoot(at: time).isNumber ? tempRoot(at: time) : .number(now))
        }
    }

    // MARK: - FormData

    private func defineFormDataClass(_ atoms: BlobAtoms, _ file: WebClass) throws -> WebClass {
        let form = try defineWebClass("FormData", .formData, fields: 1) { call in
            guard call.argument(0).isUndefined else {
                throw VMError.jsException("TypeError: FormData constructor: Argument 1 could not be converted to: undefined.")
            }
            try call.vm.setWebField(call.state, atoms.entries, try call.vm.allocSVArray(capacity: 4))
        }

        /// The temp roots of the name and the value of a new entry, from the arguments `(name, value, fileName)`.
        func newEntry(_ call: WebCall) throws -> (name: Int, value: Int) {
            let vm = call.vm
            try call.requireArguments("name", "value")
            let name = vm.pushTempRoot(try vm.toWellFormedStringValue(call.argument(0)))
            let value = call.argument(1)
            guard vm.isWebObject(value, .blob) else {
                if call.count > 2 {
                    throw try vm.webError("TypeError", code: "ERR_INVALID_ARG_TYPE", "The \"value\" argument must be an instance of Blob.")
                }
                return (name, vm.pushTempRoot(try vm.toWellFormedStringValue(value)))
            }
            let isFile = vm.isWebObject(value, .file)
            if isFile, call.argument(2).isUndefined { return (name, vm.pushTempRoot(value)) }
            let fileName = vm.pushTempRoot(call.argument(2).isUndefined ? try vm.allocString("blob") : try vm.toWellFormedStringValue(call.argument(2)))
            let time = isFile ? vm.getProperty(vm.webState(call.argument(1), .file)!, atomId: atoms.lastModified) : .undefined
            return (name, vm.pushTempRoot(try vm.makeFile(file, atoms, from: call.root(1), name: fileName, lastModified: time)))
        }
        /// Runs `body` with the index of each entry with the name at the temp root, until it returns false.
        func forEachEntry(_ call: WebCall, named name: Int, _ body: (Int) throws -> Bool) throws {
            let vm = call.vm
            for i in stride(from: 0, to: vm.getArrayLikeLength(vm.webField(call.state, atoms.entries)), by: 2) {
                guard vm.isSameString(vm.getIndexedElement(vm.webField(call.state, atoms.entries), index: i), vm.tempRoot(at: name)) else { continue }
                if try !body(i) { return }
            }
        }
        func push(_ call: WebCall, _ root: Int) throws {
            try call.vm.arrayPush(arrayVal: call.vm.webField(call.state, atoms.entries), element: call.vm.tempRoot(at: root))
        }
        /// Replaces the entries with a copy without the entries of this name. `replacement` takes the place of the first one.
        func remove(_ call: WebCall, named name: Int, replacement: Int? = nil) throws -> Bool {
            let vm = call.vm
            let old = vm.pushTempRoot(vm.webField(call.state, atoms.entries))
            let new = vm.pushTempRoot(try vm.allocSVArray(capacity: 4))
            var isFound = false
            for i in stride(from: 0, to: vm.getArrayLikeLength(vm.tempRoot(at: old)), by: 2) {
                let isSame = vm.isSameString(vm.getIndexedElement(vm.tempRoot(at: old), index: i), vm.tempRoot(at: name))
                if isSame, isFound || replacement == nil {
                    isFound = true
                    continue
                }
                try vm.arrayPush(arrayVal: vm.tempRoot(at: new), element: vm.getIndexedElement(vm.tempRoot(at: old), index: i))
                let value = isSame ? vm.tempRoot(at: replacement!) : vm.getIndexedElement(vm.tempRoot(at: old), index: i + 1)
                try vm.arrayPush(arrayVal: vm.tempRoot(at: new), element: value)
                if isSame { isFound = true }
            }
            if isFound { try vm.setWebField(call.state, atoms.entries, vm.tempRoot(at: new)) }
            return isFound
        }

        try defineWebMethod(form, "append", length: 2) { call in
            let entry = try newEntry(call)
            try push(call, entry.name)
            try push(call, entry.value)
            return .undefined
        }
        try defineWebMethod(form, "delete", length: 1) { call in
            try call.requireArguments("name")
            _ = try remove(call, named: call.vm.pushTempRoot(try call.vm.toWellFormedStringValue(call.argument(0))))
            return .undefined
        }
        try defineWebMethod(form, "get", length: 1) { call in
            let vm = call.vm
            try call.requireArguments("name")
            let name = vm.pushTempRoot(try vm.toWellFormedStringValue(call.argument(0)))
            var result = JSValue.null
            try forEachEntry(call, named: name) { index in
                result = vm.getIndexedElement(vm.webField(call.state, atoms.entries), index: index + 1)
                return false
            }
            return result
        }
        try defineWebMethod(form, "getAll", length: 1) { call in
            let vm = call.vm
            try call.requireArguments("name")
            let name = vm.pushTempRoot(try vm.toWellFormedStringValue(call.argument(0)))
            let result = vm.pushTempRoot(try vm.allocSVArray(capacity: 2))
            try forEachEntry(call, named: name) { index in
                try vm.arrayPush(arrayVal: vm.tempRoot(at: result), element: vm.getIndexedElement(vm.webField(call.state, atoms.entries), index: index + 1))
                return true
            }
            return vm.tempRoot(at: result)
        }
        try defineWebMethod(form, "has", length: 1) { call in
            let vm = call.vm
            try call.requireArguments("name")
            let name = vm.pushTempRoot(try vm.toWellFormedStringValue(call.argument(0)))
            var isFound = false
            try forEachEntry(call, named: name) { _ in
                isFound = true
                return false
            }
            return .bool(isFound)
        }
        try defineWebMethod(form, "set", length: 2) { call in
            let entry = try newEntry(call)
            if try !remove(call, named: entry.name, replacement: entry.value) {
                try push(call, entry.name)
                try push(call, entry.value)
            }
            return .undefined
        }
        try definePairIteration(on: form.prototype(self), name: "FormData") { vm, form, index, key, value in
            guard let state = vm.webState(vm.tempRoot(at: form), .formData) else {
                throw try vm.webError("TypeError", code: "ERR_INVALID_THIS", "Value of \"this\" must be of type FormData")
            }
            let entries = vm.getProperty(state, atomId: atoms.entries)
            guard index * 2 < vm.getArrayLikeLength(entries) else { return false }
            vm.setTempRoot(at: key, to: vm.getIndexedElement(entries, index: index * 2))
            vm.setTempRoot(at: value, to: vm.getIndexedElement(entries, index: index * 2 + 1))
            return true
        }
        return form
    }

    /// The names and values of a `FormData`, or nil for other values. The value of a file has its bytes.
    func formDataEntries(_ value: JSValue) -> [FormDataEntry]? {
        guard let value = webState(value, .formData) else { return nil }
        let atoms = BlobAtoms(self), state = pushTempRoot(value)
        defer { popTempRoots(to: state) }
        let entries = pushTempRoot(webField(state, atoms.entries))
        return stride(from: 0, to: getArrayLikeLength(tempRoot(at: entries)), by: 2).map { i in
            let name = readString(getIndexedElement(tempRoot(at: entries), index: i)) ?? ""
            let value = getIndexedElement(tempRoot(at: entries), index: i + 1)
            guard let fileState = webState(value, .file), let contents = blobContents(value) else {
                return FormDataEntry(name: name, value: Data((readString(value) ?? "").utf8), file: nil)
            }
            let fileName = readString(getProperty(fileState, atomId: atoms.name)) ?? ""
            return FormDataEntry(name: name, value: contents.bytes, file: (fileName, contents.type))
        }
    }

    /// A new `FormData` with these entries.
    func makeFormData(_ entries: [FormDataEntry]) throws -> JSValue {
        let list = pushTempRoot(try allocSVArray(capacity: entries.count * 2))
        defer { popTempRoots(to: list) }
        for entry in entries {
            let mark = tempRootCount
            defer { popTempRoots(to: mark) }
            // An allocation can move the list, so each value is there before the call reads the list.
            let entryName = try allocString(entry.name)
            try arrayPush(arrayVal: tempRoot(at: list), element: entryName)
            guard let file = entry.file else {
                let text = try allocStringFromUTF8(Array(entry.value))
                try arrayPush(arrayVal: tempRoot(at: list), element: text)
                continue
            }
            let blob = pushTempRoot(try entry.value.withUnsafeBytes { try makeBlob($0.bindMemory(to: UInt8.self), type: file.type) })
            let name = try allocString(file.name)
            let object = try callBlobFunction("file", [tempRoot(at: blob), name, .undefined])
            try arrayPush(arrayVal: tempRoot(at: list), element: object)
        }
        return try callBlobFunction("form", [tempRoot(at: list)])
    }

    // MARK: - Iterators of names and values

    /// Reads the entry `index` of the object at the temp root `source` into the temp roots `key` and `value`. The result is
    /// false at the end. An object of a different class throws.
    typealias PairReader = (_ vm: JSVM, _ source: Int, _ index: Int, _ key: Int, _ value: Int) throws -> Bool

    /// The hidden property with the state of an iterator
    private static func pairIteratorAtomName(_ className: String) -> String { "\(internalPrefix)web_pairs_\(className)" }

    func isPairIterator(_ value: JSValue, of className: String) -> Bool {
        internalProperty(value, atom: internAtom(JSVM.pairIteratorAtomName(className))) != nil
    }

    /// A new array with the values that an iterator of a `URLSearchParams` has not given yet, for `util.inspect`.
    @_spi(ChamoisInternal)
    public func remainingSearchParams(ofIteratorAt root: Int) throws -> JSValue {
        let state = pushTempRoot(internalProperty(tempRoot(at: root), atom: internAtom(JSVM.pairIteratorAtomName("URLSearchParams"))) ?? .undefined)
        defer { popTempRoots(to: state) }
        let list = pushTempRoot(try allocSVArray(capacity: 0))
        guard let source = unwrapHostObject(webField(state, internAtom("source")), as: JSURLSearchParamsBox.self) else { return tempRoot(at: list) }
        let mode = webField(state, internAtom("kind")).asNumber ?? 0
        for pair in source.pairs.dropFirst(Int(webField(state, internAtom("index")).asNumber ?? 0)) {
            let mark = tempRootCount
            defer { popTempRoots(to: mark) }
            let texts = try (mode == 0 ? [pair.0, pair.1] : [mode == 1 ? pair.0 : pair.1]).map { pushTempRoot(try allocString($0)) }
            var element = texts[0]
            if mode == 0 {
                element = pushTempRoot(try allocSVArray(capacity: 2))
                for text in texts { try arrayPush(arrayVal: tempRoot(at: element), element: tempRoot(at: text)) }
            }
            try arrayPush(arrayVal: tempRoot(at: list), element: tempRoot(at: element))
        }
        return tempRoot(at: list)
    }

    /// The names and values of the `FormData` at the temp root, as an array with a name and a value for each entry.
    @_spi(ChamoisInternal)
    public func formEntries(at root: Int) -> JSValue {
        webState(tempRoot(at: root), .formData).map { getProperty($0, atomId: internAtom("entries")) } ?? .undefined
    }

    /// Defines `entries`, `keys`, `values`, `forEach`, and `Symbol.iterator` on the prototype of a class with names and values.
    /// The iterators see changes of the object, and they are plain objects that need no function of their own.
    // @ref LLP 0007#web-classes -- a native function for each iterator stays in the VM until its end
    func definePairIteration(on prototype: HeapPtr32, name: String, _ read: @escaping PairReader) throws {
        let prototype = pushTempRoot(.object(prototype))
        defer { popTempRoots(to: prototype) }
        let atom = internAtom(JSVM.pairIteratorAtomName(name))
        let source = internAtom("source"), index = internAtom("index"), kind = internAtom("kind")
        let value = internAtom("value"), done = internAtom("done")
        let iteratorRoot = pinOldIntrinsicRoot(.object(try allocObjectCell(inlineCap: 4, proto: iteratorPrototype, oldGen: true)))

        let next = try registerNativeFunction({ vm, this, _ in
            guard let hidden = vm.internalProperty(this, atom: atom) else {
                throw VMError.jsException("TypeError: 'next' called on an object that does not implement interface \(name) Iterator.")
            }
            let state = vm.pushTempRoot(hidden)
            defer { vm.popTempRoots(to: state) }
            let object = vm.pushTempRoot(vm.webField(state, source))
            let key = vm.pushTempRoot(.undefined), item = vm.pushTempRoot(.undefined)
            let position = vm.webField(state, index).asNumber ?? 0, mode = vm.webField(state, kind).asNumber ?? 0
            let hasItem = try vm.tempRoot(at: object).isObject && read(vm, object, Int(position), key, item)
            if hasItem {
                try vm.setWebField(state, index, .number(position + 1))
                if mode == 0 {
                    let pair = vm.pushTempRoot(try vm.allocSVArray(capacity: 2))
                    try vm.arrayPush(arrayVal: vm.tempRoot(at: pair), element: vm.tempRoot(at: key))
                    try vm.arrayPush(arrayVal: vm.tempRoot(at: pair), element: vm.tempRoot(at: item))
                    vm.setTempRoot(at: item, to: vm.tempRoot(at: pair))
                } else if mode == 1 {
                    vm.setTempRoot(at: item, to: vm.tempRoot(at: key))
                }
            }
            let result = vm.pushTempRoot(.object(try vm.allocObjectCell(inlineCap: 2)))
            try vm.setWebField(result, value, vm.tempRoot(at: item))
            try vm.setWebField(result, done, .bool(!hasItem))
            return vm.tempRoot(at: result)
        }, name: "next", length: 0)
        try defineBuiltin(getOldIntrinsicRoot(iteratorRoot), name: "next", value: next, attrs: .defaultData)
        try defineWebTag("\(name) Iterator", on: getOldIntrinsicRoot(iteratorRoot))

        /// Throws when `this` is of a different class.
        func check(_ vm: JSVM, _ object: Int) throws {
            let key = vm.pushTempRoot(.undefined)
            defer { vm.popTempRoots(to: key) }
            _ = try read(vm, object, Int.max / 4, key, vm.pushTempRoot(.undefined))
        }
        func defineFactory(_ method: String, _ mode: Double) throws -> JSValue {
            let function = try registerNativeFunction({ vm, this, _ in
                let object = vm.pushTempRoot(this)
                defer { vm.popTempRoots(to: object) }
                try check(vm, object)
                let state = vm.pushTempRoot(.object(try vm.allocObjectCell(inlineCap: 3, proto: .null)))
                try vm.setWebField(state, source, vm.tempRoot(at: object))
                try vm.setWebField(state, index, .number(0))
                try vm.setWebField(state, kind, .number(mode))
                let iterator = vm.pushTempRoot(.object(try vm.allocObjectCell(inlineCap: 2, proto: vm.getOldIntrinsicRoot(iteratorRoot).asPtr!)))
                try vm.defineOwnProperty(vm.tempRoot(at: iterator), atomId: atom, value: vm.tempRoot(at: state), attrs: [])
                return vm.tempRoot(at: iterator)
            }, name: method, length: 0)
            let root = pushTempRoot(function)
            try defineBuiltin(tempRoot(at: prototype), name: method, value: tempRoot(at: root), attrs: .defaultData)
            return tempRoot(at: root)
        }
        let entries = try defineFactory("entries", 0)
        try defineBuiltin(tempRoot(at: prototype), name: JSVM.symIterator, value: entries, attrs: .builtinMethod)
        _ = try defineFactory("keys", 1)
        _ = try defineFactory("values", 2)

        let forEach = try registerNativeFunction({ vm, this, arguments in
            let object = vm.pushTempRoot(this)
            defer { vm.popTempRoots(to: object) }
            let callback = vm.pushTempRoot(arguments.first ?? .undefined), receiver = vm.pushTempRoot(arguments.count > 1 ? arguments[1] : .undefined)
            let key = vm.pushTempRoot(.undefined), item = vm.pushTempRoot(.undefined)
            try check(vm, object)
            guard vm.isCallable(vm.tempRoot(at: callback)) else {
                throw try vm.webError("TypeError", code: "ERR_INVALID_ARG_TYPE", "The \"callback\" argument must be of type function.")
            }
            var position = 0
            while try read(vm, object, position, key, item) {
                position += 1
                _ = try vm.call(
                    vm.tempRoot(at: callback), thisVal: vm.tempRoot(at: receiver),
                    args: [vm.tempRoot(at: item), vm.tempRoot(at: key), vm.tempRoot(at: object)])
            }
            return .undefined
        }, name: "forEach", length: 1)
        try defineBuiltin(tempRoot(at: prototype), name: "forEach", value: forEach, attrs: .defaultData)
    }
}

// MARK: - multipart/form-data

struct FormDataEntry {
    var name: String
    var value: Data
    /// Nil for a string.
    var file: (name: String, type: String)?
}

/// The format of a form in the body of a request or a response (RFC 7578).
enum MultipartFormData {
    private static let lineEnd = Data("\r\n".utf8)

    static func makeBoundary() -> String {
        var number = UInt64.random(in: 0..<100_000_000_000).description
        while number.count < 11 { number = "0" + number }
        return "----formdata-chamois-0\(number)"
    }

    static func encode(_ entries: [FormDataEntry], boundary: String) -> Data {
        var body = Data()
        for entry in entries {
            body.append(Data("--\(boundary)\r\nContent-Disposition: form-data; name=\"\(escaped(withCRLF(entry.name)))\"".utf8))
            if let file = entry.file {
                body.append(Data("; filename=\"\(escaped(file.name))\"\r\nContent-Type: \(file.type.isEmpty ? "application/octet-stream" : file.type)".utf8))
                body.append(Data("\r\n\r\n".utf8))
                body.append(entry.value)
            } else {
                body.append(Data("\r\n\r\n".utf8))
                body.append(Data(withCRLF(String(decoding: entry.value, as: UTF8.self)).utf8))
            }
            body.append(lineEnd)
        }
        body.append(Data("--\(boundary)--\r\n".utf8))
        return body
    }

    private static func withCRLF(_ text: String) -> String {
        var result: [UInt8] = [], last: UInt8 = 0
        for byte in text.utf8 {
            if byte == 0x0A, last == 0x0D {
                last = byte
                continue
            }
            if byte == 0x0A || byte == 0x0D { result += [0x0D, 0x0A] } else { result.append(byte) }
            last = byte
        }
        return String(decoding: result, as: UTF8.self)
    }

    private static func escaped(_ name: String) -> String {
        var result: [UInt8] = []
        for byte in name.utf8 {
            switch byte {
            case 0x0A: result += Array("%0A".utf8)
            case 0x0D: result += Array("%0D".utf8)
            case 0x22: result += Array("%22".utf8)
            default: result.append(byte)
            }
        }
        return String(decoding: result, as: UTF8.self)
    }

    /// The parameter `boundary` of a content type.
    static func boundary(ofContentType type: String) -> String? {
        for parameter in type.split(separator: ";").dropFirst() {
            guard let equals = parameter.firstIndex(of: "=") else { continue }
            guard parameter[..<equals].trimmingCharacters(in: .whitespaces).lowercased() == "boundary" else { continue }
            let value = parameter[parameter.index(after: equals)...].trimmingCharacters(in: .whitespaces)
            return value.count >= 2 && value.hasPrefix("\"") && value.hasSuffix("\"") ? String(value.dropFirst().dropLast()) : value
        }
        return nil
    }

    /// The entries of a body, or nil when the format is wrong.
    static func decode(_ body: Data, boundary: String) -> [FormDataEntry]? {
        let bytes = [UInt8](body), delimiter = Array("--\(boundary)".utf8)
        var position = 0, entries: [FormDataEntry] = []
        func has(_ text: [UInt8], at index: Int) -> Bool {
            index + text.count <= bytes.count && bytes[index..<(index + text.count)].elementsEqual(text)
        }
        while has([0x0D, 0x0A], at: position) { position += 2 }
        while true {
            guard has(delimiter, at: position) else { return nil }
            position += delimiter.count
            if has([0x2D, 0x2D], at: position) { return entries }
            guard has([0x0D, 0x0A], at: position) else { return nil }
            position += 2

            var name: String?, fileName: String?, type: String?
            while !has([0x0D, 0x0A], at: position) {
                guard let end = find([0x0D, 0x0A], in: bytes, from: position) else { return nil }
                let line = String(decoding: bytes[position..<end], as: UTF8.self)
                position = end + 2
                guard let colon = line.firstIndex(of: ":") else { return nil }
                let value = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
                switch line[..<colon].trimmingCharacters(in: .whitespaces).lowercased() {
                case "content-disposition":
                    guard value.lowercased().hasPrefix("form-data") else { return nil }
                    name = parameter("name", of: value)
                    fileName = parameter("filename", of: value)
                case "content-type": type = value
                default: break
                }
            }
            position += 2
            guard let name, let end = find([0x0D, 0x0A] + delimiter, in: bytes, from: position) else { return nil }
            let value = Data(bytes[position..<end])
            entries.append(FormDataEntry(name: name, value: value, file: fileName.map { ($0, type ?? "text/plain") }))
            position = end + 2
        }
    }

    private static func find(_ text: [UInt8], in bytes: [UInt8], from start: Int) -> Int? {
        guard bytes.count >= text.count else { return nil }
        var i = start
        while i + text.count <= bytes.count {
            if bytes[i] == text[0], bytes[i..<(i + text.count)].elementsEqual(text) { return i }
            i += 1
        }
        return nil
    }

    /// The quoted value of `name="..."` in a Content-Disposition header.
    private static func parameter(_ name: String, of header: String) -> String? {
        let bytes = Array(header.utf8), key = Array("\(name)=\"".utf8)
        var i = 0
        while let start = find(key, in: bytes, from: i) {
            i = start + key.count
            // `filename="` ends with `name="`.
            if start > 0, bytes[start - 1] != 0x20, bytes[start - 1] != 0x3B { continue }
            guard let end = bytes[i...].firstIndex(of: 0x22) else { return nil }
            return String(decoding: bytes[i..<end], as: UTF8.self)
                .replacingOccurrences(of: "%0D", with: "\r").replacingOccurrences(of: "%0A", with: "\n").replacingOccurrences(of: "%22", with: "\"")
        }
        return nil
    }
}
