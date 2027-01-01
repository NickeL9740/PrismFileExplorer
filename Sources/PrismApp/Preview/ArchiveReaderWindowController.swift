import AppKit
import AVKit
import AVFoundation
import CryptoKit
import ImageIO
import PDFKit
import QuartzCore
import UniformTypeIdentifiers
import PrismCore

/// 压缩包免解压图集/动图/视频阅读器（零闪烁 GPU 图层直出引擎）
/// - 单页/双页采用直连 `CALayer.contents` 的 GPU 纹理原子替换 + 后台强制预解压位图，切页如系统相册般 0ms 零闪烁
/// - 两阶段预加载：首帧立即抢先预解当前页 ±2 邻页，再后台高速全量解包并向外预载至内存（关窗统一释放）
/// - 支持 4 种阅读模式：单页 / 双页 / 上下连续滚动 / 左右连续滚动，含横向鼠标滚轮自动映射
/// - 支持底部可折叠缩略图胶片条 (T)、旋转 (R)、自动幻灯片 (P)、全屏 (F)、复制当前页 (⌘C)、另存当前页 (⌘S)
/// - 支持上下左右 4 方向键翻页、点击窗口左右边缘翻页、触控板两指捏合缩放与两指横滑翻页
@MainActor
public final class ArchiveReaderWindowController: NSWindowController, NSWindowDelegate {
    public enum ReadingMode: Int {
        case singlePage = 0
        case dualPage = 1
        case verticalContinuous = 2
        case horizontalContinuous = 3
    }

    public enum FitMode: Int {
        case fitWindow = 0
        case fitHeight = 1   // Fit Vertically
        case fitWidth = 2    // Fit Horizontally
        case original = 3    // 100%
    }

    private enum ReaderSourceKind: Sendable {
        case archive(URL)
        case pdf(URL)
        case folder(URL, includeSubfolders: Bool)
    }

    /// 线程安全的单文档 PDF 会话缓存（避免逐页重解析 PDF，并发渲染安全，支持密码解锁与旋转/裁切框矫正）
    private final class PDFSessionBox: @unchecked Sendable {
        private let lock = NSLock()
        private let url: URL
        private var document: PDFDocument?

        init(url: URL) {
            self.url = url
        }

        private func openLocked() -> PDFDocument? {
            if let document { return document }
            guard !CloudGuard.isDatalessOrSymlinkTargetDataless(url),
                  let doc = PDFDocument(url: url) else {
                return nil
            }
            self.document = doc
            return doc
        }

        func probe() -> (opened: Bool, isLocked: Bool, pageCount: Int) {
            lock.lock()
            defer { lock.unlock() }
            guard let doc = openLocked() else { return (false, false, 0) }
            if doc.isLocked { return (true, true, 0) }
            return (true, false, doc.pageCount)
        }

        func unlock(password: String) -> (unlocked: Bool, pageCount: Int) {
            lock.lock()
            defer { lock.unlock() }
            guard let doc = openLocked() else { return (false, 0) }
            if !doc.isLocked { return (true, doc.pageCount) }
            let ok = doc.unlock(withPassword: password)
            return (ok && !doc.isLocked, ok ? doc.pageCount : 0)
        }

        private static func effectiveBox(for page: PDFPage) -> (type: PDFDisplayBox, rect: CGRect, rotatedSize: CGSize) {
            let crop = page.bounds(for: .cropBox)
            let boxType: PDFDisplayBox = (crop.width > 1 && crop.height > 1) ? .cropBox : .mediaBox
            let rect = page.bounds(for: boxType)
            let rot = ((page.rotation % 360) + 360) % 360
            let swap = (rot == 90 || rot == 270)
            let dispSize = swap ? CGSize(width: rect.height, height: rect.width) : rect.size
            return (boxType, rect, dispSize)
        }

        func isWidePage(at index: Int) -> Bool {
            lock.lock()
            defer { lock.unlock() }
            guard let doc = openLocked(), !doc.isLocked, let page = doc.page(at: index) else { return false }
            let info = Self.effectiveBox(for: page)
            return info.rotatedSize.height > 0 && (info.rotatedSize.width / info.rotatedSize.height) > 1.15
        }

        func renderPage(at index: Int, maxPixel: CGFloat) -> CGImage? {
            lock.lock()
            defer { lock.unlock() }
            guard let doc = openLocked(), !doc.isLocked, let page = doc.page(at: index) else { return nil }
            let info = Self.effectiveBox(for: page)
            guard info.rotatedSize.width > 0, info.rotatedSize.height > 0 else { return nil }
            let longest = max(info.rotatedSize.width, info.rotatedSize.height)
            let scale = min(3.0, max(0.25, maxPixel / longest))
            let targetSize = NSSize(
                width: max(1, (info.rotatedSize.width * scale).rounded()),
                height: max(1, (info.rotatedSize.height * scale).rounded())
            )
            let img = page.thumbnail(of: targetSize, for: info.type)
            var proposed = NSRect(origin: .zero, size: img.size)
            if let cg = img.cgImage(forProposedRect: &proposed, context: nil, hints: nil) {
                return cg
            }
            let w = Int(targetSize.width)
            let h = Int(targetSize.height)
            guard let ctx = CGContext(
                data: nil,
                width: w,
                height: h,
                bitsPerComponent: 8,
                bytesPerRow: 0,
                space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
            ) else { return nil }
            ctx.setFillColor(NSColor.white.cgColor)
            ctx.fill(CGRect(x: 0, y: 0, width: w, height: h))
            NSGraphicsContext.saveGraphicsState()
            let nsCtx = NSGraphicsContext(cgContext: ctx, flipped: false)
            NSGraphicsContext.current = nsCtx
            img.draw(in: NSRect(x: 0, y: 0, width: w, height: h))
            nsCtx.flushGraphics()
            NSGraphicsContext.restoreGraphicsState()
            return ctx.makeImage()
        }

        func exportPageAsPNG(at index: Int, to destURL: URL, maxPixel: CGFloat = 2400) -> Bool {
            guard let cg = renderPage(at: index, maxPixel: maxPixel),
                  let dest = CGImageDestinationCreateWithURL(destURL as CFURL, UTType.png.identifier as CFString, 1, nil) else {
                return false
            }
            CGImageDestinationAddImage(dest, cg, nil)
            return CGImageDestinationFinalize(dest)
        }

        func close() {
            lock.lock()
            document = nil
            lock.unlock()
        }
    }

    private let archiveURL: URL
    private let sourceKind: ReaderSourceKind
    private let pdfSession: PDFSessionBox?
    private let initialInnerPath: String?
    private let cacheRoot: URL
    private let ownsCacheRoot: Bool
    private let videoTranscodeCacheRoot: URL
    private let ownsVideoTranscodeCacheRoot: Bool

    private var entries: [ArchiveEntry] = []
    private var currentIndex: Int = 0
    private var lastRenderedSpan: Int = 1
    private var readingMode: ReadingMode = .singlePage
    private var fitMode: FitMode = .fitWindow
    private var rightToLeft: Bool = false
    private var firstPageIsCover: Bool = true
    private var rotationQuarterTurns: Int = 0

    // GPU 直出预解码滑动窗口缓存（按 memorySoftLimitMB 与 [-3, +6] 窗口上限自动 LRU 淘汰，防止 240 页大图 OOM）
    private var preloadedCGImages: [Int: CGImage] = [:]
    private var preloadedCGImageBytes: [Int: Int] = [:]
    private var preloadedTotalBytes: Int = 0
    private var preloadedThumbnails: [Int: CGImage] = [:]
    private var preloadedWideFlags: [Int: Bool] = [:]
    private var preloadedAnimatedFlags: [Int: Bool] = [:]
    private var preloadTask: Task<Void, Never>?
    private var sessionExtractTask: Task<Void, Never>?
    private var fullThumbSweepTask: Task<Void, Never>?
    private var lastThumbSweepCenter: Int?
    private var sessionExtractStarted: Bool = false
    private var transcodedTempURLs: Set<URL> = []
    private let preloadCancelToken = ToolLocator.ProcessCancelToken()
    private var totalImageEntryCount: Int = 0

    private var currentSingleCG: CGImage?
    private var currentLeftCG: CGImage?
    private var currentRightCG: CGImage?
    private var currentSpreadIsWideSolo: Bool = false

    // 顶部工具栏控件
    private let modeSegment = NSSegmentedControl(labels: [L("单页", "Single"), L("双页", "Spread"), L("上下滚动", "Vertical"), L("左右滚动", "Horizontal")], trackingMode: .selectOne, target: nil, action: nil)
    private let directionBtn = NSButton(title: L("左→右", "L→R"), target: nil, action: nil)
    private let coverToggleBtn = NSButton(checkboxWithTitle: L("封面单页", "Cover Single"), target: nil, action: nil)
    private let shiftOffsetBtn = NSButton(title: L("校准±1", "Shift ±1"), target: nil, action: nil)
    private let fitPopup = NSPopUpButton()
    private let rotateBtn = NSButton(title: "↻", target: nil, action: nil)
    private let slideshowBtn = NSButton(title: L("▶ 自动", "▶ Auto"), target: nil, action: nil)
    private let readerSettingsBtn = NSButton(title: "", target: nil, action: nil)
    private let filmstripToggleBtn = NSButton(title: L("缩略图", "Thumbs"), target: nil, action: nil)
    private let preloadStatusLabel = NSTextField(labelWithString: "")
    private let pageLabel = NSTextField(labelWithString: L("加载中…", "Loading…"))
    private let pageSlider = NSSlider()
    private let filenameLabel = NSTextField(labelWithString: "")

    // 中央画布区
    private let contentHost = NSView()
    private let readerScroll = PrismReaderScrollView()
    private let canvasContainer = PrismNoAnimLayerView()
    private let singleLayerView = PrismGPULayerImageView()
    private let leftLayerView = PrismGPULayerImageView()
    private let rightLayerView = PrismGPULayerImageView()

    private let playerView = AVPlayerView()

    // 连续滚动层（翻转坐标系 + 确定性 Frame 排版）
    private let continuousScroll = PrismReaderScrollView()
    private let continuousDocView = PrismFlippedDocumentView()
    private var continuousOrderedIndices: [Int] = []
    private var continuousPageViews: [Int: PrismGPULayerImageView] = [:]
    private var isProgrammaticContinuousScroll: Bool = false
    private var continuousBoundsObserver: NSObjectProtocol?

    // 底部可折叠缩略图胶片条（默认收起，按 T 或点按钮展开）
    private let filmstripContainer = NSView()
    private var filmstripHeightConstraint: NSLayoutConstraint?
    private let filmstripScroll = NSScrollView()
    private let filmstripDocView = PrismFlippedDocumentView()
    private var filmstripButtons: [Int: PrismFilmstripItemView] = [:]
    private var isFilmstripVisible: Bool = false

    // 动图与自动阅读定时
    private var animationTimer: Timer?
    private var animSource: CGImageSource?
    private var animFrameCount: Int = 0
    private var animFrameIndex: Int = 0
    private var slideshowTimer: Timer?
    private var isSlideshowRunning: Bool = false
    private var autoScrollDwellAccum: TimeInterval = 0
    private var currentPageHadVerticalScroll: Bool = false
    private var readerConfig: ThemeConfig = ThemeConfig.load()
    private var readerConfigObserver: NSObjectProtocol?
    private var readerSettingsPopover: NSPopover?

    // 「上次看到」进度标记浮层与 10 秒自动消失定时器
    private var lastReadOverlay: PrismLastReadMarkerOverlayView?
    private var lastReadTargetPage: Int?
    private var lastReadDismissTimer: Timer?
    private var hasRecordedInitialProgress: Bool = false

    private var activeVideoCancelToken: ToolLocator.ProcessCancelToken?
    private var keyMonitor: Any?
    private var loadGeneration: Int = 0
    private var tempDirProtectionToken: UUID?

    private static var activeReaders: [ObjectIdentifier: ArchiveReaderWindowController] = [:]

    /// 统一入口：自动识别压缩包、PDF 电子书/漫画、普通文件夹（图集目录）或单张图片/视频（自动以所在目录打开并定位到该文件）
    public static func open(url: URL, startAtInnerPath: String? = nil, sharedExtractRoot: URL? = nil) {
        var isDir: ObjCBool = false
        let exists = FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir)
        let ext = url.pathExtension.lowercased()

        let resolvedSource: ReaderSourceKind
        let resolvedURL: URL
        let resolvedStartPath: String?

        if exists && isDir.boolValue {
            resolvedSource = .folder(url, includeSubfolders: true)
            resolvedURL = url
            resolvedStartPath = startAtInnerPath
        } else if ext == "pdf" {
            resolvedSource = .pdf(url)
            resolvedURL = url
            resolvedStartPath = startAtInnerPath
        } else if ArchiveService.allReaderMediaExtensions.contains(ext) {
            let parentDir = url.deletingLastPathComponent()
            resolvedSource = .folder(parentDir, includeSubfolders: false)
            resolvedURL = parentDir
            resolvedStartPath = startAtInnerPath ?? url.lastPathComponent
        } else {
            resolvedSource = .archive(url)
            resolvedURL = url
            resolvedStartPath = startAtInnerPath
        }

