import Chamois
import Foundation
import Observation
import SwiftUI

enum SwiftUINodeKind: String {
    case root = "Root"
    case vStack = "VStack"
    case hStack = "HStack"
    case zStack = "ZStack"
    case text = "Text"
    case textNode = "__TextNode"
    case button = "Button"
    case textField = "TextField"
    case slider = "Slider"
    case toggle = "Toggle"
    case picker = "Picker"
    case scrollView = "ScrollView"
    case list = "List"
    case spacer = "Spacer"
    case divider = "Divider"
    case progressView = "ProgressView"
    case image = "Image"
    case roundedRectangle = "RoundedRectangle"
    case circle = "Circle"
    case sheet = "Sheet"
    case unknown = "Unknown"
}

/// Fine-grained `@Observable` SwiftUI host node directly mutated by TypeScript/React
/// over Chamois's zero-copy `JSClass` C-ABI seam (`CH_PIC_FAST_ACCESSOR`, ~9 ns).
@Observable
@MainActor
final class SwiftUINode: Identifiable {
    let id: UInt64
    let kind: SwiftUINodeKind

    // Child hierarchy (Observable array; SwiftUI ForEach tracks stable `node.id`)
    var children: [SwiftUINode] = []
    @ObservationIgnored private var stagedChildren: [SwiftUINode] = []

    // Hot scalar properties bridged via `@convention(c)` fastProperty (`NaN` = unset)
    var spacing: Double = .nan
    var padding: Double = .nan
    var paddingH: Double = .nan
    var paddingV: Double = .nan
    var cornerRadius: Double = .nan
    var fontSize: Double = .nan
    var opacity: Double = .nan
    var scale: Double = .nan
    var rotation: Double = .nan
    var width: Double = .nan
    var height: Double = .nan
    var minWidth: Double = .nan
    var maxWidth: Double = .nan
    var value: Double = .nan
    var min: Double = .nan
    var max: Double = .nan
    var step: Double = .nan
    var borderWidth: Double = .nan
    var shadowRadius: Double = .nan

    // Hot boolean properties bridged via `@convention(c)` fastProperty
    var isOn: Bool = false
    var isPresented: Bool = false
    var disabled: Bool = false
    var bold: Bool = false
    var monospaced: Bool = false
    var fillWidth: Bool = false
    var fillHeight: Bool = false

    // String & list properties
    var text: String = ""
    var title: String = ""
    var placeholder: String = ""
    var systemName: String = ""
    var fontStyle: String = ""
    var fontWeight: String = ""
    var foregroundColor: String = ""
    var backgroundColor: String = ""
    var borderColor: String = ""
    var tintColor: String = ""
    var alignment: String = ""
    var buttonStyle: String = ""
    var controlSize: String = ""
    var selectedOption: String = ""
    var options: [String] = []
    var axis: String = "vertical"
    var lineLimit: Int? = nil

    // Event handlers pinned as Chamois `HostRoot`s (explicitly unpinned on `dispose()`)
    @ObservationIgnored private weak var runtime: ChamoisUIRuntime?
    @ObservationIgnored private var handlers: [String: HostRoot] = [:]
    @ObservationIgnored var isDisposed: Bool = false

    init(id: UInt64, kind: SwiftUINodeKind, runtime: ChamoisUIRuntime) {
        self.id = id
        self.kind = kind
        self.runtime = runtime
    }

    func setStringProp(_ key: String, _ val: String) {
        switch key {
        case "text": text = val
        case "title": title = val
        case "placeholder": placeholder = val
        case "systemName": systemName = val
        case "font": fontStyle = val
        case "weight": fontWeight = val
        case "color", "foreground": foregroundColor = val
        case "background", "bg": backgroundColor = val
        case "borderColor": borderColor = val
        case "tint": tintColor = val
        case "alignment": alignment = val
        case "buttonStyle": buttonStyle = val
        case "controlSize": controlSize = val
        case "selection": selectedOption = val
        case "axis": axis = val
        case "lineLimit": lineLimit = Int(val)
        default: break
        }
    }

