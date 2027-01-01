import Foundation
import AppKit

/// macOS 原生 Finder 颜色标签枚举（完全兼容 Finder _kMDItemUserTags 索引编码）
public enum FinderTagColor: Int, CaseIterable, Codable, Sendable {
    case none = 0
    case gray = 1
    case green = 2
    case purple = 3
    case blue = 4
    case yellow = 5
    case red = 6
    case orange = 7

    public var chineseName: String {
        switch self {
        case .none: return "无颜色"
        case .red: return "红色"
        case .orange: return "橙色"
        case .yellow: return "黄色"
        case .green: return "绿色"
        case .blue: return "蓝色"
        case .purple: return "紫色"
        case .gray: return "灰色"
        }
    }

    public var englishName: String {
        switch self {
        case .none: return "None"
        case .red: return "Red"
        case .orange: return "Orange"
        case .yellow: return "Yellow"
        case .green: return "Green"
        case .blue: return "Blue"
        case .purple: return "Purple"
        case .gray: return "Gray"
        }
    }

    public var localizedName: String {
        L(chineseName, englishName)
    }

    public var displayName: String {
        localizedName
    }

    /// 标准系统色标在列表/分组中的固定排序索引（红→橙→黄→绿→蓝→紫→灰）
    public var sortOrder: Int {
        switch self {
        case .red: return 0
        case .orange: return 1
        case .yellow: return 2
        case .green: return 3
        case .blue: return 4
        case .purple: return 5
        case .gray: return 6
        case .none: return 999
        }
    }

    /// 标准系统色标对应的全部常见中英文别名（用于 Spotlight 查询与跨语言等价匹配）
    public var allAliases: [String] {
        switch self {
        case .none: return []
        case .red: return ["红色", "Red", "红"]
        case .orange: return ["橙色", "Orange", "橙"]
        case .yellow: return ["黄色", "Yellow", "黄"]
        case .green: return ["绿色", "Green", "绿"]
        case .blue: return ["蓝色", "Blue", "蓝"]
        case .purple: return ["紫色", "Purple", "紫"]
        case .gray: return ["灰色", "Gray", "Grey", "灰"]
        }
    }

    public var nsColor: NSColor {
        switch self {
        case .none: return .tertiaryLabelColor
        case .red: return .systemRed
        case .orange: return .systemOrange
        case .yellow: return .systemYellow
        case .green: return .systemGreen
        case .blue: return .systemBlue
        case .purple: return .systemPurple
        case .gray: return .systemGray
        }
    }

    /// 常见中英文标准颜色标签名称映射
    public static func color(forTagName name: String) -> FinderTagColor {
        let lower = name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        switch lower {
        case "red", "红色", "红": return .red
        case "orange", "橙色", "橙": return .orange
        case "yellow", "黄色", "黄": return .yellow
        case "green", "绿色", "绿": return .green
        case "blue", "蓝色", "蓝": return .blue
        case "purple", "紫色", "紫": return .purple
        case "gray", "grey", "灰色", "灰": return .gray
        default: return .none
        }
    }
}

public struct FinderTagEntry: Hashable, Codable, Sendable {
    public let name: String
    public let color: FinderTagColor

    public init(name: String, color: FinderTagColor) {
        self.name = name
        self.color = color
    }

    /// Finder xattr 字符串序列化格式："标签名\n颜色编号"
    public var xattrString: String {
        color == .none ? name : "\(name)\n\(color.rawValue)"
    }

    public static func parse(_ raw: String) -> FinderTagEntry {
        let parts = raw.split(separator: "\n", maxSplits: 1, omittingEmptySubsequences: false)
        let name = String(parts[0])
        if parts.count == 2, let code = Int(parts[1]), let c = FinderTagColor(rawValue: code) {
            return FinderTagEntry(name: name, color: c)
        }
        return FinderTagEntry(name: name, color: FinderTagColor.color(forTagName: name))
    }

