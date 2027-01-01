import Foundation

/// 单击已选中项重命名判定器（严格对齐 macOS 系统双击时间窗口 `NSEvent.doubleClickInterval`）：
/// 1) 任何双击/三击（`clickCount >= 2`）或带修饰键点击都会立刻重置并取消挂起的重命名；
/// 2) 只要项目**已经处于单选聚焦（高亮）状态**，且本次单击（`clickCount == 1`）**不在系统双击时间范围内**
/// （即：项目此前通过键盘/其他方式已高亮，或距离上次点击同一项已超过 `NSEvent.doubleClickInterval`），
/// 本次单击即视为触发重命名的动作，安排一个略大于系统双击间隔（`doubleClickInterval + 0.05s`）的可取消确认延迟；
/// 3) 若在确认延迟期间迎来第二次点击（正常双击打开已选中项），调用方立刻取消挂起任务，绝不误触发重命名。
public struct SpacedClickRenameGate: Sendable {
    public enum Decision: Equatable, Sendable {
        case recordSelection
        case scheduleRename(delay: TimeInterval)
        case cancelAndIgnore
    }

    private var lastTargetID: String?
    private var lastClickTime: TimeInterval = 0

    public init() {}

    /// 判定“非双击”所需的最小间隔：直接对齐系统双击时间窗口 `NSEvent.doubleClickInterval`
    public static func minPauseInterval(doubleClickInterval: TimeInterval) -> TimeInterval {
        max(doubleClickInterval, 0.15)
    }

    /// 触发重命名前等待确认不会变成双击的缓冲延迟（略大于系统双击间隔，兼顾跟手度与防双击误触）
    public static func confirmDelay(doubleClickInterval: TimeInterval) -> TimeInterval {
        max(doubleClickInterval + 0.05, 0.25)
    }

    public mutating func evaluateClick(
        targetID: String,
        clickCount: Int,
        hasModifierKeys: Bool,
        wasAlreadySingleSelected: Bool,
        isCurrentlyRenaming: Bool = false,
        now: TimeInterval,
        doubleClickInterval: TimeInterval
    ) -> Decision {
        // 已处于内联重命名编辑状态时，再次点击项目应交由系统结束焦点并保存，绝不可取消后再重新进入重命名
        guard !isCurrentlyRenaming else {
            reset()
            return .cancelAndIgnore
        }

        guard !hasModifierKeys else {
            reset()
            return .cancelAndIgnore
        }

        // 双击 / 三击：严格视为打开或选择操作，立刻取消任何挂起的重命名
        if clickCount >= 2 {
            reset()
            return .cancelAndIgnore
        }

        guard clickCount == 1 else {
            reset()
            return .cancelAndIgnore
        }

        if wasAlreadySingleSelected {
            let dci = Self.minPauseInterval(doubleClickInterval: doubleClickInterval)
            // 若刚刚在双击时间窗口内点过同一个项目，则视为处于双击窗口内，不触发重命名
            if let prev = lastTargetID, prev == targetID, lastClickTime > 0, (now - lastClickTime) <= dci {
                lastClickTime = now
                return .cancelAndIgnore
            }
            // 项目已高亮且本次单击明确不在双击时间范围内（含键盘高亮后首次单击、或超过 doubleClickInterval 后再单击）
            reset()
            return .scheduleRename(delay: Self.confirmDelay(doubleClickInterval: doubleClickInterval))
        }

        lastTargetID = targetID
        lastClickTime = now
        return .recordSelection
    }

    public mutating func reset() {
        lastTargetID = nil
        lastClickTime = 0
    }
}
