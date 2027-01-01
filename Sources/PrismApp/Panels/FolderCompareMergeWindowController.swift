import AppKit
import PrismCore

/// 主动双目录左右分栏可视化对比与属性保留合并工作室
/// - 支持主动对比任意两个文件夹（允许不同名）或从被动合并弹窗一键展开
/// - 顶部独立展示左右目录元数据（创建时间含「更早 ★」、修改时间含「更新 ★」、项数/体积、彩色标签），自由指定本体方向、最终目录名、创建/修改时间与标签/评分/壁纸规则保留策略
/// - 中部左右分栏同步差异表，支持一键批量策略 + 任意单行点击覆盖决策 + Space 触发双文件对比预览
/// - 底部实时人话版执行后果透明预览条 + 安全异步执行与可取消进度汇报
@MainActor
public final class FolderCompareMergeWindowController: NSWindowController, NSWindowDelegate, NSTableViewDataSource, NSTableViewDelegate {

    private enum FilterKind: Int {
        case all = 0
        case diffsOnly = 1
        case leftOnly = 2
        case rightOnly = 3
        case conflicts = 4
        case identical = 5
    }

    private final class AtomicCancelFlag: @unchecked Sendable {
        private let lock = NSLock()
        private var cancelled = false
        func cancel() { lock.lock(); cancelled = true; lock.unlock() }
        var isCancelled: Bool { lock.lock(); defer { lock.unlock() }; return cancelled }
    }

    private final class CompareKeyTableView: NSTableView {
        var onSpaceKey: (() -> Void)?
        override func keyDown(with event: NSEvent) {
            if event.keyCode == 49 { // Space
                onSpaceKey?()
                return
            }
            super.keyDown(with: event)
        }
    }

    private let leftURL: URL
    private let rightURL: URL
    private let onComplete: (URL) -> Void
    private let onCancel: (() -> Void)?

    private var plan: FolderComparePlan?
    private var filteredItems: [FolderDiffItem] = []
    private var hostOptions = FolderMergeHostOptions()
    private var customHostURL: URL?
    private var moveMode: Bool
    private var currentPreset: FolderComparePreset = .smartMerge
    private var currentFilter: FilterKind = .all
    private var activeCancelFlag: AtomicCancelFlag?
    private var didCompleteMerge = false
    private var scanGeneration: Int = 0
    private var isExecutingMerge = false

    // 顶部元数据卡片
    private let leftCardTitle = NSTextField(labelWithString: "")
    private let leftCardDetail = NSTextField(labelWithString: "")
    private let rightCardTitle = NSTextField(labelWithString: "")
    private let rightCardDetail = NSTextField(labelWithString: "")

    // 本体与属性策略控件
    private let hostSidePopup = NSPopUpButton()
    private let namePolicyPopup = NSPopUpButton()
    private let customNameField = NSTextField()
    private let creationDatePopup = NSPopUpButton()
    private let modDatePopup = NSPopUpButton()
    private let preserveTagsCheck = NSButton(checkboxWithTitle: "", target: nil, action: nil)
    private let preserveRatingsCheck = NSButton(checkboxWithTitle: "", target: nil, action: nil)
    private let preserveWallpaperCheck = NSButton(checkboxWithTitle: "", target: nil, action: nil)

    // 一键策略与模式栏
    private let presetSegment = NSSegmentedControl(labels: ["", "", "", "", ""], trackingMode: .selectOne, target: nil, action: nil)
    private let modeSegment = NSSegmentedControl(labels: ["", ""], trackingMode: .selectOne, target: nil, action: nil)
    private let trashConflictsCheck = NSButton(checkboxWithTitle: "", target: nil, action: nil)

    // 过滤与忽略系统垃圾提示
    private let filterSegment = NSSegmentedControl(labels: ["", "", "", "", "", ""], trackingMode: .selectOne, target: nil, action: nil)
    private let ignoredHintLabel = NSTextField(labelWithString: "")

    // 左右分栏同步对比表
    private let tableView = CompareKeyTableView()
    private let scrollView = NSScrollView()

    // 底部透明后果预览 + 执行控制
    private let consequenceLabel = NSTextField(wrappingLabelWithString: "")
    private let progressBar = NSProgressIndicator()
    private let previewConflictBtn = NSButton(title: "", target: nil, action: nil)
    private let cancelBtn = NSButton(title: "", target: nil, action: nil)
    private let executeBtn = NSButton(title: "", target: nil, action: nil)

    private lazy var dateFormatter: DateFormatter = {
        let df = DateFormatter()
        df.dateFormat = "yyyy-MM-dd HH:mm"
        return df
    }()

