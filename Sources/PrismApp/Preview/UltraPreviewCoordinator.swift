import Foundation
import AppKit
import Quartz
import PrismCore

/// 极速空格键预览协调器（原生 QuickLook + 扩展容器硬解播放器 + 压缩包单文件提取 + 无后缀/点文件纯文本预览 + 不抢夺主窗焦点）
@MainActor
public final class UltraPreviewCoordinator: NSObject, QLPreviewPanelDataSource, QLPreviewPanelDelegate {
    public static let shared = UltraPreviewCoordinator()

    private var previewURLs: [URL] = []
    private var tempExtractedURLs: [URL] = []
    private var probeGeneration: Int = 0
    private var lastToggleTimestamp: TimeInterval = 0
    private let toggleCooldown: TimeInterval = 0.14
    private weak var hostWindow: NSWindow?
    private var magnifyMonitor: Any?
    private var panelCloseObserver: NSObjectProtocol?
    private var localizationObserver: NSObjectProtocol?

    public override init() {
        super.init()
        localizationObserver = NotificationCenter.default.addObserver(
            forName: LocalizationManager.didChangeNotification,
            object: nil,
            queue: .main
        ) { _ in
            MainActor.assumeIsolated {
                if QLPreviewPanel.sharedPreviewPanelExists(),
                   let ql = QLPreviewPanel.shared(), ql.isVisible {
                    ql.reloadData()
                }
            }
        }
    }

    deinit {
        if let obs = localizationObserver { NotificationCenter.default.removeObserver(obs) }
    }

    /// 预览打开时按下方向键（Up/Down/Left/Right）的回调，由活跃窗格接管并实时切换选中项
    public var onArrowNavigate: ((UInt16) -> Void)?
    /// 预览打开时按下 ⌘⌫ 删除当前项的回调
    public var onDeleteShortcut: (() -> Void)?
    /// 保留兼容性回调（为防止关闭时图标被异常拉伸变形，QuickLook 过渡动画统一采用平滑淡入淡出）
    public var onSourceFrameForURL: ((URL) -> NSRect)?

    /// 无论通过空格/ESC 还是系统红叉/endPreviewPanelControl 关闭 QuickLook，均确保清理事件监听与临时文件
    public func handleQuickLookDidClose() {
        probeGeneration += 1
        removeMagnifyMonitor()
        cleanupTempFiles()
        if let obs = panelCloseObserver {
            NotificationCenter.default.removeObserver(obs)
            panelCloseObserver = nil
        }
    }

    private func closeQuickLook(panel: QLPreviewPanel) {
        handleQuickLookDidClose()
        panel.orderOut(nil)
        if let host = hostWindow, host.isVisible {
            host.makeKey()
        }
    }

    private func installMagnifyMonitorIfNeeded() {
        guard magnifyMonitor == nil else { return }
        magnifyMonitor = NSEvent.addLocalMonitorForEvents(matching: .magnify) { event in
            guard QLPreviewPanel.sharedPreviewPanelExists(),
                  let ql = QLPreviewPanel.shared(),
                  ql.isVisible else { return event }
            let screenPt = NSEvent.mouseLocation
            if ql.frame.contains(screenPt) && NSApp.keyWindow !== ql {
                ql.makeKey()
            }
            return event
        }
    }

    private func removeMagnifyMonitor() {
        if let monitor = magnifyMonitor {
            NSEvent.removeMonitor(monitor)
            magnifyMonitor = nil
        }
    }

    public func togglePreview(for items: [FileItem], relativeTo window: NSWindow?) {
        let now = ProcessInfo.processInfo.systemUptime
        guard now - lastToggleTimestamp >= toggleCooldown else { return }
        lastToggleTimestamp = now
        if let window { self.hostWindow = window }

        let qlVisible = QLPreviewPanel.sharedPreviewPanelExists() && QLPreviewPanel.shared()?.isVisible == true
        let mediaVisible = MediaPlayerPreviewPanel.shared.isVisible
        if qlVisible || mediaVisible {
            probeGeneration += 1
            if qlVisible, let panel = QLPreviewPanel.shared() {
                closeQuickLook(panel: panel)
            }
            if mediaVisible {
                MediaPlayerPreviewPanel.shared.closePanel()
            }
            return
        }

        if items.contains(where: { $0.archivePath != nil }) {
            probeGeneration += 1
            let gen = probeGeneration
            Task { @MainActor [weak self] in
                let resolved = await Self.resolveArchivePreviewURLsAsync(for: items)
                guard let self, self.probeGeneration == gen else { return }
                self.tempExtractedURLs.append(contentsOf: resolved.tempURLs)
                self.presentResolvedURLs(resolved.urls, isSelectionUpdate: false)
            }
            return
        }

        let urls = resolveLocalPreviewURLs(for: items)
        presentResolvedURLs(urls, isSelectionUpdate: false)
    }

