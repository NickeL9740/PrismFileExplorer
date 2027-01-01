import Foundation

/// 个人快捷脚本库扫描与命令构造服务（支持 ~/.local/bin 等任意自定义目录）
public struct CustomScriptEntry: Equatable, Sendable {
    public let name: String
    public let url: URL
    public let kindLabel: String

    public init(name: String, url: URL, kindLabel: String) {
        self.name = name
        self.url = url
        self.kindLabel = kindLabel
    }
}

public enum CustomScriptsService {
    private static let scriptExtensions: Set<String> = ["py", "sh", "zsh", "bash", "command", "rb", "js", "mjs", "ts", "pl", "swift"]

    /// 默认建议路径（若 ~/.local/bin 存在则返回该路径）
    public static func suggestedDefaultDirectory() -> URL? {
        let candidate = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".local/bin", isDirectory: true)
        var isDir: ObjCBool = false
        if FileManager.default.fileExists(atPath: candidate.path, isDirectory: &isDir), isDir.boolValue {
            return candidate
        }
        return nil
    }

    /// 扫描指定目录下的可执行文件与常用脚本（自动跳过隐藏文件、.git 与普通子目录）
    public static func discoverScripts(in directoryPath: String?) -> [CustomScriptEntry] {
        guard let raw = directoryPath?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty else {
            return []
        }
        let expanded = (raw as NSString).expandingTildeInPath
        let dirURL = URL(fileURLWithPath: expanded, isDirectory: true)
        let fm = FileManager.default
        var isDir: ObjCBool = false
        guard fm.fileExists(atPath: dirURL.path, isDirectory: &isDir), isDir.boolValue else {
            return []
        }
        guard let contents = try? fm.contentsOfDirectory(
            at: dirURL,
            includingPropertiesForKeys: [.isDirectoryKey, .isRegularFileKey, .isSymbolicLinkKey, .isHiddenKey],
            options: [.skipsHiddenFiles]
        ) else {
            return []
        }

        var entries: [CustomScriptEntry] = []
        for url in contents {
            let name = url.lastPathComponent
            if name.hasPrefix(".") { continue }
            let vals = try? url.resourceValues(forKeys: [.isDirectoryKey, .isPackageKey])
            if (vals?.isPackage ?? false) { continue }
            // 使用 stat（解引用软链）严格要求目标为普通文件 S_IFREG，彻底排除 .app 包与指向目录的符号链接
            var st = stat()
            guard stat(url.path, &st) == 0, (st.st_mode & S_IFMT) == S_IFREG else { continue }

            let ext = url.pathExtension.lowercased()
            let isExec = fm.isExecutableFile(atPath: url.path)
            if scriptExtensions.contains(ext) || isExec {
                let kind: String
                switch ext {
                case "py": kind = "Python"
                case "sh", "bash", "zsh", "command": kind = "Shell"
                case "rb": kind = "Ruby"
                case "pl": kind = "Perl"
                case "js", "mjs": kind = "Node"
                case "ts": kind = "TypeScript"
                case "swift": kind = "Swift"
                case "": kind = "Exec"
                default: kind = ext.uppercased()
                }
                entries.append(CustomScriptEntry(name: name, url: url, kindLabel: kind))
            }
        }
        return entries.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    /// 根据脚本类型构造可在内置交互式终端执行的 Shell 命令（支持交互式 input() 与非交互式脚本）
    public static func shellCommand(for scriptURL: URL) -> String {
        let escaped = shellEscape(scriptURL.path)
        let ext = scriptURL.pathExtension.lowercased()
        let isExec = FileManager.default.isExecutableFile(atPath: scriptURL.path)
        switch ext {
        case "py":
            return "python3 \(escaped)"
        case "sh", "bash", "command":
            return isExec ? escaped : "bash \(escaped)"
        case "zsh":
            return isExec ? escaped : "zsh \(escaped)"
        case "rb":
            return isExec ? escaped : "ruby \(escaped)"
        case "pl":
            return isExec ? escaped : "perl \(escaped)"
        case "js", "mjs":
            return isExec ? escaped : "node \(escaped)"
        case "ts":
            if isExec { return escaped }
            // Resolve absolute tsx binary instead of running `npx --no-install tsx` which can be hijacked via CWD node_modules/.bin
            let candidates = ["/opt/homebrew/bin/tsx", "/usr/local/bin/tsx"]
            if let absTsx = candidates.first(where: { FileManager.default.isExecutableFile(atPath: $0) }) {
                return "\(shellEscape(absTsx)) \(escaped)"
            }
            return "node --experimental-strip-types \(escaped)"
        case "swift":
            return isExec ? escaped : "swift \(escaped)"
        default:
            return escaped
        }
    }

    public static func shellEscape(_ path: String) -> String {
        // 若路径含任意 ASCII 控制字节（如 Ctrl-C / Ctrl-U / 换行），改用 ANSI-C $'...' 编码防止 PTY 行规提前解释
        if PTYSession.containsUnsafeTTYControlBytes(path) {
            return PTYSession.ansiCEscape(path)
        }
        return "'" + path.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }
}
