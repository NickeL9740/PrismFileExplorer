import AppKit
import PrismCore

/// 一次性首次使用功能发现气泡管理器
/// 原则：
/// 1. 受设置项 `enableFeatureDiscoveryTips` 统一控制，关闭后永不弹出；
/// 2. 每条提示带内容版本号 `contentVersion`，同时持久化到 `ThemeConfig` 与 `UserDefaults` 双重去重，版本更新只要内容未变绝不重复弹出；
/// 3. 单次启动最多 2 次、两次间隔 ≥ 60 秒、不打断操作；
/// 4. 大交互热区：点击气泡内任意非「前往设置」区域或底部大号「知道了」按钮均可直接关闭，绝不误跳转。
@MainActor
public final class FeatureDiscoveryManager {
    public static let shared = FeatureDiscoveryManager()

    private static let persistentSeenTipsDefaultsKey = "com.nickel9740.prism.seenDiscoveryTips.v1"

    public enum TipID: String, CaseIterable {
        case trackpadSwipe = "tip.trackpad_swipe"
        case rightPreviewPane = "tip.right_preview_pane"
        case commandPaletteSearch = "tip.command_palette_search"
        case returnKeyOpen = "tip.return_key_open"
        case clipboardHistory = "tip.clipboard_history"
        case sidebarPinSection = "tip.sidebar_pin_section"

        /// 内容修订版本：仅当该条提示的说明内容发生实质性变更时才递增，版本更新但内容未变时绝不重弹
        public var contentVersion: Int {
            switch self {
            case .trackpadSwipe, .rightPreviewPane, .commandPaletteSearch,
                 .returnKeyOpen, .clipboardHistory, .sidebarPinSection:
                return 1
            }
        }

        public var versionedStorageKey: String {
            "\(rawValue)@v\(contentVersion)"
        }

        public var symbol: String {
            switch self {
            case .trackpadSwipe: return "hand.draw"
            case .rightPreviewPane: return "rectangle.righthalf.inset.filled"
            case .commandPaletteSearch: return "magnifyingglass"
            case .returnKeyOpen: return "return"
            case .clipboardHistory: return "doc.on.clipboard"
            case .sidebarPinSection: return "pin.fill"
            }
        }

        public var title: String {
            switch self {
            case .trackpadSwipe: return L("双指滑动导航", "Two-Finger Swipe Navigation")
            case .rightPreviewPane: return L("右侧预览栏", "Right Preview Pane")
            case .commandPaletteSearch: return L("全局瞬时搜索", "Instant Global Search")
            case .returnKeyOpen: return L("回车直接打开文件", "Return Opens Selected Item")
            case .clipboardHistory: return L("全局剪贴板历史", "Global Clipboard History")
            case .sidebarPinSection: return L("侧边栏分区置顶", "Pinned Sidebar Sections")
            }
        }

        public var body: String {
            switch self {
            case .trackpadSwipe:
                return L("已默认开启强震动反馈。你可以随时切换为「返回上级目录」模式或调整震动强度。", "Strong haptic feedback is enabled by default. You can switch to Parent Folder mode or adjust haptics anytime.")
            case .rightPreviewPane:
                return L("支持实时预览、颜色标签与星级评分；按 ⇧⌘P 可随时收起或展开。", "Inspect previews, tags, and ratings at a glance. Press ⇧⌘P anytime to toggle.")
            case .commandPaletteSearch:
                return L("已启用智能全盘检索，支持拼音、模糊匹配与 Spotlight 联查。", "Smart unified search is active with fuzzy matching and Spotlight integration.")
            case .returnKeyOpen:
                return L("在 Prism 中按回车默认直接打开（按 F2 重命名）。如需改为系统默认重命名习惯，可前往设置切换。", "Return opens items by default (press F2 to rename). You can switch back to system rename behavior in Settings.")
            case .clipboardHistory:
                return L("支持离线图片文字识别与分组收藏板，按 ⇧⌥V 可在任意应用随时呼出。", "Includes offline image OCR and pinboards. Press ⇧⌥V from any app to open.")
            case .sidebarPinSection:
                return L("已将该分区置顶。你还可以拖动侧边栏条目顺序或在设置中隐藏不需要的分区。", "Section pinned to top. You can also customize visible sidebar sections in Settings.")
            }
        }

        /// SettingsWindowController.Category rawValue
        public var settingsCategoryIndex: Int {
            switch self {
            case .trackpadSwipe: return 4
            case .rightPreviewPane: return 4
            case .commandPaletteSearch: return 6
            case .returnKeyOpen: return 0
            case .clipboardHistory: return 8
            case .sidebarPinSection: return 3
            }
        }

