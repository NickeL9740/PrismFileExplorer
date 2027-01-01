import Foundation
import CryptoKit
import ImageIO
import CoreGraphics

// MARK: - Optional Vision Addon Bridge (Isolated Directory, Multi-Model Hardware Recommendation, Zero-Residue Uninstall, B-First -> A-Second Hybrid)

public struct VisionModelOption: Codable, Sendable, Equatable {
    public let id: String
    public let displayName: String
    public let tierBadge: String
    public let estimatedSizeText: String
    public let summary: String
    public let minRecommendedRAMGB: Int

    public init(
        id: String,
        displayName: String,
        tierBadge: String,
        estimatedSizeText: String,
        summary: String,
        minRecommendedRAMGB: Int
    ) {
        self.id = id
        self.displayName = displayName
        self.tierBadge = tierBadge
        self.estimatedSizeText = estimatedSizeText
        self.summary = summary
        self.minRecommendedRAMGB = minRecommendedRAMGB
    }

    public static var presets: [VisionModelOption] {
        [
            VisionModelOption(
                id: "google/siglip2-so400m-patch14-384",
                displayName: "SigLIP 2 So400M (384px)",
                tierBadge: L("精度与速度甜点", "Accuracy & Speed Sweet Spot"),
                estimatedSizeText: L("约 3.5 GB 磁盘 · ~2.2 GB 显存", "~3.5 GB disk · ~2.2 GB VRAM"),
                summary: L("新一代 1152 维高精度视觉主干，区分画风相近的二次元插画与复杂 UI 界面最稳。", "Next-gen 1152-dim high-precision vision backbone; best for distinguishing similar anime art styles and complex UIs."),
                minRecommendedRAMGB: 16
            ),
            VisionModelOption(
                id: "google/siglip2-base-patch16-384",
                displayName: "SigLIP 2 Base (384px)",
                tierBadge: L("轻量均衡", "Lightweight Balanced"),
                estimatedSizeText: L("约 1.5 GB 磁盘 · ~0.9 GB 显存", "~1.5 GB disk · ~0.9 GB VRAM"),
                summary: L("新一代轻量模型，扫描极快且增强了中英文多语言画面语义理解，适合 8–16 GB 内存设备。", "Next-gen lightweight model with fast scanning and enhanced multilingual visual understanding; ideal for 8–16 GB RAM."),
                minRecommendedRAMGB: 8
            ),
            VisionModelOption(
                id: "google/siglip-base-patch16-384",
                displayName: "SigLIP 1 Base (384px)",
                tierBadge: L("经典省内存", "Classic Low-Memory"),
                estimatedSizeText: L("约 1.5 GB 磁盘 · ~0.8 GB 显存", "~1.5 GB disk · ~0.8 GB VRAM"),
                summary: L("初代经典轻量模型，内存占用最小，直接兼容早期导入的 prototypes.npz 记忆库。", "First-gen compact model with minimal memory footprint; directly compatible with legacy prototypes.npz memories."),
                minRecommendedRAMGB: 8
            )
        ]
    }

    public static func preset(for modelID: String) -> VisionModelOption? {
        presets.first { $0.id == modelID }
    }
}

public struct VisionAddonConfig: Codable, Sendable, Equatable {
    public var activeModelID: String
    public var hfMirrorEndpoint: String

    public init(activeModelID: String, hfMirrorEndpoint: String = "") {
        self.activeModelID = activeModelID
        self.hfMirrorEndpoint = hfMirrorEndpoint
    }
}

public struct VisionAddonStatus: Codable, Sendable {
    public let addonID: String
    public let isInstalled: Bool
    public let isModelReady: Bool
    public let hasPrototypes: Bool
    public let prototypeClasses: Int
    public let prototypeCount: Int
    public let diskUsageBytes: Int64
    public let addonDirectoryPath: String
    public let activeModelID: String
    public let activeModelDisplayName: String
    public let downloadedModels: [String]
    public let recommendedModelID: String
}

public struct VisionAddonScanItem: Codable, Sendable {
    public let path: String
    public let category: String
    public let sim: Double
    public let margin: Double
    public let needsOCR: Bool
    public let clusterID: Int?

    public init(
        path: String,
        category: String,
        sim: Double,
        margin: Double,
        needsOCR: Bool,
        clusterID: Int? = nil
    ) {
        self.path = path
        self.category = category
        self.sim = sim
        self.margin = margin
        self.needsOCR = needsOCR
        self.clusterID = clusterID
    }
}

public struct VisionAddonLearnResult: Codable, Sendable {
    public let ok: Bool
    public let classes: Int
    public let totalPrototypes: Int
    public let totalImages: Int
    public let message: String
}

public struct SortedReferenceSummary: Codable, Sendable, Equatable {
    public let categoryCount: Int
    public let imageCount: Int
    public let categories: [String]
    public let fingerprint: String

    public var hasReferences: Bool {
        categoryCount > 0 && imageCount > 0
    }

    public init(categoryCount: Int, imageCount: Int, categories: [String], fingerprint: String) {
        self.categoryCount = categoryCount
        self.imageCount = imageCount
        self.categories = categories
        self.fingerprint = fingerprint
    }
}

/// 保存在目标根目录下的断点续跑状态（任务完整完成后自动删除）
public struct SmartClassifyCheckpoint: Codable, Sendable {
    public var version: Int
    public var updatedAt: String
    public var modelID: String
    public var gpuMode: String
    public var ruleSetName: String
    public var savedRuleSet: SmartClassifyRuleSet?
    public var autoExecuteMove: Bool
    public var totalTargetCount: Int
    public var gpuItemsByPath: [String: VisionAddonScanItem]
    public var ocrFeaturesByPath: [String: SmartImageFeature]
    public var completedPlanItems: [SmartClassifyPlanItem]

    public init(
        version: Int = 1,
        updatedAt: String = ISO8601DateFormatter().string(from: Date()),
        modelID: String,
        gpuMode: String,
        ruleSetName: String,
        savedRuleSet: SmartClassifyRuleSet? = nil,
        autoExecuteMove: Bool = false,
        totalTargetCount: Int = 0,
        gpuItemsByPath: [String: VisionAddonScanItem] = [:],
        ocrFeaturesByPath: [String: SmartImageFeature] = [:],
        completedPlanItems: [SmartClassifyPlanItem] = []
    ) {
        self.version = version
        self.updatedAt = updatedAt
        self.modelID = modelID
        self.gpuMode = gpuMode
        self.ruleSetName = ruleSetName
        self.savedRuleSet = savedRuleSet
        self.autoExecuteMove = autoExecuteMove
        self.totalTargetCount = totalTargetCount
        self.gpuItemsByPath = gpuItemsByPath
        self.ocrFeaturesByPath = ocrFeaturesByPath
        self.completedPlanItems = completedPlanItems
    }
}

public struct SmartClassifyCheckpointSummary: Sendable, Equatable {
    public let modelID: String
    public let gpuMode: String
    public let autoExecuteMove: Bool
    public let totalCurrentImages: Int
    public let gpuCompletedCount: Int
    public let ocrCompletedCount: Int
    public let completedPlanCount: Int
    public let updatedAt: String

    public var hasResumableWork: Bool {
        totalCurrentImages > 0 && (gpuCompletedCount > 0 || ocrCompletedCount > 0 || completedPlanCount > 0)
    }
}

/// 当前目标目录下的子文件夹盘点（包含随手建的临时目录与空目录，供 AI 全局元素分析与合并治理使用）
public struct DirectorySubfolderInfo: Codable, Sendable, Equatable {
    public let relativePath: String
    public let imageCount: Int
    public let isTopLevelAdHoc: Bool

    public init(relativePath: String, imageCount: Int, isTopLevelAdHoc: Bool) {
        self.relativePath = relativePath
        self.imageCount = imageCount
        self.isTopLevelAdHoc = isTopLevelAdHoc
    }
}

/// AI 针对随手建目录或重复目录给出的结构化治理建议（合并 / 归位 / 转正）
public struct SmartClassifyFolderSuggestion: Codable, Sendable, Equatable {
    /// "merge"（合并到同类目录）| "reparent"（归位到正确大类）| "promote"（转正为正式分类规则）
    public let action: String
    public let sourcePath: String
    public let targetPath: String
    public let reason: String

    public init(action: String, sourcePath: String, targetPath: String, reason: String) {
        self.action = action
        self.sourcePath = sourcePath
        self.targetPath = targetPath
        self.reason = reason
    }

    public var normalizedAction: String {
        action.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }

    public var requiresDiskMove: Bool {
        (normalizedAction == "merge" || normalizedAction == "reparent")
            && !sourcePath.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && !targetPath.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && sourcePath != targetPath
    }
}

/// 参考学习模式：覆盖式（黄金样板清旧重建）vs 增量融合（保留已移走老图的分类记忆）
public enum VisionLearnMode: String, Sendable, CaseIterable {
    case overwrite = "overwrite"
    case incremental = "incremental"

    public var displayTitle: String {
        switch self {
        case .overwrite:
            return L("覆盖式学习（黄金样板：清空旧记忆，仅以本次目录为 100% 基准）", "Overwrite learning (gold baseline: replace old memory with this folder)")
        case .incremental:
            return L("增量融合学习（保留之前已学过的老分类记忆，哪怕老图已移走）", "Incremental learning (keep previously learned categories even if old images moved)")
        }
    }
}

/// 视觉分类性能档位：按当前 Mac 核心数与统一内存自动弹性分配 CPU / GPU / ANE 并发与流水线重叠，零质量妥协
public enum VisionPerformanceProfile: String, Codable, Sendable, CaseIterable {
    case maxUnlimited = "max_unlimited"
    case autoBalanced = "auto_balanced"
    case ecoQuiet = "eco_quiet"

    public static let userDefaultsKey = "prism.vision.performanceProfile"

    public static func loadPersisted() -> VisionPerformanceProfile {
        if let raw = UserDefaults.standard.string(forKey: userDefaultsKey),
           let parsed = VisionPerformanceProfile(rawValue: raw) {
            return parsed
        }
        return .maxUnlimited
    }

    public static func savePersisted(_ profile: VisionPerformanceProfile) {
        UserDefaults.standard.set(profile.rawValue, forKey: userDefaultsKey)
    }

    public var displayTitle: String {
        switch self {
        case .maxUnlimited: return L("最大性能 · 全核榨干", "Max Performance · All Cores")
        case .autoBalanced: return L("自动均衡", "Auto Balanced")
        case .ecoQuiet: return L("静音限流 · 2 核", "Eco Quiet · 2 Cores")
        }
    }

    public var ocrConcurrency: Int {
        let cores = max(2, ProcessInfo.processInfo.activeProcessorCount)
        switch self {
        case .maxUnlimited: return max(4, cores)
        case .autoBalanced: return max(2, cores / 2)
        case .ecoQuiet: return 2
        }
    }

    public var gpuDecodeWorkers: Int {
        let cores = max(2, ProcessInfo.processInfo.activeProcessorCount)
        switch self {
        case .maxUnlimited: return min(16, max(6, cores))
        case .autoBalanced: return max(4, cores / 2)
        case .ecoQuiet: return 2
        }
    }

    public var gpuBatchSize: Int {
        let ramGB = VisionAddonBridge.systemMemoryGB()
        switch self {
        case .maxUnlimited: return ramGB >= 32 ? 48 : (ramGB >= 16 ? 32 : 24)
        case .autoBalanced: return 24
        case .ecoQuiet: return 12
        }
    }

    public var enablePipelineOverlap: Bool {
        switch self {
        case .maxUnlimited, .autoBalanced: return true
        case .ecoQuiet: return false
        }
    }

    public var detailSummary: String {
        let overlap = enablePipelineOverlap ? L("开启 GPU+OCR 并发流水线", "GPU+OCR concurrent pipeline") : L("串行低负载", "Serial low-load")
        return L("OCR 并发 \(ocrConcurrency) 线程 · GPU 解码 \(gpuDecodeWorkers) 线程 · 批次 \(gpuBatchSize) · \(overlap)（画质与 OCR 精度 100% 不降级）", "OCR \(ocrConcurrency) threads · GPU decode \(gpuDecodeWorkers) threads · batch \(gpuBatchSize) · \(overlap)")
    }
}

public enum VisionAddonBridge {
    public static let addonID = "com.nickel9740.prism.vision-classifier"
    public static let addonName = "Prism 离线 GPU 视觉分类引擎 (SigLIP)"
    public static let addonVersion = "1.3.11"
    public static let checkpointFilename = ".prism_classify_checkpoint.json"
    public static let legacyBaseModelID = "google/siglip-base-patch16-384"

    /// Prism 内部临时数据区（断点续跑 & AI 抽样拼图均存放在软件 Container 内，绝不污染用户图片目录，用完即删）
    public static var visionTempDirectoryURL: URL {
        ThemeConfig.dataContainerDirectoryURL.appendingPathComponent("VisionTemp", isDirectory: true)
    }

    public static var checkpointsTempDirectoryURL: URL {
        visionTempDirectoryURL.appendingPathComponent("checkpoints", isDirectory: true)
    }

    private static let contactSheetsTempOverrideLock = NSLock()
    nonisolated(unsafe) private static var _contactSheetsTempOverride: URL?

    /// Test-only override so automated tests never touch or purge real Container VisionTemp/contact_sheets.
    public static func setContactSheetsTempDirectoryForTesting(_ url: URL?) {
        contactSheetsTempOverrideLock.lock()
        _contactSheetsTempOverride = url
        contactSheetsTempOverrideLock.unlock()
    }

    public static var contactSheetsTempDirectoryURL: URL {
        contactSheetsTempOverrideLock.lock()
        let override = _contactSheetsTempOverride
        contactSheetsTempOverrideLock.unlock()
        return override ?? visionTempDirectoryURL.appendingPathComponent("contact_sheets", isDirectory: true)
    }

    public static func newTempContactSheetURL() -> URL {
        let dir = contactSheetsTempDirectoryURL
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.appendingPathComponent("contact_sheet_\(UUID().uuidString.prefix(8)).jpg")
    }

    public static func deleteTempContactSheet(at url: URL) {
        let fm = FileManager.default
        if fm.fileExists(atPath: url.path) {
            try? fm.removeItem(at: url)
        }
    }

