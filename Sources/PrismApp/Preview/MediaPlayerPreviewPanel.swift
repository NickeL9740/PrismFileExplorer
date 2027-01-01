import AppKit
import AVKit
import AVFoundation
import PrismCore

/// 轻量级空格键硬件加速视频预览面板：
/// 基于苹果原生 AVFoundation / VideoToolbox 硬件解码管线（与系统原生播放器同源，低功耗且完整保留原分辨率、广色域与 HDR 动态范围）
/// 专为系统原生 QuickLook 无法直接播放但编码受 AVFoundation 支持的封装（如 H.264/HEVC/ProRes 的 MKV/TS/FLV 及 hev1 标签 MP4/MOV）执行零重编码无损重封装 (-c:v copy -tag:v hvc1)
/// 对于 AVFoundation 无法直接硬件解码的编码（如 VP9 / VP8 / AV1 / WMV / RealVideo），即时跳过耗时重编码并展示保守提示，提供本机已安装兼容播放器的一键打开按钮或推荐播放器名称
@MainActor
public final class MediaPlayerPreviewPanel: NSWindowController, NSWindowDelegate {
    public static let shared = MediaPlayerPreviewPanel()

    public nonisolated static let extendedVideoExtensions: Set<String> = [
        "mkv", "av1", "flv", "wmv", "rmvb", "avi", "ts", "m2ts", "ogv"
    ]

    public nonisolated static let nativeVideoExtensions: Set<String> = [
        "mp4", "mov", "m4v"
    ]

    public struct VideoCompatibilityReport: Sendable {
        public let isNativePlayable: Bool
        public let codecName: String?
        public let codecTag: String?
        public let needsHEVCTagFix: Bool
    }

    private struct VideoStreamProbe: Sendable {
        let codec: String?
        let tag: String?
        let width: Int?
        let height: Int?
    }

    private struct PreparedPlaybackResult: Sendable {
        let url: URL?
        let tempURL: URL?
        let unsupportedCodec: String?
        let resolutionText: String?
        let errorMessage: String?
    }

    public var onArrowNavigate: ((UInt16) -> Void)?
    public var onDeleteShortcut: (() -> Void)?

    private let playerView = AVPlayerView()
    private let statusLabel = NSTextField(labelWithString: "")
    private let spinner = NSProgressIndicator()

    // 无法 QuickLook 播放时的保守回退提示卡片
    private let fallbackContainer = NSView()
    private let fallbackIconView = NSImageView()
    private let fallbackTitleLabel = NSTextField(labelWithString: "")
    private let fallbackDetailLabel = NSTextField(wrappingLabelWithString: "")
    private let fallbackHintLabel = NSTextField(wrappingLabelWithString: "")
    private let fallbackPlayersScroll = NSScrollView()
    private let fallbackPlayersDocView = PrismFlippedPlayerListView()
    private let fallbackButtonsStack = NSStackView()
    private var fallbackPlayersHeightConstraint: NSLayoutConstraint?
    private var detectedPlayersForCurrentFile: [DetectedVideoPlayer] = []

    private final class MonitorHandle: @unchecked Sendable {
        let token: Any
        init(_ token: Any) { self.token = token }
    }

    private var currentURL: URL?
    private var currentTempFile: URL?
    private var loadGeneration: Int = 0
    private var activeCancelToken: ToolLocator.ProcessCancelToken?
    private nonisolated(unsafe) var keyMonitor: MonitorHandle?
    private weak var hostWindow: NSWindow?

    private init() {
        let panel = NSPanel(
            contentRect: NSRect(x: 0, y: 0, width: 860, height: 540),
            styleMask: [.titled, .closable, .resizable, .utilityWindow, .hudWindow, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        panel.title = L("Prism 媒体快速预览", "Prism Media Preview")
        panel.isFloatingPanel = true
        panel.becomesKeyOnlyIfNeeded = true
        panel.isReleasedWhenClosed = false
        // 允许系统按显示器原生 EDR / HDR 动态范围输出（支持 HDR10 / HLG / Dolby Vision / P3 广色域）
        panel.colorSpace = nil
        panel.center()
        super.init(window: panel)
        panel.delegate = self
        setupUI()
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleLanguageChanged),
            name: LocalizationManager.didChangeNotification,
            object: nil
        )
    }

    required init?(coder: NSCoder) { fatalError() }

    deinit {
        NotificationCenter.default.removeObserver(self)
        if let handle = keyMonitor {
            keyMonitor = nil
            if Thread.isMainThread {
                NSEvent.removeMonitor(handle.token)
            } else {
                DispatchQueue.main.async {
                    NSEvent.removeMonitor(handle.token)
                }
            }
        }
    }

