import AppKit
import QuartzCore
import SwiftUI

// MARK: - Studio Palette

private enum StudioTheme {
    static let bg = Color(red: 0.043, green: 0.055, blue: 0.078)          // #0B0E14
    static let panel = Color(red: 0.075, green: 0.094, blue: 0.137)       // #131823
    static let editorBg = NSColor(red: 0.051, green: 0.067, blue: 0.098, alpha: 1.0) // #0D1119
    static let border = Color(red: 0.137, green: 0.169, blue: 0.227)      // #232B3A
    static let amber = Color(red: 0.961, green: 0.620, blue: 0.043)       // #F59E0B
    static let emerald = Color(red: 0.063, green: 0.725, blue: 0.506)     // #10B981
    static let crimson = Color(red: 0.937, green: 0.267, blue: 0.267)     // #EF4444
    static let textPrimary = Color(red: 0.933, green: 0.949, blue: 0.969) // #EEF2F7
    static let textMuted = Color(red: 0.580, green: 0.639, blue: 0.722)   // #94A3B8
}

// MARK: - Root Studio View

struct StudioRootView: View {
    @ObservedObject var engine: StudioEngine
    @State private var displayTimer: Timer?

    var body: some View {
        VStack(spacing: 0) {
            StudioHeaderBar(engine: engine)
            Divider().overlay(StudioTheme.border)

            HSplitView {
                EditorPane(engine: engine)
                    .frame(minWidth: 420, idealWidth: 560, maxWidth: .infinity, maxHeight: .infinity)

                PreviewPane(engine: engine)
                    .frame(minWidth: 500, idealWidth: 680, maxWidth: .infinity, maxHeight: .infinity)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .background(StudioTheme.bg)
        .foregroundColor(StudioTheme.textPrimary)
        .preferredColorScheme(.dark)
        .sheet(isPresented: $engine.showCSourceSheet) {
            EmittedCSourceSheet(engine: engine)
        }
        .onAppear {
            startDisplayLoop()
        }
        .onDisappear {
            displayTimer?.invalidate()
            displayTimer = nil
        }
    }

    private func startDisplayLoop() {
        displayTimer?.invalidate()
        let timer = Timer(timeInterval: 1.0 / 120.0, repeats: true) { _ in
            Task { @MainActor in
                engine.renderTick()
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        displayTimer = timer
    }
}

// MARK: - Header Toolbar

private struct StudioHeaderBar: View {
    @ObservedObject var engine: StudioEngine

    var body: some View {
        HStack(spacing: 10) {
            // Brand
            HStack(spacing: 8) {
                ZStack {
                    RoundedRectangle(cornerRadius: 7, style: .continuous)
                        .fill(StudioTheme.amber.opacity(0.18))
                        .overlay(
                            RoundedRectangle(cornerRadius: 7, style: .continuous)
                                .stroke(StudioTheme.amber.opacity(0.55), lineWidth: 1)
                        )
                        .frame(width: 28, height: 28)
                    Image(systemName: "bolt.fill")
                        .font(.system(size: 13, weight: .bold))
                        .foregroundColor(StudioTheme.amber)
                }
                VStack(alignment: .leading, spacing: 1) {
                    Text("Chamois Studio")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundColor(StudioTheme.textPrimary)
                        .lineLimit(1)
                    Text("Zero-JIT TS + Swift Seam")
                        .font(.system(size: 10))
                        .foregroundColor(StudioTheme.textMuted)
                        .lineLimit(1)
                }
                .fixedSize()
            }

            Divider().frame(height: 22).overlay(StudioTheme.border)

            // Preset pills
            HStack(spacing: 5) {
                ForEach(StudioPresets.all) { preset in
                    let isSelected = engine.selectedPreset.id == preset.id
                    Button {
                        engine.applyPreset(preset)
                    } label: {
                        HStack(spacing: 4) {
                            Image(systemName: preset.icon)
                                .font(.system(size: 10, weight: .semibold))
                            Text(preset.name)
                                .font(.system(size: 11, weight: isSelected ? .semibold : .medium))
                                .lineLimit(1)
                        }
                        .fixedSize()
                        .padding(.horizontal, 8)
                        .padding(.vertical, 5)
                        .background(
                            RoundedRectangle(cornerRadius: 6, style: .continuous)
                                .fill(isSelected ? StudioTheme.amber.opacity(0.18) : StudioTheme.panel)
                        )
                        .overlay(
                            RoundedRectangle(cornerRadius: 6, style: .continuous)
                                .stroke(isSelected ? StudioTheme.amber.opacity(0.75) : StudioTheme.border, lineWidth: 1)
                        )
                        .foregroundColor(isSelected ? StudioTheme.amber : StudioTheme.textPrimary)
                    }
                    .buttonStyle(.plain)
                }
            }

            Spacer(minLength: 6)

            // Live speedup pill
            if let speedup = engine.speedupFactor {
                HStack(spacing: 4) {
                    Image(systemName: "flame.fill")
                        .font(.system(size: 10, weight: .bold))
                    Text(String(format: "%.1fx faster", speedup))
                        .font(.system(size: 11, weight: .bold, design: .monospaced))
                        .lineLimit(1)
                }
                .fixedSize()
                .padding(.horizontal, 8)
                .padding(.vertical, 5)
                .background(
                    Capsule().fill(StudioTheme.emerald.opacity(0.16))
                )
                .overlay(
                    Capsule().stroke(StudioTheme.emerald.opacity(0.65), lineWidth: 1)
                )
                .foregroundColor(StudioTheme.emerald)
            }

            // Interpreter <-> C11 AOT toggle
            HStack(spacing: 2) {
                modePill(title: "Interpreter", active: !engine.aotEnabled, tint: StudioTheme.amber) {
                    if engine.aotEnabled { engine.toggleAOT(false) }
                }
                modePill(title: "C11 AOT", active: engine.aotEnabled, tint: StudioTheme.emerald) {
                    if !engine.aotEnabled { engine.toggleAOT(true) }
                }
            }
            .padding(2)
            .background(RoundedRectangle(cornerRadius: 7, style: .continuous).fill(StudioTheme.panel))
            .overlay(RoundedRectangle(cornerRadius: 7, style: .continuous).stroke(StudioTheme.border, lineWidth: 1))

            // View emitted C11 button
            Button {
                engine.showCSourceSheet = true
            } label: {
                HStack(spacing: 4) {
                    Image(systemName: "doc.text.magnifyingglass")
                        .font(.system(size: 10.5))
                    Text("View C11")
                        .font(.system(size: 11, weight: .medium))
                        .lineLimit(1)
                }
                .fixedSize()
                .padding(.horizontal, 8)
                .padding(.vertical, 5)
                .background(RoundedRectangle(cornerRadius: 6, style: .continuous).fill(StudioTheme.panel))
                .overlay(RoundedRectangle(cornerRadius: 6, style: .continuous).stroke(StudioTheme.border, lineWidth: 1))
                .foregroundColor(StudioTheme.textPrimary)
            }
            .buttonStyle(.plain)
            .disabled(engine.emittedCSource.isEmpty)

            // Play / Pause
            Button {
                engine.isPlaying.toggle()
            } label: {
                Image(systemName: engine.isPlaying ? "pause.fill" : "play.fill")
                    .font(.system(size: 11, weight: .semibold))
                    .frame(width: 26, height: 25)
                    .background(RoundedRectangle(cornerRadius: 6, style: .continuous).fill(StudioTheme.panel))
                    .overlay(RoundedRectangle(cornerRadius: 6, style: .continuous).stroke(StudioTheme.border, lineWidth: 1))
                    .foregroundColor(StudioTheme.textPrimary)
            }
            .buttonStyle(.plain)
            .help(engine.isPlaying ? "Pause animation" : "Resume animation")

            // Run / Recompile (Cmd+R)
            Button {
                engine.compileCurrentSource()
            } label: {
                HStack(spacing: 4) {
                    Image(systemName: "play.circle.fill")
                        .font(.system(size: 11.5))
                    Text("Run")
                        .font(.system(size: 11, weight: .semibold))
                        .lineLimit(1)
                }
                .fixedSize()
                .padding(.horizontal, 10)
                .padding(.vertical, 5)
                .background(RoundedRectangle(cornerRadius: 6, style: .continuous).fill(StudioTheme.amber))
                .foregroundColor(.black)
            }
            .buttonStyle(.plain)
            .keyboardShortcut("r", modifiers: .command)
            .help("Compile and run TypeScript (Cmd+R)")
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 9)
        .background(StudioTheme.bg)
    }

    private func modePill(title: String, active: Bool, tint: Color, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title)
                .font(.system(size: 11, weight: active ? .semibold : .medium))
                .lineLimit(1)
                .fixedSize()
                .padding(.horizontal, 8)
                .padding(.vertical, 4)
                .background(
                    RoundedRectangle(cornerRadius: 5, style: .continuous)
                        .fill(active ? tint.opacity(0.22) : Color.clear)
                )
                .foregroundColor(active ? tint : StudioTheme.textMuted)
        }
        .buttonStyle(.plain)
    }
}

// MARK: - Left Pane: TypeScript Editor

private struct EditorPane: View {
    @ObservedObject var engine: StudioEngine

    var body: some View {
        VStack(spacing: 0) {
            // Editor tab bar
            HStack(spacing: 8) {
                HStack(spacing: 6) {
                    Circle()
                        .fill(engine.statusError == nil ? StudioTheme.emerald : StudioTheme.crimson)
                        .frame(width: 7, height: 7)
                    Text("studio.ts")
                        .font(.system(size: 12, weight: .semibold, design: .monospaced))
                    Text("TypeScript")
                        .font(.system(size: 10, weight: .medium))
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(Capsule().fill(Color.blue.opacity(0.18)))
                        .foregroundColor(Color(red: 0.45, green: 0.72, blue: 1.0))
                }

                Spacer()

                if engine.aotKernelCount > 0 {
                    HStack(spacing: 4) {
                        Image(systemName: "cpu")
                            .font(.system(size: 10))
                        Text("Level 2 SIMD kernel (\(engine.aotKernelCount))")
                            .font(.system(size: 10.5, weight: .medium, design: .monospaced))
                    }
                    .padding(.horizontal, 7)
                    .padding(.vertical, 3)
                    .background(Capsule().fill(StudioTheme.emerald.opacity(0.14)))
                    .foregroundColor(StudioTheme.emerald)
                }

                Text(String(format: "compile %.1f ms", engine.compileTimeMs))
                    .font(.system(size: 10.5, design: .monospaced))
                    .foregroundColor(StudioTheme.textMuted)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            .background(StudioTheme.panel)

            Divider().overlay(StudioTheme.border)

            // Monospaced NSTextView code editor with TypeScript syntax highlighting & line numbers
            CodeEditorView(
                text: $engine.sourceCode,
                language: .typeScript,
                isEditable: true,
                onRunShortcut: { engine.compileCurrentSource() }
            )

            Divider().overlay(StudioTheme.border)

            // Status / diagnostics bar
            HStack(spacing: 8) {
                if engine.isCompilingAOT {
                    ProgressView()
                        .controlSize(.small)
                    Text("Compiling TypeScript to native C11 AOT (.dylib)...")
                        .font(.system(size: 11, design: .monospaced))
                        .foregroundColor(StudioTheme.amber)
                } else if let err = engine.statusError {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .font(.system(size: 11))
                        .foregroundColor(StudioTheme.crimson)
                    Text(err)
                        .font(.system(size: 11, design: .monospaced))
                        .foregroundColor(StudioTheme.crimson)
                        .lineLimit(2)
                } else {
                    Image(systemName: "checkmark.circle.fill")
                        .font(.system(size: 11))
                        .foregroundColor(StudioTheme.emerald)
                    Text(engine.selectedPreset.subtitle)
                        .font(.system(size: 11))
                        .foregroundColor(StudioTheme.textMuted)
                        .lineLimit(1)
                }
                Spacer()
                Text("Cmd+R to run")
                    .font(.system(size: 10.5, design: .monospaced))
                    .foregroundColor(StudioTheme.textMuted.opacity(0.75))
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 7)
            .background(StudioTheme.panel)
        }
        .background(StudioTheme.bg)
    }
}

// MARK: - Right Pane: Live Canvas + Telemetry + Swift JSClass Sliders

private struct PreviewPane: View {
    @ObservedObject var engine: StudioEngine

    private let fuelChoices: [(label: String, value: Int64)] = [
        ("5M", 5_000_000),
        ("20M", 20_000_000),
        ("50M", 50_000_000),
        ("Off", 0)
    ]

    var body: some View {
        VStack(spacing: 12) {
            // Top KPI strip
            HStack(spacing: 10) {
                kpiTile(
                    title: "JS Frame Time",
                    value: engine.frameTimeNs > 0 ? engine.formatNs(engine.frameTimeNs) : "-",
                    accent: engine.aotEnabled ? StudioTheme.emerald : StudioTheme.amber
                )
                kpiTile(
                    title: "Render Rate",
                    value: engine.fps > 0 ? String(format: "%.1f fps", engine.fps) : "-",
                    accent: StudioTheme.textPrimary
                )
                kpiTile(
                    title: "Runtime Mode",
                    value: engine.aotEnabled ? "C11 AOT (L2)" : "Interpreter",
                    accent: engine.aotEnabled ? StudioTheme.emerald : StudioTheme.amber
                )
                kpiTile(
                    title: "Swift Buffer",
                    value: "1.00 MiB",
                    subtitle: "zero-copy",
                    accent: Color(red: 0.38, green: 0.72, blue: 1.0)
                )
            }

            // Live 512x512 hardware-accelerated canvas
            ZStack {
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .fill(Color.black)
                    .overlay(
                        RoundedRectangle(cornerRadius: 12, style: .continuous)
                            .stroke(engine.isFuelExceeded ? StudioTheme.crimson : StudioTheme.border, lineWidth: 1.5)
                    )

                CanvasLayerView(engine: engine)
                    .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                    .padding(4)

                // Top-right HUD badge on canvas
                VStack {
                    HStack {
                        Spacer()
                        Text("512×512 RGBA · Borrowed Uint8Array")
                            .font(.system(size: 10, weight: .medium, design: .monospaced))
                            .padding(.horizontal, 8)
                            .padding(.vertical, 4)
                            .background(Capsule().fill(Color.black.opacity(0.62)))
                            .overlay(Capsule().stroke(Color.white.opacity(0.14), lineWidth: 1))
                            .foregroundColor(StudioTheme.textPrimary.opacity(0.9))
                    }
                    Spacer()
                }
                .padding(12)

                // Fuel limit exceeded overlay
                if engine.isFuelExceeded {
                    VStack(spacing: 12) {
                        Image(systemName: "shield.lefthalf.filled.badge.checkmark")
                            .font(.system(size: 34))
                            .foregroundColor(StudioTheme.crimson)
                        Text("Fuel Budget Enforced")
                            .font(.system(size: 16, weight: .bold))
                            .foregroundColor(.white)
                        Text("Infinite loop terminated after \(engine.formatThousands(engine.lastFuelSpent)) ticks in \(engine.formatNs(engine.lastAbortTimeNs)).\nThe SwiftUI host thread stayed responsive.")
                            .font(.system(size: 12))
                            .multilineTextAlignment(.center)
                            .foregroundColor(StudioTheme.textPrimary.opacity(0.9))
                            .frame(maxWidth: 360)
                        Button {
                            engine.applyPreset(StudioPresets.plasma)
                        } label: {
                            Text("Return to Plasma Waves")
                                .font(.system(size: 12, weight: .semibold))
                                .padding(.horizontal, 14)
                                .padding(.vertical, 7)
                                .background(RoundedRectangle(cornerRadius: 7, style: .continuous).fill(StudioTheme.amber))
                                .foregroundColor(.black)
                        }
                        .buttonStyle(.plain)
                    }
                    .padding(24)
                    .background(
                        RoundedRectangle(cornerRadius: 14, style: .continuous)
                            .fill(Color.black.opacity(0.84))
                            .overlay(
                                RoundedRectangle(cornerRadius: 14, style: .continuous)
                                    .stroke(StudioTheme.crimson.opacity(0.75), lineWidth: 1.5)
                            )
                    )
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .aspectRatio(1.0, contentMode: .fit)

            // Swift JSClass live controls card
            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    HStack(spacing: 6) {
                        Image(systemName: "slider.horizontal.3")
                            .font(.system(size: 11.5, weight: .semibold))
                            .foregroundColor(StudioTheme.amber)
                        Text("Swift JSClass Bindings (SceneParams)")
                            .font(.system(size: 12, weight: .semibold))
                    }
                    Spacer()
                    Text("CH_PIC_FAST_ACCESSOR · zero JSON")
                        .font(.system(size: 10.5, design: .monospaced))
                        .foregroundColor(StudioTheme.textMuted)
                }

                let labels = engine.selectedPreset.sliderLabels
                Grid(horizontalSpacing: 16, verticalSpacing: 8) {
                    GridRow {
                        sliderControl(label: labels.0, value: $engine.param1, range: 0.0...3.0)
                        sliderControl(label: labels.1, value: $engine.param2, range: 0.1...3.0)
                    }
                    GridRow {
                        sliderControl(label: labels.2, value: $engine.param3, range: 0.0...2.5)
                        sliderControl(label: labels.3, value: $engine.param4, range: 0.0...1.0)
                    }
                }
            }
            .padding(12)
            .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(StudioTheme.panel))
            .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).stroke(StudioTheme.border, lineWidth: 1))

            // Sandbox & Heap footer
            HStack(spacing: 12) {
                HStack(spacing: 6) {
                    Image(systemName: "fuelpump.fill")
                        .font(.system(size: 11))
                        .foregroundColor(StudioTheme.amber)
                    Text("Fuel:")
                        .font(.system(size: 11, weight: .medium))
                        .foregroundColor(StudioTheme.textMuted)
                    HStack(spacing: 2) {
                        ForEach(fuelChoices, id: \.value) { item in
                            let selected = engine.fuelBudget == item.value
                            Button {
                                engine.fuelBudget = item.value
                                if engine.isFuelExceeded {
                                    engine.compileCurrentSource()
                                }
                            } label: {
                                Text(item.label)
                                    .font(.system(size: 10.5, weight: selected ? .semibold : .regular, design: .monospaced))
                                    .padding(.horizontal, 7)
                                    .padding(.vertical, 3)
                                    .background(
                                        RoundedRectangle(cornerRadius: 4, style: .continuous)
                                            .fill(selected ? StudioTheme.amber.opacity(0.22) : Color.clear)
                                    )
                                    .foregroundColor(selected ? StudioTheme.amber : StudioTheme.textMuted)
                            }
                            .buttonStyle(.plain)
                        }
                    }
                    .padding(2)
                    .background(RoundedRectangle(cornerRadius: 6, style: .continuous).fill(StudioTheme.bg))
                    .overlay(RoundedRectangle(cornerRadius: 6, style: .continuous).stroke(StudioTheme.border, lineWidth: 1))
                }

                Spacer()

                Text("Nursery \(formatBytes(engine.heapNurseryBytes)) · Old \(formatBytes(engine.heapOldBytes))")
                    .font(.system(size: 10.5, design: .monospaced))
                    .foregroundColor(StudioTheme.textMuted)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(StudioTheme.panel))
            .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).stroke(StudioTheme.border, lineWidth: 1))
        }
        .padding(14)
        .background(StudioTheme.bg)
    }

    private func kpiTile(title: String, value: String, subtitle: String? = nil, accent: Color) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(title)
                .font(.system(size: 10, weight: .medium))
                .foregroundColor(StudioTheme.textMuted)
            HStack(alignment: .firstTextBaseline, spacing: 5) {
                Text(value)
                    .font(.system(size: 13.5, weight: .bold, design: .monospaced))
                    .foregroundColor(accent)
                    .lineLimit(1)
                    .minimumScaleFactor(0.8)
                if let subtitle {
                    Text(subtitle)
                        .font(.system(size: 9.5))
                        .foregroundColor(StudioTheme.textMuted)
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
        .background(RoundedRectangle(cornerRadius: 9, style: .continuous).fill(StudioTheme.panel))
        .overlay(RoundedRectangle(cornerRadius: 9, style: .continuous).stroke(StudioTheme.border, lineWidth: 1))
    }

    private func sliderControl(label: String, value: Binding<Double>, range: ClosedRange<Double>) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack {
                Text(label)
                    .font(.system(size: 11, weight: .medium))
                    .foregroundColor(StudioTheme.textPrimary)
                Spacer()
                Text(String(format: "%.2f", value.wrappedValue))
                    .font(.system(size: 10.5, design: .monospaced))
                    .foregroundColor(StudioTheme.amber)
            }
            Slider(value: value, in: range)
                .tint(StudioTheme.amber)
                .controlSize(.small)
        }
    }

    private func formatBytes(_ bytes: Int) -> String {
        if bytes >= 1024 * 1024 {
            return String(format: "%.2f MiB", Double(bytes) / (1024.0 * 1024.0))
        }
        return String(format: "%.1f KiB", Double(bytes) / 1024.0)
    }
}

