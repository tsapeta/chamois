import AppKit
import SwiftUI

private enum PlaygroundTheme {
    static let bg = Color(red: 0.043, green: 0.055, blue: 0.078)
    static let panel = Color(red: 0.075, green: 0.094, blue: 0.137)
    static let border = Color(red: 0.137, green: 0.169, blue: 0.227)
    static let amber = Color(red: 0.961, green: 0.620, blue: 0.043)
    static let emerald = Color(red: 0.063, green: 0.725, blue: 0.506)
    static let sky = Color(red: 0.220, green: 0.741, blue: 0.973)
    static let crimson = Color(red: 0.937, green: 0.267, blue: 0.267)
    static let textPrimary = Color(red: 0.933, green: 0.949, blue: 0.969)
    static let textMuted = Color(red: 0.580, green: 0.639, blue: 0.722)
}

struct PlaygroundRootView: View {
    @ObservedObject var runtime: ChamoisUIRuntime

    var body: some View {
        VStack(spacing: 0) {
            PlaygroundHeaderBar(runtime: runtime)
            Divider().overlay(PlaygroundTheme.border)

            HSplitView {
                TSXEditorPane(runtime: runtime)
                    .frame(minWidth: 440, idealWidth: 620, maxWidth: .infinity, maxHeight: .infinity)

                SwiftUILivePreviewPane(runtime: runtime)
                    .frame(minWidth: 480, idealWidth: 680, maxWidth: .infinity, maxHeight: .infinity)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .background(PlaygroundTheme.bg)
        .foregroundColor(PlaygroundTheme.textPrimary)
        .preferredColorScheme(.dark)
        .sheet(isPresented: $runtime.showTranspiledSheet) {
            TranspiledJSSheet(runtime: runtime)
        }
    }
}

private struct PlaygroundHeaderBar: View {
    @ObservedObject var runtime: ChamoisUIRuntime

    var body: some View {
        HStack(spacing: 10) {
            HStack(spacing: 8) {
                ZStack {
                    RoundedRectangle(cornerRadius: 7, style: .continuous)
                        .fill(PlaygroundTheme.sky.opacity(0.18))
                        .overlay(
                            RoundedRectangle(cornerRadius: 7, style: .continuous)
                                .stroke(PlaygroundTheme.sky.opacity(0.55), lineWidth: 1)
                        )
                        .frame(width: 28, height: 28)
                    Image(systemName: "square.stack.3d.up.fill")
                        .font(.system(size: 13, weight: .bold))
                        .foregroundColor(PlaygroundTheme.sky)
                }
                VStack(alignment: .leading, spacing: 1) {
                    Text("ChamoisUI")
                        .font(.system(size: 13, weight: .semibold))
                        .lineLimit(1)
                    Text("TSX + Hooks -> Native SwiftUI")
                        .font(.system(size: 10))
                        .foregroundColor(PlaygroundTheme.textMuted)
                        .lineLimit(1)
                }
                .fixedSize()
            }

            Divider().frame(height: 22).overlay(PlaygroundTheme.border)

            HStack(spacing: 5) {
                ForEach(ChamoisUIPresets.all) { preset in
                    let active = runtime.selectedPreset.id == preset.id
                    Button {
                        runtime.applyPreset(preset)
                    } label: {
                        HStack(spacing: 4) {
                            Image(systemName: preset.icon)
                                .font(.system(size: 10, weight: .semibold))
                            Text(preset.name)
                                .font(.system(size: 11, weight: active ? .semibold : .medium))
                                .lineLimit(1)
                        }
                        .fixedSize()
                        .padding(.horizontal, 8)
                        .padding(.vertical, 5)
                        .background(
                            RoundedRectangle(cornerRadius: 6, style: .continuous)
                                .fill(active ? PlaygroundTheme.amber.opacity(0.18) : PlaygroundTheme.panel)
                        )
                        .overlay(
                            RoundedRectangle(cornerRadius: 6, style: .continuous)
                                .stroke(active ? PlaygroundTheme.amber.opacity(0.75) : PlaygroundTheme.border, lineWidth: 1)
                        )
                        .foregroundColor(active ? PlaygroundTheme.amber : PlaygroundTheme.textPrimary)
                    }
                    .buttonStyle(.plain)
                }
            }

            Spacer(minLength: 6)

            Button {
                runtime.showTranspiledSheet = true
            } label: {
                HStack(spacing: 4) {
                    Image(systemName: "chevron.left.forwardslash.chevron.right")
                        .font(.system(size: 10))
                    Text("View JS")
                        .font(.system(size: 11, weight: .medium))
                        .lineLimit(1)
                }
                .fixedSize()
                .padding(.horizontal, 8)
                .padding(.vertical, 5)
                .background(RoundedRectangle(cornerRadius: 6, style: .continuous).fill(PlaygroundTheme.panel))
                .overlay(RoundedRectangle(cornerRadius: 6, style: .continuous).stroke(PlaygroundTheme.border, lineWidth: 1))
                .foregroundColor(PlaygroundTheme.textPrimary)
            }
            .buttonStyle(.plain)

            Button {
                runtime.compileAndMount()
            } label: {
                HStack(spacing: 4) {
                    Image(systemName: "play.circle.fill")
                        .font(.system(size: 11.5))
                    Text("Reload")
                        .font(.system(size: 11, weight: .semibold))
                        .lineLimit(1)
                }
                .fixedSize()
                .padding(.horizontal, 10)
                .padding(.vertical, 5)
                .background(RoundedRectangle(cornerRadius: 6, style: .continuous).fill(PlaygroundTheme.amber))
                .foregroundColor(.black)
            }
            .buttonStyle(.plain)
            .keyboardShortcut("r", modifiers: .command)
            .help("Transpile TSX and mount live SwiftUI tree (Cmd+R)")
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 9)
        .background(PlaygroundTheme.bg)
    }
}

private struct TSXEditorPane: View {
    @ObservedObject var runtime: ChamoisUIRuntime

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                HStack(spacing: 6) {
                    Circle()
                        .fill(runtime.errorMessage == nil ? PlaygroundTheme.emerald : PlaygroundTheme.crimson)
                        .frame(width: 7, height: 7)
                    Text("App.tsx")
                        .font(.system(size: 12, weight: .semibold, design: .monospaced))
                    Text("TSX")
                        .font(.system(size: 10, weight: .semibold))
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(Capsule().fill(PlaygroundTheme.sky.opacity(0.18)))
                        .foregroundColor(PlaygroundTheme.sky)
                }
                Spacer()
                Text("compile \(runtime.formatNs(runtime.compileTimeNs))")
                    .font(.system(size: 10.5, design: .monospaced))
                    .foregroundColor(PlaygroundTheme.textMuted)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            .background(PlaygroundTheme.panel)

            Divider().overlay(PlaygroundTheme.border)

            TSXCodeEditorView(
                text: $runtime.sourceCode,
                isEditable: true,
                onRunShortcut: { runtime.compileAndMount() }
            )

            Divider().overlay(PlaygroundTheme.border)

            HStack(spacing: 8) {
                if let err = runtime.errorMessage {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .font(.system(size: 11))
                        .foregroundColor(PlaygroundTheme.crimson)
                    Text(err)
                        .font(.system(size: 11, design: .monospaced))
                        .foregroundColor(PlaygroundTheme.crimson)
                        .lineLimit(2)
                } else {
                    Image(systemName: "checkmark.circle.fill")
                        .font(.system(size: 11))
                        .foregroundColor(PlaygroundTheme.emerald)
                    Text(runtime.selectedPreset.subtitle)
                        .font(.system(size: 11))
                        .foregroundColor(PlaygroundTheme.textMuted)
                        .lineLimit(1)
                }
                Spacer()
                Text("Cmd+R to reload")
                    .font(.system(size: 10.5, design: .monospaced))
                    .foregroundColor(PlaygroundTheme.textMuted.opacity(0.75))
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 7)
            .background(PlaygroundTheme.panel)
        }
        .background(PlaygroundTheme.bg)
    }
}

