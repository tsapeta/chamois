import Foundation

struct StudioPreset: Identifiable, Hashable {
    let id: String
    let name: String
    let icon: String
    let subtitle: String
    let sliderLabels: (String, String, String, String)
    let defaultValues: (Double, Double, Double, Double)
    let code: String

    static func == (lhs: StudioPreset, rhs: StudioPreset) -> Bool {
        lhs.id == rhs.id
    }

    func hash(into hasher: inout Hasher) {
        hasher.combine(id)
    }
}

enum StudioPresets {
    static let all: [StudioPreset] = [plasma, kaleidoscope, imageFilter, fuelSandbox]

    static let plasma = StudioPreset(
        id: "plasma",
        name: "Plasma Waves",
        icon: "waveform.path.ecg",
        subtitle: "512x512 animated interference shader in typed TS (Level 2 C11 AOT)",
        sliderLabels: ("Speed", "Scale", "Contrast", "Hue Shift"),
        defaultValues: (1.0, 1.0, 1.0, 0.0),
        code: #"""
// Zero-copy 1 MiB Swift RGBA buffer + live Swift JSClass params.
// Toggle "C11 AOT" above to compile this TS loop to SIMD C11.

function render(dst: Uint8Array, src: Uint8Array, params: any): void {
  const t: number = params.time * params.speed * 42.0;
  const sc: number = params.scale;
  const contrast: number = params.intensity;
  const hueOff: number = params.hue * 255.0;
  const n: number = dst.length;

  for (let i = 0; i < n; i += 4) {
    const p = i >> 2;
    const x = p & 511;
    const y = p >> 9;

    // 3 harmonic waves via branchless parabolic sine (SIMD C11)
    const p1 = ((x * sc * 0.85 + t) & 255) - 128;
    const u1 = p1 * 0.0078125;
    const w1 = 4.0 * u1 * (1.0 - (u1 < 0 ? -u1 : u1));

    const p2 = ((y * sc * 0.72 - t * 0.8 + x * 0.35) & 255) - 128;
    const u2 = p2 * 0.0078125;
    const w2 = 4.0 * u2 * (1.0 - (u2 < 0 ? -u2 : u2));

    const dx = x - 256;
    const dy = y - 256;
    const dist = (dx * dx + dy * dy) * 0.0045 * sc;
    const p3 = ((dist - t * 1.4) & 255) - 128;
    const u3 = p3 * 0.0078125;
    const w3 = 4.0 * u3 * (1.0 - (u3 < 0 ? -u3 : u3));

    const v = (w1 + w2 + w3) * 0.333 * contrast;
    const ph = ((v * 115.0 + 128.0 + hueOff) & 255) - 128;
    const up = ph * 0.0078125;
    const cr = 128.0 + 127.0 * (4.0 * up * (1.0 - (up < 0 ? -up : up)));

    const phg = ((v * 115.0 + 190.0 + hueOff) & 255) - 128;
    const ug = phg * 0.0078125;
    const cg = 112.0 + 120.0 * (4.0 * ug * (1.0 - (ug < 0 ? -ug : ug)));

    const phb = ((v * 115.0 + 45.0 + hueOff) & 255) - 128;
    const ub = phb * 0.0078125;
    const cb = 96.0 + 135.0 * (4.0 * ub * (1.0 - (ub < 0 ? -ub : ub)));

    dst[i]     = cr < 0 ? 0 : (cr > 255 ? 255 : cr);
    dst[i + 1] = cg < 0 ? 0 : (cg > 255 ? 255 : cg);
    dst[i + 2] = cb < 0 ? 0 : (cb > 255 ? 255 : cb);
    dst[i + 3] = 255;
  }
}
"""#
    )

    static let kaleidoscope = StudioPreset(
        id: "kaleidoscope",
        name: "XOR Kaleidoscope",
        icon: "sparkles",
        subtitle: "Bitwise symmetry & radial pulse (up to 50x faster in Level 2 AOT)",
        sliderLabels: ("Speed", "Zoom", "Glow", "Palette"),
        defaultValues: (1.0, 1.0, 1.15, 0.25),
        code: #"""
// Bitwise symmetrical pattern over a zero-copy 1 MiB Uint8Array.
// Pure numeric math compiles into a hoisted C11 SIMD loop.

function render(dst: Uint8Array, src: Uint8Array, params: any): void {
  const t: number = (params.time * params.speed * 55.0) | 0;
  const zoom: number = params.scale;
  const glow: number = params.intensity;
  const pal: number = (params.hue * 255.0) | 0;
  const n: number = dst.length;

  for (let i = 0; i < n; i += 4) {
    const p = i >> 2;
    const x = p & 511;
    const y = p >> 9;

    // 4-way mirror around center (256, 256)
    const dx = x < 256 ? 256 - x : x - 256;
    const dy = y < 256 ? 256 - y : y - 256;
    const sx = (dx * zoom) | 0;
    const sy = (dy * zoom) | 0;

    // Classic munching squares + radial modulation
    const ring = ((dx * dx + dy * dy) >> 7) - t;
    const pattern = ((sx ^ sy) + t) ^ (ring & 255);
    const band = (pattern + pal) & 255;

    // Warm Chamois amber / magenta / cobalt mapping
    const r0 = band * 1.15 * glow;
    const g0 = ((band * 2) & 255) * 0.68 * glow;
    const b0 = (255 - band) * 0.95 * glow;

    // Subtle radial spotlight
    const fade = 1.0 - (dx * dx + dy * dy) * 0.0000072;
    const f = fade < 0.15 ? 0.15 : fade;

    const r = r0 * f;
    const g = g0 * f;
    const b = b0 * f;

    dst[i]     = r > 255 ? 255 : (r < 0 ? 0 : r);
    dst[i + 1] = g > 255 ? 255 : (g < 0 ? 0 : g);
    dst[i + 2] = b > 255 ? 255 : (b < 0 ? 0 : b);
    dst[i + 3] = 255;
  }
}
"""#
    )

    static let imageFilter = StudioPreset(
        id: "filter",
        name: "Image Filter",
        icon: "camera.filters",
        subtitle: "2 zero-copy buffers (src -> dst): live exposure, contrast, saturation & vignette",
        sliderLabels: ("Exposure", "Contrast", "Saturation", "Vignette"),
        defaultValues: (1.05, 1.15, 1.2, 0.45),
        code: #"""
// Real-time color grading across TWO zero-copy buffers (src -> dst).
// Drag the sliders to mutate Swift's SceneParams (9 ns PIC reads).

function render(dst: Uint8Array, src: Uint8Array, params: any): void {
  const exposure: number = params.speed;
  const contrast: number = params.scale;
  const sat: number = params.intensity;
  const vignette: number = params.hue;
  const t: number = params.time * 40.0;
  const n: number = dst.length;

  for (let i = 0; i < n; i += 4) {
    const p = i >> 2;
    const x = p & 511;
    const y = p >> 9;

    // Read RGB from zero-copy Swift source image buffer
    let r = src[i] * exposure;
    let g = src[i + 1] * exposure;
    let b = src[i + 2] * exposure;

    // Contrast around mid-gray (128)
    r = (r - 128.0) * contrast + 128.0;
    g = (g - 128.0) * contrast + 128.0;
    b = (b - 128.0) * contrast + 128.0;

    // Saturation via Rec.601 luma
    const luma = r * 0.299 + g * 0.587 + b * 0.114;
    r = luma + (r - luma) * sat;
    g = luma + (g - luma) * sat;
    b = luma + (b - luma) * sat;

    // Radial vignette + subtle animated scanline shimmer
    const dx = (x - 256) * 0.00390625;
    const dy = (y - 256) * 0.00390625;
    const vig = 1.0 - (dx * dx + dy * dy) * vignette * 1.15;
    const scan = ((y + t) & 7) === 0 ? 0.94 : 1.0;
    const mul = (vig < 0.1 ? 0.1 : vig) * scan;

    r = r * mul;
    g = g * mul;
    b = b * mul;

    dst[i]     = r < 0 ? 0 : (r > 255 ? 255 : r);
    dst[i + 1] = g < 0 ? 0 : (g > 255 ? 255 : g);
    dst[i + 2] = b < 0 ? 0 : (b > 255 ? 255 : b);
    dst[i + 3] = 255;
  }
}
"""#
    )

    static let fuelSandbox = StudioPreset(
        id: "sandbox",
        name: "Fuel Sandbox",
        icon: "shield.lefthalf.filled",
        subtitle: "Deterministic CPU fuel limit stops infinite loops without freezing the app",
        sliderLabels: ("Speed", "Scale", "Intensity", "Hue"),
        defaultValues: (1.0, 1.0, 1.0, 0.0),
        code: #"""
// Adversarial / buggy plugin test: an accidental infinite loop!
// Chamois aborts cleanly as soon as the fuel budget expires,
// keeping the 120 fps SwiftUI host app completely responsive.

function render(dst: Uint8Array, src: Uint8Array, params: any): void {
  let spins = 0;
  while (true) {
    spins++;
  }
}
"""#
    )
}