        let controller = ArchiveReaderWindowController(
            archiveURL: resolvedURL,
            sourceKind: resolvedSource,
            startAtInnerPath: resolvedStartPath,
            sharedExtractRoot: sharedExtractRoot
        )
        controller.tempDirProtectionToken = MemoryManager.shared.registerActiveTempDir("PrismReaderCache")
        activeReaders[ObjectIdentifier(controller)] = controller
        controller.showWindow(nil)
        controller.window?.makeKeyAndOrderFront(nil)
    }

    public static func open(archiveURL: URL, startAtInnerPath: String? = nil, sharedExtractRoot: URL? = nil) {
        open(url: archiveURL, startAtInnerPath: startAtInnerPath, sharedExtractRoot: sharedExtractRoot)
    }

    private init(archiveURL: URL, sourceKind: ReaderSourceKind, startAtInnerPath: String?, sharedExtractRoot: URL?) {
        self.archiveURL = archiveURL
        self.sourceKind = sourceKind
        self.initialInnerPath = startAtInnerPath
        switch sourceKind {
        case .folder(let dir, _):
            self.pdfSession = nil
            self.cacheRoot = dir
            self.ownsCacheRoot = false
            // 文件夹阅读模式的视频转码缓存严禁写入用户原目录，固定隔离至临时目录
            self.videoTranscodeCacheRoot = FileManager.default.temporaryDirectory
                .appendingPathComponent("PrismReaderCache", isDirectory: true)
                .appendingPathComponent(UUID().uuidString, isDirectory: true)
            self.ownsVideoTranscodeCacheRoot = true
        case .pdf(let pdfURL):
            self.pdfSession = PDFSessionBox(url: pdfURL)
            if let shared = sharedExtractRoot {
                self.cacheRoot = shared
                self.ownsCacheRoot = false
            } else {
                self.cacheRoot = FileManager.default.temporaryDirectory
                    .appendingPathComponent("PrismReaderCache", isDirectory: true)
                    .appendingPathComponent(UUID().uuidString, isDirectory: true)
                self.ownsCacheRoot = true
            }
            self.videoTranscodeCacheRoot = self.cacheRoot
            self.ownsVideoTranscodeCacheRoot = false
        case .archive:
            self.pdfSession = nil
            if let shared = sharedExtractRoot {
                self.cacheRoot = shared
                self.ownsCacheRoot = false
            } else {
                self.cacheRoot = FileManager.default.temporaryDirectory
                    .appendingPathComponent("PrismReaderCache", isDirectory: true)
                    .appendingPathComponent(UUID().uuidString, isDirectory: true)
                self.ownsCacheRoot = true
            }
            self.videoTranscodeCacheRoot = self.cacheRoot
            self.ownsVideoTranscodeCacheRoot = false
        }

        let win = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 1240, height: 860),
            styleMask: [.titled, .closable, .miniaturizable, .resizable],
            backing: .buffered,
            defer: false
        )
        win.title = Self.windowTitle(for: sourceKind, displayName: archiveURL.lastPathComponent)
        win.backgroundColor = NSColor(hex: "#0E1014") ?? .black
        win.appearance = NSAppearance(named: .darkAqua)
        win.colorSpace = nil // 允许原生广色域 / HDR 输出
        win.collectionBehavior.insert(.fullScreenPrimary)
        win.center()
        super.init(window: win)
        win.delegate = self

        self.rightToLeft = readerConfig.archiveRightToLeft
        self.readerScroll.doubleClickToZoomEnabled = readerConfig.archiveDoubleClickToZoom
        self.continuousScroll.doubleClickToZoomEnabled = readerConfig.archiveDoubleClickToZoom

        buildUI()
        installKeyMonitor()
        loadArchiveIndex()
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleLanguageChanged),
            name: LocalizationManager.didChangeNotification,
            object: nil
        )
    }

    deinit {
        NotificationCenter.default.removeObserver(self)
    }

    private static func windowTitle(for sourceKind: ReaderSourceKind, displayName: String) -> String {
        switch sourceKind {
        case .pdf:
            return L("Prism 漫画阅读器 (PDF) — \(displayName)", "Prism Comic Reader (PDF) — \(displayName)")
        case .folder:
            return L("Prism 漫画/图集阅读器 — \(displayName)", "Prism Comic & Gallery Reader — \(displayName)")
        case .archive:
            return L("Prism 压缩包阅读器 — \(displayName)", "Prism Archive Reader — \(displayName)")
        }
    }

    @objc private func handleLanguageChanged() {
        window?.title = Self.windowTitle(for: sourceKind, displayName: archiveURL.lastPathComponent)
        modeSegment.setLabel(L("单页", "Single"), forSegment: 0)
        modeSegment.setLabel(L("双页", "Spread"), forSegment: 1)
        modeSegment.setLabel(L("上下滚动", "Vertical"), forSegment: 2)
        modeSegment.setLabel(L("左右滚动", "Horizontal"), forSegment: 3)
        directionBtn.title = rightToLeft ? L("右→左", "R→L") : L("左→右", "L→R")
        coverToggleBtn.title = L("封面单页", "Cover Single")
        shiftOffsetBtn.title = L("校准±1", "Shift ±1")
        slideshowBtn.title = isSlideshowRunning ? L("⏸ 暂停", "⏸ Pause") : L("▶ 自动", "▶ Auto")
        filmstripToggleBtn.title = L("缩略图", "Thumbs")
    }

    required init?(coder: NSCoder) { fatalError() }

    private func buildUI() {
        guard let content = window?.contentView else { return }

        let topBar = NSStackView()
        topBar.orientation = .horizontal
        topBar.spacing = 6
        topBar.edgeInsets = NSEdgeInsets(top: 6, left: 10, bottom: 6, right: 10)
        topBar.translatesAutoresizingMaskIntoConstraints = false
        content.addSubview(topBar)

        let prevBtn = NSButton(title: "◀", target: self, action: #selector(prevPage))
        prevBtn.bezelStyle = .rounded
        prevBtn.toolTip = L("上一页 (← / ↑)", "Previous Page (← / ↑)")
        let nextBtn = NSButton(title: "▶", target: self, action: #selector(nextPage))
        nextBtn.bezelStyle = .rounded
        nextBtn.toolTip = L("下一页 (→ / ↓ / Space)", "Next Page (→ / ↓ / Space)")

        modeSegment.selectedSegment = 0
        modeSegment.target = self
        modeSegment.action = #selector(modeChanged)

        directionBtn.bezelStyle = .rounded
        directionBtn.font = .systemFont(ofSize: 11, weight: .medium)
        directionBtn.target = self
        directionBtn.action = #selector(toggleReadingDirection)
        updateDirectionButtonUI()

        coverToggleBtn.state = firstPageIsCover ? .on : .off
        coverToggleBtn.font = .systemFont(ofSize: 11)
        coverToggleBtn.toolTip = L("双页模式下第 1 页作为封面单独居中展示", "Show page 1 centered as a solo cover in Spread mode")
        coverToggleBtn.target = self
        coverToggleBtn.action = #selector(toggleCoverStandalone)

        shiftOffsetBtn.bezelStyle = .rounded
        shiftOffsetBtn.font = .systemFont(ofSize: 11)
        shiftOffsetBtn.toolTip = L("手动向前错开 1 页以校准双页配对", "Offset spread pairing by 1 page")
        shiftOffsetBtn.target = self
        shiftOffsetBtn.action = #selector(shiftSinglePageOffset)

        fitPopup.addItems(withTitles: [L("适应窗口", "Fit Window"), L("适应高度", "Fit Height"), L("适应宽度", "Fit Width"), L("原始 100%", "Actual 100%")])
        fitPopup.selectItem(at: 0)
        fitPopup.font = .systemFont(ofSize: 11)
        fitPopup.toolTip = L("快捷键 1 / 2 / 3 / 4；点击左右边缘也可快速翻页", "Shortcuts 1–4; click left/right edges to turn pages")
        fitPopup.target = self
        fitPopup.action = #selector(fitModeChanged)

        rotateBtn.bezelStyle = .rounded
        rotateBtn.font = .systemFont(ofSize: 12)
        rotateBtn.toolTip = L("顺时针旋转 90° (快捷键 R)", "Rotate 90° Clockwise (R)")
        rotateBtn.target = self
        rotateBtn.action = #selector(rotateClockwise)

        slideshowBtn.bezelStyle = .rounded
        slideshowBtn.font = .systemFont(ofSize: 11)
        slideshowBtn.toolTip = L("启动/暂停自动阅读 (快捷键 P；点击右侧设置图标可调模式与速度)", "Toggle Auto-Read (P; click gear icon for speed & mode)")
        slideshowBtn.target = self
        slideshowBtn.action = #selector(toggleSlideshow)

        readerSettingsBtn.bezelStyle = .rounded
        readerSettingsBtn.imagePosition = .imageOnly
        if let gearImg = NSImage(systemSymbolName: "gearshape", accessibilityDescription: L("阅读器设置", "Reader Settings")) {
            readerSettingsBtn.image = gearImg.withSymbolConfiguration(.init(pointSize: 12, weight: .medium))
        } else {
            readerSettingsBtn.title = "⚙"
            readerSettingsBtn.imagePosition = .noImage
        }
        readerSettingsBtn.toolTip = L("自动阅读与阅读器设置（与全局设置实时同步）", "Auto-read & reader settings (synced with Preferences)")
        readerSettingsBtn.target = self
        readerSettingsBtn.action = #selector(openReaderSettingsPopover(_:))

        filmstripToggleBtn.bezelStyle = .rounded
        filmstripToggleBtn.font = .systemFont(ofSize: 11)
        filmstripToggleBtn.toolTip = L("显示/隐藏底部缩略图胶片条 (快捷键 T)", "Toggle bottom thumbnail strip (T)")
        filmstripToggleBtn.target = self
        filmstripToggleBtn.action = #selector(toggleFilmstrip)

        preloadStatusLabel.font = .monospacedDigitSystemFont(ofSize: 10.5, weight: .medium)
        preloadStatusLabel.textColor = NSColor.systemGreen.withAlphaComponent(0.85)
        preloadStatusLabel.isHidden = true

        pageLabel.font = .monospacedDigitSystemFont(ofSize: 11.5, weight: .semibold)
        pageLabel.textColor = .labelColor
        pageLabel.widthAnchor.constraint(greaterThanOrEqualToConstant: 76).isActive = true
        pageLabel.alignment = .center

        pageSlider.minValue = 0
        pageSlider.maxValue = 1
        pageSlider.isContinuous = true
        pageSlider.target = self
        pageSlider.action = #selector(sliderChanged)
        pageSlider.widthAnchor.constraint(greaterThanOrEqualToConstant: 96).isActive = true

        filenameLabel.font = .systemFont(ofSize: 11)
        filenameLabel.textColor = .secondaryLabelColor
        filenameLabel.lineBreakMode = .byTruncatingMiddle
        filenameLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        for v in [prevBtn, nextBtn, modeSegment, directionBtn, coverToggleBtn, shiftOffsetBtn, fitPopup, rotateBtn, slideshowBtn, readerSettingsBtn, filmstripToggleBtn, preloadStatusLabel, pageLabel, pageSlider, filenameLabel] {
            topBar.addArrangedSubview(v)
        }

        readerConfigObserver = NotificationCenter.default.addObserver(
            forName: ThemeConfig.archiveReaderConfigDidChangeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.reloadReaderConfigFromStore()
            }
        }

        contentHost.translatesAutoresizingMaskIntoConstraints = false
        content.addSubview(contentHost)

        // 底部缩略图胶片条容器
        filmstripContainer.wantsLayer = true
        filmstripContainer.layer?.backgroundColor = NSColor(white: 0.08, alpha: 0.96).cgColor
        filmstripContainer.translatesAutoresizingMaskIntoConstraints = false
        content.addSubview(filmstripContainer)

        filmstripScroll.documentView = filmstripDocView
        filmstripScroll.hasHorizontalScroller = true
        filmstripScroll.hasVerticalScroller = false
        filmstripScroll.autohidesScrollers = true
        filmstripScroll.drawsBackground = false
        filmstripScroll.translatesAutoresizingMaskIntoConstraints = false
        filmstripContainer.addSubview(filmstripScroll)

        let fHeight = filmstripContainer.heightAnchor.constraint(equalToConstant: 0)
        filmstripHeightConstraint = fHeight

        NSLayoutConstraint.activate([
            topBar.topAnchor.constraint(equalTo: content.topAnchor),
            topBar.leadingAnchor.constraint(equalTo: content.leadingAnchor),
            topBar.trailingAnchor.constraint(equalTo: content.trailingAnchor),
            topBar.heightAnchor.constraint(equalToConstant: 42),

            contentHost.topAnchor.constraint(equalTo: topBar.bottomAnchor),
            contentHost.leadingAnchor.constraint(equalTo: content.leadingAnchor),
            contentHost.trailingAnchor.constraint(equalTo: content.trailingAnchor),
            contentHost.bottomAnchor.constraint(equalTo: filmstripContainer.topAnchor),

            filmstripContainer.leadingAnchor.constraint(equalTo: content.leadingAnchor),
            filmstripContainer.trailingAnchor.constraint(equalTo: content.trailingAnchor),
            filmstripContainer.bottomAnchor.constraint(equalTo: content.bottomAnchor),
            fHeight,

            filmstripScroll.topAnchor.constraint(equalTo: filmstripContainer.topAnchor, constant: 4),
            filmstripScroll.bottomAnchor.constraint(equalTo: filmstripContainer.bottomAnchor, constant: -4),
            filmstripScroll.leadingAnchor.constraint(equalTo: filmstripContainer.leadingAnchor, constant: 8),
            filmstripScroll.trailingAnchor.constraint(equalTo: filmstripContainer.trailingAnchor, constant: -8)
        ])

        // 1. 单页 / 双页 GPU 零闪烁主画布
        let clipView = PrismCenteredClipView()
        clipView.drawsBackground = false
        readerScroll.contentView = clipView
        readerScroll.hasVerticalScroller = true
        readerScroll.hasHorizontalScroller = true
        readerScroll.autohidesScrollers = true
        readerScroll.drawsBackground = false
        readerScroll.allowsMagnification = true
        readerScroll.minMagnification = 0.5
        readerScroll.maxMagnification = 5.0
        readerScroll.magnification = 1.0
        readerScroll.translatesAutoresizingMaskIntoConstraints = false
        readerScroll.onHorizontalSwipe = { [weak self] direction in
            self?.handleTrackpadSwipe(direction: direction)
        }
        readerScroll.onEdgeClick = { [weak self] side in
            self?.handleEdgeClick(side: side)
        }

        singleLayerView.isHidden = false
        leftLayerView.isHidden = true
        rightLayerView.isHidden = true
        canvasContainer.addSubview(singleLayerView)
        canvasContainer.addSubview(leftLayerView)
        canvasContainer.addSubview(rightLayerView)
        readerScroll.documentView = canvasContainer

        contentHost.addSubview(readerScroll)
        NSLayoutConstraint.activate([
            readerScroll.topAnchor.constraint(equalTo: contentHost.topAnchor),
            readerScroll.bottomAnchor.constraint(equalTo: contentHost.bottomAnchor),
            readerScroll.leadingAnchor.constraint(equalTo: contentHost.leadingAnchor),
            readerScroll.trailingAnchor.constraint(equalTo: contentHost.trailingAnchor)
        ])

        // 2. 视频播放器层
        playerView.controlsStyle = .floating
        playerView.showsFrameSteppingButtons = true
        playerView.isHidden = true
        playerView.translatesAutoresizingMaskIntoConstraints = false
        contentHost.addSubview(playerView)
        NSLayoutConstraint.activate([
            playerView.topAnchor.constraint(equalTo: contentHost.topAnchor),
            playerView.bottomAnchor.constraint(equalTo: contentHost.bottomAnchor),
            playerView.leadingAnchor.constraint(equalTo: contentHost.leadingAnchor),
            playerView.trailingAnchor.constraint(equalTo: contentHost.trailingAnchor)
        ])

        // 3. 连续滚动层（翻转坐标系 + GPU 图层页）
        continuousDocView.wantsLayer = true
        continuousScroll.documentView = continuousDocView
        continuousScroll.hasVerticalScroller = true
        continuousScroll.hasHorizontalScroller = true
        continuousScroll.autohidesScrollers = true
        continuousScroll.drawsBackground = false
        continuousScroll.allowsMagnification = true
        continuousScroll.minMagnification = 0.5
        continuousScroll.maxMagnification = 4.0
        continuousScroll.isHidden = true
        continuousScroll.translatesAutoresizingMaskIntoConstraints = false
        continuousScroll.onEdgeClick = { [weak self] side in
            self?.handleEdgeClick(side: side)
        }
        continuousScroll.contentView.postsBoundsChangedNotifications = true
        continuousBoundsObserver = NotificationCenter.default.addObserver(
            forName: NSView.boundsDidChangeNotification,
            object: continuousScroll.contentView,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.syncCurrentPageFromContinuousScroll()
            }
        }
        contentHost.addSubview(continuousScroll)

        NSLayoutConstraint.activate([
            continuousScroll.topAnchor.constraint(equalTo: contentHost.topAnchor),
            continuousScroll.bottomAnchor.constraint(equalTo: contentHost.bottomAnchor),
            continuousScroll.leadingAnchor.constraint(equalTo: contentHost.leadingAnchor),
            continuousScroll.trailingAnchor.constraint(equalTo: contentHost.trailingAnchor)
        ])

        updateToolbarVisibilityForMode()
    }

    private func updateDirectionButtonUI() {
        let isChinese = LocalizationManager.shared.currentLanguageCode().lowercased().hasPrefix("zh")
        if isChinese {
            directionBtn.title = rightToLeft ? L("右→左", "R→L") : L("左→右", "L→R")
        } else {
            directionBtn.title = rightToLeft ? "R→L" : "L→R"
        }
        directionBtn.toolTip = rightToLeft
            ? L("当前翻页/滚动方向：从右到左（←/点击左侧=下一页，→/点击右侧=上一页）", "Direction: Right-to-Left (← / left edge = Next, → / right edge = Prev)")
            : L("当前翻页/滚动方向：从左到右（→/点击右侧=下一页，←/点击左侧=上一页）", "Direction: Left-to-Right (→ / right edge = Next, ← / left edge = Prev)")
    }

    private func updateToolbarVisibilityForMode() {
        let isDual = (readingMode == .dualPage)
        let isContinuous = (readingMode == .verticalContinuous || readingMode == .horizontalContinuous)
        coverToggleBtn.isHidden = !isDual
        shiftOffsetBtn.isHidden = !isDual
        fitPopup.isHidden = isContinuous
        rotateBtn.isHidden = isContinuous
    }

    nonisolated private static func listMediaEntries(for source: ReaderSourceKind, pdfSession: PDFSessionBox?) -> (entries: [ArchiveEntry], pdfLocked: Bool) {
        switch source {
        case .archive(let url):
            return (ArchiveService.listMediaEntries(archiveURL: url), false)
        case .pdf:
            guard let pdfSession else { return ([], false) }
            let status = pdfSession.probe()
            guard status.opened else { return ([], false) }
            if status.isLocked { return ([], true) }
            guard status.pageCount > 0 else { return ([], false) }
            let pages = (0..<status.pageCount).map { idx in
                let name = String(format: "page_%05d.png", idx + 1)
                return ArchiveEntry(path: name, name: name, isDirectory: false, size: 0, modificationDate: nil)
            }
            return (pages, false)
        case .folder(let dir, let includeSubfolders):
            return (ArchiveService.listFolderMediaEntries(folderURL: dir, includeSubfolders: includeSubfolders), false)
        }
    }

    nonisolated private static func parsePDFPageIndex(from innerPath: String) -> Int? {
        let stem = ((innerPath as NSString).lastPathComponent as NSString).deletingPathExtension
        guard stem.hasPrefix("page_"), let oneBased = Int(stem.dropFirst(5)), oneBased >= 1 else { return nil }
        return oneBased - 1
    }

    nonisolated private static func resolveEntryFileURL(
        source: ReaderSourceKind,
        innerPath: String,
        cacheRoot: URL,
        pdfSession: PDFSessionBox? = nil,
        cancelToken: ToolLocator.ProcessCancelToken? = nil
    ) -> URL? {
        switch source {
        case .archive(let url):
            return ArchiveService.extractEntryForReader(archiveURL: url, innerPath: innerPath, cacheRoot: cacheRoot, cancelToken: cancelToken)
        case .folder(let dir, _):
            guard let resolved = ArchiveService.validatedContainedURL(base: dir, relativePath: innerPath),
                  FileManager.default.fileExists(atPath: resolved.path),
                  !CloudGuard.isDatalessOrSymlinkTargetDataless(resolved) else { return nil }
            return resolved
        case .pdf:
            guard let targetURL = ArchiveService.validatedContainedURL(base: cacheRoot, relativePath: innerPath) else { return nil }
            if FileManager.default.fileExists(atPath: targetURL.path) {
                return targetURL
            }
            guard let pageIndex = parsePDFPageIndex(from: innerPath),
                  let pdfSession else { return nil }
            try? FileManager.default.createDirectory(at: targetURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            let tmpURL = targetURL.deletingLastPathComponent().appendingPathComponent(".tmp_\(UUID().uuidString).png")
            guard pdfSession.exportPageAsPNG(at: pageIndex, to: tmpURL, maxPixel: 2400) else {
                try? FileManager.default.removeItem(at: tmpURL)
                return nil
            }
            if FileManager.default.fileExists(atPath: targetURL.path) {
                try? FileManager.default.removeItem(at: tmpURL)
            } else {
                try? FileManager.default.moveItem(at: tmpURL, to: targetURL)
            }
            return FileManager.default.fileExists(atPath: targetURL.path) ? targetURL : nil
        }
    }

    private func promptPDFPassword(retryFailed: Bool) {
        guard let pdfSession, let win = window else {
            self.pageLabel.stringValue = "0 / 0"
            self.filenameLabel.stringValue = L("此 PDF 已加密，需要密码才能打开", "This PDF is password-protected")
            return
        }
        let alert = NSAlert()
        alert.messageText = retryFailed
            ? L("密码不正确，请重试", "Incorrect Password — Please Try Again")
            : L("解锁加密 PDF 文档", "Unlock Encrypted PDF")
        alert.informativeText = L("请输入「\(archiveURL.lastPathComponent)」的打开密码。", "Enter the password to open \"\(archiveURL.lastPathComponent)\".")
        let pwField = NSSecureTextField(frame: NSRect(x: 0, y: 0, width: 260, height: 24))
        pwField.placeholderString = L("文档密码", "Document password")
        alert.accessoryView = pwField
        alert.addButton(withTitle: L("解锁", "Unlock"))
        alert.addButton(withTitle: L("取消", "Cancel"))
        alert.beginSheetModal(for: win) { [weak self] resp in
            guard let self else { return }
            guard resp == .alertFirstButtonReturn else {
                self.pageLabel.stringValue = "0 / 0"
                self.filenameLabel.stringValue = L("已取消解锁加密 PDF", "Encrypted PDF unlock cancelled")
                return
            }
            let password = pwField.stringValue
            Task { @MainActor [weak self] in
                let result = await Task.detached(priority: .userInitiated) {
                    pdfSession.unlock(password: password)
                }.value
                guard let self else { return }
                if result.unlocked {
                    self.loadArchiveIndex()
                } else {
                    self.promptPDFPassword(retryFailed: true)
                }
            }
        }
    }

    private func loadArchiveIndex() {
        let url = archiveURL
        let source = sourceKind
        let pdfBox = pdfSession
        let targetInner = initialInnerPath
        Task { @MainActor [weak self] in
            let loaded = await Task.detached(priority: .userInitiated) {
                Self.listMediaEntries(for: source, pdfSession: pdfBox)
            }.value
            guard let self else { return }
            if loaded.pdfLocked {
                self.pageLabel.stringValue = "0 / 0"
                self.filenameLabel.stringValue = L("此 PDF 已加密，正在等待输入密码…", "This PDF is encrypted; awaiting password…")
                self.promptPDFPassword(retryFailed: false)
                return
            }
            let media = loaded.entries
            self.entries = media
            self.totalImageEntryCount = media.filter {
                !ArchiveService.readerVideoExtensions.contains(($0.name as NSString).pathExtension.lowercased())
            }.count

            if media.isEmpty {
                self.pageLabel.stringValue = "0 / 0"
                switch source {
                case .pdf:
                    self.filenameLabel.stringValue = L("无法读取此 PDF 文档，或文档为空/已损坏", "Unable to read this PDF document, or it is empty/corrupted")
                case .folder:
                    self.filenameLabel.stringValue = L("此文件夹内未找到可读图片/动图/视频", "No readable images/videos found in this folder")
                case .archive:
                    self.filenameLabel.stringValue = L("此压缩包内未找到可读图片/动图/视频，或压缩包已加密", "No readable images/videos found in this archive, or archive is encrypted")
                }
            } else {
                self.pageSlider.minValue = 0
                self.pageSlider.maxValue = Double(max(0, media.count - 1))
                let savedPageBeforeOpen: Int?
                if targetInner == nil && self.readerConfig.archiveRememberLastPage {
                    savedPageBeforeOpen = ArchiveReadingProgressStore.shared.savedPageIndex(for: url, enabled: true)
                } else {
                    savedPageBeforeOpen = nil
                }
                if let targetInner, let foundIdx = media.firstIndex(where: { $0.path == targetInner }) {
                    self.currentIndex = foundIdx
                } else {
                    self.currentIndex = 0
                }
                self.rebuildFilmstrip()
                self.renderCurrentPage()
                self.hasRecordedInitialProgress = true
                self.startTwoPhasePreload(centeredAt: self.currentIndex)
                if let saved = savedPageBeforeOpen, saved > 0, saved < media.count, saved != self.currentIndex {
                    self.showLastReadMarker(atPage: saved)
                }
            }
        }
    }

    /// 滑动窗口预载缓存写入 + 基于字节预算与距离的自动淘汰，防止长漫画/大图集 OOM
    private func storePreloadedCGImage(_ cg: CGImage, at idx: Int) {
        if let oldBytes = preloadedCGImageBytes[idx] {
            preloadedTotalBytes = max(0, preloadedTotalBytes - oldBytes)
        }
        let bytes = max(1, cg.bytesPerRow * cg.height)
        preloadedCGImages[idx] = cg
        preloadedCGImageBytes[idx] = bytes
        preloadedTotalBytes += bytes
        evictPreloadedCacheIfNeeded(keepingCenter: currentIndex)
    }

    private func evictPreloadedCacheIfNeeded(keepingCenter center: Int) {
        let budgetMB = max(128, min(512, ThemeConfig.load().memorySoftLimitMB / 3))
        let maxBytes = budgetMB * 1024 * 1024
        let maxPages = 36
        if preloadedCGImages.count > maxPages || preloadedTotalBytes > maxBytes {
            let sortedKeys = preloadedCGImages.keys.sorted { a, b in
                abs(a - center) > abs(b - center)
            }
            for key in sortedKeys {
                guard preloadedCGImages.count > maxPages || preloadedTotalBytes > maxBytes else { break }
                if key >= center - 4 && key <= center + 8 { continue }
                preloadedCGImages.removeValue(forKey: key)
                if let pv = continuousPageViews[key] {
                    pv.setCGImage(nil)
                }
                if let removedBytes = preloadedCGImageBytes.removeValue(forKey: key) {
                    preloadedTotalBytes = max(0, preloadedTotalBytes - removedBytes)
                }
            }
        }
        if preloadedThumbnails.count > 180 {
            let thumbKeys = preloadedThumbnails.keys.sorted { abs($0 - center) > abs($1 - center) }
            for key in thumbKeys where preloadedThumbnails.count > 140 {
                if abs(key - center) <= 60 { continue }
                preloadedThumbnails.removeValue(forKey: key)
            }
        }
    }

    /// 两阶段预加载：阶段一立即预解码当前页 [-6, +18] 邻页；阶段二独立后台任务全量解包（不受翻页取消干扰）并批量补齐跨页宽高比与窗口缩略图
    private func startTwoPhasePreload(centeredAt startIndex: Int) {
        preloadTask?.cancel()
        let archive = archiveURL
        let root = cacheRoot
        let snapshot = entries
        let cancelToken = preloadCancelToken
        guard !snapshot.isEmpty else { return }

        var windowIndices: [Int] = []
        windowIndices.reserveCapacity(25)
        windowIndices.append(startIndex)
        for offset in 1...18 {
            if startIndex + offset < snapshot.count { windowIndices.append(startIndex + offset) }
            if offset <= 6, startIndex - offset >= 0 { windowIndices.append(startIndex - offset) }
        }

        let source = sourceKind
        let pdfBox = pdfSession
        preloadTask = Task.detached(priority: .userInitiated) { [weak self] in
            for idx in windowIndices {
                if Task.isCancelled || cancelToken.isCancelled { return }
                await self?.preloadSingleIndex(idx, entry: snapshot[idx], source: source, root: root, pdfSession: pdfBox, cancelToken: cancelToken)
            }
        }

        // 独立管理全量解包任务，快速翻页取消 preloadTask 时不再误杀全量解包；文件夹与 PDF 免全量解包直通缩略图扫描
        if !sessionExtractStarted {
            sessionExtractStarted = true
            switch source {
            case .folder, .pdf:
                startFullThumbnailAndMetadataSweep(centeredAt: currentIndex)
            case .archive:
                sessionExtractTask = Task.detached(priority: .utility) { [weak self] in
                    let ok = ArchiveService.extractAllForSession(archiveURL: archive, to: root, cancelToken: cancelToken)
                    if Task.isCancelled || cancelToken.isCancelled { return }
                    await MainActor.run { [weak self] in
                        guard let self else { return }
                        if ok {
                            self.startFullThumbnailAndMetadataSweep(centeredAt: self.currentIndex)
                        } else {
                            self.sessionExtractStarted = false
                        }
                    }
                }
            }
        } else if abs(startIndex - (lastThumbSweepCenter ?? startIndex)) > 45 {
            switch source {
            case .folder, .pdf:
                startFullThumbnailAndMetadataSweep(centeredAt: startIndex)
            case .archive:
                if sessionExtractTask == nil || fullThumbSweepTask != nil {
                    startFullThumbnailAndMetadataSweep(centeredAt: startIndex)
                }
            }
        }
    }

    /// 全量解包完成后低优先级批量探测所有页面横屏跨页标记（每 24 页合批回主线程），并对当前页 ±60 窗口解码 160px 缩略图
    private func startFullThumbnailAndMetadataSweep(centeredAt center: Int) {
        fullThumbSweepTask?.cancel()
        lastThumbSweepCenter = center
        let snapshot = entries
        let root = cacheRoot
        let pdfBox = pdfSession
        let existingWide = Set(preloadedWideFlags.keys)
        let existingThumbs = Set(preloadedThumbnails.keys)
        let cancelToken = preloadCancelToken
        guard !snapshot.isEmpty else { return }

        fullThumbSweepTask = Task.detached(priority: .utility) { [weak self] in
            var pendingWide: [(Int, Bool)] = []
            var pendingThumbs: [(Int, CGImage)] = []
            pendingWide.reserveCapacity(24)
            pendingThumbs.reserveCapacity(24)

            func flushBatch() async {
                guard !pendingWide.isEmpty || !pendingThumbs.isEmpty else { return }
                let wideBatch = pendingWide
                let thumbBatch = pendingThumbs
                pendingWide.removeAll(keepingCapacity: true)
                pendingThumbs.removeAll(keepingCapacity: true)
                await MainActor.run { [weak self] in
                    guard let self else { return }
                    for (i, w) in wideBatch {
                        if self.preloadedWideFlags[i] == nil {
                            self.preloadedWideFlags[i] = w
                        }
                    }
                    for (i, t) in thumbBatch {
                        self.preloadedThumbnails[i] = t
                        self.filmstripButtons[i]?.setThumbnail(t)
                    }
                    self.evictPreloadedCacheIfNeeded(keepingCenter: self.currentIndex)
                    self.updatePreloadStatusBadge()
                }
            }

            for idx in 0..<snapshot.count {
                if Task.isCancelled || cancelToken.isCancelled { return }
                let entry = snapshot[idx]
                let ext = (entry.name as NSString).pathExtension.lowercased()
                if ArchiveService.readerVideoExtensions.contains(ext) { continue }
                let needWide = !existingWide.contains(idx)
                let needThumb = abs(idx - center) <= 60 && !existingThumbs.contains(idx)
                guard needWide || needThumb else { continue }

                if let pdfBox {
                    if needWide {
                        pendingWide.append((idx, pdfBox.isWidePage(at: idx)))
                    }
                    if needThumb, let thumb = pdfBox.renderPage(at: idx, maxPixel: 160) {
                        pendingThumbs.append((idx, thumb))
                    }
                } else {
                    guard let fileURL = ArchiveService.validatedContainedURL(base: root, relativePath: entry.path) else { continue }
                    guard FileManager.default.fileExists(atPath: fileURL.path) else { continue }
                    if needWide {
                        pendingWide.append((idx, Self.probeIsWideSpreadOnDisk(url: fileURL)))
                    }
                    if needThumb, let thumb = Self.decodeEagerCGImage(url: fileURL, maxPixel: 160) {
                        pendingThumbs.append((idx, thumb))
                    }
                }
                if pendingWide.count >= 24 || pendingThumbs.count >= 24 {
                    await flushBatch()
                }
            }
            if !Task.isCancelled && !cancelToken.isCancelled {
                await flushBatch()
            }
        }
    }

    /// 零像素解码极速探测磁盘图片是否为横屏跨页 (width / height > 1.15)
    nonisolated private static func probeIsWideSpreadOnDisk(url: URL) -> Bool {
        guard let src = CGImageSourceCreateWithURL(url as CFURL, nil),
              let props = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any] else {
            return false
        }
        let rawW = (props[kCGImagePropertyPixelWidth] as? Double) ?? 0
        let rawH = (props[kCGImagePropertyPixelHeight] as? Double) ?? 0
        guard rawW > 0, rawH > 0 else { return false }
        let orient = (props[kCGImagePropertyOrientation] as? Int) ?? 1
        let swapped = (orient >= 5 && orient <= 8)
        let w = swapped ? rawH : rawW
        let h = swapped ? rawW : rawH
        return (w / h) > 1.15
    }

    nonisolated private func preloadSingleIndex(
        _ idx: Int,
        entry: ArchiveEntry,
        source: ReaderSourceKind,
        root: URL,
        pdfSession: PDFSessionBox?,
        cancelToken: ToolLocator.ProcessCancelToken
    ) async {
        let ext = (entry.name as NSString).pathExtension.lowercased()
        if ArchiveService.readerVideoExtensions.contains(ext) { return }

        let alreadyLoaded: Bool = await MainActor.run { [weak self] in
            self?.preloadedCGImages[idx] != nil
        }
        if alreadyLoaded { return }

        let cg: CGImage?
        let thumb: CGImage?
        let isAnimated: Bool

        if let pdfSession {
            if Task.isCancelled || cancelToken.isCancelled { return }
            cg = pdfSession.renderPage(at: idx, maxPixel: 2400)
            if Task.isCancelled || cancelToken.isCancelled { return }
            thumb = pdfSession.renderPage(at: idx, maxPixel: 160)
            isAnimated = false
        } else {
            let extracted = Self.resolveEntryFileURL(
                source: source,
                innerPath: entry.path,
                cacheRoot: root,
                pdfSession: nil,
                cancelToken: cancelToken
            )
            if Task.isCancelled || cancelToken.isCancelled { return }
            guard let extracted else { return }

            let src = CGImageSourceCreateWithURL(extracted as CFURL, nil)
            let frameCount = src.map { CGImageSourceGetCount($0) } ?? 0
            isAnimated = frameCount > 1
            if isAnimated, let src {
                cg = Self.decodeStreamingCGImage(source: src, index: 0)
            } else {
                cg = Self.decodeEagerCGImage(url: extracted, maxPixel: 2400)
            }
            thumb = Self.decodeEagerCGImage(url: extracted, maxPixel: 160)
        }
        guard let cg else { return }
        let wide = Self.isWideSpreadCGImage(cg)

        await MainActor.run { [weak self] in
            guard let self else { return }
            self.storePreloadedCGImage(cg, at: idx)
            if let thumb { self.preloadedThumbnails[idx] = thumb }
            self.preloadedWideFlags[idx] = wide
            self.preloadedAnimatedFlags[idx] = isAnimated
            self.updatePreloadStatusBadge()

            if let item = self.filmstripButtons[idx], let thumb {
                item.setThumbnail(thumb)
            }
            if let pageView = self.continuousPageViews[idx], pageView.currentCGImage == nil {
                pageView.setCGImage(cg)
                if self.readingMode == .verticalContinuous || self.readingMode == .horizontalContinuous {
                    self.layoutContinuousPages(preserveScrollOrigin: true)
                }
            }
        }
    }

    private func updatePreloadStatusBadge() {
        let total = totalImageEntryCount
        guard total > 1 else {
            preloadStatusLabel.isHidden = true
            return
        }
        let thumbLoaded = max(preloadedCGImages.count, preloadedThumbnails.count)
        preloadStatusLabel.isHidden = false
        if thumbLoaded >= total {
            preloadStatusLabel.stringValue = L("✓ 全部预载 \(total) 页", "✓ Preloaded \(total) pages")
            preloadStatusLabel.textColor = NSColor.systemGreen.withAlphaComponent(0.9)
        } else {
            preloadStatusLabel.stringValue = L("已预载 \(thumbLoaded)/\(total) 页", "Preloaded \(thumbLoaded)/\(total)")
            preloadStatusLabel.textColor = .secondaryLabelColor
        }
    }

    private func stopActiveMedia() {
        animationTimer?.invalidate()
        animationTimer = nil
        animSource = nil
        animFrameCount = 0
        animFrameIndex = 0
        activeVideoCancelToken?.cancel()
        activeVideoCancelToken = nil
        if playerView.player != nil {
            playerView.player?.pause()
            playerView.player = nil
        }
    }

    private func renderCurrentPage() {
        guard !entries.isEmpty else { return }
        currentIndex = max(0, min(entries.count - 1, currentIndex))
        loadGeneration += 1
        let gen = loadGeneration

        stopActiveMedia()

        let entry = entries[currentIndex]
        pageLabel.stringValue = "\(currentIndex + 1) / \(entries.count)"
        pageSlider.doubleValue = Double(currentIndex)
        filenameLabel.stringValue = entry.path
        highlightFilmstripItem(currentIndex)
        recordReadingProgressIfNeeded()
        evictPreloadedCacheIfNeeded(keepingCenter: currentIndex)
        startTwoPhasePreload(centeredAt: currentIndex)

        switch readingMode {
        case .singlePage:
            lastRenderedSpan = 1
            if !continuousScroll.isHidden { continuousScroll.isHidden = true }
            renderSingleEntry(entry, index: currentIndex, generation: gen)
        case .dualPage:
            if !continuousScroll.isHidden { continuousScroll.isHidden = true }
            if !playerView.isHidden { playerView.isHidden = true }
            renderDualSpread(startIndex: currentIndex, generation: gen)
        case .verticalContinuous:
            lastRenderedSpan = 1
            if !readerScroll.isHidden { readerScroll.isHidden = true }
            if !playerView.isHidden { playerView.isHidden = true }
            renderContinuousMode(vertical: true)
        case .horizontalContinuous:
            lastRenderedSpan = 1
            if !readerScroll.isHidden { readerScroll.isHidden = true }
            if !playerView.isHidden { playerView.isHidden = true }
            renderContinuousMode(vertical: false)
        }
    }

    private func renderSingleEntry(_ entry: ArchiveEntry, index: Int, generation gen: Int) {
        let ext = (entry.name as NSString).pathExtension.lowercased()
        let isVideo = ArchiveService.readerVideoExtensions.contains(ext)

        // 真·零闪烁 GPU 直出快通道：单帧 CATransaction 直接替换 CALayer.contents，无重绘、无缩放重置、无滚动抖动
        if !isVideo, let cachedCG = preloadedCGImages[index], preloadedAnimatedFlags[index] != true {
            applySingleCGAtomically(cachedCG)
            return
        }

        let source = sourceKind
        let root = cacheRoot
        let transcodeRoot = videoTranscodeCacheRoot
        let pdfBox = pdfSession
        let token = ToolLocator.ProcessCancelToken()
        activeVideoCancelToken = token

        Task { @MainActor [weak self] in
            if !isVideo, let pdfBox {
                let cg = await Task.detached(priority: .userInitiated) {
                    pdfBox.renderPage(at: index, maxPixel: 2400)
                }.value
                guard let self, self.loadGeneration == gen, !token.isCancelled, let cg else { return }
                self.storePreloadedCGImage(cg, at: index)
                self.preloadedWideFlags[index] = Self.isWideSpreadCGImage(cg)
                self.preloadedAnimatedFlags[index] = false
                self.updatePreloadStatusBadge()
                self.applySingleCGAtomically(cg)
                return
            }

            let extracted = await Task.detached(priority: .userInitiated) {
                Self.resolveEntryFileURL(source: source, innerPath: entry.path, cacheRoot: root, pdfSession: pdfBox, cancelToken: token)
            }.value
            guard let self, self.loadGeneration == gen, !token.isCancelled, let extracted else { return }

            if isVideo {
                let playable = await Task.detached(priority: .userInitiated) {
                    Self.prepareVideoForReader(extracted, cacheRoot: transcodeRoot, cancelToken: token)
                }.value
                guard self.loadGeneration == gen, !token.isCancelled else { return }
                self.readerScroll.isHidden = true
                self.playerView.isHidden = false
                if let playURL = playable {
                    if playURL != extracted { self.transcodedTempURLs.insert(playURL) }
                    let item = AVPlayerItem(url: playURL)
                    item.preferredPeakBitRate = 0
                    let player = AVPlayer(playerItem: item)
                    player.preventsDisplaySleepDuringVideoPlayback = true
                    self.playerView.player = player
                    player.play()
                }
            } else {
                let decoded: (cg: CGImage?, frameCount: Int) = await Task.detached(priority: .userInitiated) {
                    let src = CGImageSourceCreateWithURL(extracted as CFURL, nil)
                    let count = src.map { CGImageSourceGetCount($0) } ?? 0
                    let cg = (count > 1 && src != nil)
                        ? Self.decodeStreamingCGImage(source: src!, index: 0)
                        : Self.decodeEagerCGImage(url: extracted, maxPixel: 2400)
                    return (cg, count)
                }.value
                guard self.loadGeneration == gen, !token.isCancelled, let cg = decoded.cg else { return }

                self.storePreloadedCGImage(cg, at: index)
                self.preloadedWideFlags[index] = Self.isWideSpreadCGImage(cg)
                self.preloadedAnimatedFlags[index] = (decoded.frameCount > 1)
                self.updatePreloadStatusBadge()

                if decoded.frameCount > 1, let src = CGImageSourceCreateWithURL(extracted as CFURL, nil) {
                    self.applySingleCGAtomically(cg)
                    self.startStreamingAnimation(source: src, count: decoded.frameCount, firstCG: cg)
                } else {
                    self.applySingleCGAtomically(cg)
                }
            }
        }
    }

    /// 原子级单页 GPU 纹理切换：在默认「适应窗口」下保持视口尺寸恒定，仅替换 CALayer.contents，0 闪烁
    private func applySingleCGAtomically(_ cg: CGImage) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)

        if !playerView.isHidden { playerView.isHidden = true }
        if readerScroll.isHidden { readerScroll.isHidden = false }
        if !leftLayerView.isHidden { leftLayerView.isHidden = true }
        if !rightLayerView.isHidden { rightLayerView.isHidden = true }
        if singleLayerView.isHidden { singleLayerView.isHidden = false }

        currentSingleCG = cg
        singleLayerView.setCGImage(cg, rotationQuarterTurns: rotationQuarterTurns)

        if abs(readerScroll.magnification - 1.0) > 0.001 {
            readerScroll.magnification = 1.0
        }

        // 适应窗口且未旋转时，仅在画布尺寸与视口不同步时调整一次，后续切页零 layout、零 scroll 重排
        if fitMode == .fitWindow {
            let viewport = readerScroll.contentView.bounds.size
            if viewport.width > 40 && viewport.height > 40 {
                let targetCanvas = NSRect(x: 0, y: 0, width: viewport.width, height: viewport.height)
                if canvasContainer.frame.size != targetCanvas.size {
                    canvasContainer.frame = targetCanvas
                }
                let insetRect = targetCanvas.insetBy(dx: 6, dy: 6)
                if singleLayerView.frame != insetRect {
                    singleLayerView.frame = insetRect
                }
            }
        } else {
            applyCanvasLayout(resetScrollTop: true)
        }

        CATransaction.commit()
    }

    nonisolated private static func isWideSpreadCGImage(_ cg: CGImage?) -> Bool {
        guard let cg, cg.height > 0 else { return false }
        return (Double(cg.width) / Double(cg.height)) > 1.15
    }

    private func renderDualSpread(startIndex: Int, generation gen: Int) {
        let soloCover = firstPageIsCover && startIndex == 0
        let hasSecond = !soloCover && (startIndex + 1 < entries.count)

        if let cg1 = preloadedCGImages[startIndex],
           (!hasSecond || preloadedCGImages[startIndex + 1] != nil) {
            let firstWide = preloadedWideFlags[startIndex] ?? false
            let secondWide = hasSecond ? (preloadedWideFlags[startIndex + 1] ?? false) : false
            let cg2 = (hasSecond && !firstWide && !secondWide) ? preloadedCGImages[startIndex + 1] : nil
            applyDualCGAtomically(startIndex: startIndex, soloCover: soloCover, cg1: cg1, cg2: cg2, firstIsWide: firstWide)
            return
        }

        let firstEntry = entries[startIndex]
        let secondEntry: ArchiveEntry? = hasSecond ? entries[startIndex + 1] : nil
        let source = sourceKind
        let root = cacheRoot
        let pdfBox = pdfSession
        let token = ToolLocator.ProcessCancelToken()
        activeVideoCancelToken = token

        Task { @MainActor [weak self] in
            let result: (cg1: CGImage?, cg2: CGImage?, firstIsWide: Bool, secondIsWide: Bool) = await Task.detached(priority: .userInitiated) {
                let cg1: CGImage?
                if let pdfBox {
                    cg1 = pdfBox.renderPage(at: startIndex, maxPixel: 2200)
                } else {
                    let url1 = Self.resolveEntryFileURL(source: source, innerPath: firstEntry.path, cacheRoot: root, pdfSession: nil, cancelToken: token)
                    if token.isCancelled { return (nil, nil, false, false) }
                    cg1 = url1.flatMap { Self.decodeEagerCGImage(url: $0, maxPixel: 2200) }
                }
                if token.isCancelled { return (nil, nil, false, false) }
                let firstWide = Self.isWideSpreadCGImage(cg1)

                var cg2: CGImage? = nil
                var secondWide = false
                if !firstWide, let secondEntry {
                    let decoded2: CGImage?
                    if let pdfBox {
                        decoded2 = pdfBox.renderPage(at: startIndex + 1, maxPixel: 2200)
                    } else {
                        let url2 = Self.resolveEntryFileURL(source: source, innerPath: secondEntry.path, cacheRoot: root, pdfSession: nil, cancelToken: token)
                        decoded2 = url2.flatMap { Self.decodeEagerCGImage(url: $0, maxPixel: 2200) }
                    }
                    if !token.isCancelled {
                        if Self.isWideSpreadCGImage(decoded2) {
                            secondWide = true
                        } else {
                            cg2 = decoded2
                        }
                    }
                }
                return (cg1, cg2, firstWide, secondWide)
            }.value
            guard let self, self.loadGeneration == gen, !token.isCancelled else { return }
            if let cg1 = result.cg1 {
                self.storePreloadedCGImage(cg1, at: startIndex)
                self.preloadedWideFlags[startIndex] = result.firstIsWide
            }
            if let cg2 = result.cg2, hasSecond {
                self.storePreloadedCGImage(cg2, at: startIndex + 1)
                self.preloadedWideFlags[startIndex + 1] = result.secondIsWide
            }
            self.updatePreloadStatusBadge()
            self.applyDualCGAtomically(startIndex: startIndex, soloCover: soloCover, cg1: result.cg1, cg2: result.cg2, firstIsWide: result.firstIsWide)
        }
    }

    private func applyDualCGAtomically(startIndex: Int, soloCover: Bool, cg1: CGImage?, cg2: CGImage?, firstIsWide: Bool) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        if readerScroll.isHidden { readerScroll.isHidden = false }
        if abs(readerScroll.magnification - 1.0) > 0.001 {
            readerScroll.magnification = 1.0
        }

        if soloCover || firstIsWide || cg2 == nil {
            lastRenderedSpan = 1
            currentSpreadIsWideSolo = firstIsWide
            currentSingleCG = cg1
            singleLayerView.setCGImage(cg1, rotationQuarterTurns: rotationQuarterTurns)
            singleLayerView.isHidden = false
            leftLayerView.isHidden = true
            rightLayerView.isHidden = true
            let tag = soloCover ? L(" (封面)", " (Cover)") : (firstIsWide ? L(" (跨页)", " (Spread)") : "")
            pageLabel.stringValue = "\(startIndex + 1) / \(entries.count)\(tag)"
            if fitMode == .fitWindow {
                let viewport = readerScroll.contentView.bounds.size
                if viewport.width > 40 && viewport.height > 40 {
                    canvasContainer.frame = NSRect(origin: .zero, size: viewport)
                    singleLayerView.frame = canvasContainer.bounds.insetBy(dx: 6, dy: 6)
                }
            } else {
                applyCanvasLayout(resetScrollTop: true)
            }
        } else {
            lastRenderedSpan = 2
            currentSpreadIsWideSolo = false
            if rightToLeft {
                rightLayerView.setCGImage(cg1, rotationQuarterTurns: 0)
                leftLayerView.setCGImage(cg2, rotationQuarterTurns: 0)
                currentRightCG = cg1
                currentLeftCG = cg2
            } else {
                leftLayerView.setCGImage(cg1, rotationQuarterTurns: 0)
                rightLayerView.setCGImage(cg2, rotationQuarterTurns: 0)
                currentLeftCG = cg1
                currentRightCG = cg2
            }
            singleLayerView.isHidden = true
            leftLayerView.isHidden = false
            rightLayerView.isHidden = false
            pageLabel.stringValue = "\(startIndex + 1)-\(startIndex + 2) / \(entries.count)"
            applyCanvasLayout(resetScrollTop: fitMode != .fitWindow)
        }
        CATransaction.commit()
    }

    // MARK: - 连续滚动模式（上下滚动 / 左右滚动）
    private func renderContinuousMode(vertical: Bool) {
        continuousScroll.isHidden = false
        continuousScroll.magnification = 1.0
        continuousScroll.mapVerticalWheelToHorizontal = !vertical
        contentHost.layoutSubtreeIfNeeded()

        for v in continuousDocView.subviews {
            v.removeFromSuperview()
        }
        continuousPageViews.removeAll()

        if vertical || !rightToLeft {
            continuousOrderedIndices = Array(0..<entries.count)
        } else {
            continuousOrderedIndices = Array((0..<entries.count).reversed())
        }

        for idx in continuousOrderedIndices {
            let pv = PrismGPULayerImageView()
            if let cg = preloadedCGImages[idx] {
                pv.setCGImage(cg)
            }
            continuousPageViews[idx] = pv
            continuousDocView.addSubview(pv)
        }

        layoutContinuousPages(preserveScrollOrigin: false)
        scrollContinuousToPage(currentIndex)
    }

    private func layoutContinuousPages(preserveScrollOrigin: Bool) {
        guard !continuousScroll.isHidden, !continuousOrderedIndices.isEmpty else { return }
        let savedOrigin = continuousScroll.contentView.bounds.origin
        let hostSize = contentHost.bounds.size
        let viewportW = max(320, hostSize.width > 40 ? hostSize.width : continuousScroll.contentView.bounds.width)
        let viewportH = max(240, hostSize.height > 40 ? hostSize.height : continuousScroll.contentView.bounds.height)
        let vertical = (readingMode == .verticalContinuous)

        CATransaction.begin()
        CATransaction.setDisableActions(true)

        if vertical {
            let padX: CGFloat = 24
            let padY: CGFloat = 12
            let gap: CGFloat = 10
            let maxW = max(320, viewportW - padX * 2)
            var sizes: [(Int, NSSize)] = []
            sizes.reserveCapacity(continuousOrderedIndices.count)
            var widest: CGFloat = 0

            for idx in continuousOrderedIndices {
                let sz: NSSize
                if let cg = continuousPageViews[idx]?.currentCGImage, cg.width > 0, cg.height > 0 {
                    let natW = CGFloat(cg.width)
                    let natH = CGFloat(cg.height)
                    let targetW = min(maxW, natW)
                    let targetH = max(1, floor(targetW * (natH / natW)))
                    sz = NSSize(width: targetW, height: targetH)
                } else {
                    let pw = min(maxW, 760)
                    let ph = floor(pw * 1.35)
                    sz = NSSize(width: pw, height: ph)
                }
                widest = max(widest, sz.width)
                sizes.append((idx, sz))
            }

            let docW = max(viewportW, widest + padX * 2)
            var y = padY
            for (idx, sz) in sizes {
                let x = floor((docW - sz.width) / 2.0)
                continuousPageViews[idx]?.frame = NSRect(x: x, y: y, width: sz.width, height: sz.height)
                y += sz.height + gap
            }
            let totalH = max(viewportH, y - gap + padY)
            continuousDocView.frame = NSRect(x: 0, y: 0, width: docW, height: totalH)
        } else {
            let padX: CGFloat = 14
            let padY: CGFloat = 14
            let gap: CGFloat = 12
            let maxH = max(240, viewportH - padY * 2)
            var sizes: [(Int, NSSize)] = []
            sizes.reserveCapacity(continuousOrderedIndices.count)
            var tallest: CGFloat = 0

            for idx in continuousOrderedIndices {
                let sz: NSSize
                if let cg = continuousPageViews[idx]?.currentCGImage, cg.width > 0, cg.height > 0 {
                    let natW = CGFloat(cg.width)
                    let natH = CGFloat(cg.height)
                    let targetH = min(maxH, natH)
                    let targetW = max(1, floor(targetH * (natW / natH)))
                    sz = NSSize(width: targetW, height: targetH)
                } else {
                    let ph = maxH
                    let pw = floor(ph * 0.72)
                    sz = NSSize(width: pw, height: ph)
                }
                tallest = max(tallest, sz.height)
                sizes.append((idx, sz))
            }

            let docH = max(viewportH, tallest + padY * 2)
            var x = padX
            for (idx, sz) in sizes {
                let y = floor((docH - sz.height) / 2.0)
                continuousPageViews[idx]?.frame = NSRect(x: x, y: y, width: sz.width, height: sz.height)
                x += sz.width + gap
            }
            let totalW = max(viewportW, x - gap + padX)
            continuousDocView.frame = NSRect(x: 0, y: 0, width: totalW, height: docH)
        }

        if preserveScrollOrigin {
            let clipSize = continuousScroll.contentView.bounds.size
            let maxX = max(0, continuousDocView.frame.width - clipSize.width)
            let maxY = max(0, continuousDocView.frame.height - clipSize.height)
            let clamped = NSPoint(x: min(max(0, savedOrigin.x), maxX), y: min(max(0, savedOrigin.y), maxY))
            isProgrammaticContinuousScroll = true
            continuousScroll.contentView.scroll(to: clamped)
            continuousScroll.reflectScrolledClipView(continuousScroll.contentView)
            isProgrammaticContinuousScroll = false
        }

        CATransaction.commit()
    }

    private func scrollContinuousToPage(_ index: Int) {
        guard let iv = continuousPageViews[index] else { return }
        let clipSize = continuousScroll.contentView.bounds.size
        let docSize = continuousDocView.frame.size
        let maxX = max(0, docSize.width - clipSize.width)
        let maxY = max(0, docSize.height - clipSize.height)

        let target: NSPoint
        if readingMode == .verticalContinuous {
            let targetY = min(max(0, iv.frame.minY - 10), maxY)
            target = NSPoint(x: 0, y: targetY)
        } else {
            let centeredX = iv.frame.midX - clipSize.width / 2.0
            let targetX = min(max(0, centeredX), maxX)
            target = NSPoint(x: targetX, y: 0)
        }

        isProgrammaticContinuousScroll = true
        continuousScroll.contentView.scroll(to: target)
        continuousScroll.reflectScrolledClipView(continuousScroll.contentView)
        isProgrammaticContinuousScroll = false
    }

    private func syncCurrentPageFromContinuousScroll() {
        guard !isProgrammaticContinuousScroll,
              !continuousScroll.isHidden,
              !entries.isEmpty,
              (readingMode == .verticalContinuous || readingMode == .horizontalContinuous) else { return }

        let visibleRect = continuousScroll.contentView.bounds
        let centerX = visibleRect.midX
        let centerY = visibleRect.midY
        var bestIdx = currentIndex
        var bestDist = CGFloat.greatestFiniteMagnitude

        for idx in continuousOrderedIndices {
            guard let frame = continuousPageViews[idx]?.frame else { continue }
            let dist = (readingMode == .verticalContinuous)
                ? abs(frame.midY - centerY)
                : abs(frame.midX - centerX)
            if dist < bestDist {
                bestDist = dist
                bestIdx = idx
            }
        }

        if bestIdx != currentIndex && bestIdx >= 0 && bestIdx < entries.count {
            currentIndex = bestIdx
            pageLabel.stringValue = "\(currentIndex + 1) / \(entries.count)"
            pageSlider.doubleValue = Double(currentIndex)
            filenameLabel.stringValue = entries[currentIndex].path
            highlightFilmstripItem(currentIndex)
            recordReadingProgressIfNeeded()
            evictPreloadedCacheIfNeeded(keepingCenter: currentIndex)
            startTwoPhasePreload(centeredAt: currentIndex)
        }
    }

    // MARK: - 底部可折叠缩略图胶片条
    private func rebuildFilmstrip() {
        for v in filmstripDocView.subviews { v.removeFromSuperview() }
        filmstripButtons.removeAll()
        guard !entries.isEmpty else { return }

        let itemW: CGFloat = 62
        let itemH: CGFloat = 70
        let gap: CGFloat = 6
        var x: CGFloat = 4
        for idx in 0..<entries.count {
            let item = PrismFilmstripItemView(pageNumber: idx + 1) { [weak self] in
                self?.jumpToPage(idx)
            }
            item.frame = NSRect(x: x, y: 2, width: itemW, height: itemH)
            if let thumb = preloadedThumbnails[idx] {
                item.setThumbnail(thumb)
            }
            filmstripButtons[idx] = item
            filmstripDocView.addSubview(item)
            x += itemW + gap
        }
        filmstripDocView.frame = NSRect(x: 0, y: 0, width: max(x, filmstripScroll.bounds.width), height: itemH + 4)
        highlightFilmstripItem(currentIndex)
    }

    private func highlightFilmstripItem(_ activeIdx: Int) {
        for (idx, item) in filmstripButtons {
            item.setSelected(idx == activeIdx)
        }
        if isFilmstripVisible, let item = filmstripButtons[activeIdx] {
            let clipW = filmstripScroll.contentView.bounds.width
            let maxX = max(0, filmstripDocView.frame.width - clipW)
            let targetX = min(max(0, item.frame.midX - clipW / 2.0), maxX)
            filmstripScroll.contentView.scroll(to: NSPoint(x: targetX, y: 0))
            filmstripScroll.reflectScrolledClipView(filmstripScroll.contentView)
        }
    }

    private func jumpToPage(_ idx: Int) {
        currentIndex = max(0, min(entries.count - 1, idx))
        if readingMode == .verticalContinuous || readingMode == .horizontalContinuous {
            pageLabel.stringValue = "\(currentIndex + 1) / \(entries.count)"
            pageSlider.doubleValue = Double(currentIndex)
            filenameLabel.stringValue = entries[currentIndex].path
            highlightFilmstripItem(currentIndex)
            scrollContinuousToPage(currentIndex)
            recordReadingProgressIfNeeded()
            evictPreloadedCacheIfNeeded(keepingCenter: currentIndex)
            startTwoPhasePreload(centeredAt: currentIndex)
        } else {
            renderCurrentPage()
        }
    }

    // MARK: - 单/双页画布排布
    private func applyCanvasLayout(resetScrollTop: Bool = false) {
        guard !readerScroll.isHidden else { return }
        let viewport = readerScroll.contentView.bounds.size
        guard viewport.width > 40, viewport.height > 40 else { return }
        let padW: CGFloat = 12
        let padH: CGFloat = 12
        let availW = max(100, viewport.width - padW)
        let availH = max(100, viewport.height - padH)

        CATransaction.begin()
        CATransaction.setDisableActions(true)

        if !singleLayerView.isHidden, let cg = currentSingleCG, cg.width > 0, cg.height > 0 {
            if fitMode == .fitWindow {
                canvasContainer.frame = NSRect(origin: .zero, size: viewport)
                singleLayerView.frame = canvasContainer.bounds.insetBy(dx: 6, dy: 6)
            } else {
                let swapped = (rotationQuarterTurns % 2 != 0)
                let natW = CGFloat(swapped ? cg.height : cg.width)
                let natH = CGFloat(swapped ? cg.width : cg.height)
                let scale: CGFloat
                switch fitMode {
                case .fitWindow: scale = min(availW / natW, availH / natH)
                case .fitHeight: scale = availH / natH
                case .fitWidth: scale = availW / natW
                case .original: scale = 1.0
                }
                let drawW = max(1, floor(natW * scale))
                let drawH = max(1, floor(natH * scale))
                canvasContainer.frame = NSRect(x: 0, y: 0, width: drawW, height: drawH)
                singleLayerView.frame = canvasContainer.bounds
            }
        } else if !leftLayerView.isHidden && !rightLayerView.isHidden,
                  let lCG = currentLeftCG, let rCG = currentRightCG,
                  lCG.height > 0, rCG.height > 0 {
            let gap: CGFloat = 4
            let refH = CGFloat(max(lCG.height, rCG.height))
            let lNormW = CGFloat(lCG.width) * (refH / CGFloat(lCG.height))
            let rNormW = CGFloat(rCG.width) * (refH / CGFloat(rCG.height))
            let totalNatW = lNormW + rNormW + gap
            let scale: CGFloat
            switch fitMode {
            case .fitWindow: scale = min(availW / totalNatW, availH / refH)
            case .fitHeight: scale = availH / refH
            case .fitWidth: scale = availW / totalNatW
            case .original: scale = 1.0
            }
            let lW = max(1, floor(lNormW * scale))
            let rW = max(1, floor(rNormW * scale))
            let drawH = max(1, floor(refH * scale))
            let totalW = lW + gap + rW
            canvasContainer.frame = NSRect(x: 0, y: 0, width: totalW, height: drawH)
            leftLayerView.frame = NSRect(x: 0, y: 0, width: lW, height: drawH)
            rightLayerView.frame = NSRect(x: lW + gap, y: 0, width: rW, height: drawH)
        }

        if resetScrollTop {
            let maxY = max(0, canvasContainer.frame.height - readerScroll.contentView.bounds.height)
            let startX: CGFloat = rightToLeft ? max(0, canvasContainer.frame.width - readerScroll.contentView.bounds.width) : 0
            readerScroll.contentView.scroll(to: NSPoint(x: startX, y: maxY))
            readerScroll.reflectScrolledClipView(readerScroll.contentView)
        }
        CATransaction.commit()
    }

    // MARK: - 动图流式解码
    private func startStreamingAnimation(source: CGImageSource, count: Int, firstCG: CGImage) {
        animSource = source
        animFrameCount = count
        animFrameIndex = 0
        singleLayerView.setCGImage(firstCG, rotationQuarterTurns: rotationQuarterTurns)
        scheduleNextAnimFrame()
    }

    private func scheduleNextAnimFrame() {
        guard let src = animSource, animFrameCount > 1 else { return }
        let delay = Self.frameDelay(source: src, index: animFrameIndex)
        animationTimer?.invalidate()
        animationTimer = Timer.scheduledTimer(withTimeInterval: delay, repeats: false) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, let src = self.animSource, self.animFrameCount > 1 else { return }
                self.animFrameIndex = (self.animFrameIndex + 1) % self.animFrameCount
                if let cg = Self.decodeStreamingCGImage(source: src, index: self.animFrameIndex) {
                    self.singleLayerView.setCGImage(cg, rotationQuarterTurns: self.rotationQuarterTurns)
                }
                self.scheduleNextAnimFrame()
            }
        }
    }

    nonisolated private static func decodeStreamingCGImage(source: CGImageSource, index: Int) -> CGImage? {
        autoreleasepool {
            let opts: [CFString: Any] = [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceThumbnailMaxPixelSize: 1600,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceShouldCache: true,
                kCGImageSourceShouldCacheImmediately: true
            ]
            return CGImageSourceCreateThumbnailAtIndex(source, index, opts as CFDictionary)
        }
    }

    /// 后台强制解压位图，避免主线程绘制瞬间才解压引起的掉帧/闪烁
    nonisolated private static func decodeEagerCGImage(url: URL, maxPixel: Int) -> CGImage? {
        autoreleasepool {
            guard let src = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }
            let opts: [CFString: Any] = [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceThumbnailMaxPixelSize: maxPixel,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceShouldCache: true,
                kCGImageSourceShouldCacheImmediately: true
            ]
            return CGImageSourceCreateThumbnailAtIndex(src, 0, opts as CFDictionary)
        }
    }

    nonisolated private static func frameDelay(source: CGImageSource, index: Int) -> TimeInterval {
        guard let props = CGImageSourceCopyPropertiesAtIndex(source, index, nil) as? [CFString: Any] else {
            return 0.08
        }
        if let gif = props[kCGImagePropertyGIFDictionary] as? [CFString: Any] {
            let d = (gif[kCGImagePropertyGIFUnclampedDelayTime] as? Double) ?? (gif[kCGImagePropertyGIFDelayTime] as? Double) ?? 0.08
            return max(0.03, d)
        }
        if let webp = props[kCGImagePropertyWebPDictionary] as? [CFString: Any] {
            let d = (webp[kCGImagePropertyWebPUnclampedDelayTime] as? Double) ?? (webp[kCGImagePropertyWebPDelayTime] as? Double) ?? 0.08
            return max(0.03, d)
        }
        return 0.08
    }

    nonisolated private static func prepareVideoForReader(_ extracted: URL, cacheRoot: URL, cancelToken: ToolLocator.ProcessCancelToken) -> URL? {
        let ext = extracted.pathExtension.lowercased()
        if ["mp4", "mov", "m4v"].contains(ext) { return extracted }
        guard let ffmpeg = ToolLocator.ffmpegPath else { return nil }
        // Hash relative path inside cacheRoot so same-named videos in different subfolders never collide
        let rootPath = cacheRoot.standardizedFileURL.path
        let extPath = extracted.standardizedFileURL.path
        let relKey = extPath.hasPrefix(rootPath + "/") ? String(extPath.dropFirst(rootPath.count + 1)) : extPath
        let digest = SHA256.hash(data: Data(relKey.utf8)).prefix(8).map { String(format: "%02x", $0) }.joined()
        let mp4 = cacheRoot.appendingPathComponent("prism_vid_\(digest).mp4")
        let tmpMP4 = cacheRoot.appendingPathComponent("prism_vid_\(digest).\(UUID().uuidString).tmp.mp4")
        if FileManager.default.fileExists(atPath: mp4.path) { return mp4 }
        try? FileManager.default.createDirectory(at: cacheRoot, withIntermediateDirectories: true)
        try? FileManager.default.removeItem(at: tmpMP4)
        let res = ToolLocator.run(
            executable: ffmpeg,
            arguments: ["-nostdin", "-n", "-protocol_whitelist", "file", "-enable_drefs", "0", "-i", extracted.path, "-map", "0:v:0", "-map", "0:a:0?", "-sn", "-dn", "-c:v", "hevc_videotoolbox", "-q:v", "68", "-tag:v", "hvc1", "-c:a", "aac", "-movflags", "+faststart", tmpMP4.path],
            timeoutSeconds: 20.0,
            cancelToken: cancelToken
        )
        if cancelToken.isCancelled || !res.succeeded || !FileManager.default.fileExists(atPath: tmpMP4.path) {
            try? FileManager.default.removeItem(at: tmpMP4)
            return nil
        }
        if !FileManager.default.fileExists(atPath: mp4.path) {
            try? FileManager.default.moveItem(at: tmpMP4, to: mp4)
        } else {
            try? FileManager.default.removeItem(at: tmpMP4)
        }
        return FileManager.default.fileExists(atPath: mp4.path) ? mp4 : nil
    }

    // MARK: - 交互、翻页、旋转、幻灯片与导出
    private func handleTrackpadSwipe(direction: Int) {
        let forward = rightToLeft ? (direction < 0) : (direction > 0)
        if forward { nextPage() } else { prevPage() }
    }

    private func handleEdgeClick(side: Int) {
        if side < 0 {
            if rightToLeft { nextPage() } else { prevPage() }
        } else {
            if rightToLeft { prevPage() } else { nextPage() }
        }
    }

    /// 纯函数按与 nextPage() 完全一致的前向分页规则从 0 推演双页跨页序列，保证前进/后退 100% 对称
    public nonisolated static func previousDualSpreadStart(
        from currentIndex: Int,
        firstPageIsCover: Bool,
        isSoloPage: (Int) -> Bool
    ) -> Int {
        ArchiveSpreadLayout.previousDualSpreadStart(
            from: currentIndex,
            firstPageIsCover: firstPageIsCover,
            isSoloPage: isSoloPage
        )
    }

    private func isSoloDualEntry(at idx: Int) -> Bool {
        guard idx >= 0, idx < entries.count else { return false }
        if firstPageIsCover && idx == 0 { return true }
        let entry = entries[idx]
        let ext = (entry.name as NSString).pathExtension.lowercased()
        if ArchiveService.readerVideoExtensions.contains(ext) { return true }
        if let cachedWide = preloadedWideFlags[idx] { return cachedWide }
        if let pdfSession {
            let wide = pdfSession.isWidePage(at: idx)
            preloadedWideFlags[idx] = wide
            return wide
        }
        guard let diskURL = ArchiveService.validatedContainedURL(base: cacheRoot, relativePath: entry.path) else { return false }
        if FileManager.default.fileExists(atPath: diskURL.path) {
            let wide = Self.probeIsWideSpreadOnDisk(url: diskURL)
            preloadedWideFlags[idx] = wide
            return wide
        }
        return false
    }

    @objc private func prevPage() {
        guard !entries.isEmpty else { return }
        if readingMode == .verticalContinuous || readingMode == .horizontalContinuous {
            currentIndex = max(0, currentIndex - 1)
            pageLabel.stringValue = "\(currentIndex + 1) / \(entries.count)"
            pageSlider.doubleValue = Double(currentIndex)
            filenameLabel.stringValue = entries[currentIndex].path
            highlightFilmstripItem(currentIndex)
            scrollContinuousToPage(currentIndex)
            startTwoPhasePreload(centeredAt: currentIndex)
            return
        }
        if readingMode == .dualPage {
            currentIndex = Self.previousDualSpreadStart(
                from: currentIndex,
                firstPageIsCover: firstPageIsCover,
                isSoloPage: { [self] idx in self.isSoloDualEntry(at: idx) }
            )
        } else {
            currentIndex = max(0, currentIndex - 1)
        }
        renderCurrentPage()
    }

    @objc private func nextPage() {
        guard !entries.isEmpty else { return }
        if readingMode == .verticalContinuous || readingMode == .horizontalContinuous {
            currentIndex = min(entries.count - 1, currentIndex + 1)
            pageLabel.stringValue = "\(currentIndex + 1) / \(entries.count)"
            pageSlider.doubleValue = Double(currentIndex)
            filenameLabel.stringValue = entries[currentIndex].path
            highlightFilmstripItem(currentIndex)
            scrollContinuousToPage(currentIndex)
            startTwoPhasePreload(centeredAt: currentIndex)
            return
        }
        let step = (readingMode == .dualPage) ? max(1, lastRenderedSpan) : 1
        currentIndex = min(entries.count - 1, currentIndex + step)
        renderCurrentPage()
    }

    @objc private func modeChanged() {
        readingMode = ReadingMode(rawValue: modeSegment.selectedSegment) ?? .singlePage
        updateToolbarVisibilityForMode()
        renderCurrentPage()
    }

    @objc private func toggleReadingDirection() {
        rightToLeft.toggle()
        let rtl = rightToLeft
        readerConfig = ThemeConfig.update {
            $0.archiveRightToLeft = rtl
        }
        NotificationCenter.default.post(name: ThemeConfig.archiveReaderConfigDidChangeNotification, object: nil)
        updateDirectionButtonUI()
        renderCurrentPage()
    }

    @objc private func toggleCoverStandalone() {
        firstPageIsCover = (coverToggleBtn.state == .on)
        renderCurrentPage()
    }

    @objc private func shiftSinglePageOffset() {
        guard !entries.isEmpty else { return }
        currentIndex = min(entries.count - 1, currentIndex + 1)
        renderCurrentPage()
    }

    @objc private func fitModeChanged() {
        fitMode = FitMode(rawValue: fitPopup.indexOfSelectedItem) ?? .fitWindow
        readerScroll.magnification = 1.0
        applyCanvasLayout(resetScrollTop: true)
    }

    @objc private func rotateClockwise() {
        rotationQuarterTurns = (rotationQuarterTurns + 1) % 4
        if let cg = currentSingleCG {
            singleLayerView.setCGImage(cg, rotationQuarterTurns: rotationQuarterTurns)
            applyCanvasLayout(resetScrollTop: false)
        }
    }

    @objc private func openReaderSettingsPopover(_ sender: NSButton) {
        if let pop = readerSettingsPopover, pop.isShown {
            pop.performClose(sender)
            return
        }
        readerConfig = ThemeConfig.load()
        let vc = ArchiveReaderSettingsPopoverController(config: readerConfig) { [weak self] updated, didDisableRemember in
            guard let self else { return }
            self.readerConfig = ThemeConfig.update { cfg in
                cfg.archiveAutoReadMode = updated.archiveAutoReadMode
                cfg.archivePageTransitionMode = updated.archivePageTransitionMode
                cfg.archiveAutoScrollSpeed = updated.archiveAutoScrollSpeed
                cfg.archiveAutoIntervalSeconds = updated.archiveAutoIntervalSeconds
                cfg.archiveAutoPulseStepPercent = updated.archiveAutoPulseStepPercent
                cfg.archiveRememberLastPage = updated.archiveRememberLastPage
                cfg.archiveDoubleClickToZoom = updated.archiveDoubleClickToZoom
            }
            self.readerScroll.doubleClickToZoomEnabled = self.readerConfig.archiveDoubleClickToZoom
            self.continuousScroll.doubleClickToZoomEnabled = self.readerConfig.archiveDoubleClickToZoom
            if didDisableRemember {
                ArchiveReadingProgressStore.shared.clearAll()
                self.dismissLastReadMarker(animated: false)
            }
            NotificationCenter.default.post(name: ThemeConfig.archiveReaderConfigDidChangeNotification, object: nil)
            if self.isSlideshowRunning {
                self.startAutoReadTimer()
            }
        }
        let pop = NSPopover()
        pop.behavior = .transient
        pop.animates = true
        pop.appearance = NSAppearance(named: .darkAqua)
        pop.contentViewController = vc
        readerSettingsPopover = pop
        pop.show(relativeTo: sender.bounds, of: sender, preferredEdge: .maxY)
    }

    private func reloadReaderConfigFromStore() {
        let fresh = ThemeConfig.load()
        let wasRemember = readerConfig.archiveRememberLastPage
        let oldRTL = rightToLeft
        readerConfig = fresh
        rightToLeft = fresh.archiveRightToLeft
        readerScroll.doubleClickToZoomEnabled = fresh.archiveDoubleClickToZoom
        continuousScroll.doubleClickToZoomEnabled = fresh.archiveDoubleClickToZoom
        if wasRemember && !fresh.archiveRememberLastPage {
            dismissLastReadMarker(animated: false)
        }
        updateDirectionButtonUI()
        if oldRTL != rightToLeft && !entries.isEmpty {
            renderCurrentPage()
        }
        if isSlideshowRunning {
            startAutoReadTimer()
        }
    }

    @objc private func toggleSlideshow() {
        isSlideshowRunning.toggle()
        if isSlideshowRunning {
            readerConfig = ThemeConfig.load()
            slideshowBtn.title = L("⏸ 暂停", "⏸ Pause")
            autoScrollDwellAccum = 0
            currentPageHadVerticalScroll = false
            startAutoReadTimer()
        } else {
            stopAutoRead()
        }
    }

    private func stopAutoRead() {
        isSlideshowRunning = false
        slideshowTimer?.invalidate()
        slideshowTimer = nil
        autoScrollDwellAccum = 0
        currentPageHadVerticalScroll = false
        slideshowBtn.title = L("▶ 自动", "▶ Auto")
    }

    private func startAutoReadTimer() {
        slideshowTimer?.invalidate()
        slideshowTimer = nil
        guard isSlideshowRunning else { return }

        switch readerConfig.archiveAutoReadMode {
        case .continuousScroll:
            let dt: TimeInterval = 1.0 / 60.0
            slideshowTimer = Timer.scheduledTimer(withTimeInterval: dt, repeats: true) { [weak self] _ in
                Task { @MainActor [weak self] in
                    self?.performContinuousScrollTick(dt: dt)
                }
            }
            if let timer = slideshowTimer {
                RunLoop.main.add(timer, forMode: .common)
            }
        case .pulseStep:
            let interval = max(0.5, readerConfig.archiveAutoIntervalSeconds)
            slideshowTimer = Timer.scheduledTimer(withTimeInterval: interval, repeats: true) { [weak self] _ in
                Task { @MainActor [weak self] in
                    self?.performPulseStepTick()
                }
            }
        case .pageFlip:
            let interval = max(0.5, readerConfig.archiveAutoIntervalSeconds)
            slideshowTimer = Timer.scheduledTimer(withTimeInterval: interval, repeats: true) { [weak self] _ in
                Task { @MainActor [weak self] in
                    guard let self, self.isSlideshowRunning else { return }
                    if self.currentIndex >= self.entries.count - 1 {
                        self.stopAutoRead()
                    } else {
                        self.advancePageWithTransition(forward: true)
                    }
                }
            }
        }
    }

    private func performContinuousScrollTick(dt: TimeInterval) {
        guard isSlideshowRunning, !entries.isEmpty else { return }
        let speed = CGFloat(max(20.0, readerConfig.archiveAutoScrollSpeed))
        let delta = speed * CGFloat(dt)

        switch readingMode {
        case .verticalContinuous:
            let clip = continuousScroll.contentView
            let maxY = max(0, continuousDocView.frame.height - clip.bounds.height)
            let curY = clip.bounds.origin.y
            if curY >= maxY - 0.5 {
                stopAutoRead()
                return
            }
            let nextY = min(maxY, curY + delta)
            clip.scroll(to: NSPoint(x: clip.bounds.origin.x, y: nextY))
            continuousScroll.reflectScrolledClipView(clip)
        case .horizontalContinuous:
            let clip = continuousScroll.contentView
            let maxX = max(0, continuousDocView.frame.width - clip.bounds.width)
            let curX = clip.bounds.origin.x
            if rightToLeft {
                if curX <= 0.5 {
                    stopAutoRead()
                    return
                }
                let nextX = max(0, curX - delta)
                clip.scroll(to: NSPoint(x: nextX, y: clip.bounds.origin.y))
            } else {
                if curX >= maxX - 0.5 {
                    stopAutoRead()
                    return
                }
                let nextX = min(maxX, curX + delta)
                clip.scroll(to: NSPoint(x: nextX, y: clip.bounds.origin.y))
            }
            continuousScroll.reflectScrolledClipView(clip)
        case .singlePage, .dualPage:
            // 非翻转坐标系：origin.y == maxY 为顶部，origin.y == 0 为底部
            let clip = readerScroll.contentView
            let overflowY = canvasContainer.frame.height - clip.bounds.height
            if overflowY > 1.5 && clip.bounds.origin.y > 0.5 {
                let nextY = max(0, clip.bounds.origin.y - delta)
                clip.scroll(to: NSPoint(x: clip.bounds.origin.x, y: nextY))
                readerScroll.reflectScrolledClipView(clip)
                autoScrollDwellAccum = 0
                currentPageHadVerticalScroll = true
            } else {
                autoScrollDwellAccum += dt
                let dwellTarget = currentPageHadVerticalScroll
                    ? min(1.2, readerConfig.archiveAutoIntervalSeconds)
                    : readerConfig.archiveAutoIntervalSeconds
                if autoScrollDwellAccum >= dwellTarget {
                    autoScrollDwellAccum = 0
                    currentPageHadVerticalScroll = false
                    if currentIndex >= entries.count - 1 {
                        stopAutoRead()
                    } else {
                        advancePageWithTransition(forward: true)
                    }
                }
            }
        }
    }

    private func performPulseStepTick() {
        guard isSlideshowRunning, !entries.isEmpty else { return }
        let stepFrac = CGFloat(min(100.0, max(20.0, readerConfig.archiveAutoPulseStepPercent)) / 100.0)

        switch readingMode {
        case .verticalContinuous:
            let clip = continuousScroll.contentView
            let maxY = max(0, continuousDocView.frame.height - clip.bounds.height)
            let curY = clip.bounds.origin.y
            if curY >= maxY - 1.5 {
                stopAutoRead()
                return
            }
            let targetY = min(maxY, curY + clip.bounds.height * stepFrac)
            animateScroll(clipView: clip, scrollView: continuousScroll, to: NSPoint(x: clip.bounds.origin.x, y: targetY))
        case .horizontalContinuous:
            let clip = continuousScroll.contentView
            let maxX = max(0, continuousDocView.frame.width - clip.bounds.width)
            let curX = clip.bounds.origin.x
            if rightToLeft {
                if curX <= 1.5 { stopAutoRead(); return }
                let targetX = max(0, curX - clip.bounds.width * stepFrac)
                animateScroll(clipView: clip, scrollView: continuousScroll, to: NSPoint(x: targetX, y: clip.bounds.origin.y))
            } else {
                if curX >= maxX - 1.5 { stopAutoRead(); return }
                let targetX = min(maxX, curX + clip.bounds.width * stepFrac)
                animateScroll(clipView: clip, scrollView: continuousScroll, to: NSPoint(x: targetX, y: clip.bounds.origin.y))
            }
        case .singlePage, .dualPage:
            // 单页/双页在 100% 或放大后超过一屏时，优先在当前页内脉冲向下滑动，滑到底后再自动翻到下一页
            let clip = readerScroll.contentView
            let overflowY = canvasContainer.frame.height - clip.bounds.height
            if overflowY > 2.0 && clip.bounds.origin.y > 2.0 {
                let targetY = max(0, clip.bounds.origin.y - clip.bounds.height * stepFrac)
                animateScroll(clipView: clip, scrollView: readerScroll, to: NSPoint(x: clip.bounds.origin.x, y: targetY))
            } else {
                if currentIndex >= entries.count - 1 {
                    stopAutoRead()
                } else {
                    advancePageWithTransition(forward: true)
                }
            }
        }
    }

    private func animateScroll(clipView: NSClipView, scrollView: NSScrollView, to point: NSPoint) {
        NSAnimationContext.runAnimationGroup { ctx in
            ctx.duration = 0.30
            ctx.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
            clipView.animator().setBoundsOrigin(point)
        } completionHandler: {
            Task { @MainActor in
                scrollView.reflectScrolledClipView(clipView)
            }
        }
    }

    private func advancePageWithTransition(forward: Bool) {
        if readerConfig.archivePageTransitionMode == .smoothSlide,
           (readingMode == .singlePage || readingMode == .dualPage) {
            readerScroll.wantsLayer = true
            let transition = CATransition()
            transition.type = .push
            transition.duration = 0.24
            transition.timingFunction = CAMediaTimingFunction(name: .easeOut)
            let slideFromRight = rightToLeft ? !forward : forward
            transition.subtype = slideFromRight ? .fromRight : .fromLeft
            readerScroll.layer?.add(transition, forKey: "prismPageSlide")
        }
        if forward { nextPage() } else { prevPage() }
    }

    // MARK: - 「上次看到」进度记录与 10 秒自动消失指示标记
    private func recordReadingProgressIfNeeded() {
        guard hasRecordedInitialProgress, !entries.isEmpty, readerConfig.archiveRememberLastPage else { return }
        ArchiveReadingProgressStore.shared.recordProgress(
            archiveURL: archiveURL,
            pageIndex: currentIndex,
            totalPages: entries.count,
            enabled: true
        )
    }

    private func showLastReadMarker(atPage targetPage: Int) {
        guard let content = window?.contentView, entries.count > 1 else { return }
        dismissLastReadMarker(animated: false)
        lastReadTargetPage = targetPage

        let overlay = PrismLastReadMarkerOverlayView(pageNumber: targetPage + 1) { [weak self] in
            guard let self else { return }
            self.dismissLastReadMarker(animated: false)
            self.jumpToPage(targetPage)
        }
        overlay.frame = content.bounds
        overlay.autoresizingMask = [.width, .height]
        content.addSubview(overlay, positioned: .above, relativeTo: nil)
        lastReadOverlay = overlay
        repositionLastReadMarker()

        lastReadDismissTimer = Timer.scheduledTimer(withTimeInterval: 10.0, repeats: false) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.dismissLastReadMarker(animated: true)
            }
        }
    }

    private func repositionLastReadMarker() {
        guard let overlay = lastReadOverlay,
              let targetPage = lastReadTargetPage,
              let content = window?.contentView,
              entries.count > 1 else { return }
        content.layoutSubtreeIfNeeded()
        let sliderInContent = pageSlider.convert(pageSlider.bounds, to: content)
        let fraction = CGFloat(targetPage) / CGFloat(max(1, entries.count - 1))
        let knobInset: CGFloat = 9.0
        let usableW = max(1, sliderInContent.width - knobInset * 2)
        let anchorX = sliderInContent.minX + knobInset + usableW * fraction
        overlay.updatePosition(anchorX: anchorX, sliderRect: sliderInContent)
    }

    private func dismissLastReadMarker(animated: Bool) {
        lastReadDismissTimer?.invalidate()
        lastReadDismissTimer = nil
        lastReadTargetPage = nil
        guard let overlay = lastReadOverlay else { return }
        lastReadOverlay = nil
        if animated {
            NSAnimationContext.runAnimationGroup { ctx in
                ctx.duration = 0.35
                overlay.animator().alphaValue = 0.0
            } completionHandler: {
                Task { @MainActor in
                    overlay.removeFromSuperview()
                }
            }
        } else {
            overlay.removeFromSuperview()
        }
    }

    @objc private func toggleFilmstrip() {
        isFilmstripVisible.toggle()
        filmstripHeightConstraint?.constant = isFilmstripVisible ? 82 : 0
        filmstripToggleBtn.title = isFilmstripVisible ? L("隐藏缩略图", "Hide Thumbs") : L("缩略图", "Thumbs")
        window?.contentView?.layoutSubtreeIfNeeded()
        if readingMode == .verticalContinuous || readingMode == .horizontalContinuous {
            layoutContinuousPages(preserveScrollOrigin: true)
        } else {
            applyCanvasLayout(resetScrollTop: false)
        }
        highlightFilmstripItem(currentIndex)
    }

    private func copyCurrentPageToPasteboard() {
        guard let cg = preloadedCGImages[currentIndex] ?? currentSingleCG else { return }
        let nsImg = NSImage(cgImage: cg, size: NSSize(width: cg.width, height: cg.height))
        NSPasteboard.general.clearContents()
        NSPasteboard.general.writeObjects([nsImg])
    }

    private func exportCurrentPage() {
        guard currentIndex >= 0 && currentIndex < entries.count, let win = window else { return }
        let entry = entries[currentIndex]
        let pageIdx = currentIndex
        let panel = NSSavePanel()
        panel.nameFieldStringValue = (entry.name as NSString).lastPathComponent
        if case .pdf = sourceKind {
            panel.allowedContentTypes = [.png]
        }
        panel.beginSheetModal(for: win) { [weak self] resp in
            guard resp == .OK, let dest = panel.url, let self else { return }
            let source = self.sourceKind
            let root = self.cacheRoot
            let pdfBox = self.pdfSession
            Task.detached(priority: .userInitiated) {
                let fm = FileManager.default
                var exportErr: Error?
                let tempDest = dest.deletingLastPathComponent().appendingPathComponent(".prism_page_\(UUID().uuidString).png")
                if let pdfBox {
                    if pdfBox.exportPageAsPNG(at: pageIdx, to: tempDest, maxPixel: 2400) {
                        do {
                            if fm.fileExists(atPath: dest.path) {
                                _ = try fm.replaceItemAt(dest, withItemAt: tempDest)
                            } else {
                                try fm.moveItem(at: tempDest, to: dest)
                            }
                        } catch {
                            try? fm.removeItem(at: tempDest)
                            exportErr = error
                        }
                    } else {
                        try? fm.removeItem(at: tempDest)
                        exportErr = NSError(domain: "PrismArchiveReader", code: 500, userInfo: [NSLocalizedDescriptionKey: L("无法渲染并导出当前 PDF 页面", "Unable to render and export the current PDF page")])
                    }
                } else if let extracted = Self.resolveEntryFileURL(source: source, innerPath: entry.path, cacheRoot: root, pdfSession: nil) {
                    do {
                        try fm.copyItem(at: extracted, to: tempDest)
                        if fm.fileExists(atPath: dest.path) {
                            _ = try fm.replaceItemAt(dest, withItemAt: tempDest)
                        } else {
                            try fm.moveItem(at: tempDest, to: dest)
                        }
                    } catch {
                        try? fm.removeItem(at: tempDest)
                        exportErr = error
                    }
                } else {
                    let msg: String
                    switch source {
                    case .pdf: msg = L("无法渲染并导出当前 PDF 页面", "Unable to render and export the current PDF page")
                    case .folder: msg = L("无法读取当前图片/视频文件（可能已移动或仅在云端）", "Unable to read the current image/video file (it may have moved or be cloud-only)")
                    case .archive: msg = L("无法从压缩包提取当前页面", "Unable to extract current page from archive")
                    }
                    exportErr = NSError(domain: "PrismArchiveReader", code: 404, userInfo: [NSLocalizedDescriptionKey: msg])
                }
                if let err = exportErr {
                    await MainActor.run {
                        _ = NSAlert(error: err).runModal()
                    }
                }
            }
        }
    }

    @objc private func sliderChanged() {
        let target = Int(round(pageSlider.doubleValue))
        guard target != currentIndex else { return }
        jumpToPage(target)
    }

    private func installKeyMonitor() {
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self, self.window?.isKeyWindow == true else { return event }
            let mods = event.modifierFlags.intersection([.shift, .control, .option, .command])
            let activeScroll = self.continuousScroll.isHidden ? self.readerScroll : self.continuousScroll

            if mods == .command {
                if let ch = event.charactersIgnoringModifiers?.lowercased() {
                    switch ch {
                    case "=", "+":
                        activeScroll.animator().magnification = min(activeScroll.maxMagnification, activeScroll.magnification * 1.25)
                        return nil
                    case "-":
                        activeScroll.animator().magnification = max(activeScroll.minMagnification, activeScroll.magnification / 1.25)
                        return nil
                    case "0":
                        activeScroll.animator().magnification = 1.0
                        return nil
                    case "c":
                        self.copyCurrentPageToPasteboard()
                        return nil
                    case "s":
                        self.exportCurrentPage()
                        return nil
                    default: break
                    }
                }
            }

            if mods.isEmpty {
                switch event.keyCode {
                case 123: // Left Arrow
                    if self.rightToLeft { self.nextPage() } else { self.prevPage() }
                    return nil
                case 124: // Right Arrow
                    if self.rightToLeft { self.prevPage() } else { self.nextPage() }
                    return nil
                case 126: // Up Arrow
                    self.prevPage()
                    return nil
                case 125, 49: // Down Arrow / Space
                    self.nextPage()
                    return nil
                case 18: self.fitPopup.selectItem(at: 0); self.fitModeChanged(); return nil
                case 19: self.fitPopup.selectItem(at: 1); self.fitModeChanged(); return nil
                case 20: self.fitPopup.selectItem(at: 2); self.fitModeChanged(); return nil
                case 21: self.fitPopup.selectItem(at: 3); self.fitModeChanged(); return nil
                case 15: self.rotateClockwise(); return nil          // R
                case 17: self.toggleFilmstrip(); return nil          // T
                case 35: self.toggleSlideshow(); return nil          // P
                case 3:  self.window?.toggleFullScreen(nil); return nil // F
                case 53: self.window?.close(); return nil            // Esc
                default: break
                }
            }
            return event
        }
    }

    public func windowDidResize(_ notification: Notification) {
        if readingMode == .verticalContinuous || readingMode == .horizontalContinuous {
            layoutContinuousPages(preserveScrollOrigin: true)
        } else {
            applyCanvasLayout(resetScrollTop: false)
        }
        repositionLastReadMarker()
    }

    public func windowWillClose(_ notification: Notification) {
        recordReadingProgressIfNeeded()
        dismissLastReadMarker(animated: false)
        readerSettingsPopover?.close()
        readerSettingsPopover = nil
        preloadTask?.cancel()
        preloadTask = nil
        sessionExtractTask?.cancel()
        sessionExtractTask = nil
        fullThumbSweepTask?.cancel()
        fullThumbSweepTask = nil
        preloadCancelToken.cancel()
        animationTimer?.invalidate()
        animationTimer = nil
        slideshowTimer?.invalidate()
        slideshowTimer = nil
        isSlideshowRunning = false
        stopActiveMedia()

        if let observer = readerConfigObserver {
            NotificationCenter.default.removeObserver(observer)
            readerConfigObserver = nil
        }
        if let observer = continuousBoundsObserver {
            NotificationCenter.default.removeObserver(observer)
            continuousBoundsObserver = nil
        }

        preloadedCGImages.removeAll()
        preloadedCGImageBytes.removeAll()
        preloadedTotalBytes = 0
        MemoryManager.shared.scheduleGentleTrim(delaySeconds: 3.0)
        preloadedThumbnails.removeAll()
        preloadedWideFlags.removeAll()
        preloadedAnimatedFlags.removeAll()
        continuousPageViews.removeAll()
        continuousOrderedIndices.removeAll()
        filmstripButtons.removeAll()

        singleLayerView.setCGImage(nil)
        leftLayerView.setCGImage(nil)
        rightLayerView.setCGImage(nil)
        currentSingleCG = nil
        currentLeftCG = nil
        currentRightCG = nil

        if let monitor = keyMonitor {
            NSEvent.removeMonitor(monitor)
            keyMonitor = nil
        }
        for tempMP4 in transcodedTempURLs {
            try? FileManager.default.removeItem(at: tempMP4)
        }
        transcodedTempURLs.removeAll()
        pdfSession?.close()
        if ownsVideoTranscodeCacheRoot {
            ArchiveService.cleanReaderCache(cacheRoot: videoTranscodeCacheRoot)
        }
        // 严格防误删保护：文件夹阅读模式绝不触碰用户原始目录
        if case .folder = sourceKind {
            // no-op
        } else if ownsCacheRoot {
            ArchiveService.cleanReaderCache(cacheRoot: cacheRoot)
        }
        if let token = tempDirProtectionToken {
            MemoryManager.shared.unregisterActiveTempDir(token)
            tempDirProtectionToken = nil
        }
        ArchiveReaderWindowController.activeReaders.removeValue(forKey: ObjectIdentifier(self))
        if ArchiveReaderWindowController.activeReaders.isEmpty {
            let parent = FileManager.default.temporaryDirectory.appendingPathComponent("PrismReaderCache", isDirectory: true)
            if let items = try? FileManager.default.contentsOfDirectory(atPath: parent.path), items.isEmpty {
                try? FileManager.default.removeItem(at: parent)
            }
        }
    }
}

