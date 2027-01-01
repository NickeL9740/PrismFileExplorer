import Foundation
import AppKit
import PrismCore

/// Addon Platform v2 统一执行协调器（右键菜单 & 工具栏共用）：
/// 1. 依赖体检（缺少 `requires` 工具时弹窗提供一键复制 `brew install ...`）
/// 2. 声明式参数表单（若 manifest 声明 `parameters`，自动弹出原生 Sequoia 表单并记忆上次值）
/// 3. 流式 NDJSON 进度汇报到主窗口底部任务条，并原生绑定「取消」按钮（`kill(-pgid)`）
@MainActor
public enum AddonExecutionCoordinator {
    private struct CallbackHandlers {
        let onStatusText: @MainActor (String) -> Void
        let onRefreshRequested: @MainActor () -> Void
        let registeredAt: Date
    }
    private static var callbackHandlersByToken: [String: CallbackHandlers] = [:]
    private static var hasInstalledCallbackObserver = false

    private static func installCallbackObserverIfNeeded() {
        guard !hasInstalledCallbackObserver else { return }
        hasInstalledCallbackObserver = true
        DistributedNotificationCenter.default().addObserver(
            forName: AddonCallbackCenter.notificationName,
            object: nil,
            queue: .main
        ) { note in
            let userInfo = note.userInfo
            let token = userInfo?["token"] as? String
            let action = userInfo?["action"] as? String
            let path = userInfo?["path"] as? String
            let message = userInfo?["message"] as? String
            guard let verified = AddonCallbackCenter.validateCallback(
                token: token,
                action: action,
                path: path,
                message: message
            ) else {
                return
            }
            let cleanToken = token?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            Task { @MainActor in
                let handlers = callbackHandlersByToken[cleanToken]
                switch verified.action {
                case .refresh:
                    handlers?.onRefreshRequested()
                case .toast(let msg):
                    handlers?.onStatusText("[\(verified.pluginName)] \(msg)")
                case .reveal(let url):
                    NSWorkspace.shared.activateFileViewerSelecting([url])
                }
            }
        }
    }

    private static func registerCallbackHandlers(
        token: String,
        onStatusText: @escaping @MainActor (String) -> Void,
        onRefreshRequested: @escaping @MainActor () -> Void
    ) {
        installCallbackObserverIfNeeded()
        let now = Date()
        callbackHandlersByToken = callbackHandlersByToken.filter { now.timeIntervalSince($0.value.registeredAt) <= 4 * 3600 }
        if callbackHandlersByToken.count >= 64,
           let oldest = callbackHandlersByToken.min(by: { $0.value.registeredAt < $1.value.registeredAt })?.key {
            callbackHandlersByToken.removeValue(forKey: oldest)
        }
        callbackHandlersByToken[token] = CallbackHandlers(
            onStatusText: onStatusText,
            onRefreshRequested: onRefreshRequested,
            registeredAt: now
        )
    }

