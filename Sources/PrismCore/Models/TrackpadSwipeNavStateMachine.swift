import Foundation
import CoreGraphics

public enum TrackpadSwipeDirection: Equatable, Sendable {
    case back
    case forward
}

public enum TrackpadSwipeHapticEvent: Equatable, Sendable {
    case none
    /// 机械发条/腕表表冠式颗粒刻度震动（`intensity` 0...1，随进度逼近阈值递增）
    case ratchetTick(intensity: CGFloat)
    /// 滑到临界点（100%）瞬间触发的到位重震锁止（手指仍在触控板上）
    case armedLock
    /// 到达临界点后反悔回拉解除锁定的轻脆解锁反馈
    case disarmUnlock
}

public enum TrackpadSwipeFeedbackState: Equatable, Sendable {
    case hidden
    /// 正在持续滑动：`progress` 为 0...1，`armed` 为 true 表示已超过阈值，松手即触发导航
    case tracking(direction: TrackpadSwipeDirection, progress: CGFloat, armed: Bool, shouldFireArmHaptic: Bool)
    /// 松手确认触发导航
    case committed(direction: TrackpadSwipeDirection)
}

/// 审慎的双指左右滑前进/后退状态机：
/// 1. 列表视图存在横向滚动溢出时，必须「从左边缘开始右滑」或「从右边缘开始左滑」才允许进入导航手势，
/// 彻底防止横向查看多列数据时滑到边缘误触后退/前进。
/// 2. 采用更高阈值 + 实时进度提示（「继续滑动以返回」→「松手返回上一页」）+ 机械表冠式加速刻度震动与到位重震。
public struct TrackpadSwipeNavStateMachine: Sendable {
    /// 指数级收窄的机械表冠棘轮刻度点（间距 0.22→0.20→0.16→0.12→0.08）：
    /// 刻意在 84% 处收尾，在撞上 100% 锁止壁之前留出 16%（约 70~100ms）空白缓冲带，
    /// 彻底避开 macOS WindowServer 约 50~60ms 的 Taptic Engine 硬件消抖窗口，确保 100% 锁止重震绝不被系统吞掉。
    public static let ratchetNotches: [CGFloat] = [0.06, 0.28, 0.48, 0.64, 0.76, 0.84]

    public private(set) var isActive: Bool = false
    public private(set) var startedAtLeftEdge: Bool = false
    public private(set) var startedAtRightEdge: Bool = false
    public private(set) var hasHorizontalOverflow: Bool = false
    public private(set) var isListView: Bool = false
    public private(set) var accumX: CGFloat = 0
    public private(set) var armedDirection: TrackpadSwipeDirection? = nil
    public private(set) var lastHapticEvent: TrackpadSwipeHapticEvent = .none
    private var hasFiredArmHaptic: Bool = false
    private var lastNotchIndex: Int = -1

    public init() {}

    public var triggerThreshold: CGFloat {
        if isListView {
            return hasHorizontalOverflow ? 165.0 : 138.0
        }
        return 118.0
    }

    public var revealThreshold: CGFloat {
        if isListView {
            return hasHorizontalOverflow ? 20.0 : 18.0
        }
        return 14.0
    }

    public var horizontalAxisRatio: CGFloat {
        (isListView && hasHorizontalOverflow) ? 1.85 : 1.45
    }

    public mutating func begin(
        atLeftEdge: Bool,
        atRightEdge: Bool,
        hasHorizontalOverflow: Bool,
        isListView: Bool
    ) {
        self.isActive = true
        self.startedAtLeftEdge = atLeftEdge
        self.startedAtRightEdge = atRightEdge
        self.hasHorizontalOverflow = hasHorizontalOverflow
        self.isListView = isListView
        self.accumX = 0
        self.armedDirection = nil
        self.hasFiredArmHaptic = false
        self.lastNotchIndex = -1
        self.lastHapticEvent = .none
    }

