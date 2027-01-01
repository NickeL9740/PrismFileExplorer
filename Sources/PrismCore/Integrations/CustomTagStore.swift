import Foundation
import AppKit

/// 自定义与内置颜色标签数据结构（兼容原生标签系统 + 自定义任意调色板 / Hex / RGB 0-255）
public struct CustomColorTag: Identifiable, Codable, Equatable, Hashable, Sendable {
    public var id: String { name }
    public let name: String
    public let hex: String
    public let r: Int
    public let g: Int
    public let b: Int
    public let isBuiltIn: Bool

    public init(name: String, r: Int, g: Int, b: Int, isBuiltIn: Bool = false) {
        let cr = max(0, min(255, r))
        let cg = max(0, min(255, g))
        let cb = max(0, min(255, b))
        self.name = name
        self.r = cr
        self.g = cg
        self.b = cb
        self.hex = String(format: "#%02X%02X%02X", cr, cg, cb)
        self.isBuiltIn = isBuiltIn
    }

    public init?(name: String, hex: String, isBuiltIn: Bool = false) {
        let cleaned = hex.trimmingCharacters(in: CharacterSet.alphanumerics.inverted)
        guard cleaned.count == 6, let val = UInt64(cleaned, radix: 16) else { return nil }
        let cr = Int((val >> 16) & 0xFF)
        let cg = Int((val >> 8) & 0xFF)
        let cb = Int(val & 0xFF)
        self.init(name: name, r: cr, g: cg, b: cb, isBuiltIn: isBuiltIn)
    }

    public var nsColor: NSColor {
        NSColor(srgbRed: CGFloat(r) / 255.0, green: CGFloat(g) / 255.0, blue: CGFloat(b) / 255.0, alpha: 1.0)
    }

    /// 界面显示名称（内置 7 色及标准中文色标名按当前 App 语言动态本地化，兼容 Finder xattr 中英文别名）
    public var localizedName: String {
        let std = FinderTagColor.color(forTagName: name)
        if std != .none && (isBuiltIn || name == std.chineseName) {
            return std.localizedName
        }
        return name
    }
}

/// 颜色标签持久化与彩色圆点渲染仓库
public final class CustomTagStore: @unchecked Sendable {
    public static let shared = CustomTagStore()
    public static let didChangeNotification = Notification.Name("PrismCustomTagStoreDidChange")

    private let lock = NSLock()
    private var storedCustomTags: [CustomColorTag] = []

    public static let builtInTags: [CustomColorTag] = [
        CustomColorTag(name: "红色", r: 255, g: 59, b: 48, isBuiltIn: true),
        CustomColorTag(name: "橙色", r: 255, g: 149, b: 0, isBuiltIn: true),
        CustomColorTag(name: "黄色", r: 255, g: 204, b: 0, isBuiltIn: true),
        CustomColorTag(name: "绿色", r: 52, g: 199, b: 89, isBuiltIn: true),
        CustomColorTag(name: "蓝色", r: 0, g: 122, b: 255, isBuiltIn: true),
        CustomColorTag(name: "紫色", r: 175, g: 82, b: 222, isBuiltIn: true),
        CustomColorTag(name: "灰色", r: 142, g: 142, b: 147, isBuiltIn: true)
    ]