// MARK: - Hardware-Accelerated CALayer Canvas

private struct CanvasLayerView: NSViewRepresentable {
    let engine: StudioEngine

    func makeNSView(context: Context) -> NSView {
        let view = NSView()
        view.wantsLayer = true
        let layer = CALayer()
        layer.contentsGravity = .resizeAspect
        layer.backgroundColor = NSColor.black.cgColor
        layer.magnificationFilter = .linear
        if let initial = engine.lastRenderedImage {
            layer.contents = initial
        }
        view.layer = layer

        engine.onFrameRendered = { [weak layer] cgImage in
            guard let layer else { return }
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            layer.contents = cgImage
            CATransaction.commit()
        }
        return view
    }

    func updateNSView(_ nsView: NSView, context: Context) {}
}

// MARK: - Monospaced Syntax-Highlighted Code Editor (NSTextView + Line Numbers)

private struct CodeEditorView: NSViewRepresentable {
    @Binding var text: String
    var language: CodeLanguage = .typeScript
    var isEditable: Bool = true
    var onRunShortcut: (() -> Void)? = nil

    func makeCoordinator() -> Coordinator {
        Coordinator(self)
    }

    func makeNSView(context: Context) -> CodeEditorContainerView {
        let codeFont = NSFont.monospacedSystemFont(ofSize: 12.0, weight: .regular)
        let container = CodeEditorContainerView(
            backgroundColor: StudioTheme.editorBg,
            isEditable: isEditable,
            font: codeFont
        )
        let textView = container.textView
        textView.onRunShortcut = onRunShortcut
        textView.delegate = context.coordinator
        textView.string = text
        if let storage = textView.textStorage {
            SyntaxHighlighter.apply(to: storage, language: language, font: codeFont)
        }
        context.coordinator.gutter = container.gutterView
        context.coordinator.codeFont = codeFont
        return container
    }

