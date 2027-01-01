import Foundation
import AppKit
import QuartzCore

@MainActor
public final class GridDragVisibilityHelper {
    public struct TrackedItem {
        public let sessionGeneration: UInt64
        public weak var collectionView: NSCollectionView?
        public weak var item: NSCollectionViewItem?
        public let indexPath: IndexPath
        public let expectedPath: String

        public init(
            sessionGeneration: UInt64,
            collectionView: NSCollectionView?,
            item: NSCollectionViewItem?,
            indexPath: IndexPath,
            expectedPath: String
        ) {
            self.sessionGeneration = sessionGeneration
            self.collectionView = collectionView
            self.item = item
            self.indexPath = indexPath
            self.expectedPath = expectedPath
        }
    }

    /// 全局缓存的 1×1 全透明 CGImage，避免批量拖拽 200+ 文件时反复分配闭包型 NSImage
    nonisolated private static let sharedTransparent1x1CGImage: CGImage? = {
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        let bitmapInfo = CGImageAlphaInfo.premultipliedLast.rawValue
        guard let ctx = CGContext(
            data: nil,
            width: 1,
            height: 1,
            bitsPerComponent: 8,
            bytesPerRow: 4,
            space: colorSpace,
            bitmapInfo: bitmapInfo
        ) else { return nil }
        ctx.clear(CGRect(x: 0, y: 0, width: 1, height: 1))
        return ctx.makeImage()
    }()

    /// 生成 1×1 全透明占位图，避免批量拖拽超过 maxVisible 项时返回空数组 `{ [] }` 破坏 AppKit 拖拽源隐藏/回弹状态机
    nonisolated public static func makeTransparentPlaceholderImage() -> NSImage {
        if let cgImage = sharedTransparent1x1CGImage {
            return NSImage(cgImage: cgImage, size: NSSize(width: 1, height: 1))
        }
        return NSImage(size: NSSize(width: 1, height: 1))
    }

    /// 生成 1×1 全透明占位拖拽组件，替代空数组 `{ [] }`
    nonisolated public static func makeTransparentPlaceholderComponents() -> [NSDraggingImageComponent] {
        let comp = NSDraggingImageComponent(key: .icon)
        comp.contents = Self.sharedTransparent1x1CGImage ?? makeTransparentPlaceholderImage()
        comp.frame = NSRect(x: 0, y: 0, width: 1, height: 1)
        return [comp]
    }

    /// 将单个 NSCollectionViewItem 及其 backing layer 恢复到完全可见状态
    public static func restoreItemVisibility(_ item: NSCollectionViewItem) {
        let view = item.view
        view.isHidden = false
        view.alphaValue = 1.0
        if let layer = view.layer {
            layer.isHidden = false
            layer.opacity = 1.0
        }
        view.needsDisplay = true
    }

    /// 在禁用隐式动画的 CATransaction 内，统一恢复所有集合视图的 visibleItems() 及有效 trackedItems（绝不遍历 subviews，也不触发 reloadData()）
    @discardableResult
    public static func restoreAll(
        collectionViews: [NSCollectionView],
        trackedItems: inout [TrackedItem],
        representedPathProvider: (NSCollectionViewItem) -> String?
    ) -> Int {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        defer { CATransaction.commit() }

        var restoredSet = Set<ObjectIdentifier>()

        for cv in collectionViews {
            for item in cv.visibleItems() {
                restoreItemVisibility(item)
                restoredSet.insert(ObjectIdentifier(item))
            }
        }

        var liveTracked: [TrackedItem] = []
        for entry in trackedItems {
            guard let cv = entry.collectionView else { continue }
            var candidates: [NSCollectionViewItem] = []
            if let item = entry.item, item.collectionView === cv, cv.indexPath(for: item) != nil {
                candidates.append(item)
            }
            let section = entry.indexPath.section
            let itemIndex = entry.indexPath.item
            if section >= 0,
               section < cv.numberOfSections,
               itemIndex >= 0,
               itemIndex < cv.numberOfItems(inSection: section),
               let byIndexPath = cv.item(at: entry.indexPath),
               !candidates.contains(where: { $0 === byIndexPath }) {
                candidates.append(byIndexPath)
            }
            var matchedAny = false
            for candidate in candidates {
                if !entry.expectedPath.isEmpty,
                   let actualPath = representedPathProvider(candidate),
                   actualPath != entry.expectedPath {
                    continue
                }
                restoreItemVisibility(candidate)
                restoredSet.insert(ObjectIdentifier(candidate))
                matchedAny = true
            }
            if matchedAny || entry.item == nil {
                liveTracked.append(entry)
            }
        }
        trackedItems = liveTracked

        for cv in collectionViews {
            cv.needsDisplay = true
        }
        return restoredSet.count
    }

    /// 清理指定会话代次的追踪记录，避免延迟兜底误清后续新拖拽会话的追踪项
    public static func pruneTrackedItems(
        _ trackedItems: inout [TrackedItem],
        completedSessionGeneration: UInt64
    ) {
        trackedItems.removeAll { $0.sessionGeneration == completedSessionGeneration || $0.collectionView == nil }
    }

    /// 包冲突弹窗决策归一化（取消时立即触发双栏可见性恢复）
    public enum PackageConflictResolution: Equatable {
        case replaceExisting
        case keepBoth
        case cancelled
    }

    public static func resolvePackageConflictDecision(
        alertResponse: NSApplication.ModalResponse,
        onRestoreVisibility: () -> Void
    ) -> PackageConflictResolution {
        switch alertResponse {
        case .alertFirstButtonReturn:
            return .replaceExisting
        case .alertSecondButtonReturn:
            return .keepBoth
        default:
            onRestoreVisibility()
            return .cancelled
        }
    }
}
