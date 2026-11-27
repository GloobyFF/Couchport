#if os(visionOS)
import CoreML
import CoreVideo
import Metal
import QuartzCore
import Accelerate
import os

/// AI 3D depth for the theater: runs ZipDepth (MIT, Tosi et al., ECCV 2026,
/// bundled as ZipDepth.mlpackage, 512×288) on a shrunk copy of the picture
/// and publishes a smoothed, normalised depth map (0 far … 1 near) that the
/// `stereoWarp` kernel turns into a left/right pair.
///
/// Threading: `submit` and `takeMap` run on the main actor (RealityKit tick).
/// The model runs on a private serial queue, one frame at a time; frames that
/// arrive while it is busy are skipped, so the picture never waits for depth.
final class DepthEstimator: @unchecked Sendable {
    static let inputWidth = 512
    static let inputHeight = 288
    /// Upper bound on depth maps per second.
    private static let maxRate: Double = 30

    private let log = Logger(subsystem: "com.glooby.UVCTheater", category: "AI3D")
    private let queue = DispatchQueue(label: "com.glooby.couchport.depth", qos: .userInitiated)
    private let downsample: MTLComputePipelineState?
    private var textureCache: CVMetalTextureCache?
    private var pool: CVPixelBufferPool?

    // Shared between the main actor and the queue, under `lock`.
    private let lock = NSLock()
    private var ready = false
    private var busy = false
    private var failedFlag = false
    private var smoothingSetting: Float = 0.3
    private var published: [Float16] = []
    private var publishedSeq = 0

    // Main actor only.
    private var lastSubmit: CFTimeInterval = 0
    private var consumedSeq = 0

    // Queue only.
    private var model: MLModel?
    private var smooth: [Float] = []
    private var loSmooth: Float = 0
    private var hiSmooth: Float = 1
    private var lastMapTime: CFTimeInterval = 0
    private var haveHistory = false
    private var mapCount = 0
    private var modelMs: Double = 0
    private var lastLog: CFTimeInterval = 0

    /// The model could not be loaded or run; AI 3D stays flat.
    var failed: Bool { lock.withLock { failedFlag } }
    /// 0...1, more = steadier depth (longer time constant).
    var smoothing: Float {
        get { lock.withLock { smoothingSetting } }
        set { lock.withLock { smoothingSetting = max(0, min(1, newValue)) } }
    }

    init(device: MTLDevice, library: MTLLibrary?) {
        if let fn = library?.makeFunction(name: "depthDownsample") {
            downsample = try? device.makeComputePipelineState(function: fn)
        } else {
            downsample = nil
        }
        CVMetalTextureCacheCreate(kCFAllocatorDefault, nil, device, nil, &textureCache)
        let attrs: [String: Any] = [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
            kCVPixelBufferWidthKey as String: Self.inputWidth,
            kCVPixelBufferHeightKey as String: Self.inputHeight,
            kCVPixelBufferMetalCompatibilityKey as String: true,
            kCVPixelBufferIOSurfacePropertiesKey as String: [String: Any](),
        ]
        CVPixelBufferPoolCreate(kCFAllocatorDefault, nil, attrs as CFDictionary, &pool)

        queue.async { [weak self] in self?.loadModel() }
    }

    private func loadModel() {
        guard downsample != nil,
              let url = Bundle.main.url(forResource: "ZipDepth", withExtension: "mlmodelc") else {
            log.error("ZipDepth model or depthDownsample kernel missing; AI 3D off")
            lock.withLock { failedFlag = true }
            return
        }
        let config = MLModelConfiguration()
        config.computeUnits = .cpuAndNeuralEngine
        do {
            model = try MLModel(contentsOf: url, configuration: config)
            lock.withLock { ready = true }
            log.info("ZipDepth \(Self.inputWidth)x\(Self.inputHeight) loaded")
        } catch {
            log.error("ZipDepth load failed: \(error.localizedDescription)")
            lock.withLock { failedFlag = true }
        }
    }

