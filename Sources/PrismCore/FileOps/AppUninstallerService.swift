import Foundation
import AppKit
import Security

public enum AppSourceScope: String, Sendable, Hashable {
    case systemApplications
    case userApplications
    case custom

    public var localizedName: String {
        switch self {
        case .systemApplications: return L("/Applications", "/Applications")
        case .userApplications: return L("~/Applications", "~/Applications")
        case .custom: return L("自定义位置", "Custom Location")
        }
    }
}

public struct InstalledAppEntry: Identifiable, Hashable, Sendable {
    public let id: String
    public let url: URL
    public let name: String
    public let bundleIdentifier: String?
    public let versionString: String
    public let sizeBytes: Int64
    public let sourceScope: AppSourceScope
    public let isRunning: Bool
    public let isSystemProtected: Bool
    public let isSymlink: Bool

    public init(
        id: String,
        url: URL,
        name: String,
        bundleIdentifier: String?,
        versionString: String,
        sizeBytes: Int64,
        sourceScope: AppSourceScope,
        isRunning: Bool,
        isSystemProtected: Bool,
        isSymlink: Bool = false
    ) {
        self.id = id
        self.url = url
        self.name = name
        self.bundleIdentifier = bundleIdentifier
        self.versionString = versionString
        self.sizeBytes = sizeBytes
        self.sourceScope = sourceScope
        self.isRunning = isRunning
        self.isSystemProtected = isSystemProtected
        self.isSymlink = isSymlink
    }

    public var formattedSize: String {
        sizeBytes > 0
            ? ByteCountFormatter.string(fromByteCount: sizeBytes, countStyle: .file)
            : L("计算中…", "Calculating…")
    }
}

public enum AppRemnantCategory: String, Sendable, Hashable, CaseIterable {
    case applicationSupport
    case caches
    case preferences
    case containers
    case groupContainers
    case savedState
    case diagnosticReports
    case logs
    case httpStorages
    case webKit
    case applicationScripts
    case launchAgents
    case cookies
    case syncedPreferences
    case crashReporter
    case services
    case quickLook
    case internetPlugIns
    case xdgConfig
    case xdgData
    case xdgCache
    case usersShared
    case systemApplicationSupport
    case systemPreferences
    case systemCaches
    case systemLaunchAgents
    case systemLaunchDaemons
    case systemPrivilegedHelperTools
    case systemLogs
    case systemAudioPlugIns
    case systemFrameworks
    case systemReceipts

    /// 位于用户 `~/Library` 下的分类集合
    public static let userLibraryCategories: [AppRemnantCategory] = [
        .applicationSupport, .caches, .preferences, .containers, .groupContainers,
        .savedState, .diagnosticReports, .logs, .httpStorages, .webKit,
        .applicationScripts, .launchAgents, .cookies, .syncedPreferences,
        .crashReporter, .services, .quickLook, .internetPlugIns
    ]

    /// 位于系统 `/Library` 下的只读定位分类集合
    public static let systemLibraryCategories: [AppRemnantCategory] = [
        .systemApplicationSupport, .systemPreferences, .systemCaches,
        .systemLaunchAgents, .systemLaunchDaemons, .systemPrivilegedHelperTools,
        .systemLogs, .systemAudioPlugIns, .systemFrameworks
    ]

    public var relativeSubpath: String {
        switch self {
        case .applicationSupport: return "Application Support"
        case .caches: return "Caches"
        case .preferences: return "Preferences"
        case .containers: return "Containers"
        case .groupContainers: return "Group Containers"
        case .savedState: return "Saved Application State"
        case .diagnosticReports: return "Logs/DiagnosticReports"
        case .logs: return "Logs"
        case .httpStorages: return "HTTPStorages"
        case .webKit: return "WebKit"
        case .applicationScripts: return "Application Scripts"
        case .launchAgents: return "LaunchAgents"
        case .cookies: return "Cookies"
        case .syncedPreferences: return "SyncedPreferences"
        case .crashReporter: return "Application Support/CrashReporter"
        case .services: return "Services"
        case .quickLook: return "QuickLook"
        case .internetPlugIns: return "Internet Plug-Ins"
        case .xdgConfig: return ".config"
        case .xdgData: return ".local/share"
        case .xdgCache: return ".cache"
        case .usersShared: return "Shared"
        case .systemApplicationSupport: return "Application Support"
        case .systemPreferences: return "Preferences"
        case .systemCaches: return "Caches"
        case .systemLaunchAgents: return "LaunchAgents"
        case .systemLaunchDaemons: return "LaunchDaemons"
        case .systemPrivilegedHelperTools: return "PrivilegedHelperTools"
        case .systemLogs: return "Logs"
        case .systemAudioPlugIns: return "Audio/Plug-Ins"
        case .systemFrameworks: return "Frameworks"
        case .systemReceipts: return "receipts"
        }
    }

    public var localizedName: String {
        switch self {
        case .applicationSupport: return L("应用支持数据", "Application Support")
        case .caches: return L("缓存文件", "Caches")
        case .preferences: return L("偏好设置", "Preferences")
        case .containers: return L("沙盒容器", "Containers")
        case .groupContainers: return L("共享群组容器", "Group Containers")
        case .savedState: return L("窗口状态", "Saved State")
        case .diagnosticReports: return L("崩溃诊断报告", "Diagnostic Reports")
        case .logs: return L("日志文件", "Logs")
        case .httpStorages: return L("网络存储", "HTTP Storages")
        case .webKit: return L("WebKit 数据", "WebKit Data")
        case .applicationScripts: return L("应用脚本", "Application Scripts")
        case .launchAgents: return L("后台启动代理", "Launch Agents")
        case .cookies: return L("Cookies", "Cookies")
        case .syncedPreferences: return L("同步偏好设置", "Synced Preferences")
        case .crashReporter: return L("崩溃报告", "CrashReporter")
        case .services: return L("系统服务", "Services")
        case .quickLook: return L("快速查看插件", "QuickLook")
        case .internetPlugIns: return L("浏览器插件", "Internet Plug-Ins")
        case .xdgConfig: return L("用户配置 (~/.config)", "User Config (~/.config)")
        case .xdgData: return L("用户数据 (~/.local/share)", "User Data (~/.local/share)")
        case .xdgCache: return L("用户缓存 (~/.cache)", "User Cache (~/.cache)")
        case .usersShared: return L("共享数据 (/Users/Shared)", "Shared Data (/Users/Shared)")
        case .systemApplicationSupport: return L("系统应用支持 (/Library)", "System App Support (/Library)")
        case .systemPreferences: return L("系统偏好设置 (/Library)", "System Preferences (/Library)")
        case .systemCaches: return L("系统缓存 (/Library)", "System Caches (/Library)")
        case .systemLaunchAgents: return L("系统启动代理 (/Library)", "System Launch Agents (/Library)")
        case .systemLaunchDaemons: return L("系统守护进程 (/Library)", "System Launch Daemons (/Library)")
        case .systemPrivilegedHelperTools: return L("特权辅助工具 (/Library)", "Privileged Helpers (/Library)")
        case .systemLogs: return L("系统日志 (/Library)", "System Logs (/Library)")
        case .systemAudioPlugIns: return L("系统音频插件 (/Library)", "System Audio Plug-Ins (/Library)")
        case .systemFrameworks: return L("系统框架 (/Library)", "System Frameworks (/Library)")
        case .systemReceipts: return L("安装包记录 (Receipts)", "Package Receipts")
        }
    }
}

public enum AppRemnantConfidence: String, Sendable, Hashable {
    case high
    case medium

    public var localizedName: String {
        switch self {
        case .high: return L("高把握 (Bundle ID)", "High (Bundle ID)")
        case .medium: return L("中把握 (名称匹配)", "Medium (Name Match)")
        }
    }
}

