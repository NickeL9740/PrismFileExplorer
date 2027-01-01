import Foundation
import AppKit
import ImageIO
import AVFoundation
import PrismCore

/// 彻底隔绝 NSImage 原始像素尺寸对 Auto Layout 窗口大小撑爆的等比自适应图像视图
@MainActor
internal final class AspectFitImageView: NSImageView {
    override var intrinsicContentSize: NSSize {
        NSSize(width: NSView.noIntrinsicMetric, height: NSView.noIntrinsicMetric)
    }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        imageScaling = .scaleProportionallyUpOrDown
        imageAlignment = .alignCenter
        setContentCompressionResistancePriority(.init(1), for: .horizontal)
        setContentCompressionResistancePriority(.init(1), for: .vertical)
        setContentHuggingPriority(.init(1), for: .horizontal)
        setContentHuggingPriority(.init(1), for: .vertical)
        unregisterDraggedTypes()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }
}

/// 并排 / 多图平铺对比模式可自定义快捷键配置（持久化到 UserDefaults）
struct DuplicateReviewKeymap: Codable, Equatable, Sendable {
    var prevGroupKey: String = ","
    var nextGroupKey: String = "."
    var keepLeftKey: String = "1"
    var keepRightKey: String = "2"
    var keepAllKey: String = "0"
    var deepCompareKey: String = "d"

    private static let defaultsKey = "com.nickel9740.prism.dupReviewKeymap.v1"

    static func load() -> DuplicateReviewKeymap {
        guard let data = UserDefaults.standard.data(forKey: defaultsKey),
              let decoded = try? JSONDecoder().decode(DuplicateReviewKeymap.self, from: data) else {
            return DuplicateReviewKeymap()
        }
        return decoded
    }

    func save() {
        if let data = try? JSONEncoder().encode(self) {
            UserDefaults.standard.set(data, forKey: Self.defaultsKey)
        }
    }

    static func normalizeKey(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard let ch = trimmed.first else { return "" }
        return String(ch)
    }
}

/// 并排 / 多图平铺对比模式可勾选展示字段配置（持久化到 UserDefaults）
struct DuplicateReviewDisplayFields: Codable, Equatable, Sendable {
    var showResolutionFormat: Bool = true
    var showFileSizeBytes: Bool = true
    var showModificationDate: Bool = true
    var showDirectoryPath: Bool = true
    var showSHA256: Bool = true
    var showBottomDiffStrip: Bool = true
    var clickImageSelectsWinner: Bool = false

    private static let defaultsKey = "com.nickel9740.prism.dupReviewDisplayFields.v1"

    static func load() -> DuplicateReviewDisplayFields {
        guard let data = UserDefaults.standard.data(forKey: defaultsKey),
              let decoded = try? JSONDecoder().decode(DuplicateReviewDisplayFields.self, from: data) else {
            return DuplicateReviewDisplayFields()
        }
        return decoded
    }

    func save() {
        if let data = try? JSONEncoder().encode(self) {
            UserDefaults.standard.set(data, forKey: Self.defaultsKey)
        }
    }
}

/// 选中胜出项后的执行模式
enum DuplicateReviewActionMode: Int, CaseIterable {
    case markOnly = 0
    case trashLosersImmediately = 1
    case replaceLosersImmediately = 2

    var title: String {
        switch self {
        case .markOnly: return L("选中后：仅标记（底部统一处理）", "On Pick: Mark Only (Batch Process Later)")
        case .trashLosersImmediately: return L("选中后：立即将淘汰项移入废纸篓", "On Pick: Move Losers to Trash Immediately")
        case .replaceLosersImmediately: return L("选中后：立即用胜出项取代淘汰项", "On Pick: Replace Losers with Winner Immediately")
        }
    }
}

/// 智能去重中心 — 大屏左右对比 & 多图平铺审阅视图（支持暂隐卡片、可选字段、异步 SHA-256、红绿优劣对比与自定义快捷键）
@MainActor
final class DuplicateSideBySideReviewView: NSView {
    var onSelectWinner: ((_ group: SmartDuplicateGroup, _ winner: DuplicateCandidateItem, _ losers: [DuplicateCandidateItem], _ actionMode: DuplicateReviewActionMode) -> Void)?
    var onKeepAllVisible: ((_ group: SmartDuplicateGroup, _ visibleItems: [DuplicateCandidateItem]) -> Void)?
    var onRequestQuickLook: ((_ urls: [URL], _ startIndex: Int) -> Void)?
    var onRequestDeepCompare: ((_ left: URL, _ right: URL) -> Void)?
    var onRequestOpen: ((_ url: URL) -> Void)?
    var onRequestReveal: ((_ url: URL) -> Void)?

    private(set) var keymap: DuplicateReviewKeymap = DuplicateReviewKeymap.load()
    private(set) var displayFields: DuplicateReviewDisplayFields = DuplicateReviewDisplayFields.load()
    private(set) var actionMode: DuplicateReviewActionMode = .markOnly

    private var groups: [SmartDuplicateGroup] = []
    private var markedIDs = Set<String>()
    private(set) var currentGroupIndex: Int = 0
    /// 按组 ID 记录用户临时隐藏的条目 ID，方便多图时只留 2–3 张放大对比
    private var hiddenItemIDsByGroup: [String: Set<String>] = [:]
    private var focusedVisibleIndex: Int = 0
    private var loadGeneration: Int = 0
    private var pendingLoadTasks: [Task<Void, Never>] = []
    private var shaCache: [String: String] = [:]
    private static let maxSHACacheEntries = 1024

    // MARK: - Top Bar
    private let prevGroupBtn = NSButton(title: L("◀ 上一组", "◀ Prev Group"), target: nil, action: nil)
    private let nextGroupBtn = NSButton(title: L("下一组 ▶", "Next Group ▶"), target: nil, action: nil)
    private let groupHeaderLabel = NSTextField(labelWithString: L("暂无重复分组", "No Duplicate Groups"))
    private let restoreHiddenBtn = NSButton(title: L("恢复全部", "Restore All"), target: nil, action: nil)
    private let fieldsPopup = NSPopUpButton(frame: .zero, pullsDown: true)
    private let keymapBtn = NSButton(title: L("快捷键…", "Shortcuts…"), target: nil, action: nil)

    // MARK: - Multi-Tile Stage
    private let gridContainer = NSView()
    private var activeCards: [TilePreviewCard] = []

    // MARK: - Bottom Pros/Cons Diff Summary Strip
    private let specBox = NSView()
    private let specRowsStack = NSStackView()
    private var specBoxHeightConstraint: NSLayoutConstraint?

    // MARK: - Bottom Triage Action Bar
    private let actionModePopup = NSPopUpButton(frame: .zero, pullsDown: false)
    private let clickSelectCheck = NSButton(checkboxWithTitle: L("单击大图直接选为保留并切下一组", "Click image to keep & advance"), target: nil, action: nil)
    private let keepAllBtn = NSButton(title: L("全部保留", "Keep All"), target: nil, action: nil)
    private let quickLookBtn = NSButton(title: L("快速预览 [Space]", "Quick Look [Space]"), target: nil, action: nil)
    private let deepCompareBtn = NSButton(title: L("深度对比弹窗", "Deep Compare"), target: nil, action: nil)
    private let shortcutHintLabel = NSTextField(labelWithString: "")

    private let emptyHintLabel = NSTextField(labelWithString: L("扫描出重复分组后，可在此大屏左右对比或多图平铺审阅；支持 1–9 / 单击大图选定保留并切下一组", "Review duplicate groups side-by-side here; press 1–9 or click an image to keep it and advance."))

    private let dateFormatter: DateFormatter = {
        let df = DateFormatter()
        df.dateFormat = "yyyy-MM-dd HH:mm:ss"
        return df
    }()

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        setupUI()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    // MARK: - Public API

    func updateData(groups: [SmartDuplicateGroup], markedIDs: Set<String>, preferredGroupIndex: Int? = nil) {
        self.groups = groups
        self.markedIDs = markedIDs
        if groups.isEmpty {
            currentGroupIndex = 0
            hiddenItemIDsByGroup.removeAll()
            shaCache.removeAll()
        } else if let preferred = preferredGroupIndex, preferred >= 0, preferred < groups.count {
            self.currentGroupIndex = preferred
        } else if currentGroupIndex >= groups.count {
            currentGroupIndex = max(0, groups.count - 1)
        }
        focusedVisibleIndex = 0
        renderCurrentGroup()
    }