    /// Encodes the shrink of `source` (the theater's sRGB colour texture with
    /// mips) into `commandBuffer` and queues the model for when it completes.
    /// Skips the frame when the model is busy or the rate cap is reached.
    @MainActor
    func submit(source: MTLTexture, commandBuffer: MTLCommandBuffer) {
        let now = CACurrentMediaTime()
        guard now - lastSubmit >= 1 / Self.maxRate,
              let downsample, let pool, let cache = textureCache else { return }
        let canRun = lock.withLock { () -> Bool in
            guard ready, !busy, !failedFlag else { return false }
            busy = true
            return true
        }
        guard canRun else { return }

        var pb: CVPixelBuffer?
        CVPixelBufferPoolCreatePixelBuffer(kCFAllocatorDefault, pool, &pb)
        var cvTex: CVMetalTexture?
        let texAttrs = [kCVMetalTextureUsage as String:
                            NSNumber(value: MTLTextureUsage([.shaderRead, .shaderWrite]).rawValue)]
        if let pb {
            CVMetalTextureCacheCreateTextureFromImage(
                kCFAllocatorDefault, cache, pb, texAttrs as CFDictionary, .bgra8Unorm,
                Self.inputWidth, Self.inputHeight, 0, &cvTex)
        }
        guard let pb, let cvTex, let dst = CVMetalTextureGetTexture(cvTex),
              let encoder = commandBuffer.makeComputeCommandEncoder() else {
            lock.withLock { busy = false }
            return
        }
        lastSubmit = now

        // Mip level whose texels are about one model-input pixel wide, so the
        // linear tap averages the footprint instead of skipping pixels.
        var lod = Float(max(0, log2(Double(source.width) / Double(Self.inputWidth))))
        lod = min(lod, Float(max(0, source.mipmapLevelCount - 1)))
        encoder.setComputePipelineState(downsample)
        encoder.setTexture(source, index: 0)
        encoder.setTexture(dst, index: 1)
        encoder.setBytes(&lod, length: MemoryLayout<Float>.size, index: 0)
        let tw = downsample.threadExecutionWidth
        let th = max(1, downsample.maxTotalThreadsPerThreadgroup / tw)
        encoder.dispatchThreadgroups(
            MTLSize(width: (Self.inputWidth + tw - 1) / tw,
                    height: (Self.inputHeight + th - 1) / th, depth: 1),
            threadsPerThreadgroup: MTLSize(width: tw, height: th, depth: 1))
        encoder.endEncoding()

        commandBuffer.addCompletedHandler { [weak self] _ in
            // Keep the CVMetalTexture alive until the GPU wrote into it.
            withExtendedLifetime(cvTex) {}
            self?.queue.async { self?.infer(pb) }
        }
    }

