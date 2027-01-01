import Foundation
import AVFoundation
import CoreGraphics
import CoreMedia
import CoreVideo
import Metal

/// Mirrors `struct SSIMParams` in the embedded Metal shader (6 x uint32).
private struct PrismSSIMParams {
    var width: UInt32
    var height: UInt32
    var groupsX: UInt32
    var groupsY: UInt32
    var partialsCount: UInt32
    var pixelCount: UInt32
}

/// Mirrors `struct DownscaleParams` in the embedded Metal shader (2 x uint32).
private struct PrismDownscaleParams {
    var rotation: UInt32   // 0=0°, 1=90° CW, 2=180°, 3=270° CW
    var mirrored: UInt32   // 0=normal, 1=horizontal flip
}

private final class PrismSSIMBufferSlot: @unchecked Sendable {
    let poolIndex: Int
    let intermediate: MTLBuffer
    let partials: MTLBuffer
    let result: MTLBuffer
    let resizedA: MTLTexture
    let resizedB: MTLTexture

    init(
        poolIndex: Int,
        intermediate: MTLBuffer,
        partials: MTLBuffer,
        result: MTLBuffer,
        resizedA: MTLTexture,
        resizedB: MTLTexture
    ) {
        self.poolIndex = poolIndex
        self.intermediate = intermediate
        self.partials = partials
        self.result = result
        self.resizedA = resizedA
        self.resizedB = resizedB
    }
}

private final class PrismSSIMRetainedFrame: @unchecked Sendable {
    let textureRefA: CVMetalTexture?
    let textureRefB: CVMetalTexture?
    let textureA: MTLTexture?
    let textureB: MTLTexture?
    let pixelBufferA: CVPixelBuffer?
    let pixelBufferB: CVPixelBuffer?

    init(
        textureRefA: CVMetalTexture?,
        textureRefB: CVMetalTexture?,
        textureA: MTLTexture?,
        textureB: MTLTexture?,
        pixelBufferA: CVPixelBuffer?,
        pixelBufferB: CVPixelBuffer?
    ) {
        self.textureRefA = textureRefA
        self.textureRefB = textureRefB
        self.textureA = textureA
        self.textureB = textureB
        self.pixelBufferA = pixelBufferA
        self.pixelBufferB = pixelBufferB
    }
}

/// 零拷贝 Apple Silicon Metal GPU SSIM 引擎（工业级并行管线）：
/// - `AVAssetReader` 420v 硬件顺序解码（零 seek）→ `CVPixelBuffer` Y 平面 → `CVMetalTextureCache` 零拷贝映射
/// - GPU 4×4 分层双线性下采样 + 可分离 11-tap σ=1.5 归一化高斯 SSIM + `simd_sum` 零原子归约
/// - 无 `waitUntilCompleted`，无 CPU 像素搬运，64MB 有界 Slot 池 + 周期性 `CVMetalTextureCacheFlush`
/// - 同时支持 `CGImage` 直算 GPU SSIM（用于静态图像精检与自测）
public final class MetalSSIMCalculator: @unchecked Sendable {
    public struct Stats: Sendable {
        public var frames: Int = 0
        public var failures: Int = 0
        public var gpuSeconds: Double = 0
        public var commandBuffers: Int = 0
    }

    public static let shared: MetalSSIMCalculator? = MetalSSIMCalculator(analysisWidth: 640, analysisHeight: 360)

    private let device: MTLDevice
    private let commandQueue: MTLCommandQueue
    private let pipelineDownscale: MTLComputePipelineState
    private let pipelineHorizontal: MTLComputePipelineState
    private let pipelineHorizontalFullRange: MTLComputePipelineState
    private let pipelineVerticalLCS: MTLComputePipelineState
    private let pipelineFinalReduce: MTLComputePipelineState
    private let textureCache: CVMetalTextureCache
    private let textureCacheLock = NSLock()
    private let flushLock = NSLock()
    private var framesSinceFlush = 0

    public let analysisWidth: Int
    public let analysisHeight: Int
    private let planeBytes: Int
    private let params: PrismSSIMParams

    private let slots: [PrismSSIMBufferSlot]
    private let poolLock = NSLock()
    private var freeSlotIndices: [Int]
    private var slotWaiters: [CheckedContinuation<PrismSSIMBufferSlot, Never>] = []

    private let statsLock = NSLock()
    private var mutableStats = Stats()

