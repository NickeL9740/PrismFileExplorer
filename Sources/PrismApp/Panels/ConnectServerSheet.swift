import AppKit
import Foundation
import PrismCore

/// 原生 ⌘K 服务器中心（支持 SMB / NFS / AFP 异步原生挂载，以及 SFTP / WebDAV / FTP / FTPS / S3 书签管理）
@MainActor
public final class ConnectServerSheetController: NSWindowController, NSTableViewDataSource, NSTableViewDelegate {

    public var onDidMountLocalVolume: ((URL, ServerBookmark) -> Void)?
    public var onDidConnectRemoteBookmark: ((ServerBookmark, String?) -> Void)?

    private var bookmarks: [ServerBookmark] = []
    private var selectedBookmarkID: UUID?
    private var mountTask: Task<Void, Never>?

    private let tableView = NSTableView()
    private let quickURLField = NSTextField()
    private let nameField = NSTextField()
    private let protoPopup = NSPopUpButton()
    private let hostField = NSTextField()
    private let portField = NSTextField()
    private let pathField = NSTextField()
    private let userField = NSTextField()
    private let passwordField = NSSecureTextField()
    private let s3PresetPopup = NSPopUpButton()
    private let s3RegionField = NSTextField()
    private let s3BucketField = NSTextField()
    private var s3ConfigRow: NSStackView?
    private var loadedBookmarkS3UsePathStyle: Bool?
    private let sshKeyField = NSTextField()
    private var sshKeyRow: NSStackView?
    private let useTLSCheck = NSButton(checkboxWithTitle: "", target: nil, action: nil)
    private let allowInsecureTLSCheck = NSButton(checkboxWithTitle: "", target: nil, action: nil)
    private let saveKeychainCheck = NSButton(checkboxWithTitle: "", target: nil, action: nil)
    private let pinSidebarCheck = NSButton(checkboxWithTitle: "", target: nil, action: nil)
    private let statusLabel = NSTextField(labelWithString: "")
    private let spinner = NSProgressIndicator()
    private let connectBtn = NSButton(title: "", target: nil, action: nil)
    private let saveBtn = NSButton(title: "", target: nil, action: nil)
    private let deleteBtn = NSButton(title: "", target: nil, action: nil)
    private let newBtn = NSButton(title: "", target: nil, action: nil)
    private let cancelBtn = NSButton(title: "", target: nil, action: nil)

    private weak var hostParentWindow: NSWindow?