    func updateMarkedIDs(_ markedIDs: Set<String>) {
        self.markedIDs = markedIDs
        refreshCardStatusBadges()
    }

    func cancelPendingLoads() {
        loadGeneration += 1
        for task in pendingLoadTasks { task.cancel() }
        pendingLoadTasks.removeAll()
        shaCache.removeAll()
        for card in activeCards { card.imageView.image = nil }
    }

    func currentVisibleURLs() -> (urls: [URL], startIndex: Int) {
        let vis = visibleItemsForCurrentGroup()
        guard !vis.isEmpty else { return ([], 0) }
        return (vis.map(\.url), min(max(0, focusedVisibleIndex), vis.count - 1))
    }

    // MARK: - Keyboard Routing (called by DiskUsageSheet)

    func handleReviewKeyEvent(_ event: NSEvent) -> Bool {
        let chars = (event.charactersIgnoringModifiers ?? "").lowercased()

        // 方向键兜底：↑ / ↓ 切组，← / → 在双图/多图选第 1 / 第 2 张
        switch event.keyCode {
        case 126: // Up
            navigateGroup(delta: -1)
            return true
        case 125: // Down
            navigateGroup(delta: 1)
            return true
        case 123: // Left -> select card 0
            selectWinnerAtVisibleIndex(0)
            return true
        case 124: // Right -> select card 1
            selectWinnerAtVisibleIndex(1)
            return true
        default:
            break
        }

        guard !chars.isEmpty else { return false }
        if chars == keymap.prevGroupKey {
            navigateGroup(delta: -1)
            return true
        }
        if chars == keymap.nextGroupKey {
            navigateGroup(delta: 1)
            return true
        }
        if chars == keymap.keepLeftKey {
            selectWinnerAtVisibleIndex(0)
            return true
        }
        if chars == keymap.keepRightKey {
            selectWinnerAtVisibleIndex(1)
            return true
        }
        if chars == keymap.keepAllKey {
            triggerKeepAll()
            return true
        }
        if chars == keymap.deepCompareKey {
            triggerDeepCompare()
            return true
        }
        // 数字键 1..9 直接选对应平铺卡片
        if let digit = Int(chars), digit >= 1, digit <= 9 {
            selectWinnerAtVisibleIndex(digit - 1)
            return true
        }
        return false
    }

    func navigateGroup(delta: Int) {
        guard !groups.isEmpty else { return }
        let next = min(max(0, currentGroupIndex + delta), groups.count - 1)
        guard next != currentGroupIndex else {
            NSSound.beep()
            return
        }
        currentGroupIndex = next
        focusedVisibleIndex = 0
        renderCurrentGroup()
    }

    func selectWinnerAtVisibleIndex(_ idx: Int) {
        guard let group = currentGroup() else { return }
        // 仅作用于当前屏幕实际渲染的前 9 张卡片，绝不静默丢弃或删除屏幕外未展示的项
        let vis = Array(visibleItemsForCurrentGroup().prefix(9))
        guard idx >= 0, idx < vis.count else { return }
        let oldGroupID = group.id
        let winner = vis[idx]
        let losers = vis.filter { $0.id != winner.id }
        if actionMode != .markOnly && !losers.isEmpty {
            let alert = NSAlert()
            alert.alertStyle = .warning
            if actionMode == .trashLosersImmediately {
                alert.messageText = L("确认保留「\(winner.url.lastPathComponent)」并将 \(losers.count) 个淘汰项移入废纸篓？", "Keep \"\(winner.url.lastPathComponent)\" and move \(losers.count) other item(s) to Trash?")
                alert.informativeText = L("可随时从废纸篓恢复或通过撤销恢复。", "Items can be recovered from Trash or Undo.")
                alert.addButton(withTitle: L("移入废纸篓", "Move to Trash"))
            } else {
                alert.messageText = L("确认用「\(winner.url.lastPathComponent)」取代 \(losers.count) 个淘汰项？", "Replace \(losers.count) other item(s) with \"\(winner.url.lastPathComponent)\"?")
                alert.informativeText = L("淘汰项会被备份至废纸篓并以胜出项克隆/复制取代。", "Losers are backed up to Trash and replaced by the winner.")
                alert.addButton(withTitle: L("确认取代", "Replace"))
            }
            alert.addButton(withTitle: L("取消", "Cancel"))
            guard alert.runModal() == .alertFirstButtonReturn else { return }
        }
        onSelectWinner?(group, winner, losers, actionMode)
        // 仅在「仅标记」模式且当前组未被回调同步移除时自动推进，杜绝立即移废/取代模式下的双重跳组
        if actionMode == .markOnly, currentGroup()?.id == oldGroupID {
            advanceToNextGroupIfPossible()
        }
    }

    /// 异步立即移废/取代完成后调用：仅当原组未被 pruneProcessedItems 移除（例如存在暂隐卡片）时再推进到下一组
    func advanceAfterAsyncDecision(expectedGroupID: String) {
        guard currentGroup()?.id == expectedGroupID else { return }
        advanceToNextGroupIfPossible()
    }

    func hiddenCountInCurrentGroup() -> Int {
        guard let group = currentGroup() else { return 0 }
        return hiddenItemIDsByGroup[group.id]?.count ?? 0
    }

    func triggerKeepAll() {
        guard let group = currentGroup() else { return }
        let vis = visibleItemsForCurrentGroup()
        guard !vis.isEmpty else { return }
        let oldGroupID = group.id
        onKeepAllVisible?(group, vis)
        if currentGroup()?.id == oldGroupID {
            advanceToNextGroupIfPossible()
        }
    }

    func triggerQuickLook() {
        let info = currentVisibleURLs()
        guard !info.urls.isEmpty else { return }
        onRequestQuickLook?(info.urls, info.startIndex)
    }

    func triggerDeepCompare() {
        let vis = visibleItemsForCurrentGroup()
        guard vis.count >= 2 else { return }
        onRequestDeepCompare?(vis[0].url, vis[1].url)
    }

    private func advanceToNextGroupIfPossible() {
        if currentGroupIndex + 1 < groups.count {
            currentGroupIndex += 1
            focusedVisibleIndex = 0
            renderCurrentGroup()
        } else {
            refreshCardStatusBadges()
        }
    }

    // MARK: - UI Setup

