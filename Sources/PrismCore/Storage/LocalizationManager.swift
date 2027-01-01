import Foundation
import os

/// 原生多语言与外置语言包插件管理器
/// - 内置完整简体中文 (`zh-Hans`) 与英文 (`en`)，默认跟随系统 (`system`)
/// - 外置插件目录：`~/Library/Application Support/Prism/Languages/*.json`
/// 用户或社区只需放入 `ja.json`、`de.json`、`fr.json` 等标准 JSON 文件即可自动识别加载，无需重新编译
public final class LocalizationManager: @unchecked Sendable {
    public static let shared = LocalizationManager()
    public static let didChangeNotification = Notification.Name("PrismLocalizationDidChange")

    public struct LanguageOption: Sendable, Equatable {
        public let code: String
        public let displayName: String
        public let isExternalPlugin: Bool
    }

    private struct State: Sendable {
        var activeCode: String = "system"
        var externalPacks: [String: [String: String]] = [:]
        var bundledPacks: [String: [String: String]] = [:]
        var cachedResolvedCode: String = "en"
        var cachedIsZh: Bool = false
        var cachedActiveExtPack: [String: String]? = nil
        var cachedActiveBunPack: [String: String]? = nil

        mutating func rebuildCache(preferredLanguages: [String] = Locale.preferredLanguages) {
            let resolved: String
            if activeCode != "system" {
                resolved = activeCode
            } else {
                resolved = LocalizationManager.computeResolvedCode(
                    preferredLanguages: preferredLanguages,
                    externalPacks: externalPacks,
                    bundledPacks: bundledPacks
                )
            }
            cachedResolvedCode = resolved
            cachedIsZh = resolved.lowercased().hasPrefix("zh")
            cachedActiveExtPack = externalPacks[resolved]
            cachedActiveBunPack = (resolved != "en" && resolved != "zh-Hans") ? bundledPacks[resolved] : nil
        }
    }

    private let stateLock = OSAllocatedUnfairLock(initialState: State())
    private var localeObserver: NSObjectProtocol?