public struct AppDeepSignatureProfile: Sendable, Equatable {
    public let primaryBundleID: String?
    public let executableName: String?
    public let displayName: String?
    public let bundleName: String?
    public let embeddedBundleIDs: Set<String>
    public let appGroupIDs: Set<String>

    public init(
        primaryBundleID: String? = nil,
        executableName: String? = nil,
        displayName: String? = nil,
        bundleName: String? = nil,
        embeddedBundleIDs: Set<String> = [],
        appGroupIDs: Set<String> = []
    ) {
        self.primaryBundleID = primaryBundleID
        self.executableName = executableName
        self.displayName = displayName
        self.bundleName = bundleName
        self.embeddedBundleIDs = embeddedBundleIDs
        self.appGroupIDs = appGroupIDs
    }
}

public struct AppRemnantItem: Identifiable, Hashable, Sendable {
    public let id: String
    public let url: URL
    public let relativeDisplayPath: String
    public let category: AppRemnantCategory
    public let sizeBytes: Int64
    public let confidence: AppRemnantConfidence
    public let requiresAdmin: Bool
    public let matchSource: String
    public let sharedWithApps: [String]

    public var isSharedWithOtherApps: Bool { !sharedWithApps.isEmpty }

    public init(
        id: String,
        url: URL,
        relativeDisplayPath: String,
        category: AppRemnantCategory,
        sizeBytes: Int64,
        confidence: AppRemnantConfidence,
        requiresAdmin: Bool = false,
        matchSource: String = "",
        sharedWithApps: [String] = []
    ) {
        self.id = id
        self.url = url
        self.relativeDisplayPath = relativeDisplayPath
        self.category = category
        self.sizeBytes = sizeBytes
        self.confidence = confidence
        self.requiresAdmin = requiresAdmin
        self.matchSource = matchSource
        self.sharedWithApps = sharedWithApps
    }

    public var formattedSize: String {
        ByteCountFormatter.string(fromByteCount: sizeBytes, countStyle: .file)
    }
}

public struct AppUninstallPlan: Sendable {
    public let app: InstalledAppEntry
    public let remnants: [AppRemnantItem]
    public let totalBytes: Int64
    public let isAppRunning: Bool

    public init(app: InstalledAppEntry, remnants: [AppRemnantItem], totalBytes: Int64, isAppRunning: Bool) {
        self.app = app
        self.remnants = remnants
        self.totalBytes = totalBytes
        self.isAppRunning = isAppRunning
    }
}

public struct AppUninstallResult: Sendable {
    public let trashedCount: Int
    public let freedBytes: Int64
    public let trashedURLs: [URL]
    public let errors: [String]

    public init(trashedCount: Int, freedBytes: Int64, trashedURLs: [URL], errors: [String]) {
        self.trashedCount = trashedCount
        self.freedBytes = freedBytes
        self.trashedURLs = trashedURLs
        self.errors = errors
    }
}

/// 原生安全应用卸载与残留扫描服务（零硬删除，100% 走 FileOperationQueue 废纸篓支持 ⌘Z 撤销）
public final class AppUninstallerService: Sendable {
    public static let shared = AppUninstallerService()

    public static let prismBundleIdentifier = "com.nickel9740.prism"

    /// 名称模糊匹配停用词表：防止通用短词导致误删无关目录
    public static let nameMatchStopwords: Set<String> = [
        "app", "apps", "data", "test", "sync", "mail", "notes", "music",
        "cache", "helper", "agent", "files", "tools", "prism",
        "code", "chat", "time", "file", "link", "text", "book", "core", "desk", "home", "work",
        "apple", "system", "finder", "safari", "library", "default",
        "config", "common", "shared", "store", "cloud", "drive",
        "media", "video", "audio", "photo", "image", "studio",
        "client", "server", "player", "viewer", "reader", "editor",
        "update", "updater", "install", "installer",
        "actions", "shortcuts", "settings", "plugins", "extensions", "services", "scripts", "browser", "history"
    ]

    private final class ProfileCacheBox: @unchecked Sendable {
        private let lock = NSLock()
        private var storage: [String: (mtime: Int64, profile: AppDeepSignatureProfile)] = [:]

        func get(path: String, mtime: Int64) -> AppDeepSignatureProfile? {
            lock.lock()
            defer { lock.unlock() }
            if let cached = storage[path], cached.mtime == mtime {
                return cached.profile
            }
            return nil
        }

        func set(path: String, mtime: Int64, profile: AppDeepSignatureProfile) {
            lock.lock()
            defer { lock.unlock() }
            if storage.count > 1024 {
                storage.removeAll(keepingCapacity: true)
            }
            storage[path] = (mtime, profile)
        }
    }

    private let profileCacheBox = ProfileCacheBox()

    private init() {}

    // MARK: - 安全保护边界判定

    /// 判断目标 `.app` 是否属于系统受保护应用、只读系统卷或 Prism 自身
    public static func isSystemProtectedApp(url: URL, bundleIdentifier: String? = nil) -> Bool {
        let stdPath = url.standardizedFileURL.path
        let resolvedPath = url.resolvingSymlinksInPath().standardizedFileURL.path
        let protectedPrefixes = [
            "/System/",
            "/System/Applications/",
            "/System/Cryptexes/",
            "/usr/",
            "/bin/",
            "/sbin/"
        ]
        if protectedPrefixes.contains(where: { stdPath.hasPrefix($0) || resolvedPath.hasPrefix($0) }) {
            return true
        }
        let resolvedBid = (bundleIdentifier ?? readAppBundleMetadata(at: url).bundleIdentifier)?
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
        if let bid = resolvedBid {
            if bid == prismBundleIdentifier {
                return true
            }
            if let mainBid = Bundle.main.bundleIdentifier?.lowercased(), !mainBid.isEmpty, bid == mainBid {
                return true
            }
        }
        if let vals = try? url.resourceValues(forKeys: [.volumeIsReadOnlyKey]), vals.volumeIsReadOnly == true {
            return true
        }
        return false
    }

    /// 判断是否为符号链接（使用 lstat，不跟随链接、不触发云盘水合）
    public static func isSymlink(at url: URL) -> Bool {
        var st = stat()
        guard lstat(url.path, &st) == 0 else { return false }
        return (st.st_mode & S_IFMT) == S_IFLNK
    }

