import Foundation
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#elseif canImport(Musl)
import Musl
#elseif canImport(Android)
import Android
#endif

enum REPLReadResult {
    case line(String)
    case interrupted
    case eof
}

enum REPLCompletionKind: String {
    case function = "fn"
    case `class` = "cls"
    case property = "prop"
    case getter = "get"
    case variable = "var"
    case keyword = "kw"
    case command = "cmd"
    case snapshot = "snap"
    case file = "file"

    var ansiColor: String {
        switch self {
        case .function: return "94"   // bright blue
        case .class:    return "33"   // amber
        case .property: return "36"   // cyan
        case .getter:   return "35"   // magenta
        case .variable: return "37"   // light gray
        case .keyword:  return "35"   // magenta
        case .command:  return "1;91" // bold bright red
        case .snapshot: return "32"   // green
        case .file:     return "32"   // green
        }
    }
}

struct REPLCommandSpec {
    let name: String
    let takesArg: Bool
    let optionalArg: Bool
    let summary: String
}

struct REPLCompletionItem {
    let text: String
    let kind: REPLCompletionKind
    let detail: String?
    let takesArg: Bool
    let optionalArg: Bool

    init(
        text: String,
        kind: REPLCompletionKind,
        detail: String?,
        takesArg: Bool = false,
        optionalArg: Bool = false
    ) {
        self.text = text
        self.kind = kind
        self.detail = detail
        self.takesArg = takesArg
        self.optionalArg = optionalArg
    }
}

struct REPLCompletionResult {
    /// Character offset in the full buffer where replacement begins.
    let replaceStart: Int
    /// Sorted candidate completion items.
    let items: [REPLCompletionItem]
}

struct REPLEditorCallbacks {
    /// Returns `true` when `text` is a REPL slash/dot command that should submit on Enter.
    var isCommand: (_ text: String) -> Bool = { _ in false }
    /// Returns `true` when pressing Enter should submit `text`, or `false` to insert a newline.
    var isComplete: (_ text: String) -> Bool = { _ in true }
    /// Returns one ANSI-highlighted line per logical line in `text`.
    var highlight: (_ text: String, _ cursor: Int) -> [String] = { text, _ in
        text.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
    }
    /// Computes Tab and `/` command-palette completions at `cursor`.
    var complete: (_ text: String, _ cursor: Int) -> REPLCompletionResult = { _, cursor in
        REPLCompletionResult(replaceStart: cursor, items: [])
    }
    /// Optional single-line live DevTools-style evaluation preview for `text`.
    var preview: (_ text: String, _ maxWidth: Int) -> String? = { _, _ in nil }
    /// Compact transient header lines rendered right above the active prompt (erased on submit).
    var headerLines: (_ maxWidth: Int) -> [String] = { _ in [] }
}

/// Zero-dependency raw-mode inline terminal editor with true multi-line editing,
/// live syntax highlighting, Fish-style ghost autosuggestions, instant `/` command
/// palette, interactive Tab completion popups, Ctrl+R reverse history search,
/// live preview, and a transient top header bar.
final class REPLEditor {
    private let historyPath: String
    private let maxHistoryEntries: Int
    private var history: [String] = []
    private var pinnedHeaderRows: Int = 0
    private var pinnedTerminalCols: Int = 0
    private var pinnedTerminalRows: Int = 0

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
        let encoded = history.map {
            $0.replacingOccurrences(of: "\\", with: "\\\\")
                .replacingOccurrences(of: "\n", with: "\\n")
        }
        let content = encoded.joined(separator: "\n") + (encoded.isEmpty ? "" : "\n")
        #if os(Windows)
        try? content.write(toFile: historyPath, atomically: false, encoding: .utf8)
        #else
        try? content.write(toFile: historyPath, atomically: true, encoding: .utf8)
        #endif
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

    /// Pins a header block (`lines.count` rows) at the top of the terminal using DECSTBM
    /// so all prompts and evaluation outputs scroll underneath it.
    func beginPinnedHeader(_ lines: [String]) {
        guard isInteractive, !lines.isEmpty else { return }
        let (cols, rows) = terminalSize()
        guard rows >= lines.count + 4 else { return }
        pinnedHeaderRows = lines.count
        pinnedTerminalCols = cols
        pinnedTerminalRows = rows
        var out = "\u{1B}[?2026h\u{1B}[?25l\u{1B}[2J\u{1B}[H"
        for (idx, line) in lines.enumerated() {
            out += "\u{1B}[\(idx + 1);1H\u{1B}[2K\(clipANSI(line, maxCols: cols))"
        }
        let bodyTop = lines.count + 1
        out += "\u{1B}[\(bodyTop);\(rows)r"
        out += "\u{1B}[\(bodyTop);1H\u{1B}[?25h\u{1B}[?2026l"
        writeOut(out)
    }