/// 禁用一切隐式 CoreAnimation 动画的画布容器
@MainActor
private final class PrismNoAnimLayerView: NSView {
    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.actions = [
            "bounds": NSNull(),
            "position": NSNull(),
            "frame": NSNull(),
            "hidden": NSNull(),
            "sublayers": NSNull()
        ]
    }
    required init?(coder: NSCoder) { fatalError() }
}

/// 直连 CALayer.contents 的零闪烁 GPU 图像视图（绕过 NSImageView CPU 重绘与隐式过渡，单帧原子换图）
@MainActor
private final class PrismGPULayerImageView: NSView {
    private let imageLayer = CALayer()
    private(set) var currentCGImage: CGImage?
    private var currentRotation: Int = 0

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        let noActions: [String: CAAction] = [
            "contents": NSNull(),
            "bounds": NSNull(),
            "position": NSNull(),
            "frame": NSNull(),
            "hidden": NSNull(),
            "transform": NSNull(),
            "opacity": NSNull()
        ]
        layer?.actions = noActions
        imageLayer.actions = noActions
        imageLayer.contentsGravity = .resizeAspect
        imageLayer.magnificationFilter = .trilinear
        imageLayer.minificationFilter = .trilinear
        layer?.addSublayer(imageLayer)
    }

    required init?(coder: NSCoder) { fatalError() }

    func setCGImage(_ cg: CGImage?, rotationQuarterTurns: Int = 0) {
        currentCGImage = cg
        currentRotation = rotationQuarterTurns % 4
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        imageLayer.contents = cg
        updateImageLayerGeometry()
        CATransaction.commit()
    }

    override func layout() {
        super.layout()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        updateImageLayerGeometry()
        CATransaction.commit()
    }

    private func updateImageLayerGeometry() {
        let b = bounds
        imageLayer.position = CGPoint(x: b.midX, y: b.midY)
        if currentRotation % 2 != 0 {
            imageLayer.bounds = CGRect(x: 0, y: 0, width: b.height, height: b.width)
        } else {
            imageLayer.bounds = b
        }
        let angle = -CGFloat(currentRotation) * (.pi / 2.0)
        imageLayer.transform = CATransform3DMakeRotation(angle, 0, 0, 1)
    }
}