    private func setupUI() {
        prevGroupBtn.bezelStyle = .rounded
        prevGroupBtn.controlSize = .small
        prevGroupBtn.target = self
        prevGroupBtn.action = #selector(prevGroupAction)
        prevGroupBtn.translatesAutoresizingMaskIntoConstraints = false
        addSubview(prevGroupBtn)

        nextGroupBtn.bezelStyle = .rounded
        nextGroupBtn.controlSize = .small
        nextGroupBtn.target = self
        nextGroupBtn.action = #selector(nextGroupAction)
        nextGroupBtn.translatesAutoresizingMaskIntoConstraints = false
        addSubview(nextGroupBtn)

        groupHeaderLabel.font = .systemFont(ofSize: 12.5, weight: .semibold)
        groupHeaderLabel.lineBreakMode = .byTruncatingMiddle
        groupHeaderLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        groupHeaderLabel.translatesAutoresizingMaskIntoConstraints = false
        addSubview(groupHeaderLabel)

        restoreHiddenBtn.bezelStyle = .rounded
        restoreHiddenBtn.controlSize = .small
        restoreHiddenBtn.target = self
        restoreHiddenBtn.action = #selector(restoreHiddenAction)
        restoreHiddenBtn.isHidden = true
        restoreHiddenBtn.translatesAutoresizingMaskIntoConstraints = false
        addSubview(restoreHiddenBtn)

        fieldsPopup.bezelStyle = .rounded
        fieldsPopup.controlSize = .small
        fieldsPopup.translatesAutoresizingMaskIntoConstraints = false
        addSubview(fieldsPopup)
        rebuildFieldsMenu()

        keymapBtn.bezelStyle = .rounded
        keymapBtn.controlSize = .small
        keymapBtn.target = self
        keymapBtn.action = #selector(editKeymapAction)
        keymapBtn.translatesAutoresizingMaskIntoConstraints = false
        addSubview(keymapBtn)

        gridContainer.translatesAutoresizingMaskIntoConstraints = false
        addSubview(gridContainer)

        specBox.wantsLayer = true
        specBox.layer?.cornerRadius = 10
        specBox.layer?.borderWidth = 1
        specBox.layer?.borderColor = NSColor.separatorColor.cgColor
        specBox.layer?.backgroundColor = NSColor.labelColor.withAlphaComponent(0.035).cgColor
        specBox.translatesAutoresizingMaskIntoConstraints = false
        addSubview(specBox)

        specRowsStack.orientation = .vertical
        specRowsStack.spacing = 3
        specRowsStack.alignment = .leading
        specRowsStack.distribution = .fillEqually
        specRowsStack.translatesAutoresizingMaskIntoConstraints = false
        specBox.addSubview(specRowsStack)

        for mode in DuplicateReviewActionMode.allCases {
            actionModePopup.addItem(withTitle: mode.title)
        }
        actionModePopup.selectItem(at: 0)
        actionModePopup.controlSize = .small
        actionModePopup.target = self
        actionModePopup.action = #selector(actionModeChanged)
        actionModePopup.translatesAutoresizingMaskIntoConstraints = false
        addSubview(actionModePopup)

        clickSelectCheck.controlSize = .small
        clickSelectCheck.state = displayFields.clickImageSelectsWinner ? .on : .off
        clickSelectCheck.target = self
        clickSelectCheck.action = #selector(clickSelectToggleChanged)
        clickSelectCheck.translatesAutoresizingMaskIntoConstraints = false
        addSubview(clickSelectCheck)

        keepAllBtn.bezelStyle = .rounded
        keepAllBtn.controlSize = .small
        keepAllBtn.target = self
        keepAllBtn.action = #selector(keepAllAction)
        keepAllBtn.translatesAutoresizingMaskIntoConstraints = false
        addSubview(keepAllBtn)

        quickLookBtn.bezelStyle = .rounded
        quickLookBtn.controlSize = .small
        quickLookBtn.target = self
        quickLookBtn.action = #selector(quickLookAction)
        quickLookBtn.translatesAutoresizingMaskIntoConstraints = false
        addSubview(quickLookBtn)

        deepCompareBtn.bezelStyle = .rounded
        deepCompareBtn.controlSize = .small
        deepCompareBtn.target = self
        deepCompareBtn.action = #selector(deepCompareAction)
        deepCompareBtn.translatesAutoresizingMaskIntoConstraints = false
        addSubview(deepCompareBtn)

        shortcutHintLabel.font = .systemFont(ofSize: 11)
        shortcutHintLabel.textColor = .secondaryLabelColor
        shortcutHintLabel.lineBreakMode = .byTruncatingTail
        shortcutHintLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        shortcutHintLabel.translatesAutoresizingMaskIntoConstraints = false
        addSubview(shortcutHintLabel)

        emptyHintLabel.font = .systemFont(ofSize: 13.5, weight: .medium)
        emptyHintLabel.textColor = .secondaryLabelColor
        emptyHintLabel.alignment = .center
        emptyHintLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        emptyHintLabel.translatesAutoresizingMaskIntoConstraints = false
        addSubview(emptyHintLabel)

        let specH = specBox.heightAnchor.constraint(equalToConstant: 96)
        specBoxHeightConstraint = specH

        NSLayoutConstraint.activate([
            prevGroupBtn.topAnchor.constraint(equalTo: topAnchor, constant: 2),
            prevGroupBtn.leadingAnchor.constraint(equalTo: leadingAnchor),

            nextGroupBtn.centerYAnchor.constraint(equalTo: prevGroupBtn.centerYAnchor),
            nextGroupBtn.leadingAnchor.constraint(equalTo: prevGroupBtn.trailingAnchor, constant: 6),

            groupHeaderLabel.centerYAnchor.constraint(equalTo: prevGroupBtn.centerYAnchor),
            groupHeaderLabel.leadingAnchor.constraint(equalTo: nextGroupBtn.trailingAnchor, constant: 10),
            groupHeaderLabel.trailingAnchor.constraint(lessThanOrEqualTo: restoreHiddenBtn.leadingAnchor, constant: -8),

            keymapBtn.centerYAnchor.constraint(equalTo: prevGroupBtn.centerYAnchor),
            keymapBtn.trailingAnchor.constraint(equalTo: trailingAnchor),

            fieldsPopup.centerYAnchor.constraint(equalTo: prevGroupBtn.centerYAnchor),
            fieldsPopup.trailingAnchor.constraint(equalTo: keymapBtn.leadingAnchor, constant: -6),
            fieldsPopup.widthAnchor.constraint(greaterThanOrEqualToConstant: 92),

            restoreHiddenBtn.centerYAnchor.constraint(equalTo: prevGroupBtn.centerYAnchor),
            restoreHiddenBtn.trailingAnchor.constraint(equalTo: fieldsPopup.leadingAnchor, constant: -6),

            gridContainer.topAnchor.constraint(equalTo: prevGroupBtn.bottomAnchor, constant: 8),
            gridContainer.leadingAnchor.constraint(equalTo: leadingAnchor),
            gridContainer.trailingAnchor.constraint(equalTo: trailingAnchor),
            gridContainer.bottomAnchor.constraint(equalTo: specBox.topAnchor, constant: -8),

            specBox.leadingAnchor.constraint(equalTo: leadingAnchor),
            specBox.trailingAnchor.constraint(equalTo: trailingAnchor),
            specBox.bottomAnchor.constraint(equalTo: actionModePopup.topAnchor, constant: -8),
            specH,

            specRowsStack.topAnchor.constraint(equalTo: specBox.topAnchor, constant: 6),
            specRowsStack.leadingAnchor.constraint(equalTo: specBox.leadingAnchor, constant: 12),
            specRowsStack.trailingAnchor.constraint(equalTo: specBox.trailingAnchor, constant: -12),
            specRowsStack.bottomAnchor.constraint(equalTo: specBox.bottomAnchor, constant: -6),

            actionModePopup.leadingAnchor.constraint(equalTo: leadingAnchor),
            actionModePopup.bottomAnchor.constraint(equalTo: shortcutHintLabel.topAnchor, constant: -5),
            actionModePopup.widthAnchor.constraint(equalToConstant: 235),

            clickSelectCheck.centerYAnchor.constraint(equalTo: actionModePopup.centerYAnchor),
            clickSelectCheck.leadingAnchor.constraint(equalTo: actionModePopup.trailingAnchor, constant: 10),

            deepCompareBtn.trailingAnchor.constraint(equalTo: trailingAnchor),
            deepCompareBtn.centerYAnchor.constraint(equalTo: actionModePopup.centerYAnchor),

            quickLookBtn.trailingAnchor.constraint(equalTo: deepCompareBtn.leadingAnchor, constant: -6),
            quickLookBtn.centerYAnchor.constraint(equalTo: actionModePopup.centerYAnchor),

            keepAllBtn.trailingAnchor.constraint(equalTo: quickLookBtn.leadingAnchor, constant: -6),
            keepAllBtn.centerYAnchor.constraint(equalTo: actionModePopup.centerYAnchor),

            shortcutHintLabel.leadingAnchor.constraint(equalTo: leadingAnchor),
            shortcutHintLabel.trailingAnchor.constraint(equalTo: trailingAnchor),
            shortcutHintLabel.bottomAnchor.constraint(equalTo: bottomAnchor),

            emptyHintLabel.centerXAnchor.constraint(equalTo: centerXAnchor),
            emptyHintLabel.centerYAnchor.constraint(equalTo: centerYAnchor)
        ])

        refreshShortcutLabels()
        renderCurrentGroup()
    }