    @objc private func handleLanguageChanged() {
        if let url = currentURL {
            window?.title = L("Prism 硬件加速预览 — \(url.lastPathComponent)", "Prism Hardware Preview — \(url.lastPathComponent)")
        } else {
            window?.title = L("Prism 媒体快速预览", "Prism Media Preview")
        }
    }

    public var isVisible: Bool {
        window?.isVisible == true
    }

    /// 第一步：异步快速检测 MP4/MOV 是否可被系统原生直接硬解播放，或是否存在 hev1 标签 / 非原生编码
    public nonisolated static func inspectNativeCompatibility(for url: URL) async -> VideoCompatibilityReport {
        if CloudGuard.isDatalessOrSymlinkTargetDataless(url) {
            return VideoCompatibilityReport(isNativePlayable: false, codecName: nil, codecTag: nil, needsHEVCTagFix: false)
        }
        let asset = AVURLAsset(url: url)
        let avPlayable = (try? await asset.load(.isPlayable)) ?? true

        let probeInfo: VideoStreamProbe = await Task.detached(priority: .userInitiated) {
            Self.probeVideoStream(for: url)
        }.value

        let codecLower = probeInfo.codec?.lowercased()
        let tagLower = probeInfo.tag?.lowercased()
        let isHEV1 = (codecLower == "hevc" && tagLower == "hev1")

        return VideoCompatibilityReport(
            isNativePlayable: avPlayable && !isHEV1,
            codecName: probeInfo.codec,
            codecTag: probeInfo.tag,
            needsHEVCTagFix: isHEV1
        )
    }

    private nonisolated static func probeVideoStream(for url: URL) -> VideoStreamProbe {
        guard let ffprobe = ToolLocator.ffprobePath else {
            return VideoStreamProbe(codec: nil, tag: nil, width: nil, height: nil)
        }
        let res = ToolLocator.run(
            executable: ffprobe,
            arguments: [
                "-v", "error",
                "-protocol_whitelist", "file",
                "-enable_drefs", "0",
                "-select_streams", "v:0",
                "-show_entries", "stream=codec_name,codec_tag_string,width,height",
                "-of", "csv=p=0",
                url.path
            ],
            timeoutSeconds: 2.0
        )
        guard res.succeeded else {
            return VideoStreamProbe(codec: nil, tag: nil, width: nil, height: nil)
        }
        let line = res.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !line.isEmpty else {
            return VideoStreamProbe(codec: nil, tag: nil, width: nil, height: nil)
        }
        let parts = line.split(separator: ",", omittingEmptySubsequences: false).map { String($0).trimmingCharacters(in: .whitespaces) }
        let codec = parts.indices.contains(0) && !parts[0].isEmpty ? parts[0] : nil
        let tag = parts.indices.contains(1) && !parts[1].isEmpty ? parts[1] : nil
        let width = parts.indices.contains(2) ? Int(parts[2]) : nil
        let height = parts.indices.contains(3) ? Int(parts[3]) : nil
        return VideoStreamProbe(codec: codec, tag: tag, width: width, height: height)
    }

