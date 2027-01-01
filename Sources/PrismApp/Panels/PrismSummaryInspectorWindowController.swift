import AppKit
import Darwin
import Foundation
import PrismCore

/// 多选汇总简介窗口（⌃⌘I 或多选时 ⌘I）：单张紧凑统计卡片 + 异步逻辑/占盘体积汇总 + 批量文件防误删锁定开关
@MainActor
public final class PrismSummaryInspectorWindowController: NSWindowController, NSWindowDelegate {
    private let urls: [URL]
    private let onMetadataChanged: (() -> Void)?
    private var calcTask: Task<Void, Never>?

    private let titleLabel = NSTextField(labelWithString: "")
    private let subtitleLabel = NSTextField(labelWithString: "")
    private let sizeValueLabel = NSTextField(labelWithString: "")
    private let diskValueLabel = NSTextField(labelWithString: "")
    private let cloudNoticeLabel = NSTextField(labelWithString: "")
    private let parentValueLabel = NSTextField(labelWithString: "")
    private let kindsValueLabel = NSTextField(wrappingLabelWithString: "")
    private let lockCheckbox = NSButton(checkboxWithTitle: "", target: nil, action: nil)
    private let lockStatusLabel = NSTextField(labelWithString: "")

    public init(urls: [URL], onMetadataChanged: (() -> Void)? = nil) {
        self.urls = urls
        self.onMetadataChanged = onMetadataChanged
        let panel = NSPanel(
            contentRect: NSRect(x: 0, y: 0, width: 440, height: 320),
            styleMask: [.titled, .closable, .utilityWindow],
            backing: .buffered,
            defer: false
        )
        panel.title = L("汇总简介", "Get Summary Info")
        panel.isFloatingPanel = false
        panel.isReleasedWhenClosed = false
        super.init(window: panel)
        panel.delegate = self
        setupUI()
        refreshLockState()
        startAsyncSummaryCalculation()
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    public func windowWillClose(_ notification: Notification) {
        calcTask?.cancel()
        calcTask = nil
    }

    private func setupUI() {
        guard let content = window?.contentView else { return }

        let root = NSStackView()
        root.orientation = .vertical
        root.alignment = .leading
        root.spacing = 12
        root.edgeInsets = NSEdgeInsets(top: 16, left: 18, bottom: 16, right: 18)
        root.translatesAutoresizingMaskIntoConstraints = false
        content.addSubview(root)

        NSLayoutConstraint.activate([
            root.topAnchor.constraint(equalTo: content.topAnchor),
            root.leadingAnchor.constraint(equalTo: content.leadingAnchor),
            root.trailingAnchor.constraint(equalTo: content.trailingAnchor),
            root.bottomAnchor.constraint(equalTo: content.bottomAnchor)
        ])

        // 顶部图标与计数标题
        let headerRow = NSStackView()
        headerRow.orientation = .horizontal
        headerRow.alignment = .centerY
        headerRow.spacing = 12

        let iconView = NSImageView()
        iconView.image = NSImage(systemSymbolName: "doc.on.doc.fill", accessibilityDescription: nil)
        iconView.contentTintColor = .controlAccentColor
        iconView.translatesAutoresizingMaskIntoConstraints = false
        iconView.widthAnchor.constraint(equalToConstant: 36).isActive = true
        iconView.heightAnchor.constraint(equalToConstant: 36).isActive = true

        let titleCol = NSStackView()
        titleCol.orientation = .vertical
        titleCol.alignment = .leading
        titleCol.spacing = 2

        titleLabel.font = .systemFont(ofSize: 15, weight: .semibold)
        titleLabel.stringValue = L("已选 \(urls.count) 个项目", "\(urls.count) Selected Items")
        subtitleLabel.font = .systemFont(ofSize: 12)
        subtitleLabel.textColor = .secondaryLabelColor
        subtitleLabel.stringValue = L("正在统计体积与类型分布…", "Calculating size & kind distribution…")

        titleCol.addArrangedSubview(titleLabel)
        titleCol.addArrangedSubview(subtitleLabel)
        headerRow.addArrangedSubview(iconView)
        headerRow.addArrangedSubview(titleCol)
        root.addArrangedSubview(headerRow)

        let sep1 = NSBox()
        sep1.boxType = .separator
        sep1.translatesAutoresizingMaskIntoConstraints = false
        root.addArrangedSubview(sep1)
        sep1.widthAnchor.constraint(equalTo: root.widthAnchor, constant: -36).isActive = true

        // 统计明细网格
        func makeInfoRow(label: String, valueView: NSView) -> NSStackView {
            let row = NSStackView()
            row.orientation = .horizontal
            row.alignment = .top
            row.spacing = 10
            let lbl = NSTextField(labelWithString: label)
            lbl.font = .systemFont(ofSize: 12, weight: .medium)
            lbl.textColor = .secondaryLabelColor
            lbl.alignment = .right
            lbl.translatesAutoresizingMaskIntoConstraints = false
            lbl.widthAnchor.constraint(equalToConstant: 108).isActive = true
            row.addArrangedSubview(lbl)
            row.addArrangedSubview(valueView)
            return row
        }

        sizeValueLabel.font = .monospacedDigitSystemFont(ofSize: 12, weight: .regular)
        sizeValueLabel.stringValue = L("计算中…", "Calculating…")
        diskValueLabel.font = .monospacedDigitSystemFont(ofSize: 12, weight: .regular)
        diskValueLabel.stringValue = L("计算中…", "Calculating…")

        parentValueLabel.font = .systemFont(ofSize: 12)
        parentValueLabel.lineBreakMode = .byTruncatingMiddle
        parentValueLabel.isSelectable = true
        parentValueLabel.stringValue = computeCommonParentDisplay()

        kindsValueLabel.font = .systemFont(ofSize: 12)
        kindsValueLabel.textColor = .labelColor
        kindsValueLabel.maximumNumberOfLines = 3
        kindsValueLabel.stringValue = "—"

        cloudNoticeLabel.font = .systemFont(ofSize: 11)
        cloudNoticeLabel.textColor = .systemOrange
        cloudNoticeLabel.isHidden = true

        root.addArrangedSubview(makeInfoRow(label: L("逻辑总大小：", "Logical Size:"), valueView: sizeValueLabel))
        root.addArrangedSubview(makeInfoRow(label: L("实际占盘：", "On Disk:"), valueView: diskValueLabel))
        root.addArrangedSubview(cloudNoticeLabel)
        root.addArrangedSubview(makeInfoRow(label: L("共同位置：", "Location:"), valueView: parentValueLabel))
        root.addArrangedSubview(makeInfoRow(label: L("类型分布：", "Kinds:"), valueView: kindsValueLabel))

        let sep2 = NSBox()
        sep2.boxType = .separator
        sep2.translatesAutoresizingMaskIntoConstraints = false
        root.addArrangedSubview(sep2)
        sep2.widthAnchor.constraint(equalTo: root.widthAnchor, constant: -36).isActive = true

        // 批量防误删锁定开关（UF_IMMUTABLE 三态复选框）
        lockCheckbox.title = L("已锁定（防误删 / UF_IMMUTABLE）", "Locked (Prevent Deletion / UF_IMMUTABLE)")
        lockCheckbox.allowsMixedState = true
        lockCheckbox.target = self
        lockCheckbox.action = #selector(toggleBatchLock)
        root.addArrangedSubview(lockCheckbox)

        lockStatusLabel.font = .systemFont(ofSize: 11)
        lockStatusLabel.textColor = .secondaryLabelColor
        lockStatusLabel.stringValue = ""
        root.addArrangedSubview(lockStatusLabel)
    }

    private func computeCommonParentDisplay() -> String {
        let parents = Set(urls.map { $0.deletingLastPathComponent().standardizedFileURL.path })
        let mode = ThemeConfig.load().pathPrivacyMode
        if parents.count == 1, let only = parents.first {
            return PathPrivacyFormatter.displayPath(only, mode: mode)
        }
        return L("多个文件夹（\(parents.count) 处）", "Multiple Folders (\(parents.count))")
    }

    private func refreshLockState() {
        var lockedCount = 0
        for u in urls {
            if FileOperationQueue.isUserImmutable(u) {
                lockedCount += 1
            }
        }
        if lockedCount == 0 {
            lockCheckbox.state = .off
        } else if lockedCount == urls.count {
            lockCheckbox.state = .on
        } else {
            lockCheckbox.state = .mixed
        }
    }

    @objc private func toggleBatchLock() {
        let targetLocked: Bool
        if lockCheckbox.state == .mixed {
            targetLocked = true
            lockCheckbox.state = .on
        } else {
            targetLocked = (lockCheckbox.state == .on)
        }
        let res = FileOperationQueue.setUserImmutable(targetLocked, for: urls)
        refreshLockState()
        if res.failed.isEmpty {
            lockStatusLabel.textColor = .secondaryLabelColor
            lockStatusLabel.stringValue = targetLocked
                ? L("已锁定 \(res.succeeded) 个项目。", "Locked \(res.succeeded) item(s).")
                : L("已解锁 \(res.succeeded) 个项目。", "Unlocked \(res.succeeded) item(s).")
        } else {
            lockStatusLabel.textColor = .systemRed
            let firstErr = res.failed.first?.1.localizedDescription ?? ""
            lockStatusLabel.stringValue = L(
                "部分失败（成功 \(res.succeeded)，失败 \(res.failed.count)）：\(firstErr)",
                "Partially failed (\(res.succeeded) succeeded, \(res.failed.count) failed): \(firstErr)"
            )
            NSSound.beep()
        }
        onMetadataChanged?()
    }

    private func startAsyncSummaryCalculation() {
        let targetURLs = urls
        calcTask = Task.detached(priority: .userInitiated) {
            let fm = FileManager.default
            var fileCount = 0
            var folderCount = 0
            var logicalTotal: Int64 = 0
            var diskTotal: Int64 = 0
            var skippedCloud = 0
            var kindCounts: [String: Int] = [:]

            func accumulateSingle(_ url: URL) {
                if CloudGuard.isDatalessOrSymlinkTargetDataless(url) {
                    skippedCloud += 1
                    return
                }
                var st = stat()
                guard lstat(url.path, &st) == 0 else { return }
                let modeType = st.st_mode & S_IFMT
                if modeType == S_IFREG {
                    logicalTotal += Int64(st.st_size)
                    diskTotal += Int64(st.st_blocks) * 512
                }
            }

            for u in targetURLs {
                if Task.isCancelled { return }
                if CloudGuard.isDatalessOrSymlinkTargetDataless(u) {
                    skippedCloud += 1
                    continue
                }
                var st = stat()
                guard lstat(u.path, &st) == 0 else { continue }
                let modeType = st.st_mode & S_IFMT
                if modeType == S_IFLNK {
                    fileCount += 1
                    kindCounts[L("符号链接", "Symlink"), default: 0] += 1
                    continue
                }
                if modeType == S_IFDIR {
                    folderCount += 1
                    kindCounts[L("文件夹", "Folder"), default: 0] += 1
                    if let enumerator = fm.enumerator(
                        at: u,
                        includingPropertiesForKeys: nil,
                        options: []
                    ) {
                        while let obj = enumerator.nextObject() {
                            if Task.isCancelled { return }
                            if let child = obj as? URL {
                                accumulateSingle(child)
                            }
                        }
                    }
                } else {
                    fileCount += 1
                    let ext = u.pathExtension.uppercased()
                    let k = ext.isEmpty ? L("无扩展名文件", "Plain File") : ext
                    kindCounts[k, default: 0] += 1
                    accumulateSingle(u)
                }
            }

            let topKinds = kindCounts
                .sorted { $0.value > $1.value }
                .prefix(5)
                .map { "\($0.key) ×\($0.value)" }
                .joined(separator: " · ")

            let finalFiles = fileCount
            let finalFolders = folderCount
            let finalLogical = logicalTotal
            let finalDisk = diskTotal
            let finalSkipped = skippedCloud
            let finalKinds = topKinds.isEmpty ? "—" : topKinds

            await MainActor.run { [weak self] in
                guard let self else { return }
                let bf = ByteCountFormatter()
                bf.countStyle = .file
                self.subtitleLabel.stringValue = L(
                    "\(finalFiles) 个文件，\(finalFolders) 个文件夹",
                    "\(finalFiles) file(s), \(finalFolders) folder(s)"
                )
                self.sizeValueLabel.stringValue = "\(bf.string(fromByteCount: finalLogical)) (\(finalLogical) B)"
                self.diskValueLabel.stringValue = bf.string(fromByteCount: finalDisk)
                self.kindsValueLabel.stringValue = finalKinds
                if finalSkipped > 0 {
                    self.cloudNoticeLabel.isHidden = false
                    self.cloudNoticeLabel.stringValue = L(
                        "已跳过 \(finalSkipped) 个仅云端 iCloud 占位文件（未触发下载）",
                        "Skipped \(finalSkipped) cloud-only iCloud placeholder(s) (no download triggered)"
                    )
                }
            }
        }
    }
}
