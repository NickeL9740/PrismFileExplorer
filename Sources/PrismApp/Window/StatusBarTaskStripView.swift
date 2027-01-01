import AppKit
import PrismCore

/// 底部状态栏中央进度条“标签”模型（支持单任务文字+进度条，以及多任务浏览器标签式动态压缩 + 悬停可交互浮窗详情）
public struct StatusBarTaskItem: Equatable, Sendable {
    public let id: String
    public let kind: String
    public let title: String
    public let detail: String
    public let completed: Int
    public let total: Int
    /// 0.0...1.0；小于 0 表示不确定进度
    public let fraction: Double
    public let isFinished: Bool
    public let isPaused: Bool
    public let canPause: Bool
    public let canCancel: Bool
    public let canOpenWindow: Bool
    /// 为 true 时，任务完成后仍常驻底部状态栏显示绿色「已完成」胶囊，直至用户点击查看或手动关闭提示
    public let keepUntilDismissed: Bool
    /// 主题强调色种类（避免非 Sendable NSColor 跨 actor 传递）
    public let tone: Tone

    public enum Tone: String, Equatable, Sendable {
        case accent   // 移动 / 复制 / 通用任务
        case media    // 媒体元数据解析 / 索引
        case loading  // 目录加载 / 文件夹大小统计
        case warning  // 清理 / 删除 / 废纸篓
        case success  // 已完成
    }

    public init(
        id: String,
        kind: String,
        title: String,
        detail: String = "",
        completed: Int = 0,
        total: Int = 0,
        fraction: Double? = nil,
        isFinished: Bool = false,
        isPaused: Bool = false,
        canPause: Bool = false,
        canCancel: Bool = false,
        canOpenWindow: Bool = false,
        keepUntilDismissed: Bool = false,
        tone: Tone = .accent
    ) {
        self.id = id
        self.kind = kind
        self.title = title
        self.detail = detail
        self.completed = completed
        self.total = total
        if let fraction {
            self.fraction = fraction
        } else if isFinished {
            self.fraction = 1.0
        } else if total > 0 {
            self.fraction = min(1.0, max(0.0, Double(completed) / Double(total)))
        } else {
            self.fraction = -1.0
        }
        self.isFinished = isFinished
        self.isPaused = isPaused
        self.canPause = canPause
        self.canCancel = canCancel
        self.canOpenWindow = canOpenWindow
        self.keepUntilDismissed = keepUntilDismissed
        self.tone = (isFinished && tone != .warning) ? .success : tone
    }

    public static let progressNotification = Notification.Name("com.nickel9740.prism.statusBarTaskProgress")
    public static let dismissNotification = Notification.Name("com.nickel9740.prism.statusBarTaskDismiss")

    @MainActor
    public static func post(_ item: StatusBarTaskItem) {
        StatusBarTaskStore.shared.record(item)
        NotificationCenter.default.post(name: progressNotification, object: item)
    }

    @MainActor
    public static func dismiss(id: String) {
        StatusBarTaskStore.shared.remove(id: id)
        NotificationCenter.default.post(name: dismissNotification, object: id)
    }
}

/// 跨窗口状态栏任务注册表：确保关掉所有主窗口后再新开窗口时，仍在后台运行或已完成待查看的任务进度条立刻可见
@MainActor
public final class StatusBarTaskStore {
    public static let shared = StatusBarTaskStore()
    private var orderedIDs: [String] = []
    private var itemsByID: [String: StatusBarTaskItem] = [:]

    public var activeItems: [StatusBarTaskItem] {
        orderedIDs.compactMap { itemsByID[$0] }
    }

    public func record(_ item: StatusBarTaskItem) {
        if item.isFinished && !item.keepUntilDismissed {
            remove(id: item.id)
            return
        }
        if itemsByID[item.id] == nil { orderedIDs.append(item.id) }
        itemsByID[item.id] = item
    }

    public func remove(id: String) {
        itemsByID.removeValue(forKey: id)
        orderedIDs.removeAll { $0 == id }
    }
}

extension StatusBarTaskItem {
    public var resolvedColor: NSColor {
        switch tone {
        case .accent: return .controlAccentColor
        case .media: return .systemTeal
        case .loading: return .systemIndigo
        case .warning: return .systemOrange
        case .success: return .systemGreen
        }
    }

