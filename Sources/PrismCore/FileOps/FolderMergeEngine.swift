import Foundation

public enum MergeConflictPolicy: String, CaseIterable, Codable, Sendable {
    case keepNewer = "保留较新文件"
    case keepOlder = "保留较旧文件"
    case keepLarger = "保留较大文件"
    case keepBoth = "两者都保留 (自动重命名)"
    case overwrite = "总是用源覆盖目标"
    case skipExisting = "仅补充缺失文件 (跳过冲突)"

    public var localizedName: String {
        switch self {
        case .keepNewer: return L("保留较新文件", "Keep Newer File")
        case .keepOlder: return L("保留较旧文件", "Keep Older File")
        case .keepLarger: return L("保留较大文件", "Keep Larger File")
        case .keepBoth: return L("两者都保留 (自动重命名)", "Keep Both (Auto-Rename)")
        case .overwrite: return L("总是用源覆盖目标", "Always Overwrite Destination")
        case .skipExisting: return L("合并缺失（保留目标已有）", "Merge Missing Only (Keep Existing)")
        }
    }
}

public enum MergeItemAction: String, Sendable {
    case copyNew = "新增"
    case overwrite = "覆盖"
    case skipIdentical = "哈希一致(跳过)"
    case skipPolicy = "按规则跳过"
    case keepBoth = "保留两者"

    public func localizedName(moveSource: Bool = false, trashConflicts: Bool = true) -> String {
        switch self {
        case .copyNew:
            return moveSource ? L("移入缺失", "Move Missing") : L("复制缺失", "Copy Missing")
        case .overwrite:
            return moveSource ? L("移动覆盖", "Move & Overwrite") : L("复制覆盖", "Copy & Overwrite")
        case .skipIdentical:
            return moveSource ? L("完全一致 · 清理源冗余", "Identical · Clean Source") : L("完全一致 · 跳过", "Identical · Skip")
        case .skipPolicy:
            if moveSource {
                return trashConflicts ? L("冲突多余 · 源移入废纸篓", "Conflict · Trash Source") : L("冲突 · 留在源目录", "Conflict · Keep in Source")
            }
            return L("按规则跳过", "Skip by Policy")
        case .keepBoth:
            return moveSource ? L("移入并重命名", "Move & Rename") : L("复制并重命名", "Copy & Rename")
        }
    }
}

public enum MergeItemKind: String, Sendable {
    case regularFile
    case package
    case symlink
}

public struct MergePlanEntry: Identifiable, Sendable {
    public let id = UUID()
    public let relativePath: String
    public let sourceURL: URL
    public let destinationURL: URL
    public let itemKind: MergeItemKind
    public let sourceSize: Int64
    public let destinationSize: Int64?
    public let sourceMtime: Date?
    public let destinationMtime: Date?
    public let hashMatched: Bool
    public var action: MergeItemAction
}

public struct MergePlan: Sendable {
    public let sourceRoot: URL
    public let destinationRoot: URL
    public let policy: MergeConflictPolicy
    public let entries: [MergePlanEntry]
    public let ignoredSystemFilesCount: Int

    public init(
        sourceRoot: URL,
        destinationRoot: URL,
        policy: MergeConflictPolicy,
        entries: [MergePlanEntry],
        ignoredSystemFilesCount: Int = 0
    ) {
        self.sourceRoot = sourceRoot
        self.destinationRoot = destinationRoot
        self.policy = policy
        self.entries = entries
        self.ignoredSystemFilesCount = ignoredSystemFilesCount
    }

    public var copyNewCount: Int { entries.filter { $0.action == .copyNew }.count }
    public var overwriteCount: Int { entries.filter { $0.action == .overwrite }.count }
    public var identicalSkipCount: Int { entries.filter { $0.action == .skipIdentical }.count }
    public var policySkipCount: Int { entries.filter { $0.action == .skipPolicy }.count }
    public var keepBothCount: Int { entries.filter { $0.action == .keepBoth }.count }
}

public struct MergeExecutionReport: Sendable {
    public let copiedCount: Int
    public let overwrittenCount: Int
    public let renamedCount: Int
    public let skippedCount: Int
    public let trashedRedundantCount: Int
    public let removedSourceRoot: Bool
    public let errors: [String]

    public init(
        copiedCount: Int,
        overwrittenCount: Int,
        renamedCount: Int,
        skippedCount: Int,
        trashedRedundantCount: Int = 0,
        removedSourceRoot: Bool = false,
        errors: [String]
    ) {
        self.copiedCount = copiedCount
        self.overwrittenCount = overwrittenCount
        self.renamedCount = renamedCount
        self.skippedCount = skippedCount
        self.trashedRedundantCount = trashedRedundantCount
        self.removedSourceRoot = removedSourceRoot
        self.errors = errors
    }
}

public enum FolderMergeEngine {
    internal struct FilePhysicalIdentity: Hashable {
        let dev: dev_t
        let ino: ino_t
    }

    /// 系统自动生成的目录元数据垃圾（不参与业务冲突比对，不污染废纸篓，随空壳源目录一并清理）
    /// 对 AppleDouble `._*` 仅在校验其确实带有 AppleDouble 魔数 (0x00051607) 时才视作系统元数据，避免误删用户手动创建的独立 `._*` 文件
    public static func isSystemMetadataJunk(_ url: URL) -> Bool {
        let name = url.lastPathComponent
        if name == ".DS_Store" || name == "Thumbs.db" || name == "Desktop.ini" {
            return true
        }
        if name.hasPrefix("._") {
            let companionName = String(name.dropFirst(2))
            if companionName.isEmpty || companionName == "." {
                return false
            }
            guard !CloudGuard.isDatalessOrSymlinkTargetDataless(url) else { return false }
            var st = stat()
            guard lstat(url.path, &st) == 0, (st.st_mode & S_IFMT) == S_IFREG else { return false }
            guard let fh = try? FileHandle(forReadingFrom: url) else { return false }
            defer { try? fh.close() }
            if let magic = try? fh.read(upToCount: 4), magic.count == 4,
               magic[0] == 0x00 && magic[1] == 0x05 && magic[2] == 0x16 && magic[3] == 0x07 {
                return true
            }
        }
        return false
    }

    /// lstat 物理身份（不跟随末端符号链接，适合单文件/符号链接同源检测）
    internal static func physicalIdentity(at url: URL) -> FilePhysicalIdentity? {
        var st = stat()
        guard lstat(url.path, &st) == 0 else { return nil }
        return FilePhysicalIdentity(dev: st.st_dev, ino: st.st_ino)
    }

