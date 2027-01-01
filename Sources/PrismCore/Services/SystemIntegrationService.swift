import Foundation
import AppKit
import UniformTypeIdentifiers

/// macOS 系统原生生态集成服务：
/// - 动态查询「打开方式」App 列表（NSWorkspace LaunchServices，自动跟随系统已装 App）
/// - 原生 AirDrop / NSSharingServicePicker / LocalSend 开源局域网分享
/// - 原生 ditto 无损 ZIP 压缩与复制副本
/// - 系统快速操作（~/Library/Services/*.workflow）与快捷指令（macOS Shortcuts）调用
public enum SystemIntegrationService {

    // MARK: - 可逆系统默认文件浏览器（纯用户级 NSFileViewer + UTType.folder，零 Root 零残留）
    public static let prismBundleIdentifier = "com.nickel9740.prism"
    private static let systemNativeViewerBundleID = "com.apple.finder"
    private static let nsFileViewerKey = "NSFileViewer" as CFString

    /// 读取当前用户全局偏好中的 NSFileViewer Bundle ID（nil 表示系统原生默认）
    public static func currentFileViewerBundleID() -> String? {
        CFPreferencesCopyValue(
            nsFileViewerKey,
            kCFPreferencesAnyApplication,
            kCFPreferencesCurrentUser,
            kCFPreferencesAnyHost
        ) as? String
    }

    /// 检查当前是否已将指定 Bundle ID 设为系统默认文件浏览器
    public static func isDefaultFileBrowserActive(bundleIdentifier: String = prismBundleIdentifier) -> Bool {
        currentFileViewerBundleID() == bundleIdentifier
    }