    public static func purgeContactSheetsTemp() {
        let fm = FileManager.default
        let dir = contactSheetsTempDirectoryURL
        guard let items = try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil) else { return }
        for item in items {
            try? fm.removeItem(at: item)
        }
    }

    public static var addonDirectoryURL: URL {
        ThemeConfig.dataContainerDirectoryURL
            .appendingPathComponent("Plugins", isDirectory: true)
            .appendingPathComponent(addonID, isDirectory: true)
    }

    public static var venvPythonURL: URL {
        addonDirectoryURL.appendingPathComponent(".venv/bin/python3")
    }

    public static var modelsDirectoryURL: URL {
        addonDirectoryURL.appendingPathComponent("models", isDirectory: true)
    }

    public static var prototypesURL: URL {
        prototypesURL(for: loadConfig().activeModelID)
    }

    public static var cliScriptURL: URL {
        addonDirectoryURL.appendingPathComponent("vision_addon_cli.py")
    }

    // MARK: - Hardware-Aware Model Recommendation & Multi-Model Management

    public static func systemMemoryGB() -> Int {
        max(1, Int(round(Double(ProcessInfo.processInfo.physicalMemory) / 1_073_741_824.0)))
    }

    public static func isAppleSilicon() -> Bool {
        #if arch(arm64)
        return true
        #else
        return false
        #endif
    }

    public static func recommendedModelID(ramGB: Int? = nil, appleSilicon: Bool? = nil) -> String {
        let mem = ramGB ?? systemMemoryGB()
        let arm = appleSilicon ?? isAppleSilicon()
        if arm && mem >= 14 {
            return "google/siglip2-so400m-patch14-384"
        }
        return "google/siglip2-base-patch16-384"
    }

    public static func hardwareSummaryDescription() -> String {
        let chip = isAppleSilicon() ? "Apple Silicon (Metal GPU)" : "Intel Mac"
        let mem = systemMemoryGB()
        let recID = recommendedModelID()
        let recName = VisionModelOption.preset(for: recID)?.displayName ?? recID
        return L("本机配置：\(chip) · \(mem) GB 内存 · 推荐模型：\(recName)", "Hardware: \(chip) · \(mem) GB RAM · Recommended: \(recName)")
    }

    public static func safeModelKey(_ modelID: String) -> String {
        modelID
            .replacingOccurrences(of: "/", with: "__")
            .replacingOccurrences(of: ":", with: "_")
            .replacingOccurrences(of: " ", with: "_")
    }

    public static func prototypesURL(for modelID: String, in customAddonDir: URL? = nil) -> URL {
        let dir = customAddonDir ?? addonDirectoryURL
        if modelID == legacyBaseModelID {
            return dir.appendingPathComponent("prototypes.npz")
        }
        return dir.appendingPathComponent("prototypes_\(safeModelKey(modelID)).npz")
    }

    private static func hfHubFolderName(for modelID: String) -> String {
        "models--" + modelID.replacingOccurrences(of: "/", with: "--")
    }

    public static func isModelDownloaded(_ modelID: String, in customAddonDir: URL? = nil) -> Bool {
        let fm = FileManager.default
        let dir = customAddonDir ?? addonDirectoryURL
        let snapshots = dir
            .appendingPathComponent("models/hub", isDirectory: true)
            .appendingPathComponent(hfHubFolderName(for: modelID), isDirectory: true)
            .appendingPathComponent("snapshots", isDirectory: true)
        guard let children = try? fm.contentsOfDirectory(atPath: snapshots.path) else {
            return false
        }
        return children.contains { !$0.hasPrefix(".") }
    }

    public static func downloadedModelIDs(in customAddonDir: URL? = nil) -> [String] {
        let fm = FileManager.default
        let dir = customAddonDir ?? addonDirectoryURL
        let hub = dir.appendingPathComponent("models/hub", isDirectory: true)
        guard let entries = try? fm.contentsOfDirectory(atPath: hub.path) else {
            return []
        }
        var found: [String] = []
        for entry in entries.sorted() where entry.hasPrefix("models--") {
            let snapshots = hub
                .appendingPathComponent(entry, isDirectory: true)
                .appendingPathComponent("snapshots", isDirectory: true)
            if let children = try? fm.contentsOfDirectory(atPath: snapshots.path),
               children.contains(where: { !$0.hasPrefix(".") }) {
                let raw = String(entry.dropFirst("models--".count))
                let modelID = raw.replacingOccurrences(of: "--", with: "/")
                found.append(modelID)
            }
        }
        return found
    }

    public static func configURL(in customAddonDir: URL? = nil) -> URL {
        let dir = customAddonDir ?? addonDirectoryURL
        return dir.appendingPathComponent("config.json")
    }

    public static func loadConfig(in customAddonDir: URL? = nil) -> VisionAddonConfig {
        let url = configURL(in: customAddonDir)
        if let data = try? Data(contentsOf: url),
           let decoded = try? JSONDecoder().decode(VisionAddonConfig.self, from: data),
           !decoded.activeModelID.isEmpty {
            return decoded
        }
        let rec = recommendedModelID()
        let downloaded = downloadedModelIDs(in: customAddonDir)
        if downloaded.contains(rec) {
            return VisionAddonConfig(activeModelID: rec)
        }
        for preset in VisionModelOption.presets where downloaded.contains(preset.id) {
            return VisionAddonConfig(activeModelID: preset.id)
        }
        if let first = downloaded.first {
            return VisionAddonConfig(activeModelID: first)
        }
        return VisionAddonConfig(activeModelID: rec)
    }

    public static func saveConfig(_ config: VisionAddonConfig, in customAddonDir: URL? = nil) throws {
        let fm = FileManager.default
        let dir = customAddonDir ?? addonDirectoryURL
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let data = try encoder.encode(config)
        try PrismAtomicFileWriter.write0600(data, to: configURL(in: customAddonDir))
    }

    public static func setActiveModel(_ modelID: String, in customAddonDir: URL? = nil) throws {
        var cfg = loadConfig(in: customAddonDir)
        cfg.activeModelID = modelID.trimmingCharacters(in: .whitespacesAndNewlines)
        try saveConfig(cfg, in: customAddonDir)
    }

    public static func deleteDownloadedModel(_ modelID: String, in customAddonDir: URL? = nil) throws {
        let fm = FileManager.default
        let dir = customAddonDir ?? addonDirectoryURL
        let target = dir
            .appendingPathComponent("models/hub", isDirectory: true)
            .appendingPathComponent(hfHubFolderName(for: modelID), isDirectory: true)
        if fm.fileExists(atPath: target.path) {
            let resolvedDir = dir.resolvingSymlinksInPath().standardizedFileURL.path
            let resolvedTarget = target.resolvingSymlinksInPath().standardizedFileURL.path
            guard resolvedTarget.hasPrefix(resolvedDir + "/") else {
                throw NSError(
                    domain: "VisionAddonBridge",
                    code: 403,
                    userInfo: [NSLocalizedDescriptionKey: L("模型目录位于外部软链接共享路径（\(resolvedTarget)），已阻止删除以保护外部共享模型", "Model directory is an external symlink (\(resolvedTarget)); deletion blocked to protect shared models")]
                )
            }
            try fm.removeItem(at: target)
        }
        let proto = prototypesURL(for: modelID, in: customAddonDir)
        if fm.fileExists(atPath: proto.path) {
            try? fm.removeItem(at: proto)
        }
        var cfg = loadConfig(in: customAddonDir)
        if cfg.activeModelID == modelID {
            let remaining = downloadedModelIDs(in: customAddonDir)
            cfg.activeModelID = remaining.first ?? recommendedModelID()
            try? saveConfig(cfg, in: customAddonDir)
        }
    }

    public static func status() -> VisionAddonStatus {
        let fm = FileManager.default
        let dir = addonDirectoryURL
        let hasDir = fm.fileExists(atPath: dir.path)
        let hasPython = fm.isExecutableFile(atPath: venvPythonURL.path)
        let hasModels = fm.fileExists(atPath: modelsDirectoryURL.path)
        let hasCLI = fm.fileExists(atPath: cliScriptURL.path)

        let cfg = loadConfig()
        let downloaded = downloadedModelIDs()
        let activeDownloaded = isModelDownloaded(cfg.activeModelID)
        let activeProtoURL = prototypesURL(for: cfg.activeModelID)
        let hasProtos = fm.fileExists(atPath: activeProtoURL.path)
        let displayName = VisionModelOption.preset(for: cfg.activeModelID)?.displayName ?? cfg.activeModelID

        var diskBytes: Int64 = 0
        if hasDir, let en = fm.enumerator(at: dir, includingPropertiesForKeys: [.fileSizeKey], options: []) {
            for case let url as URL in en {
                if let sz = try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize {
                    diskBytes += Int64(sz)
                }
            }
        }

        return VisionAddonStatus(
            addonID: addonID,
            isInstalled: hasDir && hasCLI,
            isModelReady: hasPython && hasModels && hasCLI && (activeDownloaded || !downloaded.isEmpty),
            hasPrototypes: hasProtos,
            prototypeClasses: 0,
            prototypeCount: 0,
            diskUsageBytes: diskBytes,
            addonDirectoryPath: dir.path,
            activeModelID: cfg.activeModelID,
            activeModelDisplayName: displayName,
            downloadedModels: downloaded,
            recommendedModelID: recommendedModelID()
        )
    }


    /// 从用户本机已有引擎目录（如 `_CLIP视觉分类引擎`）一键导入，免去重复下载模型
    /// 严格校验 Hugging Face 模型 ID 格式（仅允许 owner/repo，禁止路径穿越与选项注入）
    public static func isValidModelID(_ raw: String) -> Bool {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !trimmed.contains("..") else { return false }
        return trimmed.range(of: #"^[A-Za-z0-9][A-Za-z0-9_.-]*/[A-Za-z0-9][A-Za-z0-9_.-]*$"#, options: .regularExpression) != nil
    }

    /// 严格校验自定义镜像端点：仅允许空字符串或无凭证的 HTTPS URL
    public static func isValidMirrorEndpoint(_ raw: String) -> Bool {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty { return true }
        guard let comps = URLComponents(string: trimmed),
              comps.scheme?.lowercased() == "https",
              let host = comps.host, !host.isEmpty,
              comps.user == nil, comps.password == nil else {
            return false
        }
        return true
    }

    public static func importFromLocalEngine(sourceDirectory: URL) throws -> VisionAddonStatus {
        let fm = FileManager.default
        let srcModels = sourceDirectory.appendingPathComponent("models", isDirectory: true)
        let srcVenv = sourceDirectory.appendingPathComponent(".venv", isDirectory: true)
        guard fm.fileExists(atPath: srcModels.path), fm.fileExists(atPath: srcVenv.path) else {
            throw NSError(
                domain: "VisionAddonBridge",
                code: 101,
                userInfo: [NSLocalizedDescriptionKey: L("所选目录缺少 models/ 或 .venv/，请选择有效的视觉分类引擎目录", "Selected folder is missing models/ or .venv/; choose a valid Vision Engine directory")]
            )
        }
        // 校验导入的外部 Python 环境（含软链真实目标与 site-packages 扩展库）未携带 macOS 下载隔离属性（com.apple.quarantine）
        func hasQuarantine(_ path: String) -> Bool {
            if getxattr(path, "com.apple.quarantine", nil, 0, 0, XATTR_NOFOLLOW) >= 0 { return true }
            if getxattr(path, "com.apple.quarantine", nil, 0, 0, 0) >= 0 { return true }
            return false
        }
        let candidatePy = srcVenv.appendingPathComponent("bin/python3")
        let resolvedPy = candidatePy.resolvingSymlinksInPath()
        let resolvedVenv = srcVenv.resolvingSymlinksInPath()
        var quarantineHitPath: String? = nil
        if hasQuarantine(srcVenv.path) || hasQuarantine(resolvedVenv.path) || hasQuarantine(candidatePy.path) || hasQuarantine(resolvedPy.path) {
            quarantineHitPath = candidatePy.lastPathComponent
        } else {
            let libDir = resolvedVenv.appendingPathComponent("lib", isDirectory: true)
            if let enumerator = fm.enumerator(at: libDir, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles]) {
                var scanned = 0
                for case let entry as URL in enumerator {
                    scanned += 1
                    if scanned > 4000 { break }
                    let ext = entry.pathExtension.lowercased()
                    if ext == "so" || ext == "dylib" || ext == "py" {
                        if hasQuarantine(entry.path) {
                            quarantineHitPath = entry.lastPathComponent
                            break
                        }
                    }
                }
            }
        }
        if let hit = quarantineHitPath {
            throw NSError(
                domain: "VisionAddonBridge",
                code: 102,
                userInfo: [NSLocalizedDescriptionKey: L("安全拦截：外部 .venv（\(hit)）带有系统隔离属性（com.apple.quarantine），请核验来源后再导入", "Security block: External .venv (\(hit)) carries macOS quarantine attribute. Verify its source before importing.")]
            )
        }

        let dir = addonDirectoryURL
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)

        // 写入标准 manifest.json 与统一 CLI 桥接脚本
        try writeManifestAndCLI(into: dir)

        // models / .venv 使用软链实现秒级零冗余导入，卸载仅删除 Addon 根目录
        let dstModels = modelsDirectoryURL
        if !fm.fileExists(atPath: dstModels.path) {
            try fm.createSymbolicLink(at: dstModels, withDestinationURL: srcModels)
        }
        let dstVenv = dir.appendingPathComponent(".venv")
        if !fm.fileExists(atPath: dstVenv.path) {
            try fm.createSymbolicLink(at: dstVenv, withDestinationURL: srcVenv)
        }
        // 复制所有 prototypes*.npz 记忆文件（不覆盖用户已有较新记忆，导入时同步）
        if let items = try? fm.contentsOfDirectory(at: sourceDirectory, includingPropertiesForKeys: nil) {
            for item in items where item.lastPathComponent.hasPrefix("prototypes") && item.pathExtension == "npz" {
                let dst = dir.appendingPathComponent(item.lastPathComponent)
                if fm.fileExists(atPath: dst.path) { try? fm.removeItem(at: dst) }
                try? fm.copyItem(at: item, to: dst)
            }
        }

        // 自动选中已下载的最佳推荐模型
        let downloaded = downloadedModelIDs()
        let rec = recommendedModelID()
        let chosen = downloaded.contains(rec) ? rec : (downloaded.first ?? rec)
        try? saveConfig(VisionAddonConfig(activeModelID: chosen))

        return status()
    }

    /// 联网一键下载并激活指定视觉模型（若隔离 .venv 尚未创建则自动引导安装；平时推理仍 100% 离线）
    public static func downloadModel(
        modelID: String,
        mirrorEndpoint: String = "",
        cancelToken: ToolLocator.ProcessCancelToken? = nil,
        onProgress: (@Sendable (String) -> Void)? = nil
    ) -> (ok: Bool, message: String) {
        let trimmedID = modelID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard isValidModelID(trimmedID) else {
            return (false, L("模型 ID 格式无效（仅允许 owner/repo，例如 google/siglip2-so400m-patch14-384）", "Invalid model ID format (must match owner/repo, e.g. google/siglip2-so400m-patch14-384)"))
        }
        let cleanMirror = mirrorEndpoint.trimmingCharacters(in: .whitespacesAndNewlines)
        guard isValidMirrorEndpoint(cleanMirror) else {
            return (false, L("镜像地址必须为合法的 HTTPS URL（禁止明文 HTTP 或内嵌凭证）", "Mirror endpoint must be a valid HTTPS URL without embedded credentials"))
        }

        let fm = FileManager.default
        let dir = addonDirectoryURL
        do {
            try fm.createDirectory(at: dir, withIntermediateDirectories: true)
            try fm.createDirectory(at: modelsDirectoryURL, withIntermediateDirectories: true)
            try writeManifestAndCLI(into: dir)
        } catch {
            return (false, L("初始化插件目录失败：\(error.localizedDescription)", "Failed to initialize addon directory: \(error.localizedDescription)"))
        }

        // 若尚无隔离 Python 虚拟环境，自动寻找系统/Homebrew python3 创建并安装锁定版本范围的二进制依赖
        if !fm.isExecutableFile(atPath: venvPythonURL.path) {
            guard let basePy = findSystemPython3() else {
                return (false, L("未找到本机 python3，请先安装 Python 3 或使用「从本地目录导入」。", "Local python3 not found. Install Python 3 or use Import from Local Folder."))
            }
            onProgress?(L("正在创建独立 Python 运行环境 (.venv)…", "Creating isolated Python environment (.venv)…"))
            let venvRes = runShellTool(
                executable: basePy,
                arguments: ["-m", "venv", dir.appendingPathComponent(".venv").path],
                extraEnv: [:],
                cancelToken: cancelToken,
                onLine: onProgress
            )
            guard venvRes.exitCode == 0 else {
                return (false, L("创建虚拟环境失败：\(venvRes.stderr)", "Failed to create virtual environment: \(venvRes.stderr)"))
            }
            onProgress?(L("正在安装 Apple Metal GPU 推理依赖 (torch / transformers / safetensors / sentencepiece / protobuf / pillow)…", "Installing Apple Metal GPU inference dependencies…"))
            let pipRes = runShellTool(
                executable: venvPythonURL,
                arguments: [
                    "-m", "pip", "install", "--only-binary=:all:",
                    "torch>=2.4,<2.7", "torchvision>=0.19,<0.22", "transformers>=4.46,<5.0",
                    "safetensors>=0.4.5,<1.0", "sentencepiece>=0.2.0,<1.0", "protobuf>=4.25,<6.0",
                    "pillow>=10.4,<12.0", "numpy>=1.26,<3.0", "huggingface_hub>=0.26,<1.0"
                ],
                extraEnv: [
                    "SSL_CERT_FILE": "/etc/ssl/cert.pem",
                    "REQUESTS_CA_BUNDLE": "/etc/ssl/cert.pem"
                ],
                cancelToken: cancelToken,
                onLine: onProgress
            )
            guard pipRes.exitCode == 0 else {
                return (false, L("安装 GPU 依赖失败：\(pipRes.stderr)", "Failed to install GPU dependencies: \(pipRes.stderr)"))
            }
        }

        onProgress?(L("正在联网下载模型 \(trimmedID)（仅拉取 safetensors 安全权重，支持随时取消）…", "Downloading model \(trimmedID) (safetensors only, cancellable)…"))
        var extraEnv: [String: String] = [
            "HF_HUB_OFFLINE": "0",
            "HF_HUB_DISABLE_XET": "1",
            "SSL_CERT_FILE": "/etc/ssl/cert.pem",
            "REQUESTS_CA_BUNDLE": "/etc/ssl/cert.pem",
            "CURL_CA_BUNDLE": "/etc/ssl/cert.pem"
        ]
        if !cleanMirror.isEmpty {
            extraEnv["HF_ENDPOINT"] = cleanMirror
        }

        let res = runPythonAddon(
            arguments: [cliScriptURL.path, "download", "--model", trimmedID],
            offline: false,
            extraEnv: extraEnv,
            cancelToken: cancelToken,
            onProgress: { _, _, text in onProgress?(text) },
            onLogLine: onProgress
        )

        guard res.exitCode == 0 else {
            let err = res.stderr.isEmpty ? L("下载退出异常 (exit=\(res.exitCode))", "Download exited abnormally (exit=\(res.exitCode))") : res.stderr
            return (false, L("下载模型失败：\(err)", "Model download failed: \(err)"))
        }

        var cfg = loadConfig()
        cfg.activeModelID = trimmedID
        cfg.hfMirrorEndpoint = cleanMirror
        try? saveConfig(cfg)
        return (true, L("已下载并切换到 \(VisionModelOption.preset(for: trimmedID)?.displayName ?? trimmedID)", "Downloaded and switched to \(VisionModelOption.preset(for: trimmedID)?.displayName ?? trimmedID)"))
    }

    private static func findSystemPython3() -> URL? {
        let candidates = [
            "/opt/homebrew/bin/python3",
            "/usr/local/bin/python3",
            "/usr/bin/python3"
        ]
        for path in candidates where FileManager.default.isExecutableFile(atPath: path) {
            return URL(fileURLWithPath: path)
        }
        return nil
    }

    private static func runShellTool(
        executable: URL,
        arguments: [String],
        extraEnv: [String: String],
        cancelToken: ToolLocator.ProcessCancelToken?,
        onLine: (@Sendable (String) -> Void)?
    ) -> (stdout: String, stderr: String, exitCode: Int32) {
        if cancelToken?.isCancelled == true {
            return ("", L("已取消", "Cancelled"), -1)
        }
        var env = PluginManager.sanitizedPluginEnvironment()
        for (k, v) in extraEnv { env[k] = v }

        let collector = StderrCollector()
        // 统一走 posix_spawn + POSIX_SPAWN_SETPGROUP 的 ToolLocator.run，确保取消原子回收进程组、退出即 markExited、带超时与 16MB 读取上限
        let res = ToolLocator.run(
            executable: executable.path,
            arguments: arguments,
            environment: env,
            timeoutSeconds: 1800.0,
            cancelToken: cancelToken,
            onStderrLine: { rawLine in
                let s = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !s.isEmpty else { return }
                collector.append(s)
                onLine?(s)
            }
        )
        if cancelToken?.isCancelled == true {
            return ("", L("已取消", "Cancelled"), -1)
        }
        if res.timedOut {
            return (res.stdout.trimmingCharacters(in: .whitespacesAndNewlines), L("执行超时（>30分钟）", "Execution timed out (>30 min)"), -1)
        }
        let errSummary = collector.summary().isEmpty ? res.stderr.trimmingCharacters(in: .whitespacesAndNewlines) : collector.summary()
        return (res.stdout.trimmingCharacters(in: .whitespacesAndNewlines), errSummary, res.exitCode)
    }

    /// 一键零残留彻底卸载（直接删除独立 Addon 根目录，不污染系统或 ~/.cache）
    public static func uninstallAddon() throws {
        let fm = FileManager.default
        let dir = addonDirectoryURL
        if fm.fileExists(atPath: dir.path) {
            try fm.removeItem(at: dir)
        }
    }

    /// 若已安装 Vision Addon 且 manifest 版本落后或 CLI 脚本缺失，自动原地刷新 manifest.json 与 vision_addon_cli.py
    @discardableResult
    public static func ensureCLIUpToDateIfInstalled(in customAddonDir: URL? = nil) -> Bool {
        let fm = FileManager.default
        let dir = customAddonDir ?? addonDirectoryURL
        guard fm.fileExists(atPath: dir.path) else { return false }
        let manifestURL = dir.appendingPathComponent("manifest.json")
        let scriptURL = dir.appendingPathComponent("vision_addon_cli.py")
        let manifestText = (try? String(contentsOf: manifestURL, encoding: .utf8)) ?? ""
        // 启动时同时校验 CLI 脚本文本完整性，防止被篡改后继续沿用旧脚本
        let existingScript = (try? String(contentsOf: scriptURL, encoding: .utf8)) ?? ""
        let needsRefresh = !fm.fileExists(atPath: scriptURL.path)
            || !manifestText.contains("\"version\": \"\(addonVersion)\"")
            || existingScript != cliPythonScript()
        guard needsRefresh else {
            PrismAtomicFileWriter.tightenPermissionsNoFollow(at: scriptURL, mode: 0o700)
            return false
        }
        do {
            try writeManifestAndCLI(into: dir)
            PrismAtomicFileWriter.tightenPermissionsNoFollow(at: scriptURL, mode: 0o700)
            return true
        } catch {
            return false
        }
    }

    /// 用户提前预设的自定义分类持久化结构
    public struct SavedCustomCategoryHints: Codable, Sendable, Equatable {
        public var rawText: String
        public var mergeWithDefault: Bool

        public init(rawText: String, mergeWithDefault: Bool = true) {
            self.rawText = rawText
            self.mergeWithDefault = mergeWithDefault
        }
    }

    public static func customCategoryHintsURL(in customContainerDir: URL? = nil) -> URL {
        let base = customContainerDir ?? ThemeConfig.dataContainerDirectoryURL
        return base.appendingPathComponent("vision_custom_categories.json")
    }

    public static func loadCustomCategoryHints(in customContainerDir: URL? = nil) -> SavedCustomCategoryHints? {
        let url = customCategoryHintsURL(in: customContainerDir)
        guard let data = try? Data(contentsOf: url),
              let decoded = try? JSONDecoder().decode(SavedCustomCategoryHints.self, from: data) else {
            return nil
        }
        return decoded
    }

    public static func saveCustomCategoryHints(_ hints: SavedCustomCategoryHints?, in customContainerDir: URL? = nil) throws {
        let fm = FileManager.default
        let url = customCategoryHintsURL(in: customContainerDir)
        guard let hints, !hints.rawText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            if fm.fileExists(atPath: url.path) { try fm.removeItem(at: url) }
            return
        }
        try fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let data = try encoder.encode(hints)
        try PrismAtomicFileWriter.write0600(data, to: url)
    }

    // MARK: - 按目录持久化分类规则（存放在软件 Container 的 VisionRules/ 中）

    /// 按目录自动保存的视觉分类规则存放目录（`~/Library/Application Support/Prism/VisionRules`）
    public static func visionRulesDirectoryURL(in customContainerDir: URL? = nil) -> URL {
        let base = customContainerDir ?? ThemeConfig.dataContainerDirectoryURL
        return base.appendingPathComponent("VisionRules", isDirectory: true)
    }

    /// 针对单个目标目录生成唯一规则 JSON 文件路径（与断点使用同一套目录哈希键）
    public static func directoryRuleSetURL(for targetDirectory: URL, in customContainerDir: URL? = nil) -> URL {
        visionRulesDirectoryURL(in: customContainerDir)
            .appendingPathComponent("\(checkpointKey(for: targetDirectory)).json")
    }

    /// 读取指定目录上次保存的分类规则（包含 AI 分析结果与用户手动增删改）
    public static func loadDirectoryRuleSet(for targetDirectory: URL, in customContainerDir: URL? = nil) -> SmartClassifyRuleSet? {
        let url = directoryRuleSetURL(for: targetDirectory, in: customContainerDir)
        guard let data = try? Data(contentsOf: url),
              let decoded = try? JSONDecoder().decode(SmartClassifyRuleSet.self, from: data),
              !decoded.categories.isEmpty else {
            return nil
        }
        return decoded
    }

    /// 将指定目录的分类规则原子写入软件 Container，下次打开该目录自动恢复
    public static func saveDirectoryRuleSet(_ ruleSet: SmartClassifyRuleSet, for targetDirectory: URL, in customContainerDir: URL? = nil) throws {
        let fm = FileManager.default
        let url = directoryRuleSetURL(for: targetDirectory, in: customContainerDir)
        try fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let data = try encoder.encode(ruleSet)
        try PrismAtomicFileWriter.write0600(data, to: url)
    }

    /// 删除指定目录已持久化的规则文件（例如用户在规则弹窗点击「恢复默认」并应用时）
    public static func deleteDirectoryRuleSet(for targetDirectory: URL, in customContainerDir: URL? = nil) {
        let url = directoryRuleSetURL(for: targetDirectory, in: customContainerDir)
        try? FileManager.default.removeItem(at: url)
    }

    // MARK: - 全目录子文件夹盘点、目录融合治理与幽灵规则自动清理

    /// 盘点目标目录下全部 1~2 级可见子文件夹（包含空目录与随手建的零散目录，排除待复核目录与软件包）
    public static func listAllSubfoldersInventory(in targetDirectory: URL) -> [DirectorySubfolderInfo] {
        let fm = FileManager.default
        let rootStd = targetDirectory.resolvingSymlinksInPath().standardizedFileURL
        guard let level1 = try? fm.contentsOfDirectory(
            at: rootStd,
            includingPropertiesForKeys: [.isDirectoryKey, .isPackageKey],
            options: [.skipsHiddenFiles]
        ) else { return [] }

        func directImageCount(in folder: URL) -> Int {
            guard let items = try? fm.contentsOfDirectory(at: folder, includingPropertiesForKeys: [.isRegularFileKey], options: [.skipsHiddenFiles]) else { return 0 }
            return items.reduce(0) { acc, u in
                let ext = u.pathExtension.lowercased()
                guard SmartImageFeatureExtractor.supportedExtensions.contains(ext) else { return acc }
                let rv = try? u.resourceValues(forKeys: [.isRegularFileKey])
                return acc + ((rv?.isRegularFile ?? false) ? 1 : 0)
            }
        }

        func isReviewFolderName(_ name: String) -> Bool {
            name.hasSuffix("待复核") || name.hasSuffix("待人工复核") || name.lowercased().hasPrefix("review")
        }

        var results: [DirectorySubfolderInfo] = []
        for dir1 in level1.sorted(by: { $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedAscending }) {
            let rv1 = try? dir1.resourceValues(forKeys: [.isDirectoryKey, .isPackageKey])
            guard rv1?.isDirectory == true, rv1?.isPackage != true else { continue }
            let name1 = dir1.lastPathComponent
            if isReviewFolderName(name1) { continue }

            let subEntries = (try? fm.contentsOfDirectory(
                at: dir1,
                includingPropertiesForKeys: [.isDirectoryKey, .isPackageKey],
                options: [.skipsHiddenFiles]
            )) ?? []
            let childDirs = subEntries.filter { u in
                let rv = try? u.resourceValues(forKeys: [.isDirectoryKey, .isPackageKey])
                return rv?.isDirectory == true && rv?.isPackage != true && !isReviewFolderName(u.lastPathComponent)
            }.sorted(by: { $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedAscending })

            let directCount1 = directImageCount(in: dir1)
            if childDirs.isEmpty {
                results.append(DirectorySubfolderInfo(relativePath: name1, imageCount: directCount1, isTopLevelAdHoc: true))
            } else {
                if directCount1 > 0 {
                    results.append(DirectorySubfolderInfo(relativePath: name1, imageCount: directCount1, isTopLevelAdHoc: false))
                }
                for dir2 in childDirs {
                    let rel = "\(name1)/\(dir2.lastPathComponent)"
                    results.append(DirectorySubfolderInfo(relativePath: rel, imageCount: directImageCount(in: dir2), isTopLevelAdHoc: false))
                }
            }
        }
        return results
    }

    /// 将规则集中 sourcePath 的 OCR/视觉标签/英文提示词无重复合并进 targetPath，并移除 sourcePath
    public static func mergeRuleCategories(
        in ruleSet: SmartClassifyRuleSet,
        from sourcePath: String,
        into targetPath: String
    ) -> SmartClassifyRuleSet {
        let src = sourcePath.trimmingCharacters(in: .whitespacesAndNewlines)
        let dst = targetPath.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !src.isEmpty, !dst.isEmpty, src != dst else { return ruleSet }

        var cats = ruleSet.categories
        let srcIdx = cats.firstIndex(where: { $0.categoryPath == src })
        let srcRule = srcIdx.map { cats[$0] }
        if let srcIdx { cats.remove(at: srcIdx) }

        if let dstIdx = cats.firstIndex(where: { $0.categoryPath == dst }) {
            if let srcRule {
                var existing = cats[dstIdx]
                var seenPatterns = Set(existing.ocrRules.map { $0.pattern.lowercased() })
                var mergedOCR = existing.ocrRules
                for r in srcRule.ocrRules {
                    let key = r.pattern.lowercased()
                    if !seenPatterns.contains(key) {
                        seenPatterns.insert(key)
                        mergedOCR.append(r)
                    }
                }
                var mergedLabels = existing.visionLabels
                for (k, v) in srcRule.visionLabels {
                    mergedLabels[k] = max(mergedLabels[k] ?? 0, v)
                }
                var seenPrompts = Set(existing.visionPrompts.map { $0.lowercased() })
                var mergedPrompts = existing.visionPrompts
                for p in srcRule.visionPrompts {
                    let key = p.lowercased()
                    if !seenPrompts.contains(key) {
                        seenPrompts.insert(key)
                        mergedPrompts.append(p)
                    }
                }
                existing = SmartClassifyCategoryRule(
                    categoryPath: dst,
                    ocrRules: mergedOCR,
                    visionLabels: mergedLabels,
                    visionPrompts: mergedPrompts
                )
                cats[dstIdx] = existing
            }
        } else if let srcRule {
            cats.append(SmartClassifyCategoryRule(
                categoryPath: dst,
                ocrRules: srcRule.ocrRules,
                visionLabels: srcRule.visionLabels,
                visionPrompts: srcRule.visionPrompts
            ))
        }

        return SmartClassifyRuleSet(
            name: ruleSet.name,
            version: ruleSet.version,
            reviewCategory: ruleSet.reviewCategory,
            temporalWindowSeconds: ruleSet.temporalWindowSeconds,
            categories: cats
        )
    }

    /// 安全执行 AI 或用户确认的目录合并/归位/转正建议（同名自动改名绝不覆盖；同步合并规则并刷新 GPU 参考指纹）
    public static func executeFolderConsolidation(
        suggestions: [SmartClassifyFolderSuggestion],
        in targetDirectory: URL,
        ruleSet: SmartClassifyRuleSet,
        in customAddonDir: URL? = nil
    ) throws -> (updatedRuleSet: SmartClassifyRuleSet, movedFiles: Int, appliedCount: Int) {
        let fm = FileManager.default
        let rootStd = targetDirectory.resolvingSymlinksInPath().standardizedFileURL
        var updated = ruleSet
        var totalMoved = 0
        var applied = 0
        var didMutateDisk = false

        func safeRelativeURL(_ rel: String) -> URL? {
            let cleaned = rel.trimmingCharacters(in: CharacterSet(charactersIn: "/ \t\n"))
            guard !cleaned.isEmpty, !cleaned.contains(".."), !cleaned.contains("\0") else { return nil }
            let candidate = rootStd.appendingPathComponent(cleaned).standardizedFileURL
            var st = stat()
            if lstat(candidate.path, &st) == 0 && (st.st_mode & S_IFMT) == S_IFLNK {
                return nil
            }
            let resolvedPath = SmartClassifyExecutor.canonicalResolvedPath(candidate)
            let rootPrefix = rootStd.path.hasSuffix("/") ? rootStd.path : rootStd.path + "/"
            guard resolvedPath.hasPrefix(rootPrefix) else { return nil }
            return URL(fileURLWithPath: resolvedPath)
        }

        func uniqueDestinationURL(for filename: String, in destDir: URL) -> URL {
            var candidate = destDir.appendingPathComponent(filename)
            if !fm.fileExists(atPath: candidate.path) { return candidate }
            let base = (filename as NSString).deletingPathExtension
            let ext = (filename as NSString).pathExtension
            for idx in 1...9999 {
                let name = ext.isEmpty ? "\(base)_\(idx)" : "\(base)_\(idx).\(ext)"
                candidate = destDir.appendingPathComponent(name)
                if !fm.fileExists(atPath: candidate.path) { return candidate }
            }
            return destDir.appendingPathComponent("\(UUID().uuidString)_\(filename)")
        }

        for s in suggestions {
            let action = s.normalizedAction
            if action == "promote" {
                let dst = s.targetPath.trimmingCharacters(in: .whitespacesAndNewlines)
                if !dst.isEmpty && !updated.categories.contains(where: { $0.categoryPath == dst }) {
                    var cats = updated.categories
                    cats.append(SmartClassifyCategoryRule(categoryPath: dst, ocrRules: [], visionLabels: [:], visionPrompts: [dst]))
                    updated = SmartClassifyRuleSet(name: updated.name, version: updated.version, reviewCategory: updated.reviewCategory, temporalWindowSeconds: updated.temporalWindowSeconds, categories: cats)
                    applied += 1
                }
                continue
            }
            guard action == "merge" || action == "reparent",
                  let srcURL = safeRelativeURL(s.sourcePath),
                  let dstURL = safeRelativeURL(s.targetPath),
                  srcURL.path != dstURL.path else { continue }

            var isDir: ObjCBool = false
            var movedPairs: [(from: URL, to: URL)] = []
            if fm.fileExists(atPath: srcURL.path, isDirectory: &isDir), isDir.boolValue {
                try fm.createDirectory(at: dstURL, withIntermediateDirectories: true)
                let children = (try? fm.contentsOfDirectory(at: srcURL, includingPropertiesForKeys: nil, options: [])) ?? []
                for child in children {
                    if child.lastPathComponent == ".DS_Store" {
                        try? fm.removeItem(at: child)
                        continue
                    }
                    // 跳过云端占位项，严禁隐式触发 iCloud 下载
                    if CloudGuard.isDatalessOrSymlinkTargetDataless(child) {
                        continue
                    }
                    let targetChild = uniqueDestinationURL(for: child.lastPathComponent, in: dstURL)
                    try fm.moveItem(at: child, to: targetChild)
                    movedPairs.append((from: child, to: targetChild))
                    totalMoved += 1
                }
                let remaining = (try? fm.contentsOfDirectory(at: srcURL, includingPropertiesForKeys: nil, options: [])) ?? []
                if remaining.isEmpty {
                    try? fm.removeItem(at: srcURL)
                    let parent = srcURL.deletingLastPathComponent()
                    if parent.path != rootStd.path {
                        let parentRem = (try? fm.contentsOfDirectory(at: parent, includingPropertiesForKeys: nil, options: [])) ?? []
                        if parentRem.isEmpty { try? fm.removeItem(at: parent) }
                    }
                }
                if !movedPairs.isEmpty {
                    FileLifecycleCoordinator.shared.emit(.batchMoved(movedPairs))
                }
                didMutateDisk = true
            }
            updated = mergeRuleCategories(in: updated, from: s.sourcePath, into: s.targetPath)
            applied += 1
        }

        if didMutateDisk {
            invalidateReferenceFingerprints(for: targetDirectory, in: customAddonDir)
        }
        return (updated, totalMoved, applied)
    }

    /// 清理指定目录的 GPU 参考指纹，促使下次识别自动重建合并后的原型向量并清除幽灵目录
    public static func invalidateReferenceFingerprints(for root: URL, in customAddonDir: URL? = nil) {
        var cache = loadReferenceFingerprints(in: customAddonDir)
        let targetSuffix = "::\(root.standardizedFileURL.path)"
        let beforeCount = cache.count
        cache = cache.filter { !$0.key.hasSuffix(targetSuffix) }
        guard cache.count != beforeCount else { return }
        let url = referenceFingerprintsURL(in: customAddonDir)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        if let data = try? encoder.encode(cache) {
            try? PrismAtomicFileWriter.write0600(data, to: url)
        }
    }

    private static func diskSnapshotURL(for targetDirectory: URL, in customContainerDir: URL? = nil) -> URL {
        visionRulesDirectoryURL(in: customContainerDir)
            .appendingPathComponent("\(checkpointKey(for: targetDirectory)).disk_snapshot.json")
    }

    /// 检测用户是否在外部手动合并/删除了之前真实存在于磁盘的旧目录，自动清理对应残留规则（绝不误删尚未建文件夹的新规则）
    public static func reconcileRemovedDiskFolders(
        in targetDirectory: URL,
        ruleSet: SmartClassifyRuleSet,
        in customContainerDir: URL? = nil
    ) -> (updatedRuleSet: SmartClassifyRuleSet, removedCategories: [String]) {
        let fm = FileManager.default
        let currentFolders = Set(listAllSubfoldersInventory(in: targetDirectory).map(\.relativePath))
        let snapURL = diskSnapshotURL(for: targetDirectory, in: customContainerDir)
        let previousFolders: Set<String>
        if let data = try? Data(contentsOf: snapURL),
           let decoded = try? JSONDecoder().decode([String].self, from: data) {
            previousFolders = Set(decoded)
        } else {
            previousFolders = []
        }

        let vanishedFromDisk = previousFolders.subtracting(currentFolders)
        var removed: [String] = []
        let keptCategories = ruleSet.categories.filter { cat in
            if cat.categoryPath != ruleSet.reviewCategory && vanishedFromDisk.contains(cat.categoryPath) {
                removed.append(cat.categoryPath)
                return false
            }
            return true
        }

        try? fm.createDirectory(at: snapURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        if let encoded = try? JSONEncoder().encode(Array(currentFolders).sorted()) {
            try? PrismAtomicFileWriter.write0600(encoded, to: snapURL)
        }

        guard !removed.isEmpty else { return (ruleSet, []) }
        let updated = SmartClassifyRuleSet(
            name: ruleSet.name,
            version: ruleSet.version,
            reviewCategory: ruleSet.reviewCategory,
            temporalWindowSeconds: ruleSet.temporalWindowSeconds,
            categories: keptCategories
        )
        return (updated, removed)
    }

    /// 按已整理好的一级/二级目录名同步本目录的分类规则（覆盖模式清空旧分类仅留本次目录，增量模式在现有规则上追加新目录；已有同名分类保留原有 OCR/英文视觉提示）
    public static func syncRuleSet(
        fromSortedFolderNames folderNames: [String],
        base: SmartClassifyRuleSet,
        overwrite: Bool
    ) -> SmartClassifyRuleSet {
        let cleaned = Array(NSOrderedSet(array: folderNames
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty && $0 != base.reviewCategory }
        )).compactMap { $0 as? String }
        guard !cleaned.isEmpty else { return base }

        let existingByPath = Dictionary(uniqueKeysWithValues: base.categories.map { ($0.categoryPath, $0) })
        let generated = buildRuleSet(fromCustomCategoryText: cleaned.joined(separator: "\n"), mergeWithDefault: false)
        let generatedByPath = Dictionary(uniqueKeysWithValues: generated.categories.map { ($0.categoryPath, $0) })

        var resultCats: [SmartClassifyCategoryRule] = []
        var seen = Set<String>()

        if !overwrite {
            for cat in base.categories where !seen.contains(cat.categoryPath) {
                seen.insert(cat.categoryPath)
                resultCats.append(cat)
            }
        }

        for path in cleaned where !seen.contains(path) {
            seen.insert(path)
            if let existing = existingByPath[path] {
                resultCats.append(existing)
            } else if let gen = generatedByPath[path] {
                resultCats.append(gen)
            } else {
                resultCats.append(SmartClassifyCategoryRule(
                    categoryPath: path,
                    ocrRules: [],
                    visionLabels: [:],
                    visionPrompts: ["screenshot or image related to \(path)"]
                ))
            }
        }

        let name = overwrite
            ? L("参考目录黄金规则 (\(resultCats.count) 类)", "Reference Folder Gold Rules (\(resultCats.count) categories)")
            : L("\(base.name) + 参考目录 (\(resultCats.count) 类)", "\(base.name) + Reference Folders (\(resultCats.count) categories)")
        return SmartClassifyRuleSet(
            name: name,
            version: "1.3.7",
            reviewCategory: base.reviewCategory,
            temporalWindowSeconds: base.temporalWindowSeconds,
            categories: resultCats
        )
    }

    /// 根据用户提前输入的分类清单（每行一个，支持「分类名: 关键词1, 关键词2」），自动生成中英双语视觉提示词与 OCR 规则
    public static func buildRuleSet(
        fromCustomCategoryText rawText: String,
        mergeWithDefault: Bool = true
    ) -> SmartClassifyRuleSet {
        let presetHints: [(tokens: [String], prompts: [String], keywords: [String], vision: [String])] = [
            (["游戏", "game", "gaming", "screenshot"], [
                "a video game screenshot with HUD and 3D graphics"
            ], ["fps", "hud", "level", "score", "quest"], ["screenshot"]),
            (["表情包", "meme", "sticker", "梗图"], [
                "funny internet meme reaction image or sticker with short caption text",
                "cute chibi anime reaction sticker or comic meme"
            ], ["表情包", "meme", "sticker"], ["illustrations", "comic"]),
            (["3d", "建模", "渲染", "模型", "cad"], [
                "3d modeling software viewport with wireframe mesh and shader preview",
                "3d character model turnaround preview with bone rig or uv layout"
            ], ["3d", "viewport", "shader", "mesh", "rig", "render"], ["computer", "screenshot"]),
            (["立绘", "插画", "壁纸", "二次元", "原画", "同人"], [
                "high resolution anime illustration wallpaper or character artwork without ui",
                "digital anime painting fanart portrait or scenic wallpaper"
            ], ["pixiv", "wallpaper", "illustration", "壁纸", "立绘"], ["illustrations", "art"]),
            (["聊天", "微信", "qq", "discord", "对话", "社交"], [
                "chat messaging conversation screenshot with speech bubbles",
                "wechat qq discord or social media feed screenshot"
            ], ["微信", "wechat", "discord", "消息", "撤回", "回复", "群聊", "@"], ["screenshot", "text"]),
            (["代码", "终端", "git", "编程", "开发", "报错", "ide"], [
                "source code editor ide or terminal console window screenshot",
                "programming code terminal command output or github pull request"
            ], ["func ", "import ", "class ", "def ", "git ", "error:", "warning:", "swift", "python", "xcode"], ["screenshot", "computer"]),
            (["文档", "笔记", "论文", "课件", "ppt", "pdf", "作业", "复习"], [
                "document page presentation slide textbook pdf or study notes with text and charts",
                "academic paper math formula table or lecture slide screenshot"
            ], ["abstract", "figure", "table", "chapter", "论文", "课件", "笔记", "题目", "解析"], ["document", "text", "chart"]),
            (["购物", "订单", "账单", "发票", "支付", "快递"], [
                "e-commerce shopping product page order receipt payment confirmation or invoice",
                "online store checkout screen or delivery tracking screenshot"
            ], ["订单", "实付", "发票", "快递", "运费", "支付宝", "微信支付", "order", "total", "subtotal", "receipt"], ["document", "screenshot"]),
            (["ai", "comfyui", "生图", "提示词", "模型生成"], [
                "ai image generation node graph workflow comfyui or webui interface",
                "ai chat assistant conversation interface screenshot"
            ], ["comfyui", "checkpoint", "lora", "prompt", "sampler", "cfg", "gemini", "chatgpt", "claude"], ["screenshot", "computer"]),
            (["照片", "实景", "风景", "自拍", "生活", "美食"], [
                "real world camera photograph of people scenery food or indoor daily life",
                "natural outdoor landscape street photography or candid photo"
            ], [], ["outdoor", "indoor", "sky", "food", "nature"])
        ]

        var builtCategories: [SmartClassifyCategoryRule] = []
        var seenPaths = Set<String>()
        var customCount = 0

        for rawLine in rawText.components(separatedBy: .newlines) {
            let trimmed = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty, !trimmed.hasPrefix("#") else { continue }

            let sepRange = trimmed.range(of: ":") ?? trimmed.range(of: "：")
            let rawName: String
            let extraKeywordsRaw: String
            if let r = sepRange {
                rawName = String(trimmed[..<r.lowerBound]).trimmingCharacters(in: .whitespacesAndNewlines)
                extraKeywordsRaw = String(trimmed[r.upperBound...]).trimmingCharacters(in: .whitespacesAndNewlines)
            } else {
                rawName = trimmed
                extraKeywordsRaw = ""
            }
            guard !rawName.isEmpty, !seenPaths.contains(rawName) else { continue }
            seenPaths.insert(rawName)
            customCount += 1

            let extraKeywords = extraKeywordsRaw
                .components(separatedBy: CharacterSet(charactersIn: ",，、;；"))
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty }

            let lowerAll = ([rawName] + extraKeywords).joined(separator: " ").lowercased()
            var prompts: [String] = []
            var ocrRules: [SmartClassifyPatternRule] = []
            var visionLabels: [String: Double] = [:]

            for hint in presetHints {
                if hint.tokens.contains(where: { lowerAll.contains($0) }) {
                    prompts.append(contentsOf: hint.prompts)
                    for kw in hint.keywords {
                        ocrRules.append(SmartClassifyPatternRule(pattern: NSRegularExpression.escapedPattern(for: kw), weight: 4.5, tag: "preset_\(kw)"))
                    }
                    for v in hint.vision {
                        visionLabels[v] = max(visionLabels[v] ?? 0, 4.5)
                    }
                }
            }

            let leafName = rawName.split(separator: "/").last.map(String.init) ?? rawName
            let cleanLeaf = leafName.replacingOccurrences(of: #"^\d+[_\-\s]+"#, with: "", options: .regularExpression)
            if cleanLeaf.count >= 2 {
                ocrRules.append(SmartClassifyPatternRule(pattern: NSRegularExpression.escapedPattern(for: cleanLeaf), weight: 6.0, tag: "cat_name"))
                ocrRules.append(SmartClassifyPatternRule(pattern: NSRegularExpression.escapedPattern(for: cleanLeaf), weight: 5.5, tag: "fn_cat", matchFilename: true))
            }
            for kw in extraKeywords {
                ocrRules.append(SmartClassifyPatternRule(pattern: NSRegularExpression.escapedPattern(for: kw), weight: 6.5, tag: "user_kw_\(kw)"))
                ocrRules.append(SmartClassifyPatternRule(pattern: NSRegularExpression.escapedPattern(for: kw), weight: 5.5, tag: "fn_\(kw)", matchFilename: true))
            }
            if !extraKeywords.isEmpty {
                let kwJoined = extraKeywords.joined(separator: ", ")
                prompts.append("screenshot or image of \(cleanLeaf) featuring \(kwJoined)")
            }
            prompts.append("screenshot or image related to \(cleanLeaf)")
            prompts.append("visual content of \(rawName)")

            var uniquePrompts: [String] = []
            var seenP = Set<String>()
            for p in prompts where !seenP.contains(p) {
                seenP.insert(p)
                uniquePrompts.append(p)
            }

            builtCategories.append(SmartClassifyCategoryRule(
                categoryPath: rawName,
                ocrRules: ocrRules,
                visionLabels: visionLabels,
                visionPrompts: uniquePrompts
            ))
        }

        guard customCount > 0 else { return .genericDefault }

        if mergeWithDefault {
            for defCat in SmartClassifyRuleSet.genericDefault.categories where !seenPaths.contains(defCat.categoryPath) {
                seenPaths.insert(defCat.categoryPath)
                builtCategories.append(defCat)
            }
        }

        let name = mergeWithDefault
            ? L("我的预设分类 (\(customCount) 类) + 通用补充", "My Preset Categories (\(customCount)) + Generic Defaults")
            : L("我的预设分类 (\(customCount) 类)", "My Preset Categories (\(customCount))")
        return SmartClassifyRuleSet(
            name: name,
            version: "1.3.0",
            reviewCategory: SmartClassifyRuleSet.genericDefault.reviewCategory,
            categories: builtCategories
        )
    }

    // MARK: - Per-Directory Resumable Checkpoint (存放在 Prism Container 内，用完即删)

    public static func checkpointKey(for targetDirectory: URL) -> String {
        let canon = canonicalPath(targetDirectory.path)
        let digest = SHA256.hash(data: Data(canon.utf8))
        return digest.prefix(8).map { String(format: "%02x", $0) }.joined()
    }

    public static func checkpointURL(in targetDirectory: URL) -> URL {
        checkpointsTempDirectoryURL.appendingPathComponent("\(checkpointKey(for: targetDirectory)).json")
    }

    /// Python GPU 进程专用断点文件，与 Swift OCR 断点文件物理隔离，杜绝并行流水线写覆盖竞态
    public static func gpuCheckpointURL(in targetDirectory: URL) -> URL {
        checkpointsTempDirectoryURL.appendingPathComponent("\(checkpointKey(for: targetDirectory)).gpu.json")
    }

    private static func legacyCheckpointURL(in targetDirectory: URL) -> URL {
        targetDirectory.appendingPathComponent(checkpointFilename)
    }

    public static func loadCheckpoint(in targetDirectory: URL) -> SmartClassifyCheckpoint? {
        let mainCP: SmartClassifyCheckpoint? = [checkpointURL(in: targetDirectory), legacyCheckpointURL(in: targetDirectory)].lazy.compactMap { url -> SmartClassifyCheckpoint? in
            guard let data = try? Data(contentsOf: url) else { return nil }
            return try? JSONDecoder().decode(SmartClassifyCheckpoint.self, from: data)
        }.first
        let gpuCP: SmartClassifyCheckpoint? = {
            let url = gpuCheckpointURL(in: targetDirectory)
            guard let data = try? Data(contentsOf: url) else { return nil }
            return try? JSONDecoder().decode(SmartClassifyCheckpoint.self, from: data)
        }()
        if var merged = mainCP {
            if let gpuCP, gpuCP.modelID == merged.modelID {
                for (k, v) in gpuCP.gpuItemsByPath where merged.gpuItemsByPath[k] == nil {
                    merged.gpuItemsByPath[k] = v
                }
            }
            return merged
        }
        return gpuCP
    }

    public static func saveCheckpoint(_ checkpoint: SmartClassifyCheckpoint, in targetDirectory: URL) {
        let url = checkpointURL(in: targetDirectory)
        try? FileManager.default.createDirectory(at: checkpointsTempDirectoryURL, withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        guard let data = try? encoder.encode(checkpoint) else { return }
        try? PrismAtomicFileWriter.write0600(data, to: url)
    }

    /// 任务完整完成后立刻清理 Container 断点文件以及可能残留的旧版目录断点文件（用完即删，绝不污染用户目录）
    public static func deleteCheckpoint(in targetDirectory: URL) {
        let fm = FileManager.default
        let containerURL = checkpointURL(in: targetDirectory)
        let containerTmp = containerURL.deletingLastPathComponent().appendingPathComponent(containerURL.lastPathComponent + ".tmp")
        let gpuURL = gpuCheckpointURL(in: targetDirectory)
        let gpuTmp = gpuURL.deletingLastPathComponent().appendingPathComponent(gpuURL.lastPathComponent + ".tmp")
        let legacyURL = legacyCheckpointURL(in: targetDirectory)
        let legacyTmp = targetDirectory.appendingPathComponent(checkpointFilename + ".tmp")
        for u in [containerURL, containerTmp, gpuURL, gpuTmp, legacyURL, legacyTmp] {
            if fm.fileExists(atPath: u.path) { try? fm.removeItem(at: u) }
        }
    }

    private static func canonicalPath(_ path: String) -> String {
        URL(fileURLWithPath: path).resolvingSymlinksInPath().standardizedFileURL.path
    }

    /// 检查目标根目录是否存在可续跑的断点记录（自动剔除已被删/已移走的图片，兼容符号链接路径）
    public static func inspectCheckpoint(
        in targetDirectory: URL,
        activeModelID: String? = nil
    ) -> SmartClassifyCheckpointSummary? {
        guard let cp = loadCheckpoint(in: targetDirectory) else { return nil }
        if let activeModelID, cp.gpuMode != "core", cp.modelID != activeModelID {
            return nil
        }
        let currentURLs = SmartImageFeatureExtractor.collectImageURLs(in: targetDirectory)
        let currentSet = Set(currentURLs.map { canonicalPath($0.path) })
        let gpuDone = cp.gpuItemsByPath.keys.filter { currentSet.contains(canonicalPath($0)) }.count
        let ocrDone = cp.ocrFeaturesByPath.keys.filter { currentSet.contains(canonicalPath($0)) }.count
        let planDone = cp.completedPlanItems.filter { currentSet.contains(canonicalPath($0.sourcePath)) }.count
        let summary = SmartClassifyCheckpointSummary(
            modelID: cp.modelID,
            gpuMode: cp.gpuMode,
            autoExecuteMove: cp.autoExecuteMove,
            totalCurrentImages: currentURLs.count,
            gpuCompletedCount: gpuDone,
            ocrCompletedCount: ocrDone,
            completedPlanCount: planDone,
            updatedAt: cp.updatedAt
        )
        return summary.hasResumableWork ? summary : nil
    }

    private final class CheckpointAccumulator: @unchecked Sendable {
        private let lock = NSLock()
        private let dir: URL
        private var cp: SmartClassifyCheckpoint
        private var dirtyCount = 0

        init(dir: URL, initial: SmartClassifyCheckpoint) {
            self.dir = dir
            self.cp = initial
        }

        func recordOCRFeature(_ feature: SmartImageFeature, flushEvery: Int = 12) {
            lock.lock()
            cp.ocrFeaturesByPath[feature.path] = feature
            cp.updatedAt = ISO8601DateFormatter().string(from: Date())
            dirtyCount += 1
            let shouldFlush = (dirtyCount >= flushEvery)
            if shouldFlush { dirtyCount = 0 }
            let snapshot = shouldFlush ? cp : nil
            lock.unlock()
            if let snapshot {
                VisionAddonBridge.saveCheckpoint(snapshot, in: dir)
            }
        }

        func setGPUItems(_ items: [VisionAddonScanItem]) {
            lock.lock()
            for item in items {
                cp.gpuItemsByPath[item.path] = item
            }
            cp.updatedAt = ISO8601DateFormatter().string(from: Date())
            let snapshot = cp
            lock.unlock()
            VisionAddonBridge.saveCheckpoint(snapshot, in: dir)
        }

        func setCompletedPlan(_ items: [SmartClassifyPlanItem]) {
            lock.lock()
            cp.completedPlanItems = items
            cp.updatedAt = ISO8601DateFormatter().string(from: Date())
            let snapshot = cp
            lock.unlock()
            VisionAddonBridge.saveCheckpoint(snapshot, in: dir)
        }

        func flush() {
            lock.lock()
            dirtyCount = 0
            cp.updatedAt = ISO8601DateFormatter().string(from: Date())
            let snapshot = cp
            lock.unlock()
            VisionAddonBridge.saveCheckpoint(snapshot, in: dir)
        }
    }

    /// 混合路由总入口：支持先 B 后 A（Hybrid）、纯 A 原生（Core Only）、纯 B 零样本（Zero-Shot），并内置根目录断点续跑
    public static func classifyDirectory(
        targetDirectory: URL,
        ruleSet: SmartClassifyRuleSet,
        mode: SmartClassifyMode,
        ocrAccuracy: SmartOCRAccuracy = .accurate,
        performanceProfile: VisionPerformanceProfile = .maxUnlimited,
        confSim: Double = 0.80,
        confMargin: Double = 0.045,
        useCheckpoint: Bool = true,
        autoExecuteMoveHint: Bool = false,
        cancelToken: ToolLocator.ProcessCancelToken? = nil,
        isCancelled: @escaping @Sendable () -> Bool = { false },
        onProgress: (@Sendable (Int, Int, String) -> Void)? = nil,
        onFallback: (@Sendable (String) -> Void)? = nil
    ) -> [SmartClassifyPlanItem] {
        let allURLs = SmartImageFeatureExtractor.collectImageURLs(in: targetDirectory)
        guard !allURLs.isEmpty else { return [] }
        let canonicalToURL: [String: URL] = Dictionary(uniqueKeysWithValues: allURLs.map { (canonicalPath($0.path), $0) })

        _ = ensureCLIUpToDateIfInstalled()
        let st = status()
        let effectiveMode: SmartClassifyMode = (mode == .coreOnly || !st.isModelReady) ? .coreOnly : mode
        let activeModel = isModelDownloaded(st.activeModelID) ? st.activeModelID : (st.downloadedModels.first ?? st.activeModelID)
        let gpuModeTag: String = {
            switch effectiveMode {
            case .coreOnly: return "core"
            case .zeroShot: return "zeroshot"
            case .hybrid: return "hybrid"
            }
        }()

        var seedCP: SmartClassifyCheckpoint
        if useCheckpoint,
           let loaded = loadCheckpoint(in: targetDirectory),
           (loaded.gpuMode == "core" || gpuModeTag == "core" || loaded.modelID == activeModel) {
            var filtered = loaded
            // 统一按 canonicalPath 匹配，防止符号链接或路径形式差异导致整份断点被误丢弃
            var remappedGPU: [String: VisionAddonScanItem] = [:]
            for (k, v) in loaded.gpuItemsByPath {
                if let url = canonicalToURL[canonicalPath(k)] {
                    remappedGPU[url.path] = VisionAddonScanItem(
                        path: url.path, category: v.category, sim: v.sim, margin: v.margin, needsOCR: v.needsOCR
                    )
                }
            }
            var remappedOCR: [String: SmartImageFeature] = [:]
            for (k, v) in loaded.ocrFeaturesByPath {
                if let url = canonicalToURL[canonicalPath(k)] {
                    remappedOCR[url.path] = v
                }
            }
            let remappedPlan: [SmartClassifyPlanItem] = loaded.completedPlanItems.compactMap { item in
                guard let url = canonicalToURL[canonicalPath(item.sourcePath)] else { return nil }
                if item.sourcePath == url.path { return item }
                return SmartClassifyPlanItem(
                    filename: url.lastPathComponent, sourcePath: url.path, categoryPath: item.categoryPath,
                    route: item.route, score: item.score, confidence: item.confidence, reason: item.reason,
                    width: item.width, height: item.height, ocrCharCount: item.ocrCharCount
                )
            }
            // 若断点已经拥有全部当前图片的完整分类结果，绝不因 ruleSetName / gpuMode 变更而清空重跑，直接秒级恢复
            if remappedPlan.count == allURLs.count {
                onProgress?(allURLs.count, allURLs.count, L("已从断点秒级恢复 \(allURLs.count) 张预览结果", "Restored \(allURLs.count) preview result(s) from checkpoint"))
                return remappedPlan
            }
            filtered.gpuItemsByPath = (loaded.gpuMode == gpuModeTag) ? remappedGPU : [:]
            filtered.ocrFeaturesByPath = remappedOCR
            filtered.completedPlanItems = remappedPlan
            filtered.gpuMode = gpuModeTag
            filtered.modelID = activeModel
            filtered.ruleSetName = ruleSet.name
            filtered.savedRuleSet = loaded.savedRuleSet ?? ruleSet
            filtered.totalTargetCount = allURLs.count
            filtered.autoExecuteMove = autoExecuteMoveHint
            seedCP = filtered
        } else {
            seedCP = SmartClassifyCheckpoint(
                modelID: activeModel,
                gpuMode: gpuModeTag,
                ruleSetName: ruleSet.name,
                savedRuleSet: ruleSet,
                autoExecuteMove: autoExecuteMoveHint,
                totalTargetCount: allURLs.count
            )
            if useCheckpoint {
                saveCheckpoint(seedCP, in: targetDirectory)
            }
        }

        let cpAcc = useCheckpoint ? CheckpointAccumulator(dir: targetDirectory, initial: seedCP) : nil

        if effectiveMode == .coreOnly {
            let cachedFeats = seedCP.ocrFeaturesByPath
            let pendingURLs = allURLs.filter { cachedFeats[$0.path] == nil }
            let cachedCount = allURLs.count - pendingURLs.count
            if cachedCount > 0 {
                onProgress?(cachedCount, allURLs.count, L("断点续跑：跳过已识别 \(cachedCount) 张", "Checkpoint resume: skipped \(cachedCount) recognized"))
            }
            let newFeats = SmartImageFeatureExtractor.extractBatch(
                urls: pendingURLs,
                maxPixelSize: 1440,
                ocrAccuracy: ocrAccuracy,
                concurrency: performanceProfile.ocrConcurrency,
                isCancelled: isCancelled,
                onProgress: { done, _, name in
                    onProgress?(cachedCount + done, allURLs.count, name)
                },
                onItemCompleted: { feat in cpAcc?.recordOCRFeature(feat) }
            )
            cpAcc?.flush()
            if isCancelled() || cancelToken?.isCancelled == true { return [] }
            var allFeatsMap = cachedFeats
            for f in newFeats { allFeatsMap[f.path] = f }
            let orderedFeats = allURLs.compactMap { allFeatsMap[$0.path] }
            let plan = SmartImageRuleScorer.classify(features: orderedFeats, ruleSet: ruleSet)
            cpAcc?.setCompletedPlan(plan)
            return plan
        }

        // 跨阶段真并行流水线：使用 OperationQueue(maxConcurrentOperationCount:) 有界并发，彻底移除并发队列 DispatchSemaphore.wait
        final class PipelinedOCRCoordinator: @unchecked Sendable {
            private let lock = NSLock()
            private let opQueue: OperationQueue
            private let group = DispatchGroup()
            private var scheduledPaths: Set<String>
            private var completedByPath: [String: SmartImageFeature] = [:]
            private let accuracy: SmartOCRAccuracy
            private let isCancelled: @Sendable () -> Bool
            private let cancelToken: ToolLocator.ProcessCancelToken?
            private let cpAcc: CheckpointAccumulator?

            init(
                concurrency: Int,
                alreadyCachedPaths: Set<String>,
                accuracy: SmartOCRAccuracy,
                isCancelled: @escaping @Sendable () -> Bool,
                cancelToken: ToolLocator.ProcessCancelToken?,
                cpAcc: CheckpointAccumulator?
            ) {
                let q = OperationQueue()
                q.name = "com.nickel9740.prism.vision.pipeline.ocr"
                q.qualityOfService = .userInitiated
                q.maxConcurrentOperationCount = max(1, concurrency)
                self.opQueue = q
                self.scheduledPaths = alreadyCachedPaths
                self.accuracy = accuracy
                self.isCancelled = isCancelled
                self.cancelToken = cancelToken
                self.cpAcc = cpAcc
            }

            func enqueue(url: URL) {
                if isCancelled() || cancelToken?.isCancelled == true { return }
                lock.lock()
                let inserted = scheduledPaths.insert(url.path).inserted
                lock.unlock()
                guard inserted else { return }
                group.enter()
                opQueue.addOperation {
                    defer { self.group.leave() }
                    if self.isCancelled() || self.cancelToken?.isCancelled == true { return }
                    let feat = SmartImageFeatureExtractor.extractSingle(url: url, maxPixelSize: 1440, ocrAccuracy: self.accuracy)
                    self.lock.lock()
                    self.completedByPath[url.path] = feat
                    self.lock.unlock()
                    self.cpAcc?.recordOCRFeature(feat)
                }
            }

            func waitForDrain() -> [String: SmartImageFeature] {
                group.wait()
                lock.lock()
                defer { lock.unlock() }
                return completedByPath
            }
        }

        let pipelineOCR: PipelinedOCRCoordinator? = (effectiveMode == .hybrid && performanceProfile.enablePipelineOverlap)
            ? PipelinedOCRCoordinator(
                concurrency: performanceProfile.ocrConcurrency,
                alreadyCachedPaths: Set(seedCP.ocrFeaturesByPath.keys),
                accuracy: ocrAccuracy,
                isCancelled: isCancelled,
                cancelToken: cancelToken,
                cpAcc: cpAcc
            )
            : nil

        let reviewCat = ruleSet.reviewCategory
        let onGPUBatchHandler: (@Sendable ([VisionAddonScanItem]) -> Void)?
        if let coord = pipelineOCR {
            onGPUBatchHandler = { @Sendable batchItems in
                for item in batchItems {
                    let resolvedURL = canonicalToURL[canonicalPath(item.path)] ?? URL(fileURLWithPath: item.path)
                    var shouldOCR = item.needsOCR || item.category.isEmpty || item.category == reviewCat
                    if !shouldOCR {
                        let dim = Self.fastImagePixelSize(at: resolvedURL)
                        let isTooSmall = (dim.width > 0 && dim.height > 0 && min(dim.width, dim.height) < 160)
                        if isTooSmall || Self.isNearSolidImage(at: resolvedURL) {
                            shouldOCR = true
                        }
                    }
                    if shouldOCR {
                        coord.enqueue(url: resolvedURL)
                    }
                }
            }
        } else {
            onGPUBatchHandler = nil
        }

        // 若断点中 GPU 扫描结果已完整覆盖全部当前图片，直接零开销复用，不再拉起 Python GPU 进程重扫
        let scanResult: (items: [VisionAddonScanItem]?, errorMessage: String?)
        if useCheckpoint && seedCP.gpuItemsByPath.count == allURLs.count {
            onProgress?(allURLs.count, allURLs.count, L("断点续跑：跳过已完成 GPU 扫描的 \(allURLs.count) 张", "Checkpoint resume: skipped \(allURLs.count) GPU-scanned"))
            let orderedGPU = allURLs.compactMap { seedCP.gpuItemsByPath[$0.path] }
            scanResult = (orderedGPU, nil)
        } else {
            scanResult = runAddonScan(
                targetDirectory: targetDirectory,
                ruleSet: ruleSet,
                modelID: activeModel,
                gpuMode: gpuModeTag,
                confSim: confSim,
                confMargin: confMargin,
                batchSize: performanceProfile.gpuBatchSize,
                workers: performanceProfile.gpuDecodeWorkers,
                checkpointURL: useCheckpoint ? gpuCheckpointURL(in: targetDirectory) : nil,
                cancelToken: cancelToken,
                onProgress: onProgress,
                onGPUBatch: onGPUBatchHandler
            )
        }
        if isCancelled() || cancelToken?.isCancelled == true {
            _ = pipelineOCR?.waitForDrain()
            return []
        }
        guard let gpuItems = scanResult.items, !gpuItems.isEmpty else {
            _ = pipelineOCR?.waitForDrain()
            let reason = scanResult.errorMessage ?? L("GPU 视觉插件未返回有效结果", "GPU Vision Engine returned no valid result")
            onFallback?(reason)
            let cachedFeats = seedCP.ocrFeaturesByPath
            let pendingURLs = allURLs.filter { cachedFeats[$0.path] == nil }
            let cachedCount = allURLs.count - pendingURLs.count
            let newFeats = SmartImageFeatureExtractor.extractBatch(
                urls: pendingURLs,
                maxPixelSize: 1440,
                ocrAccuracy: ocrAccuracy,
                concurrency: performanceProfile.ocrConcurrency,
                isCancelled: isCancelled,
                onProgress: { done, _, name in
                    onProgress?(cachedCount + done, allURLs.count, name)
                },
                onItemCompleted: { feat in cpAcc?.recordOCRFeature(feat) }
            )
            cpAcc?.flush()
            if isCancelled() || cancelToken?.isCancelled == true { return [] }
            var allFeatsMap = cachedFeats
            for f in newFeats { allFeatsMap[f.path] = f }
            let orderedFeats = allURLs.compactMap { allFeatsMap[$0.path] }
            let plan = SmartImageRuleScorer.classify(features: orderedFeats, ruleSet: ruleSet)
            cpAcc?.setCompletedPlan(plan)
            return plan
        }

        cpAcc?.setGPUItems(gpuItems)
        let gpuByPath = Dictionary(uniqueKeysWithValues: gpuItems.map { ($0.path, $0) })

        if effectiveMode == .zeroShot {
            let plan = allURLs.compactMap { url -> SmartClassifyPlanItem? in
                guard let g = gpuByPath[url.path] else { return nil }
                return SmartClassifyPlanItem(
                    filename: url.lastPathComponent,
                    sourcePath: url.path,
                    categoryPath: g.category.isEmpty ? ruleSet.reviewCategory : g.category,
                    route: .bZeroShot,
                    score: g.sim * 10.0,
                    confidence: g.sim,
                    reason: String(format: L("GPU 零样本匹配 (置信 %.0f%%, 领先 %.0f%%)", "GPU zero-shot match (conf %.0f%%, margin %.0f%%)"), g.sim * 100.0, g.margin * 100.0),
                    width: Self.fastImagePixelSize(at: url).width,
                    height: Self.fastImagePixelSize(at: url).height,
                    ocrCharCount: 0
                )
            }
            cpAcc?.setCompletedPlan(plan)
            return plan
        }

        // 先 B 后 A 混合路由：仅将 uncertain 子集送入 Swift 原生 1440px OCR（已由断点完成的不重复 OCR）
        // 极小图 (min(w,h) < 160) 与近似纯色/黑屏图 (colorStd < 0.04) 禁止走 B_GPU_FAST 快速通道直出，回落 Stage A / 待复核
        let usedPrototypes = st.hasPrototypes
        var fastResults: [String: SmartClassifyPlanItem] = [:]
        var ocrURLs: [URL] = []
        for url in allURLs {
            if let g = gpuByPath[url.path], !g.needsOCR, !g.category.isEmpty, g.category != ruleSet.reviewCategory {
                let dim = Self.fastImagePixelSize(at: url)
                let isTooSmall = (dim.width > 0 && dim.height > 0 && min(dim.width, dim.height) < 160)
                let isNearSolid = isTooSmall ? false : Self.isNearSolidImage(at: url)
                if !isTooSmall && !isNearSolid {
                    let reason = usedPrototypes
                        ? String(format: L("GPU 原型秒分，跳过 OCR (sim=%.3f, margin=%.3f)", "GPU prototype fast match, skipped OCR (sim=%.3f, margin=%.3f)"), g.sim, g.margin)
                        : String(format: L("GPU 零样本高置信秒分，跳过 OCR (置信 %.0f%%, 领先 %.0f%%)", "GPU zero-shot high-conf match, skipped OCR (conf %.0f%%, margin %.0f%%)"), g.sim * 100.0, g.margin * 100.0)
                    fastResults[url.path] = SmartClassifyPlanItem(
                        filename: url.lastPathComponent,
                        sourcePath: url.path,
                        categoryPath: g.category,
                        route: .bGPUFast,
                        score: g.sim * 10.0,
                        confidence: g.sim,
                        reason: reason,
                        width: dim.width, height: dim.height, ocrCharCount: 0
                    )
                    continue
                }
            }
            ocrURLs.append(url)
        }

        if isCancelled() || cancelToken?.isCancelled == true {
            return []
        }

        let pipelinedOCR = pipelineOCR?.waitForDrain() ?? [:]
        var cachedOCR = seedCP.ocrFeaturesByPath
        for (k, v) in pipelinedOCR { cachedOCR[k] = v }
        let pendingOCRURLs = ocrURLs.filter { cachedOCR[$0.path] == nil }
        let fastCount = fastResults.count
        let resumedOCRCount = ocrURLs.count - pendingOCRURLs.count
        let totalCount = allURLs.count
        if resumedOCRCount > 0 {
            let label = pipelinedOCR.isEmpty
                ? L("断点续跑：跳过已完成文字复核 \(resumedOCRCount) 张", "Checkpoint resume: skipped \(resumedOCRCount) OCR-verified")
                : L("并行流水线已完成文字复核 \(resumedOCRCount) 张", "Pipeline completed OCR verification for \(resumedOCRCount) image(s)")
            onProgress?(fastCount + resumedOCRCount, totalCount, label)
        }

        let newOCRFeats = SmartImageFeatureExtractor.extractBatch(
            urls: pendingOCRURLs,
            maxPixelSize: 1440,
            ocrAccuracy: ocrAccuracy,
            concurrency: performanceProfile.ocrConcurrency,
            isCancelled: isCancelled,
            onProgress: { done, _, name in
                onProgress?(fastCount + resumedOCRCount + done, totalCount, L("文字复核: \(name)", "OCR verify: \(name)"))
            },
            onItemCompleted: { feat in cpAcc?.recordOCRFeature(feat) }
        )
        cpAcc?.flush()
        if isCancelled() || cancelToken?.isCancelled == true {
            return []
        }

        var combinedOCRMap = cachedOCR
        for f in newOCRFeats { combinedOCRMap[f.path] = f }
        let orderedOCRFeats = ocrURLs.compactMap { combinedOCRMap[$0.path] }
        let ocrPlan = SmartImageRuleScorer.classify(features: orderedOCRFeats, ruleSet: ruleSet)
        let ocrByPath = Dictionary(uniqueKeysWithValues: ocrPlan.map { ($0.sourcePath, $0) })

        // 5 级置信度与文本/视觉融合决策（同时适配有原型记忆与校准后的零样本概率）
        // 严格强制 margin >= rescueMarginFloor，并阻止极小图 / 近似纯色黑屏图被视觉原型误救回
        let rescueSimFloor: Double = usedPrototypes ? 0.78 : 0.52
        let rescueMarginFloor: Double = usedPrototypes ? 0.045 : 0.12
        var merged: [SmartClassifyPlanItem] = []
        merged.reserveCapacity(allURLs.count)

        for url in allURLs {
            if let fast = fastResults[url.path] {
                merged.append(fast)
                continue
            }
            guard let a = ocrByPath[url.path] else { continue }
            guard let b = gpuByPath[url.path], !b.category.isEmpty else {
                merged.append(a)
                continue
            }
            let feat = combinedOCRMap[url.path]
            let isTinyOrSolid: Bool = {
                if a.width > 0 && a.height > 0 && min(a.width, a.height) < 160 { return true }
                if let f = feat, f.colorStd < 0.04 { return true }
                return false
            }()

            if a.score >= 8.0 && a.categoryPath != ruleSet.reviewCategory {
                merged.append(a)
            } else if a.categoryPath == b.category && a.categoryPath != ruleSet.reviewCategory {
                merged.append(SmartClassifyPlanItem(
                    filename: a.filename, sourcePath: a.sourcePath, categoryPath: a.categoryPath,
                    route: .hybridAgree, score: max(a.score, b.sim * 10.0), confidence: min(0.99, max(a.confidence, b.sim)),
                    reason: usedPrototypes
                        ? String(format: L("视觉 + OCR 双重一致 (sim=%.3f)", "Vision + OCR agree (sim=%.3f)"), b.sim)
                        : String(format: L("视觉 + OCR 双重一致 (置信 %.0f%%)", "Vision + OCR agree (conf %.0f%%)"), b.sim * 100.0),
                    width: a.width, height: a.height, ocrCharCount: a.ocrCharCount
                ))
            } else if a.score >= 5.5 && a.categoryPath != ruleSet.reviewCategory && b.sim < confSim {
                merged.append(a)
            } else if !isTinyOrSolid
                && (a.ocrCharCount < 60 || a.categoryPath == ruleSet.reviewCategory)
                && b.sim >= rescueSimFloor
                && b.margin >= rescueMarginFloor
                && b.category != ruleSet.reviewCategory {
                let lowTextPrefix = a.ocrCharCount < 60 ? L("无字/低字图由", "Low-text image rescued by ") : L("复核由", "Review rescued by ")
                merged.append(SmartClassifyPlanItem(
                    filename: a.filename, sourcePath: a.sourcePath, categoryPath: b.category,
                    route: .bProtoRescue, score: b.sim * 10.0, confidence: b.sim,
                    reason: usedPrototypes
                        ? String(format: L("\(lowTextPrefix)视觉原型救回 (sim=%.3f, margin=%.3f)", "\(lowTextPrefix)vision prototype (sim=%.3f, margin=%.3f)"), b.sim, b.margin)
                        : String(format: L("\(lowTextPrefix) GPU 零样本救回 (置信 %.0f%%, 领先 %.0f%%)", "\(lowTextPrefix)GPU zero-shot (conf %.0f%%, margin %.0f%%)"), b.sim * 100.0, b.margin * 100.0),
                    width: a.width, height: a.height, ocrCharCount: a.ocrCharCount
                ))
            } else if !isTinyOrSolid
                && a.categoryPath == ruleSet.reviewCategory
                && b.sim >= (usedPrototypes ? 0.82 : 0.60)
                && b.margin >= rescueMarginFloor
                && b.category != ruleSet.reviewCategory {
                merged.append(SmartClassifyPlanItem(
                    filename: a.filename, sourcePath: a.sourcePath, categoryPath: b.category,
                    route: .bProtoRescue, score: b.sim * 10.0, confidence: b.sim,
                    reason: usedPrototypes
                        ? String(format: L("视觉原型高置信兜底 (sim=%.3f, margin=%.3f)", "Vision prototype high-conf fallback (sim=%.3f, margin=%.3f)"), b.sim, b.margin)
                        : String(format: L("GPU 零样本高置信兜底 (置信 %.0f%%, 领先 %.0f%%)", "GPU zero-shot high-conf fallback (conf %.0f%%, margin %.0f%%)"), b.sim * 100.0, b.margin * 100.0),
                    width: a.width, height: a.height, ocrCharCount: a.ocrCharCount
                ))
            } else {
                merged.append(a)
            }
        }
        cpAcc?.setCompletedPlan(merged)
        return merged
    }

    /// 零像素解码读取图片原始像素宽高（用于 B_GPU_FAST 最小尺寸守卫与报表尺寸回填）。
    public static func fastImagePixelSize(at url: URL) -> (width: Int, height: Int) {
        guard let src = CGImageSourceCreateWithURL(url as CFURL, nil),
              let props = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any] else {
            return (0, 0)
        }
        let w = (props[kCGImagePropertyPixelWidth] as? NSNumber)?.intValue ?? 0
        let h = (props[kCGImagePropertyPixelHeight] as? NSNumber)?.intValue ?? 0
        return (w, h)
    }

    /// 对 B_GPU_FAST 候选图做 32px 极速色彩标准差采样，拦截近似纯色/黑屏图防止快速通道误判。
    public static func isNearSolidImage(at url: URL, stdThreshold: Double = 0.04) -> Bool {
        guard let src = CGImageSourceCreateWithURL(url as CFURL, nil) else { return false }
        let opts: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceThumbnailMaxPixelSize: 32,
            kCGImageSourceCreateThumbnailWithTransform: true
        ]
        guard let cg = CGImageSourceCreateThumbnailAtIndex(src, 0, opts as CFDictionary) else { return false }
        let w = cg.width
        let h = cg.height
        guard w > 0, h > 0 else { return false }
        var buf = [UInt8](repeating: 0, count: w * h * 4)
        let cs = CGColorSpaceCreateDeviceRGB()
        guard let ctx = CGContext(
            data: &buf,
            width: w,
            height: h,
            bitsPerComponent: 8,
            bytesPerRow: w * 4,
            space: cs,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else { return false }
        ctx.draw(cg, in: CGRect(x: 0, y: 0, width: w, height: h))
        let count = Double(w * h)
        var sum = 0.0
        var sumSq = 0.0
        for i in stride(from: 0, to: buf.count, by: 4) {
            let r = Double(buf[i]) / 255.0
            let g = Double(buf[i + 1]) / 255.0
            let b = Double(buf[i + 2]) / 255.0
            let lum = 0.299 * r + 0.587 * g + 0.114 * b
            sum += lum
            sumSq += lum * lum
        }
        let mean = sum / count
        let variance = max(0.0, sumSq / count - mean * mean)
        return sqrt(variance) < stdThreshold
    }

    private static let supportedReferenceImageExtensions: Set<String> = [
        "png", "jpg", "jpeg", "webp", "heic", "bmp", "tiff", "tif", "gif"
    ]

    /// 扫描目标目录内已分类好的子目录（不触碰根目录散图，跳过 `.` / `_` 开头目录及未下载的 iCloud 占位文件）
    public static func inspectSortedReferenceSubfolders(in root: URL) -> SortedReferenceSummary {
        let fm = FileManager.default
        let stdRoot = root.standardizedFileURL
        let rootComponents = stdRoot.pathComponents
        guard let en = fm.enumerator(
            at: stdRoot,
            includingPropertiesForKeys: [.isRegularFileKey, .contentModificationDateKey, .isUbiquitousItemKey, .ubiquitousItemDownloadingStatusKey],
            options: [.skipsHiddenFiles]
        ) else {
            return SortedReferenceSummary(categoryCount: 0, imageCount: 0, categories: [], fingerprint: "")
        }

        var categoryCounts: [String: Int] = [:]
        var totalImages = 0
        var maxMtime: TimeInterval = 0

        for case let url as URL in en {
            let stdURL = url.standardizedFileURL
            let comps = stdURL.pathComponents
            guard comps.count > rootComponents.count else { continue }
            let rel = Array(comps.dropFirst(rootComponents.count))
            guard let first = rel.first else { continue }
            if first.hasPrefix(".") || first.hasPrefix("_") {
                en.skipDescendants()
                continue
            }
            // 仅统计子目录内的图片（rel.count >= 2），根目录散图不计入参考样本
            guard rel.count >= 2 else { continue }
            let ext = stdURL.pathExtension.lowercased()
            guard supportedReferenceImageExtensions.contains(ext) else { continue }
            if CloudGuard.isDatalessOrSymlinkTargetDataless(stdURL) { continue }
            let vals = try? stdURL.resourceValues(forKeys: [.isRegularFileKey, .contentModificationDateKey])
            guard vals?.isRegularFile == true else { continue }

            let cat = rel.dropLast().joined(separator: "/")
            categoryCounts[cat, default: 0] += 1
            totalImages += 1
            if let mt = vals?.contentModificationDate?.timeIntervalSince1970, mt > maxMtime {
                maxMtime = mt
            }
        }

        let sortedCats = categoryCounts.keys.sorted()
        guard !sortedCats.isEmpty, totalImages > 0 else {
            return SortedReferenceSummary(categoryCount: 0, imageCount: 0, categories: [], fingerprint: "")
        }
        let breakdown = sortedCats.map { "\($0):\(categoryCounts[$0] ?? 0)" }.joined(separator: ",")
        let fp = "\(stdRoot.path)|cats=\(sortedCats.count)|imgs=\(totalImages)|mtime=\(Int64(maxMtime))|\(breakdown)"
        return SortedReferenceSummary(
            categoryCount: sortedCats.count,
            imageCount: totalImages,
            categories: sortedCats,
            fingerprint: fp
        )
    }

    private static func referenceFingerprintsURL(in customAddonDir: URL? = nil) -> URL {
        let dir = customAddonDir ?? addonDirectoryURL
        return dir.appendingPathComponent("reference_fingerprints.json")
    }

    private static func loadReferenceFingerprints(in customAddonDir: URL? = nil) -> [String: String] {
        let url = referenceFingerprintsURL(in: customAddonDir)
        guard let data = try? Data(contentsOf: url),
              let dict = try? JSONDecoder().decode([String: String].self, from: data) else {
            return [:]
        }
        return dict
    }

    public static func referenceCacheKey(root: URL, modelID: String) -> String {
        "\(safeModelKey(modelID))::\(root.standardizedFileURL.path)"
    }

    /// 判断目标目录的已分类子目录是否需要刷新视觉参考记忆（若子目录未变动且原型文件已存在则 0ms 跳过重复学习）
    public static func needsReferenceRefresh(
        for root: URL,
        modelID: String? = nil,
        in customAddonDir: URL? = nil
    ) -> (needsRefresh: Bool, summary: SortedReferenceSummary) {
        let summary = inspectSortedReferenceSubfolders(in: root)
        guard summary.hasReferences else { return (false, summary) }
        let targetModel = modelID ?? loadConfig(in: customAddonDir).activeModelID
        let protoURL = prototypesURL(for: targetModel, in: customAddonDir)
        guard FileManager.default.fileExists(atPath: protoURL.path) else {
            return (true, summary)
        }
        let cache = loadReferenceFingerprints(in: customAddonDir)
        let key = referenceCacheKey(root: root, modelID: targetModel)
        return (cache[key] != summary.fingerprint, summary)
    }

    public static func recordReferenceLearned(
        summary: SortedReferenceSummary,
        for root: URL,
        modelID: String? = nil,
        in customAddonDir: URL? = nil
    ) {
        guard summary.hasReferences else { return }
        let fm = FileManager.default
        let dir = customAddonDir ?? addonDirectoryURL
        try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
        let targetModel = modelID ?? loadConfig(in: customAddonDir).activeModelID
        var cache = loadReferenceFingerprints(in: customAddonDir)
        cache[referenceCacheKey(root: root, modelID: targetModel)] = summary.fingerprint
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        if let data = try? encoder.encode(cache) {
            try? PrismAtomicFileWriter.write0600(data, to: referenceFingerprintsURL(in: customAddonDir))
        }
    }

    /// 显式从已整理目录更新当前模型的永久视觉记忆（按模型隔离存储，绝不静默污染）
    public static func learnPrototypes(
        fromSortedRoot sortedRoot: URL,
        modelID: String? = nil,
        mode: VisionLearnMode = .overwrite,
        performanceProfile: VisionPerformanceProfile = .maxUnlimited,
        cancelToken: ToolLocator.ProcessCancelToken? = nil,
        onProgress: (@Sendable (Int, Int, String) -> Void)? = nil
    ) -> VisionAddonLearnResult {
        _ = ensureCLIUpToDateIfInstalled()
        let st = status()
        guard st.isModelReady else {
            return VisionAddonLearnResult(ok: false, classes: 0, totalPrototypes: 0, totalImages: 0, message: L("尚未安装或导入 GPU 视觉引擎", "GPU Vision Engine is not installed or imported"))
        }
        let targetModel = modelID ?? (isModelDownloaded(st.activeModelID) ? st.activeModelID : (st.downloadedModels.first ?? st.activeModelID))
        let args = [
            cliScriptURL.path, "learn",
            "--source", sortedRoot.path,
            "--model", targetModel,
            "--mode", mode.rawValue,
            "--batch-size", "\(performanceProfile.gpuBatchSize)",
            "--workers", "\(performanceProfile.gpuDecodeWorkers)"
        ]
        final class LearnCacheNoteBox: @unchecked Sendable {
            private let lock = NSLock()
            private var note: String = ""
            func set(_ v: String) { lock.lock(); note = v; lock.unlock() }
            func get() -> String { lock.lock(); defer { lock.unlock() }; return note }
        }
        let cacheBox = LearnCacheNoteBox()
        let learnProgress: (@Sendable (Int, Int, String) -> Void)?
        if let onProgress {
            learnProgress = { cur, tot, msg in
                if msg.hasPrefix("[CACHE]") {
                    let detail = msg.dropFirst(7).trimmingCharacters(in: .whitespaces)
                    cacheBox.set(detail)
                    onProgress(cur, tot, L("参考学习（\(detail)）", "Reference learning (\(detail))"))
                } else {
                    let suffix = cacheBox.get()
                    if suffix.isEmpty {
                        onProgress(cur, tot, L("参考学习 \(cur)/\(tot)", "Reference learning \(cur)/\(tot)"))
                    } else {
                        onProgress(cur, tot, L("参考学习 \(cur)/\(tot)（\(suffix)）", "Reference learning \(cur)/\(tot) (\(suffix))"))
                    }
                }
            }
        } else {
            learnProgress = nil
        }
        let res = runPythonAddon(
            arguments: args,
            offline: true,
            extraEnv: [:],
            cancelToken: cancelToken,
            onProgress: learnProgress,
            onLogLine: nil
        )
        guard let data = res.stdout.data(using: .utf8),
              let parsed = try? JSONDecoder().decode(VisionAddonLearnResult.self, from: data) else {
            let detail = res.stdout.isEmpty ? (res.stderr.isEmpty ? L("记忆库学习执行失败 (exit=\(res.exitCode))", "Prototype learning failed (exit=\(res.exitCode))") : res.stderr) : res.stdout
            return VisionAddonLearnResult(ok: false, classes: 0, totalPrototypes: 0, totalImages: 0, message: detail)
        }
        if parsed.ok {
            let summary = inspectSortedReferenceSubfolders(in: sortedRoot)
            recordReferenceLearned(summary: summary, for: sortedRoot, modelID: targetModel)
        }
        return parsed
    }

    // MARK: - Private CLI Execution

    private final class StderrCollector: @unchecked Sendable {
        private let lock = NSLock()
        private var lines: [String] = []
        func append(_ line: String) {
            let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { return }
            lock.lock()
            lines.append(trimmed)
            if lines.count > 40 { lines.removeFirst(lines.count - 40) }
            lock.unlock()
        }
        func summary() -> String {
            lock.lock()
            let copy = lines
            lock.unlock()
            return copy.last ?? ""
        }
    }

    private static func runAddonScan(
        targetDirectory: URL,
        ruleSet: SmartClassifyRuleSet,
        modelID: String,
        gpuMode: String,
        confSim: Double,
        confMargin: Double,
        batchSize: Int = 24,
        workers: Int = 6,
        checkpointURL: URL?,
        cancelToken: ToolLocator.ProcessCancelToken?,
        onProgress: (@Sendable (Int, Int, String) -> Void)?,
        onGPUBatch: (@Sendable ([VisionAddonScanItem]) -> Void)? = nil
    ) -> (items: [VisionAddonScanItem]?, errorMessage: String?) {
        let tmpRules = FileManager.default.temporaryDirectory
            .appendingPathComponent("prism_vision_rules_\(UUID().uuidString.prefix(8)).json")
        defer { try? FileManager.default.removeItem(at: tmpRules) }
        if let data = try? JSONEncoder().encode(ruleSet) {
            try? PrismAtomicFileWriter.write0600(data, to: tmpRules)
        }

        var args = [
            cliScriptURL.path,
            "scan",
            "--target", targetDirectory.path,
            "--rules", tmpRules.path,
            "--model", modelID,
            "--mode", gpuMode,
            "--conf-sim", String(format: "%.3f", confSim),
            "--conf-margin", String(format: "%.3f", confMargin),
            "--batch-size", "\(max(1, batchSize))",
            "--workers", "\(max(1, workers))"
        ]
        if let checkpointURL {
            args.append(contentsOf: ["--checkpoint", checkpointURL.path])
        }
        let res = runPythonAddon(arguments: args, offline: true, extraEnv: [:], cancelToken: cancelToken, onProgress: onProgress, onLogLine: nil, onGPUBatch: onGPUBatch)
        guard res.exitCode == 0,
              let data = res.stdout.data(using: .utf8),
              let items = try? JSONDecoder().decode([VisionAddonScanItem].self, from: data) else {
            let err = res.stderr.isEmpty ? L("GPU 进程退出异常 (exit=\(res.exitCode))", "GPU process exited abnormally (exit=\(res.exitCode))") : res.stderr
            return (nil, err)
        }
        return (items, nil)
    }

    private static func runPythonAddon(
        arguments: [String],
        offline: Bool,
        extraEnv: [String: String],
        cancelToken: ToolLocator.ProcessCancelToken?,
        onProgress: (@Sendable (Int, Int, String) -> Void)?,
        onLogLine: (@Sendable (String) -> Void)?,
        onGPUBatch: (@Sendable ([VisionAddonScanItem]) -> Void)? = nil
    ) -> (stdout: String, stderr: String, exitCode: Int32) {
        if cancelToken?.isCancelled == true {
            return ("", L("已取消", "Cancelled"), -1)
        }
        var env = PluginManager.sanitizedPluginEnvironment()
        env["PYTHONUNBUFFERED"] = "1"
        env["HF_HOME"] = modelsDirectoryURL.path
        env["HF_HUB_CACHE"] = modelsDirectoryURL.appendingPathComponent("hub").path
        env["HF_HUB_OFFLINE"] = offline ? "1" : "0"
        env["TOKENIZERS_PARALLELISM"] = "false"
        for (k, v) in extraEnv { env[k] = v }

        let collector = StderrCollector()
        let handleStderrLine: @Sendable (String) -> Void = { rawLine in
            let s = rawLine.trimmingCharacters(in: .newlines)
            guard !s.isEmpty else { return }
            if s.hasPrefix("[GPU_BATCH] ") {
                if let cb = onGPUBatch, let payload = String(s.dropFirst(12)).data(using: .utf8),
                   let batchItems = try? JSONDecoder().decode([VisionAddonScanItem].self, from: payload) {
                    cb(batchItems)
                }
            } else if s.hasPrefix("[GPU] ") {
                let parts = s.dropFirst(6).split(separator: "/")
                if parts.count >= 2, let cur = Int(parts[0]), let tot = Int(parts[1].split(separator: " ").first ?? "") {
                    onProgress?(cur, tot, L("GPU 视觉扫描 \(cur)/\(tot)", "GPU vision scan \(cur)/\(tot)"))
                }
            } else if s.hasPrefix("[CACHE] ") {
                onProgress?(0, 0, s)
            } else {
                collector.append(s)
                onLogLine?(s)
            }
        }

        // 统一走 posix_spawn + POSIX_SPAWN_SETPGROUP 的 ToolLocator.run，确保取消原子回收进程组、退出即 markExited、带超时与 16MB 上限
        let res = ToolLocator.run(
            executable: venvPythonURL.path,
            arguments: arguments,
            environment: env,
            timeoutSeconds: 1800.0,
            cancelToken: cancelToken,
            onStderrLine: handleStderrLine
        )
        if cancelToken?.isCancelled == true {
            return ("", L("已取消", "Cancelled"), -1)
        }
        if res.timedOut {
            return (res.stdout.trimmingCharacters(in: .whitespacesAndNewlines), L("执行超时（>30分钟）", "Execution timed out (>30 min)"), -1)
        }
        let stdoutStr = res.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
        let errSummary = collector.summary().isEmpty ? res.stderr.trimmingCharacters(in: .whitespacesAndNewlines) : collector.summary()
        return (stdoutStr, errSummary, res.exitCode)
    }

    private static func writeManifestAndCLI(into dir: URL) throws {
        let localesDir = dir.appendingPathComponent("locales", isDirectory: true)
        try FileManager.default.createDirectory(at: localesDir, withIntermediateDirectories: true)
        let zhLocale = """
        {
          "addon.name": "离线 GPU 视觉分类引擎 (SigLIP)",
          "addon.status.ready": "视觉分类引擎已就绪",
          "addon.status.classifying": "正在使用 {model} 分类 {count} 张图片…",
          "addon.status.done": "分类完成，共处理 {count} 张图片"
        }
        """
        let enLocale = """
        {
          "addon.name": "Offline GPU Vision Classifier (SigLIP)",
          "addon.status.ready": "Vision classification engine is ready",
          "addon.status.classifying": "Classifying {count} image(s) with {model}...",
          "addon.status.done": "Classification finished for {count} image(s)"
        }
        """
        try zhLocale.write(to: localesDir.appendingPathComponent("zh-Hans.json"), atomically: true, encoding: .utf8)
        try enLocale.write(to: localesDir.appendingPathComponent("en.json"), atomically: true, encoding: .utf8)

        let manifest = """
        {
          "id": "\(addonID)",
          "name": "\(addonName)",
          "version": "\(addonVersion)",
          "addonPlatformVersion": "2.3",
          "description": "可选离线 Apple Metal GPU 视觉分类引擎（支持 SigLIP 2 So400M / Base 多模型切换、硬件推荐、一键拉取与分模型永久记忆），独立目录部署，支持一键零残留卸载。",
          "kind": "action",
          "executable": "vision_addon_cli.py",
          "icon": "eye.trianglebadge.exclamationmark",
          "localization": {
            "defaultLocale": "zh-Hans",
            "localesDir": "locales"
          }
        }
        """
        let scriptURL = dir.appendingPathComponent("vision_addon_cli.py")
        try cliPythonScript().write(to: scriptURL, atomically: true, encoding: .utf8)
        try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: scriptURL.path)
        try manifest.write(to: dir.appendingPathComponent("manifest.json"), atomically: true, encoding: .utf8)
    }

    private static func cliPythonScript() -> String {
        return #"""
#!/usr/bin/env python3
"""Prism Vision Addon CLI (Multi-Model SigLIP / SigLIP 2 MPS FP16 + per-model prototypes)."""
import argparse
import concurrent.futures
import json
import os
import queue
import sys
import threading
from pathlib import Path

ENGINE_DIR = Path(__file__).resolve().parent
MODELS_DIR = ENGINE_DIR / "models"
LEGACY_BASE_MODEL = "google/siglip-base-patch16-384"
DEFAULT_MODEL_ID = "google/siglip2-so400m-patch14-384"
IMAGE_EXTS = {".png", ".jpg", ".jpeg", ".webp", ".heic", ".bmp", ".tiff", ".tif", ".gif"}

os.environ.setdefault("HF_HOME", str(MODELS_DIR))
os.environ.setdefault("HF_HUB_CACHE", str(MODELS_DIR / "hub"))
os.environ.setdefault("TOKENIZERS_PARALLELISM", "false")


def proto_file_for_model(model_id: str) -> Path:
    if model_id == LEGACY_BASE_MODEL:
        return ENGINE_DIR / "prototypes.npz"
    safe = model_id.replace("/", "__").replace(":", "_").replace(" ", "_")
    return ENGINE_DIR / f"prototypes_{safe}.npz"


def emb_cache_file_for_model(model_id: str) -> Path:
    safe = model_id.replace("/", "__").replace(":", "_").replace(" ", "_")
    return ENGINE_DIR / f"emb_cache_{safe}.npz"


UF_DATALESS = 0x40000000


def is_dataless(p: Path) -> bool:
    try:
        lst = os.lstat(p)
        if getattr(lst, "st_flags", 0) & UF_DATALESS:
            return True
        st = os.stat(p)
        return bool(getattr(st, "st_flags", 0) & UF_DATALESS)
    except OSError:
        return False


def list_images(folder: Path):
    items = []
    for p in sorted(folder.iterdir(), key=lambda x: x.name.lower()):
        if p.name.startswith("."):
            continue
        if is_dataless(p):
            continue
        if p.suffix.lower() in IMAGE_EXTS and p.resolve().is_file():
            items.append(p)
    return items


def extract_feature_tensor(out):
    import torch
    if isinstance(out, torch.Tensor):
        return out
    for attr in ("pooler_output", "image_embeds", "text_embeds"):
        val = getattr(out, attr, None)
        if isinstance(val, torch.Tensor):
            return val
    last_hidden = getattr(out, "last_hidden_state", None)
    if isinstance(last_hidden, torch.Tensor):
        return last_hidden[:, 0]
    if isinstance(out, (tuple, list)) and len(out) > 0 and isinstance(out[0], torch.Tensor):
        return out[0]
    raise TypeError(f"Unsupported feature output type: {type(out).__name__}")


def load_model(model_id: str, local_only: bool = True):
    import torch
    from transformers import AutoModel, AutoProcessor
    device = "mps" if torch.backends.mps.is_available() else "cpu"
    dtype = torch.float16 if device == "mps" else torch.float32
    processor = AutoProcessor.from_pretrained(model_id, local_files_only=local_only, trust_remote_code=False)
    try:
        model = AutoModel.from_pretrained(model_id, dtype=dtype, local_files_only=local_only, use_safetensors=True, trust_remote_code=False).to(device)
    except TypeError:
        model = AutoModel.from_pretrained(model_id, torch_dtype=dtype, local_files_only=local_only, use_safetensors=True, trust_remote_code=False).to(device)
    model.eval()
    return model, processor, device, dtype


def load_rgb(path: Path):
    from PIL import Image
    Image.MAX_IMAGE_PIXELS = 178_956_970
    if is_dataless(path):
        return None
    try:
        with Image.open(path.resolve()) as im:
            im = im.convert("RGB")
            if max(im.size) > 768:
                im.thumbnail((768, 768))
            return im.copy()
    except Exception:
        return None


def encode_images(paths, model, processor, device, dtype, batch_size=24, workers=6, progress_offset=0, progress_total=None):
    import numpy as np
    import torch
    out_vecs = [None] * len(paths)
    total = len(paths)
    if total == 0:
        return out_vecs
    batch_size = max(1, int(batch_size or 24))
    workers = max(1, int(workers or 6))
    grand_total = progress_total if progress_total is not None else total
    prefetch_q = queue.Queue(maxsize=2)
    producer_err = []

    def _producer():
        try:
            with concurrent.futures.ThreadPoolExecutor(max_workers=workers) as ex:
                for start in range(0, total, batch_size):
                    batch_paths = paths[start:start + batch_size]
                    raw_imgs = list(ex.map(load_rgb, batch_paths))
                    valid_pairs = [(i, im) for i, im in enumerate(raw_imgs) if im is not None]
                    cpu_inputs = None
                    if valid_pairs:
                        imgs = [im for _, im in valid_pairs]
                        cpu_inputs = processor(images=imgs, return_tensors="pt")
                    prefetch_q.put((start, len(batch_paths), valid_pairs, cpu_inputs))
        except Exception as exc:
            producer_err.append(exc)
        finally:
            prefetch_q.put(None)

    prod_t = threading.Thread(target=_producer, daemon=True)
    prod_t.start()
    while True:
        item = prefetch_q.get()
        if item is None:
            break
        start, batch_len, valid_pairs, cpu_inputs = item
        if valid_pairs and cpu_inputs is not None:
            inputs = cpu_inputs.to(device)
            if dtype == torch.float16 and "pixel_values" in inputs:
                inputs["pixel_values"] = inputs["pixel_values"].to(dtype=dtype)
            with torch.inference_mode():
                emb = extract_feature_tensor(model.get_image_features(**inputs))
                emb = emb / emb.norm(dim=-1, keepdim=True).clamp(min=1e-8)
            batch_np = emb.float().cpu().numpy()
            for local_idx, (orig_offset, _) in enumerate(valid_pairs):
                out_vecs[start + orig_offset] = batch_np[local_idx]
        done = progress_offset + min(start + batch_len, total)
        print(f"[GPU] {done}/{grand_total}", file=sys.stderr, flush=True)
    prod_t.join()
    if producer_err:
        raise producer_err[0]
    if device == "mps":
        torch.mps.synchronize()
    return out_vecs


def kmeans_subcentroids(X, k, iters=12, seed=42):
    import numpy as np
    n = X.shape[0]
    if n == 0:
        return np.zeros((0, X.shape[1]), dtype=np.float32)
    k = max(1, min(k, n))
    if k == 1 or n < 6:
        c = X.mean(axis=0, keepdims=True)
        return c / np.maximum(np.linalg.norm(c, axis=1, keepdims=True), 1e-8)
    rng = np.random.default_rng(seed)
    centers = [X[rng.integers(0, n)]]
    for _ in range(1, k):
        c_mat = np.stack(centers, axis=0)
        idx = int(np.argmin((X @ c_mat.T).max(axis=1)))
        centers.append(X[idx])
    centers = np.stack(centers, axis=0).astype(np.float32)
    for _ in range(iters):
        assign = (X @ centers.T).argmax(axis=1)
        new_c = []
        for j in range(k):
            pts = X[assign == j]
            if len(pts) > 0:
                c = pts.mean(axis=0)
                c = c / max(float(np.linalg.norm(c)), 1e-8)
                new_c.append(c)
        if not new_c:
            break
        centers = np.stack(new_c, axis=0).astype(np.float32)
        k = len(centers)
    return centers


def cmd_download(args):
    os.environ["HF_HUB_OFFLINE"] = "0"
    os.environ["HF_HUB_DISABLE_XET"] = "1"
    from huggingface_hub import snapshot_download
    from transformers import AutoModel, AutoProcessor
    model_id = args.model or DEFAULT_MODEL_ID
    print(f"Downloading safetensors snapshot for {model_id}...", file=sys.stderr, flush=True)
    snapshot_download(repo_id=model_id, ignore_patterns=["*.bin", "*.pt", "*.pth", "*.pkl", "*.pickle", "*.ckpt"])
    print(f"Verifying offline load for {model_id}...", file=sys.stderr, flush=True)
    AutoProcessor.from_pretrained(model_id, local_files_only=True, trust_remote_code=False)
    AutoModel.from_pretrained(model_id, local_files_only=True, use_safetensors=True, trust_remote_code=False)
    print(json.dumps({"ok": True, "model": model_id}, ensure_ascii=False))


def save_checkpoint_atomic(cp_path: Path, cp_data: dict):
    try:
        from datetime import datetime, timezone
        cp_path.parent.mkdir(parents=True, exist_ok=True)
        cp_data["updatedAt"] = datetime.now(timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")
        tmp_path = cp_path.with_name(cp_path.name + ".tmp")
        tmp_path.write_text(json.dumps(cp_data, ensure_ascii=False), encoding="utf-8")
        os.replace(tmp_path, cp_path)
    except Exception:
        pass


def cmd_scan(args):
    import numpy as np
    import torch
    os.environ.setdefault("HF_HUB_OFFLINE", "1")
    model_id = args.model or DEFAULT_MODEL_ID
    proto_file = proto_file_for_model(model_id)
    target = Path(args.target)
    paths = list_images(target)
    if not paths:
        print("[]")
        return

    cp_path = Path(args.checkpoint) if getattr(args, "checkpoint", "") else None
    cp_data = None
    cached_items = {}
    if cp_path and cp_path.exists():
        try:
            loaded = json.loads(cp_path.read_text(encoding="utf-8"))
            if loaded.get("modelID") == model_id and loaded.get("gpuMode") == args.mode:
                cp_data = loaded
                cached_items = dict(loaded.get("gpuItemsByPath") or {})
        except Exception:
            cp_data = None
            cached_items = {}
    if cp_path and cp_data is None:
        cp_data = {
            "version": 1,
            "updatedAt": "",
            "modelID": model_id,
            "gpuMode": args.mode,
            "ruleSetName": "",
            "autoExecuteMove": False,
            "totalTargetCount": len(paths),
            "gpuItemsByPath": {},
            "ocrFeaturesByPath": {},
            "completedPlanItems": [],
        }

    path_strs = [str(p) for p in paths]
    valid_set = set(path_strs)
    cached_items = {k: v for k, v in cached_items.items() if k in valid_set}
    pending_paths = [p for p in paths if str(p) not in cached_items]
    total_count = len(paths)
    done_count = len(cached_items)
    if done_count > 0:
        print(f"[GPU] {done_count}/{total_count}", file=sys.stderr, flush=True)

    if pending_paths:
        model, processor, device, dtype = load_model(model_id, local_only=True)
        use_proto = (args.mode == "hybrid" and proto_file.exists())
        if use_proto:
            try:
                with np.load(proto_file, allow_pickle=False) as data:
                    vec_key = "vectors" if "vectors" in data.files else ("vecs" if "vecs" in data.files else None)
                    cat_key = "categories" if "categories" in data.files else ("cats" if "cats" in data.files else None)
                    if vec_key is None or cat_key is None:
                        raise KeyError(f"Unsupported prototypes.npz keys: {data.files}")
                    proto_vecs = data[vec_key].astype(np.float32)
                    proto_cats = [str(c) for c in data[cat_key]]
                unique_cats = sorted(set(proto_cats))
                cat_indices = {c: [i for i, pc in enumerate(proto_cats) if pc == c] for c in unique_cats}
            except (ValueError, OSError, EOFError, KeyError) as exc:
                # 兼容旧版含 pickled object 数组的 prototypes.npz：安全清理并降级为零样本文本原型
                print(f"[WARN] Legacy/corrupt prototypes.npz ignored ({exc}); falling back to zero-shot prototypes", file=sys.stderr, flush=True)
                try:
                    proto_file.unlink(missing_ok=True)
                except OSError:
                    pass
                use_proto = False
        if not use_proto:
            rules = json.loads(Path(args.rules).read_text(encoding="utf-8")) if args.rules and Path(args.rules).exists() else {}
            cats = rules.get("categories", [])
            prompt_texts = []
            prompt_cats = []
            for c in cats:
                for pr in c.get("visionPrompts", []):
                    prompt_texts.append(pr)
                    prompt_cats.append(c["categoryPath"])
            if not prompt_texts:
                print("[]")
                return
            txt_inputs = processor(text=prompt_texts, padding="max_length", truncation=True, return_tensors="pt").to(device)
            with torch.inference_mode():
                t_emb = extract_feature_tensor(model.get_text_features(**txt_inputs))
                t_emb = t_emb / t_emb.norm(dim=-1, keepdim=True).clamp(min=1e-8)
            t_np = t_emb.float().cpu().numpy()
            unique_cats = list(dict.fromkeys(prompt_cats))
            cat_indices = {c: [i for i, pc in enumerate(prompt_cats) if pc == c] for c in unique_cats}
            logit_scale_val = 25.0
            if hasattr(model, "logit_scale"):
                try:
                    logit_scale_val = float(model.logit_scale.exp().item())
                except Exception:
                    logit_scale_val = 25.0
            zs_scale = max(12.0, min(120.0, logit_scale_val))

        batch_size = max(1, int(getattr(args, "batch_size", 24) or 24))
        workers = max(1, int(getattr(args, "workers", 6) or 6))
        prefetch_q = queue.Queue(maxsize=2)
        producer_err = []

        def _scan_producer():
            try:
                with concurrent.futures.ThreadPoolExecutor(max_workers=workers) as ex:
                    for start in range(0, len(pending_paths), batch_size):
                        batch_paths = pending_paths[start:start + batch_size]
                        raw_imgs = list(ex.map(load_rgb, batch_paths))
                        valid_paths = []
                        failed_paths = []
                        imgs = []
                        for bp, im in zip(batch_paths, raw_imgs):
                            if im is not None:
                                valid_paths.append(bp)
                                imgs.append(im)
                            else:
                                failed_paths.append(bp)
                        cpu_inputs = processor(images=imgs, return_tensors="pt") if imgs else None
                        prefetch_q.put((len(batch_paths), valid_paths, failed_paths, cpu_inputs))
            except Exception as exc:
                producer_err.append(exc)
            finally:
                prefetch_q.put(None)

        prod_t = threading.Thread(target=_scan_producer, daemon=True)
        prod_t.start()
        while True:
            pkt = prefetch_q.get()
            if pkt is None:
                break
            batch_len, valid_paths, failed_paths, cpu_inputs = pkt
            batch_emitted = []
            for bp in failed_paths:
                rec = {
                    "path": str(bp),
                    "category": "",
                    "sim": 0.0,
                    "margin": 0.0,
                    "needsOCR": True,
                    "clusterID": None,
                }
                cached_items[str(bp)] = rec
                batch_emitted.append(rec)

            if valid_paths and cpu_inputs is not None:
                inputs = cpu_inputs.to(device)
                if dtype == torch.float16 and "pixel_values" in inputs:
                    inputs["pixel_values"] = inputs["pixel_values"].to(dtype=dtype)
                with torch.inference_mode():
                    emb = extract_feature_tensor(model.get_image_features(**inputs))
                    emb = emb / emb.norm(dim=-1, keepdim=True).clamp(min=1e-8)
                batch_np = emb.float().cpu().numpy()

                if use_proto:
                    sims = batch_np @ proto_vecs.T
                    for i, p in enumerate(valid_paths):
                        scores = sorted(
                            ((c, float(sims[i, idxs].max())) for c, idxs in cat_indices.items()),
                            key=lambda x: x[1],
                            reverse=True,
                        )
                        top1_cat, top1_sim = scores[0]
                        top2_sim = scores[1][1] if len(scores) > 1 else 0.0
                        margin = top1_sim - top2_sim
                        needs_ocr = not (top1_sim >= args.conf_sim and margin >= args.conf_margin)
                        rec = {
                            "path": str(p),
                            "category": top1_cat,
                            "sim": round(top1_sim, 4),
                            "margin": round(margin, 4),
                            "needsOCR": needs_ocr,
                            "clusterID": None,
                        }
                        cached_items[str(p)] = rec
                        batch_emitted.append(rec)
                else:
                    sims = batch_np @ t_np.T
                    for i, p in enumerate(valid_paths):
                        row = sims[i]
                        cat_cos = [(c, float(row[idxs].max())) for c, idxs in cat_indices.items()]
                        logits = np.array([s * zs_scale for _, s in cat_cos], dtype=np.float64)
                        logits = logits - float(logits.max())
                        exps = np.exp(logits)
                        probs = exps / max(float(exps.sum()), 1e-12)
                        order = np.argsort(-probs)
                        top1_idx = int(order[0])
                        top2_idx = int(order[1]) if len(order) > 1 else top1_idx
                        p1 = float(probs[top1_idx])
                        p2 = float(probs[top2_idx]) if top2_idx != top1_idx else 0.0
                        margin = p1 - p2
                        needs_ocr = not (p1 >= 0.72 and margin >= 0.18)
                        rec = {
                            "path": str(p),
                            "category": cat_cos[top1_idx][0],
                            "sim": round(p1, 4),
                            "margin": round(margin, 4),
                            "needsOCR": needs_ocr,
                            "clusterID": None,
                        }
                        cached_items[str(p)] = rec
                        batch_emitted.append(rec)

            done_count += batch_len
            if cp_path and cp_data is not None:
                cp_data["gpuItemsByPath"] = cached_items
                cp_data["totalTargetCount"] = total_count
                save_checkpoint_atomic(cp_path, cp_data)
            if batch_emitted:
                print("[GPU_BATCH] " + json.dumps(batch_emitted, ensure_ascii=False, separators=(",", ":")), file=sys.stderr, flush=True)
            print(f"[GPU] {done_count}/{total_count}", file=sys.stderr, flush=True)
        prod_t.join()
        if producer_err:
            raise producer_err[0]

        if device == "mps":
            torch.mps.synchronize()

    results = [cached_items[s] for s in path_strs if s in cached_items]
    print(json.dumps(results, ensure_ascii=False))


def _cache_key_for_path(p: Path) -> str:
    st = p.stat()
    return f"{p.resolve()}|{st.st_size}|{int(st.st_mtime)}"


def cmd_learn(args):
    import numpy as np
    os.environ.setdefault("HF_HUB_OFFLINE", "1")
    model_id = args.model or DEFAULT_MODEL_ID
    proto_file = proto_file_for_model(model_id)
    cache_file = emb_cache_file_for_model(model_id)
    root = Path(args.source)
    by_cat = {}
    for p in root.rglob("*"):
        if is_dataless(p) or not p.is_file() or p.suffix.lower() not in IMAGE_EXTS or p.name.startswith("."):
            continue
        rel = p.relative_to(root)
        if len(rel.parts) < 2 or rel.parts[0].startswith("_"):
            continue
        dir_parts = rel.parts[:-1]
        leaf = dir_parts[-1]
        if ("待人工复核" in leaf or leaf.endswith("待复核") or leaf.lower() in {"review", "unsorted", "to_review"}):
            continue
        if any("待人工复核" in part for part in dir_parts[:-1]):
            continue
        cat = str(rel.parent).replace("\\", "/")
        by_cat.setdefault(cat, []).append(p)

    # 跳过同时包含子分类的父容器目录中零散误放的顶层图片（如 06_系统界面与待复核/ 根目录的 2 张）
    all_cat_keys = list(by_cat.keys())
    for c in all_cat_keys:
        prefix = c + "/"
        if any(other.startswith(prefix) for other in all_cat_keys):
            del by_cat[c]

    if not by_cat:
        print(json.dumps({"ok": False, "classes": 0, "totalPrototypes": 0, "totalImages": 0, "message": "未找到已分类的二级图片目录"}, ensure_ascii=False))
        return

    # 读取按图增量向量缓存（支持完整路径命中 + 用户合并目录移动图片后的 (文件名+大小+修改时间) 二级零重算复用）
    cached_map = {}
    cached_by_sig = {}
    ambiguous_sigs = set()
    if cache_file.exists():
        try:
            cdata = np.load(cache_file, allow_pickle=False)
            if "keys" in cdata.files and "vectors" in cdata.files:
                c_keys = cdata["keys"]
                c_vecs = cdata["vectors"].astype(np.float32)
                for k_item, v_item in zip(c_keys, c_vecs):
                    ks = str(k_item)
                    cached_map[ks] = v_item
                    parts = ks.rsplit("|", 2)
                    if len(parts) == 3:
                        sig = f"{Path(parts[0]).name}|{parts[1]}|{parts[2]}"
                        if sig in cached_by_sig:
                            ambiguous_sigs.add(sig)
                        else:
                            cached_by_sig[sig] = v_item
        except Exception:
            cached_map = {}
            cached_by_sig = {}
            ambiguous_sigs = set()

    cat_items = []
    to_encode = []
    reused_count = 0
    for cat, plist in sorted(by_cat.items()):
        keyed = []
        for p in plist:
            try:
                ck = _cache_key_for_path(p)
            except Exception:
                continue
            keyed.append((p, ck))
            if ck in cached_map:
                reused_count += 1
            else:
                parts = ck.rsplit("|", 2)
                sig = f"{p.name}|{parts[1]}|{parts[2]}" if len(parts) == 3 else ""
                if sig and sig not in ambiguous_sigs and sig in cached_by_sig:
                    cached_map[ck] = cached_by_sig[sig]
                    reused_count += 1
                else:
                    to_encode.append((p, ck))
        if keyed:
            cat_items.append((cat, keyed))

    print(f"[CACHE] 复用缓存 {reused_count} 张 · 仅新编码 {len(to_encode)} 张", file=sys.stderr, flush=True)
    if to_encode:
        model, processor, device, dtype = load_model(model_id, local_only=True)
        enc_paths = [x[0] for x in to_encode]
        grand_total = len(enc_paths)
        batch_size = max(1, int(getattr(args, "batch_size", 24) or 24))
        workers = max(1, int(getattr(args, "workers", 6) or 6))
        new_embs = encode_images(enc_paths, model, processor, device, dtype, batch_size=batch_size, workers=workers, progress_offset=0, progress_total=grand_total)
        for (_, ck), vec in zip(to_encode, new_embs):
            if vec is not None:
                cached_map[ck] = vec.astype(np.float32)

    learn_mode = getattr(args, "mode", "overwrite") or "overwrite"
    existing_proto_by_cat = {}
    if learn_mode == "incremental" and proto_file.exists():
        try:
            pdata = np.load(proto_file, allow_pickle=False)
            vec_key = "vectors" if "vectors" in pdata.files else ("vecs" if "vecs" in pdata.files else None)
            cat_key = "categories" if "categories" in pdata.files else ("cats" if "cats" in pdata.files else None)
            if vec_key is not None and cat_key is not None:
                p_vecs = pdata[vec_key].astype(np.float32)
                p_cats = [str(c) for c in pdata[cat_key]]
                for pc, pv in zip(p_cats, p_vecs):
                    existing_proto_by_cat.setdefault(pc, []).append(pv)
        except Exception:
            existing_proto_by_cat = {}

    # 仅保留本次仍存在的样本键，避免缓存无限膨胀
    all_vecs = []
    all_cats = []
    learned_cat_names = set()
    total_imgs = 0
    kept_keys = []
    kept_vecs = []
    seen_keys = set()
    expected_dim = None
    for cat, keyed in cat_items:
        embs_list = []
        for _, ck in keyed:
            v = cached_map.get(ck)
            if v is not None:
                embs_list.append(v)
                if ck not in seen_keys:
                    seen_keys.add(ck)
                    kept_keys.append(ck)
                    kept_vecs.append(v)
        if not embs_list:
            continue
        embs = np.stack(embs_list, axis=0).astype(np.float32)
        expected_dim = embs.shape[1]
        total_imgs += len(embs_list)
        if learn_mode == "incremental" and cat in existing_proto_by_cat:
            old_list = [ov for ov in existing_proto_by_cat[cat] if ov.shape == (expected_dim,)]
            if old_list:
                embs = np.concatenate([np.stack(old_list, axis=0).astype(np.float32), embs], axis=0)
        k = 3 if embs.shape[0] >= 60 else (2 if embs.shape[0] >= 20 else 1)
        centers = kmeans_subcentroids(embs, k=k)
        for c in centers:
            all_vecs.append(c)
            all_cats.append(cat)
        learned_cat_names.add(cat)

    preserved_classes = 0
    if learn_mode == "incremental" and existing_proto_by_cat:
        for old_cat, old_vecs in sorted(existing_proto_by_cat.items()):
            if old_cat in learned_cat_names:
                continue
            valid_old = [ov for ov in old_vecs if expected_dim is None or ov.shape == (expected_dim,)]
            if not valid_old:
                continue
            for ov in valid_old[:3]:
                all_vecs.append(ov)
                all_cats.append(old_cat)
            preserved_classes += 1

    if kept_keys:
        try:
            tmp_cache = cache_file.with_name(cache_file.stem + ".tmp.npz")
            np.savez_compressed(
                tmp_cache,
                keys=np.asarray(kept_keys, dtype=str),
                vectors=np.stack(kept_vecs, axis=0).astype(np.float16),
                model=np.asarray(model_id, dtype=str),
            )
            os.replace(tmp_cache, cache_file)
        except Exception:
            pass

    if not all_vecs:
        print(json.dumps({"ok": False, "classes": 0, "totalPrototypes": 0, "totalImages": 0, "message": "所选参考目录内没有可解码的有效图片"}, ensure_ascii=False))
        return

    tmp_proto = proto_file.with_name(proto_file.stem + ".tmp.npz")
    np.savez_compressed(
        tmp_proto,
        vectors=np.stack(all_vecs, axis=0).astype(np.float16),
        categories=np.asarray(all_cats, dtype=str),
        model=np.asarray(model_id, dtype=str),
    )
    os.replace(tmp_proto, proto_file)
    encoded_count = len(to_encode)
    total_classes = len(set(all_cats))
    mode_label = "增量融合" if learn_mode == "incremental" else "覆盖式"
    preserve_note = f"，保留已移走老分类 {preserved_classes} 类" if preserved_classes > 0 else ""
    print(json.dumps({
        "ok": True,
        "classes": total_classes,
        "totalPrototypes": len(all_vecs),
        "totalImages": total_imgs,
        "message": f"已完成 {model_id.split('/')[-1]} {mode_label}学习：{total_classes} 类 / {len(all_vecs)} 原型（本次 {total_imgs} 张，复用缓存 {reused_count} 张，新编码 {encoded_count} 张{preserve_note}）",
    }, ensure_ascii=False))


def main():
    ap = argparse.ArgumentParser()
    sub = ap.add_subparsers(dest="cmd", required=True)
    p_scan = sub.add_parser("scan")
    p_scan.add_argument("--target", required=True)
    p_scan.add_argument("--rules", default="")
    p_scan.add_argument("--model", default=DEFAULT_MODEL_ID)
    p_scan.add_argument("--mode", default="hybrid")
    p_scan.add_argument("--conf-sim", type=float, default=0.80)
    p_scan.add_argument("--conf-margin", type=float, default=0.045)
    p_scan.add_argument("--batch-size", type=int, default=24)
    p_scan.add_argument("--workers", type=int, default=6)
    p_scan.add_argument("--checkpoint", default="")
    p_learn = sub.add_parser("learn")
    p_learn.add_argument("--source", required=True)
    p_learn.add_argument("--model", default=DEFAULT_MODEL_ID)
    p_learn.add_argument("--mode", choices=["overwrite", "incremental"], default="overwrite")
    p_learn.add_argument("--batch-size", type=int, default=24)
    p_learn.add_argument("--workers", type=int, default=6)
    p_dl = sub.add_parser("download")
    p_dl.add_argument("--model", default=DEFAULT_MODEL_ID)
    args = ap.parse_args()
    if args.cmd == "scan":
        cmd_scan(args)
    elif args.cmd == "learn":
        cmd_learn(args)
    elif args.cmd == "download":
        cmd_download(args)


if __name__ == "__main__":
    main()
"""#
    }
}
