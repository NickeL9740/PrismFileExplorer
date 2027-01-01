import Foundation
import AppKit

public enum PrismActionID: String, CaseIterable, Codable, Sendable {
    case commandPalette = "commandPalette"
    case toggleDualPane = "toggleDualPane"
    case toggleTerminal = "toggleTerminal"
    case toggleGitPanel = "toggleGitPanel"
    case clipboardHistory = "clipboardHistory"
    case batchRename = "batchRename"
    case diskUsage = "diskUsage"
    case dropShelf = "dropShelf"
    case newFile = "newFile"
    case newFolder = "newFolder"
    case openInExternalTerminal = "openInExternalTerminal"
    case toggleHiddenFiles = "toggleHiddenFiles"
    case purgeMemory = "purgeMemory"
    case focusAddressBar = "focusAddressBar"
    case filterCurrentFolder = "filterCurrentFolder"
    case openSelected = "openSelected"
    case goUp = "goUp"
    case goBack = "goBack"
    case goForward = "goForward"
    case toggleSidebar = "toggleSidebar"
    case showInspector = "showInspector"
    case toggleGroupByKind = "toggleGroupByKind"
    case newTab = "newTab"
    case printSelected = "printSelected"

    public var title: String {
        switch self {
        case .commandPalette: return L("毫秒级模糊搜索 / 命令面板", "Command Palette & Instant Search")
        case .toggleDualPane: return L("切换双栏分屏", "Toggle Dual Pane")
        case .toggleTerminal: return L("显示/隐藏内置终端", "Toggle Built-in Terminal")
        case .toggleGitPanel: return L("显示/隐藏 Git 可视化面板", "Toggle Git Panel")
        case .clipboardHistory: return L("剪贴板历史", "Clipboard History")
        case .batchRename: return L("批量重命名", "Batch Rename")
        case .diskUsage: return L("磁盘空间分析与重复文件", "Disk Usage & Duplicate Scanner")
        case .dropShelf: return L("文件悬浮暂存架", "Floating Drop Shelf")
        case .newFile: return L("新建空白文件", "New Blank File")
        case .newFolder: return L("新建文件夹", "New Folder")
        case .openInExternalTerminal: return L("在系统终端打开当前目录", "Open Folder in External Terminal")
        case .toggleHiddenFiles: return L("显示/隐藏隐藏文件", "Show/Hide Hidden Files")
        case .purgeMemory: return L("立即释放内存缓存", "Purge Memory & Caches")
        case .focusAddressBar: return L("聚焦路径地址栏", "Focus Path Address Bar")
        case .filterCurrentFolder: return L("当前目录快速筛选", "Quick Filter Current Folder")
        case .openSelected: return L("打开选中文件 / 进入目录", "Open Selected Item / Folder")
        case .goUp: return L("返回上一级母目录", "Go to Enclosing Folder")
        case .goBack: return L("后退到上一个目录", "Go Back")
        case .goForward: return L("前进到下一个目录", "Go Forward")
        case .toggleSidebar: return L("显示/隐藏左侧边栏", "Toggle Sidebar")
        case .showInspector: return L("详细属性", "Get Info & Inspector")
        case .toggleGroupByKind: return L("按文件种类分组显示", "Group by Kind")
        case .newTab: return L("新建标签页", "New Tab")
        case .printSelected: return L("打印所选项 / 目录清单", "Print Selected / Folder Listing")
        }
    }
}

public struct KeyShortcut: Codable, Equatable, Sendable {
    public var key: String
    public var command: Bool
    public var shift: Bool
    public var option: Bool
    public var control: Bool

    public init(key: String, command: Bool = true, shift: Bool = false, option: Bool = false, control: Bool = false) {
        self.key = key
        self.command = command
        self.shift = shift
        self.option = option
        self.control = control
    }

    public var modifierMask: NSEvent.ModifierFlags {
        var mask: NSEvent.ModifierFlags = []
        if command { mask.insert(.command) }
        if shift { mask.insert(.shift) }
        if option { mask.insert(.option) }
        if control { mask.insert(.control) }
        return mask
    }