    public static func runActionPlugin(
        _ plugin: PrismPluginManifest,
        selectedURLs: [URL],
        currentDirectory: URL,
        hostWindow: NSWindow?,
        onTaskProgress: @escaping @MainActor (StatusBarTaskItem) -> Void,
        onStatusText: @escaping @MainActor (String) -> Void,
        onRefreshRequested: @escaping @MainActor () -> Void
    ) {
        // 1. 外部 CLI 依赖体检
        let missing = PluginManager.shared.missingRequirements(for: plugin)
        if !missing.isEmpty {
            let alert = NSAlert()
            alert.alertStyle = .warning
            alert.messageText = L("插件「\(plugin.localizedName)」缺少外部依赖工具", "Addon \"\(plugin.localizedName)\" Missing Dependencies")
            let lines = missing.map { item -> String in
                let note = item.requirement.note.map { "（\($0)）" } ?? ""
                return "• \(item.requirement.tool)\(note)"
            }
            let brewCmd = PluginManager.brewInstallCommand(for: missing)
            var detail = L("检测到以下必需命令行工具尚未安装：\n\n", "The following required CLI tools are not installed:\n\n") + lines.joined(separator: "\n")
            if let brewCmd {
                detail += L("\n\n推荐安装命令：\n\(brewCmd)", "\n\nRecommended install command:\n\(brewCmd)")
            }
            alert.informativeText = detail
            if brewCmd != nil {
                alert.addButton(withTitle: L("复制安装命令", "Copy Install Command"))
            }
            alert.addButton(withTitle: L("仍尝试运行", "Run Anyway"))
            alert.addButton(withTitle: L("取消", "Cancel"))
            let resp = alert.runModal()
            if brewCmd != nil {
                if resp == .alertFirstButtonReturn {
                    if let cmd = brewCmd {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(cmd, forType: .string)
                        onStatusText(L("已复制依赖安装命令：\(cmd)", "Copied install command: \(cmd)"))
                    }
                    return
                } else if resp == .alertThirdButtonReturn {
                    return
                }
            } else if resp == .alertSecondButtonReturn {
                return
            }
        }

        // 2. 声明式参数表单（若插件声明了 parameters）
        // 若插件开启 skipParameterSheetByDefault 且未按住 Option (⌥) 键，则优先用上次保存/默认值直接校验并执行；校验失败或按住 Option 时照常弹出表单
        if let specs = plugin.parameters, !specs.isEmpty {
            let optionHeld = NSEvent.modifierFlags.contains(.option)
            if plugin.skipParameterSheetByDefault == true && !optionHeld {
                let saved = PluginManager.shared.savedParameters(for: plugin.id)
                var rawValues: [String: String] = [:]
                for spec in specs {
                    if let s = saved[spec.key] {
                        rawValues[spec.key] = s
                    } else if let def = spec.defaultValue {
                        rawValues[spec.key] = def
                    } else {
                        rawValues[spec.key] = ""
                    }
                }
                if case .success(let validated) = PluginManager.validateActionParameters(rawValues, against: specs) {
                    startStreamingExecution(
                        plugin: plugin,
                        selectedURLs: selectedURLs,
                        currentDirectory: currentDirectory,
                        parameters: validated,
                        onTaskProgress: onTaskProgress,
                        onStatusText: onStatusText,
                        onRefreshRequested: onRefreshRequested
                    )
                    return
                }
            }
            AddonParameterSheet.present(
                for: plugin,
                specs: specs,
                selectedCount: selectedURLs.count,
                parentWindow: hostWindow
            ) { params in
                guard let params else { return }
                startStreamingExecution(
                    plugin: plugin,
                    selectedURLs: selectedURLs,
                    currentDirectory: currentDirectory,
                    parameters: params,
                    onTaskProgress: onTaskProgress,
                    onStatusText: onStatusText,
                    onRefreshRequested: onRefreshRequested
                )
            }
        } else {
            startStreamingExecution(
                plugin: plugin,
                selectedURLs: selectedURLs,
                currentDirectory: currentDirectory,
                parameters: [:],
                onTaskProgress: onTaskProgress,
                onStatusText: onStatusText,
                onRefreshRequested: onRefreshRequested
            )
        }
    }

