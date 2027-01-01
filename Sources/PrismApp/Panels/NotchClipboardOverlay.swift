import AppKit
import Carbon
import SwiftUI
import UniformTypeIdentifiers
import PrismCore

// MARK: - Screen Notch Geometry

private struct NotchScreenGeometry: Equatable {
    let screenFrame: NSRect
    let notchWidth: CGFloat
    let notchHeight: CGFloat
    let hasPhysicalNotch: Bool
    let canvasWidth: CGFloat
    let canvasHeight: CGFloat

    /// Screen-coordinate rect of the fixed transparent overlay canvas anchored flush to screen.maxY
    var canvasFrame: NSRect {
        NSRect(
            x: round(screenFrame.midX - canvasWidth / 2.0),
            y: screenFrame.maxY - canvasHeight,
            width: canvasWidth,
            height: canvasHeight
        )
    }

    /// Screen-coordinate hit-test rect strictly bounded to the physical notch (or slim top-center pill on non-notch displays)
    var idleHotZone: NSRect {
        let hitWidth = hasPhysicalNotch ? notchWidth : 140
        let hitHeight = hasPhysicalNotch ? notchHeight : 10
        return NSRect(
            x: round(screenFrame.midX - hitWidth / 2.0),
            y: screenFrame.maxY - hitHeight,
            width: hitWidth,
            height: hitHeight
        )
    }

    func expandedWidth(isPreviewVisible: Bool) -> CGFloat {
        let target: CGFloat = isPreviewVisible ? 844 : 528
        return min(canvasWidth - 40, target)
    }

    var expandedHeight: CGFloat {
        let target: CGFloat = hasPhysicalNotch ? 492 : 472
        return min(canvasHeight - 36, target)
    }

    func expandedBodyScreenRect(isPreviewVisible: Bool) -> NSRect {
        let w = expandedWidth(isPreviewVisible: isPreviewVisible)
        let h = expandedHeight
        return NSRect(
            x: round(screenFrame.midX - w / 2.0),
            y: round(screenFrame.maxY - h),
            width: w,
            height: h
        )
    }

    func pulseWidth(wingWidth: CGFloat, earRadius: CGFloat) -> CGFloat {
        let centerGap = hasPhysicalNotch ? notchWidth : 20
        return min(canvasWidth - 40, centerGap + wingWidth * 2 + earRadius * 2)
    }

    var pulseHeight: CGFloat {
        hasPhysicalNotch ? notchHeight : 28
    }

    static func resolve(for preferredScreen: NSScreen? = nil) -> NotchScreenGeometry {
        let screen = preferredScreen
            ?? NSScreen.screens.first(where: { $0.safeAreaInsets.top > 0 })
            ?? NSScreen.main
            ?? NSScreen.screens.first

        guard let screen else {
            return NotchScreenGeometry(
                screenFrame: NSRect(x: 0, y: 0, width: 1440, height: 900),
                notchWidth: 160,
                notchHeight: 6,
                hasPhysicalNotch: false,
                canvasWidth: 888,
                canvasHeight: 536
            )
        }

        let topInset = screen.safeAreaInsets.top
        let hasNotch = topInset > 0
        let computedNotchWidth: CGFloat
        if hasNotch,
           let leftArea = screen.auxiliaryTopLeftArea,
           let rightArea = screen.auxiliaryTopRightArea {
            let gap = screen.frame.width - leftArea.width - rightArea.width
            computedNotchWidth = max(164, min(320, round(gap)))
        } else if hasNotch {
            computedNotchWidth = 200
        } else {
            computedNotchWidth = 156
        }

        let computedNotchHeight: CGFloat = hasNotch ? round(topInset) : 6
        let canvasW = min(max(560, round(screen.frame.width - 24)), 888)
        let canvasH = min(max(420, round(screen.frame.height - 64)), 536)

        return NotchScreenGeometry(
            screenFrame: screen.frame,
            notchWidth: computedNotchWidth,
            notchHeight: computedNotchHeight,
            hasPhysicalNotch: hasNotch,
            canvasWidth: canvasW,
            canvasHeight: canvasH
        )
    }
}

// MARK: - 3-State Machine & Display Row Model

private enum NotchClipboardState: Equatable {
    case idle
    case copyPulse
    case expanded
}

private enum NotchDisplayRow: Identifiable {
    case entry(ClipboardEntry, shortcutBadge: String?)
    case separator

    var id: String {
        switch self {
        case .entry(let e, _): return e.id.uuidString
        case .separator: return "notch-pinned-separator"
        }
    }
}

// MARK: - Animatable Liquid Concave-Ear Notch Shape

private struct NotchShape: Shape {
    var topEarRadius: CGFloat
    var bottomRadius: CGFloat

    var animatableData: AnimatablePair<CGFloat, CGFloat> {
        get { AnimatablePair(topEarRadius, bottomRadius) }
        set {
            topEarRadius = newValue.first
            bottomRadius = newValue.second
        }
    }

    func path(in rect: CGRect) -> Path {
        let w = rect.width
        let h = rect.height
        let ear = max(0, min(topEarRadius, min(w * 0.22, h * 0.5)))
        let bot = max(0, min(bottomRadius, min((w - ear * 2) * 0.5, h - ear)))

        var p = Path()
        // Top-left outward concave ear flush with screen top edge (y = 0)
        p.move(to: CGPoint(x: 0, y: 0))
        p.addQuadCurve(
            to: CGPoint(x: ear, y: ear),
            control: CGPoint(x: ear, y: 0)
        )
        // Left vertical edge down to bottom-left corner
        p.addLine(to: CGPoint(x: ear, y: h - bot))
        p.addQuadCurve(
            to: CGPoint(x: ear + bot, y: h),
            control: CGPoint(x: ear, y: h)
        )
        // Bottom horizontal edge
        p.addLine(to: CGPoint(x: w - ear - bot, y: h))
        // Bottom-right corner
        p.addQuadCurve(
            to: CGPoint(x: w - ear, y: h - bot),
            control: CGPoint(x: w - ear, y: h)
        )
        // Right vertical edge up to top-right outward concave ear
        p.addLine(to: CGPoint(x: w - ear, y: ear))
        p.addQuadCurve(
            to: CGPoint(x: w, y: 0),
            control: CGPoint(x: w - ear, y: 0)
        )
        p.closeSubpath()
        return p
    }
}

/// Open-top perimeter path (omits the y = 0 top edge so borders and glow waves never create a top light-leak seam)
private struct NotchOpenPerimeterShape: Shape {
    var topEarRadius: CGFloat
    var bottomRadius: CGFloat

    var animatableData: AnimatablePair<CGFloat, CGFloat> {
        get { AnimatablePair(topEarRadius, bottomRadius) }
        set {
            topEarRadius = newValue.first
            bottomRadius = newValue.second
        }
    }

    func path(in rect: CGRect) -> Path {
        let w = rect.width
        let h = rect.height
        let ear = max(0, min(topEarRadius, min(w * 0.22, h * 0.5)))
        let bot = max(0, min(bottomRadius, min((w - ear * 2) * 0.5, h - ear)))

        var p = Path()
        p.move(to: CGPoint(x: 0, y: 0))
        p.addQuadCurve(to: CGPoint(x: ear, y: ear), control: CGPoint(x: ear, y: 0))
        p.addLine(to: CGPoint(x: ear, y: h - bot))
        p.addQuadCurve(to: CGPoint(x: ear + bot, y: h), control: CGPoint(x: ear, y: h))
        p.addLine(to: CGPoint(x: w - ear - bot, y: h))
        p.addQuadCurve(to: CGPoint(x: w - ear, y: h - bot), control: CGPoint(x: w - ear, y: h))
        p.addLine(to: CGPoint(x: w - ear, y: ear))
        p.addQuadCurve(to: CGPoint(x: w, y: 0), control: CGPoint(x: w - ear, y: 0))
        return p
    }
}

// MARK: - Borderless Non-Activating Overlay Panel

private final class NotchOverlayPanel: NSPanel {
    /// False in idle/copyPulse (strict pass-through); true only while expanded so search & shortcuts work without activating Prism.
    var allowsKeyWindow: Bool = false

    override var canBecomeKey: Bool { allowsKeyWindow }
    override var canBecomeMain: Bool { false }

    /// Prevent AppKit from pushing the panel down below the menu bar / notch bezel
    override func constrainFrameRect(_ frameRect: NSRect, to screen: NSScreen?) -> NSRect {
        frameRect
    }

    init(frame: NSRect) {
        super.init(
            contentRect: frame,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        level = NSWindow.Level(rawValue: NSWindow.Level.mainMenu.rawValue + 3)
        collectionBehavior = [.canJoinAllSpaces, .stationary, .fullScreenAuxiliary, .ignoresCycle]
        isOpaque = false
        backgroundColor = .clear
        hasShadow = false
        isMovable = false
        isReleasedWhenClosed = false
        hidesOnDeactivate = false
        becomesKeyOnlyIfNeeded = false
        ignoresMouseEvents = true
    }
}

// MARK: - ViewModel

@MainActor
private final class NotchClipboardViewModel: ObservableObject {
    @Published var state: NotchClipboardState = .idle
    @Published var geometry: NotchScreenGeometry = .resolve()
    @Published var isPreviewVisible: Bool = true
    @Published var searchText: String = ""
    @Published var activeScope: ClipboardFilterScope = .all
    @Published var availableBoards: [String] = []

    @Published var displayRows: [NotchDisplayRow] = []
    @Published var pinnedEntries: [ClipboardEntry] = []
    @Published var recentEntries: [ClipboardEntry] = []
    @Published var selectedEntryID: UUID? = nil
    @Published var keyboardScrollTargetID: UUID? = nil
    var isAutoPasteActive: Bool = false

    @Published var pasteQueueEntries: [ClipboardEntry] = []
    @Published var pasteQueueOrderByID: [UUID: Int] = [:]

    @Published var previewImage: NSImage? = nil
    @Published var formattedJSONOverride: [UUID: String] = [:]
    @Published var rowThumbnails: [UUID: NSImage] = [:]

