import Foundation
import AVFoundation
import CoreGraphics
import CryptoKit
import ImageIO
import Vision
import Darwin

// MARK: - Public Models

public enum DuplicateScanMode: String, CaseIterable, Sendable {
    case exactFiles = "exact"
    case similarImages = "similarImages"
    case duplicateFolders = "duplicateFolders"
    case similarVideos = "similarVideos"
    case similarAudio = "similarAudio"

    public var displayTitle: String {
        switch self {
        case .exactFiles: return L("精确重复文件", "Exact Duplicates")
        case .similarImages: return L("相似图片 (M 芯片 ANE)", "Similar Images (ANE)")
        case .duplicateFolders: return L("重复文件夹", "Duplicate Folders")
        case .similarVideos: return L("相似视频 (Metal SSIM)", "Similar Videos (Metal SSIM)")
        case .similarAudio: return L("相似音频", "Similar Audio")
        }
    }

    public var shortDescription: String {
        switch self {
        case .exactFiles: return L("体积 → 首尾 64KB 采样 → 1MB 流式 SHA-256 逐字节精确查重", "Size → 64KB edge sampling → 1MB streaming SHA-256 byte-exact check")
        case .similarImages: return L("Apple 神经引擎 Vision FeaturePrint + 64位 dHash 感知哈希混合查重（支持缩放/重压缩/裁剪/转格式）", "Apple Neural Engine Vision FeaturePrint + 64-bit dHash hybrid matching (resize/recompress/crop tolerant)")
        case .duplicateFolders: return L("自底向上 Merkle 目录内容指纹（自动屏蔽已被父目录覆盖的子文件夹）", "Bottom-up Merkle folder fingerprint (auto-suppresses redundant subfolders)")
        case .similarVideos: return L("时长分桶 + 关键帧初筛 + 零拷贝 Metal GPU SSIM 逐帧结构相似度校验", "Duration bucketing + keyframe filter + zero-copy Metal GPU SSIM check")
        case .similarAudio: return L("精确哈希 + 音频时长与规范化标题/艺术家元数据匹配（支持 MP3/FLAC/M4A 跨格式）", "Exact hash + duration & normalized title/artist matching (MP3/FLAC/M4A)")
        }
    }
}

public enum SimilarImageAlgorithm: String, CaseIterable, Sendable {
    case neuralAndPerceptual = "ane"
    case perceptualFast = "dhash"

    public var displayTitle: String {
        switch self {
        case .neuralAndPerceptual: return L("M 芯片神经网络 + 感知哈希（最精准）", "Apple Silicon ANE + Perceptual Hash (Most Accurate)")
        case .perceptualFast: return L("极速感知哈希 dHash/aHash（万图秒扫）", "Fast Perceptual Hash dHash/aHash (Ultra Fast)")
        }
    }
}

public struct DuplicateScanConfig: Sendable {
    public var roots: [URL]
    /// 扫描时要跳过的忽略目录列表
    public var excludedRoots: [URL]
    public var mode: DuplicateScanMode
    /// 相似度阈值 [0.60, 0.99]，用于相似图片与相似视频模式
    public var similarityThreshold: Double
    public var imageAlgorithm: SimilarImageAlgorithm
    public var minimumFileSize: Int64
    public var ignoreHiddenFiles: Bool
    public var ignoreSystemJunk: Bool
    /// 允许的扩展名白名单（小写无点号；为空表示该模式默认范围）
    public var allowedExtensions: Set<String>
    /// 是否绕过 DiskAnalysisScanCache 强制重新遍历磁盘（手动重扫时置 true）
    public var bypassScanCache: Bool

    public init(
        roots: [URL],
        excludedRoots: [URL] = [],
        mode: DuplicateScanMode = .exactFiles,
        similarityThreshold: Double = 0.86,
        imageAlgorithm: SimilarImageAlgorithm = .neuralAndPerceptual,
        minimumFileSize: Int64 = 1,
        ignoreHiddenFiles: Bool? = nil,
        ignoreSystemJunk: Bool = true,
        allowedExtensions: Set<String> = [],
        bypassScanCache: Bool = false
    ) {
        self.roots = roots
        self.excludedRoots = excludedRoots
        self.mode = mode
        self.similarityThreshold = max(0.60, min(0.99, similarityThreshold))
        self.imageAlgorithm = imageAlgorithm
        self.minimumFileSize = max(0, minimumFileSize)
        self.ignoreHiddenFiles = ignoreHiddenFiles ?? (mode != .duplicateFolders)
        self.ignoreSystemJunk = ignoreSystemJunk
        self.allowedExtensions = allowedExtensions
        self.bypassScanCache = bypassScanCache
    }
}

public struct DuplicateCandidateItem: Identifiable, Sendable, Hashable {
    public let id: String
    public let url: URL
    public let isDirectory: Bool
    public let fileSize: Int64
    public let creationDate: Date?
    public let modificationDate: Date?
    public let pixelWidth: Int?
    public let pixelHeight: Int?
    public let durationSeconds: Double?
    public let bitrateKbps: Int?
    public let fileCountInFolder: Int?
    /// 相对于本组主文件（items[0]）的精确相似度 [0.0, 1.0]；主文件或精确重复为 1.0
    public let similarityToMaster: Double?
    public let extraSummary: String?

    public init(
        url: URL,
        isDirectory: Bool = false,
        fileSize: Int64,
        creationDate: Date? = nil,
        modificationDate: Date? = nil,
        pixelWidth: Int? = nil,
        pixelHeight: Int? = nil,
        durationSeconds: Double? = nil,
        bitrateKbps: Int? = nil,
        fileCountInFolder: Int? = nil,
        similarityToMaster: Double? = nil,
        extraSummary: String? = nil
    ) {
        let std = url.standardizedFileURL
        self.id = std.path
        self.url = std
        self.isDirectory = isDirectory
        self.fileSize = fileSize
        self.creationDate = creationDate
        self.modificationDate = modificationDate
        self.pixelWidth = pixelWidth
        self.pixelHeight = pixelHeight
        self.durationSeconds = durationSeconds
        self.bitrateKbps = bitrateKbps
        self.fileCountInFolder = fileCountInFolder
        self.similarityToMaster = similarityToMaster.map { max(0.0, min(1.0, $0)) }
        self.extraSummary = extraSummary
    }

    public var pixelArea: Int64 {
        guard let w = pixelWidth, let h = pixelHeight, w > 0, h > 0 else { return 0 }
        return Int64(w) * Int64(h)
    }

    public var pathDepth: Int {
        url.pathComponents.count
    }

    public var resolutionText: String? {
        guard let w = pixelWidth, let h = pixelHeight, w > 0, h > 0 else { return nil }
        return "\(w) × \(h)"
    }

    public var mediaBadgeText: String {
        var parts: [String] = []
        if isDirectory, let cnt = fileCountInFolder {
            parts.append(L("\(cnt) 项", "\(cnt) items"))
        }
        if let res = resolutionText {
            parts.append(res)
        }
        if let dur = durationSeconds, dur > 0 {
            let mins = Int(dur) / 60
            let secs = Int(dur) % 60
            parts.append(String(format: "%d:%02d", mins, secs))
        }
        if let kbps = bitrateKbps, kbps > 0 {
            parts.append("\(kbps) kbps")
        }
        if let extra = extraSummary, !extra.isEmpty {
            parts.append(extra)
        }
        return parts.joined(separator: " · ")
    }
}

public struct SmartDuplicateGroup: Identifiable, Sendable {
    public let id: String
    public let mode: DuplicateScanMode
    /// 组内平均相似度 [0.0, 1.0]；精确重复固定为 1.0
    public let similarity: Double
    public let matchReason: String
    public let items: [DuplicateCandidateItem]

    public init(
        id: String,
        mode: DuplicateScanMode,
        similarity: Double,
        matchReason: String,
        items: [DuplicateCandidateItem]
    ) {
        self.id = id
        self.mode = mode
        self.similarity = max(0.0, min(1.0, similarity))
        self.matchReason = matchReason
        self.items = items
    }

    /// 组内总占用字节
    public var totalBytes: Int64 {
        items.reduce(0) { $0 + $1.fileSize }
    }

    /// 保留体积最大的一份（或主文件）后预计可释放空间
    public var reclaimableBytes: Int64 {
        guard items.count > 1 else { return 0 }
        let sorted = items.map(\.fileSize).sorted(by: >)
        return sorted.dropFirst().reduce(0, +)
    }

    public var similarityPercentText: String {
        if similarity >= 0.9999 { return "100%" }
        return String(format: "%.1f%%", similarity * 100.0)
    }
}

public struct DuplicateScanProgress: Sendable {
    public let stage: String
    public let scannedCount: Int
    public let totalCount: Int
    public let detail: String

    public var fraction: Double {
        guard totalCount > 0 else { return 0 }
        return max(0, min(1, Double(scannedCount) / Double(totalCount)))
    }
}

public struct DuplicateScanReport: Sendable {
    public let mode: DuplicateScanMode
    public let groups: [SmartDuplicateGroup]
    public let totalScannedFiles: Int
    public let skippedCloudDatalessCount: Int
    public let elapsedSeconds: Double
    public let wasCancelled: Bool
    /// 本次扫描使用的相似度基准阈值（相似图片/视频模式支持扫描后向上实时收紧筛选而无需重扫）
    public let scannedThreshold: Double

    public init(
        mode: DuplicateScanMode,
        groups: [SmartDuplicateGroup],
        totalScannedFiles: Int,
        skippedCloudDatalessCount: Int,
        elapsedSeconds: Double,
        wasCancelled: Bool,
        scannedThreshold: Double = 0.0
    ) {
        self.mode = mode
        self.groups = groups
        self.totalScannedFiles = totalScannedFiles
        self.skippedCloudDatalessCount = skippedCloudDatalessCount
        self.elapsedSeconds = elapsedSeconds
        self.wasCancelled = wasCancelled
        self.scannedThreshold = scannedThreshold
    }

    public var totalDuplicateItems: Int {
        groups.reduce(0) { $0 + $1.items.count }
    }

    public var totalReclaimableBytes: Int64 {
        groups.reduce(0) { $0 + $1.reclaimableBytes }
    }
}

// MARK: - Selection Assistant (Smart Rule Engine)

public enum DuplicateSelectionRule: Sendable, Equatable {
    case keepHighestQuality
    case keepLargest
    case keepSmallest
    case keepNewest
    case keepOldest
    case keepShortestPath
    case keepLongestPath
    case preferFolder(String)
    case markFolder(String)

    public var displayTitle: String {
        switch self {
        case .keepHighestQuality: return L("每组保留最高画质/最大分辨率（推荐）", "Keep Highest Quality / Resolution (Recommended)")
        case .keepLargest: return L("每组保留体积最大", "Keep Largest per Group")
        case .keepSmallest: return L("每组保留体积最小", "Keep Smallest per Group")
        case .keepNewest: return L("每组保留最新修改", "Keep Newest Modified per Group")
        case .keepOldest: return L("每组保留最早修改", "Keep Oldest Modified per Group")
        case .keepShortestPath: return L("每组保留路径最短 / 层级最浅", "Keep Shortest / Shallowest Path")
        case .keepLongestPath: return L("每组保留路径最深", "Keep Longest / Deepest Path")
        case .preferFolder(let p): return L("优先保留目录内：\(URL(fileURLWithPath: p).lastPathComponent)", "Prefer Keeping Folder: \(URL(fileURLWithPath: p).lastPathComponent)")
        case .markFolder(let p): return L("优先勾选目录内：\(URL(fileURLWithPath: p).lastPathComponent)", "Prefer Selecting Folder: \(URL(fileURLWithPath: p).lastPathComponent)")
        }
    }
}

public enum DuplicateSelectionAssistant {
    /// 在阈值滑块或筛选变化后强制修复「每组至少保留 1 项」硬性不变量：
    /// 若某组内所有剩余项均处于勾选状态，自动取消勾选该组主项（items[0]）。
    public static func enforceKeepAtLeastOnePerGroup(
        groups: [SmartDuplicateGroup],
        markedIDs: Set<String>
    ) -> (markedIDs: Set<String>, autoUnmarkedCount: Int) {
        var updated = markedIDs
        var autoUnmarked = 0
        for group in groups {
            guard let master = group.items.first, !group.items.isEmpty else { continue }
            if group.items.allSatisfy({ updated.contains($0.id) }) {
                if updated.remove(master.id) != nil {
                    autoUnmarked += 1
                }
            }
        }
        return (updated, autoUnmarked)
    }

    /// 根据所选规则自动计算「待处理/待删除」的 item ID 集合。
    /// 硬性安全不变量：每组永远至少保留 1 份主文件（绝不把整组全选清空）。
    public static func computeMarkedIDs(
        groups: [SmartDuplicateGroup],
        rule: DuplicateSelectionRule
    ) -> Set<String> {
        var marked = Set<String>()
        for group in groups where group.items.count > 1 {
            let keeperIDs: Set<String>
            switch rule {
            case .preferFolder(let folderPath):
                let norm = normalizedPrefix(folderPath)
                let inFolder = group.items.filter { isInside($0.url.path, prefix: norm) }
                if !inFolder.isEmpty && inFolder.count < group.items.count {
                    keeperIDs = Set(inFolder.map(\.id))
                } else {
                    keeperIDs = [pickSingleKeeper(in: group.items, rule: .keepHighestQuality).id]
                }
            case .markFolder(let folderPath):
                let norm = normalizedPrefix(folderPath)
                let outside = group.items.filter { !isInside($0.url.path, prefix: norm) }
                if !outside.isEmpty {
                    keeperIDs = Set(outside.map(\.id))
                } else {
                    // 整组都在目标目录内：仍保留 1 份最高画质，绝不全删
                    keeperIDs = [pickSingleKeeper(in: group.items, rule: .keepHighestQuality).id]
                }
            default:
                keeperIDs = [pickSingleKeeper(in: group.items, rule: rule).id]
            }
            for item in group.items where !keeperIDs.contains(item.id) {
                marked.insert(item.id)
            }
        }
        return marked
    }