    private func rebuildFieldsMenu() {
        fieldsPopup.removeAllItems()
        fieldsPopup.addItem(withTitle: L("显示字段 ▾", "Fields ▾"))
        let defs: [(String, Bool, Int)] = [
            (L("分辨率与格式", "Resolution & Format"), displayFields.showResolutionFormat, 1),
            (L("文件大小与精确字节", "File Size & Exact Bytes"), displayFields.showFileSizeBytes, 2),
            (L("修改时间", "Date Modified"), displayFields.showModificationDate, 3),
            (L("所在目录路径", "Folder Path"), displayFields.showDirectoryPath, 4),
            (L("SHA-256 哈希（异步）", "SHA-256 Hash (Async)"), displayFields.showSHA256, 5),
            (L("底部红绿差异汇总条", "Bottom Diff Summary Bar"), displayFields.showBottomDiffStrip, 6)
        ]
        for (title, on, tag) in defs {
            let mi = NSMenuItem(title: title, action: #selector(toggleDisplayField(_:)), keyEquivalent: "")
            mi.target = self
            mi.tag = tag
            mi.state = on ? .on : .off
            fieldsPopup.menu?.addItem(mi)
        }
    }

    private func refreshShortcutLabels() {
        prevGroupBtn.title = L("◀ 上一组 [\(keymap.prevGroupKey.uppercased())]", "◀ Prev [\(keymap.prevGroupKey.uppercased())]")
        nextGroupBtn.title = L("下一组 [\(keymap.nextGroupKey.uppercased())] ▶", "Next [\(keymap.nextGroupKey.uppercased())] ▶")
        keepAllBtn.title = L("全部保留 [\(keymap.keepAllKey.uppercased())]", "Keep All [\(keymap.keepAllKey.uppercased())]")
        deepCompareBtn.title = L("深度对比 [\(keymap.deepCompareKey.uppercased())]", "Deep Compare [\(keymap.deepCompareKey.uppercased())]")
        shortcutHintLabel.stringValue = L("快捷键：[\(keymap.keepLeftKey.uppercased()) / ←] 保留第1张 · [\(keymap.keepRightKey.uppercased()) / →] 保留第2张 · [1–9] 多图直选并切下一组 · [\(keymap.prevGroupKey.uppercased()) / \(keymap.nextGroupKey.uppercased())] 切换上下组 · [\(keymap.keepAllKey.uppercased())] 全部保留 · [Space] 快速预览", "Shortcuts: [\(keymap.keepLeftKey.uppercased()) / ←] Keep #1 · [\(keymap.keepRightKey.uppercased()) / →] Keep #2 · [1–9] Pick & Next · [\(keymap.prevGroupKey.uppercased()) / \(keymap.nextGroupKey.uppercased())] Prev/Next · [\(keymap.keepAllKey.uppercased())] Keep All · [Space] Quick Look")
    }

    // MARK: - Group & Visible Items Helpers

    private func currentGroup() -> SmartDuplicateGroup? {
        guard currentGroupIndex >= 0, currentGroupIndex < groups.count else { return nil }
        return groups[currentGroupIndex]
    }

    private func visibleItemsForCurrentGroup() -> [DuplicateCandidateItem] {
        guard let g = currentGroup() else { return [] }
        let hidden = hiddenItemIDsByGroup[g.id] ?? []
        let vis = g.items.filter { !hidden.contains($0.id) }
        return vis.isEmpty ? g.items : vis
    }

    // MARK: - Render Multi-Tile Grid & Comparison Strip

    private func renderCurrentGroup() {
        for card in activeCards { card.removeFromSuperview() }
        activeCards.removeAll()
        for sub in gridContainer.subviews { sub.removeFromSuperview() }

        // 隐藏在列表视图背后时不构建多图网格、不解码高清大图，彻底消除隐形子视图撑爆窗口与无效 I/O
        if isHidden {
            cancelPendingLoads()
            return
        }

        guard let g = currentGroup(), !g.items.isEmpty else {
            emptyHintLabel.isHidden = false
            gridContainer.isHidden = true
            specBox.isHidden = true
            prevGroupBtn.isEnabled = false
            nextGroupBtn.isEnabled = false
            restoreHiddenBtn.isHidden = true
            keepAllBtn.isEnabled = false
            quickLookBtn.isEnabled = false
            deepCompareBtn.isEnabled = false
            groupHeaderLabel.stringValue = L("暂无可并排对比的重复分组", "No duplicate groups available for side-by-side review")
            cancelPendingLoads()
            return
        }

        emptyHintLabel.isHidden = true
        gridContainer.isHidden = false
        prevGroupBtn.isEnabled = currentGroupIndex > 0
        nextGroupBtn.isEnabled = currentGroupIndex + 1 < groups.count
        keepAllBtn.isEnabled = true
        quickLookBtn.isEnabled = true

        let hiddenSet = hiddenItemIDsByGroup[g.id] ?? []
        if !hiddenSet.isEmpty {
            restoreHiddenBtn.isHidden = false
            restoreHiddenBtn.title = L("恢复全部 (已暂隐 \(hiddenSet.count))", "Restore All (\(hiddenSet.count) hidden)")
        } else {
            restoreHiddenBtn.isHidden = true
        }

        let allVisible = visibleItemsForCurrentGroup()
        let displayItems = Array(allVisible.prefix(9))
        deepCompareBtn.isEnabled = displayItems.count >= 2
        if focusedVisibleIndex >= displayItems.count { focusedVisibleIndex = 0 }

        let pctStr = g.similarity >= 0.999 ? "100%" : String(format: "%.1f%%", g.similarity * 100.0)
        let reclaimStr = ByteCountFormatter.string(fromByteCount: g.reclaimableBytes, countStyle: .file)
        let extraNote = allVisible.count > 9 ? L("（显示前 9 / \(allVisible.count) 项）", " (showing 9 / \(allVisible.count))") : ""
        groupHeaderLabel.stringValue = L("第 \(currentGroupIndex + 1) / \(groups.count) 组 · \(g.items.count) 项 · 相似度 \(pctStr) · 可释放 \(reclaimStr)\(extraNote)", "Group \(currentGroupIndex + 1) / \(groups.count) · \(g.items.count) items · Similarity \(pctStr) · Reclaim \(reclaimStr)\(extraNote)")

        // 计算组内各维度优劣基准（用于卡片内红绿高亮）
        let maxPixels = displayItems.map { ($0.pixelWidth ?? 0) * ($0.pixelHeight ?? 0) }.max() ?? 0
        let minPixels = displayItems.map { ($0.pixelWidth ?? 0) * ($0.pixelHeight ?? 0) }.min() ?? 0
        let maxSize = displayItems.map(\.fileSize).max() ?? 0
        let minSize = displayItems.map(\.fileSize).min() ?? 0
        let newestDate = displayItems.compactMap(\.modificationDate).max()

        // 计算平铺网格行列数（2张=2×1, 3张=3×1, 4张=2×2, 5-6张=3×2, 7-9张=3×3）
        let count = displayItems.count
        let cols: Int = (count <= 2) ? max(1, count) : (count == 4 ? 2 : 3)
        let rows: Int = max(1, (count + cols - 1) / cols)
        let spacing: CGFloat = 8

        var rowViews: [NSView] = []
        for _ in 0..<rows {
            let rv = NSView()
            rv.translatesAutoresizingMaskIntoConstraints = false
            gridContainer.addSubview(rv)
            rowViews.append(rv)
        }
        // 等高行布局
        for r in 0..<rows {
            let rv = rowViews[r]
            NSLayoutConstraint.activate([
                rv.leadingAnchor.constraint(equalTo: gridContainer.leadingAnchor),
                rv.trailingAnchor.constraint(equalTo: gridContainer.trailingAnchor)
            ])
            if r == 0 {
                rv.topAnchor.constraint(equalTo: gridContainer.topAnchor).isActive = true
            } else {
                rv.topAnchor.constraint(equalTo: rowViews[r - 1].bottomAnchor, constant: spacing).isActive = true
                rv.heightAnchor.constraint(equalTo: rowViews[0].heightAnchor).isActive = true
            }
            if r == rows - 1 {
                rv.bottomAnchor.constraint(equalTo: gridContainer.bottomAnchor).isActive = true
            }
        }

        for (idx, item) in displayItems.enumerated() {
            let r = idx / cols
            let c = idx % cols
            let rowContainer = rowViews[r]
            let keyHint: String = {
                if idx == 0 { return "\(keymap.keepLeftKey.uppercased())" }
                if idx == 1 { return "\(keymap.keepRightKey.uppercased())" }
                return "\(idx + 1)"
            }()
            let card = TilePreviewCard(
                visibleIndex: idx,
                keyHint: keyHint,
                canHide: displayItems.count > 1
            )
            card.translatesAutoresizingMaskIntoConstraints = false
            rowContainer.addSubview(card)
            activeCards.append(card)

            // 同行等宽布局
            let rowItemCount = min(cols, count - r * cols)
            let widthMult = 1.0 / CGFloat(rowItemCount)
            let widthConst = -spacing * CGFloat(rowItemCount - 1) / CGFloat(rowItemCount)
            NSLayoutConstraint.activate([
                card.topAnchor.constraint(equalTo: rowContainer.topAnchor),
                card.bottomAnchor.constraint(equalTo: rowContainer.bottomAnchor),
                card.widthAnchor.constraint(equalTo: rowContainer.widthAnchor, multiplier: widthMult, constant: widthConst)
            ])
            if c == 0 {
                card.leadingAnchor.constraint(equalTo: rowContainer.leadingAnchor).isActive = true
            } else {
                let prevCard = activeCards[idx - 1]
                card.leadingAnchor.constraint(equalTo: prevCard.trailingAnchor, constant: spacing).isActive = true
            }

            card.nameLabel.stringValue = item.url.lastPathComponent
            card.nameLabel.toolTip = item.url.path
            card.applyStatus(isMarkedForDeletion: markedIDs.contains(item.id))
            card.setFocused(idx == focusedVisibleIndex)
            card.metaTextView.attributedStringValue = buildCardMetadataAttributedString(
                item: item,
                maxPixels: maxPixels,
                minPixels: minPixels,
                maxSize: maxSize,
                minSize: minSize,
                newestDate: newestDate,
                sha256: shaCache[item.id]
            )

            card.onClickImage = { [weak self] in
                guard let self else { return }
                self.setFocusedCard(idx)
                if self.displayFields.clickImageSelectsWinner {
                    self.selectWinnerAtVisibleIndex(idx)
                }
            }
            card.onDoubleClickImage = { [weak self] in
                guard let self else { return }
                self.setFocusedCard(idx)
                self.triggerQuickLook()
            }
            card.onSelectWinnerBtn = { [weak self] in
                self?.selectWinnerAtVisibleIndex(idx)
            }
            card.onHideCard = { [weak self] in
                guard let self, let curG = self.currentGroup() else { return }
                var set = self.hiddenItemIDsByGroup[curG.id] ?? []
                set.insert(item.id)
                self.hiddenItemIDsByGroup[curG.id] = set
                self.renderCurrentGroup()
            }
            card.onQuickLook = { [weak self] in
                guard let self else { return }
                self.setFocusedCard(idx)
                self.triggerQuickLook()
            }
            card.onOpen = { [weak self] in self?.onRequestOpen?(item.url) }
            card.onReveal = { [weak self] in self?.onRequestReveal?(item.url) }
        }

        // 底部红绿差异汇总条
        specBox.isHidden = !displayFields.showBottomDiffStrip || displayItems.count < 2
        specBoxHeightConstraint?.constant = specBox.isHidden ? 0 : 96
        if !specBox.isHidden {
            renderBottomDiffSummary(items: displayItems)
        }

        // 异步高清解码 + 可选异步 SHA-256 计算
        loadGeneration += 1
        for task in pendingLoadTasks { task.cancel() }
        pendingLoadTasks.removeAll()
        let gen = loadGeneration
        let needSHA = displayFields.showSHA256
        let maxPx = count <= 2 ? 1200 : 720

        for (idx, item) in displayItems.enumerated() {
            activeCards[idx].imageView.image = NSWorkspace.shared.icon(forFile: item.url.path)
            let url = item.url
            let itemID = item.id
            let isDir = item.isDirectory
            let task = Task.detached(priority: .userInitiated) {
                guard !Task.isCancelled else { return }
                let cgImg = await Self.decodeHighResCGImage(for: url, maxPixel: maxPx)
                guard !Task.isCancelled else { return }
                await MainActor.run { [weak self] in
                    guard let self, self.loadGeneration == gen, idx < self.activeCards.count else { return }
                    if let cgImg {
                        self.activeCards[idx].imageView.image = NSImage(cgImage: cgImg, size: NSSize(width: cgImg.width, height: cgImg.height))
                    }
                }
                guard !Task.isCancelled else { return }
                if needSHA && !isDir && !CloudGuard.isDatalessOrSymlinkTargetDataless(url) {
                    let existing = await MainActor.run { [weak self] in self?.shaCache[itemID] }
                    if existing == nil, let sha = try? HashEngine.sha256Stream(url: url, isCancelled: { Task.isCancelled }) {
                        guard !Task.isCancelled else { return }
                        await MainActor.run { [weak self] in
                            guard let self else { return }
                            if self.shaCache.count >= Self.maxSHACacheEntries {
                                self.shaCache.removeAll(keepingCapacity: true)
                            }
                            self.shaCache[itemID] = sha
                            guard self.loadGeneration == gen, idx < self.activeCards.count else { return }
                            self.activeCards[idx].metaTextView.attributedStringValue = self.buildCardMetadataAttributedString(
                                item: item,
                                maxPixels: maxPixels,
                                minPixels: minPixels,
                                maxSize: maxSize,
                                minSize: minSize,
                                newestDate: newestDate,
                                sha256: sha
                            )
                            if !self.specBox.isHidden {
                                self.renderBottomDiffSummary(items: displayItems)
                            }
                        }
                    }
                }
            }
            pendingLoadTasks.append(task)
        }
    }

    private func setFocusedCard(_ idx: Int) {
        focusedVisibleIndex = idx
        for (i, card) in activeCards.enumerated() {
            card.setFocused(i == idx)
        }
    }

    private func refreshCardStatusBadges() {
        let vis = Array(visibleItemsForCurrentGroup().prefix(9))
        for (idx, item) in vis.enumerated() where idx < activeCards.count {
            activeCards[idx].applyStatus(isMarkedForDeletion: markedIDs.contains(item.id))
        }
    }

    private func buildCardMetadataAttributedString(
        item: DuplicateCandidateItem,
        maxPixels: Int,
        minPixels: Int,
        maxSize: Int64,
        minSize: Int64,
        newestDate: Date?,
        sha256: String?
    ) -> NSAttributedString {
        let result = NSMutableAttributedString()
        let baseFont = NSFont.monospacedDigitSystemFont(ofSize: 11, weight: .regular)
        let boldFont = NSFont.monospacedDigitSystemFont(ofSize: 11, weight: .semibold)

        func appendLine(_ text: String, color: NSColor = .secondaryLabelColor, bold: Bool = false) {
            if result.length > 0 { result.append(NSAttributedString(string: "\n")) }
            result.append(NSAttributedString(string: text, attributes: [
                .font: bold ? boldFont : baseFont,
                .foregroundColor: color
            ]))
        }

        if let sim = item.similarityToMaster {
            let simText: String
            let simColor: NSColor
            if let masterID = currentGroup()?.items.first?.id, item.id == masterID {
                simText = L("组内主项 · 基准 100%", "Group Master · 100% Baseline")
                simColor = .systemGreen
            } else if sim >= 0.9995 {
                simText = L("精准相似度：100%（完全一致）", "Similarity: 100% (Identical)")
                simColor = .systemGreen
            } else {
                simText = String(format: L("精准相似度：%.1f%%", "Similarity: %.1f%%"), sim * 100.0)
                simColor = .controlAccentColor
            }
            appendLine(simText, color: simColor, bold: true)
        }

        if displayFields.showResolutionFormat {
            let ext = item.url.pathExtension.uppercased()
            let px = (item.pixelWidth ?? 0) * (item.pixelHeight ?? 0)
            if let w = item.pixelWidth, let h = item.pixelHeight, w > 0, h > 0 {
                let tag: String
                let color: NSColor
                if maxPixels > minPixels {
                    if px == maxPixels {
                        tag = L("  [高分辨率 · 优]", "  [Higher Res]")
                        color = .systemGreen
                    } else if px == minPixels {
                        tag = L("  [低分辨率 · 劣]", "  [Lower Res]")
                        color = .systemRed
                    } else {
                        tag = ""
                        color = .labelColor
                    }
                } else {
                    tag = ""
                    color = .labelColor
                }
                appendLine("\(ext) · \(w) × \(h)\(tag)", color: color, bold: !tag.isEmpty)
            } else if !item.mediaBadgeText.isEmpty {
                appendLine(item.mediaBadgeText, color: .labelColor)
            }
        }

        if displayFields.showFileSizeBytes {
            let sizeStr = ByteCountFormatter.string(fromByteCount: item.fileSize, countStyle: .file)
            let bytesStr = "(\(item.fileSize) B)"
            if maxSize > minSize {
                if item.fileSize == maxSize {
                    let delta = ByteCountFormatter.string(fromByteCount: maxSize - minSize, countStyle: .file)
                    appendLine(L("大小：\(sizeStr) \(bytesStr)  [较大 +\(delta)]", "Size: \(sizeStr) \(bytesStr)  [Larger +\(delta)]"), color: .systemGreen, bold: true)
                } else if item.fileSize == minSize {
                    appendLine(L("大小：\(sizeStr) \(bytesStr)  [较小]", "Size: \(sizeStr) \(bytesStr)  [Smaller]"), color: .systemOrange, bold: false)
                } else {
                    appendLine(L("大小：\(sizeStr) \(bytesStr)", "Size: \(sizeStr) \(bytesStr)"))
                }
            } else {
                appendLine(L("大小：\(sizeStr) \(bytesStr)", "Size: \(sizeStr) \(bytesStr)"))
            }
        }

        if displayFields.showModificationDate {
            let dStr = item.modificationDate.map { dateFormatter.string(from: $0) } ?? L("未知", "Unknown")
            if let d = item.modificationDate, let newest = newestDate, abs(newest.timeIntervalSince(d)) < 1.0 {
                appendLine(L("修改：\(dStr)  [较新]", "Modified: \(dStr)  [Newer]"), color: .systemGreen, bold: true)
            } else {
                appendLine(L("修改：\(dStr)", "Modified: \(dStr)"))
            }
        }

        if displayFields.showDirectoryPath {
            let dir = (item.url.deletingLastPathComponent().path as NSString).abbreviatingWithTildeInPath
            appendLine(L("位置：\(dir)", "Path: \(dir)"))
        }

        if displayFields.showSHA256 && !item.isDirectory {
            if let sha = sha256 {
                appendLine("SHA-256：\(sha.prefix(16))…", color: .tertiaryLabelColor)
            } else {
                appendLine(L("SHA-256：计算中…", "SHA-256: Computing…"), color: .tertiaryLabelColor)
            }
        }

        return result
    }

    private func renderBottomDiffSummary(items: [DuplicateCandidateItem]) {
        for v in specRowsStack.arrangedSubviews {
            specRowsStack.removeArrangedSubview(v)
            v.removeFromSuperview()
        }
        guard items.count >= 2 else { return }
        if items.count > 2 {
            let indexedPx = items.enumerated().compactMap { (i, it) -> (Int, Int, Int, Int)? in
                guard let w = it.pixelWidth, let h = it.pixelHeight, w > 0, h > 0 else { return nil }
                return (i, w * h, w, h)
            }
            if let best = indexedPx.max(by: { $0.1 < $1.1 }), let worst = indexedPx.min(by: { $0.1 < $1.1 }) {
                if best.1 == worst.1 {
                    specRowsStack.addArrangedSubview(makeDiffSummaryLine(L("• 全局分辨率一致（共 \(items.count) 张）：均为 \(best.2) × \(best.3)", "• Same resolution across all \(items.count): \(best.2) × \(best.3)"), color: .secondaryLabelColor))
                } else {
                    specRowsStack.addArrangedSubview(makeDiffSummaryLine(L("• 全局清晰度（共 \(items.count) 张）：第 \(best.0 + 1) 张最高（\(best.2)×\(best.3)），高于第 \(worst.0 + 1) 张（\(worst.2)×\(worst.3)）", "• Resolution (\(items.count) items): #\(best.0 + 1) highest (\(best.2)×\(best.3)) vs #\(worst.0 + 1) (\(worst.2)×\(worst.3))"), color: .systemGreen))
                }
            }
            if let maxIt = items.enumerated().max(by: { $0.element.fileSize < $1.element.fileSize }),
               let minIt = items.enumerated().min(by: { $0.element.fileSize < $1.element.fileSize }) {
                if maxIt.element.fileSize == minIt.element.fileSize {
                    let s = ByteCountFormatter.string(fromByteCount: maxIt.element.fileSize, countStyle: .file)
                    specRowsStack.addArrangedSubview(makeDiffSummaryLine(L("• 全局体积一致：均为 \(s) (\(maxIt.element.fileSize) B)", "• Identical size: \(s) (\(maxIt.element.fileSize) B)"), color: .secondaryLabelColor))
                } else {
                    let diff = maxIt.element.fileSize - minIt.element.fileSize
                    let diffStr = ByteCountFormatter.string(fromByteCount: diff, countStyle: .file)
                    specRowsStack.addArrangedSubview(makeDiffSummaryLine(L("• 全局体积：第 \(maxIt.offset + 1) 张最大，比第 \(minIt.offset + 1) 张多 \(diffStr) (\(diff) B)", "• Size: #\(maxIt.offset + 1) largest (+\(diffStr) / \(diff) B over #\(minIt.offset + 1))"), color: .systemOrange))
                }
            }
            let exts = Set(items.map { $0.url.pathExtension.uppercased() }.filter { !$0.isEmpty })
            let shas = items.compactMap { shaCache[$0.id] }
            var thirdParts: [String] = []
            if exts.count > 1 { thirdParts.append(L("包含格式：\(exts.sorted().joined(separator: " / "))", "Formats: \(exts.sorted().joined(separator: " / "))")) }
            if shas.count == items.count {
                thirdParts.append(Set(shas).count == 1 ? L("SHA-256：✓ 全组逐字节一致", "SHA-256: ✓ All Byte-Identical") : L("SHA-256：≠ 含不同内容", "SHA-256: ≠ Different Content"))
            }
            if !thirdParts.isEmpty {
                let line = "• " + thirdParts.joined(separator: "  ｜  ")
                specRowsStack.addArrangedSubview(makeDiffSummaryLine(line, color: line.contains(L("全组逐字节一致", "All Byte-Identical")) ? .systemGreen : .secondaryLabelColor))
            }
            return
        }

        let a = items[0]
        let b = items[1]

        // 1. 像素与体积摘要
        let pxA = (a.pixelWidth ?? 0) * (a.pixelHeight ?? 0)
        let pxB = (b.pixelWidth ?? 0) * (b.pixelHeight ?? 0)
        if pxA > 0 && pxB > 0 {
            if pxA == pxB {
                specRowsStack.addArrangedSubview(makeDiffSummaryLine(L("• 分辨率一致：均为 \(a.pixelWidth!) × \(a.pixelHeight!)", "• Same resolution: \(a.pixelWidth!) × \(a.pixelHeight!)"), color: .secondaryLabelColor))
            } else {
                let win = pxA > pxB ? L("第 1 张（\(a.pixelWidth!)×\(a.pixelHeight!)）", "#1 (\(a.pixelWidth!)×\(a.pixelHeight!))") : L("第 2 张（\(b.pixelWidth!)×\(b.pixelHeight!)）", "#2 (\(b.pixelWidth!)×\(b.pixelHeight!))")
                let lose = pxA > pxB ? L("第 2 张（\(b.pixelWidth!)×\(b.pixelHeight!)）", "#2 (\(b.pixelWidth!)×\(b.pixelHeight!))") : L("第 1 张（\(a.pixelWidth!)×\(a.pixelHeight!)）", "#1 (\(a.pixelWidth!)×\(a.pixelHeight!))")
                specRowsStack.addArrangedSubview(makeDiffSummaryLine(L("• 分辨率差异：\(win) 清晰度更高，优于 \(lose)", "• Resolution: \(win) is sharper than \(lose)"), color: .systemGreen))
            }
        }

        if a.fileSize == b.fileSize {
            specRowsStack.addArrangedSubview(makeDiffSummaryLine(L("• 体积完全一致：\(ByteCountFormatter.string(fromByteCount: a.fileSize, countStyle: .file)) (\(a.fileSize) B)", "• Identical size: \(ByteCountFormatter.string(fromByteCount: a.fileSize, countStyle: .file)) (\(a.fileSize) B)"), color: .secondaryLabelColor))
        } else {
            let diffStr = ByteCountFormatter.string(fromByteCount: abs(a.fileSize - b.fileSize), countStyle: .file)
            let bigger = a.fileSize > b.fileSize ? L("第 1 张", "#1") : L("第 2 张", "#2")
            specRowsStack.addArrangedSubview(makeDiffSummaryLine(L("• 体积差异：\(bigger) 更大（多 \(diffStr) / \(abs(a.fileSize - b.fileSize)) B）", "• Size diff: \(bigger) is larger (+\(diffStr) / \(abs(a.fileSize - b.fileSize)) B)"), color: .systemOrange))
        }

        // 3. 格式 / 修改时间 / SHA-256
        let extA = a.url.pathExtension.uppercased()
        let extB = b.url.pathExtension.uppercased()
        var thirdParts: [String] = []
        if extA != extB { thirdParts.append(L("格式：#1 \(extA) vs #2 \(extB)", "Format: #1 \(extA) vs #2 \(extB)")) }
        if let da = a.modificationDate, let db = b.modificationDate, abs(da.timeIntervalSince(db)) >= 60 {
            let newer = da > db ? L("第 1 张较新", "#1 is newer") : L("第 2 张较新", "#2 is newer")
            thirdParts.append(L("时间：\(newer)", "Date: \(newer)"))
        }
        if let shaA = shaCache[a.id], let shaB = shaCache[b.id] {
            if shaA == shaB {
                thirdParts.append(L("SHA-256：✓ 逐字节完全一致", "SHA-256: ✓ Byte-Identical"))
            } else {
                thirdParts.append(L("SHA-256：≠ 内容不同", "SHA-256: ≠ Different Content"))
            }
        }
        if !thirdParts.isEmpty {
            let line = "• " + thirdParts.joined(separator: "  ｜  ")
            let isIdentical = line.contains(L("逐字节完全一致", "Byte-Identical"))
            specRowsStack.addArrangedSubview(makeDiffSummaryLine(line, color: isIdentical ? .systemGreen : .secondaryLabelColor))
        }
    }

    private func makeDiffSummaryLine(_ text: String, color: NSColor) -> NSTextField {
        let tf = NSTextField(labelWithString: text)
        tf.font = .monospacedDigitSystemFont(ofSize: 11.5, weight: color == .secondaryLabelColor ? .regular : .semibold)
        tf.textColor = color
        tf.lineBreakMode = .byTruncatingMiddle
        tf.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        return tf
    }

    nonisolated private static func decodeHighResCGImage(for url: URL, maxPixel: Int) async -> CGImage? {
        guard !CloudGuard.isDatalessOrSymlinkTargetDataless(url) else { return nil }
        let ext = url.pathExtension.lowercased()
        let videoExts: Set<String> = ["mp4", "mov", "m4v", "mkv", "avi", "webm", "ts", "m2ts"]
        if videoExts.contains(ext) {
            let asset = AVURLAsset(url: url)
            let gen = AVAssetImageGenerator(asset: asset)
            gen.appliesPreferredTrackTransform = true
            gen.maximumSize = CGSize(width: maxPixel, height: maxPixel)
            return try? await gen.image(at: CMTime(seconds: 0.5, preferredTimescale: 600)).image
        }
        guard let src = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }
        let opts: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixel
        ]
        return CGImageSourceCreateThumbnailAtIndex(src, 0, opts as CFDictionary)
    }

    // MARK: - Actions

    @objc private func prevGroupAction() { navigateGroup(delta: -1) }
    @objc private func nextGroupAction() { navigateGroup(delta: 1) }

    @objc private func restoreHiddenAction() {
        guard let g = currentGroup() else { return }
        hiddenItemIDsByGroup.removeValue(forKey: g.id)
        renderCurrentGroup()
    }

    @objc private func toggleDisplayField(_ sender: NSMenuItem) {
        switch sender.tag {
        case 1: displayFields.showResolutionFormat.toggle()
        case 2: displayFields.showFileSizeBytes.toggle()
        case 3: displayFields.showModificationDate.toggle()
        case 4: displayFields.showDirectoryPath.toggle()
        case 5: displayFields.showSHA256.toggle()
        case 6: displayFields.showBottomDiffStrip.toggle()
        default: break
        }
        displayFields.save()
        rebuildFieldsMenu()
        renderCurrentGroup()
    }

    @objc private func actionModeChanged() {
        let idx = actionModePopup.indexOfSelectedItem
        actionMode = DuplicateReviewActionMode(rawValue: idx) ?? .markOnly
    }

    @objc private func clickSelectToggleChanged() {
        displayFields.clickImageSelectsWinner = (clickSelectCheck.state == .on)
        displayFields.save()
    }

    @objc private func keepAllAction() { triggerKeepAll() }
    @objc private func quickLookAction() { triggerQuickLook() }
    @objc private func deepCompareAction() { triggerDeepCompare() }

    @objc private func editKeymapAction() {
        let alert = NSAlert()
        alert.messageText = L("自定义并排对比快捷键", "Customize Side-by-Side Shortcuts")
        alert.informativeText = L("输入单个字母、数字或符号键（例如 1 / 2 / , / . / a / d）。方向键 ↑↓←→ 与数字键 1–9 始终可用。", "Enter a single key (e.g. 1 / 2 / , / . / a / d). Arrow keys and 1–9 are always available.")

        let container = NSView(frame: NSRect(x: 0, y: 0, width: 320, height: 176))
        let rows: [(String, String)] = [
            (L("保留第 1 张（左侧）并切下一组：", "Keep #1 (Left) & Next Group:"), keymap.keepLeftKey),
            (L("保留第 2 张（右侧）并切下一组：", "Keep #2 (Right) & Next Group:"), keymap.keepRightKey),
            (L("切换上一组：", "Previous Group:"), keymap.prevGroupKey),
            (L("切换下一组：", "Next Group:"), keymap.nextGroupKey),
            (L("本组全部保留并切下一组：", "Keep All & Next Group:"), keymap.keepAllKey),
            (L("打开深度对比弹窗：", "Open Deep Compare:"), keymap.deepCompareKey)
        ]
        var fields: [NSTextField] = []
        for (i, (label, val)) in rows.enumerated() {
            let y = CGFloat(rows.count - 1 - i) * 28 + 4
            let lbl = NSTextField(labelWithString: label)
            lbl.frame = NSRect(x: 0, y: y + 3, width: 225, height: 18)
            lbl.font = .systemFont(ofSize: 12)
            container.addSubview(lbl)

            let tf = NSTextField(string: val)
            tf.frame = NSRect(x: 235, y: y, width: 70, height: 22)
            tf.alignment = .center
            tf.font = .monospacedSystemFont(ofSize: 12, weight: .semibold)
            container.addSubview(tf)
            fields.append(tf)
        }
        alert.accessoryView = container
        alert.addButton(withTitle: L("保存快捷键", "Save Shortcuts"))
        alert.addButton(withTitle: L("恢复默认", "Reset Defaults"))
        alert.addButton(withTitle: L("取消", "Cancel"))

        let resp = alert.runModal()
        if resp == .alertFirstButtonReturn {
            let rawKeys = fields.map { DuplicateReviewKeymap.normalizeKey($0.stringValue) }
            let resolved = [
                rawKeys[0].isEmpty ? keymap.keepLeftKey : rawKeys[0],
                rawKeys[1].isEmpty ? keymap.keepRightKey : rawKeys[1],
                rawKeys[2].isEmpty ? keymap.prevGroupKey : rawKeys[2],
                rawKeys[3].isEmpty ? keymap.nextGroupKey : rawKeys[3],
                rawKeys[4].isEmpty ? keymap.keepAllKey : rawKeys[4],
                rawKeys[5].isEmpty ? keymap.deepCompareKey : rawKeys[5]
            ]
            if resolved.contains(" ") {
                let err = NSAlert()
                err.alertStyle = .warning
                err.messageText = L("快捷键无效", "Invalid Shortcut")
                err.informativeText = L("空格键已保留用于原生 QuickLook 预览，请改用其他按键。", "Space is reserved for Quick Look preview; please choose another key.")
                err.runModal()
                return
            }
            if Set(resolved).count < resolved.count {
                let err = NSAlert()
                err.alertStyle = .warning
                err.messageText = L("快捷键存在重复冲突", "Duplicate Shortcut Conflict")
                err.informativeText = L("6 项功能的快捷键必须互不相同，请检查后重新保存。", "All 6 shortcuts must be unique. Please check and save again.")
                err.runModal()
                return
            }
            keymap.keepLeftKey = resolved[0]
            keymap.keepRightKey = resolved[1]
            keymap.prevGroupKey = resolved[2]
            keymap.nextGroupKey = resolved[3]
            keymap.keepAllKey = resolved[4]
            keymap.deepCompareKey = resolved[5]
            keymap.save()
            refreshShortcutLabels()
            renderCurrentGroup()
        } else if resp == .alertSecondButtonReturn {
            keymap = DuplicateReviewKeymap()
            keymap.save()
            refreshShortcutLabels()
            renderCurrentGroup()
        }
    }
}