    /// Copies the newest depth map into `texture` (r16Float, 512×288) when
    /// there is one the caller has not seen. Returns true if it copied.
    @MainActor
    func takeMap(into texture: MTLTexture) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard publishedSeq != consumedSeq,
              published.count == Self.inputWidth * Self.inputHeight else { return false }
        consumedSeq = publishedSeq
        published.withUnsafeBytes { raw in
            texture.replace(region: MTLRegionMake2D(0, 0, Self.inputWidth, Self.inputHeight),
                            mipmapLevel: 0, withBytes: raw.baseAddress!,
                            bytesPerRow: Self.inputWidth * MemoryLayout<Float16>.stride)
        }
        return true
    }

    /// Forget the smoothing history (AI 3D turned back on, new screen).
    func reset() {
        queue.async { [weak self] in self?.haveHistory = false }
    }

    // MARK: Queue

    private func infer(_ pixelBuffer: CVPixelBuffer) {
        defer { lock.withLock { busy = false } }
        guard let model else { return }
        let t0 = CACurrentMediaTime()
        do {
            let input = try MLDictionaryFeatureProvider(
                dictionary: ["image": MLFeatureValue(pixelBuffer: pixelBuffer)])
            let output = try model.prediction(from: input)
            guard let array = output.featureValue(for: "depth")?.multiArrayValue
                    ?? output.featureNames.lazy.compactMap({ output.featureValue(for: $0)?.multiArrayValue }).first
            else { return }
            let raw = Self.read(array)
            guard raw.count == Self.inputWidth * Self.inputHeight else { return }
            modelMs += (CACurrentMediaTime() - t0) * 1000
            postProcess(raw)
        } catch {
            log.error("ZipDepth prediction failed: \(error.localizedDescription)")
            lock.withLock { failedFlag = true }
        }
    }

    /// Flattens the 1×1×H×W output to H·W floats, honouring row strides.
    private static func read(_ a: MLMultiArray) -> [Float] {
        let w = inputWidth, h = inputHeight
        guard a.count >= w * h else { return [] }
        let strides = a.strides.map(\.intValue)
        let rowStride = strides.count >= 2 ? strides[strides.count - 2] : w
        let colStride = strides.last ?? 1
        var out = [Float](repeating: 0, count: w * h)
        switch a.dataType {
        case .float16:
            a.withUnsafeBufferPointer(ofType: Float16.self) { p in
                for y in 0..<h { for x in 0..<w { out[y * w + x] = Float(p[y * rowStride + x * colStride]) } }
            }
        case .float32:
            a.withUnsafeBufferPointer(ofType: Float.self) { p in
                for y in 0..<h { for x in 0..<w { out[y * w + x] = p[y * rowStride + x * colStride] } }
            }
        default:
            for y in 0..<h { for x in 0..<w { out[y * w + x] = a[[0, 0, y, x] as [NSNumber]].floatValue } }
        }
        return out
    }

    private func postProcess(_ raw: [Float]) {
        let n = raw.count
        // 1. Robust range: 2nd and 98th percentile, from a histogram.
        var vMin: Float = 0, vMax: Float = 0
        vDSP_minv(raw, 1, &vMin, vDSP_Length(n))
        vDSP_maxv(raw, 1, &vMax, vDSP_Length(n))
        var vLo = vMin, vHi = vMax
        if vMax - vMin > 1e-6 {
            let bins = 1024
            var hist = [Int](repeating: 0, count: bins)
            let scale = Float(bins - 1) / (vMax - vMin)
            for v in raw { hist[Int((v - vMin) * scale)] += 1 }
            let loCount = n * 2 / 100, hiCount = n * 98 / 100
            var acc = 0, loBin = 0, hiBin = bins - 1, foundLo = false
            for (i, c) in hist.enumerated() {
                acc += c
                if !foundLo && acc > loCount { loBin = i; foundLo = true }
                if acc > hiCount { hiBin = i; break }
            }
            vLo = vMin + Float(loBin) / scale
            vHi = vMin + Float(hiBin + 1) / scale
        }
        if vHi - vLo < 1e-6 { vHi = vLo + 1e-6 }

        // 2. Smooth over real time so the feel does not depend on the map
        //    rate. The setting runs the time constant from 30 ms to 0.5 s.
        let now = CACurrentMediaTime()
        let dt = haveHistory ? Float(now - lastMapTime) : 1
        lastMapTime = now
        let tau = 0.03 + smoothing * 0.47
        let fresh = !haveHistory || smooth.count != n
        var aRange = fresh ? 1 : 1 - exp(-dt / max(tau * 5, 0.3))
        var aMap = fresh ? 1 : 1 - exp(-dt / tau)
        if !fresh {
            // 3. Scene cut: when most of the map changed, jump instead of
            //    smearing the old scene's depth into the new one.
            let inv = 1 / max(vHi - vLo, 1e-6)
            var diff: Float = 0
            var i = 0
            while i < n {
                let v = min(max((raw[i] - vLo) * inv, 0), 1)
                diff += abs(v - smooth[i])
                i += 16
            }
            if diff / Float((n + 15) / 16) > 0.22 { aRange = 1; aMap = 1 }
        }
        loSmooth += (vLo - loSmooth) * aRange
        hiSmooth += (vHi - hiSmooth) * aRange
        let inv = 1 / max(hiSmooth - loSmooth, 1e-6)
        if smooth.count != n { smooth = [Float](repeating: 0.5, count: n) }
        var half = [Float16](repeating: 0, count: n)
        for i in 0..<n {
            let v = min(max((raw[i] - loSmooth) * inv, 0), 1)
            smooth[i] += (v - smooth[i]) * aMap
            half[i] = Float16(smooth[i])
        }
        haveHistory = true

        lock.withLock {
            published = half
            publishedSeq &+= 1
        }

        mapCount += 1
        if lastLog == 0 { lastLog = now; log.info("first depth map") }
        if now - lastLog >= 10 {
            let rate = Double(mapCount) / (now - lastLog)
            let ms = modelMs / Double(max(mapCount, 1))
            log.info("\(String(format: "%.1f maps/s, model %.1f ms", rate, ms))")
            mapCount = 0; modelMs = 0; lastLog = now
        }
    }
}
#endif