    private static func pickSingleKeeper(
        in items: [DuplicateCandidateItem],
        rule: DuplicateSelectionRule
    ) -> DuplicateCandidateItem {
        let sorted: [DuplicateCandidateItem]
        switch rule {
        case .keepHighestQuality:
            sorted = items.sorted { a, b in
                if a.pixelArea != b.pixelArea { return a.pixelArea > b.pixelArea }
                if (a.bitrateKbps ?? 0) != (b.bitrateKbps ?? 0) { return (a.bitrateKbps ?? 0) > (b.bitrateKbps ?? 0) }
                if a.fileSize != b.fileSize { return a.fileSize > b.fileSize }
                if a.pathDepth != b.pathDepth { return a.pathDepth < b.pathDepth }
                return a.url.path < b.url.path
            }
        case .keepLargest:
            sorted = items.sorted { a, b in
                if a.fileSize != b.fileSize { return a.fileSize > b.fileSize }
                return a.url.path < b.url.path
            }
        case .keepSmallest:
            sorted = items.sorted { a, b in
                if a.fileSize != b.fileSize { return a.fileSize < b.fileSize }
                return a.url.path < b.url.path
            }
        case .keepNewest:
            sorted = items.sorted { a, b in
                let da = a.modificationDate ?? .distantPast
                let db = b.modificationDate ?? .distantPast
                if da != db { return da > db }
                return a.url.path < b.url.path
            }
        case .keepOldest:
            sorted = items.sorted { a, b in
                let da = a.modificationDate ?? .distantFuture
                let db = b.modificationDate ?? .distantFuture
                if da != db { return da < db }
                return a.url.path < b.url.path
            }
        case .keepShortestPath:
            sorted = items.sorted { a, b in
                if a.pathDepth != b.pathDepth { return a.pathDepth < b.pathDepth }
                if a.url.path.count != b.url.path.count { return a.url.path.count < b.url.path.count }
                return a.url.path < b.url.path
            }
        case .keepLongestPath:
            sorted = items.sorted { a, b in
                if a.pathDepth != b.pathDepth { return a.pathDepth > b.pathDepth }
                if a.url.path.count != b.url.path.count { return a.url.path.count > b.url.path.count }
                return a.url.path < b.url.path
            }
        case .preferFolder, .markFolder:
            sorted = items
        }
        return sorted[0]
    }

    private static func canonicalPath(_ path: String) -> String {
        URL(fileURLWithPath: path).resolvingSymlinksInPath().standardizedFileURL.path
    }

    private static func isCaseSensitiveVolume(at path: String) -> Bool {
        let url = URL(fileURLWithPath: path).resolvingSymlinksInPath()
        if let vals = try? url.resourceValues(forKeys: [.volumeSupportsCaseSensitiveNamesKey]),
           let sensitive = vals.volumeSupportsCaseSensitiveNames {
            return sensitive
        }
        return false
    }

    private static func normalizedPrefix(_ path: String) -> String {
        let std = canonicalPath(path)
        return std.hasSuffix("/") ? std : std + "/"
    }

    private static func isInside(_ path: String, prefix: String) -> Bool {
        let std = canonicalPath(path)
        if isCaseSensitiveVolume(at: prefix) {
            return std.hasPrefix(prefix) || (std + "/") == prefix
        }
        let lowerStd = std.lowercased()
        let lowerPrefix = prefix.lowercased()
        return lowerStd.hasPrefix(lowerPrefix) || (lowerStd + "/") == lowerPrefix
    }
}

// MARK: - Safe Batch Actions (Trash / Move / APFS Clonefile Dedup)

public struct DuplicateBatchActionResult: Sendable {
    public let processedCount: Int
    public let skippedCount: Int
    public let reclaimedBytes: Int64
    public let processedIDs: Set<String>
    public let errors: [String]

    public init(
        processedCount: Int,
        skippedCount: Int,
        reclaimedBytes: Int64,
        processedIDs: Set<String> = [],
        errors: [String]
    ) {
        self.processedCount = processedCount
        self.skippedCount = skippedCount
        self.reclaimedBytes = reclaimedBytes
        self.processedIDs = processedIDs
        self.errors = errors
    }
}

public enum DuplicateBatchActionExecutor {
    /// 安全移入废纸篓（单条容错并完整接入 FileOperationQueue ⌘Z 撤销栈，绝不因中途失败丢失已删项撤销记录）
    public static func trashMarked(items: [DuplicateCandidateItem]) throws -> DuplicateBatchActionResult {
        let urls = items.map(\.url)
        let outcome = FileOperationQueue.shared.trashItemsBestEffort(urls)
        let trashedPathSet = Set(outcome.trashedOriginals.map { $0.standardizedFileURL.path })
        var processedIDs = Set<String>()
        var reclaimed: Int64 = 0
        for item in items where trashedPathSet.contains(item.url.standardizedFileURL.path) {
            processedIDs.insert(item.id)
            reclaimed += item.fileSize
        }
        return DuplicateBatchActionResult(
            processedCount: processedIDs.count,
            skippedCount: max(0, items.count - processedIDs.count),
            reclaimedBytes: reclaimed,
            processedIDs: processedIDs,
            errors: outcome.errors
        )
    }

    /// 移动勾选的重复项到指定归档目录（完整支持 ⌘Z 撤销，按实际移出项统计）
    public static func moveMarked(items: [DuplicateCandidateItem], to destinationDir: URL) async throws -> DuplicateBatchActionResult {
        let urls = items.map(\.url)
        let (moved, _) = try await FileOperationQueue.shared.transferAsync(urls: urls, to: destinationDir, move: true)
        let fm = FileManager.default
        var processedIDs = Set<String>()
        var reclaimed: Int64 = 0
        for item in items {
            if !fm.fileExists(atPath: item.url.path) {
                processedIDs.insert(item.id)
                reclaimed += item.fileSize
            }
        }
        let finalCount = max(processedIDs.count, min(moved, items.count))
        return DuplicateBatchActionResult(
            processedCount: finalCount,
            skippedCount: max(0, items.count - finalCount),
            reclaimedBytes: reclaimed,
            processedIDs: processedIDs,
            errors: []
        )
    }

    /// APFS 写时复制克隆去重（仅对精确重复文件组有效）：
    /// 1) 拒绝同 inode / 硬链接（st_nlink > 1）/ 不可变标志（UF_IMMUTABLE|SF_IMMUTABLE）；
    /// 2) 克隆后通过 `copyfile(COPYFILE_METADATA | COPYFILE_NOFOLLOW)` 保留目标原有的 xattr/macOS 系统颜色标签/权限/时间戳；
    /// 3) 校验 Master 克隆期间未被修改，`renamex_np(RENAME_SWAP)` 后校验旧 inode 仍与校验快照一致，若遭遇 TOCTOU 并发修改则立即二次 SWAP 回滚。
    public static func apfsCloneDedup(
        groups: [SmartDuplicateGroup],
        markedIDs: Set<String>
    ) -> DuplicateBatchActionResult {
        var processed = 0
        var skipped = 0
        var reclaimed: Int64 = 0
        var processedIDs = Set<String>()
        var errors: [String] = []
        let fm = FileManager.default
        let immutableMask = UInt32(UF_IMMUTABLE) | UInt32(SF_IMMUTABLE)

        for group in groups where group.mode == .exactFiles && group.items.count > 1 {
            let unmarked = group.items.filter { !markedIDs.contains($0.id) && !$0.isDirectory }
            let targets = group.items.filter { markedIDs.contains($0.id) && !$0.isDirectory }
            guard let master = unmarked.first, !targets.isEmpty else {
                skipped += targets.count
                continue
            }
            guard !CloudGuard.isDatalessOrSymlinkTargetDataless(master.url) else {
                skipped += targets.count
                continue
            }
            var masterSt = stat()
            guard lstat(master.url.path, &masterSt) == 0, (masterSt.st_mode & S_IFMT) == S_IFREG else {
                skipped += targets.count
                continue
            }
            guard let masterSHA = try? HashEngine.sha256Stream(url: master.url) else {
                skipped += targets.count
                continue
            }
            let masterVol = try? master.url.resourceValues(forKeys: [.volumeIdentifierKey]).volumeIdentifier as? NSObject

            for dup in targets {
                if CloudGuard.isDatalessOrSymlinkTargetDataless(dup.url) {
                    skipped += 1
                    continue
                }
                let dupVol = try? dup.url.resourceValues(forKeys: [.volumeIdentifierKey]).volumeIdentifier as? NSObject
                guard let mVol = masterVol, let dVol = dupVol, mVol == dVol else {
                    skipped += 1
                    errors.append(L("跳过跨卷文件：\(dup.url.lastPathComponent)", "Skipped cross-volume file: \(dup.url.lastPathComponent)"))
                    continue
                }
                var dupSt = stat()
                guard lstat(dup.url.path, &dupSt) == 0, (dupSt.st_mode & S_IFMT) == S_IFREG else {
                    skipped += 1
                    continue
                }
                if dupSt.st_dev == masterSt.st_dev && dupSt.st_ino == masterSt.st_ino {
                    skipped += 1
                    errors.append(L("跳过同一物理文件（同 inode）：\(dup.url.lastPathComponent)", "Skipped same physical file (same inode): \(dup.url.lastPathComponent)"))
                    continue
                }
                if dupSt.st_nlink > 1 {
                    skipped += 1
                    errors.append(L("跳过硬链接文件（保护多路径引用）：\(dup.url.lastPathComponent)", "Skipped hard-linked file (preserving multi-path references): \(dup.url.lastPathComponent)"))
                    continue
                }
                if (dupSt.st_flags & immutableMask) != 0 {
                    skipped += 1
                    errors.append(L("跳过已锁定/不可变文件：\(dup.url.lastPathComponent)", "Skipped locked/immutable file: \(dup.url.lastPathComponent)"))
                    continue
                }
                // TOCTOU 二次 SHA-256 校验，确保替换瞬间内容仍 100% 一致
                guard let dupSHA = try? HashEngine.sha256Stream(url: dup.url), dupSHA == masterSHA else {
                    skipped += 1
                    errors.append(L("内容已变更，跳过克隆：\(dup.url.lastPathComponent)", "Content changed, skipped clone: \(dup.url.lastPathComponent)"))
                    continue
                }

                let parentDir = dup.url.deletingLastPathComponent()
                let tempURL = parentDir.appendingPathComponent(".prism_clone_\(UUID().uuidString)")
                let cloneRC = clonefile(master.url.path, tempURL.path, UInt32(CLONE_NOFOLLOW))
                if cloneRC != 0 {
                    try? fm.removeItem(at: tempURL)
                    skipped += 1
                    errors.append(L("当前卷不支持 APFS clonefile：\(dup.url.lastPathComponent)", "Volume does not support APFS clonefile: \(dup.url.lastPathComponent)"))
                    continue
                }
                // 校验 Master 在 clonefile 期间未被并发改写
                var masterStPost = stat()
                let masterUnchanged = lstat(master.url.path, &masterStPost) == 0
                    && masterStPost.st_dev == masterSt.st_dev
                    && masterStPost.st_ino == masterSt.st_ino
                    && masterStPost.st_size == masterSt.st_size
                    && masterStPost.st_mtimespec.tv_sec == masterSt.st_mtimespec.tv_sec
                    && masterStPost.st_mtimespec.tv_nsec == masterSt.st_mtimespec.tv_nsec
                if !masterUnchanged {
                    try? fm.removeItem(at: tempURL)
                    skipped += 1
                    errors.append(L("主文件在克隆期间被修改，已中止：\(dup.url.lastPathComponent)", "Master file modified during clone, aborted: \(dup.url.lastPathComponent)"))
                    continue
                }
                // 复制 dup 原有元数据（xattr / macOS 系统颜色标签 / 权限 / mtime），检查返回值绝不静默丢属性
                let metaRC = copyfile(dup.url.path, tempURL.path, nil, copyfile_flags_t(COPYFILE_METADATA | COPYFILE_NOFOLLOW))
                if metaRC != 0 {
                    try? fm.removeItem(at: tempURL)
                    skipped += 1
                    errors.append(L("复制原文件元数据失败，已中止克隆：\(dup.url.lastPathComponent)", "Failed to copy original metadata, clone aborted: \(dup.url.lastPathComponent)"))
                    continue
                }
                var times = [dupSt.st_atimespec, dupSt.st_mtimespec]
                _ = utimensat(AT_FDCWD, tempURL.path, &times, AT_SYMLINK_NOFOLLOW)

                let swapRC = renamex_np(tempURL.path, dup.url.path, UInt32(RENAME_SWAP))
                if swapRC == 0 {
                    // 校验换出的旧文件（此时在 tempURL）是否与校验时的快照一致；若并发被改写则立即回滚
                    var swappedOldSt = stat()
                    let oldUnchanged = lstat(tempURL.path, &swappedOldSt) == 0
                        && swappedOldSt.st_dev == dupSt.st_dev
                        && swappedOldSt.st_ino == dupSt.st_ino
                        && swappedOldSt.st_size == dupSt.st_size
                        && swappedOldSt.st_mtimespec.tv_sec == dupSt.st_mtimespec.tv_sec
                        && swappedOldSt.st_mtimespec.tv_nsec == dupSt.st_mtimespec.tv_nsec
                    if !oldUnchanged {
                        let rbRC = renamex_np(tempURL.path, dup.url.path, UInt32(RENAME_SWAP))
                        if rbRC == 0 {
                            try? fm.removeItem(at: tempURL)
                            skipped += 1
                            errors.append(L("目标文件在原子交换瞬间被外部修改，已自动回滚：\(dup.url.lastPathComponent)", "Target modified externally during atomic swap, rolled back: \(dup.url.lastPathComponent)"))
                        } else {
                            // 回滚交换失败：严禁删除 tempURL（它正是被外部修改过的用户原件），保留路径供手工恢复
                            skipped += 1
                            errors.append(L("目标文件在原子交换瞬间被外部修改且自动回滚失败，原文件已保留在：\(tempURL.path)", "Target modified externally during atomic swap and rollback failed; original preserved at: \(tempURL.path)"))
                        }
                        continue
                    }
                    // tempURL 现在指向确认未变的旧副本，安全删除释放磁盘块
                    try? fm.removeItem(at: tempURL)
                    processed += 1
                    reclaimed += dup.fileSize
                    processedIDs.insert(dup.id)
                } else {
                    try? fm.removeItem(at: tempURL)
                    skipped += 1
                    errors.append(L("原子替换失败：\(dup.url.lastPathComponent)", "Atomic replace failed: \(dup.url.lastPathComponent)"))
                }
            }
        }
        return DuplicateBatchActionResult(
            processedCount: processed,
            skippedCount: skipped,
            reclaimedBytes: reclaimed,
            processedIDs: processedIDs,
            errors: errors
        )
    }

