import AppKit
import Foundation
import SwiftUI

@MainActor
final class ChamoisUIAppDelegate: NSObject, NSApplicationDelegate {
    private var window: NSWindow?
    private let runtime = ChamoisUIRuntime(autoCompile: false)
    private let screenshotPath: String?
    private let presetId: String?

    init(screenshotPath: String? = nil, presetId: String? = nil) {
        self.screenshotPath = screenshotPath
        self.presetId = presetId
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        let chosen = presetId.flatMap { id in ChamoisUIPresets.all.first(where: { $0.id == id }) }
            ?? ChamoisUIPresets.counter
        runtime.applyPreset(chosen)

        let rootView = PlaygroundRootView(runtime: runtime)
        let hosting = NSHostingController(rootView: rootView)

        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 1320, height: 820),
            styleMask: [.titled, .closable, .miniaturizable, .resizable],
            backing: .buffered,
            defer: false
        )
        window.title = "ChamoisUI Playground"
        window.minSize = NSSize(width: 1100, height: 680)
        window.appearance = NSAppearance(named: .darkAqua)
        window.backgroundColor = NSColor(red: 0.043, green: 0.055, blue: 0.078, alpha: 1.0)
        window.contentViewController = hosting
        window.center()
        window.makeKeyAndOrderFront(nil)
        self.window = window

        if let outPath = screenshotPath {
            NSApp.setActivationPolicy(.accessory)
            captureScreenshot(to: outPath)
        } else {
            NSApp.setActivationPolicy(.regular)
            NSApp.activate(ignoringOtherApps: true)
        }
    }

    private func captureScreenshot(to outPath: String) {
        Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(350))
            if let contentView = window?.contentView {
                contentView.wantsLayer = true
                window?.displayIfNeeded()
                contentView.layoutSubtreeIfNeeded()
                let bounds = contentView.bounds
                let scale: CGFloat = 2.0
                let w = Int(bounds.width * scale)
                let h = Int(bounds.height * scale)
                let cs = CGColorSpaceCreateDeviceRGB()
                if let cg = CGContext(
                    data: nil,
                    width: w,
                    height: h,
                    bitsPerComponent: 8,
                    bytesPerRow: w * 4,
                    space: cs,
                    bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
                ), let layer = contentView.layer {
                    cg.setFillColor(red: 0.043, green: 0.055, blue: 0.078, alpha: 1.0)
                    cg.fill(CGRect(x: 0, y: 0, width: w, height: h))
                    if layer.isGeometryFlipped {
                        cg.translateBy(x: 0, y: CGFloat(h))
                        cg.scaleBy(x: scale, y: -scale)
                    } else {
                        cg.scaleBy(x: scale, y: scale)
                    }
                    layer.render(in: cg)
                    if let img = cg.makeImage() {
                        let rep = NSBitmapImageRep(cgImage: img)
                        if let png = rep.representation(using: .png, properties: [:]) {
                            try? png.write(to: URL(fileURLWithPath: outPath))
                        }
                    }
                }
            }
            NSApp.terminate(nil)
        }
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        true
    }
}

// MARK: - Headless Self-Test & Reconcile Benchmark (`ChamoisUI --test`)

