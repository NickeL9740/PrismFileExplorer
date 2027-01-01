import Foundation

/// 增量列表差异计算结果，用于 List / Grid / Column / Gallery 视图在同目录局部变更时
/// 执行零闪烁的原地增删改（而非全量 `reloadData()` 重绘所有缩略图与丢失焦点）。
public struct IncrementalListDiff: Equatable, Sendable {
    /// 需要从旧数组中移除的行/项索引（旧坐标系）
    public let removedIndices: IndexSet
    /// 需要插入到新数组中的行/项索引（新坐标系）
    public let insertedIndices: IndexSet
    /// 增删完成后，内容发生变化的既有项索引（新坐标系）
    public let reloadedNewIndices: IndexSet
    /// 当共同存活项的相对顺序发生变化、或批量变更过大时回退为全量刷新（仍会保留选中项与焦点）
    public let requiresFullReload: Bool

    public static let empty = IncrementalListDiff(
        removedIndices: IndexSet(),
        insertedIndices: IndexSet(),
        reloadedNewIndices: IndexSet(),
        requiresFullReload: false
    )

    public static let fullReload = IncrementalListDiff(
        removedIndices: IndexSet(),
        insertedIndices: IndexSet(),
        reloadedNewIndices: IndexSet(),
        requiresFullReload: true
    )

    public var hasChanges: Bool {
        requiresFullReload || !removedIndices.isEmpty || !insertedIndices.isEmpty || !reloadedNewIndices.isEmpty
    }

    public init(
        removedIndices: IndexSet,
        insertedIndices: IndexSet,
        reloadedNewIndices: IndexSet,
        requiresFullReload: Bool
    ) {
        self.removedIndices = removedIndices
        self.insertedIndices = insertedIndices
        self.reloadedNewIndices = reloadedNewIndices
        self.requiresFullReload = requiresFullReload
    }

    /// 比较两个 `FileItem` 列表，计算最小增量更新集合。
    /// - Note: 当单个文件被重命名时，旧 ID 被移除、新 ID 被插入，其余所有存活项的相对顺序保持不变，
    /// 因此即使重命名导致排序位置移动，也仅需 1 次删除 + 1 次插入，不会触发全目录刷新闪烁。
    public static func compute(old: [FileItem], new: [FileItem], maxStructuralChanges: Int = 200) -> IncrementalListDiff {
        if old.isEmpty && new.isEmpty {
            return .empty
        }
        if old.isEmpty || new.isEmpty {
            return .fullReload
        }

        var oldIndexByID: [String: Int] = [:]
        oldIndexByID.reserveCapacity(old.count)
        for (idx, item) in old.enumerated() {
            if oldIndexByID[item.id] != nil {
                return .fullReload
            }
            oldIndexByID[item.id] = idx
        }

        var newIndexByID: [String: Int] = [:]
        newIndexByID.reserveCapacity(new.count)
        for (idx, item) in new.enumerated() {
            if newIndexByID[item.id] != nil {
                return .fullReload
            }
            newIndexByID[item.id] = idx
        }

        // 检查共同存活项的相对顺序是否保持严格递增
        var lastSurvivingOldIdx = -1
        for item in new {
            if let oldIdx = oldIndexByID[item.id] {
                if oldIdx < lastSurvivingOldIdx {
                    return .fullReload
                }
                lastSurvivingOldIdx = oldIdx
            }
        }

        var removed = IndexSet()
        for (idx, item) in old.enumerated() where newIndexByID[item.id] == nil {
            removed.insert(idx)
        }

        var inserted = IndexSet()
        var reloaded = IndexSet()
        for (newIdx, newItem) in new.enumerated() {
            if let oldIdx = oldIndexByID[newItem.id] {
                if hasVisibleContentChanged(old[oldIdx], newItem) {
                    reloaded.insert(newIdx)
                }
            } else {
                inserted.insert(newIdx)
            }
        }

        if removed.count + inserted.count > maxStructuralChanges {
            return .fullReload
        }

        return IncrementalListDiff(
            removedIndices: removed,
            insertedIndices: inserted,
            reloadedNewIndices: reloaded,
            requiresFullReload: false
        )
    }

    /// 判断同一文件项的可见属性是否发生变化（标签、星级、备注、大小、修改时间、权限、Git、媒体属性等）
    public static func hasVisibleContentChanged(_ lhs: FileItem, _ rhs: FileItem) -> Bool {
        if lhs.name != rhs.name { return true }
        if lhs.size != rhs.size { return true }
        if lhs.modificationDate != rhs.modificationDate { return true }
        if lhs.finderTags != rhs.finderTags { return true }
        if lhs.finderComment != rhs.finderComment { return true }
        if lhs.starRating != rhs.starRating { return true }
        if lhs.posixPermissions != rhs.posixPermissions { return true }
        if lhs.gitStatus != rhs.gitStatus { return true }
        if lhs.gitSummary != rhs.gitSummary { return true }
        if lhs.mediaMetadata != rhs.mediaMetadata { return true }
        if lhs.childItemCount != rhs.childItemCount { return true }
        if lhs.sha256Hash != rhs.sha256Hash { return true }
        return false
    }

    /// 当原选中的全部项目都消失（例如移动或删除）时，按「当时最后一个选中项目的下一个存活项目」计算新聚焦 ID；
    /// 例如 ABCDE 中选中 A、C 并移走后，最后一个选中项是 C（索引 2），向后找到第一个存活项 D；
    /// 若最后一个选中项之后已无存活项，则向前寻找最近的存活项；若目录已空则返回 nil。
    public static func nextSurvivingSelectionID(
        oldIDs: [String],
        selectedOldIndices: IndexSet,
        newIDs: [String]
    ) -> String? {
        guard !selectedOldIndices.isEmpty, !newIDs.isEmpty else { return nil }
        let newSet = Set(newIDs)
        guard let lastIdx = selectedOldIndices.max() else { return nil }
        if lastIdx + 1 < oldIDs.count {
            for i in (lastIdx + 1)..<oldIDs.count {
                if newSet.contains(oldIDs[i]) {
                    return oldIDs[i]
                }
            }
        }
        if lastIdx > 0 {
            for i in stride(from: min(lastIdx - 1, oldIDs.count - 1), through: 0, by: -1) {
                if newSet.contains(oldIDs[i]) {
                    return oldIDs[i]
                }
            }
        }
        return newIDs.last
    }
}