    public let languagesDirectory: URL = {
        let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support")
        let dir = appSupport.appendingPathComponent("Prism/Languages", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        return dir
    }()

    private init() {
        loadBundledPacks()
        reloadExternalPacks()
        localeObserver = NotificationCenter.default.addObserver(
            forName: NSLocale.currentLocaleDidChangeNotification,
            object: nil,
            queue: nil
        ) { [weak self] _ in
            self?.refreshLocaleCache()
        }
    }

    public func refreshLocaleCache() {
        stateLock.withLock { $0.rebuildCache() }
    }

    public func setLanguage(_ code: String) {
        let changed = stateLock.withLock { state -> Bool in
            let diff = (state.activeCode != code)
            state.activeCode = code
            state.rebuildCache()
            return diff
        }
        if changed {
            DispatchQueue.main.async {
                NotificationCenter.default.post(name: Self.didChangeNotification, object: code)
            }
        }
    }

    public func currentLanguageCode() -> String {
        stateLock.withLock { $0.activeCode }
    }

    private static func computeResolvedCode(
        preferredLanguages: [String],
        externalPacks: [String: [String: String]],
        bundledPacks: [String: [String: String]]
    ) -> String {
        // 按 macOS 首选语言优先级依次匹配：外置语言包 -> 内置打包语言包（fr/es/ru 等）-> 内置中文/英文；均不匹配时回退英文
        for preferred in preferredLanguages {
            let trimmed = preferred.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { continue }
            let lower = trimmed.lowercased()
            let short = String(lower.prefix(2))
            if externalPacks[trimmed] != nil { return trimmed }
            if externalPacks[lower] != nil { return lower }
            if externalPacks[short] != nil { return short }
            if bundledPacks[trimmed] != nil { return trimmed }
            if bundledPacks[lower] != nil { return lower }
            if bundledPacks[short] != nil { return short }
            if lower.hasPrefix("zh") { return "zh-Hans" }
            if lower.hasPrefix("en") { return "en" }
        }
        return "en"
    }

    public func resolvedLanguageCode() -> String {
        stateLock.withLock { $0.cachedResolvedCode }
    }

    public func resolvedLanguageCode(preferredLanguages: [String]) -> String {
        stateLock.withLock { state in
            if state.activeCode != "system" { return state.activeCode }
            return Self.computeResolvedCode(
                preferredLanguages: preferredLanguages,
                externalPacks: state.externalPacks,
                bundledPacks: state.bundledPacks
            )
        }
    }

    private static let validLangCodeRegex = try? NSRegularExpression(pattern: "^[A-Za-z0-9_-]{2,32}$")
    private static let maxExternalPackBytes: off_t = 2 * 1024 * 1024

    /// 提取 printf 格式化占位符签名序列（忽略 %% 转义），防止外置翻译包占位符错配导致 String(format:) EXC_BAD_ACCESS
    internal static func printfFormatSignature(_ text: String) -> [String] {
        var sig: [String] = []
        let chars = Array(text.unicodeScalars)
        var i = 0
        while i < chars.count {
            if chars[i] == "%" {
                if i + 1 < chars.count && chars[i + 1] == "%" {
                    i += 2
                    continue
                }
                // 排除自然语言百分比（如 "100% offline" / "50% local" / "100%" 结尾），避免误判为 printf 占位符
                let precededByDigit = (i > 0 && chars[i - 1] >= "0" && chars[i - 1] <= "9")
                let followedBySpaceOrEnd = (i + 1 >= chars.count || chars[i + 1] == " " || chars[i + 1] == ")" || chars[i + 1] == "," || chars[i + 1] == ".")
                if precededByDigit && followedBySpaceOrEnd {
                    i += 1
                    continue
                }
                i += 1
                // positional index e.g. 1$
                var posPrefix = ""
                var j = i
                while j < chars.count && chars[j] >= "0" && chars[j] <= "9" { j += 1 }
                if j > i && j < chars.count && chars[j] == "$" {
                    posPrefix = String(chars[i...j].map(Character.init))
                    i = j + 1
                }
                // flags
                while i < chars.count && "-+ #0'".unicodeScalars.contains(chars[i]) { i += 1 }
                // width
                if i < chars.count && chars[i] == "*" {
                    sig.append("*")
                    i += 1
                } else {
                    while i < chars.count && chars[i] >= "0" && chars[i] <= "9" { i += 1 }
                }
                // precision
                if i < chars.count && chars[i] == "." {
                    i += 1
                    if i < chars.count && chars[i] == "*" {
                        sig.append("*")
                        i += 1
                    } else {
                        while i < chars.count && chars[i] >= "0" && chars[i] <= "9" { i += 1 }
                    }
                }
                // length modifiers
                var lenMod = ""
                while i < chars.count && "hlqLjzt".unicodeScalars.contains(chars[i]) {
                    lenMod.append(Character(chars[i]))
                    i += 1
                }
                if i < chars.count {
                    let conv = Character(chars[i])
                    let normConv: String
                    switch conv {
                    case "d", "i": normConv = "d"
                    case "u", "o", "x", "X": normConv = "u"
                    case "f", "F", "e", "E", "g", "G", "a", "A": normConv = "f"
                    case "@": normConv = "@"
                    case "s", "S": normConv = "s"
                    case "c", "C": normConv = "c"
                    case "p": normConv = "p"
                    default: normConv = String(conv)
                    }
                    sig.append(posPrefix + lenMod + normConv)
                    i += 1
                }
            } else {
                i += 1
            }
        }
        return sig
    }

    internal static func isFormatCompatible(_ candidate: String, with reference: String) -> Bool {
        let refSig = printfFormatSignature(reference)
        let candSig = printfFormatSignature(candidate)
        return refSig == candSig
    }

    /// 统一安全加载单个 JSON 语言包：校验语言码正则、禁止软链/FIFO、2MB 上限与 CloudGuard 拦截
    private static func readValidatedLanguagePack(at url: URL) -> (code: String, dict: [String: String])? {
        guard url.pathExtension.lowercased() == "json" else { return nil }
        let code = url.deletingPathExtension().lastPathComponent
        let range = NSRange(location: 0, length: code.utf16.count)
        guard validLangCodeRegex?.firstMatch(in: code, range: range) != nil else { return nil }
        var st = stat()
        guard lstat(url.path, &st) == 0,
              (st.st_mode & S_IFMT) == S_IFREG,
              st.st_size >= 0 && st.st_size <= maxExternalPackBytes,
              !CloudGuard.isDatalessOrSymlinkTargetDataless(url) else { return nil }
        guard let data = try? Data(contentsOf: url),
              let dict = try? JSONDecoder().decode([String: String].self, from: data) else { return nil }
        return (code, dict)
    }

    public func reloadExternalPacks() {
        var loaded: [String: [String: String]] = [:]
        if let urls = try? FileManager.default.contentsOfDirectory(at: languagesDirectory, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles]) {
            for url in urls {
                if let parsed = Self.readValidatedLanguagePack(at: url) {
                    loaded[parsed.code] = parsed.dict
                }
            }
        }
        let snapshot = loaded
        stateLock.withLock { state in
            state.externalPacks = snapshot
            state.rebuildCache()
        }
    }