    /// Updates the pinned top header in place without moving the cursor in the scrolling area.
    func updatePinnedHeader(_ lines: [String]) {
        guard isInteractive, pinnedHeaderRows > 0, !lines.isEmpty else { return }
        let (cols, rows) = terminalSize()
        var out = "\u{1B}[?2026h\u{1B}[?25l\u{1B}7"
        pinnedTerminalCols = cols
        if rows != pinnedTerminalRows && rows >= lines.count + 4 {
            pinnedTerminalRows = rows
            let bodyTop = lines.count + 1
            out += "\u{1B}[\(bodyTop);\(rows)r"
        }
        for (idx, line) in lines.enumerated() {
            out += "\u{1B}[\(idx + 1);1H\u{1B}[2K\(clipANSI(line, maxCols: cols))"
        }
        out += "\u{1B}8\u{1B}[?25h\u{1B}[?2026l"
        writeOut(out)
    }

    /// Restores the full-screen scroll region on REPL exit while keeping the cursor below the last output.
    func endPinnedHeader() {
        guard isInteractive, pinnedHeaderRows > 0 else { return }
        pinnedHeaderRows = 0
        pinnedTerminalCols = 0
        pinnedTerminalRows = 0
        writeOut("\u{1B}[?2026h\u{1B}7\u{1B}[r\u{1B}8\u{1B}[?25h\u{1B}[?2026l")
    }

