import Foundation
import AppKit
import PrismCore

/// 工具栏与九宫格插件收集器共享的安全图标解析助手（含路径穿越防护与 CloudGuard 占位拦截）
public enum AddonToolbarHelper {
    public static func resolveIcon(for plugin: PrismPluginManifest, size: NSSize = NSSize(width: 18, height: 18)) -> NSImage? {
        if let iconSpec = plugin.icon?.trimmingCharacters(in: .whitespacesAndNewlines), !iconSpec.isEmpty {
            let isSafeRelPath = !iconSpec.hasPrefix("/")
                && !iconSpec.split(separator: "/").contains("..")
                && !iconSpec.contains("\\")
            if isSafeRelPath, let dir = plugin.directoryPath {
                let rootURL = URL(fileURLWithPath: dir, isDirectory: true).resolvingSymlinksInPath().standardizedFileURL
                let candidate = rootURL.appendingPathComponent(iconSpec).resolvingSymlinksInPath().standardizedFileURL
                let rootPrefix = rootURL.path.hasSuffix("/") ? rootURL.path : (rootURL.path + "/")
                if candidate.path.hasPrefix(rootPrefix),
                   FileManager.default.fileExists(atPath: candidate.path),
                   !CloudGuard.isDatalessOrSymlinkTargetDataless(candidate),
                   let img = NSImage(contentsOf: candidate) {
                    img.size = size
                    return img
                }
            }
            let symCfg = NSImage.SymbolConfiguration(pointSize: max(14, size.width * 0.85), weight: .medium)
            if let sym = NSImage(systemSymbolName: iconSpec, accessibilityDescription: plugin.localizedName)?.withSymbolConfiguration(symCfg) {
                return sym
            }
        }
        let fallbackSymbol: String
        if plugin.id == PrismBuiltInAIAddonInstaller.addonID {
            fallbackSymbol = "sparkles"
        } else if plugin.id == VisionAddonBridge.addonID {
            fallbackSymbol = "eye.circle"
        } else {
            fallbackSymbol = "puzzlepiece.extension"
        }
        let symCfg = NSImage.SymbolConfiguration(pointSize: max(14, size.width * 0.85), weight: .medium)
        return NSImage(systemSymbolName: fallbackSymbol, accessibilityDescription: plugin.localizedName)?.withSymbolConfiguration(symCfg)
    }

    public static func displayShortName(for plugin: PrismPluginManifest) -> String {
        if plugin.id == PrismBuiltInAIAddonInstaller.addonID {
            return L("AI 助手", "AI Agent")
        }
        if plugin.id == VisionAddonBridge.addonID {
            return L("视觉分类", "Visual Sort")
        }
        return plugin.localizedName
    }
}

/// Google 九宫格风格的顶部工具栏 Addon 插件收集器弹出面板（3 列网格 + 常用固定区 + 展开/收起分界栏 + 编辑排序）
@MainActor
public final class AddonLauncherPopoverController: NSViewController, NSSearchFieldDelegate {

    public var onLaunchPlugin: ((PrismPluginManifest) -> Void)?
    public var onManageAddons: (() -> Void)?
    public var onExportDevSkill: (() -> Void)?
    public var onConfigChanged: (() -> Void)?
    public var onPreferredSizeChanged: ((NSSize) -> Void)?

    private static let gridColumns: Int = 4
    private static let popoverWidth: CGFloat = 408
    private static let maxPopoverHeight: CGFloat = 580
    private static let minPopoverHeight: CGFloat = 200
    private static let contentWidth: CGFloat = 384 // popoverWidth (408) - horizontal inset (12*2)
    private static let cardInnerWidth: CGFloat = 362 // 86*4 + 6*3 = 362pt < 366pt 可用内宽
    private static let tileWidth: CGFloat = 86
    private static let tileHeight: CGFloat = 96
    private static let tileSpacing: CGFloat = 6

    private var enabledPlugins: [PrismPluginManifest] = []
    private var isEditMode: Bool = false
    private var searchQuery: String = ""
    private var localizationObserver: NSObjectProtocol?

