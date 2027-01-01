import Foundation
import AppKit

public enum ThemePreset: String, CaseIterable, Codable, Sendable {
    case endfieldCyber = "工业科技暗灰 (默认 · 高对比)"
    case animeGlass = "轻透壁纸玻璃 (自定义底图)"
    case macOSNative = "系统原生"
    case prismAurora = "Prism 极光玻璃"
    case catppuccinMocha = "摩卡深紫 (Mocha)"
    case tokyoNight = "午夜霓虹 (Night)"
    case nordFrost = "极地冰蓝 (Frost)"
    case pureLight = "极简浅白"
    case obsidianDark = "纯粹深黑"

    public init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        let raw = (try? container.decode(String.self)) ?? ""
        if let exact = ThemePreset(rawValue: raw) {
            self = exact
            return
        }
        // 向下兼容旧版配置文件中的预设名称（含旧版 3 个原生预设统一迁移至系统原生）
        if raw.contains("赛博") || raw.contains("科技") { self = .endfieldCyber }
        else if raw.contains("壁纸") || raw.contains("透明") { self = .animeGlass }
        else if raw.contains("原生") || raw.contains("经典浅色") || raw.contains("经典深色")
            || raw.localizedCaseInsensitiveContains("Classic Light")
            || raw.localizedCaseInsensitiveContains("Classic Dark")
            || raw.localizedCaseInsensitiveContains("Native") { self = .macOSNative }
        else if raw.contains("极光") { self = .prismAurora }
        else if raw.contains("Mocha") { self = .catppuccinMocha }
        else if raw.contains("Night") { self = .tokyoNight }
        else if raw.contains("Frost") { self = .nordFrost }
        else if raw.contains("浅白") { self = .pureLight }
        else if raw.contains("深黑") { self = .obsidianDark }
        else { self = .endfieldCyber }
    }

    public var localizedName: String {
        switch self {
        case .endfieldCyber: return L("工业科技暗灰 (高对比)", "Industrial Slate (High Contrast)")
        case .animeGlass: return L("轻透壁纸玻璃 (自定义底图)", "Translucent Wallpaper Glass (Custom BG)")
        case .macOSNative: return L("系统原生 (跟随系统 · 默认)", "System Native (Follow System · Default)")
        case .prismAurora: return L("Prism 极光玻璃", "Prism Aurora Glass")
        case .catppuccinMocha: return L("摩卡深紫 (Mocha)", "Catppuccin Mocha")
        case .tokyoNight: return L("午夜霓虹 (Night)", "Tokyo Night")
        case .nordFrost: return L("极地冰蓝 (Frost)", "Nord Frost")
        case .pureLight: return L("极简浅白", "Pure Light")
        case .obsidianDark: return L("纯粹深黑", "Obsidian Dark")
        }
    }
}

public enum StartupBehavior: String, CaseIterable, Codable, Sendable {
    case lastSession = "恢复上次关闭时的目录"
    case homeDirectory = "始终打开个人主目录"
    case customDirectory = "始终打开指定目录"

    public init(from decoder: Decoder) throws {
        let raw = (try? decoder.singleValueContainer().decode(String.self)) ?? ""
        self = StartupBehavior(rawValue: raw) ?? .lastSession
    }

    public var localizedName: String {
        switch self {
        case .lastSession: return L("恢复上次关闭时的目录", "Restore Last Session")
        case .homeDirectory: return L("始终打开个人主目录", "Always Open Home Directory")
        case .customDirectory: return L("始终打开指定目录", "Always Open Custom Directory")
        }
    }
}

public enum DefaultSearchScope: String, CaseIterable, Codable, Sendable {
    case smartUnified = "智能综合（推荐）"
    case currentFolder = "搜索当前文件夹"
    case everythingIndex = "全盘极速索引"
    case spotlight = "原生 Spotlight 全文"
    case visionSemantic = "Vision 语义 / OCR"

    public init(from decoder: Decoder) throws {
        let raw = (try? decoder.singleValueContainer().decode(String.self)) ?? ""
        self = DefaultSearchScope(rawValue: raw) ?? .smartUnified
    }

    public var segmentIndex: Int {
        switch self {
        case .smartUnified: return 0
        case .currentFolder: return 1
        case .everythingIndex: return 2
        case .spotlight: return 3
        case .visionSemantic: return 4
        }
    }

    public var localizedName: String {
        switch self {
        case .smartUnified: return L("智能综合（推荐）", "Smart Unified (Recommended)")
        case .currentFolder: return L("搜索当前文件夹", "Current Folder")
        case .everythingIndex: return L("全盘极速索引", "Instant Disk Index")
        case .spotlight: return L("原生 Spotlight 全文", "Native Spotlight")
        case .visionSemantic: return L("Vision 语义 / OCR", "Vision Semantic / OCR")
        }
    }
}

/// 单项重命名交互样式
public enum RenameInteractionStyle: String, CaseIterable, Codable, Sendable {
    case inline = "原地内联重命名（默认）"
    case dialog = "经典弹窗重命名"

    public init(from decoder: Decoder) throws {
        let raw = (try? decoder.singleValueContainer().decode(String.self)) ?? ""
        self = RenameInteractionStyle(rawValue: raw) ?? .inline
    }

    public var localizedName: String {
        switch self {
        case .inline: return L("原地内联重命名（默认）", "Inline Rename (Default)")
        case .dialog: return L("经典弹窗重命名", "Classic Dialog Rename")
        }
    }
}

/// 界面路径隐私脱敏显示模式（仅影响 UI 显示，复制、导航、拖拽与终端始终使用真实路径）
public enum PathPrivacyMode: String, CaseIterable, Codable, Sendable {
    case off
    case tildeHome
    case maskUsername
    case hybrid

    public init(from decoder: Decoder) throws {
        let raw = (try? decoder.singleValueContainer().decode(String.self)) ?? ""
        self = PathPrivacyMode(rawValue: raw) ?? .off
    }

    public var localizedName: String {
        switch self {
        case .off: return L("关闭（完整显示）", "Off (Show Full Path)")
        case .tildeHome: return L("~ 缩写主目录", "~ Abbreviate Home")
        case .maskUsername: return L("用户名 *** 打码", "Mask Username (***)")
        case .hybrid: return L("混合模式（~ 路径 + 用户名打码）", "Hybrid (~ Path + Masked User)")
        }
    }
}

/// 窗格工具栏搜索框范围（右键或点击放大镜图标可切换并永久保存）
public enum InlineSearchScope: String, CaseIterable, Codable, Sendable {
    case currentFolder = "仅搜索当前目录（默认）"
    case smartGlobal = "智能综合（全局搜索）"

    public init(from decoder: Decoder) throws {
        let raw = (try? decoder.singleValueContainer().decode(String.self)) ?? ""
        self = InlineSearchScope(rawValue: raw) ?? .currentFolder
    }

    public var localizedName: String {
        switch self {
        case .currentFolder: return L("仅搜索当前目录（默认）", "Current Folder Only (Default)")
        case .smartGlobal: return L("智能综合（全局搜索）", "Smart Global Search")
        }
    }
}

/// 全局剪贴板历史快捷键方案（默认低冲突 ⇧⌥V，内置单手顺手与零冲突标点预设，并支持自定义录制）
public enum GlobalClipboardHotkeyPreset: String, CaseIterable, Codable, Sendable {
    case optionShiftV = "⇧⌥V（低冲突默认）"
    case optionV = "⌥V（单手顺手推荐）"
    case controlSpace = "⌃Space（左手顺手）"
    case controlSemicolon = "⌃;（零冲突标点）"
    case controlQuote = "⌃'（零冲突标点）"
    case controlComma = "⌃,（零冲突标点）"
    case controlPeriod = "⌃.（零冲突标点）"
    case controlV = "⌃V（Win+V 手感）"
    case commandShiftV = "仅 ⇧⌘V（关闭附加全局热键）"
    case custom = "自定义快捷键…"

    public init(from decoder: Decoder) throws {
        let raw = (try? decoder.singleValueContainer().decode(String.self)) ?? ""
        if raw == "⇧⌥V（低冲突推荐）" {
            self = .optionShiftV
        } else {
            self = GlobalClipboardHotkeyPreset(rawValue: raw) ?? .optionShiftV
        }
    }

    /// 预设对应的固定快捷键（`.commandShiftV` 与 `.custom` 返回 `nil`）
    public var presetShortcut: KeyShortcut? {
        switch self {
        case .optionShiftV: return KeyShortcut(key: "v", command: false, shift: true, option: true)
        case .optionV: return KeyShortcut(key: "v", command: false, option: true)
        case .controlSpace: return KeyShortcut(key: " ", command: false, control: true)
        case .controlSemicolon: return KeyShortcut(key: ";", command: false, control: true)
        case .controlQuote: return KeyShortcut(key: "'", command: false, control: true)
        case .controlComma: return KeyShortcut(key: ",", command: false, control: true)
        case .controlPeriod: return KeyShortcut(key: ".", command: false, control: true)
        case .controlV: return KeyShortcut(key: "v", command: false, control: true)
        case .commandShiftV, .custom: return nil
        }
    }

    public var localizedName: String {
        switch self {
        case .optionShiftV: return L("⇧⌥V（低冲突默认）", "⇧⌥V (Low-Conflict Default)")
        case .optionV: return L("⌥V（单手顺手推荐）", "⌥V (One-Hand Recommended)")
        case .controlSpace: return L("⌃Space（左手顺手）", "⌃Space (Left-Hand Friendly)")
        case .controlSemicolon: return L("⌃;（零冲突标点）", "⌃; (Zero-Conflict)")
        case .controlQuote: return L("⌃'（零冲突标点）", "⌃' (Zero-Conflict)")
        case .controlComma: return L("⌃,（零冲突标点）", "⌃, (Zero-Conflict)")
        case .controlPeriod: return L("⌃.（零冲突标点）", "⌃. (Zero-Conflict)")
        case .controlV: return L("⌃V（Win+V 手感）", "⌃V (Win+V Style)")
        case .commandShiftV: return L("仅 ⇧⌘V（关闭附加全局热键）", "⇧⌘V Only (Disable Extra Global Hotkey)")
        case .custom: return L("自定义快捷键…", "Custom Shortcut…")
        }
    }
}

/// 触控板两指左右滑导航模式
public enum TrackpadSwipeMode: String, CaseIterable, Codable, Sendable {
    case history = "历史记录：右滑后退 / 左滑前进"
    case parentHierarchy = "目录层级：右滑无限回母目录 / 左滑回子目录"

    public init(from decoder: Decoder) throws {
        let raw = (try? decoder.singleValueContainer().decode(String.self)) ?? ""
        self = TrackpadSwipeMode(rawValue: raw) ?? .history
    }

    public var localizedName: String {
        switch self {
        case .history: return L("历史记录：右滑后退 / 左滑前进", "History: Swipe Right Back / Left Forward")
        case .parentHierarchy: return L("目录层级：右滑无限回母目录 / 左滑回子目录", "Hierarchy: Swipe Right to Parent / Left to Child")
        }
    }
}

/// 触控板两指左右滑导航震动反馈强度
public enum TrackpadSwipeHapticStrength: String, CaseIterable, Codable, Sendable {
    case off = "关闭"
    case light = "轻震动"
    case medium = "中震动"
    case strong = "强震动"

    public init(from decoder: Decoder) throws {
        let raw = (try? decoder.singleValueContainer().decode(String.self)) ?? ""
        self = TrackpadSwipeHapticStrength(rawValue: raw) ?? .medium
    }

    public var localizedName: String {
        switch self {
        case .off: return L("关闭", "Off")
        case .light: return L("轻震动", "Light")
        case .medium: return L("中震动", "Medium")
        case .strong: return L("强震动", "Strong")
        }
    }
}

public enum VideoPreviewCompatibilityMode: String, CaseIterable, Codable, Sendable {
    case askBeforeRemux = "检测到不兼容时弹窗询问（推荐 · 先检测再询问无损加标签）"
    case autoRemuxToBuiltInPlayer = "自动无损加 hvc1 标签并用内置硬解播放器播放"
    case nativeQuickLookOnly = "仅使用系统原生预览（不调用 FFmpeg）"

    public init(from decoder: Decoder) throws {
        let raw = (try? decoder.singleValueContainer().decode(String.self)) ?? ""
        self = VideoPreviewCompatibilityMode(rawValue: raw) ?? .askBeforeRemux
    }

    public var localizedName: String {
        switch self {
        case .askBeforeRemux: return L("检测到不兼容时弹窗询问（推荐 · 先检测再询问无损加标签）", "Ask Before Lossless Remux (Recommended)")
        case .autoRemuxToBuiltInPlayer: return L("自动无损加 hvc1 标签并用内置硬解播放器播放", "Auto-Tag hvc1 & Play in Built-In Hardware Player")
        case .nativeQuickLookOnly: return L("仅使用系统原生预览（不调用 FFmpeg）", "Native Quick Look Only (No FFmpeg)")
        }
    }
}

public enum ThumbnailCacheMode: String, CaseIterable, Codable, Sendable {
    case hybridSystemThenPrism = "混合高效缓存（默认 · 优先系统缓存，未命中高速生成并入库）"
    case customSQLiteFile = "自定义独立缓存库文件（可随时迁移位置）"
    case memoryEphemeral = "纯内存实时生成（不写磁盘，用完即释放）"
    case systemNative = "仅使用系统原生缩略图缓存（零独立缓存库）"

