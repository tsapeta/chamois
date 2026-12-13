import AppKit
import SwiftUI

/// Syntax-highlighted TSX / JS editor with a TextKit 1 line-number gutter.
enum TSXSyntaxHighlighter {
    private static let baseColor = NSColor(red: 0.890, green: 0.918, blue: 0.957, alpha: 1.0)
    private static let keywordColor = NSColor(red: 0.753, green: 0.518, blue: 0.988, alpha: 1.0)
    private static let tagColor = NSColor(red: 0.220, green: 0.741, blue: 0.973, alpha: 1.0)
    private static let attrColor = NSColor(red: 0.651, green: 0.890, blue: 0.631, alpha: 1.0)
    private static let numberColor = NSColor(red: 0.984, green: 0.749, blue: 0.141, alpha: 1.0)
    private static let stringColor = NSColor(red: 0.204, green: 0.827, blue: 0.600, alpha: 1.0)
    private static let commentColor = NSColor(red: 0.420, green: 0.486, blue: 0.580, alpha: 1.0)
    private static let fnColor = NSColor(red: 0.961, green: 0.620, blue: 0.043, alpha: 1.0)

    private static let rules: [(NSRegularExpression, NSColor)] = [
        (#"\b\d+(?:\.\d+)?\b"#, numberColor),
        (#"\b([A-Za-z_]\w*)(?=\s*\()"#, fnColor),
        (#"\b([A-Za-z_]\w*)(?=\s*=)"#, attrColor),
        (#"\b(?:function|const|let|var|for|while|if|else|return|interface|type|true|false|null|undefined|new|typeof)\b"#, keywordColor),
        (#"</?([A-Z][A-Za-z0-9_]*)\b"#, tagColor),
        (#"\b(?:string|number|boolean|void|any)\b"#, tagColor),
        (#"\"(?:\\.|[^\"\\\n])*\"|'(?:\\.|[^'\\\n])*'"#, stringColor),
        (#"/\*[\s\S]*?\*/"#, commentColor),
        (#"//[^\n]*"#, commentColor),
    ].compactMap { pattern, color in
        guard let r = try? NSRegularExpression(pattern: pattern, options: [.anchorsMatchLines]) else { return nil }
        return (r, color)
    }

    static func apply(to storage: NSTextStorage, font: NSFont) {
        let str = storage.string
        let full = NSRange(location: 0, length: (str as NSString).length)
        guard full.length > 0 else { return }

        let para = NSMutableParagraphStyle()
        para.lineSpacing = 2.0

        storage.beginEditing()
        storage.setAttributes([
            .font: font,
            .foregroundColor: baseColor,
            .paragraphStyle: para
        ], range: full)

        for (regex, color) in rules {
            regex.enumerateMatches(in: str, options: [], range: full) { match, _, _ in
                guard let match else { return }
                let rng = match.numberOfRanges > 1 ? match.range(at: 1) : match.range
                if rng.location != NSNotFound && rng.length > 0 {
                    storage.addAttribute(.foregroundColor, value: color, range: rng)
                }
            }
        }
        storage.endEditing()
    }
}

final class TSXLineGutterView: NSView {
    private weak var textView: NSTextView?
    private weak var scrollView: NSScrollView?
    private let bg = NSColor(red: 0.039, green: 0.051, blue: 0.078, alpha: 1.0)
    private let divider = NSColor(red: 0.118, green: 0.145, blue: 0.200, alpha: 1.0)
    private let numColor = NSColor(red: 0.345, green: 0.408, blue: 0.502, alpha: 1.0)
    private let numFont = NSFont.monospacedDigitSystemFont(ofSize: 10.5, weight: .regular)

    override var isFlipped: Bool { true }

    init(scrollView: NSScrollView, textView: NSTextView) {
        self.scrollView = scrollView
        self.textView = textView
        super.init(frame: .zero)
        wantsLayer = true
        NotificationCenter.default.addObserver(self, selector: #selector(redraw), name: NSText.didChangeNotification, object: textView)
        NotificationCenter.default.addObserver(self, selector: #selector(redraw), name: NSView.boundsDidChangeNotification, object: scrollView.contentView)
        NotificationCenter.default.addObserver(self, selector: #selector(redraw), name: NSView.frameDidChangeNotification, object: textView)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    deinit { NotificationCenter.default.removeObserver(self) }

    @objc func redraw() { needsDisplay = true }

    override func draw(_ dirtyRect: NSRect) {
        bg.setFill()
        dirtyRect.fill()
        divider.setFill()
        NSRect(x: bounds.maxX - 1, y: dirtyRect.minY, width: 1, height: dirtyRect.height).fill()

        guard let textView,
              let lm = textView.layoutManager,
              let tc = textView.textContainer else { return }

        let visibleRect = scrollView?.contentView.bounds ?? textView.visibleRect
        let inset = textView.textContainerInset
        let str = textView.string as NSString
        let totalLen = str.length
        let attrs: [NSAttributedString.Key: Any] = [.font: numFont, .foregroundColor: numColor]

        let glyphRange = lm.glyphRange(forBoundingRect: visibleRect, in: tc)
        let firstChar = lm.characterIndexForGlyph(at: glyphRange.location)
        var lineNum = 1
        var scan = 0
        while scan < firstChar {
            let lr = str.lineRange(for: NSRange(location: scan, length: 0))
            if NSMaxRange(lr) <= firstChar { lineNum += 1 }
            let next = NSMaxRange(lr)
            if next <= scan { break }
            scan = next
        }

        var charIdx = firstChar
        let maxChar = NSMaxRange(lm.characterRange(forGlyphRange: glyphRange, actualGlyphRange: nil))
        while charIdx < maxChar || (totalLen == 0 && charIdx == 0) {
            let lr = str.lineRange(for: NSRange(location: min(charIdx, totalLen), length: 0))
            let gIdx = lm.glyphIndexForCharacter(at: lr.location)
            var rect = lm.lineFragmentRect(forGlyphAt: gIdx, effectiveRange: nil)
            rect.origin.y += inset.height - visibleRect.origin.y

            let label = "\(lineNum)" as NSString
            let sz = label.size(withAttributes: attrs)
            label.draw(at: NSPoint(x: bounds.width - sz.width - 9, y: rect.origin.y + (rect.height - sz.height) * 0.5), withAttributes: attrs)

            lineNum += 1
            let next = NSMaxRange(lr)
            if next <= charIdx || totalLen == 0 { break }
            charIdx = next
        }
    }
}

final class TSXCodeTextView: NSTextView {
    var onRunShortcut: (() -> Void)?

    override func insertTab(_ sender: Any?) {
        insertText("  ", replacementRange: selectedRange())
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        if event.modifierFlags.contains(.command),
           event.charactersIgnoringModifiers?.lowercased() == "r" {
            onRunShortcut?()
            return true
        }
        return super.performKeyEquivalent(with: event)
    }
}

final class TSXEditorContainerView: NSView {
    let scrollView: NSScrollView
    let textView: TSXCodeTextView
    let gutter: TSXLineGutterView

    init(isEditable: Bool, font: NSFont) {
        let editorBg = NSColor(red: 0.051, green: 0.067, blue: 0.098, alpha: 1.0)
        let storage = NSTextStorage()
        let lm = NSLayoutManager()
        storage.addLayoutManager(lm)
        let tc = NSTextContainer(size: NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude))
        tc.widthTracksTextView = false
        lm.addTextContainer(tc)

        let tv = TSXCodeTextView(frame: NSRect(x: 0, y: 0, width: 600, height: 600), textContainer: tc)
        tv.isEditable = isEditable
        tv.isSelectable = true
        tv.isRichText = false
        tv.allowsUndo = isEditable
        tv.isAutomaticQuoteSubstitutionEnabled = false
        tv.isAutomaticDashSubstitutionEnabled = false
        tv.isAutomaticTextReplacementEnabled = false
        tv.isAutomaticSpellingCorrectionEnabled = false
        tv.isContinuousSpellCheckingEnabled = false
        tv.isGrammarCheckingEnabled = false
        tv.usesFindBar = true
        tv.font = font
        tv.textColor = NSColor(red: 0.89, green: 0.92, blue: 0.96, alpha: 1.0)
        tv.backgroundColor = editorBg
        tv.insertionPointColor = NSColor(red: 0.961, green: 0.620, blue: 0.043, alpha: 1.0)
        tv.textContainerInset = NSSize(width: 8, height: 10)
        tv.isHorizontallyResizable = true
        tv.isVerticallyResizable = true
        tv.minSize = .zero
        tv.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        tv.autoresizingMask = [.width]

        let sv = NSScrollView()
        sv.hasVerticalScroller = true
        sv.hasHorizontalScroller = true
        sv.autohidesScrollers = true
        sv.drawsBackground = true
        sv.backgroundColor = editorBg
        sv.borderType = .noBorder
        sv.documentView = tv
        sv.contentView.postsBoundsChangedNotifications = true

        let g = TSXLineGutterView(scrollView: sv, textView: tv)

        self.scrollView = sv
        self.textView = tv
        self.gutter = g
        super.init(frame: .zero)

        wantsLayer = true
        clipsToBounds = true
        g.translatesAutoresizingMaskIntoConstraints = false
        sv.translatesAutoresizingMaskIntoConstraints = false
        addSubview(g)
        addSubview(sv)

        NSLayoutConstraint.activate([
            g.leadingAnchor.constraint(equalTo: leadingAnchor),
            g.topAnchor.constraint(equalTo: topAnchor),
            g.bottomAnchor.constraint(equalTo: bottomAnchor),
            g.widthAnchor.constraint(equalToConstant: 40),

            sv.leadingAnchor.constraint(equalTo: g.trailingAnchor),
            sv.trailingAnchor.constraint(equalTo: trailingAnchor),
            sv.topAnchor.constraint(equalTo: topAnchor),
            sv.bottomAnchor.constraint(equalTo: bottomAnchor),
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }
}

struct TSXCodeEditorView: NSViewRepresentable {
    @Binding var text: String
    var isEditable: Bool = true
    var onRunShortcut: (() -> Void)? = nil

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeNSView(context: Context) -> TSXEditorContainerView {
        let font = NSFont.monospacedSystemFont(ofSize: 12.0, weight: .regular)
        let container = TSXEditorContainerView(isEditable: isEditable, font: font)
        container.textView.onRunShortcut = onRunShortcut
        container.textView.delegate = context.coordinator
        container.textView.string = text
        if let storage = container.textView.textStorage {
            TSXSyntaxHighlighter.apply(to: storage, font: font)
        }
        context.coordinator.gutter = container.gutter
        context.coordinator.font = font
        return container
    }

    func updateNSView(_ nsView: TSXEditorContainerView, context: Context) {
        nsView.textView.onRunShortcut = onRunShortcut
        if nsView.textView.string != text {
            let sel = nsView.textView.selectedRanges
            context.coordinator.programmatic = true
            nsView.textView.string = text
            if let storage = nsView.textView.textStorage {
                TSXSyntaxHighlighter.apply(to: storage, font: context.coordinator.font)
            }
            let maxLen = (text as NSString).length
            nsView.textView.selectedRanges = sel.map { v in
                let r = v.rangeValue
                let loc = min(r.location, maxLen)
                return NSValue(range: NSRange(location: loc, length: min(r.length, maxLen - loc)))
            }
            context.coordinator.programmatic = false
            context.coordinator.gutter?.redraw()
        }
    }

    final class Coordinator: NSObject, NSTextViewDelegate {
        var parent: TSXCodeEditorView
        var gutter: TSXLineGutterView?
        var font = NSFont.monospacedSystemFont(ofSize: 12.0, weight: .regular)
        var programmatic = false

        init(_ parent: TSXCodeEditorView) { self.parent = parent }

        func textDidChange(_ notification: Notification) {
            guard !programmatic, let tv = notification.object as? NSTextView else { return }
            if parent.text != tv.string { parent.text = tv.string }
            if let storage = tv.textStorage {
                let sel = tv.selectedRanges
                TSXSyntaxHighlighter.apply(to: storage, font: font)
                tv.selectedRanges = sel
            }
            gutter?.redraw()
        }
    }
}
