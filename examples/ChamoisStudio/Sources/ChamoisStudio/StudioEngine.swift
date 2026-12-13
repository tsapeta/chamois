import AppKit
import Chamois
import CoreGraphics
import Foundation

/// Live Swift model exposed directly to JS via `JSClass` with `@convention(c)`
/// fast C-ABI property accessors (`CH_PIC_FAST_ACCESSOR`, ~9 ns reads / 4 ns writes).
final class SceneParams {
    var speed: Double = 1.0
    var scale: Double = 1.0
    var intensity: Double = 1.0
    var hue: Double = 0.0
    var time: Double = 0.0
    var width: Double = 512.0
    var height: Double = 512.0
}

@MainActor
final class StudioEngine: ObservableObject {
    static let canvasWidth = 512
    static let canvasHeight = 512
    static let bufferBytes = canvasWidth * canvasHeight * 4 // 1 MiB RGBA

    @Published var selectedPreset: StudioPreset = StudioPresets.plasma
    @Published var sourceCode: String = StudioPresets.plasma.code
    @Published var aotEnabled: Bool = false
    @Published var isPlaying: Bool = true
    @Published var fuelBudget: Int64 = 50_000_000

    // Live Swift slider values (synced directly into `sceneParams` with zero JSON)
    @Published var param1: Double = 1.0 { didSet { sceneParams.speed = param1 } }
    @Published var param2: Double = 1.0 { didSet { sceneParams.scale = param2 } }
    @Published var param3: Double = 1.0 { didSet { sceneParams.intensity = param3 } }
    @Published var param4: Double = 0.0 { didSet { sceneParams.hue = param4 } }

    // Live telemetry
    @Published var isCompilingAOT: Bool = false
    @Published var frameTimeNs: UInt64 = 0
    @Published var interpBaselineNs: UInt64? = nil
    @Published var fps: Double = 0
    @Published var compileTimeMs: Double = 0
    @Published var aotKernelCount: Int = 0
    @Published var emittedCSource: String = ""
    @Published var heapNurseryBytes: Int = 0
    @Published var heapOldBytes: Int = 0
    @Published var lastFuelSpent: UInt64 = 0
    @Published var lastAbortTimeNs: UInt64 = 0
    @Published var statusError: String? = nil
    @Published var isFuelExceeded: Bool = false
    @Published var showCSourceSheet: Bool = false

    let sceneParams = SceneParams()
    private var vm: JSVM?
    private var keptAOTLibrary: CompiledAOTLibrary?
    private var renderFnRoot: HostRoot?
    private var paramsRoot: HostRoot?
    private var compileGeneration: Int = 0

    private var srcPixels: [UInt8]
    private var dstPixels: [UInt8]
    private let colorSpace = CGColorSpaceCreateDeviceRGB()

    // Smoothed timing stats
    private var startUptimeNs: UInt64 = DispatchTime.now().uptimeNanoseconds
    private var lastFrameWallNs: UInt64 = DispatchTime.now().uptimeNanoseconds
    private var lastStatsPublishNs: UInt64 = 0
    private var emaFrameTimeNs: Double = 0
    private var emaFps: Double = 0

    /// Direct callback into the `CALayer` view so 120 fps frame blits bypass SwiftUI diffing.
    var onFrameRendered: ((CGImage) -> Void)?
    private(set) var lastRenderedImage: CGImage?

    init() {
        self.srcPixels = Self.generateStudioTestImage(width: Self.canvasWidth, height: Self.canvasHeight)
        self.dstPixels = [UInt8](repeating: 0, count: Self.bufferBytes)
        applyPreset(StudioPresets.plasma, compileNow: true)
    }

    var speedupFactor: Double? {
        guard aotEnabled, let base = interpBaselineNs, frameTimeNs > 0, base > frameTimeNs else {
            return nil
        }
        return Double(base) / Double(frameTimeNs)
    }