    /// 判断任意两个标签名是否等价（仅对同一系统标准 7 色标签做中英文别名互通，如 Orange <-> 橙色）
    public static func tagName(_ lhs: String, matches rhs: String) -> Bool {
        let a = lhs.trimmingCharacters(in: .whitespacesAndNewlines)
        let b = rhs.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !a.isEmpty, !b.isEmpty else { return false }
        if a.caseInsensitiveCompare(b) == .orderedSame {
            return true
        }
        let bColor = FinderTagColor.color(forTagName: b)
        guard bColor != .none else { return false }
        return FinderTagColor.color(forTagName: a) == bColor
    }

    /// 判断当前标签是否与目标标签名等价（仅对同一系统标准 7 色标签做中英文别名互通，如 Orange <-> 橙色，不误伤同色自定义文本标签）
    public func matchesTagName(_ tagName: String) -> Bool {
        Self.tagName(name, matches: tagName)
    }

    /// 判断两个标签条目是否等价（标准色标按色标别名互通；自定义文本标签按名称大小写不敏感匹配）
    public func matchesEquivalentTag(_ other: FinderTagEntry) -> Bool {
        matchesTagName(other.name)
    }
}

/// 原生 macOS 颜色标签（_kMDItemUserTags）与 Finder 备注（kMDItemFinderComment）读写服务
/// 写入结果与 macOS Finder 100% 双向实时互通
public enum FileMetadataTagService {
    private static let userTagsXattr = "com.apple.metadata:_kMDItemUserTags"
    private static let finderCommentXattr = "com.apple.metadata:kMDItemFinderComment"

    // MARK: - Color Tags
    public static func readTags(for url: URL) -> [FinderTagEntry] {
        guard !CloudGuard.isDatalessOrSymlinkTargetDataless(url) else { return [] }
        if let data = getXattrData(path: url.path, name: userTagsXattr),
           let arr = try? PropertyListSerialization.propertyList(from: data, options: [], format: nil) as? [String] {
            return arr.map { FinderTagEntry.parse($0) }
        }
        // 回退读取 URLResourceValues
        if let vals = try? url.resourceValues(forKeys: [.tagNamesKey]), let names = vals.tagNames {
            return names.map { FinderTagEntry(name: $0, color: FinderTagColor.color(forTagName: $0)) }
        }
        return []
    }

    @discardableResult
    public static func writeTags(_ tags: [FinderTagEntry], for url: URL) -> Bool {
        guard !CloudGuard.isDatalessOrSymlinkTargetDataless(url) else { return false }
        if tags.isEmpty {
            _ = removeXattr(path: url.path, name: userTagsXattr)
            syncFinderInfoLabelColor(.none, for: url)
            return true
        }
        let rawList = tags.map(\.xattrString)
        guard let plist = try? PropertyListSerialization.data(fromPropertyList: rawList, format: .binary, options: 0) else {
            return false
        }
        let ok = setXattrData(path: url.path, name: userTagsXattr, data: plist)
        // 同步写入 com.apple.FinderInfo 颜色位（offset 9, bits 1-3），确保 kMDItemFSLabel 与旧版 Finder 脚本 100% 互通
        let primaryColor = tags.last(where: { $0.color != .none })?.color ?? .none
        syncFinderInfoLabelColor(primaryColor, for: url)
        return ok
    }

    private static let finderInfoXattr = "com.apple.FinderInfo"

    private static func syncFinderInfoLabelColor(_ color: FinderTagColor, for url: URL) {
        var info = getXattrData(path: url.path, name: finderInfoXattr) ?? Data(count: 32)
        if info.count < 32 {
            info.append(Data(count: 32 - info.count))
        }
        // FinderInfo byte 9: bits 1..3 存放 0..7 颜色标签码
        info[9] = (info[9] & 0xF1) | UInt8((color.rawValue & 0x07) << 1)
        _ = setXattrData(path: url.path, name: finderInfoXattr, data: info)
    }

    /// 获取当前 macOS 系统原生的标准色标写入名称（优先读取系统文件管理器 FavoriteTagNames，其次按系统首选语言回退）
    public static func preferredSystemTagName(
        for color: FinderTagColor,
        finderFavoriteTagNames: [String]? = nil,
        preferredLanguages: [String]? = nil
    ) -> String {
        guard color != .none else { return "" }
        let favorites = finderFavoriteTagNames
            ?? UserDefaults(suiteName: "com.apple.finder")?.stringArray(forKey: "FavoriteTagNames")
            ?? []
        for raw in favorites {
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { continue }
            if FinderTagColor.color(forTagName: trimmed) == color {
                return trimmed
            }
        }
        let primaryLang = (preferredLanguages ?? Locale.preferredLanguages).first?.lowercased() ?? ""
        return primaryLang.hasPrefix("zh") ? color.chineseName : color.englishName
    }