    @Published var pulsePreview: String = ""
    @Published var pulseSymbol: String = "checkmark.circle.fill"
    @Published var waveToken: Int = 0
    @Published var waveProgress: CGFloat = 0
    @Published var waveOpacity: Double = 0
    @Published var searchFocusRequestID: Int = 0

    var onCommitPaste: ((ClipboardEntry, Bool) -> Void)?
    var onPasteNextFromQueue: ((Bool) -> Void)?
    var onCreateNewBoard: ((UUID?) -> Void)?
    var onClearUnpinned: (() -> Void)?
    var onSaveImagePNG: ((ClipboardEntry) -> Void)?
    var onOpenURL: ((URL) -> Void)?
    var onRevealInPrism: ((String) -> Void)?
    var onCopyOCRText: ((String) -> Void)?
    var onCollapse: (() -> Void)?

    private var waveResetWorkItem: DispatchWorkItem?
    private var appIconCache: [String: NSImage] = [:]
    private let metaDateFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "yyyy-MM-dd HH:mm"
        return f
    }()

    var selectedEntry: ClipboardEntry? {
        guard let id = selectedEntryID else { return nil }
        for row in displayRows {
            if case .entry(let e, _) = row, e.id == id {
                return e
            }
        }
        return nil
    }

    func reload(preservingSelectionID: UUID? = nil) {
        let cfg = ThemeConfig.load()
        isAutoPasteActive = cfg.clipboardAutoPasteEnabled && ClipboardHistoryService.isAccessibilityTrusted(prompt: false)
        var boards: [String] = []
        for b in cfg.clipboardCustomBoards {
            let trimmed = b.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty && !boards.contains(trimmed) {
                boards.append(trimmed)
            }
        }
        for b in ClipboardHistoryService.shared.usedBoardNames() where !boards.contains(b) {
            boards.append(b)
        }
        availableBoards = boards

        if case .board(let activeBoard) = activeScope, !boards.contains(activeBoard) {
            activeScope = .all
        }

        let queued = ClipboardHistoryService.shared.pasteQueueEntries()
        pasteQueueEntries = queued
        var orderMap: [UUID: Int] = [:]
        orderMap.reserveCapacity(queued.count)
        for (idx, item) in queued.enumerated() {
            orderMap[item.id] = idx + 1
        }
        pasteQueueOrderByID = orderMap

        let all = ClipboardHistoryService.shared.allEntries(filter: searchText, scope: activeScope)
        pinnedEntries = all.filter(\.pinned)
        recentEntries = all.filter { !$0.pinned }

        var rows: [NotchDisplayRow] = []
        for (idx, item) in pinnedEntries.enumerated() {
            let badge = idx < 9 ? "⌥\(idx + 1)" : nil
            rows.append(.entry(item, shortcutBadge: badge))
        }
        if !pinnedEntries.isEmpty && !recentEntries.isEmpty {
            rows.append(.separator)
        }
        for (idx, item) in recentEntries.enumerated() {
            let badge = idx < 9 ? "⌘\(idx + 1)" : nil
            rows.append(.entry(item, shortcutBadge: badge))
        }
        displayRows = rows

        let preferredID = preservingSelectionID ?? selectedEntryID
        if let targetID = preferredID,
           rows.contains(where: { if case .entry(let e, _) = $0 { return e.id == targetID }; return false }) {
            selectEntry(id: targetID)
        } else if let firstID = rows.compactMap({ row -> UUID? in
            if case .entry(let e, _) = row { return e.id }
            return nil
        }).first {
            selectEntry(id: firstID)
        } else {
            selectedEntryID = nil
            previewImage = nil
        }

        let validIDs = Set(all.map(\.id))
        if rowThumbnails.count > 80 {
            rowThumbnails = rowThumbnails.filter { validIDs.contains($0.key) }
        }
        preloadRowThumbnails(for: all.prefix(36))
    }

    func selectEntry(id: UUID) {
        let changed = (selectedEntryID != id)
        selectedEntryID = id
        if changed || previewImage == nil {
            loadPreviewImageIfNeeded()
        }
    }

    func moveSelection(delta: Int) {
        let entryIDs: [UUID] = displayRows.compactMap { row in
            if case .entry(let e, _) = row { return e.id }
            return nil
        }
        guard !entryIDs.isEmpty else { return }
        let targetID: UUID
        if let currentID = selectedEntryID, let idx = entryIDs.firstIndex(of: currentID) {
            let nextIdx = max(0, min(entryIDs.count - 1, idx + delta))
            targetID = entryIDs[nextIdx]
        } else {
            targetID = delta > 0 ? entryIDs[0] : entryIDs[entryIDs.count - 1]
        }
        selectEntry(id: targetID)
        keyboardScrollTargetID = targetID
    }

    func setScope(_ scope: ClipboardFilterScope) {
        guard activeScope != scope else { return }
        activeScope = scope
        reload(preservingSelectionID: selectedEntryID)
    }

    func togglePin(entry: ClipboardEntry) {
        ClipboardHistoryService.shared.togglePin(id: entry.id)
        reload(preservingSelectionID: entry.id)
    }

    func toggleQueue(entry: ClipboardEntry) {
        if ClipboardHistoryService.shared.isInPasteQueue(id: entry.id) {
            ClipboardHistoryService.shared.removeFromPasteQueue(id: entry.id)
        } else {
            ClipboardHistoryService.shared.enqueueForSequentialPaste(id: entry.id)
        }
        reload(preservingSelectionID: entry.id)
    }

    func clearPasteQueue() {
        ClipboardHistoryService.shared.clearPasteQueue()
        reload(preservingSelectionID: selectedEntryID)
    }

    func setBoard(_ boardName: String?, for entry: ClipboardEntry) {
        ClipboardHistoryService.shared.setBoard(boardName, for: entry.id)
        reload(preservingSelectionID: entry.id)
    }

    func deleteEntry(_ entry: ClipboardEntry) {
        let entryIDs: [UUID] = displayRows.compactMap { row in
            if case .entry(let e, _) = row { return e.id }
            return nil
        }
        var nextID: UUID? = nil
        if let idx = entryIDs.firstIndex(of: entry.id) {
            if idx + 1 < entryIDs.count {
                nextID = entryIDs[idx + 1]
            } else if idx - 1 >= 0 {
                nextID = entryIDs[idx - 1]
            }
        }
        formattedJSONOverride.removeValue(forKey: entry.id)
        ClipboardHistoryService.shared.delete(id: entry.id)
        reload(preservingSelectionID: nextID)
    }

    func formatJSON(for entry: ClipboardEntry) {
        guard let pretty = entry.prettyPrintedJSON else { return }
        ClipboardHistoryService.shared.writePlainStringToPasteboard(pretty, suppressCapture: true)
        formattedJSONOverride[entry.id] = pretty
    }

    func triggerGlowWave() {
        waveResetWorkItem?.cancel()
        waveToken &+= 1
        waveProgress = 0.0
        waveOpacity = 0.92
        withAnimation(.easeOut(duration: 0.78)) {
            waveProgress = 1.0
            waveOpacity = 0.0
        }
        let reset = DispatchWorkItem { [weak self] in
            self?.waveProgress = 0.0
            self?.waveOpacity = 0.0
        }
        waveResetWorkItem = reset
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.82, execute: reset)
    }

    func clearTransientCaches() {
        previewImage = nil
        rowThumbnails.removeAll()
        formattedJSONOverride.removeAll()
    }

    func sourceAppIcon(for entry: ClipboardEntry) -> NSImage? {
        guard let bid = entry.sourceAppBundleID, !bid.isEmpty else { return nil }
        if let cached = appIconCache[bid] { return cached }
        guard let appURL = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bid) else { return nil }
        let icon = NSWorkspace.shared.icon(forFile: appURL.path)
        appIconCache[bid] = icon
        return icon
    }

    func metadataLines(for entry: ClipboardEntry) -> [String] {
        var lines: [String] = []
        if let app = entry.sourceAppName, !app.isEmpty {
            lines.append(L("来源应用: \(app)", "Source App: \(app)"))
        } else {
            lines.append(L("来源应用: 系统剪贴板", "Source: System Clipboard"))
        }
        var badges: [String] = []
        if entry.hasRichText { badges.append(L("富文本 RTF/HTML", "Rich Text (RTF/HTML)")) }
        if let board = entry.boardName, !board.isEmpty { badges.append(L("分组 #\(board)", "Board #\(board)")) }
        if !badges.isEmpty {
            lines.append(L("属性: \(badges.joined(separator: " · "))", "Tags: \(badges.joined(separator: " · "))"))
        }
        if let w = entry.imageWidth, let h = entry.imageHeight, w > 0, h > 0 {
            lines.append(L("尺寸: \(w)×\(h)", "Dimensions: \(w)×\(h)"))
        } else if entry.kind == .fileURLs {
            lines.append(L("项目数: \(entry.filePaths.count)", "Items: \(entry.filePaths.count)"))
        } else {
            lines.append(L("字符数: \(entry.text.count)", "Characters: \(entry.text.count)"))
        }
        let sizeStr = ByteCountFormatter.string(fromByteCount: Int64(entry.byteSize), countStyle: .file)
        lines.append(L("大小: \(sizeStr) · 复制 \(entry.copyCount) 次", "Size: \(sizeStr) · Copied \(entry.copyCount)×"))
        lines.append(L("最近复制: \(metaDateFormatter.string(from: entry.timestamp))", "Copied: \(metaDateFormatter.string(from: entry.timestamp))"))
        if let ocr = entry.ocrText?.trimmingCharacters(in: .whitespacesAndNewlines), !ocr.isEmpty {
            let compact = ocr.replacingOccurrences(of: "\n", with: " ")
            let clipped = compact.count > 88 ? String(compact.prefix(88)) + "…" : compact
            lines.append(L("OCR 识别: \(clipped)", "OCR Text: \(clipped)"))
        }
        return lines
    }

    private func loadPreviewImageIfNeeded() {
        guard let entry = selectedEntry,
              ClipboardHistoryService.previewMode(for: entry) == .image else {
            previewImage = nil
            return
        }
        previewImage = rowThumbnails[entry.id]
        let targetID = entry.id
        struct SendableImageBox: @unchecked Sendable { let image: NSImage? }
        DispatchQueue.global(qos: .userInitiated).async {
            let box = SendableImageBox(image: ClipboardHistoryService.shared.loadThumbnail(for: entry, maxPixelSize: 512))
            DispatchQueue.main.async { [weak self] in
                guard let self, self.selectedEntryID == targetID else { return }
                self.previewImage = box.image
            }
        }
    }

    private func preloadRowThumbnails(for items: ArraySlice<ClipboardEntry>) {
        struct SendableThumbBox: @unchecked Sendable { let image: NSImage }
        for entry in items where entry.kind == .image && rowThumbnails[entry.id] == nil {
            let entryID = entry.id
            DispatchQueue.global(qos: .userInitiated).async {
                guard let img = ClipboardHistoryService.shared.loadThumbnail(for: entry, maxPixelSize: 128) else { return }
                let box = SendableThumbBox(image: img)
                DispatchQueue.main.async { [weak self] in
                    guard let self else { return }
                    self.rowThumbnails[entryID] = box.image
                }
            }
        }
    }
}