/// 底部胶片条单项缩略图
@MainActor
private final class PrismFilmstripItemView: NSView {
    private let thumbLayer = CALayer()
    private let numLabel = NSTextField(labelWithString: "")
    private let onClick: () -> Void

    init(pageNumber: Int, onClick: @escaping () -> Void) {
        self.onClick = onClick
        super.init(frame: .zero)
        wantsLayer = true
        layer?.cornerRadius = 5
        layer?.backgroundColor = NSColor(white: 0.14, alpha: 1.0).cgColor
        layer?.borderWidth = 1.5
        layer?.borderColor = NSColor.clear.cgColor

        thumbLayer.contentsGravity = .resizeAspectFill
        thumbLayer.masksToBounds = true
        thumbLayer.cornerRadius = 4
        thumbLayer.actions = ["contents": NSNull(), "bounds": NSNull(), "position": NSNull()]
        layer?.addSublayer(thumbLayer)

        numLabel.stringValue = "\(pageNumber)"
        numLabel.font = .monospacedDigitSystemFont(ofSize: 9.5, weight: .semibold)
        numLabel.textColor = .white
        numLabel.alignment = .center
        numLabel.wantsLayer = true
        numLabel.layer?.backgroundColor = NSColor.black.withAlphaComponent(0.6).cgColor
        numLabel.layer?.cornerRadius = 3
        addSubview(numLabel)
    }

