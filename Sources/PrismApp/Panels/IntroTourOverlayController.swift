import AppKit
import PrismCore

/// 首次安装交互式聚光灯导览（6 步可跳过，支持「帮助 → 欢迎导览」与设置中随时重播）
@MainActor
public final class IntroTourOverlayController {
    public struct Anchors {
        public let sidebarView: NSView?
        public let mainPaneView: NSView?
        public let previewAnchorView: NSView?

        public init(sidebarView: NSView?, mainPaneView: NSView?, previewAnchorView: NSView?) {
            self.sidebarView = sidebarView
            self.mainPaneView = mainPaneView
            self.previewAnchorView = previewAnchorView
        }
    }

    public static private(set) var isActive: Bool = false

    private weak var hostWindow: NSWindow?
    private let anchors: Anchors
    private let onPreviewPreset: ((ThemePreset) -> Void)?
    private let onComplete: (ThemePreset?, Bool?) -> Void

    private var overlayView: IntroSpotlightBackdropView?
    private var cardView: NSVisualEffectView?
    private var stepIndex: Int = 0
    private nonisolated(unsafe) var keyMonitor: Any?
    private nonisolated(unsafe) var windowCloseObserver: NSObjectProtocol?
    private nonisolated(unsafe) var windowResizeObserver: NSObjectProtocol?
    private nonisolated(unsafe) var isPresentingInstance: Bool = false

    // Step 6 interactive state
    private let initialPreset: ThemePreset
    private var selectedPreset: ThemePreset
    private var selectedTakeover: Bool
    private var presetButtons: [(ThemePreset, NSButton)] = []
    private weak var takeoverSwitch: NSSwitch?

    private struct TourStep {
        let icon: String
        let title: String
        let body: String
        let badge: String?
        let spotlightKind: SpotlightKind
    }

    private enum SpotlightKind {
        case none
        case sidebar
        case topBar
        case rightPreview
        case mainPane
        case setupCard
    }

