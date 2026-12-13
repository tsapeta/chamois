import AppKit
import Foundation

enum CodeLanguage {
    case typeScript
    case c11
}

/// Fast regex-based syntax highlighter for the Studio TypeScript editor and C11 AOT viewer.
enum SyntaxHighlighter {
    private static let baseColor = NSColor(red: 0.890, green: 0.918, blue: 0.957, alpha: 1.0)    // #E3EAF4
    private static let keywordColor = NSColor(red: 0.753, green: 0.518, blue: 0.988, alpha: 1.0) // #C084FC
    private static let typeColor = NSColor(red: 0.220, green: 0.741, blue: 0.973, alpha: 1.0)    // #38BDF8
    private static let numberColor = NSColor(red: 0.984, green: 0.749, blue: 0.141, alpha: 1.0)  // #FBBF24
    private static let stringColor = NSColor(red: 0.204, green: 0.827, blue: 0.600, alpha: 1.0)  // #34D399
    private static let commentColor = NSColor(red: 0.420, green: 0.486, blue: 0.580, alpha: 1.0) // #6B7C94
    private static let fnColor = NSColor(red: 0.961, green: 0.620, blue: 0.043, alpha: 1.0)      // #F59E0B
    private static let preprocColor = NSColor(red: 0.984, green: 0.443, blue: 0.522, alpha: 1.0) // #FB7185