    // 固定顶/底 + 中段自适应滚动容器，确保收藏过多时底部操作栏永不被挤出视口
    private let rootStack = NSStackView()
    private let searchField = NSSearchField()
    private let bodyScrollView = NSScrollView()
    private var bodyScrollHeightConstraint: NSLayoutConstraint?
    private let bodyScrollStack = NSStackView()

    private let favoritesCard = LauncherFavoritesCardView()
    private let favoritesHeaderTitle = NSTextField(labelWithString: "")
    private let editModeBtn = NSButton(title: "", target: nil, action: nil)
    private let favoritesGridContainer = NSStackView()

    private let boundaryBtn = NSButton(title: "", target: nil, action: nil)
    private let moreGridContainer = NSStackView()

    private let footerCountLabel = NSTextField(labelWithString: "")
    private let manageBtn = NSButton(title: "", target: nil, action: nil)
    private let exportSkillBtn = NSButton(title: "", target: nil, action: nil)

    public init(
        onLaunchPlugin: ((PrismPluginManifest) -> Void)? = nil,
        onManageAddons: (() -> Void)? = nil,
        onExportDevSkill: (() -> Void)? = nil,
        onConfigChanged: (() -> Void)? = nil,
        onPreferredSizeChanged: ((NSSize) -> Void)? = nil
    ) {
        self.onLaunchPlugin = onLaunchPlugin
        self.onManageAddons = onManageAddons
        self.onExportDevSkill = onExportDevSkill
        self.onConfigChanged = onConfigChanged
        self.onPreferredSizeChanged = onPreferredSizeChanged
        super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    deinit {
        if let obs = localizationObserver {
            NotificationCenter.default.removeObserver(obs)
        }
    }

    public override func loadView() {
        let root = NSView(frame: NSRect(x: 0, y: 0, width: Self.popoverWidth, height: 360))
        self.view = root
        buildLayout(in: root)
        reloadAddons()

        localizationObserver = NotificationCenter.default.addObserver(
            forName: LocalizationManager.didChangeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.reloadAddons() }
        }
    }