    public init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        let raw = (try? container.decode(String.self)) ?? ""
        if let exact = ThumbnailCacheMode(rawValue: raw) {
            self = exact
            return
        }
        if raw.contains("混合") { self = .hybridSystemThenPrism }
        else if raw.contains("独立") || raw.contains("sqlite") { self = .customSQLiteFile }
        else if raw.contains("内存") { self = .memoryEphemeral }
        else if raw.contains("系统原生") { self = .systemNative }
        else { self = .hybridSystemThenPrism }
    }

    public var localizedName: String {
        switch self {
        case .hybridSystemThenPrism: return L("混合高效缓存（默认 · 优先系统缓存，未命中高速生成并入库）", "Hybrid Cache (Default · System First, Fast Local Fallback)")
        case .customSQLiteFile: return L("自定义独立缓存库文件（可随时迁移位置）", "Custom Standalone SQLite Cache File")
        case .memoryEphemeral: return L("纯内存实时生成（不写磁盘，用完即释放）", "Memory Only (No Disk Writes)")
        case .systemNative: return L("仅使用系统原生缩略图缓存（零独立缓存库）", "macOS System Cache Only (Zero Local DB)")
        }
    }
}

/// 缩略图画质与统一规范分辨率（同画质下缩放任意图标大小直接复用，无需重复生成）
public enum ThumbnailQualityPreset: String, CaseIterable, Codable, Sendable {
    case fast = "极速省空间 (256px · 高效 HEIC)"
    case balanced = "标准均衡 (384px · 高效 HEIC · 默认)"
    case high = "高清细腻 (512px · 高效 HEIC)"
    case ultra = "超清画质 (768px · 高效 HEIC)"

    public init(from decoder: Decoder) throws {
        let raw = (try? decoder.singleValueContainer().decode(String.self)) ?? ""
        self = ThumbnailQualityPreset(rawValue: raw) ?? .balanced
    }

    public var canonicalPixels: Int {
        switch self {
        case .fast: return 256
        case .balanced: return 384
        case .high: return 512
        case .ultra: return 768
        }
    }

    public var compressionQuality: CGFloat {
        switch self {
        case .fast: return 0.72
        case .balanced: return 0.80
        case .high: return 0.88
        case .ultra: return 0.92
        }
    }

    public var localizedName: String {
        switch self {
        case .fast: return L("极速省空间 (256px · 高效 HEIC)", "Fast & Compact (256px · HEIC)")
        case .balanced: return L("标准均衡 (384px · 高效 HEIC · 默认)", "Balanced (384px · HEIC · Default)")
        case .high: return L("高清细腻 (512px · 高效 HEIC)", "High Detail (512px · HEIC)")
        case .ultra: return L("超清画质 (768px · 高效 HEIC)", "Ultra Crisp (768px · HEIC)")
        }
    }
}

/// 目录缩略图预加载优先级策略
public enum ThumbnailPreloadMode: String, CaseIterable, Codable, Sendable {
    case preloadAllInDirectory = "预先加载当前目录全部缩略图（默认 · 极速浏览）"
    case visibleFirst = "优先加载当前可视区域（均衡省电）"
    case onDemandOnly = "仅按需加载（最低内存占用）"

    public init(from decoder: Decoder) throws {
        let raw = (try? decoder.singleValueContainer().decode(String.self)) ?? ""
        self = ThumbnailPreloadMode(rawValue: raw) ?? .preloadAllInDirectory
    }

    public var localizedName: String {
        switch self {
        case .preloadAllInDirectory: return L("预先加载当前目录全部缩略图（默认 · 极速浏览）", "Preload Entire Folder (Default · Fastest)")
        case .visibleFirst: return L("优先加载当前可视区域（均衡省电）", "Visible Area First (Balanced)")
        case .onDemandOnly: return L("仅按需加载（最低内存占用）", "On-Demand Only (Lowest Memory)")
        }
    }
}

public struct ThemePalette: Sendable {
    public let topHex: String
    public let bottomHex: String
    public let sidebarHex: String
    public let accentHex: String
    public let tintAlpha: CGFloat
    public let isDark: Bool
    public let isNativeSystem: Bool
    public let followsSystemAppearance: Bool

    public init(
        topHex: String,
        bottomHex: String,
        sidebarHex: String,
        accentHex: String,
        tintAlpha: CGFloat,
        isDark: Bool,
        isNativeSystem: Bool,
        followsSystemAppearance: Bool = false
    ) {
        self.topHex = topHex
        self.bottomHex = bottomHex
        self.sidebarHex = sidebarHex
        self.accentHex = accentHex
        self.tintAlpha = tintAlpha
        self.isDark = isDark
        self.isNativeSystem = isNativeSystem
        self.followsSystemAppearance = followsSystemAppearance
    }

    public var topColor: NSColor { NSColor(hex: topHex) ?? .windowBackgroundColor }
    public var bottomColor: NSColor { NSColor(hex: bottomHex) ?? .windowBackgroundColor }
    public var sidebarColor: NSColor { NSColor(hex: sidebarHex) ?? .windowBackgroundColor }
    public var accentColor: NSColor { NSColor(hex: accentHex) ?? .controlAccentColor }
}

/// 壁纸填充与裁切模式
public enum WallpaperFillMode: String, Codable, CaseIterable, Sendable {
    case aspectFill = "铺满裁切 (Cover)"
    case aspectFit = "完整适应 (Contain)"
    case stretch = "拉伸铺满"

    public init(from decoder: Decoder) throws {
        let raw = (try? decoder.singleValueContainer().decode(String.self)) ?? ""
        self = WallpaperFillMode(rawValue: raw) ?? .aspectFill
    }

    public var localizedName: String {
        switch self {
        case .aspectFill: return L("铺满裁切 (Cover)", "Aspect Fill (Cover)")
        case .aspectFit: return L("完整适应 (Contain)", "Aspect Fit (Contain)")
        case .stretch: return L("拉伸铺满", "Stretch to Fill")
        }
    }
}

/// 网格视图分组维度
public enum GridGroupByMode: String, Codable, CaseIterable, Sendable {
    case kind = "按种类（精细分类）"
    case dateModified = "按修改日期"
    case dateCreated = "按创建日期"
    case size = "按文件大小"
    case tags = "按颜色标签"
    case rating = "按星级评分"

    public init(from decoder: Decoder) throws {
        let raw = (try? decoder.singleValueContainer().decode(String.self)) ?? ""
        self = GridGroupByMode(rawValue: raw) ?? .kind
    }

    public var localizedName: String {
        switch self {
        case .kind: return L("按种类（精细分类）", "Kind (Detailed)")
        case .dateModified: return L("按修改日期", "Date Modified")
        case .dateCreated: return L("按创建日期", "Date Created")
        case .size: return L("按文件大小", "File Size")
        case .tags: return L("按颜色标签", "Color Tags")
        case .rating: return L("按星级评分", "Star Rating")
        }
    }
}

/// 目录独立排序记忆配置
public struct DirectorySortPreference: Codable, Equatable, Sendable {
    public var columnID: String
    public var ascending: Bool

    public init(columnID: String = "name", ascending: Bool = true) {
        self.columnID = columnID
        self.ascending = ascending
    }
}

/// 侧边栏目录树视觉样式（支持 IDE 风格同级缩进竖线、彩虹层级色线、经典树形连线、层级色带等）
public enum SidebarTreeStyle: String, Codable, CaseIterable, Sendable {
    case minimal = "极简原生（无引导线）"
    case ideIndentGuides = "代码风格缩进竖线"
    case rainbowGuides = "彩虹层级竖线 + 彩色图标"
    case treeBranches = "经典树形分支连线（├ ─ └）"
    case depthAccent = "层级色带 + 彩色区分"

    public init(from decoder: Decoder) throws {
        let raw = (try? decoder.singleValueContainer().decode(String.self)) ?? ""
        if raw == "缩进参考线" || raw.hasSuffix("缩进竖线") || raw.hasSuffix("Indent Guides") {
            self = .ideIndentGuides
        } else {
            self = SidebarTreeStyle(rawValue: raw) ?? .minimal
        }
    }

    public var localizedName: String {
        switch self {
        case .minimal: return L("极简原生（无引导线）", "Minimal Native (No Guides)")
        case .ideIndentGuides: return L("代码风格缩进竖线", "IDE Indent Guides")
        case .rainbowGuides: return L("彩虹层级竖线 + 彩色图标", "Rainbow Guides + Tinted Icons")
        case .treeBranches: return L("经典树形分支连线（├ ─ └）", "Classic Tree Branches (├ ─ └)")
        case .depthAccent: return L("层级色带 + 彩色区分", "Depth Accent Bars")
        }
    }

    public var subtitle: String {
        switch self {
        case .minimal:
            return L("系统原生清爽外观，不绘制额外缩进引导线", "Clean native appearance without extra indent guides")
        case .ideIndentGuides:
            return L("同级目录垂直对齐贯通竖线，当前选中路径所在分支自动高亮", "Vertical indent guides aligned per level with active branch highlight")
        case .rainbowGuides:
            return L("每一级嵌套使用独立和谐色系绘制竖线并着色文件夹图标，深层嵌套一目了然", "Distinct harmonious colors per nesting depth for guides and folder icons")
        case .treeBranches:
            return L("绘制经典 ├ / └ 树形折线连接父子目录，归属关系清晰直观", "Classic ├ / └ branch connectors clearly showing parent-child hierarchy")
        case .depthAccent:
            return L("按目录深度渲染左侧彩色层级色条、微透明层叠色带与图标着色", "Color-coded left depth bars, subtle tinted bands, and tinted icons")
        }
    }

    public static func depthColorHex(forDepth depth: Int) -> String {
        let palette = [
            "#3B82F6", // 1 级：蔚蓝
            "#14B8A6", // 2 级：青绿
            "#A855F7", // 3 级：紫罗兰
            "#F59E0B", // 4 级：琥珀橙
            "#EC4899", // 5 级：玫粉
            "#22C55E"  // 6 级：翠绿
        ]
        let idx = max(0, depth - 1) % palette.count
        return palette[idx]
    }
}

/// 侧边栏顶级分组唯一标识（用于右键置顶到顶部固定区、折叠状态与安全隐藏）
public enum SidebarSectionID: String, Codable, CaseIterable, Sendable {
    case favorites
    case tags
    case ratings
    case volumes
    case directoryTree

    public var displayName: String {
        switch self {
        case .favorites: return L("常用收藏", "Favorites")
        case .tags: return L("颜色标签", "Color Tags")
        case .ratings: return L("星级评分（可多选）", "Star Rating (Multi-Select)")
        case .volumes: return L("磁盘与卷", "Locations & Drives")
        case .directoryTree: return L("目录树", "Directory Tree")
        }
    }

    /// 允许直接通过右键安全隐藏该分组的配置键；常用收藏与磁盘卷涉及多子项开关，需在设置页勾选
    public var hideConfigKey: String? {
        switch self {
        case .tags: return "tags"
        case .ratings: return "ratings"
        case .directoryTree: return "directoryTree"
        case .favorites, .volumes: return nil
        }
    }
}

/// 压缩包/漫画阅读器自动阅读模式
public enum ArchiveAutoReadMode: String, Codable, CaseIterable, Sendable {
    case continuousScroll = "连续平滑滚动"
    case pulseStep = "脉冲步进滑动"
    case pageFlip = "定时直接翻页"

    public var localizedName: String {
        switch self {
        case .continuousScroll: return L("连续平滑滚动", "Continuous Smooth Scroll")
        case .pulseStep: return L("脉冲步进滑动", "Stepped Pulse Scroll")
        case .pageFlip: return L("定时直接翻页", "Timed Page Flip")
        }
    }
}

/// 压缩包/漫画阅读器翻页过渡方式
public enum ArchivePageTransitionMode: String, Codable, CaseIterable, Sendable {
    case instant = "瞬移切换（零延迟）"
    case smoothSlide = "平滑滑动过渡"

    public var localizedName: String {
        switch self {
        case .instant: return L("瞬移切换（零延迟）", "Instant (Zero Latency)")
        case .smoothSlide: return L("平滑滑动过渡", "Smooth Slide")
        }
    }
}

/// 场景预设完整配置快照（支持每个 Tile 独立自定义并持久化，以及单独恢复出厂设置）
public struct WorkflowPresetProfile: Codable, Equatable, Sendable {
    public var preset: ThemePreset
    public var wallpaperEnabled: Bool
    public var enablePerDirectoryWallpapers: Bool
    public var blockBehindWindowWithWallpaper: Bool
    public var wallpaperOpacity: Double
    public var glassOpacity: Double
    public var defaultViewMode: String
    public var gridIconSize: Double
    public var foldersFirst: Bool
    public var showHiddenFiles: Bool
    public var showAllFilenameExtensions: Bool
    public var returnOpensFile: Bool
    public var showPreviewPane: Bool
    public var enableSmoothAnimations: Bool
    public var enableTrackpadSwipeNavigation: Bool
    public var trackpadSwipeHapticStrength: TrackpadSwipeHapticStrength
    public var enableSoundEffects: Bool
    public var groupByKind: Bool
    public var gridGroupCollapsePreview: Bool
    public var showFolderThumbnails: Bool
    public var calculateFolderSizes: Bool
    public var enableFFprobeDeepInspector: Bool
    public var gitAutoCreateGitignore: Bool
    public var autoCollapseSidebarOnGitOpen: Bool
    public var showSidebar: Bool
    public var showBottomPathBar: Bool
    public var showBottomStatusBar: Bool

