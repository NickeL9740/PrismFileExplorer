import Foundation

/// 全仓统一文件生命周期事件（移动、批量移动/重命名、复制、永久删除）
public enum FileLifecycleEvent: Sendable {
    case moved(from: URL, to: URL)
    case batchMoved([(from: URL, to: URL)])
    case copied(from: URL, to: URL)
    case permanentlyDeleted([URL])
}

/// 全仓统一文件生命周期协调器
/// 任何模块完成磁盘文件/目录变更后，只需调用 `FileLifecycleCoordinator.shared.emit(...)`，
/// 即可一次性原子同步所有路径索引存储（星级、压缩包阅读进度、目录列偏好、定时清理标记、
/// 主题路径配置及去重排除目录），杜绝各引擎分散直调 `FileManager` 导致的元数据断链与孤儿键。
public final class FileLifecycleCoordinator: @unchecked Sendable {
    public static let shared = FileLifecycleCoordinator()

    private static let dupExcludedRootsDefaultsKey = "com.nickel9740.prism.dupExcludedRoots.v1"

    private init() {}

    public func emit(_ event: FileLifecycleEvent) {
        switch event {
        case .moved(let from, let to):
            let pairs = [(from: from, to: to)]
            FileRatingStore.shared.batchMigratePaths(pairs)
            ArchiveReadingProgressStore.shared.batchMigratePaths(pairs)
            DirectoryColumnStore.shared.batchMigratePaths(pairs)
            JunkCleanerService.shared.batchMigratePaths(pairs)
            VisionSemanticIndexer.shared.handleFileMoved(from: from, to: to)
            DiskAnalysisScanCache.shared.invalidate(affecting: [from.path, to.path])
            migrateExcludedRoots(pairs)
            migrateThemeConfigPaths(pairs)

        case .batchMoved(let pairs):
            guard !pairs.isEmpty else { return }
            FileRatingStore.shared.batchMigratePaths(pairs)
            ArchiveReadingProgressStore.shared.batchMigratePaths(pairs)
            DirectoryColumnStore.shared.batchMigratePaths(pairs)
            JunkCleanerService.shared.batchMigratePaths(pairs)
            VisionSemanticIndexer.shared.handleFilesMoved(pairs)
            DiskAnalysisScanCache.shared.invalidate(affecting: pairs.flatMap { [$0.from.path, $0.to.path] })
            migrateExcludedRoots(pairs)
            migrateThemeConfigPaths(pairs)

        case .copied(let from, let to):
            FileRatingStore.shared.copyRating(from: from, to: to)
            DiskAnalysisScanCache.shared.invalidate(affecting: [to.path])

        case .permanentlyDeleted(let urls):
            guard !urls.isEmpty else { return }
            FileRatingStore.shared.purgeRatings(forDeletedURLs: urls)
            ArchiveReadingProgressStore.shared.purge(forDeletedURLs: urls)
            DirectoryColumnStore.shared.purge(forDeletedURLs: urls)
            JunkCleanerService.shared.purge(forDeletedURLs: urls)
            VisionSemanticIndexer.shared.removePaths(urls)
            DiskAnalysisScanCache.shared.invalidate(affecting: urls.map(\.path))
            purgeExcludedRoots(urls)
            purgeThemeConfigPaths(urls)
        }
    }

    // MARK: - Path Remap Helpers

    private static func remapPath(_ path: String, using normalizedPairs: [(oldKey: String, newKey: String)]) -> String? {
        let std = URL(fileURLWithPath: path).standardizedFileURL.path
        for pair in normalizedPairs {
            if std == pair.oldKey {
                return pair.newKey
            }
            let prefix = pair.oldKey + "/"
            if std.hasPrefix(prefix) {
                return pair.newKey + "/" + String(std.dropFirst(prefix.count))
            }
        }
        return nil
    }

    private static func matchesDeleted(_ path: String, targets: [String]) -> Bool {
        let std = URL(fileURLWithPath: path).standardizedFileURL.path
        for target in targets {
            if std == target { return true }
            let prefix = target.hasSuffix("/") ? target : target + "/"
            if std.hasPrefix(prefix) { return true }
        }
        return false
    }

    // MARK: - DiskUsageSheet Excluded Roots (UserDefaults)

    private func migrateExcludedRoots(_ pairs: [(from: URL, to: URL)]) {
        guard let existing = UserDefaults.standard.stringArray(forKey: Self.dupExcludedRootsDefaultsKey),
              !existing.isEmpty else { return }
        let normPairs = pairs.compactMap { p -> (oldKey: String, newKey: String)? in
            let o = p.from.standardizedFileURL.path
            let n = p.to.standardizedFileURL.path
            return o == n ? nil : (o, n)
        }
        guard !normPairs.isEmpty else { return }
        var changed = false
        let updated = existing.map { path -> String in
            if let remapped = Self.remapPath(path, using: normPairs) {
                changed = true
                return remapped
            }
            return path
        }
        if changed {
            UserDefaults.standard.set(updated, forKey: Self.dupExcludedRootsDefaultsKey)
        }
    }