    func applyPreset(_ preset: StudioPreset, compileNow: Bool = true) {
        selectedPreset = preset
        sourceCode = preset.code
        param1 = preset.defaultValues.0
        param2 = preset.defaultValues.1
        param3 = preset.defaultValues.2
        param4 = preset.defaultValues.3
        interpBaselineNs = nil
        emaFrameTimeNs = 0
        emaFps = 0
        frameTimeNs = 0
        fps = 0
        if compileNow {
            compileCurrentSource()
        }
    }

    func toggleAOT(_ enabled: Bool) {
        if enabled && !aotEnabled && frameTimeNs > 0 && statusError == nil {
            interpBaselineNs = frameTimeNs
        }
        if !enabled {
            interpBaselineNs = nil
        }
        aotEnabled = enabled
        emaFrameTimeNs = 0
        compileCurrentSource()
    }

    func compileCurrentSource() {
        compileGeneration += 1
        let gen = compileGeneration
        let code = sourceCode
        let useAOT = aotEnabled
        let budget = fuelBudget

        statusError = nil
        isFuelExceeded = false
        let t0 = DispatchTime.now().uptimeNanoseconds

        let bytecode: BytecodeModule
        let emittedC: String
        do {
            bytecode = try JSCompiler.compile(code, moduleName: "studio.ts", language: .typeScript)
            emittedC = try AOTEmitter.emitCModule(bytecode)
        } catch {
            statusError = "\(error)"
            emittedCSource = ""
            aotKernelCount = 0
            clearActiveVM()
            return
        }

        emittedCSource = emittedC
        aotKernelCount = countOccurrences(of: "Specialized hoisted TypedArray kernel", in: emittedC)

        if !useAOT {
            installCompiled(bytecode: bytecode, aotLib: nil, compileStartNs: t0, budget: budget)
            return
        }

        isCompilingAOT = true
        let prefix = "chamois_studio_\(gen)"
        Task.detached(priority: .userInitiated) {
            do {
                let lib = try ClangAOTDriver.compileAndLoad(
                    bytecode,
                    options: AOTEmitOptions(symbolPrefix: prefix)
                )
                await MainActor.run { [weak self] in
                    guard let self, self.compileGeneration == gen else { return }
                    self.isCompilingAOT = false
                    self.installCompiled(bytecode: bytecode, aotLib: lib, compileStartNs: t0, budget: budget)
                }
            } catch {
                await MainActor.run { [weak self] in
                    guard let self, self.compileGeneration == gen else { return }
                    self.isCompilingAOT = false
                    self.statusError = "C11 AOT compile error: \(error)"
                }
            }
        }
    }

    private func clearActiveVM() {
        if let vm, let r = renderFnRoot { vm.unpinRoot(r) }
        if let vm, let r = paramsRoot { vm.unpinRoot(r) }
        renderFnRoot = nil
        paramsRoot = nil
        vm = nil
        keptAOTLibrary = nil
    }