    public func availableLanguages() -> [LanguageOption] {
        reloadExternalPacks()
        var list: [LanguageOption] = [
            LanguageOption(code: "system", displayName: t("lang.system", "跟随系统 (Auto)"), isExternalPlugin: false),
            LanguageOption(code: "zh-Hans", displayName: "简体中文 (Chinese Simplified)", isExternalPlugin: false),
            LanguageOption(code: "en", displayName: "English", isExternalPlugin: false)
        ]
        let (bundled, externals) = stateLock.withLock { ($0.bundledPacks, $0.externalPacks) }
        var seenCodes: Set<String> = ["system", "zh-Hans", "en"]
        for (code, dict) in bundled.sorted(by: { $0.key < $1.key }) where !seenCodes.contains(code) {
            seenCodes.insert(code)
            let isOverridden = externals[code] != nil
            let name = (externals[code]?["meta.languageName"] ?? dict["meta.languageName"]) ?? code
            let display = isOverridden ? "\(name) \(L("[插件]", "[Pack]"))" : name
            list.append(LanguageOption(code: code, displayName: display, isExternalPlugin: isOverridden))
        }
        for (code, dict) in externals.sorted(by: { $0.key < $1.key }) where !seenCodes.contains(code) {
            seenCodes.insert(code)
            let name = dict["meta.languageName"] ?? code
            list.append(LanguageOption(code: code, displayName: "\(name) \(L("[插件]", "[Pack]"))", isExternalPlugin: true))
        }
        return list
    }

    // bundledPacks is stored inside stateLock

    private func loadBundledPacks() {
        var loaded: [String: [String: String]] = [:]
        var candidateDirs: [URL] = []
        if let resURL = Bundle.main.resourceURL {
            candidateDirs.append(resURL.appendingPathComponent("Languages", isDirectory: true))
        }
        #if DEBUG
        // 仅在开发/测试态允许回退到 CWD/Resources/Languages，Release 严格只读签名 Bundle 内部资源
        let cwdLangDir = URL(fileURLWithPath: FileManager.default.currentDirectoryPath, isDirectory: true)
            .appendingPathComponent("Resources/Languages", isDirectory: true)
        candidateDirs.append(cwdLangDir)
        #endif

        for dir in candidateDirs {
            guard let urls = try? FileManager.default.contentsOfDirectory(
                at: dir,
                includingPropertiesForKeys: nil,
                options: [.skipsHiddenFiles]
            ) else { continue }
            for url in urls {
                guard let parsed = Self.readValidatedLanguagePack(at: url), loaded[parsed.code] == nil else { continue }
                loaded[parsed.code] = parsed.dict
            }
            if !loaded.isEmpty { break }
        }
        let snapshot = loaded
        stateLock.withLock { state in
            state.bundledPacks = snapshot
            state.rebuildCache()
        }
    }

