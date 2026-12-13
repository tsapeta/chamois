import SwiftUI

/// Concrete, zero-`AnyView` SwiftUI renderer backed by fine-grained `@Observable SwiftUINode`s.
/// Updating a single property on one leaf node only invalidates that leaf in SwiftUI.
struct ChamoisNodeView: View {
    let node: SwiftUINode

    var body: some View {
        coreView
            .modifier(ChamoisNodeModifier(node: node))
    }

    @ViewBuilder
    private var coreView: some View {
        switch node.kind {
        case .root:
            VStack(alignment: .leading, spacing: 0) {
                ForEach(node.children) { child in
                    ChamoisNodeView(node: child)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)

        case .vStack:
            VStack(
                alignment: parseHorizontalAlignment(node.alignment),
                spacing: node.spacing.isNaN ? nil : CGFloat(node.spacing)
            ) {
                ForEach(node.children) { child in
                    ChamoisNodeView(node: child)
                }
            }

        case .hStack:
            HStack(
                alignment: parseVerticalAlignment(node.alignment),
                spacing: node.spacing.isNaN ? nil : CGFloat(node.spacing)
            ) {
                ForEach(node.children) { child in
                    ChamoisNodeView(node: child)
                }
            }

        case .zStack:
            ZStack(alignment: parseAlignment(node.alignment)) {
                ForEach(node.children) { child in
                    ChamoisNodeView(node: child)
                }
            }

        case .text, .textNode:
            Text(node.text)
                .lineLimit(node.lineLimit)

        case .button:
            buttonView

        case .textField:
            TextField(
                node.placeholder.isEmpty ? "Enter text..." : node.placeholder,
                text: Binding(
                    get: { node.text },
                    set: { newVal in
                        node.text = newVal
                        node.invokeStringHandler("onChange", newVal)
                    }
                )
            )
            .textFieldStyle(.roundedBorder)
            .onSubmit {
                node.invokeHandler("onSubmit")
            }

        case .slider:
            let lo = node.min.isNaN ? 0.0 : node.min
            let hi = node.max.isNaN ? 1.0 : max(lo + 0.0001, node.max)
            let val = node.value.isNaN ? lo : node.value
            if !node.step.isNaN && node.step > 0 {
                Slider(
                    value: Binding(
                        get: { val },
                        set: { newVal in
                            node.value = newVal
                            node.invokeHandler("onChange", arg: .number(newVal))
                        }
                    ),
                    in: lo...hi,
                    step: node.step
                )
            } else {
                Slider(
                    value: Binding(
                        get: { val },
                        set: { newVal in
                            node.value = newVal
                            node.invokeHandler("onChange", arg: .number(newVal))
                        }
                    ),
                    in: lo...hi
                )
            }

        case .toggle:
            Toggle(
                node.text,
                isOn: Binding(
                    get: { node.isOn },
                    set: { newVal in
                        node.isOn = newVal
                        node.invokeHandler("onChange", arg: .bool(newVal))
                    }
                )
            )

        case .picker:
            let picker = Picker(
                node.title,
                selection: Binding(
                    get: { node.selectedOption },
                    set: { newVal in
                        node.selectedOption = newVal
                        node.invokeStringHandler("onChange", newVal)
                    }
                )
            ) {
                ForEach(node.options, id: \.self) { opt in
                    Text(opt).tag(opt)
                }
            }
            .pickerStyle(.segmented)
            if node.title.isEmpty {
                picker.labelsHidden()
            } else {
                picker
            }

        case .scrollView:
            let axes: Axis.Set = node.axis == "horizontal" ? .horizontal : .vertical
            ScrollView(axes) {
                if node.axis == "horizontal" {
                    HStack(spacing: node.spacing.isNaN ? 8 : CGFloat(node.spacing)) {
                        ForEach(node.children) { child in
                            ChamoisNodeView(node: child)
                        }
                    }
                } else {
                    LazyVStack(
                        alignment: parseHorizontalAlignment(node.alignment),
                        spacing: node.spacing.isNaN ? 8 : CGFloat(node.spacing)
                    ) {
                        ForEach(node.children) { child in
                            ChamoisNodeView(node: child)
                        }
                    }
                }
            }

        case .list:
            ScrollView(.vertical) {
                LazyVStack(alignment: .leading, spacing: node.spacing.isNaN ? 6 : CGFloat(node.spacing)) {
                    ForEach(node.children) { child in
                        ChamoisNodeView(node: child)
                    }
                }
                .padding(.vertical, 2)
            }

        case .spacer:
            Spacer(minLength: node.minWidth.isNaN ? nil : CGFloat(node.minWidth))

        case .divider:
            Divider()

        case .progressView:
            let total = node.max.isNaN ? 1.0 : max(0.0001, node.max)
            let cur = node.value.isNaN ? 0.0 : max(0.0, min(total, node.value))
            ProgressView(value: cur, total: total)

        case .image:
            Image(systemName: node.systemName.isEmpty ? "sparkles" : node.systemName)
                .symbolRenderingMode(.hierarchical)

        case .roundedRectangle:
            let r = node.cornerRadius.isNaN ? 10.0 : node.cornerRadius
            RoundedRectangle(cornerRadius: CGFloat(r), style: .continuous)
                .fill(ChamoisColor.parse(node.foregroundColor) ?? ChamoisColor.parse(node.backgroundColor) ?? Color.accentColor)

        case .circle:
            Circle()
                .fill(ChamoisColor.parse(node.foregroundColor) ?? ChamoisColor.parse(node.backgroundColor) ?? Color.accentColor)

        case .sheet:
            Color.clear
                .frame(width: 0, height: 0)
                .sheet(
                    isPresented: Binding(
                        get: { node.isPresented },
                        set: { newVal in
                            node.isPresented = newVal
                            if !newVal {
                                node.invokeHandler("onDismiss")
                            }
                        }
                    )
                ) {
                    VStack(alignment: .leading, spacing: 12) {
                        ForEach(node.children) { child in
                            ChamoisNodeView(node: child)
                        }
                    }
                    .padding(20)
                    .frame(minWidth: 380, minHeight: 240)
                    .preferredColorScheme(.dark)
                }

        case .unknown:
            EmptyView()
        }
    }

    @ViewBuilder
    private var buttonView: some View {
        let action: () -> Void = { node.invokeHandler("onTap") }
        let rawButton = Button(action: action) {
            if !node.children.isEmpty {
                HStack(spacing: 6) {
                    ForEach(node.children) { child in
                        ChamoisNodeView(node: child)
                    }
                }
            } else {
                Text(node.title.isEmpty ? node.text : node.title)
            }
        }
        switch node.buttonStyle {
        case "borderedProminent":
            rawButton.buttonStyle(.borderedProminent)
        case "bordered":
            rawButton.buttonStyle(.bordered)
        case "borderless":
            rawButton.buttonStyle(.borderless)
        case "plain":
            rawButton.buttonStyle(.plain)
        default:
            rawButton.buttonStyle(.bordered)
        }
    }

    private func parseHorizontalAlignment(_ s: String) -> HorizontalAlignment {
        switch s {
        case "center": return .center
        case "trailing": return .trailing
        default: return .leading
        }
    }

    private func parseVerticalAlignment(_ s: String) -> VerticalAlignment {
        switch s {
        case "top": return .top
        case "bottom": return .bottom
        case "firstTextBaseline": return .firstTextBaseline
        default: return .center
        }
    }

    private func parseAlignment(_ s: String) -> Alignment {
        switch s {
        case "leading": return .leading
        case "trailing": return .trailing
        case "top": return .top
        case "bottom": return .bottom
        case "topLeading": return .topLeading
        case "topTrailing": return .topTrailing
        case "bottomLeading": return .bottomLeading
        case "bottomTrailing": return .bottomTrailing
        default: return .center
        }
    }
}

/// Identity-preserving modifier chain (zero `AnyView`, preserves SwiftUI spring transitions).
private struct ChamoisNodeModifier: ViewModifier {
    let node: SwiftUINode