    public var compactSummary: String {
        if isFinished {
            if total > 0 {
                return L("\(kind) \(total)/\(total) 已完成", "\(kind) \(total)/\(total) Done")
            }
            return L("\(title) 已完成", "\(title) Done")
        }
        if isPaused {
            if total > 0 {
                return L("\(kind) 已暂停 \(completed)/\(total)", "\(kind) Paused \(completed)/\(total)")
            }
            return L("\(kind) 已暂停", "\(kind) Paused")
        }
        if total > 0 {
            let pct = Int((min(1.0, max(0.0, fraction)) * 100.0).rounded())
            return "\(kind) \(completed)/\(total) · \(pct)%"
        }
        return title
    }
}

/// 底部状态栏中央多任务进度条容器（浏览器标签式动态压缩 + 悬停可交互详细浮窗 + 单击/双击弹出后台窗口）
@MainActor
public final class StatusBarTaskStripView: NSView {
    public var onTogglePauseTask: ((String) -> Void)?
    public var onCancelTask: ((String) -> Void)?
    public var onClickTask: ((String) -> Void)?

    private let stackView = NSStackView()
    private var orderedIDs: [String] = []
    private var itemsByID: [String: StatusBarTaskItem] = [:]
    private var tabViewsByID: [String: StatusBarTaskTabView] = [:]
    private var finishDismissTasks: [String: Task<Void, Never>] = [:]

    private let popover = NSPopover()
    private let popoverVC = StatusBarTaskPopoverController()
    private var hoveredTaskID: String?
    private var isMouseInsideTab: Bool = false
    private var isMouseInsidePopover: Bool = false
    private var popoverCloseWork: DispatchWorkItem?