    /// 返回可用于导出模板的基准语言列表（默认首项为英文，同时支持简体中文与已安装的外置语言包）
    public func exportableTemplateSources() -> [(code: String, displayName: String)] {
        reloadExternalPacks()
        var sources: [(String, String)] = [
            ("en", L("English (默认完整英文模板)", "English (Default Full Template)")),
            ("zh-Hans", L("简体中文 (完整中文基准包)", "Simplified Chinese (Full ZH Catalog)"))
        ]
        let externals = stateLock.withLock { $0.externalPacks }
        for (code, dict) in externals.sorted(by: { $0.key < $1.key }) where code != "en" && code != "zh-Hans" && code != "system" {
            let name = dict["meta.languageName"] ?? code
            sources.append((code, "\(name) (\(code).json)"))
        }
        return sources
    }

    /// 导出完整全量语言模板 JSON（默认导出英文，也支持选择简体中文或任意已安装语言包作为翻译底本）
    public func exportLanguageTemplate(sourceCode: String = "en", to url: URL) throws {
        let range = NSRange(location: 0, length: sourceCode.utf16.count)
        let safeSourceCode: String = (Self.validLangCodeRegex?.firstMatch(in: sourceCode, range: range) != nil) ? sourceCode : "en"
        reloadExternalPacks()
        loadBundledPacks()
        let (bundledEn, bundledZh, extPack) = stateLock.withLock {
            ($0.bundledPacks["en"] ?? [:], $0.bundledPacks["zh-Hans"] ?? [:], $0.externalPacks[safeSourceCode])
        }

        // 始终以完整全量 Key 集合（内置表 + 全仓库提取词表）作为骨架，确保零遗漏
        var template: [String: String] = [:]
        for (k, v) in Self.englishTable { template[k] = v }
        for (k, v) in bundledEn { template[k] = v }

        if safeSourceCode == "zh-Hans" {
            for (k, v) in Self.chineseTable { template[k] = v }
            for (k, v) in bundledZh { template[k] = v }
            template["meta.languageName"] = "简体中文 (Template - rename file to ja.json / de.json / fr.json)"
            template["meta.languageCode"] = "zh-Hans"
        } else if safeSourceCode != "en", let extPack {
            for (k, v) in extPack where !v.isEmpty { template[k] = v }
            let baseName = extPack["meta.languageName"] ?? safeSourceCode
            template["meta.languageName"] = "\(baseName) (Exported Copy)"
            template["meta.languageCode"] = safeSourceCode
        } else {
            template["meta.languageName"] = "English (Full Template - rename file to ja.json / de.json / fr.json)"
            template["meta.languageCode"] = "en"
        }

        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        let data = try encoder.encode(template)
        try PrismAtomicFileWriter.write0600(data, to: url)
    }

    /// 导出英语基准模板 JSON（兼容旧调用签名，导出完整全量词表）
    public func exportEnglishTemplate(to url: URL) throws {
        try exportLanguageTemplate(sourceCode: "en", to: url)
    }

    /// 当前生效语言是否为英文（非中文时均默认归入英文界面）
    public var isEnglish: Bool {
        stateLock.withLock { !$0.cachedIsZh }
    }

    /// 查找本地化文案：外部插件包 -> 内置打包语言包 -> 内置词表 -> fallback
    public func t(_ key: String, _ fallback: String) -> String {
        let (resolved, isZh, ext, bun) = stateLock.withLock { state -> (String, Bool, String?, String?) in
            (state.cachedResolvedCode, state.cachedIsZh, state.cachedActiveExtPack?[key], state.cachedActiveBunPack?[key])
        }
        let refFormat = Self.englishTable[key] ?? fallback
        if let ext, !ext.isEmpty, Self.isFormatCompatible(ext, with: refFormat) { return ext }
        if let bun, !bun.isEmpty, Self.isFormatCompatible(bun, with: refFormat) { return bun }
        if resolved == "en", let enVal = Self.englishTable[key] {
            return enVal
        }
        if resolved == "zh-Hans", let zhVal = Self.chineseTable[key] {
            return zhVal
        }
        if !isZh, let enVal = Self.englishTable[key] {
            return enVal
        }
        return fallback
    }