    public init?(analysisWidth: Int = 640, analysisHeight: Int = 360) {
        guard analysisWidth >= 16, analysisHeight >= 8 else { return nil }
        guard let device = MTLCreateSystemDefaultDevice(),
              let commandQueue = device.makeCommandQueue() else {
            return nil
        }
        self.device = device
        self.commandQueue = commandQueue

        let library: MTLLibrary
        do {
            library = try device.makeLibrary(source: Self.metalShaderSource, options: nil)
        } catch {
            return nil
        }

        guard
            let downscaleFn = library.makeFunction(name: "luma_downscale"),
            let horizontalFn = library.makeFunction(name: "ssim_horizontal_420v"),
            let horizontalFullFn = library.makeFunction(name: "ssim_horizontal_fullrange"),
            let verticalFn = library.makeFunction(name: "ssim_vertical_lcs_reduce"),
            let reduceFn = library.makeFunction(name: "ssim_final_reduce")
        else {
            return nil
        }

        do {
            self.pipelineDownscale = try device.makeComputePipelineState(function: downscaleFn)
            self.pipelineHorizontal = try device.makeComputePipelineState(function: horizontalFn)
            self.pipelineHorizontalFullRange = try device.makeComputePipelineState(function: horizontalFullFn)
            self.pipelineVerticalLCS = try device.makeComputePipelineState(function: verticalFn)
            self.pipelineFinalReduce = try device.makeComputePipelineState(function: reduceFn)
        } catch {
            return nil
        }

        var cache: CVMetalTextureCache?
        let cacheAttributes: [CFString: Any] = [
            kCVMetalTextureCacheMaximumTextureAgeKey: 1.0
        ]
        let cacheStatus = CVMetalTextureCacheCreate(
            kCFAllocatorDefault,
            cacheAttributes as CFDictionary,
            device,
            nil,
            &cache
        )
        guard cacheStatus == kCVReturnSuccess, let textureCache = cache else {
            return nil
        }
        self.textureCache = textureCache

        self.analysisWidth = analysisWidth
        self.analysisHeight = analysisHeight

        let groupsX = (analysisWidth + 31) / 32
        let groupsY = (analysisHeight + 7) / 8
        let pixelCount = analysisWidth * analysisHeight
        let alignedPlaneBytes = Self.alignUp(pixelCount * MemoryLayout<Float>.stride, to: 256)
        let alignedPartialsBytes = Self.alignUp(groupsX * groupsY * MemoryLayout<Float>.stride, to: 256)

        self.planeBytes = alignedPlaneBytes
        self.params = PrismSSIMParams(
            width: UInt32(analysisWidth),
            height: UInt32(analysisHeight),
            groupsX: UInt32(groupsX),
            groupsY: UInt32(groupsY),
            partialsCount: UInt32(groupsX * groupsY),
            pixelCount: UInt32(pixelCount)
        )

        let resizedTextureBytes = analysisWidth * analysisHeight * MemoryLayout<UInt16>.stride
        let slotBytes = alignedPlaneBytes * 5 + alignedPartialsBytes + 256 + resizedTextureBytes * 2
        let memoryBudget: Int = 64 * 1024 * 1024
        let slotCount = max(1, min(8, memoryBudget / max(slotBytes, 1)))

        var createdSlots: [PrismSSIMBufferSlot] = []
        createdSlots.reserveCapacity(slotCount)
        for index in 0..<slotCount {
            guard let slot = Self.makeSlot(
                index: index,
                device: device,
                planeBytes: alignedPlaneBytes,
                partialsBytes: alignedPartialsBytes,
                analysisWidth: analysisWidth,
                analysisHeight: analysisHeight
            ) else {
                return nil
            }
            createdSlots.append(slot)
        }
        self.slots = createdSlots
        self.freeSlotIndices = Array(0..<slotCount)
    }

    public func flushTextureCache() {
        textureCacheLock.lock()
        CVMetalTextureCacheFlush(textureCache, 0)
        textureCacheLock.unlock()
    }

    public func statsSnapshot() -> Stats {
        statsLock.lock()
        defer { statsLock.unlock() }
        return mutableStats
    }

    /// 零拷贝计算两帧 420v 视频帧的 GPU SSIM（支持视频轨道离散旋转/镜像零拷贝对齐，返回值范围 [-1, 1]，完全一致为 1.0）
    public func calculateSSIM(
        pixelBufferA: CVPixelBuffer,
        pixelBufferB: CVPixelBuffer,
        rotationA: UInt32 = 0,
        mirroredA: UInt32 = 0,
        rotationB: UInt32 = 0,
        mirroredB: UInt32 = 0
    ) async -> Float? {
        guard CVPixelBufferGetPixelFormatType(pixelBufferA) == kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
              CVPixelBufferGetPixelFormatType(pixelBufferB) == kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange else {
            recordFailure()
            return nil
        }

        let widthA = CVPixelBufferGetWidthOfPlane(pixelBufferA, 0)
        let heightA = CVPixelBufferGetHeightOfPlane(pixelBufferA, 0)
        let widthB = CVPixelBufferGetWidthOfPlane(pixelBufferB, 0)
        let heightB = CVPixelBufferGetHeightOfPlane(pixelBufferB, 0)
        guard widthA > 0, heightA > 0, widthB > 0, heightB > 0 else {
            recordFailure()
            return nil
        }

        let (statusA, statusB, textureRefA, textureRefB): (CVReturn, CVReturn, CVMetalTexture?, CVMetalTexture?) = textureCacheLock.withLock {
            var refA: CVMetalTexture?
            var refB: CVMetalTexture?
            let stA = CVMetalTextureCacheCreateTextureFromImage(
                kCFAllocatorDefault, textureCache, pixelBufferA, nil, .r8Unorm, widthA, heightA, 0, &refA
            )
            let stB = CVMetalTextureCacheCreateTextureFromImage(
                kCFAllocatorDefault, textureCache, pixelBufferB, nil, .r8Unorm, widthB, heightB, 0, &refB
            )
            return (stA, stB, refA, refB)
        }

        guard statusA == kCVReturnSuccess, statusB == kCVReturnSuccess,
              let mappedA = textureRefA.flatMap({ CVMetalTextureGetTexture($0) }),
              let mappedB = textureRefB.flatMap({ CVMetalTextureGetTexture($0) }) else {
            recordFailure()
            return nil
        }

        return await runSSIMOnTextures(
            mappedA: mappedA,
            mappedB: mappedB,
            isVideoRange420v: true,
            rotationA: rotationA,
            mirroredA: mirroredA,
            rotationB: rotationB,
            mirroredB: mirroredB,
            retained: PrismSSIMRetainedFrame(
                textureRefA: textureRefA,
                textureRefB: textureRefB,
                textureA: mappedA,
                textureB: mappedB,
                pixelBufferA: pixelBufferA,
                pixelBufferB: pixelBufferB
            )
        )
    }

    /// 计算两张静态图像（全范围 [0, 1] 灰度）的 GPU SSIM（适用于图像对比精检与回归自测）
    public func calculateSSIM(cgImageA: CGImage, cgImageB: CGImage) async -> Float? {
        guard let texA = makeGrayscaleTexture(from: cgImageA),
              let texB = makeGrayscaleTexture(from: cgImageB) else {
            recordFailure()
            return nil
        }
        return await runSSIMOnTextures(
            mappedA: texA,
            mappedB: texB,
            isVideoRange420v: false,
            retained: PrismSSIMRetainedFrame(
                textureRefA: nil,
                textureRefB: nil,
                textureA: texA,
                textureB: texB,
                pixelBufferA: nil,
                pixelBufferB: nil
            )
        )
    }