// MARK: - Focusable Dark Notch Search Field (AppKit bridge for reliable IME + focus)

private struct NotchSearchField: NSViewRepresentable {
    @Binding var text: String
    let placeholder: String
    let focusRequestID: Int

    final class Coordinator: NSObject, NSSearchFieldDelegate {
        var parent: NotchSearchField
        var lastFocusRequestID: Int = -1

        init(_ parent: NotchSearchField) {
            self.parent = parent
        }

        func controlTextDidChange(_ obj: Notification) {
            guard let field = obj.object as? NSSearchField else { return }
            if parent.text != field.stringValue {
                parent.text = field.stringValue
            }
        }
    }

    func makeCoordinator() -> Coordinator {
        Coordinator(self)
    }

    func makeNSView(context: Context) -> NSSearchField {
        let field = NSSearchField()
        field.delegate = context.coordinator
        field.placeholderString = placeholder
        field.font = .systemFont(ofSize: 12)
        field.focusRingType = .none
        field.bezelStyle = .roundedBezel
        field.appearance = NSAppearance(named: .darkAqua)
        return field
    }

    func updateNSView(_ nsView: NSSearchField, context: Context) {
        context.coordinator.parent = self
        if nsView.stringValue != text {
            nsView.stringValue = text
        }
        if nsView.placeholderString != placeholder {
            nsView.placeholderString = placeholder
        }
        if context.coordinator.lastFocusRequestID != focusRequestID {
            context.coordinator.lastFocusRequestID = focusRequestID
            DispatchQueue.main.async {
                if let win = nsView.window, win.isKeyWindow {
                    win.makeFirstResponder(nsView)
                }
            }
        }
    }
}

// MARK: - SwiftUI Liquid Notch View

private struct NotchClipboardRootView: View {
    @ObservedObject var vm: NotchClipboardViewModel

    private var currentWidth: CGFloat {
        switch vm.state {
        case .idle:
            return vm.geometry.notchWidth + topEarRadius * 2
        case .copyPulse:
            return vm.geometry.pulseWidth(wingWidth: pulseWingWidth, earRadius: topEarRadius)
        case .expanded:
            return vm.geometry.expandedWidth(isPreviewVisible: vm.isPreviewVisible)
        }
    }

    /// Dynamically measures localized label & type badge so copyPulse stays symmetrical and never clips in any language
    private var pulseWingWidth: CGFloat {
        let copiedText = L("已复制", "Copied") as NSString
        let copiedSize = copiedText.size(withAttributes: [.font: NSFont.systemFont(ofSize: 11, weight: .semibold)])
        let leftContentWidth = 14 + 4 + ceil(copiedSize.width)

        let badgeText = vm.pulsePreview as NSString
        let badgeSize = badgeText.size(withAttributes: [.font: NSFont.monospacedSystemFont(ofSize: 10, weight: .bold)])
        let rightContentWidth = ceil(badgeSize.width) + 14

        let maxAllowedWing = max(68, floor((vm.geometry.canvasWidth - 40 - (vm.geometry.hasPhysicalNotch ? vm.geometry.notchWidth : 20) - 22) / 2.0))
        return min(maxAllowedWing, max(leftContentWidth, rightContentWidth) + 18)
    }

    private var currentHeight: CGFloat {
        switch vm.state {
        case .idle:
            return vm.geometry.notchHeight
        case .copyPulse:
            return vm.geometry.pulseHeight
        case .expanded:
            return vm.geometry.expandedHeight
        }
    }

    private var topEarRadius: CGFloat {
        switch vm.state {
        case .idle: return vm.geometry.hasPhysicalNotch ? 6 : 3
        case .copyPulse: return 11
        case .expanded: return 18
        }
    }

    private var bottomRadius: CGFloat {
        switch vm.state {
        case .idle: return vm.geometry.hasPhysicalNotch ? 10 : 3
        case .copyPulse: return 16
        case .expanded: return 22
        }
    }

    private var notchSpring: Animation {
        .spring(response: 0.36, dampingFraction: 0.78)
    }

    var body: some View {
        let shape = NotchShape(topEarRadius: topEarRadius, bottomRadius: bottomRadius)
        let openPerimeter = NotchOpenPerimeterShape(topEarRadius: topEarRadius, bottomRadius: bottomRadius)

        ZStack(alignment: .top) {
            Color.clear

            // Soft expanding liquid shimmer wave along the open-top notch perimeter (zero top-edge leak)
            if vm.waveOpacity > 0.001 {
                NotchOpenPerimeterShape(
                    topEarRadius: topEarRadius + vm.waveProgress * 4,
                    bottomRadius: bottomRadius + vm.waveProgress * 6
                )
                .stroke(
                    LinearGradient(
                        colors: [
                            Color(red: 0.42, green: 0.78, blue: 1.0).opacity(0.9),
                            Color(red: 0.65, green: 0.52, blue: 1.0).opacity(0.85),
                            Color(red: 0.35, green: 0.92, blue: 0.85).opacity(0.9)
                        ],
                        startPoint: .leading,
                        endPoint: .trailing
                    ),
                    lineWidth: max(1.2, 3.2 * (1.0 - vm.waveProgress * 0.55))
                )
                .frame(
                    width: currentWidth + vm.waveProgress * 22,
                    height: currentHeight + vm.waveProgress * 12
                )
                .blur(radius: 2.0 + vm.waveProgress * 5.5)
                .opacity(vm.waveOpacity)
                .allowsHitTesting(false)
            }

            // Main obsidian OLED notch body
            ZStack(alignment: .top) {
                shape
                    .fill(Color.black)
                    .overlay(
                        openPerimeter
                            .stroke(
                                LinearGradient(
                                    stops: [
                                        .init(color: Color.clear, location: 0.0),
                                        .init(color: Color.white.opacity(vm.state == .expanded ? 0.14 : (vm.state == .copyPulse ? 0.20 : 0.0)), location: 0.10),
                                        .init(color: Color.white.opacity(vm.state == .expanded ? 0.09 : 0.0), location: 1.0)
                                    ],
                                    startPoint: .top,
                                    endPoint: .bottom
                                ),
                                lineWidth: 0.85
                            )
                    )
                    .shadow(
                        color: Color.black.opacity(vm.state == .expanded ? 0.55 : (vm.state == .copyPulse ? 0.28 : 0.0)),
                        radius: vm.state == .expanded ? 22 : 6,
                        x: 0,
                        y: vm.state == .expanded ? 10 : 2
                    )

                // Content clipped smoothly to NotchShape
                ZStack(alignment: .top) {
                    if vm.state == .copyPulse {
                        copyPulseContent
                            .transition(.opacity.combined(with: .scale(scale: 0.94, anchor: .top)))
                    } else if vm.state == .expanded {
                        expandedDualPaneWorkspace
                            .transition(.opacity.combined(with: .scale(scale: 0.97, anchor: .top)))
                    }
                }
                .frame(width: currentWidth, height: currentHeight, alignment: .top)
                .clipShape(shape)
            }
            .frame(width: currentWidth, height: currentHeight, alignment: .top)
            .animation(notchSpring, value: vm.state)
            .animation(notchSpring, value: vm.isPreviewVisible)
            .animation(notchSpring, value: vm.geometry)
        }
        .frame(width: vm.geometry.canvasWidth, height: vm.geometry.canvasHeight, alignment: .top)
        .ignoresSafeArea()
        .preferredColorScheme(.dark)
    }

    // MARK: - Copy Pulse Wing Content

