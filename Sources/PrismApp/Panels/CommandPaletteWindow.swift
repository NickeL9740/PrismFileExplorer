import Foundation
import AppKit
import PrismCore

/// ⌘P / ⌥Space 全局搜索面板：
/// 0) 智能综合（默认第一位）：并发融合当前目录快搜 + SQLite 全盘极速索引 + Vision 语义/OCR + 异步 Spotlight 全文，按规范化路径智能去重与相关性排序
/// 1) 当前目录 O(N log K) 毫秒级模糊快搜
/// 2) SQLite FTS/路径全盘极速索引（覆盖未开 Spotlight 的外置卷与隐藏文件）
/// 3) 原生 macOS Spotlight (NSMetadataQuery) 全文内容搜索
/// 4) 0-MB Apple Vision 图片语义 + 中英 OCR 搜索（可选开启）
@MainActor
public final class CommandPaletteWindow: NSWindowController, NSWindowDelegate, NSSearchFieldDelegate, NSTableViewDataSource, NSTableViewDelegate {
    private struct DisplayHit {
        let name: String
        let path: String
        let isDirectory: Bool
        let subtitle: String
        let sourceBadge: String?
        var url: URL { URL(fileURLWithPath: path) }
    }

    private let searchEngine = FastSearchEngine()
    private let spotlightService = SpotlightSearchService()

    private let modeControl = NSSegmentedControl(
        labels: [L("智能综合", "Smart All"), L("当前目录", "Current Folder"), L("全盘索引", "Global Index"), "Spotlight", "Vision"],
        trackingMode: .selectOne,
        target: nil,
        action: nil
    )
    private let searchField = NSSearchField()
    private let statusLabel = NSTextField(labelWithString: L("智能综合搜索就绪：自动融合当前目录、全盘索引、Spotlight 与 Vision OCR 并去重", "Smart All ready: merges Current Folder, Global Index, Spotlight & Vision OCR with dedup"))
    private let indexNowBtn = NSButton(title: L("索引当前目录", "Index Folder"), target: nil, action: nil)
    private let tableView = NSTableView()

    private var displayHits: [DisplayHit] = []
    private var rootURL: URL
    private var reindexGeneration: Int = 0
    private var queryGeneration: Int = 0
    private var reindexTask: Task<Void, Never>?
    private var everythingIndexTask: Task<Void, Never>?
    private var queryDebounceWorkItem: DispatchWorkItem?
    private var queryTask: Task<Void, Never>?
    private let onOpenURL: (URL) -> Void
    private let onRevealURL: ((URL) -> Void)?

