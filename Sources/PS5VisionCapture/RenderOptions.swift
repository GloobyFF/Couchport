import Foundation
import simd

/// Color matrix used to convert YCbCr to RGB.
enum ColorMatrix: String, CaseIterable, Identifiable {
    case bt709 = "BT.709"
    case bt601 = "BT.601"
    var id: String { rawValue }
    var rawIndex: UInt32 { self == .bt601 ? 1 : 0 }
}

/// Signal range of the captured YCbCr data.
enum ColorRange: String, CaseIterable, Identifiable {
    case video = "Video (limited)"
    case full = "Full"
    var id: String { rawValue }
    var rawIndex: UInt32 { self == .full ? 1 : 0 }
}

/// Upscaling algorithm applied before presenting.
enum UpscaleMode: String, CaseIterable, Identifiable {
    case off = "Off (native)"
    case lanczos = "Lanczos"
    case metalFX = "MetalFX Spatial"
    var id: String { rawValue }
}

/// One-tap creative grading presets. `custom` uses the manual sliders.
enum GradePreset: String, CaseIterable, Identifiable {
    case original = "Original"
    case vivid = "Vivid"
    case soft = "Soft"
    case gaming = "Gaming"
    case custom = "Custom"
    var id: String { rawValue }

    /// (exposure, contrast, saturation, gamma). `nil` for custom.
    var grade: (Float, Float, Float, Float)? {
        switch self {
        case .original: return (0.0, 1.0, 1.0, 1.0)
        case .vivid:    return (0.05, 1.12, 1.25, 1.0)
        case .soft:     return (0.0, 0.95, 0.9, 1.05)
        case .gaming:   return (0.03, 1.2, 1.15, 0.95)
        case .custom:   return nil
        }
    }
}

/// GPU-facing color parameters. Layout must match `ColorParams` in Shaders.metal.
struct ColorParams {
    var matrix: UInt32 = 0
    var fullRange: UInt32 = 0
    var exposure: Float = 0
    var contrast: Float = 1
    var saturation: Float = 1
    var gamma: Float = 1
    var flipH: UInt32 = 0
    var flipV: UInt32 = 0
    var transfer: UInt32 = 0     // 0 SDR, 1 PQ, 2 HLG (set per frame from the buffer)
    var tenBit: UInt32 = 0       // set per frame from the pixel format
    var hdrWhite: Float = 203    // ITU-R BT.2408 reference white
    var hdrPeak: Float = 1000
}

/// How the captured video is presented.
enum DisplayMode: String, CaseIterable, Identifiable {
    case window = "Window"
    case theater = "Theater"      // immersive curved screen
    var id: String { rawValue }
}

/// All live-tunable rendering settings, observed by the UI and read by the
/// renderer each frame. All values persist across launches via UserDefaults.
@MainActor
final class RenderOptions: ObservableObject {
    @Published var displayMode: DisplayMode = .window { didSet { save() } }