    func body(content: Content) -> some View {
        let corner = node.cornerRadius.isNaN ? 0.0 : CGFloat(node.cornerRadius)
        let padH: CGFloat = !node.paddingH.isNaN ? CGFloat(node.paddingH) : (!node.padding.isNaN ? CGFloat(node.padding) : 0)
        let padV: CGFloat = !node.paddingV.isNaN ? CGFloat(node.paddingV) : (!node.padding.isNaN ? CGFloat(node.padding) : 0)
        let hasBg = !node.backgroundColor.isEmpty && node.kind != .roundedRectangle && node.kind != .circle
        let borderW = node.borderWidth.isNaN ? 0.0 : CGFloat(node.borderWidth)

        content
            .font(resolvedFont)
            .modifier(OptionalForegroundModifier(color: ChamoisColor.parse(node.foregroundColor)))
            .padding(.horizontal, padH)
            .padding(.vertical, padV)
            .frame(
                minWidth: node.minWidth.isNaN ? nil : CGFloat(node.minWidth),
                idealWidth: node.width.isNaN ? nil : CGFloat(node.width),
                maxWidth: node.fillWidth ? .infinity : (node.maxWidth.isNaN ? (node.width.isNaN ? nil : CGFloat(node.width)) : CGFloat(node.maxWidth)),
                minHeight: node.height.isNaN ? nil : CGFloat(node.height),
                maxHeight: node.fillHeight ? .infinity : (node.height.isNaN ? nil : CGFloat(node.height)),
                alignment: (node.fillWidth || !node.alignment.isEmpty) ? resolvedFrameAlignment : .center
            )
            .background {
                if hasBg {
                    if let bgColor = ChamoisColor.parse(node.backgroundColor) {
                        RoundedRectangle(cornerRadius: corner, style: .continuous).fill(bgColor)
                    } else if node.backgroundColor == "ultraThinMaterial" {
                        RoundedRectangle(cornerRadius: corner, style: .continuous).fill(.ultraThinMaterial)
                    } else if node.backgroundColor == "thinMaterial" {
                        RoundedRectangle(cornerRadius: corner, style: .continuous).fill(.thinMaterial)
                    } else if node.backgroundColor == "regularMaterial" {
                        RoundedRectangle(cornerRadius: corner, style: .continuous).fill(.regularMaterial)
                    }
                }
            }
            .overlay {
                if borderW > 0, let stroke = ChamoisColor.parse(node.borderColor) {
                    RoundedRectangle(cornerRadius: corner, style: .continuous)
                        .stroke(stroke, lineWidth: borderW)
                }
            }
            .clipShape(RoundedRectangle(cornerRadius: corner, style: .continuous))
            .opacity(node.opacity.isNaN ? 1.0 : node.opacity)
            .scaleEffect(node.scale.isNaN ? 1.0 : CGFloat(node.scale))
            .rotationEffect(.degrees(node.rotation.isNaN ? 0.0 : node.rotation))
            .shadow(
                color: node.shadowRadius.isNaN ? .clear : Color.black.opacity(0.35),
                radius: node.shadowRadius.isNaN ? 0 : CGFloat(node.shadowRadius),
                y: node.shadowRadius.isNaN ? 0 : 4
            )
            .modifier(OptionalTintModifier(color: ChamoisColor.parse(node.tintColor)))
            .controlSize(resolvedControlSize)
            .disabled(node.disabled)
            .modifier(OptionalTapModifier(enabled: node.kind != .button && node.hasTapHandler) {
                node.invokeHandler("onTap")
            })
    }