    public init(rootURL: URL, onOpenURL: @escaping (URL) -> Void, onRevealURL: ((URL) -> Void)? = nil) {
        self.rootURL = rootURL
        self.onOpenURL = onOpenURL
        self.onRevealURL = onRevealURL

        let panel = NSPanel(
            contentRect: NSRect(x: 0, y: 0, width: 720, height: 476),
            styleMask: [.titled, .closable, .hudWindow, .utilityWindow],
            backing: .buffered,
            defer: false
        )
        panel.title = L("Prism 智能搜索 (⌘P / ⌥Space)", "Prism Smart Search (⌘P / ⌥Space)")
        panel.isFloatingPanel = true
        panel.center()
        super.init(window: panel)
        panel.delegate = self
        setupUI()
        reindex(root: rootURL)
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

    @objc private func handleLanguageChanged() {
        window?.title = L("Prism 智能搜索 (⌘P / ⌥Space)", "Prism Smart Search (⌘P / ⌥Space)")
        modeControl.setLabel(L("智能综合", "Smart All"), forSegment: 0)
        modeControl.setLabel(L("当前目录", "Current Folder"), forSegment: 1)
        modeControl.setLabel(L("全盘索引", "Global Index"), forSegment: 2)
        indexNowBtn.title = L("索引当前目录", "Index Folder")
        modeChanged()
    }

    private func setupUI() {
        guard let root = window?.contentView else { return }

        modeControl.selectedSegment = 0
        modeControl.target = self
        modeControl.action = #selector(modeChanged)
        modeControl.frame = NSRect(x: 16, y: 436, width: 560, height: 26)
        root.addSubview(modeControl)

        indexNowBtn.frame = NSRect(x: 584, y: 436, width: 120, height: 26)
        indexNowBtn.bezelStyle = .recessed
        indexNowBtn.target = self
        indexNowBtn.action = #selector(triggerEverythingIndexForCurrentRoot)
        indexNowBtn.isHidden = false
        root.addSubview(indexNowBtn)

        searchField.frame = NSRect(x: 16, y: 396, width: 688, height: 30)
        searchField.font = .systemFont(ofSize: 15)
        searchField.placeholderString = L("智能综合搜索文件名、路径、正文、截图 OCR（支持 ext:mp4 / >10MB / !排除）… 回车打开 · ⌥回车定位", "Search filenames, paths, content & OCR (ext:mp4, >10MB, !exclude)… ↩ Open · ⌥↩ Reveal")
        searchField.sendsWholeSearchString = true
        searchField.delegate = self
        // 绝不给 NSSearchField 绑定默认 action，避免输入停顿 0.3s 时自动触发跳转
        root.addSubview(searchField)

        statusLabel.frame = NSRect(x: 18, y: 370, width: 684, height: 18)
        statusLabel.font = .systemFont(ofSize: 11)
        statusLabel.textColor = .secondaryLabelColor
        root.addSubview(statusLabel)

        let col = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("hit"))
        col.width = 670
        tableView.addTableColumn(col)
        tableView.headerView = nil
        tableView.rowHeight = 38
        tableView.dataSource = self
        tableView.delegate = self
        tableView.target = self
        tableView.doubleAction = #selector(openSelectedHit)

        let scroll = NSScrollView(frame: NSRect(x: 16, y: 16, width: 688, height: 346))
        scroll.documentView = tableView
        scroll.hasVerticalScroller = true
        scroll.borderType = .bezelBorder
        root.addSubview(scroll)
    }

    public func reindex(root: URL) {
        self.rootURL = root
        guard modeControl.selectedSegment == 0 || modeControl.selectedSegment == 1 else { return }
        reindexGeneration += 1
        let gen = reindexGeneration
        reindexTask?.cancel()
        statusLabel.stringValue = L("正在为 \(root.path) 建立内存高速索引…", "Building fast in-memory index for \(root.path)…")
        let engine = searchEngine
        reindexTask = Task { @MainActor [weak self] in
            let (count, ms) = await Task.detached(priority: .userInitiated) {
                let t0 = CFAbsoluteTimeGetCurrent()
                engine.buildIndex(rootURL: root, maxItems: 60_000)
                return (engine.indexedCount, (CFAbsoluteTimeGetCurrent() - t0) * 1000.0)
            }.value
            guard let self, !Task.isCancelled, self.reindexGeneration == gen else { return }
            let dbTotal = EverythingIndexService.shared.totalIndexedCount()
            if self.modeControl.selectedSegment == 0 {
                self.statusLabel.stringValue = String(format: L("智能综合就绪：当前目录 %d 项 (%.1f ms) + 全盘库 %d 项 + Spotlight + Vision（自动去重）", "Smart All ready: %d local (%.1f ms) + %d global + Spotlight + Vision (deduped)"), count, ms, dbTotal)
            } else {
                self.statusLabel.stringValue = String(format: L("已索引 %d 项 (耗时 %.1f ms) ｜ 支持 ext:  !排除  >大小  type:dir", "Indexed %d items (%.1f ms) | Supports ext:  !exclude  >size  type:dir"), count, ms)
            }
            self.runQuery()
        }
    }

    public func applyDefaultScope(_ scope: DefaultSearchScope) {
        let targetSeg = scope.segmentIndex
        if modeControl.selectedSegment != targetSeg {
            modeControl.selectedSegment = targetSeg
            modeChanged()
        }
    }

