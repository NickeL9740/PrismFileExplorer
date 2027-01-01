import Foundation

// MARK: - 双目录可视化对比与属性保留合并引擎

public struct FolderDirectoryMetadataSnapshot: Sendable {
    public let url: URL
    public let name: String
    public let creationDate: Date?
    public let modificationDate: Date?
    public let fileCount: Int
    public let totalBytes: Int64
    public let tags: [FinderTagEntry]
    public let rating: Int
    public let hasWallpaperRule: Bool

    public static func capture(at url: URL, ignoreSystemMetadata: Bool = true) -> FolderDirectoryMetadataSnapshot {
        let fm = FileManager.default
        let vals = try? url.resourceValues(forKeys: [.creationDateKey, .contentModificationDateKey])
        var fileCount = 0
        var totalBytes: Int64 = 0

        if let en = fm.enumerator(
            at: url,
            includingPropertiesForKeys: [.isRegularFileKey, .isPackageKey, .isSymbolicLinkKey, .fileSizeKey],
            options: [.skipsPackageDescendants]
        ) {
            for case let item as URL in en {
                guard let iv = try? item.resourceValues(forKeys: [.isRegularFileKey, .isPackageKey, .isSymbolicLinkKey, .fileSizeKey]) else {
                    continue
                }
                if iv.isRegularFile == true {
                    if ignoreSystemMetadata && FolderMergeEngine.isSystemMetadataJunk(item) { continue }
                    fileCount += 1
                    totalBytes += Int64(iv.fileSize ?? 0)
                } else if iv.isPackage == true || iv.isSymbolicLink == true {
                    fileCount += 1
                    totalBytes += Int64(iv.fileSize ?? 0)
                }
            }
        }

        let tags = FileMetadataTagService.readTags(for: url)
        let rating = FileRatingStore.shared.rating(for: url)
        let stdPath = url.standardizedFileURL.path
        let hasWallpaper = ThemeConfig.load().directoryWallpaperRules.contains {
            URL(fileURLWithPath: $0.directoryPath).standardizedFileURL.path == stdPath
        }

        return FolderDirectoryMetadataSnapshot(
            url: url,
            name: url.lastPathComponent,
            creationDate: vals?.creationDate,
            modificationDate: vals?.contentModificationDate,
            fileCount: fileCount,
            totalBytes: totalBytes,
            tags: tags,
            rating: rating,
            hasWallpaperRule: hasWallpaper
        )
    }
}

public enum FolderMergeHostSide: Equatable, Sendable {
    case left
    case right
    case custom(URL)
}

public enum FolderNamePolicy: Equatable, Sendable {
    case keepLeft
    case keepRight
    case custom(String)
}

public enum FolderDatePolicy: String, CaseIterable, Sendable {
    case keepEarlier
    case keepLater
    case keepLeft
    case keepRight
    case useMergeTime

    public var localizedName: String {
        switch self {
        case .keepEarlier: return L("自动取较早时间（推荐）", "Earlier Date (Recommended)")
        case .keepLater: return L("自动取较新时间", "Later Date")
        case .keepLeft: return L("保留左侧时间", "Keep Left Date")
        case .keepRight: return L("保留右侧时间", "Keep Right Date")
        case .useMergeTime: return L("使用本次合并时间", "Use Current Time")
        }
    }
}

public struct FolderMergeHostOptions: Sendable {
    public var hostSide: FolderMergeHostSide
    public var namePolicy: FolderNamePolicy
    public var creationDatePolicy: FolderDatePolicy
    public var modificationDatePolicy: FolderDatePolicy
    public var preserveTags: Bool
    public var preserveRatings: Bool
    public var preserveWallpaperRule: Bool
    public var trashSkippedConflictsOnMove: Bool
    public var ignoreSystemMetadata: Bool

    public init(
        hostSide: FolderMergeHostSide = .right,
        namePolicy: FolderNamePolicy = .keepRight,
        creationDatePolicy: FolderDatePolicy = .keepEarlier,
        modificationDatePolicy: FolderDatePolicy = .keepLater,
        preserveTags: Bool = true,
        preserveRatings: Bool = true,
        preserveWallpaperRule: Bool = true,
        trashSkippedConflictsOnMove: Bool = true,
        ignoreSystemMetadata: Bool = true
    ) {
        self.hostSide = hostSide
        self.namePolicy = namePolicy
        self.creationDatePolicy = creationDatePolicy
        self.modificationDatePolicy = modificationDatePolicy
        self.preserveTags = preserveTags
        self.preserveRatings = preserveRatings
        self.preserveWallpaperRule = preserveWallpaperRule
        self.trashSkippedConflictsOnMove = trashSkippedConflictsOnMove
        self.ignoreSystemMetadata = ignoreSystemMetadata
    }
}

public struct FolderCompareFileSnapshot: Sendable {
    public let url: URL
    public let size: Int64
    public let creationDate: Date?
    public let modificationDate: Date?
    public let kind: MergeItemKind
    public let sha256: String?
}

public enum FolderDiffStatus: String, Sendable {
    case leftOnly
    case rightOnly
    case identical
    case conflict
}

