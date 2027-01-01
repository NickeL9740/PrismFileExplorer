import Foundation
import AppKit
import PrismCore

/// 详细属性面板 (⌘I)：原生 macOS 颜色标签 + 系统备注实时编辑 + 定时清理标记 + 视频/音频/图片深度媒体信息卡片
@MainActor
public final class UltraInspectorWindowController: NSWindowController {
    private let fileURL: URL
    private let useFFprobe: Bool
    private let onMetadataChanged: (() -> Void)?

    private let scrollView = NSScrollView()
    private let stackView = NSStackView()

    // Interactive controls
    private let headerIconView = NSImageView()
    private weak var pathValueLabel: NSTextField?
    private var lastPermissionsItem: FileItem?
    private var resetCustomIconBtn: NSButton?
    private let customIconStatusLabel = NSTextField(labelWithString: "")
    private var tagButtons: [FinderTagColor: NSButton] = [:]
    private let currentTagsLabel = NSTextField(labelWithString: "")
    private let customTagField = NSTextField()
    private let commentTextView = NSTextView()
    private let cleanupStatusLabel = NSTextField(labelWithString: "")
    private let smbStatusLabel = NSTextField(labelWithString: L("正在检测 SMB 共享状态…", "Checking SMB sharing status…"))
    private let smbAddressLabel = NSTextField(labelWithString: "")
    private var currentSMBAddress: String?
    private let shaLabel = NSTextField(labelWithString: L("未计算", "Not computed"))
    private let chmodField = NSTextField()
    private let chmodStatusLabel = NSTextField(labelWithString: "")
    private let mediaContainerStack = NSStackView()
    private weak var rawMetadataScrollView: NSScrollView?
    private weak var rawMetadataToggleBtn: NSButton?
    private var rawMetadataTotalCount: Int = 0