    public init(
        preset: ThemePreset = .macOSNative,
        wallpaperEnabled: Bool = false,
        enablePerDirectoryWallpapers: Bool = false,
        blockBehindWindowWithWallpaper: Bool = false,
        wallpaperOpacity: Double = 0.34,
        glassOpacity: Double = 0.72,
        defaultViewMode: String = "list",
        gridIconSize: Double = 104,
        foldersFirst: Bool = true,
        showHiddenFiles: Bool = false,
        showAllFilenameExtensions: Bool = false,
        returnOpensFile: Bool = false,
        showPreviewPane: Bool = true,
        enableSmoothAnimations: Bool = true,
        enableTrackpadSwipeNavigation: Bool = true,
        trackpadSwipeHapticStrength: TrackpadSwipeHapticStrength = .strong,
        enableSoundEffects: Bool = false,
        groupByKind: Bool = false,
        gridGroupCollapsePreview: Bool = false,
        showFolderThumbnails: Bool = false,
        calculateFolderSizes: Bool = false,
        enableFFprobeDeepInspector: Bool = false,
        gitAutoCreateGitignore: Bool = false,
        autoCollapseSidebarOnGitOpen: Bool = false,
        showSidebar: Bool = true,
        showBottomPathBar: Bool = true,
        showBottomStatusBar: Bool = true
    ) {
        self.preset = preset
        self.wallpaperEnabled = wallpaperEnabled
        self.enablePerDirectoryWallpapers = enablePerDirectoryWallpapers
        self.blockBehindWindowWithWallpaper = blockBehindWindowWithWallpaper
        self.wallpaperOpacity = min(1.0, max(0.05, wallpaperOpacity))
        self.glassOpacity = min(1.0, max(0.2, glassOpacity))
        self.defaultViewMode = defaultViewMode
        self.gridIconSize = min(220, max(64, gridIconSize))
        self.foldersFirst = foldersFirst
        self.showHiddenFiles = showHiddenFiles
        self.showAllFilenameExtensions = showAllFilenameExtensions
        self.returnOpensFile = returnOpensFile
        self.showPreviewPane = showPreviewPane
        self.enableSmoothAnimations = enableSmoothAnimations
        self.enableTrackpadSwipeNavigation = enableTrackpadSwipeNavigation
        self.trackpadSwipeHapticStrength = trackpadSwipeHapticStrength
        self.enableSoundEffects = enableSoundEffects
        self.groupByKind = groupByKind
        self.gridGroupCollapsePreview = gridGroupCollapsePreview
        self.showFolderThumbnails = showFolderThumbnails
        self.calculateFolderSizes = calculateFolderSizes
        self.enableFFprobeDeepInspector = enableFFprobeDeepInspector
        self.gitAutoCreateGitignore = gitAutoCreateGitignore
        self.autoCollapseSidebarOnGitOpen = autoCollapseSidebarOnGitOpen
        self.showSidebar = showSidebar
        self.showBottomPathBar = showBottomPathBar
        self.showBottomStatusBar = showBottomStatusBar
    }
}

/// 快速上手一键场景预设（从左到右按开启功能数量递增：系统原生 < 壁纸美学 < 极客开发；支持右键单卡片自定义与出厂重置）
public enum QuickWorkflowPreset: String, CaseIterable, Codable, Sendable {
    case systemNative
    case aesthetic
    case geek

    public var localizedTitle: String {
        switch self {
        case .systemNative: return L("系统原生", "System Native")
        case .aesthetic: return L("壁纸美学", "Wallpaper Aesthetic")
        case .geek: return L("极客开发", "Developer Pro")
        }
    }

    public var localizedSubtitle: String {
        switch self {
        case .systemNative: return L("跟随系统深浅 · 关闭壁纸 · 经典轻量办公", "Follow System · No Wallpaper · Lightweight")
        case .aesthetic: return L("大网格 · 开启壁纸 · 分组精简 · 封面缩略图", "Large Grid · Wallpaper On · Compact Groups")
        case .geek: return L("隐藏文件与扩展名 · 目录算量 · FFprobe · Git", "Hidden & Ext · Folder Sizes · FFprobe · Git")
        }
    }

    public var symbolName: String {
        switch self {
        case .systemNative: return "macwindow"
        case .aesthetic: return "sparkles"
        case .geek: return "terminal.fill"
        }
    }

    /// 各场景预设的出厂默认配置（开启功能数严格递增：系统原生 < 壁纸美学 < 极客开发）
    public var factoryProfile: WorkflowPresetProfile {
        switch self {
        case .systemNative:
            return WorkflowPresetProfile(
                preset: .macOSNative,
                wallpaperEnabled: false,
                enablePerDirectoryWallpapers: false,
                blockBehindWindowWithWallpaper: false,
                wallpaperOpacity: 0.34,
                glassOpacity: 0.85,
                defaultViewMode: "list",
                gridIconSize: 104,
                foldersFirst: true,
                showHiddenFiles: false,
                showAllFilenameExtensions: false,
                returnOpensFile: false,
                showPreviewPane: true,
                enableSmoothAnimations: true,
                enableTrackpadSwipeNavigation: true,
                trackpadSwipeHapticStrength: .strong,
                enableSoundEffects: false,
                groupByKind: false,
                gridGroupCollapsePreview: false,
                showFolderThumbnails: false,
                calculateFolderSizes: false,
                enableFFprobeDeepInspector: false,
                gitAutoCreateGitignore: false,
                autoCollapseSidebarOnGitOpen: false,
                showSidebar: true,
                showBottomPathBar: true,
                showBottomStatusBar: true
            )
        case .aesthetic:
            return WorkflowPresetProfile(
                preset: .animeGlass,
                wallpaperEnabled: true,
                enablePerDirectoryWallpapers: true,
                blockBehindWindowWithWallpaper: true,
                wallpaperOpacity: 0.34,
                glassOpacity: 0.72,
                defaultViewMode: "grid",
                gridIconSize: 132,
                foldersFirst: true,
                showHiddenFiles: false,
                showAllFilenameExtensions: false,
                returnOpensFile: false,
                showPreviewPane: true,
                enableSmoothAnimations: true,
                enableTrackpadSwipeNavigation: true,
                trackpadSwipeHapticStrength: .strong,
                enableSoundEffects: true,
                groupByKind: true,
                gridGroupCollapsePreview: true,
                showFolderThumbnails: true,
                calculateFolderSizes: false,
                enableFFprobeDeepInspector: false,
                gitAutoCreateGitignore: false,
                autoCollapseSidebarOnGitOpen: false,
                showSidebar: true,
                showBottomPathBar: true,
                showBottomStatusBar: true
            )
        case .geek:
            return WorkflowPresetProfile(
                preset: .endfieldCyber,
                wallpaperEnabled: false,
                enablePerDirectoryWallpapers: false,
                blockBehindWindowWithWallpaper: false,
                wallpaperOpacity: 0.34,
                glassOpacity: 0.85,
                defaultViewMode: "list",
                gridIconSize: 104,
                foldersFirst: true,
                showHiddenFiles: true,
                showAllFilenameExtensions: true,
                returnOpensFile: true,
                showPreviewPane: true,
                enableSmoothAnimations: true,
                enableTrackpadSwipeNavigation: true,
                trackpadSwipeHapticStrength: .strong,
                enableSoundEffects: true,
                groupByKind: true,
                gridGroupCollapsePreview: false,
                showFolderThumbnails: true,
                calculateFolderSizes: true,
                enableFFprobeDeepInspector: true,
                gitAutoCreateGitignore: true,
                autoCollapseSidebarOnGitOpen: true,
                showSidebar: true,
                showBottomPathBar: true,
                showBottomStatusBar: true
            )
        }
    }
}

public struct ThemeConfig: Codable, Equatable, Sendable {
    public static let wallpaperDidChangeNotification = Notification.Name("com.nickel9740.prism.wallpaperDidChange")
    public static let archiveReaderConfigDidChangeNotification = Notification.Name("com.nickel9740.prism.archiveReaderConfigDidChange")
    public static let didChangeNotification = Notification.Name("com.nickel9740.prism.themeDidChange")

    public static let defaultIgnoredSystemFilenames: [String] = [
        ".DS_Store",
        "Thumbs.db",
        "desktop.ini",
        "$RECYCLE.BIN",
        ".localized",
        ".Spotlight-V100",
        ".Trashes",
        ".fseventsd",
        ".TemporaryItems",
        "__MACOSX"
    ]

    public var preset: ThemePreset
    /// 壁纸总开关：关闭后隐藏全局与分目录壁纸，但保留已选壁纸路径和目录规则
    public var wallpaperEnabled: Bool
    public var wallpaperPath: String?
    public var wallpaperOpacity: Double
    public var wallpaperFillMode: WallpaperFillMode
    public var wallpaperZoom: Double
    public var wallpaperFocusX: Double
    public var wallpaperFocusY: Double
    /// 设置自定义壁纸时是否隔绝窗口背面穿透（默认开启：不透视背后桌面与其他窗口；无壁纸时自动保持微透）
    public var blockBehindWindowWithWallpaper: Bool
    public var glassOpacity: Double
    public var accentHex: String
    public var rowHeight: Double
    public var fontSize: Double
    public var foldersFirst: Bool
    public var showHiddenFiles: Bool
    public var returnOpensFile: Bool
    public var visibleColumnIDs: [String]
    public var memorySoftLimitMB: Int
    public var autoPurgeOnAllWindowsClosed: Bool
    public var customThumbnailCacheDir: String?
    public var customThumbnailCacheFile: String?
    public var thumbnailCacheMode: ThumbnailCacheMode
    public var thumbnailQuality: ThumbnailQualityPreset
    public var thumbnailPreloadMode: ThumbnailPreloadMode
    public var previewImages: Bool
    public var previewVideos: Bool
    public var previewPDFAndDocs: Bool
    public var previewTextAndCode: Bool
    public var previewArchives: Bool
    public var enableFFprobeDeepInspector: Bool
    public var enableVisionSemanticIndex: Bool
    public var visionIndexedFolders: [String]
    public var everythingIndexedFolders: [String]

    // 硬件性能释放与 Metal GPU 加速配置（默认性能最大释放 + 开启 Metal GPU）
    public var performanceProfile: PerformanceProfile
    public var enableMetalGPU: Bool

    // 模块化 UI 自由定制开关（每个面板/栏位均可独立显示或折叠隐藏）
    public var showSidebar: Bool
    public var showTopAddressBar: Bool
    public var showBottomPathBar: Bool
    public var pathPrivacyMode: PathPrivacyMode
    public var showcasePrivacyMode: Bool
    public var showBottomStatusBar: Bool
    public var gridIconSize: Double
    public var listIconSize: Double
    public var defaultViewMode: String