    public var displayString: String {
        var s = ""
        if control { s += "⌃" }
        if option { s += "⌥" }
        if shift { s += "⇧" }
        if command { s += "⌘" }
        s += (key == " ") ? "Space" : key.uppercased()
        return s
    }

    /// 转换为 Carbon RegisterEventHotKey 使用的 ANSI 虚拟键码
    public var carbonKeyCode: UInt32? {
        switch key.lowercased() {
        case "a": return 0
        case "s": return 1
        case "d": return 2
        case "f": return 3
        case "h": return 4
        case "g": return 5
        case "z": return 6
        case "x": return 7
        case "c": return 8
        case "v": return 9
        case "b": return 11
        case "q": return 12
        case "w": return 13
        case "e": return 14
        case "r": return 15
        case "y": return 16
        case "t": return 17
        case "1": return 18
        case "2": return 19
        case "3": return 20
        case "4": return 21
        case "6": return 22
        case "5": return 23
        case "=": return 24
        case "9": return 25
        case "7": return 26
        case "-": return 27
        case "8": return 28
        case "0": return 29
        case "]": return 30
        case "o": return 31
        case "u": return 32
        case "[": return 33
        case "i": return 34
        case "p": return 35
        case "l": return 37
        case "j": return 38
        case "'": return 39
        case "k": return 40
        case ";": return 41
        case "\\": return 42
        case ",": return 43
        case "/": return 44
        case "n": return 45
        case "m": return 46
        case ".": return 47
        case " ": return 49
        case "`": return 50
        default: return nil
        }
    }

    /// 从 macOS ANSI 物理键码还原未受 Option/Shift 变音符号污染的标准键名
    public static func canonicalKeyName(forKeyCode keyCode: UInt16) -> String? {
        switch keyCode {
        case 0: return "a"
        case 1: return "s"
        case 2: return "d"
        case 3: return "f"
        case 4: return "h"
        case 5: return "g"
        case 6: return "z"
        case 7: return "x"
        case 8: return "c"
        case 9: return "v"
        case 11: return "b"
        case 12: return "q"
        case 13: return "w"
        case 14: return "e"
        case 15: return "r"
        case 16: return "y"
        case 17: return "t"
        case 18: return "1"
        case 19: return "2"
        case 20: return "3"
        case 21: return "4"
        case 22: return "6"
        case 23: return "5"
        case 24: return "="
        case 25: return "9"
        case 26: return "7"
        case 27: return "-"
        case 28: return "8"
        case 29: return "0"
        case 30: return "]"
        case 31: return "o"
        case 32: return "u"
        case 33: return "["
        case 34: return "i"
        case 35: return "p"
        case 37: return "l"
        case 38: return "j"
        case 39: return "'"
        case 40: return "k"
        case 41: return ";"
        case 42: return "\\"
        case 43: return ","
        case 44: return "/"
        case 45: return "n"
        case 46: return "m"
        case 47: return "."
        case 49: return " "
        case 50: return "`"
        default: return nil
        }
    }

    /// 转换为 Carbon RegisterEventHotKey 使用的修饰键掩码
    public var carbonModifiers: UInt32 {
        var mask: UInt32 = 0
        if command { mask |= 256 }   // cmdKey
        if shift { mask |= 512 }     // shiftKey
        if option { mask |= 2048 }   // optionKey
        if control { mask |= 4096 }  // controlKey
        return mask
    }

    /// 转换为 AppKit NSMenuItem 使用的 keyEquivalent（将 ↑/↓ 映射为标准功能键标量）
    public var menuKeyEquivalent: String {
        switch key {
        case "↑": return String(UnicodeScalar(NSUpArrowFunctionKey)!)
        case "↓": return String(UnicodeScalar(NSDownArrowFunctionKey)!)
        case "←": return String(UnicodeScalar(NSLeftArrowFunctionKey)!)
        case "→": return String(UnicodeScalar(NSRightArrowFunctionKey)!)
        default: return key
        }
    }
}

public enum HotkeyConflictSeverity: String, Sendable, Equatable {
    case none
    case low
    case high
}

public struct HotkeyConflictReport: Sendable, Equatable {
    public let prismConflicts: [String]
    public let systemConflicts: [String]
    public let severity: HotkeyConflictSeverity
    public let summaryText: String