    private static let tsRules: [(NSRegularExpression, NSColor)] = compileRules([
        (#"\b\d+(?:\.\d+)?\b"#, numberColor),
        (#"\b([A-Za-z_]\w*)(?=\s*\()"#, fnColor),
        (#"\b(?:function|const|let|var|for|while|do|if|else|return|break|continue|switch|case|default|new|typeof|true|false|null|undefined|export|import|from|interface|type)\b"#, keywordColor),
        (#"\b(?:number|string|boolean|void|any|Uint8Array|Uint8ClampedArray|Int8Array|Int16Array|Uint16Array|Int32Array|Uint32Array|Float32Array|Float64Array|ArrayBuffer|Math)\b"#, typeColor),
        (#"\"(?:\\.|[^\"\\\n])*\"|'(?:\\.|[^'\\\n])*'"#, stringColor),
        (#"/\*[\s\S]*?\*/"#, commentColor),
        (#"//[^\n]*"#, commentColor),
    ])

    private static let cRules: [(NSRegularExpression, NSColor)] = compileRules([
        (#"\b(?:0x[0-9a-fA-F]+|\d+(?:\.\d+)?)[uUlLfF]*\b"#, numberColor),
        (#"\b(?:static|const|inline|for|if|else|while|do|return|goto|switch|case|default|break|continue|sizeof|struct|typedef|void|NULL|__restrict|__builtin_expect)\b"#, keywordColor),
        (#"\b(?:uint8_t|int8_t|uint16_t|int16_t|uint32_t|int32_t|uint64_t|int64_t|size_t|uintptr_t|double|float|int|ChVmState|ChCallFrame|ChFuncMeta|ChPic4|ChCellHeader|ChTypedArrayCell|ChArrayBufferCell|ChAotFn|ChAotModule)\b"#, typeColor),
        (#"^\s*#\s*(?:include|define|undef|if|ifdef|ifndef|endif|pragma)\b[^\n]*"#, preprocColor),
        (#"\"(?:\\.|[^\"\\\n])*\""#, stringColor),
        (#"/\*[\s\S]*?\*/"#, commentColor),
        (#"//[^\n]*"#, commentColor),
    ])

    private static func compileRules(_ specs: [(String, NSColor)]) -> [(NSRegularExpression, NSColor)] {
        specs.compactMap { pattern, color in
            guard let regex = try? NSRegularExpression(pattern: pattern, options: [.anchorsMatchLines]) else {
                return nil
            }
            return (regex, color)
        }
    }

    static func apply(to textStorage: NSTextStorage, language: CodeLanguage, font: NSFont) {
        let str = textStorage.string
        let fullRange = NSRange(location: 0, length: (str as NSString).length)
        guard fullRange.length > 0 else { return }

        let paragraph = NSMutableParagraphStyle()
        paragraph.lineSpacing = 2.0

        textStorage.beginEditing()
        textStorage.setAttributes([
            .font: font,
            .foregroundColor: baseColor,
            .paragraphStyle: paragraph
        ], range: fullRange)

        let rules = (language == .typeScript) ? tsRules : cRules
        for (regex, color) in rules {
            regex.enumerateMatches(in: str, options: [], range: fullRange) { match, _, _ in
                guard let match else { return }
                let targetRange = match.numberOfRanges > 1 ? match.range(at: 1) : match.range
                if targetRange.location != NSNotFound && targetRange.length > 0 {
                    textStorage.addAttribute(.foregroundColor, value: color, range: targetRange)
                }
            }
        }
        textStorage.endEditing()
    }
}

/// Flipped monospaced line-number gutter paired cleanly with a TextKit 1 `NSTextView`.
final class LineNumberGutterView: NSView {
    private weak var textView: NSTextView?
    private weak var scrollView: NSScrollView?
    private let gutterBg = NSColor(red: 0.039, green: 0.051, blue: 0.078, alpha: 1.0)      // #0A0D14
    private let dividerColor = NSColor(red: 0.118, green: 0.145, blue: 0.200, alpha: 1.0)  // #1E2533
    private let numberColor = NSColor(red: 0.345, green: 0.408, blue: 0.502, alpha: 1.0)   // #586880
    private let numberFont = NSFont.monospacedDigitSystemFont(ofSize: 10.5, weight: .regular)

    override var isFlipped: Bool { true }

    init(scrollView: NSScrollView, textView: NSTextView) {
        self.scrollView = scrollView
        self.textView = textView
        super.init(frame: .zero)
        wantsLayer = true
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(invalidateGutter),
            name: NSText.didChangeNotification,
            object: textView
        )
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(invalidateGutter),
            name: NSView.boundsDidChangeNotification,
            object: scrollView.contentView
        )
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(invalidateGutter),
            name: NSView.frameDidChangeNotification,
            object: textView
        )
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    deinit {
        NotificationCenter.default.removeObserver(self)
    }

    @objc func invalidateGutter() {
        needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        gutterBg.setFill()
        dirtyRect.fill()

        dividerColor.setFill()
        NSRect(x: bounds.maxX - 1.0, y: dirtyRect.minY, width: 1.0, height: dirtyRect.height).fill()

        guard let textView,
              let layoutManager = textView.layoutManager,
              let textContainer = textView.textContainer else {
            return
        }

        let visibleRect = scrollView?.contentView.bounds ?? textView.visibleRect
        let textInset = textView.textContainerInset
        let str = textView.string as NSString
        let totalLen = str.length

        let attrs: [NSAttributedString.Key: Any] = [
            .font: numberFont,
            .foregroundColor: numberColor
        ]

        let glyphRange = layoutManager.glyphRange(forBoundingRect: visibleRect, in: textContainer)
        let firstCharIdx = layoutManager.characterIndexForGlyph(at: glyphRange.location)
        var lineNumber = 1
        var scanIdx = 0
        while scanIdx < firstCharIdx {
            let lineRange = str.lineRange(for: NSRange(location: scanIdx, length: 0))
            if NSMaxRange(lineRange) <= firstCharIdx {
                lineNumber += 1
            }
            let next = NSMaxRange(lineRange)
            if next <= scanIdx { break }
            scanIdx = next
        }

        var charIdx = firstCharIdx
        let maxVisibleChar = NSMaxRange(layoutManager.characterRange(forGlyphRange: glyphRange, actualGlyphRange: nil))

        while charIdx < maxVisibleChar || (totalLen == 0 && charIdx == 0) {
            let lineRange = str.lineRange(for: NSRange(location: min(charIdx, totalLen), length: 0))
            let glyphIdx = layoutManager.glyphIndexForCharacter(at: lineRange.location)
            var lineRect = layoutManager.lineFragmentRect(forGlyphAt: glyphIdx, effectiveRange: nil)
            lineRect.origin.y += textInset.height - visibleRect.origin.y

            let label = "\(lineNumber)" as NSString
            let labelSize = label.size(withAttributes: attrs)
            let drawPoint = NSPoint(
                x: bounds.width - labelSize.width - 9.0,
                y: lineRect.origin.y + (lineRect.height - labelSize.height) * 0.5
            )
            label.draw(at: drawPoint, withAttributes: attrs)

            lineNumber += 1
            let next = NSMaxRange(lineRange)
            if next <= charIdx || totalLen == 0 { break }
            charIdx = next
        }
    }
}

/// Self-contained editor container holding the line-number gutter + TextKit 1 scroll view.
final class CodeEditorContainerView: NSView {
    let scrollView: NSScrollView
    let textView: StudioCodeTextView
    let gutterView: LineNumberGutterView

    init(backgroundColor: NSColor, isEditable: Bool, font: NSFont) {
        let storage = NSTextStorage()
        let layoutManager = NSLayoutManager()
        storage.addLayoutManager(layoutManager)
        let container = NSTextContainer(size: NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude))
        container.widthTracksTextView = false
        layoutManager.addTextContainer(container)

        let tv = StudioCodeTextView(frame: NSRect(x: 0, y: 0, width: 600, height: 600), textContainer: container)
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
        tv.backgroundColor = backgroundColor
        tv.insertionPointColor = NSColor(red: 0.961, green: 0.620, blue: 0.043, alpha: 1.0)
        tv.textContainerInset = NSSize(width: 8, height: 10)
        tv.isHorizontallyResizable = true
        tv.isVerticallyResizable = true
        tv.minSize = NSSize(width: 0, height: 0)
        tv.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        tv.autoresizingMask = [.width]

        let sv = NSScrollView()
        sv.hasVerticalScroller = true
        sv.hasHorizontalScroller = true
        sv.autohidesScrollers = true
        sv.drawsBackground = true
        sv.backgroundColor = backgroundColor
        sv.borderType = .noBorder
        sv.documentView = tv
        sv.contentView.postsBoundsChangedNotifications = true

        let gv = LineNumberGutterView(scrollView: sv, textView: tv)

        self.scrollView = sv
        self.textView = tv
        self.gutterView = gv
        super.init(frame: .zero)

        wantsLayer = true
        clipsToBounds = true
        gv.translatesAutoresizingMaskIntoConstraints = false
        sv.translatesAutoresizingMaskIntoConstraints = false
        addSubview(gv)
        addSubview(sv)

        NSLayoutConstraint.activate([
            gv.leadingAnchor.constraint(equalTo: leadingAnchor),
            gv.topAnchor.constraint(equalTo: topAnchor),
            gv.bottomAnchor.constraint(equalTo: bottomAnchor),
            gv.widthAnchor.constraint(equalToConstant: 40),

            sv.leadingAnchor.constraint(equalTo: gv.trailingAnchor),
            sv.trailingAnchor.constraint(equalTo: trailingAnchor),
            sv.topAnchor.constraint(equalTo: topAnchor),
            sv.bottomAnchor.constraint(equalTo: bottomAnchor),
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }
}

final class StudioCodeTextView: NSTextView {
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
