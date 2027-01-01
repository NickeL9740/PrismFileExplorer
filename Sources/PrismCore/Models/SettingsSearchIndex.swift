import Foundation

/// 偏好设置中英文双语精准搜索条目
/// 每个条目对应设置窗口中的一个具体设置项（含分类索引、Addon 二级子标签索引与行定位锚点），
/// 保证中英文任意查询都能精准命中并跳转到完全一致的目标位置。
public struct SettingsSearchEntry: Sendable, Equatable, Hashable {
    public let id: String
    public let categoryIndex: Int
    public let addonSubTabIndex: Int?
    public let categoryTitleZH: String
    public let categoryTitleEN: String
    public let sectionTitleZH: String
    public let sectionTitleEN: String
    public let titleZH: String
    public let titleEN: String
    public let subtitleZH: String
    public let subtitleEN: String
    /// 用于在当前页面视图树中精确定位并高亮滚动的目标行标题前缀（与渲染文案严格对应）
    public let matchAnchorTitle: String
    /// 可选英文锚点标题（用于英文界面中独立于 titleEN 的行定位）
    public let matchAnchorTitleEN: String?
    public let keywords: [String]

    public init(
        id: String,
        categoryIndex: Int,
        addonSubTabIndex: Int? = nil,
        categoryTitleZH: String,
        categoryTitleEN: String,
        sectionTitleZH: String,
        sectionTitleEN: String,
        titleZH: String,
        titleEN: String,
        subtitleZH: String = "",
        subtitleEN: String = "",
        matchAnchorTitle: String? = nil,
        matchAnchorTitleEN: String? = nil,
        keywords: [String] = []
    ) {
        self.id = id
        self.categoryIndex = categoryIndex
        self.addonSubTabIndex = addonSubTabIndex
        self.categoryTitleZH = categoryTitleZH
        self.categoryTitleEN = categoryTitleEN
        self.sectionTitleZH = sectionTitleZH
        self.sectionTitleEN = sectionTitleEN
        self.titleZH = titleZH
        self.titleEN = titleEN
        self.subtitleZH = subtitleZH
        self.subtitleEN = subtitleEN
        self.matchAnchorTitle = matchAnchorTitle ?? titleZH
        self.matchAnchorTitleEN = matchAnchorTitleEN
        self.keywords = keywords
    }

    /// 双语视图定位候选集合（优先当前语言锚点，同时兼容中英标题与稳定 ID）
    public var localizedMatchAnchorCandidates: [String] {
        if LocalizationManager.shared.isEnglish {
            return [matchAnchorTitleEN, titleEN, matchAnchorTitle, titleZH].compactMap { $0 }
        }
        return [matchAnchorTitle, titleZH, matchAnchorTitleEN, titleEN].compactMap { $0 }
    }

    public var localizedTitle: String { LocalizationManager.shared.isEnglish ? titleEN : titleZH }
    public var localizedSubtitle: String { LocalizationManager.shared.isEnglish ? subtitleEN : subtitleZH }
    public var localizedCategoryTitle: String { LocalizationManager.shared.isEnglish ? categoryTitleEN : categoryTitleZH }
    public var localizedSectionTitle: String { LocalizationManager.shared.isEnglish ? sectionTitleEN : sectionTitleZH }
}

public struct SettingsSearchResult: Sendable, Equatable {
    public let entry: SettingsSearchEntry
    public let score: Int
    public let matchedEnglish: Bool

    public init(entry: SettingsSearchEntry, score: Int, matchedEnglish: Bool) {
        self.entry = entry
        self.score = score
        self.matchedEnglish = matchedEnglish
    }
}

/// 偏好设置双语搜索引擎（零 AppKit 依赖，纯核心逻辑，支持中英混输、多词 AND 过滤与相关度排序）
public enum SettingsSearchEngine {

    // MARK: - Tokenization & Normalization

    /// 将用户输入拆分为标准化搜索词（支持空格/标点分词，并自动切分中英混排边界，如 "本地ocr" -> ["本地", "ocr"]）
    public static func tokenize(_ raw: String) -> [String] {
        let folded = raw
            .folding(options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive], locale: .current)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !folded.isEmpty else { return [] }

        var tokens: [String] = []
        var current = ""
        var prevKind: CharKind = .other