    private var resolvedFrameAlignment: Alignment {
        switch node.alignment {
        case "center": return .center
        case "trailing": return .trailing
        default: return .leading
        }
    }

    private var resolvedFont: Font? {
        let design: Font.Design = node.monospaced ? .monospaced : .default
        let weight = parseWeight(node.fontWeight) ?? (node.bold ? .bold : nil)

        if !node.fontSize.isNaN {
            return .system(size: CGFloat(node.fontSize), weight: weight ?? .regular, design: design)
        }
        guard !node.fontStyle.isEmpty || weight != nil || node.monospaced else { return nil }
        var base: Font
        switch node.fontStyle {
        case "largeTitle": base = .largeTitle
        case "title": base = .title
        case "title2": base = .title2
        case "title3": base = .title3
        case "headline": base = .headline
        case "subheadline": base = .subheadline
        case "callout": base = .callout
        case "caption": base = .caption
        case "caption2": base = .caption2
        default: base = .body
        }
        if let weight { base = base.weight(weight) }
        if node.monospaced { base = base.monospaced() }
        return base
    }

    private func parseWeight(_ w: String) -> Font.Weight? {
        switch w {
        case "ultraLight": return .ultraLight
        case "thin": return .thin
        case "light": return .light
        case "regular": return .regular
        case "medium": return .medium
        case "semibold": return .semibold
        case "bold": return .bold
        case "heavy": return .heavy
        case "black": return .black
        default: return nil
        }
    }