    public override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        translatesAutoresizingMaskIntoConstraints = false
        setContentHuggingPriority(.defaultLow, for: .horizontal)
        setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        stackView.orientation = .horizontal
        stackView.alignment = .centerY
        stackView.distribution = .fillEqually
        stackView.spacing = 4
        stackView.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stackView)

        NSLayoutConstraint.activate([
            stackView.leadingAnchor.constraint(greaterThanOrEqualTo: leadingAnchor),
            stackView.trailingAnchor.constraint(lessThanOrEqualTo: trailingAnchor),
            stackView.centerXAnchor.constraint(equalTo: centerXAnchor),
            stackView.centerYAnchor.constraint(equalTo: centerYAnchor),
            stackView.heightAnchor.constraint(equalToConstant: 18)
        ])

        popover.behavior = .transient
        popover.animates = true
        popover.contentViewController = popoverVC
        popoverVC.onHoverChanged = { [weak self] inside in
            self?.handlePopoverHover(isInside: inside)
        }
        popoverVC.onOpenWindow = { [weak self] taskID in
            self?.popover.performClose(nil)
            self?.onClickTask?(taskID)
        }
        popoverVC.onTogglePause = { [weak self] taskID in
            self?.onTogglePauseTask?(taskID)
        }
        popoverVC.onCancel = { [weak self] taskID in
            self?.onCancelTask?(taskID)
        }
        isHidden = true
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleLanguageChanged),
            name: LocalizationManager.didChangeNotification,
            object: nil
        )
    }

    deinit {
        NotificationCenter.default.removeObserver(self)
    }

    @objc private func handleLanguageChanged() {
        syncTabs()
        if let hovered = hoveredTaskID, let item = itemsByID[hovered], popover.isShown {
            popoverVC.update(with: item)
        }
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    /// 获取指定任务胶囊在屏幕坐标系中的矩形（用于后台窗口缩放缩进/弹出动画的目标锚点）
    public func screenRect(forTaskID id: String) -> NSRect? {
        guard let win = self.window else { return nil }
        let targetView: NSView = tabViewsByID[id] ?? self
        let inWindow = targetView.convert(targetView.bounds, to: nil)
        return win.convertToScreen(inWindow)
    }

    /// 高亮闪烁指定任务胶囊（在窗口缩入状态栏时给予清晰的视觉指引）
    public func pulseTask(id: String) {
        tabViewsByID[id]?.playPulseHighlight()
    }

    public func upsertTask(_ item: StatusBarTaskItem) {
        finishDismissTasks[item.id]?.cancel()
        finishDismissTasks[item.id] = nil

        if itemsByID[item.id] == nil {
            orderedIDs.append(item.id)
        }
        itemsByID[item.id] = item
        syncTabs()

        if hoveredTaskID == item.id, popover.isShown {
            popoverVC.update(with: item)
        }

        if item.isFinished && !item.keepUntilDismissed {
            let taskID = item.id
            finishDismissTasks[taskID] = Task { @MainActor [weak self] in
                try? await Task.sleep(nanoseconds: 1_400_000_000)
                guard !Task.isCancelled else { return }
                self?.removeTask(id: taskID)
            }
        }
    }

    public func removeTask(id: String) {
        finishDismissTasks[id]?.cancel()
        finishDismissTasks[id] = nil
        itemsByID.removeValue(forKey: id)
        orderedIDs.removeAll { $0 == id }
        if let tab = tabViewsByID.removeValue(forKey: id) {
            stackView.removeArrangedSubview(tab)
            tab.removeFromSuperview()
        }
        if hoveredTaskID == id {
            hoveredTaskID = nil
            isMouseInsideTab = false
            isMouseInsidePopover = false
            popover.performClose(nil)
        }
        syncTabs()
    }

    /// 窗口关闭时彻底取消所有延时任务与悬停浮窗，防止泄漏
    public func shutdown() {
        popoverCloseWork?.cancel()
        popoverCloseWork = nil
        for (_, task) in finishDismissTasks {
            task.cancel()
        }
        finishDismissTasks.removeAll()
        hoveredTaskID = nil
        isMouseInsideTab = false
        isMouseInsidePopover = false
        if popover.isShown {
            popover.performClose(nil)
        }
        itemsByID.removeAll()
        orderedIDs.removeAll()
        for (_, tab) in tabViewsByID {
            stackView.removeArrangedSubview(tab)
            tab.removeFromSuperview()
        }
        tabViewsByID.removeAll()
        onTogglePauseTask = nil
        onCancelTask = nil
        onClickTask = nil
        isHidden = true
    }

    private func syncTabs() {
        let count = orderedIDs.count
        isHidden = (count == 0)
        guard count > 0 else { return }

        // 单任务展示文字 + 进度条；2 个及以上任务时只显示进度条并像浏览器标签一样动态压缩
        let isCompressedMultiMode = (count >= 2)
        for id in orderedIDs {
            guard let item = itemsByID[id] else { continue }
            let tab: StatusBarTaskTabView
            if let existing = tabViewsByID[id] {
                tab = existing
            } else {
                tab = StatusBarTaskTabView(taskID: id)
                tab.onHoverChanged = { [weak self] taskID, isInside in
                    self?.handleTabHover(taskID: taskID, isInside: isInside)
                }
                tab.onClick = { [weak self] taskID in
                    self?.popover.performClose(nil)
                    self?.onClickTask?(taskID)
                }
                tabViewsByID[id] = tab
                stackView.addArrangedSubview(tab)
            }
            tab.configure(item: item, compressedBarOnly: isCompressedMultiMode)
        }
    }

    private func handleTabHover(taskID: String, isInside: Bool) {
        popoverCloseWork?.cancel()
        popoverCloseWork = nil

        if isInside {
            guard let item = itemsByID[taskID], let tab = tabViewsByID[taskID] else { return }
            let isSwitchingTab = (hoveredTaskID != taskID)
            hoveredTaskID = taskID
            isMouseInsideTab = true
            popoverVC.update(with: item)
            if isSwitchingTab || !popover.isShown {
                if popover.isShown {
                    popover.performClose(nil)
                }
                popover.show(relativeTo: tab.bounds, of: tab, preferredEdge: .maxY)
            }
        } else {
            if hoveredTaskID == taskID {
                isMouseInsideTab = false
                schedulePopoverCloseIfIdle(expectedTaskID: taskID)
            }
        }
    }

    private func handlePopoverHover(isInside: Bool) {
        isMouseInsidePopover = isInside
        if isInside {
            popoverCloseWork?.cancel()
            popoverCloseWork = nil
        } else if let currentID = hoveredTaskID {
            schedulePopoverCloseIfIdle(expectedTaskID: currentID)
        }
    }

    private func schedulePopoverCloseIfIdle(expectedTaskID: String) {
        popoverCloseWork?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            guard !self.isMouseInsideTab && !self.isMouseInsidePopover else { return }
            if self.hoveredTaskID == expectedTaskID {
                self.hoveredTaskID = nil
                self.popover.performClose(nil)
            }
        }
        popoverCloseWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.18, execute: work)
    }
}

@MainActor
private final class StatusBarTaskTabView: NSView {
    let taskID: String
    var onHoverChanged: ((String, Bool) -> Void)?
    var onClick: ((String) -> Void)?