    /// stat 物理身份（跟随符号链接，适合检测目录符号链接别名是否指向同一真实目录）
    internal static func resolvedPhysicalIdentity(at url: URL) -> FilePhysicalIdentity? {
        var st = stat()
        guard stat(url.path, &st) == 0 else { return nil }
        return FilePhysicalIdentity(dev: st.st_dev, ino: st.st_ino)
    }

    internal static func isRealDirectory(at url: URL) -> Bool {
        var st = stat()
        guard lstat(url.path, &st) == 0 else { return false }
        return (st.st_mode & S_IFMT) == S_IFDIR
    }

    internal static func volumeCaseSensitive(at url: URL) -> Bool {
        if let vals = try? url.resourceValues(forKeys: [.volumeSupportsCaseSensitiveNamesKey]),
           let sensitive = vals.volumeSupportsCaseSensitiveNames {
            return sensitive
        }
        let parent = url.deletingLastPathComponent()
        if let vals = try? parent.resourceValues(forKeys: [.volumeSupportsCaseSensitiveNamesKey]),
           let sensitive = vals.volumeSupportsCaseSensitiveNames {
            return sensitive
        }
        return false
    }

    internal static func canonicalPath(_ url: URL, caseSensitive: Bool) -> String {
        let resolved = url.resolvingSymlinksInPath().standardizedFileURL.path
        return caseSensitive ? resolved : resolved.lowercased()
    }

    internal static func isSameOrNestedDirectory(
        _ a: URL,
        _ b: URL,
        caseSensitive: Bool
    ) -> Bool {
        if let idA = resolvedPhysicalIdentity(at: a),
           let idB = resolvedPhysicalIdentity(at: b),
           idA == idB {
            return true
        }
        let pathA = canonicalPath(a, caseSensitive: caseSensitive)
        let pathB = canonicalPath(b, caseSensitive: caseSensitive)
        if pathA == pathB { return true }
        let prefixA = pathA.hasSuffix("/") ? pathA : pathA + "/"
        let prefixB = pathB.hasSuffix("/") ? pathB : pathB + "/"
        return pathB.hasPrefix(prefixA) || pathA.hasPrefix(prefixB)
    }

    /// 规划两个同名目录的合并清单：支持普通文件、macOS 包目录 (.app/.rtfd/.pkg)、符号链接、APFS 大小写敏感卷碰撞检测及 SF_DATALESS 防误下载
    public static func planMerge(
        source: URL,
        destination: URL,
        policy: MergeConflictPolicy,
        verifyHashes: Bool = true
    ) -> MergePlan {
        let fm = FileManager.default
        let dstCaseSensitive = volumeCaseSensitive(at: destination)
        let srcCanon = canonicalPath(source, caseSensitive: dstCaseSensitive)
        let dstCanon = canonicalPath(destination, caseSensitive: dstCaseSensitive)
        let srcPrefix = srcCanon.hasSuffix("/") ? srcCanon : srcCanon + "/"
        if let sID = resolvedPhysicalIdentity(at: source),
           let dID = resolvedPhysicalIdentity(at: destination),
           sID == dID {
            return MergePlan(sourceRoot: source, destinationRoot: destination, policy: policy, entries: [])
        }
        if dstCanon == srcCanon || dstCanon.hasPrefix(srcPrefix) {
            return MergePlan(sourceRoot: source, destinationRoot: destination, policy: policy, entries: [])
        }
        var entries: [MergePlanEntry] = []
        var seenNormalizedDstPaths: Set<String> = []

        guard let enumerator = fm.enumerator(
            at: source,
            includingPropertiesForKeys: [.isRegularFileKey, .isDirectoryKey, .isPackageKey, .isSymbolicLinkKey, .fileSizeKey, .contentModificationDateKey],
            options: [.skipsPackageDescendants]
        ) else {
            return MergePlan(sourceRoot: source, destinationRoot: destination, policy: policy, entries: [])
        }

        var ignoredSystemFiles = 0
        for case let srcURL as URL in enumerator {
            guard let srcVals = try? srcURL.resourceValues(forKeys: [.isRegularFileKey, .isPackageKey, .isSymbolicLinkKey, .fileSizeKey, .contentModificationDateKey]) else {
                continue
            }

            let kind: MergeItemKind
            if srcVals.isSymbolicLink == true {
                kind = .symlink
            } else if srcVals.isPackage == true {
                kind = .package
            } else if srcVals.isRegularFile == true {
                if isSystemMetadataJunk(srcURL) {
                    ignoredSystemFiles += 1
                    continue
                }
                kind = .regularFile
            } else {
                continue
            }

            guard let relPath = safeRelativePath(of: srcURL, under: source) else { continue }
            let dstURL = destination.appendingPathComponent(relPath)

            let normKey = dstCaseSensitive ? relPath : relPath.lowercased()
            let intraBatchCaseCollision = !seenNormalizedDstPaths.insert(normKey).inserted

            let srcSize = Int64(srcVals.fileSize ?? 0)
            let srcMtime = srcVals.contentModificationDate

            let dstExists = fileOrSymlinkExists(at: dstURL)
            if !dstExists && !intraBatchCaseCollision {
                entries.append(MergePlanEntry(
                    relativePath: relPath,
                    sourceURL: srcURL,
                    destinationURL: dstURL,
                    itemKind: kind,
                    sourceSize: srcSize,
                    destinationSize: nil,
                    sourceMtime: srcMtime,
                    destinationMtime: nil,
                    hashMatched: false,
                    action: .copyNew
                ))
                continue
            }

            // 同批次大小写碰撞（例如大小写敏感卷上的 Photo.jpg 与 photo.jpg 合并到不区分大小写卷）：无论目标是否已存在，均强制保留两者以防静默覆盖
            if intraBatchCaseCollision {
                entries.append(MergePlanEntry(
                    relativePath: relPath,
                    sourceURL: srcURL,
                    destinationURL: dstURL,
                    itemKind: kind,
                    sourceSize: srcSize,
                    destinationSize: nil,
                    sourceMtime: srcMtime,
                    destinationMtime: nil,
                    hashMatched: false,
                    action: .keepBoth
                ))
                continue
            }

            let dstVals = try? dstURL.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey])
            let dstSize = Int64(dstVals?.fileSize ?? 0)
            let dstMtime = dstVals?.contentModificationDate

            var identical = false
            if kind == .symlink {
                let sTarget = try? fm.destinationOfSymbolicLink(atPath: srcURL.path)
                let dTarget = try? fm.destinationOfSymbolicLink(atPath: dstURL.path)
                if let sTarget, let dTarget, sTarget == dTarget {
                    identical = true
                }
            } else if kind == .regularFile && verifyHashes && srcSize == dstSize {
                // SF_DATALESS 守卫：任一端为仅云端占位文件时禁止读内容算哈希，避免触发自动下载
                if !CloudGuard.isDatalessOrSymlinkTargetDataless(srcURL) && !CloudGuard.isDatalessOrSymlinkTargetDataless(dstURL) {
                    if let h1 = try? HashEngine.sha256Stream(url: srcURL),
                       let h2 = try? HashEngine.sha256Stream(url: dstURL),
                       h1 == h2 {
                        identical = true
                    }
                }
            }