    private var steps: [TourStep] {
        [
            TourStep(
                icon: "sparkles",
                title: L("欢迎使用 Prism", "Welcome to Prism"),
                body: L(
                    "原生 Swift / AppKit 打造的 macOS 文件管理器。默认采用「系统原生」外观，并为你预先开启了双指滑动、右侧预览和顺滑动画等高频好用的功能。",
                    "A native Swift / AppKit macOS file manager. It starts in System Native mode with two-finger swipe, the right preview pane, and smooth animations ready out of the box."
                ),
                badge: L("随时可按 Esc 跳过 · 可在「帮助 → 欢迎导览」重播", "Press Esc to skip anytime · Replay via Help → Welcome Tour"),
                spotlightKind: .none
            ),
            TourStep(
                icon: "sidebar.left",
                title: L("侧边栏与分区置顶", "Sidebar & Pinned Sections"),
                body: L(
                    "常用收藏、磁盘卷宗、颜色标签与目录树一目了然。把鼠标悬停在任意分区标题上，点击右侧图钉图标即可置顶常用分区。",
                    "Favorites, drives, color tags, and the folder tree at a glance. Hover any section header and click the pin icon to keep your favorites on top."
                ),
                badge: L("快捷键：⌃⌘S 显示/隐藏侧边栏", "Shortcut: ⌃⌘S to toggle sidebar"),
                spotlightKind: .sidebar
            ),
            TourStep(
                icon: "magnifyingglass",
                title: L("全局瞬时搜索与快捷工具栏", "Instant Global Search & Toolbar"),
                body: L(
                    "按下 ⌘P 唤出全局搜索面板，支持拼音/模糊匹配、本地极速索引与系统聚焦联查；按住 ⌘ 拖拽顶部按钮可自由定制工具栏。",
                    "Press ⌘P for instant fuzzy search across your local fast index and system Spotlight. Hold ⌘ and drag toolbar items to customize your top bar."
                ),
                badge: L("快捷键：⌘P 全局搜索 · ⌘F 当前目录过滤", "Shortcuts: ⌘P Global Search · ⌘F Filter Current Folder"),
                spotlightKind: .topBar
            ),
            TourStep(
                icon: "rectangle.righthalf.inset.filled",
                title: L("右侧预览栏与空格快看", "Right Preview Pane & Quick Look"),
                body: L(
                    "选中任意文件即可在右侧实时查看高清预览、元数据、颜色标签与星级评分；按下空格键可呼出无损快看，压缩包也支持直接免解压翻阅。",
                    "Select any item to inspect thumbnails, metadata, tags, and ratings on the right. Press Space for Quick Look, or browse archives directly without extracting."
                ),
                badge: L("快捷键：⇧⌘P 开关右侧预览 · Space 空格快看", "Shortcuts: ⇧⌘P Preview Pane · Space Quick Look"),
                spotlightKind: .rightPreview
            ),
            TourStep(
                icon: "hand.draw",
                title: L("双指滑动导航与剪贴板历史", "Two-Finger Swipe & Clipboard History"),
                body: L(
                    "在文件区双指左右滑动即可前进/后退（已默认开启强震动反馈）；按 ⇧⌥V 可随时调出带离线 OCR 与收藏板的全局剪贴板历史。",
                    "Swipe left/right with two fingers to navigate back and forward (enabled with strong haptics by default). Press ⇧⌥V anytime for Clipboard History with offline OCR."
                ),
                badge: L("快捷键：⇧⌥V 剪贴板历史 · ⌘, 偏好设置", "Shortcuts: ⇧⌥V Clipboard History · ⌘, Settings"),
                spotlightKind: .mainPane
            ),
            TourStep(
                icon: "paintbrush.pointed.fill",
                title: L("选择外观风格与默认接管", "Choose Look & Default Browser"),
                body: L(
                    "选一套顺眼的外观即可出发，所有选项之后都能在「偏好设置」里随时微调。",
                    "Pick your favorite look to get started. Every option can be fine-tuned anytime in Settings."
                ),
                badge: nil,
                spotlightKind: .setupCard
            )
        ]
    }

    public init(
        window: NSWindow,
        currentTheme: ThemeConfig,
        anchors: Anchors,
        onPreviewPreset: ((ThemePreset) -> Void)? = nil,
        onComplete: @escaping (ThemePreset?, Bool?) -> Void
    ) {
        self.hostWindow = window
        self.anchors = anchors
        self.onPreviewPreset = onPreviewPreset
        self.onComplete = onComplete
        self.initialPreset = currentTheme.preset
        self.selectedPreset = currentTheme.preset
        self.selectedTakeover = currentTheme.useAsDefaultFileBrowser
    }

    deinit {
        if let monitor = keyMonitor {
            NSEvent.removeMonitor(monitor)
            keyMonitor = nil
        }
        if let obs = windowCloseObserver {
            NotificationCenter.default.removeObserver(obs)
            windowCloseObserver = nil
        }
        if let obs = windowResizeObserver {
            NotificationCenter.default.removeObserver(obs)
            windowResizeObserver = nil
        }
        if isPresentingInstance {
            isPresentingInstance = false
            DispatchQueue.main.async {
                IntroTourOverlayController.isActive = false
            }
        }
    }

    public func present() {
        guard let window = hostWindow, let contentView = window.contentView else { return }
        Self.isActive = true
        isPresentingInstance = true

        let backdrop = IntroSpotlightBackdropView(frame: contentView.bounds)
        backdrop.autoresizingMask = [.width, .height]
        backdrop.wantsLayer = true
        backdrop.alphaValue = 0
        contentView.addSubview(backdrop)
        self.overlayView = backdrop

        let card = NSVisualEffectView(frame: .zero)
        card.material = .popover
        card.blendingMode = .withinWindow
        card.state = .active
        card.wantsLayer = true
        card.layer?.cornerRadius = 14
        card.layer?.masksToBounds = true
        card.layer?.borderWidth = 1
        card.layer?.borderColor = NSColor.separatorColor.withAlphaComponent(0.6).cgColor
        card.shadow = NSShadow()
        card.layer?.shadowColor = NSColor.black.cgColor
        card.layer?.shadowOpacity = 0.28
        card.layer?.shadowRadius = 18
        card.layer?.shadowOffset = CGSize(width: 0, height: -6)
        backdrop.addSubview(card)
        self.cardView = card

        windowCloseObserver = NotificationCenter.default.addObserver(
            forName: NSWindow.willCloseNotification,
            object: window,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                self?.dismiss(applyChoices: false)
            }
        }