    private let fillLayer = CALayer()
    private let bottomBarLayer = CALayer()
    private let dotView = NSView()
    private let textLabel = NSTextField(labelWithString: "")
    private var widthConstraint: NSLayoutConstraint?
    private var currentFraction: Double = 0
    private var isCompressedMode: Bool = false
    private var isClickable: Bool = false

    init(taskID: String) {
        self.taskID = taskID
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        wantsLayer = true
        layer?.cornerRadius = 5
        layer?.masksToBounds = true
        layer?.borderWidth = 0.75
        layer?.backgroundColor = NSColor.labelColor.withAlphaComponent(0.07).cgColor
        layer?.borderColor = NSColor.separatorColor.withAlphaComponent(0.28).cgColor

        layer?.addSublayer(fillLayer)
        layer?.addSublayer(bottomBarLayer)

        dotView.translatesAutoresizingMaskIntoConstraints = false
        dotView.wantsLayer = true
        dotView.layer?.cornerRadius = 3
        addSubview(dotView)

        textLabel.translatesAutoresizingMaskIntoConstraints = false
        textLabel.font = .monospacedDigitSystemFont(ofSize: 10.5, weight: .medium)
        textLabel.textColor = .labelColor
        textLabel.lineBreakMode = .byTruncatingTail
        textLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        addSubview(textLabel)

        let preferredW = widthAnchor.constraint(equalToConstant: 210)
        preferredW.priority = .defaultHigh
        widthConstraint = preferredW

        NSLayoutConstraint.activate([
            heightAnchor.constraint(equalToConstant: 18),
            widthAnchor.constraint(greaterThanOrEqualToConstant: 28),
            widthAnchor.constraint(lessThanOrEqualToConstant: 260),
            preferredW,

            dotView.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 6),
            dotView.centerYAnchor.constraint(equalTo: centerYAnchor),
            dotView.widthAnchor.constraint(equalToConstant: 6),
            dotView.heightAnchor.constraint(equalToConstant: 6),

            textLabel.leadingAnchor.constraint(equalTo: dotView.trailingAnchor, constant: 5),
            textLabel.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -7),
            textLabel.centerYAnchor.constraint(equalTo: centerYAnchor)
        ])
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        for area in trackingAreas { removeTrackingArea(area) }
        addTrackingArea(NSTrackingArea(
            rect: bounds,
            options: [.mouseEnteredAndExited, .activeInActiveApp, .inVisibleRect],
            owner: self,
            userInfo: nil
        ))
    }

    override func mouseEntered(with event: NSEvent) {
        layer?.borderColor = NSColor.controlAccentColor.withAlphaComponent(0.65).cgColor
        onHoverChanged?(taskID, true)
    }

    override func mouseExited(with event: NSEvent) {
        layer?.borderColor = NSColor.separatorColor.withAlphaComponent(0.28).cgColor
        onHoverChanged?(taskID, false)
    }

    override func mouseUp(with event: NSEvent) {
        let loc = convert(event.locationInWindow, from: nil)
        if isClickable && bounds.contains(loc) {
            onClick?(taskID)
        } else {
            super.mouseUp(with: event)
        }
    }

    func playPulseHighlight() {
        layer?.borderWidth = 1.4
        layer?.borderColor = NSColor.controlAccentColor.cgColor
        layer?.backgroundColor = NSColor.controlAccentColor.withAlphaComponent(0.24).cgColor
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.48) { [weak self] in
            self?.layer?.borderWidth = 0.75
            self?.layer?.borderColor = NSColor.separatorColor.withAlphaComponent(0.28).cgColor
            self?.layer?.backgroundColor = NSColor.labelColor.withAlphaComponent(0.07).cgColor
        }
    }

    override func layout() {
        super.layout()
        layoutProgressLayers()
    }

    func configure(item: StatusBarTaskItem, compressedBarOnly: Bool) {
        isCompressedMode = compressedBarOnly
        currentFraction = item.fraction
        isClickable = item.canOpenWindow
        let accent = item.resolvedColor
        dotView.layer?.backgroundColor = accent.cgColor
        fillLayer.backgroundColor = accent.withAlphaComponent(compressedBarOnly ? 0.34 : 0.22).cgColor
        bottomBarLayer.backgroundColor = accent.withAlphaComponent(0.92).cgColor

        if compressedBarOnly {
            textLabel.isHidden = true
            dotView.isHidden = true
            widthConstraint?.constant = 86
        } else {
            textLabel.isHidden = false
            dotView.isHidden = false
            textLabel.stringValue = item.compactSummary
            widthConstraint?.constant = 220
        }
        layoutProgressLayers()
    }

    private func layoutProgressLayers() {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        let w = bounds.width
        let h = bounds.height
        let clamped: CGFloat
        if currentFraction < 0 {
            clamped = 0.45
        } else {
            clamped = CGFloat(min(1.0, max(0.04, currentFraction)))
        }
        let fillW = max(2, w * clamped)
        fillLayer.frame = NSRect(x: 0, y: 0, width: fillW, height: h)
        bottomBarLayer.frame = NSRect(x: 0, y: 0, width: fillW, height: isCompressedMode ? 3 : 2)
        CATransaction.commit()
    }
}