    /// 用每组未勾选的「胜出保留项」安全取代已勾选的旧副本：
    /// 旧副本先安全移入系统废纸篓，再将胜出项通过 APFS clonefile（同卷零额外空间）或 copyfile 放入目标目录，全程支持 ⌘Z 一键回滚。
    public static func replaceMarkedWithKeepers(
        groups: [SmartDuplicateGroup],
        markedIDs: Set<String>,
        trashHandler: ((URL) throws -> URL?)? = nil
    ) -> DuplicateBatchActionResult {
        let fm = FileManager.default
        var processed = 0
        var skipped = 0
        var reclaimed: Int64 = 0
        var processedIDs = Set<String>()
        var errors: [String] = []
        var undoPairs: [(placedCopy: URL?, trashedOriginal: URL, originalLocation: URL)] = []

        let performTrash: (URL) throws -> URL? = trashHandler ?? { url in
            var resultingTrash: NSURL?
            try fm.trashItem(at: url, resultingItemURL: &resultingTrash)
            return resultingTrash as URL?
        }

        for group in groups {
            guard let master = group.items.first(where: { !markedIDs.contains($0.id) && !$0.isDirectory }) else {
                continue
            }
            if CloudGuard.isDatalessOrSymlinkTargetDataless(master.url) {
                let count = group.items.filter { markedIDs.contains($0.id) }.count
                skipped += count
                if count > 0 { errors.append(L("保留主文件为仅云端占位，已跳过该组：\(master.url.lastPathComponent)", "Master file is cloud-only placeholder, skipped group: \(master.url.lastPathComponent)")) }
                continue
            }
            var masterSt = stat()
            guard lstat(master.url.path, &masterSt) == 0,
                  (masterSt.st_mode & S_IFMT) == S_IFREG else {
                skipped += group.items.filter { markedIDs.contains($0.id) }.count
                continue
            }

            for dup in group.items where markedIDs.contains(dup.id) {
                guard !dup.isDirectory else { skipped += 1; continue }
                guard !CloudGuard.isDatalessOrSymlinkTargetDataless(dup.url) else {
                    skipped += 1
                    errors.append(L("跳过仅云端占位文件：\(dup.url.lastPathComponent)", "Skipped cloud-only placeholder: \(dup.url.lastPathComponent)"))
                    continue
                }
                var dupSt = stat()
                guard lstat(dup.url.path, &dupSt) == 0,
                      (dupSt.st_mode & S_IFMT) == S_IFREG else {
                    skipped += 1
                    continue
                }
                if dupSt.st_dev == masterSt.st_dev && dupSt.st_ino == masterSt.st_ino {
                    skipped += 1
                    continue
                }
                if dupSt.st_nlink > 1 {
                    skipped += 1
                    errors.append(L("目标文件存在外部硬链接，为防破坏硬链拓扑已跳过：\(dup.url.lastPathComponent)", "Target has external hard links, skipped to preserve topology: \(dup.url.lastPathComponent)"))
                    continue
                }
                if (dupSt.st_flags & (UInt32(UF_IMMUTABLE) | UInt32(SF_IMMUTABLE))) != 0 {
                    skipped += 1
                    errors.append(L("目标文件已锁定，无法取代：\(dup.url.lastPathComponent)", "Target file is locked and cannot be replaced: \(dup.url.lastPathComponent)"))
                    continue
                }

                let targetDir = dup.url.deletingLastPathComponent()
                let dupStem = dup.url.deletingPathExtension().lastPathComponent
                let masterExt = master.url.pathExtension
                let desiredName = masterExt.isEmpty ? dupStem : "\(dupStem).\(masterExt)"
                let desiredURL = targetDir.appendingPathComponent(desiredName)

                // 同目录同主名不同扩展名（例如同目录下 photo.png 取代 photo.jpg）：原位已有 master，仅移废旧副本即可，无需冗余自复制
                var desiredSt = stat()
                let desiredIsMaster = (lstat(desiredURL.path, &desiredSt) == 0
                    && desiredSt.st_dev == masterSt.st_dev
                    && desiredSt.st_ino == masterSt.st_ino)

                if desiredIsMaster {
                    do {
                        guard let trashURL = try performTrash(dup.url) else {
                            skipped += 1
                            errors.append(L("移入废纸篓未返回可撤销路径，已中止：\(dup.url.lastPathComponent)", "Trash did not return an undoable path, aborted: \(dup.url.lastPathComponent)"))
                            continue
                        }
                        FileLifecycleCoordinator.shared.emit(.moved(from: dup.url, to: trashURL))
                        undoPairs.append((placedCopy: nil, trashedOriginal: trashURL, originalLocation: dup.url))
                        processed += 1
                        reclaimed += dup.fileSize
                        processedIDs.insert(dup.id)
                    } catch {
                        skipped += 1
                        errors.append(L("移入废纸篓失败：\(dup.url.lastPathComponent)（\(error.localizedDescription)）", "Failed to move to Trash: \(dup.url.lastPathComponent) (\(error.localizedDescription))"))
                    }
                    continue
                }

                let stageURL = targetDir.appendingPathComponent(".prism-replace-\(UUID().uuidString)")
                let isSameVolume = (dupSt.st_dev == masterSt.st_dev)

                // 1. 先在目标目录旁路准备胜出副本（同卷优先 APFS clonefile 零空间占用，跨卷回退 copyfile）
                var stagedOK = false
                var usedAPFSClone = false
                if isSameVolume {
                    if clonefile(master.url.path, stageURL.path, UInt32(CLONE_NOFOLLOW)) == 0 {
                        stagedOK = true
                        usedAPFSClone = true
                    }
                }
                if !stagedOK {
                    let state = copyfile_state_alloc()
                    defer { copyfile_state_free(state) }
                    if copyfile(master.url.path, stageURL.path, state, copyfile_flags_t(COPYFILE_ALL | COPYFILE_NOFOLLOW)) == 0 {
                        stagedOK = true
                    }
                }
                guard stagedOK else {
                    try? fm.removeItem(at: stageURL)
                    skipped += 1
                    errors.append(L("准备胜出副本失败：\(dup.url.lastPathComponent)", "Failed to prepare winner copy: \(dup.url.lastPathComponent)"))
                    continue
                }

                // 2. 将被淘汰旧副本安全移入废纸篓
                let trashURL: URL
                do {
                    guard let trashed = try performTrash(dup.url) else {
                        try? fm.removeItem(at: stageURL)
                        skipped += 1
                        errors.append(L("移入废纸篓未返回可撤销路径，已中止：\(dup.url.lastPathComponent)", "Trash did not return an undoable path, aborted: \(dup.url.lastPathComponent)"))
                        continue
                    }
                    trashURL = trashed
                } catch {
                    try? fm.removeItem(at: stageURL)
                    skipped += 1
                    errors.append(L("移入废纸篓失败：\(dup.url.lastPathComponent)（\(error.localizedDescription)）", "Failed to move to Trash: \(dup.url.lastPathComponent) (\(error.localizedDescription))"))
                    continue
                }

                // 3. 使用 lstat + 原子 RENAME_EXCL 落位到目标路径（识别悬空符号链接并杜绝 TOCTOU 覆写）
                var placedURL: URL?
                var lastErrno: Int32 = 0
                for idx in 0..<10_000 {
                    let cand: URL
                    if idx == 0 {
                        cand = desiredURL
                    } else {
                        let candName = masterExt.isEmpty ? "\(dupStem) (\(idx))" : "\(dupStem) (\(idx)).\(masterExt)"
                        cand = targetDir.appendingPathComponent(candName)
                    }
                    var existSt = stat()
                    if lstat(cand.path, &existSt) == 0 { continue }
                    if renamex_np(stageURL.path, cand.path, UInt32(RENAME_EXCL)) == 0 {
                        placedURL = cand
                        break
                    }
                    lastErrno = errno
                    if lastErrno != EEXIST { break }
                }

                if let finalDest = placedURL {
                    FileLifecycleCoordinator.shared.emit(.moved(from: dup.url, to: trashURL))
                    FileLifecycleCoordinator.shared.emit(.copied(from: master.url, to: finalDest))
                    undoPairs.append((placedCopy: finalDest, trashedOriginal: trashURL, originalLocation: dup.url))
                    processed += 1
                    reclaimed += usedAPFSClone ? dup.fileSize : max(0, dup.fileSize - master.fileSize)
                    processedIDs.insert(dup.id)
                } else {
                    try? fm.removeItem(at: stageURL)
                    try? fm.moveItem(at: trashURL, to: dup.url)
                    skipped += 1
                    let errMsg = lastErrno != 0 ? String(cString: strerror(lastErrno)) : L("目标命名冲突", "Destination name conflict")
                    errors.append(L("写入取代文件失败：\(dup.url.lastPathComponent)（\(errMsg)）", "Failed to write replacement file: \(dup.url.lastPathComponent) (\(errMsg))"))
                }
            }
        }

        if !undoPairs.isEmpty {
            let captured = undoPairs
            let title = captured.count == 1
                ? L("用胜出项取代「\(captured[0].originalLocation.lastPathComponent)」", "Replace \"\(captured[0].originalLocation.lastPathComponent)\" with winner")
                : L("用胜出项取代 \(captured.count) 个重复文件", "Replace \(captured.count) duplicate files with winner")
            FileOperationQueue.shared.recordUndo(UndoRecord(
                kind: .move,
                actionTitle: title,
                description: title,
                undoAction: {
                    let undoFM = FileManager.default
                    // 批量撤销前置只读完整性校验：核验全部废纸篓原件存在且原位置未被无关文件占据，杜绝半回滚分裂
                    var missingNames: [String] = []
                    var conflictNames: [String] = []
                    for pair in captured {
                        var trSt = stat()
                        if lstat(pair.trashedOriginal.path, &trSt) != 0 {
                            missingNames.append(pair.originalLocation.lastPathComponent)
                            continue
                        }
                        var origSt = stat()
                        if lstat(pair.originalLocation.path, &origSt) == 0 {
                            let isPlacedSelf = pair.placedCopy?.standardizedFileURL.path == pair.originalLocation.standardizedFileURL.path
                            if !isPlacedSelf {
                                conflictNames.append(pair.originalLocation.lastPathComponent)
                            }
                        }
                    }
                    if !missingNames.isEmpty {
                        let listText = missingNames.prefix(5).joined(separator: "、")
                        let suffix = missingNames.count > 5 ? L(" 等 \(missingNames.count) 项", " and \(missingNames.count) total") : ""
                        throw NSError(
                            domain: "PrismDuplicateReplaceUndo",
                            code: 1,
                            userInfo: [NSLocalizedDescriptionKey: L("原文件「\(listText)\(suffix)」已从废纸篓移除，为防止部分回滚导致数据分裂，已完整中止本次撤销并保留当前全部文件。", "Original file(s) \"\(listText)\(suffix)\" were removed from Trash. Undo was aborted cleanly to prevent partial rollback.")]
                        )
                    }
                    if !conflictNames.isEmpty {
                        let listText = conflictNames.prefix(5).joined(separator: "、")
                        let suffix = conflictNames.count > 5 ? L(" 等 \(conflictNames.count) 项", " and \(conflictNames.count) total") : ""
                        throw NSError(
                            domain: "PrismDuplicateReplaceUndo",
                            code: 2,
                            userInfo: [NSLocalizedDescriptionKey: L("原位置「\(listText)\(suffix)」已存在无关文件，已中止本次撤销以避免覆盖。", "Original location(s) \"\(listText)\(suffix)\" are occupied by unrelated files. Undo aborted to avoid overwriting.")]
                        )
                    }
                    for pair in captured.reversed() {
                        if let placed = pair.placedCopy {
                            var pcSt = stat()
                            if lstat(placed.path, &pcSt) == 0 {
                                let backupURL = placed.deletingLastPathComponent()
                                    .appendingPathComponent(".prism-undo-tmp-\(UUID().uuidString)")
                                try undoFM.moveItem(at: placed, to: backupURL)
                                do {
                                    try undoFM.moveItem(at: pair.trashedOriginal, to: pair.originalLocation)
                                    try? undoFM.removeItem(at: backupURL)
                                    FileLifecycleCoordinator.shared.emit(.permanentlyDeleted([placed]))
                                    FileLifecycleCoordinator.shared.emit(.moved(from: pair.trashedOriginal, to: pair.originalLocation))
                                } catch {
                                    try? undoFM.moveItem(at: backupURL, to: placed)
                                    throw error
                                }
                            } else {
                                try undoFM.moveItem(at: pair.trashedOriginal, to: pair.originalLocation)
                                FileLifecycleCoordinator.shared.emit(.moved(from: pair.trashedOriginal, to: pair.originalLocation))
                            }
                        } else {
                            try undoFM.moveItem(at: pair.trashedOriginal, to: pair.originalLocation)
                            FileLifecycleCoordinator.shared.emit(.moved(from: pair.trashedOriginal, to: pair.originalLocation))
                        }
                    }
                }
            ))
        }

        return DuplicateBatchActionResult(
            processedCount: processed,
            skippedCount: skipped,
            reclaimedBytes: reclaimed,
            processedIDs: processedIDs,
            errors: errors
        )
    }
}

// MARK: - Apple Silicon Native Smart Duplicate Engine

public enum SmartDuplicateEngine {
    public static let imageExtensions: Set<String> = [
        "jpg", "jpeg", "png", "webp", "heic", "heif", "gif", "bmp", "tif", "tiff", "avif", "jp2"
    ]
    public static let videoExtensions: Set<String> = [
        "mp4", "mov", "m4v", "mkv", "avi", "webm", "ts", "mts", "m2ts", "flv", "wmv", "mpg", "mpeg"
    ]
    public static let audioExtensions: Set<String> = [
        "mp3", "m4a", "aac", "flac", "wav", "aiff", "aif", "ogg", "opus", "alac", "wma"
    ]
    private static let systemJunkNames: Set<String> = [
        ".DS_Store", "Thumbs.db", "desktop.ini", "Icon\r"
    ]