    private func setupUI() {
        guard let content = window?.contentView else { return }

        playerView.controlsStyle = .floating
        playerView.showsFullScreenToggleButton = true
        playerView.showsFrameSteppingButtons = true
        playerView.translatesAutoresizingMaskIntoConstraints = false
        content.addSubview(playerView)

        statusLabel.font = .systemFont(ofSize: 13, weight: .medium)
        statusLabel.textColor = .secondaryLabelColor
        statusLabel.alignment = .center
        statusLabel.translatesAutoresizingMaskIntoConstraints = false
        content.addSubview(statusLabel)

        spinner.style = .spinning
        spinner.controlSize = .regular
        spinner.isDisplayedWhenStopped = false
        spinner.translatesAutoresizingMaskIntoConstraints = false
        content.addSubview(spinner)

        // 保守回退提示卡片（VP9 / AV1 / 不支持编码时显示）
        fallbackContainer.wantsLayer = true
        fallbackContainer.layer?.cornerRadius = 14
        fallbackContainer.layer?.backgroundColor = NSColor(white: 0.14, alpha: 0.92).cgColor
        fallbackContainer.layer?.borderWidth = 1
        fallbackContainer.layer?.borderColor = NSColor(white: 1.0, alpha: 0.12).cgColor
        fallbackContainer.isHidden = true
        fallbackContainer.translatesAutoresizingMaskIntoConstraints = false
        content.addSubview(fallbackContainer)

        let symCfg = NSImage.SymbolConfiguration(pointSize: 34, weight: .medium)
        fallbackIconView.image = NSImage(systemSymbolName: "play.slash.fill", accessibilityDescription: nil)?
            .withSymbolConfiguration(symCfg)
        fallbackIconView.contentTintColor = .systemOrange
        fallbackIconView.translatesAutoresizingMaskIntoConstraints = false

        fallbackTitleLabel.font = .systemFont(ofSize: 16, weight: .semibold)
        fallbackTitleLabel.textColor = .labelColor
        fallbackTitleLabel.alignment = .center
        fallbackTitleLabel.translatesAutoresizingMaskIntoConstraints = false

        fallbackDetailLabel.font = .systemFont(ofSize: 12.5, weight: .regular)
        fallbackDetailLabel.textColor = .secondaryLabelColor
        fallbackDetailLabel.alignment = .center
        fallbackDetailLabel.maximumNumberOfLines = 4
        fallbackDetailLabel.translatesAutoresizingMaskIntoConstraints = false

        fallbackHintLabel.font = .systemFont(ofSize: 12, weight: .medium)
        fallbackHintLabel.textColor = .tertiaryLabelColor
        fallbackHintLabel.alignment = .center
        fallbackHintLabel.maximumNumberOfLines = 3
        fallbackHintLabel.translatesAutoresizingMaskIntoConstraints = false

        fallbackButtonsStack.orientation = .vertical
        fallbackButtonsStack.alignment = .leading
        fallbackButtonsStack.spacing = 6
        fallbackButtonsStack.translatesAutoresizingMaskIntoConstraints = false

        fallbackPlayersDocView.translatesAutoresizingMaskIntoConstraints = false
        fallbackPlayersDocView.addSubview(fallbackButtonsStack)

        fallbackPlayersScroll.translatesAutoresizingMaskIntoConstraints = false
        fallbackPlayersScroll.drawsBackground = false
        fallbackPlayersScroll.borderType = .noBorder
        fallbackPlayersScroll.hasVerticalScroller = true
        fallbackPlayersScroll.autohidesScrollers = true
        fallbackPlayersScroll.documentView = fallbackPlayersDocView

        let scrollH = fallbackPlayersScroll.heightAnchor.constraint(equalToConstant: 44)
        fallbackPlayersHeightConstraint = scrollH

        let cardStack = NSStackView(views: [
            fallbackIconView,
            fallbackTitleLabel,
            fallbackDetailLabel,
            fallbackHintLabel,
            fallbackPlayersScroll
        ])
        cardStack.orientation = .vertical
        cardStack.alignment = .centerX
        cardStack.spacing = 10
        cardStack.setCustomSpacing(12, after: fallbackHintLabel)
        cardStack.translatesAutoresizingMaskIntoConstraints = false
        fallbackContainer.addSubview(cardStack)

        NSLayoutConstraint.activate([
            playerView.topAnchor.constraint(equalTo: content.topAnchor),
            playerView.bottomAnchor.constraint(equalTo: content.bottomAnchor),
            playerView.leadingAnchor.constraint(equalTo: content.leadingAnchor),
            playerView.trailingAnchor.constraint(equalTo: content.trailingAnchor),

            spinner.centerXAnchor.constraint(equalTo: content.centerXAnchor),
            spinner.centerYAnchor.constraint(equalTo: content.centerYAnchor, constant: -16),

            statusLabel.topAnchor.constraint(equalTo: spinner.bottomAnchor, constant: 10),
            statusLabel.centerXAnchor.constraint(equalTo: content.centerXAnchor),
            statusLabel.widthAnchor.constraint(lessThanOrEqualToConstant: 700),

            fallbackContainer.centerXAnchor.constraint(equalTo: content.centerXAnchor),
            fallbackContainer.centerYAnchor.constraint(equalTo: content.centerYAnchor),
            fallbackContainer.widthAnchor.constraint(equalToConstant: 480),

            cardStack.topAnchor.constraint(equalTo: fallbackContainer.topAnchor, constant: 24),
            cardStack.bottomAnchor.constraint(equalTo: fallbackContainer.bottomAnchor, constant: -22),
            cardStack.leadingAnchor.constraint(equalTo: fallbackContainer.leadingAnchor, constant: 24),
            cardStack.trailingAnchor.constraint(equalTo: fallbackContainer.trailingAnchor, constant: -24),

            fallbackPlayersScroll.widthAnchor.constraint(equalTo: cardStack.widthAnchor),
            scrollH,

            fallbackPlayersDocView.topAnchor.constraint(equalTo: fallbackPlayersScroll.contentView.topAnchor),
            fallbackPlayersDocView.leadingAnchor.constraint(equalTo: fallbackPlayersScroll.contentView.leadingAnchor),
            fallbackPlayersDocView.trailingAnchor.constraint(equalTo: fallbackPlayersScroll.contentView.trailingAnchor),
            fallbackPlayersDocView.widthAnchor.constraint(equalTo: fallbackPlayersScroll.widthAnchor),

            fallbackButtonsStack.topAnchor.constraint(equalTo: fallbackPlayersDocView.topAnchor, constant: 2),
            fallbackButtonsStack.bottomAnchor.constraint(equalTo: fallbackPlayersDocView.bottomAnchor, constant: -2),
            fallbackButtonsStack.leadingAnchor.constraint(equalTo: fallbackPlayersDocView.leadingAnchor),
            fallbackButtonsStack.trailingAnchor.constraint(equalTo: fallbackPlayersDocView.trailingAnchor)
        ])
    }