    private static func startStreamingExecution(
        plugin: PrismPluginManifest,
        selectedURLs: [URL],
        currentDirectory: URL,
        parameters: [String: String],
        onTaskProgress: @escaping @MainActor (StatusBarTaskItem) -> Void,
        onStatusText: @escaping @MainActor (String) -> Void,
        onRefreshRequested: @escaping @MainActor () -> Void
    ) {
        let taskID = "addon-\(plugin.id)-\(UUID().uuidString.prefix(8))"
        let cancelToken = ToolLocator.ProcessCancelToken()
        PluginManager.shared.registerActiveCancelToken(cancelToken, forTaskID: taskID)
        let callbackToken = AddonCallbackCenter.issueToken(for: plugin, currentDirectory: currentDirectory, selectedURLs: selectedURLs)
        registerCallbackHandlers(token: callbackToken, onStatusText: onStatusText, onRefreshRequested: onRefreshRequested)
        let displayName = plugin.localizedName

        onStatusText(L("正在运行 Addon「\(displayName)」…", "Running Addon \"\(displayName)\"…"))
        onTaskProgress(StatusBarTaskItem(
            id: taskID,
            kind: L("插件", "Addon"),
            title: displayName,
            detail: selectedURLs.isEmpty ? L("正在执行…", "Running…") : L("正在处理 \(selectedURLs.count) 项…", "Processing \(selectedURLs.count) item(s)…"),
            fraction: nil,
            canCancel: true,
            tone: .accent
        ))

        final class ThrottleBox: @unchecked Sendable {
            private let lock = NSLock()
            private var lastTime: TimeInterval = 0
            func shouldEmit(force: Bool = false) -> Bool {
                lock.lock()
                defer { lock.unlock() }
                let now = ProcessInfo.processInfo.systemUptime
                if force || now - lastTime >= 0.08 {
                    lastTime = now
                    return true
                }
                return false
            }
        }
        let throttle = ThrottleBox()

        Task { @MainActor in
            let output = await Task.detached(priority: .userInitiated) {
                PluginManager.shared.executeActionPluginStreaming(
                    plugin,
                    selectedURLs: selectedURLs,
                    currentDirectory: currentDirectory,
                    parameters: parameters,
                    callbackToken: callbackToken,
                    cancelToken: cancelToken
                ) { evt in
                    let isFinalEdge = (evt.progress ?? 0) >= 1.0
                    guard throttle.shouldEmit(force: isFinalEdge) else { return }
                    Task { @MainActor in
                        onTaskProgress(StatusBarTaskItem(
                            id: taskID,
                            kind: L("插件", "Addon"),
                            title: displayName,
                            detail: evt.message ?? L("正在执行…", "Running…"),
                            fraction: evt.progress,
                            canCancel: true,
                            tone: .accent
                        ))
                    }
                }
            }.value

            PluginManager.shared.unregisterActiveCancelToken(forTaskID: taskID)
            let summary = output.message?.trimmingCharacters(in: .whitespacesAndNewlines)
            let finalText = (summary?.isEmpty == false)
                ? summary!
                : (output.ok ? L("插件「\(displayName)」执行完成", "Addon \"\(displayName)\" Finished") : L("插件「\(displayName)」执行失败", "Addon \"\(displayName)\" Failed"))

            onTaskProgress(StatusBarTaskItem(
                id: taskID,
                kind: L("插件", "Addon"),
                title: displayName,
                detail: finalText,
                fraction: output.ok ? 1.0 : nil,
                isFinished: true,
                tone: output.ok ? .success : .warning
            ))
            onStatusText("[\(displayName)] \(finalText)")
            if output.ok, let panelReq = output.openPanel {
                AddonPanelWindowController.open(
                    request: panelReq,
                    plugin: plugin,
                    currentDirectory: currentDirectory,
                    selectedURLs: selectedURLs,
                    onRefreshRequested: onRefreshRequested,
                    onStatusText: onStatusText
                )
            }
            if output.refresh == true {
                onRefreshRequested()
            }
        }
    }
}

/// Addon Platform v2 原生 macOS Sequoia 声明式参数表单面板（零 WebView、自动记忆上次参数）
@MainActor
public final class AddonParameterSheet: NSWindowController, NSWindowDelegate {
    private final class FlippedDocumentView: NSView {
        override var isFlipped: Bool { true }
    }

    private let plugin: PrismPluginManifest
    private let specs: [AddonParameterSpec]
    private let selectedCount: Int
    private var completion: (([String: String]?) -> Void)?
    private weak var hostWindow: NSWindow?
    private var isDismissing = false