    public init(fileURL: URL, useFFprobe: Bool, onMetadataChanged: (() -> Void)? = nil) {
        self.fileURL = fileURL
        self.useFFprobe = useFFprobe
        self.onMetadataChanged = onMetadataChanged

        let panel = NSPanel(
            contentRect: NSRect(x: 0, y: 0, width: 560, height: 700),
            styleMask: [.titled, .closable, .resizable, .utilityWindow],
            backing: .buffered,
            defer: false
        )
        panel.title = L("详细属性 (⌘I) — \(fileURL.lastPathComponent)", "Get Info (⌘I) — \(fileURL.lastPathComponent)")
        panel.minSize = NSSize(width: 480, height: 520)
        super.init(window: panel)
        setupUI()
        loadInitialMetadata()
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleLanguageChanged),
            name: LocalizationManager.didChangeNotification,
            object: nil
        )
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleThemeChanged(_:)),
            name: ThemeConfig.didChangeNotification,
            object: nil
        )
    }

    @objc private func handleThemeChanged(_ note: Notification) {
        let mode = (note.object as? ThemeConfig)?.pathPrivacyMode ?? ThemeConfig.load().pathPrivacyMode
        refreshPrivacySensitiveLabels(mode: mode)
    }

    private func refreshPrivacySensitiveLabels(mode: PathPrivacyMode) {
        pathValueLabel?.stringValue = PathPrivacyFormatter.displayPath(fileURL.path, mode: mode)
        let item = lastPermissionsItem ?? FileItem.from(url: fileURL, includePosix: true)
        chmodStatusLabel.stringValue = formattedPermissionsLine(for: item, mode: mode)
    }

    private func formattedPermissionsLine(for item: FileItem, mode: PathPrivacyMode) -> String {
        let shownOwner = PathPrivacyFormatter.displayUsername(item.ownerName, mode: mode)
        return L(
            "当前权限：\(item.permissionsSymbolic)  (\(item.permissionsOctal))  ·  属主：\(shownOwner):\(item.groupName)",
            "Permissions: \(item.permissionsSymbolic)  (\(item.permissionsOctal))  ·  Owner: \(shownOwner):\(item.groupName)"
        )
    }

    deinit {
        NotificationCenter.default.removeObserver(self)
    }

    @objc private func handleLanguageChanged() {
        window?.title = L("详细属性 (⌘I) — \(fileURL.lastPathComponent)", "Get Info (⌘I) — \(fileURL.lastPathComponent)")
        stackView.arrangedSubviews.forEach { view in
            stackView.removeArrangedSubview(view)
            view.removeFromSuperview()
        }
        buildHeaderCard()
        buildColorTagsCard()
        buildCommentCard()
        buildSMBSharingCardIfDirectory()
        buildScheduledCleanupCard()
        buildMediaCardContainer()
        buildHashAndActionsCard()
        loadInitialMetadata()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    private func setupUI() {
        guard let root = window?.contentView else { return }

        scrollView.translatesAutoresizingMaskIntoConstraints = false
        scrollView.hasVerticalScroller = true
        scrollView.drawsBackground = false
        root.addSubview(scrollView)

        let docView = FlippedContentView()
        docView.translatesAutoresizingMaskIntoConstraints = false
        scrollView.documentView = docView

        stackView.orientation = .vertical
        stackView.alignment = .leading
        stackView.spacing = 12
        stackView.edgeInsets = NSEdgeInsets(top: 14, left: 16, bottom: 18, right: 16)
        stackView.translatesAutoresizingMaskIntoConstraints = false
        docView.addSubview(stackView)

        NSLayoutConstraint.activate([
            scrollView.topAnchor.constraint(equalTo: root.topAnchor),
            scrollView.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            scrollView.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            scrollView.bottomAnchor.constraint(equalTo: root.bottomAnchor),

            docView.topAnchor.constraint(equalTo: scrollView.contentView.topAnchor),
            docView.leadingAnchor.constraint(equalTo: scrollView.contentView.leadingAnchor),
            docView.trailingAnchor.constraint(equalTo: scrollView.contentView.trailingAnchor),
            docView.widthAnchor.constraint(equalTo: scrollView.widthAnchor),

            stackView.topAnchor.constraint(equalTo: docView.topAnchor),
            stackView.leadingAnchor.constraint(equalTo: docView.leadingAnchor),
            stackView.trailingAnchor.constraint(equalTo: docView.trailingAnchor),
            stackView.bottomAnchor.constraint(equalTo: docView.bottomAnchor)
        ])

        buildHeaderCard()
        buildColorTagsCard()
        buildCommentCard()
        buildSMBSharingCardIfDirectory()
        buildScheduledCleanupCard()
        buildMediaCardContainer()
        buildHashAndActionsCard()
    }

    // MARK: - Cards
    private func makeCard(title: String? = nil) -> NSStackView {
        let card = NSStackView()
        card.orientation = .vertical
        card.alignment = .leading
        card.spacing = 8
        card.edgeInsets = NSEdgeInsets(top: 12, left: 14, bottom: 12, right: 14)
        card.wantsLayer = true
        card.layer?.cornerRadius = 10
        card.layer?.backgroundColor = NSColor.controlBackgroundColor.withAlphaComponent(0.65).cgColor
        card.layer?.borderWidth = 1
        card.layer?.borderColor = NSColor.separatorColor.withAlphaComponent(0.35).cgColor
        card.translatesAutoresizingMaskIntoConstraints = false

        stackView.addArrangedSubview(card)
        card.widthAnchor.constraint(equalTo: stackView.widthAnchor, constant: -32).isActive = true

        if let title {
            let lbl = NSTextField(labelWithString: title)
            lbl.font = .systemFont(ofSize: 12, weight: .semibold)
            lbl.textColor = .secondaryLabelColor
            card.addArrangedSubview(lbl)
        }
        return card
    }

    private func buildHeaderCard() {
        let card = makeCard()
        let item = FileItem.from(url: fileURL, includePosix: true, includeComment: true)
        let isDataless = CloudGuard.isDatalessOrSymlinkTargetDataless(fileURL)

        let row = NSStackView()
        row.orientation = .horizontal
        row.alignment = .centerY
        row.spacing = 12

        headerIconView.image = NSWorkspace.shared.icon(forFile: fileURL.path)
        headerIconView.imageScaling = .scaleProportionallyUpOrDown
        headerIconView.translatesAutoresizingMaskIntoConstraints = false
        headerIconView.widthAnchor.constraint(equalToConstant: 52).isActive = true
        headerIconView.heightAnchor.constraint(equalToConstant: 52).isActive = true
        row.addArrangedSubview(headerIconView)

        let infoCol = NSStackView()
        infoCol.orientation = .vertical
        infoCol.alignment = .leading
        infoCol.spacing = 3

        let nameLbl = NSTextField(labelWithString: item.name)
        nameLbl.font = .systemFont(ofSize: 15, weight: .bold)
        nameLbl.lineBreakMode = .byTruncatingMiddle
        infoCol.addArrangedSubview(nameLbl)

        let allocStr = ByteCountFormatter.string(fromByteCount: item.allocatedSize, countStyle: .file)
        let cloudTag = isDataless ? L("☁️ 仅云端占位 (SF_DATALESS)", "☁️ Cloud-Only Placeholder (SF_DATALESS)") : L("💾 本地已就绪", "💾 Available Locally")
        let bundleVersionInfo: FileItem.BundleVersionInfo? = item.isPackage ? FileItem.bundleVersionInfo(for: fileURL) : nil
        let versionBadge = bundleVersionInfo.map { L("版本 \($0.compactDisplayString)  ·  ", "Version \($0.compactDisplayString)  ·  ") } ?? ""
        let subLbl = NSTextField(labelWithString: L("\(item.kindDescription)  ·  \(versionBadge)\(item.formattedSize)（磁盘占用 \(allocStr)） ·  \(cloudTag)", "\(item.kindDescription)  ·  \(versionBadge)\(item.formattedSize) (\(allocStr) on disk) ·  \(cloudTag)"))
        subLbl.font = .systemFont(ofSize: 11.5)
        subLbl.textColor = .secondaryLabelColor
        infoCol.addArrangedSubview(subLbl)

        let skipHeavyRoots: Set<String> = ["/", "/Volumes", "/System", "/Library", "/usr", "/private"]
        if item.isDirectory && !item.isPackage && !item.isSymlink && !skipHeavyRoots.contains(fileURL.standardizedFileURL.path) {
            let targetURL = fileURL
            let kindDesc = item.kindDescription
            Task { @MainActor [weak subLbl] in
                guard let detailed = await Task.detached(priority: .utility, operation: {
                    PackageSizeCache.shared.computeDirectorySizeDetailed(for: targetURL)
                }).value else { return }
                let logicalStr = ByteCountFormatter.string(fromByteCount: detailed.logical, countStyle: .file)
                let physStr = ByteCountFormatter.string(fromByteCount: detailed.physical, countStyle: .file)
                subLbl?.stringValue = L("\(kindDesc)  ·  \(versionBadge)\(logicalStr)（磁盘占用 \(physStr)） ·  \(cloudTag)", "\(kindDesc)  ·  \(versionBadge)\(logicalStr) (\(physStr) on disk) ·  \(cloudTag)")
            }
        }

        let privacyMode = ThemeConfig.load().pathPrivacyMode
        let pathLbl = NSTextField(labelWithString: PathPrivacyFormatter.displayPath(fileURL.path, mode: privacyMode))
        pathLbl.font = .monospacedSystemFont(ofSize: 10.5, weight: .regular)
        pathLbl.textColor = .tertiaryLabelColor
        pathLbl.lineBreakMode = .byTruncatingMiddle
        pathLbl.isSelectable = true
        pathValueLabel = pathLbl
        infoCol.addArrangedSubview(pathLbl)

        row.addArrangedSubview(infoCol)
        card.addArrangedSubview(row)

        if let bundleVersionInfo {
            var bundleParts: [String] = [L("版本：\(bundleVersionInfo.displayString)", "Version: \(bundleVersionInfo.displayString)")]
            if let bid = bundleVersionInfo.bundleIdentifier {
                bundleParts.append(L("标识符：\(bid)", "Bundle ID: \(bid)"))
            }
            if let minOS = bundleVersionInfo.minimumOSVersion {
                bundleParts.append(L("最低系统：macOS \(minOS)", "Minimum OS: macOS \(minOS)"))
            }
            let bundleLine = NSTextField(wrappingLabelWithString: bundleParts.joined(separator: "   ｜   "))
            bundleLine.font = .monospacedSystemFont(ofSize: 11, weight: .medium)
            bundleLine.textColor = .labelColor
            bundleLine.isSelectable = true
            card.addArrangedSubview(bundleLine)
        }

        let df = DateFormatter()
        df.dateFormat = "yyyy-MM-dd HH:mm:ss"
        let accessDate = (try? fileURL.resourceValues(forKeys: [.contentAccessDateKey]))?.contentAccessDate
        let metaLine = NSTextField(wrappingLabelWithString:
            L("修改：\(item.modificationDate.map { df.string(from: $0) } ?? "--")   ｜   创建：\(item.creationDate.map { df.string(from: $0) } ?? "--")   ｜   上次访问：\(accessDate.map { df.string(from: $0) } ?? "--")\n权限：\(item.permissionsSymbolic) (\(item.permissionsOctal))", "Modified: \(item.modificationDate.map { df.string(from: $0) } ?? "--")   |   Created: \(item.creationDate.map { df.string(from: $0) } ?? "--")   |   Last Opened: \(accessDate.map { df.string(from: $0) } ?? "--")\nPermissions: \(item.permissionsSymbolic) (\(item.permissionsOctal))")
        )
        metaLine.font = .monospacedSystemFont(ofSize: 10.5, weight: .regular)
        metaLine.textColor = .secondaryLabelColor
        card.addArrangedSubview(metaLine)

        // 自定义图标操作行
        let iconActionRow = NSStackView()
        iconActionRow.orientation = .horizontal
        iconActionRow.alignment = .centerY
        iconActionRow.spacing = 8

        let pickIconBtn = NSButton(title: L("更换自定义图标…", "Choose Custom Icon…"), target: self, action: #selector(chooseCustomIcon))
        pickIconBtn.bezelStyle = .rounded
        pickIconBtn.controlSize = .small
        iconActionRow.addArrangedSubview(pickIconBtn)

        let pasteIconBtn = NSButton(title: L("粘贴剪贴板图标", "Paste Clipboard Icon"), target: self, action: #selector(pasteCustomIcon))
        pasteIconBtn.bezelStyle = .rounded
        pasteIconBtn.controlSize = .small
        iconActionRow.addArrangedSubview(pasteIconBtn)

        let resetBtn = NSButton(title: L("还原默认图标", "Reset Default Icon"), target: self, action: #selector(resetCustomIcon))
        resetBtn.bezelStyle = .rounded
        resetBtn.controlSize = .small
        resetBtn.isEnabled = CustomIconService.shared.hasCustomIcon(at: fileURL)
        resetCustomIconBtn = resetBtn
        iconActionRow.addArrangedSubview(resetBtn)

        customIconStatusLabel.font = .systemFont(ofSize: 10.5)
        customIconStatusLabel.textColor = .secondaryLabelColor
        customIconStatusLabel.stringValue = CustomIconService.shared.hasCustomIcon(at: fileURL) ? L("已设自定义图标", "Custom Icon Set") : ""
        iconActionRow.addArrangedSubview(customIconStatusLabel)
        card.addArrangedSubview(iconActionRow)
    }

    @objc private func chooseCustomIcon() {
        let panel = NSOpenPanel()
        panel.title = L("选择自定义图标图片", "Choose Custom Icon Image")
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        panel.allowedContentTypes = [.image]
        guard panel.runModal() == .OK, let imgURL = panel.url else { return }
        if CloudGuard.isDatalessOrSymlinkTargetDataless(imgURL) {
            customIconStatusLabel.stringValue = L("该图片仅在云端，请先下载到本地", "This image is cloud-only; download it locally first")
            customIconStatusLabel.textColor = .systemOrange
            return
        }
        let resolution = ThemeConfig.load().customCoverIconResolution
        guard let img = CustomIconService.shared.decodeImageDownsampled(at: imgURL, maxPixelSize: resolution) ?? NSImage(contentsOf: imgURL) else {
            customIconStatusLabel.stringValue = L("无法读取该图片", "Unable to read this image")
            customIconStatusLabel.textColor = .systemRed
            return
        }
        applyCustomIconImage(img, resolution: resolution)
    }

    @objc private func pasteCustomIcon() {
        let pb = NSPasteboard.general
        var pastedImage: NSImage? = NSImage(pasteboard: pb)
        if pastedImage == nil, let urls = pb.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL], let first = urls.first {
            if CloudGuard.isDatalessOrSymlinkTargetDataless(first) {
                customIconStatusLabel.stringValue = L("剪贴板中的图片仅在云端，请先下载到本地", "The clipboard image is cloud-only; download it locally first")
                customIconStatusLabel.textColor = .systemOrange
                return
            }
            pastedImage = NSImage(contentsOf: first)
        }
        guard let img = pastedImage else {
            customIconStatusLabel.stringValue = L("剪贴板中没有图片", "No image in clipboard")
            customIconStatusLabel.textColor = .systemOrange
            NSSound.beep()
            return
        }
        let resolution = ThemeConfig.load().customCoverIconResolution
        applyCustomIconImage(img, resolution: resolution)
    }

    private func applyCustomIconImage(_ image: NSImage, resolution: Int) {
        if CustomIconService.shared.applyCustomIcon(image, to: fileURL, maxPixelSize: resolution) {
            ThumbnailCacheDB.shared.invalidateIconAndThumbnail(for: fileURL)
            headerIconView.image = NSWorkspace.shared.icon(forFile: fileURL.path)
            resetCustomIconBtn?.isEnabled = true
            customIconStatusLabel.stringValue = L("已更新自定义图标", "Custom icon updated")
            customIconStatusLabel.textColor = .systemGreen
            onMetadataChanged?()
        } else {
            customIconStatusLabel.stringValue = L("写入图标失败（检查权限）", "Failed to write icon (check permissions)")
            customIconStatusLabel.textColor = .systemRed
        }
    }

    @objc private func resetCustomIcon() {
        if CustomIconService.shared.resetCustomIcon(for: fileURL) {
            ThumbnailCacheDB.shared.invalidateIconAndThumbnail(for: fileURL)
            headerIconView.image = NSWorkspace.shared.icon(forFile: fileURL.path)
            resetCustomIconBtn?.isEnabled = false
            customIconStatusLabel.stringValue = L("已还原默认图标", "Default icon restored")
            customIconStatusLabel.textColor = .secondaryLabelColor
            onMetadataChanged?()
        } else {
            customIconStatusLabel.stringValue = L("还原失败", "Reset failed")
            customIconStatusLabel.textColor = .systemRed
        }
    }

    private func buildColorTagsCard() {
        let card = makeCard(title: L("macOS 原生颜色标签（与系统实时双向同步）", "macOS Native Color Tags (Real-Time Two-Way Sync)"))

        let dotRow = NSStackView()
        dotRow.orientation = .horizontal
        dotRow.spacing = 6

        let colors: [FinderTagColor] = [.red, .orange, .yellow, .green, .blue, .purple, .gray]
        for c in colors {
            let btn = NSButton(title: " \(c.localizedName) ", target: self, action: #selector(toggleColorDot(_:)))
            btn.tag = c.rawValue
            btn.isBordered = false
            btn.image = CustomTagStore.coloredDotImage(color: c.nsColor, size: 10)
            btn.imagePosition = .imageLeading
            btn.imageHugsTitle = true
            btn.font = .systemFont(ofSize: 11.5, weight: .medium)
            btn.wantsLayer = true
            btn.layer?.cornerRadius = 6
            btn.translatesAutoresizingMaskIntoConstraints = false
            btn.heightAnchor.constraint(equalToConstant: 24).isActive = true
            btn.widthAnchor.constraint(greaterThanOrEqualToConstant: 54).isActive = true
            tagButtons[c] = btn
            dotRow.addArrangedSubview(btn)
        }
        let clearBtn = NSButton(title: L("清空", "Clear"), target: self, action: #selector(clearAllTags))
        clearBtn.bezelStyle = .recessed
        clearBtn.font = .systemFont(ofSize: 11)
        dotRow.addArrangedSubview(clearBtn)
        card.addArrangedSubview(dotRow)

        currentTagsLabel.font = .systemFont(ofSize: 11.5)
        currentTagsLabel.textColor = .secondaryLabelColor
        card.addArrangedSubview(currentTagsLabel)

        let addRow = NSStackView()
        addRow.orientation = .horizontal
        addRow.spacing = 8
        customTagField.placeholderString = L("输入自定义标签名称后回车（如：待剪辑 / 素材）…", "Type a custom tag and press Return (e.g., Draft / Assets)…")
        customTagField.translatesAutoresizingMaskIntoConstraints = false
        customTagField.widthAnchor.constraint(equalToConstant: 360).isActive = true
        customTagField.target = self
        customTagField.action = #selector(addCustomTag)
        let addBtn = NSButton(title: L("添加标签", "Add Tag"), target: self, action: #selector(addCustomTag))
        addRow.addArrangedSubview(customTagField)
        addRow.addArrangedSubview(addBtn)
        card.addArrangedSubview(addRow)
    }

    private func buildCommentCard() {
        let card = makeCard(title: L("系统文件备注 (macOS 原生 Spotlight 备注)", "File Comments (macOS Native Spotlight Comments)"))
        // B4 修复：显式设置 NSTextView 初始尺寸、可垂直伸缩与宽度跟随容器，解决备注文本无法显示与无法输入问题
        commentTextView.frame = NSRect(x: 0, y: 0, width: 480, height: 72)
        commentTextView.minSize = NSSize(width: 0, height: 72)
        commentTextView.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        commentTextView.isVerticallyResizable = true
        commentTextView.isHorizontallyResizable = false
        commentTextView.autoresizingMask = [.width]
        commentTextView.textContainer?.widthTracksTextView = true
        commentTextView.textContainer?.containerSize = NSSize(width: 480, height: CGFloat.greatestFiniteMagnitude)
        commentTextView.isEditable = true
        commentTextView.isSelectable = true
        commentTextView.isRichText = false
        commentTextView.font = .systemFont(ofSize: 12)
        commentTextView.textColor = .labelColor
        commentTextView.backgroundColor = .textBackgroundColor
        commentTextView.drawsBackground = true
        commentTextView.textContainerInset = NSSize(width: 6, height: 6)

        let scroll = NSScrollView()
        scroll.documentView = commentTextView
        scroll.hasVerticalScroller = true
        scroll.borderType = .bezelBorder
        scroll.translatesAutoresizingMaskIntoConstraints = false
        scroll.heightAnchor.constraint(equalToConstant: 76).isActive = true
        card.addArrangedSubview(scroll)
        scroll.widthAnchor.constraint(equalTo: card.widthAnchor, constant: -28).isActive = true

        let saveBtn = NSButton(title: L("保存备注到文件属性", "Save Comment to File"), target: self, action: #selector(saveComment))
        saveBtn.bezelStyle = .rounded
        card.addArrangedSubview(saveBtn)
    }

    private func buildSMBSharingCardIfDirectory() {
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: fileURL.path, isDirectory: &isDir), isDir.boolValue else { return }
        let card = makeCard(title: L("局域网 SMB 文件共享状态", "LAN SMB File Sharing Status"))

        smbStatusLabel.font = .systemFont(ofSize: 12, weight: .medium)
        smbStatusLabel.textColor = .secondaryLabelColor
        card.addArrangedSubview(smbStatusLabel)

        smbAddressLabel.font = .monospacedSystemFont(ofSize: 11, weight: .regular)
        smbAddressLabel.textColor = .tertiaryLabelColor
        smbAddressLabel.isSelectable = true
        smbAddressLabel.isHidden = true
        card.addArrangedSubview(smbAddressLabel)

        let row = NSStackView()
        row.orientation = .horizontal
        row.spacing = 8
        let openSysBtn = NSButton(title: L("在系统设置中管理共享…", "Manage Sharing in System Settings…"), target: self, action: #selector(openSMBSharingSettings))
        openSysBtn.bezelStyle = .recessed
        let copySmbBtn = NSButton(title: L("复制 SMB 地址", "Copy SMB Address"), target: self, action: #selector(copySMBAddress))
        copySmbBtn.bezelStyle = .recessed
        row.addArrangedSubview(openSysBtn)
        row.addArrangedSubview(copySmbBtn)
        card.addArrangedSubview(row)
    }

    @objc private func openSMBSharingSettings() {
        SystemIntegrationService.openFileSharingSettings()
    }

    @objc private func copySMBAddress() {
        guard let addr = currentSMBAddress, !addr.isEmpty else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(addr, forType: .string)
    }

    private func buildScheduledCleanupCard() {
        let card = makeCard(title: L("待清理 / 定时删除标记（集中追踪，安全移入废纸篓）", "Cleanup / Scheduled Trash Mark (Centralized Safe Tracking)"))

        cleanupStatusLabel.font = .systemFont(ofSize: 12)
        cleanupStatusLabel.textColor = .secondaryLabelColor
        card.addArrangedSubview(cleanupStatusLabel)

        let btnRow = NSStackView()
        btnRow.orientation = .horizontal
        btnRow.spacing = 6
        let b1 = NSButton(title: L("标记手动待删", "Mark for Cleanup"), target: self, action: #selector(markManualCleanup))
        let b2 = NSButton(title: L("7 天后提醒删", "Remind in 7 Days"), target: self, action: #selector(markCleanup7Days))
        let b3 = NSButton(title: L("30 天后提醒删", "Remind in 30 Days"), target: self, action: #selector(markCleanup30Days))
        let b4 = NSButton(title: L("取消标记", "Clear Mark"), target: self, action: #selector(unmarkCleanup))
        for b in [b1, b2, b3, b4] {
            b.bezelStyle = .recessed
            btnRow.addArrangedSubview(b)
        }
        card.addArrangedSubview(btnRow)
    }

    private func buildMediaCardContainer() {
        mediaContainerStack.orientation = .vertical
        mediaContainerStack.alignment = .leading
        mediaContainerStack.spacing = 10
        mediaContainerStack.translatesAutoresizingMaskIntoConstraints = false
        stackView.addArrangedSubview(mediaContainerStack)
        mediaContainerStack.widthAnchor.constraint(equalTo: stackView.widthAnchor, constant: -32).isActive = true
    }

    private func buildHashAndActionsCard() {
        let unixCard = makeCard(title: L("Unix / POSIX 权限快速编辑 (chmod) 与符号链接", "Unix / POSIX Permissions (chmod) & Symlink"))
        let item = FileItem.from(url: fileURL, includePosix: true)
        if item.isSymlink, let target = FileItem.symlinkDestination(for: fileURL) {
            let symLbl = NSTextField(labelWithString: L("符号链接目标：→ \(target)", "Symlink Target: → \(target)"))
            symLbl.font = .monospacedSystemFont(ofSize: 11, weight: .medium)
            symLbl.textColor = .systemTeal
            symLbl.isSelectable = true
            unixCard.addArrangedSubview(symLbl)
        }

        lastPermissionsItem = item
        chmodStatusLabel.font = .monospacedSystemFont(ofSize: 11.5, weight: .regular)
        chmodStatusLabel.textColor = .secondaryLabelColor
        chmodStatusLabel.stringValue = formattedPermissionsLine(for: item, mode: ThemeConfig.load().pathPrivacyMode)
        unixCard.addArrangedSubview(chmodStatusLabel)

        let chmodRow = NSStackView()
        chmodRow.orientation = .horizontal
        chmodRow.spacing = 8
        chmodField.stringValue = item.permissionsOctal
        chmodField.placeholderString = L("例如 755 / 644", "e.g. 755 / 644")
        chmodField.font = .monospacedSystemFont(ofSize: 12, weight: .regular)
        chmodField.translatesAutoresizingMaskIntoConstraints = false
        chmodField.widthAnchor.constraint(equalToConstant: 82).isActive = true
        let applyChmodBtn = NSButton(title: L("应用 chmod", "Apply chmod"), target: self, action: #selector(applyChmodOctal))
        let toggleExecBtn = NSButton(title: L("一键切换 +x 可执行", "Toggle +x Executable"), target: self, action: #selector(toggleExecutableBit))
        chmodRow.addArrangedSubview(chmodField)
        chmodRow.addArrangedSubview(applyChmodBtn)
        chmodRow.addArrangedSubview(toggleExecBtn)
        unixCard.addArrangedSubview(chmodRow)

        let lockCheck = NSButton(
            checkboxWithTitle: L("已锁定（防误删 / UF_IMMUTABLE）", "Locked (Prevent Deletion / UF_IMMUTABLE)"),
            target: self,
            action: #selector(toggleFileImmutableLock(_:))
        )
        lockCheck.state = FileOperationQueue.isUserImmutable(fileURL) ? .on : .off
        unixCard.addArrangedSubview(lockCheck)

        let card = makeCard(title: L("完整性校验与快捷操作", "Integrity Check & Quick Actions"))
        shaLabel.font = .monospacedSystemFont(ofSize: 11, weight: .regular)
        shaLabel.textColor = .secondaryLabelColor
        shaLabel.isSelectable = true
        shaLabel.lineBreakMode = .byTruncatingMiddle
        card.addArrangedSubview(shaLabel)

        let row = NSStackView()
        row.orientation = .horizontal
        row.spacing = 8
        let hashBtn = NSButton(title: L("计算并复制 SHA-256", "Compute & Copy SHA-256"), target: self, action: #selector(computeSHA256))
        let finderBtn = NSButton(title: L("在系统位置显示", "Reveal in System"), target: self, action: #selector(revealInFinder))
        let copyPathBtn = NSButton(title: L("复制路径", "Copy Path"), target: self, action: #selector(copyPath))
        row.addArrangedSubview(hashBtn)
        row.addArrangedSubview(finderBtn)
        row.addArrangedSubview(copyPathBtn)
        card.addArrangedSubview(row)
    }

    @objc private func applyChmodOctal() {
        let raw = chmodField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !raw.isEmpty,
              !raw.hasPrefix("-"),
              !raw.hasPrefix("+"),
              let mode = Int(raw, radix: 8),
              mode >= 0 && mode <= 0o7777 else {
            NSSound.beep()
            return
        }
        if FileItem.setPosixPermissions(mode, for: fileURL) {
            let refreshed = FileItem.from(url: fileURL, includePosix: true)
            lastPermissionsItem = refreshed
            chmodStatusLabel.stringValue = formattedPermissionsLine(for: refreshed, mode: ThemeConfig.load().pathPrivacyMode)
            onMetadataChanged?()
        }
    }

    @objc private func toggleFileImmutableLock(_ sender: NSButton) {
        let targetLocked = (sender.state == .on)
        let res = FileOperationQueue.setUserImmutable(targetLocked, for: [fileURL])
        if let err = res.failed.first?.1 {
            sender.state = FileOperationQueue.isUserImmutable(fileURL) ? .on : .off
            NSSound.beep()
            let alert = NSAlert(error: err)
            if let win = window {
                alert.beginSheetModal(for: win, completionHandler: nil)
            } else {
                alert.runModal()
            }
            return
        }
        onMetadataChanged?()
    }

    @objc private func toggleExecutableBit() {
        let cur = FileItem.from(url: fileURL, includePosix: true).posixPermissions
        let hasX = (cur & 0o111) != 0
        let nextMode = hasX ? (cur & ~0o111) : (cur | 0o111)
        if FileItem.setPosixPermissions(nextMode, for: fileURL) {
            let refreshed = FileItem.from(url: fileURL, includePosix: true)
            lastPermissionsItem = refreshed
            chmodField.stringValue = refreshed.permissionsOctal
            chmodStatusLabel.stringValue = formattedPermissionsLine(for: refreshed, mode: ThemeConfig.load().pathPrivacyMode)
            onMetadataChanged?()
        }
    }

    // MARK: - Data Loading
    private func loadInitialMetadata() {
        refreshTagsUI()
        commentTextView.string = FileMetadataTagService.readFinderComment(for: fileURL)
        refreshCleanupUI()

        let url = fileURL
        var isDir: ObjCBool = false
        if FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir), isDir.boolValue {
            Task { @MainActor [weak self] in
                let info = await Task.detached(priority: .userInitiated) {
                    SystemIntegrationService.inspectSMBShareStatus(for: url)
                }.value
                guard let self else { return }
                if info.isShared {
                    let shareName = info.shareName ?? url.lastPathComponent
                    let addr = "smb://\(info.hostHint).local/\(shareName)"
                    self.currentSMBAddress = addr
                    self.smbStatusLabel.stringValue = L("● 已开启共享（共享名：\(shareName)）", "● Shared (Share Name: \(shareName))")
                    self.smbStatusLabel.textColor = .systemGreen
                    self.smbAddressLabel.stringValue = addr
                    self.smbAddressLabel.isHidden = false
                } else {
                    self.currentSMBAddress = "smb://\(info.hostHint).local/\(url.lastPathComponent)"
                    self.smbStatusLabel.stringValue = L("○ 当前未加入系统 SMB 共享列表", "○ Not currently in system SMB share list")
                    self.smbStatusLabel.textColor = .secondaryLabelColor
                    self.smbAddressLabel.isHidden = true
                }
            }
        }

        let ffprobeEnabled = useFFprobe
        Task { @MainActor [weak self] in
            let inspection = await Task.detached(priority: .userInitiated) {
                MediaProbeService.inspectDeep(url: url, useFFprobe: ffprobeEnabled)
            }.value
            self?.renderMediaInspection(inspection)
        }
    }

    private func refreshTagsUI() {
        let rawTags = FileMetadataTagService.readTags(for: fileURL)
        let dedupedTags = FileMetadataTagService.deduplicatedTags(rawTags)
        if dedupedTags.isEmpty {
            currentTagsLabel.stringValue = L("当前标签：无", "Current Tags: None")
        } else {
            currentTagsLabel.stringValue = L("当前标签：", "Current Tags: ")
                + dedupedTags.map { "[\(FileMetadataTagService.localizedTagDisplayName(for: $0.name))]" }.joined(separator: "  ")
        }
        // 仅按标准色标名称高亮底部 7 色快捷按钮，避免同色自定义文本标签误亮标准色按钮
        let activeColors = Set(dedupedTags.compactMap { entry -> FinderTagColor? in
            let std = FinderTagColor.color(forTagName: entry.name)
            return std == .none ? nil : std
        })
        for (c, btn) in tagButtons {
            let isActive = activeColors.contains(c)
            btn.state = isActive ? .on : .off
            if isActive {
                btn.layer?.backgroundColor = c.nsColor.withAlphaComponent(0.28).cgColor
                btn.layer?.borderWidth = 1.25
                btn.layer?.borderColor = c.nsColor.withAlphaComponent(0.92).cgColor
                btn.font = .systemFont(ofSize: 11.5, weight: .semibold)
            } else {
                btn.layer?.backgroundColor = NSColor.labelColor.withAlphaComponent(0.06).cgColor
                btn.layer?.borderWidth = 0.75
                btn.layer?.borderColor = NSColor.separatorColor.withAlphaComponent(0.28).cgColor
                btn.font = .systemFont(ofSize: 11.5, weight: .medium)
            }
        }
    }

    private func refreshCleanupUI() {
        if let marked = JunkCleanerService.shared.isMarked(url: fileURL) {
            if let due = marked.dueDate {
                let df = DateFormatter(); df.dateFormat = "yyyy-MM-dd"
                let overdue = marked.isDue() ? L("（⚠️ 已到期，可清理）", "(⚠️ Overdue for cleanup)") : ""
                cleanupStatusLabel.stringValue = L("状态：已标记定时清理 → \(df.string(from: due)) \(overdue)", "Status: Scheduled cleanup → \(df.string(from: due)) \(overdue)")
                cleanupStatusLabel.textColor = marked.isDue() ? .systemRed : .systemOrange
            } else {
                cleanupStatusLabel.stringValue = L("状态：已标记为「待手动清理」（可在垃圾清理中心一键汇总）", "Status: Marked for manual cleanup (review in Junk Cleaner)")
                cleanupStatusLabel.textColor = .systemOrange
            }
        } else {
            cleanupStatusLabel.stringValue = L("状态：未标记（正常保留）", "Status: Unmarked (keep normally)")
            cleanupStatusLabel.textColor = .secondaryLabelColor
        }
    }

    private func renderMediaInspection(_ info: DeepMediaInspection?) {
        for v in mediaContainerStack.arrangedSubviews {
            mediaContainerStack.removeArrangedSubview(v)
            v.removeFromSuperview()
        }
        guard let info else { return }

        // 1. General Overview Card
        let genCard = makeInnerCard(title: L("媒体总览 · \(info.sourceEngine)", "Media Overview · \(info.sourceEngine)"))
        var streamBadges: [String] = []
        if let v = info.videoStreams.first { streamBadges.append(L("\(info.videoStreams.count) 视频流: \(v.codecName)", "\(info.videoStreams.count) Video: \(v.codecName)")) }
        if let a = info.audioStreams.first { streamBadges.append(L("\(info.audioStreams.count) 音频流: \(a.codecName)", "\(info.audioStreams.count) Audio: \(a.codecName)")) }
        if !info.subtitleStreams.isEmpty { streamBadges.append(L("\(info.subtitleStreams.count) 字幕流", "\(info.subtitleStreams.count) Subtitles")) }
        if let pages = info.pdfPageCount { streamBadges.append(L("PDF 共 \(pages) 页", "PDF · \(pages) pages")) }

        let sizeStr = ByteCountFormatter.string(fromByteCount: info.fileSizeBytes, countStyle: .file)
        let headline = [info.containerFormat, sizeStr, info.formattedDuration == "--" ? nil : info.formattedDuration]
            .compactMap { $0 }.joined(separator: "  ·  ")
        addKeyValueRow(to: genCard, key: L("容器概览", "Container"), value: headline, bold: true)
        if !streamBadges.isEmpty {
            addKeyValueRow(to: genCard, key: L("轨道构成", "Streams"), value: streamBadges.joined(separator: "   ｜   "))
        }
        if let overallBR = info.overallBitRateKbps {
            addKeyValueRow(to: genCard, key: L("总码率", "Total Bitrate"), value: "\(overallBR) kb/s")
        }

        // 2. Video Stream Cards (MediaInfo full visual parity)
        for v in info.videoStreams {
            let vCard = makeInnerCard(title: L("视频流 #\(v.index) · \(v.codecName) (\(v.profileLevel))", "Video Stream #\(v.index) · \(v.codecName) (\(v.profileLevel))"))
            let brText = v.bitRateKbps.map { "\($0) kb/s" } ?? "--"
            let heroText = "\(brText)   ·   \(v.width) × \(v.height) (\(v.aspectRatio))   ·   \(v.frameRate) (\(v.frameRateMode))"
            addKeyValueRow(to: vCard, key: L("核心规格", "Core Specs"), value: heroText, bold: true)

            // 视觉流体积占比条
            if let pct = v.streamSizePercent, let bytes = v.streamSizeBytes {
                let szStr = ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
                addStreamShareBar(to: vCard, label: L("流体积占比：\(szStr) (\(String(format: "%.1f%%", pct)))", "Stream Share: \(szStr) (\(String(format: "%.1f%%", pct)))"), percent: pct, tint: .systemBlue)
            }

            addKeyValueRow(to: vCard, key: L("编码配置", "Codec Profile"), value: "\(v.codecLongName) [\(v.codecTag)]  ·  \(v.formatSettings)")
            addKeyValueRow(to: vCard, key: L("像素采样", "Pixel Format"), value: "YUV \(v.chromaSubsampling)  ·  \(v.bitDepth)-bit  ·  \(v.scanType)  (\(v.pixelFormat))")
            if let bpp = v.bitsPerPixelFrame {
                addKeyValueRow(to: vCard, key: L("压缩密度", "Compression"), value: String(format: "%.3f Bits/(Pixel×Frame)", bpp))
            }
            addKeyValueRow(to: vCard, key: L("色彩管线", "Color Pipeline"), value: L("范围: \(v.colorRange)  ·  原色: \(v.colorPrimaries)  ·  传输: \(v.colorTransfer)  ·  矩阵: \(v.colorMatrix)", "Range: \(v.colorRange)  ·  Primaries: \(v.colorPrimaries)  ·  Transfer: \(v.colorTransfer)  ·  Matrix: \(v.colorMatrix)"))
        }

        // 3. Audio Stream Cards
        for a in info.audioStreams {
            let aCard = makeInnerCard(title: L("音频流 #\(a.index) · \(a.codecName)", "Audio Stream #\(a.index) · \(a.codecName)"))
            let brText = a.bitRateKbps.map { "\($0) kb/s" } ?? "--"
            let srText = a.sampleRateHz > 0 ? String(format: "%.1f kHz", Double(a.sampleRateHz) / 1000.0) : "--"
            addKeyValueRow(to: aCard, key: L("音频规格", "Audio Specs"), value: L("\(brText)  ·  \(a.channelLayout) (\(a.channels) ch)  ·  \(srText)  ·  语言: \(a.language)", "\(brText)  ·  \(a.channelLayout) (\(a.channels) ch)  ·  \(srText)  ·  Lang: \(a.language)"), bold: true)
            if let pct = a.streamSizePercent, let bytes = a.streamSizeBytes {
                let szStr = ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
                addStreamShareBar(to: aCard, label: L("音频流占比：\(szStr) (\(String(format: "%.1f%%", pct)))", "Audio Share: \(szStr) (\(String(format: "%.1f%%", pct)))"), percent: pct, tint: .systemGreen)
            }
        }

        // 4. Image / EXIF / TIFF / IPTC Card
        if let img = info.imageDetail {
            let iCard = makeInnerCard(title: L("图像与 EXIF 参数 · \(info.containerFormat)", "Image & EXIF · \(info.containerFormat)"))
            let mp = Double(img.width) * Double(img.height) / 1_000_000.0
            let frameSuffix = img.frameCount > 1 ? L("  ·  \(img.frameCount) 帧", "  ·  \(img.frameCount) frames") : ""
            addKeyValueRow(to: iCard, key: L("像素尺寸", "Dimensions"), value: "\(img.width) × \(img.height)  (\(String(format: "%.2f", mp)) MP)\(frameSuffix)", bold: true)
            let depthStr = img.bitDepth.map { "\($0)-bit" } ?? "--"
            let dpiStr = img.dpi.map { "\($0) DPI" } ?? "--"
            let alphaStr = img.hasAlpha == true ? L("  ·  含 Alpha 透明通道", "  ·  Alpha Channel") : ""
            addKeyValueRow(to: iCard, key: L("色彩与位深", "Color & Depth"), value: "\(img.colorModel)  ·  \(img.colorProfile)  ·  \(depthStr)  ·  \(dpiStr)\(alphaStr)")
            if let dt = img.dateTimeOriginal ?? img.dateTimeDigitized {
                addKeyValueRow(to: iCard, key: L("拍摄时间", "Date Taken"), value: dt)
            }
            let camera = [img.cameraMake, img.cameraModel].compactMap { $0 }.joined(separator: " ")
            if !camera.isEmpty || img.lensModel != nil {
                let devParts = [camera.isEmpty ? nil : camera, img.lensModel].compactMap { $0 }
                addKeyValueRow(to: iCard, key: L("拍摄设备", "Camera"), value: devParts.joined(separator: "  ·  "))
            }
            if let sw = img.software, !sw.isEmpty {
                addKeyValueRow(to: iCard, key: L("处理软件", "Software"), value: sw)
            }
            var focalText: String? = nil
            if let fl = img.focalLengthMm {
                let eq = img.focalLength35mm.map { L("（等效 \($0) mm）", " (\($0) mm eq.)") } ?? ""
                focalText = String(format: "%.2g mm%@", fl, eq)
            }
            let evText = img.exposureBiasEV.map { String(format: "%+.2f EV", $0) }
            let exposure = [img.aperture, img.shutterSpeed, img.iso.map { "ISO \($0)" }, focalText, evText].compactMap { $0 }.joined(separator: "  ·  ")
            if !exposure.isEmpty {
                addKeyValueRow(to: iCard, key: L("曝光焦距", "Exposure"), value: exposure)
            }
            let shootDetails = [img.exposureProgram, img.meteringMode, img.whiteBalance, img.flash, img.orientation].compactMap { $0 }.joined(separator: "  ·  ")
            if !shootDetails.isEmpty {
                addKeyValueRow(to: iCard, key: L("拍摄模式", "Shooting Mode"), value: shootDetails)
            }
            if let liveID = img.livePhotoAssetID {
                addKeyValueRow(to: iCard, key: L("实况照片", "Live Photo"), value: L("Live Photo 资产 ID: \(liveID)", "Live Photo Asset ID: \(liveID)"))
            }
            let authorParts = [img.artist, img.copyright].compactMap { $0 }.filter { !$0.isEmpty }
            if !authorParts.isEmpty {
                addKeyValueRow(to: iCard, key: L("作者版权", "Author / Rights"), value: authorParts.joined(separator: "  ·  "))
            }
            if let loc = img.iptcLocation {
                addKeyValueRow(to: iCard, key: L("编目地点", "Location"), value: loc)
            }
            if !img.iptcKeywords.isEmpty {
                addKeyValueRow(to: iCard, key: L("IPTC 关键词", "IPTC Keywords"), value: img.iptcKeywords.joined(separator: ", "))
            }
            if let cap = img.iptcCaption {
                addKeyValueRow(to: iCard, key: L("图像描述", "Description"), value: cap)
            }
        }

        // 5. Video / QuickTime Device & Creation Metadata
        if info.imageDetail == nil && (info.deviceSummary != nil || info.creationDate != nil) {
            let dCard = makeInnerCard(title: L("拍摄设备与录制时间", "Recording Device & Date"))
            if let dev = info.deviceSummary { addKeyValueRow(to: dCard, key: L("拍摄设备", "Camera"), value: dev) }
            if let dt = info.creationDate { addKeyValueRow(to: dCard, key: L("录制时间", "Recorded"), value: dt) }
        }

        // 6. GPS Geographic Location Card (Photos & Videos)
        if let gps = info.gps {
            let gpsCard = makeInnerCard(title: L("GPS 地理位置信息", "GPS Location"))
            addKeyValueRow(to: gpsCard, key: L("经纬度", "Coordinates"), value: gps.formattedCoordinates, bold: true)
            if let alt = gps.altitudeMeters {
                addKeyValueRow(to: gpsCard, key: L("海拔高度", "Altitude"), value: String(format: "%.1f m", alt))
            }
            var motionParts: [String] = []
            if let dir = gps.directionDegrees { motionParts.append(String(format: L("拍摄朝向 %.1f°", "Heading %.1f°"), dir)) }
            if let spd = gps.speedKmh { motionParts.append(String(format: L("移动速度 %.1f km/h", "Speed %.1f km/h"), spd)) }
            if !motionParts.isEmpty {
                addKeyValueRow(to: gpsCard, key: L("方向与速度", "Heading & Speed"), value: motionParts.joined(separator: "  ·  "))
            }
            if let ts = gps.timestampUTC {
                addKeyValueRow(to: gpsCard, key: L("GPS 时间", "GPS Timestamp"), value: ts)
            }
            let btnRow = NSStackView()
            btnRow.orientation = .horizontal
            btnRow.spacing = 8
            let copyBtn = NSButton(title: L("复制经纬度", "Copy Coordinates"), target: self, action: #selector(copyGPSCoordinates(_:)))
            copyBtn.bezelStyle = .rounded
            copyBtn.controlSize = .small
            copyBtn.identifier = NSUserInterfaceItemIdentifier(gps.decimalPair)
            btnRow.addArrangedSubview(copyBtn)
            if let mapURL = gps.appleMapsURL(label: fileURL.lastPathComponent) {
                let mapBtn = NSButton(title: L("在地图中查看", "Open in Maps"), target: self, action: #selector(openGPSInMaps(_:)))
                mapBtn.bezelStyle = .rounded
                mapBtn.controlSize = .small
                mapBtn.identifier = NSUserInterfaceItemIdentifier(mapURL.absoluteString)
                btnRow.addArrangedSubview(mapBtn)
            }
            gpsCard.addArrangedSubview(btnRow)
        }

        // 7. PDF Document Metadata Card
        if !info.pdfMetadata.isEmpty {
            let pCard = makeInnerCard(title: L("PDF 文档元数据", "PDF Metadata"))
            for entry in info.pdfMetadata {
                addKeyValueRow(to: pCard, key: entry.key, value: entry.value)
            }
        }

        // 8. macOS Extended Attributes (Download Source / Quarantine / xattr)
        if let extInfo = info.extendedInfo, !extInfo.isEmpty {
            let xCard = makeInnerCard(title: L("下载来源与扩展属性 (macOS xattr)", "Download Source & Extended Attributes (xattr)"))
            if !extInfo.whereFroms.isEmpty {
                addKeyValueRow(to: xCard, key: L("下载来源", "Where From"), value: extInfo.whereFroms.joined(separator: "\n"))
            }
            if let q = extInfo.quarantineSummary {
                addKeyValueRow(to: xCard, key: L("安全隔离", "Quarantine"), value: q)
            }
            if !extInfo.xattrEntries.isEmpty {
                let names = extInfo.xattrEntries.map(\.key).joined(separator: ", ")
                addKeyValueRow(to: xCard, key: L("全部 xattr", "All xattrs"), value: L("\(extInfo.xattrEntries.count) 项：\(names)", "\(extInfo.xattrEntries.count) items: \(names)"))
            }
        }

        // 9. Collapsible Complete Raw Metadata Dictionary (100% lossless inspection)
        var allRawSections = info.rawMetadataSections
        if let extInfo = info.extendedInfo, !extInfo.xattrEntries.isEmpty {
            allRawSections.append(DeepMediaInspection.MetadataSection(title: L("macOS 扩展属性 (xattr)", "macOS Extended Attributes (xattr)"), entries: extInfo.xattrEntries))
        }
        let totalRawCount = allRawSections.reduce(0) { $0 + $1.entries.count }
        if totalRawCount > 0 {
            let rawCard = makeInnerCard(title: L("完整原始元数据字典（共 \(totalRawCount) 项）", "Complete Raw Metadata (\(totalRawCount) entries)"))
            let toggleBtn = NSButton(title: L("展开查看全部 \(totalRawCount) 项原始字段 ▾", "Show All \(totalRawCount) Raw Fields ▾"), target: self, action: #selector(toggleRawMetadataDisclosure(_:)))
            toggleBtn.bezelStyle = .rounded
            toggleBtn.controlSize = .small
            rawCard.addArrangedSubview(toggleBtn)

            let scroll = NSScrollView()
            scroll.hasVerticalScroller = true
            scroll.borderType = .bezelBorder
            scroll.translatesAutoresizingMaskIntoConstraints = false
            scroll.heightAnchor.constraint(equalToConstant: 210).isActive = true
            scroll.isHidden = true

            let tv = NSTextView(frame: NSRect(x: 0, y: 0, width: 460, height: 210))
            tv.isEditable = false
            tv.isSelectable = true
            tv.font = .monospacedSystemFont(ofSize: 10.5, weight: .regular)
            tv.textColor = .labelColor
            tv.backgroundColor = .textBackgroundColor
            var lines: [String] = []
            for sec in allRawSections {
                lines.append("[\(sec.title)]")
                for e in sec.entries {
                    lines.append("  \(e.key): \(e.value)")
                }
                lines.append("")
            }
            tv.string = lines.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
            scroll.documentView = tv
            rawCard.addArrangedSubview(scroll)
            scroll.widthAnchor.constraint(equalTo: rawCard.widthAnchor, constant: -24).isActive = true
            rawMetadataScrollView = scroll
            rawMetadataToggleBtn = toggleBtn
            rawMetadataTotalCount = totalRawCount
        }
    }

    private func makeInnerCard(title: String) -> NSStackView {
        let card = NSStackView()
        card.orientation = .vertical
        card.alignment = .leading
        card.spacing = 6
        card.edgeInsets = NSEdgeInsets(top: 10, left: 12, bottom: 10, right: 12)
        card.wantsLayer = true
        card.layer?.cornerRadius = 9
        card.layer?.backgroundColor = NSColor.controlBackgroundColor.withAlphaComponent(0.72).cgColor
        card.layer?.borderWidth = 1
        card.layer?.borderColor = NSColor.controlAccentColor.withAlphaComponent(0.28).cgColor
        card.translatesAutoresizingMaskIntoConstraints = false
        mediaContainerStack.addArrangedSubview(card)
        card.widthAnchor.constraint(equalTo: mediaContainerStack.widthAnchor).isActive = true

        let lbl = NSTextField(labelWithString: title)
        lbl.font = .systemFont(ofSize: 12, weight: .semibold)
        lbl.textColor = .controlAccentColor
        card.addArrangedSubview(lbl)
        return card
    }

    private func addKeyValueRow(to card: NSStackView, key: String, value: String, bold: Bool = false) {
        let row = NSStackView()
        row.orientation = .horizontal
        row.alignment = .firstBaseline
        row.spacing = 8

        let kLbl = NSTextField(labelWithString: key)
        kLbl.font = .systemFont(ofSize: 11.5, weight: .medium)
        kLbl.textColor = .secondaryLabelColor
        kLbl.translatesAutoresizingMaskIntoConstraints = false
        kLbl.widthAnchor.constraint(equalToConstant: 72).isActive = true

        let vLbl = NSTextField(wrappingLabelWithString: value)
        vLbl.font = bold ? .systemFont(ofSize: 12, weight: .semibold) : .monospacedSystemFont(ofSize: 11.5, weight: .regular)
        vLbl.isSelectable = true

        row.addArrangedSubview(kLbl)
        row.addArrangedSubview(vLbl)
        card.addArrangedSubview(row)
    }

    private func addStreamShareBar(to card: NSStackView, label: String, percent: Double, tint: NSColor) {
        let lbl = NSTextField(labelWithString: label)
        lbl.font = .monospacedSystemFont(ofSize: 10.5, weight: .regular)
        lbl.textColor = .secondaryLabelColor
        card.addArrangedSubview(lbl)

        let bg = NSView()
        bg.wantsLayer = true
        bg.layer?.cornerRadius = 3
        bg.layer?.backgroundColor = NSColor.separatorColor.withAlphaComponent(0.25).cgColor
        bg.translatesAutoresizingMaskIntoConstraints = false
        bg.heightAnchor.constraint(equalToConstant: 6).isActive = true
        card.addArrangedSubview(bg)
        bg.widthAnchor.constraint(equalTo: card.widthAnchor, constant: -24).isActive = true

        let fill = NSView()
        fill.wantsLayer = true
        fill.layer?.cornerRadius = 3
        fill.layer?.backgroundColor = tint.cgColor
        fill.translatesAutoresizingMaskIntoConstraints = false
        bg.addSubview(fill)
        let ratio = CGFloat(max(0.02, min(1.0, percent / 100.0)))
        NSLayoutConstraint.activate([
            fill.leadingAnchor.constraint(equalTo: bg.leadingAnchor),
            fill.topAnchor.constraint(equalTo: bg.topAnchor),
            fill.bottomAnchor.constraint(equalTo: bg.bottomAnchor),
            fill.widthAnchor.constraint(equalTo: bg.widthAnchor, multiplier: ratio)
        ])
    }

    // MARK: - Actions
    @objc private func toggleColorDot(_ sender: NSButton) {
        guard let color = FinderTagColor(rawValue: sender.tag) else { return }
        _ = FileMetadataTagService.toggleColorTag(color, for: fileURL)
        refreshTagsUI()
        onMetadataChanged?()
    }

    @objc private func clearAllTags() {
        _ = FileMetadataTagService.writeTags([], for: fileURL)
        refreshTagsUI()
        onMetadataChanged?()
    }

    @objc private func addCustomTag() {
        let text = customTagField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        let stdColor = FinderTagColor.color(forTagName: text)
        let resolvedName = (stdColor != .none) ? FileMetadataTagService.preferredSystemTagName(for: stdColor) : text
        let resolvedColor: FinderTagColor = (stdColor != .none) ? stdColor : .blue
        _ = FileMetadataTagService.addCustomTag(name: resolvedName, color: resolvedColor, for: fileURL)
        customTagField.stringValue = ""
        refreshTagsUI()
        onMetadataChanged?()
    }

    @objc private func saveComment() {
        _ = FileMetadataTagService.writeFinderComment(commentTextView.string, for: fileURL)
        onMetadataChanged?()
    }

    @objc private func markManualCleanup() {
        JunkCleanerService.shared.markItem(url: fileURL, note: L("手动标记待删", "Manual Cleanup"), dueDate: nil)
        refreshCleanupUI()
    }

    @objc private func markCleanup7Days() {
        JunkCleanerService.shared.markItem(url: fileURL, note: L("7天后清理", "Clean in 7 Days"), dueDate: Date().addingTimeInterval(7 * 86400))
        refreshCleanupUI()
    }

    @objc private func markCleanup30Days() {
        JunkCleanerService.shared.markItem(url: fileURL, note: L("30天后清理", "Clean in 30 Days"), dueDate: Date().addingTimeInterval(30 * 86400))
        refreshCleanupUI()
    }

    @objc private func unmarkCleanup() {
        JunkCleanerService.shared.unmarkItem(url: fileURL)
        refreshCleanupUI()
    }

    @objc private func computeSHA256() {
        shaLabel.stringValue = L("正在流式计算 SHA-256…", "Computing SHA-256…")
        let url = fileURL
        Task { @MainActor [weak self] in
            if CloudGuard.isDatalessOrSymlinkTargetDataless(url) {
                self?.shaLabel.stringValue = L("SHA-256: ☁️ 云端占位文件，请先下载到本地", "SHA-256: ☁️ Cloud-only placeholder; download locally first")
                return
            }
            let result = await Task.detached(priority: .userInitiated) { () -> Result<String, Error> in
                Result { try HashEngine.sha256Stream(url: url) }
            }.value
            switch result {
            case .success(let hash):
                self?.shaLabel.stringValue = "SHA-256: \(hash)"
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(hash, forType: .string)
            case .failure(let err):
                self?.shaLabel.stringValue = L("SHA-256 计算失败：\(err.localizedDescription)", "SHA-256 failed: \(err.localizedDescription)")
            }
        }
    }

    @objc private func revealInFinder() {
        NSWorkspace.shared.activateFileViewerSelecting([fileURL])
    }

    @objc private func copyPath() {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(fileURL.path, forType: .string)
    }

    @objc private func copyGPSCoordinates(_ sender: NSButton) {
        guard let coords = sender.identifier?.rawValue, !coords.isEmpty else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(coords, forType: .string)
        sender.title = L("已复制经纬度 ✓", "Coordinates Copied ✓")
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [weak sender] in
            sender?.title = L("复制经纬度", "Copy Coordinates")
        }
    }

    @objc private func openGPSInMaps(_ sender: NSButton) {
        guard let raw = sender.identifier?.rawValue, let url = URL(string: raw) else { return }
        NSWorkspace.shared.open(url)
    }

    @objc private func toggleRawMetadataDisclosure(_ sender: NSButton) {
        guard let scroll = rawMetadataScrollView else { return }
        let show = scroll.isHidden
        scroll.isHidden = !show
        sender.title = show ? L("收起全部 \(rawMetadataTotalCount) 项原始字段 ▴", "Hide All \(rawMetadataTotalCount) Raw Fields ▴") : L("展开查看全部 \(rawMetadataTotalCount) 项原始字段 ▾", "Show All \(rawMetadataTotalCount) Raw Fields ▾")
    }
}

private final class FlippedContentView: NSView {
    override var isFlipped: Bool { true }
}