    private func purgeExcludedRoots(_ urls: [URL]) {
        guard let existing = UserDefaults.standard.stringArray(forKey: Self.dupExcludedRootsDefaultsKey),
              !existing.isEmpty else { return }
        let targets = urls.map { $0.standardizedFileURL.path }
        let filtered = existing.filter { !Self.matchesDeleted($0, targets: targets) }
        if filtered.count != existing.count {
            UserDefaults.standard.set(filtered, forKey: Self.dupExcludedRootsDefaultsKey)
        }
    }

    // MARK: - ThemeConfig Path-Indexed Settings (only mutates & saves when a tracked path actually matched)

    private func migrateThemeConfigPaths(_ pairs: [(from: URL, to: URL)]) {
        let normPairs = pairs.compactMap { p -> (oldKey: String, newKey: String)? in
            let o = p.from.standardizedFileURL.path
            let n = p.to.standardizedFileURL.path
            // 移入废纸篓或内部暂存目录时不把侧边栏收藏/排序/壁纸改写为废纸篓路径
            if FileRatingStore.isHiddenSystemStagingURL(p.to) { return nil }
            return o == n ? nil : (o, n)
        }
        guard !normPairs.isEmpty else { return }

        _ = ThemeConfig.updateIfChanged(postNotification: false) { cfg in
            var changed = false

            func remapArray(_ arr: inout [String]) {
                for i in arr.indices {
                    if let r = Self.remapPath(arr[i], using: normPairs) {
                        arr[i] = r
                        changed = true
                    }
                }
            }

            remapArray(&cfg.pinnedSidebarPaths)
            remapArray(&cfg.deepPreviewFolderPaths)
            remapArray(&cfg.visionIndexedFolders)
            remapArray(&cfg.everythingIndexedFolders)

            if let wp = cfg.wallpaperPath, let r = Self.remapPath(wp, using: normPairs) {
                cfg.wallpaperPath = r
                changed = true
            }
            if let gs = cfg.globalSlideshowFolderPath, let r = Self.remapPath(gs, using: normPairs) {
                cfg.globalSlideshowFolderPath = r
                changed = true
            }

            if !cfg.perDirectorySort.isEmpty {
                var newSort: [String: DirectorySortPreference] = [:]
                var sortChanged = false
                for (k, v) in cfg.perDirectorySort {
                    if let r = Self.remapPath(k, using: normPairs) {
                        newSort[r] = v
                        sortChanged = true
                    } else {
                        newSort[k] = v
                    }
                }
                if sortChanged {
                    cfg.perDirectorySort = newSort
                    changed = true
                }
            }

            if !cfg.directoryWallpaperRules.isEmpty {
                for i in cfg.directoryWallpaperRules.indices {
                    if let rDir = Self.remapPath(cfg.directoryWallpaperRules[i].directoryPath, using: normPairs) {
                        cfg.directoryWallpaperRules[i].directoryPath = rDir
                        changed = true
                    }
                    if let img = cfg.directoryWallpaperRules[i].imagePath,
                       let rImg = Self.remapPath(img, using: normPairs) {
                        cfg.directoryWallpaperRules[i].imagePath = rImg
                        changed = true
                    }
                }
            }

            return changed
        }
    }

    private func purgeThemeConfigPaths(_ urls: [URL]) {
        let targets = urls.map { $0.standardizedFileURL.path }
        guard !targets.isEmpty else { return }

        _ = ThemeConfig.updateIfChanged(postNotification: false) { cfg in
            var changed = false

            func filterArray(_ arr: inout [String]) {
                let before = arr.count
                arr.removeAll { Self.matchesDeleted($0, targets: targets) }
                if arr.count != before { changed = true }
            }

            filterArray(&cfg.pinnedSidebarPaths)
            filterArray(&cfg.deepPreviewFolderPaths)
            filterArray(&cfg.visionIndexedFolders)
            filterArray(&cfg.everythingIndexedFolders)

            if let wp = cfg.wallpaperPath, Self.matchesDeleted(wp, targets: targets) {
                cfg.wallpaperPath = nil
                changed = true
            }
            if let gs = cfg.globalSlideshowFolderPath, Self.matchesDeleted(gs, targets: targets) {
                cfg.globalSlideshowFolderPath = nil
                changed = true
            }

            let sortBefore = cfg.perDirectorySort.count
            cfg.perDirectorySort = cfg.perDirectorySort.filter { !Self.matchesDeleted($0.key, targets: targets) }
            if cfg.perDirectorySort.count != sortBefore { changed = true }

            let wpBefore = cfg.directoryWallpaperRules.count
            cfg.directoryWallpaperRules.removeAll {
                Self.matchesDeleted($0.directoryPath, targets: targets)
                    || ($0.imagePath.map { Self.matchesDeleted($0, targets: targets) } ?? false)
            }
            if cfg.directoryWallpaperRules.count != wpBefore { changed = true }

            return changed
        }
    }
}