@MainActor
private final class HoverTrackingView: NSView {
    var onHoverChanged: ((Bool) -> Void)?

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        for area in trackingAreas { removeTrackingArea(area) }
        addTrackingArea(NSTrackingArea(
            rect: bounds,
            options: [.mouseEnteredAndExited, .activeInActiveApp, .inVisibleRect],
            owner: self,
            userInfo: nil
        ))
    }

    override func mouseEntered(with event: NSEvent) {
        onHoverChanged?(true)
    }

    override func mouseExited(with event: NSEvent) {
        onHoverChanged?(false)
    }
}

@MainActor
private final class StatusBarTaskPopoverController: NSViewController {
    var onHoverChanged: ((Bool) -> Void)?
    var onOpenWindow: ((String) -> Void)?
    var onTogglePause: ((String) -> Void)?
    var onCancel: ((String) -> Void)?

    private var currentTaskID: String?
    private let badgeLabel = NSTextField(labelWithString: "")
    private let titleLabel = NSTextField(labelWithString: "")
    private let progressBar = NSProgressIndicator()
    private let countLabel = NSTextField(labelWithString: "")
    private let detailLabel = NSTextField(wrappingLabelWithString: "")
    private let actionRow = NSStackView()
    private let openWindowBtn = NSButton(title: L("显示窗口", "Show Window"), target: nil, action: nil)
    private let pauseBtn = NSButton(title: L("暂停", "Pause"), target: nil, action: nil)
    private let cancelBtn = NSButton(title: L("取消", "Cancel"), target: nil, action: nil)