    private var copyPulseContent: some View {
        let wingW = pulseWingWidth
        let centerGap = vm.geometry.hasPhysicalNotch ? vm.geometry.notchWidth : 20
        return HStack(spacing: 0) {
            HStack(spacing: 4) {
                Image(systemName: vm.pulseSymbol)
                    .font(.system(size: 11.5, weight: .semibold))
                    .foregroundStyle(
                        LinearGradient(
                            colors: [Color(red: 0.45, green: 0.85, blue: 1.0), Color(red: 0.50, green: 0.95, blue: 0.78)],
                            startPoint: .topLeading,
                            endPoint: .bottomTrailing
                        )
                    )
                Text(L("已复制", "Copied"))
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundColor(.white.opacity(0.92))
                    .lineLimit(1)
                    .fixedSize(horizontal: true, vertical: false)
            }
            .frame(width: wingW, alignment: .center)

            Spacer(minLength: 0)
                .frame(width: centerGap)

            Text(vm.pulsePreview)
                .font(.system(size: 10, weight: .bold, design: .monospaced))
                .foregroundColor(.white.opacity(0.88))
                .lineLimit(1)
                .fixedSize(horizontal: true, vertical: false)
                .padding(.horizontal, 7)
                .padding(.vertical, 2)
                .background(Color.white.opacity(0.14), in: Capsule())
                .frame(width: wingW, alignment: .center)
        }
        .padding(.horizontal, topEarRadius)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .center)
    }

    // MARK: - Expanded Full-Parity Notch Dual-Pane Workspace

    private var expandedDualPaneWorkspace: some View {
        VStack(spacing: 0) {
            // Top hardware-notch clearance strip (keeps content cleanly below the physical camera cutout)
            Color.clear
                .frame(height: vm.geometry.hasPhysicalNotch ? max(vm.geometry.notchHeight + 4, 36) : 12)

            HStack(spacing: 0) {
                if vm.isPreviewVisible {
                    leftPreviewPane
                        .frame(width: 316)
                        .transition(.move(edge: .leading).combined(with: .opacity))

                    Rectangle()
                        .fill(Color.white.opacity(0.09))
                        .frame(width: 1)
                        .padding(.vertical, 8)
                }

                rightListPane
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            .padding(.horizontal, 18)
            .padding(.bottom, 10)
        }
    }

    // MARK: - Left Preview & Inspector Pane

    private var leftPreviewPane: some View {
        let entry = vm.selectedEntry
        let inQueue = entry.map { vm.pasteQueueOrderByID[$0.id] != nil } ?? false

        return VStack(alignment: .leading, spacing: 0) {
            // Top Action Icon Bar
            HStack(spacing: 6) {
                Spacer()
                previewIconButton(
                    symbol: inQueue ? "text.badge.checkmark" : "text.badge.plus",
                    tint: inQueue ? Color(red: 0.35, green: 0.72, blue: 1.0) : .white.opacity(0.62),
                    tooltip: L("加入 / 移出顺序粘贴队列 (⌘E)", "Toggle Sequential Paste Queue (⌘E)")
                ) {
                    if let entry { vm.toggleQueue(entry: entry) }
                }

                previewIconButton(
                    symbol: "doc.plaintext",
                    tint: .white.opacity(0.62),
                    tooltip: L("纯文本粘贴 / 复制 (⇧↩)", "Paste / Copy Plain Text (⇧↩)")
                ) {
                    if let entry { vm.onCommitPaste?(entry, true) }
                }

                previewIconButton(
                    symbol: entry?.pinned == true ? "pin.fill" : "pin",
                    tint: entry?.pinned == true ? Color.orange : .white.opacity(0.62),
                    tooltip: L("置顶 / 取消置顶 (⌥P)", "Pin / Unpin (⌥P)")
                ) {
                    if let entry { vm.togglePin(entry: entry) }
                }

                previewIconButton(
                    symbol: "doc.on.doc",
                    tint: .white.opacity(0.62),
                    tooltip: L("粘贴 / 复制当前项 (↩)", "Paste / Copy Selected (↩)")
                ) {
                    if let entry { vm.onCommitPaste?(entry, false) }
                }

                previewIconButton(
                    symbol: "trash",
                    tint: .white.opacity(0.62),
                    tooltip: L("删除当前项 (⌥⌫)", "Delete Selected (⌥⌫)")
                ) {
                    if let entry { vm.deleteEntry(entry) }
                }
            }
            .padding(.horizontal, 10)
            .padding(.top, 4)
            .padding(.bottom, 8)

            // Main Preview Content Area
            Group {
                if let entry {
                    if let hex = entry.detectedColorHex, let nsColor = Self.nsColor(fromHex: hex) {
                        VStack(spacing: 12) {
                            Spacer()
                            RoundedRectangle(cornerRadius: 14, style: .continuous)
                                .fill(Color(nsColor: nsColor))
                                .frame(width: 112, height: 112)
                                .overlay(
                                    RoundedRectangle(cornerRadius: 14, style: .continuous)
                                        .stroke(Color.white.opacity(0.26), lineWidth: 1)
                                )
                            Text(hex)
                                .font(.system(size: 14, weight: .semibold, design: .monospaced))
                                .foregroundColor(.white.opacity(0.92))
                            Spacer()
                        }
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                    } else if ClipboardHistoryService.previewMode(for: entry) == .image {
                        ZStack {
                            if let img = vm.previewImage {
                                Image(nsImage: img)
                                    .resizable()
                                    .aspectRatio(contentMode: .fit)
                                    .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                            } else {
                                ProgressView()
                                    .scaleEffect(0.75)
                            }
                        }
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        .padding(.horizontal, 10)
                    } else {
                        ScrollView(.vertical, showsIndicators: true) {
                            let bodyText: String = {
                                if let pretty = vm.formattedJSONOverride[entry.id] { return pretty }
                                return entry.kind == .fileURLs ? entry.filePaths.joined(separator: "\n") : entry.text
                            }()
                            Text(bodyText)
                                .font(.system(size: 12))
                                .foregroundColor(.white.opacity(0.90))
                                .textSelection(.enabled)
                                .frame(maxWidth: .infinity, alignment: .topLeading)
                                .padding(.horizontal, 10)
                                .padding(.vertical, 4)
                        }
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                    }
                } else {
                    VStack(spacing: 6) {
                        Image(systemName: "clipboard")
                            .font(.system(size: 20, weight: .light))
                            .foregroundColor(.white.opacity(0.28))
                        Text(L("当前筛选条件下暂无剪贴板历史", "No clipboard items match this filter"))
                            .font(.system(size: 11.5))
                            .foregroundColor(.white.opacity(0.45))
                            .multilineTextAlignment(.center)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .padding(.horizontal, 12)
                }
            }

            // Quick Content Actions Strip
            if let entry {
                quickActionsRow(for: entry)
            }

            Rectangle()
                .fill(Color.white.opacity(0.09))
                .frame(height: 1)
                .padding(.horizontal, 10)
                .padding(.vertical, 7)

            // Metadata Inspector Footer
            if let entry {
                HStack(alignment: .top, spacing: 8) {
                    VStack(alignment: .leading, spacing: 2.5) {
                        ForEach(vm.metadataLines(for: entry), id: \.self) { line in
                            Text(line)
                                .font(.system(size: 10.5))
                                .foregroundColor(.white.opacity(0.58))
                                .lineLimit(2)
                        }
                    }
                    Spacer(minLength: 4)
                    if let appIcon = vm.sourceAppIcon(for: entry) {
                        Image(nsImage: appIcon)
                            .resizable()
                            .aspectRatio(contentMode: .fit)
                            .frame(width: 18, height: 18)
                    }
                }
                .padding(.horizontal, 10)
                .padding(.bottom, 6)
                .frame(minHeight: 82, alignment: .topLeading)
            } else {
                Spacer().frame(height: 88)
            }
        }
        .padding(.trailing, 4)
    }

    @ViewBuilder
    private func quickActionsRow(for entry: ClipboardEntry) -> some View {
        let hasURL = entry.detectedURL != nil
        let hasJSON = entry.prettyPrintedJSON != nil
        let hasOCR = entry.kind == .image && !(entry.ocrText?.isEmpty ?? true)
        let isImage = entry.kind == .image
        let hasPath = entry.detectedLocalPath != nil

        if hasURL || hasJSON || hasOCR || isImage || hasPath {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 6) {
                    if let url = entry.detectedURL {
                        quickActionPill(title: L("在浏览器打开", "Open in Browser"), symbol: "safari") {
                            vm.onOpenURL?(url)
                        }
                    }
                    if hasJSON {
                        quickActionPill(title: L("格式化 JSON", "Format JSON"), symbol: "curlybraces") {
                            vm.formatJSON(for: entry)
                        }
                    }
                    if hasOCR, let ocr = entry.ocrText {
                        quickActionPill(title: L("复制图中文字", "Copy OCR Text"), symbol: "text.viewfinder") {
                            vm.onCopyOCRText?(ocr)
                        }
                    }
                    if isImage {
                        quickActionPill(title: L("另存 PNG…", "Save PNG…"), symbol: "square.and.arrow.down") {
                            vm.onSaveImagePNG?(entry)
                        }
                    }
                    if let path = entry.detectedLocalPath {
                        quickActionPill(title: L("在 Prism 定位", "Reveal in Prism"), symbol: "folder") {
                            vm.onRevealInPrism?(path)
                        }
                    }
                }
                .padding(.horizontal, 10)
                .padding(.top, 6)
            }
        }
    }

    private func quickActionPill(title: String, symbol: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 4) {
                Image(systemName: symbol)
                    .font(.system(size: 10, weight: .medium))
                Text(title)
                    .font(.system(size: 10.5, weight: .medium))
            }
            .foregroundColor(.white.opacity(0.88))
            .padding(.horizontal, 8)
            .padding(.vertical, 4)
            .background(Color.white.opacity(0.11), in: Capsule())
            .overlay(Capsule().stroke(Color.white.opacity(0.14), lineWidth: 0.6))
        }
        .buttonStyle(.plain)
    }

    private func previewIconButton(symbol: String, tint: Color, tooltip: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: 12, weight: .medium))
                .foregroundColor(tint)
                .frame(width: 24, height: 24)
                .background(Color.white.opacity(0.06), in: RoundedRectangle(cornerRadius: 6, style: .continuous))
        }
        .buttonStyle(.plain)
        .help(tooltip)
    }

    // MARK: - Right List Pane

    private var rightListPane: some View {
        VStack(spacing: 0) {
            // Header: Brand + Live Search + Preview Toggle
            HStack(spacing: 8) {
                Text(L("Prism 剪贴板", "Prism Clipboard"))
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundColor(.white.opacity(0.75))
                    .fixedSize()

                NotchSearchField(
                    text: Binding(
                        get: { vm.searchText },
                        set: { newVal in
                            vm.searchText = newVal
                            vm.reload(preservingSelectionID: vm.selectedEntryID)
                        }
                    ),
                    placeholder: L("搜索剪贴板历史 / 图片 OCR 文字…", "Search clipboard history & image OCR text…"),
                    focusRequestID: vm.searchFocusRequestID
                )
                .frame(height: 24)

                Button {
                    withAnimation(notchSpring) {
                        vm.isPreviewVisible.toggle()
                    }
                } label: {
                    Image(systemName: "sidebar.left")
                        .font(.system(size: 12.5, weight: .medium))
                        .foregroundColor(vm.isPreviewVisible ? Color(red: 0.45, green: 0.78, blue: 1.0) : .white.opacity(0.55))
                        .frame(width: 24, height: 24)
                        .background(Color.white.opacity(0.07), in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                }
                .buttonStyle(.plain)
                .help(L("显示 / 隐藏左侧预览面板", "Show / Hide Left Preview Pane"))
            }
            .padding(.horizontal, 10)
            .padding(.top, 4)
            .padding(.bottom, 7)

            // Filter & Pinboard Pill Strip
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 5) {
                    filterPill(title: L("全部", "All"), scope: .all)
                    filterPill(title: L("置顶", "Pin"), scope: .pinned)
                    filterPill(title: L("文本", "Text"), scope: .text)
                    filterPill(title: L("图片", "Images"), scope: .image)
                    filterPill(title: L("文件", "Files"), scope: .files)

                    ForEach(vm.availableBoards, id: \.self) { board in
                        filterPill(title: "#\(board)", scope: .board(board))
                    }

                    Button {
                        vm.onCreateNewBoard?(nil)
                    } label: {
                        Text(L("+ 分组", "+ Board"))
                            .font(.system(size: 10.5, weight: .medium))
                            .foregroundColor(.white.opacity(0.68))
                            .padding(.horizontal, 8)
                            .padding(.vertical, 3.5)
                            .background(Color.white.opacity(0.07), in: Capsule())
                    }
                    .buttonStyle(.plain)
                }
                .padding(.horizontal, 10)
            }
            .frame(height: 24)
            .padding(.bottom, 5)

            // Conditional Sequential Paste Queue Bar
            if !vm.pasteQueueEntries.isEmpty {
                HStack(spacing: 6) {
                    let head = vm.pasteQueueEntries[0].previewLine
                    let clipped = head.count > 26 ? String(head.prefix(26)) + "…" : head
                    Text(L("顺序队列 (\(vm.pasteQueueEntries.count)) · 下一项: \(clipped)", "Paste Queue (\(vm.pasteQueueEntries.count)) · Next: \(clipped)"))
                        .font(.system(size: 10.5, weight: .medium))
                        .foregroundColor(.white.opacity(0.90))
                        .lineLimit(1)
                    Spacer(minLength: 4)
                    Button(L("粘贴下一项", "Paste Next")) {
                        let shiftHeld = NSEvent.modifierFlags.contains(.shift)
                        vm.onPasteNextFromQueue?(shiftHeld)
                    }
                    .buttonStyle(.plain)
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundColor(.black)
                    .padding(.horizontal, 7)
                    .padding(.vertical, 3)
                    .background(Color(red: 0.45, green: 0.78, blue: 1.0), in: Capsule())

                    Button(L("清空", "Clear")) {
                        vm.clearPasteQueue()
                    }
                    .buttonStyle(.plain)
                    .font(.system(size: 10, weight: .medium))
                    .foregroundColor(.white.opacity(0.70))
                    .padding(.horizontal, 6)
                    .padding(.vertical, 3)
                    .background(Color.white.opacity(0.10), in: Capsule())
                }
                .padding(.horizontal, 8)
                .padding(.vertical, 5)
                .background(Color(red: 0.25, green: 0.55, blue: 0.95).opacity(0.22), in: RoundedRectangle(cornerRadius: 7, style: .continuous))
                .padding(.horizontal, 10)
                .padding(.bottom, 5)
            }

            // Scrollable High-Density Entry List
            ScrollViewReader { proxy in
                ScrollView(.vertical, showsIndicators: true) {
                    LazyVStack(spacing: 2) {
                        ForEach(vm.displayRows) { row in
                            switch row {
                            case .separator:
                                Rectangle()
                                    .fill(Color.white.opacity(0.10))
                                    .frame(height: 1)
                                    .padding(.horizontal, 8)
                                    .padding(.vertical, 4)
                            case .entry(let entry, let badge):
                                entryRowView(entry: entry, shortcutBadge: badge)
                                    .id(entry.id)
                            }
                        }
                    }
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                }
                .onChange(of: vm.keyboardScrollTargetID) { _, newID in
                    if let newID {
                        proxy.scrollTo(newID)
                        vm.keyboardScrollTargetID = nil
                    }
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)

            Rectangle()
                .fill(Color.white.opacity(0.09))
                .frame(height: 1)
                .padding(.horizontal, 8)
                .padding(.top, 5)
                .padding(.bottom, 5)

            // Bottom Footer Action Bar (matching original shortcuts)
            HStack(spacing: 12) {
                footerActionButton(title: L("置顶", "Pin"), shortcut: "⌥P") {
                    if let entry = vm.selectedEntry { vm.togglePin(entry: entry) }
                }
                footerActionButton(title: L("入队", "Queue"), shortcut: "⌘E") {
                    if let entry = vm.selectedEntry { vm.toggleQueue(entry: entry) }
                }
                footerActionButton(title: L("删除", "Delete"), shortcut: "⌥⌫") {
                    if let entry = vm.selectedEntry { vm.deleteEntry(entry) }
                }
                Spacer(minLength: 8)
                footerActionButton(title: L("清空未置顶", "Clear Unpinned"), shortcut: "⌥⌘⌫") {
                    vm.onClearUnpinned?()
                }
            }
            .padding(.horizontal, 10)
            .padding(.bottom, 4)
        }
        .padding(.leading, 4)
    }

    private func filterPill(title: String, scope: ClipboardFilterScope) -> some View {
        let isActive = (vm.activeScope == scope)
        return Button {
            vm.setScope(scope)
        } label: {
            Text(title)
                .font(.system(size: 10.5, weight: isActive ? .semibold : .regular))
                .foregroundColor(isActive ? Color(red: 0.45, green: 0.78, blue: 1.0) : .white.opacity(0.68))
                .padding(.horizontal, 9)
                .padding(.vertical, 3.5)
                .background(
                    isActive
                        ? Color(red: 0.25, green: 0.55, blue: 1.0).opacity(0.24)
                        : Color.white.opacity(0.08),
                    in: Capsule()
                )
        }
        .buttonStyle(.plain)
    }

    private func entryRowView(entry: ClipboardEntry, shortcutBadge: String?) -> some View {
        let isSelected = (vm.selectedEntryID == entry.id)
        let autoPasteOn = vm.isAutoPasteActive

        return HStack(spacing: 6) {
            if entry.pinned {
                Image(systemName: "pin.fill")
                    .font(.system(size: 9.5, weight: .semibold))
                    .foregroundColor(.orange)
                    .frame(width: 12)
            }

            if entry.kind == .image {
                Group {
                    if let thumb = vm.rowThumbnails[entry.id] {
                        Image(nsImage: thumb)
                            .resizable()
                            .aspectRatio(contentMode: .fill)
                    } else {
                        Image(systemName: "photo")
                            .font(.system(size: 12))
                            .foregroundColor(.white.opacity(0.45))
                    }
                }
                .frame(width: 46, height: 30)
                .background(Color.white.opacity(0.06))
                .clipShape(RoundedRectangle(cornerRadius: 4, style: .continuous))
            } else if let hex = entry.detectedColorHex, let color = Self.nsColor(fromHex: hex) {
                RoundedRectangle(cornerRadius: 3, style: .continuous)
                    .fill(Color(nsColor: color))
                    .frame(width: 12, height: 12)
                    .overlay(RoundedRectangle(cornerRadius: 3, style: .continuous).stroke(Color.white.opacity(0.35), lineWidth: 0.5))
            } else if entry.kind == .fileURLs {
                Image(systemName: "doc.on.doc")
                    .font(.system(size: 11))
                    .foregroundColor(.white.opacity(0.60))
                    .frame(width: 13)
            }

            Text(entry.previewLine)
                .font(.system(size: 12, weight: .regular))
                .foregroundColor(isSelected ? .white : .white.opacity(0.86))
                .lineLimit(1)
                .truncationMode(.middle)
                .frame(maxWidth: .infinity, alignment: .leading)

            // Trailing badges: Q#, RTF, OCR, #Board, shortcut
            HStack(spacing: 4) {
                if let qNum = vm.pasteQueueOrderByID[entry.id] {
                    miniBadge("Q\(qNum)", color: Color(red: 0.35, green: 0.72, blue: 1.0))
                }
                if entry.hasRichText {
                    miniBadge("RTF", color: Color(red: 0.74, green: 0.52, blue: 1.0))
                }
                if entry.kind == .image, let ocr = entry.ocrText, !ocr.isEmpty {
                    miniBadge("OCR", color: Color(red: 0.32, green: 0.86, blue: 0.82))
                }
                if let board = entry.boardName, !board.isEmpty {
                    let clipped = board.count > 8 ? String(board.prefix(8)) + "…" : board
                    miniBadge("#\(clipped)", color: .white.opacity(0.65))
                }
                if let shortcutBadge {
                    Text(shortcutBadge)
                        .font(.system(size: 10.5, weight: .medium, design: .monospaced))
                        .foregroundColor(isSelected ? .white.opacity(0.85) : .white.opacity(0.42))
                        .frame(minWidth: 22, alignment: .trailing)
                }
            }
            .fixedSize()
        }
        .padding(.horizontal, 8)
        .frame(height: entry.kind == .image ? 38 : 27)
        .background(
            RoundedRectangle(cornerRadius: 7, style: .continuous)
                .fill(isSelected ? Color(red: 0.22, green: 0.48, blue: 0.92).opacity(0.36) : Color.clear)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 7, style: .continuous)
                .stroke(isSelected ? Color(red: 0.45, green: 0.75, blue: 1.0).opacity(0.32) : Color.clear, lineWidth: 0.7)
        )
        .contentShape(Rectangle())
        .onHover { inside in
            if inside && vm.selectedEntryID != entry.id {
                vm.selectEntry(id: entry.id)
            }
        }
        .onTapGesture {
            let shiftHeld = NSEvent.modifierFlags.contains(.shift)
            vm.onCommitPaste?(entry, shiftHeld)
        }
        .contextMenu {
            Button(autoPasteOn ? L("直接粘贴 (↩)", "Auto-Paste (↩)") : L("复制 (↩)", "Copy (↩)")) {
                vm.onCommitPaste?(entry, false)
            }
            Button(autoPasteOn ? L("纯文本粘贴 (⇧↩)", "Paste Plain Text (⇧↩)") : L("以纯文本复制 (⇧↩)", "Copy Plain Text (⇧↩)")) {
                vm.onCommitPaste?(entry, true)
            }
            let inQueue = (vm.pasteQueueOrderByID[entry.id] != nil)
            Button(inQueue ? L("移出顺序粘贴队列 (⌘E)", "Remove from Paste Queue (⌘E)") : L("加入顺序粘贴队列 (⌘E)", "Add to Paste Queue (⌘E)")) {
                vm.toggleQueue(entry: entry)
            }
            Divider()
            Button(entry.pinned ? L("取消置顶 (⌥P)", "Unpin (⌥P)") : L("置顶 (⌥P)", "Pin (⌥P)")) {
                vm.togglePin(entry: entry)
            }
            Menu(L("移动到分组…", "Move to Board…")) {
                ForEach(vm.availableBoards, id: \.self) { board in
                    Button {
                        vm.setBoard(board, for: entry)
                    } label: {
                        if entry.boardName == board {
                            Label("#\(board)", systemImage: "checkmark")
                        } else {
                            Text("#\(board)")
                        }
                    }
                }
                if !vm.availableBoards.isEmpty {
                    Divider()
                }
                if entry.boardName != nil {
                    Button(L("移出当前分组", "Remove from Board")) {
                        vm.setBoard(nil, for: entry)
                    }
                }
                Button(L("新建分组…", "New Board…")) {
                    vm.onCreateNewBoard?(entry.id)
                }
            }
            Divider()
            Button(role: .destructive) {
                vm.deleteEntry(entry)
            } label: {
                Text(L("删除 (⌥⌫)", "Delete (⌥⌫)"))
            }
        }
    }

    private func miniBadge(_ text: String, color: Color) -> some View {
        Text(text)
            .font(.system(size: 9, weight: .semibold, design: .monospaced))
            .foregroundColor(color)
            .padding(.horizontal, 4)
            .padding(.vertical, 1.5)
            .background(color.opacity(0.16), in: RoundedRectangle(cornerRadius: 3.5, style: .continuous))
    }

    private func footerActionButton(title: String, shortcut: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 4) {
                Text(title)
                    .font(.system(size: 11, weight: .medium))
                    .foregroundColor(.white.opacity(0.85))
                Text(shortcut)
                    .font(.system(size: 10.5, weight: .medium, design: .monospaced))
                    .foregroundColor(.white.opacity(0.42))
            }
        }
        .buttonStyle(.plain)
    }

    private static func nsColor(fromHex hex: String) -> NSColor? {
        var cleaned = hex.trimmingCharacters(in: .whitespacesAndNewlines)
        if cleaned.hasPrefix("#") { cleaned.removeFirst() }
        if cleaned.count == 3 {
            cleaned = cleaned.map { "\($0)\($0)" }.joined()
        }
        guard cleaned.count == 6 || cleaned.count == 8, let val = UInt64(cleaned, radix: 16) else { return nil }
        if cleaned.count == 6 {
            let r = CGFloat((val >> 16) & 0xFF) / 255.0
            let g = CGFloat((val >> 8) & 0xFF) / 255.0
            let b = CGFloat(val & 0xFF) / 255.0
            return NSColor(srgbRed: r, green: g, blue: b, alpha: 1.0)
        } else {
            let r = CGFloat((val >> 24) & 0xFF) / 255.0
            let g = CGFloat((val >> 16) & 0xFF) / 255.0
            let b = CGFloat((val >> 8) & 0xFF) / 255.0
            let a = CGFloat(val & 0xFF) / 255.0
            return NSColor(srgbRed: r, green: g, blue: b, alpha: a)
        }
    }
}

