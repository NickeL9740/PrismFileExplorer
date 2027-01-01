import AppKit
import PrismCore

/// 自定义颜色标签创建弹窗：支持调色盘 (NSColorWell)、Hex (#RRGGBB)、RGB (0-255) 双向联动
public final class TagColorPickerSheet: NSWindowController, NSTextFieldDelegate {
    private let nameField = NSTextField()
    private let colorWell = NSColorWell()
    private let hexField = NSTextField()
    private let rField = NSTextField()
    private let gField = NSTextField()
    private let bField = NSTextField()
    private let previewDot = NSImageView()
    private let previewLabel = NSTextField(labelWithString: L("新标签预览", "New Tag Preview"))

    private var currentR: Int = 245
    private var currentG: Int = 196
    private var currentB: Int = 0
    private var isSyncing = false

    public var onTagCreated: ((CustomColorTag) -> Void)?

    public init() {
        let win = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 420, height: 290),
            styleMask: [.titled, .closable],
            backing: .buffered,
            defer: false
        )
        win.title = L("创建自定义颜色标签", "Create Custom Color Tag")
        win.isReleasedWhenClosed = false
        super.init(window: win)
        buildUI()
        syncAllControlsFromRGB()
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
        window?.title = L("创建自定义颜色标签", "Create Custom Color Tag")
        if nameField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            previewLabel.stringValue = L("新标签预览", "New Tag Preview")
        }
    }

    required init?(coder: NSCoder) { fatalError() }

    private func buildUI() {
        guard let content = window?.contentView else { return }

        let root = NSStackView()
        root.orientation = .vertical
        root.alignment = .leading
        root.spacing = 14
        root.edgeInsets = NSEdgeInsets(top: 18, left: 20, bottom: 18, right: 20)
        root.translatesAutoresizingMaskIntoConstraints = false
        content.addSubview(root)
        NSLayoutConstraint.activate([
            root.topAnchor.constraint(equalTo: content.topAnchor),
            root.bottomAnchor.constraint(equalTo: content.bottomAnchor),
            root.leadingAnchor.constraint(equalTo: content.leadingAnchor),
            root.trailingAnchor.constraint(equalTo: content.trailingAnchor)
        ])

        // 1. 标签名称
        let nameRow = NSStackView()
        nameRow.orientation = .horizontal
        nameRow.spacing = 10
        let nameTitle = NSTextField(labelWithString: L("标签名称:", "Tag Name:"))
        nameTitle.widthAnchor.constraint(equalToConstant: 72).isActive = true
        nameField.placeholderString = L("例如：精选收藏 / 待归档 / 漫画", "e.g., Favorites / To Archive / Manga")
        nameField.delegate = self
        nameField.widthAnchor.constraint(equalToConstant: 290).isActive = true
        nameRow.addArrangedSubview(nameTitle)
        nameRow.addArrangedSubview(nameField)
        root.addArrangedSubview(nameRow)

        // 2. 调色盘 + Hex
        let colorRow = NSStackView()
        colorRow.orientation = .horizontal
        colorRow.spacing = 12
        let colorTitle = NSTextField(labelWithString: L("调色盘:", "Color Wheel:"))
        colorTitle.widthAnchor.constraint(equalToConstant: 72).isActive = true

        colorWell.target = self
        colorWell.action = #selector(colorWellChanged)
        colorWell.widthAnchor.constraint(equalToConstant: 48).isActive = true
        colorWell.heightAnchor.constraint(equalToConstant: 28).isActive = true

        let hexTitle = NSTextField(labelWithString: "Hex:")
        hexField.placeholderString = "#F5C400"
        hexField.font = .monospacedSystemFont(ofSize: 12, weight: .regular)
        hexField.delegate = self
        hexField.widthAnchor.constraint(equalToConstant: 110).isActive = true

        colorRow.addArrangedSubview(colorTitle)
        colorRow.addArrangedSubview(colorWell)
        colorRow.addArrangedSubview(hexTitle)
        colorRow.addArrangedSubview(hexField)
        root.addArrangedSubview(colorRow)

        // 3. RGB (0-255)
        let rgbRow = NSStackView()
        rgbRow.orientation = .horizontal
        rgbRow.spacing = 8
        let rgbTitle = NSTextField(labelWithString: "RGB (0-255):")
        rgbTitle.widthAnchor.constraint(equalToConstant: 72).isActive = true

        for (lbl, field) in [("R", rField), ("G", gField), ("B", bField)] {
            let l = NSTextField(labelWithString: lbl)
            l.font = .systemFont(ofSize: 11, weight: .semibold)
            field.font = .monospacedDigitSystemFont(ofSize: 12, weight: .regular)
            field.delegate = self
            field.widthAnchor.constraint(equalToConstant: 56).isActive = true
            rgbRow.addArrangedSubview(l)
            rgbRow.addArrangedSubview(field)
        }
        rgbRow.insertArrangedSubview(rgbTitle, at: 0)
        root.addArrangedSubview(rgbRow)

        // 4. 快捷色板
        let paletteRow = NSStackView()
        paletteRow.orientation = .horizontal
        paletteRow.spacing = 8
        let palTitle = NSTextField(labelWithString: L("快捷推荐:", "Quick Presets:"))
        palTitle.widthAnchor.constraint(equalToConstant: 72).isActive = true
        paletteRow.addArrangedSubview(palTitle)

        let presets = ["#FF4D6D", "#FF9F1C", "#F5C400", "#2EC4B6", "#3A86FF", "#8338EC", "#FF7EB6", "#6C757D"]
        for hex in presets {
            let color = NSColor(hex: hex) ?? .systemBlue
            let btn = NSButton(image: CustomTagStore.coloredDotImage(color: color, size: 16), target: self, action: #selector(presetColorClicked(_:)))
            btn.isBordered = false
            btn.toolTip = hex
            btn.identifier = NSUserInterfaceItemIdentifier(hex)
            paletteRow.addArrangedSubview(btn)
        }
        root.addArrangedSubview(paletteRow)

        // 5. 实时预览条
        let previewBox = NSStackView()
        previewBox.orientation = .horizontal
        previewBox.spacing = 8
        let previewTitle = NSTextField(labelWithString: L("效果预览:", "Preview:"))
        previewTitle.widthAnchor.constraint(equalToConstant: 72).isActive = true
        previewDot.widthAnchor.constraint(equalToConstant: 14).isActive = true
        previewDot.heightAnchor.constraint(equalToConstant: 14).isActive = true
        previewLabel.font = .systemFont(ofSize: 13, weight: .medium)
        previewBox.addArrangedSubview(previewTitle)
        previewBox.addArrangedSubview(previewDot)
        previewBox.addArrangedSubview(previewLabel)
        root.addArrangedSubview(previewBox)

        // 6. 底部按钮
        let btnRow = NSStackView()
        btnRow.orientation = .horizontal
        btnRow.spacing = 10
        let spacer = NSView()
        spacer.setContentHuggingPriority(.defaultLow, for: .horizontal)
        let cancelBtn = NSButton(title: L("取消", "Cancel"), target: self, action: #selector(cancelTapped))
        cancelBtn.keyEquivalent = "\u{1b}"
        let createBtn = NSButton(title: L("创建并应用标签", "Create & Apply Tag"), target: self, action: #selector(createTapped))
        createBtn.bezelStyle = .rounded
        createBtn.keyEquivalent = "\r"
        btnRow.addArrangedSubview(spacer)
        btnRow.addArrangedSubview(cancelBtn)
        btnRow.addArrangedSubview(createBtn)
        btnRow.widthAnchor.constraint(equalToConstant: 380).isActive = true
        root.addArrangedSubview(btnRow)
    }

    private func syncAllControlsFromRGB() {
        isSyncing = true
        let color = NSColor(srgbRed: CGFloat(currentR) / 255.0, green: CGFloat(currentG) / 255.0, blue: CGFloat(currentB) / 255.0, alpha: 1.0)
        colorWell.color = color
        hexField.stringValue = String(format: "#%02X%02X%02X", currentR, currentG, currentB)
        rField.stringValue = "\(currentR)"
        gField.stringValue = "\(currentG)"
        bField.stringValue = "\(currentB)"
        previewDot.image = CustomTagStore.coloredDotImage(color: color, size: 14)
        let displayName = nameField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        previewLabel.stringValue = displayName.isEmpty ? L("新标签预览 (\(hexField.stringValue))", "New Tag Preview (\(hexField.stringValue))") : "\(displayName) (\(hexField.stringValue))"
        isSyncing = false
    }

    @objc private func colorWellChanged() {
        guard !isSyncing, let rgb = colorWell.color.usingColorSpace(.sRGB) else { return }
        currentR = max(0, min(255, Int(round(rgb.redComponent * 255))))
        currentG = max(0, min(255, Int(round(rgb.greenComponent * 255))))
        currentB = max(0, min(255, Int(round(rgb.blueComponent * 255))))
        syncAllControlsFromRGB()
    }

    @objc private func presetColorClicked(_ sender: NSButton) {
        guard let hex = sender.identifier?.rawValue, let c = NSColor(hex: hex)?.usingColorSpace(.sRGB) else { return }
        currentR = max(0, min(255, Int(round(c.redComponent * 255))))
        currentG = max(0, min(255, Int(round(c.greenComponent * 255))))
        currentB = max(0, min(255, Int(round(c.blueComponent * 255))))
        syncAllControlsFromRGB()
    }

    public func controlTextDidChange(_ obj: Notification) {
        guard !isSyncing, let field = obj.object as? NSTextField else { return }
        if field === nameField {
            let displayName = nameField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
            previewLabel.stringValue = displayName.isEmpty ? L("新标签预览 (\(hexField.stringValue))", "New Tag Preview (\(hexField.stringValue))") : "\(displayName) (\(hexField.stringValue))"
        } else if field === hexField {
            let cleaned = hexField.stringValue.trimmingCharacters(in: CharacterSet.alphanumerics.inverted)
            if cleaned.count == 6, let val = UInt64(cleaned, radix: 16) {
                currentR = Int((val >> 16) & 0xFF)
                currentG = Int((val >> 8) & 0xFF)
                currentB = Int(val & 0xFF)
                isSyncing = true
                let color = NSColor(srgbRed: CGFloat(currentR) / 255.0, green: CGFloat(currentG) / 255.0, blue: CGFloat(currentB) / 255.0, alpha: 1.0)
                colorWell.color = color
                rField.stringValue = "\(currentR)"
                gField.stringValue = "\(currentG)"
                bField.stringValue = "\(currentB)"
                previewDot.image = CustomTagStore.coloredDotImage(color: color, size: 14)
                isSyncing = false
            }
        } else if field === rField || field === gField || field === bField {
            currentR = max(0, min(255, Int(rField.stringValue) ?? currentR))
            currentG = max(0, min(255, Int(gField.stringValue) ?? currentG))
            currentB = max(0, min(255, Int(bField.stringValue) ?? currentB))
            isSyncing = true
            let color = NSColor(srgbRed: CGFloat(currentR) / 255.0, green: CGFloat(currentG) / 255.0, blue: CGFloat(currentB) / 255.0, alpha: 1.0)
            colorWell.color = color
            hexField.stringValue = String(format: "#%02X%02X%02X", currentR, currentG, currentB)
            previewDot.image = CustomTagStore.coloredDotImage(color: color, size: 14)
            isSyncing = false
        }
    }

    @objc private func cancelTapped() {
        window?.close()
    }

    @objc private func createTapped() {
        let name = nameField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else {
            NSSound.beep()
            return
        }
        if let tag = CustomTagStore.shared.addCustomTag(name: name, r: currentR, g: currentG, b: currentB) {
            onTagCreated?(tag)
            window?.close()
        }
    }
}