    func clearProp(_ key: String) {
        switch key {
        case "text": text = ""
        case "title": title = ""
        case "placeholder": placeholder = ""
        case "systemName": systemName = ""
        case "font": fontStyle = ""
        case "weight": fontWeight = ""
        case "color", "foreground": foregroundColor = ""
        case "background", "bg": backgroundColor = ""
        case "borderColor": borderColor = ""
        case "tint": tintColor = ""
        case "alignment": alignment = ""
        case "buttonStyle": buttonStyle = ""
        case "controlSize": controlSize = ""
        case "selection": selectedOption = ""
        case "options": options = []
        case "axis": axis = "vertical"
        case "lineLimit": lineLimit = nil
        default: break
        }
    }

    func setStringList(_ key: String, _ joined: String) {
        if key == "options" {
            options = joined.isEmpty ? [] : joined.split(separator: "\u{1F}", omittingEmptySubsequences: false).map(String.init)
        }
    }

    func beginChildren() {
        stagedChildren.removeAll(keepingCapacity: true)
    }

    func pushChild(_ child: SwiftUINode) {
        stagedChildren.append(child)
    }

    func commitChildren() {
        children = stagedChildren
        stagedChildren.removeAll(keepingCapacity: true)
    }

    func setHandler(_ name: String, value: JSValue, on vm: JSVM) {
        if let existing = handlers.removeValue(forKey: name) {
            vm.unpinRoot(existing)
            runtime?.pinnedRootCount -= 1
        }
        let root = vm.pinRoot(value)
        handlers[name] = root
        runtime?.pinnedRootCount += 1
    }

    func clearHandler(_ name: String, on vm: JSVM) {
        if let existing = handlers.removeValue(forKey: name) {
            vm.unpinRoot(existing)
            runtime?.pinnedRootCount -= 1
        }
    }

    var hasTapHandler: Bool { handlers["onTap"] != nil }

    func invokeHandler(_ name: String, arg: JSValue? = nil) {
        guard !isDisposed, let root = handlers[name], let runtime else { return }
        runtime.dispatchEvent(root: root, arg: arg)
    }

    func invokeStringHandler(_ name: String, _ str: String) {
        guard !isDisposed, let root = handlers[name], let runtime else { return }
        runtime.dispatchStringEvent(root: root, value: str)
    }

    func dispose(on vm: JSVM?) {
        guard !isDisposed else { return }
        isDisposed = true
        if let vm {
            for (_, root) in handlers {
                vm.unpinRoot(root)
                runtime?.pinnedRootCount -= 1
            }
        }
        handlers.removeAll()
        children.removeAll()
        stagedChildren.removeAll()
        runtime?.activeNodeCount = Swift.max(0, (runtime?.activeNodeCount ?? 1) - 1)
    }
}

/// Manages the live Chamois VM, TSX transpiler, zero-copy `SwiftUINode` host bridge,
/// synchronous `@MainActor` event dispatch, and real-time reconciler telemetry.
@MainActor
final class ChamoisUIRuntime: ObservableObject {
    @Published var sourceCode: String = ChamoisUIPresets.counter.code
    @Published var selectedPreset: ChamoisUIPreset = ChamoisUIPresets.counter
    @Published var rootNode: SwiftUINode!

    // Live telemetry
    @Published var compileTimeNs: UInt64 = 0
    @Published var lastReconcileNs: UInt64 = 0
    @Published var lastMutationCount: Int = 0
    @Published var totalRenders: Int = 0
    @Published var activeNodeCount: Int = 0
    @Published var pinnedRootCount: Int = 0
    @Published var heapNurseryBytes: Int = 0
    @Published var heapOldBytes: Int = 0
    @Published var fuelBudget: Int64 = 10_000_000
    @Published var errorMessage: String? = nil
    @Published var transpiledSource: String = ""
    @Published var showTranspiledSheet: Bool = false

    private var vm: JSVM?
    private var nextNodeId: UInt64 = 1
    private var liveNodes: [SwiftUINode] = []

    init(autoCompile: Bool = true) {
        self.rootNode = SwiftUINode(id: 0, kind: .root, runtime: self)
        if autoCompile {
            applyPreset(ChamoisUIPresets.counter)
        }
    }

    func applyPreset(_ preset: ChamoisUIPreset) {
        selectedPreset = preset
        sourceCode = preset.code
        compileAndMount()
    }