    private func installCompiled(
        bytecode: BytecodeModule,
        aotLib: CompiledAOTLibrary?,
        compileStartNs: UInt64,
        budget: Int64
    ) {
        do {
            let newVM = JSVM(nurseryBytes: 2 * 1024 * 1024, oldSemiSpaceBytes: 8 * 1024 * 1024)
            newVM.setFuelBudget(budget > 0 ? budget : nil)

            // Register Swift SceneParams class with direct @convention(c) fast C-ABI accessors (~9 ns reads).
            try newVM.registerClass(SceneParams.self) { cls in
                try cls.fastProperty(
                    "speed",
                    get: { ptr in JSValue.number(Unmanaged<SceneParams>.fromOpaque(ptr!).takeUnretainedValue().speed).raw },
                    set: { ptr, raw in if let d = JSValue(raw: raw).asNumber { Unmanaged<SceneParams>.fromOpaque(ptr!).takeUnretainedValue().speed = d } }
                )
                try cls.fastProperty(
                    "scale",
                    get: { ptr in JSValue.number(Unmanaged<SceneParams>.fromOpaque(ptr!).takeUnretainedValue().scale).raw },
                    set: { ptr, raw in if let d = JSValue(raw: raw).asNumber { Unmanaged<SceneParams>.fromOpaque(ptr!).takeUnretainedValue().scale = d } }
                )
                try cls.fastProperty(
                    "intensity",
                    get: { ptr in JSValue.number(Unmanaged<SceneParams>.fromOpaque(ptr!).takeUnretainedValue().intensity).raw },
                    set: { ptr, raw in if let d = JSValue(raw: raw).asNumber { Unmanaged<SceneParams>.fromOpaque(ptr!).takeUnretainedValue().intensity = d } }
                )
                try cls.fastProperty(
                    "hue",
                    get: { ptr in JSValue.number(Unmanaged<SceneParams>.fromOpaque(ptr!).takeUnretainedValue().hue).raw },
                    set: { ptr, raw in if let d = JSValue(raw: raw).asNumber { Unmanaged<SceneParams>.fromOpaque(ptr!).takeUnretainedValue().hue = d } }
                )
                try cls.fastProperty(
                    "time",
                    get: { ptr in JSValue.number(Unmanaged<SceneParams>.fromOpaque(ptr!).takeUnretainedValue().time).raw }
                )
                try cls.fastProperty(
                    "width",
                    get: { ptr in JSValue.number(Unmanaged<SceneParams>.fromOpaque(ptr!).takeUnretainedValue().width).raw }
                )
                try cls.fastProperty(
                    "height",
                    get: { ptr in JSValue.number(Unmanaged<SceneParams>.fromOpaque(ptr!).takeUnretainedValue().height).raw }
                )
            }

            let loaded = try newVM.loadModule(bytecode, sourceURL: "studio.ts")
            if let aotLib {
                try newVM.registerAOTModule(aotLib.modulePointer, for: loaded)
            }
            _ = try newVM.run(loaded)

            let renderFn = newVM.getGlobal("render")
            guard newVM.isCallable(renderFn) else {
                statusError = "Define a top-level function: render(dst: Uint8Array, src: Uint8Array, params: any): void"
                return
            }

            let wrappedParams = try newVM.bridgeObject(sceneParams)
            let newRenderRoot = newVM.pinRoot(renderFn)
            let newParamsRoot = newVM.pinRoot(wrappedParams)

            // Replace old VM before releasing old AOT library so dylibs stay live while VM exists.
            clearActiveVM()
            self.vm = newVM
            self.keptAOTLibrary = aotLib
            self.renderFnRoot = newRenderRoot
            self.paramsRoot = newParamsRoot

            let elapsedMs = Double(DispatchTime.now().uptimeNanoseconds - compileStartNs) / 1_000_000.0
            self.compileTimeMs = elapsedMs
            self.statusError = nil
            self.isFuelExceeded = false
            self.emaFrameTimeNs = 0
            // Render one immediate frame so pauses still show edits right away.
            renderTick(force: true)
        } catch {
            statusError = "\(error)"
        }
    }