    /// Reads one (possibly multi-line) input entry in non-interactive or rich interactive mode.
    func readInput(
        prompt: String,
        continuationPrompt: String,
        callbacks: REPLEditorCallbacks
    ) -> REPLReadResult {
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

        // Enable bracketed paste so pasted multi-line blocks land intact in the editor.
        writeOut("\u{1B}[?2004h")
        defer {
            writeOut("\u{1B}[?2004l\u{1B}[?25h")
            var restore = origTerm
            _ = tcsetattr(STDIN_FILENO, TCSAFLUSH, &restore)
        }

        var buffer: [Character] = []
        var cursor = 0
        var preferredCol: Int? = nil
        var historyIndex = history.count
        var savedDraft: [Character] = []

        // Interactive Tab completion popup state
        var popupItems: [REPLCompletionItem] = []
        var popupReplaceStart = 0
        var popupIndex = 0
        var popupActive = false

        // Interactive Ctrl+R reverse history search state
        var searchActive = false
        var searchQuery: [Character] = []
        var searchMatches: [Int] = []
        var searchMatchPos = 0
        var searchSavedBuffer: [Character] = []
        var searchSavedCursor = 0

        // Live preview cache (avoid re-evaluating if buffer text didn't change)
        var lastPreviewSource = ""
        var cachedPreview: String? = nil

        // 1-byte pushback for bare Escape followed immediately by another key
        var pushedBackByte: UInt8? = nil

        func nextByte() -> UInt8? {
            if let b = pushedBackByte {
                pushedBackByte = nil
                return b
            }
            return readByte()
        }

        // Cursor accounting across redraws
        var prevCursorRow = 0
        let promptWidth = visibleLength(prompt)
        let contWidth = visibleLength(continuationPrompt)

        func closePopup() {
            popupActive = false
            popupItems.removeAll()
            popupIndex = 0
        }

        func refreshSearchMatches() {
            let q = String(searchQuery).lowercased()
            searchMatches.removeAll()
            if q.isEmpty {
                searchMatches = Array((0..<history.count).reversed())
            } else {
                for idx in stride(from: history.count - 1, through: 0, by: -1) {
                    if history[idx].lowercased().contains(q) {
                        searchMatches.append(idx)
                    }
                }
            }
            if searchMatchPos >= searchMatches.count {
                searchMatchPos = max(0, searchMatches.count - 1)
            }
        }

        func computeGhostSuggestion() -> String? {
            guard !popupActive, !searchActive, !buffer.isEmpty, cursor == buffer.count else {
                return nil
            }
            let current = String(buffer)
            // 1. Most recent history entry starting with the current buffer
            for entry in history.reversed() {
                if entry.count > current.count && entry.hasPrefix(current) {
                    let suffix = String(entry.dropFirst(current.count))
                    // Keep ghost suggestion to the first line so inline layout stays clean
                    if let nl = suffix.firstIndex(of: "\n") {
                        let first = String(suffix[..<nl])
                        return first.isEmpty ? nil : first
                    }
                    return suffix
                }
            }
            // 2. Fallback to top completion when typing a dot-command or member chain
            if !current.contains("\n") && (current.hasPrefix(".") || current.contains(".")) {
                let res = callbacks.complete(current, cursor)
                if let first = res.items.first, res.replaceStart <= cursor {
                    let typed = String(buffer[res.replaceStart..<cursor])
                    if first.text.count > typed.count && first.text.hasPrefix(typed) {
                        return String(first.text.dropFirst(typed.count))
                    }
                }
            }
            return nil
        }

        func refreshPopupForCurrentBuffer() {
            guard popupActive else { return }
            let res = callbacks.complete(String(buffer), cursor)
            if res.items.isEmpty {
                closePopup()
            } else {
                popupItems = res.items
                popupReplaceStart = res.replaceStart
                popupIndex = min(popupIndex, popupItems.count - 1)
            }
        }

        func applyPopupItem(_ item: REPLCompletionItem, forSubmit: Bool = false) -> Bool {
            let start = min(max(0, popupReplaceStart), cursor)
            let typed = String(buffer[start..<cursor])
            let shouldSubmit = forSubmit
                && item.kind == .command
                && (!item.takesArg || (item.optionalArg && typed == item.text))
            var replacement = Array(item.text)
            if item.kind == .command && item.takesArg && !shouldSubmit {
                if cursor >= buffer.count || buffer[cursor] != " " {
                    replacement.append(" ")
                }
            }
            buffer.replaceSubrange(start..<cursor, with: replacement)
            cursor = start + replacement.count
            preferredCol = nil
            closePopup()
            return shouldSubmit
        }

        func computeLineLayout(
            _ chars: [Character]
        ) -> (lines: [[Character]], lineStarts: [Int], curLine: Int, curCol: Int) {
            var lines: [[Character]] = []
            var starts: [Int] = [0]
            var cur: [Character] = []
            for (idx, ch) in chars.enumerated() {
                if ch == "\n" {
                    lines.append(cur)
                    cur = []
                    starts.append(idx + 1)
                } else {
                    cur.append(ch)
                }
            }
            lines.append(cur)

            var curLine = lines.count - 1
            for i in 0..<lines.count {
                let start = starts[i]
                let end = start + lines[i].count
                if cursor >= start && cursor <= end {
                    curLine = i
                    break
                }
            }
            let curCol = cursor - starts[curLine]
            return (lines, starts, curLine, curCol)
        }

        func render(finalizing: Bool = false, finalSuffix: String = "") {
            let (cols, termRows) = terminalSize()
            let text = String(buffer)
            let layout = computeLineLayout(buffer)
            let highlighted = callbacks.highlight(text, finalizing ? -1 : cursor)
            let ghost = finalizing ? nil : computeGhostSuggestion()

            // Recompute live preview only when text changes and not finalizing/searching
            if !finalizing && !searchActive {
                if text != lastPreviewSource {
                    lastPreviewSource = text
                    cachedPreview = callbacks.preview(text, max(20, cols - 6))
                }
            }

            if !finalizing && pinnedHeaderRows > 0 && (cols != pinnedTerminalCols || termRows != pinnedTerminalRows) {
                updatePinnedHeader(callbacks.headerLines(cols))
            }

            let topLines: [String] = (finalizing || pinnedHeaderRows > 0)
                ? []
                : callbacks.headerLines(cols - 1).map { clipANSI($0, maxCols: cols - 1) }

            var frameRows: [String] = []
            var visualRowCounts: [Int] = []
            var cursorVisualRow = topLines.count
            var cursorVisualCol = 0
            var runningRow = topLines.count

            for lineIdx in 0..<layout.lines.count {
                let pfx = (lineIdx == 0) ? prompt : continuationPrompt
                let pfxW = (lineIdx == 0) ? promptWidth : contWidth
                let styledBody = (lineIdx < highlighted.count) ? highlighted[lineIdx] : String(layout.lines[lineIdx])
                let isLastLine = (lineIdx == layout.lines.count - 1)
                let ghostStr = (isLastLine ? ghost : nil) ?? ""
                let ghostStyled = ghostStr.isEmpty ? "" : (useColor ? "\u{1B}[90m\(ghostStr)\u{1B}[0m" : ghostStr)
                let tailSuffix = (finalizing && isLastLine && !finalSuffix.isEmpty)
                    ? (useColor ? "\u{1B}[90m\(finalSuffix)\u{1B}[0m" : finalSuffix)
                    : ""

                let fullLine = pfx + styledBody + ghostStyled + tailSuffix
                let plainW = pfxW + layout.lines[lineIdx].count + ghostStr.count
                let rowsForLine = plainW == 0 ? 1 : ((plainW - 1) / cols) + 1

                if lineIdx == layout.curLine {
                    let absCol = pfxW + layout.curCol
                    if absCol == plainW && plainW > 0 && (plainW % cols) == 0 {
                        // Cursor sits right at the right edge of a full row; clamp cleanly to last col
                        // unless we add an extra row below.
                        cursorVisualRow = runningRow + rowsForLine - 1
                        cursorVisualCol = cols - 1
                    } else {
                        cursorVisualRow = runningRow + (absCol / cols)
                        cursorVisualCol = absCol % cols
                    }
                }

                frameRows.append(fullLine)
                visualRowCounts.append(rowsForLine)
                runningRow += rowsForLine
            }

            var transientLines: [String] = []
            if !finalizing {
                let usableRows = max(4, termRows - pinnedHeaderRows)
                let availExtra = max(1, usableRows - runningRow - 1)

                // 1. Live DevTools-style preview line
                if !searchActive, let preview = cachedPreview, !preview.isEmpty, availExtra >= 2 {
                    let arrow = useColor ? "\u{1B}[90m  => \u{1B}[0m" : "  => "
                    transientLines.append(clipANSI(arrow + preview, maxCols: cols - 1))
                }

                // 2. Interactive popup (Ctrl+R search OR Tab completion menu)
                if searchActive && availExtra >= 2 {
                    let qStr = String(searchQuery)
                    let countInfo = searchMatches.isEmpty ? "no matches" : "\(searchMatchPos + 1)/\(searchMatches.count)"
                    let header = useColor
                        ? "\u{1B}[1;33m  search:\u{1B}[0m \(qStr)\u{1B}[90m  (\(countInfo)  ^R older  ^S newer  Enter run  Tab edit  Esc cancel)\u{1B}[0m"
                        : "  search: \(qStr) (\(countInfo))"
                    transientLines.append(clipANSI(header, maxCols: cols - 1))

                    let maxShown = min(5, max(1, availExtra - 2))
                    if !searchMatches.isEmpty {
                        let windowStart = max(0, min(searchMatchPos - maxShown / 2, searchMatches.count - maxShown))
                        let windowEnd = min(searchMatches.count, windowStart + maxShown)
                        for mIdx in windowStart..<windowEnd {
                            let hIdx = searchMatches[mIdx]
                            let singleLine = history[hIdx]
                                .replacingOccurrences(of: "\n", with: " ; ")
                                .trimmingCharacters(in: .whitespaces)
                            let selected = (mIdx == searchMatchPos)
                            let marker = selected ? (useColor ? "\u{1B}[1;33m  > \u{1B}[0m" : "  > ") : "    "
                            let rendered = formatSearchMatch(singleLine, query: qStr, selected: selected)
                            transientLines.append(clipANSI(marker + rendered, maxCols: cols - 1))
                        }
                    }
                } else if popupActive && !popupItems.isEmpty && availExtra >= 2 {
                    let maxShown = min(8, max(1, availExtra - 1))
                    let windowStart = max(0, min(popupIndex - maxShown / 2, popupItems.count - maxShown))
                    let windowEnd = min(popupItems.count, windowStart + maxShown)
                    let nameColW = min(28, max(10, popupItems[windowStart..<windowEnd].map { $0.text.count }.max() ?? 10) + 2)

                    for idx in windowStart..<windowEnd {
                        let item = popupItems[idx]
                        let selected = (idx == popupIndex)
                        let badgeRaw = "[\(item.kind.rawValue)]".padding(toLength: 6, withPad: " ", startingAt: 0)
                        let paddedName = item.text.padding(toLength: nameColW, withPad: " ", startingAt: 0)
                        let detail = item.detail ?? ""
                        let lineStr: String
                        if useColor {
                            let marker = selected ? "\u{1B}[1;33m  > \u{1B}[0m" : "    "
                            let badge = "\u{1B}[\(item.kind.ansiColor)m\(badgeRaw)\u{1B}[0m"
                            let namePart = selected ? "\u{1B}[1;7m \(paddedName)\u{1B}[0m" : " \(paddedName)"
                            let detPart = detail.isEmpty ? "" : " \u{1B}[90m\(detail)\u{1B}[0m"
                            lineStr = marker + badge + namePart + detPart
                        } else {
                            let marker = selected ? "  > " : "    "
                            lineStr = marker + badgeRaw + " " + paddedName + (detail.isEmpty ? "" : " \(detail)")
                        }
                        transientLines.append(clipANSI(lineStr, maxCols: cols - 1))
                    }
                    if popupItems.count > maxShown {
                        let info = "    \(popupIndex + 1)/\(popupItems.count) completions (Tab/arrows cycle, Enter accept, Esc close)"
                        transientLines.append(clipANSI(useColor ? "\u{1B}[90m\(info)\u{1B}[0m" : info, maxCols: cols - 1))
                    }
                }
            }

            // Build synchronized atomic update sequence
            var out = "\u{1B}[?2026h\u{1B}[?25l"
            if prevCursorRow > 0 {
                out += "\u{1B}[\(prevCursorRow)A"
            }
            out += "\r\u{1B}[J"

            let allRows = topLines + frameRows + transientLines
            for (idx, row) in allRows.enumerated() {
                out += row
                if idx + 1 < allRows.count {
                    out += "\r\n"
                }
            }

            let totalRows = runningRow + transientLines.count
            let lastRow = max(0, totalRows - 1)

            if finalizing {
                out += "\r\n\u{1B}[?25h\u{1B}[?2026l"
                writeOut(out)
                prevCursorRow = 0
                return
            }

            let moveUp = lastRow - cursorVisualRow
            if moveUp > 0 {
                out += "\u{1B}[\(moveUp)A"
            }
            out += "\r"
            if cursorVisualCol > 0 {
                out += "\u{1B}[\(cursorVisualCol)C"
            }
            out += "\u{1B}[?25h\u{1B}[?2026l"
            writeOut(out)
            prevCursorRow = cursorVisualRow
        }

        func insertNewlineWithIndent() {
            let text = String(buffer)
            let depth = REPLHighlighter.indentDepth(in: text, upTo: cursor)
            let spaces = String(repeating: " ", count: depth * 2)
            let insertion = Array("\n" + spaces)
            buffer.insert(contentsOf: insertion, at: cursor)
            cursor += insertion.count
            preferredCol = nil
            closePopup()
        }

        func insertChar(_ ch: Character) {
            // Auto-dedent closing bracket when typed on an indent-only line
            if (ch == "}" || ch == "]" || ch == ")"), cursor >= 2 {
                let layout = computeLineLayout(buffer)
                let lineStart = layout.lineStarts[layout.curLine]
                if cursor - lineStart >= 2 && buffer[lineStart..<cursor].allSatisfy({ $0 == " " }) {
                    buffer.removeSubrange((cursor - 2)..<cursor)
                    cursor -= 2
                }
            }
            buffer.insert(ch, at: cursor)
            cursor += 1
            preferredCol = nil
            if popupActive {
                refreshPopupForCurrentBuffer()
            } else if ch == "/" && cursor == buffer.count && buffer[0..<(cursor - 1)].allSatisfy({ $0 == " " || $0 == "\t" }) {
                // Auto-open the inline `/` command palette immediately on typing `/`.
                let res = callbacks.complete(String(buffer), cursor)
                if !res.items.isEmpty {
                    popupItems = res.items
                    popupReplaceStart = res.replaceStart
                    popupIndex = 0
                    popupActive = true
                }
            }
        }

        func acceptGhostWord() -> Bool {
            guard let ghost = computeGhostSuggestion(), !ghost.isEmpty else { return false }
            let gChars = Array(ghost)
            var take = 0
            while take < gChars.count && !isWordChar(gChars[take]) { take += 1 }
            while take < gChars.count && isWordChar(gChars[take]) { take += 1 }
            if take == 0 { take = 1 }
            buffer.insert(contentsOf: gChars[0..<take], at: cursor)
            cursor += take
            preferredCol = nil
            return true
        }

        func moveCursorVertical(delta: Int) -> Bool {
            let layout = computeLineLayout(buffer)
            let targetLine = layout.curLine + delta
            guard targetLine >= 0 && targetLine < layout.lines.count else {
                return false
            }
            let col = preferredCol ?? layout.curCol
            preferredCol = col
            let clampedCol = min(col, layout.lines[targetLine].count)
            cursor = layout.lineStarts[targetLine] + clampedCol
            return true
        }

        func acceptGhostFull() -> Bool {
            guard cursor == buffer.count, let ghost = computeGhostSuggestion() else { return false }
            let chars = Array(ghost)
            buffer.append(contentsOf: chars)
            cursor = buffer.count
            preferredCol = nil
            return true
        }

        func handleCSI() {
            var seq: [UInt8] = []
            while let b = readByte(timeoutMs: 35) {
                seq.append(b)
                if b >= 0x40 && b <= 0x7E { break }
                if seq.count > 16 { break }
            }
            guard let final = seq.last else { return }
            let params = String(bytes: seq.dropLast(), encoding: .ascii) ?? ""

            switch final {
            case 0x41: // Up
                if popupActive && !popupItems.isEmpty {
                    popupIndex = (popupIndex - 1 + popupItems.count) % popupItems.count
                } else if !moveCursorVertical(delta: -1) {
                    navigateHistoryUp(buffer: &buffer, cursor: &cursor, historyIndex: &historyIndex, savedDraft: &savedDraft)
                    preferredCol = nil
                }
                render()

            case 0x42: // Down
                if popupActive && !popupItems.isEmpty {
                    popupIndex = (popupIndex + 1) % popupItems.count
                } else if !moveCursorVertical(delta: 1) {
                    navigateHistoryDown(buffer: &buffer, cursor: &cursor, historyIndex: &historyIndex, savedDraft: &savedDraft)
                    preferredCol = nil
                }
                render()

            case 0x43: // Right
                if popupActive && !popupItems.isEmpty {
                    _ = applyPopupItem(popupItems[popupIndex], forSubmit: false)
                    render()
                    return
                }
                if params == "1;3" || params == "1;5" || params == "5" {
                    if !acceptGhostWord() {
                        cursor = wordRightIndex(buffer: buffer, cursor: cursor)
                        preferredCol = nil
                    }
                } else if cursor == buffer.count {
                    _ = acceptGhostFull()
                } else if cursor < buffer.count {
                    cursor += 1
                    preferredCol = nil
                }
                render()

            case 0x44: // Left
                closePopup()
                if params == "1;3" || params == "1;5" || params == "5" {
                    cursor = wordLeftIndex(buffer: buffer, cursor: cursor)
                } else if cursor > 0 {
                    cursor -= 1
                }
                preferredCol = nil
                render()

            case 0x5A: // Shift+Tab ('Z')
                if popupActive && !popupItems.isEmpty {
                    popupIndex = (popupIndex - 1 + popupItems.count) % popupItems.count
                    render()
                }

            case 0x48: // Home
                closePopup()
                cursor = 0
                preferredCol = nil
                render()

            case 0x46: // End
                closePopup()
                if !acceptGhostFull() {
                    cursor = buffer.count
                    preferredCol = nil
                }
                render()

            case 0x75: // Kitty / CSI u keyboard protocol (e.g. Shift+Enter = `13;2u`)
                if params == "13;2" || params == "13;3" || params == "13;5" {
                    insertNewlineWithIndent()
                    render()
                }

            case 0x7E: // '~' sequences
                switch params {
                case "1", "7": // Home
                    closePopup()
                    cursor = 0
                    preferredCol = nil
                    render()
                case "4", "8": // End
                    closePopup()
                    cursor = buffer.count
                    preferredCol = nil
                    render()
                case "3": // Forward Delete
                    if cursor < buffer.count {
                        buffer.remove(at: cursor)
                        preferredCol = nil
                        refreshPopupForCurrentBuffer()
                        render()
                    }
                case "27;2;13", "27;3;13", "27;5;13": // xterm modifyOtherKeys Shift/Alt/Ctrl+Enter
                    insertNewlineWithIndent()
                    render()
                case "200": // Bracketed paste start
                    let pasted = readBracketedPaste()
                    var normalized = pasted
                        .replacingOccurrences(of: "\r\n", with: "\n")
                        .replacingOccurrences(of: "\r", with: "\n")
                    if normalized.hasSuffix("\n") {
                        normalized.removeLast()
                    }
                    let chars = Array(normalized)
                    if !chars.isEmpty {
                        closePopup()
                        buffer.insert(contentsOf: chars, at: cursor)
                        cursor += chars.count
                        preferredCol = nil
                        render()
                    }
                default:
                    break
                }

            default:
                break
            }
        }

        render()

        while true {
            guard let byte = nextByte() else {
                render(finalizing: true)
                return .eof
            }

            // Dedicated input handling when Ctrl+R reverse search is active
            if searchActive {
                switch byte {
                case 0x0D: // Enter: accept matched entry and submit
                    if !searchMatches.isEmpty {
                        let chosen = history[searchMatches[searchMatchPos]]
                        buffer = Array(chosen)
                        cursor = buffer.count
                    } else {
                        buffer = searchSavedBuffer
                        cursor = searchSavedCursor
                    }
                    searchActive = false
                    render(finalizing: true)
                    return .line(String(buffer))

                case 0x09: // Tab: load matched entry into editor without submitting
                    if !searchMatches.isEmpty {
                        buffer = Array(history[searchMatches[searchMatchPos]])
                        cursor = buffer.count
                    }
                    searchActive = false
                    preferredCol = nil
                    render()
                    continue

                case 0x12: // Ctrl+R: next older match
                    if !searchMatches.isEmpty {
                        searchMatchPos = (searchMatchPos + 1) % searchMatches.count
                    }
                    render()
                    continue

                case 0x13: // Ctrl+S: next newer match
                    if !searchMatches.isEmpty {
                        searchMatchPos = (searchMatchPos - 1 + searchMatches.count) % searchMatches.count
                    }
                    render()
                    continue

                case 0x03, 0x07: // Ctrl+C / Ctrl+G: cancel search, restore buffer
                    buffer = searchSavedBuffer
                    cursor = searchSavedCursor
                    searchActive = false
                    render()
                    continue

                case 0x7F, 0x08: // Backspace
                    if !searchQuery.isEmpty {
                        searchQuery.removeLast()
                        searchMatchPos = 0
                        refreshSearchMatches()
                    }
                    render()
                    continue

                case 0x1B: // Escape or Arrow keys
                    guard let b1 = readByte(timeoutMs: 35) else {
                        // Bare Esc: load matched entry into editor (or restore if empty)
                        if !searchMatches.isEmpty {
                            buffer = Array(history[searchMatches[searchMatchPos]])
                            cursor = buffer.count
                        } else {
                            buffer = searchSavedBuffer
                            cursor = searchSavedCursor
                        }
                        searchActive = false
                        render()
                        continue
                    }
                    if b1 == 0x5B, let b2 = readByte(timeoutMs: 35) {
                        if b2 == 0x41 && !searchMatches.isEmpty { // Up
                            searchMatchPos = (searchMatchPos - 1 + searchMatches.count) % searchMatches.count
                            render()
                        } else if b2 == 0x42 && !searchMatches.isEmpty { // Down
                            searchMatchPos = (searchMatchPos + 1) % searchMatches.count
                            render()
                        } else if b2 == 0x43 { // Right -> load into editor
                            if !searchMatches.isEmpty {
                                buffer = Array(history[searchMatches[searchMatchPos]])
                                cursor = buffer.count
                            }
                            searchActive = false
                            render()
                        }
                    }
                    continue

                default:
                    if byte >= 0x20, let ch = decodeUTF8Char(firstByte: byte) {
                        searchQuery.append(ch)
                        searchMatchPos = 0
                        refreshSearchMatches()
                        render()
                    }
                    continue
                }
            }

            switch byte {
            case 0x0D: // Enter
                if popupActive && !popupItems.isEmpty {
                    let submitNow = applyPopupItem(popupItems[popupIndex], forSubmit: true)
                    if submitNow {
                        render(finalizing: true)
                        return .line(String(buffer))
                    }
                    render()
                    continue
                }
                let text = String(buffer)
                let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
                if trimmed.isEmpty || callbacks.isCommand(text) || callbacks.isComplete(text) {
                    render(finalizing: true)
                    return .line(text)
                }
                insertNewlineWithIndent()
                render()

            case 0x0A: // Ctrl+J -> explicit multi-line newline
                insertNewlineWithIndent()
                render()

            case 0x03: // Ctrl+C
                if popupActive {
                    closePopup()
                    render()
                    continue
                }
                render(finalizing: true, finalSuffix: "^C")
                return .interrupted

            case 0x04: // Ctrl+D
                if buffer.isEmpty {
                    render(finalizing: true)
                    return .eof
                }
                if cursor < buffer.count {
                    buffer.remove(at: cursor)
                    preferredCol = nil
                    refreshPopupForCurrentBuffer()
                    render()
                }

            case 0x7F, 0x08: // Backspace
                if cursor > 0 {
                    cursor -= 1
                    buffer.remove(at: cursor)
                    preferredCol = nil
                    refreshPopupForCurrentBuffer()
                    render()
                }

            case 0x01: // Ctrl+A (start of current line, or buffer start if already there)
                let layout = computeLineLayout(buffer)
                let lineStart = layout.lineStarts[layout.curLine]
                cursor = (cursor == lineStart) ? 0 : lineStart
                preferredCol = nil
                closePopup()
                render()

            case 0x05: // Ctrl+E (accept ghost at buffer end, else end of current line / buffer)
                if cursor == buffer.count, let ghost = computeGhostSuggestion() {
                    let chars = Array(ghost)
                    buffer.append(contentsOf: chars)
                    cursor = buffer.count
                    preferredCol = nil
                    render()
                } else {
                    let layout = computeLineLayout(buffer)
                    let lineEnd = layout.lineStarts[layout.curLine] + layout.lines[layout.curLine].count
                    cursor = (cursor == lineEnd) ? buffer.count : lineEnd
                    preferredCol = nil
                    closePopup()
                    render()
                }

            case 0x02: // Ctrl+B (Left)
                if cursor > 0 {
                    cursor -= 1
                    preferredCol = nil
                    closePopup()
                    render()
                }

            case 0x06: // Ctrl+F (Right, or accept ghost at end)
                if cursor == buffer.count, let ghost = computeGhostSuggestion() {
                    let chars = Array(ghost)
                    buffer.append(contentsOf: chars)
                    cursor = buffer.count
                    preferredCol = nil
                    render()
                } else if cursor < buffer.count {
                    cursor += 1
                    preferredCol = nil
                    closePopup()
                    render()
                }

            case 0x0B: // Ctrl+K (Kill to end of current line, or join next line)
                let layout = computeLineLayout(buffer)
                let lineEnd = layout.lineStarts[layout.curLine] + layout.lines[layout.curLine].count
                if cursor < lineEnd {
                    buffer.removeSubrange(cursor..<lineEnd)
                } else if cursor < buffer.count {
                    buffer.remove(at: cursor)
                }
                preferredCol = nil
                closePopup()
                render()

            case 0x15: // Ctrl+U (Kill to start of current line)
                let layout = computeLineLayout(buffer)
                let lineStart = layout.lineStarts[layout.curLine]
                if cursor > lineStart {
                    buffer.removeSubrange(lineStart..<cursor)
                    cursor = lineStart
                } else if cursor > 0 {
                    buffer.removeSubrange(0..<cursor)
                    cursor = 0
                }
                preferredCol = nil
                closePopup()
                render()

            case 0x17: // Ctrl+W (Delete previous word)
                deleteWordLeft(buffer: &buffer, cursor: &cursor)
                preferredCol = nil
                refreshPopupForCurrentBuffer()
                render()

            case 0x0C: // Ctrl+L (Clear scrolling body, keeping pinned top header intact)
                if pinnedHeaderRows > 0 {
                    let bodyTop = pinnedHeaderRows + 1
                    writeOut("\u{1B}[\(bodyTop);1H\u{1B}[J")
                    updatePinnedHeader(callbacks.headerLines(terminalSize().cols))
                } else {
                    writeOut("\u{1B}[2J\u{1B}[H")
                }
                prevCursorRow = 0
                render()

            case 0x12: // Ctrl+R (Reverse incremental history search)
                closePopup()
                searchActive = true
                searchSavedBuffer = buffer
                searchSavedCursor = cursor
                searchQuery = []
                searchMatchPos = 0
                refreshSearchMatches()
                render()

            case 0x10: // Ctrl+P (Up)
                if popupActive && !popupItems.isEmpty {
                    popupIndex = (popupIndex - 1 + popupItems.count) % popupItems.count
                } else if !moveCursorVertical(delta: -1) {
                    navigateHistoryUp(buffer: &buffer, cursor: &cursor, historyIndex: &historyIndex, savedDraft: &savedDraft)
                    preferredCol = nil
                }
                render()

            case 0x0E: // Ctrl+N (Down)
                if popupActive && !popupItems.isEmpty {
                    popupIndex = (popupIndex + 1) % popupItems.count
                } else if !moveCursorVertical(delta: 1) {
                    navigateHistoryDown(buffer: &buffer, cursor: &cursor, historyIndex: &historyIndex, savedDraft: &savedDraft)
                    preferredCol = nil
                }
                render()

            case 0x09: // Tab
                if popupActive && !popupItems.isEmpty {
                    popupIndex = (popupIndex + 1) % popupItems.count
                    render()
                    continue
                }
                let result = callbacks.complete(String(buffer), cursor)
                if result.items.count == 1 {
                    popupReplaceStart = result.replaceStart
                    _ = applyPopupItem(result.items[0], forSubmit: false)
                    render()
                } else if result.items.count > 1 {
                    let start = min(max(0, result.replaceStart), cursor)
                    let currentPrefix = String(buffer[start..<cursor])
                    let lcp = longestCommonPrefix(result.items.map(\.text))
                    if lcp.count > currentPrefix.count {
                        let rep = Array(lcp)
                        buffer.replaceSubrange(start..<cursor, with: rep)
                        cursor = start + rep.count
                        preferredCol = nil
                        // Re-query and open popup so user sees remaining choices immediately
                        let after = callbacks.complete(String(buffer), cursor)
                        if after.items.count > 1 {
                            popupItems = after.items
                            popupReplaceStart = after.replaceStart
                            popupIndex = 0
                            popupActive = true
                        }
                    } else {
                        popupItems = result.items
                        popupReplaceStart = start
                        popupIndex = 0
                        popupActive = true
                    }
                    render()
                } else {
                    // Indent by 2 spaces if on whitespace-only prefix of a line
                    let layout = computeLineLayout(buffer)
                    let lineStart = layout.lineStarts[layout.curLine]
                    if buffer[lineStart..<cursor].allSatisfy({ $0 == " " || $0 == "\t" }) {
                        buffer.insert(contentsOf: [" ", " "], at: cursor)
                        cursor += 2
                        preferredCol = nil
                        render()
                    }
                }

            case 0x1B: // Escape / CSI / Meta sequences
                guard let b1 = readByte(timeoutMs: 35) else {
                    if popupActive {
                        closePopup()
                        render()
                    }
                    continue
                }
                if b1 == 0x5B { // CSI '['
                    handleCSI()
                } else if b1 == 0x4F { // SS3 'O' (Home/End on some terminals)
                    if let b2 = readByte(timeoutMs: 35) {
                        let layout = computeLineLayout(buffer)
                        if b2 == 0x48 {
                            cursor = layout.lineStarts[layout.curLine]
                            preferredCol = nil
                            closePopup()
                            render()
                        } else if b2 == 0x46 {
                            cursor = layout.lineStarts[layout.curLine] + layout.lines[layout.curLine].count
                            preferredCol = nil
                            closePopup()
                            render()
                        }
                    }
                } else if b1 == 0x0D || b1 == 0x0A { // Option+Enter -> explicit newline
                    insertNewlineWithIndent()
                    render()
                } else if b1 == 0x62 || b1 == 0x42 { // Meta+B (word left)
                    cursor = wordLeftIndex(buffer: buffer, cursor: cursor)
                    preferredCol = nil
                    closePopup()
                    render()
                } else if b1 == 0x66 || b1 == 0x46 { // Meta+F (word right or accept ghost word)
                    if !acceptGhostWord() {
                        cursor = wordRightIndex(buffer: buffer, cursor: cursor)
                        preferredCol = nil
                        closePopup()
                    }
                    render()
                } else if b1 == 0x7F || b1 == 0x08 { // Option+Backspace (delete word left)
                    deleteWordLeft(buffer: &buffer, cursor: &cursor)
                    preferredCol = nil
                    refreshPopupForCurrentBuffer()
                    render()
                } else {
                    // Bare Escape followed immediately by another key: handle Escape and replay b1.
                    if popupActive {
                        closePopup()
                        render()
                    }
                    pushedBackByte = b1
                }

            default:
                if byte < 0x20 { break }
                if let ch = decodeUTF8Char(firstByte: byte) {
                    insertChar(ch)
                    render()
                }
            }
        }
        #endif
    }