    func compileAndMount() {
        errorMessage = nil
        let t0 = DispatchTime.now().uptimeNanoseconds

        let fullProgram = ReconcilerRuntime.source + "\n" + sourceCode + "\nrenderRoot(App);\n"
        let bytecode: BytecodeModule
        do {
            bytecode = try JSCompiler.compile(
                fullProgram,
                moduleName: "app.tsx",
                language: .tsx,
                jsx: JSXOptions(runtime: .classic, factory: "__h", fragment: "__Fragment")
            )
        } catch {
            errorMessage = "Compile error: \(error)"
            return
        }
        let tCompiled = DispatchTime.now().uptimeNanoseconds
        compileTimeNs = tCompiled &- t0

        let userFunctions = bytecode.functions.filter { !$0.name.hasPrefix("__") }
        let summaryLines = [
            "// Compiled directly by Chamois JSCompiler (.tsx -> .chbc v2)",
            "// Functions: \(bytecode.functions.count) total (\(userFunctions.count) user), Strings: \(bytecode.strings.count), Atoms: \(bytecode.atoms.count)",
            ""
        ] + bytecode.functions.enumerated().map { idx, fn in
            "fn[\(idx)] \(fn.name)(\(fn.numParams) params): \(fn.code.count) insns, \(fn.numRegs) regs"
        }
        transpiledSource = summaryLines.joined(separator: "\n")

        // Tear down prior VM and nodes cleanly before installing the new tree
        tearDownVM()

        do {
            let newVM = JSVM(nurseryBytes: 2 * 1024 * 1024, oldSemiSpaceBytes: 8 * 1024 * 1024)
            newVM.setFuelBudget(fuelBudget > 0 ? fuelBudget : nil)
            try registerBridge(on: newVM)

            let freshRoot = SwiftUINode(id: 0, kind: .root, runtime: self)
            self.rootNode = freshRoot
            self.vm = newVM
            self.activeNodeCount = 0
            self.pinnedRootCount = 0
            self.totalRenders = 0

            let tMount0 = DispatchTime.now().uptimeNanoseconds
            let loaded = try newVM.loadModule(bytecode, sourceURL: "app.tsx")
            let mutationsVal = try newVM.run(loaded)
            let tMount1 = DispatchTime.now().uptimeNanoseconds

            lastReconcileNs = tMount1 &- tMount0
            lastMutationCount = Int(mutationsVal.asNumber ?? 0)
            totalRenders = 1
            heapNurseryBytes = newVM.heap.nurseryUsedBytes
            heapOldBytes = newVM.heap.oldUsedBytes
            errorMessage = nil
        } catch {
            errorMessage = "\(error)"
        }
    }

    private func tearDownVM() {
        if let oldVM = vm {
            let unmountFn = oldVM.getGlobal("__chamoisUnmountRoot")
            if oldVM.isCallable(unmountFn) {
                _ = try? oldVM.call(unmountFn, thisVal: .undefined, args: [])
            }
            for node in liveNodes {
                node.dispose(on: oldVM)
            }
        }
        liveNodes.removeAll()
        vm = nil
    }

    func dispatchEvent(root: HostRoot, arg: JSValue?) {
        guard let vm else { return }
        vm.setFuelBudget(fuelBudget > 0 ? fuelBudget : nil)
        let t0 = DispatchTime.now().uptimeNanoseconds
        do {
            let fn = vm.getRoot(root)
            let args: [JSValue] = arg.map { [$0] } ?? []
            _ = try vm.call(fn, thisVal: .undefined, args: args)
            let t1 = DispatchTime.now().uptimeNanoseconds
            lastReconcileNs = t1 &- t0
            totalRenders += 1
            if let muts = vm.getGlobal("__mutationCount").asNumber {
                lastMutationCount = Int(muts)
            }
            heapNurseryBytes = vm.heap.nurseryUsedBytes
            heapOldBytes = vm.heap.oldUsedBytes
            errorMessage = nil
        } catch {
            errorMessage = "\(error)"
        }
    }

    func dispatchStringEvent(root: HostRoot, value: String) {
        guard let vm else { return }
        vm.setFuelBudget(fuelBudget > 0 ? fuelBudget : nil)
        let t0 = DispatchTime.now().uptimeNanoseconds
        do {
            let jsStr = try vm.allocString(value)
            let strPin = vm.pinRoot(jsStr)
            defer { vm.unpinRoot(strPin) }
            let fn = vm.getRoot(root)
            _ = try vm.call(fn, thisVal: .undefined, args: [vm.getRoot(strPin)])
            let t1 = DispatchTime.now().uptimeNanoseconds
            lastReconcileNs = t1 &- t0
            totalRenders += 1
            if let muts = vm.getGlobal("__mutationCount").asNumber {
                lastMutationCount = Int(muts)
            }
            heapNurseryBytes = vm.heap.nurseryUsedBytes
            heapOldBytes = vm.heap.oldUsedBytes
            errorMessage = nil
        } catch {
            errorMessage = "\(error)"
        }
    }