    private var resolvedControlSize: ControlSize {
        switch node.controlSize {
        case "mini": return .mini
        case "small": return .small
        case "large": return .large
        default: return .regular
        }
    }
}

private struct OptionalForegroundModifier: ViewModifier {
    let color: Color?
    @ViewBuilder
    func body(content: Content) -> some View {
        if let color {
            content.foregroundStyle(color)
        } else {
            content
        }
    }
}

private struct OptionalTintModifier: ViewModifier {
    let color: Color?
    @ViewBuilder
    func body(content: Content) -> some View {
        if let color {
            content.tint(color)
        } else {
            content
        }
    }
}

private struct OptionalTapModifier: ViewModifier {
    let enabled: Bool
    let action: () -> Void
    @ViewBuilder
    func body(content: Content) -> some View {
        if enabled {
            content.contentShape(Rectangle()).onTapGesture(perform: action)
        } else {
            content
        }
    }
}

enum ChamoisColor {
    /// Parses named SwiftUI colors, hex colors (`#F59E0B`), and alpha suffixes (`#F59E0B/0.2` or `amber/0.18`).
    static func parse(_ raw: String) -> Color? {
        guard !raw.isEmpty else { return nil }
        let parts = raw.split(separator: "/", maxSplits: 1)
        let baseName = String(parts[0]).trimmingCharacters(in: .whitespaces)
        let alpha: Double = parts.count > 1 ? (Double(parts[1]) ?? 1.0) : 1.0

        let color: Color?
        if baseName.hasPrefix("#") {
            color = parseHex(baseName)
        } else {
            switch baseName.lowercased() {
            case "amber": color = Color(red: 0.961, green: 0.620, blue: 0.043)
            case "emerald": color = Color(red: 0.063, green: 0.725, blue: 0.506)
            case "crimson": color = Color(red: 0.937, green: 0.267, blue: 0.267)
            case "sky": color = Color(red: 0.220, green: 0.741, blue: 0.973)
            case "violet": color = Color(red: 0.753, green: 0.518, blue: 0.988)
            case "card": color = Color(red: 0.090, green: 0.114, blue: 0.165)
            case "surface": color = Color(red: 0.067, green: 0.086, blue: 0.125)
            case "border": color = Color(red: 0.165, green: 0.204, blue: 0.275)
            case "muted": color = Color(red: 0.580, green: 0.639, blue: 0.722)
            case "red": color = .red
            case "orange": color = .orange
            case "yellow": color = .yellow
            case "green": color = .green
            case "mint": color = .mint
            case "teal": color = .teal
            case "cyan": color = .cyan
            case "blue": color = .blue
            case "indigo": color = .indigo
            case "purple": color = .purple
            case "pink": color = .pink
            case "white": color = .white
            case "black": color = .black
            case "gray": color = .gray
            case "clear": color = .clear
            case "primary": color = .primary
            case "secondary": color = .secondary
            case "accent": color = .accentColor
            default: color = nil
            }
        }
        guard let c = color else { return nil }
        return alpha < 1.0 ? c.opacity(alpha) : c
    }

    private static func parseHex(_ hex: String) -> Color? {
        let s = hex.dropFirst()
        guard s.count == 6, let val = UInt32(s, radix: 16) else { return nil }
        let r = Double((val >> 16) & 0xff) / 255.0
        let g = Double((val >> 8) & 0xff) / 255.0
        let b = Double(val & 0xff) / 255.0
        return Color(red: r, green: g, blue: b)
    }
}