    /// 判断路径是否为受保护的根目录（`~`、`~/Library`、XDG、`/Users/Shared`、`/Library/*` 等全部根目录本身）
    public static func isProtectedLibraryRoot(_ url: URL, libraryRoot: URL? = nil, homeRoot: URL? = nil) -> Bool {
        let home = (homeRoot ?? FileManager.default.homeDirectoryForCurrentUser).standardizedFileURL.path
        let libRoot = (libraryRoot ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library")).standardizedFileURL.path
        let target = url.standardizedFileURL.path
        let staticProtected: Set<String> = [
            "/", home, libRoot, "/Applications", "/Library",
            "/Users", "/Users/Shared",
            "/private/var/db/receipts", "/var/db/receipts",
            (home as NSString).appendingPathComponent(".config"),
            (home as NSString).appendingPathComponent(".local"),
            (home as NSString).appendingPathComponent(".local/share"),
            (home as NSString).appendingPathComponent(".cache")
        ]
        if staticProtected.contains(target) {
            return true
        }
        for cat in AppRemnantCategory.userLibraryCategories {
            let catRoot = (libRoot as NSString).appendingPathComponent(cat.relativeSubpath)
            if target == catRoot { return true }
        }
        let byHostRoot = ((libRoot as NSString).appendingPathComponent("Preferences") as NSString).appendingPathComponent("ByHost")
        if target == byHostRoot { return true }

        for cat in AppRemnantCategory.systemLibraryCategories {
            let sysRoot = ("/Library" as NSString).appendingPathComponent(cat.relativeSubpath)
            if target == sysRoot { return true }
        }
        if target == "/Library/Audio" { return true }
        return false
    }

    /// 判断路径是否属于系统级 `/Library` 或 `/private/var/db/receipts` 只读定位区
    public static func isSystemReadOnlyLocation(_ url: URL) -> Bool {
        let std = url.standardizedFileURL.path
        return std == "/Library"
            || std.hasPrefix("/Library/")
            || std == "/private/var/db/receipts"
            || std.hasPrefix("/private/var/db/receipts/")
            || std == "/var/db/receipts"
            || std.hasPrefix("/var/db/receipts/")
    }

    /// 快速校验一个 `.app` URL 是否允许在右键菜单或卸载器中显示卸载入口（支持合法符号链接 `.app`）
    public static func canUninstallApp(at url: URL) -> Bool {
        guard url.pathExtension.lowercased() == "app" else { return false }
        guard !CloudGuard.isDatalessOrSymlinkTargetDataless(url) else { return false }
        guard !isSystemProtectedApp(url: url) else { return false }
        var lst = stat()
        guard lstat(url.path, &lst) == 0 else { return false }
        let ftype = lst.st_mode & S_IFMT
        if ftype == S_IFDIR {
            return true
        }
        if ftype == S_IFLNK {
            let resolved = url.resolvingSymlinksInPath().standardizedFileURL
            guard resolved.pathExtension.lowercased() == "app" else { return false }
            var st = stat()
            guard stat(resolved.path, &st) == 0, (st.st_mode & S_IFMT) == S_IFDIR else { return false }
            guard !isSystemProtectedApp(url: resolved) else { return false }
            return true
        }
        return false
    }

    // MARK: - 应用发现（有界递归 + 安全符号链接支持）

    /// 扫描 `/Applications`、`~/Applications` 及可选自定义目录中的第三方已安装应用（有界递归 maxDepth = 3，绝不钻入 `.app` 内部）
    public func discoverInstalledApps(
        searchDirectories: [(URL, AppSourceScope)]? = nil,
        customDirectories: [URL] = []
    ) -> [InstalledAppEntry] {
        let fm = FileManager.default
        var roots: [(URL, AppSourceScope)] = searchDirectories ?? [
            (URL(fileURLWithPath: "/Applications", isDirectory: true), .systemApplications),
            (fm.homeDirectoryForCurrentUser.appendingPathComponent("Applications", isDirectory: true), .userApplications)
        ]

        var existingRootPaths = Set(roots.map { $0.0.standardizedFileURL.path })
        for customDir in customDirectories {
            let std = customDir.standardizedFileURL
            if existingRootPaths.insert(std.path).inserted {
                roots.append((std, .custom))
            }
        }

        let maxDepth = 3
        var seenPaths = Set<String>()
        var results: [InstalledAppEntry] = []

        func walk(directory: URL, scope: AppSourceScope, depth: Int) {
            guard depth <= maxDepth else { return }
            guard !Task.isCancelled else { return }
            guard !Self.isSymlink(at: directory),
                  !CloudGuard.isDatalessOrSymlinkTargetDataless(directory),
                  let children = try? fm.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles]) else {
                return
            }

            for child in children {
                if Task.isCancelled { return }
                let ext = child.pathExtension.lowercased()
                let stdPath = child.standardizedFileURL.path

                if ext == "app" {
                    guard seenPaths.insert(stdPath).inserted else { continue }
                    if let entry = inspectApp(at: child, scope: scope) {
                        results.append(entry)
                    }
                    // 绝不钻入 .app 包内部
                    continue
                }

                // 仅对非符号链接的普通子目录继续有界递归（允许 Python 3.12 / MyApp 4.2 等含小数点目录，仅跳过包目录）
                guard depth < maxDepth else { continue }
                let excludedPackageExts: Set<String> = [
                    "framework", "bundle", "pkg", "mpkg", "xcodeproj", "xcworkspace",
                    "kext", "plugin", "prefpane", "rtfd", "photoslibrary", "appex"
                ]
                guard !excludedPackageExts.contains(ext) else { continue }
                var st = stat()
                guard lstat(child.path, &st) == 0, (st.st_mode & S_IFMT) == S_IFDIR else { continue }
                let isPackageDir = (try? child.resourceValues(forKeys: [.isPackageKey]).isPackage) ?? false
                guard !isPackageDir else { continue }
                guard !CloudGuard.isDatalessOrSymlinkTargetDataless(child) else { continue }
                walk(directory: child, scope: scope, depth: depth + 1)
            }
        }

        for (dir, scope) in roots {
            if Task.isCancelled { return results }
            walk(directory: dir, scope: scope, depth: 1)
        }