    /// 内联双语辅助方法：优先匹配外置语言包，其次内置打包语言包（fr/es/ru 等），否则按当前生效语言返回简体中文或英文
    public func bi(_ zh: String, _ en: String) -> String {
        let fastResult: String? = stateLock.withLock { state in
            if state.cachedActiveExtPack == nil && state.cachedActiveBunPack == nil {
                return state.cachedIsZh ? zh : en
            }
            return nil
        }
        if let fastResult { return fastResult }
        let (isZh, extPack, bunPack) = stateLock.withLock {
            ($0.cachedIsZh, $0.cachedActiveExtPack, $0.cachedActiveBunPack)
        }
        if let pack = extPack {
            if let hit = pack[en], !hit.isEmpty, Self.isFormatCompatible(hit, with: en) { return hit }
            if let hit = pack[zh], !hit.isEmpty, Self.isFormatCompatible(hit, with: zh) { return hit }
        }
        if let pack = bunPack {
            if let hit = pack[en], !hit.isEmpty, Self.isFormatCompatible(hit, with: en) { return hit }
            if let hit = pack[zh], !hit.isEmpty, Self.isFormatCompatible(hit, with: zh) { return hit }
        }
        return isZh ? zh : en
    }

    // MARK: - 内置简体中文 & 英文词典（后续新增语言直接按此 Key 集编写 JSON 即可）
    public static let chineseTable: [String: String] = [
        "lang.system": "跟随系统 (Auto)",
        "toolbar.sidebar": "侧边栏",
        "toolbar.sidebar.tip": "显示或隐藏左侧边栏 (⌃⌘S)",
        "toolbar.dualPane": "双栏",
        "toolbar.dualPane.tip": "开启或关闭双栏分屏 (⌘\\)",
        "toolbar.share": "共享",
        "toolbar.share.tip": "通过 AirDrop、系统共享或局域网传输分享选中项目",
        "toolbar.search": "搜索",
        "toolbar.search.tip": "全局搜索 (⌘P)",
        "toolbar.inspector": "属性",
        "toolbar.inspector.tip": "详细属性 (⌘I)",
        "toolbar.junk": "清理",
        "toolbar.junk.tip": "垃圾清理与定时删",
        "toolbar.git": "Git",
        "toolbar.git.tip": "Git 可视化面板",
        "toolbar.terminal": "终端",
        "toolbar.terminal.tip": "内置交互式系统终端",
        "toolbar.clipboard": "剪贴板",
        "toolbar.clipboard.tip": "剪贴板历史",
        "toolbar.diskUsage": "存储分析",
        "toolbar.diskUsage.tip": "存储分析中心（空间透视 / 智能去重 / 膨胀雷达）",
        "toolbar.shelf": "暂存架",
        "toolbar.shelf.tip": "悬浮文件暂存架",
        "toolbar.purge": "释放内存",
        "toolbar.purge.tip": "立即释放缓存与 GPU 内存",
        "toolbar.settings": "设置",
        "toolbar.settings.tip": "外观、语言、缓存与快捷键设置 (⌘,)",
        "toolbar.newTab": "新标签",
        "toolbar.newTab.tip": "新建标签页 (⌘T)",
        "ctx.open": "打开 / 进入",
        "ctx.showPackageContents": "显示包内容",
        "ctx.openWith": "打开方式",
        "ctx.openInNewTab": "在新标签页中打开",
        "ctx.archiveReader": "在压缩包阅读器中直接浏览（免解压）",
        "ctx.quickLook": "空格快速预览",
        "ctx.inspector": "详细属性 (⌘I)",
        "ctx.duplicate": "复制副本 (⌘D)",
        "ctx.compressZip": "压缩为 ZIP",
        "ctx.createAlias": "制作替身 / 快捷方式 (Alias)",
        "ctx.share": "共享… (AirDrop / 系统扩展)",
        "ctx.airdrop": "通过 AirDrop 隔空投送",
        "ctx.localsend": "通过 LAN Transfer 局域网分享",
        "ctx.quickActions": "快速操作与系统服务",
        "ctx.sortBy": "排序方式",
        "ctx.groupBy": "分组方式",
        "ctx.colorTags": "颜色标签",
        "ctx.starRating": "星级评分",
        "ctx.moveToTrash": "移至废纸篓 (F8)"
    ]