    public func toggle(url: URL, forceRemux: Bool = false) {
        if isVisible && currentURL == url {
            closePanel()
        } else {
            show(url: url, forceRemux: forceRemux)
        }
    }

    public func show(url: URL, forceRemux: Bool = false, relativeTo hostWindow: NSWindow? = nil) {
        if let hostWindow { self.hostWindow = hostWindow }
        if CloudGuard.isDatalessOrSymlinkTargetDataless(url) {
            currentURL = url
            loadGeneration += 1
            activeCancelToken?.cancel()
            activeCancelToken = nil
            spinner.stopAnimation(nil)
            fallbackContainer.isHidden = true
            cleanupTempFile()
            playerView.player?.pause()
            playerView.player = nil
            playerView.isHidden = false
            statusLabel.stringValue = L("☁️ 仅云端占位文件，请先下载到本地再预览", "☁️ Cloud-only placeholder; download locally to preview")
            statusLabel.isHidden = false
            window?.title = L("Prism 预览 — \(url.lastPathComponent)", "Prism Preview — \(url.lastPathComponent)")
            window?.makeKeyAndOrderFront(nil)
            return
        }
        currentURL = url
        loadGeneration += 1
        let gen = loadGeneration

        activeCancelToken?.cancel()
        let cancelToken = ToolLocator.ProcessCancelToken()
        activeCancelToken = cancelToken

        window?.title = L("Prism 硬件加速预览 — \(url.lastPathComponent)", "Prism Hardware Preview — \(url.lastPathComponent)")
        window?.orderFront(nil)
        if let host = self.hostWindow, host.isVisible {
            host.makeKey()
        }
        installKeyMonitorIfNeeded()

        playerView.player?.pause()
        playerView.player = nil
        playerView.isHidden = false
        fallbackContainer.isHidden = true
        cleanupTempFile()

        statusLabel.stringValue = forceRemux
            ? L("正在无损补充 hvc1 标签并准备硬件加速播放 \(url.lastPathComponent)…", "Losslessly adding hvc1 tag & preparing hardware playback for \(url.lastPathComponent)…")
            : L("正在检测编码并准备硬件加速播放 \(url.lastPathComponent)…", "Inspecting codec & preparing hardware playback for \(url.lastPathComponent)…")
        statusLabel.isHidden = false
        spinner.startAnimation(nil)

        Task { @MainActor [weak self] in
            let playable = await Task.detached(priority: .userInitiated) {
                await Self.preparePlayableURL(for: url, forceRemux: forceRemux, cancelToken: cancelToken)
            }.value
            guard let self, self.loadGeneration == gen, self.isVisible, !cancelToken.isCancelled else {
                if let tmp = playable.tempURL { try? FileManager.default.removeItem(at: tmp) }
                Self.removeEmptyPreviewParentDir()
                return
            }
            self.spinner.stopAnimation(nil)
            self.currentTempFile = playable.tempURL

            if let playURL = playable.url {
                self.statusLabel.isHidden = true
                self.fallbackContainer.isHidden = true
                self.playerView.isHidden = false
                let item = AVPlayerItem(url: playURL)
                item.preferredPeakBitRate = 0 // 零降质，保留完整原分辨率与码率
                let player = AVPlayer(playerItem: item)
                player.preventsDisplaySleepDuringVideoPlayback = true
                self.playerView.player = player
                player.play()
            } else {
                self.showUnsupportedCodecFallback(
                    for: url,
                    codec: playable.unsupportedCodec,
                    resolutionText: playable.resolutionText,
                    reason: playable.errorMessage
                )
            }
        }
    }