    public func showAndFocus() {
        window?.center()
        window?.makeKeyAndOrderFront(nil)
        window?.makeFirstResponder(searchField)
        if ThemeConfig.load().autoIndexOnSearch {
            let dir = rootURL
            EverythingIndexService.shared.indexDirectoryIfStale(dir, cooldownSeconds: 300) { [weak self] _, _ in
                Task { @MainActor [weak self] in
                    guard let self, self.window?.isVisible == true else { return }
                    self.runQuery()
                }
            }
        }
    }

    public func windowWillClose(_ notification: Notification) {
        spotlightService.cancel()
        queryDebounceWorkItem?.cancel()
        queryDebounceWorkItem = nil
        queryTask?.cancel()
        queryTask = nil
        reindexTask?.cancel()
        reindexTask = nil
    }

    public func purgeIndex() {
        spotlightService.cancel()
        queryDebounceWorkItem?.cancel()
        queryDebounceWorkItem = nil
        queryTask?.cancel()
        queryTask = nil
        reindexTask?.cancel()
        reindexTask = nil
        everythingIndexTask?.cancel()
        everythingIndexTask = nil
        searchEngine.clearIndex()
        displayHits = []
        tableView.reloadData()
    }

    @objc private func modeChanged() {
        spotlightService.cancel()
        let seg = modeControl.selectedSegment
        indexNowBtn.isHidden = !(seg == 0 || seg == 2)
        switch seg {
        case 0:
            searchField.placeholderString = L("智能综合搜索文件名、路径、正文、截图 OCR（支持 ext:mp4 / >10MB / !排除）… 回车打开 · ⌥回车定位", "Search filenames, paths, content & OCR (ext:mp4, >10MB, !exclude)… ↩ Open · ⌥↩ Reveal")
            if searchEngine.indexedCount == 0 { reindex(root: rootURL) }
            let cnt = EverythingIndexService.shared.totalIndexedCount()
            statusLabel.stringValue = L("智能综合模式：当前目录 \(searchEngine.indexedCount) 项 + 全盘库 \(cnt) 项 + Spotlight + Vision（自动去重）", "Smart All: \(searchEngine.indexedCount) local + \(cnt) global + Spotlight + Vision")
        case 1:
            searchField.placeholderString = L("当前目录毫秒级模糊搜索 (ext:mp4 / >10MB / !node_modules)…", "Instant fuzzy search in current folder (ext:mp4 / >10MB / !node_modules)…")
            if searchEngine.indexedCount == 0 { reindex(root: rootURL) }
        case 2:
            searchField.placeholderString = L("全盘 SQLite 极速路径检索（支持外置卷与隐藏文件，如 .gitignore / ext:pmx）…", "Fast SQLite path search across indexed drives (supports dotfiles & external volumes)…")
            let cnt = EverythingIndexService.shared.totalIndexedCount()
            statusLabel.stringValue = L("全盘 SQLite 索引库当前共 \(cnt) 条路径（点击右上角可将当前目录/卷加入实时监听）", "Global SQLite index has \(cnt) paths (click Index Folder to add current folder)")
        case 3:
            searchField.placeholderString = L("原生 macOS Spotlight 搜索（支持文件名、PDF/文档正文与文件备注）…", "Native macOS Spotlight search (filenames, document content & comments)…")
            statusLabel.stringValue = L("原生 Spotlight 异步全文检索就绪", "Native Spotlight async full-text search ready")
        case 4:
            searchField.placeholderString = L("输入中文或英文视觉概念 / 截图文字（如：小鸟、猫、发票、日落）…", "Search visual concepts or screenshot OCR text (e.g. cat, invoice, sunset)…")
            let cnt = VisionSemanticIndexer.shared.indexedImageCount()
            statusLabel.stringValue = L("Apple Vision 0-MB 语义库已索引 \(cnt) 张图片（可在偏好设置中添加要索引的文件夹）", "Apple Vision semantic index: \(cnt) images (configure folders in Preferences)")
        default: break
        }
        runQuery()
    }