    public static let englishTable: [String: String] = [
        "lang.system": "Follow System (Auto)",
        "toolbar.sidebar": "Sidebar",
        "toolbar.sidebar.tip": "Show or Hide Sidebar (⌃⌘S)",
        "toolbar.dualPane": "Dual Pane",
        "toolbar.dualPane.tip": "Toggle Dual Pane Split (⌘\\)",
        "toolbar.share": "Share",
        "toolbar.share.tip": "Share via AirDrop, macOS Share Sheet, or LAN Transfer",
        "toolbar.search": "Search",
        "toolbar.search.tip": "Hybrid Command Search (⌘P)",
        "toolbar.inspector": "Info",
        "toolbar.inspector.tip": "Inspector & Media Metadata (⌘I)",
        "toolbar.junk": "Cleaner",
        "toolbar.junk.tip": "Smart Junk Cleaner & Scheduled Cleanup",
        "toolbar.git": "Git",
        "toolbar.git.tip": "Visual Git Panel",
        "toolbar.terminal": "Terminal",
        "toolbar.terminal.tip": "Integrated Interactive System Terminal",
        "toolbar.clipboard": "Clipboard",
        "toolbar.clipboard.tip": "Clipboard History",
        "toolbar.diskUsage": "Storage",
        "toolbar.diskUsage.tip": "Storage Center (Disk Usage / Dedupe / Growth Radar)",
        "toolbar.shelf": "Drop Shelf",
        "toolbar.shelf.tip": "Floating File Drop Shelf",
        "toolbar.purge": "Purge RAM",
        "toolbar.purge.tip": "Purge Cache & GPU Memory Now",
        "toolbar.settings": "Settings",
        "toolbar.settings.tip": "Appearance, Language, Cache & Shortcuts (⌘,)",
        "toolbar.newTab": "New Tab",
        "toolbar.newTab.tip": "Open New Tab (⌘T)",
        "ctx.open": "Open",
        "ctx.showPackageContents": "Show Package Contents",
        "ctx.openWith": "Open With",
        "ctx.openInNewTab": "Open in New Tab",
        "ctx.archiveReader": "Browse Inside Archive (No Extract)",
        "ctx.quickLook": "Quick Look",
        "ctx.inspector": "Get Info & Media Specs (⌘I)",
        "ctx.duplicate": "Duplicate (⌘D)",
        "ctx.compressZip": "Compress to ZIP",
        "ctx.createAlias": "Make Alias / Shortcut",
        "ctx.share": "Share… (AirDrop & System Extensions)",
        "ctx.airdrop": "Send via AirDrop",
        "ctx.localsend": "Share via LAN Transfer (LAN)",
        "ctx.quickActions": "Quick Actions & Services",
        "ctx.sortBy": "Sort By",
        "ctx.groupBy": "Group By",
        "ctx.colorTags": "Color Tags",
        "ctx.starRating": "Star Rating",
        "ctx.moveToTrash": "Move to Trash (F8)"
    ]
}

/// 便捷全局本地化函数（Key 查表）
public func L10n(_ key: String, _ fallback: String) -> String {
    LocalizationManager.shared.t(key, fallback)
}

/// 便捷全局双语函数（简体中文 / 英文，并自动兼容外置语言包）
public func L(_ zh: String, _ en: String) -> String {
    LocalizationManager.shared.bi(zh, en)
}
