import Foundation
import Metal
import CoreImage
import ImageIO
import AppKit

/// 计算性能释放策略：默认「性能最大释放」，支持智能 CPU+GPU 混动与极致省电模式
public enum PerformanceProfile: String, CaseIterable, Codable, Sendable {
    case maxBurst = "性能最大释放 (默认 · CPU+GPU全开)"
    case autoHybrid = "智能混动 (按温控与负载自动切换 CPU/GPU)"
    case ecoLowPower = "极致省电静音 (低并发 · 仅 CPU)"

    public var localizedName: String {
        switch self {
        case .maxBurst: return L("性能最大释放 (默认 · CPU+GPU全开)", "Max Performance (Default · CPU+GPU)")
        case .autoHybrid: return L("智能混动 (按温控与负载自动切换 CPU/GPU)", "Smart Hybrid (Thermal & Load Aware)")
        case .ecoLowPower: return L("极致省电静音 (低并发 · 仅 CPU)", "Eco Silent (Low Concurrency · CPU Only)")
        }
    }

    public var shortBadge: String {
        switch self {
        case .maxBurst: return L("⚡ 性能全开", "⚡ Max Perf")
        case .autoHybrid: return L("⚖️ 智能混动", "⚖️ Smart Hybrid")
        case .ecoLowPower: return L("🍃 省电静音", "🍃 Eco Silent")
        }
    }
}

/// 硬件加速与异构计算调度引擎（Apple Metal GPU + CoreImage + 多核 CPU）
public final class PerformanceEngine: @unchecked Sendable {
    public static let shared = PerformanceEngine()

    private let lock = NSLock()
    private let metalDevice: MTLDevice?
    private let ciContext: CIContext?

    private var _profile: PerformanceProfile
    private var _enableMetalGPU: Bool

    public init() {
        let cfg = ThemeConfig.load()
        self._profile = cfg.performanceProfile
        self._enableMetalGPU = cfg.enableMetalGPU

        let dev = MTLCreateSystemDefaultDevice()
        self.metalDevice = dev
        if let dev {
            // cacheIntermediates: false 确保 Metal 离屏缓冲不滞留显存/物理内存
            self.ciContext = CIContext(mtlDevice: dev, options: [
                .cacheIntermediates: false,
                .highQualityDownsample: true,
                .workingColorSpace: CGColorSpaceCreateDeviceRGB()
            ])
        } else {
            self.ciContext = nil
        }
    }

    public var isMetalAvailable: Bool {
        metalDevice != nil && ciContext != nil
    }

    public var gpuDeviceName: String {
        metalDevice?.name ?? "无可用 Metal GPU"
    }

    public var profile: PerformanceProfile {
        lock.lock()
        defer { lock.unlock() }
        return _profile
    }

    public var enableMetalGPU: Bool {
        lock.lock()
        defer { lock.unlock() }
        return _enableMetalGPU
    }

    public func configure(profile: PerformanceProfile, enableMetalGPU: Bool) {
        lock.lock()
        _profile = profile
        _enableMetalGPU = enableMetalGPU
        lock.unlock()
    }

    /// 根据当前性能策略与系统温控动态决定并发度
    public func effectiveThumbnailConcurrency() -> Int {
        let cores = max(2, ProcessInfo.processInfo.activeProcessorCount)
        let thermal = ProcessInfo.processInfo.thermalState
        let lowPower = ProcessInfo.processInfo.isLowPowerModeEnabled

        switch profile {
        case .maxBurst:
            // 平衡多核吞吐与瞬时大图解码峰值内存：最高 6 路并发加速大目录预热，同时避免瞬时爆内存
            return min(6, max(4, cores / 2))
        case .autoHybrid:
            if lowPower || thermal == .serious || thermal == .critical {
                return 2
            }
            return min(3, max(2, cores / 3))
        case .ecoLowPower:
            return 2
        }
    }

    /// 智能决策当前图片缩略图是否走 Metal GPU 管线
    public func shouldUseMetalGPU(forFileBytes fileBytes: Int64) -> Bool {
        guard isMetalAvailable, enableMetalGPU else { return false }
        switch profile {
        case .maxBurst:
            return true
        case .autoHybrid:
            let thermal = ProcessInfo.processInfo.thermalState
            if ProcessInfo.processInfo.isLowPowerModeEnabled || thermal == .critical {
                return false
            }
            // 中大图优先走 GPU 硬件 Lanczos 缩放，极小图直接 CPU ImageIO 零上下文切换
            return fileBytes >= 256 * 1024
        case .ecoLowPower:
            return false
        }
    }

    /// 使用 Metal GPU + CILanczosScaleTransform 对本地图像进行硬件加速高质量缩略图渲染
    public func renderImageThumbnailWithMetal(url: URL, maxPixelSize: Int) -> CGImage? {
        guard let ctx = ciContext else { return nil }
        return autoreleasepool {
            guard let src = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }
            // 上限 1600px 防止画廊模式 2x 解码至 3840px 导致单张位图暴涨至 40MB+
            let decodeLimit = min(max(maxPixelSize, 384), 1600)
            let decodeOpts: [CFString: Any] = [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceThumbnailMaxPixelSize: decodeLimit,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceShouldCacheImmediately: false
            ]
            guard let decoded = CGImageSourceCreateThumbnailAtIndex(src, 0, decodeOpts as CFDictionary) else {
                return nil
            }
            let w = CGFloat(decoded.width)
            let h = CGFloat(decoded.height)
            guard w > 0, h > 0 else { return nil }
            let targetMax = CGFloat(maxPixelSize)
            if max(w, h) <= targetMax {
                return decoded
            }

            let scale = targetMax / max(w, h)
            let ciImg = CIImage(cgImage: decoded)
            guard let filter = CIFilter(name: "CILanczosScaleTransform") else { return decoded }
            filter.setValue(ciImg, forKey: kCIInputImageKey)
            filter.setValue(scale, forKey: kCIInputScaleKey)
            filter.setValue(1.0, forKey: kCIInputAspectRatioKey)
            guard let output = filter.outputImage else { return decoded }
            return ctx.createCGImage(output, from: output.extent.integral)
        }
    }

    /// 主动清理 CoreImage / Metal 中间缓存（关窗或内存告警时调用）
    public func purgeGPUMemory() {
        ciContext?.clearCaches()
    }
}