    /// 统一异步扫描入口：严格隔离后台线程，全链路遵守 Task.isCancelled 与 CloudGuard
    public static func scan(
        config: DuplicateScanConfig,
        onProgress: (@Sendable (DuplicateScanProgress) -> Void)? = nil
    ) async -> DuplicateScanReport {
        let startedAt = CFAbsoluteTimeGetCurrent()
        let uniqueRoots = deduplicateRoots(config.roots)
        guard !uniqueRoots.isEmpty else {
            return DuplicateScanReport(
                mode: config.mode,
                groups: [],
                totalScannedFiles: 0,
                skippedCloudDatalessCount: 0,
                elapsedSeconds: 0,
                wasCancelled: false
            )
        }

        switch config.mode {
        case .exactFiles:
            return await scanExactFiles(roots: uniqueRoots, config: config, startedAt: startedAt, onProgress: onProgress)
        case .similarImages:
            return await scanSimilarImages(roots: uniqueRoots, config: config, startedAt: startedAt, onProgress: onProgress)
        case .duplicateFolders:
            return await scanDuplicateFolders(roots: uniqueRoots, config: config, startedAt: startedAt, onProgress: onProgress)
        case .similarVideos:
            return await scanSimilarVideos(roots: uniqueRoots, config: config, startedAt: startedAt, onProgress: onProgress)
        case .similarAudio:
            return await scanSimilarAudio(roots: uniqueRoots, config: config, startedAt: startedAt, onProgress: onProgress)
        }
    }

    // MARK: - 1. Exact Files (Size -> Quick64K -> Streaming SHA-256)

    private static func scanExactFiles(
        roots: [URL],
        config: DuplicateScanConfig,
        startedAt: CFAbsoluteTime,
        onProgress: (@Sendable (DuplicateScanProgress) -> Void)?
    ) async -> DuplicateScanReport {
        let collected = collectRegularFiles(roots: roots, config: config, filterExtensions: config.allowedExtensions.isEmpty ? nil : config.allowedExtensions, onProgress: onProgress)
        if Task.isCancelled {
            return cancelledReport(mode: .exactFiles, scanned: collected.files.count, skippedCloud: collected.skippedCloud, startedAt: startedAt)
        }

        var bySize: [Int64: [ScannedFileMeta]] = [:]
        for f in collected.files { bySize[f.size, default: []].append(f) }
        let candidateBuckets = bySize.values.filter { $0.count > 1 }
        let totalCandidates = candidateBuckets.reduce(0) { $0 + $1.count }

        onProgress?(DuplicateScanProgress(stage: L("首尾 64KB 采样与流式 SHA-256", "Edge 64KB Sampling & Streaming SHA-256"), scannedCount: 0, totalCount: totalCandidates, detail: L("正在核验 \(totalCandidates) 个同体积候选文件…", "Verifying \(totalCandidates) same-size candidates…")))

        var groups: [SmartDuplicateGroup] = []
        var checked = 0

        for bucket in candidateBuckets {
            if Task.isCancelled { break }
            var byQuick: [String: [ScannedFileMeta]] = [:]
            for meta in bucket {
                if Task.isCancelled { break }
                if let fp = try? HashEngine.quickFingerprint(url: meta.url, fileSize: meta.size) {
                    byQuick[fp, default: []].append(meta)
                }
                checked += 1
                if checked == 1 || checked % 10 == 0 || checked == totalCandidates {
                    onProgress?(DuplicateScanProgress(stage: L("首尾 64KB 采样与流式 SHA-256", "Edge 64KB Sampling & Streaming SHA-256"), scannedCount: checked, totalCount: totalCandidates, detail: meta.url.lastPathComponent))
                }
            }
            for (_, qBucket) in byQuick where qBucket.count > 1 {
                if Task.isCancelled { break }
                var byFull: [String: [ScannedFileMeta]] = [:]
                for meta in qBucket {
                    if Task.isCancelled { break }
                    onProgress?(DuplicateScanProgress(stage: L("流式 SHA-256 精确核验", "Streaming SHA-256 Verification"), scannedCount: checked, totalCount: totalCandidates, detail: meta.url.lastPathComponent))
                    if let sha = try? HashEngine.sha256Stream(url: meta.url, isCancelled: { Task.isCancelled }) {
                        byFull[sha, default: []].append(meta)
                    }
                }
                for (sha, dupes) in byFull where dupes.count > 1 {
                    let items = dupes.sorted { $0.url.path < $1.url.path }.map { m in
                        let dims = imageExtensions.contains(m.ext) ? readImageDimensions(m.url) : nil
                        return DuplicateCandidateItem(
                            url: m.url,
                            fileSize: m.size,
                            creationDate: m.creationDate,
                            modificationDate: m.modificationDate,
                            pixelWidth: dims?.width,
                            pixelHeight: dims?.height,
                            similarityToMaster: 1.0,
                            extraSummary: "SHA-256: \(sha.prefix(10))…"
                        )
                    }
                    groups.append(SmartDuplicateGroup(
                        id: "exact-\(sha)",
                        mode: .exactFiles,
                        similarity: 1.0,
                        matchReason: L("逐字节完全一致 (SHA-256)", "Byte-for-byte identical (SHA-256)"),
                        items: items
                    ))
                }
            }
        }

        groups.sort { $0.reclaimableBytes > $1.reclaimableBytes }
        return DuplicateScanReport(
            mode: .exactFiles,
            groups: groups,
            totalScannedFiles: collected.files.count,
            skippedCloudDatalessCount: collected.skippedCloud,
            elapsedSeconds: CFAbsoluteTimeGetCurrent() - startedAt,
            wasCancelled: Task.isCancelled
        )
    }

    // MARK: - 2. Similar Images (Apple Silicon M1+ 3-Stage Hybrid Funnel: Exact -> dHash/aHash -> Vision ANE FeaturePrint)

    private struct ImageFeatureRecord: @unchecked Sendable {
        let meta: ScannedFileMeta
        let width: Int
        let height: Int
        let dHash: UInt64
        let aHash: UInt64
        let featurePrint: VNFeaturePrintObservation?
    }