    private func buildLayout(in root: NSView) {
        rootStack.orientation = .vertical
        rootStack.alignment = .leading
        rootStack.spacing = 8
        rootStack.edgeInsets = NSEdgeInsets(top: 12, left: 12, bottom: 10, right: 12)
        rootStack.translatesAutoresizingMaskIntoConstraints = false
        root.addSubview(rootStack)

        NSLayoutConstraint.activate([
            rootStack.topAnchor.constraint(equalTo: root.topAnchor),
            rootStack.bottomAnchor.constraint(equalTo: root.bottomAnchor),
            rootStack.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            rootStack.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            rootStack.widthAnchor.constraint(equalToConstant: Self.popoverWidth)
        ])

        // 顶部固定搜索栏（当已启用插件 > 9 个或存在检索词时显示）
        searchField.delegate = self
        searchField.sendsSearchStringImmediately = true
        searchField.controlSize = .small
        searchField.translatesAutoresizingMaskIntoConstraints = false
        searchField.widthAnchor.constraint(equalToConstant: Self.contentWidth).isActive = true
        searchField.isHidden = true
        rootStack.addArrangedSubview(searchField)

        // 中段统一滚动容器（承载「常用插件卡片 + 展开分界栏 + 更多插件区」）
        bodyScrollStack.identifier = NSUserInterfaceItemIdentifier("addonLauncher.bodyScrollStack")
        bodyScrollStack.orientation = .vertical
        bodyScrollStack.alignment = .leading
        bodyScrollStack.spacing = 8
        bodyScrollStack.translatesAutoresizingMaskIntoConstraints = false

        // 1. 顶部常用插件圆角内嵌卡片（普通 NSView 容器，避免 NSBox 替换 contentView 导致高度塌缩）
        favoritesCard.identifier = NSUserInterfaceItemIdentifier("addonLauncher.favoritesCard")
        favoritesCard.translatesAutoresizingMaskIntoConstraints = false
        let cardWidthConstraint = favoritesCard.widthAnchor.constraint(equalToConstant: Self.contentWidth)
        cardWidthConstraint.priority = .defaultHigh
        cardWidthConstraint.isActive = true

        let cardInner = NSStackView()
        cardInner.orientation = .vertical
        cardInner.alignment = .centerX
        cardInner.spacing = 6
        cardInner.translatesAutoresizingMaskIntoConstraints = false

        favoritesHeaderTitle.font = .systemFont(ofSize: 11.5, weight: .semibold)
        favoritesHeaderTitle.textColor = .secondaryLabelColor

        editModeBtn.bezelStyle = .inline
        editModeBtn.controlSize = .small
        editModeBtn.font = .systemFont(ofSize: 11, weight: .medium)
        editModeBtn.target = self
        editModeBtn.action = #selector(toggleEditMode)

        let favHeaderRow = NSStackView(views: [favoritesHeaderTitle, NSView(), editModeBtn])
        favHeaderRow.orientation = .horizontal
        favHeaderRow.alignment = .centerY
        favHeaderRow.translatesAutoresizingMaskIntoConstraints = false
        favHeaderRow.widthAnchor.constraint(equalToConstant: Self.cardInnerWidth).isActive = true

        favoritesGridContainer.orientation = .vertical
        favoritesGridContainer.alignment = .leading
        favoritesGridContainer.spacing = 4
        favoritesGridContainer.translatesAutoresizingMaskIntoConstraints = false

        cardInner.addArrangedSubview(favHeaderRow)
        cardInner.addArrangedSubview(favoritesGridContainer)
        favoritesCard.addSubview(cardInner)
        NSLayoutConstraint.activate([
            cardInner.topAnchor.constraint(equalTo: favoritesCard.topAnchor, constant: 8),
            cardInner.bottomAnchor.constraint(equalTo: favoritesCard.bottomAnchor, constant: -8),
            cardInner.leadingAnchor.constraint(equalTo: favoritesCard.leadingAnchor, constant: 8),
            cardInner.trailingAnchor.constraint(equalTo: favoritesCard.trailingAnchor, constant: -8)
        ])
        bodyScrollStack.addArrangedSubview(favoritesCard)

        // 2. 中部通栏展开 / 收起分界栏
        boundaryBtn.bezelStyle = .recessed
        boundaryBtn.isBordered = true
        boundaryBtn.controlSize = .small
        boundaryBtn.font = .systemFont(ofSize: 11, weight: .medium)
        boundaryBtn.imagePosition = .imageTrailing
        boundaryBtn.target = self
        boundaryBtn.action = #selector(toggleMoreExpanded)
        boundaryBtn.translatesAutoresizingMaskIntoConstraints = false
        let boundaryWidth = boundaryBtn.widthAnchor.constraint(equalToConstant: Self.contentWidth)
        boundaryWidth.priority = .defaultHigh
        boundaryWidth.isActive = true
        boundaryBtn.heightAnchor.constraint(equalToConstant: 24).isActive = true
        bodyScrollStack.addArrangedSubview(boundaryBtn)

        // 3. 下半区：「更多插件」4 列网格（与上方常用卡片严格水平对齐：(384 - 362) / 2 = 11）
        moreGridContainer.orientation = .vertical
        moreGridContainer.alignment = .leading
        moreGridContainer.spacing = 4
        moreGridContainer.edgeInsets = NSEdgeInsets(top: 2, left: 11, bottom: 4, right: 11)
        moreGridContainer.translatesAutoresizingMaskIntoConstraints = false
        bodyScrollStack.addArrangedSubview(moreGridContainer)

        let flippedClip = FlippedLauncherClipView()
        flippedClip.drawsBackground = false
        bodyScrollView.contentView = flippedClip
        bodyScrollView.documentView = bodyScrollStack
        bodyScrollView.hasVerticalScroller = true
        bodyScrollView.autohidesScrollers = true
        bodyScrollView.drawsBackground = false
        bodyScrollView.borderType = .noBorder
        bodyScrollView.translatesAutoresizingMaskIntoConstraints = false
        bodyScrollView.widthAnchor.constraint(equalToConstant: Self.contentWidth).isActive = true
        let scrollH = bodyScrollView.heightAnchor.constraint(equalToConstant: 220)
        scrollH.priority = .defaultHigh
        scrollH.isActive = true
        self.bodyScrollHeightConstraint = scrollH

        // 显式将 documentView 钉死到 flippedClip 顶部/左右/宽度，防止 NSScrollView 中段高度归零出现空白
        NSLayoutConstraint.activate([
            bodyScrollStack.topAnchor.constraint(equalTo: flippedClip.topAnchor),
            bodyScrollStack.leadingAnchor.constraint(equalTo: flippedClip.leadingAnchor),
            bodyScrollStack.trailingAnchor.constraint(equalTo: flippedClip.trailingAnchor),
            bodyScrollStack.widthAnchor.constraint(equalTo: flippedClip.widthAnchor)
        ])
        rootStack.addArrangedSubview(bodyScrollView)

        // 4. 底部固定分隔线与操作栏
        let sep = NSBox()
        sep.boxType = .separator
        sep.translatesAutoresizingMaskIntoConstraints = false
        sep.widthAnchor.constraint(equalToConstant: Self.contentWidth).isActive = true
        rootStack.addArrangedSubview(sep)

        footerCountLabel.font = .systemFont(ofSize: 10.5)
        footerCountLabel.textColor = .tertiaryLabelColor

        manageBtn.bezelStyle = .rounded
        manageBtn.controlSize = .small
        manageBtn.target = self
        manageBtn.action = #selector(handleManageAddons)

        exportSkillBtn.bezelStyle = .rounded
        exportSkillBtn.controlSize = .small
        exportSkillBtn.target = self
        exportSkillBtn.action = #selector(handleExportDevSkill)

        let footerRow = NSStackView(views: [footerCountLabel, NSView(), manageBtn, exportSkillBtn])
        footerRow.orientation = .horizontal
        footerRow.alignment = .centerY
        footerRow.spacing = 6
        footerRow.translatesAutoresizingMaskIntoConstraints = false
        footerRow.widthAnchor.constraint(equalToConstant: Self.contentWidth).isActive = true
        rootStack.addArrangedSubview(footerRow)
    }