// MARK: - Singleton Overlay Controller

@MainActor
public final class NotchClipboardController {
    public static let shared = NotchClipboardController()

    private let viewModel = NotchClipboardViewModel()
    private var panel: NotchOverlayPanel?
    private var hostingView: NSHostingView<NotchClipboardRootView>?
    private var isRunning = false
    private var isPresentingModalDialog = false
    private var pointerHasEnteredExpandedBody = false

    private weak var previousFrontmostApp: NSRunningApplication?

    private var globalMouseMoveMonitor: Any?
    private var localMouseMoveMonitor: Any?
    private var globalMouseDownMonitor: Any?
    private var localMouseDownMonitor: Any?
    private var globalKeyDownMonitor: Any?
    private var localKeyDownMonitor: Any?

    private var screenObserver: NSObjectProtocol?
    private var clipboardUpdateObserver: NSObjectProtocol?
    private var clipboardCaptureObserver: NSObjectProtocol?
    private var localeObserver: NSObjectProtocol?

    private var hoverExpandWorkItem: DispatchWorkItem?
    private var hoverCollapseWorkItem: DispatchWorkItem?
    private var pulseRetractWorkItem: DispatchWorkItem?
    private var isCursorInHotZone = false

    private let hoverExpandDelay: TimeInterval = 0.18
    private let hoverCollapseGrace: TimeInterval = 0.22
    private let copyPulseDuration: TimeInterval = 0.85

