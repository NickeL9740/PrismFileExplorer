import Foundation

/// 右键菜单分组（一级直出或归入二/三级子菜单，支持用户自由拖拽/移动归属）
public enum ContextMenuGroup: String, CaseIterable, Codable, Sendable {
    case root = "root"
    case personalize = "personalize"
    case share = "share"
    case organize = "organize"
    case tags = "tags"
    case advanced = "advanced"

    public var displayName: String {
        switch self {
        case .root: return L("一级主菜单", "Top-Level Menu")
        case .personalize: return L("个性化 (子菜单)", "Personalize (Submenu)")
        case .share: return L("共享与传输 (子菜单)", "Share & Transfer (Submenu)")
        case .organize: return L("编辑与整理 (子菜单)", "Edit & Organize (Submenu)")
        case .tags: return L("标签、评分与清理 (子菜单)", "Tags, Rating & Cleanup (Submenu)")
        case .advanced: return L("高级工具与脚本 (子菜单)", "Advanced Tools & Scripts (Submenu)")
        }
    }
}

public enum ContextMenuEntryKind: String, Codable, Sendable {
    case item
    case separator
}

/// 单条右键菜单配置项（JSON 驱动的模块化右键菜单 架构的核心单元）
public struct ContextMenuEntry: Codable, Equatable, Identifiable, Sendable {
    public var id: String
    public var kind: ContextMenuEntryKind
    public var group: ContextMenuGroup
    public var isVisible: Bool
    public var titleOverride: String?

    public init(
        id: String,
        kind: ContextMenuEntryKind = .item,
        group: ContextMenuGroup = .root,
        isVisible: Bool = true,
        titleOverride: String? = nil
    ) {
        self.id = id
        self.kind = kind
        self.group = group
        self.isVisible = isVisible
        self.titleOverride = titleOverride
    }

    public static func separator(id: String = "sep_\(UUID().uuidString.prefix(8))", group: ContextMenuGroup = .root) -> ContextMenuEntry {
        ContextMenuEntry(id: id, kind: .separator, group: group, isVisible: true, titleOverride: nil)
    }
}

/// JSON 驱动的可编辑、可分享右键菜单配置
public struct ContextMenuConfig: Codable, Equatable, Sendable {
    public static let didChangeNotification = Notification.Name("com.nickel9740.prism.contextMenuConfigDidChange")

    public var schemaVersion: Int
    public var entries: [ContextMenuEntry]

    public init(schemaVersion: Int = 1, entries: [ContextMenuEntry] = ContextMenuConfig.defaultEntries()) {
        self.schemaVersion = schemaVersion
        self.entries = entries
    }

