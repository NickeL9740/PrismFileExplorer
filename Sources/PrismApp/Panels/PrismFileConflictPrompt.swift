import AppKit
import Foundation
import ImageIO
import PrismCore

/// 同名文件冲突与任意双文件深度对比窗口：
/// - 后台线程执行 `FileConflictInspector.inspect`（SHA-256 逐字节校验 + SF_DATALESS 零下载守卫 + 图像分辨率/格式对比 + ≤256KB 文本行级 Diff + 二进制首处差异偏移），0ms 阻塞主线程
/// - 自适应深色/浅色外观卡片（`PrismAdaptiveSurfaceView` 动态响应 `effectiveAppearance`，彻底杜绝白底白字）
/// - 完整接入 `NSWindowDelegate` 防止点击窗口关闭按钮卡死模态会话
/// - 同时支持「同名冲突决策模式（模态）」与「高级工具 → 双文件深度对比模式（非模态，支持一键复制对比报告）」
public enum PrismFileConflictPrompt {
    @MainActor
    private static var activeStandaloneControllers: [ObjectIdentifier: PrismFileConflictWindowController] = [:]

    public static func makeResolver(isMove: Bool) -> FileConflictResolver {
        return { source, existing, remainingCount in
            let comparison = FileConflictInspector.inspect(source: source, existing: existing)
            let leftCG = Self.decodeCardThumbnailCG(for: comparison.source)
            let rightCG = Self.decodeCardThumbnailCG(for: comparison.existing)
            if Thread.isMainThread {
                return MainActor.assumeIsolated {
                    presentConflictModalOnMain(
                        comparison: comparison,
                        leftCG: leftCG,
                        rightCG: rightCG,
                        remainingCount: remainingCount,
                        isMove: isMove
                    )
                }
            }
            return DispatchQueue.main.sync {
                MainActor.assumeIsolated {
                    presentConflictModalOnMain(
                        comparison: comparison,
                        leftCG: leftCG,
                        rightCG: rightCG,
                        remainingCount: remainingCount,
                        isMove: isMove
                    )
                }
            }
        }
    }

    /// 高级工具：任意对比所选的两个文件或文件夹（后台计算与纯 CoreGraphics 缩略图解码，主线程装配 AppKit UI）
    @MainActor
    public static func showStandaloneComparison(
        fileA: URL,
        fileB: URL,
        onReveal: ((URL) -> Void)? = nil
    ) {
        DispatchQueue.global(qos: .userInitiated).async {
            let comparison = FileConflictInspector.inspect(
                source: fileA,
                existing: fileB,
                leftLabel: L("文件 A", "File A"),
                rightLabel: L("文件 B", "File B"),
                computeHashEvenIfDifferentSize: true,
                maxPreviewHunks: 40
            )
            let leftCG = Self.decodeCardThumbnailCG(for: comparison.source)
            let rightCG = Self.decodeCardThumbnailCG(for: comparison.existing)
            Task { @MainActor in
                let leftThumb = Self.resolveCardThumbnailOnMain(cgImage: leftCG, for: comparison.source)
                let rightThumb = Self.resolveCardThumbnailOnMain(cgImage: rightCG, for: comparison.existing)
                let controller = PrismFileConflictWindowController(
                    comparison: comparison,
                    mode: .standaloneCompare(onReveal: onReveal),
                    leftThumbnail: leftThumb,
                    rightThumbnail: rightThumb
                )
                let key = ObjectIdentifier(controller)
                activeStandaloneControllers[key] = controller
                controller.onStandaloneClosed = {
                    activeStandaloneControllers.removeValue(forKey: key)
                }
                controller.showStandalone()
            }
        }
    }

    @MainActor
    private static func presentConflictModalOnMain(
        comparison: FileConflictComparison,
        leftCG: CGImage?,
        rightCG: CGImage?,
        remainingCount: Int,
        isMove: Bool
    ) -> (resolution: FileConflictResolution, applyToAll: Bool) {
        let leftThumb = resolveCardThumbnailOnMain(cgImage: leftCG, for: comparison.source)
        let rightThumb = resolveCardThumbnailOnMain(cgImage: rightCG, for: comparison.existing)
        let controller = PrismFileConflictWindowController(
            comparison: comparison,
            mode: .conflict(remainingCount: remainingCount, isMove: isMove),
            leftThumbnail: leftThumb,
            rightThumbnail: rightThumb
        )
        return controller.runModal()
    }

    /// 线程安全的后台纯 CoreGraphics 缩略图解码（绝不触碰 AppKit / NSWorkspace）
    private static func decodeCardThumbnailCG(for info: FileConflictSideInfo) -> CGImage? {
        guard info.isRegularFile,
              !info.isDirectory,
              !info.isCloudDataless,
              info.imageWidth != nil,
              let src = CGImageSourceCreateWithURL(info.url as CFURL, nil) else {
            return nil
        }
        let opts: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceThumbnailMaxPixelSize: 128
        ]
        return CGImageSourceCreateThumbnailAtIndex(src, 0, opts as CFDictionary)
    }

    /// 仅在主线程将解码后的 CGImage 包装为 NSImage，非图像/云占位安全回退 NSWorkspace 系统图标
    @MainActor
    private static func resolveCardThumbnailOnMain(cgImage: CGImage?, for info: FileConflictSideInfo) -> NSImage {
        if let cg = cgImage {
            return NSImage(cgImage: cg, size: NSSize(width: cg.width, height: cg.height))
        }
        return NSWorkspace.shared.icon(forFile: info.url.path)
    }
}

/// 动态外观感知容器：在 `updateLayer()` 内按当前 `effectiveAppearance` 实时解析 `NSColor`，彻底避免浅色/深色错配导致的白底白字
private final class PrismAdaptiveSurfaceView: NSView {
    var fillProvider: () -> NSColor
    var borderProvider: (() -> NSColor)?
    var cornerRadiusValue: CGFloat
    var borderWidthValue: CGFloat

    init(
        frame: NSRect,
        cornerRadius: CGFloat = 10,
        borderWidth: CGFloat = 1,
        fill: @escaping () -> NSColor,
        border: (() -> NSColor)? = nil
    ) {
        self.fillProvider = fill
        self.borderProvider = border
        self.cornerRadiusValue = cornerRadius
        self.borderWidthValue = borderWidth
        super.init(frame: frame)
        self.wantsLayer = true
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override var wantsUpdateLayer: Bool { true }

    override func updateLayer() {
        guard let layer else { return }
        effectiveAppearance.performAsCurrentDrawingAppearance {
            layer.cornerRadius = cornerRadiusValue
            layer.backgroundColor = fillProvider().cgColor
            if let borderProvider {
                layer.borderWidth = borderWidthValue
                layer.borderColor = borderProvider().cgColor
            } else {
                layer.borderWidth = 0
                layer.borderColor = nil
            }
        }
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        needsDisplay = true
    }
}

private final class PrismFlippedRowsView: NSView {
    override var isFlipped: Bool { true }
}

@MainActor
private final class PrismFileConflictWindowController: NSWindowController, NSWindowDelegate {
    enum Mode {
        case conflict(remainingCount: Int, isMove: Bool)
        case standaloneCompare(onReveal: ((URL) -> Void)?)
    }