    required init?(coder: NSCoder) { fatalError() }

    override func layout() {
        super.layout()
        thumbLayer.frame = bounds.insetBy(dx: 2, dy: 2)
        numLabel.frame = NSRect(x: 4, y: 4, width: bounds.width - 8, height: 14)
    }

    func setThumbnail(_ cg: CGImage) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        thumbLayer.contents = cg
        CATransaction.commit()
    }

    func setSelected(_ selected: Bool) {
        layer?.borderColor = selected ? NSColor.controlAccentColor.cgColor : NSColor.clear.cgColor
        alphaValue = selected ? 1.0 : 0.72
    }

    override func mouseDown(with event: NSEvent) {
        onClick()
    }
}

/// 翻转坐标系文档容器，确保连续上下/左右滚动永远从第 1 页顶部/左侧开始排布
@MainActor
private final class PrismFlippedDocumentView: NSView {
    override var isFlipped: Bool { true }
}

/// 居中对齐的 ClipView，确保图片小于视口或缩放时始终居中显示
@MainActor
private final class PrismCenteredClipView: NSClipView {
    override func constrainBoundsRect(_ proposedBounds: NSRect) -> NSRect {
        var rect = super.constrainBoundsRect(proposedBounds)
        guard let docView = documentView else { return rect }
        let docSize = docView.frame.size
        if docSize.width < rect.width {
            rect.origin.x = floor((docSize.width - rect.width) / 2.0)
        }
        if docSize.height < rect.height {
            rect.origin.y = floor((docSize.height - rect.height) / 2.0)
        }
        return rect
    }
}