    private var titleLbl: NSTextField?
    private var descLbl: NSTextField?
    private var resetBtn: NSButton?
    private var cancelBtn: NSButton?
    private var runBtn: NSButton?
    private var paramLabels: [String: NSTextField] = [:]
    private var pickButtons: [String: NSButton] = [:]
    private var textFields: [String: NSTextField] = [:]
    private var steppers: [String: NSStepper] = [:]
    private var sliders: [String: NSSlider] = [:]
    private var sliderValueLabels: [String: NSTextField] = [:]
    private var switches: [String: NSSwitch] = [:]
    private var popups: [String: NSPopUpButton] = [:]
    private var validationLabel = NSTextField(labelWithString: "")

    private static var activeSheets: [ObjectIdentifier: AddonParameterSheet] = [:]

    public static func present(
        for plugin: PrismPluginManifest,
        specs: [AddonParameterSpec],
        selectedCount: Int,
        parentWindow: NSWindow?,
        completion: @escaping ([String: String]?) -> Void
    ) {
        let sheet = AddonParameterSheet(
            plugin: plugin,
            specs: specs,
            selectedCount: selectedCount,
            parentWindow: parentWindow,
            completion: completion
        )
        let key = ObjectIdentifier(sheet)
        activeSheets[key] = sheet
        guard let win = sheet.window else {
            activeSheets.removeValue(forKey: key)
            completion(nil)
            return
        }
        if let parent = parentWindow {
            parent.beginSheet(win) { _ in
                activeSheets.removeValue(forKey: key)
            }
        } else {
            win.center()
            NSApp.runModal(for: win)
            activeSheets.removeValue(forKey: key)
        }
    }