    private let comparison: FileConflictComparison
    private let mode: Mode
    private let leftThumbnail: NSImage
    private let rightThumbnail: NSImage
    private let layoutWidth: CGFloat
    private let layoutHeight: CGFloat
    private let layoutDiffBoxH: CGFloat

    private var chosenResolution: FileConflictResolution = .cancel
    private var isRunningModal = false
    private var applyAllCheckbox: NSButton?
    private var copyReportButton: NSButton?
    private var diffTextViewRef: NSTextView?
    private var summaryNoteLabelRef: NSTextField?
    private var dynamicDifferences: [String] = []
    private var dynamicSummaryNotes: [String] = []
    private var completedVideoSSIMSummary: String?
    private var videoSSIMTask: Task<Void, Never>?
    var onStandaloneClosed: (() -> Void)?

    private var isStandalone: Bool {
        if case .standaloneCompare = mode { return true }
        return false
    }

    private var leftRoleTitle: String {
        switch mode {
        case .conflict(_, let isMove):
            return isMove ? L("源文件 · 即将移入", "Source · Incoming Move") : L("源文件 · 即将复制", "Source · Incoming Copy")
        case .standaloneCompare:
            return L("文件 A", "File A")
        }
    }

    private var rightRoleTitle: String {
        switch mode {
        case .conflict:
            return L("目标文件 · 现有", "Destination · Existing")
        case .standaloneCompare:
            return L("文件 B", "File B")
        }
    }