    // MARK: - 数据刷新与重建

    public func reloadAddons() {
        guard isViewLoaded else { return }

        enabledPlugins = PluginManager.shared.plugins(includeDisabled: false)
        let config = ThemeConfig.load()

        searchField.placeholderString = L("筛选已启用插件…", "Filter enabled addons…")
        searchField.isHidden = enabledPlugins.count <= 9 && searchQuery.isEmpty

        favoritesHeaderTitle.stringValue = L("常用插件", "Your Favorites")
        editModeBtn.title = isEditMode ? L("完成", "Done") : L("编辑", "Edit")
        editModeBtn.image = isEditMode
            ? NSImage(systemSymbolName: "checkmark", accessibilityDescription: nil)
            : NSImage(systemSymbolName: "pencil", accessibilityDescription: nil)
        editModeBtn.imagePosition = .imageLeading

        manageBtn.title = L("管理插件…", "Manage Addons…")
        exportSkillBtn.title = L("导出开发 Skill", "Export Dev Skill")
        footerCountLabel.stringValue = L("已启用 \(enabledPlugins.count) 个插件", "\(enabledPlugins.count) enabled")

        let filtered = AddonLauncherState.filter(plugins: enabledPlugins, query: searchQuery)
        let partition = AddonLauncherState.partition(
            enabledPlugins: filtered,
            favoriteIDs: config.favoriteAddonIDs,
            hasCustomizedFavorites: config.hasCustomizedFavoriteAddons
        )

        rebuildGrid(
            in: favoritesGridContainer,
            plugins: partition.favorites,
            isFavoriteSection: true,
            emptyText: L("暂无常用插件，可在下方点击「+」固定", "No favorites yet. Pin addons from below.")
        )

        let hasMore = !partition.more.isEmpty
        boundaryBtn.isHidden = !hasMore
        let isExpanded = config.addonLauncherExpanded || !searchQuery.isEmpty || isEditMode

        if hasMore {
            boundaryBtn.title = isExpanded
                ? L("收起更多插件（\(partition.more.count)）", "Collapse More Addons (\(partition.more.count))")
                : L("更多插件（\(partition.more.count)）", "More Addons (\(partition.more.count))")
            boundaryBtn.image = NSImage(
                systemSymbolName: isExpanded ? "chevron.up" : "chevron.down",
                accessibilityDescription: nil
            )
            if isExpanded {
                rebuildGrid(
                    in: moreGridContainer,
                    plugins: partition.more,
                    isFavoriteSection: false,
                    emptyText: ""
                )
            } else {
                moreGridContainer.arrangedSubviews.forEach { $0.removeFromSuperview() }
            }
        } else {
            moreGridContainer.arrangedSubviews.forEach { $0.removeFromSuperview() }
        }

        moreGridContainer.isHidden = !(hasMore && isExpanded)

        // 按真实 Auto Layout fittingSize + 行数兜底高度计算中段内容高度并钳制在 maxPopoverHeight 内
        view.layoutSubtreeIfNeeded()
        bodyScrollStack.layoutSubtreeIfNeeded()

        let cols = Self.gridColumns
        let favRows = (partition.favorites.count + cols - 1) / cols
        let favGridHeight: CGFloat = favRows > 0
            ? (CGFloat(favRows) * Self.tileHeight + CGFloat(max(0, favRows - 1)) * Self.tileSpacing)
            : 22
        let favCardMinHeight: CGFloat = 16 + 22 + 6 + favGridHeight
        let boundaryMinHeight: CGFloat = hasMore ? (8 + 24) : 0
        let moreRows = (hasMore && isExpanded) ? ((partition.more.count + cols - 1) / cols) : 0
        let moreMinHeight: CGFloat = moreRows > 0
            ? (8 + 6 + CGFloat(moreRows) * Self.tileHeight + CGFloat(max(0, moreRows - 1)) * Self.tileSpacing)
            : 0
        let calculatedMinHeight = favCardMinHeight + boundaryMinHeight + moreMinHeight

        let contentHeight = max(ceil(bodyScrollStack.fittingSize.height), calculatedMinHeight)
        let chromeHeight: CGFloat = (searchField.isHidden ? 0 : 30) + 64
        let maxBodyHeight = Self.maxPopoverHeight - chromeHeight
        let clampedBodyHeight = min(maxBodyHeight, max(110, contentHeight))
        bodyScrollHeightConstraint?.constant = clampedBodyHeight

        let totalHeight = min(Self.maxPopoverHeight, max(Self.minPopoverHeight, chromeHeight + clampedBodyHeight))
        let newSize = NSSize(width: Self.popoverWidth, height: totalHeight)
        self.preferredContentSize = newSize
        view.setFrameSize(newSize)
        view.layoutSubtreeIfNeeded()
        bodyScrollStack.layoutSubtreeIfNeeded()
        onPreferredSizeChanged?(newSize)
    }