    override func loadView() {
        let root = HoverTrackingView(frame: NSRect(x: 0, y: 0, width: 292, height: 108))
        root.translatesAutoresizingMaskIntoConstraints = false
        root.onHoverChanged = { [weak self] inside in
            self?.onHoverChanged?(inside)
        }

        badgeLabel.font = .systemFont(ofSize: 10.5, weight: .semibold)
        badgeLabel.textColor = .controlAccentColor
        badgeLabel.translatesAutoresizingMaskIntoConstraints = false

        titleLabel.font = .systemFont(ofSize: 12, weight: .semibold)
        titleLabel.textColor = .labelColor
        titleLabel.lineBreakMode = .byTruncatingMiddle
        titleLabel.translatesAutoresizingMaskIntoConstraints = false

        progressBar.style = .bar
        progressBar.minValue = 0
        progressBar.maxValue = 1
        progressBar.controlSize = .small
        progressBar.translatesAutoresizingMaskIntoConstraints = false

        countLabel.font = .monospacedDigitSystemFont(ofSize: 11, weight: .medium)
        countLabel.textColor = .secondaryLabelColor
        countLabel.translatesAutoresizingMaskIntoConstraints = false

        detailLabel.font = .systemFont(ofSize: 11)
        detailLabel.textColor = .tertiaryLabelColor
        detailLabel.maximumNumberOfLines = 2
        detailLabel.lineBreakMode = .byTruncatingMiddle
        detailLabel.translatesAutoresizingMaskIntoConstraints = false

        openWindowBtn.bezelStyle = .rounded
        openWindowBtn.controlSize = .small
        openWindowBtn.font = .systemFont(ofSize: 11, weight: .medium)
        openWindowBtn.target = self
        openWindowBtn.action = #selector(handleOpenWindowClick)

        pauseBtn.bezelStyle = .rounded
        pauseBtn.controlSize = .small
        pauseBtn.font = .systemFont(ofSize: 11)
        pauseBtn.target = self
        pauseBtn.action = #selector(handlePauseClick)

        cancelBtn.bezelStyle = .rounded
        cancelBtn.controlSize = .small
        cancelBtn.font = .systemFont(ofSize: 11)
        cancelBtn.target = self
        cancelBtn.action = #selector(handleCancelClick)

        actionRow.orientation = .horizontal
        actionRow.alignment = .centerY
        actionRow.spacing = 6
        actionRow.translatesAutoresizingMaskIntoConstraints = false
        actionRow.addArrangedSubview(openWindowBtn)
        actionRow.addArrangedSubview(pauseBtn)
        actionRow.addArrangedSubview(cancelBtn)
        actionRow.isHidden = true

        let headerRow = NSStackView(views: [badgeLabel, titleLabel])
        headerRow.orientation = .horizontal
        headerRow.alignment = .firstBaseline
        headerRow.spacing = 6
        headerRow.translatesAutoresizingMaskIntoConstraints = false

        let stack = NSStackView(views: [headerRow, progressBar, countLabel, detailLabel, actionRow])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 5
        stack.translatesAutoresizingMaskIntoConstraints = false
        root.addSubview(stack)

        NSLayoutConstraint.activate([
            root.widthAnchor.constraint(equalToConstant: 292),
            stack.topAnchor.constraint(equalTo: root.topAnchor, constant: 10),
            stack.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 12),
            stack.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -12),
            stack.bottomAnchor.constraint(equalTo: root.bottomAnchor, constant: -10),
            headerRow.widthAnchor.constraint(equalTo: stack.widthAnchor),
            progressBar.widthAnchor.constraint(equalTo: stack.widthAnchor),
            detailLabel.widthAnchor.constraint(equalTo: stack.widthAnchor)
        ])

        self.view = root
    }

    @objc private func handleOpenWindowClick() {
        guard let id = currentTaskID else { return }
        onOpenWindow?(id)
    }

    @objc private func handlePauseClick() {
        guard let id = currentTaskID else { return }
        onTogglePause?(id)
    }

    @objc private func handleCancelClick() {
        guard let id = currentTaskID else { return }
        onCancel?(id)
    }

    func update(with item: StatusBarTaskItem) {
        _ = self.view
        currentTaskID = item.id
        badgeLabel.stringValue = "[\(item.kind)]"
        badgeLabel.textColor = item.resolvedColor
        titleLabel.stringValue = item.title

        if item.fraction < 0 {
            progressBar.isIndeterminate = true
            progressBar.startAnimation(nil)
            countLabel.stringValue = item.isFinished ? L("已完成", "Completed") : (item.isPaused ? L("已暂停", "Paused") : L("正在处理…", "Processing…"))
        } else {
            progressBar.isIndeterminate = false
            progressBar.stopAnimation(nil)
            progressBar.doubleValue = min(1.0, max(0.0, item.fraction))
            let pct = Int((min(1.0, max(0.0, item.fraction)) * 100.0).rounded())
            if item.total > 0 {
                countLabel.stringValue = item.isFinished
                    ? L("\(item.total) / \(item.total) 已完成 (100%)", "\(item.total) / \(item.total) Completed (100%)")
                    : L("\(item.completed) / \(item.total) 已完成 (\(pct)%)", "\(item.completed) / \(item.total) Completed (\(pct)%)")
            } else {
                countLabel.stringValue = item.isFinished ? L("已完成 (100%)", "Completed (100%)") : "\(pct)%"
            }
        }

        detailLabel.stringValue = item.detail
        detailLabel.isHidden = item.detail.isEmpty

        let showOpen = item.canOpenWindow && (!item.isFinished || item.keepUntilDismissed)
        let showPause = !item.isFinished && item.canPause
        let showCancel = (!item.isFinished && item.canCancel) || (item.isFinished && item.keepUntilDismissed)
        openWindowBtn.isHidden = !showOpen
        openWindowBtn.title = item.isFinished ? L("查看结果", "View Results") : L("显示窗口", "Show Window")
        pauseBtn.isHidden = !showPause
        pauseBtn.title = item.isPaused ? L("继续", "Resume") : L("暂停", "Pause")
        cancelBtn.isHidden = !showCancel
        cancelBtn.title = item.isFinished ? L("关闭提示", "Dismiss") : L("取消", "Cancel")
        actionRow.isHidden = !(showOpen || showPause || showCancel)
    }
}