    private static var storeFileURL: URL {
        let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
        let dir = appSupport.appendingPathComponent("Prism", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.appendingPathComponent("custom_tags.json")
    }

    private init() {
        loadFromDisk()
    }

    private func loadFromDisk() {
        guard let data = try? Data(contentsOf: Self.storeFileURL),
              let decoded = try? JSONDecoder().decode([CustomColorTag].self, from: data) else {
            return
        }
        lock.lock()
        storedCustomTags = decoded
        lock.unlock()
    }

    private func saveToDiskLocked() {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        if let data = try? encoder.encode(storedCustomTags) {
            try? PrismAtomicFileWriter.write0600(data, to: Self.storeFileURL)
        }
    }

    public func allTags() -> [CustomColorTag] {
        lock.lock()
        let custom = storedCustomTags
        lock.unlock()
        return Self.builtInTags + custom
    }

    public func customTags() -> [CustomColorTag] {
        lock.lock()
        defer { lock.unlock() }
        return storedCustomTags
    }

    @discardableResult
    public func addCustomTag(name: String, r: Int, g: Int, b: Int) -> CustomColorTag? {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let tag = CustomColorTag(name: trimmed, r: r, g: g, b: b, isBuiltIn: false)
        lock.lock()
        storedCustomTags.removeAll { $0.name.caseInsensitiveCompare(trimmed) == .orderedSame }
        storedCustomTags.append(tag)
        saveToDiskLocked()
        lock.unlock()
        NotificationCenter.default.post(name: Self.didChangeNotification, object: nil)
        return tag
    }

    @discardableResult
    public func addCustomTag(name: String, hex: String) -> CustomColorTag? {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, let tag = CustomColorTag(name: trimmed, hex: hex, isBuiltIn: false) else { return nil }
        lock.lock()
        storedCustomTags.removeAll { $0.name.caseInsensitiveCompare(trimmed) == .orderedSame }
        storedCustomTags.append(tag)
        saveToDiskLocked()
        lock.unlock()
        NotificationCenter.default.post(name: Self.didChangeNotification, object: nil)
        return tag
    }

    public func removeCustomTag(name: String) {
        lock.lock()
        storedCustomTags.removeAll { $0.name == name }
        saveToDiskLocked()
        lock.unlock()
        NotificationCenter.default.post(name: Self.didChangeNotification, object: nil)
    }

    /// 根据标签名获取对应颜色（优先自定义标签，其次内置标签，最后稳定哈希色）
    public func color(forTagName name: String) -> NSColor {
        let clean = name.components(separatedBy: "\n").first?.trimmingCharacters(in: .whitespaces) ?? name
        lock.lock()
        let customMatch = storedCustomTags.first { $0.name.caseInsensitiveCompare(clean) == .orderedSame }
        lock.unlock()
        if let customMatch { return customMatch.nsColor }

        let stdColor = FinderTagColor.color(forTagName: clean)
        if stdColor != .none && stdColor.sortOrder < Self.builtInTags.count {
            return Self.builtInTags[stdColor.sortOrder].nsColor
        }
        var hash: UInt64 = 5381
        for byte in clean.utf8 {
            hash = ((hash << 5) &+ hash) &+ UInt64(byte)
        }
        let hue = CGFloat(hash % 360) / 360.0
        return NSColor(calibratedHue: hue, saturation: 0.72, brightness: 0.88, alpha: 1.0)
    }

    /// 生成真彩色实心圆点 NSImage（isTemplate = false，保证右键菜单和侧边栏显示真实颜色而非白色模板）
    public static func coloredDotImage(color: NSColor, size: CGFloat = 12) -> NSImage {
        let safeSize = max(4, min(128, size.isFinite ? size : 12))
        let px = max(8, Int((safeSize * 2).rounded()))
        guard let rep = NSBitmapImageRep(
            bitmapDataPlanes: nil,
            pixelsWide: px,
            pixelsHigh: px,
            bitsPerSample: 8,
            samplesPerPixel: 4,
            hasAlpha: true,
            isPlanar: false,
            colorSpaceName: .deviceRGB,
            bytesPerRow: 0,
            bitsPerPixel: 0
        ) else {
            return NSImage(size: NSSize(width: safeSize, height: safeSize))
        }
        rep.size = NSSize(width: safeSize, height: safeSize)
        if let ctx = NSGraphicsContext(bitmapImageRep: rep) {
            NSGraphicsContext.saveGraphicsState()
            NSGraphicsContext.current = ctx
            let inset: CGFloat = 1.2
            let rect = NSRect(x: inset, y: inset, width: safeSize - inset * 2, height: safeSize - inset * 2)
            let path = NSBezierPath(ovalIn: rect)
            color.setFill()
            path.fill()
            NSColor.black.withAlphaComponent(0.22).setStroke()
            path.lineWidth = 0.75
            path.stroke()
            ctx.flushGraphics()
            NSGraphicsContext.restoreGraphicsState()
        }
        let img = NSImage(size: NSSize(width: safeSize, height: safeSize))
        img.addRepresentation(rep)
        img.isTemplate = false
        return img
    }

    public func coloredDotImage(forTagName name: String, size: CGFloat = 12) -> NSImage {
        Self.coloredDotImage(color: color(forTagName: name), size: size)
    }
}