    /// 开启或关闭系统默认文件浏览器接管（纯用户级偏好，随时可一键零残留恢复）
    /// - Parameters:
    /// - enabled: true 表示接管 NSFileViewer 与文件夹打开处理；false 表示清除覆写并恢复系统原生默认
    /// - bundleIdentifier: 目标应用 Bundle ID（默认 Prism）
    /// - updateFolderHandler: 是否同步更新 LaunchServices 中 UTType.folder 的默认处理程序
    @discardableResult
    public static func setAsDefaultFileBrowser(
        _ enabled: Bool,
        bundleIdentifier: String = prismBundleIdentifier,
        updateFolderHandler: Bool = true
    ) -> Bool {
        let value: CFPropertyList? = enabled ? (bundleIdentifier as CFString) : nil
        CFPreferencesSetValue(
            nsFileViewerKey,
            value,
            kCFPreferencesAnyApplication,
            kCFPreferencesCurrentUser,
            kCFPreferencesAnyHost
        )
        CFPreferencesSynchronize(
            kCFPreferencesAnyApplication,
            kCFPreferencesCurrentUser,
            kCFPreferencesAnyHost
        )

        if updateFolderHandler {
            let targetAppURL: URL?
            if enabled {
                if Bundle.main.bundleURL.pathExtension.lowercased() == "app" {
                    targetAppURL = Bundle.main.bundleURL
                } else {
                    targetAppURL = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleIdentifier)
                }
            } else {
                targetAppURL = NSWorkspace.shared.urlForApplication(withBundleIdentifier: systemNativeViewerBundleID)
            }
            if let appURL = targetAppURL {
                Task {
                    try? await NSWorkspace.shared.setDefaultApplication(at: appURL, toOpen: .folder)
                }
            }
        }
        return true
    }

    /// 一键恢复系统原生默认文件浏览器（清除 NSFileViewer 覆写并恢复 UTType.folder）
    public static func restoreSystemDefaultFileViewer() {
        _ = setAsDefaultFileBrowser(false)
    }

    /// 在系统原生文件浏览器中显示目标文件/目录（当 Prism 已接管 NSFileViewer 时显式指向系统原生应用，避免自循环）
    public static func revealInSystemNativeFileViewer(urls: [URL]) {
        guard !urls.isEmpty else { return }
        if !isDefaultFileBrowserActive() {
            NSWorkspace.shared.activateFileViewerSelecting(urls)
            return
        }
        let paths = urls.map(\.path)
        let nativeID = systemNativeViewerBundleID
        DispatchQueue.global(qos: .userInitiated).async {
            _ = ToolLocator.run(
                executable: "/usr/bin/open",
                arguments: ["-b", nativeID, "-R", "--"] + paths,
                timeoutSeconds: 10.0
            )
        }
    }

    /// 在系统 Terminal.app 中打开指定目录（直接走 NSWorkspace LaunchServices，零子进程派生、零僵尸风险）
    public static func openInSystemTerminal(directory: URL) {
        let targetDir: URL
        var isDir: ObjCBool = false
        if FileManager.default.fileExists(atPath: directory.path, isDirectory: &isDir), !isDir.boolValue {
            targetDir = directory.deletingLastPathComponent()
        } else {
            targetDir = directory
        }
        let terminalAppURL = NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.apple.Terminal")
            ?? URL(fileURLWithPath: "/System/Applications/Utilities/Terminal.app")
        let config = NSWorkspace.OpenConfiguration()
        NSWorkspace.shared.open([targetDir], withApplicationAt: terminalAppURL, configuration: config, completionHandler: nil)
    }

    public struct OpenWithApp: Sendable {
        public let appURL: URL
        public let displayName: String
        public let isDefault: Bool
    }

    public struct QuickActionItem: Sendable, Equatable {
        public let title: String
        public let kind: Kind
        public let pathOrName: String
        public let acceptedUTIs: [String]
        public let shortcutID: String?
        public let isShortcutService: Bool
        public let appName: String?
        public let appPath: String?

        public enum Kind: Sendable, Equatable {
            case automatorWorkflow
            case shortcut
            case appService
        }

        public init(
            title: String,
            kind: Kind,
            pathOrName: String,
            acceptedUTIs: [String] = [],
            shortcutID: String? = nil,
            isShortcutService: Bool = false,
            appName: String? = nil,
            appPath: String? = nil
        ) {
            self.title = title
            self.kind = kind
            self.pathOrName = pathOrName
            self.acceptedUTIs = acceptedUTIs
            self.shortcutID = shortcutID
            self.isShortcutService = isShortcutService
            self.appName = appName
            self.appPath = appPath
        }
    }

    // MARK: - macOS 原生 Services（NSServicesMenuRequestor）Pasteboard 契约

    /// Prism 向 macOS 系统服务注册的发送类型集合（仅注册文件类型 fileURL 与旧版 NSFilenamesPboardType，
    /// 避免触发纯文本类系统服务如「用 Google 搜索」「朗读/语音轨道」「man 页面」「写作工具」污染文件右键菜单）
    public static let serviceSendTypes: [NSPasteboard.PasteboardType] = [
        .fileURL,
        NSPasteboard.PasteboardType("NSFilenamesPboardType")
    ]

    public static let legacyFilenamesPasteboardType = NSPasteboard.PasteboardType("NSFilenamesPboardType")
    public static let legacyStringPasteboardType = NSPasteboard.PasteboardType("NSStringPboardType")

    public static func supportsServiceSendType(_ sendType: NSPasteboard.PasteboardType?) -> Bool {
        guard let sendType else { return false }
        return sendType == .fileURL
            || sendType == legacyFilenamesPasteboardType
    }

    /// 过滤并整理待写入系统服务 Pasteboard 的本地文件载荷（绝不读取文件内容，100% 云盘零下载安全）
    public static func prepareServiceSelection(_ urls: [URL]) -> (urls: [URL], paths: [String], joinedPaths: String) {
        let localURLs = urls.filter { $0.isFileURL && !$0.path.isEmpty }
        let paths = localURLs.map(\.path)
        return (localURLs, paths, paths.joined(separator: "\n"))
    }

    /// 将选中的本地真实 URL 写入系统服务 Pasteboard（绝不读取文件内容，100% 云盘零下载安全）
    public static func writeServiceSelection(
        _ urls: [URL],
        to pboard: NSPasteboard,
        types: [NSPasteboard.PasteboardType]
    ) -> Bool {
        let payload = prepareServiceSelection(urls)
        guard !payload.urls.isEmpty else { return false }
        pboard.clearContents()
        var wroteAny = false

        if types.isEmpty || types.contains(.fileURL) || types.contains(.URL) {
            if pboard.writeObjects(payload.urls as [NSURL]) {
                wroteAny = true
            }
        }
        if types.contains(legacyFilenamesPasteboardType) || types.isEmpty {
            pboard.addTypes([legacyFilenamesPasteboardType], owner: nil)
            if pboard.setPropertyList(payload.paths, forType: legacyFilenamesPasteboardType) {
                wroteAny = true
            }
        }
        if types.contains(.string) || types.contains(legacyStringPasteboardType) {
            pboard.addTypes([.string], owner: nil)
            if pboard.setString(payload.joinedPaths, forType: .string) {
                wroteAny = true
            }
        }
        return wroteAny
    }

    /// 获取可打开指定文件的所有系统已安装应用（默认应用排第一）
    public static func applicationsToOpen(url: URL) -> [OpenWithApp] {
        let ws = NSWorkspace.shared
        let defaultURL = ws.urlForApplication(toOpen: url)?.standardizedFileURL
        let rawApps = ws.urlsForApplications(toOpen: url)
        var seen = Set<String>()
        var results: [OpenWithApp] = []

        if let def = defaultURL {
            seen.insert(def.path)
            let name = FileManager.default.displayName(atPath: def.path)
            results.append(OpenWithApp(appURL: def, displayName: name, isDefault: true))
        }

        let sorted = rawApps.sorted {
            FileManager.default.displayName(atPath: $0.path)
                .localizedCaseInsensitiveCompare(FileManager.default.displayName(atPath: $1.path)) == .orderedAscending
        }
        for appURL in sorted {
            let std = appURL.standardizedFileURL
            if seen.insert(std.path).inserted {
                let name = FileManager.default.displayName(atPath: std.path)
                results.append(OpenWithApp(appURL: std, displayName: name, isDefault: false))
            }
        }
        return results
    }

    /// 使用指定 App 打开一批文件
    public static func open(urls: [URL], withApplication appURL: URL) {
        let config = NSWorkspace.OpenConfiguration()
        NSWorkspace.shared.open(urls, withApplicationAt: appURL, configuration: config, completionHandler: nil)
    }

    /// 检测本机是否安装开源跨平台局域网分享工具 LocalSend
    public static func detectLocalSendApp() -> URL? {
        if let byBundle = NSWorkspace.shared.urlForApplication(withBundleIdentifier: "org.localsend.localsendApp") {
            return byBundle
        }
        let candidates = [
            "/Applications/LocalSend.app",
            FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Applications/LocalSend.app").path
        ]
        for path in candidates where FileManager.default.fileExists(atPath: path) {
            return URL(fileURLWithPath: path)
        }
        return nil
    }

    /// 通过 LocalSend 分享选中的文件（若已安装直接拉起并传入文件，未安装返回 false）
    @discardableResult
    public static func shareViaLocalSend(urls: [URL]) -> Bool {
        guard let appURL = detectLocalSendApp(), !urls.isEmpty else { return false }
        open(urls: urls, withApplication: appURL)
        return true
    }

    /// 直接触发 macOS 原生 AirDrop 发送
    @MainActor
    @discardableResult
    public static func sendViaAirDrop(urls: [URL]) -> Bool {
        guard !urls.isEmpty, let service = NSSharingService(named: .sendViaAirDrop) else { return false }
        guard service.canPerform(withItems: urls) else { return false }
        service.perform(withItems: urls)
        return true
    }

    /// 弹出 macOS 原生系统共享菜单（含最近联系人、AirDrop、信息、备忘录、微信、快捷指令及所有已安装系统扩展）
    @MainActor
    public static func showNativeSharePicker(items: [URL], relativeTo rect: NSRect, of view: NSView) {
        guard !items.isEmpty else { return }
        let picker = NSSharingServicePicker(items: items)
        picker.show(relativeTo: rect, of: view, preferredEdge: .minY)
    }

    public enum DatalessScanResult: Equatable, Sendable {
        case clear
        case datalessItem(URL)
        case cloudScanLimitExceeded(URL)
    }

    /// 判断路径（或其软链目标）是否位于 iCloud Drive / macOS FileProvider 云盘同步域内
    public static func isInCloudSyncDomain(_ url: URL) -> Bool {
        if let vals = try? url.resourceValues(forKeys: [.isUbiquitousItemKey]), vals.isUbiquitousItem == true {
            return true
        }
        let home = FileManager.default.homeDirectoryForCurrentUser.resolvingSymlinksInPath().standardizedFileURL.path
        let cloudRoots = [
            home + "/Library/Mobile Documents",
            home + "/Library/CloudStorage"
        ]
        let candidatePaths = [url.standardizedFileURL.path, url.resolvingSymlinksInPath().standardizedFileURL.path]
        for path in candidatePaths {
            for root in cloudRoots {
                if path == root || path.hasPrefix(root + "/") {
                    return true
                }
            }
        }
        return false
    }

    /// 扫描目标是否包含仅云端占位文件：纯本地非云盘目录不受 5,000 项硬截断误报；云盘目录超限时明确返回 `.cloudScanLimitExceeded`
    public static func inspectDataless(at url: URL, maxItems: Int = 5000, forceCloudDomainForTesting: Bool? = nil) -> DatalessScanResult {
        if CloudGuard.isDatalessOrSymlinkTargetDataless(url) { return .datalessItem(url) }
        var st = stat()
        guard lstat(url.path, &st) == 0, (st.st_mode & S_IFMT) == S_IFDIR else { return .clear }
        let inCloudDomain = forceCloudDomainForTesting ?? isInCloudSyncDomain(url)
        guard let enumerator = FileManager.default.enumerator(
            at: url,
            includingPropertiesForKeys: nil,
            options: [],
            errorHandler: { _, _ in true }
        ) else { return .clear }
        var inspected = 0
        for case let child as URL in enumerator {
            if CloudGuard.isDatalessOrSymlinkTargetDataless(child) {
                return .datalessItem(child)
            }
            inspected += 1
            if inspected >= maxItems {
                return inCloudDomain ? .cloudScanLimitExceeded(url) : .clear
            }
        }
        return .clear
    }

    /// 原生无损 ZIP 压缩（调用 macOS /usr/bin/ditto，保留资源分叉与目录结构）
    public static func compressToZip(urls: [URL], destinationDir: URL) throws -> URL {
        guard !urls.isEmpty else {
            throw NSError(domain: "PrismCompress", code: 1, userInfo: [NSLocalizedDescriptionKey: L("未选择任何可压缩的项目", "No items selected to compress")])
        }
        for u in urls {
            switch inspectDataless(at: u) {
            case .clear:
                break
            case .datalessItem(let dataless):
                throw NSError(domain: "PrismCompress", code: 4, userInfo: [NSLocalizedDescriptionKey: L("「\(dataless.lastPathComponent)」是尚未下载到本地的 iCloud 云端占位文件，请先下载到本地后再压缩", "\"\(dataless.lastPathComponent)\" is a cloud-only iCloud placeholder. Download it locally before compressing.")])
            case .cloudScanLimitExceeded(let dir):
                throw NSError(domain: "PrismCompress", code: 5, userInfo: [NSLocalizedDescriptionKey: L("云盘目录「\(dir.lastPathComponent)」条目过多（超过 5,000 项），无法确认全部已下载到本地，请确认已完整下载后再压缩", "Cloud folder \"\(dir.lastPathComponent)\" has too many items (over 5,000) to verify all files are downloaded locally.")])
            }
        }
        let baseName: String
        if urls.count == 1 {
            let first = urls[0]
            let stem = first.hasDirectoryPath ? first.lastPathComponent : first.deletingPathExtension().lastPathComponent
            baseName = stem.isEmpty ? L("归档", "Archive") : stem
        } else {
            baseName = L("归档", "Archive")
        }
        let destZip = FolderMergeEngine.uniqueDestinationURL(for: destinationDir.appendingPathComponent("\(baseName).zip"))

        if urls.count == 1 {
            let res = ToolLocator.run(
                executable: "/usr/bin/ditto",
                arguments: ["-c", "-k", "--sequesterRsrc", "--keepParent", "--", urls[0].path, destZip.path],
                timeoutSeconds: 600
            )
            guard res.succeeded else {
                throw NSError(domain: "PrismCompress", code: Int(res.exitCode), userInfo: [NSLocalizedDescriptionKey: L("压缩失败 (exit \(res.exitCode))", "Compression failed (exit \(res.exitCode))")])
            }
            return destZip
        }

        // 多选且同父目录时直接调用 /usr/bin/zip 相对路径打包，避免将数 GB 大文件先整份复制到 /tmp 耗尽空间
        let parentDirs = Set(urls.map { $0.deletingLastPathComponent().standardizedFileURL.path })
        if parentDirs.count == 1, let commonParent = urls.first?.deletingLastPathComponent().standardizedFileURL,
           FileManager.default.isExecutableFile(atPath: "/usr/bin/zip") {
            let relNames = urls.map { $0.lastPathComponent }
            let res = ToolLocator.run(
                executable: "/usr/bin/zip",
                arguments: ["-r", "-y", "-q", destZip.path, "--"] + relNames,
                currentDirectory: commonParent,
                timeoutSeconds: 600
            )
            guard res.succeeded else {
                throw NSError(domain: "PrismCompress", code: Int(res.exitCode), userInfo: [NSLocalizedDescriptionKey: L("批量压缩失败 (exit \(res.exitCode))", "Batch compression failed (exit \(res.exitCode))")])
            }
            return destZip
        }

        // 跨目录多选回退至临时 staging 目录（使用 CloudGuard.smartCopyItem 支持 APFS clonefile 零拷贝）
        let staging = FileManager.default.temporaryDirectory.appendingPathComponent("PrismZip_\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: staging, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: staging) }
        for u in urls {
            let destInStaging = FolderMergeEngine.uniqueDestinationURL(for: staging.appendingPathComponent(u.lastPathComponent))
            try CloudGuard.smartCopyItem(from: u, to: destInStaging)
        }
        let res = ToolLocator.run(
            executable: "/usr/bin/ditto",
            arguments: ["-c", "-k", "--sequesterRsrc", "--", staging.path, destZip.path],
            timeoutSeconds: 600
        )
        guard res.succeeded else {
            throw NSError(domain: "PrismCompress", code: Int(res.exitCode), userInfo: [NSLocalizedDescriptionKey: L("批量压缩失败 (exit \(res.exitCode))", "Batch compression failed (exit \(res.exitCode))")])
        }
        return destZip
    }

    /// macOS 系统内置「归档实用工具」(Archive Utility.app) 路径
    public static let archiveUtilityAppURL = URL(fileURLWithPath: "/System/Library/CoreServices/Applications/Archive Utility.app")

    /// 使用 macOS 系统原生「归档实用工具」解压超大压缩包（自动校验文件存在性、排除目录、穿透软链拦截云端占位文件，并回传启动错误）
    @discardableResult
    public static func openWithArchiveUtility(
        urls: [URL],
        completion: (@Sendable (Error?) -> Void)? = nil
    ) -> (opened: Int, skippedDataless: Int) {
        let fm = FileManager.default
        var existingFiles: [URL] = []
        for u in urls where u.isFileURL {
            var isDir: ObjCBool = false
            guard fm.fileExists(atPath: u.path, isDirectory: &isDir), !isDir.boolValue else { continue }
            existingFiles.append(u)
        }
        guard !existingFiles.isEmpty else { return (0, 0) }
        let safeURLs = existingFiles.filter { u in
            !CloudGuard.isDatalessOrSymlinkTargetDataless(u) && !CloudGuard.isDatalessOrSymlinkTargetDataless(u.resolvingSymlinksInPath())
        }
        let skipped = existingFiles.count - safeURLs.count
        guard !safeURLs.isEmpty else { return (0, skipped) }
        let appURL: URL
        if fm.fileExists(atPath: archiveUtilityAppURL.path) {
            appURL = archiveUtilityAppURL
        } else if let resolved = NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.apple.archiveutility") {
            appURL = resolved
        } else {
            return (0, skipped)
        }
        let config = NSWorkspace.OpenConfiguration()
        NSWorkspace.shared.open(safeURLs, withApplicationAt: appURL, configuration: config) { _, err in
            completion?(err)
        }
        return (safeURLs.count, skipped)
    }

    /// 复制副本（APFS 原生写时复制，极速不占额外物理空间；递归拦截目录内云端占位并广播生命周期事件）
    public static func duplicateItems(urls: [URL]) throws -> [URL] {
        var created: [URL] = []
        for u in urls {
            if CloudGuard.containsDatalessItem(at: u) {
                throw NSError(domain: "PrismDuplicate", code: 12, userInfo: [NSLocalizedDescriptionKey: L("「\(u.lastPathComponent)」包含尚未下载到本地的 iCloud 云端占位文件，请先下载到本地后再复制副本", "\"\(u.lastPathComponent)\" contains cloud-only iCloud placeholders. Download them locally before duplicating.")])
            }
            let parent = u.deletingLastPathComponent()
            let ext = u.pathExtension
            let isDir = (try? u.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) ?? false
            let candidateName: String
            if !isDir && !ext.isEmpty {
                let stem = u.deletingPathExtension().lastPathComponent
                candidateName = "\(stem) \(L("副本", "copy")).\(ext)"
            } else {
                candidateName = "\(u.lastPathComponent) \(L("副本", "copy"))"
            }
            let dest = FolderMergeEngine.uniqueDestinationURL(for: parent.appendingPathComponent(candidateName))
            try CloudGuard.smartCopyItem(from: u, to: dest)
            FileLifecycleCoordinator.shared.emit(.copied(from: u, to: dest))
            created.append(dest)
        }
        return created
    }

    // MARK: - 快速操作与系统快捷指令（后台异步预热缓存，右键零阻塞）

    private static let quickActionsLock = NSLock()
    private static var quickActionsCache: [QuickActionItem] = []
    private static var quickActionsLastRefresh: Date = .distantPast
    private static var quickActionsRefreshInFlight: Bool = false
    private static let quickActionsCacheTTL: TimeInterval = 60.0

    /// 从 `pbs` 的 `NSServicesStatus` 字典解析已勾选右键上下文菜单的 Shortcuts UUID
    public static func parsePBSShortcutServiceUUIDs(from rawStatus: [String: Any]) -> [String] {
        var uuids: [String] = []
        var seen = Set<String>()
        let uuidPattern = try? NSRegularExpression(pattern: "[0-9A-Fa-f]{8}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{12}")
        for (key, value) in rawStatus {
            guard key.contains("runShortcutAsService"),
                  let entry = value as? [String: Any] else { continue }
            let modes = entry["presentation_modes"] as? [String: Any]
            let enabledContext = (entry["enabled_context_menu"] as? Bool)
                ?? ((entry["enabled_context_menu"] as? NSNumber)?.boolValue)
                ?? (modes?["ContextMenu"] as? Bool)
                ?? ((modes?["ContextMenu"] as? NSNumber)?.boolValue)
                ?? (entry["ContextMenu"] as? Bool)
                ?? ((entry["ContextMenu"] as? NSNumber)?.boolValue)
                ?? false
            guard enabledContext else { continue }
            if let uuidPattern {
                let nsKey = key as NSString
                if let match = uuidPattern.firstMatch(in: key, range: NSRange(location: 0, length: nsKey.length)) {
                    let uuid = nsKey.substring(with: match.range).uppercased()
                    if seen.insert(uuid).inserted {
                        uuids.append(uuid)
                    }
                }
            }
        }
        return uuids
    }

    /// 解析 `/usr/bin/shortcuts list --show-identifiers` 输出行（格式：`Name (UUID)`）
    public static func parseShortcutsListOutput(_ stdout: String) -> [(name: String, id: String)] {
        var results: [(name: String, id: String)] = []
        for rawLine in stdout.components(separatedBy: .newlines) {
            let line = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !line.isEmpty, line.hasSuffix(")"), let openParen = line.lastIndex(of: "(") else { continue }
            let namePart = line[..<openParen].trimmingCharacters(in: .whitespaces)
            let idStart = line.index(after: openParen)
            let idEnd = line.index(before: line.endIndex)
            let idPart = String(line[idStart..<idEnd]).trimmingCharacters(in: .whitespaces).uppercased()
            guard !namePart.isEmpty, !idPart.isEmpty else { continue }
            results.append((name: namePart, id: idPart))
        }
        return results
    }

    /// 解析 `.workflow` 内 `Contents/Info.plist`，判断是否接收文件选区及声明的 `NSSendFileTypes`
    /// 若工作流仅声明文本类 `NSSendTypes`（如 `NSStringPboardType`/`public.rtf`）而无文件类型，则返回 `acceptsFiles = false`
    public static func workflowAcceptsFiles(at workflowURL: URL) -> (acceptsFiles: Bool, acceptedUTIs: [String]) {
        let plistURL = workflowURL.appendingPathComponent("Contents/Info.plist")
        guard let data = try? Data(contentsOf: plistURL),
              let dict = try? PropertyListSerialization.propertyList(from: data, options: [], format: nil) as? [String: Any],
              let services = dict["NSServices"] as? [[String: Any]], !services.isEmpty else {
            return (false, [])
        }
        var utis: [String] = []
        var seen = Set<String>()
        var explicitlyAcceptsFiles = false
        var hasAnySendTypes = false
        for svc in services {
            if let fileTypes = svc["NSSendFileTypes"] as? [String], !fileTypes.isEmpty {
                explicitlyAcceptsFiles = true
                for u in fileTypes where seen.insert(u).inserted {
                    utis.append(u)
                }
            }
            if let sendTypes = svc["NSSendTypes"] as? [String], !sendTypes.isEmpty {
                hasAnySendTypes = true
                if sendTypes.contains(where: { $0 == "NSFilenamesPboardType" || $0 == "public.file-url" }) {
                    explicitlyAcceptsFiles = true
                }
            }
        }
        if explicitlyAcceptsFiles {
            return (true, utis)
        }
        if hasAnySendTypes {
            // 仅声明了非文件类型（例如纯文本/富文本），严禁污染文件右键菜单
            return (false, [])
        }
        return (false, [])
    }

    /// 解析 `.workflow` 内 `Contents/Info.plist` 声明的 `NSServices[*].NSSendFileTypes`（用于 UTI 精准匹配）
    public static func parseWorkflowAcceptedUTIs(at workflowURL: URL) -> [String] {
        workflowAcceptsFiles(at: workflowURL).acceptedUTIs
    }

    private static func fallbackUTType(forExtension ext: String) -> UTType? {
        switch ext.lowercased() {
        case "png": return .png
        case "jpg", "jpeg": return .jpeg
        case "gif": return .gif
        case "heic", "heif": return .heic
        case "webp": return .webP
        case "tif", "tiff": return .tiff
        case "bmp": return .bmp
        case "svg": return .svg
        case "pdf": return .pdf
        case "mp4", "m4v": return .mpeg4Movie
        case "mov": return .quickTimeMovie
        case "mp3": return .mp3
        case "wav": return .wav
        case "txt", "log": return .plainText
        case "rtf": return .rtf
        case "html", "htm": return .html
        case "json": return .json
        case "zip": return .zip
        default: return nil
        }
    }

    private static func fallbackExtensionMatchesUTI(ext: String, isDir: Bool, acceptedUTI: String) -> Bool {
        let u = acceptedUTI.lowercased()
        if u == "public.item" || u == "public.content" { return true }
        if isDir {
            return u == "public.folder" || u == "public.directory"
        }
        if u == "public.data" { return true }
        let e = ext.lowercased()
        switch u {
        case "public.image":
            return ["png", "jpg", "jpeg", "gif", "heic", "heif", "webp", "tif", "tiff", "bmp", "svg", "avif", "ico"].contains(e)
        case "public.movie", "public.video", "public.audiovisual-content":
            return ["mp4", "m4v", "mov", "mkv", "webm", "avi", "flv", "ts"].contains(e)
        case "public.audio":
            return ["mp3", "wav", "m4a", "flac", "aac", "ogg", "aiff"].contains(e)
        case "com.adobe.pdf":
            return e == "pdf"
        case "public.text", "public.plain-text":
            return ["txt", "md", "log", "rtf", "json", "xml", "csv", "swift", "py", "js", "ts", "html", "css"].contains(e)
        case "public.archive", "public.zip-archive":
            return ["zip", "7z", "rar", "tar", "gz", "bz2", "xz"].contains(e)
        default:
            return false
        }
    }

    /// 判断给定选区是否满足某项快速操作的 UTI 约束（空约束表示通用匹配）
    public static func workflowMatchesURLs(acceptedUTIs: [String], urls: [URL]) -> Bool {
        guard !acceptedUTIs.isEmpty else { return true }
        guard !urls.isEmpty else { return false }
        let allowedTypes = acceptedUTIs.compactMap { UTType($0) }
        for url in urls {
            let isDir = (try? url.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) ?? false
            let ext = url.pathExtension
            let fileType: UTType?
            if isDir {
                fileType = .folder
            } else if ext.isEmpty {
                fileType = .data
            } else if let resolved = UTType(filenameExtension: ext), !resolved.isDynamic {
                fileType = resolved
            } else {
                fileType = fallbackUTType(forExtension: ext) ?? .data
            }
            let matchedByUTType = fileType.map { actual in
                allowedTypes.contains(where: { actual.conforms(to: $0) })
            } ?? false
            let matchedByFallback = acceptedUTIs.contains(where: {
                fallbackExtensionMatchesUTI(ext: ext, isDir: isDir, acceptedUTI: $0)
            })
            guard matchedByUTType || matchedByFallback else {
                return false
            }
        }
        return true
    }

    /// 发现本地 Automator 工作流（含系统服务目录）与 `pbs` 已勾选的快捷指令快速操作
    public static func discoverQuickActions(includeShortcuts: Bool = true) -> [QuickActionItem] {
        var items: [QuickActionItem] = []
        let fm = FileManager.default
        let serviceDirs = [
            fm.homeDirectoryForCurrentUser.appendingPathComponent("Library/Services"),
            URL(fileURLWithPath: "/Library/Services"),
            URL(fileURLWithPath: "/System/Library/Services")
        ]
        var seen = Set<String>()
        for dir in serviceDirs {
            if let entries = try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles]) {
                for entry in entries where entry.pathExtension.lowercased() == "workflow" {
                    let title = entry.deletingPathExtension().lastPathComponent
                    let info = workflowAcceptsFiles(at: entry)
                    guard info.acceptsFiles else { continue }
                    if seen.insert("wf:\(title.lowercased())").inserted {
                        items.append(QuickActionItem(
                            title: title,
                            kind: .automatorWorkflow,
                            pathOrName: entry.standardizedFileURL.path,
                            acceptedUTIs: info.acceptedUTIs
                        ))
                    }
                }
            }
        }

        if includeShortcuts,
           let rawStatus = CFPreferencesCopyAppValue("NSServicesStatus" as CFString, "pbs" as CFString) as? [String: Any] {
            let enabledUUIDs = Set(parsePBSShortcutServiceUUIDs(from: rawStatus))
            if !enabledUUIDs.isEmpty {
                let res = ToolLocator.run(
                    executable: "/usr/bin/shortcuts",
                    arguments: ["list", "--show-identifiers"],
                    timeoutSeconds: 8
                )
                if res.succeeded {
                    let allShortcuts = parseShortcutsListOutput(res.stdout)
                    for sc in allShortcuts where enabledUUIDs.contains(sc.id) {
                        if seen.insert("sc:\(sc.id)").inserted {
                            items.append(QuickActionItem(
                                title: sc.name,
                                kind: .shortcut,
                                pathOrName: sc.id,
                                acceptedUTIs: [],
                                shortcutID: sc.id,
                                isShortcutService: true
                            ))
                        }
                    }
                }
            }
        }

        // 自动发现被 NSRequiredContext 锁定在系统原版管理器里的第三方应用 NSServices（如第三方归档或网盘应用等），
        // 并通过公开 AppKit API `NSPerformService` 原生直调，彻底解决系统原生服务菜单过滤问题。
        let appServices = discoverHostLockedAppServices()
        for svc in appServices {
            if seen.insert("app:\(svc.appPath ?? "")::\(svc.pathOrName.lowercased())").inserted {
                items.append(svc)
            }
        }

        return sortQuickActionsSmartly(items)
    }

    /// 判断一条 NSServices 声明是否将宿主锁定在系统原版文件管理器（`com.apple.finder`），从而被 macOS 自动过滤出第三方 App 的服务菜单
    private static func isServiceHostLockedToSystemViewer(_ svc: [String: Any]) -> Bool {
        func dictTargetsSystemViewer(_ ctx: [String: Any]) -> Bool {
            if let singleID = ctx["NSApplicationIdentifier"] as? String {
                return singleID == systemNativeViewerBundleID
            }
            if let multiIDs = ctx["NSApplicationIdentifier"] as? [String], !multiIDs.isEmpty {
                return multiIDs.contains(systemNativeViewerBundleID) && !multiIDs.contains(prismBundleIdentifier)
            }
            return false
        }
        if let ctx = svc["NSRequiredContext"] as? [String: Any] {
            return dictTargetsSystemViewer(ctx)
        }
        if let ctxArr = svc["NSRequiredContext"] as? [[String: Any]] {
            return ctxArr.contains(where: dictTargetsSystemViewer)
        }
        return false
    }

    /// 从应用包的 `ServicesMenu.strings` 读取当前系统语言的本地化服务标题（若不存在则返回 `defaultTitle`）
    private static func localizedServiceTitle(for defaultTitle: String, in appURL: URL) -> String {
        let resourcesURL = appURL.appendingPathComponent("Contents/Resources", isDirectory: true)
        var candidateDirs: [String] = []
        for lang in Locale.preferredLanguages.prefix(3) {
            candidateDirs.append("\(lang).lproj")
            if lang.hasPrefix("zh-Hans") { candidateDirs.append("zh-Hans.lproj"); candidateDirs.append("zh_CN.lproj") }
            if lang.hasPrefix("zh-Hant") { candidateDirs.append("zh-Hant.lproj"); candidateDirs.append("zh_TW.lproj") }
            if let base = lang.split(separator: "-").first { candidateDirs.append("\(base).lproj") }
        }
        candidateDirs.append("Base.lproj")
        var seenDirs = Set<String>()
        for dirName in candidateDirs where seenDirs.insert(dirName).inserted {
            let stringsURL = resourcesURL.appendingPathComponent(dirName).appendingPathComponent("ServicesMenu.strings")
            if let data = try? Data(contentsOf: stringsURL),
               let dict = try? PropertyListSerialization.propertyList(from: data, options: [], format: nil) as? [String: String],
               let localized = dict[defaultTitle]?.trimmingCharacters(in: .whitespacesAndNewlines),
               !localized.isEmpty {
                return localized
            }
        }
        return defaultTitle
    }

    /// 解析 `pbs` `NSServicesStatus` 字典中被用户禁用的服务键集合
    /// 同时兼容传统字段（`enabled_context_menu == 0` / `enabled_services_menu == 0`）
    /// 与 macOS 15 Sequoia 写法（`presentation_modes["ContextMenu"] == 0 / false`）
    public static func parseDisabledPBSServiceKeys(from statusMap: [String: Any]) -> Set<String> {
        var disabled = Set<String>()
        for (key, rawVal) in statusMap {
            guard let dict = rawVal as? [String: Any] else { continue }
            let ctxEnabled = (dict["enabled_context_menu"] as? NSNumber)?.boolValue
            let svcEnabled = (dict["enabled_services_menu"] as? NSNumber)?.boolValue
            let presentationCtxEnabled: Bool? = {
                guard let modes = dict["presentation_modes"] as? [String: Any],
                      let rawMode = modes["ContextMenu"] else {
                    return nil
                }
                if let boolVal = rawMode as? Bool { return boolVal }
                if let numVal = rawMode as? NSNumber { return numVal.boolValue }
                return nil
            }()
            if ctxEnabled == false || svcEnabled == false || presentationCtxEnabled == false {
                disabled.insert(key.lowercased())
            }
        }
        return disabled
    }

    /// 读取系统 `pbs` 偏好设置中用户明确禁用的服务键集合
    public static func disabledPBSServiceKeys() -> Set<String> {
        guard let statusMap = UserDefaults(suiteName: "pbs")?.dictionary(forKey: "NSServicesStatus") else {
            return []
        }
        return parseDisabledPBSServiceKeys(from: statusMap)
    }

    /// 解析单个 `.app` 包的 `Contents/Info.plist`，提取所有「接收文件且被 NSRequiredContext 锁定在系统原版管理器」的 NSServices
    public static func parseHostLockedAppServices(
        fromAppURL appURL: URL,
        disabledServiceKeys: Set<String> = []
    ) -> [QuickActionItem] {
        let plistURL = appURL.appendingPathComponent("Contents/Info.plist")
        guard let data = try? Data(contentsOf: plistURL),
              let dict = try? PropertyListSerialization.propertyList(from: data, options: [], format: nil) as? [String: Any],
              let services = dict["NSServices"] as? [[String: Any]], !services.isEmpty else {
            return []
        }
        let bundleID = dict["CFBundleIdentifier"] as? String ?? ""
        if bundleID == prismBundleIdentifier || bundleID == systemNativeViewerBundleID { return [] }
        let appDisplayName = FileManager.default.displayName(atPath: appURL.path)
            .replacingOccurrences(of: ".app", with: "")
        let stdAppPath = appURL.standardizedFileURL.path
        var results: [QuickActionItem] = []
        var seenNames = Set<String>()

        for svc in services {
            guard isServiceHostLockedToSystemViewer(svc) else { continue }
            // 跳过要求向调用方写回数据的服务（NSReturnTypes 非空），Prism 不接收回写流
            if let returnTypes = svc["NSReturnTypes"] as? [String], !returnTypes.isEmpty {
                continue
            }
            guard let menuItem = svc["NSMenuItem"] as? [String: Any],
                  let defaultTitle = (menuItem["default"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !defaultTitle.isEmpty else { continue }

            // 遵循系统设置 pbs NSServicesStatus 中用户已手动关闭的服务
            if !disabledServiceKeys.isEmpty {
                let msgName = (svc["NSMessage"] as? String ?? "").lowercased()
                let titleLower = defaultTitle.lowercased()
                let bundleLower = bundleID.lowercased()
                let exactKey = "\(bundleLower) - \(titleLower) - \(msgName)"
                let isDisabled = disabledServiceKeys.contains(exactKey) || disabledServiceKeys.contains { k in
                    !bundleLower.isEmpty && k.hasPrefix(bundleLower) && k.contains(titleLower)
                }
                if isDisabled { continue }
            }

            var utis: [String] = []
            var seenUTI = Set<String>()
            var acceptsFiles = false
            if let fileTypes = svc["NSSendFileTypes"] as? [String], !fileTypes.isEmpty {
                acceptsFiles = true
                for u in fileTypes where seenUTI.insert(u).inserted {
                    utis.append(u)
                }
            }
            if let sendTypes = svc["NSSendTypes"] as? [String], !sendTypes.isEmpty {
                if sendTypes.contains(where: { $0 == "NSFilenamesPboardType" || $0 == "public.file-url" }) {
                    acceptsFiles = true
                }
            }
            guard acceptsFiles else { continue }
            guard seenNames.insert(defaultTitle.lowercased()).inserted else { continue }
            let displayTitle = localizedServiceTitle(for: defaultTitle, in: appURL)
            results.append(QuickActionItem(
                title: displayTitle,
                kind: .appService,
                pathOrName: defaultTitle,
                acceptedUTIs: utis,
                shortcutID: nil,
                isShortcutService: false,
                appName: appDisplayName,
                appPath: stdAppPath
            ))
        }
        return results
    }

    /// 后台扫描本机已安装的第三方应用目录，自动汇总所有被锁定在系统原版管理器里的文件类 NSServices
    public static func discoverHostLockedAppServices(in appDirectories: [URL]? = nil) -> [QuickActionItem] {
        let fm = FileManager.default
        let dirs = appDirectories ?? [
            URL(fileURLWithPath: "/Applications", isDirectory: true),
            URL(fileURLWithPath: "/Applications/Utilities", isDirectory: true),
            fm.homeDirectoryForCurrentUser.appendingPathComponent("Applications", isDirectory: true)
        ]
        let disabledKeys = disabledPBSServiceKeys()
        var results: [QuickActionItem] = []
        var seenApps = Set<String>()
        for dir in dirs {
            guard let entries = try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles]) else {
                continue
            }
            for entry in entries where entry.pathExtension.lowercased() == "app" {
                let stdPath = entry.standardizedFileURL.path
                guard seenApps.insert(stdPath).inserted else { continue }
                results.append(contentsOf: parseHostLockedAppServices(fromAppURL: entry, disabledServiceKeys: disabledKeys))
            }
        }
        return results
    }

    private static let genericQuickActionUTIs: Set<String> = [
        "public.item", "public.data", "public.content", "public.disk-image"
    ]

    /// 智能排序分级：0 = 纯特定文件类型专用（不含 public.item/data 宽泛兜底）> 1 = 第三方应用服务（自动适配）> 2 = 用户快捷指令 > 3 = 通用文件工作流
    public static func quickActionPriorityTier(_ item: QuickActionItem) -> Int {
        if item.kind == .automatorWorkflow || item.kind == .appService {
            let isStrictlySpecific = !item.acceptedUTIs.isEmpty
                && !item.acceptedUTIs.contains(where: { genericQuickActionUTIs.contains($0.lowercased()) })
            if isStrictlySpecific { return 0 }
        }
        if item.kind == .appService { return 1 }
        if item.isShortcutService { return 2 }
        return 3
    }

    /// 按相关度分级 + 同应用聚合 + 名称自然排序快速操作列表
    public static func sortQuickActionsSmartly(_ items: [QuickActionItem]) -> [QuickActionItem] {
        items.sorted {
            let t0 = quickActionPriorityTier($0)
            let t1 = quickActionPriorityTier($1)
            if t0 != t1 { return t0 < t1 }
            if $0.kind == .appService && $1.kind == .appService {
                let a0 = $0.appName ?? ""
                let a1 = $1.appName ?? ""
                if a0 != a1 {
                    return a0.localizedCaseInsensitiveCompare(a1) == .orderedAscending
                }
            }
            return $0.title.localizedCaseInsensitiveCompare($1.title) == .orderedAscending
        }
    }

    /// 后台异步预热快速操作缓存（TTL 60 秒，绝不在主线程阻塞子进程）
    public static func refreshQuickActionsCache(force: Bool = false) {
        quickActionsLock.lock()
        let isFresh = !force && Date().timeIntervalSince(quickActionsLastRefresh) < quickActionsCacheTTL
        if isFresh || quickActionsRefreshInFlight {
            quickActionsLock.unlock()
            return
        }
        quickActionsRefreshInFlight = true
        quickActionsLock.unlock()

        DispatchQueue.global(qos: .utility).async {
            let discovered = discoverQuickActions(includeShortcuts: true)
            quickActionsLock.lock()
            quickActionsCache = discovered
            quickActionsLastRefresh = Date()
            quickActionsRefreshInFlight = false
            quickActionsLock.unlock()
        }
    }

    /// 主线程零阻塞读取已缓存的快速操作，并按当前选区 UTI 过滤与智能相关度排序
    public static func cachedQuickActions(matching urls: [URL]) -> [QuickActionItem] {
        quickActionsLock.lock()
        let snapshot = quickActionsCache
        let needsRefresh = Date().timeIntervalSince(quickActionsLastRefresh) >= quickActionsCacheTTL
        quickActionsLock.unlock()

        if needsRefresh {
            refreshQuickActionsCache(force: false)
        }
        let matched = snapshot.filter { workflowMatchesURLs(acceptedUTIs: $0.acceptedUTIs, urls: urls) }
        return sortQuickActionsSmartly(matched)
    }

    /// 构造安全的快速操作命令行调用载荷：
    /// - `/usr/bin/automator` 仅接受单个 `-i`，多选文件必须通过 `-i -` + `stdin` 换行传递，并规范化绝对路径防 `-` 选项注入
    /// - `/usr/bin/shortcuts run` 优先传 UUID，并附带多个 `-i <absPath>`
    public static func buildQuickActionInvocation(
        _ action: QuickActionItem,
        safeURLs: [URL]
    ) -> (executable: String, arguments: [String], stdinData: Data?)? {
        let absPaths = safeURLs.map { $0.standardizedFileURL.path }.filter { $0.hasPrefix("/") }
        guard !absPaths.isEmpty else { return nil }
        switch action.kind {
        case .automatorWorkflow:
            let wfURL = URL(fileURLWithPath: action.pathOrName).standardizedFileURL
            guard wfURL.path.hasPrefix("/"), wfURL.pathExtension.lowercased() == "workflow" else {
                return nil
            }
            if absPaths.count == 1 && !absPaths[0].contains("\n") && !absPaths[0].contains("\r") {
                return ("/usr/bin/automator", ["-i", absPaths[0], wfURL.path], nil)
            } else {
                let safeLines = absPaths.filter { !$0.contains("\n") && !$0.contains("\r") && !$0.contains("\0") }
                guard !safeLines.isEmpty else { return nil }
                let payload = Data((safeLines.joined(separator: "\n") + "\n").utf8)
                return ("/usr/bin/automator", ["-i", "-", wfURL.path], payload)
            }
        case .shortcut:
            let target = (action.shortcutID?.isEmpty == false ? action.shortcutID! : action.pathOrName)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            guard !target.isEmpty, !target.hasPrefix("-") else { return nil }
            var args = ["run", target]
            for p in absPaths {
                args.append("-i")
                args.append(p)
            }
            return ("/usr/bin/shortcuts", args, nil)
        case .appService:
            return nil
        }
    }

    /// 通过 macOS 公开 API `NSPerformService` 在主线程直调第三方应用服务（如第三方归档或网盘应用等）
    /// 延时 30 秒释放临时 Pasteboard，防止冷启动目标应用时读取竞态
    @MainActor
    public static func performAppService(_ action: QuickActionItem, on safeURLs: [URL]) -> Bool {
        let payload = prepareServiceSelection(safeURLs)
        guard !payload.urls.isEmpty else { return false }
        let pb = NSPasteboard.withUniqueName()
        pb.clearContents()
        _ = pb.writeObjects(payload.urls as [NSURL])
        pb.addTypes([legacyFilenamesPasteboardType], owner: nil)
        _ = pb.setPropertyList(payload.paths, forType: legacyFilenamesPasteboardType)
        var ok = NSPerformService(action.title, pb)
        if !ok && action.pathOrName != action.title {
            ok = NSPerformService(action.pathOrName, pb)
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 30.0) {
            pb.releaseGlobally()
        }
        return ok
    }

    /// 异步过滤云端未下载占位文件/目录后，统一安全执行快速操作、快捷指令或第三方应用 NSServices
    @discardableResult
    public static func runQuickAction(
        _ action: QuickActionItem,
        on urls: [URL],
        completion: (@Sendable (Bool, String?) -> Void)? = nil
    ) -> Int {
        // 主线程仅做 O(1) 顶层及软链目标占位检测，深层目录递归检查统一移至后台队列并加条目上限，绝不阻塞主线程 UI
        let topLevelSafe = urls.filter { url in
            guard url.isFileURL, !CloudGuard.isDatalessOrSymlinkTargetDataless(url) else { return false }
            let resolved = url.resolvingSymlinksInPath()
            return !CloudGuard.isDatalessOrSymlinkTargetDataless(resolved)
        }
        let skippedTopLevel = urls.count - topLevelSafe.count
        guard !topLevelSafe.isEmpty else {
            completion?(false, L("已跳过云端未下载文件", "Skipped cloud-only files"))
            return skippedTopLevel
        }
        DispatchQueue.global(qos: .userInitiated).async {
            var cloudLimitExceeded = false
            let safeURLs = topLevelSafe.filter { url in
                switch inspectDataless(at: url, maxItems: 5000) {
                case .clear:
                    return true
                case .datalessItem:
                    return false
                case .cloudScanLimitExceeded:
                    cloudLimitExceeded = true
                    return false
                }
            }
            guard !safeURLs.isEmpty else {
                let message = cloudLimitExceeded
                    ? L("所选云盘目录条目过多，无法确认全部已下载到本地，已跳过", "Selected cloud folder has too many items to verify all files are downloaded locally; skipped")
                    : L("所选目录包含云端未下载文件，已跳过", "Selected folder contains cloud-only files; skipped")
                completion?(false, message)
                return
            }
            if action.kind == .appService {
                DispatchQueue.main.async {
                    let ok = performAppService(action, on: safeURLs)
                    completion?(ok, ok ? nil : L("目标应用未能响应此服务", "Target app did not respond to this service"))
                }
                return
            }
            guard let invocation = buildQuickActionInvocation(action, safeURLs: safeURLs) else {
                completion?(false, L("无效的快速操作参数", "Invalid Quick Action parameters"))
                return
            }
            let res = ToolLocator.run(
                executable: invocation.executable,
                arguments: invocation.arguments,
                stdinData: invocation.stdinData,
                timeoutSeconds: 120
            )
            if res.timedOut {
                completion?(false, L("执行超时（已自动终止）", "Execution timed out (terminated)"))
            } else if !res.succeeded {
                let err = res.stderr.trimmingCharacters(in: .whitespacesAndNewlines)
                let brief = err.isEmpty ? L("退出码 \(res.exitCode)", "Exit code \(res.exitCode)") : String(err.prefix(80))
                completion?(false, brief)
            } else {
                completion?(true, nil)
            }
        }
        return skippedTopLevel
    }

    // MARK: - 桌面壁纸设置（A2）

    /// 将图片设为当前屏幕或所有屏幕的 macOS 桌面壁纸
    @MainActor
    @discardableResult
    public static func setDesktopWallpaper(imageURL: URL, allScreens: Bool) -> Bool {
        guard !CloudGuard.isDatalessOrSymlinkTargetDataless(imageURL) else { return false }
        let screens: [NSScreen]
        if allScreens {
            screens = NSScreen.screens
        } else if let current = NSScreen.main ?? NSScreen.screens.first {
            screens = [current]
        } else {
            return false
        }
        var succeeded = false
        for screen in screens {
            do {
                try NSWorkspace.shared.setDesktopImageURL(imageURL, for: screen, options: [:])
                succeeded = true
            } catch {
                continue
            }
        }
        return succeeded
    }

    // MARK: - SMB 文件共享检测与快捷管理（B4）

    public struct SMBShareInfo: Sendable {
        public let isShared: Bool
        public let shareName: String?
        public let smbEnabled: Bool
        public let hostHint: String
    }

    /// 检查指定文件夹当前是否已加入 macOS SMB 文件共享列表（调用原生 /usr/sbin/sharing -l）
    public static func inspectSMBShareStatus(for directoryURL: URL) -> SMBShareInfo {
        let stdPath = directoryURL.standardizedFileURL.path
        let host = Host.current().localizedName ?? ProcessInfo.processInfo.hostName
        let res = ToolLocator.run(executable: "/usr/sbin/sharing", arguments: ["-l"], timeoutSeconds: 5.0)
        guard res.succeeded || !res.stdout.isEmpty else {
            return SMBShareInfo(isShared: false, shareName: nil, smbEnabled: false, hostHint: host)
        }
        let output = res.stdout
        var currentName: String?
        var matchedName: String?
        var matchedSMB = false
        for rawLine in output.components(separatedBy: .newlines) {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            if line.hasPrefix("name:") {
                currentName = line.replacingOccurrences(of: "name:", with: "").trimmingCharacters(in: .whitespaces)
            } else if line.hasPrefix("path:") {
                let pathVal = line.replacingOccurrences(of: "path:", with: "").trimmingCharacters(in: .whitespaces)
                let normVal = URL(fileURLWithPath: pathVal).standardizedFileURL.path
                if normVal == stdPath {
                    matchedName = currentName ?? directoryURL.lastPathComponent
                } else if matchedName != nil {
                    break
                }
            } else if matchedName != nil && line.lowercased().contains("smb") {
                if line.contains("1") || line.lowercased().contains("yes") || line.lowercased().contains("shared") {
                    matchedSMB = true
                }
            }
        }
        return SMBShareInfo(isShared: matchedName != nil, shareName: matchedName, smbEnabled: matchedSMB || matchedName != nil, hostHint: host)
    }

    /// 打开系统设置 → 通用 → 共享（文件共享 SMB 管理页）
    @MainActor
    public static func openFileSharingSettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.Sharing-Settings.extension?Services_PersonalFileSharing") {
            NSWorkspace.shared.open(url)
        } else if let fallback = URL(string: "x-apple.systempreferences:com.apple.preferences.sharing") {
            NSWorkspace.shared.open(fallback)
        }
    }

    // MARK: - 打开系统 AirDrop 窗口（D5）

    /// 当未选中文件而点击侧边栏「隔空投送」时，直接唤起 macOS AirDrop 窗口
    @MainActor
    public static func openAirDropWindow() {
        let airDropAppPath = "/System/Library/CoreServices/Finder.app/Contents/Applications/AirDrop.app"
        if FileManager.default.fileExists(atPath: airDropAppPath) {
            NSWorkspace.shared.open(URL(fileURLWithPath: airDropAppPath))
            return
        }
        if let url = URL(string: "nwnode://domain-AirDrop") {
            NSWorkspace.shared.open(url)
        }
    }
}
