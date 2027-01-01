import Foundation

/// 地址栏 / 粘贴前往路径解析结果
public enum PathNavigationResult: Equatable, Sendable {
    case directory(URL)
    case file(URL, parentDir: URL)
    case empty
    case notFound(expandedPath: String)
}

/// 纯函数路径解析器：支持 ~ 展开、配对引号剥离、file:// 解码、Terminal 反斜杠转义空格兜底与相对路径解析
public enum PathNavigationResolver {
    public static func resolve(_ rawInput: String, relativeTo currentURL: URL) -> PathNavigationResult {
        var cleaned = rawInput.trimmingCharacters(in: .whitespacesAndNewlines)
        if cleaned.isEmpty {
            return .empty
        }

        // 剥离成对首尾引号（"..." 或 '...'）
        while cleaned.count >= 2,
              (cleaned.hasPrefix("\"") && cleaned.hasSuffix("\"")) ||
              (cleaned.hasPrefix("'") && cleaned.hasSuffix("'")) {
            cleaned = String(cleaned.dropFirst().dropLast())
                .trimmingCharacters(in: .whitespacesAndNewlines)
        }
        if cleaned.isEmpty {
            return .empty
        }

        // 支持 file:// URL 解码
        if cleaned.lowercased().hasPrefix("file://"),
           let fileURL = URL(string: cleaned),
           fileURL.isFileURL {
            cleaned = fileURL.path
        }

        let primaryPath = expandToAbsolutePath(cleaned, relativeTo: currentURL)
        if let hit = classifyExistingPath(primaryPath) {
            return hit
        }

        // 仅当原路径不存在且包含 Terminal 反斜杠转义时，尝试反转义兜底
        if cleaned.contains("\\") {
            let unescaped = unescapeTerminalPath(cleaned)
            if unescaped != cleaned {
                let fallbackPath = expandToAbsolutePath(unescaped, relativeTo: currentURL)
                if let hit = classifyExistingPath(fallbackPath) {
                    return hit
                }
            }
        }

        return .notFound(expandedPath: primaryPath)
    }

    private static func expandToAbsolutePath(_ input: String, relativeTo currentURL: URL) -> String {
        if input.hasPrefix("~") {
            let expanded = (input as NSString).expandingTildeInPath
            return URL(fileURLWithPath: expanded).standardizedFileURL.path
        }
        if input.hasPrefix("/") {
            return URL(fileURLWithPath: input).standardizedFileURL.path
        }
        return currentURL.appendingPathComponent(input).standardizedFileURL.path
    }

    private static func classifyExistingPath(_ path: String) -> PathNavigationResult? {
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: path, isDirectory: &isDir) else {
            return nil
        }
        let url = URL(fileURLWithPath: path).standardizedFileURL
        if isDir.boolValue {
            return .directory(url)
        }
        return .file(url, parentDir: url.deletingLastPathComponent())
    }

    private static func unescapeTerminalPath(_ input: String) -> String {
        var result = ""
        result.reserveCapacity(input.count)
        var iterator = input.makeIterator()
        while let ch = iterator.next() {
            if ch == "\\", let next = iterator.next() {
                result.append(next)
            } else {
                result.append(ch)
            }
        }
        return result
    }
}