    func updateNSView(_ nsView: CodeEditorContainerView, context: Context) {
        let textView = nsView.textView
        textView.onRunShortcut = onRunShortcut
        if textView.string != text {
            let selected = textView.selectedRanges
            context.coordinator.isUpdatingProgrammatically = true
            textView.string = text
            if let storage = textView.textStorage {
                SyntaxHighlighter.apply(to: storage, language: language, font: context.coordinator.codeFont)
            }
            let maxLen = (text as NSString).length
            let clamped = selected.map { r -> NSValue in
                let rng = r.rangeValue
                let loc = min(rng.location, maxLen)
                let len = min(rng.length, maxLen - loc)
                return NSValue(range: NSRange(location: loc, length: len))
            }
            textView.selectedRanges = clamped
            context.coordinator.isUpdatingProgrammatically = false
            context.coordinator.gutter?.invalidateGutter()
        }
    }

    final class Coordinator: NSObject, NSTextViewDelegate {
        var parent: CodeEditorView
        var gutter: LineNumberGutterView?
        var codeFont: NSFont = NSFont.monospacedSystemFont(ofSize: 12.0, weight: .regular)
        var isUpdatingProgrammatically = false

        init(_ parent: CodeEditorView) { self.parent = parent }

        func textDidChange(_ notification: Notification) {
            guard !isUpdatingProgrammatically,
                  let tv = notification.object as? NSTextView else { return }
            if parent.text != tv.string {
                parent.text = tv.string
            }
            if let storage = tv.textStorage {
                let selected = tv.selectedRanges
                SyntaxHighlighter.apply(to: storage, language: parent.language, font: codeFont)
                tv.selectedRanges = selected
            }
            gutter?.invalidateGutter()
        }
    }
}