        for scalar in folded.unicodeScalars {
            let kind = classify(scalar)
            if kind == .separator {
                if !current.isEmpty {
                    tokens.append(current)
                    current.removeAll(keepingCapacity: true)
                }
                prevKind = .separator
                continue
            }
            if !current.isEmpty && ((prevKind == .cjk && kind == .latinOrDigit) || (prevKind == .latinOrDigit && kind == .cjk)) {
                tokens.append(current)
                current.removeAll(keepingCapacity: true)
            }
            current.unicodeScalars.append(scalar)
            prevKind = kind
        }
        if !current.isEmpty {
            tokens.append(current)
        }
        // 去重保持顺序
        var seen: Set<String> = []
        return tokens.filter { seen.insert($0).inserted }
    }

    private enum CharKind {
        case cjk
        case latinOrDigit
        case separator
        case other
    }

    private static func classify(_ scalar: UnicodeScalar) -> CharKind {
        let v = scalar.value
        if CharacterSet.whitespacesAndNewlines.contains(scalar)
            || scalar == "/" || scalar == "\\" || scalar == "," || scalar == "，"
            || scalar == "、" || scalar == "·" || scalar == ":" || scalar == "："
            || scalar == "(" || scalar == ")" || scalar == "（" || scalar == "）"
            || scalar == "[" || scalar == "]" || scalar == "「" || scalar == "」" {
            return .separator
        }
        if (0x4E00...0x9FFF).contains(v)
            || (0x3400...0x4DBF).contains(v)
            || (0xF900...0xFAFF).contains(v) {
            return .cjk
        }
        if CharacterSet.alphanumerics.contains(scalar) || scalar == "-" || scalar == "_" || scalar == "." || scalar == "+" {
            return .latinOrDigit
        }
        return .other
    }

    private static func normalizeText(_ s: String) -> String {
        s.folding(options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive], locale: .current)
    }

    /// 去除连字符、下划线与空格的紧凑形式，支持 "autopaste" 匹配 "auto-paste" / "auto paste"
    private static func compactAlnum(_ s: String) -> String {
        String(normalizeText(s).unicodeScalars.filter { CharacterSet.alphanumerics.contains($0) })
    }

    // MARK: - Search API

    /// 执行中英文双语精准搜索：所有分词必须全部命中（AND 逻辑），按标题/别名/分组/副标题权重降序排列。
    public static func search(
        query: String,
        dynamicEntries: [SettingsSearchEntry] = [],
        limit: Int = 50
    ) -> [SettingsSearchResult] {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return [] }

        let tokens = tokenize(trimmed)
        guard !tokens.isEmpty else { return [] }
        let fullQueryNorm = normalizeText(trimmed)
        let fullQueryCompact = compactAlnum(trimmed)
        let queryHasASCII = trimmed.unicodeScalars.contains { $0.isASCII && CharacterSet.letters.contains($0) }

        let corpus = builtInEntries + dynamicEntries
        var hits: [(order: Int, result: SettingsSearchResult)] = []
        hits.reserveCapacity(32)

        for (idx, entry) in corpus.enumerated() {
            let tZH = normalizeText(entry.titleZH)
            let tEN = normalizeText(entry.titleEN)
            let tENCompact = compactAlnum(entry.titleEN)
            let sZH = normalizeText(entry.subtitleZH)
            let sEN = normalizeText(entry.subtitleEN)
            let secZH = normalizeText(entry.sectionTitleZH)
            let secEN = normalizeText(entry.sectionTitleEN)
            let catZH = normalizeText(entry.categoryTitleZH)
            let catEN = normalizeText(entry.categoryTitleEN)
            let kwNorms = entry.keywords.map { normalizeText($0) }
            let kwCompacts = entry.keywords.map { compactAlnum($0) }

            var totalScore = 0
            var enScore = 0
            var zhScore = 0
            var allMatched = true

            // 整句完全匹配加分
            if tZH == fullQueryNorm {
                totalScore += 140
                zhScore += 140
            } else if tEN == fullQueryNorm || (!fullQueryCompact.isEmpty && tENCompact == fullQueryCompact) {
                totalScore += 140
                enScore += 140
            } else if tZH.contains(fullQueryNorm) {
                totalScore += 45
                zhScore += 45
            } else if tEN.contains(fullQueryNorm) {
                totalScore += 45
                enScore += 45
            }

            for tok in tokens {
                let tokCompact = compactAlnum(tok)
                var bestTokScore = 0
                var tokHitEN = false
                var tokHitZH = false

                // 1. 中文标题
                if tZH == tok {
                    bestTokScore = max(bestTokScore, 100); tokHitZH = true
                } else if tZH.hasPrefix(tok) {
                    bestTokScore = max(bestTokScore, 75); tokHitZH = true
                } else if tZH.contains(tok) {
                    bestTokScore = max(bestTokScore, 58); tokHitZH = true
                }

                // 2. 英文标题
                if tEN == tok || (!tokCompact.isEmpty && tokCompact.count >= 3 && tENCompact == tokCompact) {
                    bestTokScore = max(bestTokScore, 100); tokHitEN = true
                } else if tEN.hasPrefix(tok) {
                    bestTokScore = max(bestTokScore, 75); tokHitEN = true
                } else if tEN.contains(tok) || (!tokCompact.isEmpty && tokCompact.count >= 4 && tENCompact.contains(tokCompact)) {
                    bestTokScore = max(bestTokScore, 58); tokHitEN = true
                }

                // 3. 关键词 / 双语同义词
                for (kw, kwC) in zip(kwNorms, kwCompacts) {
                    if kw == tok || (!tokCompact.isEmpty && tokCompact.count >= 2 && kwC == tokCompact) {
                        bestTokScore = max(bestTokScore, 44)
                        if kw.unicodeScalars.allSatisfy({ $0.isASCII }) { tokHitEN = true } else { tokHitZH = true }
                    } else if kw.hasPrefix(tok) {
                        bestTokScore = max(bestTokScore, 34)
                        if kw.unicodeScalars.allSatisfy({ $0.isASCII }) { tokHitEN = true } else { tokHitZH = true }
                    } else if kw.contains(tok) || (!tokCompact.isEmpty && tokCompact.count >= 4 && kwC.contains(tokCompact)) {
                        bestTokScore = max(bestTokScore, 26)
                        if kw.unicodeScalars.allSatisfy({ $0.isASCII }) { tokHitEN = true } else { tokHitZH = true }
                    }
                }

                // 4. 分组 / 分类名
                if secZH.contains(tok) || catZH.contains(tok) {
                    bestTokScore = max(bestTokScore, 22); tokHitZH = true
                }
                if secEN.contains(tok) || catEN.contains(tok) {
                    bestTokScore = max(bestTokScore, 22); tokHitEN = true
                }

                // 5. 副标题说明
                if sZH.contains(tok) {
                    bestTokScore = max(bestTokScore, 16); tokHitZH = true
                }
                if sEN.contains(tok) {
                    bestTokScore = max(bestTokScore, 16); tokHitEN = true
                }

                if bestTokScore == 0 {
                    allMatched = false
                    break
                }
                totalScore += bestTokScore
                if tokHitEN { enScore += bestTokScore }
                if tokHitZH { zhScore += bestTokScore }
            }

            if allMatched && totalScore > 0 {
                let matchedEN = queryHasASCII && (enScore >= zhScore)
                hits.append((idx, SettingsSearchResult(entry: entry, score: totalScore, matchedEnglish: matchedEN)))
            }
        }

        hits.sort { lhs, rhs in
            if lhs.result.score != rhs.result.score {
                return lhs.result.score > rhs.result.score
            }
            if lhs.result.entry.categoryIndex != rhs.result.entry.categoryIndex {
                return lhs.result.entry.categoryIndex < rhs.result.entry.categoryIndex
            }
            return lhs.order < rhs.order
        }

        if hits.count > limit {
            return Array(hits.prefix(limit).map(\.result))
        }
        return hits.map(\.result)
    }

    // MARK: - Authoritative Bilingual Catalog (All 13 Categories + 4 Addon Sub-Tabs)

    public static let builtInEntries: [SettingsSearchEntry] = [
        // ═══════════════════════════════════════════════════════════════
        // 0. 常规与启动 / General & Startup
        SettingsSearchEntry(
            id: "general.replayIntroTour",
            categoryIndex: 0,
            categoryTitleZH: "常规与启动",
            categoryTitleEN: "General & Startup",
            sectionTitleZH: "快速上手 · 一键场景预设",
            sectionTitleEN: "Quick Start · Workflow Presets",
            titleZH: "新手欢迎导览",
            titleEN: "Welcome Tour",
            subtitleZH: "随时重新观看 6 步交互式聚光灯引导，快速熟悉快捷键、双指手势与核心布局",
            subtitleEN: "Replay the 6-step interactive spotlight tour anytime to review shortcuts, gestures, and layout",
            keywords: ["导览", "引导", "教程", "新手", "intro", "tour", "onboarding", "welcome", "tutorial", "replay"]
        ),
        SettingsSearchEntry(
            id: "general.featureDiscoveryTips",
            categoryIndex: 0,
            categoryTitleZH: "常规与启动",
            categoryTitleEN: "General & Startup",
            sectionTitleZH: "快速上手 · 场景预设",
            sectionTitleEN: "Quick Start · Workflow Presets",
            titleZH: "开启新手教程与功能提示气泡",
            titleEN: "Enable Onboarding & Feature Tips",
            subtitleZH: "关闭后不再自动弹出新手欢迎导览与局部功能提示气泡；已看过的功能在版本更新且内容未变时也不会重复弹出",
            subtitleEN: "Turn off to disable automatic welcome tours and feature tip bubbles; seen tips never reappear across updates when unchanged",
            keywords: ["新手", "教程", "关闭新手教程", "气泡", "提示", "引导", "onboarding", "tutorial", "tips", "bubble", "discovery", "disable"]
        ),
        // ═══════════════════════════════════════════════════════════════
        SettingsSearchEntry(
            id: "general.quickPresets",
            categoryIndex: 0,
            categoryTitleZH: "常规与启动", categoryTitleEN: "General & Startup",
            sectionTitleZH: "快速上手 · 一键场景预设", sectionTitleEN: "Quick Workflow Presets",
            titleZH: "一键场景预设（系统原生 / 壁纸美学 / 极客开发）",
            titleEN: "Quick Workflow Presets (System Native / Aesthetic / Developer)",
            subtitleZH: "点击整张预设卡片直接套用，右键可自定义或恢复出厂设置",
            subtitleEN: "Click any preset tile to apply; right-click to customize or reset to factory",
            matchAnchorTitle: "系统原生",
            keywords: ["预设", "场景", "系统原生", "壁纸美学", "极客开发", "新手", "出厂设置", "preset", "workflow", "native", "developer", "aesthetic", "quick", "factory"]
        ),
        SettingsSearchEntry(
            id: "general.startupBehavior",
            categoryIndex: 0,
            categoryTitleZH: "常规与启动", categoryTitleEN: "General & Startup",
            sectionTitleZH: "启动与窗口", sectionTitleEN: "Startup & Window",
            titleZH: "启动时打开",
            titleEN: "Open on Launch",
            subtitleZH: "决定打开 Prism 时的默认初始目录",
            subtitleEN: "Choose default startup directory when launching Prism",
            keywords: ["启动", "默认目录", "初始目录", "startup", "launch", "open", "directory", "folder"]
        ),
        SettingsSearchEntry(
            id: "general.customStartupDir",
            categoryIndex: 0,
            categoryTitleZH: "常规与启动", categoryTitleEN: "General & Startup",
            sectionTitleZH: "启动与窗口", sectionTitleEN: "Startup & Window",
            titleZH: "指定启动目录",
            titleEN: "Custom Startup Directory",
            subtitleZH: "设置始终打开的固定启动路径",
            subtitleEN: "Pick a fixed folder to open on every launch",
            keywords: ["指定", "启动目录", "路径", "custom", "startup", "path", "folder"]
        ),
        SettingsSearchEntry(
            id: "general.restoreTabs",
            categoryIndex: 0,
            categoryTitleZH: "常规与启动", categoryTitleEN: "General & Startup",
            sectionTitleZH: "启动与窗口", sectionTitleEN: "Startup & Window",
            titleZH: "恢复上次关闭前的所有标签页",
            titleEN: "Restore Tabs from Last Session",
            subtitleZH: "重启后自动还原多标签工作区",
            subtitleEN: "Automatically reopen previous tabs on relaunch",
            keywords: ["标签页", "恢复", "会话", "tabs", "session", "restore", "relaunch"]
        ),
        SettingsSearchEntry(
            id: "general.defaultViewMode",
            categoryIndex: 0,
            categoryTitleZH: "常规与启动", categoryTitleEN: "General & Startup",
            sectionTitleZH: "启动与窗口", sectionTitleEN: "Startup & Window",
            titleZH: "新建窗口默认视图",
            titleEN: "Default View Mode for New Windows",
            subtitleZH: "支持列表、网格、分栏与画廊四种模式",
            subtitleEN: "Choose List, Grid, Column, or Gallery view by default",
            keywords: ["默认视图", "列表", "网格", "分栏", "画廊", "view", "mode", "list", "grid", "column", "gallery"]
        ),
        SettingsSearchEntry(
            id: "general.defaultFileBrowser",
            categoryIndex: 0,
            categoryTitleZH: "常规与启动", categoryTitleEN: "General & Startup",
            sectionTitleZH: "系统默认文件浏览器（可逆接管）", sectionTitleEN: "Default System File Browser",
            titleZH: "启用 Prism 作为系统默认文件浏览器",
            titleEN: "Use Prism as Default File Browser",
            subtitleZH: "浏览器下载显示所在文件夹或第三方打开目录时自动路由到 Prism",
            subtitleEN: "Route Reveal in File Manager and folder opens to Prism reversibly",
            keywords: ["默认", "文件浏览器", "接管", "可逆", "恢复系统默认", "default", "file", "browser", "manager", "reveal", "takeover"]
        ),
        SettingsSearchEntry(
            id: "general.restoreViewerOnQuit",
            categoryIndex: 0,
            categoryTitleZH: "常规与启动", categoryTitleEN: "General & Startup",
            sectionTitleZH: "系统默认文件浏览器（可逆接管）", sectionTitleEN: "Default System File Browser",
            titleZH: "退出 Prism (⌘Q) 时自动恢复系统默认",
            titleEN: "Restore System Default Viewer on Quit",
            subtitleZH: "退出后零残留自动还原系统默认文件管理器",
            subtitleEN: "Automatically revert default file browser when quitting Prism",
            keywords: ["退出", "自动恢复", "默认", "quit", "restore", "revert", "default"]
        ),
        SettingsSearchEntry(
            id: "general.autoFillWindow",
            categoryIndex: 0,
            categoryTitleZH: "常规与启动", categoryTitleEN: "General & Startup",
            sectionTitleZH: "日常操作习惯与系统常驻", sectionTitleEN: "Daily Habits & System Residency",
            titleZH: "启动时自动铺满屏幕（原生 Fill）",
            titleEN: "Auto Fill Screen on Launch",
            subtitleZH: "启动时自动扩展至桌面可见区域",
            subtitleEN: "Expand window to fill visible desktop area on startup",
            keywords: ["铺满", "最大化", "窗口", "fill", "maximize", "screen", "window", "launch"]
        ),
        SettingsSearchEntry(
            id: "general.menuBarIcon",
            categoryIndex: 0,
            categoryTitleZH: "常规与启动", categoryTitleEN: "General & Startup",
            sectionTitleZH: "日常操作习惯与系统常驻", sectionTitleEN: "Daily Habits & System Residency",
            titleZH: "顶部菜单栏常驻快捷图标",
            titleEN: "Show Menu Bar Status Icon",
            subtitleZH: "在系统菜单栏右侧显示 Prism 快捷图标",
            subtitleEN: "Keep a Prism quick-access icon in the macOS menu bar",
            keywords: ["菜单栏", "常驻", "状态栏", "图标", "menubar", "menu", "bar", "status", "tray", "icon"]
        ),
        SettingsSearchEntry(
            id: "general.globalClipboardHotkey",
            categoryIndex: 0,
            categoryTitleZH: "常规与启动", categoryTitleEN: "General & Startup",
            sectionTitleZH: "日常操作习惯与系统常驻", sectionTitleEN: "Daily Habits & System Residency",
            titleZH: "全局剪贴板快捷键方案与自定义录制",
            titleEN: "Global Clipboard History Hotkey & Conflict Check",
            subtitleZH: "默认 ⇧⌥V，支持预设切换、自定义录制与系统冲突实时检测",
            subtitleEN: "Configure global shortcut preset, custom recording, and conflict detection",
            matchAnchorTitle: "启用全局剪贴板历史快捷键",
            keywords: ["全局", "剪贴板", "热键", "快捷键", "冲突", "global", "clipboard", "hotkey", "shortcut", "conflict"]
        ),
        SettingsSearchEntry(
            id: "general.foldersFirst",
            categoryIndex: 0,
            categoryTitleZH: "常规与启动", categoryTitleEN: "General & Startup",
            sectionTitleZH: "日常操作习惯与系统常驻", sectionTitleEN: "Daily Habits & System Residency",
            titleZH: "文件夹始终置顶排序",
            titleEN: "Keep Folders on Top",
            subtitleZH: "按名称或其他维度排序时，文件夹保持在文件之前",
            subtitleEN: "Always sort directories before regular files",
            keywords: ["文件夹", "置顶", "排序", "folders", "first", "top", "sort", "directories"]
        ),
        SettingsSearchEntry(
            id: "general.showHiddenFiles",
            categoryIndex: 0,
            categoryTitleZH: "常规与启动", categoryTitleEN: "General & Startup",
            sectionTitleZH: "日常操作习惯与系统常驻", sectionTitleEN: "Daily Habits & System Residency",
            titleZH: "显示隐藏文件与点文件（⌘⇧.）",
            titleEN: "Show Hidden & Dotfiles",
            subtitleZH: "显示以 . 开头的系统与配置文件",
            subtitleEN: "Display hidden files and dotfiles starting with a period",
            keywords: ["隐藏文件", "点文件", "dotfiles", "hidden", "files", "show", "secret"]
        ),
        SettingsSearchEntry(
            id: "general.returnOpensFile",
            categoryIndex: 0,
            categoryTitleZH: "常规与启动", categoryTitleEN: "General & Startup",
            sectionTitleZH: "日常操作习惯与系统常驻", sectionTitleEN: "Daily Habits & System Residency",
            titleZH: "按回车键直接打开文件或进入目录",
            titleEN: "Press Return to Open Files & Folders",
            subtitleZH: "开启后回车直接打开（F2 重命名），关闭后回车重命名",
            subtitleEN: "Use Return to open items (F2 to rename) instead of renaming",
            keywords: ["回车", "打开", "重命名", "return", "enter", "open", "rename", "f2"]
        ),
        SettingsSearchEntry(
            id: "general.soundEffects",
            categoryIndex: 0,
            categoryTitleZH: "常规与启动", categoryTitleEN: "General & Startup",
            sectionTitleZH: "日常操作习惯与系统常驻", sectionTitleEN: "Daily Habits & System Residency",
            titleZH: "文件操作轻柔提示音效",
            titleEN: "File Operation Sound Effects",
            subtitleZH: "移动、复制、移入废纸篓等操作完成后轻声提示",
            subtitleEN: "Play subtle audio feedback after copy, move, and trash actions",
            keywords: ["音效", "声音", "提示音", "静音", "sound", "audio", "sfx", "effects", "mute"]
        ),
        SettingsSearchEntry(
            id: "general.customScriptsDir",
            categoryIndex: 0,
            categoryTitleZH: "常规与启动", categoryTitleEN: "General & Startup",
            sectionTitleZH: "个人快捷脚本目录", sectionTitleEN: "Personal Quick Scripts (bin)",
            titleZH: "个人快捷脚本目录（bin）",
            titleEN: "Custom Scripts Directory (~/.local/bin)",
            subtitleZH: "配置本地 Python / Shell 脚本目录，在工具栏与右键高级工具一键运行",
            subtitleEN: "Bind local bin folder for one-click Python and Shell script execution",
            matchAnchorTitle: "脚本所在目录",
            keywords: ["脚本", "个人", "本地", "bin", "local", "shell", "python", "script", "scripts", "cli", "快捷脚本"]
        ),
        SettingsSearchEntry(
            id: "general.navigationHistory",
            categoryIndex: 0,
            categoryTitleZH: "常规与启动", categoryTitleEN: "General & Startup",
            sectionTitleZH: "地址栏历史路径", sectionTitleEN: "Address Bar Navigation History",
            titleZH: "记忆历史前往路径",
            titleEN: "Remember Navigation History",
            subtitleZH: "保留最近 30 条访问记录，点击地址栏时钟按钮快速直达",
            subtitleEN: "Keep last 30 visited paths in the address bar history menu",
            keywords: ["历史", "路径", "记忆", "地址栏", "清除", "history", "navigation", "recent", "paths"]
        ),
        SettingsSearchEntry(
            id: "general.configBackup",
            categoryIndex: 0,
            categoryTitleZH: "常规与启动", categoryTitleEN: "General & Startup",
            sectionTitleZH: "配置容器与迁移备份", sectionTitleEN: "Configuration Container & Backup",
            titleZH: "导出或导入完整配置（JSON 备份）",
            titleEN: "Export / Import Full Settings Backup (JSON)",
            subtitleZH: "打包主题、快捷键与自定义颜色标签为单个 JSON 文件，含持久化容器目录",
            subtitleEN: "Back up or restore theme, keybindings, and custom tags as JSON",
            matchAnchorTitle: "导出或导入完整配置",
            keywords: ["导出", "导入", "备份", "迁移", "容器", "配置", "json", "export", "import", "backup", "migrate", "container", "config"]
        ),

        // ═══════════════════════════════════════════════════════════════
        // 1. 界面与外观 / Appearance & Layout
        // ═══════════════════════════════════════════════════════════════
        SettingsSearchEntry(
            id: "appearance.themePreset",
            categoryIndex: 1,
            categoryTitleZH: "界面与外观", categoryTitleEN: "Appearance & Layout",
            sectionTitleZH: "主题与语言", sectionTitleEN: "Theme & Language",
            titleZH: "视觉主题预设",
            titleEN: "Visual Theme Preset",
            subtitleZH: "支持高对比暗灰、系统原生 (跟随系统) 及多款配色",
            subtitleEN: "Switch between high-contrast dark, System Native (Follow System), and glass themes",
            keywords: ["主题", "外观", "深色", "浅色", "暗黑", "原生", "经典", "配色", "theme", "dark", "light", "native", "classic", "macos", "appearance", "preset", "skin"]
        ),
        SettingsSearchEntry(
            id: "appearance.language",
            categoryIndex: 1,
            categoryTitleZH: "界面与外观", categoryTitleEN: "Appearance & Layout",
            sectionTitleZH: "主题与语言", sectionTitleEN: "Theme & Language",
            titleZH: "界面语言与外置语言包",
            titleEN: "Interface Language & External Language Packs",
            subtitleZH: "内置简体中文与英语，支持免编译外置 JSON 语言包",
            subtitleEN: "Switch between Chinese and English or load external JSON packs",
            matchAnchorTitle: "界面语言",
            keywords: ["语言", "中文", "英文", "英语", "翻译", "多语言", "language", "locale", "i18n", "english", "chinese", "translation"]
        ),
        SettingsSearchEntry(
            id: "appearance.toolbarLayout",
            categoryIndex: 1,
            categoryTitleZH: "界面与外观", categoryTitleEN: "Appearance & Layout",
            sectionTitleZH: "工具栏与界面栏位", sectionTitleEN: "Toolbar & Interface Bars",
            titleZH: "顶部工具栏样式与自定义按钮",
            titleEN: "Toolbar Style & Button Customization",
            subtitleZH: "切换图标/文本模式，自由增删顶部功能按钮",
            subtitleEN: "Choose icon/label display mode and customize toolbar items",
            matchAnchorTitle: "顶部工具栏样式",
            keywords: ["工具栏", "按钮", "布局", "顶部", "toolbar", "buttons", "customize", "layout"]
        ),
        SettingsSearchEntry(
            id: "appearance.interfaceBars",
            categoryIndex: 1,
            categoryTitleZH: "界面与外观", categoryTitleEN: "Appearance & Layout",
            sectionTitleZH: "工具栏与界面栏位", sectionTitleEN: "Toolbar & Interface Bars",
            titleZH: "侧边栏 / 地址栏 / 路径栏 / 状态栏显隐",
            titleEN: "Show/Hide Sidebar, Address Bar, Path Bar & Status Bar",
            subtitleZH: "独立控制窗口各模块化栏位的显示与隐藏",
            subtitleEN: "Toggle visibility of sidebar, address bar, breadcrumb path bar, and status bar",
            matchAnchorTitle: "显示左侧边栏与目录树",
            keywords: ["地址栏", "路径栏", "面包屑", "状态栏", "缩放滑块", "sidebar", "address", "path", "breadcrumb", "status", "bar"]
        ),
        SettingsSearchEntry(
            id: "appearance.pathPrivacy",
            categoryIndex: 1,
            categoryTitleZH: "界面与外观", categoryTitleEN: "Appearance & Layout",
            sectionTitleZH: "路径隐私脱敏", sectionTitleEN: "Path Privacy Masking",
            titleZH: "路径隐私脱敏显示",
            titleEN: "Path Privacy Masking",
            subtitleZH: "在界面中隐藏或打码 macOS 用户名，复制、导航与终端操作始终使用真实路径",
            subtitleEN: "Hide or mask your macOS username in the UI while copy, navigation, and terminal keep real paths",
            matchAnchorTitle: "路径隐私脱敏显示",
            keywords: ["路径隐私", "隐私", "隐藏用户名", "脱敏", "打码", "波浪号", "截图", "录屏", "path", "privacy", "mask", "mask username", "username", "tilde", "hide", "redact", "screenshot"]
        ),
        SettingsSearchEntry(
            id: "appearance.showcasePrivacyMode",
            categoryIndex: 1,
            categoryTitleZH: "界面与外观", categoryTitleEN: "Appearance & Layout",
            sectionTitleZH: "路径隐私脱敏", sectionTitleEN: "Path Privacy Masking",
            titleZH: "一键展示模式（隐藏文件名）",
            titleEN: "Presentation Mode (Hide Filenames)",
            subtitleZH: "录屏、演示或截图时纯视觉隐藏文件名与敏感路径，快捷键 ⌃⌥⌘P",
            subtitleEN: "Visually mask filenames and sensitive paths for screenshots or demos (⌃⌥⌘P)",
            matchAnchorTitle: "一键展示模式（隐藏文件名与敏感路径，⌃⌥⌘P）",
            matchAnchorTitleEN: "Presentation Mode (Hide Filenames & Sensitive Paths, ⌃⌥⌘P)",
            keywords: ["展示模式", "演示模式", "隐藏文件名", "截图", "录屏", "马赛克", "胶囊", "隐私", "showcase", "presentation", "demo", "redact", "hide filenames", "screenshot"]
        ),

        // ═══════════════════════════════════════════════════════════════
        // 2. 壁纸与背景 / Wallpaper & Backdrop
        // ═══════════════════════════════════════════════════════════════
        SettingsSearchEntry(
            id: "appearance.wallpaper",
            categoryIndex: 2,
            categoryTitleZH: "壁纸与背景", categoryTitleEN: "Wallpaper & Backdrop",
            sectionTitleZH: "全局壁纸、取景与玻璃质感", sectionTitleEN: "Global Wallpaper, Framing & Glass",
            titleZH: "背景壁纸与可视化取景",
            titleEN: "Background Wallpaper & Interactive Framing",
            subtitleZH: "选择全局背景图，拖动预览调整焦点、缩放倍率与适配模式",
            subtitleEN: "Set custom background image with zoom, focus crop, and fill mode",
            matchAnchorTitle: "背景壁纸",
            keywords: ["壁纸", "背景", "取景", "焦点", "放大", "倍率", "偏移", "适配", "wallpaper", "background", "backdrop", "crop", "focus", "zoom"]
        ),
        SettingsSearchEntry(
            id: "appearance.glassOpacity",
            categoryIndex: 2,
            categoryTitleZH: "壁纸与背景", categoryTitleEN: "Wallpaper & Backdrop",
            sectionTitleZH: "全局壁纸、取景与玻璃质感", sectionTitleEN: "Global Wallpaper, Framing & Glass",
            titleZH: "壁纸透明度与毛玻璃层不透明度",
            titleEN: "Wallpaper & Frosted Glass Opacity",
            subtitleZH: "调节背景透出强度与毛玻璃可读性",
            subtitleEN: "Tune wallpaper visibility and frosted glass translucency",
            matchAnchorTitle: "毛玻璃层不透明度",
            keywords: ["毛玻璃", "透明", "不透明", "磨砂", "质感", "glass", "blur", "opacity", "translucency", "vibrancy"]
        ),
        SettingsSearchEntry(
            id: "appearance.blockBehindWindow",
            categoryIndex: 2,
            categoryTitleZH: "壁纸与背景", categoryTitleEN: "Wallpaper & Backdrop",
            sectionTitleZH: "全局壁纸、取景与玻璃质感", sectionTitleEN: "Global Wallpaper, Framing & Glass",
            titleZH: "使用壁纸时隔绝窗口背面穿透",
            titleEN: "Block Behind-Window Bleed with Wallpaper",
            subtitleZH: "防止背后桌面或其他窗口与自定义壁纸混在一起",
            subtitleEN: "Prevent desktop or background windows bleeding through wallpaper",
            keywords: ["穿透", "透视", "隔绝", "遮挡", "背面", "opaque", "behind", "bleed", "block", "wallpaper"]
        ),
        SettingsSearchEntry(
            id: "wallpaper.perDirectory",
            categoryIndex: 2,
            categoryTitleZH: "壁纸与背景", categoryTitleEN: "Wallpaper & Backdrop",
            sectionTitleZH: "分目录动态壁纸与存储策略", sectionTitleEN: "Per-Directory Wallpapers & Storage",
            titleZH: "启用分目录动态壁纸与母目录向下继承",
            titleEN: "Per-Directory Wallpapers & Parent Inheritance",
            subtitleZH: "为不同文件夹设置独立背景，子目录自动继承母目录壁纸",
            subtitleEN: "Assign unique wallpapers per folder with automatic inheritance to subfolders",
            keywords: ["分目录", "动态壁纸", "母目录", "继承", "子目录", "folder", "directory", "wallpaper", "inherit", "dynamic"]
        ),
        SettingsSearchEntry(
            id: "wallpaper.autoFirstImage",
            categoryIndex: 2,
            categoryTitleZH: "壁纸与背景", categoryTitleEN: "Wallpaper & Backdrop",
            sectionTitleZH: "分目录动态壁纸与存储策略", sectionTitleEN: "Per-Directory Wallpapers & Storage",
            titleZH: "未手动设置规则的目录默认取首张图片作为背景",
            titleEN: "Auto-Use First Image as Folder Background",
            subtitleZH: "进入未配置规则的目录时自动取第一张本地照片作背景",
            subtitleEN: "Automatically use the first local photo in a folder as its background",
            keywords: ["首张", "首图", "自动", "本地", "照片", "first", "image", "photo", "auto", "local", "wallpaper"]
        ),
        SettingsSearchEntry(
            id: "wallpaper.storageCache",
            categoryIndex: 2,
            categoryTitleZH: "壁纸与背景", categoryTitleEN: "Wallpaper & Backdrop",
            sectionTitleZH: "分目录动态壁纸与存储策略", sectionTitleEN: "Per-Directory Wallpapers & Storage",
            titleZH: "壁纸存储方式与容器缓存管理",
            titleEN: "Wallpaper Storage Mode & Container Cache",
            subtitleZH: "实时引用或缓存至软件容器，支持一键清理与孤立缓存清理",
            subtitleEN: "Choose live reference or managed container cache and clear cached images",
            matchAnchorTitle: "壁纸存储方式",
            keywords: ["存储", "实时", "容器", "缓存", "清理", "storage", "container", "cache", "clear", "prune", "wallpaper"]
        ),
        SettingsSearchEntry(
            id: "wallpaper.slideshow",
            categoryIndex: 2,
            categoryTitleZH: "壁纸与背景", categoryTitleEN: "Wallpaper & Backdrop",
            sectionTitleZH: "全局幻灯片壁纸（默认轮播）", sectionTitleEN: "Global Wallpaper Slideshow",
            titleZH: "启用全局幻灯片壁纸（轮播 / 随机 / 间隔）",
            titleEN: "Global Wallpaper Slideshow (Interval / Shuffle / Subfolders)",
            subtitleZH: "从指定图库目录平滑淡入淡出轮播壁纸",
            subtitleEN: "Cycle background wallpapers from a folder with shuffle and interval control",
            matchAnchorTitle: "启用全局幻灯片壁纸",
            keywords: ["幻灯片", "轮播", "随机", "间隔", "图库", "slideshow", "carousel", "shuffle", "interval", "wallpaper"]
        ),
        SettingsSearchEntry(
            id: "wallpaper.directoryRules",
            categoryIndex: 2,
            categoryTitleZH: "壁纸与背景", categoryTitleEN: "Wallpaper & Backdrop",
            sectionTitleZH: "目录独立壁纸与向下继承规则表", sectionTitleEN: "Directory Wallpaper Rules",
            titleZH: "已配置目录壁纸规则管理",
            titleEN: "Manage Directory Wallpaper Rules",
            subtitleZH: "批量添加目录规则、清理失效规则或一键清空",
            subtitleEN: "Batch add, prune invalid, or clear per-directory wallpaper rules",
            matchAnchorTitle: "已配置目录规则",
            keywords: ["规则", "批量", "失效", "清空", "rules", "batch", "prune", "directory", "wallpaper"]
        ),

        // ═══════════════════════════════════════════════════════════════
        // 3. 侧边栏 / Sidebar
        // ═══════════════════════════════════════════════════════════════
        SettingsSearchEntry(
            id: "sidebar.favorites",
            categoryIndex: 3,
            categoryTitleZH: "侧边栏", categoryTitleEN: "Sidebar",
            sectionTitleZH: "常用收藏", sectionTitleEN: "Favorites",
            titleZH: "常用收藏快捷入口（桌面 / 下载 / iCloud / 废纸篓等）",
            titleEN: "Sidebar Favorites (Desktop / Downloads / iCloud / Trash)",
            subtitleZH: "勾选要在侧边栏顶部显示的快捷入口",
            subtitleEN: "Choose which standard folders appear in sidebar Favorites",
            matchAnchorTitle: "最近使用",
            keywords: ["侧边栏", "收藏", "桌面", "文稿", "下载", "应用程序", "图片", "影片", "音乐", "主目录", "icloud", "废纸篓", "sidebar", "favorites", "desktop", "downloads", "documents", "trash", "home"]
        ),
        SettingsSearchEntry(
            id: "sidebar.disksAndSections",
            categoryIndex: 3,
            categoryTitleZH: "侧边栏", categoryTitleEN: "Sidebar",
            sectionTitleZH: "磁盘位置与功能分区", sectionTitleEN: "Disks & Sidebar Sections",
            titleZH: "磁盘卷宗、颜色标签、星级评分与可展开目录树",
            titleEN: "Disks, External Volumes, Tags, Ratings & Directory Tree",
            subtitleZH: "控制侧边栏中的内置硬盘、外置卷与目录树分区",
            subtitleEN: "Show or hide internal/external drives, tags, ratings, and folder tree",
            matchAnchorTitle: "内置硬盘",
            keywords: ["硬盘", "外置", "磁盘", "卷宗", "可移动", "目录树", "disks", "volumes", "external", "drives", "tree", "sidebar"]
        ),
        SettingsSearchEntry(
            id: "sidebar.treeStyle",
            categoryIndex: 3,
            categoryTitleZH: "侧边栏", categoryTitleEN: "Sidebar",
            sectionTitleZH: "目录树视觉样式与分界线", sectionTitleEN: "Directory Tree Style & Dividers",
            titleZH: "目录树样式（缩进引导线 / 彩虹色带）与分界线",
            titleEN: "Directory Tree Visual Style & Split Dividers",
            subtitleZH: "切换目录树层级引导线、隐藏分界线及允许左右滚动",
            subtitleEN: "Configure tree indent guides, split dividers, and horizontal scrolling",
            matchAnchorTitle: "目录树样式",
            keywords: ["目录树", "样式", "引导线", "缩进", "彩虹", "分界线", "左右滚动", "tree", "style", "indent", "guides", "divider", "scroll"]
        ),
        SettingsSearchEntry(
            id: "sidebar.pinnedFolders",
            categoryIndex: 3,
            categoryTitleZH: "侧边栏", categoryTitleEN: "Sidebar",
            sectionTitleZH: "已固定的自定义收藏", sectionTitleEN: "Pinned Custom Folders",
            titleZH: "固定自定义文件夹（⌃⌘T）",
            titleEN: "Pinned Custom Folders",
            subtitleZH: "添加或移除固定在侧边栏的个人常用文件夹",
            subtitleEN: "Add or remove custom folders pinned to the sidebar",
            matchAnchorTitle: "固定自定义文件夹",
            keywords: ["固定", "自定义", "收藏", "pinned", "pin", "custom", "folders", "bookmarks", "sidebar"]
        ),

        // ═══════════════════════════════════════════════════════════════
        // 4. 浏览与预览 / Browsing & Preview
        // ═══════════════════════════════════════════════════════════════
        SettingsSearchEntry(
            id: "browsing.extensionsAndRename",
            categoryIndex: 4,
            categoryTitleZH: "浏览与预览", categoryTitleEN: "Browsing & Preview",
            sectionTitleZH: "文件名称与安全保护", sectionTitleEN: "Filenames & Safety Warnings",
            titleZH: "显示所有文件扩展名与重命名交互样式",
            titleEN: "Show File Extensions & Rename Interaction Style",
            subtitleZH: "控制后缀显示、原地内联重命名、新建自动聚焦与改后缀/清废纸篓警告",
            subtitleEN: "Show extensions, inline rename, auto-rename new items, and safety warnings",
            matchAnchorTitle: "显示所有文件扩展名",
            keywords: ["扩展名", "后缀", "重命名", "内联", "警告", "废纸篓", "extension", "rename", "inline", "warning", "trash", "safety"]
        ),
        SettingsSearchEntry(
            id: "browsing.folderSizes",
            categoryIndex: 4,
            categoryTitleZH: "浏览与预览", categoryTitleEN: "Browsing & Preview",
            sectionTitleZH: "目录浏览与手势动画", sectionTitleEN: "Navigation, Gestures & Animations",
            titleZH: "异步计算文件夹总大小",
            titleEN: "Calculate Folder Sizes Asynchronously",
            subtitleZH: "支持按文件夹大小排序，自动跳过云端占位文件",
            subtitleEN: "Compute folder sizes in background while skipping dataless cloud files",
            keywords: ["文件夹大小", "大小", "计算", "云端", "folder", "size", "calculate", "async"]
        ),
        SettingsSearchEntry(
            id: "browsing.sidebarTreeSync",
            categoryIndex: 4,
            categoryTitleZH: "浏览与预览", categoryTitleEN: "Browsing & Preview",
            sectionTitleZH: "目录浏览与手势动画", sectionTitleEN: "Navigation, Gestures & Animations",
            titleZH: "侧边栏目录树自动跟随与手风琴模式",
            titleEN: "Auto-Sync Sidebar Tree & Accordion Collapse Mode",
            subtitleZH: "切换目录时自动展开同步并收起其他分支",
            subtitleEN: "Automatically reveal active folder in tree and collapse sibling branches",
            matchAnchorTitle: "侧边栏目录树自动跟随当前位置",
            keywords: ["跟随", "同步", "手风琴", "折叠", "分支", "sync", "follow", "accordion", "collapse", "tree"]
        ),
        SettingsSearchEntry(
            id: "browsing.trackpadSwipe",
            categoryIndex: 4,
            categoryTitleZH: "浏览与预览", categoryTitleEN: "Browsing & Preview",
            sectionTitleZH: "目录浏览与手势动画", sectionTitleEN: "Navigation, Gestures & Animations",
            titleZH: "触控板两指左右滑导航与震动强度",
            titleEN: "Trackpad Two-Finger Swipe Navigation & Haptic Feedback",
            subtitleZH: "支持历史前进后退或无限回退母目录，自由调节触觉震动手感",
            subtitleEN: "Configure two-finger swipe navigation mode and Force Touch haptic strength",
            matchAnchorTitle: "触控板两指左右滑导航",
            keywords: ["触控板", "手势", "两指", "滑动", "震动", "触觉", "反馈", "过渡动画", "trackpad", "swipe", "gesture", "haptic", "vibration", "animation"]
        ),
        SettingsSearchEntry(
            id: "browsing.gridGrouping",
            categoryIndex: 4,
            categoryTitleZH: "浏览与预览", categoryTitleEN: "Browsing & Preview",
            sectionTitleZH: "网格分组与图标外观", sectionTitleEN: "Grid Grouping & Icon Appearance",
            titleZH: "网格分组、精简预览、截屏归类与图标大小",
            titleEN: "Grid Grouping, Collapsed Preview, Screenshots & Icon Size",
            subtitleZH: "控制分组方式、每组预览上限、四宫格文件夹封面及列表/网格图标尺寸",
            subtitleEN: "Configure grouping mode, preview limit, screenshot separation, folder 4-grid, and icon sizes",
            matchAnchorTitle: "启用网格分组显示",
            keywords: ["分组", "网格", "精简", "截屏", "录屏", "四宫格", "图标大小", "附加信息", "group", "grid", "screenshot", "recording", "icon", "size", "subtitle"]
        ),
        SettingsSearchEntry(
            id: "browsing.sortAndSystemJunk",
            categoryIndex: 4,
            categoryTitleZH: "浏览与预览", categoryTitleEN: "Browsing & Preview",
            sectionTitleZH: "默认排序记忆与系统杂项过滤", sectionTitleEN: "Per-Directory Sort & System Junk Filter",
            titleZH: "默认排序记忆与隐藏系统杂项文件（.DS_Store）",
            titleEN: "Default Sort Memory & Hide System Junk Files (.DS_Store)",
            subtitleZH: "每个目录独立记住排序，屏蔽 .DS_Store / Thumbs.db / ._* 等噪音文件",
            subtitleEN: "Remember per-folder sort order and filter out .DS_Store and system junk",
            matchAnchorTitle: "隐藏系统自动生成的杂项文件",
            keywords: ["排序", "记忆", "杂项", "过滤", "屏蔽", "ds_store", "gitignore", "sort", "order", "junk", "filter", "ignore"]
        ),
        SettingsSearchEntry(
            id: "browsing.mediaAndThumbnails",
            categoryIndex: 4,
            categoryTitleZH: "浏览与预览", categoryTitleEN: "Browsing & Preview",
            sectionTitleZH: "视频预览与缩略图类别", sectionTitleEN: "Video Preview & Thumbnail Types",
            titleZH: "FFprobe 媒体参数、HEVC 视频兼容与各类型缩略图开关",
            titleEN: "FFprobe Inspector, Video Compatibility & Thumbnail Types",
            subtitleZH: "控制图片/视频/PDF/文本代码/压缩包缩略图、封面清晰度与目录深度预览",
            subtitleEN: "Toggle FFprobe metadata, non-native video handling, and per-type thumbnails",
            matchAnchorTitle: "FFprobe 深度媒体参数解析",
            keywords: ["ffprobe", "媒体", "视频", "hevc", "hev1", "hdr", "缩略图", "图片", "pdf", "纯文本", "代码", "压缩包", "深度预览", "封面", "video", "media", "thumbnail", "preview", "cover", "deep"]
        ),
        SettingsSearchEntry(
            id: "browsing.archiveMangaReader",
            categoryIndex: 4,
            categoryTitleZH: "浏览与预览", categoryTitleEN: "Browsing & Preview",
            sectionTitleZH: "压缩包与漫画阅读器", sectionTitleEN: "Archive & Manga Reader",
            titleZH: "压缩包与漫画阅读器（自动滚动 / 脉冲 / RTL / 阅读进度）",
            titleEN: "Archive & Manga Reader (Auto-Scroll / Pulse / RTL / Progress)",
            subtitleZH: "设置自动阅读速度、脉冲间隔、从右往左翻页、双击放大与上次看到进度",
            subtitleEN: "Configure auto-scroll speed, pulse step, RTL manga reading, double-click zoom, and progress",
            matchAnchorTitle: "自动阅读模式",
            keywords: ["压缩包", "漫画", "阅读器", "自动滚动", "脉冲", "翻页", "rtl", "双击", "放大", "进度", "上次看到", "archive", "manga", "comic", "reader", "autoscroll", "pulse", "zoom", "progress"]
        ),
        SettingsSearchEntry(
            id: "browsing.openPDFWithBuiltInStudio",
            categoryIndex: 4,
            categoryTitleZH: "浏览与预览", categoryTitleEN: "Browsing & Preview",
            sectionTitleZH: "内置 PDF 工具", sectionTitleEN: "Built-In PDF Studio",
            titleZH: "双击 PDF 时使用内置 PDF 工具打开",
            titleEN: "Open PDF Files in Built-In PDF Studio on Double-Click",
            subtitleZH: "开启后双击本地 PDF 直接在内置 PDF 工具中阅读、批注、签名与 OCR",
            subtitleEN: "Open local PDF files directly in Prism's built-in PDF Studio for annotation, signing, and OCR",
            matchAnchorTitle: "双击 PDF 时使用内置 PDF 工具打开",
            keywords: ["pdf", "pdf工具", "批注", "签名", "ocr", "双击", "打开方式", "studio", "annotate", "sign", "open", "double-click"]
        ),
        SettingsSearchEntry(
            id: "browsing.codeEditorAndEditableArchive",
            categoryIndex: 4,
            categoryTitleZH: "浏览与预览", categoryTitleEN: "Browsing & Preview",
            sectionTitleZH: "内置代码编辑器与可编辑压缩包", sectionTitleEN: "Code Editor & Editable Archives",
            titleZH: "内置代码编辑器与可编辑压缩包（ZIP / 7Z）",
            titleEN: "Built-In Code Editor & Editable Archives (ZIP / 7Z)",
            subtitleZH: "支持零常驻内存语法高亮代码编辑（含远程文件 ⌘S 原子回传）以及 ZIP / 7Z 压缩包原地原子读写编辑",
            subtitleEN: "Zero-resident syntax-highlighting code editor (with ⌘S atomic remote write-back) and atomic in-place ZIP / 7Z archive editing",
            matchAnchorTitle: "内置代码编辑器与可编辑压缩包",
            matchAnchorTitleEN: "Code Editor & Editable Archives",
            keywords: ["代码", "编辑器", "语法高亮", "远程编辑", "可编辑压缩包", "压缩包", "zip", "7z", "code", "editor", "syntax", "editable", "archive", "remote"]
        ),

        // ═══════════════════════════════════════════════════════════════
        // 5. 性能与加速 / Performance & Cache
        // ═══════════════════════════════════════════════════════════════
        SettingsSearchEntry(
            id: "perf.profileAndGPU",
            categoryIndex: 5,
            categoryTitleZH: "性能与加速", categoryTitleEN: "Performance & Cache",
            sectionTitleZH: "硬件与内存调度", sectionTitleEN: "Hardware & Memory Scheduling",
            titleZH: "硬件性能模式、Metal GPU 加速与自动释放内存",
            titleEN: "Performance Profile, Metal GPU Acceleration & Auto Memory Purge",
            subtitleZH: "调节 Apple Silicon 并发调度、Metal 硬件加速及无窗口自动清理内存",
            subtitleEN: "Tune CPU scheduling, Metal GPU decoding, and automatic memory release",
            matchAnchorTitle: "Metal GPU 硬件加速",
            keywords: ["性能", "metal", "gpu", "硬件加速", "内存", "释放", "清理", "performance", "hardware", "acceleration", "memory", "ram", "purge"]
        ),
        SettingsSearchEntry(
            id: "perf.thumbnailEngine",
            categoryIndex: 5,
            categoryTitleZH: "性能与加速", categoryTitleEN: "Performance & Cache",
            sectionTitleZH: "缩略图引擎与缓存策略", sectionTitleEN: "Thumbnail Engine & Cache Policy",
            titleZH: "缩略图缓存方案、画质分辨率与预加载",
            titleEN: "Thumbnail Cache Mode, Quality Preset & Preload",
            subtitleZH: "选择混合缓存、HEIC 硬件压缩画质与大目录后台预热",
            subtitleEN: "Configure hybrid thumbnail caching, HEIC quality, and directory preload",
            matchAnchorTitle: "缩略图缓存方案",
            keywords: ["缩略图", "缓存", "画质", "分辨率", "预加载", "heic", "thumbnail", "cache", "quality", "resolution", "preload"]
        ),
        SettingsSearchEntry(
            id: "perf.cacheDBManagement",
            categoryIndex: 5,
            categoryTitleZH: "性能与加速", categoryTitleEN: "Performance & Cache",
            sectionTitleZH: "缓存库文件管理", sectionTitleEN: "Cache Database Management",
            titleZH: "当前缓存库文件（选择 / 迁移 / 清空磁盘缓存）",
            titleEN: "SQLite Cache Database (Move / Relocate / Clear Disk Cache)",
            subtitleZH: "查看缓存库路径与磁盘占用，支持迁移至外置硬盘或一键清空",
            subtitleEN: "Inspect SQLite thumbnail cache size, relocate to external drive, or clear",
            matchAnchorTitle: "当前缓存库文件",
            keywords: ["缓存库", "sqlite", "磁盘", "迁移", "清空", "外置", "database", "db", "disk", "move", "clear", "cache"]
        ),

        // ═══════════════════════════════════════════════════════════════
        // 6. 搜索与索引 / Search & Indexing
        // ═══════════════════════════════════════════════════════════════
        SettingsSearchEntry(
            id: "search.globalScope",
            categoryIndex: 6,
            categoryTitleZH: "搜索与索引", categoryTitleEN: "Search & Indexing",
            sectionTitleZH: "搜索与自动索引", sectionTitleEN: "Search & Auto-Indexing",
            titleZH: "执行全局搜索（⌘P）时默认范围",
            titleEN: "Default Global Search Scope (⌘P)",
            subtitleZH: "打开命令搜索面板后默认选中的搜索范围（默认：智能综合）",
            subtitleEN: "Choose default scope when opening the ⌘P global search palette",
            matchAnchorTitle: "执行全局搜索（⌘P）时",
            keywords: ["全局搜索", "命令面板", "范围", "全盘", "spotlight", "global", "search", "scope", "palette"]
        ),
        SettingsSearchEntry(
            id: "search.inlineScope",
            categoryIndex: 6,
            categoryTitleZH: "搜索与索引", categoryTitleEN: "Search & Indexing",
            sectionTitleZH: "搜索与自动索引", sectionTitleEN: "Search & Auto-Indexing",
            titleZH: "窗格工具栏搜索框默认范围",
            titleEN: "Pane Toolbar Search Box Default Scope",
            subtitleZH: "设置窗格右上角搜索框默认搜索当前目录或子目录",
            subtitleEN: "Configure default scope for the inline pane toolbar search box",
            keywords: ["工具栏", "搜索框", "当前目录", "范围", "inline", "toolbar", "search", "scope", "current"]
        ),
        SettingsSearchEntry(
            id: "search.autoIndexOnSearch",
            categoryIndex: 6,
            categoryTitleZH: "搜索与索引", categoryTitleEN: "Search & Indexing",
            sectionTitleZH: "搜索与自动索引", sectionTitleEN: "Search & Auto-Indexing",
            titleZH: "打开搜索时自动索引当前目录及子目录",
            titleEN: "Auto-Index Current Directory on Search",
            subtitleZH: "内置 5 分钟冷却与父目录覆盖跳过机制，避免频繁高写入",
            subtitleEN: "Automatically index active directory with 5-minute cooldown protection",
            keywords: ["自动索引", "索引", "目录", "auto", "index", "indexing", "search", "cooldown"]
        ),
        SettingsSearchEntry(
            id: "search.localVisionSemanticIndex",
            categoryIndex: 6,
            categoryTitleZH: "搜索与索引", categoryTitleEN: "Search & Indexing",
            sectionTitleZH: "离线视觉语义索引", sectionTitleEN: "Offline Visual Semantic Index",
            titleZH: "启用本地图片视觉语义索引",
            titleEN: "Enable Local Image Visual Semantic Index",
            subtitleZH: "完全离线在空闲时低功耗识别图片主体，绝不上传任何隐私数据",
            subtitleEN: "Offline low-power local image subject recognition with zero cloud upload",
            keywords: ["本地", "离线", "图片", "照片", "视觉", "语义", "索引", "识别", "隐私", "local", "offline", "image", "photo", "visual", "vision", "semantic", "index", "privacy"]
        ),
        SettingsSearchEntry(
            id: "search.visionIndexedFolders",
            categoryIndex: 6,
            categoryTitleZH: "搜索与索引", categoryTitleEN: "Search & Indexing",
            sectionTitleZH: "离线视觉语义索引", sectionTitleEN: "Offline Visual Semantic Index",
            titleZH: "已授权索引目录（视觉语义分析文件夹）",
            titleEN: "Authorized Vision Indexed Folders",
            subtitleZH: "管理允许进行后台离线视觉语义分析的本地文件夹列表",
            subtitleEN: "Add or remove local directories authorized for offline visual indexing",
            matchAnchorTitle: "已授权索引目录",
            keywords: ["授权", "索引目录", "本地", "文件夹", "视觉", "语义", "authorized", "folders", "directories", "local", "vision", "index"]
        ),

        // ═══════════════════════════════════════════════════════════════
        // 7. 标签与色彩 / Tags & Colors
        // ═══════════════════════════════════════════════════════════════
        SettingsSearchEntry(
            id: "tags.customColorTags",
            categoryIndex: 7,
            categoryTitleZH: "标签与色彩", categoryTitleEN: "Tags & Colors",
            sectionTitleZH: "全部颜色标签", sectionTitleEN: "All Color Tags",
            titleZH: "自定义颜色标签（调色盘 / Hex / RGB）",
            titleEN: "Custom Color Tags (Palette / Hex / RGB)",
            subtitleZH: "管理内置 7 色与自定义精确配色标签",
            subtitleEN: "Create and manage built-in and custom Hex/RGB color tags",
            matchAnchorTitle: "自定义颜色标签",
            keywords: ["颜色", "标签", "色板", "调色盘", "hex", "rgb", "tag", "tags", "color", "palette", "label"]
        ),

        // ═══════════════════════════════════════════════════════════════
        // 8. 剪贴板历史 / Clipboard History
        // ═══════════════════════════════════════════════════════════════
        SettingsSearchEntry(
            id: "clipboard.notchUI",
            categoryIndex: 8,
            categoryTitleZH: "剪贴板历史", categoryTitleEN: "Clipboard History",
            sectionTitleZH: "粘贴体验与智能识别", sectionTitleEN: "Paste Experience & Smart Recognition",
            titleZH: "顶部刘海灵动剪贴板（实验性）",
            titleEN: "Top Notch Clipboard Overlay (Experimental)",
            subtitleZH: "在屏幕顶部刘海区域以液态动画展示剪贴板；复制时微光波纹提醒，悬停或点击即可展开粘贴",
            subtitleEN: "Liquid overlay anchored to the top display notch with copy glow pulse and hover/click expand",
            keywords: ["刘海", "灵动岛", "剪贴板", "微光", "悬停", "notch", "island", "overlay", "clipboard", "hover", "pulse"]
        ),
        SettingsSearchEntry(
            id: "clipboard.autoPaste",
            categoryIndex: 8,
            categoryTitleZH: "剪贴板历史", categoryTitleEN: "Clipboard History",
            sectionTitleZH: "粘贴体验与智能识别", sectionTitleEN: "Paste Experience & Smart Recognition",
            titleZH: "选中条目后直接自动粘贴 (⌘V)",
            titleEN: "Auto-Paste Selected Entry (⌘V)",
            subtitleZH: "授权辅助功能后自动切回原应用直贴，按 ⇧↩ 纯文本粘贴",
            subtitleEN: "Directly paste into previous app via ⌘V (⇧↩ strips formatting)",
            keywords: ["自动粘贴", "直贴", "纯文本", "辅助功能", "剪贴板", "auto-paste", "autopaste", "paste", "plain", "text", "accessibility", "clipboard"]
        ),
        SettingsSearchEntry(
            id: "clipboard.accessibilityPermission",
            categoryIndex: 8,
            categoryTitleZH: "剪贴板历史", categoryTitleEN: "Clipboard History",
            sectionTitleZH: "粘贴体验与智能识别", sectionTitleEN: "Paste Experience & Smart Recognition",
            titleZH: "辅助功能权限状态（直贴授权）",
            titleEN: "Accessibility Permission Status",
            subtitleZH: "检测或请求 macOS 辅助功能权限以支持全局自动直贴",
            subtitleEN: "Check or grant macOS Accessibility permission for auto-paste",
            matchAnchorTitle: "辅助功能权限状态",
            keywords: ["辅助功能", "权限", "授权", "accessibility", "permission", "tcc", "clipboard"]
        ),
        SettingsSearchEntry(
            id: "clipboard.preserveRichText",
            categoryIndex: 8,
            categoryTitleZH: "剪贴板历史", categoryTitleEN: "Clipboard History",
            sectionTitleZH: "粘贴体验与智能识别", sectionTitleEN: "Paste Experience & Smart Recognition",
            titleZH: "保留富文本格式 (RTF / HTML)",
            titleEN: "Preserve Rich Text Formatting (RTF / HTML)",
            subtitleZH: "加密保留带样式的网页或文档文本，⇧↩ 可剥离为纯文本",
            subtitleEN: "Encrypt and retain RTF/HTML rich formatting (up to 512 KB)",
            keywords: ["富文本", "格式", "样式", "rtf", "html", "rich", "text", "formatting", "clipboard"]
        ),
        SettingsSearchEntry(
            id: "clipboard.autoOCR",
            categoryIndex: 8,
            categoryTitleZH: "剪贴板历史", categoryTitleEN: "Clipboard History",
            sectionTitleZH: "粘贴体验与智能识别", sectionTitleEN: "Paste Experience & Smart Recognition",
            titleZH: "自动离线 OCR 识别剪贴板图片文字",
            titleEN: "Auto Offline Vision OCR for Clipboard Images",
            subtitleZH: "使用系统原生 Vision 引擎在后台离线识别截图中的中英文文字",
            subtitleEN: "Run offline macOS Vision OCR on copied screenshots for text search",
            keywords: ["ocr", "文字识别", "图片文字", "截图", "离线", "本地", "vision", "text", "recognition", "image", "offline", "local", "clipboard"]
        ),
        SettingsSearchEntry(
            id: "clipboard.monitoringAndSensitive",
            categoryIndex: 8,
            categoryTitleZH: "剪贴板历史", categoryTitleEN: "Clipboard History",
            sectionTitleZH: "采集、上限与自动过期", sectionTitleEN: "Capture, Limits & Auto-Expire",
            titleZH: "后台剪贴板监听与自动跳过密码管理器",
            titleEN: "Background Clipboard Monitoring & Skip Password Managers",
            subtitleZH: "开关后台记录，并自动忽略密码管理器及 Concealed 隐私内容",
            subtitleEN: "Toggle background capture and ignore concealed or password manager copies",
            matchAnchorTitle: "启用后台剪贴板监听",
            keywords: ["监听", "后台", "密码", "隐私", "隐身", "monitor", "monitoring", "password", "sensitive", "privacy", "concealed", "clipboard"]
        ),
        SettingsSearchEntry(
            id: "clipboard.limitsAndExpire",
            categoryIndex: 8,
            categoryTitleZH: "剪贴板历史", categoryTitleEN: "Clipboard History",
            sectionTitleZH: "采集、上限与自动过期", sectionTitleEN: "Capture, Limits & Auto-Expire",
            titleZH: "历史条目上限、单张图片体积上限与自动过期清理",
            titleEN: "History Entry Limit, Max Image Size & Auto-Expire TTL",
            subtitleZH: "设置保留条数（20–2000）、图片体积上限（支持无限制）与未置顶过期时长",
            subtitleEN: "Set max entry count, max image MB, and automatic TTL expiration",
            matchAnchorTitle: "历史条目保存上限",
            keywords: ["上限", "条目", "图片", "体积", "过期", "自动清理", "ttl", "limit", "max", "image", "expire", "expiration", "clipboard"]
        ),
        SettingsSearchEntry(
            id: "clipboard.customBoards",
            categoryIndex: 8,
            categoryTitleZH: "剪贴板历史", categoryTitleEN: "Clipboard History",
            sectionTitleZH: "自定义收藏分组板", sectionTitleEN: "Custom Pinboards",
            titleZH: "管理剪贴板收藏分组板（Pinboards）",
            titleEN: "Manage Clipboard Custom Pinboards",
            subtitleZH: "按工作、代码、配色等场景归类常用剪贴板条目",
            subtitleEN: "Organize pinned clipboard items into custom category boards",
            matchAnchorTitle: "管理剪贴板收藏分组板",
            keywords: ["分组板", "收藏板", "看板", "归类", "board", "boards", "pinboard", "pinboards", "clipboard"]
        ),
        SettingsSearchEntry(
            id: "clipboard.vaultAndKeychain",
            categoryIndex: 8,
            categoryTitleZH: "剪贴板历史", categoryTitleEN: "Clipboard History",
            sectionTitleZH: "加密单文件保险库与密钥托管", sectionTitleEN: "Encrypted Vault & Keychain Hosting",
            titleZH: "AES-256-GCM 加密保险库与 macOS 钥匙串密钥托管",
            titleEN: "AES-256-GCM Encrypted Vault & macOS Keychain Key Hosting",
            subtitleZH: "查看磁盘占用、清空/VACUUM 压缩，以及同步托管主密钥到系统钥匙串",
            subtitleEN: "Manage encrypted SQLite clipboard vault, VACUUM compaction, and Keychain key backup",
            matchAnchorTitle: "同步托管加密主密钥至 macOS 钥匙串",
            keywords: ["加密", "保险库", "钥匙串", "密钥", "清空", "压缩", "aes", "vault", "encrypt", "encryption", "keychain", "vacuum", "clipboard"]
        ),

        // ═══════════════════════════════════════════════════════════════
        // 9. 快捷键与高级 / Shortcuts & Advanced
        // ═══════════════════════════════════════════════════════════════
        SettingsSearchEntry(
            id: "advanced.gitStudio",
            categoryIndex: 9,
            categoryTitleZH: "快捷键与高级", categoryTitleEN: "Shortcuts & Advanced",
            sectionTitleZH: "Git 可视化图谱与工作台", sectionTitleEN: "Git Visual Graph & Studio",
            titleZH: "Git 可视化风格、术语模式与悬浮通俗解释",
            titleEN: "Git Visual Style, Terminology Mode & Hover Explanations",
            subtitleZH: "切换专业/新手视图、工程/通俗/游戏化术语、自动折叠侧边栏与 .gitignore",
            subtitleEN: "Configure Git graph style, terminology mode, hover explanations, and auto .gitignore",
            matchAnchorTitle: "Git 可视化视图风格",
            keywords: ["git", "图谱", "可视化", "术语", "存档", "读档", "悬浮", "解释", "gitignore", "折叠", "graph", "studio", "terminology", "hover"]
        ),
        SettingsSearchEntry(
            id: "advanced.keybindings",
            categoryIndex: 9,
            categoryTitleZH: "快捷键与高级", categoryTitleEN: "Shortcuts & Advanced",
            sectionTitleZH: "交互式快捷键录制", sectionTitleEN: "Interactive Keybinding Recorder",
            titleZH: "交互式快捷键录制与 keybindings.json",
            titleEN: "Interactive Shortcut Recording & keybindings.json",
            subtitleZH: "点击任意动作按钮直接录制新组合键，支持一键恢复默认",
            subtitleEN: "Record custom keyboard shortcuts or open keybindings.json",
            matchAnchorTitle: "快捷键配置文件",
            keywords: ["快捷键", "按键", "录制", "组合键", "恢复默认", "keybinding", "keybindings", "shortcut", "shortcuts", "hotkey", "keyboard"]
        ),
        SettingsSearchEntry(
            id: "advanced.localPluginsDir",
            categoryIndex: 9,
            categoryTitleZH: "快捷键与高级", categoryTitleEN: "Shortcuts & Advanced",
            sectionTitleZH: "可扩展插件", sectionTitleEN: "Extensible Plugins",
            titleZH: "本地插件目录",
            titleEN: "Local Plugins Directory",
            subtitleZH: "打开 Prism 持久化容器中的本地插件存放路径",
            subtitleEN: "Reveal local Prism plugins directory",
            keywords: ["本地", "插件", "目录", "扩展", "local", "plugins", "plugin", "addons", "directory", "folder"]
        ),

        // ═══════════════════════════════════════════════════════════════
        // 10. 右键菜单 / Context Menu
        // ═══════════════════════════════════════════════════════════════
        SettingsSearchEntry(
            id: "contextMenu.modManager",
            categoryIndex: 10,
            categoryTitleZH: "右键菜单", categoryTitleEN: "Context Menu",
            sectionTitleZH: "右键菜单 Mod 管理", sectionTitleEN: "Context Menu Mod Manager",
            titleZH: "右键菜单自定义、排序、分组与 JSON Mod 导入导出",
            titleEN: "Customize Context Menu Order, Groups & JSON Mod Export",
            subtitleZH: "自由开关、调整右键菜单项（含文件对比、个人脚本 bin、高级工具等）并导出 JSON",
            subtitleEN: "Show/hide, reorder, group context menu items and export/import JSON mods",
            matchAnchorTitle: "菜单结构操作",
            keywords: ["右键", "菜单", "自定义", "排序", "分组", "分隔线", "json", "mod", "对比", "高级工具", "context", "menu", "customize", "reorder", "compare"]
        ),

        // ═══════════════════════════════════════════════════════════════
        // 11. Addon 插件中心 / Addon Center (4 Sub-Tabs!)
        // ═══════════════════════════════════════════════════════════════
        SettingsSearchEntry(
            id: "addons.overview.installAndManage",
            categoryIndex: 11, addonSubTabIndex: 0,
            categoryTitleZH: "Addon 插件中心", categoryTitleEN: "Addon Center",
            sectionTitleZH: "总览与安装", sectionTitleEN: "Overview & Install",
            titleZH: "安装、导出、权限管控与外部 CLI 依赖体检",
            titleEN: "Install, Export (.prismaddon), Permissions & CLI Healthcheck",
            subtitleZH: "移动安装 Addon 文件夹、导入 .prismaddon、配置权限级别与 Homebrew 依赖检查",
            subtitleEN: "Install or export .prismaddon packages, manage sandbox permissions, and check CLI deps",
            matchAnchorTitle: "安装与分享（零冗余空间）",
            keywords: ["addon", "插件", "安装", "导入", "导出", "卸载", "权限", "依赖", "brew", "prismaddon", "plugin", "install", "export", "permissions", "dependencies"]
        ),
        SettingsSearchEntry(
            id: "addons.vision.engine",
            categoryIndex: 11, addonSubTabIndex: 1,
            categoryTitleZH: "Addon 插件中心", categoryTitleEN: "Addon Center",
            sectionTitleZH: "视觉分类 · 离线 GPU 引擎", sectionTitleEN: "Vision Classify · Offline GPU Engine",
            titleZH: "离线 GPU 视觉分类引擎（SigLIP / SigLIP 2）与模型切换",
            titleEN: "Offline GPU Vision Classification Engine (SigLIP / SigLIP 2)",
            subtitleZH: "管理本地离线视觉模型权重、一键下载/切换/删除及永久记忆库",
            subtitleEN: "Manage local offline SigLIP models, prototypes memory, and one-click switching",
            matchAnchorTitle: "独立目录隔离部署",
            keywords: ["本地", "离线", "视觉", "分类", "模型", "siglip", "gpu", "权重", "记忆库", "local", "offline", "vision", "classify", "model", "weights", "prototypes"]
        ),
        SettingsSearchEntry(
            id: "addons.vision.mirrorAndCustom",
            categoryIndex: 11, addonSubTabIndex: 1,
            categoryTitleZH: "Addon 插件中心", categoryTitleEN: "Addon Center",
            sectionTitleZH: "视觉分类 · 在线下载选项", sectionTitleEN: "Vision Classify · Download & Custom Model",
            titleZH: "国内加速镜像（hf-mirror.com）与自定义 HuggingFace 模型",
            titleEN: "HuggingFace Mirror Acceleration & Custom Model ID",
            subtitleZH: "开启国内下载镜像或输入任意兼容 SigLIP 的 HuggingFace 仓库路径",
            subtitleEN: "Enable hf-mirror.com acceleration or download any custom HuggingFace SigLIP model",
            matchAnchorTitle: "下载时使用国内加速镜像",
            keywords: ["镜像", "加速", "国内", "huggingface", "hf-mirror", "自定义模型", "下载", "mirror", "download", "custom", "model", "siglip"]
        ),
        SettingsSearchEntry(
            id: "addons.ai.hardKillSwitch",
            categoryIndex: 11, addonSubTabIndex: 2,
            categoryTitleZH: "Addon 插件中心", categoryTitleEN: "Addon Center",
            sectionTitleZH: "AI 助手 · 物理总闸与 API", sectionTitleEN: "AI Assistant · Kill Switch & API",
            titleZH: "物理级 AI API 总闸（默认关闭）",
            titleEN: "Physical AI API Hard Kill Switch",
            subtitleZH: "关闭时 100% 物理切断全部外部 AI API 流量（0 后台请求）",
            subtitleEN: "Physically block all external AI API network traffic when turned off",
            keywords: ["ai", "助手", "总闸", "断网", "开关", "隐私", "离线", "kill", "switch", "killswitch", "offline", "privacy", "api", "assistant"]
        ),
        SettingsSearchEntry(
            id: "addons.ai.providerAndKey",
            categoryIndex: 11, addonSubTabIndex: 2,
            categoryTitleZH: "Addon 插件中心", categoryTitleEN: "Addon Center",
            sectionTitleZH: "AI 助手 · API 与模型配置", sectionTitleEN: "AI Assistant · Provider, Model & API Key",
            titleZH: "AI 服务商预设、Base URL、模型名称与 API Key",
            titleEN: "AI Provider Preset, Base URL, Model & API Key",
            subtitleZH: "支持 OpenAI / OpenRouter / Gemini / DeepSeek / Ollama / LM Studio 本地与云端模型",
            subtitleEN: "Configure provider preset, endpoint URL, model picker, and local API key",
            matchAnchorTitle: "API 服务商预设",
            keywords: ["ai", "api", "key", "base", "url", "model", "模型", "拉取", "测试连接", "本地", "ollama", "lmstudio", "openai", "openrouter", "gemini", "deepseek", "provider", "local"]
        ),
        SettingsSearchEntry(
            id: "addons.ai.rateLimitAndMode",
            categoryIndex: 11, addonSubTabIndex: 2,
            categoryTitleZH: "Addon 插件中心", categoryTitleEN: "Addon Center",
            sectionTitleZH: "AI 助手 · 限频与省流模式", sectionTitleEN: "AI Assistant · Rate Limit & Lite Mode",
            titleZH: "防封限频冷却、极简省流模式与 Token 缓存诊断",
            titleEN: "Anti-Ban Rate Limit, Lite Mode Tools & Token Diagnostics",
            subtitleZH: "配置每分钟上限、最小冷却秒数、极简预选工具与开发者 Prompt Cache 诊断",
            subtitleEN: "Configure RPM/cooldown throttling, Lite mode tool selection, and token diagnostics",
            matchAnchorTitle: "防封限频与冷却保护",
            keywords: ["限频", "冷却", "防封", "极简", "省流", "token", "cache", "诊断", "工具", "rate", "limit", "cooldown", "lite", "tools", "diagnostics"]
        ),
        SettingsSearchEntry(
            id: "addons.devices.iosAndroid",
            categoryIndex: 11, addonSubTabIndex: 3,
            categoryTitleZH: "Addon 插件中心", categoryTitleEN: "Addon Center",
            sectionTitleZH: "设备与开发 · 移动设备", sectionTitleEN: "Devices & Dev · Mobile Devices",
            titleZH: "iOS 原画质照片 / Live Photo 与 Android ADB / MTP 传输",
            titleEN: "iOS Original Photos / Live Photo & Android ADB / MTP",
            subtitleZH: "冷启动按需加载移动设备管理模块，平时 0 驻留内存",
            subtitleEN: "On-demand iOS ImageCaptureCore photo export and Android ADB/MTP transfer",
            matchAnchorTitle: "iOS 原画质照片",
            keywords: ["ios", "iphone", "ipad", "live", "photo", "照片", "android", "安卓", "adb", "mtp", "手机", "移动设备", "传输", "device", "mobile", "usb"]
        ),
        SettingsSearchEntry(
            id: "addons.overview.launcher",
            categoryIndex: 11, addonSubTabIndex: 0,
            categoryTitleZH: "Addon 插件中心", categoryTitleEN: "Addon Center",
            sectionTitleZH: "核心扩展快捷管理", sectionTitleEN: "Core Built-In Extensions",
            titleZH: "在顶部工具栏显示插件九宫格收集器",
            titleEN: "Show Addon 9-Dot Launcher in Top Toolbar",
            subtitleZH: "集中收纳常用固定插件与更多插件，支持编辑排序、展开/收起分界与窄窗溢出菜单",
            subtitleEN: "Pin favorite Addons and expand/collapse more Addons from the top toolbar 9-dot popover",
            matchAnchorTitle: "在顶部工具栏显示插件九宫格收集器",
            matchAnchorTitleEN: "Show Addon 9-Dot Launcher in Top Toolbar",
            keywords: ["九宫格", "收集器", "工具栏", "插件", "常用插件", "launcher", "9-dot", "grid", "toolbar", "addon", "favorites", "popover"]
        ),
        SettingsSearchEntry(
            id: "addons.dev.skillMd",
            categoryIndex: 11, addonSubTabIndex: 3,
            categoryTitleZH: "Addon 插件中心", categoryTitleEN: "Addon Center",
            sectionTitleZH: "设备与开发 · AI 扩展开发", sectionTitleEN: "Devices & Dev · Addon Developer Skill",
            titleZH: "AI Agent 扩展开发 Skill（下载 SKILL.md）",
            titleEN: "Prism Addon Developer Skill (Download SKILL.md)",
            subtitleZH: "导出标准 SKILL.md 让任意 AI 编程助手为你生成即装即用的 Prism Addon",
            subtitleEN: "Export or copy SKILL.md so any AI coding agent can build Prism addons",
            matchAnchorTitle: "Prism Addon Developer Skill",
            keywords: ["skill", "skill.md", "开发", "扩展", "模板", "manifest", "developer", "sdk", "addon", "agent"]
        ),
        SettingsSearchEntry(
            id: "tools.appUninstaller",
            categoryIndex: 4,
            categoryTitleZH: "浏览与预览", categoryTitleEN: "Browsing & Preview",
            sectionTitleZH: "默认排序记忆与系统杂项过滤", sectionTitleEN: "Default Sort Memory & System Junk Filter",
            titleZH: "原生安全应用卸载器（含 ~/Library 残留扫描）",
            titleEN: "Native Safe App Uninstaller (with ~/Library Leftover Scan)",
            subtitleZH: "从顶部清理中心或右键任意 .app 彻底卸载应用与关联残留（100% 走废纸篓支持 ⌘Z 撤销）",
            subtitleEN: "Uninstall third-party .app bundles and leftovers via Cleaner or right-click menu (100% Trash & ⌘Z undoable)",
            matchAnchorTitle: "隐藏系统自动生成的杂项文件",
            matchAnchorTitleEN: "Hide System-Generated Junk Files",
            keywords: ["卸载", "应用卸载", "残留", "清理", "废纸篓", "app", "uninstall", "uninstaller", "leftovers", "remnants", "trash", "cleaner"]
        ),

        SettingsSearchEntry(
            id: "network.serverCenterAndFastPath",
            categoryIndex: 9,
            categoryTitleZH: "快捷键与高级", categoryTitleEN: "Shortcuts & Advanced",
            sectionTitleZH: "网络卷与远程服务器", sectionTitleEN: "Network & Remote Servers",
            titleZH: "⌘K 连接服务器（SMB/NFS/AFP/SFTP/WebDAV/FTP/S3）与网络卷快路径",
            titleEN: "⌘K Connect to Server (SMB/NFS/AFP/SFTP/WebDAV/FTP/S3) & Network Fast-Path",
            subtitleZH: "自动识别 SMB/NFS/AFP 挂载卷跳过慢速扫描并防 Error -36，原生 Remote VFS 直连 SFTP、WebDAV、FTP/FTPS 与 AWS S3/R2/B2/MinIO",
            subtitleEN: "Zero-stall fast-path & anti-Error -36 for SMB/NFS/AFP mounts, plus native Remote VFS for SFTP, WebDAV, FTP/FTPS, and AWS S3/R2/B2/MinIO",
            matchAnchorTitle: "网络卷与远程服务器",
            matchAnchorTitleEN: "Network & Remote Servers",
            keywords: ["网络", "服务器", "远程", "连接服务器", "smb", "nfs", "afp", "sftp", "webdav", "ftp", "ftps", "s3", "r2", "b2", "minio", "nas", "keychain", "钥匙串", "error -36", "fast-path", "network", "server", "remote", "connect", "mount", "⌘k"]
        ),

        // ═══════════════════════════════════════════════════════════════
        // 12. 关于 Prism / About Prism
        // ═══════════════════════════════════════════════════════════════
        SettingsSearchEntry(
            id: "about.versionAndDev",
            categoryIndex: 12,
            categoryTitleZH: "关于 Prism", categoryTitleEN: "About Prism",
            sectionTitleZH: "应用概览与开发者信息", sectionTitleEN: "App Overview & Developer Info",
            titleZH: "版本信息、开发者、许可协议与诊断信息",
            titleEN: "Version, Developer, License (GPL-3.0) & Diagnostics",
            subtitleZH: "查看 Prism 版本号、Bundle ID、硬件加速状态与复制诊断信息",
            subtitleEN: "View app version, developer contact, license, and copy system diagnostics",
            matchAnchorTitle: "开发者",
            keywords: ["关于", "版本", "开发者", "作者", "邮箱", "版权", "协议", "诊断", "about", "version", "developer", "author", "email", "license", "diagnostics", "nickel9740", "prism"]
        )
    ]
}