    /// 动作 ID 的标准默认名称（随当前语言动态切换中/英文）
    public static var actionDisplayNames: [String: String] {
        [
            "newFolderWithSelection": L("用所选项目新建文件夹", "New Folder with Selection"),
            "compareMergeFolders": L("对比并合并这两个文件夹…", "Compare & Merge Two Folders…"),
            "mergeSelectedFolders": L("合并所选目录…", "Merge Selected Folders…"),
            "revealInEnclosingFolder": L("在原目录中定位显示", "Show in Enclosing Folder"),
            "open": L("打开 / 进入", "Open"),
            "openWith": L("打开方式", "Open With"),
            "openInNewTab": L("在新标签页中打开", "Open in New Tab"),
            "openArchiveReader": L("在压缩包阅读器中直接浏览", "Browse Inside Archive"),
            "quickLook": L("空格快速预览", "Quick Look"),
            "inspector": L("详细属性 (⌘I)", "Get Info (⌘I)"),
            "addToFavorites": L("添加到侧边栏常用收藏", "Add to Sidebar Favorites"),
            "wallpaperSubmenu": L("壁纸设置 (软件壁纸 / 桌面壁纸)", "Wallpaper (App / Desktop)"),
            "shareNative": L("共享… (AirDrop / 系统扩展)", "Share… (AirDrop / Extensions)"),
            "shareAirDrop": L("通过 AirDrop 隔空投送", "Send via AirDrop"),
            "shareLocalSend": L("通过 LocalSend 局域网分享", "Share via LocalSend"),
            "quickActions": L("快速操作与系统服务", "Quick Actions & Services"),
            "appServices": L("第三方应用服务（自动适配）", "Third-Party App Services"),
            "duplicate": L("复制副本 (⌘D)", "Duplicate (⌘D)"),
            "compressZip": L("压缩为 ZIP", "Compress to ZIP"),
            "extractArchive": L("解压压缩包", "Extract Archive"),
            "colorTags": L("颜色标签", "Color Tags"),
            "starRating": L("星级评分", "Star Rating"),
            "scheduledCleanup": L("标记待清理 / 定时删除", "Mark for Scheduled Cleanup"),
            "cut": L("剪切 (⌘X)", "Cut (⌘X)"),
            "copy": L("复制 (⌘C)", "Copy (⌘C)"),
            "paste": L("粘贴到此目录 (⌘V)", "Paste Item (⌘V)"),
            "movePaste": L("将项目移动到此处 (⌥⌘V)", "Move Item Here (⌥⌘V)"),
            "copyPath": L("复制完整路径 (POSIX)", "Copy Full Path (POSIX)"),
            "createAlias": L("制作替身 / 快捷方式", "Make Alias"),
            "sortSubmenu": L("排序方式", "Sort By"),
            "groupSubmenu": L("分组方式", "Group By"),
            "newFolder": L("新建文件夹 (F7)", "New Folder (F7)"),
            "newFile": L("新建文件", "New File"),
            "rename": L("重命名 (F2)", "Rename (F2)"),
            "batchRename": L("批量重命名…", "Batch Rename…"),
            "addToDropShelf": L("加入悬浮暂存架", "Add to Drop Shelf"),
            "advancedTools": L("高级文件工具", "Advanced File Tools"),
            "compareFiles": L("对比所选两个文件…", "Compare Two Files…"),
            "sha256": L("计算 SHA-256 哈希校验值", "Compute SHA-256 Checksum"),
            "cleanExtract": L("干净解压压缩包", "Clean Extract Archive"),
            "ffmpeg": L("FFmpeg 快捷媒体处理", "FFmpeg Quick Media Tools"),
            "plugins": L("运行插件动作", "Run Addon Actions"),
            "customScripts": L("个人快捷脚本 (bin)", "Custom Scripts (bin)"),
            "openInTerminal": L("在系统终端中打开", "Open in Terminal"),
            "revealInSystem": L("在系统默认浏览器中显示", "Reveal in System File Browser"),
            "moveToTrash": L("移至废纸篓 (F8)", "Move to Trash (F8)"),
            "permanentDelete": L("立即永久删除… (⌥⌘⌫)", "Delete Immediately… (⌥⌘⌫)")
        ]
    }