    public func updateSelection(for items: [FileItem]) {
        let qlVisible = QLPreviewPanel.sharedPreviewPanelExists() && QLPreviewPanel.shared()?.isVisible == true
        let mediaVisible = MediaPlayerPreviewPanel.shared.isVisible
        guard qlVisible || mediaVisible else { return }

        if items.contains(where: { $0.archivePath != nil }) {
            probeGeneration += 1
            let gen = probeGeneration
            Task { @MainActor [weak self] in
                let resolved = await Self.resolveArchivePreviewURLsAsync(for: items)
                guard let self, self.probeGeneration == gen else { return }
                let stillOpen = (QLPreviewPanel.sharedPreviewPanelExists() && QLPreviewPanel.shared()?.isVisible == true) || MediaPlayerPreviewPanel.shared.isVisible
                guard stillOpen else { return }
                self.cleanupTempFiles()
                self.tempExtractedURLs.append(contentsOf: resolved.tempURLs)
                self.presentResolvedURLs(resolved.urls, isSelectionUpdate: true)
            }
            return
        }

        let urls = resolveLocalPreviewURLs(for: items)
        presentResolvedURLs(urls, isSelectionUpdate: true)
    }

    private func presentResolvedURLs(_ urls: [URL], isSelectionUpdate: Bool) {
        guard let first = urls.first else {
            if isSelectionUpdate {
                if QLPreviewPanel.sharedPreviewPanelExists(), let panel = QLPreviewPanel.shared(), panel.isVisible {
                    closeQuickLook(panel: panel)
                }
                if MediaPlayerPreviewPanel.shared.isVisible {
                    MediaPlayerPreviewPanel.shared.closePanel()
                }
            }
            return
        }
        let ext = first.pathExtension.lowercased()

        // 1. 扩展容器格式（MKV / AV1 / FLV / WMV / RMVB / AVI 等）直接走内置硬解播放器；WebM 交给原生 QuickLook
        if MediaPlayerPreviewPanel.extendedVideoExtensions.contains(ext) {
            if isSelectionUpdate { probeGeneration += 1 }
            openBuiltInPlayer(url: first, forceRemux: false)
            return
        }

        // 2. MP4 / MOV / M4V：按用户设置策略先检测原生兼容性，再按选择弹窗询问或自动无损补 hvc1 标签
        if MediaPlayerPreviewPanel.nativeVideoExtensions.contains(ext) {
            let mode = ThemeConfig.load().videoPreviewCompatibilityMode
            if mode == .nativeQuickLookOnly {
                if isSelectionUpdate { probeGeneration += 1 }
                openQuickLook(urls: urls)
                return
            }

            probeGeneration += 1
            let gen = probeGeneration
            Task { @MainActor [weak self] in
                let report = await MediaPlayerPreviewPanel.inspectNativeCompatibility(for: first)
                guard let self, self.probeGeneration == gen else { return }
                if isSelectionUpdate {
                    let stillOpen = (QLPreviewPanel.sharedPreviewPanelExists() && QLPreviewPanel.shared()?.isVisible == true) || MediaPlayerPreviewPanel.shared.isVisible
                    guard stillOpen else { return }
                }

                if report.isNativePlayable {
                    self.openQuickLook(urls: urls)
                    return
                }

                if isSelectionUpdate {
                    if mode == .autoRemuxToBuiltInPlayer || MediaPlayerPreviewPanel.shared.isVisible {
                        self.openBuiltInPlayer(url: first, forceRemux: true)
                    } else {
                        self.openQuickLook(urls: urls)
                    }
                } else {
                    switch mode {
                    case .nativeQuickLookOnly:
                        self.openQuickLook(urls: urls)
                    case .autoRemuxToBuiltInPlayer:
                        self.openBuiltInPlayer(url: first, forceRemux: true)
                    case .askBeforeRemux:
                        self.promptRemuxChoice(for: first, allURLs: urls, report: report)
                    }
                }
            }
            return
        }

        if isSelectionUpdate { probeGeneration += 1 }
        openQuickLook(urls: urls)
    }