    public init(initialBookmark: ServerBookmark? = nil) {
        let win = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 730, height: 500),
            styleMask: [.titled, .closable],
            backing: .buffered,
            defer: false
        )
        win.title = L("连接服务器", "Connect to Server")
        win.isReleasedWhenClosed = false
        super.init(window: win)
        setupUI()
        reloadBookmarks(selectID: initialBookmark?.id)
        if let initialBookmark {
            populateForm(from: initialBookmark)
        }
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    public func present(asSheetOn parentWindow: NSWindow) {
        guard let sheetWin = window else { return }
        hostParentWindow = parentWindow
        reloadBookmarks(selectID: selectedBookmarkID)
        parentWindow.beginSheet(sheetWin) { [weak self] _ in
            self?.mountTask?.cancel()
            self?.mountTask = nil
        }
    }

    public func dismissSheet() {
        mountTask?.cancel()
        mountTask = nil
        if let parent = hostParentWindow, let sheetWin = window {
            parent.endSheet(sheetWin)
        } else {
            window?.close()
        }
    }

    // MARK: - UI

    private func setupUI() {
        guard let content = window?.contentView else { return }
        content.wantsLayer = true

        // 左侧：已保存书签列表
        let leftContainer = NSView()
        leftContainer.translatesAutoresizingMaskIntoConstraints = false
        content.addSubview(leftContainer)

        let listHeader = NSTextField(labelWithString: L("已保存服务器", "Saved Servers"))
        listHeader.font = .systemFont(ofSize: 12, weight: .semibold)
        listHeader.textColor = .secondaryLabelColor
        listHeader.translatesAutoresizingMaskIntoConstraints = false
        leftContainer.addSubview(listHeader)

        let col = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("bookmark"))
        col.width = 210
        tableView.addTableColumn(col)
        tableView.headerView = nil
        tableView.rowHeight = 42
        tableView.style = .sourceList
        tableView.dataSource = self
        tableView.delegate = self
        tableView.target = self
        tableView.doubleAction = #selector(handleTableDoubleClick)

        let scroll = NSScrollView()
        scroll.documentView = tableView
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.borderType = .bezelBorder
        scroll.translatesAutoresizingMaskIntoConstraints = false
        leftContainer.addSubview(scroll)

        newBtn.title = L("新建", "New")
        newBtn.bezelStyle = .rounded
        newBtn.controlSize = .small
        newBtn.target = self
        newBtn.action = #selector(handleNewBookmark)
        newBtn.translatesAutoresizingMaskIntoConstraints = false

        deleteBtn.title = L("删除", "Delete")
        deleteBtn.bezelStyle = .rounded
        deleteBtn.controlSize = .small
        deleteBtn.target = self
        deleteBtn.action = #selector(handleDeleteBookmark)
        deleteBtn.translatesAutoresizingMaskIntoConstraints = false

        leftContainer.addSubview(newBtn)
        leftContainer.addSubview(deleteBtn)

        // 右侧：连接配置表单
        let rightContainer = NSView()
        rightContainer.translatesAutoresizingMaskIntoConstraints = false
        content.addSubview(rightContainer)

        let quickRow = makeFieldRow(
            label: L("快速地址", "Quick URL"),
            field: quickURLField,
            placeholder: "smb://192.168.1.10/Share  |  sftp://host/path  |  s3://bucket"
        )
        quickURLField.target = self
        quickURLField.action = #selector(handleQuickURLCommit)

        let parseBtn = NSButton(title: L("解析", "Parse"), target: self, action: #selector(handleQuickURLCommit))
        parseBtn.bezelStyle = .rounded
        parseBtn.controlSize = .small
        parseBtn.translatesAutoresizingMaskIntoConstraints = false
        quickRow.addArrangedSubview(parseBtn)

        let protoLabel = makeFormLabel(L("协议", "Protocol"))
        protoPopup.removeAllItems()
        for proto in RemoteProtocol.allCases {
            let suffix = proto.isNativeMountProtocol ? "" : " (VFS)"
            protoPopup.addItem(withTitle: "\(proto.displayName)\(suffix)")
            protoPopup.lastItem?.representedObject = proto.rawValue
        }
        protoPopup.target = self
        protoPopup.action = #selector(handleProtocolChanged)
        let protoRow = NSStackView(views: [protoLabel, protoPopup])
        protoRow.orientation = .horizontal
        protoRow.spacing = 8
        protoRow.alignment = .centerY

        let nameRow = makeFieldRow(label: L("名称", "Name"), field: nameField, placeholder: L("例如：公司 NAS / 家庭共享", "e.g. Office NAS / Home Share"))

        let hostLabel = makeFormLabel(L("主机 / 端口", "Host / Port"))
        hostField.placeholderString = "192.168.1.100"
        portField.placeholderString = "445"
        portField.widthAnchor.constraint(equalToConstant: 72).isActive = true
        let hostRow = NSStackView(views: [hostLabel, hostField, portField])
        hostRow.orientation = .horizontal
        hostRow.spacing = 8
        hostRow.alignment = .centerY

        let s3Label = makeFormLabel(L("S3 预设/区域", "S3 Preset/Region"))
        s3PresetPopup.removeAllItems()
        for preset in S3VendorPreset.allCases {
            s3PresetPopup.addItem(withTitle: preset.displayName)
            s3PresetPopup.lastItem?.representedObject = preset.rawValue
        }
        s3PresetPopup.target = self
        s3PresetPopup.action = #selector(handleS3PresetChanged)
        s3RegionField.placeholderString = "us-east-1"
        s3RegionField.widthAnchor.constraint(equalToConstant: 88).isActive = true
        s3BucketField.placeholderString = L("Bucket（可选）", "Bucket (opt)")
        let s3Row = NSStackView(views: [s3Label, s3PresetPopup, s3RegionField, s3BucketField])
        s3Row.orientation = .horizontal
        s3Row.spacing = 6
        s3Row.alignment = .centerY
        s3Row.isHidden = true
        self.s3ConfigRow = s3Row

        let pathRow = makeFieldRow(label: L("共享 / 路径", "Share / Path"), field: pathField, placeholder: "/Share")
        let userRow = makeFieldRow(label: L("用户名 / Access Key", "User / Access Key"), field: userField, placeholder: L("留空则以访客或系统默认连接", "Optional (guest or default)"))
        let passRow = makeFieldRow(label: L("密码 / Secret Key", "Password / Secret"), field: passwordField, placeholder: L("仅保存在 macOS 钥匙串中", "Stored only in macOS Keychain"))

        let sshKeyLabel = makeFormLabel(L("SSH 私钥路径", "SSH Key Path"))
        sshKeyField.placeholderString = L("可选，例如 ~/.ssh/id_ed25519", "Optional, e.g. ~/.ssh/id_ed25519")
        sshKeyField.font = .systemFont(ofSize: 12.5)
        let chooseKeyBtn = NSButton(title: L("选择…", "Choose…"), target: self, action: #selector(handleChooseSSHKey))
        chooseKeyBtn.bezelStyle = .rounded
        chooseKeyBtn.controlSize = .small
        let sshRow = NSStackView(views: [sshKeyLabel, sshKeyField, chooseKeyBtn])
        sshRow.orientation = .horizontal
        sshRow.spacing = 6
        sshRow.alignment = .centerY
        sshRow.isHidden = true
        self.sshKeyRow = sshRow

        useTLSCheck.title = L("使用 HTTPS 加密连接 (TLS)", "Use HTTPS (TLS)")
        useTLSCheck.state = .on
        useTLSCheck.isHidden = true

        allowInsecureTLSCheck.title = L("允许自签名 HTTPS 证书（仅限内网 NAS / 自建服务）", "Allow self-signed HTTPS certificate (LAN / self-hosted only)")
        allowInsecureTLSCheck.state = .off
        allowInsecureTLSCheck.isHidden = true

        saveKeychainCheck.title = L("将凭据安全保存到 macOS 钥匙串（绝不写入明文书签）", "Save credentials securely in macOS Keychain (never in bookmark JSON)")
        saveKeychainCheck.state = .on

        pinSidebarCheck.title = L("固定到侧边栏「网络与服务器」", "Pin to Sidebar \"Network & Servers\"")
        pinSidebarCheck.state = .on

        let formStack = NSStackView(views: [
            quickRow,
            protoRow,
            s3Row,
            nameRow,
            hostRow,
            pathRow,
            userRow,
            passRow,
            sshRow,
            useTLSCheck,
            allowInsecureTLSCheck,
            saveKeychainCheck,
            pinSidebarCheck
        ])
        formStack.orientation = .vertical
        formStack.alignment = .leading
        formStack.spacing = 8
        formStack.translatesAutoresizingMaskIntoConstraints = false
        rightContainer.addSubview(formStack)

        for row in [quickRow, protoRow, s3Row, nameRow, hostRow, pathRow, userRow, passRow, sshRow] {
            row.widthAnchor.constraint(equalTo: formStack.widthAnchor).isActive = true
        }

        // 底部状态与按钮区
        spinner.style = .spinning
        spinner.controlSize = .small
        spinner.isDisplayedWhenStopped = false
        spinner.translatesAutoresizingMaskIntoConstraints = false

        statusLabel.font = .systemFont(ofSize: 11.5)
        statusLabel.textColor = .secondaryLabelColor
        statusLabel.lineBreakMode = .byTruncatingMiddle
        statusLabel.translatesAutoresizingMaskIntoConstraints = false

        cancelBtn.title = L("取消", "Cancel")
        cancelBtn.bezelStyle = .rounded
        cancelBtn.keyEquivalent = "\u{1b}"
        cancelBtn.target = self
        cancelBtn.action = #selector(handleCancel)
        cancelBtn.translatesAutoresizingMaskIntoConstraints = false

        saveBtn.title = L("保存书签", "Save Bookmark")
        saveBtn.bezelStyle = .rounded
        saveBtn.target = self
        saveBtn.action = #selector(handleSaveBookmark)
        saveBtn.translatesAutoresizingMaskIntoConstraints = false

        connectBtn.title = L("连接", "Connect")
        connectBtn.bezelStyle = .rounded
        connectBtn.keyEquivalent = "\r"
        connectBtn.target = self
        connectBtn.action = #selector(handleConnect)
        connectBtn.translatesAutoresizingMaskIntoConstraints = false

        content.addSubview(spinner)
        content.addSubview(statusLabel)
        content.addSubview(cancelBtn)
        content.addSubview(saveBtn)
        content.addSubview(connectBtn)

        NSLayoutConstraint.activate([
            leftContainer.topAnchor.constraint(equalTo: content.topAnchor, constant: 16),
            leftContainer.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 16),
            leftContainer.bottomAnchor.constraint(equalTo: connectBtn.topAnchor, constant: -14),
            leftContainer.widthAnchor.constraint(equalToConstant: 218),

            listHeader.topAnchor.constraint(equalTo: leftContainer.topAnchor),
            listHeader.leadingAnchor.constraint(equalTo: leftContainer.leadingAnchor, constant: 2),
            listHeader.trailingAnchor.constraint(equalTo: leftContainer.trailingAnchor),

            scroll.topAnchor.constraint(equalTo: listHeader.bottomAnchor, constant: 6),
            scroll.leadingAnchor.constraint(equalTo: leftContainer.leadingAnchor),
            scroll.trailingAnchor.constraint(equalTo: leftContainer.trailingAnchor),
            scroll.bottomAnchor.constraint(equalTo: newBtn.topAnchor, constant: -8),

            newBtn.leadingAnchor.constraint(equalTo: leftContainer.leadingAnchor),
            newBtn.bottomAnchor.constraint(equalTo: leftContainer.bottomAnchor),

            deleteBtn.leadingAnchor.constraint(equalTo: newBtn.trailingAnchor, constant: 6),
            deleteBtn.bottomAnchor.constraint(equalTo: leftContainer.bottomAnchor),

            rightContainer.topAnchor.constraint(equalTo: content.topAnchor, constant: 16),
            rightContainer.leadingAnchor.constraint(equalTo: leftContainer.trailingAnchor, constant: 18),
            rightContainer.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -18),
            rightContainer.bottomAnchor.constraint(equalTo: connectBtn.topAnchor, constant: -14),

            formStack.topAnchor.constraint(equalTo: rightContainer.topAnchor),
            formStack.leadingAnchor.constraint(equalTo: rightContainer.leadingAnchor),
            formStack.trailingAnchor.constraint(equalTo: rightContainer.trailingAnchor),

            spinner.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 18),
            spinner.centerYAnchor.constraint(equalTo: connectBtn.centerYAnchor),

            statusLabel.leadingAnchor.constraint(equalTo: spinner.trailingAnchor, constant: 8),
            statusLabel.trailingAnchor.constraint(lessThanOrEqualTo: cancelBtn.leadingAnchor, constant: -12),
            statusLabel.centerYAnchor.constraint(equalTo: connectBtn.centerYAnchor),

            connectBtn.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -18),
            connectBtn.bottomAnchor.constraint(equalTo: content.bottomAnchor, constant: -14),
            connectBtn.widthAnchor.constraint(greaterThanOrEqualToConstant: 82),

            saveBtn.trailingAnchor.constraint(equalTo: connectBtn.leadingAnchor, constant: -8),
            saveBtn.centerYAnchor.constraint(equalTo: connectBtn.centerYAnchor),

            cancelBtn.trailingAnchor.constraint(equalTo: saveBtn.leadingAnchor, constant: -8),
            cancelBtn.centerYAnchor.constraint(equalTo: connectBtn.centerYAnchor)
        ])

        handleProtocolChanged()
    }

    private func makeFormLabel(_ text: String) -> NSTextField {
        let lbl = NSTextField(labelWithString: text)
        lbl.font = .systemFont(ofSize: 12, weight: .medium)
        lbl.alignment = .right
        lbl.translatesAutoresizingMaskIntoConstraints = false
        lbl.widthAnchor.constraint(equalToConstant: 102).isActive = true
        return lbl
    }

    private func makeFieldRow(label: String, field: NSTextField, placeholder: String) -> NSStackView {
        let lbl = makeFormLabel(label)
        field.placeholderString = placeholder
        field.font = .systemFont(ofSize: 12.5)
        let row = NSStackView(views: [lbl, field])
        row.orientation = .horizontal
        row.spacing = 8
        row.alignment = .centerY
        return row
    }

    // MARK: - Bookmarks Data

    private func reloadBookmarks(selectID: UUID?) {
        bookmarks = ServerBookmarkStore.shared.allBookmarks()
        tableView.reloadData()
        if let selectID, let idx = bookmarks.firstIndex(where: { $0.id == selectID }) {
            selectedBookmarkID = selectID
            tableView.selectRowIndexes(IndexSet(integer: idx), byExtendingSelection: false)
            populateForm(from: bookmarks[idx])
        } else {
            deleteBtn.isEnabled = (selectedBookmarkID != nil)
        }
    }

    private func currentSelectedProtocol() -> RemoteProtocol {
        if let raw = protoPopup.selectedItem?.representedObject as? String,
           let proto = RemoteProtocol(rawValue: raw) {
            return proto
        }
        return .smb
    }

    private func selectProtocol(_ proto: RemoteProtocol) {
        for idx in 0..<protoPopup.numberOfItems {
            if let raw = protoPopup.item(at: idx)?.representedObject as? String, raw == proto.rawValue {
                protoPopup.selectItem(at: idx)
                break
            }
        }
        handleProtocolChanged()
    }

    private func selectS3Preset(_ preset: S3VendorPreset) {
        for idx in 0..<s3PresetPopup.numberOfItems {
            if (s3PresetPopup.item(at: idx)?.representedObject as? String) == preset.rawValue {
                s3PresetPopup.selectItem(at: idx)
                break
            }
        }
    }

    private func populateForm(from bm: ServerBookmark) {
        selectedBookmarkID = bm.id
        nameField.stringValue = bm.name
        selectProtocol(bm.proto)
        if bm.proto == .s3 {
            let lowerHost = (bm.s3Endpoint ?? bm.host).lowercased()
            if lowerHost.contains("r2.cloudflarestorage.com") {
                selectS3Preset(.cloudflareR2)
            } else if lowerHost.contains("backblazeb2.com") {
                selectS3Preset(.backblazeB2)
            } else if !bm.useTLS && bm.s3UsePathStyle {
                selectS3Preset(.minio)
            } else if bm.s3UsePathStyle {
                selectS3Preset(.custom)
            } else {
                selectS3Preset(.awsS3)
            }
            loadedBookmarkS3UsePathStyle = bm.s3UsePathStyle
        } else {
            loadedBookmarkS3UsePathStyle = nil
        }
        hostField.stringValue = bm.host
        portField.stringValue = bm.port.map(String.init) ?? ""
        pathField.stringValue = bm.initialPath
        userField.stringValue = bm.username
        s3RegionField.stringValue = bm.s3Region ?? ""
        s3BucketField.stringValue = bm.s3Bucket ?? ""
        sshKeyField.stringValue = bm.sshIdentityFilePath ?? ""
        useTLSCheck.state = bm.useTLS ? .on : .off
        allowInsecureTLSCheck.state = bm.allowInsecureTLS ? .on : .off
        pinSidebarCheck.state = bm.pinnedInSidebar ? .on : .off
        let secretKind: ServerSecretKind = bm.proto == .s3 ? .s3SecretKey : .password
        if let savedSecret = ServerKeychainVault.shared.loadSecret(for: bm.id, kind: secretKind) {
            passwordField.stringValue = savedSecret
        } else {
            passwordField.stringValue = ""
        }
        deleteBtn.isEnabled = true
    }

    private func buildBookmarkFromForm() -> ServerBookmark? {
        let host = hostField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !host.isEmpty else {
            setStatus(L("请输入服务器主机名或 IP 地址。", "Please enter a server host or IP address."), isError: true)
            return nil
        }
        let proto = currentSelectedProtocol()
        let parsedPort = Int(portField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines))
        let name = nameField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        let path = pathField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        let user = userField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        let region = s3RegionField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        let bucket = s3BucketField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        let sshKey = sshKeyField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        let presetRaw = s3PresetPopup.selectedItem?.representedObject as? String
        let preset = presetRaw.flatMap(S3VendorPreset.init(rawValue:)) ?? .awsS3

        return ServerBookmark(
            id: selectedBookmarkID ?? UUID(),
            name: name.isEmpty ? host : name,
            proto: proto,
            host: host,
            port: parsedPort,
            username: user,
            initialPath: path.isEmpty ? "/" : path,
            useTLS: proto == .ftps || ((proto == .webdav || proto == .s3) && useTLSCheck.state == .on),
            allowInsecureTLS: (proto == .webdav || proto == .s3) && allowInsecureTLSCheck.state == .on,
            sshIdentityFilePath: proto == .sftp && !sshKey.isEmpty ? (sshKey as NSString).expandingTildeInPath : nil,
            s3Region: proto == .s3 ? (region.isEmpty ? preset.defaultRegion : region) : nil,
            s3Bucket: proto == .s3 && !bucket.isEmpty ? bucket : nil,
            s3Endpoint: proto == .s3 ? host : nil,
            s3UsePathStyle: proto == .s3 ? (loadedBookmarkS3UsePathStyle ?? preset.defaultUsePathStyle) : false,
            pinnedInSidebar: pinSidebarCheck.state == .on
        )
    }

    private func setBusy(_ busy: Bool, message: String = "", isError: Bool = false) {
        connectBtn.isEnabled = !busy
        saveBtn.isEnabled = !busy
        if busy {
            spinner.startAnimation(nil)
        } else {
            spinner.stopAnimation(nil)
        }
        setStatus(message, isError: isError)
    }

    private func setStatus(_ text: String, isError: Bool = false) {
        statusLabel.stringValue = text
        statusLabel.textColor = isError ? .systemRed : .secondaryLabelColor
    }

    // MARK: - Actions

    @objc private func handleProtocolChanged() {
        let proto = currentSelectedProtocol()
        portField.placeholderString = "\(proto.defaultPort)"
        s3ConfigRow?.isHidden = (proto != .s3)
        sshKeyRow?.isHidden = (proto != .sftp)
        let supportsTLSChoice = (proto == .webdav || proto == .s3)
        useTLSCheck.isHidden = !supportsTLSChoice
        allowInsecureTLSCheck.isHidden = !supportsTLSChoice
        if proto == .webdav {
            useTLSCheck.state = .on
        } else if proto == .s3 {
            let presetRaw = s3PresetPopup.selectedItem?.representedObject as? String
            let preset = presetRaw.flatMap(S3VendorPreset.init(rawValue:)) ?? .awsS3
            useTLSCheck.state = (preset == .minio) ? .off : .on
            if hostField.stringValue.isEmpty {
                handleS3PresetChanged()
            }
        }
    }

    @objc private func handleChooseSSHKey() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        panel.showsHiddenFiles = true
        let sshDir = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".ssh")
        if FileManager.default.fileExists(atPath: sshDir.path) {
            panel.directoryURL = sshDir
        }
        panel.title = L("选择 SSH 私钥文件", "Choose SSH Private Key")
        if panel.runModal() == .OK, let url = panel.url {
            sshKeyField.stringValue = url.path
        }
    }

    @objc private func handleS3PresetChanged() {
        guard let raw = s3PresetPopup.selectedItem?.representedObject as? String,
              let preset = S3VendorPreset(rawValue: raw) else { return }
        loadedBookmarkS3UsePathStyle = nil
        hostField.placeholderString = preset.endpointPlaceholder
        useTLSCheck.state = (preset == .minio) ? .off : .on
        if s3RegionField.stringValue.isEmpty {
            s3RegionField.stringValue = preset.defaultRegion
        }
    }

    @objc private func handleQuickURLCommit() {
        let raw = quickURLField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !raw.isEmpty else { return }
        guard let parsed = ServerBookmark.parseURL(raw) else {
            setStatus(L("无法识别该服务器地址格式，请检查协议和主机名。", "Could not parse server URL. Check protocol and hostname."), isError: true)
            return
        }
        selectedBookmarkID = nil
        populateForm(from: parsed.bookmark)
        if let extracted = parsed.extractedPassword, !extracted.isEmpty {
            passwordField.stringValue = extracted
        }
        setStatus(L("已解析服务器地址，可直接连接或保存书签。", "Server address parsed. Ready to connect or save."))
    }

    @objc private func handleNewBookmark() {
        selectedBookmarkID = nil
        loadedBookmarkS3UsePathStyle = nil
        tableView.deselectAll(nil)
        quickURLField.stringValue = ""
        nameField.stringValue = ""
        selectProtocol(.smb)
        hostField.stringValue = ""
        portField.stringValue = ""
        pathField.stringValue = ""
        userField.stringValue = ""
        passwordField.stringValue = ""
        sshKeyField.stringValue = ""
        useTLSCheck.state = .on
        allowInsecureTLSCheck.state = .off
        saveKeychainCheck.state = .on
        pinSidebarCheck.state = .on
        deleteBtn.isEnabled = false
        setStatus("")
        window?.makeFirstResponder(hostField)
    }

    @objc private func handleSaveBookmark() {
        guard let bm = buildBookmarkFromForm() else { return }
        do {
            try ServerBookmarkStore.shared.upsert(bm)
            let pwd = passwordField.stringValue
            let secretKind: ServerSecretKind = bm.proto == .s3 ? .s3SecretKey : .password
            if saveKeychainCheck.state == .on && !pwd.isEmpty {
                try ServerKeychainVault.shared.saveSecret(pwd, for: bm.id, kind: secretKind)
            }
            reloadBookmarks(selectID: bm.id)
            setStatus(L("书签已安全保存。", "Bookmark saved."))
        } catch {
            setStatus(error.localizedDescription, isError: true)
        }
    }

    @objc private func handleDeleteBookmark() {
        guard let id = selectedBookmarkID else { return }
        try? ServerBookmarkStore.shared.delete(id: id)
        handleNewBookmark()
        reloadBookmarks(selectID: nil)
        setStatus(L("已删除所选服务器书签及钥匙串凭据。", "Deleted server bookmark and Keychain credentials."))
    }

    @objc private func handleCancel() {
        dismissSheet()
    }

    @objc private func handleTableDoubleClick() {
        let row = tableView.clickedRow
        guard row >= 0 && row < bookmarks.count else { return }
        populateForm(from: bookmarks[row])
        handleConnect()
    }

    @objc private func handleConnect() {
        guard let bm = buildBookmarkFromForm() else { return }
        let pwd = passwordField.stringValue
        let secretKind: ServerSecretKind = bm.proto == .s3 ? .s3SecretKey : .password
        if saveKeychainCheck.state == .on {
            try? ServerBookmarkStore.shared.upsert(bm)
            if !pwd.isEmpty {
                try? ServerKeychainVault.shared.saveSecret(pwd, for: bm.id, kind: secretKind)
            }
            reloadBookmarks(selectID: bm.id)
        }

        let effectiveSecret = pwd.isEmpty ? ServerKeychainVault.shared.loadSecret(for: bm.id, kind: secretKind) : pwd

        if bm.proto.isNativeMountProtocol {
            setBusy(true, message: L("正在通过系统 NetFS 挂载 \(bm.host)...", "Mounting \(bm.host) via NetFS..."))
            mountTask?.cancel()
            mountTask = Task { @MainActor [weak self] in
                guard let self else { return }
                do {
                    let mountURL = try await NetFSMountService.shared.mount(bookmark: bm, password: effectiveSecret)
                    ServerBookmarkStore.shared.touchLastConnected(id: bm.id)
                    self.setBusy(false, message: L("挂载成功：\(mountURL.path)", "Mounted: \(mountURL.path)"))
                    self.onDidMountLocalVolume?(mountURL, bm)
                    self.dismissSheet()
                } catch {
                    self.setBusy(false, message: error.localizedDescription, isError: true)
                }
            }
        } else {
            if let handler = onDidConnectRemoteBookmark {
                ServerBookmarkStore.shared.touchLastConnected(id: bm.id)
                handler(bm, effectiveSecret)
                dismissSheet()
            } else {
                setStatus(L("该远程 VFS 协议已保存书签。", "Remote VFS bookmark saved."), isError: false)
            }
        }
    }

    // MARK: - NSTableViewDataSource / Delegate

    public func numberOfRows(in tableView: NSTableView) -> Int {
        bookmarks.count
    }

    public func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        guard row >= 0 && row < bookmarks.count else { return nil }
        let bm = bookmarks[row]
        let cell = NSTableCellView()
        let icon = NSImageView()
        icon.translatesAutoresizingMaskIntoConstraints = false
        icon.image = NSImage(systemSymbolName: bm.proto.symbolName, accessibilityDescription: nil)
        icon.contentTintColor = .controlAccentColor

        let titleLbl = NSTextField(labelWithString: bm.name)
        titleLbl.font = .systemFont(ofSize: 12.5, weight: .medium)
        titleLbl.lineBreakMode = .byTruncatingTail
        titleLbl.translatesAutoresizingMaskIntoConstraints = false

        let subLbl = NSTextField(labelWithString: bm.displaySubtitle)
        subLbl.font = .systemFont(ofSize: 10.5)
        subLbl.textColor = .secondaryLabelColor
        subLbl.lineBreakMode = .byTruncatingMiddle
        subLbl.translatesAutoresizingMaskIntoConstraints = false

        cell.addSubview(icon)
        cell.addSubview(titleLbl)
        cell.addSubview(subLbl)

        NSLayoutConstraint.activate([
            icon.leadingAnchor.constraint(equalTo: cell.leadingAnchor, constant: 6),
            icon.centerYAnchor.constraint(equalTo: cell.centerYAnchor),
            icon.widthAnchor.constraint(equalToConstant: 18),
            icon.heightAnchor.constraint(equalToConstant: 18),

            titleLbl.leadingAnchor.constraint(equalTo: icon.trailingAnchor, constant: 8),
            titleLbl.trailingAnchor.constraint(equalTo: cell.trailingAnchor, constant: -6),
            titleLbl.topAnchor.constraint(equalTo: cell.topAnchor, constant: 4),

            subLbl.leadingAnchor.constraint(equalTo: titleLbl.leadingAnchor),
            subLbl.trailingAnchor.constraint(equalTo: titleLbl.trailingAnchor),
            subLbl.topAnchor.constraint(equalTo: titleLbl.bottomAnchor, constant: 1)
        ])
        return cell
    }

    public func tableViewSelectionDidChange(_ notification: Notification) {
        let row = tableView.selectedRow
        guard row >= 0 && row < bookmarks.count else {
            deleteBtn.isEnabled = false
            return
        }
        populateForm(from: bookmarks[row])
    }
}