    // 目录大小计算、侧边栏自动同步、Git 行为、启动与会话恢复
    public var calculateFolderSizes: Bool
    public var syncSidebarTreeWithPane: Bool
    public var autoCollapseSidebarOnGitOpen: Bool
    public var gitAutoCreateGitignore: Bool
    public var gitVisualStyle: GitVisualStyle
    public var gitTerminologyMode: GitTerminologyMode
    public var gitShowHoverExplanations: Bool
    public var startupBehavior: StartupBehavior
    public var customStartupPath: String?
    public var restoreTabsOnLaunch: Bool
    public var lastSessionTabPaths: [String]
    public var enableSmoothAnimations: Bool
    public var enableTrackpadSwipeNavigation: Bool
    public var trackpadSwipeMode: TrackpadSwipeMode
    public var trackpadSwipeHapticStrength: TrackpadSwipeHapticStrength
    public var videoPreviewCompatibilityMode: VideoPreviewCompatibilityMode
    public var sidebarAutoCollapseOtherBranches: Bool
    public var sidebarTreeStyle: SidebarTreeStyle
    public var sidebarHorizontalScrollEnabled: Bool
    public var showSplitDividers: Bool
    public var groupByKind: Bool
    public var gridGroupMode: GridGroupByMode
    /// 当按二级菜单中的任意扩展属性列（如 duration / videoCodec / dimensions 等）分组时，记录该列 ID；nil 表示使用主分组模式 gridGroupMode
    public var gridGroupCustomColumnID: String?
    public var gridGroupCollapsePreview: Bool
    public var gridGroupPreviewLimit: Int
    public var separateScreenshotsAndRecordings: Bool
    public var showFolderThumbnails: Bool
    public var gridSubtitleFields: [String]
    public var appLanguage: String
    public var toolbarDisplayMode: String
    public var rememberNavigationHistory: Bool
    public var navigationHistoryPaths: [String]
    /// 分栏视图右侧预览区的锁定高度（支持通过水平分隔条自由拖拽并持久化）
    public var columnPreviewStageHeight: Double
    /// 文件操作轻柔提示音效（默认开启，移动/复制/移入废纸篓等完成后轻响）
    public var enableSoundEffects: Bool
    /// 个人快捷脚本目录（例如 ~/.local/bin），配置后在顶部导航栏提供一键在当前目录运行入口
    public var customScriptsDirectoryPath: String?
    /// 侧边栏显示项开关集合（默认全部常用位置、磁盘与分区开启）
    public var sidebarVisibleItems: [String]
    /// 用户手动固定到侧边栏的自定义收藏文件夹路径（支持 ⌃⌘T 一键添加与右键移除）
    public var pinnedSidebarPaths: [String]
    /// 用户右键置顶到侧边栏顶部固定区的分组 ID 列表（按置顶顺序排列，未置顶分组在下方独立滚动）
    public var pinnedSidebarSections: [String]
    /// 显示所有文件扩展名（默认开启；关闭后文件列表与网格隐藏普通文件后缀）
    public var showAllFilenameExtensions: Bool
    /// 更改文件扩展名前显示安全确认警告（默认开启）
    public var warnBeforeChangingExtension: Bool
    /// 单项重命名交互样式（默认原地内联重命名，可切换经典弹窗）
    public var renameStyle: RenameInteractionStyle
    /// 新建文件或文件夹后自动高亮聚焦并立即进入重命名状态（默认开启）
    public var autoRenameAfterCreate: Bool
    /// 清倒废纸篓前显示确认警告（默认开启）
    public var warnBeforeEmptyingTrash: Bool
    /// 执行全局搜索 (⌘P) 时的默认搜索范围
    public var defaultSearchScope: DefaultSearchScope
    /// 是否已将旧版默认的「搜索当前文件夹」一次性迁移为「智能综合（推荐）」
    public var migratedDefaultSearchScopeToSmartUnified: Bool
    /// 窗格工具栏搜索框的永久全局范围偏好（默认仅当前目录，右键/点击放大镜可切换全局）
    public var inlineSearchScope: InlineSearchScope
    /// 打开搜索时自动将当前目录及所有子目录纳入全盘索引（默认关闭，内置防高频写入冷却）
    public var autoIndexOnSearch: Bool
    /// 将 Prism 设为系统默认文件浏览器（仅在运行期间接管，可随时一键恢复，默认关闭）
    public var useAsDefaultFileBrowser: Bool
    /// 退出 Prism (⌘Q) 时自动恢复系统默认文件浏览器（默认开启，确保零残留完全可逆）
    public var restoreSystemViewerOnQuit: Bool
    /// 是否在右侧显示通用预览侧边栏（⇧⌘P，全视图模式可用，默认关闭）
    public var showPreviewPane: Bool
    /// 是否自动屏蔽系统垃圾/元数据文件（如 .DS_Store / Thumbs.db），不影响 .gitignore 等正常隐藏文件
    public var hideSystemJunkFiles: Bool
    /// 自定义系统垃圾文件名屏蔽列表（精确文件名匹配，不区分大小写）
    public var ignoredSystemFilenames: [String]
    /// 默认排序字段 ID（name / size / kind / dateModified / dateCreated / tags / rating）
    public var defaultSortColumnID: String
    /// 默认排序是否升序
    public var defaultSortAscending: Bool
    /// 按目录路径独立记忆排序方式（最多保留最近 300 个目录）
    public var perDirectorySort: [String: DirectorySortPreference]
    /// 每次启动或打开新窗口时自动执行填充屏幕 (Fill)
    public var autoFillWindowOnLaunch: Bool
    /// 是否启用菜单栏常驻小工具图标
    public var showMenuBarStatusItem: Bool
    /// 是否启用全局剪贴板历史快捷键
    public var enableGlobalClipboardHotkey: Bool
    /// 全局剪贴板历史快捷键方案（默认 ⇧⌥V，可选 ⌃V 或仅 ⇧⌘V）
    public var globalClipboardHotkeyPreset: GlobalClipboardHotkeyPreset
    public var customGlobalClipboardHotkey: KeyShortcut?
    /// 剪贴板历史保留条目上限（置顶条目不计入淘汰，范围 20...2000，默认 200）
    public var clipboardMaxEntries: Int
    /// 剪贴板单张图像体积上限（MB，0 表示不限制/关闭，范围 0...64，默认 16）
    public var clipboardMaxImageMB: Int
    /// 是否启用后台剪贴板历史监听（默认 true）
    public var clipboardMonitoringEnabled: Bool
    /// 是否自动跳过密码管理器与系统隐私类型（默认 true）
    public var clipboardIgnoreSensitiveApps: Bool
    /// 选中剪贴板条目后是否直接自动粘贴（⌘V）到先前活动应用（需辅助功能权限，默认关闭）
    public var clipboardAutoPasteEnabled: Bool
    public var clipboardNotchUIEnabled: Bool
    /// 是否捕获并还原富文本格式（RTF / HTML，默认开启；⇧↩ 可始终按纯文本粘贴）
    public var clipboardPreserveRichText: Bool
    /// 是否自动对剪贴板图像运行离线 Vision OCR 文字识别以支持搜索和一键复制文字（默认开启）
    public var clipboardAutoOCRImages: Bool
    /// 未置顶剪贴板条目的自动过期小时数（0 表示永不过期；支持 1 / 24 / 168 / 720 等）
    public var clipboardAutoExpireHours: Int
    /// 是否将 256-bit 保险库主密钥同步托管至 macOS 钥匙串（默认关闭，开启后自动无缝迁移）
    public var clipboardUseKeychainKey: Bool
    /// 用户自定义剪贴板收藏分组板名称列表（如「工作常用」「代码片段」）
    public var clipboardCustomBoards: [String]
    /// 是否启用分目录动态壁纸与母目录向下继承系统
    public var enablePerDirectoryWallpapers: Bool
    /// 未手动设置规则的目录是否默认取当前目录第一张找到的照片作为背景图
    public var autoUseFirstImageWhenUnset: Bool
    /// 壁纸存储模式：实时引用原图（省空间） vs 缓存至软件容器（防原图删除失效）
    public var wallpaperStorageMode: WallpaperStorageMode
    /// 按目录配置的独立壁纸与向下继承规则清单
    public var directoryWallpaperRules: [DirectoryWallpaperRule]
    /// 是否启用全局幻灯片壁纸轮播（无目录规则覆盖时的默认轮播）
    public var globalWallpaperSlideshowEnabled: Bool
    /// 全局幻灯片图库目录路径
    public var globalSlideshowFolderPath: String?
    /// 全局幻灯片轮播间隔（秒）
    public var globalSlideshowIntervalSeconds: Double
    /// 全局幻灯片是否随机播放
    public var globalSlideshowShuffle: Bool
    /// 全局幻灯片是否包含子目录图片
    public var globalSlideshowIncludeSubfolders: Bool
    /// 压缩包/漫画阅读器：自动阅读模式（连续平滑滚动 / 脉冲步进滑动 / 定时直接翻页）
    public var archiveAutoReadMode: ArchiveAutoReadMode
    /// 压缩包/漫画阅读器：翻页过渡方式（瞬移切换 / 平滑滑动）
    public var archivePageTransitionMode: ArchivePageTransitionMode
    /// 压缩包/漫画阅读器：连续平滑滚动速度（像素/秒，20~400）
    public var archiveAutoScrollSpeed: Double
    /// 压缩包/漫画阅读器：脉冲步进或定时翻页间隔（秒，0.5~15.0）
    public var archiveAutoIntervalSeconds: Double
    /// 压缩包/漫画阅读器：脉冲单次步进幅度（占视口百分比，20~100）
    public var archiveAutoPulseStepPercent: Double
    /// 压缩包/漫画阅读器：是否记录每个压缩包上次看到的页码（默认关闭，关闭时自动清空全部记录）
    public var archiveRememberLastPage: Bool
    /// 压缩包/漫画阅读器：漫画阅读方向是否从右往左 (RTL，默认关闭即从左往右)
    public var archiveRightToLeft: Bool
    /// 压缩包/漫画阅读器：是否允许双击画面放大/还原（默认开启）
    public var archiveDoubleClickToZoom: Bool
    /// 批量将首图设为自定义封面图标时的标清清晰度（像素边长 128~1024，默认 512）
    public var customCoverIconResolution: Int
    /// 压缩包图标缩略图提取张数（从头开始取 1~4 张，默认 1 张）
    public var archiveIconThumbnailCount: Int
    /// 启用深度预览缩略图的目录路径列表（根目录无图时递归向子目录查找封面图）
    public var deepPreviewFolderPaths: [String]
    /// 是否已完成首次安装欢迎导览（可在「帮助 → 欢迎导览」或设置中随时重播）
    public var hasCompletedIntroTour: Bool
    /// 是否启用新手教程与功能发现气泡（关闭后不再自动弹出任何新手引导与局部提示气泡）
    public var enableFeatureDiscoveryTips: Bool
    /// 已展示过的一次性功能发现气泡 ID 列表（每个功能仅首次提示一次）
    public var seenDiscoveryTipIDs: [String]
    /// 用户右键自定义覆盖的快速场景预设（键为 QuickWorkflowPreset.rawValue）
    public var customWorkflowPresets: [String: WorkflowPresetProfile]
    /// 插件九宫格收集器中用户固定的常用插件 ID（保持自定义排序；未自定义且为空时默认取前 6 个已启用插件）
    public var favoriteAddonIDs: [String]
    /// 用户是否已手动自定义过常用插件（为 true 时允许将常用区彻底清空，不再自动复活默认前 6 项）
    public var hasCustomizedFavoriteAddons: Bool
    /// 插件九宫格收集器中「更多插件」下半区是否展开
    public var addonLauncherExpanded: Bool
    /// 是否在顶部工具栏显示插件九宫格收集器入口
    public var showAddonLauncherInToolbar: Bool
    /// 顶部工具栏直接平铺的 Addon 图标是否处于展开态
    public var toolbarInlineAddonsExpanded: Bool
    /// 顶部工具栏收起态最多显示的平铺 Addon 图标数量
    public var toolbarInlineAddonMaxVisible: Int
    /// 应用卸载器额外扫描的自定义应用目录列表（如外置卷 /Volumes/PlayCoverApps）
    public var customAppScanDirectories: [String]
    /// 双击本地 PDF 文件时是否优先使用内置 Prism PDF 工具打开（默认 false，使用系统默认应用）
    public var openPDFWithBuiltInStudio: Bool

    public static let defaultSidebarVisibleItems: [String] = [
        "recents", "applications", "desktop", "documents",
        "downloads", "movies", "music", "pictures", "home", "icloud", "trash",
        "hardDisks", "externalDisks", "tags", "ratings", "directoryTree"
    ]