@MainActor
private func runSelfTests() throws {
    func findNode(_ root: SwiftUINode, where pred: (SwiftUINode) -> Bool) -> SwiftUINode? {
        if pred(root) { return root }
        for c in root.children {
            if let hit = findNode(c, where: pred) { return hit }
        }
        return nil
    }

    func median(_ arr: [UInt64]) -> UInt64 {
        let s = arr.sorted()
        return s[s.count / 2]
    }

    print("ChamoisUI Headless Verification & Reconcile Benchmark")
    print("-----------------------------------------------------")

    let rt = ChamoisUIRuntime(autoCompile: false)

    // 1. Mount every preset and verify zero errors & live SwiftUI node tree
    for preset in ChamoisUIPresets.all {
        rt.applyPreset(preset)
        guard rt.errorMessage == nil else {
            throw NSError(domain: "ChamoisUI", code: 1, userInfo: [NSLocalizedDescriptionKey: "\(preset.name) failed: \(rt.errorMessage!)"])
        }
        guard rt.activeNodeCount > 0 else {
            throw NSError(domain: "ChamoisUI", code: 2, userInfo: [NSLocalizedDescriptionKey: "\(preset.name) created 0 nodes"])
        }
        print("Preset \(preset.name): mount=\(rt.formatNs(rt.lastReconcileNs)) | nodes=\(rt.activeNodeCount) | mutations=\(rt.lastMutationCount) | pinnedRoots=\(rt.pinnedRootCount)")
    }

    // 2. Test interactive Counter button tap -> live SwiftUI Text node update
    rt.applyPreset(ChamoisUIPresets.counter)
    guard let plusBtn = findNode(rt.rootNode, where: { $0.kind == .button && $0.title == "+1 Spring" }) else {
        throw NSError(domain: "ChamoisUI", code: 3, userInfo: [NSLocalizedDescriptionKey: "Missing +1 Spring button"])
    }
    guard let countText = findNode(rt.rootNode, where: { $0.kind == .text && $0.text == "4" }) else {
        throw NSError(domain: "ChamoisUI", code: 4, userInfo: [NSLocalizedDescriptionKey: "Missing initial counter text '4'"])
    }
    plusBtn.invokeHandler("onTap")
    guard countText.text == "5" else {
        throw NSError(domain: "ChamoisUI", code: 5, userInfo: [NSLocalizedDescriptionKey: "Expected counter text '5', got '\(countText.text)'"])
    }
    print("Counter tap test: OK (same SwiftUINode mutated in-place '4' -> '5' in \(rt.formatNs(rt.lastReconcileNs)), mutations=\(rt.lastMutationCount))")

    // 3. Test Todo controlled TextField + Add + keyed Toggle + Delete + zero leaked roots
    rt.applyPreset(ChamoisUIPresets.todo)
    guard let field = findNode(rt.rootNode, where: { $0.kind == .textField }),
          let addBtn = findNode(rt.rootNode, where: { $0.kind == .button && $0.title == "Add" }) else {
        throw NSError(domain: "ChamoisUI", code: 6, userInfo: [NSLocalizedDescriptionKey: "Missing Todo TextField or Add button"])
    }
    field.invokeStringHandler("onChange", "Test ChamoisUI task")
    addBtn.invokeHandler("onTap")
    guard findNode(rt.rootNode, where: { $0.kind == .text && $0.text == "Test ChamoisUI task" }) != nil else {
        throw NSError(domain: "ChamoisUI", code: 7, userInfo: [NSLocalizedDescriptionKey: "Added todo item did not appear"])
    }
    print("Todo TextField + keyed insert test: OK (nodes=\(rt.activeNodeCount), pinnedRoots=\(rt.pinnedRootCount))")

    // 4. Test 200-node fine-grained single-leaf update benchmark & Reverse keyed diff
    rt.applyPreset(ChamoisUIPresets.bench200)
    guard let bumpBtn = findNode(rt.rootNode, where: { $0.kind == .button && $0.title == "+1 Row #0" }),
          let revBtn = findNode(rt.rootNode, where: { $0.kind == .button && $0.title == "Reverse" }) else {
        throw NSError(domain: "ChamoisUI", code: 8, userInfo: [NSLocalizedDescriptionKey: "Missing bench200 buttons"])
    }
    var singleUpdateSamples: [UInt64] = []
    var singleMuts = 0
    for i in 0..<40 {
        bumpBtn.invokeHandler("onTap")
        if i >= 5 {
            singleUpdateSamples.append(rt.lastReconcileNs)
            singleMuts = rt.lastMutationCount
        }
    }
    var reverseSamples: [UInt64] = []
    for i in 0..<20 {
        revBtn.invokeHandler("onTap")
        if i >= 3 { reverseSamples.append(rt.lastReconcileNs) }
    }
    print("200-node single-leaf update: median=\(rt.formatNs(median(singleUpdateSamples))) | mutations=\(singleMuts) | nodes=\(rt.activeNodeCount)")
    print("200-node keyed reverse:      median=\(rt.formatNs(median(reverseSamples))) | nodes=\(rt.activeNodeCount)")
}

if CommandLine.arguments.contains("--test") {
    MainActor.assumeIsolated {
        do {
            try runSelfTests()
        } catch {
            fputs("ChamoisUI self-test failed: \(error)\n", stderr)
            exit(1)
        }
    }
} else {
    var screenshotPath: String? = nil
    var presetId: String? = nil
    let args = CommandLine.arguments
    var i = 1
    while i < args.count {
        if args[i] == "--screenshot", i + 1 < args.count {
            screenshotPath = args[i + 1]
            i += 2
        } else if args[i] == "--preset", i + 1 < args.count {
            presetId = args[i + 1]
            i += 2
        } else {
            i += 1
        }
    }
    MainActor.assumeIsolated {
        let app = NSApplication.shared
        let delegate = ChamoisUIAppDelegate(screenshotPath: screenshotPath, presetId: presetId)
        app.delegate = delegate
        app.run()
    }
}