    private init(
        plugin: PrismPluginManifest,
        specs: [AddonParameterSpec],
        selectedCount: Int,
        parentWindow: NSWindow?,
        completion: @escaping ([String: String]?) -> Void
    ) {
        self.plugin = plugin
        self.specs = specs
        self.selectedCount = selectedCount
        self.hostWindow = parentWindow
        self.completion = completion

        let estimatedHeight = min(max(CGFloat(specs.count) * 44 + 178, 240), 560)
        let panel = NSPanel(
            contentRect: NSRect(x: 0, y: 0, width: 470, height: estimatedHeight),
            styleMask: [.titled, .closable],
            backing: .buffered,
            defer: false
        )
        panel.title = plugin.localizedName
        panel.isFloatingPanel = false
        panel.isReleasedWhenClosed = false
        super.init(window: panel)
        panel.delegate = self
        buildUI(in: panel)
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
        window?.title = plugin.localizedName
        titleLbl?.stringValue = plugin.localizedName
        let targetHint = selectedCount > 0 ? L("已选 \(selectedCount) 个项目", "\(selectedCount) item(s) selected") : L("作用于当前目录", "Targeting active folder")
        descLbl?.stringValue = "\(plugin.localizedDescription)  ·  \(targetHint)"
        resetBtn?.title = L("重置默认", "Reset Defaults")
        cancelBtn?.title = L("取消", "Cancel")
        runBtn?.title = L("运行", "Run")
        for spec in specs {
            let locLabel = plugin.localizedParameterLabel(for: spec)
            let locPlaceholder = plugin.localizedParameterPlaceholder(for: spec)
            paramLabels[spec.key]?.stringValue = spec.required == true ? "\(locLabel) *" : locLabel
            switch spec.type {
            case .text, .number:
                textFields[spec.key]?.placeholderString = locPlaceholder ?? ""
            case .file, .folder:
                textFields[spec.key]?.placeholderString = locPlaceholder ?? (spec.type == .folder ? L("选择文件夹…", "Choose Folder…") : L("选择文件…", "Choose File…"))
                pickButtons[spec.key]?.title = L("选择…", "Choose…")
            case .slider, .toggle, .select:
                break
            }
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    private func buildUI(in panel: NSWindow) {
        let root = NSVisualEffectView(frame: panel.contentView?.bounds ?? NSRect(x: 0, y: 0, width: 470, height: 320))
        root.material = .windowBackground
        root.blendingMode = .behindWindow
        root.state = .active
        root.autoresizingMask = [.width, .height]
        panel.contentView = root

        let outer = NSStackView()
        outer.orientation = .vertical
        outer.alignment = .leading
        outer.spacing = 12
        outer.edgeInsets = NSEdgeInsets(top: 18, left: 20, bottom: 16, right: 20)
        outer.translatesAutoresizingMaskIntoConstraints = false
        root.addSubview(outer)

        NSLayoutConstraint.activate([
            outer.topAnchor.constraint(equalTo: root.topAnchor),
            outer.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            outer.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            outer.bottomAnchor.constraint(equalTo: root.bottomAnchor)
        ])

        // Header
        let headerRow = NSStackView()
        headerRow.orientation = .horizontal
        headerRow.alignment = .centerY
        headerRow.spacing = 10

        let iconView = NSImageView()
        let symName = plugin.icon?.isEmpty == false ? plugin.icon! : "puzzlepiece.extension"
        iconView.image = NSImage(systemSymbolName: symName, accessibilityDescription: plugin.name)
            ?? NSImage(systemSymbolName: "puzzlepiece.extension", accessibilityDescription: nil)
        iconView.contentTintColor = .controlAccentColor
        iconView.symbolConfiguration = .init(pointSize: 22, weight: .medium)
        iconView.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            iconView.widthAnchor.constraint(equalToConstant: 28),
            iconView.heightAnchor.constraint(equalToConstant: 28)
        ])

        let titleCol = NSStackView()
        titleCol.orientation = .vertical
        titleCol.alignment = .leading
        titleCol.spacing = 2

        let titleLbl = NSTextField(labelWithString: plugin.localizedName)
        titleLbl.font = .systemFont(ofSize: 15, weight: .semibold)
        self.titleLbl = titleLbl
        let targetHint = selectedCount > 0 ? L("已选 \(selectedCount) 个项目", "\(selectedCount) item(s) selected") : L("作用于当前目录", "Targeting active folder")
        let descLbl = NSTextField(labelWithString: "\(plugin.localizedDescription)  ·  \(targetHint)")
        descLbl.font = .systemFont(ofSize: 11.5)
        descLbl.textColor = .secondaryLabelColor
        descLbl.lineBreakMode = .byTruncatingTail
        self.descLbl = descLbl
        titleCol.addArrangedSubview(titleLbl)
        titleCol.addArrangedSubview(descLbl)

        headerRow.addArrangedSubview(iconView)
        headerRow.addArrangedSubview(titleCol)
        outer.addArrangedSubview(headerRow)

        let saved = PluginManager.shared.savedParameters(for: plugin.id)

        // Form container (scrollable if many fields)
        let formStack = NSStackView()
        formStack.orientation = .vertical
        formStack.alignment = .leading
        formStack.spacing = 10
        formStack.translatesAutoresizingMaskIntoConstraints = false

        for spec in specs {
            let initial = saved[spec.key] ?? spec.defaultValue ?? ""
            let row = buildRow(for: spec, initialValue: initial)
            formStack.addArrangedSubview(row)
            row.widthAnchor.constraint(equalTo: formStack.widthAnchor).isActive = true
        }

        if specs.count > 7 {
            let scroll = NSScrollView()
            scroll.hasVerticalScroller = true
            scroll.drawsBackground = false
            scroll.borderType = .noBorder
            scroll.translatesAutoresizingMaskIntoConstraints = false
            let clipDoc = FlippedDocumentView()
            clipDoc.translatesAutoresizingMaskIntoConstraints = false
            clipDoc.addSubview(formStack)
            NSLayoutConstraint.activate([
                formStack.topAnchor.constraint(equalTo: clipDoc.topAnchor, constant: 4),
                formStack.leadingAnchor.constraint(equalTo: clipDoc.leadingAnchor),
                formStack.trailingAnchor.constraint(equalTo: clipDoc.trailingAnchor, constant: -8),
                formStack.bottomAnchor.constraint(equalTo: clipDoc.bottomAnchor, constant: -4),
                clipDoc.widthAnchor.constraint(equalToConstant: 422)
            ])
            scroll.documentView = clipDoc
            scroll.heightAnchor.constraint(equalToConstant: 320).isActive = true
            outer.addArrangedSubview(scroll)
            scroll.widthAnchor.constraint(equalTo: outer.widthAnchor, constant: -40).isActive = true
        } else {
            outer.addArrangedSubview(formStack)
            formStack.widthAnchor.constraint(equalTo: outer.widthAnchor, constant: -40).isActive = true
        }

        // Validation hint
        validationLabel.font = .systemFont(ofSize: 11.5, weight: .medium)
        validationLabel.textColor = .systemRed
        validationLabel.isHidden = true
        outer.addArrangedSubview(validationLabel)

        // Footer buttons
        let footer = NSStackView()
        footer.orientation = .horizontal
        footer.alignment = .centerY
        footer.spacing = 8

        let resetBtn = NSButton(title: L("重置默认", "Reset Defaults"), target: self, action: #selector(handleResetDefaults))
        resetBtn.bezelStyle = .rounded
        resetBtn.controlSize = .regular
        self.resetBtn = resetBtn

        let spacer = NSView()
        spacer.setContentHuggingPriority(.defaultLow, for: .horizontal)

        let cancelBtn = NSButton(title: L("取消", "Cancel"), target: self, action: #selector(handleCancel))
        cancelBtn.bezelStyle = .rounded
        cancelBtn.keyEquivalent = "\u{1b}"
        self.cancelBtn = cancelBtn

        let runBtn = NSButton(title: L("运行", "Run"), target: self, action: #selector(handleRun))
        runBtn.bezelStyle = .rounded
        runBtn.keyEquivalent = "\r"
        self.runBtn = runBtn

        footer.addArrangedSubview(resetBtn)
        footer.addArrangedSubview(spacer)
        footer.addArrangedSubview(cancelBtn)
        footer.addArrangedSubview(runBtn)
        outer.addArrangedSubview(footer)
        footer.widthAnchor.constraint(equalTo: outer.widthAnchor, constant: -40).isActive = true
    }

    private func buildRow(for spec: AddonParameterSpec, initialValue: String) -> NSView {
        let row = NSStackView()
        row.orientation = .horizontal
        row.alignment = .centerY
        row.spacing = 10

        let locLabel = plugin.localizedParameterLabel(for: spec)
        let locPlaceholder = plugin.localizedParameterPlaceholder(for: spec)
        let labelText = spec.required == true ? "\(locLabel) *" : locLabel
        let lbl = NSTextField(labelWithString: labelText)
        lbl.font = .systemFont(ofSize: 12.5, weight: .medium)
        lbl.alignment = .right
        lbl.lineBreakMode = .byTruncatingTail
        lbl.translatesAutoresizingMaskIntoConstraints = false
        lbl.widthAnchor.constraint(equalToConstant: 140).isActive = true
        paramLabels[spec.key] = lbl
        row.addArrangedSubview(lbl)

        switch spec.type {
        case .text:
            let tf = NSTextField(string: initialValue)
            tf.placeholderString = locPlaceholder ?? ""
            tf.controlSize = .regular
            textFields[spec.key] = tf
            row.addArrangedSubview(tf)

        case .number:
            let minVal = spec.min ?? -1_000_000
            let maxVal = spec.max ?? 1_000_000
            let stepVal = spec.step ?? 1
            let num = Double(initialValue) ?? min(max(0, minVal), maxVal)

            let tf = NSTextField(string: Self.formatNumber(num, step: stepVal))
            tf.placeholderString = locPlaceholder ?? ""
            tf.alignment = .right
            tf.translatesAutoresizingMaskIntoConstraints = false
            tf.widthAnchor.constraint(equalToConstant: 110).isActive = true
            textFields[spec.key] = tf

            let stepper = NSStepper()
            stepper.minValue = minVal
            stepper.maxValue = maxVal
            stepper.increment = stepVal
            stepper.doubleValue = min(max(num, minVal), maxVal)
            stepper.identifier = NSUserInterfaceItemIdentifier(spec.key)
            stepper.target = self
            stepper.action = #selector(stepperChanged(_:))
            steppers[spec.key] = stepper

            row.addArrangedSubview(tf)
            row.addArrangedSubview(stepper)
            row.addArrangedSubview(NSView())

        case .slider:
            let minVal = spec.min ?? 0
            let maxVal = spec.max ?? 100
            let stepVal = spec.step ?? 1
            let curVal = min(max(Double(initialValue) ?? minVal, minVal), maxVal)

            let slider = NSSlider(value: curVal, minValue: minVal, maxValue: maxVal, target: self, action: #selector(sliderChanged(_:)))
            slider.identifier = NSUserInterfaceItemIdentifier(spec.key)
            slider.isContinuous = true
            sliders[spec.key] = slider

            let valLbl = NSTextField(labelWithString: Self.formatNumber(curVal, step: stepVal))
            valLbl.font = .monospacedDigitSystemFont(ofSize: 12, weight: .medium)
            valLbl.alignment = .right
            valLbl.translatesAutoresizingMaskIntoConstraints = false
            valLbl.widthAnchor.constraint(equalToConstant: 52).isActive = true
            sliderValueLabels[spec.key] = valLbl

            row.addArrangedSubview(slider)
            row.addArrangedSubview(valLbl)

        case .toggle:
            let sw = NSSwitch()
            let lower = initialValue.lowercased()
            sw.state = (lower == "true" || lower == "1" || lower == "yes") ? .on : .off
            switches[spec.key] = sw
            row.addArrangedSubview(sw)
            row.addArrangedSubview(NSView())

        case .select:
            let popup = NSPopUpButton(frame: .zero, pullsDown: false)
            let opts = spec.options ?? []
            popup.addItems(withTitles: opts.isEmpty ? [initialValue] : opts)
            if !initialValue.isEmpty, popup.indexOfItem(withTitle: initialValue) >= 0 {
                popup.selectItem(withTitle: initialValue)
            }
            popups[spec.key] = popup
            row.addArrangedSubview(popup)

        case .file, .folder:
            let tf = NSTextField(string: initialValue)
            tf.placeholderString = locPlaceholder ?? (spec.type == .folder ? L("选择文件夹…", "Choose Folder…") : L("选择文件…", "Choose File…"))
            tf.lineBreakMode = .byTruncatingMiddle
            textFields[spec.key] = tf

            let pickBtn = NSButton(title: L("选择…", "Choose…"), target: self, action: #selector(pickPath(_:)))
            pickBtn.bezelStyle = .rounded
            pickBtn.controlSize = .small
            pickBtn.identifier = NSUserInterfaceItemIdentifier("\(spec.type.rawValue):\(spec.key)")
            pickButtons[spec.key] = pickBtn
            row.addArrangedSubview(tf)
            row.addArrangedSubview(pickBtn)
        }

        return row
    }

    @objc private func stepperChanged(_ sender: NSStepper) {
        guard let key = sender.identifier?.rawValue,
              let spec = specs.first(where: { $0.key == key }) else { return }
        textFields[key]?.stringValue = Self.formatNumber(sender.doubleValue, step: spec.step ?? 1)
    }

    @objc private func sliderChanged(_ sender: NSSlider) {
        guard let key = sender.identifier?.rawValue,
              let spec = specs.first(where: { $0.key == key }) else { return }
        let step = spec.step ?? 1
        let snapped = step > 0 ? (sender.doubleValue / step).rounded() * step : sender.doubleValue
        sender.doubleValue = snapped
        sliderValueLabels[key]?.stringValue = Self.formatNumber(snapped, step: step)
    }

    @objc private func pickPath(_ sender: NSButton) {
        guard let raw = sender.identifier?.rawValue,
              let sep = raw.firstIndex(of: ":") else { return }
        let kind = String(raw[..<sep])
        let key = String(raw[raw.index(after: sep)...])
        let panel = NSOpenPanel()
        panel.canChooseFiles = (kind == "file")
        panel.canChooseDirectories = (kind == "folder")
        panel.allowsMultipleSelection = false
        if let existing = textFields[key]?.stringValue, !existing.isEmpty {
            panel.directoryURL = URL(fileURLWithPath: existing).deletingLastPathComponent()
        }
        if panel.runModal() == .OK, let url = panel.url {
            textFields[key]?.stringValue = url.path
        }
    }

    @objc private func handleResetDefaults() {
        for spec in specs {
            let def = spec.defaultValue ?? ""
            switch spec.type {
            case .text, .file, .folder:
                textFields[spec.key]?.stringValue = def
            case .number:
                let num = Double(def) ?? (spec.min ?? 0)
                textFields[spec.key]?.stringValue = Self.formatNumber(num, step: spec.step ?? 1)
                steppers[spec.key]?.doubleValue = num
            case .slider:
                let num = Double(def) ?? (spec.min ?? 0)
                sliders[spec.key]?.doubleValue = num
                sliderValueLabels[spec.key]?.stringValue = Self.formatNumber(num, step: spec.step ?? 1)
            case .toggle:
                let lower = def.lowercased()
                switches[spec.key]?.state = (lower == "true" || lower == "1" || lower == "yes") ? .on : .off
            case .select:
                if !def.isEmpty, let popup = popups[spec.key], popup.indexOfItem(withTitle: def) >= 0 {
                    popup.selectItem(withTitle: def)
                } else {
                    popups[spec.key]?.selectItem(at: 0)
                }
            }
        }
        validationLabel.isHidden = true
    }

    @objc private func handleCancel() {
        dismiss(with: nil)
    }

    @objc private func handleRun() {
        var rawValues: [String: String] = [:]
        for spec in specs {
            switch spec.type {
            case .text, .file, .folder, .number:
                rawValues[spec.key] = textFields[spec.key]?.stringValue.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            case .slider:
                let num = sliders[spec.key]?.doubleValue ?? (spec.min ?? 0)
                rawValues[spec.key] = Self.formatNumber(num, step: spec.step ?? 1)
            case .toggle:
                rawValues[spec.key] = (switches[spec.key]?.state == .on) ? "true" : "false"
            case .select:
                rawValues[spec.key] = popups[spec.key]?.selectedItem?.title ?? ""
            }
        }
        switch PluginManager.validateActionParameters(rawValues, against: specs) {
        case .failure(let error):
            validationLabel.stringValue = error.message
            validationLabel.isHidden = false
            return
        case .success(let validated):
            validationLabel.isHidden = true
            PluginManager.shared.setSavedParameters(validated, for: plugin.id)
            dismiss(with: validated)
        }
    }

    public func windowWillClose(_ notification: Notification) {
        dismiss(with: nil)
    }

    private func dismiss(with values: [String: String]?) {
        guard !isDismissing else { return }
        isDismissing = true
        let cb = completion
        completion = nil
        if let parent = hostWindow, let win = window {
            parent.endSheet(win, returnCode: values == nil ? .cancel : .OK)
        } else {
            NSApp.stopModal(withCode: values == nil ? .cancel : .OK)
            window?.orderOut(nil)
        }
        cb?(values)
    }

    private static func formatNumber(_ value: Double, step: Double) -> String {
        guard value.isFinite else { return "0" }
        let rounded = value.rounded()
        if step >= 1.0 && abs(rounded - value) < 1e-6 && abs(rounded) < Double(Int.max / 2) {
            return String(Int(rounded))
        }
        return String(format: "%.2f", value).replacingOccurrences(of: #"(\.\d*?[1-9])0+$|\.0+$"#, with: "$1", options: .regularExpression)
    }
}