    public init(
        preset: ThemePreset = .macOSNative,
        wallpaperEnabled: Bool = false,
        wallpaperPath: String? = nil,
        wallpaperOpacity: Double = 0.28,
        glassOpacity: Double = 0.78,
        accentHex: String = "#0A84FF",
        rowHeight: Double = 26,
        fontSize: Double = 13,
        foldersFirst: Bool = true,
        showHiddenFiles: Bool = false,
        returnOpensFile: Bool = true,
        visibleColumnIDs: [String] = ["name", "size", "kind", "dateModified", "tags", "gitStatus"],
        memorySoftLimitMB: Int = 512,
        autoPurgeOnAllWindowsClosed: Bool = true,
        customThumbnailCacheDir: String? = nil,
        customThumbnailCacheFile: String? = nil,
        thumbnailCacheMode: ThumbnailCacheMode = .hybridSystemThenPrism,
        thumbnailQuality: ThumbnailQualityPreset = .balanced,
        thumbnailPreloadMode: ThumbnailPreloadMode = .preloadAllInDirectory,
        previewImages: Bool = true,
        previewVideos: Bool = true,
        previewPDFAndDocs: Bool = true,
        previewTextAndCode: Bool = true,
        previewArchives: Bool = true,
        enableFFprobeDeepInspector: Bool = true,
        enableVisionSemanticIndex: Bool = false,
        visionIndexedFolders: [String] = [],
        everythingIndexedFolders: [String] = [],
        performanceProfile: PerformanceProfile = .maxBurst,
        enableMetalGPU: Bool = true,
        showSidebar: Bool = true,
        showTopAddressBar: Bool = true,
        showBottomPathBar: Bool = true,
        pathPrivacyMode: PathPrivacyMode = .off,
        showcasePrivacyMode: Bool = false,
        showBottomStatusBar: Bool = true,
        gridIconSize: Double = 118,
        listIconSize: Double = 20,
        defaultViewMode: String = "list",
        calculateFolderSizes: Bool = true,
        syncSidebarTreeWithPane: Bool = true,
        autoCollapseSidebarOnGitOpen: Bool = true,
        gitAutoCreateGitignore: Bool = true,
        gitVisualStyle: GitVisualStyle = .proGraph,
        gitTerminologyMode: GitTerminologyMode = .plainChinese,
        gitShowHoverExplanations: Bool = true,
        startupBehavior: StartupBehavior = .lastSession,
        customStartupPath: String? = nil,
        restoreTabsOnLaunch: Bool = true,
        lastSessionTabPaths: [String] = [],
        enableSmoothAnimations: Bool = true,
        enableTrackpadSwipeNavigation: Bool = true,
        trackpadSwipeMode: TrackpadSwipeMode = .history,
        trackpadSwipeHapticStrength: TrackpadSwipeHapticStrength = .strong,
        videoPreviewCompatibilityMode: VideoPreviewCompatibilityMode = .askBeforeRemux,
        sidebarAutoCollapseOtherBranches: Bool = false,
        sidebarTreeStyle: SidebarTreeStyle = .minimal,
        sidebarHorizontalScrollEnabled: Bool = false,
        showSplitDividers: Bool = true,
        groupByKind: Bool = false,
        gridGroupMode: GridGroupByMode = .kind,
        gridGroupCustomColumnID: String? = nil,
        gridGroupCollapsePreview: Bool = true,
        gridGroupPreviewLimit: Int = 8,
        separateScreenshotsAndRecordings: Bool = true,
        showFolderThumbnails: Bool = true,
        gridSubtitleFields: [String] = [],
        appLanguage: String = "system",
        toolbarDisplayMode: String = "iconAndLabel",
        wallpaperFillMode: WallpaperFillMode = .aspectFill,
        wallpaperZoom: Double = 1.0,
        wallpaperFocusX: Double = 0.5,
        wallpaperFocusY: Double = 0.5,
        blockBehindWindowWithWallpaper: Bool = true,
        rememberNavigationHistory: Bool = true,
        navigationHistoryPaths: [String] = [],
        columnPreviewStageHeight: Double = 240.0,
        enableSoundEffects: Bool = true,
        customScriptsDirectoryPath: String? = nil,
        sidebarVisibleItems: [String] = ThemeConfig.defaultSidebarVisibleItems,
        pinnedSidebarPaths: [String] = [],
        pinnedSidebarSections: [String] = [],
        showAllFilenameExtensions: Bool = true,
        warnBeforeChangingExtension: Bool = true,
        renameStyle: RenameInteractionStyle = .inline,
        autoRenameAfterCreate: Bool = true,
        warnBeforeEmptyingTrash: Bool = true,
        defaultSearchScope: DefaultSearchScope = .smartUnified,
        migratedDefaultSearchScopeToSmartUnified: Bool = true,
        inlineSearchScope: InlineSearchScope = .currentFolder,
        autoIndexOnSearch: Bool = true,
        useAsDefaultFileBrowser: Bool = false,
        restoreSystemViewerOnQuit: Bool = true,
        showPreviewPane: Bool = true,
        hideSystemJunkFiles: Bool = true,
        ignoredSystemFilenames: [String] = ThemeConfig.defaultIgnoredSystemFilenames,
        defaultSortColumnID: String = "name",
        defaultSortAscending: Bool = true,
        perDirectorySort: [String: DirectorySortPreference] = [:],
        autoFillWindowOnLaunch: Bool = false,
        showMenuBarStatusItem: Bool = true,
        enableGlobalClipboardHotkey: Bool = true,
        globalClipboardHotkeyPreset: GlobalClipboardHotkeyPreset = .optionShiftV,
        customGlobalClipboardHotkey: KeyShortcut? = nil,
        clipboardMaxEntries: Int = 200,
        clipboardMaxImageMB: Int = 16,
        clipboardMonitoringEnabled: Bool = true,
        clipboardIgnoreSensitiveApps: Bool = true,
        clipboardAutoPasteEnabled: Bool = false,
        clipboardNotchUIEnabled: Bool = false,
        clipboardPreserveRichText: Bool = true,
        clipboardAutoOCRImages: Bool = true,
        clipboardAutoExpireHours: Int = 0,
        clipboardUseKeychainKey: Bool = false,
        clipboardCustomBoards: [String] = [],
        enablePerDirectoryWallpapers: Bool = false,
        autoUseFirstImageWhenUnset: Bool = false,
        wallpaperStorageMode: WallpaperStorageMode = .liveReference,
        directoryWallpaperRules: [DirectoryWallpaperRule] = [],
        globalWallpaperSlideshowEnabled: Bool = false,
        globalSlideshowFolderPath: String? = nil,
        globalSlideshowIntervalSeconds: Double = 15.0,
        globalSlideshowShuffle: Bool = true,
        globalSlideshowIncludeSubfolders: Bool = false,
        archiveAutoReadMode: ArchiveAutoReadMode = .pulseStep,
        archivePageTransitionMode: ArchivePageTransitionMode = .instant,
        archiveAutoScrollSpeed: Double = 90.0,
        archiveAutoIntervalSeconds: Double = 3.0,
        archiveAutoPulseStepPercent: Double = 60.0,
        archiveRememberLastPage: Bool = true,
        archiveRightToLeft: Bool = false,
        archiveDoubleClickToZoom: Bool = true,
        customCoverIconResolution: Int = 512,
        archiveIconThumbnailCount: Int = 1,
        deepPreviewFolderPaths: [String] = [],
        hasCompletedIntroTour: Bool = false,
        enableFeatureDiscoveryTips: Bool = true,
        seenDiscoveryTipIDs: [String] = [],
        customWorkflowPresets: [String: WorkflowPresetProfile] = [:],
        favoriteAddonIDs: [String] = [],
        hasCustomizedFavoriteAddons: Bool = false,
        addonLauncherExpanded: Bool = true,
        showAddonLauncherInToolbar: Bool = true,
        toolbarInlineAddonsExpanded: Bool = false,
        toolbarInlineAddonMaxVisible: Int = 3,
        customAppScanDirectories: [String] = [],
        openPDFWithBuiltInStudio: Bool = false
    ) {
        self.preset = preset
        self.wallpaperEnabled = wallpaperEnabled
        self.wallpaperPath = wallpaperPath
        self.wallpaperOpacity = wallpaperOpacity
        self.glassOpacity = glassOpacity
        self.accentHex = accentHex
        self.rowHeight = rowHeight
        self.fontSize = fontSize
        self.foldersFirst = foldersFirst
        self.showHiddenFiles = showHiddenFiles
        self.returnOpensFile = returnOpensFile
        self.visibleColumnIDs = visibleColumnIDs
        self.memorySoftLimitMB = memorySoftLimitMB
        self.autoPurgeOnAllWindowsClosed = autoPurgeOnAllWindowsClosed
        self.customThumbnailCacheDir = customThumbnailCacheDir
        self.customThumbnailCacheFile = customThumbnailCacheFile
        self.thumbnailCacheMode = thumbnailCacheMode
        self.thumbnailQuality = thumbnailQuality
        self.thumbnailPreloadMode = thumbnailPreloadMode
        self.previewImages = previewImages
        self.previewVideos = previewVideos
        self.previewPDFAndDocs = previewPDFAndDocs
        self.previewTextAndCode = previewTextAndCode
        self.previewArchives = previewArchives
        self.enableFFprobeDeepInspector = enableFFprobeDeepInspector
        self.enableVisionSemanticIndex = enableVisionSemanticIndex
        self.visionIndexedFolders = visionIndexedFolders
        self.everythingIndexedFolders = everythingIndexedFolders
        self.performanceProfile = performanceProfile
        self.enableMetalGPU = enableMetalGPU
        self.showSidebar = showSidebar
        self.showTopAddressBar = showTopAddressBar
        self.showBottomPathBar = showBottomPathBar
        self.pathPrivacyMode = pathPrivacyMode
        self.showcasePrivacyMode = showcasePrivacyMode
        self.showBottomStatusBar = showBottomStatusBar
        self.gridIconSize = gridIconSize
        self.listIconSize = listIconSize
        self.defaultViewMode = defaultViewMode
        self.calculateFolderSizes = calculateFolderSizes
        self.syncSidebarTreeWithPane = syncSidebarTreeWithPane
        self.autoCollapseSidebarOnGitOpen = autoCollapseSidebarOnGitOpen
        self.gitAutoCreateGitignore = gitAutoCreateGitignore
        self.gitVisualStyle = gitVisualStyle
        self.gitTerminologyMode = gitTerminologyMode
        self.gitShowHoverExplanations = gitShowHoverExplanations
        self.startupBehavior = startupBehavior
        self.customStartupPath = customStartupPath
        self.restoreTabsOnLaunch = restoreTabsOnLaunch
        self.lastSessionTabPaths = lastSessionTabPaths
        self.enableSmoothAnimations = enableSmoothAnimations
        self.enableTrackpadSwipeNavigation = enableTrackpadSwipeNavigation
        self.trackpadSwipeMode = trackpadSwipeMode
        self.trackpadSwipeHapticStrength = trackpadSwipeHapticStrength
        self.videoPreviewCompatibilityMode = videoPreviewCompatibilityMode
        self.sidebarAutoCollapseOtherBranches = sidebarAutoCollapseOtherBranches
        self.sidebarTreeStyle = sidebarTreeStyle
        self.sidebarHorizontalScrollEnabled = sidebarHorizontalScrollEnabled
        self.showSplitDividers = showSplitDividers
        self.groupByKind = groupByKind
        self.gridGroupMode = gridGroupMode
        self.gridGroupCustomColumnID = gridGroupCustomColumnID
        self.gridGroupCollapsePreview = gridGroupCollapsePreview
        self.gridGroupPreviewLimit = max(2, gridGroupPreviewLimit)
        self.separateScreenshotsAndRecordings = separateScreenshotsAndRecordings
        self.showFolderThumbnails = showFolderThumbnails
        self.gridSubtitleFields = gridSubtitleFields
        self.appLanguage = appLanguage
        self.toolbarDisplayMode = toolbarDisplayMode
        self.wallpaperFillMode = wallpaperFillMode
        self.wallpaperZoom = wallpaperZoom
        self.wallpaperFocusX = wallpaperFocusX
        self.wallpaperFocusY = wallpaperFocusY
        self.blockBehindWindowWithWallpaper = blockBehindWindowWithWallpaper
        self.rememberNavigationHistory = rememberNavigationHistory
        self.navigationHistoryPaths = Array(navigationHistoryPaths.prefix(30))
        self.columnPreviewStageHeight = min(560.0, max(120.0, columnPreviewStageHeight))
        self.enableSoundEffects = enableSoundEffects
        self.customScriptsDirectoryPath = customScriptsDirectoryPath
        self.sidebarVisibleItems = sidebarVisibleItems
        self.pinnedSidebarPaths = pinnedSidebarPaths
        self.pinnedSidebarSections = pinnedSidebarSections
        self.showAllFilenameExtensions = showAllFilenameExtensions
        self.warnBeforeChangingExtension = warnBeforeChangingExtension
        self.renameStyle = renameStyle
        self.autoRenameAfterCreate = autoRenameAfterCreate
        self.warnBeforeEmptyingTrash = warnBeforeEmptyingTrash
        self.defaultSearchScope = defaultSearchScope
        self.migratedDefaultSearchScopeToSmartUnified = migratedDefaultSearchScopeToSmartUnified
        self.inlineSearchScope = inlineSearchScope
        self.autoIndexOnSearch = autoIndexOnSearch
        self.useAsDefaultFileBrowser = useAsDefaultFileBrowser
        self.restoreSystemViewerOnQuit = restoreSystemViewerOnQuit
        self.showPreviewPane = showPreviewPane
        self.hideSystemJunkFiles = hideSystemJunkFiles
        self.ignoredSystemFilenames = ignoredSystemFilenames
        self.defaultSortColumnID = defaultSortColumnID
        self.defaultSortAscending = defaultSortAscending
        self.perDirectorySort = perDirectorySort
        self.autoFillWindowOnLaunch = autoFillWindowOnLaunch
        self.showMenuBarStatusItem = showMenuBarStatusItem
        self.enableGlobalClipboardHotkey = enableGlobalClipboardHotkey
        self.globalClipboardHotkeyPreset = globalClipboardHotkeyPreset
        self.customGlobalClipboardHotkey = customGlobalClipboardHotkey
        self.clipboardMaxEntries = max(20, min(2000, clipboardMaxEntries))
        self.clipboardMaxImageMB = max(0, min(64, clipboardMaxImageMB))
        self.clipboardMonitoringEnabled = clipboardMonitoringEnabled
        self.clipboardIgnoreSensitiveApps = clipboardIgnoreSensitiveApps
        self.clipboardAutoPasteEnabled = clipboardAutoPasteEnabled
        self.clipboardNotchUIEnabled = clipboardNotchUIEnabled
        self.clipboardPreserveRichText = clipboardPreserveRichText
        self.clipboardAutoOCRImages = clipboardAutoOCRImages
        self.clipboardAutoExpireHours = max(0, min(8760, clipboardAutoExpireHours))
        self.clipboardUseKeychainKey = clipboardUseKeychainKey
        self.clipboardCustomBoards = clipboardCustomBoards
        self.enablePerDirectoryWallpapers = enablePerDirectoryWallpapers
        self.autoUseFirstImageWhenUnset = autoUseFirstImageWhenUnset
        self.wallpaperStorageMode = wallpaperStorageMode
        self.directoryWallpaperRules = directoryWallpaperRules
        self.globalWallpaperSlideshowEnabled = globalWallpaperSlideshowEnabled
        self.globalSlideshowFolderPath = globalSlideshowFolderPath
        self.globalSlideshowIntervalSeconds = globalSlideshowIntervalSeconds.isFinite ? min(86400.0, max(2.0, globalSlideshowIntervalSeconds)) : 15.0
        self.globalSlideshowShuffle = globalSlideshowShuffle
        self.globalSlideshowIncludeSubfolders = globalSlideshowIncludeSubfolders
        self.archiveAutoReadMode = archiveAutoReadMode
        self.archivePageTransitionMode = archivePageTransitionMode
        self.archiveAutoScrollSpeed = min(400.0, max(20.0, archiveAutoScrollSpeed))
        self.archiveAutoIntervalSeconds = min(15.0, max(0.5, archiveAutoIntervalSeconds))
        self.archiveAutoPulseStepPercent = min(100.0, max(20.0, archiveAutoPulseStepPercent))
        self.archiveRememberLastPage = archiveRememberLastPage
        self.archiveRightToLeft = archiveRightToLeft
        self.archiveDoubleClickToZoom = archiveDoubleClickToZoom
        self.customCoverIconResolution = min(1024, max(128, customCoverIconResolution))
        self.archiveIconThumbnailCount = min(4, max(1, archiveIconThumbnailCount))
        self.deepPreviewFolderPaths = deepPreviewFolderPaths
        self.hasCompletedIntroTour = hasCompletedIntroTour
        self.enableFeatureDiscoveryTips = enableFeatureDiscoveryTips
        self.seenDiscoveryTipIDs = seenDiscoveryTipIDs
        self.customWorkflowPresets = customWorkflowPresets
        self.favoriteAddonIDs = favoriteAddonIDs
        self.hasCustomizedFavoriteAddons = hasCustomizedFavoriteAddons || !favoriteAddonIDs.isEmpty
        self.addonLauncherExpanded = addonLauncherExpanded
        self.showAddonLauncherInToolbar = showAddonLauncherInToolbar
        self.toolbarInlineAddonsExpanded = toolbarInlineAddonsExpanded
        self.toolbarInlineAddonMaxVisible = max(1, min(12, toolbarInlineAddonMaxVisible))
        self.customAppScanDirectories = customAppScanDirectories
        self.openPDFWithBuiltInStudio = openPDFWithBuiltInStudio
    }

