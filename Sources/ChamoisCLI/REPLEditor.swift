import Foundation
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#elseif canImport(Musl)
import Musl
#endif

enum REPLReadResult {
    case line(String)
    case interrupted
    case eof
}

struct REPLCompletionResult {
    /// Character offset in the current line where replacement begins.
    let replaceStart: Int
    /// Sorted candidate replacement strings.
    let candidates: [String]
}

/// Zero-dependency raw-mode terminal line editor with persistent history,
/// readline keybindings, bracketed paste, and Tab completion.
final class REPLEditor {
    private let historyPath: String
    private let maxHistoryEntries: Int
    private var history: [String] = []
    private var pendingPastedLines: [String] = []

    var isInteractive: Bool {
        #if os(Windows)
        return false
        #else
        return isatty(STDIN_FILENO) != 0 && isatty(STDOUT_FILENO) != 0
        #endif
    }

    var useColor: Bool {
        guard isInteractive else { return false }
        let env = ProcessInfo.processInfo.environment
        if env["NO_COLOR"] != nil { return false }
        if env["TERM"] == "dumb" { return false }
        return true
    }

    init(historyPath: String? = nil, maxHistoryEntries: Int = 1000) {
        if let historyPath {
            self.historyPath = historyPath
        } else {
            let envHome = ProcessInfo.processInfo.environment["HOME"] ?? ProcessInfo.processInfo.environment["USERPROFILE"]
            let home = (envHome?.isEmpty == false) ? envHome! : FileManager.default.homeDirectoryForCurrentUser.path
            self.historyPath = URL(fileURLWithPath: home).appendingPathComponent(".chamois_history").path
        }
        self.maxHistoryEntries = maxHistoryEntries
        loadHistory()
    }

    func addHistory(_ entry: String) {
        let trimmed = entry.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        if history.last == entry { return }
        history.append(entry)
        if history.count > maxHistoryEntries {
            history.removeFirst(history.count - maxHistoryEntries)
        }
    }