    private func makeGrayscaleTexture(from cgImage: CGImage) -> MTLTexture? {
        let w = analysisWidth
        let h = analysisHeight
        var bytes = [UInt8](repeating: 0, count: w * h)
        let cs = CGColorSpaceCreateDeviceGray()
        let ok: Bool = bytes.withUnsafeMutableBytes { buf in
            guard let base = buf.baseAddress,
                  let ctx = CGContext(
                    data: base,
                    width: w,
                    height: h,
                    bitsPerComponent: 8,
                    bytesPerRow: w,
                    space: cs,
                    bitmapInfo: CGImageAlphaInfo.none.rawValue
                  ) else { return false }
            ctx.interpolationQuality = .medium
            ctx.draw(cgImage, in: CGRect(x: 0, y: 0, width: w, height: h))
            return true
        }
        guard ok else { return nil }
        let desc = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .r8Unorm, width: w, height: h, mipmapped: false)
        desc.usage = [.shaderRead]
        desc.storageMode = .shared
        guard let tex = device.makeTexture(descriptor: desc) else { return nil }
        bytes.withUnsafeBytes { buf in
            if let base = buf.baseAddress {
                tex.replace(region: MTLRegionMake2D(0, 0, w, h), mipmapLevel: 0, withBytes: base, bytesPerRow: w)
            }
        }
        return tex
    }

    /// 纯 CPU 11-tap σ=1.5 可分离高斯 SSIM 参考实现（与 Metal 着色器完全同源，用于无 GPU 沙盒/虚拟机兜底与数学精检）
    public static func calculateCPUReferenceSSIM(
        cgImageA: CGImage,
        cgImageB: CGImage,
        width: Int = 160,
        height: Int = 90
    ) -> Float? {
        guard width >= 16, height >= 8 else { return nil }
        func rasterizeGray(_ img: CGImage) -> [Float]? {
            var bytes = [UInt8](repeating: 0, count: width * height)
            let cs = CGColorSpaceCreateDeviceGray()
            let ok: Bool = bytes.withUnsafeMutableBytes { buf in
                guard let base = buf.baseAddress,
                      let ctx = CGContext(
                        data: base,
                        width: width,
                        height: height,
                        bitsPerComponent: 8,
                        bytesPerRow: width,
                        space: cs,
                        bitmapInfo: CGImageAlphaInfo.none.rawValue
                      ) else { return false }
                ctx.interpolationQuality = .medium
                ctx.draw(img, in: CGRect(x: 0, y: 0, width: width, height: height))
                return true
            }
            guard ok else { return nil }
            return bytes.map { Float($0) / 255.0 }
        }
        guard let a = rasterizeGray(cgImageA), let b = rasterizeGray(cgImageB) else { return nil }
        let gauss11: [Float] = [
            0.001028380, 0.007598758, 0.036000772, 0.109360690, 0.213005538,
            0.266011725, 0.213005538, 0.109360690, 0.036000772, 0.007598758,
            0.001028380
        ]
        @inline(__always) func reflect101(_ i: Int, _ n: Int) -> Int {
            if n <= 1 { return 0 }
            var v = i
            if v < 0 { v = -v }
            else if v >= n { v = 2 * n - 2 - v }
            return max(0, min(n - 1, v))
        }
        let n = width * height
        var mu1h = [Float](repeating: 0, count: n)
        var mu2h = [Float](repeating: 0, count: n)
        var s1h = [Float](repeating: 0, count: n)
        var s2h = [Float](repeating: 0, count: n)
        var s12h = [Float](repeating: 0, count: n)

        for y in 0..<height {
            let row = y * width
            for x in 0..<width {
                var m1: Float = 0, m2: Float = 0, e1: Float = 0, e2: Float = 0, e12: Float = 0
                for k in 0..<11 {
                    let xi = reflect101(x + k - 5, width)
                    let va = a[row + xi]
                    let vb = b[row + xi]
                    let wt = gauss11[k]
                    m1 += va * wt; m2 += vb * wt
                    e1 += va * va * wt; e2 += vb * vb * wt; e12 += va * vb * wt
                }
                let idx = row + x
                mu1h[idx] = m1; mu2h[idx] = m2; s1h[idx] = e1; s2h[idx] = e2; s12h[idx] = e12
            }
        }

        let c1: Float = 0.0001
        let c2: Float = 0.0009
        let c3: Float = 0.00045
        var total: Double = 0
        for y in 0..<height {
            for x in 0..<width {
                var m1: Float = 0, m2: Float = 0, e1: Float = 0, e2: Float = 0, e12: Float = 0
                for k in 0..<11 {
                    let yi = reflect101(y + k - 5, height)
                    let idx = yi * width + x
                    let wt = gauss11[k]
                    m1 += mu1h[idx] * wt; m2 += mu2h[idx] * wt
                    e1 += s1h[idx] * wt; e2 += s2h[idx] * wt; e12 += s12h[idx] * wt
                }
                let mu1sq = m1 * m1
                let mu2sq = m2 * m2
                let var1 = max(0, e1 - mu1sq)
                let var2 = max(0, e2 - mu2sq)
                let cov = e12 - m1 * m2
                let sigma12 = sqrt(var1 * var2)
                let l = (2 * m1 * m2 + c1) / (mu1sq + mu2sq + c1)
                let c = (2 * sigma12 + c2) / (var1 + var2 + c2)
                let s = (cov + c3) / (sigma12 + c3)
                total += Double(l * c * s)
            }
        }
        return Float(total / Double(n))
    }

    public static var embeddedMetalShaderSource: String { metalShaderSource }

    private func runSSIMOnTextures(
        mappedA: MTLTexture,
        mappedB: MTLTexture,
        isVideoRange420v: Bool,
        rotationA: UInt32 = 0,
        mirroredA: UInt32 = 0,
        rotationB: UInt32 = 0,
        mirroredB: UInt32 = 0,
        retained: PrismSSIMRetainedFrame
    ) async -> Float? {
        let slot = await acquireSlot()
        guard let commandBuffer = commandQueue.makeCommandBuffer() else {
            releaseSlot(slot)
            recordFailure()
            return nil
        }
        commandBuffer.label = "Prism SSIM"

        let needsResizeA = mappedA.width != analysisWidth || mappedA.height != analysisHeight || rotationA != 0 || mirroredA != 0
        let needsResizeB = mappedB.width != analysisWidth || mappedB.height != analysisHeight || rotationB != 0 || mirroredB != 0

        do {
            try encode(
                commandBuffer: commandBuffer,
                slot: slot,
                mappedA: mappedA,
                mappedB: mappedB,
                needsResizeA: needsResizeA,
                needsResizeB: needsResizeB,
                downscaleParamsA: PrismDownscaleParams(rotation: rotationA, mirrored: mirroredA),
                downscaleParamsB: PrismDownscaleParams(rotation: rotationB, mirrored: mirroredB),
                isVideoRange420v: isVideoRange420v
            )
        } catch {
            releaseSlot(slot)
            recordFailure()
            return nil
        }

        return await withCheckedContinuation { continuation in
            commandBuffer.addCompletedHandler { [self] completed in
                var value: Float?
                if completed.error == nil {
                    let raw = slot.result.contents().load(as: Float.self)
                    value = raw.isFinite ? raw : nil
                }
                recordCompletion(commandBuffer: completed, value: value)
                releaseSlot(slot)
                if isVideoRange420v {
                    flushTextureCacheIfNeeded()
                }
                withExtendedLifetime(retained) {}
                continuation.resume(returning: value)
            }
            commandBuffer.commit()
        }
    }

    private func encode(
        commandBuffer: MTLCommandBuffer,
        slot: PrismSSIMBufferSlot,
        mappedA: MTLTexture,
        mappedB: MTLTexture,
        needsResizeA: Bool,
        needsResizeB: Bool,
        downscaleParamsA: PrismDownscaleParams,
        downscaleParamsB: PrismDownscaleParams,
        isVideoRange420v: Bool
    ) throws {
        if needsResizeA || needsResizeB {
            guard let encoder = commandBuffer.makeComputeCommandEncoder() else {
                throw NSError(domain: "PrismMetalSSIM", code: 1)
            }
            encoder.setComputePipelineState(pipelineDownscale)
            if needsResizeA {
                dispatchDownscale(encoder: encoder, source: mappedA, destination: slot.resizedA, params: downscaleParamsA)
            }
            if needsResizeB {
                dispatchDownscale(encoder: encoder, source: mappedB, destination: slot.resizedB, params: downscaleParamsB)
            }
            encoder.endEncoding()
        }

        var localParams = params

        guard let horizontal = commandBuffer.makeComputeCommandEncoder() else {
            throw NSError(domain: "PrismMetalSSIM", code: 2)
        }
        horizontal.setComputePipelineState(isVideoRange420v ? pipelineHorizontal : pipelineHorizontalFullRange)
        horizontal.setTexture(needsResizeA ? slot.resizedA : mappedA, index: 0)
        horizontal.setTexture(needsResizeB ? slot.resizedB : mappedB, index: 1)
        for plane in 0..<5 {
            horizontal.setBuffer(slot.intermediate, offset: plane * planeBytes, index: plane)
        }
        horizontal.setBytes(&localParams, length: MemoryLayout<PrismSSIMParams>.stride, index: 5)
        guard pipelineDownscale.maxTotalThreadsPerThreadgroup >= 256,
              pipelineHorizontal.maxTotalThreadsPerThreadgroup >= 256,
              pipelineHorizontalFullRange.maxTotalThreadsPerThreadgroup >= 256,
              pipelineVerticalLCS.maxTotalThreadsPerThreadgroup >= 256,
              pipelineFinalReduce.maxTotalThreadsPerThreadgroup >= 256 else {
            horizontal.endEncoding()
            throw NSError(domain: "PrismMetalSSIM", code: 2, userInfo: [NSLocalizedDescriptionKey: "GPU threadgroup capacity < 256"])
        }
        horizontal.dispatchThreadgroups(
            MTLSize(width: (analysisWidth + 15) / 16, height: (analysisHeight + 15) / 16, depth: 1),
            threadsPerThreadgroup: MTLSize(width: 16, height: 16, depth: 1)
        )
        horizontal.endEncoding()

        guard let vertical = commandBuffer.makeComputeCommandEncoder() else {
            throw NSError(domain: "PrismMetalSSIM", code: 3)
        }
        vertical.setComputePipelineState(pipelineVerticalLCS)
        for plane in 0..<5 {
            vertical.setBuffer(slot.intermediate, offset: plane * planeBytes, index: plane)
        }
        vertical.setBuffer(slot.partials, offset: 0, index: 5)
        vertical.setBytes(&localParams, length: MemoryLayout<PrismSSIMParams>.stride, index: 6)
        vertical.dispatchThreadgroups(
            MTLSize(width: Int(params.groupsX), height: Int(params.groupsY), depth: 1),
            threadsPerThreadgroup: MTLSize(width: 32, height: 8, depth: 1)
        )
        vertical.endEncoding()

        guard let reduce = commandBuffer.makeComputeCommandEncoder() else {
            throw NSError(domain: "PrismMetalSSIM", code: 4)
        }
        reduce.setComputePipelineState(pipelineFinalReduce)
        reduce.setBuffer(slot.partials, offset: 0, index: 0)
        reduce.setBuffer(slot.result, offset: 0, index: 1)
        reduce.setBytes(&localParams, length: MemoryLayout<PrismSSIMParams>.stride, index: 2)
        reduce.dispatchThreadgroups(
            MTLSize(width: 1, height: 1, depth: 1),
            threadsPerThreadgroup: MTLSize(width: 256, height: 1, depth: 1)
        )
        reduce.endEncoding()
    }

    private func dispatchDownscale(
        encoder: MTLComputeCommandEncoder,
        source: MTLTexture,
        destination: MTLTexture,
        params: PrismDownscaleParams
    ) {
        var dp = params
        encoder.setTexture(source, index: 0)
        encoder.setTexture(destination, index: 1)
        encoder.setBytes(&dp, length: MemoryLayout<PrismDownscaleParams>.stride, index: 0)
        encoder.dispatchThreadgroups(
            MTLSize(width: (destination.width + 15) / 16, height: (destination.height + 15) / 16, depth: 1),
            threadsPerThreadgroup: MTLSize(width: 16, height: 16, depth: 1)
        )
    }

    /// 严格有界 Slot 池获取：绝不溢出分配无界私有显存，高并发时纯异步挂起排队复用固定 Slot
    private func acquireSlot() async -> PrismSSIMBufferSlot {
        if let slot: PrismSSIMBufferSlot = poolLock.withLock({ () -> PrismSSIMBufferSlot? in
            guard let index = freeSlotIndices.popLast() else { return nil }
            return slots[index]
        }) {
            return slot
        }
        return await withCheckedContinuation { continuation in
            let immediateSlot: PrismSSIMBufferSlot? = poolLock.withLock {
                if let index = freeSlotIndices.popLast() {
                    return slots[index]
                }
                slotWaiters.append(continuation)
                return nil
            }
            if let immediateSlot {
                continuation.resume(returning: immediateSlot)
            }
        }
    }

    private func releaseSlot(_ slot: PrismSSIMBufferSlot) {
        guard slot.poolIndex >= 0 else { return }
        let nextWaiter: CheckedContinuation<PrismSSIMBufferSlot, Never>? = poolLock.withLock {
            if !slotWaiters.isEmpty {
                return slotWaiters.removeFirst()
            }
            freeSlotIndices.append(slot.poolIndex)
            return nil
        }
        nextWaiter?.resume(returning: slot)
    }

    private func flushTextureCacheIfNeeded() {
        flushLock.lock()
        framesSinceFlush += 1
        let shouldFlush = framesSinceFlush >= 8
        if shouldFlush { framesSinceFlush = 0 }
        flushLock.unlock()
        guard shouldFlush else { return }
        flushTextureCache()
    }

    private func recordFailure() {
        statsLock.lock()
        mutableStats.failures += 1
        statsLock.unlock()
    }

    private func recordCompletion(commandBuffer: MTLCommandBuffer, value: Float?) {
        let gpuSeconds = (commandBuffer.gpuEndTime > commandBuffer.gpuStartTime)
            ? (commandBuffer.gpuEndTime - commandBuffer.gpuStartTime) : 0
        statsLock.lock()
        mutableStats.commandBuffers += 1
        mutableStats.gpuSeconds += gpuSeconds
        if value != nil { mutableStats.frames += 1 } else { mutableStats.failures += 1 }
        statsLock.unlock()
    }

    private static func makeSlot(
        index: Int,
        device: MTLDevice,
        planeBytes: Int,
        partialsBytes: Int,
        analysisWidth: Int,
        analysisHeight: Int
    ) -> PrismSSIMBufferSlot? {
        guard
            let intermediate = device.makeBuffer(length: planeBytes * 5, options: .storageModePrivate),
            let partials = device.makeBuffer(length: partialsBytes, options: .storageModePrivate),
            let result = device.makeBuffer(length: 256, options: .storageModeShared),
            let resizedA = makeAnalysisTexture(width: analysisWidth, height: analysisHeight, device: device),
            let resizedB = makeAnalysisTexture(width: analysisWidth, height: analysisHeight, device: device)
        else { return nil }
        return PrismSSIMBufferSlot(
            poolIndex: index,
            intermediate: intermediate,
            partials: partials,
            result: result,
            resizedA: resizedA,
            resizedB: resizedB
        )
    }

    private static func makeAnalysisTexture(width: Int, height: Int, device: MTLDevice) -> MTLTexture? {
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .r16Float, width: width, height: height, mipmapped: false
        )
        descriptor.usage = [.shaderRead, .shaderWrite]
        descriptor.storageMode = .private
        return device.makeTexture(descriptor: descriptor)
    }

    private static func alignUp(_ value: Int, to alignment: Int) -> Int {
        ((value + alignment - 1) / alignment) * alignment
    }

    private static let metalShaderSource: String = """
    #include <metal_stdlib>
    using namespace metal;

    constant float gauss11[11] = {
        0.001028380f, 0.007598758f, 0.036000772f, 0.109360690f, 0.213005538f,
        0.266011725f, 0.213005538f, 0.109360690f, 0.036000772f, 0.007598758f,
        0.001028380f
    };

    struct SSIMParams {
        uint width;
        uint height;
        uint groupsX;
        uint groupsY;
        uint partialsCount;
        uint pixelCount;
    };

    struct DownscaleParams {
        uint rotation;
        uint mirrored;
    };

    constant float C1 = 0.0001f;
    constant float C2 = 0.0009f;
    constant float C3 = 0.00045f;
    constant float Y_OFFSET = 16.0f / 255.0f;
    constant float Y_SCALE = 219.0f / 255.0f;

    static inline int reflect101(int i, int n) {
        if (n <= 1) return 0;
        if (i < 0) i = -i;
        else if (i >= n) i = 2 * n - 2 - i;
        return clamp(i, 0, n - 1);
    }

    static inline float luma420v(float raw) {
        return saturate((raw - Y_OFFSET) / Y_SCALE);
    }

    static inline float2 mapDisplayUV(float u, float v, uint rotation, uint mirrored) {
        if (mirrored != 0u) u = 1.0f - u;
        if (rotation == 1u) return float2(v, 1.0f - u);       // 90 deg CW
        if (rotation == 2u) return float2(1.0f - u, 1.0f - v);// 180 deg
        if (rotation == 3u) return float2(1.0f - v, u);       // 270 deg CW
        return float2(u, v);
    }

    kernel void luma_downscale(
        texture2d<float, access::sample> src [[texture(0)]],
        texture2d<float, access::write> dst [[texture(1)]],
        constant DownscaleParams& dp [[buffer(0)]],
        uint2 gid [[thread_position_in_grid]])
    {
        const uint dw = dst.get_width();
        const uint dh = dst.get_height();
        if (gid.x >= dw || gid.y >= dh) return;
        constexpr sampler s(address::clamp_to_edge, filter::linear, coord::normalized);
        float acc = 0.0f;
        for (int j = 0; j < 4; ++j) {
            const float v = (float(gid.y) + (float(j) + 0.5f) * 0.25f) / float(max(dh, 1u));
            for (int i = 0; i < 4; ++i) {
                const float u = (float(gid.x) + (float(i) + 0.5f) * 0.25f) / float(max(dw, 1u));
                acc += src.sample(s, mapDisplayUV(u, v, dp.rotation, dp.mirrored)).r;
            }
        }
        dst.write(float4(acc * (1.0f / 16.0f), 0.0f, 0.0f, 1.0f), gid);
    }

    kernel void ssim_horizontal_420v(
        texture2d<float, access::read>  imgA  [[texture(0)]],
        texture2d<float, access::read>  imgB  [[texture(1)]],
        device float*                   mu1h  [[buffer(0)]],
        device float*                   mu2h  [[buffer(1)]],
        device float*                   s1h   [[buffer(2)]],
        device float*                   s2h   [[buffer(3)]],
        device float*                   s12h  [[buffer(4)]],
        constant SSIMParams&            p     [[buffer(5)]],
        uint2                           gid   [[thread_position_in_grid]])
    {
        if (gid.x >= p.width || gid.y >= p.height) return;
        const int w = int(p.width);
        float m1 = 0.0f, m2 = 0.0f, e1 = 0.0f, e2 = 0.0f, e12 = 0.0f;
        for (int i = 0; i < 11; ++i) {
            const uint xi = uint(reflect101(int(gid.x) + i - 5, w));
            const float a = luma420v(imgA.read(uint2(xi, gid.y)).r);
            const float b = luma420v(imgB.read(uint2(xi, gid.y)).r);
            const float wt = gauss11[i];
            m1 += a * wt; m2 += b * wt;
            e1 += a * a * wt; e2 += b * b * wt; e12 += a * b * wt;
        }
        const uint idx = gid.y * p.width + gid.x;
        mu1h[idx] = m1; mu2h[idx] = m2; s1h[idx] = e1; s2h[idx] = e2; s12h[idx] = e12;
    }

    kernel void ssim_horizontal_fullrange(
        texture2d<float, access::read>  imgA  [[texture(0)]],
        texture2d<float, access::read>  imgB  [[texture(1)]],
        device float*                   mu1h  [[buffer(0)]],
        device float*                   mu2h  [[buffer(1)]],
        device float*                   s1h   [[buffer(2)]],
        device float*                   s2h   [[buffer(3)]],
        device float*                   s12h  [[buffer(4)]],
        constant SSIMParams&            p     [[buffer(5)]],
        uint2                           gid   [[thread_position_in_grid]])
    {
        if (gid.x >= p.width || gid.y >= p.height) return;
        const int w = int(p.width);
        float m1 = 0.0f, m2 = 0.0f, e1 = 0.0f, e2 = 0.0f, e12 = 0.0f;
        for (int i = 0; i < 11; ++i) {
            const uint xi = uint(reflect101(int(gid.x) + i - 5, w));
            const float a = imgA.read(uint2(xi, gid.y)).r;
            const float b = imgB.read(uint2(xi, gid.y)).r;
            const float wt = gauss11[i];
            m1 += a * wt; m2 += b * wt;
            e1 += a * a * wt; e2 += b * b * wt; e12 += a * b * wt;
        }
        const uint idx = gid.y * p.width + gid.x;
        mu1h[idx] = m1; mu2h[idx] = m2; s1h[idx] = e1; s2h[idx] = e2; s12h[idx] = e12;
    }

    kernel void ssim_vertical_lcs_reduce(
        device const float*  mu1h     [[buffer(0)]],
        device const float*  mu2h     [[buffer(1)]],
        device const float*  s1h      [[buffer(2)]],
        device const float*  s2h      [[buffer(3)]],
        device const float*  s12h     [[buffer(4)]],
        device float*        partials [[buffer(5)]],
        constant SSIMParams& p        [[buffer(6)]],
        uint2                gid      [[thread_position_in_grid]],
        uint2                lid      [[thread_position_in_threadgroup]],
        uint2                tgid     [[threadgroup_position_in_grid]],
        uint                 simdLane [[thread_index_in_simdgroup]],
        uint                 simdGroup [[simdgroup_index_in_threadgroup]],
        uint                 simdGroups [[simdgroups_per_threadgroup]])
    {
        const int h = int(p.height);
        float ssim = 0.0f;
        if (gid.x < p.width && gid.y < p.height) {
            float m1 = 0.0f, m2 = 0.0f, e1 = 0.0f, e2 = 0.0f, e12 = 0.0f;
            for (int i = 0; i < 11; ++i) {
                const uint yi = uint(reflect101(int(gid.y) + i - 5, h));
                const uint idx = yi * p.width + gid.x;
                const float wt = gauss11[i];
                m1 += mu1h[idx] * wt; m2 += mu2h[idx] * wt;
                e1 += s1h[idx] * wt; e2 += s2h[idx] * wt; e12 += s12h[idx] * wt;
            }
            const float mu1sq = m1 * m1;
            const float mu2sq = m2 * m2;
            const float var1 = fmax(0.0f, e1 - mu1sq);
            const float var2 = fmax(0.0f, e2 - mu2sq);
            const float cov = e12 - m1 * m2;
            const float sigma12 = sqrt(var1 * var2);
            const float L = (2.0f * m1 * m2 + C1) / (mu1sq + mu2sq + C1);
            const float C = (2.0f * sigma12 + C2) / (var1 + var2 + C2);
            const float S = (cov + C3) / (sigma12 + C3);
            ssim = L * C * S;
        }
        const float sgSum = simd_sum(ssim);
        threadgroup float sgSums[32];
        if (simdLane == 0u && simdGroup < 32u) sgSums[simdGroup] = sgSum;
        threadgroup_barrier(mem_flags::mem_threadgroup);
        if (lid.x == 0u && lid.y == 0u) {
            const uint count = min(simdGroups, 32u);
            float total = 0.0f;
            for (uint j = 0u; j < count; ++j) total += sgSums[j];
            partials[tgid.y * p.groupsX + tgid.x] = total;
        }
    }

    kernel void ssim_final_reduce(
        device const float*  partials [[buffer(0)]],
        device float*        result   [[buffer(1)]],
        constant SSIMParams& p        [[buffer(2)]],
        uint                 tid      [[thread_position_in_grid]],
        uint                 lid      [[thread_position_in_threadgroup]],
        uint                 simdLane [[thread_index_in_simdgroup]],
        uint                 simdGroup [[simdgroup_index_in_threadgroup]],
        uint                 simdGroups [[simdgroups_per_threadgroup]])
    {
        float sum = 0.0f;
        for (uint i = tid; i < p.partialsCount; i += 256u) {
            sum += partials[i];
        }
        const float warpSum = simd_sum(sum);
        threadgroup float groupSums[32];
        if (simdLane == 0u && simdGroup < 32u) groupSums[simdGroup] = warpSum;
        threadgroup_barrier(mem_flags::mem_threadgroup);
        if (lid == 0u) {
            const uint count = min(simdGroups, 32u);
            float total = 0.0f;
            for (uint i = 0u; i < count; ++i) total += groupSums[i];
            result[0] = total / float(max(p.pixelCount, 1u));
        }
    }
    """
}