/// 支持触控板两指捏合缩放、左右边缘点击翻页、中央双击 1x/2x 缩放、两指横滑翻页以及横向滚轮映射的阅读器滚动视图
@MainActor
private final class PrismReaderScrollView: NSScrollView {
    /// direction: +1 向左滑，-1 向右滑
    var onHorizontalSwipe: ((Int) -> Void)?
    /// side: -1 点击左边缘，+1 点击右边缘
    var onEdgeClick: ((Int) -> Void)?
    /// 在左右连续滚动模式下，将普通鼠标垂直滚轮自动映射为横向平滑滚动
    var mapVerticalWheelToHorizontal: Bool = false
    /// 是否允许双击画面放大/还原（与全局设置双向同步）
    var doubleClickToZoomEnabled: Bool = true

    private var swipeAccumX: CGFloat = 0
    private var lastSwipeTriggerTime: TimeInterval = 0
    private var pendingEdgeClickWork: DispatchWorkItem?

    override func mouseDown(with event: NSEvent) {
        pendingEdgeClickWork?.cancel()
        pendingEdgeClickWork = nil

        let localPt = convert(event.locationInWindow, from: nil)
        let width = bounds.width

        if event.clickCount == 1 && magnification <= 1.02 && width > 120 {
            let edgeDir: Int?
            if localPt.x <= width * 0.22 {
                edgeDir = -1
            } else if localPt.x >= width * 0.78 {
                edgeDir = 1
            } else {
                edgeDir = nil
            }
            if let edgeDir {
                if doubleClickToZoomEnabled {
                    // 开启双击放大时对边缘单击增加 220ms 防抖，避免双击边缘同时触发翻页+缩放
                    let work = DispatchWorkItem { [weak self] in
                        self?.pendingEdgeClickWork = nil
                        self?.onEdgeClick?(edgeDir)
                    }
                    pendingEdgeClickWork = work
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.22, execute: work)
                } else {
                    onEdgeClick?(edgeDir)
                }
                return
            }
        }