    private func rebuildGrid(
        in container: NSStackView,
        plugins: [PrismPluginManifest],
        isFavoriteSection: Bool,
        emptyText: String
    ) {
        container.arrangedSubviews.forEach { $0.removeFromSuperview() }
        if plugins.isEmpty {
            if !emptyText.isEmpty {
                let lbl = NSTextField(labelWithString: emptyText)
                lbl.font = .systemFont(ofSize: 11)
                lbl.textColor = .tertiaryLabelColor
                lbl.alignment = .center
                lbl.translatesAutoresizingMaskIntoConstraints = false
                lbl.widthAnchor.constraint(equalToConstant: Self.cardInnerWidth).isActive = true
                container.addArrangedSubview(lbl)
            }
            return
        }

        let columns = Self.gridColumns
        var index = 0
        while index < plugins.count {
            let rowStack = NSStackView()
            rowStack.orientation = .horizontal
            rowStack.alignment = .top
            rowStack.spacing = Self.tileSpacing
            rowStack.translatesAutoresizingMaskIntoConstraints = false

            for col in 0..<columns {
                let i = index + col
                if i < plugins.count {
                    let plugin = plugins[i]
                    let tile = AddonLauncherTileView(
                        plugin: plugin,
                        isFavoriteSection: isFavoriteSection,
                        isEditMode: isEditMode,
                        canMoveLeft: isFavoriteSection && i > 0,
                        canMoveRight: isFavoriteSection && i < plugins.count - 1,
                        onLaunch: { [weak self] p in
                            self?.onLaunchPlugin?(p)
                        },
                        onPinToggle: { [weak self] p in
                            self?.togglePin(for: p, currentlyFavorite: isFavoriteSection)
                        },
                        onMoveDelta: { [weak self] p, delta in
                            self?.moveFavorite(plugin: p, delta: delta)
                        },
                        onRevealFolder: { p in
                            if let dir = p.directoryPath {
                                SystemIntegrationService.revealInSystemNativeFileViewer(urls: [URL(fileURLWithPath: dir)])
                            }
                        },
                        onManageAddons: { [weak self] in
                            self?.onManageAddons?()
                        }
                    )
                    tile.translatesAutoresizingMaskIntoConstraints = false
                    NSLayoutConstraint.activate([
                        tile.widthAnchor.constraint(equalToConstant: Self.tileWidth),
                        tile.heightAnchor.constraint(equalToConstant: Self.tileHeight)
                    ])
                    rowStack.addArrangedSubview(tile)
                } else {
                    let spacer = NSView()
                    spacer.translatesAutoresizingMaskIntoConstraints = false
                    NSLayoutConstraint.activate([
                        spacer.widthAnchor.constraint(equalToConstant: Self.tileWidth),
                        spacer.heightAnchor.constraint(equalToConstant: Self.tileHeight)
                    ])
                    rowStack.addArrangedSubview(spacer)
                }
            }
            container.addArrangedSubview(rowStack)
            index += columns
        }
    }