/// 零拷贝双视频 Metal SSIM 对比结果
public struct VideoSSIMComparisonResult: Sendable {
    public let meanSSIM: Double
    public let minSSIM: Double
    public let maxSSIM: Double
    public let sampleCount: Int
    public let comparedDuration: Double
    public let durationA: Double
    public let durationB: Double
    public let resolutionA: CGSize?
    public let resolutionB: CGSize?
    public let elapsedSeconds: Double
}

/// 顺序硬件解码 + 零拷贝 Metal GPU SSIM 视频比对服务（含全链路 CloudGuard 防护）
public enum MetalVideoSSIMComparator {
    /// 将 AVAssetTrack.preferredTransform 解析为离散旋转角（0=0°, 1=90° CW, 2=180°, 3=270° CW）与水平镜像标志
    public static func extractDiscreteTransform(_ t: CGAffineTransform) -> (rotation: UInt32, mirrored: UInt32) {
        let det = t.a * t.d - t.b * t.c
        let mirrored: UInt32 = det < 0 ? 1 : 0
        let a = mirrored == 1 ? -t.a : t.a
        let b = t.b
        var angle = atan2(b, a)
        if angle < 0 { angle += 2.0 * .pi }
        let quarter = Int((angle / (.pi / 2.0)).rounded()) % 4
        return (UInt32((quarter + 4) % 4), mirrored)
    }