    public var hasConflicts: Bool {
        !prismConflicts.isEmpty || !systemConflicts.isEmpty
    }

    public init(prismConflicts: [String], systemConflicts: [String], severity: HotkeyConflictSeverity, summaryText: String) {
        self.prismConflicts = prismConflicts
        self.systemConflicts = systemConflicts
        self.severity = severity
        self.summaryText = summaryText
    }
}

public struct KeybindingConfig: Codable, Equatable, Sendable {
    public var bindings: [String: KeyShortcut]

    public static let defaults: [PrismActionID: KeyShortcut] = [
        .commandPalette: KeyShortcut(key: "p", command: true),
        .toggleDualPane: KeyShortcut(key: "\\", command: true),
        .toggleTerminal: KeyShortcut(key: "`", command: true),
        .toggleGitPanel: KeyShortcut(key: "g", command: true, control: true),
        .clipboardHistory: KeyShortcut(key: "v", command: true, shift: true),
        .batchRename: KeyShortcut(key: "r", command: true, shift: true),
        .diskUsage: KeyShortcut(key: "d", command: true, option: true),
        .dropShelf: KeyShortcut(key: "s", command: true, option: true),
        .newFile: KeyShortcut(key: "n", command: true, option: true),
        .newFolder: KeyShortcut(key: "n", command: true, shift: true),
        .openInExternalTerminal: KeyShortcut(key: "t", command: true, option: true, control: true),
        .toggleHiddenFiles: KeyShortcut(key: ".", command: true, shift: true),
        .purgeMemory: KeyShortcut(key: "m", command: true, shift: true, option: true),
        .focusAddressBar: KeyShortcut(key: "l", command: true),
        .filterCurrentFolder: KeyShortcut(key: "f", command: true),
        .openSelected: KeyShortcut(key: "↓", command: true),
        .goUp: KeyShortcut(key: "↑", command: true),
        .goBack: KeyShortcut(key: "[", command: true),
        .goForward: KeyShortcut(key: "]", command: true),
        .toggleSidebar: KeyShortcut(key: "s", command: true, control: true),
        .showInspector: KeyShortcut(key: "i", command: true),
        .toggleGroupByKind: KeyShortcut(key: "0", command: true, control: true),
        .newTab: KeyShortcut(key: "t", command: true),
        .printSelected: KeyShortcut(key: "p", command: true, control: true)
    ]

    public init(bindings: [String: KeyShortcut] = [:]) {
        var merged: [String: KeyShortcut] = [:]
        for (action, sc) in Self.defaults {
            merged[action.rawValue] = sc
        }
        for (k, v) in bindings {
            merged[k] = v
        }
        self.bindings = merged
    }

    public func shortcut(for action: PrismActionID) -> KeyShortcut {
        bindings[action.rawValue] ?? Self.defaults[action]!
    }

    /// Standard macOS reserved application shortcuts that must never be overridden by custom bindings.
    public static func isReservedSystemShortcut(_ shortcut: KeyShortcut) -> Bool {
        guard shortcut.command && !shortcut.control && !shortcut.option else { return false }
        let key = shortcut.key.lowercased()
        return key == "q" || key == "w" || key == "h" || key == "m"
    }

    public mutating func setShortcut(_ shortcut: KeyShortcut, for action: PrismActionID) {
        guard !Self.isReservedSystemShortcut(shortcut) else { return }
        bindings[action.rawValue] = shortcut
    }

    public mutating func resetToDefaults() {
        bindings = [:]
        for (action, sc) in Self.defaults {
            bindings[action.rawValue] = sc
        }
    }