    private func formatSearchMatch(_ text: String, query: String, selected: Bool) -> String {
        guard useColor else { return text }
        guard !query.isEmpty,
              let range = text.range(of: query, options: .caseInsensitive) else {
            return selected ? "\u{1B}[1m\(text)\u{1B}[0m" : "\u{1B}[90m\(text)\u{1B}[0m"
        }
        let before = String(text[..<range.lowerBound])
        let hit = String(text[range])
        let after = String(text[range.upperBound...])
        let base = selected ? "\u{1B}[1m" : "\u{1B}[90m"
        return "\(base)\(before)\u{1B}[0m\u{1B}[1;4;33m\(hit)\u{1B}[0m\(base)\(after)\u{1B}[0m"
    }

    private func clipANSI(_ s: String, maxCols: Int) -> String {
        guard maxCols > 0 else { return "" }
        var out = ""
        var visible = 0
        var inEscape = false
        var sawEscape = false
        for ch in s {
            if inEscape {
                out.append(ch)
                if ch == "m" { inEscape = false }
                continue
            }
            if ch == "\u{1B}" {
                inEscape = true
                sawEscape = true
                out.append(ch)
                continue
            }
            if visible >= maxCols {
                break
            }
            out.append(ch)
            visible += 1
        }
        if sawEscape && !out.hasSuffix("\u{1B}[0m") {
            out += "\u{1B}[0m"
        }
        return out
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
        // Preserve full multi-line history entries intact!
        buffer = Array(history[historyIndex])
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
            buffer = Array(history[historyIndex])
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

    func visibleLength(_ s: String) -> Int {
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

    func terminalSize() -> (cols: Int, rows: Int) {
        // Android: Swift cannot call bionic's `ioctl`, because it is a variadic function.
        #if os(Windows) || os(Android)
        return (80, 24)
        #else
        var ws = winsize()
        #if canImport(Musl)
        let req = Int32(TIOCGWINSZ)
        #else
        let req = UInt(TIOCGWINSZ)
        #endif
        if ioctl(STDOUT_FILENO, req, &ws) == 0 {
            let cols = ws.ws_col > 0 ? Int(ws.ws_col) : 80
            let rows = ws.ws_row > 0 ? Int(ws.ws_row) : 24
            return (max(20, cols), max(8, rows))
        }
        return (80, 24)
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