        return results.sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
    }

    /// 检查单个 `.app`（支持普通包目录与合法符号链接 `.app`）并构建 `InstalledAppEntry`
    public func inspectApp(at url: URL, scope: AppSourceScope? = nil) -> InstalledAppEntry? {
        guard url.pathExtension.lowercased() == "app" else { return nil }
        var lst = stat()
        guard lstat(url.path, &lst) == 0 else { return nil }
        let fileType = lst.st_mode & S_IFMT

        let isSymlinkApp: Bool
        let metadataTargetURL: URL
        if fileType == S_IFDIR {
            isSymlinkApp = false
            metadataTargetURL = url
        } else if fileType == S_IFLNK {
            isSymlinkApp = true
            let resolved = url.resolvingSymlinksInPath().standardizedFileURL
            guard resolved.pathExtension.lowercased() == "app" else { return nil }
            var st = stat()
            guard stat(resolved.path, &st) == 0, (st.st_mode & S_IFMT) == S_IFDIR else { return nil }
            metadataTargetURL = resolved
        } else {
            return nil
        }

        guard !CloudGuard.isDatalessOrSymlinkTargetDataless(url) else { return nil }
        if isSymlinkApp {
            guard !CloudGuard.isDatalessOrSymlinkTargetDataless(metadataTargetURL) else { return nil }
        }

        let meta = Self.readAppBundleMetadata(at: metadataTargetURL)
        if Self.isSystemProtectedApp(url: url, bundleIdentifier: meta.bundleIdentifier) { return nil }
        if isSymlinkApp && Self.isSystemProtectedApp(url: metadataTargetURL, bundleIdentifier: meta.bundleIdentifier) { return nil }

        let version = FileItem.bundleVersionInfo(for: metadataTargetURL)?.displayString ?? ""
        let sizeBytes: Int64
        if isSymlinkApp {
            sizeBytes = Int64(lst.st_size)
        } else {
            let fastSize = PackageSizeCache.shared.fastLookup(for: url)
            sizeBytes = fastSize?.physical ?? fastSize?.logical ?? 0
        }

        let running: Bool
        if let bid = meta.bundleIdentifier, !bid.isEmpty {
            running = !NSRunningApplication.runningApplications(withBundleIdentifier: bid).isEmpty
        } else {
            running = false
        }

        let resolvedScope: AppSourceScope
        if let scope {
            resolvedScope = scope
        } else {
            let stdPath = url.standardizedFileURL.path
            let userAppsPath = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Applications").standardizedFileURL.path
            if stdPath.hasPrefix("/Applications/") {
                resolvedScope = .systemApplications
            } else if stdPath.hasPrefix(userAppsPath + "/") {
                resolvedScope = .userApplications
            } else {
                resolvedScope = .custom
            }
        }

        let fallbackName = url.deletingPathExtension().lastPathComponent
        let displayName = (meta.displayName?.isEmpty == false) ? meta.displayName! : fallbackName

        return InstalledAppEntry(
            id: url.standardizedFileURL.path,
            url: url.standardizedFileURL,
            name: displayName,
            bundleIdentifier: meta.bundleIdentifier,
            versionString: version,
            sizeBytes: sizeBytes,
            sourceScope: resolvedScope,
            isRunning: running,
            isSystemProtected: false,
            isSymlink: isSymlinkApp
        )
    }

    // MARK: - 深度签名档案提取（内嵌子包 Bundle ID + Entitlements App Groups）

    private static let genericEmbeddedPrefixes: [String] = [
        "com.apple.dt.", "com.apple.security.", "com.apple.foundation.", "com.apple.swift.",
        "com.apple.corefoundation", "com.apple.xcode.",
        "org.sparkle-project.", "com.github.electron.", "org.chromium.", "io.sentry."
    ]

    private static let embeddedBundleExtensions: Set<String> = [
        "app", "appex", "xpc", "plugin", "qlgenerator", "mdimporter"
    ]

    /// 深度解析 `.app` 的主 Info.plist、SMPrivilegedExecutables、内嵌子包 Bundle ID 以及代码签名 Entitlements 中的 App Groups
    public func extractDeepSignatureProfile(for appURL: URL) -> AppDeepSignatureProfile {
        let fm = FileManager.default
        let resolvedAppURL: URL
        if Self.isSymlink(at: appURL) {
            resolvedAppURL = appURL.resolvingSymlinksInPath().standardizedFileURL
        } else {
            resolvedAppURL = appURL.standardizedFileURL
        }
        guard !CloudGuard.isDatalessOrSymlinkTargetDataless(resolvedAppURL) else {
            return AppDeepSignatureProfile()
        }

        var st = stat()
        guard lstat(resolvedAppURL.path, &st) == 0, (st.st_mode & S_IFMT) == S_IFDIR else {
            return AppDeepSignatureProfile()
        }
        let mtimeKey = Int64(st.st_mtimespec.tv_sec)

        if let cached = profileCacheBox.get(path: resolvedAppURL.path, mtime: mtimeKey) {
            return cached
        }

        let mainInfo = Self.readFullInfoPlist(at: resolvedAppURL)
        let primaryBid = (mainInfo?["CFBundleIdentifier"] as? String)?
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
        let execName = (mainInfo?["CFBundleExecutable"] as? String)?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let dispName = (mainInfo?["CFBundleDisplayName"] as? String)?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let bName = (mainInfo?["CFBundleName"] as? String)?
            .trimmingCharacters(in: .whitespacesAndNewlines)

        var embeddedIDs = Set<String>()
        if let smDict = mainInfo?["SMPrivilegedExecutables"] as? [String: Any] {
            for key in smDict.keys {
                let norm = key.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                if Self.isValidEmbeddedBundleID(norm, excludingPrimary: primaryBid) {
                    embeddedIDs.insert(norm)
                }
            }
        }

        var groupIDs = Self.extractAppGroupsFromSignature(at: resolvedAppURL)

        let contentsURL = resolvedAppURL.appendingPathComponent("Contents", isDirectory: true)
        let scanRoots = ["PlugIns", "XPCServices", "Library/LoginItems", "Helpers", "Frameworks"]
        var visitedBundles = 0
        let maxVisitedBundles = 256
        var entitlementInspected = 0
        let maxEntitlementInspected = 32

        func walkEmbedded(in dir: URL, depth: Int) {
            guard depth <= 5, visitedBundles < maxVisitedBundles else { return }
            guard !Self.isSymlink(at: dir),
                  !CloudGuard.isDatalessOrSymlinkTargetDataless(dir),
                  let items = try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles]) else {
                return
            }
            for item in items {
                if Task.isCancelled || visitedBundles >= maxVisitedBundles { return }
                guard !Self.isSymlink(at: item),
                      !CloudGuard.isDatalessOrSymlinkTargetDataless(item) else { continue }
                var cst = stat()
                guard lstat(item.path, &cst) == 0, (cst.st_mode & S_IFMT) == S_IFDIR else { continue }
                let ext = item.pathExtension.lowercased()
                if Self.embeddedBundleExtensions.contains(ext) {
                    visitedBundles += 1
                    if let subInfo = Self.readFullInfoPlist(at: item),
                       let rawBid = subInfo["CFBundleIdentifier"] as? String {
                        let norm = rawBid.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                        if Self.isValidEmbeddedBundleID(norm, excludingPrimary: primaryBid) {
                            embeddedIDs.insert(norm)
                        }
                    }
                    if (ext == "appex" || ext == "xpc"), entitlementInspected < maxEntitlementInspected {
                        entitlementInspected += 1
                        let subGroups = Self.extractAppGroupsFromSignature(at: item)
                        groupIDs.formUnion(subGroups)
                    }
                } else if depth < 5 {
                    walkEmbedded(in: item, depth: depth + 1)
                }
            }
        }

        for rel in scanRoots {
            let sub = contentsURL.appendingPathComponent(rel, isDirectory: true)
            walkEmbedded(in: sub, depth: 1)
        }

        let profile = AppDeepSignatureProfile(
            primaryBundleID: primaryBid?.isEmpty == false ? primaryBid : nil,
            executableName: execName?.isEmpty == false ? execName : nil,
            displayName: dispName?.isEmpty == false ? dispName : nil,
            bundleName: bName?.isEmpty == false ? bName : nil,
            embeddedBundleIDs: embeddedIDs,
            appGroupIDs: groupIDs
        )

        profileCacheBox.set(path: resolvedAppURL.path, mtime: mtimeKey, profile: profile)

        return profile
    }

    private static func isValidEmbeddedBundleID(_ norm: String, excludingPrimary primary: String?) -> Bool {
        guard norm.count >= 4, norm.contains(".") else { return false }
        if let primary, norm == primary { return false }
        for prefix in genericEmbeddedPrefixes where norm.hasPrefix(prefix) {
            return false
        }
        return true
    }

    private static func readFullInfoPlist(at bundleURL: URL) -> [String: Any]? {
        let candidates = [
            bundleURL.appendingPathComponent("Contents/Info.plist"),
            bundleURL.appendingPathComponent("Info.plist")
        ]
        for plistURL in candidates {
            var st = stat()
            guard lstat(plistURL.path, &st) == 0,
                  (st.st_mode & S_IFMT) == S_IFREG,
                  (st.st_flags & UInt32(SF_DATALESS)) == 0,
                  let data = try? Data(contentsOf: plistURL, options: [.mappedIfSafe]),
                  let dict = try? PropertyListSerialization.propertyList(from: data, options: [], format: nil) as? [String: Any] else {
                continue
            }
            return dict
        }
        return nil
    }

    private static func extractAppGroupsFromSignature(at bundleURL: URL) -> Set<String> {
        var staticCode: SecStaticCode?
        guard SecStaticCodeCreateWithPath(bundleURL as CFURL, SecCSFlags(), &staticCode) == errSecSuccess,
              let code = staticCode else {
            return []
        }
        var infoCF: CFDictionary?
        let flags = SecCSFlags(rawValue: kSecCSRequirementInformation | kSecCSSigningInformation)
        guard SecCodeCopySigningInformation(code, flags, &infoCF) == errSecSuccess,
              let info = infoCF as? [String: Any],
              let entitlements = info[kSecCodeInfoEntitlementsDict as String] as? [String: Any],
              let groups = entitlements["com.apple.security.application-groups"] as? [String] else {
            return []
        }
        var out = Set<String>()
        for g in groups {
            let norm = g.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            if norm.count >= 4 {
                out.insert(norm)
            }
        }
        return out
    }

    private static func isUUIDFolderName(_ name: String) -> Bool {
        guard name.count == 36 else { return false }
        return UUID(uuidString: name) != nil
    }

    private static func readContainerMetadataIdentifier(at containerDir: URL) -> String? {
        let metaURL = containerDir.appendingPathComponent(".com.apple.containermanagerd.metadata.plist")
        var st = stat()
        guard lstat(metaURL.path, &st) == 0,
              (st.st_mode & S_IFMT) == S_IFREG,
              (st.st_flags & UInt32(SF_DATALESS)) == 0,
              !CloudGuard.isDatalessOrSymlinkTargetDataless(metaURL),
              let data = try? Data(contentsOf: metaURL, options: [.mappedIfSafe]),
              let dict = try? PropertyListSerialization.propertyList(from: data, options: [], format: nil) as? [String: Any],
              let identifier = dict["MCMMetadataIdentifier"] as? String else {
            return nil
        }
        let norm = identifier.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return norm.isEmpty ? nil : norm
    }

    // MARK: - 残留扫描（用户级可清理 + 二级厂商目录 + UUID 容器反查 + XDG/Shared + 系统级 /Library 只读定位）

    /// 扫描指定应用的关联残留文件（严禁跨符号链接与触发 iCloud 下载；系统级 `/Library/*` 一律标 `requiresAdmin = true` 仅定位不删）
    public func scanRemnants(
        for app: InstalledAppEntry,
        allInstalledApps: [InstalledAppEntry] = [],
        libraryRoot: URL? = nil,
        homeRoot: URL? = nil,
        systemLibraryRoot: URL? = nil,
        includeSystemLocations: Bool = true
    ) -> [AppRemnantItem] {
        let fm = FileManager.default
        let resolvedHome = (homeRoot ?? fm.homeDirectoryForCurrentUser).standardizedFileURL
        let libRoot = (libraryRoot ?? resolvedHome.appendingPathComponent("Library", isDirectory: true)).standardizedFileURL
        guard !Self.isSymlink(at: libRoot),
              !CloudGuard.isDatalessOrSymlinkTargetDataless(libRoot) else {
            return []
        }

        let profile = extractDeepSignatureProfile(for: app.url)
        let normalizedBid = (app.bundleIdentifier ?? profile.primaryBundleID)?
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
        let normalizedName = Self.normalizedAppName(app.name)
        let bundleFolderName = Self.normalizedAppName(app.url.deletingPathExtension().lastPathComponent)
        let execNormName = profile.executableName.map { Self.normalizedAppName($0) } ?? ""

        var candidateNames: [String] = []
        for n in [normalizedName, bundleFolderName, execNormName] {
            if n.count >= 4, !Self.nameMatchStopwords.contains(n), !candidateNames.contains(n) {
                candidateNames.append(n)
            }
            let compact = n.replacingOccurrences(of: " ", with: "")
            if compact != n, compact.count >= 6, !Self.nameMatchStopwords.contains(compact), !candidateNames.contains(compact) {
                candidateNames.append(compact)
            }
        }

        // 跨应用共享组件冲突检测：为其他已安装应用惰性检查是否共享内嵌组件或 App Group
        var sharedOwnersByID: [String: Set<String>] = [:]
        if !allInstalledApps.isEmpty && (!profile.embeddedBundleIDs.isEmpty || !profile.appGroupIDs.isEmpty) {
            let targetStdPath = app.url.standardizedFileURL.path
            let targetVendorPrefixes: Set<String> = {
                var out = Set<String>()
                var seeds: [String] = []
                if let bid = normalizedBid { seeds.append(bid) }
                seeds.append(contentsOf: profile.embeddedBundleIDs)
                seeds.append(contentsOf: profile.appGroupIDs)
                for raw in seeds {
                    var s = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                    if s.hasPrefix("group.") {
                        s = String(s.dropFirst("group.".count))
                    }
                    var parts = s.split(separator: ".")
                    if parts.count >= 3,
                       parts[0].count == 10,
                       parts[0].allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber) }) {
                        parts.removeFirst()
                    }
                    if parts.count >= 2 {
                        out.insert("\(parts[0]).\(parts[1]).")
                    }
                }
                return out
            }()
            let targetParentDir = app.url.deletingLastPathComponent().standardizedFileURL.path
            let userAppsDir = FileManager.default.homeDirectoryForCurrentUser
                .appendingPathComponent("Applications")
                .standardizedFileURL.path
            let allowSameDirMatch = targetParentDir != "/Applications" && targetParentDir != userAppsDir

            for other in allInstalledApps {
                if Task.isCancelled { break }
                let otherStdPath = other.url.standardizedFileURL.path
                if otherStdPath == targetStdPath { continue }
                if let bid = normalizedBid,
                   let obid = other.bundleIdentifier?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
                   bid == obid {
                    continue
                }
                let otherBid = other.bundleIdentifier?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() ?? ""
                let sameVendor = !otherBid.isEmpty && targetVendorPrefixes.contains { otherBid.hasPrefix($0) }
                let sameDir = allowSameDirMatch && other.url.deletingLastPathComponent().standardizedFileURL.path == targetParentDir
                guard sameVendor || sameDir else { continue }

                let otherProfile = extractDeepSignatureProfile(for: other.url)
                let sharedEmbedded = profile.embeddedBundleIDs.intersection(otherProfile.embeddedBundleIDs)
                let sharedGroups = profile.appGroupIDs.intersection(otherProfile.appGroupIDs)
                for sid in sharedEmbedded.union(sharedGroups) {
                    sharedOwnersByID[sid, default: []].insert(other.name)
                }
                if let otherPrimary = otherProfile.primaryBundleID, profile.embeddedBundleIDs.contains(otherPrimary) {
                    sharedOwnersByID[otherPrimary, default: []].insert(other.name)
                }
            }
        }

        var results: [AppRemnantItem] = []
        var seenPaths = Set<String>()

        func appendMatch(
            url stdChild: URL,
            relDisplay: String,
            category: AppRemnantCategory,
            confidence: AppRemnantConfidence,
            matchSource: String,
            matchedSharedKey: String?,
            forceRequiresAdmin: Bool,
            checkWritableForAdmin: Bool
        ) {
            guard seenPaths.insert(stdChild.path).inserted else { return }
            let requiresAdmin: Bool
            if forceRequiresAdmin {
                requiresAdmin = true
            } else if checkWritableForAdmin {
                requiresAdmin = !fm.isWritableFile(atPath: stdChild.path)
            } else {
                requiresAdmin = false
            }
            let sharedApps: [String]
            if let key = matchedSharedKey, let owners = sharedOwnersByID[key], !owners.isEmpty {
                sharedApps = owners.sorted()
            } else {
                sharedApps = []
            }
            let sizeBytes = Self.measureEntrySize(at: stdChild)
            results.append(AppRemnantItem(
                id: stdChild.path,
                url: stdChild,
                relativeDisplayPath: relDisplay,
                category: category,
                sizeBytes: sizeBytes,
                confidence: confidence,
                requiresAdmin: requiresAdmin,
                matchSource: matchSource,
                sharedWithApps: sharedApps
            ))
        }

        func scanDirectory(
            _ dir: URL,
            category: AppRemnantCategory,
            displayPrefix: String,
            strictXDGMatch: Bool = false,
            allowSecondLevelVendorScan: Bool = false,
            allowUUIDContainerLookup: Bool = false,
            forceRequiresAdmin: Bool = false,
            checkWritableForAdmin: Bool = false
        ) {
            guard !Self.isSymlink(at: dir),
                  !CloudGuard.isDatalessOrSymlinkTargetDataless(dir),
                  let children = try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles]) else {
                return
            }

            let rootPrefix = dir.standardizedFileURL.path.hasSuffix("/")
                ? dir.standardizedFileURL.path
                : (dir.standardizedFileURL.path + "/")

            for child in children {
                if Task.isCancelled { return }
                let stdChild = child.standardizedFileURL
                guard stdChild.path.hasPrefix(rootPrefix) else { continue }
                guard !Self.isProtectedLibraryRoot(stdChild, libraryRoot: libRoot, homeRoot: resolvedHome) else { continue }
                guard !Self.isSymlink(at: stdChild) else { continue }
                guard !CloudGuard.isDatalessOrSymlinkTargetDataless(stdChild) else { continue }

                let fileName = stdChild.lastPathComponent
                if strictXDGMatch {
                    if let conf = Self.strictMatchConfidence(
                        entryName: fileName,
                        bundleIdentifier: normalizedBid,
                        candidateNames: candidateNames
                    ) {
                        appendMatch(
                            url: stdChild,
                            relDisplay: "\(displayPrefix)/\(fileName)",
                            category: category,
                            confidence: conf,
                            matchSource: conf == .high ? L("Bundle ID", "Bundle ID") : L("名称匹配", "Name Match"),
                            matchedSharedKey: nil,
                            forceRequiresAdmin: forceRequiresAdmin,
                            checkWritableForAdmin: checkWritableForAdmin
                        )
                    }
                    continue
                }

                if let detail = Self.matchDetail(
                    entryName: fileName,
                    primaryBundleID: normalizedBid,
                    embeddedBundleIDs: profile.embeddedBundleIDs,
                    appGroupIDs: profile.appGroupIDs,
                    candidateNames: candidateNames
                ) {
                    appendMatch(
                        url: stdChild,
                        relDisplay: "\(displayPrefix)/\(fileName)",
                        category: category,
                        confidence: detail.confidence,
                        matchSource: detail.source,
                        matchedSharedKey: detail.sharedKey,
                        forceRequiresAdmin: forceRequiresAdmin,
                        checkWritableForAdmin: checkWritableForAdmin
                    )
                    continue
                }

                // UUID 沙盒容器元数据反查
                if allowUUIDContainerLookup, Self.isUUIDFolderName(fileName) {
                    var cst = stat()
                    if lstat(stdChild.path, &cst) == 0, (cst.st_mode & S_IFMT) == S_IFDIR,
                       let metaID = Self.readContainerMetadataIdentifier(at: stdChild) {
                        if let bid = normalizedBid, metaID == bid {
                            appendMatch(
                                url: stdChild,
                                relDisplay: "\(displayPrefix)/\(fileName)",
                                category: category,
                                confidence: .high,
                                matchSource: L("容器元数据", "Container Metadata"),
                                matchedSharedKey: nil,
                                forceRequiresAdmin: forceRequiresAdmin,
                                checkWritableForAdmin: checkWritableForAdmin
                            )
                            continue
                        } else if profile.embeddedBundleIDs.contains(metaID) {
                            appendMatch(
                                url: stdChild,
                                relDisplay: "\(displayPrefix)/\(fileName)",
                                category: category,
                                confidence: .high,
                                matchSource: L("容器元数据", "Container Metadata"),
                                matchedSharedKey: metaID,
                                forceRequiresAdmin: forceRequiresAdmin,
                                checkWritableForAdmin: checkWritableForAdmin
                            )
                            continue
                        }
                    }
                }

                // 二级厂商目录有界扫描（仅针对 Application Support / Caches / Logs，绝不匹配第 1 层厂商目录本身）
                if allowSecondLevelVendorScan {
                    var cst = stat()
                    guard lstat(stdChild.path, &cst) == 0, (cst.st_mode & S_IFMT) == S_IFDIR else { continue }
                    let isPkg = (try? stdChild.resourceValues(forKeys: [.isPackageKey]).isPackage) ?? false
                    guard !isPkg else { continue }
                    guard let grandChildren = try? fm.contentsOfDirectory(at: stdChild, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles]),
                          grandChildren.count <= 120 else { continue }
                    let parentPrefix = stdChild.path.hasSuffix("/") ? stdChild.path : (stdChild.path + "/")
                    for grand in grandChildren {
                        if Task.isCancelled { return }
                        let stdGrand = grand.standardizedFileURL
                        guard stdGrand.path.hasPrefix(parentPrefix) else { continue }
                        guard !Self.isSymlink(at: stdGrand) else { continue }
                        guard !CloudGuard.isDatalessOrSymlinkTargetDataless(stdGrand) else { continue }
                        let gName = stdGrand.lastPathComponent
                        if let detail = Self.matchDetail(
                            entryName: gName,
                            primaryBundleID: normalizedBid,
                            embeddedBundleIDs: profile.embeddedBundleIDs,
                            appGroupIDs: profile.appGroupIDs,
                            candidateNames: candidateNames,
                            allowFragmentNameMatch: false
                        ) {
                            appendMatch(
                                url: stdGrand,
                                relDisplay: "\(displayPrefix)/\(fileName)/\(gName)",
                                category: category,
                                confidence: detail.confidence,
                                matchSource: detail.source,
                                matchedSharedKey: detail.sharedKey,
                                forceRequiresAdmin: forceRequiresAdmin,
                                checkWritableForAdmin: checkWritableForAdmin
                            )
                        }
                    }
                }
            }
        }

        // 1. 用户 ~/Library/* 全部 18 类目录 + Preferences/ByHost
        for category in AppRemnantCategory.userLibraryCategories {
            if Task.isCancelled { return results }
            let dir = libRoot.appendingPathComponent(category.relativeSubpath, isDirectory: true)
            let allowVendorL2 = (category == .applicationSupport || category == .caches || category == .logs)
            let allowUUID = (category == .containers)
            scanDirectory(
                dir,
                category: category,
                displayPrefix: "~/Library/\(category.relativeSubpath)",
                allowSecondLevelVendorScan: allowVendorL2,
                allowUUIDContainerLookup: allowUUID
            )
            if category == .preferences {
                let byHostDir = dir.appendingPathComponent("ByHost", isDirectory: true)
                scanDirectory(byHostDir, category: .preferences, displayPrefix: "~/Library/Preferences/ByHost")
            }
        }

        // 2. XDG / Dotfiles（严格匹配防误伤）
        let xdgTargets: [(URL, AppRemnantCategory, String)] = [
            (resolvedHome.appendingPathComponent(".config", isDirectory: true), .xdgConfig, "~/.config"),
            (resolvedHome.appendingPathComponent(".local/share", isDirectory: true), .xdgData, "~/.local/share"),
            (resolvedHome.appendingPathComponent(".cache", isDirectory: true), .xdgCache, "~/.cache")
        ]
        for (dir, cat, prefix) in xdgTargets {
            if Task.isCancelled { return results }
            scanDirectory(dir, category: cat, displayPrefix: prefix, strictXDGMatch: true)
        }

        // 3. /Users/Shared（仅当未指定隔离 libraryRoot 或显式启用系统扫描时）
        if includeSystemLocations && (libraryRoot == nil || systemLibraryRoot != nil) {
            let sharedDir = URL(fileURLWithPath: "/Users/Shared", isDirectory: true)
            scanDirectory(sharedDir, category: .usersShared, displayPrefix: "/Users/Shared", checkWritableForAdmin: true)

            // 4. 系统级 /Library/* + /private/var/db/receipts（一律标 requiresAdmin = true，仅定位不自动删除）
            let sysLib = (systemLibraryRoot ?? URL(fileURLWithPath: "/Library", isDirectory: true)).standardizedFileURL
            for cat in AppRemnantCategory.systemLibraryCategories {
                if Task.isCancelled { return results }
                let dir = sysLib.appendingPathComponent(cat.relativeSubpath, isDirectory: true)
                scanDirectory(dir, category: cat, displayPrefix: "/Library/\(cat.relativeSubpath)", forceRequiresAdmin: true)
            }
            if systemLibraryRoot == nil {
                let receiptsDir = URL(fileURLWithPath: "/private/var/db/receipts", isDirectory: true)
                scanDirectory(receiptsDir, category: .systemReceipts, displayPrefix: "/private/var/db/receipts", forceRequiresAdmin: true)
            }
        }

        return results.sorted { lhs, rhs in
            if lhs.requiresAdmin != rhs.requiresAdmin {
                return !lhs.requiresAdmin
            }
            if lhs.confidence != rhs.confidence {
                return lhs.confidence == .high
            }
            if lhs.sizeBytes != rhs.sizeBytes {
                return lhs.sizeBytes > rhs.sizeBytes
            }
            return lhs.relativeDisplayPath.localizedCaseInsensitiveCompare(rhs.relativeDisplayPath) == .orderedAscending
        }
    }

    /// 构建完整卸载方案（补充精确应用本体体积 + 关联残留 + 运行状态）
    public func buildUninstallPlan(
        for app: InstalledAppEntry,
        allInstalledApps: [InstalledAppEntry] = [],
        libraryRoot: URL? = nil
    ) -> AppUninstallPlan {
        let appSize: Int64
        if app.isSymlink {
            appSize = app.sizeBytes
        } else if app.sizeBytes > 0 {
            appSize = app.sizeBytes
        } else {
            let detailed = PackageSizeCache.shared.computeDirectorySizeDetailed(for: app.url)
            appSize = detailed?.physical ?? detailed?.logical ?? 0
        }
        let running: Bool
        if let bid = app.bundleIdentifier, !bid.isEmpty {
            running = !NSRunningApplication.runningApplications(withBundleIdentifier: bid).isEmpty
        } else {
            running = false
        }
        let updatedApp = InstalledAppEntry(
            id: app.id,
            url: app.url,
            name: app.name,
            bundleIdentifier: app.bundleIdentifier,
            versionString: app.versionString,
            sizeBytes: appSize,
            sourceScope: app.sourceScope,
            isRunning: running,
            isSystemProtected: app.isSystemProtected,
            isSymlink: app.isSymlink
        )
        let remnants = scanRemnants(for: updatedApp, allInstalledApps: allInstalledApps, libraryRoot: libraryRoot)
        let total = appSize + remnants.filter { !$0.requiresAdmin }.reduce(Int64(0)) { $0 + $1.sizeBytes }
        return AppUninstallPlan(app: updatedApp, remnants: remnants, totalBytes: total, isAppRunning: running)
    }

    // MARK: - 安全卸载执行（100% 走废纸篓）

    /// 安全卸载应用与所选残留：先优雅退出运行中进程，再全部通过 `FileOperationQueue.shared.trashItemsBestEffort` 移入废纸篓（支持 ⌘Z 撤销）
    public func uninstall(
        app: InstalledAppEntry,
        selectedRemnants: [AppRemnantItem],
        terminateIfRunning: Bool = true,
        libraryRoot: URL? = nil
    ) -> AppUninstallResult {
        var errors: [String] = []

        // 二次安全校验应用本体
        guard !Self.isSystemProtectedApp(url: app.url, bundleIdentifier: app.bundleIdentifier) else {
            return AppUninstallResult(
                trashedCount: 0,
                freedBytes: 0,
                trashedURLs: [],
                errors: [L("拒绝卸载系统受保护应用或 Prism 自身：\(app.name)", "Refused to uninstall system-protected app or Prism itself: \(app.name)")]
            )
        }
        guard !CloudGuard.isDatalessOrSymlinkTargetDataless(app.url) else {
            return AppUninstallResult(
                trashedCount: 0,
                freedBytes: 0,
                trashedURLs: [],
                errors: [L("跳过云端未下载占位文件：\(app.url.lastPathComponent)", "Skipped cloud dataless placeholder: \(app.url.lastPathComponent)")]
            )
        }

        // 若为符号链接 .app，仅允许移走符号链接本身，并校验真实目标非系统保护应用
        let appIsSymlink = Self.isSymlink(at: app.url)
        if appIsSymlink {
            let resolved = app.url.resolvingSymlinksInPath().standardizedFileURL
            if Self.isSystemProtectedApp(url: resolved, bundleIdentifier: app.bundleIdentifier) {
                return AppUninstallResult(
                    trashedCount: 0,
                    freedBytes: 0,
                    trashedURLs: [],
                    errors: [L("拒绝卸载指向系统受保护应用的符号链接：\(app.name)", "Refused to uninstall symlink pointing to system-protected app: \(app.name)")]
                )
            }
        }

        // 若应用正在运行，优雅请求退出并短暂等待（绝不调用 DispatchQueue.main.sync）
        if terminateIfRunning, let bid = app.bundleIdentifier, !bid.isEmpty {
            let runningApps = NSRunningApplication.runningApplications(withBundleIdentifier: bid)
            if !runningApps.isEmpty {
                for proc in runningApps {
                    _ = proc.terminate()
                }
                let deadline = Date().addingTimeInterval(2.0)
                while Date() < deadline {
                    if NSRunningApplication.runningApplications(withBundleIdentifier: bid).isEmpty {
                        break
                    }
                    Thread.sleep(forTimeInterval: 0.1)
                }
            }
        }

        var targets: [URL] = []
        var seen = Set<String>()
        var expectedFreedBytes: Int64 = 0

        let appStd = app.url.standardizedFileURL
        var appStat = stat()
        if lstat(appStd.path, &appStat) == 0 {
            seen.insert(appStd.path)
            targets.append(appStd)
            if !appIsSymlink {
                expectedFreedBytes += (app.sizeBytes > 0 ? app.sizeBytes : Self.measureEntrySize(at: appStd))
            }
        } else {
            errors.append(L("应用本体不存在或已被移动：\(app.url.lastPathComponent)", "App bundle no longer exists: \(app.url.lastPathComponent)"))
        }

        for remnant in selectedRemnants {
            let std = remnant.url.standardizedFileURL
            // 二次拦截：requiresAdmin 或位于 /Library / receipts 的系统级残留绝不送入废纸篓
            if remnant.requiresAdmin || Self.isSystemReadOnlyLocation(std) {
                errors.append(L("已跳过需管理员权限的系统目录残留（请右键定位手动处理）：\(remnant.relativeDisplayPath)", "Skipped admin-protected system remnant (reveal to manage manually): \(remnant.relativeDisplayPath)"))
                continue
            }
            if Self.isProtectedLibraryRoot(std, libraryRoot: libraryRoot) {
                errors.append(L("已拦截受保护目录：\(remnant.relativeDisplayPath)", "Blocked protected directory: \(remnant.relativeDisplayPath)"))
                continue
            }
            if Self.isSymlink(at: std) || CloudGuard.isDatalessOrSymlinkTargetDataless(std) {
                continue
            }
            guard FileManager.default.fileExists(atPath: std.path) else { continue }
            guard seen.insert(std.path).inserted else { continue }
            targets.append(std)
            expectedFreedBytes += remnant.sizeBytes
        }

        guard !targets.isEmpty else {
            return AppUninstallResult(trashedCount: 0, freedBytes: 0, trashedURLs: [], errors: errors)
        }

        let trashOutcome = FileOperationQueue.shared.trashItemsBestEffort(targets)
        errors.append(contentsOf: trashOutcome.errors)

        // 仅统计实际成功移入废纸篓的字节数（若全部成功则直接使用 expectedFreedBytes）
        let actualFreed: Int64
        if trashOutcome.trashedOriginals.count == targets.count {
            actualFreed = expectedFreedBytes
        } else {
            let trashedSet = Set(trashOutcome.trashedOriginals.map { $0.standardizedFileURL.path })
            var sum: Int64 = 0
            if !appIsSymlink && trashedSet.contains(appStd.path) {
                sum += (app.sizeBytes > 0 ? app.sizeBytes : 0)
            }
            for r in selectedRemnants where trashedSet.contains(r.url.standardizedFileURL.path) {
                sum += r.sizeBytes
            }
            actualFreed = sum
        }

        return AppUninstallResult(
            trashedCount: trashOutcome.trashedOriginals.count,
            freedBytes: actualFreed,
            trashedURLs: trashOutcome.trashedOriginals,
            errors: errors
        )
    }

    // MARK: - 精准匹配与元数据辅助

    /// XDG/Dotfiles 专用严格匹配：仅允许高把握 Bundle ID 或 >= 5 字符非停用词的严格全名匹配，防误伤
    public static func strictMatchConfidence(
        entryName: String,
        bundleIdentifier: String?,
        candidateNames: [String]
    ) -> AppRemnantConfidence? {
        let lower = entryName.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !lower.isEmpty else { return nil }
        if let bid = bundleIdentifier?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(), !bid.isEmpty {
            if lower == bid || lower.hasPrefix(bid + ".") {
                return .high
            }
        }
        if lower.hasPrefix("com.apple.") || lower.hasPrefix("group.com.apple.") {
            return nil
        }
        for name in candidateNames {
            guard name.count >= 5, !nameMatchStopwords.contains(name) else { continue }
            if lower == name {
                return .medium
            }
        }
        return nil
    }

    /// 计算单个残留条目名称与目标应用的匹配置信度；不匹配则返回 nil
    public static func matchConfidence(
        entryName: String,
        bundleIdentifier: String?,
        candidateNames: [String],
        allowFragmentMatch: Bool = true
    ) -> AppRemnantConfidence? {
        let lower = entryName.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !lower.isEmpty else { return nil }

        // 1. 高把握：Bundle ID 精确匹配 / 前缀匹配 / Group Container / TeamID 前缀匹配
        if let bid = bundleIdentifier?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(), !bid.isEmpty {
            if lower == bid || lower.hasPrefix(bid + ".") {
                return .high
            }
            if lower == "group." + bid || lower.hasPrefix("group." + bid + ".") {
                return .high
            }
            // Apple TeamID 前缀模式：<10位字母数字>.<bid> 或 <10位字母数字>.group.<bid>
            if let dotIdx = lower.firstIndex(of: ".") {
                let prefix = String(lower[..<dotIdx])
                let rest = String(lower[lower.index(after: dotIdx)...])
                if prefix.count == 10, prefix.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber) }) {
                    if rest == bid || rest.hasPrefix(bid + ".") || rest == "group." + bid || rest.hasPrefix("group." + bid + ".") {
                        return .high
                    }
                }
            }
        }

        // 绝不允许对 com.apple.* 条目做仅凭名称的模糊匹配，避免误伤系统数据
        if lower.hasPrefix("com.apple.") || lower.hasPrefix("group.com.apple.") {
            return nil
        }

        // 2. 中把握：4 字符名仅允许全名精确匹配；>= 5 字符名才允许独立分隔段匹配（均排除停用词）
        let stripped = stripKnownRemnantSuffixes(lower)
        guard !stripped.isEmpty else { return nil }

        let segments = stripped.split { ch in
            ch == "." || ch == "-" || ch == "_" || ch == " "
        }.map(String.init)

        for name in candidateNames {
            guard name.count >= 4, !nameMatchStopwords.contains(name) else { continue }
            if stripped == name {
                return .medium
            }
            guard allowFragmentMatch else { continue }
            if (name.count >= 5 || (name.contains(" ") && name.count >= 6)),
               (stripped.hasPrefix(name + "_") || stripped.hasPrefix(name + "-") || stripped.hasPrefix(name + ".") || stripped.hasPrefix(name + " ")
                || stripped.hasSuffix("." + name) || stripped.hasSuffix("_" + name) || stripped.hasSuffix("-" + name)) {
                return .medium
            }
            if name.count >= 5, segments.contains(name) {
                return .medium
            }
        }
        return nil
    }

    private static func matchesIdentifierPattern(_ lower: String, id: String) -> Bool {
        if lower == id || lower.hasPrefix(id + ".") {
            return true
        }
        if lower == "group." + id || lower.hasPrefix("group." + id + ".") {
            return true
        }
        if let dotIdx = lower.firstIndex(of: ".") {
            let prefix = String(lower[..<dotIdx])
            let rest = String(lower[lower.index(after: dotIdx)...])
            if prefix.count == 10, prefix.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber) }) {
                if rest == id || rest.hasPrefix(id + ".") || rest == "group." + id || rest.hasPrefix("group." + id + ".") {
                    return true
                }
            }
        }
        return false
    }

    private static func matchDetail(
        entryName: String,
        primaryBundleID: String?,
        embeddedBundleIDs: Set<String>,
        appGroupIDs: Set<String>,
        candidateNames: [String],
        allowFragmentNameMatch: Bool = true
    ) -> (confidence: AppRemnantConfidence, source: String, sharedKey: String?)? {
        let lower = entryName.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !lower.isEmpty else { return nil }

        // 1. 主 Bundle ID（最高优先，不记为共享组件）
        if let bid = primaryBundleID?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(), !bid.isEmpty {
            if matchesIdentifierPattern(lower, id: bid) {
                return (.high, L("Bundle ID", "Bundle ID"), nil)
            }
        }

        // 2. Entitlements App Group ID
        for gid in appGroupIDs {
            if lower == gid || lower.hasPrefix(gid + ".") || matchesIdentifierPattern(lower, id: gid) {
                return (.high, L("App Group", "App Group"), gid)
            }
        }

        // 3. 内嵌子包 / 特权助手 Bundle ID
        for ebid in embeddedBundleIDs {
            if matchesIdentifierPattern(lower, id: ebid) {
                return (.high, L("内嵌组件", "Embedded Component"), ebid)
            }
        }

        // 4. 名称匹配（沿用 com.apple.* 安全拦截与边界前/后缀增强；二级厂商目录禁用散词分片）
        if let conf = matchConfidence(
            entryName: entryName,
            bundleIdentifier: nil,
            candidateNames: candidateNames,
            allowFragmentMatch: allowFragmentNameMatch
        ) {
            return (conf, L("名称匹配", "Name Match"), nil)
        }
        return nil
    }

    private static func stripKnownRemnantSuffixes(_ lower: String) -> String {
        let suffixes = [
            ".plist", ".savedstate", ".binarycookies", ".crash", ".log", ".sqlite", ".db", ".bom"
        ]
        var s = lower
        for suffix in suffixes where s.hasSuffix(suffix) {
            s = String(s.dropLast(suffix.count))
        }
        return s
    }

    private static func normalizedAppName(_ raw: String) -> String {
        var name = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if name.lowercased().hasSuffix(".app") {
            name = String(name.dropLast(4))
        }
        return name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }

    private static func readAppBundleMetadata(at appURL: URL) -> (bundleIdentifier: String?, displayName: String?) {
        let plistCandidates = [
            appURL.appendingPathComponent("Contents/Info.plist"),
            appURL.appendingPathComponent("Info.plist")
        ]
        for plistURL in plistCandidates {
            var st = stat()
            guard lstat(plistURL.path, &st) == 0,
                  (st.st_mode & S_IFMT) == S_IFREG,
                  (st.st_flags & UInt32(SF_DATALESS)) == 0,
                  let data = try? Data(contentsOf: plistURL, options: [.mappedIfSafe]),
                  let dict = try? PropertyListSerialization.propertyList(from: data, options: [], format: nil) as? [String: Any] else {
                continue
            }
            let bid = (dict["CFBundleIdentifier"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
            let display = (dict["CFBundleDisplayName"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
                ?? (dict["CFBundleName"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
            return (bid?.isEmpty == false ? bid : nil, display?.isEmpty == false ? display : nil)
        }
        return (nil, nil)
    }

    private static func measureEntrySize(at url: URL) -> Int64 {
        var st = stat()
        guard lstat(url.path, &st) == 0 else { return 0 }
        let fileType = st.st_mode & S_IFMT
        if fileType == S_IFREG {
            return Int64(st.st_size)
        }
        if fileType == S_IFDIR {
            let detailed = PackageSizeCache.shared.computeDirectorySizeDetailed(for: url)
            return detailed?.physical ?? detailed?.logical ?? 0
        }
        return 0
    }
}