private struct SwiftUILivePreviewPane: View {
    @ObservedObject var runtime: ChamoisUIRuntime

    var body: some View {
        VStack(spacing: 12) {
            // Live reconciler & zero-copy seam KPIs
            HStack(spacing: 10) {
                kpiTile(
                    title: "Last Reconcile",
                    value: runtime.formatNs(runtime.lastReconcileNs),
                    accent: PlaygroundTheme.emerald
                )
                kpiTile(
                    title: "Seam Mutations",
                    value: "\(runtime.lastMutationCount)",
                    subtitle: "render #\(runtime.totalRenders)",
                    accent: PlaygroundTheme.amber
                )
                kpiTile(
                    title: "SwiftUI Nodes",
                    value: "\(runtime.activeNodeCount)",
                    subtitle: "@Observable",
                    accent: PlaygroundTheme.sky
                )
                kpiTile(
                    title: "Pinned Roots",
                    value: "\(runtime.pinnedRootCount)",
                    subtitle: "0 leaks",
                    accent: PlaygroundTheme.textPrimary
                )
            }

            // Live native macOS SwiftUI canvas container
            VStack(spacing: 0) {
                HStack(spacing: 8) {
                    HStack(spacing: 5) {
                        Circle().fill(Color(red: 0.99, green: 0.37, blue: 0.34)).frame(width: 9, height: 9)
                        Circle().fill(Color(red: 0.99, green: 0.74, blue: 0.18)).frame(width: 9, height: 9)
                        Circle().fill(Color(red: 0.15, green: 0.79, blue: 0.25)).frame(width: 9, height: 9)
                    }
                    Spacer()
                    Text("Native SwiftUI · Zero Yoga · Zero JSON")
                        .font(.system(size: 10.5, weight: .medium, design: .monospaced))
                        .foregroundColor(PlaygroundTheme.textMuted)
                        .lineLimit(1)
                    Spacer()
                    Text("macOS SwiftUI")
                        .font(.system(size: 10, weight: .semibold))
                        .padding(.horizontal, 7)
                        .padding(.vertical, 2)
                        .background(Capsule().fill(PlaygroundTheme.emerald.opacity(0.16)))
                        .foregroundColor(PlaygroundTheme.emerald)
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 8)
                .background(PlaygroundTheme.panel)

                Divider().overlay(PlaygroundTheme.border)

                ChamoisNodeView(node: runtime.rootNode)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                    .background(Color(red: 0.055, green: 0.071, blue: 0.102))
            }
            .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .stroke(PlaygroundTheme.border, lineWidth: 1)
            )

            // Seam & Heap footer
            HStack {
                Text("CH_PIC_FAST_ACCESSOR (~9 ns) · Sync @MainActor")
                    .font(.system(size: 10.5, design: .monospaced))
                    .foregroundColor(PlaygroundTheme.textMuted)
                    .lineLimit(1)
                Spacer()
                Text("Nursery \(formatBytes(runtime.heapNurseryBytes)) · Old \(formatBytes(runtime.heapOldBytes))")
                    .font(.system(size: 10.5, design: .monospaced))
                    .foregroundColor(PlaygroundTheme.textMuted)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(PlaygroundTheme.panel))
            .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).stroke(PlaygroundTheme.border, lineWidth: 1))
        }
        .padding(14)
        .background(PlaygroundTheme.bg)
    }

    private func kpiTile(title: String, value: String, subtitle: String? = nil, accent: Color) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(title)
                .font(.system(size: 10, weight: .medium))
                .foregroundColor(PlaygroundTheme.textMuted)
            HStack(alignment: .firstTextBaseline, spacing: 5) {
                Text(value)
                    .font(.system(size: 13.5, weight: .bold, design: .monospaced))
                    .foregroundColor(accent)
                    .lineLimit(1)
                    .minimumScaleFactor(0.8)
                if let subtitle {
                    Text(subtitle)
                        .font(.system(size: 9.5))
                        .foregroundColor(PlaygroundTheme.textMuted)
                        .lineLimit(1)
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
        .background(RoundedRectangle(cornerRadius: 9, style: .continuous).fill(PlaygroundTheme.panel))
        .overlay(RoundedRectangle(cornerRadius: 9, style: .continuous).stroke(PlaygroundTheme.border, lineWidth: 1))
    }

    private func formatBytes(_ bytes: Int) -> String {
        if bytes >= 1024 * 1024 {
            return String(format: "%.2f MiB", Double(bytes) / (1024.0 * 1024.0))
        }
        return String(format: "%.1f KiB", Double(bytes) / 1024.0)
    }
}

private struct TranspiledJSSheet: View {
    @ObservedObject var runtime: ChamoisUIRuntime
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Transpiled TypeScript (__h calls)")
                        .font(.system(size: 14, weight: .semibold))
                    Text("TSXTranspiler output compiled directly by Chamois JSCompiler")
                        .font(.system(size: 11, design: .monospaced))
                        .foregroundColor(PlaygroundTheme.textMuted)
                }
                Spacer()
                Button("Close") { dismiss() }
                    .keyboardShortcut(.escape, modifiers: [])
            }
            .padding(14)
            .background(PlaygroundTheme.panel)

            Divider().overlay(PlaygroundTheme.border)

            TSXCodeEditorView(text: .constant(runtime.transpiledSource), isEditable: false)
        }
        .frame(width: 820, height: 580)
        .background(PlaygroundTheme.bg)
        .preferredColorScheme(.dark)
    }
}
