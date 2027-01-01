import Foundation

/// 路径与用户名界面脱敏纯函数格式化器（仅用于 UI 显示，绝不修改底层 URL 或复制内容）
public enum PathPrivacyFormatter {
    private static let userRootPrefixes = [
        "/System/Volumes/Data/Users/",
        "/private/Users/",
        "/Users/"
    ]

    /// 将用户名按规则打码：长度 > 3 保留前 3 个字符 + `***`；长度 ≤ 3 保留前 1 个字符 + `***`
    public static func maskUsernameToken(_ name: String) -> String {
        guard !name.isEmpty else { return name }
        let keep = name.count > 3 ? 3 : 1
        return String(name.prefix(keep)) + "***"
    }

    /// 格式化独立显示的用户名/属主名称（如 Permissions 的 owner 或侧边栏/面包屑主目录段）
    public static func displayUsername(
        _ username: String,
        mode: PathPrivacyMode,
        currentUsername: String = NSUserName()
    ) -> String {
        guard !username.isEmpty, username != "--" else { return username }
        switch mode {
        case .off:
            return username
        case .tildeHome:
            return username == currentUsername ? "~" : username
        case .maskUsername, .hybrid:
            return maskUsernameToken(username)
        }
    }

    /// 格式化用于界面显示的路径字符串（兼容主目录本身、子目录、压缩包虚拟路径、非当前用户 `/Users/<name>/...` 及中文路径）
    public static func displayPath(
        _ rawPath: String,
        mode: PathPrivacyMode,
        homeDirectory: String = NSHomeDirectory(),
        currentUsername: String = NSUserName()
    ) -> String {
        guard !rawPath.isEmpty, mode != .off else { return rawPath }

        let cleanHome = normalizedHomeDirectory(homeDirectory)
        let matchesExactHome = !cleanHome.isEmpty && rawPath == cleanHome
        let matchesHomeChild = !cleanHome.isEmpty && rawPath.hasPrefix(cleanHome + "/")

        switch mode {
        case .off:
            return rawPath

        case .tildeHome:
            if matchesExactHome {
                return "~"
            }
            if matchesHomeChild {
                return "~" + rawPath.dropFirst(cleanHome.count)
            }
            return rawPath

        case .maskUsername:
            if let maskedUserRoot = maskUsersRootPath(rawPath, currentUsername: currentUsername) {
                return maskedUserRoot
            }
            if matchesExactHome || matchesHomeChild {
                let effectiveUser = currentUsername.isEmpty ? (cleanHome as NSString).lastPathComponent : currentUsername
                let maskedHome = replacingHomeUserSegment(cleanHome: cleanHome, username: effectiveUser)
                if matchesExactHome {
                    return maskedHome
                }
                return maskedHome + rawPath.dropFirst(cleanHome.count)
            }
            return rawPath

        case .hybrid:
            if matchesExactHome {
                return "~"
            }
            if matchesHomeChild {
                return "~" + rawPath.dropFirst(cleanHome.count)
            }
            if let maskedUserRoot = maskUsersRootPath(rawPath, currentUsername: currentUsername) {
                return maskedUserRoot
            }
            return rawPath
        }
    }

    private static func normalizedHomeDirectory(_ homeDirectory: String) -> String {
        var result = homeDirectory
        while result.count > 1 && result.hasSuffix("/") {
            result.removeLast()
        }
        return result == "/" ? "" : result
    }

    private static func maskUsersRootPath(_ rawPath: String, currentUsername: String) -> String? {
        for prefix in userRootPrefixes where rawPath.hasPrefix(prefix) {
            let afterPrefix = rawPath.index(rawPath.startIndex, offsetBy: prefix.count)
            let remainder = rawPath[afterPrefix...]
            guard !remainder.isEmpty else { return rawPath }

            let segEnd = remainder.firstIndex(where: { $0 == "/" || $0 == ":" }) ?? remainder.endIndex
            let userSegment = String(remainder[..<segEnd])
            guard !userSegment.isEmpty else { return rawPath }

            // 保留 macOS 公共共享目录 /Users/Shared（除非当前用户名恰好叫 Shared）
            if userSegment == "Shared" && userSegment != currentUsername {
                return rawPath
            }
            let masked = maskUsernameToken(userSegment)
            return prefix + masked + String(remainder[segEnd...])
        }
        return nil
    }

    private static func replacingHomeUserSegment(cleanHome: String, username: String) -> String {
        guard !cleanHome.isEmpty, !username.isEmpty else { return cleanHome }
        let suffix = "/" + username
        if cleanHome.hasSuffix(suffix) {
            let base = cleanHome.dropLast(username.count)
            return String(base) + maskUsernameToken(username)
        }
        let lastComp = (cleanHome as NSString).lastPathComponent
        if !lastComp.isEmpty && lastComp != "/" && cleanHome.hasSuffix("/" + lastComp) {
            let base = cleanHome.dropLast(lastComp.count)
            return String(base) + maskUsernameToken(lastComp)
        }
        return cleanHome
    }
}