    public mutating func update(
        deltaX: CGFloat,
        deltaY: CGFloat,
        atLeftEdge: Bool,
        atRightEdge: Bool,
        canGoBack: Bool,
        canGoForward: Bool
    ) -> TrackpadSwipeFeedbackState {
        lastHapticEvent = .none
        guard isActive else { return .hidden }

        // 若已经进入视觉提示阶段，允许反向微调取消；否则要求严格水平滑动比例
        let alreadyShowing = abs(accumX) >= revealThreshold
        if !alreadyShowing && abs(deltaX) <= abs(deltaY) * horizontalAxisRatio {
            return .hidden
        }

        // 判定当前方向是否满足边缘起滑条件
        let candidateBack = (accumX > 0) || (accumX == 0 && deltaX > 0)
        let candidateForward = (accumX < 0) || (accumX == 0 && deltaX < 0)

        if candidateBack {
            guard canGoBack, atLeftEdge else {
                resetProgress()
                return .hidden
            }
            if hasHorizontalOverflow && !startedAtLeftEdge {
                resetProgress()
                return .hidden
            }
            accumX = max(0, accumX + deltaX)
        } else if candidateForward {
            guard canGoForward, atRightEdge else {
                resetProgress()
                return .hidden
            }
            if hasHorizontalOverflow && !startedAtRightEdge {
                resetProgress()
                return .hidden
            }
            accumX = min(0, accumX + deltaX)
        } else {
            return .hidden
        }

        let magnitude = abs(accumX)
        guard magnitude >= revealThreshold else {
            armedDirection = nil
            hasFiredArmHaptic = false
            lastNotchIndex = -1
            return .hidden
        }

        let dir: TrackpadSwipeDirection = accumX > 0 ? .back : .forward
        let rawProgress = (magnitude - revealThreshold) / max(1.0, triggerThreshold - revealThreshold)
        let clampedProgress = min(1.0, max(0.0, rawProgress))

        var shouldFireHaptic = false
        if clampedProgress >= 1.0 {
            if armedDirection != dir {
                armedDirection = dir
                if !hasFiredArmHaptic {
                    hasFiredArmHaptic = true
                    shouldFireHaptic = true
                    lastNotchIndex = Self.ratchetNotches.count
                    lastHapticEvent = .armedLock
                }
            }
        } else if armedDirection != nil && clampedProgress < 0.80 {
            // 用户到达临界点后往回拉时解除武装，给一次轻脆解锁刻度
            armedDirection = nil
            hasFiredArmHaptic = false
            lastNotchIndex = Self.notchIndex(for: clampedProgress)
            lastHapticEvent = .disarmUnlock
        } else if armedDirection == nil {
            // 尚未锁定期间，按非线性刻度点触发“哒哒哒”表冠颗粒震动（前进加速、回拉轻拨）
            let currentNotch = Self.notchIndex(for: clampedProgress)
            if currentNotch > lastNotchIndex {
                lastNotchIndex = currentNotch
                let denom = CGFloat(max(1, Self.ratchetNotches.count - 1))
                let intensity = min(1.0, max(0.0, CGFloat(currentNotch) / denom))
                lastHapticEvent = .ratchetTick(intensity: intensity)
            } else if currentNotch < lastNotchIndex {
                lastNotchIndex = currentNotch
                lastHapticEvent = .ratchetTick(intensity: 0.15)
            }
        }

        return .tracking(
            direction: dir,
            progress: clampedProgress,
            armed: armedDirection == dir,
            shouldFireArmHaptic: shouldFireHaptic
        )
    }

    private static func notchIndex(for progress: CGFloat) -> Int {
        var idx = -1
        for (i, threshold) in ratchetNotches.enumerated() {
            if progress >= threshold {
                idx = i
            } else {
                break
            }
        }
        return idx
    }

    public mutating func end() -> TrackpadSwipeFeedbackState {
        defer { resetAll() }
        if let dir = armedDirection {
            return .committed(direction: dir)
        }
        return .hidden
    }

    public mutating func cancel() -> TrackpadSwipeFeedbackState {
        resetAll()
        return .hidden
    }

    private mutating func resetProgress() {
        accumX = 0
        armedDirection = nil
        hasFiredArmHaptic = false
        lastNotchIndex = -1
        lastHapticEvent = .none
    }

    private mutating func resetAll() {
        isActive = false
        startedAtLeftEdge = false
        startedAtRightEdge = false
        accumX = 0
        armedDirection = nil
        hasFiredArmHaptic = false
        lastNotchIndex = -1
        lastHapticEvent = .none
    }
}