    /// 按当前 App 界面语言本地化展示标签名（标准 7 色别名统一转为当前语言名称，自定义标签原样保留）
    public static func localizedTagDisplayName(for rawName: String) -> String {
        let trimmed = rawName.components(separatedBy: "\n").first?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard !trimmed.isEmpty else { return rawName }
        let std = FinderTagColor.color(forTagName: trimmed)
        if std != .none {
            return std.localizedName
        }
        if let custom = CustomTagStore.shared.customTags().first(where: { $0.name.caseInsensitiveCompare(trimmed) == .orderedSame }) {
            return custom.name
        }
        return trimmed
    }

    /// 对标签条目数组按标准色标中英别名与自定义名大小写不敏感去重；存在多个同色别名时优先保留系统原生名称
    public static func deduplicatedTags(
        _ tags: [FinderTagEntry],
        preferredNameProvider: ((FinderTagColor) -> String)? = nil
    ) -> [FinderTagEntry] {
        let resolver = preferredNameProvider ?? { preferredSystemTagName(for: $0) }
        var result: [FinderTagEntry] = []
        var stdSlotByColor: [FinderTagColor: Int] = [:]
        var customSlotByKey: [String: Int] = [:]

        for entry in tags {
            let trimmed = entry.name.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { continue }
            let std = FinderTagColor.color(forTagName: trimmed)
            if std != .none {
                let preferred = resolver(std)
                if let idx = stdSlotByColor[std] {
                    // 若后出现的是系统原生首选名，原地替换为系统原生名以避免保留旧双语残留
                    if trimmed.caseInsensitiveCompare(preferred) == .orderedSame {
                        result[idx] = FinderTagEntry(name: trimmed, color: std)
                    }
                } else {
                    stdSlotByColor[std] = result.count
                    result.append(FinderTagEntry(name: trimmed, color: std))
                }
            } else {
                let key = trimmed.lowercased()
                if customSlotByKey[key] == nil {
                    customSlotByKey[key] = result.count
                    result.append(FinderTagEntry(name: trimmed, color: entry.color))
                }
            }
        }
        return result
    }

    /// 对标签名字符串数组做等价去重（标准色标中英文别名合并为单个，自定义标签按大小写不敏感去重）
    public static func deduplicatedTagNames(
        _ names: [String],
        preferredNameProvider: ((FinderTagColor) -> String)? = nil
    ) -> [String] {
        let entries = names.map { FinderTagEntry(name: $0, color: FinderTagColor.color(forTagName: $0)) }
        return deduplicatedTags(entries, preferredNameProvider: preferredNameProvider).map(\.name)
    }

    /// 切换某个标准颜色标签（已存在则一次性清理全部同色中英文别名，不存在则按系统原生名称写入）
    @discardableResult
    public static func toggleColorTag(
        _ color: FinderTagColor,
        for url: URL,
        preferredNameProvider: ((FinderTagColor) -> String)? = nil
    ) -> [FinderTagEntry] {
        let resolver = preferredNameProvider ?? { preferredSystemTagName(for: $0) }
        var current = readTags(for: url)
        if color == .none {
            current.removeAll()
        } else if current.contains(where: { $0.matchesTagName(color.chineseName) }) {
            current.removeAll { $0.matchesTagName(color.chineseName) }
            current = deduplicatedTags(current, preferredNameProvider: resolver)
        } else {
            current = deduplicatedTags(current, preferredNameProvider: resolver)
            current.append(FinderTagEntry(name: resolver(color), color: color))
        }
        _ = writeTags(current, for: url)
        return current
    }

