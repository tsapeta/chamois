import AppKit
import Chamois
import Foundation
import SwiftUI

@MainActor
final class StudioAppDelegate: NSObject, NSApplicationDelegate {
    private var window: NSWindow?
    private let engine = StudioEngine()
    private let screenshotPath: String?
    private let screenshotPresetId: String?
    private let screenshotUseAOT: Bool

    init(screenshotPath: String? = nil, screenshotPresetId: String? = nil, screenshotUseAOT: Bool = false) {
        self.screenshotPath = screenshotPath
        self.screenshotPresetId = screenshotPresetId
        self.screenshotUseAOT = screenshotUseAOT
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        if let presetId = screenshotPresetId,
           let preset = StudioPresets.all.first(where: { $0.id == presetId }) {
            engine.applyPreset(preset)
        }

        let rootView = StudioRootView(engine: engine)
        let hosting = NSHostingController(rootView: rootView)

        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 1320, height: 820),
            styleMask: [.titled, .closable, .miniaturizable, .resizable],
            backing: .buffered,
            defer: false
        )
        window.title = "Chamois Studio"
        window.minSize = NSSize(width: 1120, height: 680)
        window.appearance = NSAppearance(named: .darkAqua)
        window.backgroundColor = NSColor(red: 0.043, green: 0.055, blue: 0.078, alpha: 1.0)
        window.contentViewController = hosting
        window.center()
        window.makeKeyAndOrderFront(nil)
        self.window = window

        if let outPath = screenshotPath {
            NSApp.setActivationPolicy(.accessory)
            scheduleScreenshot(to: outPath, useAOT: screenshotUseAOT)
        } else {
            NSApp.setActivationPolicy(.regular)
            NSApp.activate(ignoringOtherApps: true)
        }
    }

    private func scheduleScreenshot(to outPath: String, useAOT: Bool) {
        Task { @MainActor in
            // Let initial SwiftUI layout and several real Interpreter frames settle.
            try? await Task.sleep(for: .milliseconds(500))
            if useAOT {
                engine.toggleAOT(true)
                // Wait for background Clang AOT compilation + several real AOT frames.
                for _ in 0..<60 {
                    try? await Task.sleep(for: .milliseconds(100))
                    if !engine.isCompilingAOT { break }
                }
                try? await Task.sleep(for: .milliseconds(500))
            }
            engine.renderTick(force: true)
            try? await Task.sleep(for: .milliseconds(60))

            if let contentView = window?.contentView {
                contentView.wantsLayer = true
                window?.displayIfNeeded()
                contentView.layoutSubtreeIfNeeded()
                let bounds = contentView.bounds
                let scale: CGFloat = 2.0
                let w = Int(bounds.width * scale)
                let h = Int(bounds.height * scale)
                let colorSpace = CGColorSpaceCreateDeviceRGB()
                if let cg = CGContext(
                    data: nil,
                    width: w,
                    height: h,
                    bitsPerComponent: 8,
                    bytesPerRow: w * 4,
                    space: colorSpace,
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
                    if let cgImage = cg.makeImage() {
                        let rep = NSBitmapImageRep(cgImage: cgImage)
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

if CommandLine.arguments.contains("--dump-c") {
    do {
        let targetId = CommandLine.arguments.last ?? "kaleidoscope"
        let preset = StudioPresets.all.first(where: { $0.id == targetId }) ?? StudioPresets.kaleidoscope
        let bc = try JSCompiler.compile(preset.code, moduleName: "\(preset.id).ts", language: .typeScript)
        for fn in bc.functions {
            print("=== fn \(fn.name) paramHints=\(fn.paramTypeHints) ===")
        }
        let c = try AOTEmitter.emitCModule(bc)
        print(c)
    } catch {
        fputs("dump failed: \(error)\n", stderr)
        exit(1)
    }
} else if CommandLine.arguments.contains("--benchmark") {
    do {
        try StudioEngine.runHeadlessBenchmark()
    } catch {
        fputs("Chamois Studio benchmark failed: \(error)\n", stderr)
        exit(1)
    }
} else {
    var screenshotPath: String? = nil
    var presetId: String? = nil
    var useAOT = false
    let args = CommandLine.arguments
    var idx = 1
    while idx < args.count {
        if args[idx] == "--screenshot", idx + 1 < args.count {
            screenshotPath = args[idx + 1]
            idx += 2
        } else if args[idx] == "--preset", idx + 1 < args.count {
            presetId = args[idx + 1]
            idx += 2
        } else if args[idx] == "--aot" {
            useAOT = true
            idx += 1
        } else {
            idx += 1
        }
    }
    MainActor.assumeIsolated {
        let app = NSApplication.shared
        let delegate = StudioAppDelegate(
            screenshotPath: screenshotPath,
            screenshotPresetId: presetId,
            screenshotUseAOT: useAOT
        )
        app.delegate = delegate
        app.run()
    }
}