    public init(
        left: URL,
        right: URL,
        moveMode: Bool = true,
        onComplete: @escaping (URL) -> Void,
        onCancel: (() -> Void)? = nil
    ) {
        self.leftURL = left
        self.rightURL = right
        self.moveMode = moveMode
        self.onComplete = onComplete
        self.onCancel = onCancel

        let win = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 1040, height: 700),
            styleMask: [.titled, .closable, .miniaturizable, .resizable],
            backing: .buffered,
            defer: false
        )
        win.minSize = NSSize(width: 880, height: 580)
        win.isReleasedWhenClosed = false
        super.init(window: win)
        win.delegate = self

        setupUI()
        applyLocalizedStrings()
        startInitialScan()

        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleLanguageChanged),
            name: LocalizationManager.didChangeNotification,
            object: nil
        )
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    deinit {
        NotificationCenter.default.removeObserver(self)
    }

    public func windowWillClose(_ notification: Notification) {
        activeCancelFlag?.cancel()
        if !didCompleteMerge {
            onCancel?()
        }
    }

    @objc private func handleLanguageChanged() {
        applyLocalizedStrings()
        refreshMetadataCards()
        refreshFilterLabels()
        tableView.reloadData()
        updateConsequenceBanner()
    }

    // MARK: - UI Setup
    private func setupUI() {
        guard let content = window?.contentView else { return }

        // 1. 顶部左右元数据对比卡片
        let cardsRow = NSStackView()
        cardsRow.orientation = .horizontal
        cardsRow.distribution = .fillEqually
        cardsRow.spacing = 12
        cardsRow.translatesAutoresizingMaskIntoConstraints = false

        let leftCard = makeMetaCard(titleField: leftCardTitle, detailField: leftCardDetail, accent: .systemBlue)
        let rightCard = makeMetaCard(titleField: rightCardTitle, detailField: rightCardDetail, accent: .systemGreen)
        cardsRow.addArrangedSubview(leftCard)
        cardsRow.addArrangedSubview(rightCard)
        content.addSubview(cardsRow)

        // 2. 本体与目录属性保留决策栏
        let hostBar = NSView()
        hostBar.wantsLayer = true
        hostBar.layer?.cornerRadius = 8
        hostBar.layer?.backgroundColor = NSColor.controlBackgroundColor.withAlphaComponent(0.7).cgColor
        hostBar.layer?.borderWidth = 1
        hostBar.layer?.borderColor = NSColor.separatorColor.withAlphaComponent(0.45).cgColor
        hostBar.translatesAutoresizingMaskIntoConstraints = false
        content.addSubview(hostBar)

        for pop in [hostSidePopup, namePolicyPopup, creationDatePopup, modDatePopup] {
            pop.controlSize = .small
            pop.target = self
            pop.translatesAutoresizingMaskIntoConstraints = false
        }
        hostSidePopup.action = #selector(hostSideChanged)
        namePolicyPopup.action = #selector(namePolicyChanged)
        creationDatePopup.action = #selector(datePolicyChanged)
        modDatePopup.action = #selector(datePolicyChanged)

        customNameField.controlSize = .small
        customNameField.isHidden = true
        customNameField.placeholderString = L("输入最终目录名称…", "Enter final folder name…")
        customNameField.target = self
        customNameField.action = #selector(customNameChanged)
        customNameField.translatesAutoresizingMaskIntoConstraints = false

        for chk in [preserveTagsCheck, preserveRatingsCheck, preserveWallpaperCheck] {
            chk.controlSize = .small
            chk.state = .on
            chk.target = self
            chk.action = #selector(metadataChecksChanged)
            chk.translatesAutoresizingMaskIntoConstraints = false
        }

        let hostRow1 = NSStackView(views: [hostSidePopup, namePolicyPopup, customNameField, creationDatePopup, modDatePopup])
        hostRow1.orientation = .horizontal
        hostRow1.spacing = 8
        hostRow1.translatesAutoresizingMaskIntoConstraints = false

        let hostRow2 = NSStackView(views: [preserveTagsCheck, preserveRatingsCheck, preserveWallpaperCheck])
        hostRow2.orientation = .horizontal
        hostRow2.spacing = 14
        hostRow2.translatesAutoresizingMaskIntoConstraints = false

        hostBar.addSubview(hostRow1)
        hostBar.addSubview(hostRow2)

        // 3. 一键批量策略 + 移动/复制模式栏
        presetSegment.controlSize = .small
        presetSegment.selectedSegment = 1 // smartMerge
        presetSegment.target = self
        presetSegment.action = #selector(presetChanged)
        presetSegment.translatesAutoresizingMaskIntoConstraints = false

        modeSegment.controlSize = .small
        modeSegment.selectedSegment = moveMode ? 0 : 1
        modeSegment.target = self
        modeSegment.action = #selector(modeChanged)
        modeSegment.translatesAutoresizingMaskIntoConstraints = false

        trashConflictsCheck.controlSize = .small
        trashConflictsCheck.state = hostOptions.trashSkippedConflictsOnMove ? .on : .off
        trashConflictsCheck.target = self
        trashConflictsCheck.action = #selector(trashConflictsToggled)
        trashConflictsCheck.translatesAutoresizingMaskIntoConstraints = false

        let strategyRow = NSStackView(views: [presetSegment, modeSegment, trashConflictsCheck])
        strategyRow.orientation = .horizontal
        strategyRow.spacing = 10
        strategyRow.translatesAutoresizingMaskIntoConstraints = false
        content.addSubview(strategyRow)

        // 4. 过滤栏 + 忽略系统元数据提示
        filterSegment.controlSize = .small
        filterSegment.selectedSegment = 0
        filterSegment.target = self
        filterSegment.action = #selector(filterChanged)
        filterSegment.translatesAutoresizingMaskIntoConstraints = false

        ignoredHintLabel.font = .systemFont(ofSize: 11)
        ignoredHintLabel.textColor = .secondaryLabelColor
        ignoredHintLabel.translatesAutoresizingMaskIntoConstraints = false

        let filterRow = NSStackView(views: [filterSegment, NSView(), ignoredHintLabel])
        filterRow.orientation = .horizontal
        filterRow.spacing = 8
        filterRow.translatesAutoresizingMaskIntoConstraints = false
        content.addSubview(filterRow)

        // 5. 左右分栏同步对比表（左文件 | 决策动作 | 右文件）
        let leftCol = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("left"))
        leftCol.width = 350
        let decisionCol = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("decision"))
        decisionCol.width = 230
        let rightCol = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("right"))
        rightCol.width = 350
        tableView.addTableColumn(leftCol)
        tableView.addTableColumn(decisionCol)
        tableView.addTableColumn(rightCol)
        tableView.rowHeight = 36
        tableView.usesAlternatingRowBackgroundColors = true
        tableView.columnAutoresizingStyle = .uniformColumnAutoresizingStyle
        tableView.dataSource = self
        tableView.delegate = self
        tableView.doubleAction = #selector(previewSelectedConflict)
        tableView.target = self
        tableView.onSpaceKey = { [weak self] in self?.previewSelectedConflict() }

        scrollView.documentView = tableView
        scrollView.hasVerticalScroller = true
        scrollView.borderType = .bezelBorder
        scrollView.translatesAutoresizingMaskIntoConstraints = false
        content.addSubview(scrollView)

        // 6. 底部执行后果透明预览条
        let consequenceBox = NSView()
        consequenceBox.wantsLayer = true
        consequenceBox.layer?.cornerRadius = 7
        consequenceBox.layer?.backgroundColor = NSColor.controlAccentColor.withAlphaComponent(0.08).cgColor
        consequenceBox.layer?.borderWidth = 1
        consequenceBox.layer?.borderColor = NSColor.controlAccentColor.withAlphaComponent(0.25).cgColor
        consequenceBox.translatesAutoresizingMaskIntoConstraints = false
        content.addSubview(consequenceBox)

        consequenceLabel.font = .systemFont(ofSize: 11.5, weight: .medium)
        consequenceLabel.textColor = .labelColor
        consequenceLabel.maximumNumberOfLines = 2
        consequenceLabel.translatesAutoresizingMaskIntoConstraints = false
        consequenceBox.addSubview(consequenceLabel)

        // 7. 底部操作按钮
        progressBar.style = .bar
        progressBar.isIndeterminate = false
        progressBar.minValue = 0
        progressBar.maxValue = 1
        progressBar.isHidden = true
        progressBar.translatesAutoresizingMaskIntoConstraints = false
        content.addSubview(progressBar)

        previewConflictBtn.bezelStyle = .rounded
        previewConflictBtn.controlSize = .regular
        previewConflictBtn.target = self
        previewConflictBtn.action = #selector(previewSelectedConflict)
        previewConflictBtn.translatesAutoresizingMaskIntoConstraints = false
        content.addSubview(previewConflictBtn)

        cancelBtn.bezelStyle = .rounded
        cancelBtn.keyEquivalent = "\u{1b}"
        cancelBtn.target = self
        cancelBtn.action = #selector(cancelClicked)
        cancelBtn.translatesAutoresizingMaskIntoConstraints = false
        content.addSubview(cancelBtn)

        executeBtn.bezelStyle = .rounded
        executeBtn.keyEquivalent = "\r"
        executeBtn.hasDestructiveAction = false
        executeBtn.target = self
        executeBtn.action = #selector(executeClicked)
        executeBtn.isEnabled = false
        executeBtn.translatesAutoresizingMaskIntoConstraints = false
        content.addSubview(executeBtn)

        NSLayoutConstraint.activate([
            cardsRow.topAnchor.constraint(equalTo: content.topAnchor, constant: 12),
            cardsRow.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 16),
            cardsRow.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -16),
            cardsRow.heightAnchor.constraint(equalToConstant: 58),

            hostBar.topAnchor.constraint(equalTo: cardsRow.bottomAnchor, constant: 8),
            hostBar.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 16),
            hostBar.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -16),

            hostRow1.topAnchor.constraint(equalTo: hostBar.topAnchor, constant: 8),
            hostRow1.leadingAnchor.constraint(equalTo: hostBar.leadingAnchor, constant: 10),
            hostRow1.trailingAnchor.constraint(lessThanOrEqualTo: hostBar.trailingAnchor, constant: -10),
            customNameField.widthAnchor.constraint(equalToConstant: 140),

            hostRow2.topAnchor.constraint(equalTo: hostRow1.bottomAnchor, constant: 6),
            hostRow2.leadingAnchor.constraint(equalTo: hostBar.leadingAnchor, constant: 10),
            hostRow2.bottomAnchor.constraint(equalTo: hostBar.bottomAnchor, constant: -8),

            strategyRow.topAnchor.constraint(equalTo: hostBar.bottomAnchor, constant: 8),
            strategyRow.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 16),
            strategyRow.trailingAnchor.constraint(lessThanOrEqualTo: content.trailingAnchor, constant: -16),

            filterRow.topAnchor.constraint(equalTo: strategyRow.bottomAnchor, constant: 8),
            filterRow.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 16),
            filterRow.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -16),

            scrollView.topAnchor.constraint(equalTo: filterRow.bottomAnchor, constant: 8),
            scrollView.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 16),
            scrollView.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -16),
            scrollView.bottomAnchor.constraint(equalTo: consequenceBox.topAnchor, constant: -8),

            consequenceBox.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 16),
            consequenceBox.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -16),
            consequenceBox.bottomAnchor.constraint(equalTo: executeBtn.topAnchor, constant: -10),

            consequenceLabel.topAnchor.constraint(equalTo: consequenceBox.topAnchor, constant: 8),
            consequenceLabel.bottomAnchor.constraint(equalTo: consequenceBox.bottomAnchor, constant: -8),
            consequenceLabel.leadingAnchor.constraint(equalTo: consequenceBox.leadingAnchor, constant: 12),
            consequenceLabel.trailingAnchor.constraint(equalTo: consequenceBox.trailingAnchor, constant: -12),

            previewConflictBtn.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 16),
            previewConflictBtn.bottomAnchor.constraint(equalTo: content.bottomAnchor, constant: -12),

            progressBar.leadingAnchor.constraint(equalTo: previewConflictBtn.trailingAnchor, constant: 12),
            progressBar.trailingAnchor.constraint(equalTo: cancelBtn.leadingAnchor, constant: -12),
            progressBar.centerYAnchor.constraint(equalTo: executeBtn.centerYAnchor),

            executeBtn.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -16),
            executeBtn.bottomAnchor.constraint(equalTo: content.bottomAnchor, constant: -12),
            cancelBtn.trailingAnchor.constraint(equalTo: executeBtn.leadingAnchor, constant: -10),
            cancelBtn.bottomAnchor.constraint(equalTo: content.bottomAnchor, constant: -12),
        ])
    }

    private func makeMetaCard(titleField: NSTextField, detailField: NSTextField, accent: NSColor) -> NSView {
        let box = NSView()
        box.wantsLayer = true
        box.layer?.cornerRadius = 8
        box.layer?.backgroundColor = accent.withAlphaComponent(0.08).cgColor
        box.layer?.borderWidth = 1
        box.layer?.borderColor = accent.withAlphaComponent(0.32).cgColor
        box.translatesAutoresizingMaskIntoConstraints = false

        titleField.font = .systemFont(ofSize: 12.5, weight: .semibold)
        titleField.lineBreakMode = .byTruncatingMiddle
        titleField.translatesAutoresizingMaskIntoConstraints = false

        detailField.font = .systemFont(ofSize: 11)
        detailField.textColor = .secondaryLabelColor
        detailField.lineBreakMode = .byTruncatingTail
        detailField.translatesAutoresizingMaskIntoConstraints = false

        box.addSubview(titleField)
        box.addSubview(detailField)
        NSLayoutConstraint.activate([
            titleField.topAnchor.constraint(equalTo: box.topAnchor, constant: 8),
            titleField.leadingAnchor.constraint(equalTo: box.leadingAnchor, constant: 10),
            titleField.trailingAnchor.constraint(equalTo: box.trailingAnchor, constant: -10),
            detailField.topAnchor.constraint(equalTo: titleField.bottomAnchor, constant: 4),
            detailField.leadingAnchor.constraint(equalTo: box.leadingAnchor, constant: 10),
            detailField.trailingAnchor.constraint(equalTo: box.trailingAnchor, constant: -10),
        ])
        return box
    }

    private func applyLocalizedStrings() {
        window?.title = L("双目录对比与智能合并工作室", "Folder Compare & Smart Merge Studio")
        tableView.tableColumns[0].title = L("左侧目录：\(leftURL.lastPathComponent)", "Left: \(leftURL.lastPathComponent)")
        tableView.tableColumns[1].title = L("合并决策（点击可单行改选）", "Decision (Click to Override)")
        tableView.tableColumns[2].title = L("右侧目录：\(rightURL.lastPathComponent)", "Right: \(rightURL.lastPathComponent)")

        let savedHostIdx = max(0, hostSidePopup.indexOfSelectedItem)
        hostSidePopup.removeAllItems()
        let customTitle: String
        if let customHostURL {
            customTitle = L("本体：自定义（\(customHostURL.lastPathComponent)）", "Host: Custom (\(customHostURL.lastPathComponent))")
        } else {
            customTitle = L("本体：合并到新指定目录…", "Host: Merge into Custom Folder…")
        }
        hostSidePopup.addItems(withTitles: [
            L("本体：以右侧为本体（左→右）", "Host: Right (Left → Right)"),
            L("本体：以左侧为本体（右→左）", "Host: Left (Right → Left)"),
            customTitle
        ])
        hostSidePopup.selectItem(at: min(savedHostIdx, 2))

        let savedNameIdx = max(0, namePolicyPopup.indexOfSelectedItem)
        namePolicyPopup.removeAllItems()
        namePolicyPopup.addItems(withTitles: [
            L("目录名：保留右侧（\(rightURL.lastPathComponent)）", "Name: Keep Right (\(rightURL.lastPathComponent))"),
            L("目录名：保留左侧（\(leftURL.lastPathComponent)）", "Name: Keep Left (\(leftURL.lastPathComponent))"),
            L("目录名：自定义…", "Name: Custom…")
        ])
        namePolicyPopup.selectItem(at: min(savedNameIdx, 2))

        let savedCreIdx = max(0, creationDatePopup.indexOfSelectedItem)
        creationDatePopup.removeAllItems()
        creationDatePopup.addItems(withTitles: FolderDatePolicy.allCases.map { L("创建时间：", "Birth: ") + $0.localizedName })
        creationDatePopup.selectItem(at: min(savedCreIdx, FolderDatePolicy.allCases.count - 1))

        let savedModIdx = max(1, modDatePopup.indexOfSelectedItem)
        modDatePopup.removeAllItems()
        modDatePopup.addItems(withTitles: FolderDatePolicy.allCases.map { L("修改时间：", "Mod: ") + $0.localizedName })
        modDatePopup.selectItem(at: min(savedModIdx, FolderDatePolicy.allCases.count - 1))

        preserveTagsCheck.title = L("合并彩色标签", "Merge Color Tags")
        preserveRatingsCheck.title = L("保留较高星级评分", "Keep Higher Star Rating")
        preserveWallpaperCheck.title = L("保留目录独立壁纸规则", "Preserve Folder Wallpaper Rule")

        for (i, preset) in FolderComparePreset.allCases.enumerated() {
            presetSegment.setLabel(preset.localizedName, forSegment: i)
        }
        modeSegment.setLabel(L("移动合并（清空非本体）", "Move Merge (Clean Source)"), forSegment: 0)
        modeSegment.setLabel(L("复制合并（保留两侧原目录）", "Copy Merge (Keep Both)"), forSegment: 1)
        trashConflictsCheck.title = L("落败冲突项移入废纸篓（可恢复）", "Move Losing Conflicts to Trash (Reversible)")

        previewConflictBtn.title = L("对比选中冲突项…", "Compare Selected Conflict…")
        cancelBtn.title = L("取消", "Cancel")
        executeBtn.title = moveMode ? L("立即执行移动合并", "Execute Move Merge") : L("立即执行复制合并", "Execute Copy Merge")
    }

    private func setControlsEnabled(_ enabled: Bool) {
        hostSidePopup.isEnabled = enabled
        namePolicyPopup.isEnabled = enabled
        customNameField.isEnabled = enabled
        creationDatePopup.isEnabled = enabled
        modDatePopup.isEnabled = enabled
        preserveTagsCheck.isEnabled = enabled
        preserveRatingsCheck.isEnabled = enabled
        preserveWallpaperCheck.isEnabled = enabled
        presetSegment.isEnabled = enabled
        modeSegment.isEnabled = enabled
        trashConflictsCheck.isEnabled = enabled && moveMode
        tableView.isEnabled = enabled
    }

    // MARK: - Data Loading & Filtering
    private func startInitialScan(statusOverride: String? = nil) {
        scanGeneration += 1
        let expectedGen = scanGeneration
        executeBtn.isEnabled = false
        consequenceLabel.textColor = .secondaryLabelColor
        consequenceLabel.stringValue = statusOverride ?? L("正在扫描两侧目录并执行 SHA-256 内容比对…", "Scanning both folders and comparing SHA-256 content hashes…")
        let l = leftURL
        let r = rightURL
        let hs = hostOptions.hostSide
        let preset = currentPreset
        Task.detached(priority: .userInitiated) {
            let computed = FolderCompareMergeEngine.planComparison(left: l, right: r, hostSide: hs, preset: preset, ignoreSystemMetadata: true)
            await MainActor.run { [weak self] in
                guard let self, self.scanGeneration == expectedGen else { return }
                self.plan = computed
                self.executeBtn.isEnabled = true
                self.refreshMetadataCards()
                self.refreshFilterLabels()
                self.rebuildFilteredItems()
                self.updateConsequenceBanner()
                if let statusOverride {
                    self.consequenceLabel.textColor = .systemOrange
                    self.consequenceLabel.stringValue = statusOverride + L(" ｜ 已刷新剩余差异，可直接继续合并", " | Remaining diff refreshed; ready to resume")
                }
            }
        }
    }

    private func refreshMetadataCards() {
        guard let plan else { return }
        let l = plan.leftMeta
        let r = plan.rightMeta

        let lEarlierBirth = (l.creationDate ?? .distantFuture) < (r.creationDate ?? .distantFuture)
        let rEarlierBirth = (r.creationDate ?? .distantFuture) < (l.creationDate ?? .distantFuture)
        let lNewerMod = (l.modificationDate ?? .distantPast) > (r.modificationDate ?? .distantPast)
        let rNewerMod = (r.modificationDate ?? .distantPast) > (l.modificationDate ?? .distantPast)

        let lHostTag = (hostOptions.hostSide == .left) ? L(" [本体]", " [Host]") : ""
        let rHostTag = (hostOptions.hostSide == .right) ? L(" [本体]", " [Host]") : ""

        leftCardTitle.stringValue = L("左侧：\(l.name)\(lHostTag)", "Left: \(l.name)\(lHostTag)")
        rightCardTitle.stringValue = L("右侧：\(r.name)\(rHostTag)", "Right: \(r.name)\(rHostTag)")

        let lBirth = l.creationDate.map { dateFormatter.string(from: $0) } ?? "--"
        let rBirth = r.creationDate.map { dateFormatter.string(from: $0) } ?? "--"
        let lMod = l.modificationDate.map { dateFormatter.string(from: $0) } ?? "--"
        let rMod = r.modificationDate.map { dateFormatter.string(from: $0) } ?? "--"
        let lSize = ByteCountFormatter.string(fromByteCount: l.totalBytes, countStyle: .file)
        let rSize = ByteCountFormatter.string(fromByteCount: r.totalBytes, countStyle: .file)

        leftCardDetail.stringValue = L(
            "创建：\(lBirth)\(lEarlierBirth ? " ★更早" : "") ｜ 修改：\(lMod)\(lNewerMod ? " ★更新" : "") ｜ \(l.fileCount) 项 (\(lSize))",
            "Birth: \(lBirth)\(lEarlierBirth ? " ★Earlier" : "") | Mod: \(lMod)\(lNewerMod ? " ★Newer" : "") | \(l.fileCount) items (\(lSize))"
        )
        rightCardDetail.stringValue = L(
            "创建：\(rBirth)\(rEarlierBirth ? " ★更早" : "") ｜ 修改：\(rMod)\(rNewerMod ? " ★更新" : "") ｜ \(r.fileCount) 项 (\(rSize))",
            "Birth: \(rBirth)\(rEarlierBirth ? " ★Earlier" : "") | Mod: \(rMod)\(rNewerMod ? " ★Newer" : "") | \(r.fileCount) items (\(rSize))"
        )

        if plan.ignoredSystemFilesCount > 0 {
            ignoredHintLabel.stringValue = L(
                "已自动忽略 \(plan.ignoredSystemFilesCount) 个系统元数据文件 (.DS_Store 等)",
                "Auto-ignored \(plan.ignoredSystemFilesCount) system metadata files (.DS_Store, etc.)"
            )
        } else {
            ignoredHintLabel.stringValue = ""
        }
    }

    private func refreshFilterLabels() {
        let items = plan?.items ?? []
        let allC = items.count
        let diffC = items.filter { $0.status != .identical }.count
        let lC = items.filter { $0.status == .leftOnly }.count
        let rC = items.filter { $0.status == .rightOnly }.count
        let confC = items.filter { $0.status == .conflict }.count
        let idC = items.filter { $0.status == .identical }.count

        filterSegment.setLabel(L("全部 (\(allC))", "All (\(allC))"), forSegment: 0)
        filterSegment.setLabel(L("仅差异与冲突 (\(diffC))", "Diffs & Conflicts (\(diffC))"), forSegment: 1)
        filterSegment.setLabel(L("仅左侧 (\(lC))", "Left Only (\(lC))"), forSegment: 2)
        filterSegment.setLabel(L("仅右侧 (\(rC))", "Right Only (\(rC))"), forSegment: 3)
        filterSegment.setLabel(L("仅冲突 (\(confC))", "Conflicts (\(confC))"), forSegment: 4)
        filterSegment.setLabel(L("完全一致 (\(idC))", "Identical (\(idC))"), forSegment: 5)
    }

    private func rebuildFilteredItems() {
        let items = plan?.items ?? []
        switch currentFilter {
        case .all: filteredItems = items
        case .diffsOnly: filteredItems = items.filter { $0.status != .identical }
        case .leftOnly: filteredItems = items.filter { $0.status == .leftOnly }
        case .rightOnly: filteredItems = items.filter { $0.status == .rightOnly }
        case .conflicts: filteredItems = items.filter { $0.status == .conflict }
        case .identical: filteredItems = items.filter { $0.status == .identical }
        }
        tableView.reloadData()
    }

    private func updateConsequenceBanner() {
        guard let plan else { return }
        var moveCount = 0
        var overwriteCount = 0
        var renameCount = 0
        var cleanIdentical = 0
        var trashCount = 0
        var keptInNonHost = 0

        for item in plan.items {
            switch item.decision {
            case .moveOrCopyToHost:
                if (item.status == .leftOnly && hostOptions.hostSide != .left) || (item.status == .rightOnly && hostOptions.hostSide != .right) {
                    moveCount += 1
                }
            case .cleanIdentical:
                if moveMode { cleanIdentical += 1 }
            case .keepLeft:
                if hostOptions.hostSide == .right { overwriteCount += 1 }
                else if moveMode && hostOptions.trashSkippedConflictsOnMove { trashCount += 1 }
                else if moveMode { keptInNonHost += 1 }
            case .keepRight:
                if hostOptions.hostSide == .left { overwriteCount += 1 }
                else if moveMode && hostOptions.trashSkippedConflictsOnMove { trashCount += 1 }
                else if moveMode { keptInNonHost += 1 }
            case .keepBoth:
                renameCount += 1
            case .skipLeaveInPlace:
                if moveMode { keptInNonHost += 1 }
            case .keepHostOnly:
                break
            }
        }

        let finalName: String
        switch hostOptions.namePolicy {
        case .keepLeft: finalName = plan.leftMeta.name
        case .keepRight: finalName = plan.rightMeta.name
        case .custom(let s):
            let trimmed = s.trimmingCharacters(in: .whitespacesAndNewlines)
            finalName = trimmed.isEmpty ? (hostOptions.hostSide == .left ? plan.leftMeta.name : plan.rightMeta.name) : trimmed
        }

        let nonHostName = (hostOptions.hostSide == .left) ? plan.rightMeta.name : plan.leftMeta.name
        let cleanupDesc: String
        if !moveMode {
            cleanupDesc = L("两侧原目录均保留", "both source folders preserved")
        } else if keptInNonHost == 0 {
            cleanupDesc = L("合并后清空并移除「\(nonHostName)」", "empty \"\(nonHostName)\" will be removed")
        } else {
            cleanupDesc = L("「\(nonHostName)」将保留 \(keptInNonHost) 项未移走文件", "\"\(nonHostName)\" keeps \(keptInNonHost) untouched items")
        }

        let verb = moveMode ? L("直接移入", "Move") : L("复制", "Copy")
        let summaryText = L(
            "\(verb) \(moveCount) 项 ｜ 覆盖 \(overwriteCount) 项 ｜ 两者都保留 \(renameCount) 项 ｜ 静默清理一致冗余 \(cleanIdentical) 项 ｜ 冲突入废纸篓 \(trashCount) 项 ｜ 最终目录名「\(finalName)」，\(cleanupDesc)。",
            "\(verb) \(moveCount) | Overwrite \(overwriteCount) | Keep Both \(renameCount) | Clean Identical \(cleanIdentical) | Trash Conflicts \(trashCount) | Final folder \"\(finalName)\" (\(cleanupDesc))."
        )
        if !plan.caseCollisionWarnings.isEmpty {
            let warnPrefix = L(
                "⚠️ 跨大小写卷碰撞（\(plan.caseCollisionWarnings.count) 处已锁定保留双份）｜ ",
                "⚠️ Case-sensitivity collisions (\(plan.caseCollisionWarnings.count) locked to Keep Both) | "
            )
            consequenceLabel.textColor = .systemOrange
            consequenceLabel.stringValue = warnPrefix + summaryText
            consequenceLabel.toolTip = plan.caseCollisionWarnings.joined(separator: "\n")
        } else {
            consequenceLabel.textColor = .secondaryLabelColor
            consequenceLabel.stringValue = summaryText
            consequenceLabel.toolTip = nil
        }
    }

    // MARK: - Actions
    @objc private func hostSideChanged() {
        let idx = hostSidePopup.indexOfSelectedItem
        if idx == 2 {
            let panel = NSOpenPanel()
            panel.canChooseDirectories = true
            panel.canChooseFiles = false
            panel.canCreateDirectories = true
            panel.allowsMultipleSelection = false
            panel.prompt = L("选择目标目录", "Choose Target Folder")
            if panel.runModal() == .OK, let picked = panel.url {
                customHostURL = picked
                hostOptions.hostSide = .custom(picked)
                hostSidePopup.item(at: 2)?.title = L("本体：自定义（\(picked.lastPathComponent)）", "Host: Custom (\(picked.lastPathComponent))")
            } else {
                switch hostOptions.hostSide {
                case .right: hostSidePopup.selectItem(at: 0)
                case .left: hostSidePopup.selectItem(at: 1)
                case .custom: hostSidePopup.selectItem(at: 2)
                }
                return
            }
        } else {
            hostOptions.hostSide = (idx == 1) ? .left : .right
        }
        if var p = plan {
            FolderCompareMergeEngine.applyPreset(currentPreset, to: &p, hostSide: hostOptions.hostSide)
            self.plan = p
        }
        refreshMetadataCards()
        rebuildFilteredItems()
        updateConsequenceBanner()
    }

    @objc private func namePolicyChanged() {
        switch namePolicyPopup.indexOfSelectedItem {
        case 1:
            hostOptions.namePolicy = .keepLeft
            customNameField.isHidden = true
        case 2:
            customNameField.isHidden = false
            hostOptions.namePolicy = .custom(customNameField.stringValue)
        default:
            hostOptions.namePolicy = .keepRight
            customNameField.isHidden = true
        }
        updateConsequenceBanner()
    }

    @objc private func customNameChanged() {
        hostOptions.namePolicy = .custom(customNameField.stringValue)
        updateConsequenceBanner()
    }

    @objc private func datePolicyChanged() {
        let all = FolderDatePolicy.allCases
        let ci = creationDatePopup.indexOfSelectedItem
        if ci >= 0 && ci < all.count { hostOptions.creationDatePolicy = all[ci] }
        let mi = modDatePopup.indexOfSelectedItem
        if mi >= 0 && mi < all.count { hostOptions.modificationDatePolicy = all[mi] }
        updateConsequenceBanner()
    }

    @objc private func metadataChecksChanged() {
        hostOptions.preserveTags = (preserveTagsCheck.state == .on)
        hostOptions.preserveRatings = (preserveRatingsCheck.state == .on)
        hostOptions.preserveWallpaperRule = (preserveWallpaperCheck.state == .on)
    }

    @objc private func presetChanged() {
        let all = FolderComparePreset.allCases
        let idx = presetSegment.selectedSegment
        guard idx >= 0 && idx < all.count else { return }
        currentPreset = all[idx]
        if var p = plan {
            FolderCompareMergeEngine.applyPreset(currentPreset, to: &p, hostSide: hostOptions.hostSide)
            self.plan = p
        }
        rebuildFilteredItems()
        updateConsequenceBanner()
    }

    @objc private func modeChanged() {
        moveMode = (modeSegment.selectedSegment == 0)
        trashConflictsCheck.isEnabled = moveMode
        executeBtn.title = moveMode ? L("立即执行移动合并", "Execute Move Merge") : L("立即执行复制合并", "Execute Copy Merge")
        tableView.reloadData()
        updateConsequenceBanner()
    }

    @objc private func trashConflictsToggled() {
        hostOptions.trashSkippedConflictsOnMove = (trashConflictsCheck.state == .on)
        tableView.reloadData()
        updateConsequenceBanner()
    }

    @objc private func filterChanged() {
        currentFilter = FilterKind(rawValue: filterSegment.selectedSegment) ?? .all
        rebuildFilteredItems()
    }

    @objc private func rowDecisionChanged(_ sender: NSPopUpButton) {
        let row = sender.tag
        guard row >= 0 && row < filteredItems.count, var p = plan else { return }
        let itemID = filteredItems[row].id
        guard let planIdx = p.items.firstIndex(where: { $0.id == itemID }) else { return }
        let choices = allowedDecisions(for: p.items[planIdx])
        let sel = sender.indexOfSelectedItem
        guard sel >= 0 && sel < choices.count else { return }
        p.items[planIdx].decision = choices[sel]
        self.plan = p
        filteredItems[row].decision = choices[sel]
        updateConsequenceBanner()
    }

    @objc private func previewSelectedConflict() {
        let row = tableView.selectedRow
        guard row >= 0 && row < filteredItems.count else { return }
        let item = filteredItems[row]
        guard let l = item.left, let r = item.right else { return }
        PrismFileConflictPrompt.showStandaloneComparison(fileA: l.url, fileB: r.url)
    }

    @objc private func cancelClicked() {
        if let active = activeCancelFlag {
            active.cancel()
            consequenceLabel.stringValue = L("正在安全中止合并，等待当前文件完成…", "Cancelling merge safely after current item…")
            return
        }
        close()
    }

    @objc private func executeClicked() {
        guard let plan else { return }
        if case .custom = hostOptions.namePolicy {
            hostOptions.namePolicy = .custom(customNameField.stringValue)
        }
        let confirm = NSAlert()
        confirm.alertStyle = .warning
        confirm.messageText = L("确认执行双目录合并？", "Confirm Folder Compare & Merge?")
        confirm.informativeText = consequenceLabel.stringValue
        confirm.addButton(withTitle: L("确认执行", "Proceed"))
        confirm.addButton(withTitle: L("取消", "Cancel"))
        guard confirm.runModal() == .alertFirstButtonReturn else { return }

        isExecutingMerge = true
        executeBtn.isEnabled = false
        setControlsEnabled(false)
        progressBar.isHidden = false
        progressBar.doubleValue = 0

        let cancelFlag = AtomicCancelFlag()
        let finishedFlag = AtomicCancelFlag()
        activeCancelFlag = cancelFlag
        let taskID = "compare-merge-\(UUID().uuidString.prefix(8))"
        let opts = hostOptions
        let isMove = moveMode
        let titleStr = L("双目录合并：\(leftURL.lastPathComponent) ↔ \(rightURL.lastPathComponent)", "Compare & Merge: \(leftURL.lastPathComponent) ↔ \(rightURL.lastPathComponent)")

        StatusBarTaskItem.post(StatusBarTaskItem(
            id: taskID,
            kind: L("目录合并", "Folder Merge"),
            title: titleStr,
            detail: L("准备执行…", "Preparing…"),
            fraction: 0.0,
            tone: .accent
        ))

        Task.detached(priority: .userInitiated) {
            let report = FolderCompareMergeEngine.executeCustomPlan(
                plan,
                hostOptions: opts,
                moveMode: isMove,
                progress: { done, total in
                    let frac = Double(done) / Double(max(1, total))
                    Task { @MainActor [weak self] in
                        guard !finishedFlag.isCancelled else { return }
                        self?.progressBar.doubleValue = frac
                        StatusBarTaskItem.post(StatusBarTaskItem(
                            id: taskID,
                            kind: L("目录合并", "Folder Merge"),
                            title: titleStr,
                            detail: "\(done) / \(total)",
                            fraction: frac,
                            tone: .accent
                        ))
                    }
                },
                isCancelled: { cancelFlag.isCancelled }
            )
            let wasCancelled = cancelFlag.isCancelled
            finishedFlag.cancel()
            await MainActor.run { [weak self] in
                guard let self else { return }
                self.isExecutingMerge = false
                self.activeCancelFlag = nil
                self.setControlsEnabled(true)
                self.progressBar.isHidden = true

                let summary = L(
                    "移入/复制 \(report.movedOrCopiedCount) · 覆盖 \(report.overwrittenCount) · 保留两者 \(report.renamedCount) · 清理冗余 \(report.identicalCleanedCount) · 冲突入废纸篓 \(report.trashedConflictCount)",
                    "Moved/Copied \(report.movedOrCopiedCount) · Overwrote \(report.overwrittenCount) · Kept Both \(report.renamedCount) · Cleaned \(report.identicalCleanedCount) · Trashed \(report.trashedConflictCount)"
                )
                let statusDetail: String
                if wasCancelled {
                    statusDetail = L("已取消（部分完成：\(summary)）", "Cancelled (partial: \(summary))")
                } else if !report.errors.isEmpty {
                    statusDetail = L("\(summary)（\(report.errors.count) 项警告/错误）", "\(summary) (\(report.errors.count) warnings/errors)")
                } else {
                    statusDetail = L("完成：\(summary)", "Done: \(summary)")
                }
                StatusBarTaskItem.post(StatusBarTaskItem(
                    id: taskID,
                    kind: L("目录合并", "Folder Merge"),
                    title: titleStr,
                    detail: statusDetail,
                    fraction: wasCancelled ? self.progressBar.doubleValue : 1.0,
                    isFinished: true,
                    keepUntilDismissed: wasCancelled || !report.errors.isEmpty,
                    tone: (wasCancelled || !report.errors.isEmpty) ? .warning : .success
                ))

                if wasCancelled || !report.errors.isEmpty {
                    if !report.errors.isEmpty {
                        let alert = NSAlert()
                        alert.alertStyle = .warning
                        alert.messageText = wasCancelled
                            ? L("合并已中止，且存在 \(report.errors.count) 项提示或错误", "Merge cancelled with \(report.errors.count) warnings/errors")
                            : L("合并已完成，但有 \(report.errors.count) 项提示或错误", "Merge finished with \(report.errors.count) warnings/errors")
                        alert.informativeText = report.errors.prefix(8).joined(separator: "\n")
                        alert.runModal()
                    }
                    // 自动重新扫描刷新 plan 后再恢复「执行合并」，避免基于已移动的旧 plan 重复报错（仅在最终完成或关闭时通知 onComplete）
                    self.startInitialScan(statusOverride: statusDetail)
                    return
                }

                self.executeBtn.isEnabled = true
                guard !self.didCompleteMerge else { return }
                self.didCompleteMerge = true
                self.onComplete(report.finalDirectoryURL)
                self.close()
            }
        }
    }

    // MARK: - Table DataSource & Delegate
    public func numberOfRows(in tableView: NSTableView) -> Int {
        filteredItems.count
    }

    private func allowedDecisions(for item: FolderDiffItem) -> [FolderItemDecision] {
        if item.isCaseCollisionProtected {
            return [.keepBoth]
        }
        switch item.status {
        case .leftOnly:
            return (hostOptions.hostSide == .left) ? [.keepHostOnly] : [.moveOrCopyToHost, .skipLeaveInPlace]
        case .rightOnly:
            return (hostOptions.hostSide == .right) ? [.keepHostOnly] : [.moveOrCopyToHost, .skipLeaveInPlace]
        case .identical:
            return [.cleanIdentical, .skipLeaveInPlace]
        case .conflict:
            return [.keepLeft, .keepRight, .keepBoth, .skipLeaveInPlace]
        }
    }

    public func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        guard row >= 0 && row < filteredItems.count else { return nil }
        let item = filteredItems[row]
        let colID = tableColumn?.identifier.rawValue ?? ""

        if colID == "decision" {
            let pop = NSPopUpButton()
            pop.controlSize = .small
            pop.isBordered = true
            pop.tag = row
            pop.target = self
            pop.action = #selector(rowDecisionChanged(_:))
            let choices = allowedDecisions(for: item)
            for c in choices {
                pop.addItem(withTitle: c.localizedLabel(hostSide: hostOptions.hostSide, moveMode: moveMode, trashConflicts: hostOptions.trashSkippedConflictsOnMove))
            }
            if let idx = choices.firstIndex(of: item.decision) {
                pop.selectItem(at: idx)
            }
            return pop
        }

        let snap = (colID == "left") ? item.left : item.right
        let cell = NSTableCellView()
        let title = NSTextField(labelWithString: "")
        title.font = .systemFont(ofSize: 11.5, weight: item.status == .conflict ? .semibold : .regular)
        title.lineBreakMode = .byTruncatingMiddle
        title.translatesAutoresizingMaskIntoConstraints = false

        let sub = NSTextField(labelWithString: "")
        sub.font = .monospacedDigitSystemFont(ofSize: 10, weight: .regular)
        sub.textColor = .secondaryLabelColor
        sub.lineBreakMode = .byTruncatingTail
        sub.translatesAutoresizingMaskIntoConstraints = false

        if let snap {
            let sizeStr = ByteCountFormatter.string(fromByteCount: snap.size, countStyle: .file)
            let modStr = snap.modificationDate.map { dateFormatter.string(from: $0) } ?? "--"
            title.stringValue = item.relativePath
            if item.status == .conflict {
                title.textColor = .systemOrange
            } else if item.status == .identical {
                title.textColor = .secondaryLabelColor
            } else {
                title.textColor = .labelColor
            }
            sub.stringValue = "\(sizeStr) · \(modStr)"
        } else {
            title.stringValue = L("—（此侧缺失）", "— (Missing on this side)")
            title.textColor = .tertiaryLabelColor
            sub.stringValue = ""
        }

        cell.addSubview(title)
        cell.addSubview(sub)
        NSLayoutConstraint.activate([
            title.topAnchor.constraint(equalTo: cell.topAnchor, constant: 3),
            title.leadingAnchor.constraint(equalTo: cell.leadingAnchor, constant: 6),
            title.trailingAnchor.constraint(equalTo: cell.trailingAnchor, constant: -6),
            sub.topAnchor.constraint(equalTo: title.bottomAnchor, constant: 1),
            sub.leadingAnchor.constraint(equalTo: cell.leadingAnchor, constant: 6),
            sub.trailingAnchor.constraint(equalTo: cell.trailingAnchor, constant: -6),
        ])
        return cell
    }
}