public enum FolderItemDecision: String, CaseIterable, Sendable {
    case moveOrCopyToHost
    case keepHostOnly
    case keepLeft
    case keepRight
    case keepBoth
    case cleanIdentical
    case skipLeaveInPlace

    public func localizedLabel(hostSide: FolderMergeHostSide, moveMode: Bool, trashConflicts: Bool) -> String {
        switch self {
        case .moveOrCopyToHost:
            switch hostSide {
            case .left:
                return moveMode ? L("← 移入左侧本体", "← Move to Left") : L("← 复制到左侧", "← Copy to Left")
            case .right:
                return moveMode ? L("→ 移入右侧本体", "→ Move to Right") : L("→ 复制到右侧", "→ Copy to Right")
            case .custom:
                return moveMode ? L("↓ 移入新目录", "↓ Move to Target") : L("↓ 复制到新目录", "↓ Copy to Target")
            }
        case .keepHostOnly:
            return L("✓ 已在本体中", "✓ Already in Host")
        case .keepLeft:
            if moveMode {
                return trashConflicts ? L("保留左（右入废纸篓）", "Keep Left (Trash Right)") : L("保留左（右留原处）", "Keep Left (Keep Right)")
            }
            return L("保留左侧版本", "Keep Left Version")
        case .keepRight:
            if moveMode {
                return trashConflicts ? L("保留右（左入废纸篓）", "Keep Right (Trash Left)") : L("保留右（左留原处）", "Keep Right (Keep Left)")
            }
            return L("保留右侧版本", "Keep Right Version")
        case .keepBoth:
            return L("两者都保留（自动重命名）", "Keep Both (Auto-Rename)")
        case .cleanIdentical:
            return moveMode ? L("✓ 完全一致 · 清理冗余", "✓ Identical · Clean Duplicate") : L("✓ 完全一致 · 跳过", "✓ Identical · Skip")
        case .skipLeaveInPlace:
            return L("暂不处理（留在原处）", "Skip (Leave in Place)")
        }
    }
}

public struct FolderDiffItem: Identifiable, Sendable {
    public let id: UUID
    public let relativePath: String
    public let left: FolderCompareFileSnapshot?
    public let right: FolderCompareFileSnapshot?
    public let status: FolderDiffStatus
    public var decision: FolderItemDecision
    public let isCaseCollisionProtected: Bool

    public init(
        id: UUID = UUID(),
        relativePath: String,
        left: FolderCompareFileSnapshot?,
        right: FolderCompareFileSnapshot?,
        status: FolderDiffStatus,
        decision: FolderItemDecision,
        isCaseCollisionProtected: Bool = false
    ) {
        self.id = id
        self.relativePath = relativePath
        self.left = left
        self.right = right
        self.status = status
        self.decision = decision
        self.isCaseCollisionProtected = isCaseCollisionProtected
    }
}

public enum FolderComparePreset: String, CaseIterable, Sendable {
    case mergeMissing
    case smartMerge
    case keepBoth
    case preferLeft
    case preferRight

    public var localizedName: String {
        switch self {
        case .mergeMissing: return L("合并缺失（保留本体已有）", "Merge Missing Only")
        case .smartMerge: return L("智能合并（推荐）", "Smart Merge (Recommended)")
        case .keepBoth: return L("保留两者（零覆盖）", "Keep Both (No Overwrite)")
        case .preferLeft: return L("以左侧为准", "Prefer Left")
        case .preferRight: return L("以右侧为准", "Prefer Right")
        }
    }
}

public struct FolderComparePlan: Sendable {
    public let leftRoot: URL
    public let rightRoot: URL
    public let leftMeta: FolderDirectoryMetadataSnapshot
    public let rightMeta: FolderDirectoryMetadataSnapshot
    public var items: [FolderDiffItem]
    public let ignoredSystemFilesCount: Int
    public let caseCollisionWarnings: [String]

    public init(
        leftRoot: URL,
        rightRoot: URL,
        leftMeta: FolderDirectoryMetadataSnapshot,
        rightMeta: FolderDirectoryMetadataSnapshot,
        items: [FolderDiffItem],
        ignoredSystemFilesCount: Int,
        caseCollisionWarnings: [String] = []
    ) {
        self.leftRoot = leftRoot
        self.rightRoot = rightRoot
        self.leftMeta = leftMeta
        self.rightMeta = rightMeta
        self.items = items
        self.ignoredSystemFilesCount = ignoredSystemFilesCount
        self.caseCollisionWarnings = caseCollisionWarnings
    }
}

public struct FolderCompareExecutionReport: Sendable {
    public let finalDirectoryURL: URL
    public let movedOrCopiedCount: Int
    public let overwrittenCount: Int
    public let renamedCount: Int
    public let identicalCleanedCount: Int
    public let trashedConflictCount: Int
    public let skippedCount: Int
    public let removedNonHostFolder: Bool
    public let appliedCreationDate: Date?
    public let appliedModificationDate: Date?
    public let errors: [String]
}

public enum FolderCompareMergeEngine {