    // Theater screen placement (metres). Read by TheaterScene each frame.
    @Published var theaterWidth: Float = 5.0 { didSet { save() } }
    @Published var theaterDistance: Float = 4.0 { didSet { save() } }
    @Published var theaterHeight: Float = 1.3 { didSet { save() } }
    @Published var theaterCurvature: Float = 0.35 { didSet { save() } }
    /// Rotation around the screen's horizontal axis, in degrees. Positive
    /// values bring the top edge toward the viewer.
    @Published var theaterTilt: Float = 0 { didSet { save() } }
    /// Darkens the room around the theater screen (0 = passthrough, 1 = black).
    @Published var theaterDim: Float = 0.6 { didSet { save() } }
    /// Mirror of the theater screen on the floor (planar reflection).
    @Published var theaterReflection: Bool = true { didSet { save() } }
    /// Gap between the screen's bottom edge and the reflection's water line,
    /// in metres (0...1). The reflection starts twice this far below the picture.
    @Published var theaterReflectionGap: Float = 0.25 { didSet { save() } }
    /// Lying back: the screen arcs up over the head by this angle (0...85°)
    /// and faces down. The floor reflection is off while reclined.
    @Published var theaterRecline: Float = 0 { didSet { save() } }
    /// Pinch and drag on the theater screen drives the console touchpad.
    @Published var theaterTouchpad: Bool = true { didSet { save() } }
    /// AI 3D: per-frame depth (ZipDepth on the Neural Engine) turns the flat
    /// picture into a left/right pair on the theater screen. visionOS only.
    @Published var theater3D: Bool = false { didSet { save() } }
    /// Depth strength, 0...3 (1 = the default separation).
    @Published var theater3DDepth: Float = 1 { didSet { save() } }
    /// Pop-out, 0...1: how much of the scene comes in front of the screen
    /// (0 = everything behind it). The screen plane sits at depth 1 − popOut.
    @Published var theater3DPop: Float = 0.4 { didSet { save() } }
    /// Temporal smoothing of the depth, 0...1 (more = steadier, slower).
    @Published var theater3DSmooth: Float = 0.3 { didSet { save() } }
    /// Set when AI 3D cannot run (model or material failed to load). Not saved.
    @Published var theater3DUnavailable = false

    // Manual image flips, applied at the YCbCr→RGB stage so both the window
    // and theater paths stay consistent. A safety net for capture cards that
    // deliver mirrored/inverted frames.
    @Published var flipHorizontal = false { didSet { save() } }
    @Published var flipVertical = false { didSet { save() } }

    @Published var colorMatrix: ColorMatrix = .bt709 { didSet { save() } }
    @Published var colorRange: ColorRange = .video { didSet { save() } }
    @Published var upscale: UpscaleMode = .off { didSet { save() } }
    @Published var sharpenEnabled = false { didSet { save() } }
    @Published var sharpenAmount: Float = 0.5 { didSet { save() } }

    @Published var preset: GradePreset = .gaming {
        didSet { applyPresetIfNeeded(); save() }
    }
    @Published var exposure: Float = 0 { didSet { save() } }
    @Published var contrast: Float = 1 { didSet { save() } }
    @Published var saturation: Float = 1 { didSet { save() } }
    @Published var gamma: Float = 1 { didSet { save() } }

    /// Target size for upscaling (fixed 4K, the app's stated goal).
    let targetWidth = 3840
    let targetHeight = 2160

    /// Set true while loading persisted values so `didSet` doesn't re-save.
    private var isLoading = false

    init() {
        load()
    }

    private func applyPresetIfNeeded() {
        guard let g = preset.grade else { return }
        exposure = g.0
        contrast = g.1
        saturation = g.2
        gamma = g.3
    }

    /// Snapshots the current color settings for the shader.
    func colorParams() -> ColorParams {
        ColorParams(
            matrix: colorMatrix.rawIndex,
            fullRange: colorRange.rawIndex,
            exposure: exposure,
            contrast: contrast,
            saturation: saturation,
            gamma: gamma,
            flipH: flipHorizontal ? 1 : 0,
            flipV: flipVertical ? 1 : 0
        )
    }

    // MARK: - Persistence