    // MARK: - Zero-Copy ChamoisSeam Registration

    private func registerBridge(on vm: JSVM) throws {
        try vm.registerClass(SwiftUINode.self, installGlobal: false) { cls in
            // Direct @convention(c) C-ABI fast properties (`CH_PIC_FAST_ACCESSOR`, ~9 ns reads / 4 ns writes)
            try cls.fastProperty("spacing",
                get: { ptr in MainActor.assumeIsolated { JSValue.number(Unmanaged<SwiftUINode>.fromOpaque(ptr!).takeUnretainedValue().spacing).raw } },
                set: { ptr, raw in MainActor.assumeIsolated { Unmanaged<SwiftUINode>.fromOpaque(ptr!).takeUnretainedValue().spacing = JSValue(raw: raw).asNumber ?? .nan } })
            try cls.fastProperty("padding",
                get: { ptr in MainActor.assumeIsolated { JSValue.number(Unmanaged<SwiftUINode>.fromOpaque(ptr!).takeUnretainedValue().padding).raw } },
                set: { ptr, raw in MainActor.assumeIsolated { Unmanaged<SwiftUINode>.fromOpaque(ptr!).takeUnretainedValue().padding = JSValue(raw: raw).asNumber ?? .nan } })
            try cls.fastProperty("paddingH",
                get: { ptr in MainActor.assumeIsolated { JSValue.number(Unmanaged<SwiftUINode>.fromOpaque(ptr!).takeUnretainedValue().paddingH).raw } },
                set: { ptr, raw in MainActor.assumeIsolated { Unmanaged<SwiftUINode>.fromOpaque(ptr!).takeUnretainedValue().paddingH = JSValue(raw: raw).asNumber ?? .nan } })
            try cls.fastProperty("paddingV",
                get: { ptr in MainActor.assumeIsolated { JSValue.number(Unmanaged<SwiftUINode>.fromOpaque(ptr!).takeUnretainedValue().paddingV).raw } },
                set: { ptr, raw in MainActor.assumeIsolated { Unmanaged<SwiftUINode>.fromOpaque(ptr!).takeUnretainedValue().paddingV = JSValue(raw: raw).asNumber ?? .nan } })
            try cls.fastProperty("cornerRadius",
                get: { ptr in MainActor.assumeIsolated { JSValue.number(Unmanaged<SwiftUINode>.fromOpaque(ptr!).takeUnretainedValue().cornerRadius).raw } },
                set: { ptr, raw in MainActor.assumeIsolated { Unmanaged<SwiftUINode>.fromOpaque(ptr!).takeUnretainedValue().cornerRadius = JSValue(raw: raw).asNumber ?? .nan } })
            try cls.fastProperty("fontSize",
                get: { ptr in MainActor.assumeIsolated { JSValue.number(Unmanaged<SwiftUINode>.fromOpaque(ptr!).takeUnretainedValue().fontSize).raw } },
                set: { ptr, raw in MainActor.assumeIsolated { Unmanaged<SwiftUINode>.fromOpaque(ptr!).takeUnretainedValue().fontSize = JSValue(raw: raw).asNumber ?? .nan } })
            try cls.fastProperty("opacity",
                get: { ptr in MainActor.assumeIsolated { JSValue.number(Unmanaged<SwiftUINode>.fromOpaque(ptr!).takeUnretainedValue().opacity).raw } },
                set: { ptr, raw in MainActor.assumeIsolated { Unmanaged<SwiftUINode>.fromOpaque(ptr!).takeUnretainedValue().opacity = JSValue(raw: raw).asNumber ?? .nan } })
            try cls.fastProperty("scale",
                get: { ptr in MainActor.assumeIsolated { JSValue.number(Unmanaged<SwiftUINode>.fromOpaque(ptr!).takeUnretainedValue().scale).raw } },
                set: { ptr, raw in MainActor.assumeIsolated { Unmanaged<SwiftUINode>.fromOpaque(ptr!).takeUnretainedValue().scale = JSValue(raw: raw).asNumber ?? .nan } })
            try cls.fastProperty("rotation",
                get: { ptr in MainActor.assumeIsolated { JSValue.number(Unmanaged<SwiftUINode>.fromOpaque(ptr!).takeUnretainedValue().rotation).raw } },
                set: { ptr, raw in MainActor.assumeIsolated { Unmanaged<SwiftUINode>.fromOpaque(ptr!).takeUnretainedValue().rotation = JSValue(raw: raw).asNumber ?? .nan } })
            try cls.fastProperty("width",
                get: { ptr in MainActor.assumeIsolated { JSValue.number(Unmanaged<SwiftUINode>.fromOpaque(ptr!).takeUnretainedValue().width).raw } },
                set: { ptr, raw in MainActor.assumeIsolated { Unmanaged<SwiftUINode>.fromOpaque(ptr!).takeUnretainedValue().width = JSValue(raw: raw).asNumber ?? .nan } })
            try cls.fastProperty("height",
                get: { ptr in MainActor.assumeIsolated { JSValue.number(Unmanaged<SwiftUINode>.fromOpaque(ptr!).takeUnretainedValue().height).raw } },
                set: { ptr, raw in MainActor.assumeIsolated { Unmanaged<SwiftUINode>.fromOpaque(ptr!).takeUnretainedValue().height = JSValue(raw: raw).asNumber ?? .nan } })
            try cls.fastProperty("minWidth",
                get: { ptr in MainActor.assumeIsolated { JSValue.number(Unmanaged<SwiftUINode>.fromOpaque(ptr!).takeUnretainedValue().minWidth).raw } },
                set: { ptr, raw in MainActor.assumeIsolated { Unmanaged<SwiftUINode>.fromOpaque(ptr!).takeUnretainedValue().minWidth = JSValue(raw: raw).asNumber ?? .nan } })
            try cls.fastProperty("maxWidth",
                get: { ptr in MainActor.assumeIsolated { JSValue.number(Unmanaged<SwiftUINode>.fromOpaque(ptr!).takeUnretainedValue().maxWidth).raw } },
                set: { ptr, raw in MainActor.assumeIsolated { Unmanaged<SwiftUINode>.fromOpaque(ptr!).takeUnretainedValue().maxWidth = JSValue(raw: raw).asNumber ?? .nan } })
            try cls.fastProperty("value",
                get: { ptr in MainActor.assumeIsolated { JSValue.number(Unmanaged<SwiftUINode>.fromOpaque(ptr!).takeUnretainedValue().value).raw } },
                set: { ptr, raw in MainActor.assumeIsolated { Unmanaged<SwiftUINode>.fromOpaque(ptr!).takeUnretainedValue().value = JSValue(raw: raw).asNumber ?? .nan } })
            try cls.fastProperty("min",
                get: { ptr in MainActor.assumeIsolated { JSValue.number(Unmanaged<SwiftUINode>.fromOpaque(ptr!).takeUnretainedValue().min).raw } },
                set: { ptr, raw in MainActor.assumeIsolated { Unmanaged<SwiftUINode>.fromOpaque(ptr!).takeUnretainedValue().min = JSValue(raw: raw).asNumber ?? .nan } })
            try cls.fastProperty("max",
                get: { ptr in MainActor.assumeIsolated { JSValue.number(Unmanaged<SwiftUINode>.fromOpaque(ptr!).takeUnretainedValue().max).raw } },
                set: { ptr, raw in MainActor.assumeIsolated { Unmanaged<SwiftUINode>.fromOpaque(ptr!).takeUnretainedValue().max = JSValue(raw: raw).asNumber ?? .nan } })
            try cls.fastProperty("step",
                get: { ptr in MainActor.assumeIsolated { JSValue.number(Unmanaged<SwiftUINode>.fromOpaque(ptr!).takeUnretainedValue().step).raw } },
                set: { ptr, raw in MainActor.assumeIsolated { Unmanaged<SwiftUINode>.fromOpaque(ptr!).takeUnretainedValue().step = JSValue(raw: raw).asNumber ?? .nan } })
            try cls.fastProperty("borderWidth",
                get: { ptr in MainActor.assumeIsolated { JSValue.number(Unmanaged<SwiftUINode>.fromOpaque(ptr!).takeUnretainedValue().borderWidth).raw } },
                set: { ptr, raw in MainActor.assumeIsolated { Unmanaged<SwiftUINode>.fromOpaque(ptr!).takeUnretainedValue().borderWidth = JSValue(raw: raw).asNumber ?? .nan } })
            try cls.fastProperty("shadowRadius",
                get: { ptr in MainActor.assumeIsolated { JSValue.number(Unmanaged<SwiftUINode>.fromOpaque(ptr!).takeUnretainedValue().shadowRadius).raw } },
                set: { ptr, raw in MainActor.assumeIsolated { Unmanaged<SwiftUINode>.fromOpaque(ptr!).takeUnretainedValue().shadowRadius = JSValue(raw: raw).asNumber ?? .nan } })

            // Hot boolean fast properties
            try cls.fastProperty("isOn",
                get: { ptr in MainActor.assumeIsolated { JSValue.bool(Unmanaged<SwiftUINode>.fromOpaque(ptr!).takeUnretainedValue().isOn).raw } },
                set: { ptr, raw in MainActor.assumeIsolated { Unmanaged<SwiftUINode>.fromOpaque(ptr!).takeUnretainedValue().isOn = (JSValue(raw: raw) == .bool(true)) } })
            try cls.fastProperty("isPresented",
                get: { ptr in MainActor.assumeIsolated { JSValue.bool(Unmanaged<SwiftUINode>.fromOpaque(ptr!).takeUnretainedValue().isPresented).raw } },
                set: { ptr, raw in MainActor.assumeIsolated { Unmanaged<SwiftUINode>.fromOpaque(ptr!).takeUnretainedValue().isPresented = (JSValue(raw: raw) == .bool(true)) } })
            try cls.fastProperty("disabled",
                get: { ptr in MainActor.assumeIsolated { JSValue.bool(Unmanaged<SwiftUINode>.fromOpaque(ptr!).takeUnretainedValue().disabled).raw } },
                set: { ptr, raw in MainActor.assumeIsolated { Unmanaged<SwiftUINode>.fromOpaque(ptr!).takeUnretainedValue().disabled = (JSValue(raw: raw) == .bool(true)) } })
            try cls.fastProperty("bold",
                get: { ptr in MainActor.assumeIsolated { JSValue.bool(Unmanaged<SwiftUINode>.fromOpaque(ptr!).takeUnretainedValue().bold).raw } },
                set: { ptr, raw in MainActor.assumeIsolated { Unmanaged<SwiftUINode>.fromOpaque(ptr!).takeUnretainedValue().bold = (JSValue(raw: raw) == .bool(true)) } })
            try cls.fastProperty("monospaced",
                get: { ptr in MainActor.assumeIsolated { JSValue.bool(Unmanaged<SwiftUINode>.fromOpaque(ptr!).takeUnretainedValue().monospaced).raw } },
                set: { ptr, raw in MainActor.assumeIsolated { Unmanaged<SwiftUINode>.fromOpaque(ptr!).takeUnretainedValue().monospaced = (JSValue(raw: raw) == .bool(true)) } })
            try cls.fastProperty("fillWidth",
                get: { ptr in MainActor.assumeIsolated { JSValue.bool(Unmanaged<SwiftUINode>.fromOpaque(ptr!).takeUnretainedValue().fillWidth).raw } },
                set: { ptr, raw in MainActor.assumeIsolated { Unmanaged<SwiftUINode>.fromOpaque(ptr!).takeUnretainedValue().fillWidth = (JSValue(raw: raw) == .bool(true)) } })
            try cls.fastProperty("fillHeight",
                get: { ptr in MainActor.assumeIsolated { JSValue.bool(Unmanaged<SwiftUINode>.fromOpaque(ptr!).takeUnretainedValue().fillHeight).raw } },
                set: { ptr, raw in MainActor.assumeIsolated { Unmanaged<SwiftUINode>.fromOpaque(ptr!).takeUnretainedValue().fillHeight = (JSValue(raw: raw) == .bool(true)) } })

            // Tree & string prop methods
            try cls.method("setStringProp") { (node: SwiftUINode, key: String, val: String) -> Bool in
                MainActor.assumeIsolated { node.setStringProp(key, val) }
                return true
            }
            try cls.method("setStringList") { (node: SwiftUINode, key: String, joined: String) -> Bool in
                MainActor.assumeIsolated { node.setStringList(key, joined) }
                return true
            }
            try cls.voidMethod("clearProp") { (node: SwiftUINode, key: String) in
                MainActor.assumeIsolated { node.clearProp(key) }
            }
            try cls.method("setHandler") { [weak vm] (node: SwiftUINode, name: String, fnVal: JSValue) -> Bool in
                guard let vm else { return false }
                MainActor.assumeIsolated { node.setHandler(name, value: fnVal, on: vm) }
                return true
            }
            try cls.voidMethod("clearHandler") { [weak vm] (node: SwiftUINode, name: String) in
                guard let vm else { return }
                MainActor.assumeIsolated { node.clearHandler(name, on: vm) }
            }
            try cls.voidMethod("beginChildren") { (node: SwiftUINode) in
                MainActor.assumeIsolated { node.beginChildren() }
            }
            try cls.voidMethod("pushChild") { [weak vm] (node: SwiftUINode, childVal: JSValue) in
                guard let vm, let child = vm.unwrapHostObject(childVal, as: SwiftUINode.self) else { return }
                MainActor.assumeIsolated { node.pushChild(child) }
            }
            try cls.voidMethod("commitChildren") { (node: SwiftUINode) in
                MainActor.assumeIsolated { node.commitChildren() }
            }
            try cls.method("childCount") { (node: SwiftUINode) -> Int in
                MainActor.assumeIsolated { node.children.count }
            }
            try cls.method("childAt") { [weak vm] (node: SwiftUINode, idx: Int) -> JSValue in
                guard let vm else { return .undefined }
                let child: SwiftUINode? = MainActor.assumeIsolated {
                    (idx >= 0 && idx < node.children.count) ? node.children[idx] : nil
                }
                guard let child else { return .undefined }
                return try vm.bridgeObject(child)
            }
            try cls.voidMethod("dispose") { [weak vm] (node: SwiftUINode) in
                MainActor.assumeIsolated { node.dispose(on: vm) }
            }
        }

        // Global host hooks invoked by ReconcilerRuntime
        let createNodeFn = try vm.registerNativeFunction { [weak self] vm, _, args in
            guard let self else { return .undefined }
            let typeName = args.count > 0 ? (vm.readString(args[0]) ?? "Unknown") : "Unknown"
            let node = MainActor.assumeIsolated { () -> SwiftUINode in
                let id = self.nextNodeId
                self.nextNodeId += 1
                let kind = SwiftUINodeKind(rawValue: typeName) ?? .unknown
                let n = SwiftUINode(id: id, kind: kind, runtime: self)
                self.liveNodes.append(n)
                self.activeNodeCount += 1
                return n
            }
            return try vm.bridgeObject(node)
        }
        try vm.setGlobal("__chamoisCreateNode", createNodeFn)

        let getRootFn = try vm.registerNativeFunction { [weak self] vm, _, _ in
            guard let self else { return .undefined }
            let root = MainActor.assumeIsolated { self.rootNode! }
            return try vm.bridgeObject(root)
        }
        try vm.setGlobal("__chamoisGetRootNode", getRootFn)

        let withAnimFn = try vm.registerNativeFunction { vm, _, args in
            guard args.count >= 2 else { return .undefined }
            let styleName = vm.readString(args[0]) ?? "spring"
            let callbackPin = vm.pinRoot(args[1])
            defer { vm.unpinRoot(callbackPin) }
            let anim = Self.parseAnimation(styleName)
            var thrown: Error? = nil
            MainActor.assumeIsolated {
                SwiftUI.withAnimation(anim) {
                    do {
                        _ = try vm.call(vm.getRoot(callbackPin), thisVal: .undefined, args: [])
                    } catch {
                        thrown = error
                    }
                }
            }
            if let thrown { throw thrown }
            return .undefined
        }
        try vm.setGlobal("__chamoisWithAnimation", withAnimFn)
    }

    private static func parseAnimation(_ name: String) -> Animation {
        switch name.lowercased() {
        case "bouncy": return .bouncy(duration: 0.4)
        case "snappy": return .snappy(duration: 0.25)
        case "smooth": return .smooth(duration: 0.35)
        case "easeinout": return .easeInOut(duration: 0.25)
        case "linear": return .linear(duration: 0.2)
        default: return .spring(response: 0.36, dampingFraction: 0.72)
        }
    }

    func formatThousands(_ n: UInt64) -> String {
        let s = String(n)
        var out = ""
        let len = s.count
        for (idx, ch) in s.enumerated() {
            if idx > 0 && (len - idx) % 3 == 0 { out.append(",") }
            out.append(ch)
        }
        return out
    }

    func formatNs(_ ns: UInt64) -> String {
        "\(formatThousands(ns)) ns"
    }
}