    /// 统一单选与多选批量切换指定标签（返回 true 表示本次为添加，false 表示本次为移除）：
    /// 若全部目标均已包含该标签（含系统色标中英文别名与历史重复项），一次性全部移除；
    /// 否则仅为缺失项按系统原生标准名补齐，并顺手清理已有项的历史中英双份重复。
    @discardableResult
    public static func toggleNamedTag(
        _ tagName: String,
        for urls: [URL],
        preferredNameProvider: ((FinderTagColor) -> String)? = nil
    ) -> Bool {
        let trimmed = tagName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !urls.isEmpty else { return false }
        let resolver = preferredNameProvider ?? { preferredSystemTagName(for: $0) }
        let existingPerURL = urls.map { readTags(for: $0) }
        let allHaveTag = existingPerURL.allSatisfy { tags in
            tags.contains { $0.matchesTagName(trimmed) }
        }
        let mappedColor = FinderTagColor.color(forTagName: trimmed)
        let writeName = (mappedColor != .none) ? resolver(mappedColor) : trimmed
        if allHaveTag {
            for (url, tags) in zip(urls, existingPerURL) {
                let cleaned = deduplicatedTags(tags.filter { !$0.matchesTagName(trimmed) }, preferredNameProvider: resolver)
                _ = writeTags(cleaned, for: url)
            }
            return false
        } else {
            for (url, tags) in zip(urls, existingPerURL) {
                let deduped = deduplicatedTags(tags, preferredNameProvider: resolver)
                if deduped.contains(where: { $0.matchesTagName(trimmed) }) {
                    // 就地治愈该文件已有的双语重复残留
                    if deduped != tags {
                        _ = writeTags(deduped, for: url)
                    }
                } else {
                    var updated = deduped
                    updated.append(FinderTagEntry(name: writeName, color: mappedColor))
                    _ = writeTags(updated, for: url)
                }
            }
            return true
        }
    }

    /// 添加自定义文本标签（可附带颜色）
    @discardableResult
    public static func addCustomTag(name: String, color: FinderTagColor = .none, for url: URL) -> [FinderTagEntry] {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return readTags(for: url) }
        var current = readTags(for: url)
        current.removeAll { $0.matchesTagName(trimmed) }
        current.append(FinderTagEntry(name: trimmed, color: color))
        _ = writeTags(current, for: url)
        return current
    }

    // MARK: - Finder Comment
    public static func readFinderComment(for url: URL) -> String {
        guard let data = getXattrData(path: url.path, name: finderCommentXattr) else { return "" }
        if let str = try? PropertyListSerialization.propertyList(from: data, options: [], format: nil) as? String {
            return str
        }
        return String(data: data, encoding: .utf8) ?? ""
    }

    @discardableResult
    public static func writeFinderComment(_ comment: String, for url: URL) -> Bool {
        let trimmed = comment.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty {
            _ = removeXattr(path: url.path, name: finderCommentXattr)
            return true
        }
        guard let plist = try? PropertyListSerialization.data(fromPropertyList: trimmed, format: .binary, options: 0) else {
            return false
        }
        return setXattrData(path: url.path, name: finderCommentXattr, data: plist)
    }

    // MARK: - Low-level POSIX xattr helpers
    private static let maxXattrBytes = 1_048_576 // 1 MiB cap against pathological xattrs

    private static func getXattrData(path: String, name: String) -> Data? {
        let len = getxattr(path, name, nil, 0, 0, XATTR_NOFOLLOW)
        guard len > 0, len <= maxXattrBytes else { return nil }
        var buffer = Data(count: len)
        let readLen = buffer.withUnsafeMutableBytes { ptr in
            getxattr(path, name, ptr.baseAddress, len, 0, XATTR_NOFOLLOW)
        }
        guard readLen == len else { return nil }
        return buffer
    }

    private static func setXattrData(path: String, name: String, data: Data) -> Bool {
        let rc = data.withUnsafeBytes { ptr in
            setxattr(path, name, ptr.baseAddress, data.count, 0, XATTR_NOFOLLOW)
        }
        return rc == 0
    }

    private static func removeXattr(path: String, name: String) -> Bool {
        let rc = removexattr(path, name, XATTR_NOFOLLOW)
        return rc == 0 || errno == ENOATTR
    }
}