    func renderTick(force: Bool = false) {
        guard force || isPlaying else { return }
        guard !isCompilingAOT, !isFuelExceeded, statusError == nil else { return }
        guard let vm, let renderFnRoot, let paramsRoot else { return }

        let nowWall = DispatchTime.now().uptimeNanoseconds
        let dtWall = nowWall &- lastFrameWallNs
        lastFrameWallNs = nowWall
        if dtWall > 0 && dtWall < 2_000_000_000 {
            let instFps = 1_000_000_000.0 / Double(dtWall)
            emaFps = emaFps == 0 ? instFps : (emaFps * 0.85 + instFps * 0.15)
        }

        sceneParams.time = Double(nowWall &- startUptimeNs) / 1_000_000_000.0
        vm.setFuelBudget(fuelBudget > 0 ? fuelBudget : nil)

        let t0 = DispatchTime.now().uptimeNanoseconds
        do {
            try dstPixels.withUnsafeMutableBufferPointer { dstBuf in
                try srcPixels.withUnsafeMutableBufferPointer { srcBuf in
                    try vm.withDetachedBuffers { scope in
                        let dstTA = try scope.borrowUint8Array(dstBuf)
                        let dstPin = vm.pinRoot(dstTA)
                        defer { vm.unpinRoot(dstPin) }
                        let srcTA = try scope.borrowUint8Array(srcBuf)
                        let srcPin = vm.pinRoot(srcTA)
                        defer { vm.unpinRoot(srcPin) }
                        _ = try vm.call(
                            vm.getRoot(renderFnRoot),
                            thisVal: .undefined,
                            args: [vm.getRoot(dstPin), vm.getRoot(srcPin), vm.getRoot(paramsRoot)]
                        )
                    }
                }
            }
        } catch let err as VMError {
            let abortNs = DispatchTime.now().uptimeNanoseconds &- t0
            if case .outOfFuel = err {
                isFuelExceeded = true
                lastFuelSpent = vm.fuelSpent
                lastAbortTimeNs = abortNs
                frameTimeNs = 0
                fps = 0
                emaFrameTimeNs = 0
                emaFps = 0
                statusError = "Fuel limit exceeded (\(formatCount(fuelBudget)) ticks in \(formatNs(abortNs))). Host UI stayed responsive."
            } else {
                statusError = "\(err)"
            }
            return
        } catch {
            statusError = "\(error)"
            return
        }
        let elapsedNs = DispatchTime.now().uptimeNanoseconds &- t0

        emaFrameTimeNs = emaFrameTimeNs == 0 ? Double(elapsedNs) : (emaFrameTimeNs * 0.8 + Double(elapsedNs) * 0.2)

        if let cgImage = makeCGImage() {
            lastRenderedImage = cgImage
            onFrameRendered?(cgImage)
        }

        // Throttle SwiftUI telemetry redraws to ~15 Hz so stats stay crisp without burning UI CPU.
        if force || (nowWall &- lastStatsPublishNs) >= 65_000_000 {
            lastStatsPublishNs = nowWall
            frameTimeNs = UInt64(emaFrameTimeNs)
            fps = min(120.0, emaFps)
            lastFuelSpent = vm.fuelSpent
            heapNurseryBytes = vm.heap.nurseryUsedBytes
            heapOldBytes = vm.heap.oldUsedBytes
        }
    }