    private static func scanDirectorySnapshots(
        root: URL,
        caseSensitive: Bool,
        ignoreSystemMetadata: Bool
    ) -> (entries: [String: [(relPath: String, snapshot: FolderCompareFileSnapshot)]], ignoredCount: Int) {
        let fm = FileManager.default
        var entries: [String: [(relPath: String, snapshot: FolderCompareFileSnapshot)]] = [:]
        var ignoredCount = 0
        guard let enumerator = fm.enumerator(
            at: root,
            includingPropertiesForKeys: [.isRegularFileKey, .isPackageKey, .isSymbolicLinkKey, .fileSizeKey, .creationDateKey, .contentModificationDateKey],
            options: [.skipsPackageDescendants]
        ) else {
            return (entries, 0)
        }

        for case let url as URL in enumerator {
            guard let vals = try? url.resourceValues(forKeys: [.isRegularFileKey, .isPackageKey, .isSymbolicLinkKey, .fileSizeKey, .creationDateKey, .contentModificationDateKey]) else {
                continue
            }
            let kind: MergeItemKind
            if vals.isSymbolicLink == true {
                kind = .symlink
            } else if vals.isPackage == true {
                kind = .package
            } else if vals.isRegularFile == true {
                if ignoreSystemMetadata && FolderMergeEngine.isSystemMetadataJunk(url) {
                    ignoredCount += 1
                    continue
                }
                kind = .regularFile
            } else {
                continue
            }
            guard let rel = FolderMergeEngine.safeRelativePath(of: url, under: root) else { continue }
            let key = caseSensitive ? rel : rel.lowercased()
            let snap = FolderCompareFileSnapshot(
                url: url,
                size: Int64(vals.fileSize ?? 0),
                creationDate: vals.creationDate,
                modificationDate: vals.contentModificationDate,
                kind: kind,
                sha256: nil
            )
            entries[key, default: []].append((rel, snap))
        }
        return (entries, ignoredCount)
    }

    /// 扫描并生成左右双目录逐项差异对比方案（自动忽略 .DS_Store 等系统垃圾、防止跨大小写敏感度卷静默覆盖）
    public static func planComparison(
        left: URL,
        right: URL,
        hostSide: FolderMergeHostSide = .right,
        preset: FolderComparePreset = .smartMerge,
        ignoreSystemMetadata: Bool = true
    ) -> FolderComparePlan {
        let leftMeta = FolderDirectoryMetadataSnapshot.capture(at: left, ignoreSystemMetadata: ignoreSystemMetadata)
        let rightMeta = FolderDirectoryMetadataSnapshot.capture(at: right, ignoreSystemMetadata: ignoreSystemMetadata)

        let caseSensitive = FolderMergeEngine.volumeCaseSensitive(at: left) && FolderMergeEngine.volumeCaseSensitive(at: right)
        let leftScan = scanDirectorySnapshots(root: left, caseSensitive: caseSensitive, ignoreSystemMetadata: ignoreSystemMetadata)
        let rightScan = scanDirectorySnapshots(root: right, caseSensitive: caseSensitive, ignoreSystemMetadata: ignoreSystemMetadata)

        let allKeys = Set(leftScan.entries.keys).union(rightScan.entries.keys)
        var items: [FolderDiffItem] = []
        var caseCollisionWarnings: [String] = []
        items.reserveCapacity(allKeys.count)

        let fm = FileManager.default
        for key in allKeys {
            let lList = leftScan.entries[key] ?? []
            let rList = rightScan.entries[key] ?? []

            if lList.count > 1 || rList.count > 1 {
                let names = (lList.map(\.relPath) + rList.map(\.relPath)).joined(separator: ", ")
                caseCollisionWarnings.append(L("检测到跨大小写卷同名碰撞（\(names)），已强制全部保留防止静默覆盖", "Cross-case-sensitivity collision detected (\(names)); forced Keep Both to prevent silent overwrite"))
                for (idx, lPair) in lList.enumerated() {
                    let pairedRight = (idx == 0) ? rList.first?.snapshot : nil
                    let status: FolderDiffStatus = (pairedRight != nil) ? .conflict : .leftOnly
                    items.append(FolderDiffItem(relativePath: lPair.relPath, left: lPair.snapshot, right: pairedRight, status: status, decision: .keepBoth, isCaseCollisionProtected: true))
                }
                for rPair in rList.dropFirst(lList.isEmpty ? 0 : 1) {
                    items.append(FolderDiffItem(relativePath: rPair.relPath, left: nil, right: rPair.snapshot, status: .rightOnly, decision: .keepBoth, isCaseCollisionProtected: true))
                }
                continue
            }

            let lPair = lList.first
            let rPair = rList.first
            let relPath = rPair?.relPath ?? lPair?.relPath ?? key

            switch (lPair?.snapshot, rPair?.snapshot) {
            case (let l?, nil):
                items.append(FolderDiffItem(relativePath: relPath, left: l, right: nil, status: .leftOnly, decision: .moveOrCopyToHost))
            case (nil, let r?):
                items.append(FolderDiffItem(relativePath: relPath, left: nil, right: r, status: .rightOnly, decision: .moveOrCopyToHost))
            case (var l?, var r?):
                var identical = false
                if l.kind == .symlink && r.kind == .symlink {
                    let lt = try? fm.destinationOfSymbolicLink(atPath: l.url.path)
                    let rt = try? fm.destinationOfSymbolicLink(atPath: r.url.path)
                    identical = (lt != nil && lt == rt)
                } else if l.kind == .regularFile && r.kind == .regularFile && l.size == r.size {
                    if !CloudGuard.isDatalessOrSymlinkTargetDataless(l.url) && !CloudGuard.isDatalessOrSymlinkTargetDataless(r.url) {
                        if let lh = try? HashEngine.sha256Stream(url: l.url),
                           let rh = try? HashEngine.sha256Stream(url: r.url) {
                            l = FolderCompareFileSnapshot(url: l.url, size: l.size, creationDate: l.creationDate, modificationDate: l.modificationDate, kind: l.kind, sha256: lh)
                            r = FolderCompareFileSnapshot(url: r.url, size: r.size, creationDate: r.creationDate, modificationDate: r.modificationDate, kind: r.kind, sha256: rh)
                            identical = (lh == rh)
                        }
                    }
                }
                items.append(FolderDiffItem(
                    relativePath: relPath,
                    left: l,
                    right: r,
                    status: identical ? .identical : .conflict,
                    decision: identical ? .cleanIdentical : .keepRight
                ))
            case (nil, nil):
                break
            }
        }

        items.sort { a, b in
            func rank(_ s: FolderDiffStatus) -> Int {
                switch s {
                case .conflict: return 0
                case .leftOnly, .rightOnly: return 1
                case .identical: return 2
                }
            }
            let ra = rank(a.status), rb = rank(b.status)
            if ra != rb { return ra < rb }
            return a.relativePath.localizedStandardCompare(b.relativePath) == .orderedAscending
        }

        var plan = FolderComparePlan(
            leftRoot: left,
            rightRoot: right,
            leftMeta: leftMeta,
            rightMeta: rightMeta,
            items: items,
            ignoredSystemFilesCount: leftScan.ignoredCount + rightScan.ignoredCount,
            caseCollisionWarnings: caseCollisionWarnings
        )
        applyPreset(preset, to: &plan, hostSide: hostSide)
        return plan
    }