            let action: MergeItemAction
            if identical {
                action = .skipIdentical
            } else {
                switch policy {
                case .keepNewer:
                    action = (srcMtime ?? .distantPast) > (dstMtime ?? .distantPast) ? .overwrite : .skipPolicy
                case .keepOlder:
                    action = (srcMtime ?? .distantFuture) < (dstMtime ?? .distantFuture) ? .overwrite : .skipPolicy
                case .keepLarger:
                    action = srcSize > dstSize ? .overwrite : .skipPolicy
                case .keepBoth:
                    action = .keepBoth
                case .overwrite:
                    action = .overwrite
                case .skipExisting:
                    action = .skipPolicy
                }
            }

            entries.append(MergePlanEntry(
                relativePath: relPath,
                sourceURL: srcURL,
                destinationURL: dstURL,
                itemKind: kind,
                sourceSize: srcSize,
                destinationSize: dstSize,
                sourceMtime: srcMtime,
                destinationMtime: dstMtime,
                hashMatched: identical,
                action: action
            ))
        }

        return MergePlan(sourceRoot: source, destinationRoot: destination, policy: policy, entries: entries, ignoredSystemFilesCount: ignoredSystemFiles)
    }

    public static func execute(
        plan: MergePlan,
        moveSource: Bool = false,
        trashConflictingSourcesOnSkip: Bool = true,
        progress: ((Int, Int) -> Void)? = nil,
        isCancelled: (() -> Bool)? = nil
    ) -> MergeExecutionReport {
        let fm = FileManager.default
        var copied = 0
        var overwritten = 0
        var renamed = 0
        var skipped = 0
        var trashedRedundant = 0
        var errors: [String] = []
        let total = plan.entries.count

        if isSameOrNestedDirectory(plan.sourceRoot, plan.destinationRoot, caseSensitive: volumeCaseSensitive(at: plan.destinationRoot)) {
            return MergeExecutionReport(
                copiedCount: 0, overwrittenCount: 0, renamedCount: 0, skippedCount: 0,
                trashedRedundantCount: 0, removedSourceRoot: false,
                errors: [L("拒绝将目录合并到自身或其子/父目录中", "Refused to merge a folder into itself or a nested ancestor/descendant folder")]
            )
        }

        var keptInSourceCount = 0
        var cancelled = false
        for (idx, entry) in plan.entries.enumerated() {
            if isCancelled?() == true {
                cancelled = true
                break
            }
            defer { progress?(idx + 1, total) }
            do {
                if let sID = physicalIdentity(at: entry.sourceURL),
                   let dID = physicalIdentity(at: entry.destinationURL),
                   sID == dID {
                    errors.append("\(entry.relativePath): " + L("源与目标指向同一物理文件，已拒绝修改", "Source and destination refer to the same physical file; skipped"))
                    continue
                }
                switch entry.action {
                case .skipIdentical:
                    if moveSource {
                        // 目标已存在内容完全一致的副本：校验一致后直接清理冗余源文件（不污染废纸篓）
                        try verifyAndRemoveMovedSource(entry: entry, dst: entry.destinationURL)
                    }
                    skipped += 1
                case .skipPolicy:
                    if moveSource && trashConflictingSourcesOnSkip {
                        // 移动合并闭环模式：同名但内容不同的冲突/多余源项安全移入废纸篓（trashSafelyWithoutHardDelete 内部已发 .moved / /tmp 兜底发 .permanentlyDeleted）
                        try trashSafelyWithoutHardDelete(at: entry.sourceURL)
                        trashedRedundant += 1
                    } else {
                        skipped += 1
                        keptInSourceCount += 1
                    }
                case .copyNew:
                    try ensureSafeDestinationParent(for: entry.destinationURL, within: plan.destinationRoot)
                    if moveSource {
                        try moveEntryDirectlyOrCrossVolume(entry, to: entry.destinationURL)
                        FileLifecycleCoordinator.shared.emit(.moved(from: entry.sourceURL, to: entry.destinationURL))
                    } else {
                        try copyEntry(entry, to: entry.destinationURL)
                        FileLifecycleCoordinator.shared.emit(.copied(from: entry.sourceURL, to: entry.destinationURL))
                    }
                    copied += 1
                case .overwrite:
                    try validateDestinationTypeForOverwrite(dstURL: entry.destinationURL, sourceKind: entry.itemKind)
                    try ensureSafeDestinationParent(for: entry.destinationURL, within: plan.destinationRoot)
                    if moveSource {
                        // 移动覆盖：仅将被覆盖的旧目标文件移入废纸篓以保留可恢复性，源新文件同卷直接原子移动（绝不把被移动的源文件扔进废纸篓）
                        if let backupWarning = try overwriteDestinationByMoving(entry: entry) {
                            errors.append("\(entry.relativePath): \(backupWarning)")
                        }
                        FileLifecycleCoordinator.shared.emit(.moved(from: entry.sourceURL, to: entry.destinationURL))
                    } else {
                        let tempURL = entry.destinationURL.deletingLastPathComponent()
                            .appendingPathComponent(".prism_merge_\(UUID().uuidString)")
                        try copyEntry(entry, to: tempURL)
                        do {
                            _ = try fm.replaceItemAt(entry.destinationURL, withItemAt: tempURL)
                        } catch {
                            try? fm.removeItem(at: tempURL)
                            throw error
                        }
                        FileLifecycleCoordinator.shared.emit(.copied(from: entry.sourceURL, to: entry.destinationURL))
                    }
                    overwritten += 1
                case .keepBoth:
                    let uniqueURL = uniqueDestinationURL(for: entry.destinationURL)
                    try ensureSafeDestinationParent(for: uniqueURL, within: plan.destinationRoot)
                    if moveSource {
                        try moveEntryDirectlyOrCrossVolume(entry, to: uniqueURL)
                        FileLifecycleCoordinator.shared.emit(.moved(from: entry.sourceURL, to: uniqueURL))
                    } else {
                        try copyEntry(entry, to: uniqueURL)
                        FileLifecycleCoordinator.shared.emit(.copied(from: entry.sourceURL, to: uniqueURL))
                    }
                    renamed += 1
                }
            } catch {
                errors.append("\(entry.relativePath): \(error.localizedDescription)")
            }
        }

        // 仅在未取消、零错误、无用户要求留在源目录的项且源目录中已无剩余常规文件/符号链接/不可读子目录时直接移除空壳源目录
        var removedSourceRoot = false
        if !cancelled && moveSource && errors.isEmpty && keptInSourceCount == 0 && fm.fileExists(atPath: plan.sourceRoot.path) && !directoryContainsRemainingFiles(plan.sourceRoot) {
            do {
                try fm.removeItem(at: plan.sourceRoot)
                FileLifecycleCoordinator.shared.emit(.permanentlyDeleted([plan.sourceRoot]))
                removedSourceRoot = true
            } catch {
                errors.append("\(plan.sourceRoot.lastPathComponent): \(error.localizedDescription)")
            }
        }

        return MergeExecutionReport(
            copiedCount: copied,
            overwrittenCount: overwritten,
            renamedCount: renamed,
            skippedCount: skipped,
            trashedRedundantCount: trashedRedundant,
            removedSourceRoot: removedSourceRoot,
            errors: errors
        )
    }

    internal static func validateDestinationTypeForOverwrite(dstURL: URL, sourceKind: MergeItemKind) throws {
        if isRealDirectory(at: dstURL) {
            if sourceKind != .package {
                throw NSError(
                    domain: "PrismFolderMerge",
                    code: 409,
                    userInfo: [NSLocalizedDescriptionKey: L("目标路径已存在同名文件夹，拒绝用文件覆盖目录", "A folder with the same name exists at destination; refusing to overwrite it with a file")]
                )
            } else if !isPackageBundle(dstURL) {
                throw NSError(
                    domain: "PrismFolderMerge",
                    code: 409,
                    userInfo: [NSLocalizedDescriptionKey: L("目标路径为普通文件夹而非软件包，拒绝用包覆盖目录", "Destination is a regular folder rather than a package; refusing to overwrite it with a package")]
                )
            }
        }
    }

    /// 判断路径是否为 macOS 整体软件包（如 .app / .bundle / .framework / .rtfd 等，严禁拆包逐文件合并以免破坏代码签名）
    public static func isPackageBundle(_ url: URL) -> Bool {
        if PackageSizeCache.knownPackageExtensions.contains(url.pathExtension.lowercased()) {
            return true
        }
        return (try? url.resourceValues(forKeys: [.isPackageKey]).isPackage) ?? false
    }

    /// 整包处理同名软件包冲突（替换时先安全将目标旧包移入废纸篓，再整包移动/复制新包，完整保护签名）
    @discardableResult
    public static func resolvePackageConflict(
        source: URL,
        destination: URL,
        moveSource: Bool,
        replaceExisting: Bool
    ) throws -> URL {
        let targetURL: URL
        if replaceExisting {
            if fileOrSymlinkExists(at: destination) {
                try trashSafelyWithoutHardDelete(at: destination)
            }
            targetURL = destination
        } else {
            targetURL = uniqueDestinationURL(for: destination)
        }

        if moveSource {
            try moveOrCopyFile(from: source, to: targetURL, kind: .package)
        } else {
            try copyFile(from: source, to: targetURL, kind: .package)
        }
        return targetURL
    }

    internal static func copyEntry(_ entry: MergePlanEntry, to destination: URL) throws {
        let fm = FileManager.default
        switch entry.itemKind {
        case .symlink:
            let linkDest = try fm.destinationOfSymbolicLink(atPath: entry.sourceURL.path)
            try fm.createSymbolicLink(atPath: destination.path, withDestinationPath: linkDest)
        case .package, .regularFile:
            guard !CloudGuard.containsDatalessItem(at: entry.sourceURL) else {
                throw NSError(
                    domain: "PrismFolderMerge",
                    code: 412,
                    userInfo: [NSLocalizedDescriptionKey: L("源项目包含仅云端占位文件（iCloud Dataless），已拒绝复制以免触发静默下载", "Source contains cloud-only placeholder items (iCloud Dataless); copy refused to avoid silent downloads")]
                )
            }
            // 同卷优先 APFS clonefile 零拷贝；跨卷自动降级为 Darwin copyfile(3) 完整保留 xattr/标签/权限
            try CloudGuard.smartCopyItem(from: entry.sourceURL, to: destination)
        }
    }

    internal static func isSameVolume(_ a: URL, _ b: URL) -> Bool {
        let va = (try? a.resourceValues(forKeys: [.volumeIdentifierKey]))?.volumeIdentifier as? NSObject
        let vb = (try? b.resourceValues(forKeys: [.volumeIdentifierKey]))?.volumeIdentifier as? NSObject
        if let va, let vb { return va.isEqual(vb) }
        return false
    }

    /// 移动合并单条项目：同卷直接原子 moveItem（零复制、零废纸篓残留、保留 inode 与全部属性）；跨卷先复制并完整校验后再清理源文件
    internal static func moveEntryDirectlyOrCrossVolume(_ entry: MergePlanEntry, to destination: URL) throws {
        let fm = FileManager.default
        let dstParent = destination.deletingLastPathComponent()
        if isSameVolume(entry.sourceURL, dstParent) {
            try fm.moveItem(at: entry.sourceURL, to: destination)
        } else {
            try copyEntry(entry, to: destination)
            try verifyAndRemoveMovedSource(entry: entry, dst: destination)
        }
    }

    /// 移动覆盖目标文件：先暂存旧目标 -> 原子落位新文件（失败自动回滚旧目标）-> 仅将被覆盖的旧目标移入废纸篓；若目标卷不支持废纸篓则返回显式告警信息
    internal static func overwriteDestinationByMoving(entry: MergePlanEntry) throws -> String? {
        let fm = FileManager.default
        let dst = entry.destinationURL
        let dstParent = dst.deletingLastPathComponent()
        let backupURL = dstParent.appendingPathComponent(".prism_merge_old_\(UUID().uuidString)_\(dst.lastPathComponent)")
        var backupWarning: String? = nil

        if isSameVolume(entry.sourceURL, dstParent) {
            try fm.moveItem(at: dst, to: backupURL)
            do {
                try fm.moveItem(at: entry.sourceURL, to: dst)
            } catch {
                try? fm.moveItem(at: backupURL, to: dst)
                throw error
            }
            do {
                try trashSafelyWithoutHardDelete(at: backupURL)
            } catch {
                backupWarning = L("旧版本已保留为临时备份「\(backupURL.lastPathComponent)」（目标卷不支持移至废纸篓：\(error.localizedDescription)）", "Previous version kept as backup \"\(backupURL.lastPathComponent)\" (Trash unavailable on volume: \(error.localizedDescription))")
            }
        } else {
            let tempURL = dstParent.appendingPathComponent(".prism_merge_\(UUID().uuidString)")
            try copyEntry(entry, to: tempURL)
            do {
                try verifyIntegrity(src: entry.sourceURL, dst: tempURL, kind: entry.itemKind)
                try fm.moveItem(at: dst, to: backupURL)
                do {
                    try fm.moveItem(at: tempURL, to: dst)
                } catch {
                    try? fm.moveItem(at: backupURL, to: dst)
                    throw error
                }
            } catch {
                try? fm.removeItem(at: tempURL)
                throw error
            }
            do {
                try trashSafelyWithoutHardDelete(at: backupURL)
            } catch {
                backupWarning = L("旧版本已保留为临时备份「\(backupURL.lastPathComponent)」（目标卷不支持移至废纸篓：\(error.localizedDescription)）", "Previous version kept as backup \"\(backupURL.lastPathComponent)\" (Trash unavailable on volume: \(error.localizedDescription))")
            }
            try fm.removeItem(at: entry.sourceURL)
            // 不在此处提前发射 .permanentlyDeleted，避免 FileRatingStore 先删源评分导致外层 .moved 迁移落空
        }
        return backupWarning
    }

    private static func packageManifest(at root: URL) -> (files: [String: Int64], totalBytes: Int64)? {
        let fm = FileManager.default
        var hadError = false
        guard let en = fm.enumerator(
            at: root,
            includingPropertiesForKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey],
            options: [],
            errorHandler: { _, _ in
                hadError = true
                return false
            }
        ) else {
            return nil
        }
        var map: [String: Int64] = [:]
        var total: Int64 = 0
        for case let item as URL in en {
            let vals = try? item.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey])
            if vals?.isRegularFile == true || vals?.isSymbolicLink == true {
                guard let rel = safeRelativePath(of: item, under: root) else { hadError = true; return nil }
                let size = Int64(vals?.fileSize ?? 0)
                map[rel] = size
                total += size
            }
        }
        if hadError { return nil }
        return (map, total)
    }

    /// 规范化根路径并严格计算相对路径，禁止前缀失配时静默扁平化为 lastPathComponent
    internal static func safeRelativePath(of fileURL: URL, under root: URL) -> String? {
        let rootResolved = root.resolvingSymlinksInPath().standardizedFileURL.path
        let rootPrefix = rootResolved == "/" ? "/" : rootResolved + "/"
        // 仅解析父目录以规范化 /var -> /private/var，不跟随 fileURL 本身若为符号链接的目标
        let parentResolved = fileURL.deletingLastPathComponent().resolvingSymlinksInPath().standardizedFileURL.path
        let normalizedFull = (parentResolved == "/" ? "" : parentResolved) + "/" + fileURL.lastPathComponent
        guard normalizedFull.hasPrefix(rootPrefix) else { return nil }
        let rel = String(normalizedFull.dropFirst(rootPrefix.count))
        guard !rel.isEmpty, rel != ".", rel != "..", !rel.split(separator: "/").contains("..") else { return nil }
        return rel
    }

    /// 逐级校验目标父目录链路：禁止中间路径组件存在符号链接（防止目录逃逸到外部目录），并逐级安全建目录
    internal static func ensureSafeDestinationParent(for dstURL: URL, within rootURL: URL) throws {
        let fm = FileManager.default
        let rootResolved = rootURL.resolvingSymlinksInPath().standardizedFileURL
        let rootPath = rootResolved.path
        let rootPrefix = rootPath == "/" ? "/" : rootPath + "/"

        let dstStd = dstURL.standardizedFileURL
        let dstParentStd = dstStd.deletingLastPathComponent()
        let rootStd = rootURL.standardizedFileURL

        let relParent: String
        if dstParentStd.path == rootStd.path || dstParentStd.path == rootPath {
            relParent = ""
        } else if dstParentStd.path.hasPrefix((rootStd.path == "/" ? "/" : rootStd.path + "/")) {
            let pfx = rootStd.path == "/" ? "/" : rootStd.path + "/"
            relParent = String(dstParentStd.path.dropFirst(pfx.count))
        } else if dstParentStd.path.hasPrefix(rootPrefix) {
            relParent = String(dstParentStd.path.dropFirst(rootPrefix.count))
        } else {
            throw NSError(
                domain: "PrismMerge",
                code: 15,
                userInfo: [NSLocalizedDescriptionKey: L("目标路径越界，已拒绝写入：\(dstURL.lastPathComponent)", "Destination path escapes target root; write rejected: \(dstURL.lastPathComponent)")]
            )
        }

        var current = rootResolved
        if !relParent.isEmpty {
            for comp in relParent.split(separator: "/").map(String.init) {
                guard comp != ".", comp != "..", !comp.isEmpty else {
                    throw NSError(
                        domain: "PrismMerge",
                        code: 15,
                        userInfo: [NSLocalizedDescriptionKey: L("目标相对路径包含非法组件：\(comp)", "Destination relative path contains illegal component: \(comp)")]
                    )
                }
                current = current.appendingPathComponent(comp)
                var st = stat()
                if lstat(current.path, &st) == 0 {
                    let ftype = st.st_mode & S_IFMT
                    if ftype == S_IFLNK {
                        throw NSError(
                            domain: "PrismMerge",
                            code: 15,
                            userInfo: [NSLocalizedDescriptionKey: L("检测到目标父目录符号链接逃逸，已拒绝写入：\(comp)", "Refused symlink parent directory escape at: \(comp)")]
                        )
                    }
                    if ftype != S_IFDIR {
                        throw NSError(
                            domain: "PrismMerge",
                            code: 15,
                            userInfo: [NSLocalizedDescriptionKey: L("目标父路径不是目录：\(comp)", "Destination parent is not a directory: \(comp)")]
                        )
                    }
                } else {
                    try fm.createDirectory(at: current, withIntermediateDirectories: false)
                }
            }
        }

        let finalParentResolved = current.resolvingSymlinksInPath().standardizedFileURL.path
        guard finalParentResolved == rootPath || finalParentResolved.hasPrefix(rootPrefix) else {
            throw NSError(
                domain: "PrismMerge",
                code: 15,
                userInfo: [NSLocalizedDescriptionKey: L("目标父目录解析结果逃逸根目录，已拒绝写入", "Resolved destination parent escapes target root; write rejected")]
            )
        }
    }

    private static func verifyIntegrity(src: URL, dst: URL, kind: MergeItemKind) throws {
        switch kind {
        case .regularFile:
            guard !CloudGuard.isDatalessOrSymlinkTargetDataless(src) && !CloudGuard.isDatalessOrSymlinkTargetDataless(dst) else {
                throw NSError(domain: "PrismMerge", code: 18, userInfo: [NSLocalizedDescriptionKey: L("源或目标为云端占位文件，无法完成 SHA-256 校验，已中止清理源文件", "Source or destination is a cloud dataless placeholder; cannot verify SHA-256, preserved source file")])
            }
            let h1 = try HashEngine.sha256Stream(url: src)
            let h2 = try HashEngine.sha256Stream(url: dst)
            guard h1 == h2 else {
                throw NSError(domain: "PrismMerge", code: 2, userInfo: [NSLocalizedDescriptionKey: L("SHA-256 校验不一致，已中止清理源文件", "SHA-256 verification mismatch; preserved source file")])
            }
        case .symlink:
            let sTarget = try FileManager.default.destinationOfSymbolicLink(atPath: src.path)
            let dTarget = try FileManager.default.destinationOfSymbolicLink(atPath: dst.path)
            guard sTarget == dTarget else {
                throw NSError(domain: "PrismMerge", code: 2, userInfo: [NSLocalizedDescriptionKey: L("符号链接目标不一致，已中止清理源文件", "Symlink target mismatch; preserved source symlink")])
            }
        case .package:
            guard let srcManifest = packageManifest(at: src),
                  let dstManifest = packageManifest(at: dst),
                  srcManifest.totalBytes == dstManifest.totalBytes,
                  srcManifest.files == dstManifest.files else {
                throw NSError(domain: "PrismMerge", code: 2, userInfo: [NSLocalizedDescriptionKey: L("软件包内容清单校验不一致，已保留源软件包", "Package manifest verification mismatch; preserved source package")])
            }
        }
    }

    internal static func verifyAndRemoveMovedSource(entry: MergePlanEntry, dst: URL) throws {
        try verifyIntegrity(src: entry.sourceURL, dst: dst, kind: entry.itemKind)
        try FileManager.default.removeItem(at: entry.sourceURL)
        FileLifecycleCoordinator.shared.emit(.permanentlyDeleted([entry.sourceURL]))
    }

    /// 严格通过系统废纸篓移除，对用户目录绝不静默回退至 FileManager.removeItem（仅在系统临时目录无废纸篓支持时允许清理临时副本）
    internal static func trashSafelyWithoutHardDelete(at url: URL) throws {
        do {
            var resulting: NSURL?
            try FileManager.default.trashItem(at: url, resultingItemURL: &resulting)
            if let trashedURL = resulting as URL? {
                FileLifecycleCoordinator.shared.emit(.moved(from: url, to: trashedURL))
            }
        } catch {
            let stdPath = url.resolvingSymlinksInPath().standardizedFileURL.path
            let tmpPath = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().standardizedFileURL.path
            if stdPath.hasPrefix(tmpPath + "/") || stdPath.hasPrefix("/private/tmp/") || stdPath.hasPrefix("/tmp/") {
                try FileManager.default.removeItem(at: url)
                FileLifecycleCoordinator.shared.emit(.permanentlyDeleted([url]))
            } else {
                throw error
            }
        }
    }

    /// 检查目录下是否仍有未移走的常规文件、符号链接或因权限受限无法遍历的子目录（忽略 .DS_Store）
    internal static func directoryContainsRemainingFiles(_ root: URL) -> Bool {
        let fm = FileManager.default
        if (try? fm.contentsOfDirectory(atPath: root.path)) == nil {
            return true
        }
        var hadEnumerationError = false
        guard let en = fm.enumerator(
            at: root,
            includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey],
            options: [],
            errorHandler: { _, _ in
                hadEnumerationError = true
                return false
            }
        ) else {
            return true
        }
        for case let item as URL in en {
            if isSystemMetadataJunk(item) { continue }
            let vals = try? item.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
            let isSym = vals?.isSymbolicLink ?? false
            let isDir = vals?.isDirectory ?? false
            if isSym || !isDir {
                return true
            }
            if isDir && (try? fm.contentsOfDirectory(atPath: item.path)) == nil {
                return true
            }
        }
        return hadEnumerationError
    }

    internal static func fileOrSymlinkExists(at url: URL) -> Bool {
        var st = stat()
        return lstat(url.path, &st) == 0
    }

    public static func uniqueDestinationURL(for url: URL) -> URL {
        if !fileOrSymlinkExists(at: url) { return url }
        let dir = url.deletingLastPathComponent()
        let ext = url.pathExtension
        let stem = url.deletingPathExtension().lastPathComponent
        var index = 2
        while true {
            let candidateName = ext.isEmpty ? "\(stem) (\(index))" : "\(stem) (\(index)).\(ext)"
            let candidate = dir.appendingPathComponent(candidateName)
            if !fileOrSymlinkExists(at: candidate) {
                return candidate
            }
            index += 1
        }
    }

    // MARK: - 多选同级目录智能合并引擎（E5）

    public enum MultiFolderDuplicateMode: String, CaseIterable, Codable, Sendable {
        case bySHA256Hash = "按内容哈希 (SHA-256) 智能去重"
        case byRelativePath = "仅按同名相对路径检测冲突"

        public var localizedName: String {
            switch self {
            case .bySHA256Hash: return L("按内容哈希 (SHA-256) 智能去重", "Smart Deduplicate by SHA-256 Hash")
            case .byRelativePath: return L("仅按同名相对路径检测冲突", "Match Conflicts by Relative Path Only")
            }
        }
    }

    public struct MultiFolderMergeReport: Sendable {
        public let targetDirectory: URL
        public let movedOrCopiedCount: Int
        public let deduplicatedCount: Int
        public let renamedCount: Int
        public let skippedCount: Int
        public let removedSourceFolders: Int
        public let errors: [String]
    }

    /// 将多个同级目录合并到指定目标目录：支持按内容 SHA-256 去重或按相对路径冲突处理，并可选择合并后清理空源目录
    public static func executeMultiFolderMerge(
        sourceFolders: [URL],
        targetDirectory: URL,
        duplicateMode: MultiFolderDuplicateMode,
        conflictPolicy: MergeConflictPolicy,
        moveFiles: Bool = true,
        trashMergedSources: Bool = true,
        trashConflictingSourcesOnSkip: Bool = true,
        progress: ((Int, Int) -> Void)? = nil,
        isCancelled: (() -> Bool)? = nil
    ) -> MultiFolderMergeReport {
        let fm = FileManager.default
        let targetStd = targetDirectory.standardizedFileURL
        try? fm.createDirectory(at: targetStd, withIntermediateDirectories: true)

        let targetCaseSensitive = volumeCaseSensitive(at: targetStd)
        var movedOrCopied = 0
        var deduplicated = 0
        var renamed = 0
        var skipped = 0
        var removedSources = 0
        var errors: [String] = []

        // 1. 过滤并校验所有源目录：拒绝与目标同物理目录、符号链接别名、大小写别名或父子嵌套重叠的目录，并对重复源目录去重
        var effectiveSources: [URL] = []
        var seenSourceIdentities: Set<FilePhysicalIdentity> = []
        var seenSourceCanonPaths: Set<String> = []

        for src in sourceFolders {
            if isSameOrNestedDirectory(src, targetStd, caseSensitive: targetCaseSensitive) {
                errors.append("\(src.lastPathComponent): " + L("源目录与目标目录指向同一位置或存在父子嵌套关系，已安全跳过", "Source overlaps or nests with target directory; safely skipped"))
                continue
            }
            let srcCanon = canonicalPath(src, caseSensitive: targetCaseSensitive)
            if let srcID = resolvedPhysicalIdentity(at: src) {
                if !seenSourceIdentities.insert(srcID).inserted {
                    continue
                }
            }
            if !seenSourceCanonPaths.insert(srcCanon).inserted {
                continue
            }
            effectiveSources.append(src)
        }

        // 2. 预先收集目标目录中已有文件的 SHA-256 与归属路径（当开启按内容哈希去重时）
        var knownHashOwners: [String: URL] = [:]
        if duplicateMode == .bySHA256Hash {
            if let existingEnum = fm.enumerator(
                at: targetStd,
                includingPropertiesForKeys: [.isRegularFileKey],
                options: [.skipsPackageDescendants]
            ) {
                for case let fURL as URL in existingEnum {
                    let isReg = (try? fURL.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) ?? false
                    if isReg, !CloudGuard.isDatalessOrSymlinkTargetDataless(fURL), let h = try? HashEngine.sha256Stream(url: fURL) {
                        knownHashOwners[h] = fURL
                    }
                }
            }
        }

        // 3. 收集所有待处理条目总数以便汇报进度
        var allWork: [(sourceRoot: URL, fileURL: URL, relPath: String, kind: MergeItemKind)] = []
        for srcRoot in effectiveSources {
            guard let enumerator = fm.enumerator(
                at: srcRoot,
                includingPropertiesForKeys: [.isRegularFileKey, .isPackageKey, .isSymbolicLinkKey],
                options: [.skipsPackageDescendants]
            ) else { continue }
            for case let fileURL as URL in enumerator {
                guard let vals = try? fileURL.resourceValues(forKeys: [.isRegularFileKey, .isPackageKey, .isSymbolicLinkKey]) else { continue }
                let kind: MergeItemKind
                if vals.isSymbolicLink == true { kind = .symlink }
                else if vals.isPackage == true { kind = .package }
                else if vals.isRegularFile == true {
                    if isSystemMetadataJunk(fileURL) { continue }
                    kind = .regularFile
                }
                else { continue }
                guard let rel = safeRelativePath(of: fileURL, under: srcRoot) else { continue }
                allWork.append((srcRoot, fileURL, rel, kind))
            }
        }

        var seenNormalizedDstPaths: Set<String> = []
        var keptInSourceRoots: Set<URL> = []
        var cancelled = false
        func isRegularFileNoFollow(at url: URL) -> Bool {
            var st = stat()
            return lstat(url.path, &st) == 0 && (st.st_mode & S_IFMT) == S_IFREG
        }

        let total = max(1, allWork.count)
        for (idx, item) in allWork.enumerated() {
            if isCancelled?() == true {
                cancelled = true
                break
            }
            defer { progress?(idx + 1, total) }
            do {
                let dstURL = targetStd.appendingPathComponent(item.relPath)
                if let sID = physicalIdentity(at: item.fileURL),
                   let dID = physicalIdentity(at: dstURL),
                   sID == dID {
                    errors.append("\(item.relPath): " + L("源与目标指向同一物理文件，已拒绝修改", "Source and destination refer to the same physical file; skipped"))
                    continue
                }

                // 1. 按内容 SHA-256 去重检查（验证目标归属文件真实存在且物理 inode 不同且哈希一致后，零废纸篓清理冗余副本）
                var srcHash: String? = nil
                if duplicateMode == .bySHA256Hash && item.kind == .regularFile && !CloudGuard.isDatalessOrSymlinkTargetDataless(item.fileURL) {
                    srcHash = try? HashEngine.sha256Stream(url: item.fileURL)
                    if let h = srcHash,
                       let ownerURL = knownHashOwners[h],
                       isRegularFileNoFollow(at: ownerURL),
                       isRegularFileNoFollow(at: item.fileURL),
                       physicalIdentity(at: ownerURL) != physicalIdentity(at: item.fileURL),
                       (try? HashEngine.sha256Stream(url: ownerURL)) == h {
                        if moveFiles {
                            guard isRegularFileNoFollow(at: ownerURL), isRegularFileNoFollow(at: item.fileURL) else {
                                errors.append("\(item.relPath): " + L("去重前检测到文件类型变更，已保留源文件", "File type changed before deduplication; kept source file"))
                                continue
                            }
                            try fm.removeItem(at: item.fileURL)
                            FileLifecycleCoordinator.shared.emit(.permanentlyDeleted([item.fileURL]))
                        }
                        deduplicated += 1
                        continue
                    }
                }

                let normKey = targetCaseSensitive ? item.relPath : item.relPath.lowercased()
                let intraBatchCaseCollision = !seenNormalizedDstPaths.insert(normKey).inserted
                let dstExists = fileOrSymlinkExists(at: dstURL)

                if !dstExists && !intraBatchCaseCollision {
                    try ensureSafeDestinationParent(for: dstURL, within: targetStd)
                    if moveFiles {
                        try moveOrCopyFile(from: item.fileURL, to: dstURL, kind: item.kind)
                    } else {
                        try copyFile(from: item.fileURL, to: dstURL, kind: item.kind)
                    }
                    if let h = srcHash { knownHashOwners[h] = dstURL }
                    movedOrCopied += 1
                    continue
                }

                if intraBatchCaseCollision {
                    let unique = uniqueDestinationURL(for: dstURL)
                    try ensureSafeDestinationParent(for: unique, within: targetStd)
                    if moveFiles {
                        try moveOrCopyFile(from: item.fileURL, to: unique, kind: item.kind)
                    } else {
                        try copyFile(from: item.fileURL, to: unique, kind: item.kind)
                    }
                    if let h = srcHash { knownHashOwners[h] = unique }
                    renamed += 1
                    continue
                }

                // 2. 同名相对路径冲突，先判哈希是否一致
                let srcVals = try? item.fileURL.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey])
                let dstVals = try? dstURL.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey])
                let srcSize = Int64(srcVals?.fileSize ?? 0)
                let dstSize = Int64(dstVals?.fileSize ?? 0)
                let srcMtime = srcVals?.contentModificationDate ?? .distantPast
                let dstMtime = dstVals?.contentModificationDate ?? .distantPast

                if item.kind == .regularFile && srcSize == dstSize && !CloudGuard.isDatalessOrSymlinkTargetDataless(item.fileURL) && !CloudGuard.isDatalessOrSymlinkTargetDataless(dstURL) {
                    let h1 = srcHash ?? (try? HashEngine.sha256Stream(url: item.fileURL))
                    let h2 = try? HashEngine.sha256Stream(url: dstURL)
                    if let h1, let h2, h1 == h2,
                       isRegularFileNoFollow(at: item.fileURL),
                       isRegularFileNoFollow(at: dstURL),
                       physicalIdentity(at: item.fileURL) != physicalIdentity(at: dstURL) {
                        if moveFiles {
                            guard isRegularFileNoFollow(at: dstURL), isRegularFileNoFollow(at: item.fileURL) else {
                                errors.append("\(item.relPath): " + L("去重前检测到文件类型变更，已保留源文件", "File type changed before deduplication; kept source file"))
                                continue
                            }
                            try fm.removeItem(at: item.fileURL)
                            FileLifecycleCoordinator.shared.emit(.permanentlyDeleted([item.fileURL]))
                        }
                        if knownHashOwners[h1] == nil { knownHashOwners[h1] = dstURL }
                        deduplicated += 1
                        continue
                    }
                }

                // 3. 按冲突策略执行
                let shouldOverwrite: Bool
                switch conflictPolicy {
                case .keepNewer: shouldOverwrite = srcMtime > dstMtime
                case .keepOlder: shouldOverwrite = srcMtime < dstMtime
                case .keepLarger: shouldOverwrite = srcSize > dstSize
                case .overwrite: shouldOverwrite = true
                case .skipExisting: shouldOverwrite = false
                case .keepBoth:
                    let unique = uniqueDestinationURL(for: dstURL)
                    try ensureSafeDestinationParent(for: unique, within: targetStd)
                    if moveFiles {
                        try moveOrCopyFile(from: item.fileURL, to: unique, kind: item.kind)
                    } else {
                        try copyFile(from: item.fileURL, to: unique, kind: item.kind)
                    }
                    if let h = srcHash { knownHashOwners[h] = unique }
                    renamed += 1
                    continue
                }

                if shouldOverwrite {
                    try ensureSafeDestinationParent(for: dstURL, within: targetStd)
                    try validateDestinationTypeForOverwrite(dstURL: dstURL, sourceKind: item.kind)
                    if moveFiles {
                        let synthEntry = MergePlanEntry(
                            relativePath: item.relPath,
                            sourceURL: item.fileURL,
                            destinationURL: dstURL,
                            itemKind: item.kind,
                            sourceSize: srcSize,
                            destinationSize: dstSize,
                            sourceMtime: srcMtime,
                            destinationMtime: dstMtime,
                            hashMatched: false,
                            action: .overwrite
                        )
                        if let backupWarning = try overwriteDestinationByMoving(entry: synthEntry) {
                            errors.append("\(item.relPath): \(backupWarning)")
                        }
                        FileLifecycleCoordinator.shared.emit(.moved(from: item.fileURL, to: dstURL))
                    } else {
                        let tempURL = dstURL.deletingLastPathComponent().appendingPathComponent(".prism_mmerge_\(UUID().uuidString)")
                        try copyFile(from: item.fileURL, to: tempURL, kind: item.kind)
                        do {
                            _ = try fm.replaceItemAt(dstURL, withItemAt: tempURL)
                            FileLifecycleCoordinator.shared.emit(.copied(from: item.fileURL, to: dstURL))
                        } catch {
                            try? fm.removeItem(at: tempURL)
                            throw error
                        }
                    }
                    if let h = srcHash { knownHashOwners[h] = dstURL }
                    movedOrCopied += 1
                } else {
                    if moveFiles && trashConflictingSourcesOnSkip {
                        try trashSafelyWithoutHardDelete(at: item.fileURL)
                        skipped += 1
                    } else {
                        skipped += 1
                        keptInSourceRoots.insert(item.sourceRoot)
                    }
                }
            } catch {
                errors.append("\(item.relPath): \(error.localizedDescription)")
            }
        }

        // 4. 按源目录粒度清理——仅跳过存在用户显式保留冲突文件的源目录，其余已清空且无不可读子目录的空壳源目录正常清理
        if !cancelled && trashMergedSources && moveFiles && errors.isEmpty {
            for srcRoot in effectiveSources where !keptInSourceRoots.contains(srcRoot) {
                if fm.fileExists(atPath: srcRoot.path) && !directoryContainsRemainingFiles(srcRoot) {
                    if (try? fm.removeItem(at: srcRoot)) != nil {
                        FileLifecycleCoordinator.shared.emit(.permanentlyDeleted([srcRoot]))
                        removedSources += 1
                    }
                }
            }
        }

        return MultiFolderMergeReport(
            targetDirectory: targetStd,
            movedOrCopiedCount: movedOrCopied,
            deduplicatedCount: deduplicated,
            renamedCount: renamed,
            skippedCount: skipped,
            removedSourceFolders: removedSources,
            errors: errors
        )
    }

    private static func copyFile(from src: URL, to dst: URL, kind: MergeItemKind) throws {
        let fm = FileManager.default
        if kind == .symlink {
            let linkDest = try fm.destinationOfSymbolicLink(atPath: src.path)
            try fm.createSymbolicLink(atPath: dst.path, withDestinationPath: linkDest)
        } else {
            guard !CloudGuard.containsDatalessItem(at: src) else {
                throw NSError(
                    domain: "PrismFolderMerge",
                    code: 412,
                    userInfo: [NSLocalizedDescriptionKey: L("源项目包含仅云端占位文件（iCloud Dataless），已拒绝复制以免触发静默下载", "Source contains cloud-only placeholder items (iCloud Dataless); copy refused to avoid silent downloads")]
                )
            }
            try CloudGuard.smartCopyItem(from: src, to: dst)
        }
    }

    public static func verifyAndTrashSourceFile(src: URL, dst: URL, kind: MergeItemKind) throws {
        try verifyIntegrity(src: src, dst: dst, kind: kind)
        try FileManager.default.removeItem(at: src)
        FileLifecycleCoordinator.shared.emit(.moved(from: src, to: dst))
    }

    private static func moveOrCopyFile(from src: URL, to dst: URL, kind: MergeItemKind) throws {
        let fm = FileManager.default
        if isSameVolume(src, dst.deletingLastPathComponent()) {
            try fm.moveItem(at: src, to: dst)
            FileLifecycleCoordinator.shared.emit(.moved(from: src, to: dst))
        } else {
            try copyFile(from: src, to: dst, kind: kind)
            try verifyAndTrashSourceFile(src: src, dst: dst, kind: kind)
        }
    }
}