    // 兼容旧版 config.json 缺省字段
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        preset = try c.decodeIfPresent(ThemePreset.self, forKey: .preset) ?? .macOSNative
        let decodedWallpaperPath = try c.decodeIfPresent(String.self, forKey: .wallpaperPath)
        let decodedPerDirWallpapers = try c.decodeIfPresent(Bool.self, forKey: .enablePerDirectoryWallpapers) ?? false
        wallpaperPath = decodedWallpaperPath
        wallpaperEnabled = try c.decodeIfPresent(Bool.self, forKey: .wallpaperEnabled) ?? ((decodedWallpaperPath?.isEmpty == false) || decodedPerDirWallpapers)
        wallpaperOpacity = try c.decodeIfPresent(Double.self, forKey: .wallpaperOpacity) ?? 0.28
        glassOpacity = try c.decodeIfPresent(Double.self, forKey: .glassOpacity) ?? 0.78
        accentHex = try c.decodeIfPresent(String.self, forKey: .accentHex) ?? "#0A84FF"
        rowHeight = try c.decodeIfPresent(Double.self, forKey: .rowHeight) ?? 26
        fontSize = try c.decodeIfPresent(Double.self, forKey: .fontSize) ?? 13
        foldersFirst = try c.decodeIfPresent(Bool.self, forKey: .foldersFirst) ?? true
        showHiddenFiles = try c.decodeIfPresent(Bool.self, forKey: .showHiddenFiles) ?? false
        returnOpensFile = try c.decodeIfPresent(Bool.self, forKey: .returnOpensFile) ?? true
        visibleColumnIDs = try c.decodeIfPresent([String].self, forKey: .visibleColumnIDs) ?? ["name", "size", "kind", "dateModified", "tags", "gitStatus"]
        memorySoftLimitMB = try c.decodeIfPresent(Int.self, forKey: .memorySoftLimitMB) ?? 512
        autoPurgeOnAllWindowsClosed = try c.decodeIfPresent(Bool.self, forKey: .autoPurgeOnAllWindowsClosed) ?? true
        customThumbnailCacheDir = try c.decodeIfPresent(String.self, forKey: .customThumbnailCacheDir)
        customThumbnailCacheFile = try c.decodeIfPresent(String.self, forKey: .customThumbnailCacheFile)
        if let explicitMode = try c.decodeIfPresent(ThumbnailCacheMode.self, forKey: .thumbnailCacheMode) {
            thumbnailCacheMode = explicitMode
        } else if customThumbnailCacheFile != nil || customThumbnailCacheDir != nil {
            thumbnailCacheMode = .customSQLiteFile
        } else {
            thumbnailCacheMode = .hybridSystemThenPrism
        }
        thumbnailQuality = try c.decodeIfPresent(ThumbnailQualityPreset.self, forKey: .thumbnailQuality) ?? .balanced
        thumbnailPreloadMode = try c.decodeIfPresent(ThumbnailPreloadMode.self, forKey: .thumbnailPreloadMode) ?? .preloadAllInDirectory
        previewImages = try c.decodeIfPresent(Bool.self, forKey: .previewImages) ?? true
        previewVideos = try c.decodeIfPresent(Bool.self, forKey: .previewVideos) ?? true
        previewPDFAndDocs = try c.decodeIfPresent(Bool.self, forKey: .previewPDFAndDocs) ?? true
        previewTextAndCode = try c.decodeIfPresent(Bool.self, forKey: .previewTextAndCode) ?? true
        previewArchives = try c.decodeIfPresent(Bool.self, forKey: .previewArchives) ?? true
        enableFFprobeDeepInspector = try c.decodeIfPresent(Bool.self, forKey: .enableFFprobeDeepInspector) ?? true
        enableVisionSemanticIndex = try c.decodeIfPresent(Bool.self, forKey: .enableVisionSemanticIndex) ?? false
        visionIndexedFolders = try c.decodeIfPresent([String].self, forKey: .visionIndexedFolders) ?? []
        everythingIndexedFolders = try c.decodeIfPresent([String].self, forKey: .everythingIndexedFolders) ?? []
        performanceProfile = try c.decodeIfPresent(PerformanceProfile.self, forKey: .performanceProfile) ?? .maxBurst
        enableMetalGPU = try c.decodeIfPresent(Bool.self, forKey: .enableMetalGPU) ?? true
        showSidebar = try c.decodeIfPresent(Bool.self, forKey: .showSidebar) ?? true
        showTopAddressBar = try c.decodeIfPresent(Bool.self, forKey: .showTopAddressBar) ?? true
        showBottomPathBar = try c.decodeIfPresent(Bool.self, forKey: .showBottomPathBar) ?? true
        pathPrivacyMode = try c.decodeIfPresent(PathPrivacyMode.self, forKey: .pathPrivacyMode) ?? .off
        showcasePrivacyMode = try c.decodeIfPresent(Bool.self, forKey: .showcasePrivacyMode) ?? false
        showBottomStatusBar = try c.decodeIfPresent(Bool.self, forKey: .showBottomStatusBar) ?? true
        gridIconSize = try c.decodeIfPresent(Double.self, forKey: .gridIconSize) ?? 118
        listIconSize = try c.decodeIfPresent(Double.self, forKey: .listIconSize) ?? 20
        defaultViewMode = try c.decodeIfPresent(String.self, forKey: .defaultViewMode) ?? "list"
        calculateFolderSizes = try c.decodeIfPresent(Bool.self, forKey: .calculateFolderSizes) ?? true
        syncSidebarTreeWithPane = try c.decodeIfPresent(Bool.self, forKey: .syncSidebarTreeWithPane) ?? true
        autoCollapseSidebarOnGitOpen = try c.decodeIfPresent(Bool.self, forKey: .autoCollapseSidebarOnGitOpen) ?? true
        gitAutoCreateGitignore = try c.decodeIfPresent(Bool.self, forKey: .gitAutoCreateGitignore) ?? true
        gitVisualStyle = try c.decodeIfPresent(GitVisualStyle.self, forKey: .gitVisualStyle) ?? .proGraph
        gitTerminologyMode = try c.decodeIfPresent(GitTerminologyMode.self, forKey: .gitTerminologyMode) ?? .plainChinese
        gitShowHoverExplanations = try c.decodeIfPresent(Bool.self, forKey: .gitShowHoverExplanations) ?? true
        startupBehavior = try c.decodeIfPresent(StartupBehavior.self, forKey: .startupBehavior) ?? .lastSession
        customStartupPath = try c.decodeIfPresent(String.self, forKey: .customStartupPath)
        restoreTabsOnLaunch = try c.decodeIfPresent(Bool.self, forKey: .restoreTabsOnLaunch) ?? true
        lastSessionTabPaths = try c.decodeIfPresent([String].self, forKey: .lastSessionTabPaths) ?? []
        enableSmoothAnimations = try c.decodeIfPresent(Bool.self, forKey: .enableSmoothAnimations) ?? true
        enableTrackpadSwipeNavigation = try c.decodeIfPresent(Bool.self, forKey: .enableTrackpadSwipeNavigation) ?? true
        trackpadSwipeMode = try c.decodeIfPresent(TrackpadSwipeMode.self, forKey: .trackpadSwipeMode) ?? .history
        trackpadSwipeHapticStrength = try c.decodeIfPresent(TrackpadSwipeHapticStrength.self, forKey: .trackpadSwipeHapticStrength) ?? .strong
        videoPreviewCompatibilityMode = try c.decodeIfPresent(VideoPreviewCompatibilityMode.self, forKey: .videoPreviewCompatibilityMode) ?? .askBeforeRemux
        sidebarAutoCollapseOtherBranches = try c.decodeIfPresent(Bool.self, forKey: .sidebarAutoCollapseOtherBranches) ?? false
        sidebarTreeStyle = try c.decodeIfPresent(SidebarTreeStyle.self, forKey: .sidebarTreeStyle) ?? .minimal
        sidebarHorizontalScrollEnabled = try c.decodeIfPresent(Bool.self, forKey: .sidebarHorizontalScrollEnabled) ?? false
        showSplitDividers = try c.decodeIfPresent(Bool.self, forKey: .showSplitDividers) ?? true
        groupByKind = try c.decodeIfPresent(Bool.self, forKey: .groupByKind) ?? false
        gridGroupMode = try c.decodeIfPresent(GridGroupByMode.self, forKey: .gridGroupMode) ?? .kind
        gridGroupCustomColumnID = try c.decodeIfPresent(String.self, forKey: .gridGroupCustomColumnID)
        gridGroupCollapsePreview = try c.decodeIfPresent(Bool.self, forKey: .gridGroupCollapsePreview) ?? true
        gridGroupPreviewLimit = max(2, try c.decodeIfPresent(Int.self, forKey: .gridGroupPreviewLimit) ?? 8)
        separateScreenshotsAndRecordings = try c.decodeIfPresent(Bool.self, forKey: .separateScreenshotsAndRecordings) ?? true
        showFolderThumbnails = try c.decodeIfPresent(Bool.self, forKey: .showFolderThumbnails) ?? true
        gridSubtitleFields = try c.decodeIfPresent([String].self, forKey: .gridSubtitleFields) ?? []
        appLanguage = try c.decodeIfPresent(String.self, forKey: .appLanguage) ?? "system"
        toolbarDisplayMode = try c.decodeIfPresent(String.self, forKey: .toolbarDisplayMode) ?? "iconAndLabel"
        wallpaperFillMode = try c.decodeIfPresent(WallpaperFillMode.self, forKey: .wallpaperFillMode) ?? .aspectFill
        wallpaperZoom = try c.decodeIfPresent(Double.self, forKey: .wallpaperZoom) ?? 1.0
        wallpaperFocusX = try c.decodeIfPresent(Double.self, forKey: .wallpaperFocusX) ?? 0.5
        wallpaperFocusY = try c.decodeIfPresent(Double.self, forKey: .wallpaperFocusY) ?? 0.5
        blockBehindWindowWithWallpaper = try c.decodeIfPresent(Bool.self, forKey: .blockBehindWindowWithWallpaper) ?? true
        rememberNavigationHistory = try c.decodeIfPresent(Bool.self, forKey: .rememberNavigationHistory) ?? true
        navigationHistoryPaths = Array((try c.decodeIfPresent([String].self, forKey: .navigationHistoryPaths) ?? []).prefix(30))
        let rawStageH = try c.decodeIfPresent(Double.self, forKey: .columnPreviewStageHeight) ?? 240.0
        columnPreviewStageHeight = min(560.0, max(120.0, rawStageH))
        enableSoundEffects = try c.decodeIfPresent(Bool.self, forKey: .enableSoundEffects) ?? true
        customScriptsDirectoryPath = try c.decodeIfPresent(String.self, forKey: .customScriptsDirectoryPath)
        sidebarVisibleItems = try c.decodeIfPresent([String].self, forKey: .sidebarVisibleItems) ?? ThemeConfig.defaultSidebarVisibleItems
        pinnedSidebarPaths = try c.decodeIfPresent([String].self, forKey: .pinnedSidebarPaths) ?? []
        pinnedSidebarSections = try c.decodeIfPresent([String].self, forKey: .pinnedSidebarSections) ?? []
        showAllFilenameExtensions = try c.decodeIfPresent(Bool.self, forKey: .showAllFilenameExtensions) ?? true
        warnBeforeChangingExtension = try c.decodeIfPresent(Bool.self, forKey: .warnBeforeChangingExtension) ?? true
        renameStyle = try c.decodeIfPresent(RenameInteractionStyle.self, forKey: .renameStyle) ?? .inline
        autoRenameAfterCreate = try c.decodeIfPresent(Bool.self, forKey: .autoRenameAfterCreate) ?? true
        warnBeforeEmptyingTrash = try c.decodeIfPresent(Bool.self, forKey: .warnBeforeEmptyingTrash) ?? true
        let decodedScope = try c.decodeIfPresent(DefaultSearchScope.self, forKey: .defaultSearchScope) ?? .smartUnified
        let didMigrateScope = try c.decodeIfPresent(Bool.self, forKey: .migratedDefaultSearchScopeToSmartUnified) ?? false
        if !didMigrateScope && decodedScope == .currentFolder {
            defaultSearchScope = .smartUnified
        } else {
            defaultSearchScope = decodedScope
        }
        migratedDefaultSearchScopeToSmartUnified = true
        inlineSearchScope = try c.decodeIfPresent(InlineSearchScope.self, forKey: .inlineSearchScope) ?? .currentFolder
        autoIndexOnSearch = try c.decodeIfPresent(Bool.self, forKey: .autoIndexOnSearch) ?? true
        useAsDefaultFileBrowser = try c.decodeIfPresent(Bool.self, forKey: .useAsDefaultFileBrowser) ?? false
        restoreSystemViewerOnQuit = try c.decodeIfPresent(Bool.self, forKey: .restoreSystemViewerOnQuit) ?? true
        showPreviewPane = try c.decodeIfPresent(Bool.self, forKey: .showPreviewPane) ?? true
        hideSystemJunkFiles = try c.decodeIfPresent(Bool.self, forKey: .hideSystemJunkFiles) ?? true
        ignoredSystemFilenames = try c.decodeIfPresent([String].self, forKey: .ignoredSystemFilenames) ?? ThemeConfig.defaultIgnoredSystemFilenames
        defaultSortColumnID = try c.decodeIfPresent(String.self, forKey: .defaultSortColumnID) ?? "name"
        defaultSortAscending = try c.decodeIfPresent(Bool.self, forKey: .defaultSortAscending) ?? true
        perDirectorySort = try c.decodeIfPresent([String: DirectorySortPreference].self, forKey: .perDirectorySort) ?? [:]
        autoFillWindowOnLaunch = try c.decodeIfPresent(Bool.self, forKey: .autoFillWindowOnLaunch) ?? false
        showMenuBarStatusItem = try c.decodeIfPresent(Bool.self, forKey: .showMenuBarStatusItem) ?? true
        enableGlobalClipboardHotkey = try c.decodeIfPresent(Bool.self, forKey: .enableGlobalClipboardHotkey) ?? true
        globalClipboardHotkeyPreset = try c.decodeIfPresent(GlobalClipboardHotkeyPreset.self, forKey: .globalClipboardHotkeyPreset) ?? .optionShiftV
        customGlobalClipboardHotkey = try c.decodeIfPresent(KeyShortcut.self, forKey: .customGlobalClipboardHotkey)
        clipboardMaxEntries = max(20, min(2000, try c.decodeIfPresent(Int.self, forKey: .clipboardMaxEntries) ?? 200))
        clipboardMaxImageMB = max(0, min(64, try c.decodeIfPresent(Int.self, forKey: .clipboardMaxImageMB) ?? 16))
        clipboardMonitoringEnabled = try c.decodeIfPresent(Bool.self, forKey: .clipboardMonitoringEnabled) ?? true
        clipboardIgnoreSensitiveApps = try c.decodeIfPresent(Bool.self, forKey: .clipboardIgnoreSensitiveApps) ?? true
        clipboardAutoPasteEnabled = try c.decodeIfPresent(Bool.self, forKey: .clipboardAutoPasteEnabled) ?? false
        clipboardNotchUIEnabled = try c.decodeIfPresent(Bool.self, forKey: .clipboardNotchUIEnabled) ?? false
        clipboardPreserveRichText = try c.decodeIfPresent(Bool.self, forKey: .clipboardPreserveRichText) ?? true
        clipboardAutoOCRImages = try c.decodeIfPresent(Bool.self, forKey: .clipboardAutoOCRImages) ?? true
        clipboardAutoExpireHours = max(0, min(8760, try c.decodeIfPresent(Int.self, forKey: .clipboardAutoExpireHours) ?? 0))
        clipboardUseKeychainKey = try c.decodeIfPresent(Bool.self, forKey: .clipboardUseKeychainKey) ?? false
        clipboardCustomBoards = try c.decodeIfPresent([String].self, forKey: .clipboardCustomBoards) ?? []
        enablePerDirectoryWallpapers = try c.decodeIfPresent(Bool.self, forKey: .enablePerDirectoryWallpapers) ?? false
        autoUseFirstImageWhenUnset = try c.decodeIfPresent(Bool.self, forKey: .autoUseFirstImageWhenUnset) ?? false
        wallpaperStorageMode = try c.decodeIfPresent(WallpaperStorageMode.self, forKey: .wallpaperStorageMode) ?? .liveReference
        directoryWallpaperRules = try c.decodeIfPresent([DirectoryWallpaperRule].self, forKey: .directoryWallpaperRules) ?? []
        globalWallpaperSlideshowEnabled = try c.decodeIfPresent(Bool.self, forKey: .globalWallpaperSlideshowEnabled) ?? false
        globalSlideshowFolderPath = try c.decodeIfPresent(String.self, forKey: .globalSlideshowFolderPath)
        let rawSlideshowInterval = try c.decodeIfPresent(Double.self, forKey: .globalSlideshowIntervalSeconds) ?? 15.0
        globalSlideshowIntervalSeconds = rawSlideshowInterval.isFinite ? min(86400.0, max(2.0, rawSlideshowInterval)) : 15.0
        globalSlideshowShuffle = try c.decodeIfPresent(Bool.self, forKey: .globalSlideshowShuffle) ?? true
        globalSlideshowIncludeSubfolders = try c.decodeIfPresent(Bool.self, forKey: .globalSlideshowIncludeSubfolders) ?? false
        archiveAutoReadMode = try c.decodeIfPresent(ArchiveAutoReadMode.self, forKey: .archiveAutoReadMode) ?? .pulseStep
        archivePageTransitionMode = try c.decodeIfPresent(ArchivePageTransitionMode.self, forKey: .archivePageTransitionMode) ?? .instant
        archiveAutoScrollSpeed = min(400.0, max(20.0, try c.decodeIfPresent(Double.self, forKey: .archiveAutoScrollSpeed) ?? 90.0))
        archiveAutoIntervalSeconds = min(15.0, max(0.5, try c.decodeIfPresent(Double.self, forKey: .archiveAutoIntervalSeconds) ?? 3.0))
        archiveAutoPulseStepPercent = min(100.0, max(20.0, try c.decodeIfPresent(Double.self, forKey: .archiveAutoPulseStepPercent) ?? 60.0))
        archiveRememberLastPage = try c.decodeIfPresent(Bool.self, forKey: .archiveRememberLastPage) ?? true
        archiveRightToLeft = try c.decodeIfPresent(Bool.self, forKey: .archiveRightToLeft) ?? false
        archiveDoubleClickToZoom = try c.decodeIfPresent(Bool.self, forKey: .archiveDoubleClickToZoom) ?? true
        customCoverIconResolution = min(1024, max(128, try c.decodeIfPresent(Int.self, forKey: .customCoverIconResolution) ?? 512))
        archiveIconThumbnailCount = min(4, max(1, try c.decodeIfPresent(Int.self, forKey: .archiveIconThumbnailCount) ?? 1))
        deepPreviewFolderPaths = try c.decodeIfPresent([String].self, forKey: .deepPreviewFolderPaths) ?? []
        hasCompletedIntroTour = try c.decodeIfPresent(Bool.self, forKey: .hasCompletedIntroTour) ?? false
        enableFeatureDiscoveryTips = try c.decodeIfPresent(Bool.self, forKey: .enableFeatureDiscoveryTips) ?? true
        seenDiscoveryTipIDs = try c.decodeIfPresent([String].self, forKey: .seenDiscoveryTipIDs) ?? []
        customWorkflowPresets = try c.decodeIfPresent([String: WorkflowPresetProfile].self, forKey: .customWorkflowPresets) ?? [:]
        let decodedFavoriteAddons = try c.decodeIfPresent([String].self, forKey: .favoriteAddonIDs) ?? []
        favoriteAddonIDs = decodedFavoriteAddons
        hasCustomizedFavoriteAddons = try c.decodeIfPresent(Bool.self, forKey: .hasCustomizedFavoriteAddons) ?? !decodedFavoriteAddons.isEmpty
        addonLauncherExpanded = try c.decodeIfPresent(Bool.self, forKey: .addonLauncherExpanded) ?? true
        showAddonLauncherInToolbar = try c.decodeIfPresent(Bool.self, forKey: .showAddonLauncherInToolbar) ?? true
        toolbarInlineAddonsExpanded = try c.decodeIfPresent(Bool.self, forKey: .toolbarInlineAddonsExpanded) ?? false
        toolbarInlineAddonMaxVisible = max(1, min(12, try c.decodeIfPresent(Int.self, forKey: .toolbarInlineAddonMaxVisible) ?? 3))
        customAppScanDirectories = try c.decodeIfPresent([String].self, forKey: .customAppScanDirectories) ?? []
        openPDFWithBuiltInStudio = try c.decodeIfPresent(Bool.self, forKey: .openPDFWithBuiltInStudio) ?? false
    }

    /// 判断指定目录是否启用了深度预览缩略图（根目录无图时递归子目录查找封面）
    public func hasDeepPreview(for directoryPath: String) -> Bool {
        let key = (directoryPath as NSString).standardizingPath
        return deepPreviewFolderPaths.contains { ($0 as NSString).standardizingPath == key }
    }

    /// 切换指定目录的深度预览缩略图开关，返回切换后的状态
    @discardableResult
    public mutating func toggleDeepPreview(for directoryPath: String, persist: Bool = true) -> Bool {
        let key = (directoryPath as NSString).standardizingPath
        if let idx = deepPreviewFolderPaths.firstIndex(where: { ($0 as NSString).standardizingPath == key }) {
            deepPreviewFolderPaths.remove(at: idx)
            if persist { save() }
            return false
        } else {
            deepPreviewFolderPaths.append(key)
            if persist { save() }
            return true
        }
    }

    /// 新增或更新指定目录的独立壁纸规则（若处于容器缓存模式且为固定图片，自动将原图去重缓存至软件容器）
    public mutating func upsertDirectoryWallpaperRule(_ rule: DirectoryWallpaperRule, persist: Bool = true) {
        var normalized = rule
        normalized.directoryPath = (rule.directoryPath as NSString).standardizingPath
        normalized.updatedAt = Date()
        if wallpaperStorageMode == .managedContainer,
           normalized.mode == .fixedImage,
           let imgPath = normalized.imagePath, !imgPath.isEmpty,
           normalized.cachedContainerFilename == nil {
            normalized.cachedContainerFilename = DirectoryWallpaperService.shared.cacheImageToContainer(from: URL(fileURLWithPath: imgPath))
        }
        directoryWallpaperRules.removeAll { ($0.directoryPath as NSString).standardizingPath == normalized.directoryPath }
        directoryWallpaperRules.append(normalized)
        directoryWallpaperRules.sort { $0.directoryPath.localizedStandardCompare($1.directoryPath) == .orderedAscending }
        if persist { save() }
    }

    /// 移除指定目录的独立壁纸规则
    public mutating func removeDirectoryWallpaperRule(for directoryPath: String, persist: Bool = true) {
        let key = (directoryPath as NSString).standardizingPath
        directoryWallpaperRules.removeAll { ($0.directoryPath as NSString).standardizingPath == key }
        if persist { save() }
    }

    /// 一键清空所有目录独立壁纸规则
    public mutating func clearAllDirectoryWallpaperRules(persist: Bool = true) {
        directoryWallpaperRules.removeAll()
        if persist { save() }
    }

    /// 判断某文件名是否命中系统垃圾文件屏蔽清单（独立于隐藏文件开关，绝不误伤 .gitignore 等正常隐藏文件）
    public func shouldIgnoreSystemJunk(filename: String) -> Bool {
        guard hideSystemJunkFiles else { return false }
        let lower = filename.lowercased()
        return ignoredSystemFilenames.contains { $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == lower }
    }

    /// 获取指定目录的生效排序偏好（优先目录独立记忆，否则回落全局默认排序）
    public func effectiveSort(for directoryPath: String) -> DirectorySortPreference {
        let key = (directoryPath as NSString).standardizingPath
        if let saved = perDirectorySort[key] { return saved }
        return DirectorySortPreference(columnID: defaultSortColumnID, ascending: defaultSortAscending)
    }

    /// 保存指定目录的独立排序偏好（自动限制上限 300 条防膨胀）
    public mutating func setSortPreference(_ pref: DirectorySortPreference, for directoryPath: String, persist: Bool = true) {
        let key = (directoryPath as NSString).standardizingPath
        guard !key.isEmpty else { return }
        perDirectorySort[key] = pref
        if perDirectorySort.count > 300, let firstKey = perDirectorySort.keys.first(where: { $0 != key }) {
            perDirectorySort.removeValue(forKey: firstKey)
        }
        if persist { save() }
    }

    /// 记录一条历史前往路径（仅在开启 rememberNavigationHistory 时写入，去重并保留最近 30 条）
    public mutating func recordNavigationPath(_ path: String, persist: Bool = true) {
        guard rememberNavigationHistory else { return }
        let normalized = (path as NSString).standardizingPath
        guard !normalized.isEmpty else { return }
        navigationHistoryPaths.removeAll { $0 == normalized }
        navigationHistoryPaths.insert(normalized, at: 0)
        if navigationHistoryPaths.count > 30 {
            navigationHistoryPaths = Array(navigationHistoryPaths.prefix(30))
        }
        if persist { save() }
    }

    /// 一键清空所有已记忆的历史前往路径
    public mutating func clearNavigationHistory(persist: Bool = true) {
        navigationHistoryPaths.removeAll()
        if persist { save() }
    }

    public var palette: ThemePalette {
        switch preset {
        case .endfieldCyber:
            return ThemePalette(topHex: "#1E2228", bottomHex: "#14171C", sidebarHex: "#171A20", accentHex: "#F5C400", tintAlpha: 0.72, isDark: true, isNativeSystem: false)
        case .animeGlass:
            return ThemePalette(topHex: "#2A1F36", bottomHex: "#1A1426", sidebarHex: "#221830", accentHex: "#FF7EB6", tintAlpha: 0.44, isDark: true, isNativeSystem: false)
        case .macOSNative:
            return ThemePalette(topHex: "#F6F6F6", bottomHex: "#FFFFFF", sidebarHex: "#ECECEC", accentHex: "#007AFF", tintAlpha: 0.0, isDark: false, isNativeSystem: true, followsSystemAppearance: true)
        case .prismAurora:
            return ThemePalette(topHex: "#0C3B4A", bottomHex: "#25184D", sidebarHex: "#0F2A3E", accentHex: "#38BDF8", tintAlpha: 0.74, isDark: true, isNativeSystem: false)
        case .catppuccinMocha:
            return ThemePalette(topHex: "#34243D", bottomHex: "#1F1729", sidebarHex: "#291D33", accentHex: "#CBA6F7", tintAlpha: 0.78, isDark: true, isNativeSystem: false)
        case .tokyoNight:
            return ThemePalette(topHex: "#101E44", bottomHex: "#1C123B", sidebarHex: "#121A38", accentHex: "#7AA2F7", tintAlpha: 0.78, isDark: true, isNativeSystem: false)
        case .nordFrost:
            return ThemePalette(topHex: "#D6ECFC", bottomHex: "#B8DCF8", sidebarHex: "#C7E4FA", accentHex: "#0284C7", tintAlpha: 0.74, isDark: false, isNativeSystem: false)
        case .pureLight:
            return ThemePalette(topHex: "#FFFFFF", bottomHex: "#F1F3F7", sidebarHex: "#F5F6FA", accentHex: "#2563EB", tintAlpha: 0.86, isDark: false, isNativeSystem: false)
        case .obsidianDark:
            return ThemePalette(topHex: "#08090C", bottomHex: "#020204", sidebarHex: "#050608", accentHex: "#E5E7EB", tintAlpha: 0.92, isDark: true, isNativeSystem: false)
        }
    }

    public var tintNSColor: NSColor {
        palette.topColor
    }

    public var prefersDarkAppearance: Bool {
        palette.isDark
    }

    /// Prism 全局统一版本号常量（About 页、诊断信息与打包脚本单一事实来源）
    /// 当前生效的全局剪贴板快捷键（自定义模式下读取 customGlobalClipboardHotkey，其余读取预设）
    public var resolvedGlobalClipboardShortcut: KeyShortcut? {
        guard enableGlobalClipboardHotkey else { return nil }
        switch globalClipboardHotkeyPreset {
        case .custom:
            return customGlobalClipboardHotkey
        default:
            return globalClipboardHotkeyPreset.presetShortcut
        }
    }

    /// 用于菜单栏与提示文案展示的当前有效全局/应用内剪贴板热键标签
    public var activeGlobalClipboardHotkeyLabel: String {
        if let active = resolvedGlobalClipboardShortcut {
            return active.displayString
        }
        return "⇧⌘V"
    }

    public static let appVersion = "0.9.0"

    /// 获取指定场景预设当前生效的配置（若用户右键自定义过则返回自定义版，否则返回出厂默认）
    public func effectiveProfile(for workflow: QuickWorkflowPreset) -> WorkflowPresetProfile {
        customWorkflowPresets[workflow.rawValue] ?? workflow.factoryProfile
    }

    /// 判断指定场景预设是否被用户右键自定义修改过
    public func isWorkflowPresetCustomized(_ workflow: QuickWorkflowPreset) -> Bool {
        guard let custom = customWorkflowPresets[workflow.rawValue] else { return false }
        return custom != workflow.factoryProfile
    }

    /// 保存某个场景预设的自定义配置（若与出厂值完全一致则自动清理自定义标记）
    public mutating func saveCustomWorkflowPreset(_ profile: WorkflowPresetProfile, for workflow: QuickWorkflowPreset) {
        if profile == workflow.factoryProfile {
            customWorkflowPresets.removeValue(forKey: workflow.rawValue)
        } else {
            customWorkflowPresets[workflow.rawValue] = profile
        }
    }

    /// 将指定场景预设单独恢复为出厂默认配置
    public mutating func resetWorkflowPresetToFactory(_ workflow: QuickWorkflowPreset) {
        customWorkflowPresets.removeValue(forKey: workflow.rawValue)
    }

    /// 覆盖式应用快速上手场景预设（按当前有效配置全量覆盖预设关联项）
    public mutating func applyQuickWorkflowPreset(_ workflow: QuickWorkflowPreset) {
        let p = effectiveProfile(for: workflow)
        preset = p.preset
        wallpaperEnabled = p.wallpaperEnabled
        enablePerDirectoryWallpapers = p.enablePerDirectoryWallpapers
        blockBehindWindowWithWallpaper = p.blockBehindWindowWithWallpaper
        wallpaperOpacity = p.wallpaperOpacity
        glassOpacity = p.glassOpacity
        defaultViewMode = p.defaultViewMode
        gridIconSize = p.gridIconSize
        foldersFirst = p.foldersFirst
        showHiddenFiles = p.showHiddenFiles
        showAllFilenameExtensions = p.showAllFilenameExtensions
        returnOpensFile = p.returnOpensFile
        showPreviewPane = p.showPreviewPane
        enableSmoothAnimations = p.enableSmoothAnimations
        enableTrackpadSwipeNavigation = p.enableTrackpadSwipeNavigation
        trackpadSwipeHapticStrength = p.trackpadSwipeHapticStrength
        enableSoundEffects = p.enableSoundEffects
        groupByKind = p.groupByKind
        gridGroupCollapsePreview = p.gridGroupCollapsePreview
        showFolderThumbnails = p.showFolderThumbnails
        calculateFolderSizes = p.calculateFolderSizes
        enableFFprobeDeepInspector = p.enableFFprobeDeepInspector
        gitAutoCreateGitignore = p.gitAutoCreateGitignore
        autoCollapseSidebarOnGitOpen = p.autoCollapseSidebarOnGitOpen
        showSidebar = p.showSidebar
        showBottomPathBar = p.showBottomPathBar
        showBottomStatusBar = p.showBottomStatusBar
    }

    /// 检测当前配置是否与某一场景预设完全一致；任意一项冲突即返回 nil（自定义模式）
    public var activeQuickWorkflowPreset: QuickWorkflowPreset? {
        for candidate in QuickWorkflowPreset.allCases {
            var expected = self
            expected.applyQuickWorkflowPreset(candidate)
            if expected == self {
                return candidate
            }
        }
        return nil
    }

    public var accentNSColor: NSColor {
        let trimmed = accentHex.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty, let custom = NSColor(hex: trimmed) {
            return custom
        }
        return palette.accentColor
    }

    /// 独立于 Prism.app 之外的持久化本地数据容器目录（应用升级替换不会丢失任何偏好或数据）
    public static var dataContainerDirectoryURL: URL {
        let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
        let dir = appSupport.appendingPathComponent("Prism", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private static let configLock = NSRecursiveLock()
    private static var _configFileURLOverride: URL?

    /// 仅供自动化测试在隔离临时路径验证原子配置读写，避免触碰用户真实 config.json
    public static func setConfigFileURLOverrideForTesting(_ url: URL?) {
        configLock.lock()
        _configFileURLOverride = url
        configLock.unlock()
    }

    public static var configFileURL: URL {
        _configFileURLOverride ?? dataContainerDirectoryURL.appendingPathComponent("config.json")
    }

    private static func loadUnlocked() -> ThemeConfig {
        let url = configFileURL
        guard let data = try? Data(contentsOf: url) else {
            return ThemeConfig()
        }
        guard let decoded = try? JSONDecoder().decode(ThemeConfig.self, from: data) else {
            // Preserve corrupt config.json as .bak before falling back to defaults
            let bakURL = url.appendingPathExtension("bak")
            if !FileManager.default.fileExists(atPath: bakURL.path) {
                try? PrismAtomicFileWriter.write0600(data, to: bakURL)
            }
            return ThemeConfig()
        }
        return decoded
    }

    private func saveUnlocked() {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        if let data = try? encoder.encode(self) {
            try? PrismAtomicFileWriter.write0600(data, to: Self.configFileURL)
        }
    }

    public static func load() -> ThemeConfig {
        configLock.lock()
        defer { configLock.unlock() }
        return loadUnlocked()
    }

    public func save() {
        Self.configLock.lock()
        defer { Self.configLock.unlock() }
        saveUnlocked()
    }

    /// 线程安全的原子读改写配置并广播全局同步通知，避免多窗口/阅读器持有旧快照互相覆盖（如 archiveRememberLastPage / archiveRightToLeft 被重置）
    @discardableResult
    public static func update(postNotification: Bool = true, _ mutate: (inout ThemeConfig) -> Void) -> ThemeConfig {
        return updateIfChanged(postNotification: postNotification) { cfg in
            mutate(&cfg)
            return true
        }
    }

    /// 仅在回调返回 `true` 时原子落盘（0o600 + O_NOFOLLOW）并可选广播通知，供 `FileLifecycleCoordinator` 等后台路径迁移安全复用
    @discardableResult
    public static func updateIfChanged(postNotification: Bool = true, _ mutate: (inout ThemeConfig) -> Bool) -> ThemeConfig {
        configLock.lock()
        var latest = loadUnlocked()
        let didChange = mutate(&latest)
        if didChange {
            latest.saveUnlocked()
        }
        configLock.unlock()
        if didChange && postNotification {
            if Thread.isMainThread {
                NotificationCenter.default.post(name: didChangeNotification, object: latest)
            } else {
                let snapshot = latest
                DispatchQueue.main.async {
                    NotificationCenter.default.post(name: didChangeNotification, object: snapshot)
                }
            }
        }
        return latest
    }

    /// 解析应用启动时的初始标签页目录列表
    public func resolvedStartupURLs() -> [URL] {
        let fm = FileManager.default
        let home = fm.homeDirectoryForCurrentUser

        switch startupBehavior {
        case .homeDirectory:
            return [home]
        case .customDirectory:
            if let custom = customStartupPath, !custom.isEmpty {
                var isDir: ObjCBool = false
                if fm.fileExists(atPath: custom, isDirectory: &isDir), isDir.boolValue {
                    return [URL(fileURLWithPath: custom, isDirectory: true)]
                }
            }
            return [home]
        case .lastSession:
            if restoreTabsOnLaunch {
                let valid = lastSessionTabPaths.compactMap { path -> URL? in
                    var isDir: ObjCBool = false
                    guard fm.fileExists(atPath: path, isDirectory: &isDir), isDir.boolValue else { return nil }
                    return URL(fileURLWithPath: path, isDirectory: true)
                }
                if !valid.isEmpty { return valid }
            } else if let first = lastSessionTabPaths.first {
                var isDir: ObjCBool = false
                if fm.fileExists(atPath: first, isDirectory: &isDir), isDir.boolValue {
                    return [URL(fileURLWithPath: first, isDirectory: true)]
                }
            }
            return [home]
        }
    }
}

public extension NSColor {
    convenience init?(hex: String) {
        let cleaned = hex.trimmingCharacters(in: CharacterSet.alphanumerics.inverted)
        guard cleaned.count == 6, let intVal = UInt64(cleaned, radix: 16) else { return nil }
        let r = CGFloat((intVal >> 16) & 0xFF) / 255.0
        let g = CGFloat((intVal >> 8) & 0xFF) / 255.0
        let b = CGFloat(intVal & 0xFF) / 255.0
        self.init(srgbRed: r, green: g, blue: b, alpha: 1.0)
    }

    var hexString: String {
        guard let rgb = usingColorSpace(.sRGB) else { return "#808080" }
        let r = Int(round(rgb.redComponent * 255))
        let g = Int(round(rgb.greenComponent * 255))
        let b = Int(round(rgb.blueComponent * 255))
        return String(format: "#%02X%02X%02X", max(0, min(255, r)), max(0, min(255, g)), max(0, min(255, b)))
    }
}

/// 统一设置偏好导出/导入 JSON 包（打包 ThemeConfig、快捷键映射、自定义颜色标签与右键菜单 Mod 配置，兼容旧版导入）
public struct PrismSettingsBundle: Codable, Sendable {
    public var schemaVersion: Int
    public var exportedAt: Date
    public var theme: ThemeConfig
    public var keybindings: KeybindingConfig
    public var customTags: [CustomColorTag]
    public var contextMenu: ContextMenuConfig?

    public init(
        schemaVersion: Int = 2,
        exportedAt: Date = Date(),
        theme: ThemeConfig,
        keybindings: KeybindingConfig,
        customTags: [CustomColorTag],
        contextMenu: ContextMenuConfig? = nil
    ) {
        self.schemaVersion = schemaVersion
        self.exportedAt = exportedAt
        self.theme = theme
        self.keybindings = keybindings
        self.customTags = customTags
        self.contextMenu = contextMenu
    }

    public static func exportCurrent(theme: ThemeConfig, keybindings: KeybindingConfig, to url: URL) throws {
        let bundle = PrismSettingsBundle(
            theme: theme,
            keybindings: keybindings,
            customTags: CustomTagStore.shared.customTags(),
            contextMenu: ContextMenuConfig.load()
        )
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        let data = try encoder.encode(bundle)
        try PrismAtomicFileWriter.write0600(data, to: url)
    }

    /// 导入外部配置包时强制关闭高危安全开关并净化本地路径字段，防止静默接管或注入外部脚本/缓存路径
    public static func sanitizedForImport(_ bundle: PrismSettingsBundle) -> PrismSettingsBundle {
        var safeBundle = bundle
        safeBundle.theme.clipboardAutoPasteEnabled = false
        safeBundle.theme.useAsDefaultFileBrowser = false
        // Reject custom directory/file paths containing traversal or control chars
        if let dir = safeBundle.theme.customThumbnailCacheDir,
           (dir.contains("\0") || !dir.hasPrefix("/") || dir.split(separator: "/").contains("..")) {
            safeBundle.theme.customThumbnailCacheDir = nil
        }
        if let file = safeBundle.theme.customThumbnailCacheFile,
           (file.contains("\0") || !file.hasPrefix("/") || file.split(separator: "/").contains("..")) {
            safeBundle.theme.customThumbnailCacheFile = nil
        }
        if let scriptsDir = safeBundle.theme.customScriptsDirectoryPath,
           (scriptsDir.contains("\0") || !scriptsDir.hasPrefix("/") || scriptsDir.split(separator: "/").contains("..")) {
            safeBundle.theme.customScriptsDirectoryPath = nil
        }
        safeBundle.theme.customAppScanDirectories = safeBundle.theme.customAppScanDirectories.filter { dir in
            !dir.contains("\0") && dir.hasPrefix("/") && !dir.split(separator: "/").contains("..")
        }
        safeBundle.theme.directoryWallpaperRules = safeBundle.theme.directoryWallpaperRules.filter { rule in
            !rule.directoryPath.contains("\0") && rule.directoryPath.hasPrefix("/")
        }.map { rule in
            var cleaned = rule
            if let cached = cleaned.cachedContainerFilename,
               (cached.contains("/") || cached.contains("\\") || cached.contains("\0") || cached == "." || cached == "..") {
                cleaned.cachedContainerFilename = nil
            }
            return cleaned
        }
        safeBundle.keybindings.bindings = safeBundle.keybindings.bindings.filter { _, sc in
            !KeybindingConfig.isReservedSystemShortcut(sc)
        }
        return safeBundle
    }

    public static func importBundle(from url: URL) throws -> PrismSettingsBundle {
        let data = try Data(contentsOf: url)
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let bundle = try decoder.decode(PrismSettingsBundle.self, from: data)
        let safeBundle = sanitizedForImport(bundle)
        safeBundle.theme.save()
        safeBundle.keybindings.save()
        for tag in safeBundle.customTags {
            _ = CustomTagStore.shared.addCustomTag(name: tag.name, r: tag.r, g: tag.g, b: tag.b)
        }
        if let cm = safeBundle.contextMenu {
            cm.reconciledWithDefaults().save()
        }
        return safeBundle
    }
}
