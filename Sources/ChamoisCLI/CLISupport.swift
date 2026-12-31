// @ref LLP 0006#program-start -- The CLI does not use Foundation, because Foundation takes a third of the start time
import CChamoisABI
@_spi(ChamoisInternal) import ChamoisCore

/// The text of a file error for a message that already has the path.
func reasonText(_ error: any Error) -> String {
    (error as? HostFileError)?.reason.text ?? "\(error)"
}

extension HostFiles {
    /// The number of bytes in the file, or 0 when it does not exist.
    static func size(_ path: String) -> Int { Int(status(path)?.size ?? 0) }
}

extension String {
    /// The text with spaces after it, or its first characters, so that it has `width` characters.
    func padded(to width: Int) -> String {
        count >= width ? String(prefix(width)) : self + String(repeating: " ", count: width - count)
    }

    /// The place of the first match of `query`, with no difference between capital and small letters.
    func firstRangeIgnoringCase(of query: String) -> Range<Index>? {
        let wanted = query.map { $0.lowercased() }
        guard !wanted.isEmpty else { return nil }
        for start in indices {
            var position = start
            var matched = 0
            while matched < wanted.count, position < endIndex, self[position].lowercased() == wanted[matched] {
                position = index(after: position)
                matched += 1
            }
            if matched == wanted.count { return start..<position }
        }
        return nil
    }
}

/// A number with zeros before it, so that it has 4 digits or more.
func fourDigits(_ value: Int) -> String {
    let text = String(value)
    return String(repeating: "0", count: max(0, 4 - text.utf8.count)) + text
}