    private init() {
        wireViewModelCallbacks()
    }

    public var isEnabled: Bool { isRunning }

    public func setEnabled(_ enabled: Bool) {
        if enabled {
            start()
        } else {
            stop()
        }
    }

    public func start() {
        guard !isRunning else { return }
        isRunning = true

        let geo = NotchScreenGeometry.resolve()
        viewModel.geometry = geo
        viewModel.state = .idle
        viewModel.reload(preservingSelectionID: nil)

        let overlayPanel = NotchOverlayPanel(frame: geo.canvasFrame)
        let host = NSHostingView(rootView: NotchClipboardRootView(vm: viewModel))
        host.frame = NSRect(origin: .zero, size: geo.canvasFrame.size)
        host.autoresizingMask = [.width, .height]
        overlayPanel.contentView = host
        overlayPanel.orderFrontRegardless()

        self.panel = overlayPanel
        self.hostingView = host

        installNotifications()
        installMouseMonitors()
    }

    public func stop() {
        guard isRunning else { return }
        isRunning = false

        cancelAllTimers()
        removeKeyMonitors()
        removeMouseMonitors()
        removeNotifications()

        viewModel.state = .idle
        viewModel.searchText = ""
        viewModel.clearTransientCaches()
        previousFrontmostApp = nil
        panel?.allowsKeyWindow = false
        panel?.orderOut(nil)
        panel?.contentView = nil
        panel = nil
        hostingView = nil
    }

    public func toggleExpanded() {
        if !isRunning {
            start()
        }
        if viewModel.state == .expanded {
            collapse()
        } else {
            expand(viaHover: false)
        }
    }

    public func expand(viaHover: Bool = false) {
        guard isRunning else { return }
        cancelAllTimers()

        if let front = NSWorkspace.shared.frontmostApplication,
           front.bundleIdentifier != Bundle.main.bundleIdentifier {
            previousFrontmostApp = front
        }

        repositionForActiveScreenIfNeeded(preferMouseScreen: true)
        ClipboardHistoryService.shared.pollPasteboard()
        viewModel.searchText = ""
        viewModel.reload(preservingSelectionID: nil)
        pointerHasEnteredExpandedBody = viaHover

        panel?.allowsKeyWindow = true
        panel?.ignoresMouseEvents = false
        panel?.orderFrontRegardless()
        panel?.makeKey()

        viewModel.state = .expanded
        viewModel.searchFocusRequestID &+= 1
        installKeyMonitors()
    }

    public func collapse() {
        guard isRunning else { return }
        cancelAllTimers()
        removeKeyMonitors()
        pointerHasEnteredExpandedBody = false
        viewModel.state = .idle
        viewModel.searchText = ""
        viewModel.clearTransientCaches()
        panel?.allowsKeyWindow = false
        panel?.ignoresMouseEvents = true
        previousFrontmostApp = nil
    }

    // MARK: - Private Wiring

    private func wireViewModelCallbacks() {
        viewModel.onCommitPaste = { [weak self] entry, plainText in
            self?.commitPaste(entry, plainText: plainText)
        }
        viewModel.onPasteNextFromQueue = { [weak self] plainText in
            self?.pasteNextFromQueue(plainText: plainText)
        }
        viewModel.onCreateNewBoard = { [weak self] assignEntryID in
            self?.promptForNewBoardName(assignEntryID: assignEntryID)
        }
        viewModel.onClearUnpinned = { [weak self] in
            self?.confirmClearUnpinned()
        }
        viewModel.onSaveImagePNG = { [weak self] entry in
            self?.saveImagePNG(entry)
        }
        viewModel.onOpenURL = { [weak self] url in
            self?.collapse()
            NSWorkspace.shared.open(url)
        }
        viewModel.onRevealInPrism = { [weak self] path in
            self?.collapse()
            let url = URL(fileURLWithPath: path)
            let target = url.pathExtension.lowercased() == "prismaddon" ? url.deletingLastPathComponent() : url
            NSApp.delegate?.application?(NSApp, open: [target])
        }
        viewModel.onCopyOCRText = { [weak self] ocr in
            guard let self else { return }
            let targetApp = self.previousFrontmostApp
            ClipboardHistoryService.shared.writePlainStringToPasteboard(ocr, suppressCapture: true)
            self.collapse()
            self.scheduleAutoPasteIfSafe(targetApp: targetApp)
        }
        viewModel.onCollapse = { [weak self] in
            self?.collapse()
        }
    }