    /// 一键套用批量策略（套用后用户仍可对任意单行手动覆盖 decision；跨大小写碰撞保护项始终锁定为 .keepBoth）
    public static func applyPreset(
        _ preset: FolderComparePreset,
        to plan: inout FolderComparePlan,
        hostSide: FolderMergeHostSide
    ) {
        for idx in plan.items.indices {
            let item = plan.items[idx]
            if item.isCaseCollisionProtected {
                plan.items[idx].decision = .keepBoth
                continue
            }
            switch item.status {
            case .leftOnly:
                plan.items[idx].decision = (hostSide == .left) ? .keepHostOnly : .moveOrCopyToHost
            case .rightOnly:
                plan.items[idx].decision = (hostSide == .right) ? .keepHostOnly : .moveOrCopyToHost
            case .identical:
                plan.items[idx].decision = .cleanIdentical
            case .conflict:
                switch preset {
                case .mergeMissing:
                    switch hostSide {
                    case .left: plan.items[idx].decision = .keepLeft
                    case .right: plan.items[idx].decision = .keepRight
                    case .custom: plan.items[idx].decision = .keepBoth
                    }
                case .smartMerge:
                    let lDate = item.left?.modificationDate ?? .distantPast
                    let rDate = item.right?.modificationDate ?? .distantPast
                    if abs(lDate.timeIntervalSince(rDate)) > 1.0 {
                        plan.items[idx].decision = (lDate > rDate) ? .keepLeft : .keepRight
                    } else {
                        let lSize = item.left?.size ?? 0
                        let rSize = item.right?.size ?? 0
                        if lSize != rSize {
                            plan.items[idx].decision = (lSize > rSize) ? .keepLeft : .keepRight
                        } else {
                            plan.items[idx].decision = (hostSide == .left) ? .keepLeft : .keepRight
                        }
                    }
                case .keepBoth:
                    plan.items[idx].decision = .keepBoth
                case .preferLeft:
                    plan.items[idx].decision = .keepLeft
                case .preferRight:
                    plan.items[idx].decision = .keepRight
                }
            }
        }
    }

    /// 决议最终生效的日期
    public static func resolveDate(policy: FolderDatePolicy, left: Date?, right: Date?, now: Date = Date()) -> Date? {
        switch policy {
        case .keepEarlier:
            switch (left, right) {
            case (let l?, let r?): return min(l, r)
            case (let l?, nil): return l
            case (nil, let r?): return r
            case (nil, nil): return nil
            }
        case .keepLater:
            switch (left, right) {
            case (let l?, let r?): return max(l, r)
            case (let l?, nil): return l
            case (nil, let r?): return r
            case (nil, nil): return nil
            }
        case .keepLeft: return left
        case .keepRight: return right
        case .useMergeTime: return now
        }
    }