    private func save() {
        guard !isLoading else { return }
        let d = UserDefaults.standard
        d.set(displayMode.rawValue, forKey: "displayMode")
        d.set(theaterWidth, forKey: "theaterWidth")
        d.set(theaterDistance, forKey: "theaterDistance")
        d.set(theaterHeight, forKey: "theaterHeight")
        d.set(theaterCurvature, forKey: "theaterCurvature")
        d.set(theaterTilt, forKey: "theaterTilt")
        d.set(theaterDim, forKey: "theaterDim")
        d.set(theaterReflection, forKey: "theaterReflection")
        d.set(theaterReflectionGap, forKey: "theaterReflectionGap")
        d.set(theaterRecline, forKey: "theaterRecline")
        d.set(theaterTouchpad, forKey: "theaterTouchpad")
        d.set(theater3D, forKey: "theater3D")
        d.set(theater3DDepth, forKey: "theater3DDepth")
        d.set(theater3DPop, forKey: "theater3DPop")
        d.set(theater3DSmooth, forKey: "theater3DSmooth")
        d.set(flipHorizontal, forKey: "flipHorizontal")
        d.set(flipVertical, forKey: "flipVertical")
        d.set(colorMatrix.rawValue, forKey: "colorMatrix")
        d.set(colorRange.rawValue, forKey: "colorRange")
        d.set(upscale.rawValue, forKey: "upscale")
        d.set(sharpenEnabled, forKey: "sharpenEnabled")
        d.set(sharpenAmount, forKey: "sharpenAmount")
        d.set(preset.rawValue, forKey: "preset")
        d.set(exposure, forKey: "exposure")
        d.set(contrast, forKey: "contrast")
        d.set(saturation, forKey: "saturation")
        d.set(gamma, forKey: "gamma")
    }

    private func load() {
        let d = UserDefaults.standard
        // No saved settings yet → keep defaults (Gaming preset applied below).
        guard d.object(forKey: "preset") != nil else {
            applyPresetIfNeeded()
            return
        }
        isLoading = true
        // displayMode is deliberately not restored: every launch starts in the
        // window on Home, never straight into the immersive theater.
        theaterWidth = d.float(forKey: "theaterWidth")
        theaterDistance = d.float(forKey: "theaterDistance")
        theaterHeight = d.float(forKey: "theaterHeight")
        theaterCurvature = d.float(forKey: "theaterCurvature")
        theaterTilt = d.float(forKey: "theaterTilt")
        if d.object(forKey: "theaterDim") != nil { theaterDim = d.float(forKey: "theaterDim") }
        if d.object(forKey: "theaterReflection") != nil { theaterReflection = d.bool(forKey: "theaterReflection") }
        if d.object(forKey: "theaterReflectionGap") != nil {
            theaterReflectionGap = max(0, min(1, d.float(forKey: "theaterReflectionGap")))
        }
        theaterRecline = d.float(forKey: "theaterRecline")
        if d.object(forKey: "theaterTouchpad") != nil { theaterTouchpad = d.bool(forKey: "theaterTouchpad") }
        theater3D = d.bool(forKey: "theater3D")
        if d.object(forKey: "theater3DDepth") != nil { theater3DDepth = max(0, min(3, d.float(forKey: "theater3DDepth"))) }
        if d.object(forKey: "theater3DPop") != nil { theater3DPop = max(0, min(1, d.float(forKey: "theater3DPop"))) }
        if d.object(forKey: "theater3DSmooth") != nil { theater3DSmooth = max(0, min(1, d.float(forKey: "theater3DSmooth"))) }
        flipHorizontal = d.bool(forKey: "flipHorizontal")
        flipVertical = d.bool(forKey: "flipVertical")
        if let v = d.string(forKey: "colorMatrix"), let m = ColorMatrix(rawValue: v) { colorMatrix = m }
        if let v = d.string(forKey: "colorRange"), let m = ColorRange(rawValue: v) { colorRange = m }
        if let v = d.string(forKey: "upscale"), let m = UpscaleMode(rawValue: v) { upscale = m }
        sharpenEnabled = d.bool(forKey: "sharpenEnabled")
        sharpenAmount = d.float(forKey: "sharpenAmount")
        if let v = d.string(forKey: "preset"), let m = GradePreset(rawValue: v) { preset = m }
        exposure = d.float(forKey: "exposure")
        contrast = d.float(forKey: "contrast")
        saturation = d.float(forKey: "saturation")
        gamma = d.float(forKey: "gamma")
        isLoading = false
        // 2026-11-05: Gaming is the default look. Installs that were left on
        // Original (the old free-tier reset) move to Gaming once.
        if !d.bool(forKey: "presetGamingMigrated") {
            d.set(true, forKey: "presetGamingMigrated")
            if preset == .original { preset = .gaming }
        }
    }
}