// MARK: - Emitted C11 Inspector Sheet

private struct EmittedCSourceSheet: View {
    @ObservedObject var engine: StudioEngine
    @Environment(\.dismiss) private var dismiss
    @State private var copied = false

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Emitted Native C11 AOT Source")
                        .font(.system(size: 14, weight: .semibold))
                    Text("\(engine.aotKernelCount) hoisted SIMD TypedArray kernel(s) detected · \(engine.emittedCSource.split(separator: "\n").count) lines")
                        .font(.system(size: 11, design: .monospaced))
                        .foregroundColor(StudioTheme.textMuted)
                }
                Spacer()
                Button {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(engine.emittedCSource, forType: .string)
                    copied = true
                } label: {
                    Text(copied ? "Copied" : "Copy C11")
                        .font(.system(size: 11.5, weight: .medium))
                        .padding(.horizontal, 10)
                        .padding(.vertical, 5)
                        .background(RoundedRectangle(cornerRadius: 6).fill(StudioTheme.panel))
                        .overlay(RoundedRectangle(cornerRadius: 6).stroke(StudioTheme.border, lineWidth: 1))
                }
                .buttonStyle(.plain)

                Button("Close") { dismiss() }
                    .keyboardShortcut(.escape, modifiers: [])
            }
            .padding(14)
            .background(StudioTheme.panel)

            Divider().overlay(StudioTheme.border)

            CodeEditorView(
                text: .constant(engine.emittedCSource),
                language: .c11,
                isEditable: false
            )
        }
        .frame(width: 860, height: 620)
        .background(StudioTheme.bg)
        .preferredColorScheme(.dark)
    }
}