// MARK: - Multi-Tile Preview Card

@MainActor
private final class TilePreviewCard: NSView {
    let visibleIndex: Int
    let imageStageBox = NSView()
    let imageView = AspectFitImageView()
    let nameLabel = NSTextField(labelWithString: "")
    let metaTextView = NSTextField(wrappingLabelWithString: "")

    private let keyPill = NSTextField(labelWithString: "")
    private let statusBadge = NSTextField(labelWithString: "")
    private let hideBtn = NSButton(title: L("暂隐", "Hide"), target: nil, action: nil)
    private let keepThisBtn = NSButton(title: L("选为保留", "Keep"), target: nil, action: nil)
    private let quickLookBtn = NSButton(title: L("预览", "Preview"), target: nil, action: nil)
    private let openBtn = NSButton(title: L("打开", "Open"), target: nil, action: nil)
    private let revealBtn = NSButton(title: L("定位", "Reveal"), target: nil, action: nil)

    var onClickImage: (() -> Void)?
    var onDoubleClickImage: (() -> Void)?
    var onSelectWinnerBtn: (() -> Void)?
    var onHideCard: (() -> Void)?
    var onQuickLook: (() -> Void)?
    var onOpen: (() -> Void)?
    var onReveal: (() -> Void)?

    private var isMarkedForDeletion: Bool = false
    private var isFocusedCard: Bool = false