    private func scheduleAutoPasteIfSafe(targetApp: NSRunningApplication?) {
        let cfg = ThemeConfig.load()
        guard cfg.clipboardAutoPasteEnabled,
              ClipboardHistoryService.isAccessibilityTrusted(prompt: false),
              let targetApp,
              !targetApp.isTerminated else {
            return
        }
        let targetPID = targetApp.processIdentifier
        let ignoreSensitive = cfg.clipboardIgnoreSensitiveApps
        targetApp.activate(options: [])
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.08) {
            guard !targetApp.isTerminated else { return }
            guard !IsSecureEventInputEnabled() else { return }
            let front = NSWorkspace.shared.frontmostApplication
            guard ClipboardHistoryService.shouldEmitAutoPaste(
                targetPID: targetPID,
                currentFrontmostPID: front?.processIdentifier,
                frontmostBundleID: front?.bundleIdentifier,
                ignoreSensitiveApps: ignoreSensitive
            ) else {
                return
            }
            ClipboardHistoryService.simulateCommandV()
        }
    }

    private func commitPaste(_ entry: ClipboardEntry, plainText: Bool) {
        let targetApp = previousFrontmostApp
        collapse()
        ClipboardHistoryService.shared.copyToPasteboardAsync(entry, plainText: plainText) { [weak self] in
            self?.scheduleAutoPasteIfSafe(targetApp: targetApp)
        }
    }

    private func pasteNextFromQueue(plainText: Bool) {
        guard let next = ClipboardHistoryService.shared.popNextFromPasteQueue(copyToPasteboard: false, plainText: plainText) else {
            return
        }
        let targetApp = previousFrontmostApp
        collapse()
        ClipboardHistoryService.shared.copyToPasteboardAsync(next, plainText: plainText) { [weak self] in
            self?.scheduleAutoPasteIfSafe(targetApp: targetApp)
        }
    }

    private func runModalSafely<T>(_ body: () -> T) -> T {
        isPresentingModalDialog = true
        hoverCollapseWorkItem?.cancel()
        hoverCollapseWorkItem = nil
        let originalLevel = panel?.level
        panel?.level = .normal
        NSApp.activate(ignoringOtherApps: true)
        defer {
            if let originalLevel {
                panel?.level = originalLevel
            }
            isPresentingModalDialog = false
            if viewModel.state == .expanded {
                panel?.orderFrontRegardless()
                panel?.makeKey()
            }
        }
        return body()
    }

    private func promptForNewBoardName(assignEntryID: UUID?) {
        let input = NSTextField(frame: NSRect(x: 0, y: 0, width: 240, height: 24))
        input.placeholderString = L("分组名称", "Board Name")
        let resp: NSApplication.ModalResponse = runModalSafely {
            let alert = NSAlert()
            alert.messageText = L("新建剪贴板收藏分组", "New Clipboard Pinboard")
            alert.informativeText = L("输入分组名称（例如：工作、代码片段、常用地址、配色）：", "Enter a pinboard name (e.g., Work, Snippets, Links, Colors):")
            alert.addButton(withTitle: L("创建", "Create"))
            alert.addButton(withTitle: L("取消", "Cancel"))
            alert.accessoryView = input
            alert.window.level = .floating
            alert.window.initialFirstResponder = input
            return alert.runModal()
        }
        guard resp == .alertFirstButtonReturn else { return }
        let name = input.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { return }
        ThemeConfig.update { cfg in
            if !cfg.clipboardCustomBoards.contains(name) {
                cfg.clipboardCustomBoards.append(name)
            }
        }
        if let assignEntryID {
            ClipboardHistoryService.shared.setBoard(name, for: assignEntryID)
            viewModel.reload(preservingSelectionID: assignEntryID)
        } else {
            viewModel.activeScope = .board(name)
            viewModel.reload(preservingSelectionID: nil)
        }
    }

    private func confirmClearUnpinned() {
        let count = viewModel.recentEntries.count
        guard count > 0 else { return }
        let resp: NSApplication.ModalResponse = runModalSafely {
            let alert = NSAlert()
            alert.alertStyle = .warning
            alert.messageText = L("确认清空全部未置顶的 \(count) 条剪贴板历史？", "Clear all \(count) unpinned clipboard entries?")
            alert.informativeText = L("已置顶项会保留，此操作无法撤销。", "Pinned entries will be kept. This action cannot be undone.")
            alert.addButton(withTitle: L("清空", "Clear"))
            alert.addButton(withTitle: L("取消", "Cancel"))
            return alert.runModal()
        }
        guard resp == .alertFirstButtonReturn else { return }
        ClipboardHistoryService.shared.clearUnpinned()
        viewModel.reload(preservingSelectionID: nil)
    }

    private func saveImagePNG(_ entry: ClipboardEntry) {
        let timestamp = Int(entry.timestamp.timeIntervalSince1970)
        ClipboardHistoryService.shared.loadImageDataAsync(for: entry) { [weak self] data in
            guard let self, let data else { return }
            let chosenURL: URL? = self.runModalSafely {
                let savePanel = NSSavePanel()
                savePanel.level = .floating
                savePanel.title = L("另存剪贴板图片为 PNG", "Save Clipboard Image as PNG")
                savePanel.allowedContentTypes = [.png]
                savePanel.nameFieldStringValue = "Clipboard-\(timestamp).png"
                return savePanel.runModal() == .OK ? savePanel.url : nil
            }
            if let url = chosenURL {
                try? data.write(to: url, options: .atomic)
            }
        }
    }

    private static func pulseTypeBadge(for entry: ClipboardEntry?, fallbackKind: ClipboardEntryKind) -> (symbol: String, badge: String) {
        let kind = entry?.kind ?? fallbackKind
        switch kind {
        case .image:
            return ("photo.fill", "PNG")
        case .fileURLs:
            guard let paths = entry?.filePaths, !paths.isEmpty else {
                return ("doc.on.doc.fill", "FILE")
            }
            if paths.count == 1 {
                let path = paths[0]
                var isDir: ObjCBool = false
                if FileManager.default.fileExists(atPath: path, isDirectory: &isDir), isDir.boolValue {
                    let ext = URL(fileURLWithPath: path).pathExtension.uppercased()
                    if ext == "APP" { return ("app.fill", "APP") }
                    return ("folder.fill", "DIR")
                }
                let rawExt = URL(fileURLWithPath: path).pathExtension.uppercased()
                let normalized = (rawExt == "JPEG") ? "JPG" : rawExt
                if !normalized.isEmpty {
                    let shortExt = normalized.count > 5 ? String(normalized.prefix(5)) : normalized
                    let imgExts: Set<String> = ["JPG", "PNG", "GIF", "WEBP", "HEIC", "TIFF", "BMP", "SVG", "PSD"]
                    let sym = imgExts.contains(shortExt) ? "photo.fill" : "doc.fill"
                    return (sym, shortExt)
                }
                return ("doc.fill", "FILE")
            } else {
                let exts = Set(paths.map { path -> String in
                    let raw = URL(fileURLWithPath: path).pathExtension.uppercased()
                    return raw == "JPEG" ? "JPG" : raw
                }.filter { !$0.isEmpty })
                if exts.count == 1, let only = exts.first, only.count <= 4 {
                    return ("doc.on.doc.fill", "\(paths.count)×\(only)")
                }
                return ("doc.on.doc.fill", "\(paths.count) FILE")
            }
        case .text:
            if entry?.detectedColorHex != nil {
                return ("paintpalette.fill", "HEX")
            }
            if entry?.detectedURL != nil {
                return ("link", "URL")
            }
            if entry?.prettyPrintedJSON != nil {
                return ("curlybraces", "JSON")
            }
            if entry?.hasRichText == true {
                return ("doc.richtext.fill", "RTF")
            }
            return ("checkmark.circle.fill", "TXT")
        }
    }

    private func handleCapturedNewEntry(notification: Notification) {
        guard isRunning else { return }
        let kindRaw = (notification.userInfo?["kind"] as? String) ?? ClipboardEntryKind.text.rawValue
        let entry = notification.userInfo?["entry"] as? ClipboardEntry
        let fallbackKind = ClipboardEntryKind(rawValue: kindRaw) ?? .text
        let badgeInfo = Self.pulseTypeBadge(for: entry, fallbackKind: fallbackKind)
        viewModel.pulseSymbol = badgeInfo.symbol
        viewModel.pulsePreview = badgeInfo.badge

        viewModel.reload(preservingSelectionID: viewModel.selectedEntryID)
        panel?.orderFrontRegardless()
        viewModel.triggerGlowWave()

        if viewModel.state == .expanded {
            // Already expanded: shimmer ripple + live refresh only, never interrupt browsing
            return
        }

        pulseRetractWorkItem?.cancel()
        panel?.allowsKeyWindow = false
        panel?.ignoresMouseEvents = true
        viewModel.state = .copyPulse

        let retract = DispatchWorkItem { [weak self] in
            guard let self, self.viewModel.state == .copyPulse else { return }
            self.viewModel.state = .idle
        }
        pulseRetractWorkItem = retract
        DispatchQueue.main.asyncAfter(deadline: .now() + copyPulseDuration, execute: retract)
    }

    // MARK: - Multi-Screen Geometry

    private func repositionForActiveScreenIfNeeded(preferMouseScreen: Bool) {
        let targetScreen: NSScreen?
        if preferMouseScreen {
            let mouseLoc = NSEvent.mouseLocation
            targetScreen = NSScreen.screens.first(where: { $0.frame.contains(mouseLoc) })
                ?? NSScreen.screens.first(where: { $0.safeAreaInsets.top > 0 })
                ?? NSScreen.main
        } else {
            targetScreen = NSScreen.screens.first(where: { $0.safeAreaInsets.top > 0 }) ?? NSScreen.main
        }

        let newGeo = NotchScreenGeometry.resolve(for: targetScreen)
        guard newGeo != viewModel.geometry else { return }
        viewModel.geometry = newGeo
        // Only update fixed canvas frame when screen parameters or active screen actually change (never during animation)
        panel?.setFrame(newGeo.canvasFrame, display: false)
    }

    // MARK: - Event Monitors & Keyboard Shortcuts

    private func installMouseMonitors() {
        removeMouseMonitors()

        globalMouseMoveMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.mouseMoved, .leftMouseDragged]) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.handlePointerMoved()
            }
        }
        localMouseMoveMonitor = NSEvent.addLocalMonitorForEvents(matching: [.mouseMoved, .leftMouseDragged]) { [weak self] event in
            Task { @MainActor [weak self] in
                self?.handlePointerMoved()
            }
            return event
        }

        globalMouseDownMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.handleMouseDown()
            }
        }
        localMouseDownMonitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { [weak self] event in
            Task { @MainActor [weak self] in
                self?.handleMouseDown()
            }
            return event
        }
    }

    private func removeMouseMonitors() {
        if let m = globalMouseMoveMonitor { NSEvent.removeMonitor(m); globalMouseMoveMonitor = nil }
        if let m = localMouseMoveMonitor { NSEvent.removeMonitor(m); localMouseMoveMonitor = nil }
        if let m = globalMouseDownMonitor { NSEvent.removeMonitor(m); globalMouseDownMonitor = nil }
        if let m = localMouseDownMonitor { NSEvent.removeMonitor(m); localMouseDownMonitor = nil }
    }

    private func installKeyMonitors() {
        removeKeyMonitors()
        globalKeyDownMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.keyDown]) { [weak self] event in
            if event.keyCode == 53 {
                Task { @MainActor [weak self] in
                    guard let self, !self.isPresentingModalDialog else { return }
                    self.collapse()
                }
            }
        }
        localKeyDownMonitor = NSEvent.addLocalMonitorForEvents(matching: [.keyDown]) { [weak self] event in
            guard let self, !self.isPresentingModalDialog, self.viewModel.state == .expanded else { return event }
            if self.handleKeyDownEvent(event) {
                return nil
            }
            return event
        }
    }

    private func removeKeyMonitors() {
        if let m = globalKeyDownMonitor { NSEvent.removeMonitor(m); globalKeyDownMonitor = nil }
        if let m = localKeyDownMonitor { NSEvent.removeMonitor(m); localKeyDownMonitor = nil }
    }

    private func handleKeyDownEvent(_ event: NSEvent) -> Bool {
        let mods = event.modifierFlags.intersection([.command, .option, .control, .shift])

        // Respect CJK IME composition before intercepting Esc / Return / Arrows
        if let textView = panel?.firstResponder as? NSTextView, textView.hasMarkedText() {
            return false
        }

        // Esc closes expanded notch
        if event.keyCode == 53 {
            collapse()
            return true
        }
        // ⇧Return plain-text paste
        if mods == .shift && (event.keyCode == 36 || event.keyCode == 76) {
            if let entry = viewModel.selectedEntry {
                commitPaste(entry, plainText: true)
            }
            return true
        }
        // Return paste
        if mods.isEmpty && (event.keyCode == 36 || event.keyCode == 76) {
            if let entry = viewModel.selectedEntry {
                commitPaste(entry, plainText: false)
            }
            return true
        }
        // Down / Up selection navigation
        if event.keyCode == 125 {
            viewModel.moveSelection(delta: 1)
            return true
        }
        if event.keyCode == 126 {
            viewModel.moveSelection(delta: -1)
            return true
        }
        // ⌘E toggle paste queue
        if mods == .command && event.charactersIgnoringModifiers?.lowercased() == "e" {
            if let entry = viewModel.selectedEntry {
                viewModel.toggleQueue(entry: entry)
            }
            return true
        }
        // ⌥P toggle pin
        if mods == .option && event.charactersIgnoringModifiers?.lowercased() == "p" {
            if let entry = viewModel.selectedEntry {
                viewModel.togglePin(entry: entry)
            }
            return true
        }
        // ⌥⌫ delete selected (allow word-backspace when search text is non-empty)
        if mods == .option && event.keyCode == 51 {
            if !viewModel.searchText.isEmpty && (panel?.firstResponder is NSTextView) {
                return false
            }
            if let entry = viewModel.selectedEntry {
                viewModel.deleteEntry(entry)
            }
            return true
        }
        // ⌥⌘⌫ clear unpinned
        if mods == [.option, .command] && event.keyCode == 51 {
            confirmClearUnpinned()
            return true
        }
        // ⌘1..⌘9 paste recent entry
        if mods == .command, let ch = event.charactersIgnoringModifiers, let num = Int(ch), (1...9).contains(num) {
            let idx = num - 1
            if idx < viewModel.recentEntries.count {
                commitPaste(viewModel.recentEntries[idx], plainText: false)
                return true
            }
        }
        // ⌥1..⌥9 paste pinned entry
        if mods == .option, let ch = event.charactersIgnoringModifiers, let num = Int(ch), (1...9).contains(num) {
            let idx = num - 1
            if idx < viewModel.pinnedEntries.count {
                commitPaste(viewModel.pinnedEntries[idx], plainText: false)
                return true
            }
        }
        return false
    }

    private func handlePointerMoved() {
        guard isRunning, !isPresentingModalDialog else { return }
        let loc = NSEvent.mouseLocation

        if viewModel.state == .expanded {
            let bodyRect = viewModel.geometry.expandedBodyScreenRect(isPreviewVisible: viewModel.isPreviewVisible).insetBy(dx: -10, dy: -10)
            if bodyRect.contains(loc) {
                pointerHasEnteredExpandedBody = true
                hoverCollapseWorkItem?.cancel()
                hoverCollapseWorkItem = nil
            } else if pointerHasEnteredExpandedBody && viewModel.searchText.isEmpty {
                // Only auto-collapse on cursor exit once pointer has visited the panel and user is not mid-search
                if hoverCollapseWorkItem == nil {
                    let collapseItem = DispatchWorkItem { [weak self] in
                        guard let self, self.viewModel.state == .expanded, !self.isPresentingModalDialog else { return }
                        guard self.viewModel.searchText.isEmpty else { return }
                        let currentLoc = NSEvent.mouseLocation
                        let latestRect = self.viewModel.geometry.expandedBodyScreenRect(isPreviewVisible: self.viewModel.isPreviewVisible).insetBy(dx: -10, dy: -10)
                        if !latestRect.contains(currentLoc) {
                            self.collapse()
                        }
                    }
                    hoverCollapseWorkItem = collapseItem
                    DispatchQueue.main.asyncAfter(deadline: .now() + hoverCollapseGrace, execute: collapseItem)
                }
            }
            return
        }

        // Check if cursor moved onto a different screen's notch hot-zone
        if let mouseScreen = NSScreen.screens.first(where: { $0.frame.contains(loc) }),
           mouseScreen.frame != viewModel.geometry.screenFrame {
            let candidateGeo = NotchScreenGeometry.resolve(for: mouseScreen)
            if candidateGeo.idleHotZone.contains(loc) {
                viewModel.geometry = candidateGeo
                panel?.setFrame(candidateGeo.canvasFrame, display: false)
            }
        }

        let inHotZone = viewModel.geometry.idleHotZone.contains(loc)
        if inHotZone && !isCursorInHotZone {
            isCursorInHotZone = true
            hoverExpandWorkItem?.cancel()
            let work = DispatchWorkItem { [weak self] in
                guard let self, self.isRunning else { return }
                let latestLoc = NSEvent.mouseLocation
                if self.viewModel.geometry.idleHotZone.contains(latestLoc) {
                    self.expand(viaHover: true)
                }
            }
            hoverExpandWorkItem = work
            DispatchQueue.main.asyncAfter(deadline: .now() + hoverExpandDelay, execute: work)
        } else if !inHotZone && isCursorInHotZone {
            isCursorInHotZone = false
            hoverExpandWorkItem?.cancel()
            hoverExpandWorkItem = nil
        }
    }

    private func handleMouseDown() {
        guard isRunning, !isPresentingModalDialog else { return }
        let loc = NSEvent.mouseLocation
        if viewModel.state == .expanded {
            let bodyRect = viewModel.geometry.expandedBodyScreenRect(isPreviewVisible: viewModel.isPreviewVisible)
            if !bodyRect.contains(loc) {
                collapse()
            }
        } else {
            if let mouseScreen = NSScreen.screens.first(where: { $0.frame.contains(loc) }) {
                let candidateGeo = NotchScreenGeometry.resolve(for: mouseScreen)
                if candidateGeo.idleHotZone.contains(loc) {
                    if candidateGeo != viewModel.geometry {
                        viewModel.geometry = candidateGeo
                        panel?.setFrame(candidateGeo.canvasFrame, display: false)
                    }
                    expand(viaHover: false)
                }
            }
        }
    }

    private func cancelAllTimers() {
        hoverExpandWorkItem?.cancel()
        hoverExpandWorkItem = nil
        hoverCollapseWorkItem?.cancel()
        hoverCollapseWorkItem = nil
        pulseRetractWorkItem?.cancel()
        pulseRetractWorkItem = nil
        isCursorInHotZone = false
    }

    // MARK: - Notifications

    private func installNotifications() {
        removeNotifications()
        let nc = NotificationCenter.default

        screenObserver = nc.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.repositionForActiveScreenIfNeeded(preferMouseScreen: false)
            }
        }

        clipboardUpdateObserver = nc.addObserver(
            forName: ClipboardHistoryService.didUpdateNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, self.isRunning, self.viewModel.state == .expanded else { return }
                self.viewModel.reload(preservingSelectionID: self.viewModel.selectedEntryID)
            }
        }

        clipboardCaptureObserver = nc.addObserver(
            forName: ClipboardHistoryService.didCaptureNewEntryNotification,
            object: nil,
            queue: .main
        ) { [weak self] note in
            Task { @MainActor [weak self] in
                self?.handleCapturedNewEntry(notification: note)
            }
        }

        localeObserver = nc.addObserver(
            forName: LocalizationManager.didChangeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.viewModel.reload(preservingSelectionID: self?.viewModel.selectedEntryID)
            }
        }
    }

    private func removeNotifications() {
        let nc = NotificationCenter.default
        if let o = screenObserver { nc.removeObserver(o); screenObserver = nil }
        if let o = clipboardUpdateObserver { nc.removeObserver(o); clipboardUpdateObserver = nil }
        if let o = clipboardCaptureObserver { nc.removeObserver(o); clipboardCaptureObserver = nil }
        if let o = localeObserver { nc.removeObserver(o); localeObserver = nil }
    }
}