        super.mouseDown(with: event)
        if event.clickCount == 2 && doubleClickToZoomEnabled {
            let targetMag: CGFloat = (magnification > 1.15) ? 1.0 : 2.2
            let pt = contentView.convert(event.locationInWindow, from: nil)
            animator().setMagnification(targetMag, centeredAt: pt)
        }
    }

    override func scrollWheel(with event: NSEvent) {
        // 横向连续滚动模式：若用户使用鼠标滚轮（或纵滑为主），将纵向滚动平滑映射为横向滚动
        if mapVerticalWheelToHorizontal,
           let doc = documentView,
           doc.frame.width > contentView.bounds.width + 1.0 {
            let dx = event.scrollingDeltaX
            let dy = event.scrollingDeltaY
            if abs(dy) > abs(dx) && abs(dy) > 0.01 {
                let scale: CGFloat = event.hasPreciseScrollingDeltas ? 1.0 : 28.0
                let currentOrigin = contentView.bounds.origin
                let maxX = max(0, doc.frame.width - contentView.bounds.width)
                let newX = min(max(0, currentOrigin.x - dy * scale), maxX)
                contentView.scroll(to: NSPoint(x: newX, y: currentOrigin.y))
                reflectScrolledClipView(contentView)
                return
            }
        }

        if let swipeHandler = onHorizontalSwipe,
           event.hasPreciseScrollingDeltas,
           let doc = documentView,
           magnification <= 1.02,
           doc.frame.width <= contentView.bounds.width + 2.0 {
            if event.phase == .began {
                swipeAccumX = 0
            }
            if event.phase == .changed || event.phase == .began {
                let dx = event.scrollingDeltaX
                let dy = event.scrollingDeltaY
                if abs(dx) > abs(dy) * 1.5 {
                    swipeAccumX += dx
                    let now = ProcessInfo.processInfo.systemUptime
                    if abs(swipeAccumX) >= 65 && (now - lastSwipeTriggerTime) > 0.32 {
                        lastSwipeTriggerTime = now
                        let dir = swipeAccumX < 0 ? 1 : -1
                        swipeAccumX = 0
                        swipeHandler(dir)
                        return
                    }
                }
            } else if event.phase == .ended || event.phase == .cancelled {
                swipeAccumX = 0
            }
        }
        super.scrollWheel(with: event)
    }
}

// MARK: - 阅读器快捷设置弹窗（与全局设置双向实时同步）

@MainActor
private final class ArchiveReaderSettingsPopoverController: NSViewController {
    private var config: ThemeConfig
    private let onChange: (ThemeConfig, Bool) -> Void

    private var modePopup: NSPopUpButton!
    private var transitionPopup: NSPopUpButton!
    private var speedSlider: NSSlider!
    private var speedValueLabel: NSTextField!
    private var intervalSlider: NSSlider!
    private var intervalValueLabel: NSTextField!
    private var pulseStepSlider: NSSlider!
    private var pulseStepValueLabel: NSTextField!
    private var doubleClickZoomSwitch: NSSwitch!
    private var rememberSwitch: NSSwitch!
    private var clearButton: NSButton!

    init(config: ThemeConfig, onChange: @escaping (ThemeConfig, Bool) -> Void) {
        self.config = config
        self.onChange = onChange
        super.init(nibName: nil, bundle: nil)
        self.preferredContentSize = NSSize(width: 344, height: 428)
    }

    required init?(coder: NSCoder) { fatalError() }