    init(
        comparison: FileConflictComparison,
        mode: Mode,
        leftThumbnail: NSImage,
        rightThumbnail: NSImage
    ) {
        self.comparison = comparison
        self.mode = mode
        self.leftThumbnail = leftThumbnail
        self.rightThumbnail = rightThumbnail
        self.dynamicDifferences = comparison.differences
        self.dynamicSummaryNotes = comparison.summaryNotes

        let hasTextDiff = (comparison.textDiffPreview != nil)
        let width: CGFloat = 696
        let extraDiffH: CGFloat = hasTextDiff ? 150 : 0
        let hasStructuredRows = !comparison.structuredRows.isEmpty
        let willShowNotes = !comparison.summaryNotes.isEmpty || Self.shouldRunVideoSSIM(comparison: comparison, mode: mode)
        let diffBoxH: CGFloat
        if hasStructuredRows {
            let rowCount = comparison.structuredRows.count
            let rowsEstH = CGFloat(rowCount) * 30
            let headerAndFooterH: CGFloat = 50 + (willShowNotes ? 30 : 8)
            diffBoxH = min(296, max(124, rowsEstH + headerAndFooterH))
        } else {
            let diffLinesCount = max(3, comparison.differences.count + (Self.shouldRunVideoSSIM(comparison: comparison, mode: mode) ? 2 : 0))
            diffBoxH = min(224, max(86, CGFloat(diffLinesCount) * 19 + 28))
        }
        let baseH: CGFloat
        switch mode {
        case .conflict(let rem, _):
            baseH = 398 + diffBoxH + (rem > 0 ? 26 : 0) + extraDiffH
        case .standaloneCompare:
            baseH = 368 + diffBoxH + extraDiffH
        }

        let win = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: width, height: baseH),
            styleMask: [.titled, .closable],
            backing: .buffered,
            defer: false
        )
        switch mode {
        case .conflict:
            win.title = L("同名文件冲突对比 — \(comparison.existing.url.lastPathComponent)", "File Conflict Comparison — \(comparison.existing.url.lastPathComponent)")
        case .standaloneCompare:
            win.title = L("双文件深度对比", "Deep File Comparison")
        }
        self.layoutWidth = width
        self.layoutHeight = baseH
        self.layoutDiffBoxH = diffBoxH
        win.isReleasedWhenClosed = false
        win.center()
        super.init(window: win)
        win.delegate = self
        buildUI(width: width, height: baseH, diffBoxH: diffBoxH)
        localizationObserver = NotificationCenter.default.addObserver(
            forName: LocalizationManager.didChangeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.applyLocalizedStrings() }
        }
    }

    private var localizationObserver: NSObjectProtocol?

    deinit {
        if let obs = localizationObserver { NotificationCenter.default.removeObserver(obs) }
    }

    private func applyLocalizedStrings() {
        switch mode {
        case .conflict:
            window?.title = L("同名文件冲突对比 — \(comparison.existing.url.lastPathComponent)", "File Conflict Comparison — \(comparison.existing.url.lastPathComponent)")
        case .standaloneCompare:
            window?.title = L("双文件深度对比", "Deep File Comparison")
        }
        let prevApplyAll = applyAllCheckbox?.state
        window?.contentView?.subviews.forEach { $0.removeFromSuperview() }
        applyAllCheckbox = nil
        copyReportButton = nil
        diffTextViewRef = nil
        summaryNoteLabelRef = nil
        buildUI(width: layoutWidth, height: layoutHeight, diffBoxH: layoutDiffBoxH)
        if let prevApplyAll {
            applyAllCheckbox?.state = prevApplyAll
        }
        refreshDiffLabel()
    }

    private static func shouldRunVideoSSIM(comparison: FileConflictComparison, mode: Mode) -> Bool {
        guard case .standaloneCompare = mode else { return false }
        guard !comparison.isIdentical,
              comparison.source.isRegularFile, comparison.existing.isRegularFile,
              !comparison.source.isDirectory, !comparison.existing.isDirectory,
              !comparison.source.isCloudDataless, !comparison.existing.isCloudDataless else {
            return false
        }
        let extA = comparison.source.url.pathExtension.lowercased()
        let extB = comparison.existing.url.pathExtension.lowercased()
        return SmartDuplicateEngine.videoExtensions.contains(extA)
            && SmartDuplicateEngine.videoExtensions.contains(extB)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    func runModal() -> (resolution: FileConflictResolution, applyToAll: Bool) {
        guard let win = window else { return (.cancel, false) }
        win.center()
        win.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        isRunningModal = true
        NSApp.runModal(for: win)
        isRunningModal = false
        win.orderOut(nil)
        let applyAll = (applyAllCheckbox?.state == .on) && chosenResolution != .cancel
        return (chosenResolution, applyAll)
    }

    func showStandalone() {
        guard let win = window else { return }
        win.center()
        win.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        startAsyncVideoSSIMIfNeeded()
    }

    private func startAsyncVideoSSIMIfNeeded() {
        guard Self.shouldRunVideoSSIM(comparison: comparison, mode: mode) else { return }
        let placeholder = L("Metal GPU 双视频结构相似度 (SSIM)：正在零拷贝采样计算…", "Metal GPU Video SSIM: Sampling frames with zero-copy…")
        dynamicDifferences.append(placeholder)
        dynamicSummaryNotes.append(placeholder)
        refreshDiffLabel()

        let urlA = comparison.source.url
        let urlB = comparison.existing.url
        videoSSIMTask?.cancel()
        videoSSIMTask = Task.detached(priority: .userInitiated) { [weak self] in
            let result = try? await MetalVideoSSIMComparator.compare(
                urlA: urlA,
                urlB: urlB,
                sampleRate: 0.5,
                maxDuration: 30.0
            )
            guard !Task.isCancelled else { return }
            let summaryLine: String
            if let r = result, r.sampleCount > 0 {
                let pct = r.meanSSIM * 100.0
                let minPct = r.minSSIM * 100.0
                let verdict: String
                if r.meanSSIM >= 0.96 {
                    verdict = L("画面高度一致（极可能为同源重编码/分辨率差异）", "Visually identical (likely same source re-encode / resolution variant)")
                } else if r.meanSSIM >= 0.88 {
                    verdict = L("画面较为相似", "Visually similar")
                } else {
                    verdict = L("画面内容存在明显差异", "Noticeable visual differences")
                }
                summaryLine = String(
                    format: L("Metal GPU 视频 SSIM：平均 %.2f%%（最低 %.2f%%，采样 %d 帧，耗时 %.2fs）— %@", "Metal GPU Video SSIM: Avg %.2f%% (Min %.2f%%, %d frames, %.2fs) — %@"),
                    pct, minPct, r.sampleCount, r.elapsedSeconds, verdict
                )
            } else {
                summaryLine = L("Metal GPU 视频 SSIM：未能完成硬件解码对比（可能为不支持的封装或编码）", "Metal GPU Video SSIM: Hardware decode unavailable (unsupported codec/container)")
            }
            await MainActor.run { [weak self] in
                guard let self else { return }
                self.completedVideoSSIMSummary = summaryLine
                if let idx = self.dynamicDifferences.firstIndex(of: placeholder) {
                    self.dynamicDifferences[idx] = summaryLine
                } else {
                    self.dynamicDifferences.append(summaryLine)
                }
                if let nIdx = self.dynamicSummaryNotes.firstIndex(of: placeholder) {
                    self.dynamicSummaryNotes[nIdx] = summaryLine
                } else {
                    self.dynamicSummaryNotes.append(summaryLine)
                }
                self.refreshDiffLabel()
            }
        }
    }

    private func refreshDiffLabel() {
        diffTextViewRef?.string = dynamicDifferences.map { "• \($0)" }.joined(separator: "\n")
        if let noteLabel = summaryNoteLabelRef {
            noteLabel.stringValue = dynamicSummaryNotes.map { "💡 \($0)" }.joined(separator: "   ·   ")
            noteLabel.toolTip = dynamicSummaryNotes.joined(separator: "\n")
        }
    }

    func windowWillClose(_ notification: Notification) {
        videoSSIMTask?.cancel()
        videoSSIMTask = nil
        if isRunningModal {
            chosenResolution = .cancel
            isRunningModal = false
            NSApp.stopModal()
        } else {
            onStandaloneClosed?()
        }
    }

    private func buildUI(width: CGFloat, height: CGFloat, diffBoxH: CGFloat) {
        guard let root = window?.contentView else { return }
        let pad: CGFloat = 20
        let contentW = width - pad * 2
        var y = height - pad

        // 1. 顶部标题
        let headingText: String
        switch mode {
        case .conflict:
            headingText = L("目标位置已存在名为「\(comparison.existing.url.lastPathComponent)」的项目", "An item named \"\(comparison.existing.url.lastPathComponent)\" already exists here")
        case .standaloneCompare:
            let nA = comparison.source.url.lastPathComponent
            let nB = comparison.existing.url.lastPathComponent
            headingText = nA == nB ? L("对比两个同名项目：\(nA)", "Comparing two items named: \(nA)") : L("对比：\(nA)  vs  \(nB)", "Compare: \(nA)  vs  \(nB)")
        }
        let titleLabel = NSTextField(labelWithString: headingText)
        titleLabel.font = .systemFont(ofSize: 15, weight: .semibold)
        titleLabel.textColor = .labelColor
        titleLabel.lineBreakMode = .byTruncatingMiddle
        titleLabel.frame = NSRect(x: pad, y: y - 22, width: contentW, height: 22)
        root.addSubview(titleLabel)
        y -= 30

        // 2. 顶部结论胶囊（动态外观安全）
        let (bannerText, bannerColor) = bannerStyle(for: comparison.status)
        let bannerBox = PrismAdaptiveSurfaceView(
            frame: NSRect(x: pad, y: y - 32, width: contentW, height: 32),
            cornerRadius: 8,
            borderWidth: 1,
            fill: { bannerColor.withAlphaComponent(0.16) },
            border: { bannerColor.withAlphaComponent(0.35) }
        )
        let bannerLabel = NSTextField(labelWithString: bannerText)
        bannerLabel.font = .systemFont(ofSize: 12.5, weight: .semibold)
        bannerLabel.textColor = bannerColor
        bannerLabel.lineBreakMode = .byTruncatingTail
        bannerLabel.frame = NSRect(x: 12, y: 7, width: contentW - 24, height: 18)
        bannerBox.addSubview(bannerLabel)
        root.addSubview(bannerBox)
        y -= 44

        // 3. 左右并排文件对比卡片（自适应深/浅外观 + 真实图片缩略图 + 明确角色徽标）
        let cardGap: CGFloat = 12
        let cardW = (contentW - cardGap) / 2
        let cardH: CGFloat = 166

        let srcNewer = isNewer(comparison.source.modificationDate, than: comparison.existing.modificationDate)
        let dstNewer = isNewer(comparison.existing.modificationDate, than: comparison.source.modificationDate)
        let srcLarger = !comparison.source.isDirectory && !comparison.existing.isDirectory && comparison.source.size > comparison.existing.size
        let dstLarger = !comparison.source.isDirectory && !comparison.existing.isDirectory && comparison.existing.size > comparison.source.size

        let leftCard = makeFileCard(
            frame: NSRect(x: pad, y: y - cardH, width: cardW, height: cardH),
            roleTitle: leftRoleTitle,
            accentColor: .systemBlue,
            thumbnail: leftThumbnail,
            info: comparison.source,
            isNewer: srcNewer,
            isLarger: srcLarger,
            openAction: #selector(openSourceFile),
            revealAction: #selector(revealSourceFile)
        )
        let rightCard = makeFileCard(
            frame: NSRect(x: pad + cardW + cardGap, y: y - cardH, width: cardW, height: cardH),
            roleTitle: rightRoleTitle,
            accentColor: .systemPurple,
            thumbnail: rightThumbnail,
            info: comparison.existing,
            isNewer: dstNewer,
            isLarger: dstLarger,
            openAction: #selector(openExistingFile),
            revealAction: #selector(revealExistingFile)
        )
        root.addSubview(leftCard)
        root.addSubview(rightCard)
        y -= (cardH + 12)

        // 4. 左右分栏差异对比区（左=源/文件A，右=目标/文件B；更优/更大/较新绿色高亮，编码/属性不同橙色高亮）
        let diffBox = makeSideBySideDiffBox(frame: NSRect(x: pad, y: y - diffBoxH, width: contentW, height: diffBoxH))
        root.addSubview(diffBox)
        y -= (diffBoxH + 10)

        // 5. 若有文本行级 Diff 或目录差异清单，展示可滚动等宽对比区
        if let textDiff = comparison.textDiffPreview {
            let previewH: CGFloat = 138
            let scroll = NSScrollView(frame: NSRect(x: pad, y: y - previewH, width: contentW, height: previewH))
            scroll.hasVerticalScroller = true
            scroll.borderType = .bezelBorder
            scroll.drawsBackground = true
            scroll.backgroundColor = NSColor.textBackgroundColor

            let tv = NSTextView(frame: NSRect(x: 0, y: 0, width: contentW - 18, height: previewH))
            tv.isEditable = false
            tv.isSelectable = true
            tv.font = .monospacedSystemFont(ofSize: 11, weight: .regular)
            tv.textContainerInset = NSSize(width: 8, height: 6)
            tv.textStorage?.setAttributedString(colorizeDiff(textDiff))
            scroll.documentView = tv
            root.addSubview(scroll)
            y -= (previewH + 10)
        }

        // 6. 底部提示 & 按钮栏
        let btnY: CGFloat = 16
        let btnH: CGFloat = 28

        switch mode {
        case .conflict(let remainingCount, _):
            let hintLabel = NSTextField(labelWithString: L("替换目标与删掉重复源均先安全移入废纸篓，随时可按 ⌘Z 一键撤销恢复。", "Replacing or removing duplicates moves items safely to Trash (undoable via ⌘Z)."))
            hintLabel.font = .systemFont(ofSize: 11)
            hintLabel.textColor = .secondaryLabelColor
            hintLabel.frame = NSRect(x: pad, y: y - 16, width: contentW, height: 16)
            root.addSubview(hintLabel)
            y -= 24

            if remainingCount > 0 {
                let cb = NSButton(
                    checkboxWithTitle: L("全部应用（对其余 \(remainingCount) 个同名冲突均采用相同操作）", "Apply to All (use same action for \(remainingCount) remaining conflicts)"),
                    target: nil,
                    action: nil
                )
                cb.font = .systemFont(ofSize: 12)
                cb.frame = NSRect(x: pad, y: y - 20, width: contentW, height: 20)
                root.addSubview(cb)
                applyAllCheckbox = cb
            }

            let stopBtn = makeButton(title: L("停止", "Stop"), action: #selector(chooseCancel), keyEquivalent: "\u{1b}")
            stopBtn.frame = NSRect(x: pad, y: btnY, width: 68, height: btnH)
            root.addSubview(stopBtn)

            let isTypeMismatch = (comparison.status == .typeMismatch)

            if comparison.isIdentical {
                let primaryBtn = makeButton(title: L("删掉重复源（保留目标）", "Trash Duplicate Source (Keep Dest)"), action: #selector(chooseTrashSource), keyEquivalent: "\r")
                primaryBtn.bezelColor = .controlAccentColor
                let skipBtn = makeButton(title: L("跳过", "Skip"), action: #selector(chooseSkip))
                let replaceBtn = makeButton(title: L("替换目标", "Replace Destination"), action: #selector(chooseReplace))
                let keepBothBtn = makeButton(title: L("保留两者", "Keep Both"), action: #selector(chooseKeepBoth))

                layoutButtonsRightAligned([keepBothBtn, replaceBtn, skipBtn, primaryBtn], rightEdge: width - pad, y: btnY, height: btnH)
                [keepBothBtn, replaceBtn, skipBtn, primaryBtn].forEach { root.addSubview($0) }
            } else {
                let replaceBtn = makeButton(title: L("替换目标", "Replace Destination"), action: #selector(chooseReplace), keyEquivalent: isTypeMismatch ? "" : "\r")
                replaceBtn.isEnabled = !isTypeMismatch
                if !isTypeMismatch { replaceBtn.bezelColor = .controlAccentColor }
                let keepBothBtn = makeButton(title: L("保留两者", "Keep Both"), action: #selector(chooseKeepBoth), keyEquivalent: isTypeMismatch ? "\r" : "")
                let skipBtn = makeButton(title: L("跳过", "Skip"), action: #selector(chooseSkip))
                let trashSrcBtn = makeButton(title: L("放弃源", "Trash Source"), action: #selector(chooseTrashSource))
                trashSrcBtn.toolTip = L("保留目标现有文件，将当前源文件安全移入废纸篓（支持 ⌘Z 撤销）", "Keep destination file and move source file safely to Trash (undoable via ⌘Z)")

                layoutButtonsRightAligned([trashSrcBtn, skipBtn, keepBothBtn, replaceBtn], rightEdge: width - pad, y: btnY, height: btnH)
                [trashSrcBtn, skipBtn, keepBothBtn, replaceBtn].forEach { root.addSubview($0) }
            }

        case .standaloneCompare:
            let copyBtn = makeButton(title: L("复制对比报告", "Copy Report"), action: #selector(copyComparisonReport))
            copyBtn.frame = NSRect(x: pad, y: btnY, width: 118, height: btnH)
            root.addSubview(copyBtn)
            copyReportButton = copyBtn

            let closeBtn = makeButton(title: L("关闭", "Close"), action: #selector(closeStandaloneWindow), keyEquivalent: "\u{1b}")
            closeBtn.bezelColor = .controlAccentColor
            layoutButtonsRightAligned([closeBtn], rightEdge: width - pad, y: btnY, height: btnH)
            root.addSubview(closeBtn)
        }
    }

    /// 左右分栏属性对比面板（风格与去重并排视图一致：左/右对齐上方卡片，更优/更大/较新绿色高亮，属性/编码差异橙色高亮）
    private func makeSideBySideDiffBox(frame: NSRect) -> NSView {
        let box = PrismAdaptiveSurfaceView(
            frame: frame,
            cornerRadius: 8,
            borderWidth: 1,
            fill: { NSColor.labelColor.withAlphaComponent(0.045) },
            border: { NSColor.separatorColor.withAlphaComponent(0.35) }
        )
        let w = frame.width
        let h = frame.height
        let rows = comparison.structuredRows

        // 若无结构化属性差异（如 100% 逐字节相同或纯目录对比），沿用简洁说明区
        guard !rows.isEmpty else {
            let header = NSTextField(labelWithString: L("差异详情", "Differences"))
            header.font = .systemFont(ofSize: 11, weight: .semibold)
            header.textColor = .secondaryLabelColor
            header.frame = NSRect(x: 12, y: h - 20, width: w - 24, height: 15)
            box.addSubview(header)

            let scroll = NSScrollView(frame: NSRect(x: 8, y: 6, width: w - 16, height: h - 28))
            scroll.hasVerticalScroller = true
            scroll.autohidesScrollers = true
            scroll.borderType = .noBorder
            scroll.drawsBackground = false

            let tv = NSTextView(frame: NSRect(x: 0, y: 0, width: w - 20, height: h - 28))
            tv.isEditable = false
            tv.isSelectable = true
            tv.drawsBackground = false
            tv.font = .systemFont(ofSize: 11.5)
            tv.textColor = .labelColor
            tv.textContainerInset = NSSize(width: 2, height: 2)
            tv.isVerticallyResizable = true
            tv.isHorizontallyResizable = false
            tv.textContainer?.widthTracksTextView = true
            tv.string = dynamicDifferences.map { "• \($0)" }.joined(separator: "\n")
            scroll.documentView = tv
            box.addSubview(scroll)
            diffTextViewRef = tv
            return box
        }

        // 顶部标题栏 + 配色图例
        let titleLbl = NSTextField(labelWithString: L("属性逐项对比（共 \(rows.count) 项差异）", "Property Comparison (\(rows.count) differences)"))
        titleLbl.font = .systemFont(ofSize: 11, weight: .semibold)
        titleLbl.textColor = .secondaryLabelColor
        titleLbl.frame = NSRect(x: 12, y: h - 21, width: 220, height: 15)
        box.addSubview(titleLbl)

        let legend = NSMutableAttributedString()
        let legendFont = NSFont.systemFont(ofSize: 10.5, weight: .medium)
        legend.append(NSAttributedString(string: L("● 更优 / 更大 / 较新", "● Better / Larger / Newer"), attributes: [.font: legendFont, .foregroundColor: NSColor.systemGreen]))
        legend.append(NSAttributedString(string: L("    ● 编码 / 属性差异", "    ● Codec / Property Diff"), attributes: [.font: legendFont, .foregroundColor: NSColor.systemOrange]))
        let legendLbl = NSTextField(labelWithAttributedString: legend)
        legendLbl.alignment = .right
        legendLbl.frame = NSRect(x: w - 260, y: h - 21, width: 248, height: 15)
        box.addSubview(legendLbl)

        // 列头（与上方左右文件卡片颜色一致）
        let innerX: CGFloat = 10
        let innerW: CGFloat = w - 20
        let attrW: CGFloat = 84
        let colGap: CGFloat = 9
        let halfW: CGFloat = floor((innerW - attrW - colGap) / 2)
        let leftX: CGFloat = attrW
        let dividerX: CGFloat = leftX + halfW + floor(colGap / 2)
        let rightX: CGFloat = leftX + halfW + colGap

        let headerBarY = h - 44
        let headerBar = PrismAdaptiveSurfaceView(
            frame: NSRect(x: innerX, y: headerBarY, width: innerW, height: 20),
            cornerRadius: 5,
            borderWidth: 0,
            fill: { NSColor.labelColor.withAlphaComponent(0.055) }
        )
        let hAttr = NSTextField(labelWithString: L("对比项", "Property"))
        hAttr.font = .systemFont(ofSize: 10.5, weight: .semibold)
        hAttr.textColor = .secondaryLabelColor
        hAttr.frame = NSRect(x: 8, y: 3, width: attrW - 10, height: 14)
        headerBar.addSubview(hAttr)

        let hLeft = NSTextField(labelWithString: leftRoleTitle)
        hLeft.font = .systemFont(ofSize: 10.5, weight: .semibold)
        hLeft.textColor = .systemBlue
        hLeft.frame = NSRect(x: leftX + 6, y: 3, width: halfW - 12, height: 14)
        headerBar.addSubview(hLeft)

        let hDiv = PrismAdaptiveSurfaceView(
            frame: NSRect(x: dividerX, y: 3, width: 1, height: 14),
            cornerRadius: 0,
            borderWidth: 0,
            fill: { NSColor.separatorColor.withAlphaComponent(0.45) }
        )
        headerBar.addSubview(hDiv)

        let hRight = NSTextField(labelWithString: rightRoleTitle)
        hRight.font = .systemFont(ofSize: 10.5, weight: .semibold)
        hRight.textColor = .systemPurple
        hRight.frame = NSRect(x: rightX + 6, y: 3, width: halfW - 12, height: 14)
        headerBar.addSubview(hRight)
        box.addSubview(headerBar)

        // 底部提示条（如「时长一致，极可能为同源重编码版本」或异步 Video SSIM）
        let showNotesBar = !dynamicSummaryNotes.isEmpty || Self.shouldRunVideoSSIM(comparison: comparison, mode: mode)
        let notesBarH: CGFloat = showNotesBar ? 34 : 0
        if showNotesBar {
            let noteBar = PrismAdaptiveSurfaceView(
                frame: NSRect(x: innerX, y: 6, width: innerW, height: 32),
                cornerRadius: 5,
                borderWidth: 1,
                fill: { NSColor.systemTeal.withAlphaComponent(0.11) },
                border: { NSColor.systemTeal.withAlphaComponent(0.30) }
            )
            let noteLbl = NSTextField(wrappingLabelWithString: dynamicSummaryNotes.map { "💡 \($0)" }.joined(separator: "   ·   "))
            noteLbl.font = .systemFont(ofSize: 10.5, weight: .medium)
            noteLbl.textColor = .systemTeal
            noteLbl.lineBreakMode = .byWordWrapping
            noteLbl.maximumNumberOfLines = 2
            noteLbl.toolTip = dynamicSummaryNotes.joined(separator: "\n")
            noteLbl.frame = NSRect(x: 8, y: 3, width: innerW - 16, height: 26)
            noteBar.addSubview(noteLbl)
            summaryNoteLabelRef = noteLbl
            box.addSubview(noteBar)
        }

        // 中间可滚动并排属性行
        let scrollBottom: CGFloat = showNotesBar ? (6 + notesBarH + 4) : 6
        let scrollH = max(44, headerBarY - 4 - scrollBottom)
        let scroll = NSScrollView(frame: NSRect(x: innerX, y: scrollBottom, width: innerW, height: scrollH))
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.borderType = .noBorder
        scroll.drawsBackground = false

        let rowH: CGFloat = 28
        let docH = max(scrollH, CGFloat(rows.count) * rowH + 2)
        let docView = PrismFlippedRowsView(frame: NSRect(x: 0, y: 0, width: innerW, height: docH))

        for (idx, row) in rows.enumerated() {
            let rowY = CGFloat(idx) * rowH
            let rowView = PrismAdaptiveSurfaceView(
                frame: NSRect(x: 0, y: rowY, width: innerW, height: rowH - 2),
                cornerRadius: 5,
                borderWidth: 0,
                fill: { idx % 2 == 1 ? NSColor.labelColor.withAlphaComponent(0.03) : .clear }
            )

            let attrLbl = NSTextField(labelWithString: row.attribute)
            attrLbl.font = .systemFont(ofSize: 11, weight: .medium)
            attrLbl.textColor = .secondaryLabelColor
            attrLbl.lineBreakMode = .byTruncatingTail
            attrLbl.frame = NSRect(x: 8, y: 5, width: attrW - 10, height: 16)
            rowView.addSubview(attrLbl)

            let leftCell = makeDiffCell(
                frame: NSRect(x: leftX, y: 1, width: halfW, height: rowH - 4),
                value: row.leftValue,
                badge: row.leftBadge,
                isWinner: row.highlight == .leftBetter,
                isNeutralDiff: row.highlight == .neutralDifferent
            )
            rowView.addSubview(leftCell)

            let midLine = PrismAdaptiveSurfaceView(
                frame: NSRect(x: dividerX, y: 4, width: 1, height: rowH - 10),
                cornerRadius: 0,
                borderWidth: 0,
                fill: { NSColor.separatorColor.withAlphaComponent(0.32) }
            )
            rowView.addSubview(midLine)

            let rightCell = makeDiffCell(
                frame: NSRect(x: rightX, y: 1, width: halfW, height: rowH - 4),
                value: row.rightValue,
                badge: row.rightBadge,
                isWinner: row.highlight == .rightBetter,
                isNeutralDiff: row.highlight == .neutralDifferent
            )
            rowView.addSubview(rightCell)
            docView.addSubview(rowView)
        }

        scroll.documentView = docView
        box.addSubview(scroll)
        return box
    }

    private func makeDiffCell(
        frame: NSRect,
        value: String,
        badge: String?,
        isWinner: Bool,
        isNeutralDiff: Bool
    ) -> NSView {
        let fillColor: () -> NSColor
        let borderColor: (() -> NSColor)?
        let textColor: NSColor
        let textWeight: NSFont.Weight

        if isWinner {
            fillColor = { NSColor.systemGreen.withAlphaComponent(0.13) }
            borderColor = { NSColor.systemGreen.withAlphaComponent(0.35) }
            textColor = .systemGreen
            textWeight = .semibold
        } else if isNeutralDiff {
            fillColor = { NSColor.systemOrange.withAlphaComponent(0.10) }
            borderColor = { NSColor.systemOrange.withAlphaComponent(0.28) }
            textColor = .systemOrange
            textWeight = .medium
        } else {
            fillColor = { .clear }
            borderColor = nil
            textColor = .secondaryLabelColor
            textWeight = .regular
        }

        let cell = PrismAdaptiveSurfaceView(
            frame: frame,
            cornerRadius: 5,
            borderWidth: borderColor == nil ? 0 : 1,
            fill: fillColor,
            border: borderColor
        )

        let fullText: String
        if let badge, !badge.isEmpty {
            fullText = "\(value)  [\(badge)]"
        } else {
            fullText = value
        }

        let attrStr = NSMutableAttributedString(
            string: value,
            attributes: [.font: NSFont.systemFont(ofSize: 11.5, weight: textWeight), .foregroundColor: textColor]
        )
        if let badge, !badge.isEmpty {
            let badgeColor: NSColor = isWinner ? .systemGreen : (isNeutralDiff ? .systemOrange : .secondaryLabelColor)
            attrStr.append(NSAttributedString(
                string: "  [\(badge)]",
                attributes: [.font: NSFont.systemFont(ofSize: 10.5, weight: .semibold), .foregroundColor: badgeColor]
            ))
        }

        let lbl = NSTextField(labelWithAttributedString: attrStr)
        lbl.lineBreakMode = .byTruncatingTail
        lbl.toolTip = fullText
        lbl.frame = NSRect(x: 7, y: 4, width: frame.width - 14, height: frame.height - 8)
        cell.addSubview(lbl)
        return cell
    }

    private func makeFileCard(
        frame: NSRect,
        roleTitle: String,
        accentColor: NSColor,
        thumbnail: NSImage,
        info: FileConflictSideInfo,
        isNewer: Bool,
        isLarger: Bool,
        openAction: Selector,
        revealAction: Selector?
    ) -> NSView {
        let card = PrismAdaptiveSurfaceView(
            frame: frame,
            cornerRadius: 10,
            borderWidth: 1,
            fill: { NSColor.labelColor.withAlphaComponent(0.065) },
            border: { NSColor.separatorColor.withAlphaComponent(0.45) }
        )

        let w = frame.width
        let h = frame.height

        // 顶部角色徽标胶囊
        let pillW = min(w - (revealAction != nil ? 118 : 74), 166)
        let rolePill = PrismAdaptiveSurfaceView(
            frame: NSRect(x: 12, y: h - 30, width: pillW, height: 20),
            cornerRadius: 6,
            borderWidth: 0,
            fill: { accentColor.withAlphaComponent(0.18) }
        )
        let hdr = NSTextField(labelWithString: roleTitle)
        hdr.font = .systemFont(ofSize: 11.5, weight: .semibold)
        hdr.textColor = accentColor
        hdr.frame = NSRect(x: 8, y: 2, width: pillW - 16, height: 16)
        rolePill.addSubview(hdr)
        card.addSubview(rolePill)

        // 右上角「定位」+「查看」按钮（冲突与独立对比模式均常驻）
        let openBtn = NSButton(title: L("查看", "Open"), target: self, action: openAction)
        openBtn.bezelStyle = .rounded
        openBtn.controlSize = .small
        openBtn.font = .systemFont(ofSize: 11)
        openBtn.toolTip = L("使用默认应用打开查看此文件", "Open with default application")
        openBtn.frame = NSRect(x: w - 56, y: h - 31, width: 46, height: 22)
        card.addSubview(openBtn)

        if let revealAction {
            let revBtn = NSButton(title: L("定位", "Reveal"), target: self, action: revealAction)
            revBtn.bezelStyle = .rounded
            revBtn.controlSize = .small
            revBtn.font = .systemFont(ofSize: 11)
            revBtn.toolTip = L("在所在目录中显示并高亮此文件", "Reveal and highlight in its folder")
            revBtn.frame = NSRect(x: w - 106, y: h - 31, width: 46, height: 22)
            card.addSubview(revBtn)
        }

        // 左侧真实缩略图 / 文件图标框
        let thumbBox = PrismAdaptiveSurfaceView(
            frame: NSRect(x: 12, y: h - 104, width: 64, height: 64),
            cornerRadius: 8,
            borderWidth: 1,
            fill: { NSColor.labelColor.withAlphaComponent(0.05) },
            border: { NSColor.separatorColor.withAlphaComponent(0.3) }
        )
        let iconView = NSImageView(frame: NSRect(x: 4, y: 4, width: 56, height: 56))
        iconView.unregisterDraggedTypes()
        iconView.image = thumbnail
        iconView.imageScaling = .scaleProportionallyUpOrDown
        thumbBox.addSubview(iconView)
        card.addSubview(thumbBox)

        let textX: CGFloat = 86
        let textW: CGFloat = w - textX - 12

        // 文件名
        let nameLabel = NSTextField(labelWithString: info.url.lastPathComponent)
        nameLabel.font = .systemFont(ofSize: 12, weight: .semibold)
        nameLabel.textColor = .labelColor
        nameLabel.lineBreakMode = .byTruncatingMiddle
        nameLabel.toolTip = info.url.path
        nameLabel.frame = NSRect(x: textX, y: h - 56, width: textW, height: 17)
        card.addSubview(nameLabel)

        // 大小 + 状态徽标
        var badges: [String] = []
        if isNewer { badges.append(L("较新", "Newer")) }
        if isLarger { badges.append(L("较大", "Larger")) }
        if info.isCloudDataless { badges.append(L("仅云端", "Cloud Only")) }
        let badgeStr = badges.isEmpty ? "" : "  [\(badges.joined(separator: "·"))]"

        let sizeLine = info.isDirectory
            ? L("文件夹\(badgeStr)", "Folder\(badgeStr)")
            : "\(FileConflictInspector.formatBytes(info.size))\(badgeStr)"
        let sizeLabel = NSTextField(labelWithString: sizeLine)
        sizeLabel.font = .systemFont(ofSize: 11.5, weight: .medium)
        sizeLabel.textColor = (isNewer || isLarger) ? .systemGreen : .labelColor
        sizeLabel.lineBreakMode = .byTruncatingTail
        sizeLabel.frame = NSRect(x: textX, y: h - 75, width: textW, height: 16)
        card.addSubview(sizeLabel)

        // 格式 + 分辨率（若为图像）或 修改时间
        var metaParts: [String] = []
        if !info.fileExtension.isEmpty { metaParts.append(info.fileExtension) }
        if let dim = info.dimensionsText { metaParts.append(dim) }
        let metaLine = metaParts.isEmpty ? L("修改于 \(formatDate(info.modificationDate))", "Modified \(formatDate(info.modificationDate))") : metaParts.joined(separator: " · ")
        let metaLabel = NSTextField(labelWithString: metaLine)
        metaLabel.font = .systemFont(ofSize: 11)
        metaLabel.textColor = .secondaryLabelColor
        metaLabel.lineBreakMode = .byTruncatingTail
        metaLabel.frame = NSRect(x: textX, y: h - 94, width: textW, height: 16)
        card.addSubview(metaLabel)

        // 底部三行：修改时间、所在位置、SHA-256
        let dateLabel = NSTextField(labelWithString: L("修改时间：\(formatDate(info.modificationDate))", "Modified: \(formatDate(info.modificationDate))"))
        dateLabel.font = .systemFont(ofSize: 11)
        dateLabel.textColor = .secondaryLabelColor
        dateLabel.frame = NSRect(x: 12, y: 44, width: w - 24, height: 15)
        card.addSubview(dateLabel)

        let parentPath = (info.url.deletingLastPathComponent().path as NSString).abbreviatingWithTildeInPath
        let locLabel = NSTextField(labelWithString: L("位置：\(parentPath)", "Location: \(parentPath)"))
        locLabel.font = .systemFont(ofSize: 11)
        locLabel.textColor = .secondaryLabelColor
        locLabel.lineBreakMode = .byTruncatingMiddle
        locLabel.toolTip = info.url.deletingLastPathComponent().path
        locLabel.frame = NSRect(x: 12, y: 27, width: w - 24, height: 15)
        card.addSubview(locLabel)

        let shaText: String
        if let sha = info.sha256 {
            shaText = "SHA-256: \(sha.prefix(20))…"
        } else if info.isCloudDataless {
            shaText = L("SHA-256: 未校验（仅云端占位）", "SHA-256: Skipped (cloud placeholder)")
        } else if info.isDirectory {
            shaText = L("类型：文件夹", "Kind: Folder")
        } else {
            shaText = L("SHA-256: 大小不同（无需哈希）", "SHA-256: Different sizes (hash skipped)")
        }
        let shaLabel = NSTextField(labelWithString: shaText)
        shaLabel.font = .monospacedSystemFont(ofSize: 10.5, weight: .regular)
        shaLabel.textColor = .tertiaryLabelColor
        shaLabel.toolTip = info.sha256 ?? shaText
        shaLabel.frame = NSRect(x: 12, y: 10, width: w - 24, height: 14)
        card.addSubview(shaLabel)

        return card
    }

    private func bannerStyle(for status: FileConflictContentStatus) -> (String, NSColor) {
        switch status {
        case .identical:
            return (L("✓ SHA-256 逐字节完全一致 · 两个文件内容一模一样", "✓ SHA-256 Byte-for-Byte Identical"), .systemGreen)
        case .sameSizeDifferentContent:
            return (L("≠ 大小完全相同，但 SHA-256 不同 · 文件内容有差异", "≠ Same size, different SHA-256 content"), .systemOrange)
        case .differentSize(let delta):
            let leftName = isStandalone ? L("文件 A", "File A") : L("源文件", "Source")
            let rightName = isStandalone ? L("文件 B", "File B") : L("目标文件", "Destination")
            let desc = delta > 0 ? L("\(leftName)更大", "\(leftName) is larger") : L("\(rightName)更大", "\(rightName) is larger")
            return (L("≠ 内容不一致 · 体积相差 \(FileConflictInspector.formatBytes(abs(delta)))（\(desc)）", "≠ Different content · Size diff \(FileConflictInspector.formatBytes(abs(delta))) (\(desc))"), .systemOrange)
        case .cloudDataless:
            return (L("☁ 含仅云端占位文件 · 已跳过内容校验以防隐式下载", "☁ Cloud placeholder present — skipped hash to prevent implicit download"), .systemBlue)
        case .typeMismatch:
            return (L("⚠ 类型不同 · 文件与文件夹不可直接对比或替换", "⚠ Kind mismatch — file and folder cannot directly replace each other"), .systemRed)
        case .unreadable(let msg):
            if comparison.source.isDirectory && comparison.existing.isDirectory {
                return (L("📁 双文件夹对比 · 已统计顶层目录项差异", "📁 Folder Comparison · Top-level entry diff computed"), .systemBlue)
            }
            return (L("⚠ 未能完成逐字节校验（\(msg)）· 请对照修改时间与体积", "⚠ Hash verification incomplete (\(msg)) — compare dates & sizes"), .systemOrange)
        }
    }

    private func colorizeDiff(_ text: String) -> NSAttributedString {
        let result = NSMutableAttributedString()
        let font = NSFont.monospacedSystemFont(ofSize: 11, weight: .regular)
        let lines = text.components(separatedBy: "\n")
        for (i, line) in lines.enumerated() {
            let color: NSColor
            if line.contains(" - ") || line.hasPrefix("- ") {
                color = .systemRed
            } else if line.contains(" + ") || line.hasPrefix("+ ") {
                color = .systemGreen
            } else {
                color = .secondaryLabelColor
            }
            let suffix = (i < lines.count - 1) ? "\n" : ""
            result.append(NSAttributedString(string: line + suffix, attributes: [.font: font, .foregroundColor: color]))
        }
        return result
    }

    private func makeButton(title: String, action: Selector, keyEquivalent: String = "") -> NSButton {
        let btn = NSButton(title: title, target: self, action: action)
        btn.bezelStyle = .rounded
        btn.keyEquivalent = keyEquivalent
        btn.sizeToFit()
        return btn
    }

    private func layoutButtonsRightAligned(_ buttons: [NSButton], rightEdge: CGFloat, y: CGFloat, height: CGFloat) {
        var cursorX = rightEdge
        for btn in buttons.reversed() {
            let w = max(72, ceil(btn.fittingSize.width) + 14)
            cursorX -= w
            btn.frame = NSRect(x: cursorX, y: y, width: w, height: height)
            cursorX -= 8
        }
    }

    private func isNewer(_ a: Date?, than b: Date?) -> Bool {
        guard let a, let b else { return false }
        return a.timeIntervalSince(b) >= 1.0
    }

    private func formatDate(_ date: Date?) -> String {
        guard let date else { return L("未知时间", "Unknown Date") }
        let df = DateFormatter()
        df.dateFormat = "yyyy-MM-dd HH:mm:ss"
        return df.string(from: date)
    }

    private func openWithSafetyGuard(_ url: URL) {
        if CloudGuard.isDatalessOrSymlinkTargetDataless(url) {
            let warn = NSAlert()
            warn.alertStyle = .warning
            warn.messageText = L("此文件为未下载的云端占位文件", "Cloud Placeholder File")
            warn.informativeText = L("打开「\(url.lastPathComponent)」将触发云盘后台下载，确认继续打开吗？", "Opening \"\(url.lastPathComponent)\" will trigger a cloud download. Continue?")
            warn.addButton(withTitle: L("继续打开", "Open Anyway"))
            warn.addButton(withTitle: L("取消", "Cancel"))
            guard warn.runModal() == .alertFirstButtonReturn else { return }
        }
        let ext = url.pathExtension.lowercased()
        let execExts: Set<String> = ["app", "sh", "command", "pkg", "dmg", "workflow", "scpt", "osa", "applescript", "action", "terminal"]
        if execExts.contains(ext) {
            let warn = NSAlert()
            warn.alertStyle = .warning
            warn.messageText = L("确认打开可执行或脚本文件？", "Open Executable or Script File?")
            warn.informativeText = L("「\(url.lastPathComponent)」是可执行应用或脚本文件，直接打开可能会执行代码。", "\"\(url.lastPathComponent)\" is an executable app or script and opening it may run code.")
            warn.addButton(withTitle: L("确认打开", "Open"))
            warn.addButton(withTitle: L("取消", "Cancel"))
            guard warn.runModal() == .alertFirstButtonReturn else { return }
        }
        NSWorkspace.shared.open(url)
    }

    @objc private func openSourceFile() {
        openWithSafetyGuard(comparison.source.url)
    }

    @objc private func openExistingFile() {
        openWithSafetyGuard(comparison.existing.url)
    }

    @objc private func revealSourceFile() {
        if case .standaloneCompare(let onReveal) = mode, let onReveal {
            onReveal(comparison.source.url)
        } else {
            NSWorkspace.shared.activateFileViewerSelecting([comparison.source.url])
        }
    }

    @objc private func revealExistingFile() {
        if case .standaloneCompare(let onReveal) = mode, let onReveal {
            onReveal(comparison.existing.url)
        } else {
            NSWorkspace.shared.activateFileViewerSelecting([comparison.existing.url])
        }
    }

    @objc private func copyComparisonReport() {
        var report = FileConflictInspector.formatTextReport(
            comparison,
            leftTitle: leftRoleTitle,
            rightTitle: rightRoleTitle
        )
        if let ssimSummary = completedVideoSSIMSummary {
            report += L("\n[Metal GPU 视频画质对比]\n- \(ssimSummary)\n", "\n[Metal GPU Video Quality Comparison]\n- \(ssimSummary)\n")
        }
        ClipboardHistoryService.shared.writePlainStringToPasteboard(report, suppressCapture: true)
        copyReportButton?.title = L("✓ 已复制报告", "✓ Report Copied")
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [weak self] in
            self?.copyReportButton?.title = L("复制对比报告", "Copy Report")
        }
    }

    @objc private func closeStandaloneWindow() {
        window?.close()
    }

    @objc private func chooseReplace() {
        chosenResolution = .replace
        isRunningModal = false
        NSApp.stopModal()
    }

    @objc private func chooseKeepBoth() {
        chosenResolution = .keepBoth
        isRunningModal = false
        NSApp.stopModal()
    }

    @objc private func chooseSkip() {
        chosenResolution = .skip
        isRunningModal = false
        NSApp.stopModal()
    }

    @objc private func chooseTrashSource() {
        chosenResolution = .trashSourceKeepDestination
        isRunningModal = false
        NSApp.stopModal()
    }

    @objc private func chooseCancel() {
        chosenResolution = .cancel
        isRunningModal = false
        NSApp.stopModal()
    }
}