    private struct FrameSample {
        let pts: Double
        let pixelBuffer: CVPixelBuffer
        let sampleBuffer: CMSampleBuffer
    }

    private final class DecodedVideoStream: @unchecked Sendable {
        private let reader: AVAssetReader
        private let output: AVAssetReaderTrackOutput
        let frameDuration: Double
        let naturalSize: CGSize
        let rotation: UInt32
        let mirrored: UInt32
        private var pending: FrameSample?
        private var basePTS: Double?

        private static var outputSettings: [String: Any] {
            [
                kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
                kCVPixelBufferMetalCompatibilityKey as String: true,
                kCVPixelBufferIOSurfacePropertiesKey as String: [String: Any]()
            ]
        }

        init(url: URL, timeRange: CMTimeRange) async throws {
            let asset = AVURLAsset(url: url)
            let tracks = try await asset.loadTracks(withMediaType: .video)
            guard let track = tracks.first else {
                throw NSError(domain: "PrismMetalSSIM", code: 10, userInfo: [NSLocalizedDescriptionKey: L("未找到视频轨道：\(url.lastPathComponent)", "No video track found: \(url.lastPathComponent)")])
            }
            let rawFPS = Double(try await track.load(.nominalFrameRate))
            let fps = (rawFPS.isFinite && rawFPS > 0) ? min(240.0, max(1.0, rawFPS)) : 30.0
            let size = try await track.load(.naturalSize)
            let transform = try await track.load(.preferredTransform)
            let transformed = size.applying(transform)
            let w = transformed.width.isFinite ? abs(transformed.width) : 0
            let h = transformed.height.isFinite ? abs(transformed.height) : 0
            self.naturalSize = CGSize(width: w, height: h)
            self.frameDuration = 1.0 / fps
            let discrete = MetalVideoSSIMComparator.extractDiscreteTransform(transform)
            self.rotation = discrete.rotation
            self.mirrored = discrete.mirrored

            let reader = try AVAssetReader(asset: asset)
            reader.timeRange = timeRange
            let output = AVAssetReaderTrackOutput(track: track, outputSettings: Self.outputSettings)
            output.alwaysCopiesSampleData = false
            guard reader.canAdd(output) else {
                throw NSError(domain: "PrismMetalSSIM", code: 11, userInfo: [NSLocalizedDescriptionKey: L("AVAssetReader 无法挂载输出轨", "AVAssetReader failed to attach track output")])
            }
            reader.add(output)
            self.reader = reader
            self.output = output
            guard reader.startReading() else {
                throw NSError(domain: "PrismMetalSSIM", code: 12, userInfo: [NSLocalizedDescriptionKey: L("AVAssetReader 启动失败", "Failed to start AVAssetReader")])
            }
        }