        windowResizeObserver = NotificationCenter.default.addObserver(
            forName: NSWindow.didResizeNotification,
            object: window,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                self?.relayoutForCurrentBounds()
            }
        }

        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self, let host = self.hostWindow, event.window === host else { return event }
            switch event.keyCode {
            case 53: // Esc
                self.skipTour()
                return nil
            case 123: // Left arrow
                self.prevStep()
                return nil
            case 124, 36, 76: // Right arrow / Return / Enter
                self.nextOrFinish()
                return nil
            default:
                return event
            }
        }

        renderCurrentStep()

        NSAnimationContext.runAnimationGroup { ctx in
            ctx.duration = 0.22
            backdrop.animator().alphaValue = 1
        }
    }

    private func spotlightRect(for kind: SpotlightKind, in container: NSView) -> CGRect? {
        func convert(_ view: NSView?) -> CGRect? {
            guard let view, !view.isHidden, view.window != nil else { return nil }
            let rect = view.convert(view.bounds, to: container)
            guard rect.width > 20, rect.height > 20 else { return nil }
            return rect.insetBy(dx: 4, dy: 4)
        }
        switch kind {
        case .none, .setupCard:
            return nil
        case .sidebar:
            return convert(anchors.sidebarView)
        case .topBar:
            let b = container.bounds
            return CGRect(x: 16, y: max(0, b.height - 54), width: max(120, b.width - 32), height: 44)
        case .rightPreview:
            if let r = convert(anchors.previewAnchorView) { return r }
            let b = container.bounds
            let w = min(300, b.width * 0.28)
            return CGRect(x: b.width - w - 8, y: 36, width: w, height: max(160, b.height - 96))
        case .mainPane:
            return convert(anchors.mainPaneView)
        }
    }

    private func renderCurrentStep() {
        guard let backdrop = overlayView, let card = cardView else { return }
        let allSteps = steps
        let idx = max(0, min(stepIndex, allSteps.count - 1))
        let step = allSteps[idx]

        let hole = spotlightRect(for: step.spotlightKind, in: backdrop)
        backdrop.spotlightRect = hole

        card.subviews.forEach { $0.removeFromSuperview() }
        presetButtons.removeAll()
        takeoverSwitch = nil

        let cardWidth: CGFloat = (step.spotlightKind == .setupCard) ? 480 : 410
        let rootStack = NSStackView()
        rootStack.orientation = .vertical
        rootStack.alignment = .leading
        rootStack.spacing = 12
        rootStack.translatesAutoresizingMaskIntoConstraints = false
        card.addSubview(rootStack)

        NSLayoutConstraint.activate([
            rootStack.topAnchor.constraint(equalTo: card.topAnchor, constant: 20),
            rootStack.leadingAnchor.constraint(equalTo: card.leadingAnchor, constant: 22),
            rootStack.trailingAnchor.constraint(equalTo: card.trailingAnchor, constant: -22),
            rootStack.bottomAnchor.constraint(equalTo: card.bottomAnchor, constant: -18),
            rootStack.widthAnchor.constraint(equalToConstant: cardWidth - 44)
        ])

        // Header: icon + title + step counter
        let headerRow = NSStackView()
        headerRow.orientation = .horizontal
        headerRow.alignment = .centerY
        headerRow.spacing = 10

        let iconView = NSImageView()
        if let img = NSImage(systemSymbolName: step.icon, accessibilityDescription: nil) {
            let cfg = NSImage.SymbolConfiguration(pointSize: 20, weight: .semibold)
            iconView.image = img.withSymbolConfiguration(cfg)
            iconView.contentTintColor = .controlAccentColor
        }
        iconView.setContentHuggingPriority(.required, for: .horizontal)

        let titleLabel = NSTextField(labelWithString: step.title)
        titleLabel.font = .systemFont(ofSize: 16, weight: .semibold)
        titleLabel.textColor = .labelColor

        let spacer = NSView()
        spacer.setContentHuggingPriority(.defaultLow, for: .horizontal)

        let counterLabel = NSTextField(labelWithString: "\(idx + 1) / \(allSteps.count)")
        counterLabel.font = .monospacedDigitSystemFont(ofSize: 11, weight: .medium)
        counterLabel.textColor = .secondaryLabelColor
        counterLabel.setContentHuggingPriority(.required, for: .horizontal)

        headerRow.addArrangedSubview(iconView)
        headerRow.addArrangedSubview(titleLabel)
        headerRow.addArrangedSubview(spacer)
        headerRow.addArrangedSubview(counterLabel)
        rootStack.addArrangedSubview(headerRow)
        headerRow.widthAnchor.constraint(equalTo: rootStack.widthAnchor).isActive = true

        // Body
        let bodyLabel = NSTextField(wrappingLabelWithString: step.body)
        bodyLabel.font = .systemFont(ofSize: 13)
        bodyLabel.textColor = .secondaryLabelColor
        bodyLabel.preferredMaxLayoutWidth = cardWidth - 44
        rootStack.addArrangedSubview(bodyLabel)

        if let badgeText = step.badge {
            let badgeLabel = NSTextField(labelWithString: badgeText)
            badgeLabel.font = .systemFont(ofSize: 11.5, weight: .medium)
            badgeLabel.textColor = .controlAccentColor
            rootStack.addArrangedSubview(badgeLabel)
        }

        // Step 6 interactive controls
        if step.spotlightKind == .setupCard {
            let themeTitle = NSTextField(labelWithString: L("外观主题", "Appearance Theme"))
            themeTitle.font = .systemFont(ofSize: 12, weight: .semibold)
            themeTitle.textColor = .labelColor
            rootStack.addArrangedSubview(themeTitle)

            let themeRow = NSStackView()
            themeRow.orientation = .horizontal
            themeRow.distribution = .fillEqually
            themeRow.spacing = 8

            let choices: [(ThemePreset, String)] = [
                (.macOSNative, L("系统原生", "System Native")),
                (.endfieldCyber, L("高对比暗灰", "Slate Dark")),
                (.animeGlass, L("壁纸玻璃", "Wallpaper Glass"))
            ]
            for (preset, label) in choices {
                let btn = NSButton(title: label, target: self, action: #selector(selectPresetOption(_:)))
                btn.bezelStyle = .rounded
                btn.setButtonType(.pushOnPushOff)
                btn.state = (selectedPreset == preset) ? .on : .off
                btn.tag = choices.firstIndex(where: { $0.0 == preset }) ?? 0
                themeRow.addArrangedSubview(btn)
                presetButtons.append((preset, btn))
            }
            rootStack.addArrangedSubview(themeRow)
            themeRow.widthAnchor.constraint(equalTo: rootStack.widthAnchor).isActive = true

            // Divider
            let sep = NSBox()
            sep.boxType = .separator
            rootStack.addArrangedSubview(sep)
            sep.widthAnchor.constraint(equalTo: rootStack.widthAnchor).isActive = true

            // Reversible default file manager switch
            let takeoverRow = NSStackView()
            takeoverRow.orientation = .horizontal
            takeoverRow.alignment = .centerY
            takeoverRow.spacing = 10

            let textCol = NSStackView()
            textCol.orientation = .vertical
            textCol.alignment = .leading
            textCol.spacing = 2
            let tTitle = NSTextField(labelWithString: L("将 Prism 设为默认文件浏览器（可逆）", "Use Prism as Default File Browser (Reversible)"))
            tTitle.font = .systemFont(ofSize: 12.5, weight: .medium)
            let tSub = NSTextField(wrappingLabelWithString: L("仅在 Prism 运行期间接管「在文件管理器中显示」，退出 ⌘Q 自动无残留还原。", "Active only while Prism runs; restores the system default automatically on ⌘Q."))
            tSub.font = .systemFont(ofSize: 11)
            tSub.textColor = .secondaryLabelColor
            tSub.preferredMaxLayoutWidth = cardWidth - 110
            textCol.addArrangedSubview(tTitle)
            textCol.addArrangedSubview(tSub)

            let sw = NSSwitch()
            sw.state = selectedTakeover ? .on : .off
            sw.target = self
            sw.action = #selector(takeoverSwitchChanged(_:))
            takeoverSwitch = sw

            takeoverRow.addArrangedSubview(textCol)
            takeoverRow.addArrangedSubview(sw)
            rootStack.addArrangedSubview(takeoverRow)
            takeoverRow.widthAnchor.constraint(equalTo: rootStack.widthAnchor).isActive = true
        }

        // Footer buttons
        let footerRow = NSStackView()
        footerRow.orientation = .horizontal
        footerRow.alignment = .centerY
        footerRow.spacing = 8

        let skipBtn = NSButton(title: L("跳过全部", "Skip All"), target: self, action: #selector(skipTour))
        skipBtn.bezelStyle = .inline
        skipBtn.isBordered = false
        skipBtn.contentTintColor = .secondaryLabelColor
        footerRow.addArrangedSubview(skipBtn)

        let footerSpacer = NSView()
        footerSpacer.setContentHuggingPriority(.defaultLow, for: .horizontal)
        footerRow.addArrangedSubview(footerSpacer)

        if idx > 0 {
            let prevBtn = NSButton(title: L("上一步", "Back"), target: self, action: #selector(prevStep))
            prevBtn.bezelStyle = .rounded
            footerRow.addArrangedSubview(prevBtn)
        }

        let isLast = (idx == allSteps.count - 1)
        let nextBtn = NSButton(
            title: isLast ? L("开始使用 Prism", "Get Started") : L("下一步", "Next"),
            target: self,
            action: #selector(nextOrFinish)
        )
        nextBtn.bezelStyle = .rounded
        nextBtn.keyEquivalent = "\r"
        footerRow.addArrangedSubview(nextBtn)

        rootStack.addArrangedSubview(footerRow)
        footerRow.widthAnchor.constraint(equalTo: rootStack.widthAnchor).isActive = true

        card.layoutSubtreeIfNeeded()
        let fitted = card.fittingSize
        let cardSize = CGSize(width: cardWidth, height: max(160, fitted.height))
        card.frame = computeCardFrame(size: cardSize, spotlight: hole, in: backdrop.bounds)
    }

    private func computeCardFrame(size: CGSize, spotlight: CGRect?, in bounds: CGRect) -> CGRect {
        let margin: CGFloat = 20
        var origin = CGPoint(
            x: (bounds.width - size.width) / 2,
            y: (bounds.height - size.height) / 2
        )
        if let hole = spotlight {
            if hole.maxX + margin + size.width <= bounds.width - margin {
                // Place to the right of sidebar
                origin.x = hole.maxX + margin
                origin.y = max(margin, min(bounds.height - size.height - margin, hole.midY - size.height / 2))
            } else if hole.minX - margin - size.width >= margin {
                // Place to the left of preview pane
                origin.x = hole.minX - margin - size.width
                origin.y = max(margin, min(bounds.height - size.height - margin, hole.midY - size.height / 2))
            } else if hole.minY - margin - size.height >= margin {
                // Place below top bar
                origin.x = max(margin, min(bounds.width - size.width - margin, hole.midX - size.width / 2))
                origin.y = hole.minY - margin - size.height
            }
        }
        origin.x = max(margin, min(bounds.width - size.width - margin, origin.x))
        origin.y = max(margin, min(bounds.height - size.height - margin, origin.y))
        return CGRect(origin: origin, size: size)
    }

    @objc private func selectPresetOption(_ sender: NSButton) {
        let presets: [ThemePreset] = [.macOSNative, .endfieldCyber, .animeGlass]
        guard sender.tag >= 0 && sender.tag < presets.count else { return }
        selectedPreset = presets[sender.tag]
        for (preset, btn) in presetButtons {
            btn.state = (preset == selectedPreset) ? .on : .off
        }
        onPreviewPreset?(selectedPreset)
    }

    @objc private func takeoverSwitchChanged(_ sender: NSSwitch) {
        selectedTakeover = (sender.state == .on)
    }

    @objc private func prevStep() {
        guard stepIndex > 0 else { return }
        stepIndex -= 1
        renderCurrentStep()
    }

    @objc private func nextOrFinish() {
        if stepIndex < steps.count - 1 {
            stepIndex += 1
            renderCurrentStep()
        } else {
            dismiss(applyChoices: true)
        }
    }

    private func relayoutForCurrentBounds() {
        guard let backdrop = overlayView, let card = cardView else { return }
        let allSteps = steps
        let idx = max(0, min(stepIndex, allSteps.count - 1))
        let hole = spotlightRect(for: allSteps[idx].spotlightKind, in: backdrop)
        backdrop.spotlightRect = hole
        card.frame = computeCardFrame(size: card.frame.size, spotlight: hole, in: backdrop.bounds)
    }

    @objc private func skipTour() {
        dismiss(applyChoices: false)
    }

    public func dismiss(applyChoices: Bool = false) {
        guard isPresentingInstance else { return }
        isPresentingInstance = false
        if let monitor = keyMonitor {
            NSEvent.removeMonitor(monitor)
            keyMonitor = nil
        }
        if let obs = windowCloseObserver {
            NotificationCenter.default.removeObserver(obs)
            windowCloseObserver = nil
        }
        if let obs = windowResizeObserver {
            NotificationCenter.default.removeObserver(obs)
            windowResizeObserver = nil
        }
        Self.isActive = false
        if !applyChoices && selectedPreset != initialPreset {
            onPreviewPreset?(initialPreset)
        }
        let chosenPreset: ThemePreset? = applyChoices ? selectedPreset : nil
        let chosenTakeover: Bool? = applyChoices ? selectedTakeover : nil

        if let backdrop = overlayView {
            NSAnimationContext.runAnimationGroup({ ctx in
                ctx.duration = 0.18
                backdrop.animator().alphaValue = 0
            }, completionHandler: { [weak backdrop] in
                Task { @MainActor in
                    backdrop?.removeFromSuperview()
                }
            })
        }
        overlayView = nil
        cardView = nil
        onComplete(chosenPreset, chosenTakeover)
    }
}

/// 带圆角聚光灯镂空的半透明遮罩视图（拦截点击防止误触底层）
private final class IntroSpotlightBackdropView: NSView {
    var spotlightRect: CGRect? {
        didSet { needsDisplay = true }
    }

    override func draw(_ dirtyRect: NSRect) {
        let path = NSBezierPath(rect: bounds)
        if let hole = spotlightRect {
            let holePath = NSBezierPath(roundedRect: hole, xRadius: 10, yRadius: 10)
            path.append(holePath)
            path.windingRule = .evenOdd
        }
        NSColor.black.withAlphaComponent(0.46).setFill()
        path.fill()

        if let hole = spotlightRect {
            let ring = NSBezierPath(roundedRect: hole, xRadius: 10, yRadius: 10)
            ring.lineWidth = 2.0
            NSColor.controlAccentColor.withAlphaComponent(0.85).setStroke()
            ring.stroke()
        }
    }

    override func mouseDown(with event: NSEvent) {
        // Consume clicks outside the tour card
    }
}