    public static func displayName(for entry: ContextMenuEntry) -> String {
        if entry.kind == .separator { return L("──────── 分隔线 ────────", "──────── Separator ────────") }
        if let custom = entry.titleOverride, !custom.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return custom
        }
        return actionDisplayNames[entry.id] ?? entry.id
    }

    /// 默认精简布局：高频操作置顶，其余功能归入二级子菜单
    public static func defaultEntries() -> [ContextMenuEntry] {
        [
            ContextMenuEntry(id: "newFolderWithSelection", group: .root),
            ContextMenuEntry(id: "compareMergeFolders", group: .root),
            ContextMenuEntry(id: "mergeSelectedFolders", group: .root),
            ContextMenuEntry(id: "revealInEnclosingFolder", group: .root),
            ContextMenuEntry(id: "open", group: .root),
            ContextMenuEntry(id: "openWith", group: .root),
            ContextMenuEntry(id: "openInNewTab", group: .root),
            ContextMenuEntry(id: "openArchiveReader", group: .root),
            ContextMenuEntry(id: "quickLook", group: .root),
            ContextMenuEntry(id: "inspector", group: .root),
            ContextMenuEntry(id: "addToFavorites", group: .root),
            .separator(id: "sep_primary", group: .root),

            ContextMenuEntry(id: "cut", group: .root),
            ContextMenuEntry(id: "copy", group: .root),
            ContextMenuEntry(id: "paste", group: .root),
            ContextMenuEntry(id: "movePaste", group: .root),
            ContextMenuEntry(id: "copyPath", group: .root),
            ContextMenuEntry(id: "duplicate", group: .root),
            ContextMenuEntry(id: "rename", group: .root),
            ContextMenuEntry(id: "batchRename", group: .root),
            .separator(id: "sep_edit", group: .root),

            ContextMenuEntry(id: "newFolder", group: .root),
            ContextMenuEntry(id: "newFile", group: .root),
            ContextMenuEntry(id: "compressZip", group: .root),
            ContextMenuEntry(id: "extractArchive", group: .root),
            ContextMenuEntry(id: "sortSubmenu", group: .root),
            ContextMenuEntry(id: "groupSubmenu", group: .root),
            .separator(id: "sep_submenus", group: .root),

            // 个性化子菜单（含二级/三级「壁纸设置」）
            ContextMenuEntry(id: "wallpaperSubmenu", group: .personalize),
            // 标签与评分（归入 tags 子菜单，或用户可一键提回一级）
            ContextMenuEntry(id: "colorTags", group: .tags),
            ContextMenuEntry(id: "starRating", group: .tags),
            ContextMenuEntry(id: "scheduledCleanup", group: .tags),
            // 共享与传输子菜单
            ContextMenuEntry(id: "shareNative", group: .share),
            ContextMenuEntry(id: "shareAirDrop", group: .share),
            ContextMenuEntry(id: "shareLocalSend", group: .share),
            ContextMenuEntry(id: "quickActions", group: .share),
            // 编辑与整理子菜单
            ContextMenuEntry(id: "createAlias", group: .organize),
            ContextMenuEntry(id: "addToDropShelf", group: .organize),
            // 高级工具与脚本子菜单
            ContextMenuEntry(id: "advancedTools", group: .advanced),
            ContextMenuEntry(id: "compareFiles", group: .advanced),
            ContextMenuEntry(id: "sha256", group: .advanced),
            ContextMenuEntry(id: "cleanExtract", group: .advanced),
            ContextMenuEntry(id: "ffmpeg", group: .advanced),
            ContextMenuEntry(id: "plugins", group: .advanced),
            ContextMenuEntry(id: "customScripts", group: .advanced),
            ContextMenuEntry(id: "openInTerminal", group: .advanced),
            ContextMenuEntry(id: "revealInSystem", group: .advanced),

            .separator(id: "sep_app_services", group: .root),
            ContextMenuEntry(id: "appServices", group: .root),

            .separator(id: "sep_danger", group: .root),
            ContextMenuEntry(id: "moveToTrash", group: .root),
            ContextMenuEntry(id: "permanentDelete", group: .root)
        ]
    }

    /// 自动补齐未来新版本新增的默认动作，同时完全保留用户的排序、分组与显隐自定义
    public func reconciledWithDefaults() -> ContextMenuConfig {
        var copy = self
        let existingIDs = Set(copy.entries.filter { $0.kind == .item }.map(\.id))
        let tailIDs: Set<String> = ["moveToTrash", "permanentDelete"]
        for def in Self.defaultEntries() where def.kind == .item && !existingIDs.contains(def.id) {
            if def.id == "extractArchive" {
                if let zipIdx = copy.entries.firstIndex(where: { $0.id == "compressZip" }) {
                    var anchored = def
                    anchored.group = copy.entries[zipIdx].group
                    copy.entries.insert(anchored, at: zipIdx + 1)
                } else if let dupIdx = copy.entries.firstIndex(where: { $0.id == "duplicate" }) {
                    var anchored = def
                    anchored.group = copy.entries[dupIdx].group
                    copy.entries.insert(anchored, at: dupIdx + 1)
                } else if let dangerIdx = copy.entries.firstIndex(where: { $0.id == "sep_danger" || $0.id == "moveToTrash" || $0.id == "permanentDelete" }) {
                    copy.entries.insert(def, at: dangerIdx)
                } else {
                    copy.entries.append(def)
                }
            } else if !tailIDs.contains(def.id),
                      let dangerIdx = copy.entries.firstIndex(where: { $0.id == "sep_danger" || $0.id == "moveToTrash" || $0.id == "permanentDelete" }) {
                copy.entries.insert(def, at: dangerIdx)
            } else {
                copy.entries.append(def)
            }
        }
        return copy
    }

    public static var configFileURL: URL {
        ThemeConfig.dataContainerDirectoryURL.appendingPathComponent("context_menu.json")
    }

    public static func load() -> ContextMenuConfig {
        guard let data = try? Data(contentsOf: configFileURL),
              let decoded = try? JSONDecoder().decode(ContextMenuConfig.self, from: data) else {
            return ContextMenuConfig()
        }
        return decoded.reconciledWithDefaults()
    }

    public func save() {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        if let data = try? encoder.encode(self) {
            try? PrismAtomicFileWriter.write0600(data, to: Self.configFileURL)
        }
        NotificationCenter.default.post(name: Self.didChangeNotification, object: nil)
    }

    public func exportJSON(to url: URL) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let data = try encoder.encode(self)
        try PrismAtomicFileWriter.write0600(data, to: url)
    }

    public static func importJSON(from url: URL) throws -> ContextMenuConfig {
        let data = try Data(contentsOf: url)
        let decoded = try JSONDecoder().decode(ContextMenuConfig.self, from: data).reconciledWithDefaults()
        decoded.save()
        return decoded
    }

    public static func resetToDefault() -> ContextMenuConfig {
        let def = ContextMenuConfig()
        def.save()
        return def
    }
}
