import AppKit
import Foundation

/// 一键展示模式（Showcase Privacy Mode）纯视觉脱敏工具。
/// 绝不修改任何底层 FileItem.url / FileItem.name 或磁盘文件，仅提供确定性遮罩宽度与系统标准目录判定。
public enum ShowcasePrivacyMasker: Sendable {
    private static let standardHomeSubfolders: Set<String> = [
        "Desktop",
        "Documents",
        "Downloads",
        "Movies",
        "Music",
        "Pictures",
        "Public",
        "Applications",
        ".Trash"
    ]

    /// 基于 FNV-1a 64-bit 确定性哈希，根据名称长度与内容稳定生成视觉遮罩胶囊宽度
    public static func redactedBarWidth(
        for seed: String,
        minWidth: CGFloat = 46,
        maxWidth: CGFloat = 156
    ) -> CGFloat {
        let lowerBound = max(20, min(minWidth, maxWidth))
        let upperBound = max(lowerBound, maxWidth)
        let span = upperBound - lowerBound
        guard span > 0 else { return lowerBound }

        var hash: UInt64 = 14695981039346656037
        for byte in seed.utf8 {
            hash ^= UInt64(byte)
            hash &*= 1099511628211
        }
        // 将名称长度权重（约 40%）与哈希扰动（约 60%）混合，观感自然贴近真实文件名长短分布
        let lengthFactor = min(1.0, Double(max(seed.count, 3)) / 28.0)
        let hashFactor = Double(hash % 1000) / 1000.0
        let blended = 0.4 * lengthFactor + 0.6 * hashFactor
        return (lowerBound + CGFloat(blended) * span).rounded()
    }

    /// 生成展示模式用的占位富文本（正文隐形或由胶囊覆盖，可选保留轻量扩展名）
    public static func redactedAttributedString(
        for text: String,
        font: NSFont,
        keepExtension: Bool = false
    ) -> NSAttributedString {
        let bulletCount = max(4, min(14, max(text.count / 2, 4)))
        let placeholder = String(repeating: "•", count: bulletCount)
        let result = NSMutableAttributedString(
            string: placeholder,
            attributes: [
                .font: font,
                .foregroundColor: NSColor.clear
            ]
        )
        if keepExtension {
            let ext = (text as NSString).pathExtension
            if !ext.isEmpty && ext.count <= 8 && !ext.contains(" ") {
                result.append(NSAttributedString(
                    string: " .\(ext)",
                    attributes: [
                        .font: font,
                        .foregroundColor: NSColor.tertiaryLabelColor
                    ]
                ))
            }
        }
        return result
    }

    /// 地址栏展示模式脱敏路径（如 ~/••••/••••）
    public static func redactedPathDisplay(_ path: String) -> String {
        let standardized = URL(fileURLWithPath: path).standardizedFileURL.path
        if standardized == "/" { return "/" }
        let home = FileManager.default.homeDirectoryForCurrentUser.standardizedFileURL.path
        if standardized == home {
            return "~"
        }
        if standardized.hasPrefix(home + "/") {
            let rel = String(standardized.dropFirst(home.count + 1))
            let comps = rel.split(separator: "/")
            if comps.count <= 1 {
                return "~/••••"
            }
            return "~/••••/••••"
        }
        let comps = standardized.split(separator: "/")
        if comps.count <= 1 {
            return "/••••"
        }
        return "/••••/••••"
    }

    /// 判断侧边栏路径是否属于系统标准位置（展示模式下保留清晰名称；个人主目录用户名、外接卷、自定义置顶、业务子目录一律脱敏）
    public static func isStandardSystemSidebarFolder(path: String) -> Bool {
        let standardized = URL(fileURLWithPath: path).standardizedFileURL.path
        if standardized == "/" ||
            standardized == "/Applications" ||
            standardized == "/System/Applications" ||
            standardized == "/System/Applications/Utilities" {
            return true
        }
        let home = FileManager.default.homeDirectoryForCurrentUser.standardizedFileURL.path
        // 个人主目录本身显示真实用户名，必须脱敏
        if standardized == home {
            return false
        }
        // iCloud Drive 根目录
        let icloudRoot = home + "/Library/Mobile Documents/com~apple~CloudDocs"
        if standardized == icloudRoot {
            return true
        }
        guard standardized.hasPrefix(home + "/") else {
            return false
        }
        let relative = String(standardized.dropFirst(home.count + 1))
        // 仅允许一级标准系统目录（如 ~/Desktop），其内部子文件夹一律脱敏
        guard !relative.contains("/") else {
            return false
        }
        return standardHomeSubfolders.contains(relative)
    }
}