    private func showUnsupportedCodecFallback(
        for fileURL: URL,
        codec: String?,
        resolutionText: String?,
        reason: String?
    ) {
        statusLabel.isHidden = true
        playerView.isHidden = true
        fallbackContainer.isHidden = false

        let codecLabel = VideoPreviewSupport.displayCodecName(codec)
        let extLabel = fileURL.pathExtension.uppercased()
        let fileSizeText: String = {
            if let sz = (try? fileURL.resourceValues(forKeys: [.fileSizeKey]).fileSize) {
                return ByteCountFormatter.string(fromByteCount: Int64(sz), countStyle: .file)
            }
            return ""
        }()

        var metaParts: [String] = []
        if codec != nil { metaParts.append(L("视频编码：\(codecLabel)", "Video Codec: \(codecLabel)")) }
        if let res = resolutionText, !res.isEmpty { metaParts.append(res) }
        if !extLabel.isEmpty { metaParts.append(L("容器：\(extLabel)", "Container: \(extLabel)")) }
        if !fileSizeText.isEmpty { metaParts.append(fileSizeText) }

        fallbackTitleLabel.stringValue = L("无法通过快速预览直接播放此视频", "Cannot Play Directly in Quick Preview")
        let metaLine = metaParts.isEmpty ? fileURL.lastPathComponent : metaParts.joined(separator: " · ")
        let explanationLine = reason ?? L("macOS 原生 AVFoundation 不支持直接硬件解码 \(codecLabel)，为避免高分辨率整片重编码卡顿，已跳过内置转码。", "macOS AVFoundation cannot natively decode \(codecLabel). Built-in transcoding was skipped to avoid sluggishness.")
        fallbackDetailLabel.stringValue = "\(metaLine)\n\(explanationLine)"

        // 清空旧按钮
        for view in fallbackButtonsStack.arrangedSubviews {
            fallbackButtonsStack.removeArrangedSubview(view)
            view.removeFromSuperview()
        }

        let players = VideoPreviewSupport.detectLocalVideoPlayers(for: fileURL)
        detectedPlayersForCurrentFile = players

        if !players.isEmpty {
            fallbackHintLabel.stringValue = L("已检测到 \(players.count) 个可用播放器，单击即可打开（回车默认第一项）：", "Detected \(players.count) compatible player(s). Click to open (Return opens first):")
            let rowHeight: CGFloat = 38
            let rowSpacing: CGFloat = 6
            for (idx, player) in players.enumerated() {
                let icon = NSWorkspace.shared.icon(forFile: player.appURL.path)
                let row = PrismPlayerPickerRowView(
                    index: idx,
                    title: player.name,
                    icon: icon,
                    isRecommended: idx == 0
                ) { [weak self] chosenIdx in
                    self?.openWithDetectedPlayerIndex(chosenIdx)
                }
                fallbackButtonsStack.addArrangedSubview(row)
                row.widthAnchor.constraint(equalTo: fallbackButtonsStack.widthAnchor).isActive = true
                row.heightAnchor.constraint(equalToConstant: rowHeight).isActive = true
            }
            let totalH = CGFloat(players.count) * rowHeight + CGFloat(max(0, players.count - 1)) * rowSpacing + 4
            fallbackPlayersHeightConstraint?.constant = min(244, totalH)
            fallbackPlayersScroll.contentView.scroll(to: .zero)
            fallbackPlayersScroll.reflectScrolledClipView(fallbackPlayersScroll.contentView)
        } else {
            let recList = VideoPreviewSupport.recommendedExternalPlayerNames.joined(separator: " / ")
            fallbackHintLabel.stringValue = L("未检测到本机已安装的 VP9/MKV 兼容播放器。推荐安装：\(recList)", "No VP9/MKV-compatible player detected. Recommended: \(recList).")

            let openDefaultBtn = NSButton(title: L("尝试用系统默认应用打开", "Try Opening with Default App"), target: self, action: #selector(openWithDefaultApp))
            openDefaultBtn.bezelStyle = .rounded
            openDefaultBtn.controlSize = .regular
            fallbackButtonsStack.addArrangedSubview(openDefaultBtn)
            fallbackPlayersHeightConstraint?.constant = 36
        }
    }

    private func openWithDetectedPlayerIndex(_ index: Int) {
        guard let fileURL = currentURL,
              detectedPlayersForCurrentFile.indices.contains(index) else { return }
        let appURL = detectedPlayersForCurrentFile[index].appURL
        let cfg = NSWorkspace.OpenConfiguration()
        cfg.activates = true
        NSWorkspace.shared.open([fileURL], withApplicationAt: appURL, configuration: cfg)
        closePanel()
    }

    @objc private func openWithDefaultApp() {
        guard let fileURL = currentURL else { return }
        NSWorkspace.shared.open(fileURL)
        closePanel()
    }

    public func closePanel() {
        loadGeneration += 1
        activeCancelToken?.cancel()
        activeCancelToken = nil
        playerView.player?.pause()
        playerView.player = nil
        cleanupTempFile()
        removeKeyMonitor()
        window?.orderOut(nil)
    }

    public func windowWillClose(_ notification: Notification) {
        loadGeneration += 1
        activeCancelToken?.cancel()
        activeCancelToken = nil
        playerView.player?.pause()
        playerView.player = nil
        cleanupTempFile()
        removeKeyMonitor()
    }

    private func cleanupTempFile() {
        if let tmp = currentTempFile {
            try? FileManager.default.removeItem(at: tmp)
            currentTempFile = nil
        }
        Self.removeEmptyPreviewParentDir()
    }

    private nonisolated static func removeEmptyPreviewParentDir() {
        let tmpDir = FileManager.default.temporaryDirectory.appendingPathComponent("PrismMediaPreview", isDirectory: true)
        if let items = try? FileManager.default.contentsOfDirectory(atPath: tmpDir.path), items.isEmpty {
            try? FileManager.default.removeItem(at: tmpDir)
        }
    }

    private func installKeyMonitorIfNeeded() {
        guard keyMonitor == nil else { return }
        if let raw = NSEvent.addLocalMonitorForEvents(matching: .keyDown, handler: { [weak self] event in
            guard let self, self.isVisible, self.window?.isKeyWindow == true else { return event }
            let mods = event.modifierFlags.intersection([.command, .option, .control])
            if event.keyCode == 51 && mods == .command {
                self.onDeleteShortcut?()
                return nil
            }
            switch event.keyCode {
            case 49, 53: // Space or Esc
                self.closePanel()
                return nil
            case 36, 76: // Return / Enter -> 打开推荐的首项播放器
                if !self.fallbackContainer.isHidden, !self.detectedPlayersForCurrentFile.isEmpty {
                    self.openWithDetectedPlayerIndex(0)
                    return nil
                }
                return event
            case 123, 124, 125, 126: // Left, Right, Down, Up
                self.onArrowNavigate?(event.keyCode)
                return nil
            default:
                return event
            }
        }) {
            keyMonitor = MonitorHandle(raw)
        }
    }

    private func removeKeyMonitor() {
        if let handle = keyMonitor {
            NSEvent.removeMonitor(handle.token)
            keyMonitor = nil
        }
    }

    /// 校验转封装产物确实包含可硬解的视频轨道（防止只出声音不出画面的黑屏情况）
    private nonisolated static func hasPlayableVideoTrack(at url: URL) async -> Bool {
        guard !CloudGuard.isDatalessOrSymlinkTargetDataless(url) else { return false }
        let asset = AVURLAsset(url: url)
        guard (try? await asset.load(.isPlayable)) == true else { return false }
        let videoTracks = (try? await asset.loadTracks(withMediaType: .video)) ?? []
        guard let firstTrack = videoTracks.first else { return false }
        return (try? await firstTrack.load(.isPlayable)) ?? true
    }

    /// 先做极速 ffprobe 编码探测：
    /// 1) 若为 AVFoundation 原生硬解编码（H.264 / HEVC / ProRes 等），执行零重编码极速无损重封装 (-c:v copy + HEVC 自动补 -tag:v hvc1)
    /// 2) 若为 VP9 / VP8 / AV1 / WMV / RealVideo 等非原生编码，直接保守返回，绝不做耗时整片重编码，即时展示本机播放器建议
    private nonisolated static func preparePlayableURL(
        for sourceURL: URL,
        forceRemux: Bool,
        cancelToken: ToolLocator.ProcessCancelToken
    ) async -> PreparedPlaybackResult {
        if CloudGuard.isDatalessOrSymlinkTargetDataless(sourceURL) {
            return PreparedPlaybackResult(
                url: nil,
                tempURL: nil,
                unsupportedCodec: nil,
                resolutionText: nil,
                errorMessage: L("该视频为尚未下载到本地的云端占位文件，已跳过预览探测以避免触发后台下载。", "This video is a cloud placeholder not downloaded locally; preview probing skipped to avoid triggering downloads.")
            )
        }
        let ext = sourceURL.pathExtension.lowercased()
        if nativeVideoExtensions.contains(ext) && !forceRemux {
            return PreparedPlaybackResult(url: sourceURL, tempURL: nil, unsupportedCodec: nil, resolutionText: nil, errorMessage: nil)
        }

        let probe = probeVideoStream(for: sourceURL)
        let resText: String? = {
            if let w = probe.width, let h = probe.height, w > 0, h > 0 {
                return "\(w)×\(h)"
            }
            return nil
        }()

        if cancelToken.isCancelled {
            return PreparedPlaybackResult(url: nil, tempURL: nil, unsupportedCodec: nil, resolutionText: nil, errorMessage: nil)
        }

        // 若已探测到非 AVFoundation 原生编码（例如 VP9 / VP8 / AV1 / WMV / RealVideo），直接保守回退，不进行高耗时重编码
        if let detectedCodec = probe.codec, !VideoPreviewSupport.isAVFoundationNativeCodec(detectedCodec) {
            let codecName = VideoPreviewSupport.displayCodecName(detectedCodec)
            return PreparedPlaybackResult(
                url: nil,
                tempURL: nil,
                unsupportedCodec: detectedCodec,
                resolutionText: resText,
                errorMessage: L("macOS 系统快速预览不支持直接硬解 \(codecName) 编码，建议使用本机外部视频播放器直接原画质播放。", "macOS Quick Look cannot hardware-decode \(codecName). Open with an external player for native quality.")
            )
        }

        guard let ffmpeg = ToolLocator.ffmpegPath else {
            return PreparedPlaybackResult(
                url: nil,
                tempURL: nil,
                unsupportedCodec: probe.codec,
                resolutionText: resText,
                errorMessage: L("未检测到 FFmpeg，无法对此 \(ext.uppercased()) 封装执行无损重封装预览。", "FFmpeg not found; cannot losslessly remux \(ext.uppercased()) for preview.")
            )
        }

        let tmpDir = FileManager.default.temporaryDirectory.appendingPathComponent("PrismMediaPreview", isDirectory: true)
        try? FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        PrismAtomicFileWriter.tightenPermissionsNoFollow(at: tmpDir, mode: 0o700)
        let outURL = tmpDir.appendingPathComponent("\(UUID().uuidString).mp4")

        let isHEVC = (probe.codec?.lowercased() == "hevc")
        let videoTagArgs: [String] = isHEVC ? ["-tag:v", "hvc1"] : []

        // 1. 极速无损重封装（零重编码，完整保留 HDR10 / HLG / Dolby Vision / BT.2020 / BT.709 色彩管线）
        var copyAllArgs = [
            "-nostdin", "-n", "-protocol_whitelist", "file", "-enable_drefs", "0", "-i", sourceURL.path,
            "-map", "0:v:0", "-map", "0:a:0?", "-sn", "-dn",
            "-c:v", "copy"
        ]
        copyAllArgs.append(contentsOf: videoTagArgs)
        copyAllArgs.append(contentsOf: ["-c:a", "copy", "-movflags", "+faststart", outURL.path])

        let remuxCopyAudio = ToolLocator.run(
            executable: ffmpeg,
            arguments: copyAllArgs,
            timeoutSeconds: 12.0,
            cancelToken: cancelToken
        )
        if cancelToken.isCancelled {
            try? FileManager.default.removeItem(at: outURL)
            return PreparedPlaybackResult(url: nil, tempURL: nil, unsupportedCodec: nil, resolutionText: nil, errorMessage: nil)
        }
        if remuxCopyAudio.succeeded, FileManager.default.fileExists(atPath: outURL.path),
           await hasPlayableVideoTrack(at: outURL) {
            PrismAtomicFileWriter.tightenPermissionsNoFollow(at: outURL, mode: 0o600)
            return PreparedPlaybackResult(url: outURL, tempURL: outURL, unsupportedCodec: nil, resolutionText: resText, errorMessage: nil)
        }
        try? FileManager.default.removeItem(at: outURL)

        // 2. 视频流仍 100% 无损直拷，仅将不兼容音轨（如 Opus/FLAC/DTS）转为高码率 AAC
        var copyVideoAACArgs = [
            "-nostdin", "-n", "-protocol_whitelist", "file", "-enable_drefs", "0", "-i", sourceURL.path,
            "-map", "0:v:0", "-map", "0:a:0?", "-sn", "-dn",
            "-c:v", "copy"
        ]
        copyVideoAACArgs.append(contentsOf: videoTagArgs)
        copyVideoAACArgs.append(contentsOf: ["-c:a", "aac", "-b:a", "192k", "-movflags", "+faststart", outURL.path])

        let remuxAAC = ToolLocator.run(
            executable: ffmpeg,
            arguments: copyVideoAACArgs,
            timeoutSeconds: 12.0,
            cancelToken: cancelToken
        )
        if cancelToken.isCancelled {
            try? FileManager.default.removeItem(at: outURL)
            return PreparedPlaybackResult(url: nil, tempURL: nil, unsupportedCodec: nil, resolutionText: nil, errorMessage: nil)
        }
        if remuxAAC.succeeded, FileManager.default.fileExists(atPath: outURL.path),
           await hasPlayableVideoTrack(at: outURL) {
            PrismAtomicFileWriter.tightenPermissionsNoFollow(at: outURL, mode: 0o600)
            return PreparedPlaybackResult(url: outURL, tempURL: outURL, unsupportedCodec: nil, resolutionText: resText, errorMessage: nil)
        }
        try? FileManager.default.removeItem(at: outURL)

        let codecName = VideoPreviewSupport.displayCodecName(probe.codec)
        return PreparedPlaybackResult(
            url: nil,
            tempURL: nil,
            unsupportedCodec: probe.codec,
            resolutionText: resText,
            errorMessage: L("该 \(ext.uppercased()) 文件（\(codecName)）无法通过无损重封装在系统快速预览中播放，请改用外部视频播放器打开。", "This \(ext.uppercased()) file (\(codecName)) cannot be remuxed for Quick Look. Please use an external video player.")
        )
    }
}

private final class PrismFlippedPlayerListView: NSView {
    override var isFlipped: Bool { true }
}

@MainActor
private final class PrismPlayerPickerRowView: NSView {
    private let index: Int
    private let isRecommended: Bool
    private let onActivate: (Int) -> Void
    private var isHovered = false
    private var trackingAreaRef: NSTrackingArea?