    /// 64-bit 水平梯度感知哈希（dHash）+ 64-bit 均值哈希（aHash），硬件 ImageIO 64px 解码，零堆抖动
    public static func computePerceptualHashes(for url: URL) -> (dHash: UInt64, aHash: UInt64, width: Int, height: Int)? {
        guard !CloudGuard.isDatalessOrSymlinkTargetDataless(url) else { return nil }
        guard let src = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }
        var origW = 0
        var origH = 0
        if let props = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any] {
            origW = (props[kCGImagePropertyPixelWidth] as? Int) ?? 0
            origH = (props[kCGImagePropertyPixelHeight] as? Int) ?? 0
        }
        let thumbOpts: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: false,
            kCGImageSourceThumbnailMaxPixelSize: 64
        ]
        guard let cg = CGImageSourceCreateThumbnailAtIndex(src, 0, thumbOpts as CFDictionary) else { return nil }
        if origW == 0 { origW = cg.width }
        if origH == 0 { origH = cg.height }

        let cs = CGColorSpaceCreateDeviceGray()

        // 9x8 灰度图用于 dHash（先铺纯白底防透明深色线稿 PNG 全黑坍缩为 dHash==0）
        var dBuf = [UInt8](repeating: 0, count: 9 * 8)
        let okD: Bool = dBuf.withUnsafeMutableBytes { ptr in
            guard let base = ptr.baseAddress,
                  let ctx = CGContext(data: base, width: 9, height: 8, bitsPerComponent: 8, bytesPerRow: 9, space: cs, bitmapInfo: CGImageAlphaInfo.none.rawValue) else {
                return false
            }
            ctx.setFillColor(gray: 1.0, alpha: 1.0)
            ctx.fill(CGRect(x: 0, y: 0, width: 9, height: 8))
            ctx.interpolationQuality = .low
            ctx.draw(cg, in: CGRect(x: 0, y: 0, width: 9, height: 8))
            return true
        }
        guard okD else { return nil }

        var dHash: UInt64 = 0
        var bitIndex = 0
        for y in 0..<8 {
            let row = y * 9
            for x in 0..<8 {
                if dBuf[row + x] > dBuf[row + x + 1] {
                    dHash |= (1 << bitIndex)
                }
                bitIndex += 1
            }
        }

        // 8x8 灰度图用于 aHash（对轻度平移和噪点更稳健，同样先铺纯白底）
        var aBuf = [UInt8](repeating: 0, count: 8 * 8)
        let okA: Bool = aBuf.withUnsafeMutableBytes { ptr in
            guard let base = ptr.baseAddress,
                  let ctx = CGContext(data: base, width: 8, height: 8, bitsPerComponent: 8, bytesPerRow: 8, space: cs, bitmapInfo: CGImageAlphaInfo.none.rawValue) else {
                return false
            }
            ctx.setFillColor(gray: 1.0, alpha: 1.0)
            ctx.fill(CGRect(x: 0, y: 0, width: 8, height: 8))
            ctx.interpolationQuality = .low
            ctx.draw(cg, in: CGRect(x: 0, y: 0, width: 8, height: 8))
            return true
        }
        guard okA else { return nil }

        let mean = aBuf.reduce(0) { $0 + Int($1) } / 64
        var aHash: UInt64 = 0
        for i in 0..<64 where Int(aBuf[i]) >= mean {
            aHash |= (1 << i)
        }
        return (dHash, aHash, origW, origH)
    }

    private static func flattenAlphaOnWhiteIfNeeded(_ cg: CGImage) -> CGImage {
        let alpha = cg.alphaInfo
        guard alpha != .none && alpha != .noneSkipFirst && alpha != .noneSkipLast else { return cg }
        let w = cg.width, h = cg.height
        guard w > 0, h > 0,
              let ctx = CGContext(
                data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0,
                space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
              ) else { return cg }
        ctx.setFillColor(red: 1, green: 1, blue: 1, alpha: 1)
        ctx.fill(CGRect(x: 0, y: 0, width: w, height: h))
        ctx.draw(cg, in: CGRect(x: 0, y: 0, width: w, height: h))
        return ctx.makeImage() ?? cg
    }

    /// 从已解码 CGImage 计算 dHash 与 aHash（先铺纯白底防透明线稿 PNG 坍缩），用于单次解码复用
    private static func computePerceptualHashes(from cg: CGImage) -> (dHash: UInt64, aHash: UInt64)? {
        let cs = CGColorSpaceCreateDeviceGray()
        var dBuf = [UInt8](repeating: 0, count: 9 * 8)
        let okD: Bool = dBuf.withUnsafeMutableBytes { ptr in
            guard let base = ptr.baseAddress,
                  let ctx = CGContext(data: base, width: 9, height: 8, bitsPerComponent: 8, bytesPerRow: 9, space: cs, bitmapInfo: CGImageAlphaInfo.none.rawValue) else {
                return false
            }
            ctx.setFillColor(gray: 1.0, alpha: 1.0)
            ctx.fill(CGRect(x: 0, y: 0, width: 9, height: 8))
            ctx.interpolationQuality = .low
            ctx.draw(cg, in: CGRect(x: 0, y: 0, width: 9, height: 8))
            return true
        }
        guard okD else { return nil }

        var dHash: UInt64 = 0
        var bitIndex = 0
        for y in 0..<8 {
            let row = y * 9
            for x in 0..<8 {
                if dBuf[row + x] > dBuf[row + x + 1] { dHash |= (1 << bitIndex) }
                bitIndex += 1
            }
        }

        var aBuf = [UInt8](repeating: 0, count: 8 * 8)
        let okA: Bool = aBuf.withUnsafeMutableBytes { ptr in
            guard let base = ptr.baseAddress,
                  let ctx = CGContext(data: base, width: 8, height: 8, bitsPerComponent: 8, bytesPerRow: 8, space: cs, bitmapInfo: CGImageAlphaInfo.none.rawValue) else {
                return false
            }
            ctx.setFillColor(gray: 1.0, alpha: 1.0)
            ctx.fill(CGRect(x: 0, y: 0, width: 8, height: 8))
            ctx.interpolationQuality = .low
            ctx.draw(cg, in: CGRect(x: 0, y: 0, width: 8, height: 8))
            return true
        }
        guard okA else { return nil }

        let mean = aBuf.reduce(0) { $0 + Int($1) } / 64
        var aHash: UInt64 = 0
        for i in 0..<64 where Int(aBuf[i]) >= mean {
            aHash |= (1 << i)
        }
        return (dHash, aHash)
    }

    /// 单次 ImageIO 硬件下采样解码：同时产出 dHash/aHash 与 Vision ANE FeaturePrint，避免大图被磁盘重复解码两次
    private static func extractImageFeatureRecord(meta: ScannedFileMeta, useANE: Bool) -> ImageFeatureRecord? {
        guard !CloudGuard.isDatalessOrSymlinkTargetDataless(meta.url) else { return nil }
        return autoreleasepool {
            guard let src = CGImageSourceCreateWithURL(meta.url as CFURL, nil) else { return nil }
            var origW = 0
            var origH = 0
            if let props = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any] {
                origW = (props[kCGImagePropertyPixelWidth] as? Int) ?? 0
                origH = (props[kCGImagePropertyPixelHeight] as? Int) ?? 0
            }
            let maxPx = useANE ? 384 : 64
            let opts: [CFString: Any] = [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceShouldCacheImmediately: false,
                kCGImageSourceThumbnailMaxPixelSize: maxPx
            ]
            guard let rawCG = CGImageSourceCreateThumbnailAtIndex(src, 0, opts as CFDictionary) else { return nil }
            if origW == 0 { origW = rawCG.width }
            if origH == 0 { origH = rawCG.height }
            guard let hashes = computePerceptualHashes(from: rawCG) else { return nil }

            var fp: VNFeaturePrintObservation? = nil
            if useANE {
                let cg = flattenAlphaOnWhiteIfNeeded(rawCG)
                let req = VNGenerateImageFeaturePrintRequest()
                let handler = VNImageRequestHandler(cgImage: cg, options: [:])
                if (try? handler.perform([req])) != nil {
                    fp = req.results?.first as? VNFeaturePrintObservation
                }
            }
            return ImageFeatureRecord(meta: meta, width: origW, height: origH, dHash: hashes.dHash, aHash: hashes.aHash, featurePrint: fp)
        }
    }

    private static func scanSimilarImages(
        roots: [URL],
        config: DuplicateScanConfig,
        startedAt: CFAbsoluteTime,
        onProgress: (@Sendable (DuplicateScanProgress) -> Void)?
    ) async -> DuplicateScanReport {
        let exts = config.allowedExtensions.isEmpty ? imageExtensions : config.allowedExtensions
        let collected = collectRegularFiles(roots: roots, config: config, filterExtensions: exts, onProgress: onProgress)
        if Task.isCancelled {
            return cancelledReport(mode: .similarImages, scanned: collected.files.count, skippedCloud: collected.skippedCloud, startedAt: startedAt)
        }
        guard collected.files.count > 1 else {
            return DuplicateScanReport(mode: .similarImages, groups: [], totalScannedFiles: collected.files.count, skippedCloudDatalessCount: collected.skippedCloud, elapsedSeconds: CFAbsoluteTimeGetCurrent() - startedAt, wasCancelled: false, scannedThreshold: config.similarityThreshold)
        }

        let useANE = (config.imageAlgorithm == .neuralAndPerceptual)
        let total = collected.files.count
        onProgress?(DuplicateScanProgress(
            stage: useANE ? L("Apple 神经引擎特征提取 + dHash", "Apple Neural Engine Features + dHash") : L("提取 64 位感知哈希", "Extracting 64-bit Perceptual Hashes"),
            scannedCount: 0,
            totalCount: total,
            detail: L("共 \(total) 张图片（M 芯片单次解码 + ANE 并行加速）…", "\(total) images (Apple Silicon single-pass decode + ANE)…")
        ))

        // 使用独立 GCD 并发队列 + 有界并发度执行同步 ImageIO/Vision ANE 解码，
        // 绝不阻塞 Swift 协作线程池，同时将 ANE 并发限制在 ≤4 避免 Apple Silicon ANE/Espresso 竞争卡死
        let cores = ProcessInfo.processInfo.activeProcessorCount
        let workerLimit = useANE ? max(2, min(cores / 2, 4)) : max(2, min(cores, 6))
        let files = collected.files
        final class ScanCancelFlag: @unchecked Sendable {
            private let lock = NSLock()
            private var value = false
            func setCancelled() { lock.lock(); value = true; lock.unlock() }
            var isCancelled: Bool { lock.lock(); defer { lock.unlock() }; return value }
        }
        let cancelFlag = ScanCancelFlag()
        let opQueue = OperationQueue()
        opQueue.name = "com.nickel9740.prism.smartdup.imageWorkers"
        opQueue.maxConcurrentOperationCount = workerLimit
        opQueue.qualityOfService = .userInitiated
        final class FeatureExtractState: @unchecked Sendable {
            private let lock = NSLock()
            private var out: [ImageFeatureRecord] = []
            private var done = 0
            private var lastReportedDone = 0
            private let total: Int

            init(total: Int) {
                self.total = total
                self.out.reserveCapacity(total)
            }

            func record(_ rec: ImageFeatureRecord?) -> Int? {
                lock.lock()
                defer { lock.unlock() }
                done += 1
                let currentDone = done
                if let rec { out.append(rec) }
                let shouldEmit = (currentDone == 1 || currentDone % 4 == 0 || currentDone == total) && currentDone > lastReportedDone
                if shouldEmit {
                    lastReportedDone = currentDone
                    return currentDone
                }
                return nil
            }

            func snapshot() -> [ImageFeatureRecord] {
                lock.lock()
                defer { lock.unlock() }
                return out
            }
        }
        let records: [ImageFeatureRecord] = await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                let coordinatorQueue = DispatchQueue(label: "com.nickel9740.prism.smartdup.coordinator", qos: .userInitiated)
                let progressQueue = DispatchQueue(label: "com.nickel9740.prism.smartdup.imageProgress", qos: .utility)
                let state = FeatureExtractState(total: total)
                let stageTitle = useANE ? L("Apple 神经引擎特征提取 + dHash", "Apple Neural Engine Features + dHash") : L("提取 64 位感知哈希", "Extracting 64-bit Perceptual Hashes")

                coordinatorQueue.async {
                    for meta in files {
                        if cancelFlag.isCancelled { break }
                        opQueue.addOperation {
                            if cancelFlag.isCancelled { return }
                            let rec = extractImageFeatureRecord(meta: meta, useANE: useANE)
                            if let currentDone = state.record(rec) {
                                progressQueue.async {
                                    onProgress?(DuplicateScanProgress(
                                        stage: stageTitle,
                                        scannedCount: currentDone,
                                        totalCount: total,
                                        detail: L("已分析 \(currentDone) / \(total) 张图片", "Analyzed \(currentDone) / \(total) images")
                                    ))
                                }
                            }
                        }
                    }
                    opQueue.waitUntilAllOperationsAreFinished()
                    progressQueue.sync {}
                    continuation.resume(returning: state.snapshot())
                }
            }
        } onCancel: {
            cancelFlag.setCancelled()
            opQueue.cancelAllOperations()
        }

        if Task.isCancelled || records.count < 2 {
            return DuplicateScanReport(mode: .similarImages, groups: [], totalScannedFiles: total, skippedCloudDatalessCount: collected.skippedCloud, elapsedSeconds: CFAbsoluteTimeGetCurrent() - startedAt, wasCancelled: Task.isCancelled)
        }

        onProgress?(DuplicateScanProgress(stage: L("多级相似度聚类", "Multi-Stage Similarity Clustering"), scannedCount: 0, totalCount: records.count, detail: L("正在执行候选配对与防链式漂移聚类…", "Matching candidates & clustering without chain drift…")))

        let n = records.count
        var qualifyingEdges: [(Int, Int, Double)] = []
        var pairSimilarities: [Int: [Double]] = [:]

        // 对超大图库先用 4x16-bit 多索引分桶生成候选对，并对 >256 桶做 (aHash 高 16 位 + 宽高比) 二级细分防 O(N^2) 坍缩
        let useBucketPrefilter = (!useANE && n > 400) || (useANE && n > 1200)
        let maxBucketDirectSize = 256

        if useBucketPrefilter {
            var bands: [[UInt16: [Int]]] = Array(repeating: [:], count: 4)
            for i in 0..<n {
                let h = records[i].dHash
                bands[0][UInt16(truncatingIfNeeded: h), default: []].append(i)
                bands[1][UInt16(truncatingIfNeeded: h >> 16), default: []].append(i)
                bands[2][UInt16(truncatingIfNeeded: h >> 32), default: []].append(i)
                bands[3][UInt16(truncatingIfNeeded: h >> 48), default: []].append(i)
            }
            // 对超大热点桶按 (aHash>>48, aspectBucket) 细分，避免纯色/白底图导致 O(N^2) 卡死
            var subBuckets: [[UInt16: [UInt64: [Int]]]] = Array(repeating: [:], count: 4)
            for b in 0..<4 {
                for (key, bucket) in bands[b] where bucket.count > maxBucketDirectSize {
                    var sub: [UInt64: [Int]] = [:]
                    for idx in bucket {
                        let r = records[idx]
                        let aspect = UInt64(max(1, min(200, Int((Double(max(1, r.width)) / Double(max(1, r.height))) * 10.0))))
                        let subKey = (UInt64(r.aHash >> 48) << 16) | aspect
                        sub[subKey, default: []].append(idx)
                    }
                    subBuckets[b][key] = sub
                }
            }

            var seenPairs = Set<UInt64>()
            for i in 0..<n {
                if Task.isCancelled { break }
                if i % 32 == 0 { await Task.yield() }
                if i == 0 || (i + 1) % 24 == 0 || i + 1 == n {
                    onProgress?(DuplicateScanProgress(stage: L("多级相似度聚类", "Multi-Stage Similarity Clustering"), scannedCount: i + 1, totalCount: n, detail: L("正在比对第 \(i + 1) / \(n) 张图片…", "Comparing image \(i + 1) / \(n)…")))
                }
                let h = records[i].dHash
                let keys: [UInt16] = [
                    UInt16(truncatingIfNeeded: h),
                    UInt16(truncatingIfNeeded: h >> 16),
                    UInt16(truncatingIfNeeded: h >> 32),
                    UInt16(truncatingIfNeeded: h >> 48)
                ]
                let ri = records[i]
                let aspectI = UInt64(max(1, min(200, Int((Double(max(1, ri.width)) / Double(max(1, ri.height))) * 10.0))))
                let subKeyI = (UInt64(ri.aHash >> 48) << 16) | aspectI

                for b in 0..<4 {
                    let candidates: [Int]
                    if let subMap = subBuckets[b][keys[b]] {
                        candidates = subMap[subKeyI] ?? []
                    } else if let bucket = bands[b][keys[b]] {
                        candidates = bucket
                    } else {
                        continue
                    }
                    let limit = min(candidates.count, maxBucketDirectSize)
                    for idxInBucket in 0..<limit {
                        let j = candidates[idxInBucket]
                        guard j > i else { continue }
                        let pairKey = (UInt64(i) << 32) | UInt64(j)
                        if !seenPairs.insert(pairKey).inserted { continue }
                        let sim = evaluateImagePairSimilarity(records[i], records[j], useANE: useANE)
                        if sim >= config.similarityThreshold {
                            qualifyingEdges.append((i, j, sim))
                            pairSimilarities[i, default: []].append(sim)
                            pairSimilarities[j, default: []].append(sim)
                        }
                    }
                }
            }
        } else {
            for i in 0..<n {
                if Task.isCancelled { break }
                if i % 16 == 0 { await Task.yield() }
                if i == 0 || (i + 1) % 16 == 0 || i + 1 == n {
                    onProgress?(DuplicateScanProgress(stage: L("多级相似度聚类", "Multi-Stage Similarity Clustering"), scannedCount: i + 1, totalCount: n, detail: L("正在比对第 \(i + 1) / \(n) 张图片…", "Comparing image \(i + 1) / \(n)…")))
                }
                for j in (i + 1)..<n {
                    let sim = evaluateImagePairSimilarity(records[i], records[j], useANE: useANE)
                    if sim >= config.similarityThreshold {
                        qualifyingEdges.append((i, j, sim))
                        pairSimilarities[i, default: []].append(sim)
                        pairSimilarities[j, default: []].append(sim)
                    }
                }
            }
        }

        // 锚点约束完全链接聚类（Anchor-Guarded Complete Linkage）：
        // 按相似度降序建簇，新成员必须与簇锚点及已有成员均满足 >= threshold - 0.03，彻底杜绝 A≈B≈C≈D 链式误合
        qualifyingEdges.sort { $0.2 > $1.2 }
        let memberGuardThreshold = max(0.55, config.similarityThreshold - 0.03)
        var clusterOf = [Int](repeating: -1, count: n)
        var clusterMembers: [[Int]] = []

        for (i, j, _) in qualifyingEdges {
            if Task.isCancelled { break }
            let ci = clusterOf[i]
            let cj = clusterOf[j]
            if ci == -1 && cj == -1 {
                let cid = clusterMembers.count
                clusterMembers.append([i, j])
                clusterOf[i] = cid
                clusterOf[j] = cid
            } else if ci != -1 && cj == -1 {
                let members = clusterMembers[ci]
                let checkLimit = min(members.count, 16)
                var fits = true
                for k in 0..<checkLimit {
                    if evaluateImagePairSimilarity(records[j], records[members[k]], useANE: useANE) < memberGuardThreshold {
                        fits = false
                        break
                    }
                }
                if fits {
                    clusterMembers[ci].append(j)
                    clusterOf[j] = ci
                }
            } else if ci == -1 && cj != -1 {
                let members = clusterMembers[cj]
                let checkLimit = min(members.count, 16)
                var fits = true
                for k in 0..<checkLimit {
                    if evaluateImagePairSimilarity(records[i], records[members[k]], useANE: useANE) < memberGuardThreshold {
                        fits = false
                        break
                    }
                }
                if fits {
                    clusterMembers[cj].append(i)
                    clusterOf[i] = cj
                }
            } else if ci != cj {
                // 仅当两簇锚点与成员均高度兼容时才合并
                let mA = clusterMembers[ci]
                let mB = clusterMembers[cj]
                if mA.count + mB.count <= 32,
                   evaluateImagePairSimilarity(records[mA[0]], records[mB[0]], useANE: useANE) >= memberGuardThreshold {
                    var fits = true
                    for aIdx in mA.prefix(6) {
                        for bIdx in mB.prefix(6) {
                            if evaluateImagePairSimilarity(records[aIdx], records[bIdx], useANE: useANE) < memberGuardThreshold {
                                fits = false
                                break
                            }
                        }
                        if !fits { break }
                    }
                    if fits {
                        for bIdx in mB {
                            clusterMembers[ci].append(bIdx)
                            clusterOf[bIdx] = ci
                        }
                        clusterMembers[cj].removeAll()
                    }
                }
            }
        }

        var groups: [SmartDuplicateGroup] = []
        for (rootIdx, indices) in clusterMembers.enumerated() where indices.count > 1 {
            // 按分辨率与体积降序排列，第 0 项作为主图基准，精确记录每张图相对于主图的相似度（用于列表展示与扫描后实时滑块收紧）
            let sortedIndices = indices.sorted { ia, ib in
                let ra = records[ia], rb = records[ib]
                let areaA = Int64(ra.width) * Int64(ra.height)
                let areaB = Int64(rb.width) * Int64(rb.height)
                if areaA != areaB { return areaA > areaB }
                if ra.meta.size != rb.meta.size { return ra.meta.size > rb.meta.size }
                return ra.meta.url.path < rb.meta.url.path
            }
            let masterIdx = sortedIndices[0]
            var memberSims: [Double] = []
            let items: [DuplicateCandidateItem] = sortedIndices.enumerated().map { offset, idx in
                let r = records[idx]
                let simToMaster: Double
                if offset == 0 {
                    simToMaster = 1.0
                } else {
                    let s = evaluateImagePairSimilarity(records[masterIdx], r, useANE: useANE)
                    memberSims.append(s)
                    simToMaster = s
                }
                return DuplicateCandidateItem(
                    url: r.meta.url,
                    fileSize: r.meta.size,
                    creationDate: r.meta.creationDate,
                    modificationDate: r.meta.modificationDate,
                    pixelWidth: r.width,
                    pixelHeight: r.height,
                    similarityToMaster: simToMaster,
                    extraSummary: r.meta.ext.uppercased()
                )
            }
            let avgSim = memberSims.isEmpty ? config.similarityThreshold : (memberSims.reduce(0, +) / Double(memberSims.count))
            let reason = useANE ? L("Apple 神经引擎视觉特征 + 感知哈希相似", "Apple Neural Engine visual features + perceptual hash") : L("64 位感知哈希视觉相似", "64-bit perceptual hash visual similarity")
            groups.append(SmartDuplicateGroup(
                id: "img-\(rootIdx)-\(items.first?.url.lastPathComponent ?? "")",
                mode: .similarImages,
                similarity: avgSim,
                matchReason: reason,
                items: items
            ))
        }

        groups.sort {
            if abs($0.similarity - $1.similarity) > 0.02 { return $0.similarity > $1.similarity }
            return $0.reclaimableBytes > $1.reclaimableBytes
        }

        return DuplicateScanReport(
            mode: .similarImages,
            groups: groups,
            totalScannedFiles: total,
            skippedCloudDatalessCount: collected.skippedCloud,
            elapsedSeconds: CFAbsoluteTimeGetCurrent() - startedAt,
            wasCancelled: Task.isCancelled,
            scannedThreshold: config.similarityThreshold
        )
    }

    private static func evaluateImagePairSimilarity(_ a: ImageFeatureRecord, _ b: ImageFeatureRecord, useANE: Bool) -> Double {
        let dDist = (a.dHash ^ b.dHash).nonzeroBitCount
        let aDist = (a.aHash ^ b.aHash).nonzeroBitCount
        let dSim = 1.0 - Double(dDist) / 64.0
        let aSim = 1.0 - Double(aDist) / 64.0
        let hashSim = dSim * 0.65 + aSim * 0.35

        if useANE, let fpA = a.featurePrint, let fpB = b.featurePrint {
            var rawDist: Float = 0
            if (try? fpA.computeDistance(&rawDist, to: fpB)) != nil, rawDist.isFinite {
                // macOS Vision FeaturePrint 距离校准：0.0 表示完全一致，~0.35 为高相似，~0.65 为中等相似，>=1.2 为无关
                let aneSim = max(0.0, min(1.0, 1.0 - Double(rawDist) / 1.35))
                let weighted = aneSim * 0.78 + hashSim * 0.22
                // 取加权融合与高置信单源的较优值，确保转格式/重压缩（dHash≈1.0）与裁剪/旋转（ANE高分）均能检出；
                // macOS 15 FeaturePrint rev 2 对低频几何图缩放/JPEG 重压缩的距离偏高（~0.61），当感知哈希近乎一致且 ANE 未判无关时放行
                if min(aneSim, hashSim) >= 0.72 {
                    return max(weighted, aneSim, hashSim)
                }
                if hashSim >= 0.92 && aneSim >= 0.45 {
                    return max(weighted, hashSim * 0.94)
                }
                return max(weighted, aneSim * 0.82 + hashSim * 0.18)
            }
        }
        return hashSim
    }

    // MARK: - 3. Duplicate Folders (Bottom-Up Merkle Tree + Parent Dominance Suppression)

    private struct FolderMerkleNode {
        let url: URL
        let digest: String
        let totalBytes: Int64
        let fileCount: Int
        let creationDate: Date?
        let modificationDate: Date?
        let isEligible: Bool
    }

    private static func scanDuplicateFolders(
        roots: [URL],
        config: DuplicateScanConfig,
        startedAt: CFAbsoluteTime,
        onProgress: (@Sendable (DuplicateScanProgress) -> Void)?
    ) async -> DuplicateScanReport {
        let excludedRules = normalizeExcludedRoots(config.excludedRoots)
        var allNodes: [FolderMerkleNode] = []
        var totalFiles = 0
        var skippedCloud = 0

        for root in roots {
            if Task.isCancelled { break }
            if isExcludedDirectory(root, rules: excludedRules) { continue }
            _ = buildFolderMerkle(
                dirURL: root,
                isRoot: true,
                excludedRules: excludedRules,
                config: config,
                collector: &allNodes,
                totalFiles: &totalFiles,
                skippedCloud: &skippedCloud,
                onProgress: onProgress
            )
        }

        if Task.isCancelled {
            return cancelledReport(mode: .duplicateFolders, scanned: totalFiles, skippedCloud: skippedCloud, startedAt: startedAt)
        }

        var byDigest: [String: [FolderMerkleNode]] = [:]
        for node in allNodes where node.isEligible && node.fileCount > 0 && node.totalBytes >= config.minimumFileSize {
            byDigest[node.digest, default: []].append(node)
        }

        // 记录所有已成组的重复文件夹路径，自动抑制已被父目录覆盖的子目录重复组
        let duplicateFolderPaths = Set(byDigest.values.filter { $0.count > 1 }.flatMap { $0.map { $0.url.standardizedFileURL.path } })

        var groups: [SmartDuplicateGroup] = []
        for (digest, nodes) in byDigest where nodes.count > 1 {
            // 如果组内每个文件夹的父目录都已经在重复文件夹集合中，说明是冗余子组，直接抑制
            let allCoveredByDuplicateParent = nodes.allSatisfy { node in
                let parentPath = node.url.deletingLastPathComponent().standardizedFileURL.path
                return duplicateFolderPaths.contains(parentPath)
            }
            if allCoveredByDuplicateParent { continue }

            let items = nodes.sorted { $0.url.path < $1.url.path }.map { n in
                DuplicateCandidateItem(
                    url: n.url,
                    isDirectory: true,
                    fileSize: n.totalBytes,
                    creationDate: n.creationDate,
                    modificationDate: n.modificationDate,
                    fileCountInFolder: n.fileCount,
                    similarityToMaster: 1.0,
                    extraSummary: "Merkle: \(digest.prefix(10))…"
                )
            }
            groups.append(SmartDuplicateGroup(
                id: "folder-\(digest)",
                mode: .duplicateFolders,
                similarity: 1.0,
                matchReason: L("目录内全部文件与层级内容 100% 完全一致", "All files and hierarchy are 100% identical"),
                items: items
            ))
        }

        groups.sort { $0.reclaimableBytes > $1.reclaimableBytes }
        return DuplicateScanReport(
            mode: .duplicateFolders,
            groups: groups,
            totalScannedFiles: totalFiles,
            skippedCloudDatalessCount: skippedCloud,
            elapsedSeconds: CFAbsoluteTimeGetCurrent() - startedAt,
            wasCancelled: false
        )
    }

    private static let packageExtensions: Set<String> = [
        "app", "bundle", "framework", "kext", "plugin", "xpc",
        "xcodeproj", "xcworkspace", "playground", "rtfd",
        "pages", "numbers", "key", "photoslibrary", "fcpbundle"
    ]

    private static func isPackageDirectory(_ url: URL) -> Bool {
        if packageExtensions.contains(url.pathExtension.lowercased()) { return true }
        if let vals = try? url.resourceValues(forKeys: [.isPackageKey]), vals.isPackage == true {
            return true
        }
        return false
    }

    private static func readSymlinkTarget(_ path: String) -> String? {
        var buf = [CChar](repeating: 0, count: Int(PATH_MAX) + 1)
        let len = readlink(path, &buf, buf.count - 1)
        guard len >= 0 else { return nil }
        buf[len] = 0
        return String(cString: buf)
    }

    private static func buildFolderMerkle(
        dirURL: URL,
        isRoot: Bool,
        collectSelf: Bool = true,
        collectDescendants: Bool = true,
        excludedRules: [ExcludedDirRule],
        config: DuplicateScanConfig,
        collector: inout [FolderMerkleNode],
        totalFiles: inout Int,
        skippedCloud: inout Int,
        onProgress: (@Sendable (DuplicateScanProgress) -> Void)?
    ) -> FolderMerkleNode {
        let fm = FileManager.default
        guard let entries = try? fm.contentsOfDirectory(at: dirURL, includingPropertiesForKeys: nil, options: []) else {
            return FolderMerkleNode(url: dirURL, digest: "", totalBytes: 0, fileCount: 0, creationDate: nil, modificationDate: nil, isEligible: false)
        }

        let sortedEntries = entries.sorted { $0.lastPathComponent < $1.lastPathComponent }
        var hasher = SHA256()
        var totalBytes: Int64 = 0
        var fileCount = 0
        var eligible = true

        for child in sortedEntries {
            if Task.isCancelled { eligible = false; break }
            let name = child.lastPathComponent
            if config.ignoreSystemJunk && systemJunkNames.contains(name) { continue }
            if config.ignoreHiddenFiles && name.hasPrefix(".") { continue }

            if CloudGuard.isDatalessOrSymlinkTargetDataless(child) {
                skippedCloud += 1
                eligible = false
                continue
            }

            var st = stat()
            guard lstat(child.path, &st) == 0 else { eligible = false; continue }
            let ftype = st.st_mode & S_IFMT

            if ftype == S_IFDIR {
                if isExcludedDirectory(child, rules: excludedRules) {
                    eligible = false
                    continue
                }
                // .app/.bundle 等 macOS 包目录视为原子整体：仍参与父目录指纹计算，但绝不将包内部子目录放入重复候选池
                let childIsPackage = isPackageDirectory(child)
                let subNode = buildFolderMerkle(
                    dirURL: child,
                    isRoot: false,
                    collectSelf: collectDescendants,
                    collectDescendants: collectDescendants && !childIsPackage,
                    excludedRules: excludedRules,
                    config: config,
                    collector: &collector,
                    totalFiles: &totalFiles,
                    skippedCloud: &skippedCloud,
                    onProgress: onProgress
                )
                if !subNode.isEligible {
                    eligible = false
                } else {
                    let tag = childIsPackage ? "P" : "D"
                    hasher.update(data: Data("\(tag):\(name):\(subNode.digest)\n".utf8))
                    totalBytes += subNode.totalBytes
                    fileCount += subNode.fileCount
                }
            } else if ftype == S_IFREG {
                totalFiles += 1
                if totalFiles % 100 == 0 {
                    onProgress?(DuplicateScanProgress(stage: L("构建目录内容指纹树", "Building Merkle Directory Fingerprints"), scannedCount: totalFiles, totalCount: 0, detail: dirURL.lastPathComponent))
                }
                if let sha = try? HashEngine.sha256Stream(url: child, isCancelled: { Task.isCancelled }) {
                    hasher.update(data: Data("F:\(name):\(st.st_size):\(sha)\n".utf8))
                    totalBytes += Int64(st.st_size)
                    fileCount += 1
                } else {
                    eligible = false
                }
            } else if ftype == S_IFLNK {
                // 将符号链接本身及目标路径纳入 Merkle 摘要，防止含不同符号链接的目录被误判相同
                if let target = readSymlinkTarget(child.path) {
                    hasher.update(data: Data("L:\(name):\(target)\n".utf8))
                    fileCount += 1
                } else {
                    eligible = false
                }
            } else {
                // FIFO / Socket / 设备节点等特殊文件不可安全判重
                eligible = false
            }
        }

        let digest = hasher.finalize().map { String(format: "%02x", $0) }.joined()
        let attrs = try? fm.attributesOfItem(atPath: dirURL.path)
        let node = FolderMerkleNode(
            url: dirURL,
            digest: digest,
            totalBytes: totalBytes,
            fileCount: fileCount,
            creationDate: attrs?[.creationDate] as? Date,
            modificationDate: attrs?[.modificationDate] as? Date,
            isEligible: eligible
        )
        if !isRoot && collectSelf {
            collector.append(node)
        }
        return node
    }

    // MARK: - 4. Similar Videos (Duration Bucket + Keyframe dHash Pre-Filter + Zero-Copy Metal GPU SSIM)

    private struct VideoFeatureRecord: Sendable {
        let meta: ScannedFileMeta
        let duration: Double
        let width: Int
        let height: Int
        let bitrateKbps: Int
        /// 按槽位索引（0=20%, 1=50%, 2=80%）对齐的关键帧 dHash，避免缺帧时位置错位或绕过初筛
        let keyframeHashes: [Int: UInt64]
    }

    private static func extractVideoFeatures(_ meta: ScannedFileMeta) async -> VideoFeatureRecord? {
        guard !CloudGuard.isDatalessOrSymlinkTargetDataless(meta.url) else { return nil }
        let asset = AVURLAsset(url: meta.url)
        guard let cmDur = try? await asset.load(.duration) else { return nil }
        let dur = CMTimeGetSeconds(cmDur)
        guard dur.isFinite, dur > 0.2 else { return nil }

        var width = 0
        var height = 0
        var bitrateKbps = 0
        if let tracks = try? await asset.loadTracks(withMediaType: .video), let track = tracks.first {
            if let size = try? await track.load(.naturalSize),
               let tf = try? await track.load(.preferredTransform) {
                let t = size.applying(tf)
                width = Int(abs(t.width).rounded())
                height = Int(abs(t.height).rounded())
            }
            if let rate = try? await track.load(.estimatedDataRate), rate.isFinite, rate > 0 {
                bitrateKbps = Int((rate / 1000.0).rounded())
            }
        }

        // 抽取 3 个关键帧（20%, 50%, 80%）做快速 dHash 初筛，避免把无关视频送进 Metal 全量解码
        let gen = AVAssetImageGenerator(asset: asset)
        gen.appliesPreferredTrackTransform = true
        gen.maximumSize = CGSize(width: 96, height: 96)
        gen.requestedTimeToleranceBefore = CMTime(seconds: 1.0, preferredTimescale: 600)
        gen.requestedTimeToleranceAfter = CMTime(seconds: 1.0, preferredTimescale: 600)

        let fractions: [Double] = [0.20, 0.50, 0.80]
        var hashes: [Int: UInt64] = [:]
        for (slotIdx, f) in fractions.enumerated() {
            if Task.isCancelled { return nil }
            let t = CMTime(seconds: max(0.05, dur * f), preferredTimescale: 600)
            if let (cg, _) = try? await gen.image(at: t), let dh = computeCGImageDHash(cg) {
                hashes[slotIdx] = dh
            }
        }
        // 0 关键帧的损坏/无画面视频直接过滤，不进入后续 Metal 解码
        guard !hashes.isEmpty else { return nil }

        return VideoFeatureRecord(
            meta: meta,
            duration: dur,
            width: width,
            height: height,
            bitrateKbps: bitrateKbps,
            keyframeHashes: hashes
        )
    }

    private static func computeCGImageDHash(_ cg: CGImage) -> UInt64? {
        let cs = CGColorSpaceCreateDeviceGray()
        var dBuf = [UInt8](repeating: 0, count: 9 * 8)
        let ok: Bool = dBuf.withUnsafeMutableBytes { ptr in
            guard let base = ptr.baseAddress,
                  let ctx = CGContext(data: base, width: 9, height: 8, bitsPerComponent: 8, bytesPerRow: 9, space: cs, bitmapInfo: CGImageAlphaInfo.none.rawValue) else {
                return false
            }
            ctx.setFillColor(gray: 1.0, alpha: 1.0)
            ctx.fill(CGRect(x: 0, y: 0, width: 9, height: 8))
            ctx.interpolationQuality = .low
            ctx.draw(cg, in: CGRect(x: 0, y: 0, width: 9, height: 8))
            return true
        }
        guard ok else { return nil }
        var dHash: UInt64 = 0
        var bit = 0
        for y in 0..<8 {
            let row = y * 9
            for x in 0..<8 {
                if dBuf[row + x] > dBuf[row + x + 1] { dHash |= (1 << bit) }
                bit += 1
            }
        }
        return dHash
    }

    private static func scanSimilarVideos(
        roots: [URL],
        config: DuplicateScanConfig,
        startedAt: CFAbsoluteTime,
        onProgress: (@Sendable (DuplicateScanProgress) -> Void)?
    ) async -> DuplicateScanReport {
        let exts = config.allowedExtensions.isEmpty ? videoExtensions : config.allowedExtensions
        let collected = collectRegularFiles(roots: roots, config: config, filterExtensions: exts, onProgress: onProgress)
        if Task.isCancelled {
            return cancelledReport(mode: .similarVideos, scanned: collected.files.count, skippedCloud: collected.skippedCloud, startedAt: startedAt)
        }
        guard collected.files.count > 1 else {
            return DuplicateScanReport(mode: .similarVideos, groups: [], totalScannedFiles: collected.files.count, skippedCloudDatalessCount: collected.skippedCloud, elapsedSeconds: CFAbsoluteTimeGetCurrent() - startedAt, wasCancelled: false)
        }

        let total = collected.files.count
        onProgress?(DuplicateScanProgress(stage: L("视频时长与关键帧初筛", "Video Duration & Keyframe Screening"), scannedCount: 0, totalCount: total, detail: L("正在解析 \(total) 个视频元数据与关键帧…", "Analyzing metadata & keyframes for \(total) videos…")))

        var records: [VideoFeatureRecord] = []
        records.reserveCapacity(total)
        for (idx, meta) in collected.files.enumerated() {
            if Task.isCancelled { break }
            if let rec = await extractVideoFeatures(meta) {
                records.append(rec)
            }
            onProgress?(DuplicateScanProgress(stage: L("视频时长与关键帧初筛", "Video Duration & Keyframe Screening"), scannedCount: idx + 1, totalCount: total, detail: meta.url.lastPathComponent))
        }

        if Task.isCancelled || records.count < 2 {
            return DuplicateScanReport(mode: .similarVideos, groups: [], totalScannedFiles: total, skippedCloudDatalessCount: collected.skippedCloud, elapsedSeconds: CFAbsoluteTimeGetCurrent() - startedAt, wasCancelled: Task.isCancelled)
        }

        // 筛选候选对：时长相差 ≤ max(5s, 12%) 且按槽位对齐的关键帧平均 dHash 相似度 ≥ 0.60
        var candidatePairs: [(Int, Int)] = []
        for i in 0..<records.count {
            for j in (i + 1)..<records.count {
                let a = records[i], b = records[j]
                let durTol = max(5.0, max(a.duration, b.duration) * 0.12)
                guard abs(a.duration - b.duration) <= durTol else { continue }
                var hashSimSum = 0.0
                var commonSlots = 0
                for (slot, ha) in a.keyframeHashes {
                    if let hb = b.keyframeHashes[slot] {
                        let dist = Double((ha ^ hb).nonzeroBitCount)
                        hashSimSum += 1.0 - (dist / 64.0)
                        commonSlots += 1
                    }
                }
                let minRequiredSlots = (a.keyframeHashes.count >= 2 && b.keyframeHashes.count >= 2) ? 2 : 1
                guard commonSlots >= minRequiredSlots else { continue }
                let avgHashSim = hashSimSum / Double(commonSlots)
                if avgHashSim < 0.60 { continue }
                candidatePairs.append((i, j))
            }
        }

        var uf = DisjointSet(count: records.count)
        var pairSSIMs: [Int: [Double]] = [:]
        var edgeSSIM: [UInt64: Double] = [:]

        onProgress?(DuplicateScanProgress(stage: L("零拷贝 Metal GPU SSIM 终验", "Zero-Copy Metal GPU SSIM Verification"), scannedCount: 0, totalCount: candidatePairs.count, detail: L("正在用 Metal GPU 核验 \(candidatePairs.count) 对候选视频…", "Verifying \(candidatePairs.count) candidate video pairs on Metal GPU…")))

        for (pIdx, (i, j)) in candidatePairs.enumerated() {
            if Task.isCancelled { break }
            let a = records[i], b = records[j]
            onProgress?(DuplicateScanProgress(stage: L("零拷贝 Metal GPU SSIM 终验", "Zero-Copy Metal GPU SSIM Verification"), scannedCount: pIdx, totalCount: candidatePairs.count, detail: "\(a.meta.url.lastPathComponent) vs \(b.meta.url.lastPathComponent)"))
            if let res = try? await MetalVideoSSIMComparator.compare(urlA: a.meta.url, urlB: b.meta.url, sampleRate: 0.5, maxDuration: 30.0) {
                if Task.isCancelled { break }
                if res.meanSSIM >= config.similarityThreshold {
                    uf.union(i, j)
                    pairSSIMs[i, default: []].append(res.meanSSIM)
                    pairSSIMs[j, default: []].append(res.meanSSIM)
                    let lo = UInt64(min(i, j)), hi = UInt64(max(i, j))
                    edgeSSIM[(lo << 32) | hi] = res.meanSSIM
                }
            }
            if Task.isCancelled { break }
        }

        var clusters: [Int: [Int]] = [:]
        for i in 0..<records.count { clusters[uf.find(i), default: []].append(i) }

        var groups: [SmartDuplicateGroup] = []
        for (rootIdx, indices) in clusters where indices.count > 1 {
            let scores = indices.flatMap { pairSSIMs[$0] ?? [] }
            let avgSSIM = scores.isEmpty ? config.similarityThreshold : (scores.reduce(0, +) / Double(scores.count))
            let sortedIndices = indices.sorted { ia, ib in
                let ra = records[ia], rb = records[ib]
                let areaA = Int64(ra.width) * Int64(ra.height)
                let areaB = Int64(rb.width) * Int64(rb.height)
                if areaA != areaB { return areaA > areaB }
                if ra.meta.size != rb.meta.size { return ra.meta.size > rb.meta.size }
                return ra.meta.url.path < rb.meta.url.path
            }
            let masterIdx = sortedIndices[0]
            let items = sortedIndices.enumerated().map { offset, idx -> DuplicateCandidateItem in
                let r = records[idx]
                let simToMaster: Double
                if offset == 0 {
                    simToMaster = 1.0
                } else {
                    let lo = UInt64(min(masterIdx, idx)), hi = UInt64(max(masterIdx, idx))
                    simToMaster = edgeSSIM[(lo << 32) | hi] ?? avgSSIM
                }
                return DuplicateCandidateItem(
                    url: r.meta.url,
                    fileSize: r.meta.size,
                    creationDate: r.meta.creationDate,
                    modificationDate: r.meta.modificationDate,
                    pixelWidth: r.width > 0 ? r.width : nil,
                    pixelHeight: r.height > 0 ? r.height : nil,
                    durationSeconds: r.duration,
                    bitrateKbps: r.bitrateKbps > 0 ? r.bitrateKbps : nil,
                    similarityToMaster: simToMaster,
                    extraSummary: r.meta.ext.uppercased()
                )
            }
            groups.append(SmartDuplicateGroup(
                id: "vid-\(rootIdx)-\(items.first?.url.lastPathComponent ?? "")",
                mode: .similarVideos,
                similarity: avgSSIM,
                matchReason: String(format: L("零拷贝 Metal GPU SSIM %.1f%%", "Zero-Copy Metal GPU SSIM %.1f%%"), avgSSIM * 100.0),
                items: items
            ))
        }

        groups.sort { $0.reclaimableBytes > $1.reclaimableBytes }
        return DuplicateScanReport(
            mode: .similarVideos,
            groups: groups,
            totalScannedFiles: total,
            skippedCloudDatalessCount: collected.skippedCloud,
            elapsedSeconds: CFAbsoluteTimeGetCurrent() - startedAt,
            wasCancelled: Task.isCancelled,
            scannedThreshold: config.similarityThreshold
        )
    }

    // MARK: - 5. Similar Audio (Exact Hash + Normalized Metadata / Duration)

    private struct AudioMetaRecord {
        let meta: ScannedFileMeta
        let duration: Double
        let bitrateKbps: Int
    }

    private static func scanSimilarAudio(
        roots: [URL],
        config: DuplicateScanConfig,
        startedAt: CFAbsoluteTime,
        onProgress: (@Sendable (DuplicateScanProgress) -> Void)?
    ) async -> DuplicateScanReport {
        let exts = config.allowedExtensions.isEmpty ? audioExtensions : config.allowedExtensions
        let collected = collectRegularFiles(roots: roots, config: config, filterExtensions: exts, onProgress: onProgress)
        if Task.isCancelled {
            return cancelledReport(mode: .similarAudio, scanned: collected.files.count, skippedCloud: collected.skippedCloud, startedAt: startedAt)
        }
        guard collected.files.count > 1 else {
            return DuplicateScanReport(mode: .similarAudio, groups: [], totalScannedFiles: collected.files.count, skippedCloudDatalessCount: collected.skippedCloud, elapsedSeconds: CFAbsoluteTimeGetCurrent() - startedAt, wasCancelled: false)
        }

        let total = collected.files.count
        var groups: [SmartDuplicateGroup] = []
        var exactMatchedPaths = Set<String>()

        // Stage 1: 体积 + 快速指纹 + SHA-256 精确哈希去重（即使完全没有元数据或改名也能 100% 检出）
        onProgress?(DuplicateScanProgress(stage: L("音频精确哈希核验", "Exact Audio Hash Verification"), scannedCount: 0, totalCount: total, detail: L("正在核验同体积音频精确哈希…", "Verifying exact hashes for same-size audio files…")))
        var bySize: [Int64: [ScannedFileMeta]] = [:]
        for f in collected.files { bySize[f.size, default: []].append(f) }
        for bucket in bySize.values where bucket.count > 1 {
            if Task.isCancelled { break }
            var byQuick: [String: [ScannedFileMeta]] = [:]
            for meta in bucket {
                if Task.isCancelled { break }
                if let fp = try? HashEngine.quickFingerprint(url: meta.url, fileSize: meta.size) {
                    byQuick[fp, default: []].append(meta)
                }
            }
            for qBucket in byQuick.values where qBucket.count > 1 {
                if Task.isCancelled { break }
                var byFull: [String: [ScannedFileMeta]] = [:]
                for meta in qBucket {
                    if Task.isCancelled { break }
                    if let sha = try? HashEngine.sha256Stream(url: meta.url, isCancelled: { Task.isCancelled }) {
                        byFull[sha, default: []].append(meta)
                    }
                }
                for (sha, dupes) in byFull where dupes.count > 1 {
                    let items = dupes.sorted { $0.url.path < $1.url.path }.map { m -> DuplicateCandidateItem in
                        exactMatchedPaths.insert(m.url.path)
                        return DuplicateCandidateItem(
                            url: m.url,
                            fileSize: m.size,
                            creationDate: m.creationDate,
                            modificationDate: m.modificationDate,
                            extraSummary: "\(m.ext.uppercased()) · SHA-256: \(sha.prefix(8))…"
                        )
                    }
                    groups.append(SmartDuplicateGroup(
                        id: "aud-exact-\(sha)",
                        mode: .similarAudio,
                        similarity: 1.0,
                        matchReason: L("逐字节完全一致 (SHA-256)", "Byte-for-byte identical (SHA-256)"),
                        items: items
                    ))
                }
            }
        }

        if Task.isCancelled {
            return cancelledReport(mode: .similarAudio, scanned: total, skippedCloud: collected.skippedCloud, startedAt: startedAt)
        }

        // Stage 2: 跨格式元数据 + 时长滑窗聚类（防 ±2s 固定分桶边界断崖与短纯数字文件名误判）
        var byNameKey: [String: [AudioMetaRecord]] = [:]
        for (idx, meta) in collected.files.enumerated() {
            if Task.isCancelled { break }
            if exactMatchedPaths.contains(meta.url.path) { continue }
            let asset = AVURLAsset(url: meta.url)
            let dur = (try? await asset.load(.duration)).map { CMTimeGetSeconds($0) } ?? 0
            guard dur.isFinite, dur > 0 else { continue }

            var titleStr = ""
            var artistStr = ""
            if let items = try? await asset.load(.commonMetadata) {
                for item in items {
                    if item.commonKey == .commonKeyTitle, let s = try? await item.load(.stringValue) {
                        titleStr = s
                    } else if item.commonKey == .commonKeyArtist, let s = try? await item.load(.stringValue) {
                        artistStr = s
                    }
                }
            }
            var kbps = 0
            if let tracks = try? await asset.loadTracks(withMediaType: .audio), let t = tracks.first,
               let rate = try? await t.load(.estimatedDataRate), rate.isFinite, rate > 0 {
                kbps = Int((rate / 1000.0).rounded())
            }

            let baseTitle = titleStr.isEmpty ? meta.url.deletingPathExtension().lastPathComponent : titleStr
            let normTitle = normalizeAudioToken(baseTitle)
            let normArtist = normalizeAudioToken(artistStr)
            // 拦截过短或无艺术家时的纯数字曲目名（如 01.mp3 / 01.wav / 002.flac）防止大面积误匹配
            guard normTitle.count >= 3 else { continue }
            if normArtist.isEmpty && normTitle.allSatisfy(\.isNumber) { continue }

            let nameKey = "\(normArtist)|\(normTitle)"
            byNameKey[nameKey, default: []].append(AudioMetaRecord(meta: meta, duration: dur, bitrateKbps: kbps))

            if (idx + 1) % 20 == 0 || idx + 1 == total {
                onProgress?(DuplicateScanProgress(stage: L("扫描音频元数据与时长", "Scanning Audio Metadata & Duration"), scannedCount: idx + 1, totalCount: total, detail: meta.url.lastPathComponent))
            }
        }

        for (nameKey, records) in byNameKey where records.count > 1 {
            // 按时长排序后做 ≤ 2.0s 滑窗聚类（锚点跨度上限 4.0s 防链式漂移）
            let sorted = records.sorted { $0.duration < $1.duration }
            var clusters: [[AudioMetaRecord]] = []
            var current: [AudioMetaRecord] = [sorted[0]]
            for i in 1..<sorted.count {
                let prev = sorted[i - 1]
                let anchor = current[0]
                let cur = sorted[i]
                if abs(cur.duration - prev.duration) <= 2.0 && abs(cur.duration - anchor.duration) <= 4.0 {
                    current.append(cur)
                } else {
                    if current.count > 1 { clusters.append(current) }
                    current = [cur]
                }
            }
            if current.count > 1 { clusters.append(current) }

            for (cIdx, cluster) in clusters.enumerated() {
                let items = cluster.sorted { a, b in
                    if a.bitrateKbps != b.bitrateKbps { return a.bitrateKbps > b.bitrateKbps }
                    return a.meta.size > b.meta.size
                }.map { r in
                    DuplicateCandidateItem(
                        url: r.meta.url,
                        fileSize: r.meta.size,
                        creationDate: r.meta.creationDate,
                        modificationDate: r.meta.modificationDate,
                        durationSeconds: r.duration,
                        bitrateKbps: r.bitrateKbps > 0 ? r.bitrateKbps : nil,
                        extraSummary: r.meta.ext.uppercased()
                    )
                }
                groups.append(SmartDuplicateGroup(
                    id: "aud-\(nameKey)-\(cIdx)",
                    mode: .similarAudio,
                    similarity: 0.96,
                    matchReason: L("曲目名称 / 艺术家与时长匹配（支持跨格式）", "Matched by track title, artist & duration (cross-format)"),
                    items: items
                ))
            }
        }

        groups.sort { $0.reclaimableBytes > $1.reclaimableBytes }
        return DuplicateScanReport(
            mode: .similarAudio,
            groups: groups,
            totalScannedFiles: total,
            skippedCloudDatalessCount: collected.skippedCloud,
            elapsedSeconds: CFAbsoluteTimeGetCurrent() - startedAt,
            wasCancelled: Task.isCancelled
        )
    }

    // MARK: - Helpers

    private struct FileInodeKey: Hashable {
        let dev: dev_t
        let ino: ino_t
    }

    private struct ScannedFileMeta: Sendable {
        let url: URL
        let size: Int64
        let ext: String
        let creationDate: Date?
        let modificationDate: Date?
    }

    private struct CollectedFiles {
        let files: [ScannedFileMeta]
        let skippedCloud: Int
    }

    private struct ExcludedDirRule: Sendable {
        let key: String
        let caseSensitive: Bool
    }

    private static func normalizeExcludedRoots(_ urls: [URL]) -> [ExcludedDirRule] {
        var out: [ExcludedDirRule] = []
        for u in urls {
            let resolved = u.resolvingSymlinksInPath().standardizedFileURL
            let caseSensitive = (try? resolved.resourceValues(forKeys: [.volumeSupportsCaseSensitiveNamesKey]).volumeSupportsCaseSensitiveNames) ?? false
            let p = resolved.path.hasSuffix("/") ? resolved.path : resolved.path + "/"
            out.append(ExcludedDirRule(key: caseSensitive ? p : p.lowercased(), caseSensitive: caseSensitive))
        }
        return out
    }

    private static func isExcludedDirectory(_ url: URL, rules: [ExcludedDirRule]) -> Bool {
        guard !rules.isEmpty else { return false }
        let resolvedPath = url.resolvingSymlinksInPath().standardizedFileURL.path
        let withSlash = resolvedPath.hasSuffix("/") ? resolvedPath : resolvedPath + "/"
        let lowerWithSlash = withSlash.lowercased()
        for r in rules {
            let cand = r.caseSensitive ? withSlash : lowerWithSlash
            if cand == r.key || cand.hasPrefix(r.key) {
                return true
            }
        }
        return false
    }

    private static func collectRegularFiles(
        roots: [URL],
        config: DuplicateScanConfig,
        filterExtensions: Set<String>?,
        onProgress: (@Sendable (DuplicateScanProgress) -> Void)?
    ) -> CollectedFiles {
        // 若单根目录且无排除目录且未要求强制重扫，优先复用 DiskAnalysisScanCache 扁平清单（0ms 跳过第 1 阶段目录遍历）
        if !config.bypassScanCache && roots.count == 1 && config.excludedRoots.isEmpty,
           let cached = DiskAnalysisScanCache.shared.flatFiles(under: roots[0].path) {
            let rootPrefix = DiskAnalysisScanCache.canonicalPath(roots[0].path)
            let rootPrefixSlash = rootPrefix == "/" ? "/" : (rootPrefix + "/")
            var files: [ScannedFileMeta] = []
            var skippedCloud = 0
            files.reserveCapacity(min(cached.files.count, 4096))
            for f in cached.files {
                if Task.isCancelled { break }
                if f.isSymlink { continue }
                if f.isDataless {
                    skippedCloud += 1
                    continue
                }
                if config.ignoreSystemJunk && systemJunkNames.contains(f.name) { continue }
                let rel = f.path.hasPrefix(rootPrefixSlash) ? String(f.path.dropFirst(rootPrefixSlash.count)) : f.name
                let comps = rel.split(separator: "/")
                if config.ignoreHiddenFiles && comps.contains(where: { $0.hasPrefix(".") }) { continue }
                // 跳过 macOS 包目录（.app/.bundle 等）内部文件，与 FileManager .skipsPackageDescendants 一致
                if comps.count > 1 && comps.dropLast().contains(where: { comp in
                    guard let dotIdx = comp.lastIndex(of: ".") else { return false }
                    let ext = String(comp[comp.index(after: dotIdx)...]).lowercased()
                    return packageExtensions.contains(ext)
                }) { continue }

                guard f.logicalBytes >= config.minimumFileSize else { continue }
                if let allowed = filterExtensions, !allowed.contains(f.ext) { continue }

                let fileURL = URL(fileURLWithPath: f.path).standardizedFileURL
                let mdate = f.mtime > 0 ? Date(timeIntervalSince1970: TimeInterval(f.mtime)) : nil
                files.append(ScannedFileMeta(
                    url: fileURL,
                    size: f.logicalBytes,
                    ext: f.ext,
                    creationDate: mdate,
                    modificationDate: mdate
                ))
            }
            onProgress?(DuplicateScanProgress(
                stage: L("⚡ 复用磁盘分析缓存", "⚡ Reused Disk Analysis Cache"),
                scannedCount: files.count,
                totalCount: files.count,
                detail: L("已从共享缓存载入 \(files.count) 个候选文件", "Loaded \(files.count) candidate files from shared cache")
            ))
            return CollectedFiles(files: files, skippedCloud: skippedCloud)
        }

        let fm = FileManager.default
        let excludedRules = normalizeExcludedRoots(config.excludedRoots)
        var files: [ScannedFileMeta] = []
        var seenPaths = Set<String>()
        var seenInodes = Set<FileInodeKey>()
        var skippedCloud = 0
        var enumOpts: FileManager.DirectoryEnumerationOptions = [.skipsPackageDescendants]
        if config.ignoreHiddenFiles { enumOpts.insert(.skipsHiddenFiles) }

        for root in roots {
            if Task.isCancelled { break }
            if isExcludedDirectory(root, rules: excludedRules) { continue }
            guard let enumerator = fm.enumerator(
                at: root,
                includingPropertiesForKeys: [.creationDateKey, .contentModificationDateKey],
                options: enumOpts,
                errorHandler: { _, _ in true }
            ) else { continue }

            for case let url as URL in enumerator {
                if Task.isCancelled { break }
                let name = url.lastPathComponent
                if config.ignoreSystemJunk && systemJunkNames.contains(name) { continue }
                // 严格使用 lstat 仅收录常规文件，遇到被忽略的目录立刻 skipDescendants() 避免无谓遍历
                var st = stat()
                guard lstat(url.path, &st) == 0 else { continue }
                let ftype = st.st_mode & S_IFMT
                if ftype == S_IFDIR {
                    if isExcludedDirectory(url, rules: excludedRules) {
                        enumerator.skipDescendants()
                    }
                    continue
                }
                guard ftype == S_IFREG else { continue }
                if CloudGuard.isDatalessOrSymlinkTargetDataless(url) {
                    skippedCloud += 1
                    continue
                }
                let size = Int64(st.st_size)
                guard size >= config.minimumFileSize else { continue }

                let ext = url.pathExtension.lowercased()
                if let allowed = filterExtensions, !allowed.contains(ext) { continue }

                let inodeKey = FileInodeKey(dev: st.st_dev, ino: st.st_ino)
                if !seenInodes.insert(inodeKey).inserted { continue }

                let stdURL = url.standardizedFileURL
                if !seenPaths.insert(stdURL.path).inserted { continue }

                let vals = try? url.resourceValues(forKeys: [.creationDateKey, .contentModificationDateKey])
                files.append(ScannedFileMeta(
                    url: stdURL,
                    size: size,
                    ext: ext,
                    creationDate: vals?.creationDate,
                    modificationDate: vals?.contentModificationDate
                ))
                if files.count % 250 == 0 {
                    onProgress?(DuplicateScanProgress(stage: L("遍历文件目录", "Scanning Directories"), scannedCount: files.count, totalCount: 0, detail: L("已发现 \(files.count) 个本地候选文件…", "Found \(files.count) local candidate files…")))
                }
            }
        }
        return CollectedFiles(files: files, skippedCloud: skippedCloud)
    }

    private static func readImageDimensions(_ url: URL) -> (width: Int, height: Int)? {
        guard let src = CGImageSourceCreateWithURL(url as CFURL, nil),
              let props = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any],
              let w = props[kCGImagePropertyPixelWidth] as? Int,
              let h = props[kCGImagePropertyPixelHeight] as? Int,
              w > 0, h > 0 else { return nil }
        return (w, h)
    }

    private static func normalizeAudioToken(_ raw: String) -> String {
        let lower = raw.lowercased()
        let cleaned = lower.unicodeScalars.filter { CharacterSet.alphanumerics.contains($0) }
        return String(String.UnicodeScalarView(cleaned))
    }

    /// 规范化、按 (st_dev, st_ino) 去重，并裁剪互为父子包含的重叠根目录（防大小写变体、符号链接与嵌套根目录自重复）
    private static func deduplicateRoots(_ roots: [URL]) -> [URL] {
        struct CanonicalRoot {
            let url: URL
            let path: String
            let key: String
            let inode: FileInodeKey
        }
        var candidates: [CanonicalRoot] = []
        var seenInodes = Set<FileInodeKey>()
        for r in roots {
            let resolved = r.resolvingSymlinksInPath().standardizedFileURL
            var st = stat()
            guard lstat(resolved.path, &st) == 0, (st.st_mode & S_IFMT) == S_IFDIR else { continue }
            let inode = FileInodeKey(dev: st.st_dev, ino: st.st_ino)
            if !seenInodes.insert(inode).inserted { continue }
            let caseSensitive = (try? resolved.resourceValues(forKeys: [.volumeSupportsCaseSensitiveNamesKey]).volumeSupportsCaseSensitiveNames) ?? false
            let p = resolved.path.hasSuffix("/") ? resolved.path : resolved.path + "/"
            let cmpKey = caseSensitive ? p : p.lowercased()
            candidates.append(CanonicalRoot(url: resolved, path: p, key: cmpKey, inode: inode))
        }
        // 路径更短的祖先目录优先保留，自动剔除已被祖先目录覆盖的子目录
        candidates.sort { $0.key.count < $1.key.count }
        var kept: [CanonicalRoot] = []
        for cand in candidates {
            let coveredByAncestor = kept.contains { ancestor in
                cand.key.hasPrefix(ancestor.key)
            }
            if !coveredByAncestor {
                kept.append(cand)
            }
        }
        return kept.map(\.url)
    }

    private static func cancelledReport(mode: DuplicateScanMode, scanned: Int, skippedCloud: Int, startedAt: CFAbsoluteTime) -> DuplicateScanReport {
        DuplicateScanReport(
            mode: mode,
            groups: [],
            totalScannedFiles: scanned,
            skippedCloudDatalessCount: skippedCloud,
            elapsedSeconds: CFAbsoluteTimeGetCurrent() - startedAt,
            wasCancelled: true
        )
    }
}

private struct DisjointSet {
    private var parent: [Int]
    init(count: Int) { self.parent = Array(0..<count) }
    mutating func find(_ x: Int) -> Int {
        var r = x
        while parent[r] != r { r = parent[r] }
        var cur = x
        while parent[cur] != r {
            let next = parent[cur]
            parent[cur] = r
            cur = next
        }
        return r
    }
    mutating func union(_ a: Int, _ b: Int) {
        let ra = find(a), rb = find(b)
        if ra != rb { parent[rb] = ra }
    }
}