    private func makeCGImage() -> CGImage? {
        let data = Data(dstPixels)
        guard let provider = CGDataProvider(data: data as CFData) else { return nil }
        return CGImage(
            width: Self.canvasWidth,
            height: Self.canvasHeight,
            bitsPerComponent: 8,
            bitsPerPixel: 32,
            bytesPerRow: Self.canvasWidth * 4,
            space: colorSpace,
            bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue),
            provider: provider,
            decode: nil,
            shouldInterpolate: true,
            intent: .defaultIntent
        )
    }

    private func countOccurrences(of needle: String, in haystack: String) -> Int {
        guard !needle.isEmpty else { return 0 }
        var count = 0
        var range = haystack.startIndex..<haystack.endIndex
        while let found = haystack.range(of: needle, range: range) {
            count += 1
            range = found.upperBound..<haystack.endIndex
        }
        return count
    }

    private func formatCount(_ n: Int64) -> String {
        if n >= 1_000_000 { return "\(n / 1_000_000)M" }
        if n >= 1_000 { return "\(n / 1_000)k" }
        return "\(n)"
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

    /// Headless self-check and benchmark (`ChamoisStudio --benchmark`) verifying:
    /// 1. Level 2 hoisted TypedArray kernel emission for every compute preset.
    /// 2. Median Interpreter vs C11 AOT frame time in `ns` (512x512 = 1 MiB zero-copy RGBA).
    /// 3. Deterministic `VMError.outOfFuel` abort on the Fuel Sandbox preset.
    static func runHeadlessBenchmark() throws {
        var srcPixels = generateStudioTestImage(width: canvasWidth, height: canvasHeight)
        var dstPixels = [UInt8](repeating: 0, count: bufferBytes)
        let params = SceneParams()
        let budget: Int64 = 50_000_000

        func registerParams(on vm: JSVM) throws {
            try vm.registerClass(SceneParams.self) { cls in
                try cls.fastProperty(
                    "speed",
                    get: { ptr in JSValue.number(Unmanaged<SceneParams>.fromOpaque(ptr!).takeUnretainedValue().speed).raw },
                    set: { ptr, raw in if let d = JSValue(raw: raw).asNumber { Unmanaged<SceneParams>.fromOpaque(ptr!).takeUnretainedValue().speed = d } }
                )
                try cls.fastProperty(
                    "scale",
                    get: { ptr in JSValue.number(Unmanaged<SceneParams>.fromOpaque(ptr!).takeUnretainedValue().scale).raw },
                    set: { ptr, raw in if let d = JSValue(raw: raw).asNumber { Unmanaged<SceneParams>.fromOpaque(ptr!).takeUnretainedValue().scale = d } }
                )
                try cls.fastProperty(
                    "intensity",
                    get: { ptr in JSValue.number(Unmanaged<SceneParams>.fromOpaque(ptr!).takeUnretainedValue().intensity).raw },
                    set: { ptr, raw in if let d = JSValue(raw: raw).asNumber { Unmanaged<SceneParams>.fromOpaque(ptr!).takeUnretainedValue().intensity = d } }
                )
                try cls.fastProperty(
                    "hue",
                    get: { ptr in JSValue.number(Unmanaged<SceneParams>.fromOpaque(ptr!).takeUnretainedValue().hue).raw },
                    set: { ptr, raw in if let d = JSValue(raw: raw).asNumber { Unmanaged<SceneParams>.fromOpaque(ptr!).takeUnretainedValue().hue = d } }
                )
                try cls.fastProperty("time", get: { ptr in JSValue.number(Unmanaged<SceneParams>.fromOpaque(ptr!).takeUnretainedValue().time).raw })
                try cls.fastProperty("width", get: { ptr in JSValue.number(Unmanaged<SceneParams>.fromOpaque(ptr!).takeUnretainedValue().width).raw })
                try cls.fastProperty("height", get: { ptr in JSValue.number(Unmanaged<SceneParams>.fromOpaque(ptr!).takeUnretainedValue().height).raw })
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

        func median(_ values: [UInt64]) -> UInt64 {
            let sorted = values.sorted()
            return sorted[sorted.count / 2]
        }

        print("Chamois Studio Headless Benchmark (512x512 = 1 MiB zero-copy RGBA, fuel budget = 50M)")
        print("-------------------------------------------------------------------------------------")

        for (pIdx, preset) in StudioPresets.all.enumerated() {
            params.speed = preset.defaultValues.0
            params.scale = preset.defaultValues.1
            params.intensity = preset.defaultValues.2
            params.hue = preset.defaultValues.3
            params.time = 1.25

            let bytecode = try JSCompiler.compile(preset.code, moduleName: "\(preset.id).ts", language: .typeScript)
            let emittedC = try AOTEmitter.emitCModule(bytecode)
            var kernels = 0
            var searchRange = emittedC.startIndex..<emittedC.endIndex
            while let found = emittedC.range(of: "Specialized hoisted TypedArray kernel", range: searchRange) {
                kernels += 1
                searchRange = found.upperBound..<emittedC.endIndex
            }

            if preset.id == "sandbox" {
                let vm = JSVM()
                vm.setFuelBudget(budget)
                try registerParams(on: vm)
                let loaded = try vm.loadModule(bytecode, sourceURL: "fuel.ts")
                _ = try vm.run(loaded)
                let fnRoot = vm.pinRoot(vm.getGlobal("render"))
                let paramsRoot = vm.pinRoot(try vm.bridgeObject(params))
                let t0 = DispatchTime.now().uptimeNanoseconds
                var aborted = false
                do {
                    try dstPixels.withUnsafeMutableBufferPointer { dstBuf in
                        try srcPixels.withUnsafeMutableBufferPointer { srcBuf in
                            try vm.withDetachedBuffers { scope in
                                let dstTA = try scope.borrowUint8Array(dstBuf)
                                let dstPin = vm.pinRoot(dstTA); defer { vm.unpinRoot(dstPin) }
                                let srcTA = try scope.borrowUint8Array(srcBuf)
                                let srcPin = vm.pinRoot(srcTA); defer { vm.unpinRoot(srcPin) }
                                _ = try vm.call(vm.getRoot(fnRoot), thisVal: .undefined, args: [vm.getRoot(dstPin), vm.getRoot(srcPin), vm.getRoot(paramsRoot)])
                            }
                        }
                    }
                } catch VMError.outOfFuel {
                    aborted = true
                }
                let abortNs = DispatchTime.now().uptimeNanoseconds &- t0
                print(String(format: "%-18s | fuel abort: %@ (%@ ns, spent=%llu)", (preset.name as NSString).utf8String!, aborted ? "OK" : "FAILED", formatThousands(abortNs), vm.fuelSpent))
                continue
            }

            // Measure Interpreter
            let ivm = JSVM(nurseryBytes: 2 * 1024 * 1024, oldSemiSpaceBytes: 8 * 1024 * 1024)
            ivm.setFuelBudget(budget)
            try registerParams(on: ivm)
            let iloaded = try ivm.loadModule(bytecode, sourceURL: "\(preset.id).ts")
            _ = try ivm.run(iloaded)
            let ifn = ivm.pinRoot(ivm.getGlobal("render"))
            let iparams = ivm.pinRoot(try ivm.bridgeObject(params))
            var interpSamples: [UInt64] = []
            for frame in 0..<15 {
                params.time = 1.0 + Double(frame) * 0.016
                ivm.setFuelBudget(budget)
                let t0 = DispatchTime.now().uptimeNanoseconds
                try dstPixels.withUnsafeMutableBufferPointer { dstBuf in
                    try srcPixels.withUnsafeMutableBufferPointer { srcBuf in
                        try ivm.withDetachedBuffers { scope in
                            let dstTA = try scope.borrowUint8Array(dstBuf)
                            let dstPin = ivm.pinRoot(dstTA); defer { ivm.unpinRoot(dstPin) }
                            let srcTA = try scope.borrowUint8Array(srcBuf)
                            let srcPin = ivm.pinRoot(srcTA); defer { ivm.unpinRoot(srcPin) }
                            _ = try ivm.call(ivm.getRoot(ifn), thisVal: .undefined, args: [ivm.getRoot(dstPin), ivm.getRoot(srcPin), ivm.getRoot(iparams)])
                        }
                    }
                }
                let dt = DispatchTime.now().uptimeNanoseconds &- t0
                if frame >= 3 { interpSamples.append(dt) }
            }
            let interpChecksum = dstPixels.reduce(UInt64(0)) { ($0 &* 31) &+ UInt64($1) }

            // Measure TypeScript Level 2 C11 AOT
            let tCompile0 = DispatchTime.now().uptimeNanoseconds
            let aotLib = try ClangAOTDriver.compileAndLoad(bytecode, options: AOTEmitOptions(symbolPrefix: "studio_bench_\(pIdx)"))
            let compileNs = DispatchTime.now().uptimeNanoseconds &- tCompile0
            let avm = JSVM(nurseryBytes: 2 * 1024 * 1024, oldSemiSpaceBytes: 8 * 1024 * 1024)
            avm.setFuelBudget(budget)
            try registerParams(on: avm)
            let aloaded = try avm.loadModule(bytecode, sourceURL: "\(preset.id).ts")
            try avm.registerAOTModule(aotLib.modulePointer, for: aloaded)
            _ = try avm.run(aloaded)
            let afn = avm.pinRoot(avm.getGlobal("render"))
            let aparams = avm.pinRoot(try avm.bridgeObject(params))
            var aotSamples: [UInt64] = []
            for frame in 0..<40 {
                params.time = 1.0 + Double(frame == 39 ? 14 : frame) * 0.016
                avm.setFuelBudget(budget)
                let t0 = DispatchTime.now().uptimeNanoseconds
                try dstPixels.withUnsafeMutableBufferPointer { dstBuf in
                    try srcPixels.withUnsafeMutableBufferPointer { srcBuf in
                        try avm.withDetachedBuffers { scope in
                            let dstTA = try scope.borrowUint8Array(dstBuf)
                            let dstPin = avm.pinRoot(dstTA); defer { avm.unpinRoot(dstPin) }
                            let srcTA = try scope.borrowUint8Array(srcBuf)
                            let srcPin = avm.pinRoot(srcTA); defer { avm.unpinRoot(srcPin) }
                            _ = try avm.call(avm.getRoot(afn), thisVal: .undefined, args: [avm.getRoot(dstPin), avm.getRoot(srcPin), avm.getRoot(aparams)])
                        }
                    }
                }
                let dt = DispatchTime.now().uptimeNanoseconds &- t0
                if frame >= 5 { aotSamples.append(dt) }
            }
            let aotChecksum = dstPixels.reduce(UInt64(0)) { ($0 &* 31) &+ UInt64($1) }
            withExtendedLifetime(aotLib) {}

            let iMed = median(interpSamples)
            let aMed = median(aotSamples)
            let speedup = Double(iMed) / Double(max(1, aMed))
            let match = (interpChecksum == aotChecksum) ? "exact" : "DIFF!"
            print("\(preset.name) | kernels=\(kernels) | interp=\(formatThousands(iMed)) ns | aot=\(formatThousands(aMed)) ns | speedup=\(String(format: "%.1fx", speedup)) | compile=\(formatThousands(compileNs)) ns | pixels=\(match)")
        }
    }

    /// Generates a rich procedural 512x512 RGBA test card (color gradients, geometric rings,
    /// warm Chamois sunset tones, and crisp high-contrast stripes) for the Image Filter preset.
    private static func generateStudioTestImage(width: Int, height: Int) -> [UInt8] {
        var pixels = [UInt8](repeating: 255, count: width * height * 4)
        for y in 0..<height {
            for x in 0..<width {
                let fx = Double(x) / Double(width)
                let fy = Double(y) / Double(height)
                let dx = fx - 0.5
                let dy = fy - 0.5
                let dist = sqrt(dx * dx + dy * dy)

                // Deep alpine twilight gradient + golden horizon band
                var r = 24.0 + 190.0 * pow(max(0.0, 1.0 - abs(fy - 0.52) * 2.1), 1.6) + 55.0 * fx
                var g = 28.0 + 110.0 * pow(max(0.0, 1.0 - abs(fy - 0.55) * 2.4), 1.8) + 30.0 * (1.0 - fy)
                var b = 52.0 + 150.0 * (1.0 - fy) + 40.0 * (1.0 - fx)

                // Concentric precision rings
                if abs(dist - 0.34) < 0.012 || abs(dist - 0.22) < 0.008 {
                    r = 250; g = 185; b = 65
                }
                // Crisp inner color-bar calibration strip
                if fy > 0.78 && fy < 0.88 && fx > 0.12 && fx < 0.88 {
                    let band = Int(((fx - 0.12) / 0.76) * 6.0)
                    switch band {
                    case 0: r = 239; g = 68; b = 68
                    case 1: r = 245; g = 158; b = 11
                    case 2: r = 34; g = 197; b = 94
                    case 3: r = 6; g = 182; b = 212
                    case 4: r = 99; g = 102; b = 241
                    default: r = 236; g = 72; b = 153
                    }
                }
                // Subtle diagonal mountain silhouette in foreground
                let ridge = 0.62 + 0.11 * sin(fx * 9.0) + 0.05 * cos(fx * 23.0)
                if fy > ridge && !(fy > 0.78 && fy < 0.88 && fx > 0.12 && fx < 0.88) {
                    r *= 0.28; g *= 0.32; b *= 0.42
                }
                // Glowing sun orb
                let sdx = fx - 0.5
                let sdy = fy - 0.40
                let sdist = sqrt(sdx * sdx + sdy * sdy)
                if sdist < 0.11 {
                    let k = 1.0 - sdist / 0.11
                    r = min(255, r + 240 * k)
                    g = min(255, g + 170 * k)
                    b = min(255, b + 60 * k)
                }

                let idx = (y * width + x) * 4
                pixels[idx] = UInt8(max(0, min(255, Int(r))))
                pixels[idx + 1] = UInt8(max(0, min(255, Int(g))))
                pixels[idx + 2] = UInt8(max(0, min(255, Int(b))))
                pixels[idx + 3] = 255
            }
        }
        return pixels
    }
}