    /// 当前键盘焦点是否落在 QuickLook 或内置媒体预览浮窗上（供 PrismWindow 实现单击 1 次穿透切回）
    public var isPreviewPanelKeyWindow: Bool {
        guard let keyWin = NSApp.keyWindow else { return false }
        if QLPreviewPanel.sharedPreviewPanelExists(), let ql = QLPreviewPanel.shared(), ql.isVisible, keyWin === ql {
            return true
        }
        if MediaPlayerPreviewPanel.shared.isVisible, let mediaWin = MediaPlayerPreviewPanel.shared.window, keyWin === mediaWin {
            return true
        }
        return false
    }

    private func keepHostWindowFocusedIfQuickLookStoleKey(host: NSWindow?, panel: QLPreviewPanel) {
        guard let host, host.isVisible else { return }
        if NSApp.keyWindow !== host {
            host.makeKey()
        }
        let delays: [TimeInterval] = [0.0, 0.05, 0.15]
        for delay in delays {
            DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak host, weak panel] in
                guard let host, let panel, panel.isVisible, host.isVisible, NSApp.isActive else { return }
                if NSApp.keyWindow === panel {
                    host.makeKey()
                }
            }
        }
    }

    private func openBuiltInPlayer(url: URL, forceRemux: Bool) {
        if QLPreviewPanel.sharedPreviewPanelExists(), let ql = QLPreviewPanel.shared(), ql.isVisible {
            removeMagnifyMonitor()
            ql.orderOut(nil)
        }
        MediaPlayerPreviewPanel.shared.onArrowNavigate = onArrowNavigate
        MediaPlayerPreviewPanel.shared.onDeleteShortcut = onDeleteShortcut
        MediaPlayerPreviewPanel.shared.show(url: url, forceRemux: forceRemux, relativeTo: hostWindow)
    }

    private func openQuickLook(urls: [URL]) {
        if MediaPlayerPreviewPanel.shared.isVisible {
            MediaPlayerPreviewPanel.shared.closePanel()
        }
        let previousURLs = self.previewURLs
        self.previewURLs = urls
        guard let panel = QLPreviewPanel.shared() else { return }
        let wasVisible = panel.isVisible
        let needsRebind = (panel.dataSource !== self) || (panel.delegate !== self)
        if panel.dataSource !== self {
            panel.dataSource = self
        }
        if panel.delegate !== self {
            panel.delegate = self
        }

        // 让 QuickLook 浮动在 Prism 主窗口之上而不抢夺主窗口键盘/点击焦点，单击主窗口其他项即可 1 次直切
        // 悬停双指捏合时通过 magnifyMonitor 自动激活缩放，且 ⌘⌫ 无论焦点在主窗还是预览窗均可直达删除并刷新下一项
        panel.becomesKeyOnlyIfNeeded = true
        panel.hidesOnDeactivate = false
        installMagnifyMonitorIfNeeded()
        if panelCloseObserver == nil {
            panelCloseObserver = NotificationCenter.default.addObserver(
                forName: NSWindow.willCloseNotification,
                object: panel,
                queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated {
                    self?.handleQuickLookDidClose()
                }
            }
        }

        if wasVisible {
            if urls != previousURLs {
                panel.currentPreviewItemIndex = 0
                panel.reloadData()
                panel.refreshCurrentPreviewItem()
                keepHostWindowFocusedIfQuickLookStoleKey(host: hostWindow, panel: panel)
            }
        } else {
            if needsRebind || urls != previousURLs {
                panel.currentPreviewItemIndex = 0
                panel.reloadData()
            }
            panel.orderFront(nil)
            keepHostWindowFocusedIfQuickLookStoleKey(host: hostWindow, panel: panel)
        }
    }

    private func promptRemuxChoice(for url: URL, allURLs: [URL], report: MediaPlayerPreviewPanel.VideoCompatibilityReport) {
        let alert = NSAlert()
        if report.needsHEVCTagFix {
            alert.messageText = L("检测到 HEVC (hev1) 视频封装", "HEVC (hev1) Video Container Detected")
            alert.informativeText = L("「\(url.lastPathComponent)」的视频编码标签为 hev1，系统原生快速预览无法直接播放。\n\n是否使用 FFmpeg 无损补充 hvc1 标签（不重新编码、完整保留原画质/色彩/HDR、不修改原文件）并在 Prism 内置硬件加速播放器中播放？\n（你也可随时在「设置 → 浏览与预览」中修改默认策略）", "\"\(url.lastPathComponent)\" uses the hev1 codec tag, which macOS Quick Look cannot play directly.\n\nRemux losslessly with an hvc1 tag via FFmpeg (no re-encoding, full HDR/quality preserved, original file untouched) and play in Prism's hardware-accelerated player?\n(You can change the default policy anytime in Preferences → Browsing & Preview.)")
        } else {
            let codecDesc = report.codecName?.uppercased() ?? L("非原生", "Non-Native")
            alert.messageText = L("检测到系统原生预览不兼容的视频格式（\(codecDesc)）", "Incompatible Video Format (\(codecDesc))")
            alert.informativeText = L("「\(url.lastPathComponent)」无法由系统原生快速预览直接播放。\n\n是否转交 Prism 内置硬件加速播放器（优先无损重封装或 VideoToolbox 硬解，不修改原文件）进行播放？", "\"\(url.lastPathComponent)\" cannot be played directly by Quick Look.\n\nOpen in Prism's hardware-accelerated player (lossless remux or VideoToolbox decoding, original file untouched)?")
        }
        alert.addButton(withTitle: L("无损加标签并播放（推荐）", "Lossless Tag & Play (Recommended)"))
        alert.addButton(withTitle: L("始终自动无损播放", "Always Auto-Play Losslessly"))
        alert.addButton(withTitle: L("仍用系统原生预览", "Use System Quick Look Anyway"))

        let response = alert.runModal()
        switch response {
        case .alertFirstButtonReturn:
            openBuiltInPlayer(url: url, forceRemux: true)
        case .alertSecondButtonReturn:
            _ = ThemeConfig.update {
                $0.videoPreviewCompatibilityMode = .autoRemuxToBuiltInPlayer
            }
            openBuiltInPlayer(url: url, forceRemux: true)
        default:
            openQuickLook(urls: allURLs)
        }
    }

    /// 为 .gitignore / .env / Makefile / LICENSE 等无后缀或点开头纯文本文件创建轻量 .txt 镜像以支持原生 QuickLook 文本预览（跳过云端未下载文件）
    private nonisolated static func materializePlainTextPreviewIfNeededStatic(for url: URL, isDirectory: Bool) -> (url: URL, tempURL: URL?) {
        guard !isDirectory else { return (url, nil) }
        if CloudGuard.isDatalessOrSymlinkTargetDataless(url) { return (url, nil) }
        let name = url.lastPathComponent
        let ext = url.pathExtension.lowercased()
        let knownDotOrNoExtNames: Set<String> = [
            ".gitignore", ".gitattributes", ".gitmodules", ".dockerignore", ".editorconfig",
            ".env", ".env.local", ".env.example", ".zshrc", ".zprofile", ".bashrc", ".bash_profile",
            ".vimrc", ".npmrc", ".yarnrc", ".prettierignore", ".eslintignore", ".clang-format",
            "makefile", "dockerfile", "license", "notice", "readme", "changelog", "authors", "procfile", "gemfile", "podfile"
        ]
        let isDotOrExtensionless = ext.isEmpty || (name.hasPrefix(".") && !name.dropFirst().contains(".")) || knownDotOrNoExtNames.contains(name.lowercased())
        guard isDotOrExtensionless else { return (url, nil) }

        // 云盘零下载守卫：严禁读取尚未落盘的云端占位文件
        if CloudGuard.isDatalessOrSymlinkTargetDataless(url) { return (url, nil) }
        let resolvedURL = url.resolvingSymlinksInPath()
        if resolvedURL.path != url.path && CloudGuard.isDatalessOrSymlinkTargetDataless(resolvedURL) { return (url, nil) }

        // 强判普通文件 (S_ISREG) 并以 O_NONBLOCK 读取前 4 KB，杜绝 FIFO/设备节点挂死主线程
        var st = stat()
        guard stat(url.path, &st) == 0,
              (st.st_mode & S_IFMT) == S_IFREG,
              st.st_size >= 0 && st.st_size <= 2 * 1024 * 1024 else {
            return (url, nil)
        }
        let fd = Darwin.open(url.path, O_RDONLY | O_NONBLOCK | O_NOFOLLOW)
        guard fd >= 0 else { return (url, nil) }
        var buf = [UInt8](repeating: 0, count: 4096)
        let bytesRead = Darwin.read(fd, &buf, buf.count)
        Darwin.close(fd)
        guard bytesRead >= 0 else { return (url, nil) }
        var sample = Data(buf.prefix(bytesRead))
        if sample.contains(0) { return (url, nil) }
        // 若 4KB 截断在多字节 UTF-8 字符中间，安全剥离末尾最多 3 字节残留续字节后再验证 UTF-8
        if !sample.isEmpty && String(data: sample, encoding: .utf8) == nil {
            var validUTF8 = false
            for drop in 1...min(3, sample.count - 1) {
                if String(data: sample.dropLast(drop), encoding: .utf8) != nil {
                    sample = Data(sample.dropLast(drop))
                    validUTF8 = true
                    break
                }
            }
            if !validUTF8 { return (url, nil) }
        }

        let rootTmp = FileManager.default.temporaryDirectory
            .appendingPathComponent("PrismQuickLookText", isDirectory: true)
        try? FileManager.default.createDirectory(at: rootTmp, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        _ = chmod(rootTmp.path, 0o700)
        let tmpDir = rootTmp.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try? FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        _ = chmod(tmpDir.path, 0o700)
        let safeName = name.hasPrefix(".") ? String(name.dropFirst()) : name
        let previewFile = tmpDir.appendingPathComponent("\(safeName).txt")
        if (try? FileManager.default.copyItem(at: url, to: previewFile)) != nil {
            _ = chmod(previewFile.path, 0o600)
            return (previewFile, previewFile)
        }
        return (url, nil)
    }

    private func resolveLocalPreviewURLs(for items: [FileItem]) -> [URL] {
        cleanupTempFiles()
        var urls: [URL] = []
        for item in items {
            let res = Self.materializePlainTextPreviewIfNeededStatic(for: item.url, isDirectory: item.isDirectory)
            if let tmp = res.tempURL { tempExtractedURLs.append(tmp) }
            urls.append(res.url)
        }
        return urls
    }

    /// 异步提取压缩包内预览条目，绝不阻塞 @MainActor 主线程
    private nonisolated static func resolveArchivePreviewURLsAsync(for items: [FileItem]) async -> (urls: [URL], tempURLs: [URL]) {
        await Task.detached(priority: .userInitiated) {
            var urls: [URL] = []
            var temps: [URL] = []
            for item in items {
                if let vPath = item.archivePath {
                    if !item.isDirectory,
                       let extracted = ArchiveService.extractSingleForPreview(archiveURL: vPath.archiveURL, innerPath: vPath.innerPath) {
                        temps.append(extracted)
                        let res = Self.materializePlainTextPreviewIfNeededStatic(for: extracted, isDirectory: false)
                        if let tmp = res.tempURL { temps.append(tmp) }
                        urls.append(res.url)
                    }
                } else {
                    let res = Self.materializePlainTextPreviewIfNeededStatic(for: item.url, isDirectory: item.isDirectory)
                    if let tmp = res.tempURL { temps.append(tmp) }
                    urls.append(res.url)
                }
            }
            return (urls, temps)
        }.value
    }

    private func cleanupTempFiles() {
        for url in tempExtractedURLs {
            try? FileManager.default.removeItem(at: url.deletingLastPathComponent())
        }
        tempExtractedURLs.removeAll()
    }

    nonisolated public func numberOfPreviewItems(in panel: QLPreviewPanel!) -> Int {
        MainActor.assumeIsolated { previewURLs.count }
    }

    nonisolated public func previewPanel(_ panel: QLPreviewPanel!, previewItemAt index: Int) -> (any QLPreviewItem)! {
        MainActor.assumeIsolated {
            guard index >= 0, index < previewURLs.count else {
                return URL(fileURLWithPath: "/dev/null") as NSURL
            }
            return previewURLs[index] as NSURL
        }
    }

    // 返回 .zero 让 macOS 使用干净克制的淡入淡出过渡，彻底消除关闭 QuickLook 时图标被异常放大拉伸的闪烁畸变
    nonisolated public func previewPanel(_ panel: QLPreviewPanel!, sourceFrameOnScreenFor item: (any QLPreviewItem)!) -> NSRect {
        .zero
    }

    /// 拦截 QuickLook 窗口上的空格键、方向键与 ⌘⌫ 删除事件：空格防抖关闭，方向键切换，⌘⌫ 删除当前项并自动切换下一项
    nonisolated public func previewPanel(_ panel: QLPreviewPanel!, handle event: NSEvent!) -> Bool {
        MainActor.assumeIsolated {
            guard let event, event.type == .keyDown else { return false }
            let mods = event.modifierFlags.intersection([.command, .option, .control])
            if event.keyCode == 51 && mods == .command {
                onDeleteShortcut?()
                return true
            }
            switch event.keyCode {
            case 49: // Spacebar
                if event.isARepeat { return true }
                let now = ProcessInfo.processInfo.systemUptime
                guard now - lastToggleTimestamp >= toggleCooldown else { return true }
                lastToggleTimestamp = now
                if let p = panel, p.isVisible {
                    closeQuickLook(panel: p)
                }
                return true
            case 123, 124, 125, 126: // Left, Right, Down, Up
                onArrowNavigate?(event.keyCode)
                return true
            default:
                return false
            }
        }
    }
}