        deinit {
            reader.cancelReading()
        }

        func cancel() {
            pending = nil
            reader.cancelReading()
        }

        func peek() throws -> FrameSample? {
            if let pending { return pending }
            pending = try readNext()
            return pending
        }

        func consume() { pending = nil }

        private func readNext() throws -> FrameSample? {
            while true {
                if Task.isCancelled { throw CancellationError() }
                guard let sb = output.copyNextSampleBuffer() else {
                    if reader.status == .failed {
                        throw reader.error ?? NSError(domain: "PrismMetalSSIM", code: 13)
                    }
                    return nil
                }
                if Task.isCancelled { throw CancellationError() }
                guard let pb = CMSampleBufferGetImageBuffer(sb),
                      CVPixelBufferGetPixelFormatType(pb) == kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange else {
                    continue
                }
                let rawPTS = CMTimeGetSeconds(CMSampleBufferGetPresentationTimeStamp(sb))
                guard rawPTS.isFinite else { continue }
                if basePTS == nil { basePTS = rawPTS }
                let relPTS = max(0, rawPTS - (basePTS ?? 0))
                return FrameSample(pts: relPTS, pixelBuffer: pb, sampleBuffer: sb)
            }
        }
    }

    /// 对两个本地视频执行顺序硬件解码 + 零拷贝 GPU SSIM 采样对比（自动对齐旋转矩阵与非零起始 PTS，取消严格抛 CancellationError）
    public static func compare(
        urlA: URL,
        urlB: URL,
        sampleRate: Double = 0.5,
        maxDuration: Double? = 45.0,
        calculator: MetalSSIMCalculator? = MetalSSIMCalculator.shared
    ) async throws -> VideoSSIMComparisonResult {
        try Task.checkCancellation()
        guard !CloudGuard.isDatalessOrSymlinkTargetDataless(urlA),
              !CloudGuard.isDatalessOrSymlinkTargetDataless(urlB) else {
            throw NSError(domain: "PrismMetalSSIM", code: 423, userInfo: [NSLocalizedDescriptionKey: L("跳过仅云端占位视频以避免触发隐式下载", "Skipped cloud-only video placeholder to avoid implicit download")])
        }
        guard let calc = calculator else {
            throw NSError(domain: "PrismMetalSSIM", code: 14, userInfo: [NSLocalizedDescriptionKey: L("Metal GPU 不可用", "Metal GPU unavailable")])
        }
        let startedAt = CFAbsoluteTimeGetCurrent()
        let assetA = AVURLAsset(url: urlA)
        let assetB = AVURLAsset(url: urlB)
        async let durATask = assetA.load(.duration)
        async let durBTask = assetB.load(.duration)
        let durA = CMTimeGetSeconds(try await durATask)
        let durB = CMTimeGetSeconds(try await durBTask)
        guard durA.isFinite, durB.isFinite, durA > 0, durB > 0 else {
            throw NSError(domain: "PrismMetalSSIM", code: 15, userInfo: [NSLocalizedDescriptionKey: L("视频时长无效", "Invalid video duration")])
        }
        var compareDur = min(durA, durB, 3600.0)
        if let maxDuration, maxDuration.isFinite, maxDuration > 0 { compareDur = min(compareDur, maxDuration) }
        guard compareDur.isFinite, compareDur > 0 else {
            throw NSError(domain: "PrismMetalSSIM", code: 15, userInfo: [NSLocalizedDescriptionKey: L("视频时长无效", "Invalid video duration")])
        }

        let safeRate = sampleRate.isFinite ? max(0.1, min(10.0, sampleRate)) : 0.5
        let timeRange = CMTimeRange(start: .zero, duration: CMTime(seconds: compareDur, preferredTimescale: 600))
        let streamA = try await DecodedVideoStream(url: urlA, timeRange: timeRange)
        let streamB = try await DecodedVideoStream(url: urlB, timeRange: timeRange)
        defer {
            streamA.cancel()
            streamB.cancel()
            calc.flushTextureCache()
        }

        let maxFrameDur = max(streamA.frameDuration, streamB.frameDuration)
        let tolerance = max(0.016, min(1.0, 0.5 * (maxFrameDur.isFinite ? maxFrameDur : 1.0 / 30.0)))
        let rawSamples = compareDur * safeRate
        let totalSamples = max(1, min(3600, rawSamples.isFinite ? Int(rawSamples) : 1))

        var scores: [Double] = []
        scores.reserveCapacity(totalSamples)

        for targetIndex in 0..<totalSamples {
            try Task.checkCancellation()
            let target = Double(targetIndex) / safeRate
            while let f = try streamA.peek(), f.pts < target - tolerance { streamA.consume() }
            while let f = try streamB.peek(), f.pts < target - tolerance { streamB.consume() }
            guard var fA = try streamA.peek(), var fB = try streamB.peek() else { break }

            var attempts = 0
            while abs(fA.pts - fB.pts) > tolerance && attempts < 2 {
                if fA.pts < fB.pts {
                    streamA.consume()
                    guard let nA = try streamA.peek() else { break }
                    fA = nA
                } else {
                    streamB.consume()
                    guard let nB = try streamB.peek() else { break }
                    fB = nB
                }
                attempts += 1
            }

            if abs(fA.pts - fB.pts) <= tolerance {
                streamA.consume()
                streamB.consume()
                if let val = await calc.calculateSSIM(
                    pixelBufferA: fA.pixelBuffer,
                    pixelBufferB: fB.pixelBuffer,
                    rotationA: streamA.rotation,
                    mirroredA: streamA.mirrored,
                    rotationB: streamB.rotation,
                    mirroredB: streamB.mirrored
                ) {
                    scores.append(Double(val))
                }
                withExtendedLifetime((fA.sampleBuffer, fB.sampleBuffer)) {}
            } else {
                if fA.pts < fB.pts { streamA.consume() } else { streamB.consume() }
            }
        }

        try Task.checkCancellation()
        guard !scores.isEmpty else {
            throw NSError(domain: "PrismMetalSSIM", code: 16, userInfo: [NSLocalizedDescriptionKey: L("未能提取到有效的同步视频帧对", "Failed to extract valid synchronized video frame pairs")])
        }
        let mean = scores.reduce(0, +) / Double(scores.count)
        return VideoSSIMComparisonResult(
            meanSSIM: mean,
            minSSIM: scores.min() ?? mean,
            maxSSIM: scores.max() ?? mean,
            sampleCount: scores.count,
            comparedDuration: compareDur,
            durationA: durA,
            durationB: durB,
            resolutionA: streamA.naturalSize,
            resolutionB: streamB.naturalSize,
            elapsedSeconds: CFAbsoluteTimeGetCurrent() - startedAt
        )
    }
}