    // MARK: - 交互动作

    @objc private func toggleEditMode() {
        isEditMode.toggle()
        reloadAddons()
    }

    @objc private func toggleMoreExpanded() {
        let updated = ThemeConfig.update { $0.addonLauncherExpanded.toggle() }
        onConfigChanged?()
        reloadAddons()
        if !updated.addonLauncherExpanded {
            bodyScrollView.contentView.scroll(to: .zero)
        }
    }

    @objc private func handleManageAddons() {
        onManageAddons?()
    }

    @objc private func handleExportDevSkill() {
        onExportDevSkill?()
    }

    private func togglePin(for plugin: PrismPluginManifest, currentlyFavorite: Bool) {
        let pluginsSnapshot = enabledPlugins
        _ = ThemeConfig.update { cfg in
            if currentlyFavorite {
                cfg.favoriteAddonIDs = AddonLauncherState.unpin(
                    pluginID: plugin.id,
                    from: cfg.favoriteAddonIDs,
                    enabledPlugins: pluginsSnapshot,
                    hasCustomizedFavorites: cfg.hasCustomizedFavoriteAddons
                )
            } else {
                cfg.favoriteAddonIDs = AddonLauncherState.pin(
                    pluginID: plugin.id,
                    into: cfg.favoriteAddonIDs,
                    enabledPlugins: pluginsSnapshot,
                    hasCustomizedFavorites: cfg.hasCustomizedFavoriteAddons
                )
            }
            cfg.hasCustomizedFavoriteAddons = true
        }
        onConfigChanged?()
        reloadAddons()
    }

    private func moveFavorite(plugin: PrismPluginManifest, delta: Int) {
        let pluginsSnapshot = enabledPlugins
        _ = ThemeConfig.update { cfg in
            cfg.favoriteAddonIDs = AddonLauncherState.moveFavorite(
                pluginID: plugin.id,
                delta: delta,
                in: cfg.favoriteAddonIDs,
                enabledPlugins: pluginsSnapshot,
                hasCustomizedFavorites: cfg.hasCustomizedFavoriteAddons
            )
            cfg.hasCustomizedFavoriteAddons = true
        }
        onConfigChanged?()
        reloadAddons()
    }

    public func controlTextDidChange(_ obj: Notification) {
        searchQuery = searchField.stringValue
        reloadAddons()
        bodyScrollView.contentView.scroll(to: .zero)
    }
}

// MARK: - 单个 88×82 插件磁贴视图