        public var settingsSearchQuery: String {
            switch self {
            case .trackpadSwipe: return L("触控板", "Trackpad")
            case .rightPreviewPane: return L("预览栏", "Preview")
            case .commandPaletteSearch: return L("全局搜索", "Search")
            case .returnKeyOpen: return L("回车", "Return")
            case .clipboardHistory: return L("剪贴板", "Clipboard")
            case .sidebarPinSection: return L("侧边栏", "Sidebar")
            }
        }
    }

    /// 供主窗口注册的直达设置页回调：(categoryIndex, searchQuery)
    public var onOpenSettings: ((Int, String?) -> Void)?

    private var shownThisSession: Int = 0
    private var lastShownAt: Date?
    private let maxPerSession: Int = 2
    private let cooldownSeconds: TimeInterval = 60
    private weak var activePopover: NSPopover?

    private init() {}

    /// 结合 ThemeConfig 与 UserDefaults 双重检查：只要当前内容版本已看过（含旧版无后缀记录），跨版本升级也绝不重复弹出
    private func hasBeenSeen(_ tip: TipID, in theme: ThemeConfig) -> Bool {
        let persistentSet = Set(UserDefaults.standard.stringArray(forKey: Self.persistentSeenTipsDefaultsKey) ?? [])
        let configSet = Set(theme.seenDiscoveryTipIDs)
        let versionedKey = tip.versionedStorageKey
        if configSet.contains(versionedKey) || persistentSet.contains(versionedKey) {
            return true
        }
        if tip.contentVersion == 1 && (configSet.contains(tip.rawValue) || persistentSet.contains(tip.rawValue)) {
            return true
        }
        return false
    }

    private func markAsSeen(_ tip: TipID) {
        let versionedKey = tip.versionedStorageKey
        var persistent = UserDefaults.standard.stringArray(forKey: Self.persistentSeenTipsDefaultsKey) ?? []
        var changed = false
        if !persistent.contains(versionedKey) {
            persistent.append(versionedKey)
            changed = true
        }
        if tip.contentVersion == 1 && !persistent.contains(tip.rawValue) {
            persistent.append(tip.rawValue)
            changed = true
        }
        if changed {
            UserDefaults.standard.set(persistent, forKey: Self.persistentSeenTipsDefaultsKey)
        }

        ThemeConfig.update(postNotification: false) { cfg in
            if !cfg.seenDiscoveryTipIDs.contains(versionedKey) {
                cfg.seenDiscoveryTipIDs.append(versionedKey)
            }
            if tip.contentVersion == 1 && !cfg.seenDiscoveryTipIDs.contains(tip.rawValue) {
                cfg.seenDiscoveryTipIDs.append(tip.rawValue)
            }
        }
    }

    /// 尝试展示一次性功能发现气泡（满足全部防打扰约束时弹出）
    public func showIfNeeded(_ tip: TipID, relativeTo anchorView: NSView?, preferredEdge: NSRectEdge = .minY) {
        guard !IntroTourOverlayController.isActive else { return }
        guard shownThisSession < maxPerSession else { return }
        if let last = lastShownAt, Date().timeIntervalSince(last) < cooldownSeconds { return }
        guard let anchorView, anchorView.window != nil, !anchorView.isHidden else { return }
        if activePopover?.isShown == true { return }

        let currentTheme = ThemeConfig.load()
        guard currentTheme.enableFeatureDiscoveryTips else { return }
        guard !hasBeenSeen(tip, in: currentTheme) else { return }

        // 先双写落盘标记为已读，防止同一功能在任何路径或版本更新后重复弹出
        markAsSeen(tip)
        shownThisSession += 1
        lastShownAt = Date()

        let popover = NSPopover()
        popover.behavior = .transient
        popover.animates = true

        let vc = FeatureDiscoveryPopoverViewController(
            tip: tip,
            onDismiss: { [weak popover] in
                popover?.performClose(nil)
            },
            onOpenSettings: { [weak self, weak popover] in
                popover?.performClose(nil)
                self?.onOpenSettings?(tip.settingsCategoryIndex, tip.settingsSearchQuery)
            }
        )
        popover.contentViewController = vc
        activePopover = popover
        popover.show(relativeTo: anchorView.bounds, of: anchorView, preferredEdge: preferredEdge)
    }
}

/// 支持「点击气泡内任意空白/文字区域即关闭」的容器视图（仅点击「前往设置」按钮才会跳转）
@MainActor
private final class DismissibleTipContainerView: NSView {
    var onDismiss: (() -> Void)?