    func saveHistory() {
        guard isInteractive else { return }
        // Encode newlines inside multi-line history entries so each entry stays one record.
        let encoded = history.map { $0.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\n", with: "\\n") }
        let content = encoded.joined(separator: "\n") + (encoded.isEmpty ? "" : "\n")
        try? content.write(toFile: historyPath, atomically: true, encoding: .utf8)
    }

    private func loadHistory() {
        guard isInteractive,
              let content = try? String(contentsOfFile: historyPath, encoding: .utf8) else {
            return
        }
        for rawLine in content.split(separator: "\n", omittingEmptySubsequences: true) {
            var decoded = ""
            decoded.reserveCapacity(rawLine.count)
            var it = rawLine.makeIterator()
            while let ch = it.next() {
                if ch == "\\", let next = it.next() {
                    if next == "n" {
                        decoded.append("\n")
                    } else {
                        decoded.append(next)
                    }
                } else {
                    decoded.append(ch)
                }
            }
            if !decoded.isEmpty {
                history.append(decoded)
            }
        }
        if history.count > maxHistoryEntries {
            history.removeFirst(history.count - maxHistoryEntries)
        }
    }

    func readLine(
        prompt: String,
        completer: ((_ line: String, _ cursor: Int) -> REPLCompletionResult)? = nil
    ) -> REPLReadResult {
        if !pendingPastedLines.isEmpty {
            let next = pendingPastedLines.removeFirst()
            if isInteractive {
                writeOut("\(prompt)\(next)\n")
            }
            return .line(next)
        }

        if !isInteractive {
            #if !os(Windows)
            if isatty(STDIN_FILENO) != 0 {
                writeOut(prompt)
            }
            #endif
            guard let line = Swift.readLine() else {
                return .eof
            }
            return .line(line)
        }

        #if os(Windows)
        writeOut(prompt)
        guard let line = Swift.readLine() else { return .eof }
        return .line(line)
        #else
        var origTerm = termios()
        guard tcgetattr(STDIN_FILENO, &origTerm) == 0 else {
            writeOut(prompt)
            guard let line = Swift.readLine() else { return .eof }
            return .line(line)
        }

        var raw = origTerm
        raw.c_iflag &= ~tcflag_t(BRKINT | ICRNL | INPCK | ISTRIP | IXON)
        raw.c_oflag |= tcflag_t(OPOST)
        raw.c_cflag |= tcflag_t(CS8)
        raw.c_lflag &= ~tcflag_t(ECHO | ICANON | IEXTEN | ISIG)
        withUnsafeMutablePointer(to: &raw.c_cc) { ccPtr in
            ccPtr.withMemoryRebound(to: cc_t.self, capacity: Int(NCCS)) { bytes in
                bytes[Int(VMIN)] = 1
                bytes[Int(VTIME)] = 0
            }
        }

        guard tcsetattr(STDIN_FILENO, TCSAFLUSH, &raw) == 0 else {
            writeOut(prompt)
            guard let line = Swift.readLine() else { return .eof }
            return .line(line)
        }

        // Enable bracketed paste so pasted multi-line code stays intact.
        writeOut("\u{1B}[?2004h")
        defer {
            writeOut("\u{1B}[?2004l")
            var restore = origTerm
            _ = tcsetattr(STDIN_FILENO, TCSAFLUSH, &restore)
        }

        var buffer: [Character] = []
        var cursor = 0
        var historyIndex = history.count
        var savedDraft: [Character] = []
        var lastWasTab = false
        let promptWidth = visibleLength(prompt)

        func renderLine() {
            let text = String(buffer)
            let cols = terminalWidth()
            // Move to column 0, write prompt + text, clear to end of line, reposition cursor.
            var out = "\r\(prompt)\(text)\u{1B}[K"
            let cursorCol = promptWidth + cursor
            let totalCol = promptWidth + buffer.count
            if cursorCol < totalCol {
                let back = totalCol - cursorCol
                if totalCol < cols {
                    out += "\u{1B}[\(back)D"
                } else {
                    // Fallback when line wraps: redraw up to cursor by returning to col 0 if single-row.
                    out += "\u{1B}[\(back)D"
                }
            }
            writeOut(out)
        }

        renderLine()

        while true {
            guard let byte = readByte() else {
                writeOut("\r\n")
                return .eof
            }

            if byte != 0x09 {
                lastWasTab = false
            }

            switch byte {
            case 0x0D, 0x0A: // Enter
                writeOut("\r\n")
                return .line(String(buffer))

            case 0x03: // Ctrl+C
                writeOut("^C\r\n")
                return .interrupted

            case 0x04: // Ctrl+D
                if buffer.isEmpty {
                    writeOut("\r\n")
                    return .eof
                }
                if cursor < buffer.count {
                    buffer.remove(at: cursor)
                    renderLine()
                }

            case 0x7F, 0x08: // Backspace
                if cursor > 0 {
                    cursor -= 1
                    buffer.remove(at: cursor)
                    renderLine()
                }

            case 0x01: // Ctrl+A (Home)
                cursor = 0
                renderLine()

            case 0x05: // Ctrl+E (End)
                cursor = buffer.count
                renderLine()

            case 0x02: // Ctrl+B (Left)
                if cursor > 0 {
                    cursor -= 1
                    renderLine()
                }

            case 0x06: // Ctrl+F (Right)
                if cursor < buffer.count {
                    cursor += 1
                    renderLine()
                }

            case 0x0B: // Ctrl+K (Kill to end of line)
                if cursor < buffer.count {
                    buffer.removeSubrange(cursor..<buffer.count)
                    renderLine()
                }

            case 0x15: // Ctrl+U (Kill to start of line)
                if cursor > 0 {
                    buffer.removeSubrange(0..<cursor)
                    cursor = 0
                    renderLine()
                }

            case 0x17: // Ctrl+W (Delete previous word)
                deleteWordLeft(buffer: &buffer, cursor: &cursor)
                renderLine()

            case 0x0C: // Ctrl+L (Clear screen)
                writeOut("\u{1B}[2J\u{1B}[H")
                renderLine()

            case 0x10: // Ctrl+P (History up)
                navigateHistoryUp(buffer: &buffer, cursor: &cursor, historyIndex: &historyIndex, savedDraft: &savedDraft)
                renderLine()

            case 0x0E: // Ctrl+N (History down)
                navigateHistoryDown(buffer: &buffer, cursor: &cursor, historyIndex: &historyIndex, savedDraft: &savedDraft)
                renderLine()

            case 0x09: // Tab
                if let completer {
                    let result = completer(String(buffer), cursor)
                    if result.candidates.count == 1 {
                        let rep = Array(result.candidates[0])
                        let start = min(max(0, result.replaceStart), cursor)
                        buffer.replaceSubrange(start..<cursor, with: rep)
                        cursor = start + rep.count
                        renderLine()
                    } else if result.candidates.count > 1 {
                        let start = min(max(0, result.replaceStart), cursor)
                        let currentPrefix = String(buffer[start..<cursor])
                        let lcp = longestCommonPrefix(result.candidates)
                        if lcp.count > currentPrefix.count {
                            let rep = Array(lcp)
                            buffer.replaceSubrange(start..<cursor, with: rep)
                            cursor = start + rep.count
                            renderLine()
                            lastWasTab = true
                        } else if lastWasTab || lcp == currentPrefix {
                            writeOut("\r\n")
                            printCompletionGrid(result.candidates)
                            renderLine()
                            lastWasTab = true
                        }
                    }
                } else {
                    buffer.insert(contentsOf: [" ", " "], at: cursor)
                    cursor += 2
                    renderLine()
                }

            case 0x1B: // Escape sequence
                guard let b1 = readByte(timeoutMs: 50) else { break }
                if b1 == 0x5B { // CSI '['
                    handleCSI(
                        buffer: &buffer,
                        cursor: &cursor,
                        historyIndex: &historyIndex,
                        savedDraft: &savedDraft,
                        prompt: prompt,
                        renderLine: renderLine
                    )
                } else if b1 == 0x4F { // SS3 'O' (Home/End on some terminals)
                    if let b2 = readByte(timeoutMs: 50) {
                        if b2 == 0x48 { cursor = 0; renderLine() }
                        else if b2 == 0x46 { cursor = buffer.count; renderLine() }
                    }
                } else if b1 == 0x62 || b1 == 0x42 { // Meta+B (word left)
                    cursor = wordLeftIndex(buffer: buffer, cursor: cursor)
                    renderLine()
                } else if b1 == 0x66 || b1 == 0x46 { // Meta+F (word right)
                    cursor = wordRightIndex(buffer: buffer, cursor: cursor)
                    renderLine()
                } else if b1 == 0x7F || b1 == 0x08 { // Option+Backspace (delete word left)
                    deleteWordLeft(buffer: &buffer, cursor: &cursor)
                    renderLine()
                }

            default:
                if byte < 0x20 { break }
                if let ch = decodeUTF8Char(firstByte: byte) {
                    buffer.insert(ch, at: cursor)
                    cursor += 1
                    renderLine()
                }
            }
        }
        #endif
    }

    private func handleCSI(
        buffer: inout [Character],
        cursor: inout Int,
        historyIndex: inout Int,
        savedDraft: inout [Character],
        prompt: String,
        renderLine: () -> Void
    ) {
        var seq: [UInt8] = []
        while let b = readByte(timeoutMs: 50) {
            seq.append(b)
            // CSI final byte is in 0x40...0x7E
            if b >= 0x40 && b <= 0x7E {
                break
            }
            if seq.count > 16 { break }
        }
        guard let final = seq.last else { return }
        let params = String(bytes: seq.dropLast(), encoding: .ascii) ?? ""

        switch final {
        case 0x41: // Up
            navigateHistoryUp(buffer: &buffer, cursor: &cursor, historyIndex: &historyIndex, savedDraft: &savedDraft)
            renderLine()
        case 0x42: // Down
            navigateHistoryDown(buffer: &buffer, cursor: &cursor, historyIndex: &historyIndex, savedDraft: &savedDraft)
            renderLine()
        case 0x43: // Right
            if params == "1;3" || params == "1;5" || params == "5" {
                cursor = wordRightIndex(buffer: buffer, cursor: cursor)
            } else if cursor < buffer.count {
                cursor += 1
            }
            renderLine()
        case 0x44: // Left
            if params == "1;3" || params == "1;5" || params == "5" {
                cursor = wordLeftIndex(buffer: buffer, cursor: cursor)
            } else if cursor > 0 {
                cursor -= 1
            }
            renderLine()
        case 0x48: // Home
            cursor = 0
            renderLine()
        case 0x46: // End
            cursor = buffer.count
            renderLine()
        case 0x7E: // '~' sequences
            switch params {
            case "1", "7": // Home
                cursor = 0
                renderLine()
            case "4", "8": // End
                cursor = buffer.count
                renderLine()
            case "3": // Forward Delete
                if cursor < buffer.count {
                    buffer.remove(at: cursor)
                    renderLine()
                }
            case "200": // Bracketed paste start
                let pasted = readBracketedPaste()
                let normalized = pasted
                    .replacingOccurrences(of: "\r\n", with: "\n")
                    .replacingOccurrences(of: "\r", with: "\n")
                let parts = normalized.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
                if let first = parts.first {
                    let chars = Array(first)
                    buffer.insert(contentsOf: chars, at: cursor)
                    cursor += chars.count
                    if parts.count > 1 {
                        pendingPastedLines.append(contentsOf: parts.dropFirst())
                    }
                    renderLine()
                }
            default:
                break
            }
        default:
            break
        }
    }

    private func readBracketedPaste() -> String {
        var bytes: [UInt8] = []
        let endSeq: [UInt8] = [0x1B, 0x5B, 0x32, 0x30, 0x31, 0x7E] // ESC [ 2 0 1 ~
        while let b = readByte() {
            bytes.append(b)
            if bytes.count >= endSeq.count && Array(bytes.suffix(endSeq.count)) == endSeq {
                bytes.removeLast(endSeq.count)
                break
            }
            if bytes.count > 1_048_576 { break }
        }
        return String(decoding: bytes, as: UTF8.self)
    }

    private func navigateHistoryUp(
        buffer: inout [Character],
        cursor: inout Int,
        historyIndex: inout Int,
        savedDraft: inout [Character]
    ) {
        guard !history.isEmpty, historyIndex > 0 else { return }
        if historyIndex == history.count {
            savedDraft = buffer
        }
        historyIndex -= 1
        // Flatten multi-line history entry onto a single editable line if needed.
        buffer = Array(history[historyIndex].replacingOccurrences(of: "\n", with: " "))
        cursor = buffer.count
    }

    private func navigateHistoryDown(
        buffer: inout [Character],
        cursor: inout Int,
        historyIndex: inout Int,
        savedDraft: inout [Character]
    ) {
        guard historyIndex < history.count else { return }
        historyIndex += 1
        if historyIndex == history.count {
            buffer = savedDraft
        } else {
            buffer = Array(history[historyIndex].replacingOccurrences(of: "\n", with: " "))
        }
        cursor = buffer.count
    }

    private func isWordChar(_ ch: Character) -> Bool {
        ch.isLetter || ch.isNumber || ch == "_" || ch == "$"
    }

    private func wordLeftIndex(buffer: [Character], cursor: Int) -> Int {
        var idx = cursor
        while idx > 0 && !isWordChar(buffer[idx - 1]) { idx -= 1 }
        while idx > 0 && isWordChar(buffer[idx - 1]) { idx -= 1 }
        return idx
    }

    private func wordRightIndex(buffer: [Character], cursor: Int) -> Int {
        var idx = cursor
        while idx < buffer.count && !isWordChar(buffer[idx]) { idx += 1 }
        while idx < buffer.count && isWordChar(buffer[idx]) { idx += 1 }
        return idx
    }

    private func deleteWordLeft(buffer: inout [Character], cursor: inout Int) {
        guard cursor > 0 else { return }
        let start = wordLeftIndex(buffer: buffer, cursor: cursor)
        buffer.removeSubrange(start..<cursor)
        cursor = start
    }

    private func longestCommonPrefix(_ items: [String]) -> String {
        guard var prefix = items.first else { return "" }
        for item in items.dropFirst() {
            while !item.hasPrefix(prefix) {
                prefix.removeLast()
                if prefix.isEmpty { return "" }
            }
        }
        return prefix
    }

    private func printCompletionGrid(_ candidates: [String]) {
        let width = max(40, terminalWidth())
        let maxLen = candidates.map(\.count).max() ?? 1
        let colWidth = min(width, maxLen + 2)
        let cols = max(1, width / colWidth)
        let shown = candidates.prefix(80)
        var out = ""
        for (idx, item) in shown.enumerated() {
            let pad = max(1, colWidth - item.count)
            out += item
            if (idx + 1) % cols == 0 || idx + 1 == shown.count {
                out += "\r\n"
            } else {
                out += String(repeating: " ", count: pad)
            }
        }
        if candidates.count > shown.count {
            out += "... (\(candidates.count - shown.count) more)\r\n"
        }
        writeOut(out)
    }

    private func readByte(timeoutMs: Int32? = nil) -> UInt8? {
        #if os(Windows)
        return nil
        #else
        if let timeoutMs {
            var pfd = pollfd(fd: STDIN_FILENO, events: Int16(POLLIN), revents: 0)
            let ready = poll(&pfd, 1, timeoutMs)
            if ready <= 0 { return nil }
        }
        var byte: UInt8 = 0
        while true {
            let n = read(STDIN_FILENO, &byte, 1)
            if n == 1 { return byte }
            if n == 0 { return nil }
            if errno == EINTR { continue }
            return nil
        }
        #endif
    }

    private func decodeUTF8Char(firstByte: UInt8) -> Character? {
        if firstByte < 0x80 {
            return Character(UnicodeScalar(firstByte))
        }
        let expectedLen: Int
        if (firstByte & 0xE0) == 0xC0 { expectedLen = 2 }
        else if (firstByte & 0xF0) == 0xE0 { expectedLen = 3 }
        else if (firstByte & 0xF8) == 0xF0 { expectedLen = 4 }
        else { return nil }

        var bytes = [firstByte]
        bytes.reserveCapacity(expectedLen)
        for _ in 1..<expectedLen {
            guard let next = readByte(timeoutMs: 50) else { return nil }
            bytes.append(next)
        }
        let str = String(decoding: bytes, as: UTF8.self)
        return str.first
    }

    private func visibleLength(_ s: String) -> Int {
        var count = 0
        var inEscape = false
        for ch in s {
            if inEscape {
                if ch == "m" { inEscape = false }
                continue
            }
            if ch == "\u{1B}" {
                inEscape = true
                continue
            }
            count += 1
        }
        return count
    }

    private func terminalWidth() -> Int {
        #if os(Windows)
        return 80
        #else
        var ws = winsize()
        #if canImport(Musl)
        let req = Int32(TIOCGWINSZ)
        #else
        let req = UInt(TIOCGWINSZ)
        #endif
        if ioctl(STDOUT_FILENO, req, &ws) == 0 && ws.ws_col > 0 {
            return Int(ws.ws_col)
        }
        return 80
        #endif
    }

    private func writeOut(_ s: String) {
        let data = Data(s.utf8)
        #if os(Windows)
        FileHandle.standardOutput.write(data)
        #else
        data.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return }
            var remaining = raw.count
            var offset = 0
            while remaining > 0 {
                let n = write(STDOUT_FILENO, base.advanced(by: offset), remaining)
                if n > 0 {
                    offset += n
                    remaining -= n
                } else if n < 0 && errno == EINTR {
                    continue
                } else {
                    break
                }
            }
        }
        #endif
    }
}