    init(index: Int, title: String, icon: NSImage, isRecommended: Bool, onActivate: @escaping (Int) -> Void) {
        self.index = index
        self.isRecommended = isRecommended
        self.onActivate = onActivate
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        wantsLayer = true
        layer?.cornerRadius = 8
        layer?.borderWidth = 1

        let iconView = NSImageView()
        icon.size = NSSize(width: 24, height: 24)
        iconView.image = icon
        iconView.translatesAutoresizingMaskIntoConstraints = false
        addSubview(iconView)

        let titleLbl = NSTextField(labelWithString: title)
        titleLbl.font = .systemFont(ofSize: 13, weight: isRecommended ? .semibold : .medium)
        titleLbl.textColor = .labelColor
        titleLbl.lineBreakMode = .byTruncatingTail
        titleLbl.translatesAutoresizingMaskIntoConstraints = false
        addSubview(titleLbl)

        let badgeText = isRecommended ? L("推荐 · ⏎", "Recommended · ⏎") : L("打开 →", "Open →")
        let badgeLbl = NSTextField(labelWithString: badgeText)
        badgeLbl.font = .systemFont(ofSize: 11, weight: isRecommended ? .semibold : .regular)
        badgeLbl.textColor = isRecommended ? .controlAccentColor : .secondaryLabelColor
        badgeLbl.translatesAutoresizingMaskIntoConstraints = false
        badgeLbl.setContentHuggingPriority(.required, for: .horizontal)
        badgeLbl.setContentCompressionResistancePriority(.required, for: .horizontal)
        addSubview(badgeLbl)

        NSLayoutConstraint.activate([
            iconView.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 10),
            iconView.centerYAnchor.constraint(equalTo: centerYAnchor),
            iconView.widthAnchor.constraint(equalToConstant: 24),
            iconView.heightAnchor.constraint(equalToConstant: 24),

            titleLbl.leadingAnchor.constraint(equalTo: iconView.trailingAnchor, constant: 10),
            titleLbl.centerYAnchor.constraint(equalTo: centerYAnchor),
            titleLbl.trailingAnchor.constraint(lessThanOrEqualTo: badgeLbl.leadingAnchor, constant: -8),

            badgeLbl.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -12),
            badgeLbl.centerYAnchor.constraint(equalTo: centerYAnchor)
        ])
        updateAppearance()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let existing = trackingAreaRef { removeTrackingArea(existing) }
        let area = NSTrackingArea(
            rect: bounds,
            options: [.mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        trackingAreaRef = area
    }

    override func mouseEntered(with event: NSEvent) {
        isHovered = true
        updateAppearance()
    }

    override func mouseExited(with event: NSEvent) {
        isHovered = false
        updateAppearance()
    }

    override func mouseUp(with event: NSEvent) {
        let pt = convert(event.locationInWindow, from: nil)
        if bounds.contains(pt) {
            onActivate(index)
        }
    }

    private func updateAppearance() {
        if isHovered {
            layer?.backgroundColor = NSColor.controlAccentColor.withAlphaComponent(0.24).cgColor
            layer?.borderColor = NSColor.controlAccentColor.withAlphaComponent(0.65).cgColor
        } else if isRecommended {
            layer?.backgroundColor = NSColor.controlAccentColor.withAlphaComponent(0.12).cgColor
            layer?.borderColor = NSColor.controlAccentColor.withAlphaComponent(0.38).cgColor
        } else {
            layer?.backgroundColor = NSColor(white: 1.0, alpha: 0.055).cgColor
            layer?.borderColor = NSColor(white: 1.0, alpha: 0.10).cgColor
        }
    }
}