    @objc private func triggerEverythingIndexForCurrentRoot() {
        guard everythingIndexTask == nil else { return }
        let dir = rootURL
        indexNowBtn.isEnabled = false
        statusLabel.stringValue = L("正在高速扫描并开启 FSEvents 实时索引监听：\(dir.path)…", "Indexing and starting live FSEvents monitor for \(dir.path)…")
        StatusBarTaskItem.post(StatusBarTaskItem(
            id: "global-fast-index",
            kind: L("索引", "Index"),
            title: L("全盘索引：\(dir.lastPathComponent)", "Global Index: \(dir.lastPathComponent)"),
            detail: dir.path,
            completed: 0,
            total: 0,
            fraction: -1.0,
            tone: .media
        ))
        everythingIndexTask = Task { @MainActor [weak self] in
            let (added, ms, total) = await Task.detached(priority: .userInitiated) {
                let t0 = CFAbsoluteTimeGetCurrent()
                let a = EverythingIndexService.shared.indexDirectory(dir, maxItems: 250_000, includeHidden: true)
                let elapsed = (CFAbsoluteTimeGetCurrent() - t0) * 1000.0
                return (a, elapsed, EverythingIndexService.shared.totalIndexedCount())
            }.value
            StatusBarTaskItem.post(StatusBarTaskItem(
                id: "global-fast-index",
                kind: L("索引", "Index"),
                title: L("全盘索引完成 (+\(added) 项)", "Global Indexing Complete (+\(added))"),
                detail: String(format: L("%.0f ms · 总计 %d 项", "%.0f ms · %d total"), ms, total),
                completed: added,
                total: max(1, added),
                fraction: 1.0,
                isFinished: true,
                tone: .success
            ))
            guard let self else { return }
            self.everythingIndexTask = nil
            self.indexNowBtn.isEnabled = true
            guard !Task.isCancelled else { return }
            self.statusLabel.stringValue = String(format: L("已纳入 %d 项 (%.0f ms) ｜ 全盘索引总库 %d 项（已开启 FSEvents 增量同步）", "Added %d items (%.0f ms) | Global index: %d total (FSEvents live sync active)"), added, ms, total)
            self.runQuery()
        }
    }