    public static var fileURL: URL {
        let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
        let dir = appSupport.appendingPathComponent("Prism", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.appendingPathComponent("keybindings.json")
    }

    public static func load() -> KeybindingConfig {
        guard let data = try? Data(contentsOf: fileURL),
              let decoded = try? JSONDecoder().decode(KeybindingConfig.self, from: data) else {
            return KeybindingConfig()
        }
        return KeybindingConfig(bindings: decoded.bindings)
    }

    public static let didChangeNotification = Notification.Name("PrismKeybindingConfigDidChange")

    public func save() {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        if let data = try? encoder.encode(self) {
            try? PrismAtomicFileWriter.write0600(data, to: Self.fileURL)
        }
        DispatchQueue.main.async {
            NotificationCenter.default.post(name: Self.didChangeNotification, object: nil)
        }
    }

    /// 实时检测全局剪贴板快捷键与 Prism 内置快捷键及 macOS / 终端常用快捷键的冲突
    public static func analyzeGlobalClipboardConflicts(
        for shortcut: KeyShortcut?,
        keybindings: KeybindingConfig = .load()
    ) -> HotkeyConflictReport {
        guard let shortcut else {
            return HotkeyConflictReport(
                prismConflicts: [],
                systemConflicts: [],
                severity: .none,
                summaryText: L("已关闭附加全局热键（仅使用应用内 ⇧⌘V）", "Additional global hotkey disabled (in-app ⇧⌘V only)")
            )
        }

        let hasAnyModifier = shortcut.command || shortcut.shift || shortcut.option || shortcut.control
        guard hasAnyModifier, shortcut.carbonKeyCode != nil else {
            return HotkeyConflictReport(
                prismConflicts: [],
                systemConflicts: [L("需包含至少一个修饰键（⌘/⌥/⌃/⇧）并使用标准字母、数字、标点或空格键", "Must include at least one modifier (⌘/⌥/⌃/⇧) with a standard key")],
                severity: .high,
                summaryText: L("无效快捷键：必须包含至少一个修饰键（⌘/⌥/⌃/⇧）并使用标准键位", "Invalid shortcut: must include at least one modifier (⌘/⌥/⌃/⇧) and a standard key")
            )
        }

        let key = shortcut.key.lowercased()
        let normalized = KeyShortcut(
            key: key,
            command: shortcut.command,
            shift: shortcut.shift,
            option: shortcut.option,
            control: shortcut.control
        )

        var prismConflicts: [String] = []
        var systemConflicts: [String] = []
        var maxSeverity: HotkeyConflictSeverity = .none

        func bump(_ level: HotkeyConflictSeverity) {
            switch (maxSeverity, level) {
            case (_, .high): maxSeverity = .high
            case (.none, .low): maxSeverity = .low
            default: break
            }
        }

        // 1. 检测与 Prism 自身全局/应用内快捷键的冲突
        let prismQuickSearch = KeyShortcut(key: " ", command: false, option: true)
        if normalized == prismQuickSearch {
            prismConflicts.append(L("Prism 全局极速搜索 (⌥Space)", "Prism Global Quick Search (⌥Space)"))
            bump(.high)
        }
        let prismInAppClipboard = KeyShortcut(key: "v", command: true, shift: true)
        if normalized == prismInAppClipboard {
            prismConflicts.append(L("Prism 应用内剪贴板历史 (⇧⌘V)", "Prism In-App Clipboard History (⇧⌘V)"))
            bump(.high)
        }
        for action in PrismActionID.allCases where action != .clipboardHistory {
            let bound = keybindings.shortcut(for: action)
            let normBound = KeyShortcut(
                key: bound.key.lowercased(),
                command: bound.command,
                shift: bound.shift,
                option: bound.option,
                control: bound.control
            )
            if normBound == normalized {
                prismConflicts.append("Prism「\(action.title)」(\(bound.displayString))")
                bump(.high)
            }
        }
        // 静态 AppDelegate 菜单快捷键冲突检测
        let staticPrismMenus: [(KeyShortcut, String)] = [
            (KeyShortcut(key: ",", command: true), L("Prism 偏好设置 (⌘,)", "Prism Settings (⌘,)")),
            (KeyShortcut(key: "q", command: true), L("系统退出应用 (⌘Q)", "System Quit App (⌘Q)")),
            (KeyShortcut(key: "w", command: true), L("系统关闭窗口 (⌘W)", "System Close Window (⌘W)")),
            (KeyShortcut(key: "h", command: true), L("系统隐藏应用 (⌘H)", "System Hide App (⌘H)")),
            (KeyShortcut(key: "m", command: true), L("系统最小化窗口 (⌘M)", "System Minimize Window (⌘M)")),
            (KeyShortcut(key: "1", command: true), L("Prism 图标视图 (⌘1)", "Prism Icon View (⌘1)")),
            (KeyShortcut(key: "2", command: true), L("Prism 列表视图 (⌘2)", "Prism List View (⌘2)")),
            (KeyShortcut(key: "3", command: true), L("Prism 分栏视图 (⌘3)", "Prism Column View (⌘3)")),
            (KeyShortcut(key: "4", command: true), L("Prism 画廊视图 (⌘4)", "Prism Gallery View (⌘4)")),
            (KeyShortcut(key: "d", command: true), L("Prism 制作副本 (⌘D)", "Prism Duplicate (⌘D)")),
            (KeyShortcut(key: "y", command: true), L("Prism 快速查看 (⌘Y)", "Prism Quick Look (⌘Y)")),
            (KeyShortcut(key: "e", command: true), L("Prism 推出宗卷 (⌘E)", "Prism Eject Volume (⌘E)")),
            (KeyShortcut(key: "n", command: true, control: true), L("Prism 用所选项目新建文件夹 (⌃⌘N)", "Prism New Folder with Selection (⌃⌘N)")),
            (KeyShortcut(key: "a", command: true, control: true), L("Prism 制作替身 (⌃⌘A)", "Prism Make Alias (⌃⌘A)")),
            (KeyShortcut(key: "r", command: true, control: true), L("Prism 显示原身 (⌃⌘R)", "Prism Show Original (⌃⌘R)")),
            (KeyShortcut(key: "t", command: true, control: true), L("Prism 添加到侧边栏 (⌃⌘T)", "Prism Add to Sidebar (⌃⌘T)")),
            (KeyShortcut(key: "v", command: true, option: true), L("Prism 移动项目至此 (⌥⌘V)", "Prism Move Item Here (⌥⌘V)")),
            (KeyShortcut(key: "c", command: true, shift: true, option: true), L("Prism 拷贝完整路径 (⇧⌥⌘C)", "Prism Copy Full Path (⇧⌥⌘C)"))
        ]
        for (menuShortcut, label) in staticPrismMenus where menuShortcut == normalized {
            if !prismConflicts.contains(label) {
                prismConflicts.append(label)
                bump(.high)
            }
        }

        // 2. 检测与 macOS 系统 / 终端 / 编辑器常用快捷键的冲突
        let ctrlOnly = shortcut.control && !shortcut.command && !shortcut.option && !shortcut.shift
        let optOnly = shortcut.option && !shortcut.command && !shortcut.control && !shortcut.shift
        let cmdOnly = shortcut.command && !shortcut.option && !shortcut.control && !shortcut.shift
        let cmdShiftOnly = shortcut.command && shortcut.shift && !shortcut.option && !shortcut.control
        let cmdCtrlOnly = shortcut.command && shortcut.control && !shortcut.option && !shortcut.shift
        let cmdOptOnly = shortcut.command && shortcut.option && !shortcut.control && !shortcut.shift

        if ctrlOnly {
            switch key {
            case "c":
                systemConflicts.append(L("终端中断信号 SIGINT (⌃C)", "Terminal interrupt SIGINT (⌃C)"))
                bump(.high)
            case "d":
                systemConflicts.append(L("终端 EOF / 向前删除 (⌃D)", "Terminal EOF / forward delete (⌃D)"))
                bump(.high)
            case "z":
                systemConflicts.append(L("终端挂起进程 SIGTSTP (⌃Z)", "Terminal suspend SIGTSTP (⌃Z)"))
                bump(.high)
            case "r":
                systemConflicts.append(L("终端历史命令反向搜索 (⌃R)", "Terminal reverse history search (⌃R)"))
                bump(.high)
            case "l":
                systemConflicts.append(L("终端清屏 (⌃L)", "Terminal clear screen (⌃L)"))
                bump(.high)
            case "v":
                systemConflicts.append(L("macOS 文本翻页 PageDown / Vim 块选择 (⌃V)", "macOS PageDown / Vim block select (⌃V)"))
                bump(.high)
            case "a", "e", "f", "b", "n", "p", "k", "y", "h", "w", "u":
                systemConflicts.append(L("macOS 文本框 / Shell 光标与行编辑 (\(normalized.displayString))", "macOS text field / Shell line editing (\(normalized.displayString))"))
                bump(.high)
            case " ":
                systemConflicts.append(L("macOS 默认切换输入法（如已改用 ⌘Space 或地球键则无冲突）", "macOS default input source switch (safe if using ⌘Space or Globe key)"))
                bump(.low)
            case "`":
                systemConflicts.append(L("部分编辑器切换内置终端 (⌃`)", "Toggle integrated terminal in some editors (⌃`)"))
                bump(.low)
            default:
                break
            }
        } else if optOnly {
            if key.count == 1, let ch = key.first, ch >= "a" && ch <= "z" {
                let sampleNote = (key == "v") ? L("（如 ⌥V 输出 √）", " (e.g. ⌥V outputs √)") : ""
                systemConflicts.append(L("macOS 英文输入法特殊变音符号\(sampleNote)，不常用特殊字符可放心使用", "macOS English diacritic symbol\(sampleNote); safe if unused"))
                bump(.low)
            } else if key == " " {
                systemConflicts.append(L("部分效率启动器全局呼出 (⌥Space)", "Global launcher hotkey in some apps (⌥Space)"))
                bump(.low)
            }
        } else if cmdOnly {
            switch key {
            case " ":
                systemConflicts.append(L("macOS Spotlight 聚焦搜索 (⌘Space)", "macOS Spotlight Search (⌘Space)"))
                bump(.high)
            case "q", "w", "c", "v", "x", "z", "a", "h", "m", "`", "s", "f", "n", "t", "p":
                systemConflicts.append(L("macOS 核心系统/通用应用快捷键 (\(normalized.displayString))", "macOS core system/app shortcut (\(normalized.displayString))"))
                bump(.high)
            default:
                break
            }
        } else if cmdShiftOnly {
            switch key {
            case "3", "4", "5":
                systemConflicts.append(L("macOS 系统截屏 / 录屏快捷键 (\(normalized.displayString))", "macOS screenshot / recording shortcut (\(normalized.displayString))"))
                bump(.high)
            default:
                break
            }
        } else if cmdCtrlOnly {
            switch key {
            case "q":
                systemConflicts.append(L("macOS 系统锁屏 (⌃⌘Q)", "macOS Lock Screen (⌃⌘Q)"))
                bump(.high)
            case " ":
                systemConflicts.append(L("macOS 表情与符号面板 (⌃⌘Space)", "macOS Emoji & Symbols (⌃⌘Space)"))
                bump(.high)
            case "f":
                systemConflicts.append(L("macOS 原生切换全屏 (⌃⌘F)", "macOS Native Full Screen (⌃⌘F)"))
                bump(.high)
            default:
                break
            }
        } else if cmdOptOnly {
            switch key {
            case "d":
                systemConflicts.append(L("macOS 自动显示/隐藏程序坞 (⌥⌘D)", "macOS Auto-Hide Dock (⌥⌘D)"))
                bump(.high)
            default:
                break
            }
        }

        // 3. 拼装可读摘要
        if prismConflicts.isEmpty && systemConflicts.isEmpty {
            return HotkeyConflictReport(
                prismConflicts: [],
                systemConflicts: [],
                severity: .none,
                summaryText: L("无已知冲突（\(normalized.displayString) 与 Prism 及 macOS 常用快捷键均不冲突）", "No known conflicts (\(normalized.displayString) does not conflict with Prism or macOS shortcuts)")
            )
        }

        var parts: [String] = []
        if !prismConflicts.isEmpty {
            parts.append(L("与 Prism 冲突：\(prismConflicts.joined(separator: "、"))", "Conflicts with Prism: \(prismConflicts.joined(separator: ", "))"))
        }
        if !systemConflicts.isEmpty {
            let prefix = (maxSeverity == .high && prismConflicts.isEmpty) ? L("高风险系统冲突：", "High-risk system conflict: ") : L("系统/终端提示：", "System/Terminal note: ")
            parts.append("\(prefix)\(systemConflicts.joined(separator: "；"))")
        }
        return HotkeyConflictReport(
            prismConflicts: prismConflicts,
            systemConflicts: systemConflicts,
            severity: maxSeverity,
            summaryText: parts.joined(separator: " ｜ ")
        )
    }
}