@MainActor
private final class AddonLauncherTileView: NSView {
    private let plugin: PrismPluginManifest
    private let isFavoriteSection: Bool
    private let isEditMode: Bool
    private let onLaunch: (PrismPluginManifest) -> Void
    private let onPinToggle: (PrismPluginManifest) -> Void
    private let onMoveDelta: (PrismPluginManifest, Int) -> Void
    private let onRevealFolder: (PrismPluginManifest) -> Void
    private let onManageAddons: () -> Void

    private var isHovered = false {
        didSet { updateHoverAppearance() }
    }
    private var trackingAreaRef: NSTrackingArea?

    init(
        plugin: PrismPluginManifest,
        isFavoriteSection: Bool,
        isEditMode: Bool,
        canMoveLeft: Bool,
        canMoveRight: Bool,
        onLaunch: @escaping (PrismPluginManifest) -> Void,
        onPinToggle: @escaping (PrismPluginManifest) -> Void,
        onMoveDelta: @escaping (PrismPluginManifest, Int) -> Void,
        onRevealFolder: @escaping (PrismPluginManifest) -> Void,
        onManageAddons: @escaping () -> Void
    ) {
        self.plugin = plugin
        self.isFavoriteSection = isFavoriteSection
        self.isEditMode = isEditMode
        self.onLaunch = onLaunch
        self.onPinToggle = onPinToggle
        self.onMoveDelta = onMoveDelta
        self.onRevealFolder = onRevealFolder
        self.onManageAddons = onManageAddons
        super.init(frame: .zero)

        wantsLayer = true
        layer?.cornerRadius = 10
        toolTip = plugin.localizedDescription.isEmpty ? plugin.localizedName : "\(plugin.localizedName) — \(plugin.localizedDescription)"

        // 图标容器 (48x48)
        let iconWell = NSView()
        iconWell.wantsLayer = true
        iconWell.layer?.cornerRadius = 12
        iconWell.effectiveAppearance.performAsCurrentDrawingAppearance {
            iconWell.layer?.backgroundColor = NSColor.labelColor.withAlphaComponent(0.08).cgColor
        }
        iconWell.translatesAutoresizingMaskIntoConstraints = false

        let iconView = NSImageView()
        iconView.image = AddonToolbarHelper.resolveIcon(for: plugin, size: NSSize(width: 28, height: 28))
        iconView.imageScaling = .scaleProportionallyDown
        iconView.translatesAutoresizingMaskIntoConstraints = false
        iconWell.addSubview(iconView)

        let titleLbl = NSTextField(wrappingLabelWithString: AddonToolbarHelper.displayShortName(for: plugin))
        titleLbl.font = .systemFont(ofSize: 11.5, weight: .medium)
        titleLbl.alignment = .center
        titleLbl.maximumNumberOfLines = 2
        titleLbl.lineBreakMode = .byTruncatingTail
        titleLbl.textColor = .labelColor
        titleLbl.translatesAutoresizingMaskIntoConstraints = false

        addSubview(iconWell)
        addSubview(titleLbl)

        NSLayoutConstraint.activate([
            iconWell.topAnchor.constraint(equalTo: topAnchor, constant: 8),
            iconWell.centerXAnchor.constraint(equalTo: centerXAnchor),
            iconWell.widthAnchor.constraint(equalToConstant: 48),
            iconWell.heightAnchor.constraint(equalToConstant: 48),

            iconView.centerXAnchor.constraint(equalTo: iconWell.centerXAnchor),
            iconView.centerYAnchor.constraint(equalTo: iconWell.centerYAnchor),
            iconView.widthAnchor.constraint(equalToConstant: 28),
            iconView.heightAnchor.constraint(equalToConstant: 28),

            titleLbl.topAnchor.constraint(equalTo: iconWell.bottomAnchor, constant: 6),
            titleLbl.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 4),
            titleLbl.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -4)
        ])

        if isEditMode {
            let badgeBtn = NSButton(title: "", target: self, action: #selector(handlePinBadgeClick))
            badgeBtn.isBordered = false
            let symName = isFavoriteSection ? "minus.circle.fill" : "plus.circle.fill"
            badgeBtn.image = NSImage(systemSymbolName: symName, accessibilityDescription: nil)
            badgeBtn.contentTintColor = isFavoriteSection ? .systemRed : .systemGreen
            badgeBtn.translatesAutoresizingMaskIntoConstraints = false
            addSubview(badgeBtn)
            NSLayoutConstraint.activate([
                badgeBtn.topAnchor.constraint(equalTo: topAnchor, constant: 2),
                badgeBtn.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -2),
                badgeBtn.widthAnchor.constraint(equalToConstant: 18),
                badgeBtn.heightAnchor.constraint(equalToConstant: 18)
            ])

            if isFavoriteSection && (canMoveLeft || canMoveRight) {
                let leftBtn = NSButton(title: "‹", target: self, action: #selector(handleMoveLeft))
                leftBtn.bezelStyle = .inline
                leftBtn.controlSize = .mini
                leftBtn.isEnabled = canMoveLeft

                let rightBtn = NSButton(title: "›", target: self, action: #selector(handleMoveRight))
                rightBtn.bezelStyle = .inline
                rightBtn.controlSize = .mini
                rightBtn.isEnabled = canMoveRight

                let moveRow = NSStackView(views: [leftBtn, rightBtn])
                moveRow.orientation = .horizontal
                moveRow.spacing = 2
                moveRow.translatesAutoresizingMaskIntoConstraints = false
                addSubview(moveRow)
                NSLayoutConstraint.activate([
                    moveRow.topAnchor.constraint(equalTo: topAnchor, constant: 2),
                    moveRow.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 3)
                ])
            }
        }

        // 右键快捷菜单
        let ctx = NSMenu()
        let pinItem = NSMenuItem(
            title: isFavoriteSection ? L("从常用区移除", "Remove from Favorites") : L("固定到常用区", "Pin to Favorites"),
            action: #selector(handlePinBadgeClick),
            keyEquivalent: ""
        )
        pinItem.target = self
        ctx.addItem(pinItem)

        if plugin.directoryPath != nil {
            let folderItem = NSMenuItem(title: L("在系统位置显示", "Reveal in System File Viewer"), action: #selector(handleRevealFolder), keyEquivalent: "")
            folderItem.target = self
            ctx.addItem(folderItem)
        }
        let manageItem = NSMenuItem(title: L("在插件中心管理…", "Manage in Addon Center…"), action: #selector(handleManageClick), keyEquivalent: "")
        manageItem.target = self
        ctx.addItem(manageItem)
        self.menu = ctx
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let old = trackingAreaRef { removeTrackingArea(old) }
        let area = NSTrackingArea(rect: bounds, options: [.mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect], owner: self, userInfo: nil)
        addTrackingArea(area)
        trackingAreaRef = area
    }

    override func mouseEntered(with event: NSEvent) { isHovered = true }
    override func mouseExited(with event: NSEvent) { isHovered = false }

    override func mouseUp(with event: NSEvent) {
        let pt = convert(event.locationInWindow, from: nil)
        guard bounds.contains(pt), !isEditMode else { return }
        onLaunch(plugin)
    }

    private func updateHoverAppearance() {
        layer?.backgroundColor = isHovered
            ? NSColor.controlAccentColor.withAlphaComponent(0.12).cgColor
            : NSColor.clear.cgColor
    }

    @objc private func handlePinBadgeClick() { onPinToggle(plugin) }
    @objc private func handleMoveLeft() { onMoveDelta(plugin, -1) }
    @objc private func handleMoveRight() { onMoveDelta(plugin, 1) }
    @objc private func handleRevealFolder() { onRevealFolder(plugin) }
    @objc private func handleManageClick() { onManageAddons() }
}

private final class LauncherFavoritesCardView: NSView {
    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.cornerRadius = 12
        layer?.borderWidth = 1
        applyColors()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override var wantsUpdateLayer: Bool { true }

    override func updateLayer() {
        applyColors()
    }

    private func applyColors() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            layer?.borderColor = NSColor.separatorColor.withAlphaComponent(0.38).cgColor
            layer?.backgroundColor = NSColor.controlBackgroundColor.withAlphaComponent(0.62).cgColor
        }
    }
}

private final class FlippedLauncherClipView: NSClipView {
    override var isFlipped: Bool { true }
}