    public func controlTextDidChange(_ obj: Notification) {
        // 90ms 防抖，避免高频敲击触发主线程或 SQLite 查询风暴
        queryDebounceWorkItem?.cancel()
        let work = DispatchWorkItem { [weak self] in
            self?.runQuery()
        }
        queryDebounceWorkItem = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.09, execute: work)
    }

    public func control(_ control: NSControl, textView: NSTextView, doCommandBy commandSelector: Selector) -> Bool {
        if commandSelector == #selector(NSResponder.insertNewline(_:)) {
            let isOpt = NSApp.currentEvent?.modifierFlags.contains(.option) ?? false
            if isOpt {
                revealSelectedHit()
            } else {
                openSelectedHit()
            }
            return true
        }
        if commandSelector == #selector(NSResponder.cancelOperation(_:)) {
            window?.close()
            return true
        }
        if commandSelector == #selector(NSResponder.moveDown(_:)) {
            guard !displayHits.isEmpty else { return true }
            let next = min(displayHits.count - 1, max(0, tableView.selectedRow + 1))
            tableView.selectRowIndexes(IndexSet(integer: next), byExtendingSelection: false)
            tableView.scrollRowToVisible(next)
            return true
        }
        if commandSelector == #selector(NSResponder.moveUp(_:)) {
            guard !displayHits.isEmpty else { return true }
            let prev = max(0, tableView.selectedRow - 1)
            tableView.selectRowIndexes(IndexSet(integer: prev), byExtendingSelection: false)
            tableView.scrollRowToVisible(prev)
            return true
        }
        return false
    }

    @objc private func revealSelectedHit() {
        let row = tableView.selectedRow >= 0 ? tableView.selectedRow : 0
        guard row < displayHits.count else { return }
        let url = displayHits[row].url
        window?.orderOut(nil)
        if let onRevealURL {
            onRevealURL(url)
        } else {
            onOpenURL(url.deletingLastPathComponent())
        }
    }

    private func mapUnifiedHits(_ unified: [UnifiedSearchHit]) -> [DisplayHit] {
        unified.map { hit in
            let sub: String
            if let note = hit.visionNote, !note.isEmpty {
                sub = "\(note)  ·  \(hit.path)"
            } else {
                sub = hit.path
            }
            return DisplayHit(
                name: hit.name,
                path: hit.path,
                isDirectory: hit.isDirectory,
                subtitle: sub,
                sourceBadge: hit.sourceBadgeText
            )
        }
    }

    private func runQuery() {
        queryGeneration += 1
        let gen = queryGeneration
        let q = searchField.stringValue
        let trimmed = q.trimmingCharacters(in: .whitespacesAndNewlines)
        let seg = modeControl.selectedSegment
        spotlightService.cancel()
        queryTask?.cancel()
        queryTask = nil

        switch seg {
        case 0:
            // 智能综合模式：将 SQLite 全盘与 Vision 查询移至后台 Task，杜绝主线程同步阻塞
            let t0 = CFAbsoluteTimeGetCurrent()
            let fastHits = searchEngine.search(query: q, limit: 120)
            let capturedRoot = rootURL
            if trimmed.isEmpty {
                let stage1 = UnifiedSearchMerger.merge(
                    query: q,
                    currentFolderURL: capturedRoot,
                    fastHits: fastHits,
                    everythingHits: [],
                    spotlightHits: [],
                    visionHits: [],
                    limit: 160
                )
                let ms = (CFAbsoluteTimeGetCurrent() - t0) * 1000.0
                displayHits = mapUnifiedHits(stage1)
                statusLabel.stringValue = String(format: L("智能综合：当前目录 %d 项 (%.2f ms) ｜ 输入关键词自动融合全盘/Spotlight/OCR", "Smart All: %d local (%.2f ms) | Type to query Local + Global + Spotlight + OCR"), displayHits.count, ms)
                reloadSelection(preservingPath: nil)
                return
            }

            queryTask = Task { @MainActor [weak self] in
                let (everythingHits, visionHits, stage1, ms) = await Task.detached(priority: .userInitiated) {
                    let eHits = EverythingIndexService.shared.search(query: q, limit: 120)
                    let vHits = VisionSemanticIndexer.shared.indexedImageCount() == 0
                        ? []
                        : VisionSemanticIndexer.shared.search(query: q, limit: 60)
                    let mergedStage1 = UnifiedSearchMerger.merge(
                        query: q,
                        currentFolderURL: capturedRoot,
                        fastHits: fastHits,
                        everythingHits: eHits,
                        spotlightHits: [],
                        visionHits: vHits,
                        limit: 160
                    )
                    let elapsed = (CFAbsoluteTimeGetCurrent() - t0) * 1000.0
                    return (eHits, vHits, mergedStage1, elapsed)
                }.value
                guard let self, !Task.isCancelled, self.queryGeneration == gen, self.modeControl.selectedSegment == 0 else { return }

                self.displayHits = self.mapUnifiedHits(stage1)
                let rawTotal = fastHits.count + everythingHits.count + visionHits.count
                let deduped = max(0, rawTotal - stage1.count)
                let dedupText = deduped > 0 ? L(" · 已去重 \(deduped) 条", " · \(deduped) deduped") : ""
                self.statusLabel.stringValue = String(format: L("智能综合命中 %d 项 (%.2f ms%@) ｜ 正在同步补全 Spotlight…", "Smart All: %d hits (%.2f ms%@) | Fetching Spotlight…"), self.displayHits.count, ms, dedupText)
                self.reloadSelection(preservingPath: nil)

                // 阶段 2：异步 Spotlight 补全，合并去重后保持当前键盘选中行不跳动
                self.spotlightService.search(keyword: trimmed, limit: 80) { [weak self] spotHits in
                    guard let self, self.queryGeneration == gen, self.modeControl.selectedSegment == 0 else { return }
                    let selectedPath: String? = (self.tableView.selectedRow >= 0 && self.tableView.selectedRow < self.displayHits.count)
                        ? self.displayHits[self.tableView.selectedRow].path
                        : nil
                    let merged = UnifiedSearchMerger.merge(
                        query: q,
                        currentFolderURL: capturedRoot,
                        fastHits: fastHits,
                        everythingHits: everythingHits,
                        spotlightHits: spotHits,
                        visionHits: visionHits,
                        limit: 180
                    )
                    let totalRaw = fastHits.count + everythingHits.count + visionHits.count + spotHits.count
                    let totalDedup = max(0, totalRaw - merged.count)
                    self.displayHits = self.mapUnifiedHits(merged)
                    let dText = totalDedup > 0 ? L("（已智能去重 \(totalDedup) 条重复项）", " (\(totalDedup) duplicates removed)") : L("（零重复）", " (0 duplicates)")
                    self.statusLabel.stringValue = String(format: L("智能综合命中 %d 项%@ ｜ 本地 %.1f ms + Spotlight 已补全", "Smart All: %d hits%@ | Local %.1f ms + Spotlight done"), merged.count, dText, ms)
                    self.reloadSelection(preservingPath: selectedPath)
                }
            }

        case 1:
            let t0 = CFAbsoluteTimeGetCurrent()
            let hits = searchEngine.search(query: q, limit: 150)
            let ms = (CFAbsoluteTimeGetCurrent() - t0) * 1000.0
            displayHits = hits.map {
                DisplayHit(name: $0.candidate.name, path: $0.candidate.url.path, isDirectory: $0.candidate.isDirectory, subtitle: $0.candidate.url.path, sourceBadge: L("当前目录", "Current Folder"))
            }
            statusLabel.stringValue = String(format: L("命中 %d 项 (检索 %.2f ms) ｜ 当前目录索引 %d 项", "%d hits (%.2f ms) | %d items indexed"), displayHits.count, ms, searchEngine.indexedCount)
            reloadSelection(preservingPath: nil)

        case 2:
            let t0 = CFAbsoluteTimeGetCurrent()
            queryTask = Task { @MainActor [weak self] in
                let (hits, total, ms) = await Task.detached(priority: .userInitiated) {
                    let h = EverythingIndexService.shared.search(query: q, limit: 150)
                    let tot = EverythingIndexService.shared.totalIndexedCount()
                    return (h, tot, (CFAbsoluteTimeGetCurrent() - t0) * 1000.0)
                }.value
                guard let self, !Task.isCancelled, self.queryGeneration == gen, self.modeControl.selectedSegment == 2 else { return }
                self.displayHits = hits.map {
                    DisplayHit(name: $0.name, path: $0.path, isDirectory: $0.isDirectory, subtitle: $0.path, sourceBadge: L("全盘索引", "Global Index"))
                }
                self.statusLabel.stringValue = String(format: L("全盘索引命中 %d 项 (%.2f ms) ｜ SQLite 总库 %d 项", "Global Index: %d hits (%.2f ms) | %d total"), self.displayHits.count, ms, total)
                self.reloadSelection(preservingPath: nil)
            }

        case 3:
            if trimmed.isEmpty {
                displayHits = []
                reloadSelection(preservingPath: nil)
                return
            }
            statusLabel.stringValue = L("Spotlight 正在异步检索「\(trimmed)」…", "Spotlight searching \"\(trimmed)\"…")
            spotlightService.search(keyword: trimmed, limit: 100) { [weak self] hits in
                guard let self, self.queryGeneration == gen, self.modeControl.selectedSegment == 3 else { return }
                self.displayHits = hits.map {
                    DisplayHit(name: $0.name, path: $0.path, isDirectory: $0.isDirectory, subtitle: $0.path, sourceBadge: "Spotlight")
                }
                self.statusLabel.stringValue = L("Spotlight 命中 \(hits.count) 项", "Spotlight: \(hits.count) hits")
                self.reloadSelection(preservingPath: nil)
            }

        case 4:
            let t0 = CFAbsoluteTimeGetCurrent()
            queryTask = Task { @MainActor [weak self] in
                let (hits, totalImages, ms) = await Task.detached(priority: .userInitiated) {
                    let h = VisionSemanticIndexer.shared.search(query: q, limit: 80)
                    let cnt = VisionSemanticIndexer.shared.indexedImageCount()
                    return (h, cnt, (CFAbsoluteTimeGetCurrent() - t0) * 1000.0)
                }.value
                guard let self, !Task.isCancelled, self.queryGeneration == gen, self.modeControl.selectedSegment == 4 else { return }
                self.displayHits = hits.map {
                    let tagInfo = [$0.matchedLabels.isEmpty ? nil : L("视觉: \($0.matchedLabels)", "Vision: \($0.matchedLabels)"), $0.ocrSnippet.isEmpty ? nil : "OCR: \($0.ocrSnippet)"]
                        .compactMap { $0 }.joined(separator: " ｜ ")
                    return DisplayHit(name: $0.name, path: $0.path, isDirectory: false, subtitle: tagInfo.isEmpty ? $0.path : tagInfo, sourceBadge: "Vision")
                }
                self.statusLabel.stringValue = String(format: L("Vision 语义/OCR 命中 %d 项 (%.2f ms) ｜ 已索引 %d 张图", "Vision Semantic/OCR: %d hits (%.2f ms) | %d images indexed"), self.displayHits.count, ms, totalImages)
                self.reloadSelection(preservingPath: nil)
            }

        default: break
        }
    }

    private func reloadSelection(preservingPath: String?) {
        tableView.reloadData()
        guard !displayHits.isEmpty else { return }
        if let preservingPath,
           let idx = displayHits.firstIndex(where: { $0.path == preservingPath }) {
            tableView.selectRowIndexes(IndexSet(integer: idx), byExtendingSelection: false)
        } else {
            tableView.selectRowIndexes(IndexSet(integer: 0), byExtendingSelection: false)
        }
    }

    @objc private func openSelectedHit() {
        let row = tableView.selectedRow >= 0 ? tableView.selectedRow : 0
        guard row < displayHits.count else { return }
        let url = displayHits[row].url
        window?.orderOut(nil)
        onOpenURL(url)
    }

    public func numberOfRows(in tableView: NSTableView) -> Int {
        displayHits.count
    }

    public func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        let hit = displayHits[row]
        let cell = NSView(frame: NSRect(x: 0, y: 0, width: 670, height: 38))

        let hasBadge = (hit.sourceBadge != nil && !(hit.sourceBadge?.isEmpty ?? true))
        let badgeWidth: CGFloat = hasBadge ? 148 : 0

        let title = NSTextField(labelWithString: "\(hit.isDirectory ? "📁" : "📄") \(hit.name)")
        title.font = .systemFont(ofSize: 13, weight: .medium)
        title.frame = NSRect(x: 6, y: 18, width: 656 - badgeWidth, height: 17)
        title.lineBreakMode = .byTruncatingMiddle
        cell.addSubview(title)

        if let badgeText = hit.sourceBadge, !badgeText.isEmpty {
            let badge = NSTextField(labelWithString: badgeText)
            badge.font = .systemFont(ofSize: 9.5, weight: .semibold)
            badge.textColor = .controlAccentColor
            badge.alignment = .right
            badge.lineBreakMode = .byTruncatingTail
            badge.frame = NSRect(x: 664 - badgeWidth, y: 20, width: badgeWidth - 6, height: 14)
            cell.addSubview(badge)
        }

        let path = NSTextField(labelWithString: hit.subtitle)
        path.font = .systemFont(ofSize: 10)
        path.textColor = .secondaryLabelColor
        path.frame = NSRect(x: 24, y: 2, width: 638, height: 14)
        path.lineBreakMode = .byTruncatingMiddle
        cell.addSubview(path)

        return cell
    }
}
