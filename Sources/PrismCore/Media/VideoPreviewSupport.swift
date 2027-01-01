import Foundation
import AppKit

/// 本机检测到的外部视频播放器条目
public struct DetectedVideoPlayer: Sendable, Equatable {
    public let name: String
    public let bundleIdentifier: String
    public let appURL: URL

    public init(name: String, bundleIdentifier: String, appURL: URL) {
        self.name = name
        self.bundleIdentifier = bundleIdentifier
        self.appURL = appURL
    }
}

/// 视频编码兼容性判断与本机第三方视频播放器探测服务
/// 用于在 QuickLook 预览前快速拦截 AVFoundation 无法硬解的编码（如 VP9 / VP8 / AV1 / WMV / RV），避免耗时整片重编码卡顿
public enum VideoPreviewSupport {
    /// macOS 原生 AVFoundation / VideoToolbox 可直接零重编码硬解播放的视频编码集合
    public static let avFoundationNativeCodecs: Set<String> = [
        "h264", "avc1", "avc3",
        "hevc", "hvc1", "hev1",
        "prores", "apch", "apcn", "apcs", "apco", "ap4h", "ap4x",
        "mpeg4", "mjpeg"
    ]

    /// 当本机未检测到任何兼容播放器时，向用户展示的推荐第三方播放器名称
    public static let recommendedExternalPlayerNames: [String] = [
        "IINA", "VLC", "mpv", "Infuse"
    ]

    /// 知名原生支持 VP9 / AV1 / MKV / WebM 的 macOS 视频播放器优先级清单
    private static let knownCompatiblePlayers: [(name: String, bundleID: String)] = [
        ("IINA", "com.colliderli.iina"),
        ("VLC", "org.videolan.vlc"),
        ("Infuse", "com.firecore.infuse"),
        ("Movist Pro", "com.movist.MovistPro"),
        ("Movist", "com.movist.Movist"),
        ("Elmedia Video Player", "com.eltima.elmediaplayer"),
        ("mpv", "io.mpv"),
        ("OmniPlayer", "com.efystudio.omniplayer"),
        ("PotPlayer", "com.daum.PotPlayer")
    ]

    /// 排除 Prism 自身（防递归打开）以及与快速预览共用同一 AVFoundation 引擎、同样无法解码的 QuickTime Player
    private static let excludedFallbackBundleIDs: Set<String> = [
        "com.nickel9740.prism",
        "com.apple.QuickTimePlayerX"
    ]

    /// 判断给定 ffprobe 视频编码名是否支持 AVFoundation 原生零重编码硬解
    public static func isAVFoundationNativeCodec(_ codecName: String?) -> Bool {
        guard let raw = codecName?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
              !raw.isEmpty else {
            return false
        }
        return avFoundationNativeCodecs.contains(raw)
    }

    /// 生成面向用户展示的编码名称（如 vp9 -> VP9, hevc -> HEVC）
    public static func displayCodecName(_ codecName: String?) -> String {
        guard let raw = codecName?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty else {
            return L("未知编码", "Unknown Codec")
        }
        switch raw.lowercased() {
        case "vp9": return "VP9"
        case "vp8": return "VP8"
        case "av1": return "AV1"
        case "hevc", "h265": return "HEVC (H.265)"
        case "h264", "avc1": return "H.264"
        case "theora": return "Theora"
        case "wmv1", "wmv2", "wmv3": return "WMV"
        case "vc1": return "VC-1"
        case "rv40", "rv30": return "RealVideo"
        case "mpeg2video": return "MPEG-2"
        default: return raw.uppercased()
        }
    }

    /// 探测本机所有可打开该视频的已安装播放器/应用：
    /// 优先排布知名高兼容播放器（IINA / VLC / Infuse / Movist / Elmedia / mpv 等），随后完整列出系统 LaunchServices 注册的所有可打开应用（不截断数量）
    public static func detectLocalVideoPlayers(for fileURL: URL) -> [DetectedVideoPlayer] {
        let ws = NSWorkspace.shared
        var found: [DetectedVideoPlayer] = []
        var seenPaths = Set<String>()

        for entry in knownCompatiblePlayers {
            if let appURL = ws.urlForApplication(withBundleIdentifier: entry.bundleID) {
                let stdPath = appURL.standardizedFileURL.path
                if !seenPaths.contains(stdPath) {
                    seenPaths.insert(stdPath)
                    found.append(DetectedVideoPlayer(
                        name: entry.name,
                        bundleIdentifier: entry.bundleID,
                        appURL: appURL
                    ))
                }
            }
        }

        // 完整补充系统 LaunchServices 注册的所有可打开该视频的第三方应用（排除 Prism 自身与同属 AVFoundation 引擎的 QuickTime Player）
        let registeredApps = ws.urlsForApplications(toOpen: fileURL)
        var extraApps: [DetectedVideoPlayer] = []
        for appURL in registeredApps {
            let stdPath = appURL.standardizedFileURL.path
            guard !seenPaths.contains(stdPath) else { continue }
            let bundle = Bundle(url: appURL)
            let bid = bundle?.bundleIdentifier ?? ""
            if excludedFallbackBundleIDs.contains(bid) { continue }
            let displayName = (bundle?.object(forInfoDictionaryKey: "CFBundleDisplayName") as? String)
                ?? (bundle?.object(forInfoDictionaryKey: "CFBundleName") as? String)
                ?? appURL.deletingPathExtension().lastPathComponent
            seenPaths.insert(stdPath)
            extraApps.append(DetectedVideoPlayer(
                name: displayName,
                bundleIdentifier: bid,
                appURL: appURL
            ))
        }
        extraApps.sort { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
        found.append(contentsOf: extraApps)

        return deduplicatePlayers(found)
    }

    /// 过滤 Parallels Windows 代理应用，并按 bundleIdentifier（缺失时按小写名称）去重，优先保留 `/Applications/` 与 `/System/Applications/` 正式安装路径
    public static func deduplicatePlayers(_ candidates: [DetectedVideoPlayer]) -> [DetectedVideoPlayer] {
        func pathPriority(_ url: URL) -> Int {
            let p = url.standardizedFileURL.path
            if p.hasPrefix("/Applications/") { return 0 }
            if p.hasPrefix("/System/Applications/") { return 1 }
            return 2
        }

        var result: [DetectedVideoPlayer] = []
        var indexByKey: [String: Int] = [:]

        for candidate in candidates {
            let stdPath = candidate.appURL.standardizedFileURL.path
            if stdPath.contains("/Applications (Parallels)/") {
                continue
            }
            let key: String
            if !candidate.bundleIdentifier.isEmpty {
                key = "bid:\(candidate.bundleIdentifier.lowercased())"
            } else {
                key = "name:\(candidate.name.lowercased())"
            }
            if let existingIdx = indexByKey[key] {
                if pathPriority(candidate.appURL) < pathPriority(result[existingIdx].appURL) {
                    result[existingIdx] = candidate
                }
            } else {
                indexByKey[key] = result.count
                result.append(candidate)
            }
        }
        return result
    }
}