    override var acceptsFirstResponder: Bool { true }

    override func mouseDown(with event: NSEvent) {
        onDismiss?()
    }

    override func keyDown(with event: NSEvent) {
        // Esc (53), Space (49), Return (36) 均可一键关闭
        if event.keyCode == 53 || event.keyCode == 49 || event.keyCode == 36 {
            onDismiss?()
        } else {
            super.keyDown(with: event)
        }
    }
}

@MainActor
private final class FeatureDiscoveryPopoverViewController: NSViewController {
    private let tip: FeatureDiscoveryManager.TipID
    private let onDismiss: () -> Void
    private let onOpenSettings: () -> Void

    init(
        tip: FeatureDiscoveryManager.TipID,
        onDismiss: @escaping () -> Void,
        onOpenSettings: @escaping () -> Void
    ) {
        self.tip = tip
        self.onDismiss = onDismiss
        self.onOpenSettings = onOpenSettings
        super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override func loadView() {
        let container = DismissibleTipContainerView(frame: NSRect(x: 0, y: 0, width: 344, height: 146))
        container.onDismiss = onDismiss

        let stack = NSStackView()
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 10
        stack.translatesAutoresizingMaskIntoConstraints = false
        container.addSubview(stack)

        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: container.topAnchor, constant: 16),
            stack.leadingAnchor.constraint(equalTo: container.leadingAnchor, constant: 16),
            stack.trailingAnchor.constraint(equalTo: container.trailingAnchor, constant: -16),
            stack.bottomAnchor.constraint(equalTo: container.bottomAnchor, constant: -14),
            stack.widthAnchor.constraint(equalToConstant: 312)
        ])

        let header = NSStackView()
        header.orientation = .horizontal
        header.alignment = .centerY
        header.spacing = 8

        let iconView = NSImageView()
        if let img = NSImage(systemSymbolName: tip.symbol, accessibilityDescription: nil) {
            iconView.image = img.withSymbolConfiguration(.init(pointSize: 15, weight: .semibold))
            iconView.contentTintColor = .controlAccentColor
        }
        let titleLabel = NSTextField(labelWithString: tip.title)
        titleLabel.font = .systemFont(ofSize: 14, weight: .semibold)
        titleLabel.textColor = .labelColor
        titleLabel.isSelectable = false

        header.addArrangedSubview(iconView)
        header.addArrangedSubview(titleLabel)
        stack.addArrangedSubview(header)

        let bodyLabel = NSTextField(wrappingLabelWithString: tip.body)
        bodyLabel.font = .systemFont(ofSize: 12.5)
        bodyLabel.textColor = .secondaryLabelColor
        bodyLabel.preferredMaxLayoutWidth = 312
        bodyLabel.isSelectable = false
        stack.addArrangedSubview(bodyLabel)

        let buttonsRow = NSStackView()
        buttonsRow.orientation = .horizontal
        buttonsRow.alignment = .centerY
        buttonsRow.distribution = .fillEqually
        buttonsRow.spacing = 10
        buttonsRow.translatesAutoresizingMaskIntoConstraints = false

        let okBtn = NSButton(title: L("知道了", "Got It"), target: self, action: #selector(dismissTapped))
        okBtn.bezelStyle = .rounded
        okBtn.controlSize = .large
        okBtn.font = .systemFont(ofSize: 13, weight: .medium)
        okBtn.translatesAutoresizingMaskIntoConstraints = false

        let settingsBtn = NSButton(title: L("前往设置 →", "Settings →"), target: self, action: #selector(openSettingsTapped))
        settingsBtn.bezelStyle = .rounded
        settingsBtn.controlSize = .large
        settingsBtn.font = .systemFont(ofSize: 13, weight: .medium)
        settingsBtn.contentTintColor = .controlAccentColor
        settingsBtn.translatesAutoresizingMaskIntoConstraints = false

        buttonsRow.addArrangedSubview(okBtn)
        buttonsRow.addArrangedSubview(settingsBtn)
        stack.addArrangedSubview(buttonsRow)

        NSLayoutConstraint.activate([
            buttonsRow.widthAnchor.constraint(equalTo: stack.widthAnchor),
            okBtn.heightAnchor.constraint(equalToConstant: 34),
            settingsBtn.heightAnchor.constraint(equalToConstant: 34)
        ])

        container.layoutSubtreeIfNeeded()
        self.view = container
    }

    @objc private func dismissTapped() {
        onDismiss()
    }

    @objc private func openSettingsTapped() {
        onOpenSettings()
    }
}