    init(visibleIndex: Int, keyHint: String, canHide: Bool) {
        self.visibleIndex = visibleIndex
        super.init(frame: .zero)
        wantsLayer = true
        clipsToBounds = true
        layer?.cornerRadius = 10
        layer?.borderWidth = 1.5
        layer?.backgroundColor = NSColor.labelColor.withAlphaComponent(0.045).cgColor

        keyPill.stringValue = " [\(keyHint)] #\(visibleIndex + 1) "
        keyPill.font = .monospacedSystemFont(ofSize: 11, weight: .bold)
        keyPill.textColor = .labelColor
        keyPill.wantsLayer = true
        keyPill.layer?.cornerRadius = 5
        keyPill.layer?.backgroundColor = NSColor.labelColor.withAlphaComponent(0.08).cgColor
        keyPill.translatesAutoresizingMaskIntoConstraints = false
        addSubview(keyPill)

        statusBadge.font = .systemFont(ofSize: 11, weight: .bold)
        statusBadge.alignment = .center
        statusBadge.wantsLayer = true
        statusBadge.layer?.cornerRadius = 5
        statusBadge.translatesAutoresizingMaskIntoConstraints = false
        addSubview(statusBadge)

        hideBtn.bezelStyle = .rounded
        hideBtn.controlSize = .mini
        hideBtn.toolTip = L("暂时隐藏此张卡片，放大对比其余几张", "Temporarily hide this card to compare the remaining items larger")
        hideBtn.isHidden = !canHide
        hideBtn.target = self
        hideBtn.action = #selector(hideAct)
        hideBtn.translatesAutoresizingMaskIntoConstraints = false
        addSubview(hideBtn)

        imageStageBox.wantsLayer = true
        imageStageBox.clipsToBounds = true
        imageStageBox.layer?.cornerRadius = 6
        imageStageBox.layer?.backgroundColor = NSColor.labelColor.withAlphaComponent(0.03).cgColor
        imageStageBox.translatesAutoresizingMaskIntoConstraints = false
        addSubview(imageStageBox)

        imageView.translatesAutoresizingMaskIntoConstraints = false
        imageStageBox.addSubview(imageView)

        nameLabel.font = .systemFont(ofSize: 12, weight: .semibold)
        nameLabel.lineBreakMode = .byTruncatingMiddle
        nameLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        nameLabel.translatesAutoresizingMaskIntoConstraints = false
        addSubview(nameLabel)

        metaTextView.font = .monospacedDigitSystemFont(ofSize: 11, weight: .regular)
        metaTextView.textColor = .secondaryLabelColor
        metaTextView.isSelectable = true
        metaTextView.maximumNumberOfLines = 6
        metaTextView.lineBreakMode = .byTruncatingTail
        metaTextView.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        metaTextView.setContentCompressionResistancePriority(.defaultLow, for: .vertical)
        metaTextView.translatesAutoresizingMaskIntoConstraints = false
        addSubview(metaTextView)

        keepThisBtn.bezelStyle = .rounded
        keepThisBtn.controlSize = .mini
        keepThisBtn.bezelColor = .systemGreen
        keepThisBtn.target = self
        keepThisBtn.action = #selector(keepAct)
        keepThisBtn.translatesAutoresizingMaskIntoConstraints = false
        addSubview(keepThisBtn)

        for (btn, act) in [(quickLookBtn, #selector(qlAct)), (openBtn, #selector(openAct)), (revealBtn, #selector(revealAct))] {
            btn.bezelStyle = .rounded
            btn.controlSize = .mini
            btn.target = self
            btn.action = act
            btn.translatesAutoresizingMaskIntoConstraints = false
            addSubview(btn)
        }

        let stageMinH = imageStageBox.heightAnchor.constraint(greaterThanOrEqualToConstant: 72)
        stageMinH.priority = .defaultHigh

        NSLayoutConstraint.activate([
            keyPill.topAnchor.constraint(equalTo: topAnchor, constant: 7),
            keyPill.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 8),

            hideBtn.centerYAnchor.constraint(equalTo: keyPill.centerYAnchor),
            hideBtn.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -8),

            statusBadge.centerYAnchor.constraint(equalTo: keyPill.centerYAnchor),
            statusBadge.trailingAnchor.constraint(equalTo: canHide ? hideBtn.leadingAnchor : trailingAnchor, constant: -6),
            statusBadge.widthAnchor.constraint(greaterThanOrEqualToConstant: 66),

            imageStageBox.topAnchor.constraint(equalTo: keyPill.bottomAnchor, constant: 6),
            imageStageBox.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 8),
            imageStageBox.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -8),
            imageStageBox.bottomAnchor.constraint(equalTo: nameLabel.topAnchor, constant: -6),
            stageMinH,