    override func loadView() {
        let root = NSView(frame: NSRect(origin: .zero, size: preferredContentSize))
        self.view = root

        let stack = NSStackView()
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 12
        stack.translatesAutoresizingMaskIntoConstraints = false
        root.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: root.topAnchor, constant: 16),
            stack.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 16),
            stack.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -16),
            stack.bottomAnchor.constraint(lessThanOrEqualTo: root.bottomAnchor, constant: -14)
        ])

        let header = NSTextField(labelWithString: L("自动阅读与进度设置", "Auto-Read & Progress Settings"))
        header.font = .systemFont(ofSize: 13.5, weight: .semibold)
        stack.addArrangedSubview(header)

        // 1. 自动阅读模式
        modePopup = NSPopUpButton(frame: .zero, pullsDown: false)
        modePopup.controlSize = .small
        modePopup.addItems(withTitles: ArchiveAutoReadMode.allCases.map(\.localizedName))
        if let idx = ArchiveAutoReadMode.allCases.firstIndex(of: config.archiveAutoReadMode) {
            modePopup.selectItem(at: idx)
        }
        modePopup.target = self
        modePopup.action = #selector(modeChanged(_:))
        stack.addArrangedSubview(makeLabeledRow(title: L("自动阅读模式", "Auto-Read Mode"), control: modePopup))

        // 2. 翻页过渡动画
        transitionPopup = NSPopUpButton(frame: .zero, pullsDown: false)
        transitionPopup.controlSize = .small
        transitionPopup.addItems(withTitles: ArchivePageTransitionMode.allCases.map(\.localizedName))
        if let idx = ArchivePageTransitionMode.allCases.firstIndex(of: config.archivePageTransitionMode) {
            transitionPopup.selectItem(at: idx)
        }
        transitionPopup.target = self
        transitionPopup.action = #selector(transitionChanged(_:))
        stack.addArrangedSubview(makeLabeledRow(title: L("翻页过渡方式", "Page Transition"), control: transitionPopup))

        // 3. 持续滚动速度
        let (speedRow, sSlider, sLabel) = makeSliderBlock(
            title: L("持续滚动速度", "Continuous Scroll Speed"),
            value: config.archiveAutoScrollSpeed,
            min: 20,
            max: 400,
            valueText: "\(Int(round(config.archiveAutoScrollSpeed))) px/s",
            action: #selector(speedChanged(_:))
        )
        speedSlider = sSlider
        speedValueLabel = sLabel
        stack.addArrangedSubview(speedRow)

        // 4. 脉冲 / 翻页间隔
        let (intervalRow, iSlider, iLabel) = makeSliderBlock(
            title: L("脉冲 / 翻页间隔", "Pulse / Turn Interval"),
            value: config.archiveAutoIntervalSeconds,
            min: 0.5,
            max: 15.0,
            valueText: String(format: L("%.1f 秒", "%.1f s"), config.archiveAutoIntervalSeconds),
            action: #selector(intervalChanged(_:))
        )
        intervalSlider = iSlider
        intervalValueLabel = iLabel
        stack.addArrangedSubview(intervalRow)

        // 5. 脉冲单次步进幅长
        let (pulseRow, pSlider, pLabel) = makeSliderBlock(
            title: L("脉冲单次步进幅长", "Pulse Step Ratio"),
            value: config.archiveAutoPulseStepPercent,
            min: 20,
            max: 100,
            valueText: "\(Int(round(config.archiveAutoPulseStepPercent)))%",
            action: #selector(pulseStepChanged(_:))
        )
        pulseStepSlider = pSlider
        pulseStepValueLabel = pLabel
        stack.addArrangedSubview(pulseRow)

        let overflowHint = NSTextField(wrappingLabelWithString: L("单页 100% 或放大超出屏幕时，自动模式会先滚完当前页再进入下一页。", "When zoomed beyond viewport, auto-read scrolls the full page before advancing."))
        overflowHint.font = .systemFont(ofSize: 10.5)
        overflowHint.textColor = .secondaryLabelColor
        overflowHint.translatesAutoresizingMaskIntoConstraints = false
        overflowHint.widthAnchor.constraint(equalToConstant: 312).isActive = true
        stack.addArrangedSubview(overflowHint)

        let sep = NSBox()
        sep.boxType = .separator
        sep.translatesAutoresizingMaskIntoConstraints = false
        sep.widthAnchor.constraint(equalToConstant: 312).isActive = true
        stack.addArrangedSubview(sep)

        // 5.5 双击放大开关
        doubleClickZoomSwitch = NSSwitch()
        doubleClickZoomSwitch.controlSize = .small
        doubleClickZoomSwitch.state = config.archiveDoubleClickToZoom ? .on : .off
        doubleClickZoomSwitch.target = self
        doubleClickZoomSwitch.action = #selector(doubleClickZoomToggled(_:))
        stack.addArrangedSubview(makeLabeledRow(title: L("双击画面放大 / 还原", "Double-Click to Zoom / Fit"), control: doubleClickZoomSwitch))

        // 6. 上次看到（隐私开关）
        rememberSwitch = NSSwitch()
        rememberSwitch.controlSize = .small
        rememberSwitch.state = config.archiveRememberLastPage ? .on : .off
        rememberSwitch.target = self
        rememberSwitch.action = #selector(rememberToggled(_:))
        stack.addArrangedSubview(makeLabeledRow(title: L("记住上次看到位置（默认关闭）", "Remember Last Page (Off by Default)"), control: rememberSwitch))

        let privacyHint = NSTextField(wrappingLabelWithString: L("开启后重新打开压缩包会在进度条旁提示「上次看到」（10 秒后自动消失）；关闭后立即清空全部历史记录。", "Shows a 10s Resume badge on reopen; turning off clears all saved progress immediately."))
        privacyHint.font = .systemFont(ofSize: 10.5)
        privacyHint.textColor = .secondaryLabelColor
        privacyHint.translatesAutoresizingMaskIntoConstraints = false
        privacyHint.widthAnchor.constraint(equalToConstant: 312).isActive = true
        stack.addArrangedSubview(privacyHint)

        clearButton = NSButton(title: "", target: self, action: #selector(clearRecordsClicked(_:)))
        clearButton.bezelStyle = .rounded
        clearButton.controlSize = .small
        refreshClearButtonTitle()
        stack.addArrangedSubview(clearButton)

        updateSliderAvailability()
    }

    private func makeLabeledRow(title: String, control: NSView) -> NSView {
        let row = NSStackView()
        row.orientation = .horizontal
        row.alignment = .centerY
        row.spacing = 8
        row.translatesAutoresizingMaskIntoConstraints = false
        row.widthAnchor.constraint(equalToConstant: 312).isActive = true

        let lbl = NSTextField(labelWithString: title)
        lbl.font = .systemFont(ofSize: 12)
        lbl.setContentHuggingPriority(.defaultLow, for: .horizontal)

        row.addArrangedSubview(lbl)
        row.addArrangedSubview(NSView())
        row.addArrangedSubview(control)
        return row
    }

    private func makeSliderBlock(
        title: String,
        value: Double,
        min: Double,
        max: Double,
        valueText: String,
        action: Selector
    ) -> (NSView, NSSlider, NSTextField) {
        let block = NSStackView()
        block.orientation = .vertical
        block.alignment = .leading
        block.spacing = 4
        block.translatesAutoresizingMaskIntoConstraints = false
        block.widthAnchor.constraint(equalToConstant: 312).isActive = true

        let topRow = NSStackView()
        topRow.orientation = .horizontal
        topRow.alignment = .centerY
        topRow.translatesAutoresizingMaskIntoConstraints = false
        topRow.widthAnchor.constraint(equalToConstant: 312).isActive = true

        let titleLbl = NSTextField(labelWithString: title)
        titleLbl.font = .systemFont(ofSize: 12)

        let valLbl = NSTextField(labelWithString: valueText)
        valLbl.font = .monospacedDigitSystemFont(ofSize: 11.5, weight: .medium)
        valLbl.textColor = .secondaryLabelColor
        valLbl.alignment = .right

        topRow.addArrangedSubview(titleLbl)
        topRow.addArrangedSubview(NSView())
        topRow.addArrangedSubview(valLbl)

        let slider = NSSlider(value: value, minValue: min, maxValue: max, target: self, action: action)
        slider.isContinuous = true
        slider.controlSize = .small
        slider.translatesAutoresizingMaskIntoConstraints = false
        slider.widthAnchor.constraint(equalToConstant: 312).isActive = true

        block.addArrangedSubview(topRow)
        block.addArrangedSubview(slider)
        return (block, slider, valLbl)
    }

    private func updateSliderAvailability() {
        let mode = config.archiveAutoReadMode
        speedSlider.isEnabled = (mode == .continuousScroll)
        intervalSlider.isEnabled = (mode == .pulseStep || mode == .pageFlip)
        pulseStepSlider.isEnabled = (mode == .pulseStep)
        speedValueLabel.alphaValue = speedSlider.isEnabled ? 1.0 : 0.45
        intervalValueLabel.alphaValue = intervalSlider.isEnabled ? 1.0 : 0.45
        pulseStepValueLabel.alphaValue = pulseStepSlider.isEnabled ? 1.0 : 0.45
    }

    private func refreshClearButtonTitle() {
        let cnt = ArchiveReadingProgressStore.shared.count()
        clearButton.title = L("立即清空全部记录（\(cnt)）", "Clear All Saved Progress (\(cnt))")
        clearButton.isEnabled = cnt > 0
    }

    @objc private func modeChanged(_ sender: NSPopUpButton) {
        let idx = sender.indexOfSelectedItem
        guard ArchiveAutoReadMode.allCases.indices.contains(idx) else { return }
        config.archiveAutoReadMode = ArchiveAutoReadMode.allCases[idx]
        updateSliderAvailability()
        onChange(config, false)
    }

    @objc private func transitionChanged(_ sender: NSPopUpButton) {
        let idx = sender.indexOfSelectedItem
        guard ArchivePageTransitionMode.allCases.indices.contains(idx) else { return }
        config.archivePageTransitionMode = ArchivePageTransitionMode.allCases[idx]
        onChange(config, false)
    }

    @objc private func speedChanged(_ sender: NSSlider) {
        config.archiveAutoScrollSpeed = max(20.0, min(400.0, sender.doubleValue))
        speedValueLabel.stringValue = "\(Int(round(config.archiveAutoScrollSpeed))) px/s"
        onChange(config, false)
    }

    @objc private func intervalChanged(_ sender: NSSlider) {
        let snapped = (sender.doubleValue * 2.0).rounded() / 2.0
        config.archiveAutoIntervalSeconds = max(0.5, min(15.0, snapped))
        intervalValueLabel.stringValue = String(format: L("%.1f 秒", "%.1f s"), config.archiveAutoIntervalSeconds)
        onChange(config, false)
    }

    @objc private func pulseStepChanged(_ sender: NSSlider) {
        config.archiveAutoPulseStepPercent = max(20.0, min(100.0, sender.doubleValue))
        pulseStepValueLabel.stringValue = "\(Int(round(config.archiveAutoPulseStepPercent)))%"
        onChange(config, false)
    }

    @objc private func doubleClickZoomToggled(_ sender: NSSwitch) {
        config.archiveDoubleClickToZoom = (sender.state == .on)
        onChange(config, false)
    }

    @objc private func rememberToggled(_ sender: NSSwitch) {
        let wasOn = config.archiveRememberLastPage
        let isOn = (sender.state == .on)
        config.archiveRememberLastPage = isOn
        let didDisable = wasOn && !isOn
        onChange(config, didDisable)
        refreshClearButtonTitle()
    }

    @objc private func clearRecordsClicked(_ sender: Any?) {
        ArchiveReadingProgressStore.shared.clearAll()
        refreshClearButtonTitle()
        onChange(config, false)
    }
}

// MARK: - 「上次看到」进度条指示标 + 气泡弹窗浮层（10 秒自动消失）

@MainActor
private final class PrismLastReadMarkerOverlayView: NSView {
    private let pageNumber: Int
    private let onClick: () -> Void

    private var anchorX: CGFloat = 0
    private var sliderRect: NSRect = .zero
    private var triangleRect: NSRect = .zero
    private var bubbleRect: NSRect = .zero

    private let bubbleText: String
    private let bubbleAttributes: [NSAttributedString.Key: Any] = [
        .font: NSFont.systemFont(ofSize: 11.5, weight: .semibold),
        .foregroundColor: NSColor.white
    ]

    init(pageNumber: Int, onClick: @escaping () -> Void) {
        self.pageNumber = pageNumber
        self.onClick = onClick
        self.bubbleText = L("上次看到 · 第 \(pageNumber) 页", "Resume · Page \(pageNumber)")
        super.init(frame: .zero)
        wantsLayer = true
        layer?.backgroundColor = NSColor.clear.cgColor
    }

    required init?(coder: NSCoder) { fatalError() }

    func updatePosition(anchorX: CGFloat, sliderRect: NSRect) {
        self.anchorX = anchorX
        self.sliderRect = sliderRect

        // 1. 进度条正上方红色倒三角指示标（尖端指向进度条轨道）
        let triW: CGFloat = 14
        let triH: CGFloat = 10
        let triTipY = sliderRect.midY + 4
        triangleRect = NSRect(x: anchorX - triW / 2, y: triTipY, width: triW, height: triH)

        // 2. 进度条正下方胶囊气泡弹窗（「上次看到 · 第 X 页」）
        let textSize = (bubbleText as NSString).size(withAttributes: bubbleAttributes)
        let bubbleW = ceil(textSize.width) + 22
        let bubbleH: CGFloat = 26
        let rawBubbleX = anchorX - bubbleW / 2
        let maxX = max(10, bounds.width - bubbleW - 10)
        let clampedX = min(max(10, rawBubbleX), maxX)
        let bubbleY = sliderRect.minY - bubbleH - 7
        bubbleRect = NSRect(x: clampedX, y: bubbleY, width: bubbleW, height: bubbleH)

        window?.invalidateCursorRects(for: self)
        needsDisplay = true
    }

    override func hitTest(_ point: NSPoint) -> NSView? {
        let local = convert(point, from: superview)
        if triangleRect.insetBy(dx: -6, dy: -6).contains(local) || bubbleRect.contains(local) {
            return self
        }
        return nil
    }

    override func resetCursorRects() {
        super.resetCursorRects()
        if !triangleRect.isEmpty {
            addCursorRect(triangleRect.insetBy(dx: -6, dy: -6), cursor: .pointingHand)
        }
        if !bubbleRect.isEmpty {
            addCursorRect(bubbleRect, cursor: .pointingHand)
        }
    }

    override func mouseDown(with event: NSEvent) {
        let local = convert(event.locationInWindow, from: nil)
        if triangleRect.insetBy(dx: -6, dy: -6).contains(local) || bubbleRect.contains(local) {
            onClick()
        }
    }

    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        guard !triangleRect.isEmpty, !bubbleRect.isEmpty else { return }

        // 1. 绘制顶部倒三角（尖端朝下指向进度条）
        let triPath = NSBezierPath()
        triPath.move(to: NSPoint(x: triangleRect.midX, y: triangleRect.minY))
        triPath.line(to: NSPoint(x: triangleRect.minX, y: triangleRect.maxY))
        triPath.line(to: NSPoint(x: triangleRect.maxX, y: triangleRect.maxY))
        triPath.close()

        NSColor(calibratedRed: 0.96, green: 0.28, blue: 0.24, alpha: 0.96).setFill()
        triPath.fill()
        NSColor(white: 1.0, alpha: 0.85).setStroke()
        triPath.lineWidth = 1.0
        triPath.stroke()

        // 2. 绘制下方小气泡及其向上小尖角
        let arrowH: CGFloat = 5
        let arrowW: CGFloat = 10
        let arrowCenterX = min(max(bubbleRect.minX + 14, anchorX), bubbleRect.maxX - 14)

        let bubblePath = NSBezierPath(roundedRect: bubbleRect, xRadius: bubbleRect.height / 2, yRadius: bubbleRect.height / 2)
        let arrowPath = NSBezierPath()
        arrowPath.move(to: NSPoint(x: arrowCenterX, y: bubbleRect.maxY + arrowH))
        arrowPath.line(to: NSPoint(x: arrowCenterX - arrowW / 2, y: bubbleRect.maxY - 1))
        arrowPath.line(to: NSPoint(x: arrowCenterX + arrowW / 2, y: bubbleRect.maxY - 1))
        arrowPath.close()

        NSGraphicsContext.saveGraphicsState()
        let shadow = NSShadow()
        shadow.shadowOffset = NSSize(width: 0, height: -2)
        shadow.shadowBlurRadius = 8
        shadow.shadowColor = NSColor(white: 0.0, alpha: 0.45)
        shadow.set()

        let fillColor = NSColor(calibratedRed: 0.14, green: 0.16, blue: 0.20, alpha: 0.94)
        fillColor.setFill()
        bubblePath.fill()
        arrowPath.fill()
        NSGraphicsContext.restoreGraphicsState()

        NSColor(calibratedRed: 0.96, green: 0.28, blue: 0.24, alpha: 0.72).setStroke()
        bubblePath.lineWidth = 1.0
        bubblePath.stroke()

        let textSize = (bubbleText as NSString).size(withAttributes: bubbleAttributes)
        let textRect = NSRect(
            x: bubbleRect.midX - textSize.width / 2,
            y: bubbleRect.midY - textSize.height / 2,
            width: textSize.width,
            height: textSize.height
        )
        (bubbleText as NSString).draw(in: textRect, withAttributes: bubbleAttributes)
    }
}