    /// 安全执行自定义逐项双目录对比合并，并在最后精确写入本体目录名称、标签、评分、壁纸规则与创建/修改时间
    public static func executeCustomPlan(
        _ plan: FolderComparePlan,
        hostOptions: FolderMergeHostOptions,
        moveMode: Bool,
        progress: ((Int, Int) -> Void)? = nil,
        isCancelled: (() -> Bool)? = nil
    ) -> FolderCompareExecutionReport {
        let fm = FileManager.default
        let leftRoot = plan.leftRoot
        let rightRoot = plan.rightRoot

        let bothCaseSensitive = FolderMergeEngine.volumeCaseSensitive(at: leftRoot) && FolderMergeEngine.volumeCaseSensitive(at: rightRoot)
        // 1. 严格守卫：拒绝同目录、符号链接别名或互为父子嵌套合并
        if FolderMergeEngine.isSameOrNestedDirectory(leftRoot, rightRoot, caseSensitive: bothCaseSensitive) {
            return FolderCompareExecutionReport(
                finalDirectoryURL: rightRoot,
                movedOrCopiedCount: 0, overwrittenCount: 0, renamedCount: 0,
                identicalCleanedCount: 0, trashedConflictCount: 0, skippedCount: 0,
                removedNonHostFolder: false, appliedCreationDate: nil, appliedModificationDate: nil,
                errors: [L("拒绝合并指向同一目录或互为父子嵌套的两个文件夹", "Refused to merge identical, aliased, or nested folders")]
            )
        }

        let hostRoot: URL
        let nonHostRoots: [URL]
        switch hostOptions.hostSide {
        case .left:
            hostRoot = leftRoot
            nonHostRoots = [rightRoot]
        case .right:
            hostRoot = rightRoot
            nonHostRoots = [leftRoot]
        case .custom(let customURL):
            let customCaseSensitive = FolderMergeEngine.volumeCaseSensitive(at: customURL)
            if FolderMergeEngine.isSameOrNestedDirectory(customURL, leftRoot, caseSensitive: customCaseSensitive && FolderMergeEngine.volumeCaseSensitive(at: leftRoot))
                || FolderMergeEngine.isSameOrNestedDirectory(customURL, rightRoot, caseSensitive: customCaseSensitive && FolderMergeEngine.volumeCaseSensitive(at: rightRoot)) {
                return FolderCompareExecutionReport(
                    finalDirectoryURL: customURL,
                    movedOrCopiedCount: 0, overwrittenCount: 0, renamedCount: 0,
                    identicalCleanedCount: 0, trashedConflictCount: 0, skippedCount: 0,
                    removedNonHostFolder: false, appliedCreationDate: nil, appliedModificationDate: nil,
                    errors: [L("自定义目标目录不能与源目录相同或嵌套", "Custom target folder cannot be identical to or nested with source folders")]
                )
            }
            hostRoot = customURL
            nonHostRoots = [leftRoot, rightRoot]
            do {
                try fm.createDirectory(at: hostRoot, withIntermediateDirectories: true)
            } catch {
                return FolderCompareExecutionReport(
                    finalDirectoryURL: hostRoot,
                    movedOrCopiedCount: 0, overwrittenCount: 0, renamedCount: 0,
                    identicalCleanedCount: 0, trashedConflictCount: 0, skippedCount: 0,
                    removedNonHostFolder: false, appliedCreationDate: nil, appliedModificationDate: nil,
                    errors: [error.localizedDescription]
                )
            }
        }

        var movedOrCopied = 0
        var overwritten = 0
        var renamed = 0
        var identicalCleaned = 0
        var trashedConflicts = 0
        var skipped = 0
        var keptInNonHostCount = 0
        var errors: [String] = []
        var cancelled = false

        let total = max(1, plan.items.count)

        func makeSynthEntry(relPath: String, src: FolderCompareFileSnapshot, dstURL: URL, action: MergeItemAction) -> MergePlanEntry {
            MergePlanEntry(
                relativePath: relPath,
                sourceURL: src.url,
                destinationURL: dstURL,
                itemKind: src.kind,
                sourceSize: src.size,
                destinationSize: nil,
                sourceMtime: src.modificationDate,
                destinationMtime: nil,
                hashMatched: false,
                action: action
            )
        }

        func transferToHost(relPath: String, src: FolderCompareFileSnapshot, dstURL: URL, overwriteIfExists: Bool) throws {
            if let sID = FolderMergeEngine.physicalIdentity(at: src.url),
               let dID = FolderMergeEngine.physicalIdentity(at: dstURL),
               sID == dID {
                return
            }
            try FolderMergeEngine.ensureSafeDestinationParent(for: dstURL, within: hostRoot)
            let synth = makeSynthEntry(relPath: relPath, src: src, dstURL: dstURL, action: overwriteIfExists ? .overwrite : .copyNew)
            if overwriteIfExists && FolderMergeEngine.fileOrSymlinkExists(at: dstURL) {
                try FolderMergeEngine.validateDestinationTypeForOverwrite(dstURL: dstURL, sourceKind: src.kind)
                if moveMode {
                    if let warning = try FolderMergeEngine.overwriteDestinationByMoving(entry: synth) {
                        errors.append("\(relPath): \(warning)")
                    }
                    FileLifecycleCoordinator.shared.emit(.moved(from: src.url, to: dstURL))
                } else {
                    let tempURL = dstURL.deletingLastPathComponent().appendingPathComponent(".prism_merge_\(UUID().uuidString)")
                    try FolderMergeEngine.copyEntry(synth, to: tempURL)
                    do {
                        _ = try fm.replaceItemAt(dstURL, withItemAt: tempURL)
                    } catch {
                        try? fm.removeItem(at: tempURL)
                        throw error
                    }
                    FileLifecycleCoordinator.shared.emit(.copied(from: src.url, to: dstURL))
                }
                overwritten += 1
            } else {
                if moveMode {
                    try FolderMergeEngine.moveEntryDirectlyOrCrossVolume(synth, to: dstURL)
                    FileLifecycleCoordinator.shared.emit(.moved(from: src.url, to: dstURL))
                } else {
                    try FolderMergeEngine.copyEntry(synth, to: dstURL)
                    FileLifecycleCoordinator.shared.emit(.copied(from: src.url, to: dstURL))
                }
                movedOrCopied += 1
            }
        }

        for (idx, item) in plan.items.enumerated() {
            if isCancelled?() == true {
                cancelled = true
                break
            }
            defer { progress?(idx + 1, total) }
            let hostDst = hostRoot.appendingPathComponent(item.relativePath)

            do {
                switch item.decision {
                case .keepHostOnly:
                    skipped += 1

                case .skipLeaveInPlace:
                    skipped += 1
                    keptInNonHostCount += 1

                case .moveOrCopyToHost:
                    if item.status == .leftOnly, let l = item.left, hostOptions.hostSide != .left {
                        try transferToHost(relPath: item.relativePath, src: l, dstURL: hostDst, overwriteIfExists: false)
                    } else if item.status == .rightOnly, let r = item.right, hostOptions.hostSide != .right {
                        try transferToHost(relPath: item.relativePath, src: r, dstURL: hostDst, overwriteIfExists: false)
                    } else {
                        skipped += 1
                    }

                case .cleanIdentical:
                    guard let l = item.left, let r = item.right else { skipped += 1; continue }
                    if case .custom = hostOptions.hostSide {
                        try transferToHost(relPath: item.relativePath, src: r, dstURL: hostDst, overwriteIfExists: false)
                        if moveMode {
                            let synthL = makeSynthEntry(relPath: item.relativePath, src: l, dstURL: hostDst, action: .skipIdentical)
                            try FolderMergeEngine.verifyAndRemoveMovedSource(entry: synthL, dst: hostDst)
                            identicalCleaned += 1
                        }
                    } else if moveMode {
                        let redundant = (hostOptions.hostSide == .left) ? r : l
                        let keeper = (hostOptions.hostSide == .left) ? l : r
                        let synth = makeSynthEntry(relPath: item.relativePath, src: redundant, dstURL: keeper.url, action: .skipIdentical)
                        try FolderMergeEngine.verifyAndRemoveMovedSource(entry: synth, dst: keeper.url)
                        identicalCleaned += 1
                    } else {
                        skipped += 1
                    }

                case .keepLeft:
                    guard let l = item.left else { skipped += 1; continue }
                    switch hostOptions.hostSide {
                    case .left:
                        if let r = item.right {
                            if moveMode && hostOptions.trashSkippedConflictsOnMove {
                                try FolderMergeEngine.trashSafelyWithoutHardDelete(at: r.url)
                                trashedConflicts += 1
                            } else {
                                skipped += 1
                                if moveMode { keptInNonHostCount += 1 }
                            }
                        }
                    case .right:
                        try transferToHost(relPath: item.relativePath, src: l, dstURL: hostDst, overwriteIfExists: true)
                    case .custom:
                        try transferToHost(relPath: item.relativePath, src: l, dstURL: hostDst, overwriteIfExists: false)
                        if let r = item.right, moveMode {
                            if hostOptions.trashSkippedConflictsOnMove {
                                try FolderMergeEngine.trashSafelyWithoutHardDelete(at: r.url)
                                trashedConflicts += 1
                            } else {
                                keptInNonHostCount += 1
                            }
                        }
                    }

                case .keepRight:
                    guard let r = item.right else { skipped += 1; continue }
                    switch hostOptions.hostSide {
                    case .right:
                        if let l = item.left {
                            if moveMode && hostOptions.trashSkippedConflictsOnMove {
                                try FolderMergeEngine.trashSafelyWithoutHardDelete(at: l.url)
                                trashedConflicts += 1
                            } else {
                                skipped += 1
                                if moveMode { keptInNonHostCount += 1 }
                            }
                        }
                    case .left:
                        try transferToHost(relPath: item.relativePath, src: r, dstURL: hostDst, overwriteIfExists: true)
                    case .custom:
                        try transferToHost(relPath: item.relativePath, src: r, dstURL: hostDst, overwriteIfExists: false)
                        if let l = item.left, moveMode {
                            if hostOptions.trashSkippedConflictsOnMove {
                                try FolderMergeEngine.trashSafelyWithoutHardDelete(at: l.url)
                                trashedConflicts += 1
                            } else {
                                keptInNonHostCount += 1
                            }
                        }
                    }

                case .keepBoth:
                    switch hostOptions.hostSide {
                    case .left:
                        if let r = item.right {
                            let unique = FolderMergeEngine.uniqueDestinationURL(for: hostDst)
                            try FolderMergeEngine.ensureSafeDestinationParent(for: unique, within: hostRoot)
                            let synth = makeSynthEntry(relPath: item.relativePath, src: r, dstURL: unique, action: .keepBoth)
                            if moveMode {
                                try FolderMergeEngine.moveEntryDirectlyOrCrossVolume(synth, to: unique)
                                FileLifecycleCoordinator.shared.emit(.moved(from: r.url, to: unique))
                            } else {
                                try FolderMergeEngine.copyEntry(synth, to: unique)
                                FileLifecycleCoordinator.shared.emit(.copied(from: r.url, to: unique))
                            }
                            renamed += 1
                        }
                    case .right:
                        if let l = item.left {
                            let unique = FolderMergeEngine.uniqueDestinationURL(for: hostDst)
                            try FolderMergeEngine.ensureSafeDestinationParent(for: unique, within: hostRoot)
                            let synth = makeSynthEntry(relPath: item.relativePath, src: l, dstURL: unique, action: .keepBoth)
                            if moveMode {
                                try FolderMergeEngine.moveEntryDirectlyOrCrossVolume(synth, to: unique)
                                FileLifecycleCoordinator.shared.emit(.moved(from: l.url, to: unique))
                            } else {
                                try FolderMergeEngine.copyEntry(synth, to: unique)
                                FileLifecycleCoordinator.shared.emit(.copied(from: l.url, to: unique))
                            }
                            renamed += 1
                        }
                    case .custom:
                        if let l = item.left {
                            let lDst = FolderMergeEngine.fileOrSymlinkExists(at: hostDst)
                                ? FolderMergeEngine.uniqueDestinationURL(for: hostDst)
                                : hostDst
                            if lDst == hostDst {
                                try transferToHost(relPath: item.relativePath, src: l, dstURL: lDst, overwriteIfExists: false)
                            } else {
                                try FolderMergeEngine.ensureSafeDestinationParent(for: lDst, within: hostRoot)
                                let synth = makeSynthEntry(relPath: item.relativePath, src: l, dstURL: lDst, action: .keepBoth)
                                if moveMode {
                                    try FolderMergeEngine.moveEntryDirectlyOrCrossVolume(synth, to: lDst)
                                    FileLifecycleCoordinator.shared.emit(.moved(from: l.url, to: lDst))
                                } else {
                                    try FolderMergeEngine.copyEntry(synth, to: lDst)
                                    FileLifecycleCoordinator.shared.emit(.copied(from: l.url, to: lDst))
                                }
                                renamed += 1
                            }
                        }
                        if let r = item.right {
                            let unique = FolderMergeEngine.uniqueDestinationURL(for: hostDst)
                            try FolderMergeEngine.ensureSafeDestinationParent(for: unique, within: hostRoot)
                            let synth = makeSynthEntry(relPath: item.relativePath, src: r, dstURL: unique, action: .keepBoth)
                            if moveMode {
                                try FolderMergeEngine.moveEntryDirectlyOrCrossVolume(synth, to: unique)
                                FileLifecycleCoordinator.shared.emit(.moved(from: r.url, to: unique))
                            } else {
                                try FolderMergeEngine.copyEntry(synth, to: unique)
                                FileLifecycleCoordinator.shared.emit(.copied(from: r.url, to: unique))
                            }
                            renamed += 1
                        }
                    }
                }
            } catch {
                errors.append("\(item.relativePath): \(error.localizedDescription)")
            }
        }

        // 2. 清理已清空的非本体目录（仅在移动模式、未取消、零错误、无留守项且不含残留文件/不可读子目录时）
        var removedNonHost = false
        if !cancelled && moveMode && errors.isEmpty && keptInNonHostCount == 0 {
            for nonHost in nonHostRoots {
                if fm.fileExists(atPath: nonHost.path) && !FolderMergeEngine.directoryContainsRemainingFiles(nonHost) {
                    do {
                        try fm.removeItem(at: nonHost)
                        FileLifecycleCoordinator.shared.emit(.permanentlyDeleted([nonHost]))
                        removedNonHost = true
                    } catch {
                        errors.append("\(nonHost.lastPathComponent): \(error.localizedDescription)")
                    }
                }
            }
        }

        // 3. 应用最终目录名称（在清理非本体目录之后执行，避免同父目录下与刚清空的另一侧目录名冲突）
        var finalURL = hostRoot
        if !cancelled && errors.isEmpty {
            let desiredName: String?
            switch hostOptions.namePolicy {
            case .keepLeft: desiredName = plan.leftMeta.name
            case .keepRight: desiredName = plan.rightMeta.name
            case .custom(let raw):
                let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
                desiredName = (trimmed.isEmpty || trimmed.contains("/") || trimmed == "." || trimmed == "..") ? nil : trimmed
            }
            if let desiredName, desiredName != finalURL.lastPathComponent {
                let targetNamedURL = finalURL.deletingLastPathComponent().appendingPathComponent(desiredName, isDirectory: true)
                let targetExists = FolderMergeEngine.fileOrSymlinkExists(at: targetNamedURL)
                let isSamePhysicalCaseOnlyRename = targetExists
                    && FolderMergeEngine.resolvedPhysicalIdentity(at: finalURL) != nil
                    && FolderMergeEngine.resolvedPhysicalIdentity(at: finalURL) == FolderMergeEngine.resolvedPhysicalIdentity(at: targetNamedURL)

                if !targetExists {
                    do {
                        try fm.moveItem(at: finalURL, to: targetNamedURL)
                        FileLifecycleCoordinator.shared.emit(.moved(from: finalURL, to: targetNamedURL))
                        finalURL = targetNamedURL
                    } catch {
                        errors.append("\(desiredName): \(error.localizedDescription)")
                    }
                } else if isSamePhysicalCaseOnlyRename {
                    let tempHop = finalURL.deletingLastPathComponent().appendingPathComponent(".prism_case_rename_\(UUID().uuidString)", isDirectory: true)
                    do {
                        try fm.moveItem(at: finalURL, to: tempHop)
                        do {
                            try fm.moveItem(at: tempHop, to: targetNamedURL)
                        } catch {
                            try? fm.moveItem(at: tempHop, to: finalURL)
                            throw error
                        }
                        FileLifecycleCoordinator.shared.emit(.moved(from: finalURL, to: targetNamedURL))
                        finalURL = targetNamedURL
                    } catch {
                        errors.append("\(desiredName): \(error.localizedDescription)")
                    }
                } else {
                    errors.append(L("目标位置已存在同名目录「\(desiredName)」，已保留原目录名", "Folder \"\(desiredName)\" already exists; kept original host name"))
                }
            }
        }

        // 4. 合并并迁移目录级附加属性（彩色标签、星级评分、目录独立壁纸规则）
        if !cancelled {
            if hostOptions.preserveTags {
                let mergedTags = FileMetadataTagService.deduplicatedTags(plan.leftMeta.tags + plan.rightMeta.tags)
                if !mergedTags.isEmpty {
                    _ = FileMetadataTagService.writeTags(mergedTags, for: finalURL)
                }
            }

            if hostOptions.preserveRatings {
                let bestRating = max(plan.leftMeta.rating, plan.rightMeta.rating)
                if bestRating > 0 {
                    _ = FileRatingStore.shared.setRating(bestRating, for: finalURL)
                }
            }

            if hostOptions.preserveWallpaperRule {
                let finalStd = finalURL.standardizedFileURL.path
                let leftStd = plan.leftRoot.standardizedFileURL.path
                let rightStd = plan.rightRoot.standardizedFileURL.path
                _ = ThemeConfig.updateIfChanged { cfg in
                    let hasFinal = cfg.directoryWallpaperRules.contains {
                        URL(fileURLWithPath: $0.directoryPath).standardizedFileURL.path == finalStd
                    }
                    if !hasFinal,
                       let srcRule = cfg.directoryWallpaperRules.first(where: {
                           let p = URL(fileURLWithPath: $0.directoryPath).standardizedFileURL.path
                           return p == leftStd || p == rightStd
                       }) {
                        var migrated = srcRule
                        migrated.directoryPath = finalStd
                        cfg.directoryWallpaperRules.append(migrated)
                        return true
                    }
                    return false
                }
            }
        }

        // 5. 最后一步精确回写本体目录的创建时间（Birth Time）与修改时间（避免内核因文件移动自动刷新 mtime 覆盖掉）
        var appliedBirth: Date?
        var appliedMtime: Date?
        if !cancelled && fm.fileExists(atPath: finalURL.path) {
            let now = Date()
            let chosenCreation = resolveDate(
                policy: hostOptions.creationDatePolicy,
                left: plan.leftMeta.creationDate,
                right: plan.rightMeta.creationDate,
                now: now
            )
            let chosenMod = resolveDate(
                policy: hostOptions.modificationDatePolicy,
                left: plan.leftMeta.modificationDate,
                right: plan.rightMeta.modificationDate,
                now: now
            )
            var attrs: [FileAttributeKey: Any] = [:]
            if let chosenCreation {
                attrs[.creationDate] = chosenCreation
            }
            if let chosenMod {
                attrs[.modificationDate] = chosenMod
            }
            if !attrs.isEmpty {
                do {
                    try fm.setAttributes(attrs, ofItemAtPath: finalURL.path)
                    appliedBirth = chosenCreation
                    appliedMtime = chosenMod
                } catch {
                    errors.append(L("回写目标目录时间属性失败：\(error.localizedDescription)", "Failed to apply folder timestamps: \(error.localizedDescription)"))
                }
            }
        }

        return FolderCompareExecutionReport(
            finalDirectoryURL: finalURL,
            movedOrCopiedCount: movedOrCopied,
            overwrittenCount: overwritten,
            renamedCount: renamed,
            identicalCleanedCount: identicalCleaned,
            trashedConflictCount: trashedConflicts,
            skippedCount: skipped,
            removedNonHostFolder: removedNonHost,
            appliedCreationDate: appliedBirth,
            appliedModificationDate: appliedMtime,
            errors: errors
        )
    }
}