            imageView.topAnchor.constraint(equalTo: imageStageBox.topAnchor, constant: 4),
            imageView.leadingAnchor.constraint(equalTo: imageStageBox.leadingAnchor, constant: 4),
            imageView.trailingAnchor.constraint(equalTo: imageStageBox.trailingAnchor, constant: -4),
            imageView.bottomAnchor.constraint(equalTo: imageStageBox.bottomAnchor, constant: -4),

            nameLabel.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 8),
            nameLabel.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -8),
            nameLabel.bottomAnchor.constraint(equalTo: metaTextView.topAnchor, constant: -3),

            metaTextView.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 8),
            metaTextView.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -8),
            metaTextView.bottomAnchor.constraint(equalTo: keepThisBtn.topAnchor, constant: -6),

            keepThisBtn.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 8),
            keepThisBtn.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -7),

            revealBtn.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -8),
            revealBtn.centerYAnchor.constraint(equalTo: keepThisBtn.centerYAnchor),

            openBtn.trailingAnchor.constraint(equalTo: revealBtn.leadingAnchor, constant: -4),
            openBtn.centerYAnchor.constraint(equalTo: keepThisBtn.centerYAnchor),

            quickLookBtn.trailingAnchor.constraint(equalTo: openBtn.leadingAnchor, constant: -4),
            quickLookBtn.centerYAnchor.constraint(equalTo: keepThisBtn.centerYAnchor)
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    func applyStatus(isMarkedForDeletion: Bool) {
        self.isMarkedForDeletion = isMarkedForDeletion
        updateVisualBorder()
    }

    func setFocused(_ focused: Bool) {
        self.isFocusedCard = focused
        updateVisualBorder()
    }

    private func updateVisualBorder() {
        if isMarkedForDeletion {
            statusBadge.stringValue = L(" 🗑 待清理 ", " 🗑 Marked ")
            statusBadge.textColor = .systemRed
            statusBadge.layer?.backgroundColor = NSColor.systemRed.withAlphaComponent(0.15).cgColor
            layer?.borderColor = NSColor.systemRed.withAlphaComponent(isFocusedCard ? 0.95 : 0.55).cgColor
        } else {
            statusBadge.stringValue = L(" ★ 保留 ", " ★ Keep ")
            statusBadge.textColor = .systemGreen
            statusBadge.layer?.backgroundColor = NSColor.systemGreen.withAlphaComponent(0.16).cgColor
            layer?.borderColor = NSColor.systemGreen.withAlphaComponent(isFocusedCard ? 0.95 : 0.55).cgColor
        }
        layer?.borderWidth = isFocusedCard ? 2.5 : 1.5
    }

    private var pendingSingleClickWorkItem: DispatchWorkItem?

    override func mouseDown(with event: NSEvent) {
        if event.clickCount >= 2 {
            pendingSingleClickWorkItem?.cancel()
            pendingSingleClickWorkItem = nil
            onDoubleClickImage?()
        } else if event.clickCount == 1 {
            pendingSingleClickWorkItem?.cancel()
            let work = DispatchWorkItem { [weak self] in
                self?.onClickImage?()
            }
            pendingSingleClickWorkItem = work
            DispatchQueue.main.asyncAfter(deadline: .now() + NSEvent.doubleClickInterval, execute: work)
        }
    }

    @objc private func hideAct() { onHideCard?() }
    @objc private func keepAct() { onSelectWinnerBtn?() }
    @objc private func qlAct() { onQuickLook?() }
    @objc private func openAct() { onOpen?() }
    @objc private func revealAct() { onReveal?() }
}
