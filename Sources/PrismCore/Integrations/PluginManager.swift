import Foundation
import Darwin
import ImageIO
import CryptoKit

public enum PluginKind: String, Codable, Sendable, CaseIterable {
    case action = "action"
    case preview = "preview"
    case column = "column"
    case device = "device"
    case tool = "tool"

    public var displayName: String {
        switch self {
        case .action: return L("右键动作", "Action")
        case .preview: return L("自定义预览", "Preview")
        case .column: return L("扩展属性列", "Column")
        case .device: return L("外部设备桥接", "Device Bridge")
        case .tool: return L("独立工具", "Standalone Tool")
        }
    }
}

/// 每个 Addon 独立可调的权限等级（Agent Harness 工作区权限模型）
public enum AddonPermissionLevel: String, Codable, Sendable, CaseIterable {
    case readOnly = "readOnly"
    case scopedDirectories = "scopedDirectories"
    case standardUser = "standardUser"
    case unrestricted = "unrestricted"

    public var displayName: String {
        switch self {
        case .readOnly: return L("工作区只读（OS 沙盒禁写 · 仅查当前目录）", "Read-Only (OS Sandbox Write-Denied)")
        case .scopedDirectories: return L("限定目录读写（OS Seatbelt 沙盒限制写入）", "Scoped Directories (OS Seatbelt Sandbox)")
        case .standardUser: return L("受控全盘（宿主用户权限 · 写删需确认）", "Controlled Full Disk (Host User · Confirm Writes)")
        case .unrestricted: return L("全局完全开放（宿主完整权限 · 可建插件）", "Unrestricted (Full Host Access & Addons)")
        }
    }

    public var shortBadge: String {
        switch self {
        case .readOnly: return L("工作区只读", "Read-Only")
        case .scopedDirectories: return L("限定目录读写", "Scoped Folders")
        case .standardUser: return L("受控全盘·需确认", "Full · Confirm")
        case .unrestricted: return L("全局完全开放", "Unrestricted")
        }
    }
}

/// 单个 Addon 的精细权限策略（持久化于 plugins_state.json）
public struct AddonPermissionPolicy: Codable, Equatable, Sendable {
    public var level: AddonPermissionLevel
    public var allowedDirectories: [String]
    public var allowNetwork: Bool
    public var allowCreateAddons: Bool

    public init(
        level: AddonPermissionLevel = .standardUser,
        allowedDirectories: [String] = [],
        allowNetwork: Bool = false,
        allowCreateAddons: Bool = false
    ) {
        self.level = level
        self.allowedDirectories = allowedDirectories
        self.allowNetwork = allowNetwork
        self.allowCreateAddons = allowCreateAddons
    }

    /// 将路径（含尚未创建的子路径）解析至真实规范路径，彻底防止授权目录内符号链接越界绕过
    public static func canonicalResolvedPath(_ path: String) -> String {
        let fm = FileManager.default
        let url = URL(fileURLWithPath: path).standardizedFileURL
        if fm.fileExists(atPath: url.path) {
            return url.resolvingSymlinksInPath().standardizedFileURL.path
        }
        var current = url
        var tail: [String] = []
        while current.path != "/" && !fm.fileExists(atPath: current.path) {
            tail.append(current.lastPathComponent)
            current = current.deletingLastPathComponent()
        }
        var resolved = current.resolvingSymlinksInPath().standardizedFileURL
        for comp in tail.reversed() {
            resolved.appendPathComponent(comp)
        }
        return resolved.standardizedFileURL.path
    }

    /// 校验目标路径是否在当前权限策略允许范围内
    public func isPathAllowed(_ path: String) -> Bool {
        let std = Self.canonicalResolvedPath(path)
        switch level {
        case .unrestricted, .standardUser, .readOnly:
            return true
        case .scopedDirectories:
            guard !allowedDirectories.isEmpty else { return false }
            for allowed in allowedDirectories {
                let norm = Self.canonicalResolvedPath(allowed)
                if std == norm || std.hasPrefix(norm.hasSuffix("/") ? norm : norm + "/") {
                    return true
                }
            }
            return false
        }
    }

    public var canWriteFiles: Bool {
        switch level {
        case .readOnly: return false
        case .scopedDirectories, .standardUser, .unrestricted: return true
        }
    }

    public var effectiveCanCreateAddons: Bool {
        level == .unrestricted || allowCreateAddons
    }
}

public enum AddonParameterType: String, Codable, Sendable, CaseIterable {
    case text
    case number
    case slider
    case toggle
    case select
    case file
    case folder
}

public struct AddonParameterSpec: Codable, Sendable, Equatable {
    public let key: String
    public let label: String
    public let type: AddonParameterType
    public let defaultValue: String?
    public let placeholder: String?
    public let options: [String]?
    public let min: Double?
    public let max: Double?
    public let step: Double?
    public let required: Bool?

    enum CodingKeys: String, CodingKey {
        case key, label, type, defaultValue, placeholder, options, min, max, step, required
    }

    public init(
        key: String,
        label: String,
        type: AddonParameterType,
        defaultValue: String? = nil,
        placeholder: String? = nil,
        options: [String]? = nil,
        min: Double? = nil,
        max: Double? = nil,
        step: Double? = nil,
        required: Bool? = nil
    ) {
        self.key = key
        self.label = label
        self.type = type
        self.defaultValue = defaultValue
        self.placeholder = placeholder
        self.options = options
        self.min = min
        self.max = max
        self.step = step
        self.required = required
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.key = try c.decode(String.self, forKey: .key)
        self.label = try c.decode(String.self, forKey: .label)
        self.type = try c.decode(AddonParameterType.self, forKey: .type)
        if let s = try? c.decodeIfPresent(String.self, forKey: .defaultValue) {
            self.defaultValue = s
        } else if let b = try? c.decodeIfPresent(Bool.self, forKey: .defaultValue) {
            self.defaultValue = b ? "true" : "false"
        } else if let i = try? c.decodeIfPresent(Int.self, forKey: .defaultValue) {
            self.defaultValue = String(i)
        } else if let d = try? c.decodeIfPresent(Double.self, forKey: .defaultValue) {
            self.defaultValue = String(d)
        } else {
            self.defaultValue = nil
        }
        self.placeholder = try c.decodeIfPresent(String.self, forKey: .placeholder)
        self.options = try c.decodeIfPresent([String].self, forKey: .options)
        self.min = try c.decodeIfPresent(Double.self, forKey: .min)
        self.max = try c.decodeIfPresent(Double.self, forKey: .max)
        self.step = try c.decodeIfPresent(Double.self, forKey: .step)
        self.required = try c.decodeIfPresent(Bool.self, forKey: .required)
    }
}

public struct AddonRequirement: Codable, Sendable, Equatable {
    public let tool: String
    public let brew: String?
    public let note: String?

    enum CodingKeys: String, CodingKey {
        case tool, brew, note
    }

    public init(tool: String, brew: String? = nil, note: String? = nil) {
        self.tool = tool
        self.brew = brew
        self.note = note
    }

    public init(from decoder: Decoder) throws {
        if let single = try? decoder.singleValueContainer(),
           let toolName = try? single.decode(String.self) {
            self.tool = toolName
            self.brew = toolName
            self.note = nil
            return
        }
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.tool = try c.decode(String.self, forKey: .tool)
        self.brew = try c.decodeIfPresent(String.self, forKey: .brew)
        self.note = try c.decodeIfPresent(String.self, forKey: .note)
    }
}

public struct AddonRequirementStatus: Sendable, Equatable {
    public let requirement: AddonRequirement
    public let isAvailable: Bool
    public let resolvedPath: String?

    public init(requirement: AddonRequirement, isAvailable: Bool, resolvedPath: String?) {
        self.requirement = requirement
        self.isAvailable = isAvailable
        self.resolvedPath = resolvedPath
    }
}

public struct PluginProgressEvent: Sendable, Equatable {
    public let progress: Double?
    public let message: String?

    public init(progress: Double?, message: String?) {
        self.progress = progress
        self.message = message
    }
}

public struct AddonPreviewOutput: Codable, Sendable, Equatable {
    public let title: String?
    public let text: String?
    public let metadata: [[String]]?
    public let imagePath: String?
    /// 后台线程经 O_NOFOLLOW 校验并下采样后的 PNG 图像数据（主线程零磁盘 IO / 零 TOCTOU 直接展示）
    public let previewImageData: Data?

    enum CodingKeys: String, CodingKey {
        case title, text, metadata, imagePath
    }

    public init(
        title: String? = nil,
        text: String? = nil,
        metadata: [[String]]? = nil,
        imagePath: String? = nil,
        previewImageData: Data? = nil
    ) {
        self.title = title
        self.text = text
        self.metadata = metadata
        self.imagePath = imagePath
        self.previewImageData = previewImageData
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.title = try c.decodeIfPresent(String.self, forKey: .title)
        self.text = try c.decodeIfPresent(String.self, forKey: .text)
        self.metadata = try c.decodeIfPresent([[String]].self, forKey: .metadata)
        self.imagePath = try c.decodeIfPresent(String.self, forKey: .imagePath)
        self.previewImageData = nil
    }
}

public struct AddonParameterValidationError: Error, LocalizedError, Equatable, Sendable {
    public let message: String
    public init(_ message: String) { self.message = message }
    public var errorDescription: String? { message }
}

public struct AddonColumnBatchOutput: Codable, Sendable, Equatable {
    public let values: [String: String]

    public init(values: [String: String]) {
        self.values = values
    }
}

/// 复合能力插件多入口声明（允许单个 `.prismaddon` 同时提供 `action` + `preview` + `column`，100% 向后兼容单一 `kind`）
public struct PluginCapabilities: Codable, Equatable, Sendable {
    public let action: String?
    public let preview: String?
    public let column: String?

    public init(action: String? = nil, preview: String? = nil, column: String? = nil) {
        self.action = action
        self.preview = preview
        self.column = column
    }
}

/// 插件 manifest 可选轻量多语言覆盖表（如 `"i18n": { "en": { "name": "...", "columnTitle": "PDF Info" } }`）
public struct PluginManifestLocalization: Codable, Sendable, Equatable {
    public let name: String?
    public let description: String?
    public let columnTitle: String?
    public let parameters: [String: String]?
    public let parameterPlaceholders: [String: String]?

    public init(
        name: String? = nil,
        description: String? = nil,
        columnTitle: String? = nil,
        parameters: [String: String]? = nil,
        parameterPlaceholders: [String: String]? = nil
    ) {
        self.name = name
        self.description = description
        self.columnTitle = columnTitle
        self.parameters = parameters
        self.parameterPlaceholders = parameterPlaceholders
    }
}

public struct PrismPluginManifest: Identifiable, Codable, Sendable {
    public let id: String
    public let name: String
    public let version: String
    public let addonPlatformVersion: String?
    public let author: String?
    public let description: String
    public let kind: PluginKind
    public let executable: String
    public let icon: String?
    public let extensions: [String]?
    public let minPrismVersion: String?
    public let parameters: [AddonParameterSpec]?
    public let skipParameterSheetByDefault: Bool?
    public let requires: [AddonRequirement]?
    public let timeoutSeconds: Double?
    public let columnTitle: String?
    public let columnWidth: Double?
    public let capabilities: PluginCapabilities?
    public let i18n: [String: PluginManifestLocalization]?
    public let localization: PluginLocalizationConfig?
    public var directoryPath: String?
    public var isEnabled: Bool
    public var permissionPolicy: AddonPermissionPolicy

    enum CodingKeys: String, CodingKey {
        case id, name, version, addonPlatformVersion, author, description, kind, executable, icon, extensions, minPrismVersion
        case parameters, skipParameterSheetByDefault, requires, timeoutSeconds, columnTitle, columnWidth, capabilities, i18n, localization
    }

    public init(
        id: String,
        name: String,
        version: String,
        addonPlatformVersion: String? = nil,
        author: String? = nil,
        description: String,
        kind: PluginKind,
        executable: String,
        icon: String? = nil,
        extensions: [String]? = nil,
        minPrismVersion: String? = nil,
        parameters: [AddonParameterSpec]? = nil,
        skipParameterSheetByDefault: Bool? = nil,
        requires: [AddonRequirement]? = nil,
        timeoutSeconds: Double? = nil,
        columnTitle: String? = nil,
        columnWidth: Double? = nil,
        capabilities: PluginCapabilities? = nil,
        i18n: [String: PluginManifestLocalization]? = nil,
        localization: PluginLocalizationConfig? = nil,
        directoryPath: String? = nil,
        isEnabled: Bool = true,
        permissionPolicy: AddonPermissionPolicy = AddonPermissionPolicy()
    ) {
        self.id = id
        self.name = name
        self.version = version
        self.addonPlatformVersion = addonPlatformVersion
        self.author = author
        self.description = description
        self.kind = kind
        self.executable = executable
        self.icon = icon
        self.extensions = extensions
        self.minPrismVersion = minPrismVersion
        self.parameters = parameters
        self.skipParameterSheetByDefault = skipParameterSheetByDefault
        self.requires = requires
        self.timeoutSeconds = timeoutSeconds
        self.columnTitle = columnTitle
        self.columnWidth = columnWidth
        self.capabilities = capabilities
        self.i18n = i18n
        self.localization = localization
        self.directoryPath = directoryPath
        self.isEnabled = isEnabled
        self.permissionPolicy = permissionPolicy
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.id = try c.decode(String.self, forKey: .id)
        self.name = try c.decode(String.self, forKey: .name)
        self.version = try c.decode(String.self, forKey: .version)
        self.addonPlatformVersion = try c.decodeIfPresent(String.self, forKey: .addonPlatformVersion)
        self.author = try c.decodeIfPresent(String.self, forKey: .author)
        self.description = try c.decode(String.self, forKey: .description)
        self.kind = try c.decode(PluginKind.self, forKey: .kind)
        self.executable = try c.decode(String.self, forKey: .executable)
        self.icon = try c.decodeIfPresent(String.self, forKey: .icon)
        self.extensions = try c.decodeIfPresent([String].self, forKey: .extensions)
        self.minPrismVersion = try c.decodeIfPresent(String.self, forKey: .minPrismVersion)
        self.parameters = try c.decodeIfPresent([AddonParameterSpec].self, forKey: .parameters)
        self.skipParameterSheetByDefault = try c.decodeIfPresent(Bool.self, forKey: .skipParameterSheetByDefault)
        self.requires = try c.decodeIfPresent([AddonRequirement].self, forKey: .requires)
        self.timeoutSeconds = try c.decodeIfPresent(Double.self, forKey: .timeoutSeconds)
        self.columnTitle = try c.decodeIfPresent(String.self, forKey: .columnTitle)
        self.columnWidth = try c.decodeIfPresent(Double.self, forKey: .columnWidth)
        self.capabilities = try c.decodeIfPresent(PluginCapabilities.self, forKey: .capabilities)
        self.i18n = try c.decodeIfPresent([String: PluginManifestLocalization].self, forKey: .i18n)
        self.localization = try c.decodeIfPresent(PluginLocalizationConfig.self, forKey: .localization)
        self.directoryPath = nil
        self.isEnabled = true
        self.permissionPolicy = AddonPermissionPolicy()
    }

    /// 是否显式声明了 `addonPlatformVersion`
    public var hasExplicitPlatformVersion: Bool {
        guard let raw = addonPlatformVersion?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty else {
            return false
        }
        let cleaned = (raw.hasPrefix("v") || raw.hasPrefix("V")) ? String(raw.dropFirst()) : raw
        return !cleaned.isEmpty
    }

    /// 生效的 Prism Addon 平台规范版本（优先读取声明，缺省时按能力特征向后兼容自动推断）
    public var effectiveAddonPlatformVersion: String {
        if let raw = addonPlatformVersion?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty {
            let cleaned = (raw.hasPrefix("v") || raw.hasPrefix("V")) ? String(raw.dropFirst()) : raw
            if !cleaned.isEmpty { return cleaned }
        }
        if localization != nil {
            return "2.3"
        }
        if let dirPath = directoryPath, !dirPath.isEmpty {
            let localesURL = URL(fileURLWithPath: dirPath, isDirectory: true).appendingPathComponent("locales", isDirectory: true)
            var st = stat()
            if lstat(localesURL.path, &st) == 0, (st.st_mode & S_IFMT) == S_IFDIR,
               let items = try? FileManager.default.contentsOfDirectory(atPath: localesURL.path),
               items.contains(where: { $0.lowercased().hasSuffix(".json") }) {
                return "2.3"
            }
        }
        if capabilities != nil || (parameters?.isEmpty == false) || (requires?.isEmpty == false) {
            return "2.1"
        }
        return "2.0"
    }

    /// 返回指定能力槽对应的可执行入口路径（支持单一 `kind` 与复合 `capabilities`）
    public func executable(for targetKind: PluginKind) -> String? {
        switch targetKind {
        case .action:
            if let cap = capabilities?.action?.trimmingCharacters(in: .whitespacesAndNewlines), !cap.isEmpty {
                return cap
            }
            return kind == .action ? executable : nil
        case .preview:
            if let cap = capabilities?.preview?.trimmingCharacters(in: .whitespacesAndNewlines), !cap.isEmpty {
                return cap
            }
            return kind == .preview ? executable : nil
        case .column:
            if let cap = capabilities?.column?.trimmingCharacters(in: .whitespacesAndNewlines), !cap.isEmpty {
                return cap
            }
            return kind == .column ? executable : nil
        default:
            return kind == targetKind ? executable : nil
        }
    }

    public func supports(_ targetKind: PluginKind) -> Bool {
        executable(for: targetKind) != nil
    }

    /// 动作插件有效超时秒数（默认 30s，合法区间 5s...3600s）
    public var effectiveTimeoutSeconds: TimeInterval {
        let raw = timeoutSeconds ?? 30.0
        return min(max(raw, 5.0), 3600.0)
    }

    /// `kind == .column` 插件注册到列表视图的列 ID
    public var columnDefinitionID: String {
        "\(ColumnDefinition.addonColumnPrefix)\(id)"
    }

    /// 按当前（或指定）语言码解析 `manifest.json` 的可选 `i18n` 覆盖表（先精确匹配如 `zh-Hans`，再退化匹配语言前缀如 `en` / `zh`）
    public func resolvedLocalization(for languageCode: String? = nil) -> PluginManifestLocalization? {
        guard let i18n, !i18n.isEmpty else { return nil }
        let code = (languageCode ?? LocalizationManager.shared.resolvedLanguageCode()).lowercased()
        if let exact = i18n.first(where: { $0.key.lowercased() == code })?.value {
            return exact
        }
        let prefix = String(code.split(separator: "-").first ?? Substring(code))
        if let short = i18n.first(where: { $0.key.lowercased() == prefix })?.value {
            return short
        }
        return nil
    }

    public func localizedName(for languageCode: String? = nil) -> String {
        if let loc = resolvedLocalization(for: languageCode)?.name?.trimmingCharacters(in: .whitespacesAndNewlines), !loc.isEmpty {
            return loc
        }
        return name
    }

    public var localizedName: String { localizedName(for: nil) }

    public func localizedDescription(for languageCode: String? = nil) -> String {
        if let loc = resolvedLocalization(for: languageCode)?.description?.trimmingCharacters(in: .whitespacesAndNewlines), !loc.isEmpty {
            return loc
        }
        return description
    }

    public var localizedDescription: String { localizedDescription(for: nil) }

    public func localizedParameterLabel(for spec: AddonParameterSpec, languageCode: String? = nil) -> String {
        if let loc = resolvedLocalization(for: languageCode)?.parameters?[spec.key]?.trimmingCharacters(in: .whitespacesAndNewlines), !loc.isEmpty {
            return loc
        }
        return spec.label
    }

    public func localizedParameterPlaceholder(for spec: AddonParameterSpec, languageCode: String? = nil) -> String? {
        if let loc = resolvedLocalization(for: languageCode)?.parameterPlaceholders?[spec.key]?.trimmingCharacters(in: .whitespacesAndNewlines), !loc.isEmpty {
            return loc
        }
        return spec.placeholder
    }

    public func effectiveColumnTitle(for languageCode: String? = nil) -> String {
        if let loc = resolvedLocalization(for: languageCode)?.columnTitle?.trimmingCharacters(in: .whitespacesAndNewlines), !loc.isEmpty {
            return loc
        }
        if let custom = columnTitle?.trimmingCharacters(in: .whitespacesAndNewlines), !custom.isEmpty {
            return custom
        }
        return localizedName(for: languageCode)
    }

    public var effectiveColumnTitle: String { effectiveColumnTitle(for: nil) }

    public var effectiveColumnWidth: CGFloat {
        CGFloat(min(max(columnWidth ?? 130.0, 64.0), 420.0))
    }

    public func matchesExtension(_ ext: String) -> Bool {
        guard let exts = extensions, !exts.isEmpty else { return true }
        let normalized = ext.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "."))
        for pattern in exts {
            let clean = pattern.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: ". "))
            if clean == "*" || clean == normalized {
                return true
            }
        }
        return false
    }
}

/// 插件按需请求宿主弹出原生独立面板（零编译 Swift/WKWebView 壳，关闭窗口时宿主自动回收可选回环服务进程）
public struct AddonPanelRequest: Codable, Equatable, Sendable {
    public let title: String?
    /// 本地回环 HTTP 地址（仅允许 127.0.0.1 或 localhost 端口）
    public let url: String?
    /// 插件目录内的静态 HTML 相对路径（严格防路径穿越，不得越出插件目录）
    public let htmlPath: String?
    public let width: Double?
    public let height: Double?
    /// 可选：插件启动的本地回环服务 PID，窗口关闭时由宿主发送 SIGTERM 回收
    public let pid: Int32?

    public init(
        title: String? = nil,
        url: String? = nil,
        htmlPath: String? = nil,
        width: Double? = nil,
        height: Double? = nil,
        pid: Int32? = nil
    ) {
        self.title = title
        self.url = url
        self.htmlPath = htmlPath
        self.width = width
        self.height = height
        self.pid = pid
    }

    /// 严格校验目标地址：仅允许本地回环 127.0.0.1 / localhost HTTP 端口（禁止 userinfo）或插件目录内的静态 HTML 文件（禁止目录与越权软链）
    public func validatedTarget(pluginDirectory: URL?) -> (url: URL, readAccessDirectory: URL?)? {
        if let rawURL = url?.trimmingCharacters(in: .whitespacesAndNewlines), !rawURL.isEmpty {
            guard let comps = URLComponents(string: rawURL),
                  comps.scheme?.lowercased() == "http",
                  comps.user == nil, comps.password == nil,
                  let host = comps.host?.lowercased(),
                  host == "127.0.0.1" || host == "localhost",
                  let port = comps.port, port > 0 && port <= 65535,
                  let resolved = comps.url else {
                return nil
            }
            return (resolved, nil)
        }
        if let rawHTML = htmlPath?.trimmingCharacters(in: .whitespacesAndNewlines), !rawHTML.isEmpty,
           let pluginDir = pluginDirectory {
            guard !rawHTML.hasPrefix("/"), !rawHTML.contains("\0") else { return nil }
            let stdRoot = pluginDir.resolvingSymlinksInPath().standardizedFileURL.path
            let rootPrefix = stdRoot.hasSuffix("/") ? stdRoot : (stdRoot + "/")
            let candidate = pluginDir.appendingPathComponent(rawHTML).resolvingSymlinksInPath().standardizedFileURL
            var isDir: ObjCBool = false
            guard candidate.path.hasPrefix(rootPrefix),
                  FileManager.default.fileExists(atPath: candidate.path, isDirectory: &isDir),
                  !isDir.boolValue else {
                return nil
            }
            return (candidate, URL(fileURLWithPath: stdRoot, isDirectory: true))
        }
        return nil
    }
}

/// Addon 面板安全校验纯逻辑（纳入 PrismCore 以便自动化回归测试直接验证）
public enum AddonPanelSecurityPolicy {
    public struct VerifiedServerProcess: Sendable, Equatable {
        public let pid: pid_t
        public let startSec: UInt64
        public let startUsec: UInt64

        public init(pid: pid_t, startSec: UInt64, startUsec: UInt64) {
            self.pid = pid
            self.startSec = startSec
            self.startUsec = startUsec
        }
    }

    public enum NavigationDecision: Sendable, Equatable {
        case allow
        case openExternal
        case cancel
    }

    /// 查询进程 BSD 信息（UID + 启动时间戳，用于归属核验与防 PID 复用）
    public static func processIdentity(for pid: pid_t) -> (uid: uid_t, ppid: pid_t, startSec: UInt64, startUsec: UInt64)? {
        guard pid > 1 else { return nil }
        var info = proc_bsdinfo()
        let size = Int32(MemoryLayout<proc_bsdinfo>.stride)
        let ret = proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size)
        guard ret == size else { return nil }
        return (info.pbi_uid, pid_t(info.pbi_ppid), info.pbi_start_tvsec, info.pbi_start_tvusec)
    }

    /// 读取进程可执行文件路径与严格按 argc 截断的 argv[] 参数串（排除 envp[] 防止环境变量伪造命中插件目录）
    private static func processExecutableAndArgs(for pid: pid_t) -> (execPath: String?, argv: [String]) {
        var pathBuf = [CChar](repeating: 0, count: Int(MAXPATHLEN))
        let pathLen = proc_pidpath(pid, &pathBuf, UInt32(pathBuf.count))
        let execPath: String? = pathLen > 0 ? String(cString: pathBuf) : nil

        var mib: [Int32] = [CTL_KERN, KERN_PROCARGS2, pid]
        var bufSize: Int = 0
        guard sysctl(&mib, 3, nil, &bufSize, nil, 0) == 0, bufSize > MemoryLayout<Int32>.size, bufSize <= 262_144 else {
            return (execPath, [])
        }
        var buf = [UInt8](repeating: 0, count: bufSize)
        guard sysctl(&mib, 3, &buf, &bufSize, nil, 0) == 0, bufSize > MemoryLayout<Int32>.size else {
            return (execPath, [])
        }
        let argc: Int = buf.withUnsafeBytes { raw in
            Int(raw.loadUnaligned(as: Int32.self))
        }
        guard argc > 0 else { return (execPath, []) }
        var idx = MemoryLayout<Int32>.size
        // 跳过 exec_path C 字符串
        while idx < bufSize && buf[idx] != 0 { idx += 1 }
        // 跳过 exec_path 与 argv[0] 之间的 NUL 填充
        while idx < bufSize && buf[idx] == 0 { idx += 1 }
        var args: [String] = []
        args.reserveCapacity(min(argc, 64))
        while idx < bufSize && args.count < argc {
            let start = idx
            while idx < bufSize && buf[idx] != 0 { idx += 1 }
            if idx > start {
                args.append(String(decoding: buf[start..<idx], as: UTF8.self))
            } else {
                args.append("")
            }
            idx += 1
        }
        return (execPath, args)
    }

    /// 为 Addon 面板 WKWebView 生成出站子资源拦截规则 JSON（WKContentRuleList）
    /// 注意：WebKit WKContentRuleList 不支持正则 `|` 析取符或分组 `?`，必须拆分为多条独立规则
    public static func buildContentRuleListJSON(
        isFilePanel: Bool,
        allowNetwork: Bool,
        allowedHost: String?,
        allowedPort: Int?
    ) -> String {
        var rules: [[String: Any]] = []
        let schemes = ["http", "https", "ws", "wss"]
        if isFilePanel || !allowNetwork {
            for scheme in schemes {
                rules.append([
                    "trigger": [
                        "url-filter": "^\(scheme)://.*"
                    ],
                    "action": [
                        "type": "block"
                    ]
                ])
            }
            if !isFilePanel, let host = allowedHost?.lowercased(), let port = allowedPort {
                let escapedHost = NSRegularExpression.escapedPattern(for: host)
                for scheme in schemes {
                    for suffix in ["/", "$"] {
                        rules.append([
                            "trigger": [
                                "url-filter": "^\(scheme)://\(escapedHost):\(port)\(suffix)"
                            ],
                            "action": [
                                "type": "ignore-previous-rules"
                            ]
                        ])
                    }
                }
            }
        }
        guard let data = try? JSONSerialization.data(withJSONObject: rules, options: [.sortedKeys]),
              let json = String(data: data, encoding: .utf8) else {
            return "["
                + "{\"action\":{\"type\":\"block\"},\"trigger\":{\"url-filter\":\"^http://.*\"}},"
                + "{\"action\":{\"type\":\"block\"},\"trigger\":{\"url-filter\":\"^https://.*\"}},"
                + "{\"action\":{\"type\":\"block\"},\"trigger\":{\"url-filter\":\"^ws://.*\"}},"
                + "{\"action\":{\"type\":\"block\"},\"trigger\":{\"url-filter\":\"^wss://.*\"}}"
                + "]"
        }
        return json
    }

    /// 剥离 ASCII 控制字符与 Unicode BIDI 欺骗字符（用于 toast / 状态栏安全显示）
    public static func sanitizeDisplayText(_ raw: String, maxLength: Int = 240) -> String {
        let cleaned = String(raw.unicodeScalars.filter { scalar in
            let v = scalar.value
            if v < 0x20 || v == 0x7F { return false }
            if (0x202A...0x202E).contains(v) || (0x2066...0x2069).contains(v) || v == 0x200E || v == 0x200F { return false }
            return true
        }).trimmingCharacters(in: .whitespacesAndNewlines)
        if cleaned.count > maxLength {
            return String(cleaned.prefix(maxLength)) + "…"
        }
        return cleaned
    }

    /// 打开面板时严格核验插件上报的 server PID：拒绝 Prism 自身/父进程/他用户进程/非本插件派生的无关进程（精确 argv 元素校验，杜绝子串误杀）
    public static func captureVerifiedServerProcess(pid: Int32?, pluginDirectoryPath: String?) -> VerifiedServerProcess? {
        guard let rawPID = pid, rawPID > 1 else { return nil }
        let targetPID = pid_t(rawPID)
        guard targetPID != getpid(), targetPID != getppid() else { return nil }
        guard let ident = processIdentity(for: targetPID), ident.uid == getuid() else { return nil }
        guard let rawPluginDir = pluginDirectoryPath?.trimmingCharacters(in: .whitespacesAndNewlines), !rawPluginDir.isEmpty else {
            return nil
        }
        let stdPluginDir = URL(fileURLWithPath: rawPluginDir, isDirectory: true).resolvingSymlinksInPath().standardizedFileURL.path
        let dirPrefix = stdPluginDir.hasSuffix("/") ? stdPluginDir : (stdPluginDir + "/")
        let rawPrefix = rawPluginDir.hasSuffix("/") ? rawPluginDir : (rawPluginDir + "/")

        let (execPath, argv) = processExecutableAndArgs(for: targetPID)
        let execInPlugin: Bool = {
            guard let ep = execPath else { return false }
            let stdExec = URL(fileURLWithPath: ep).resolvingSymlinksInPath().standardizedFileURL.path
            return stdExec.hasPrefix(dirPrefix) || ep.hasPrefix(rawPrefix)
        }()
        // 仅核验独立 argv 路径参数（如解释器执行的脚本路径），不再对拼接字符串做模糊子串匹配
        let argMatchesPlugin: Bool = argv.dropFirst().contains { arg in
            let trimmed = arg.trimmingCharacters(in: .whitespacesAndNewlines)
            guard trimmed.hasPrefix("/") else { return false }
            if trimmed == stdPluginDir || trimmed == rawPluginDir { return true }
            if trimmed.hasPrefix(dirPrefix) || trimmed.hasPrefix(rawPrefix) {
                let stdArg = URL(fileURLWithPath: trimmed).resolvingSymlinksInPath().standardizedFileURL.path
                return stdArg == stdPluginDir || stdArg.hasPrefix(dirPrefix)
            }
            return false
        }
        guard execInPlugin || argMatchesPlugin else { return nil }

        return VerifiedServerProcess(pid: targetPID, startSec: ident.startSec, startUsec: ident.startUsec)
    }

    /// 关闭面板前二次核验 UID 与启动时间戳完全一致，发送 SIGTERM 后短等待并在仍存活且身份一致时升级 SIGKILL
    @discardableResult
    public static func terminateVerifiedServerProcess(_ verified: VerifiedServerProcess) -> Bool {
        guard verified.pid > 1, verified.pid != getpid(), verified.pid != getppid() else { return false }
        func matchesIdentity() -> Bool {
            guard let current = processIdentity(for: verified.pid) else { return false }
            return current.uid == getuid()
                && current.startSec == verified.startSec
                && current.startUsec == verified.startUsec
        }
        guard matchesIdentity() else { return false }
        let rc = kill(verified.pid, SIGTERM)
        guard rc == 0 else { return false }
        // 短暂轮询等待优雅退出，若忽略 SIGTERM 则在二次核验身份后升级 SIGKILL
        for _ in 0..<6 {
            usleep(25_000)
            if !matchesIdentity() { return true }
        }
        if matchesIdentity() {
            _ = kill(verified.pid, SIGKILL)
        }
        return true
    }

    /// Addon 面板导航决策：全帧拦截 data:，全帧强校验 blob: 回环前缀，仅允许主框架用户点击打开外链
    public static func decideNavigation(
        url: URL,
        isMainFrame: Bool,
        isLinkActivated: Bool,
        allowedHost: String?,
        allowedPort: Int?,
        allowedRootPath: String?
    ) -> NavigationDecision {
        let scheme = url.scheme?.lowercased() ?? ""
        if scheme == "about" {
            return url.absoluteString.lowercased() == "about:blank" ? .allow : .cancel
        }
        if scheme == "data" {
            return .cancel
        }
        if scheme == "blob" {
            if let allowedHost, let allowedPort {
                let expectedPrefix = "blob:" + "http" + "://\(allowedHost.lowercased()):\(allowedPort)/"
                return url.absoluteString.lowercased().hasPrefix(expectedPrefix) ? .allow : .cancel
            }
            return .cancel
        }
        if url.isFileURL {
            if let rootPrefix = allowedRootPath {
                let resolved = url.resolvingSymlinksInPath().standardizedFileURL.path
                return resolved.hasPrefix(rootPrefix) ? .allow : .cancel
            }
            return .cancel
        }
        if let allowedHost, let allowedPort,
           scheme == "http",
           let comps = URLComponents(url: url, resolvingAgainstBaseURL: false),
           comps.user == nil, comps.password == nil,
           comps.host?.lowercased() == allowedHost,
           comps.port == allowedPort {
            return .allow
        }
        if (scheme == "https" || scheme == "http") && isMainFrame && isLinkActivated {
            return .openExternal
        }
        return .cancel
    }

    /// 校验 window.prism.reveal(path) 是否位于允许作用域内，且不穿透越权符号链接；.scopedDirectories 仅放行已授权目录、插件目录与精确选中项
    public static func isAllowedRevealPath(
        _ rawPath: String,
        currentDirectory: URL?,
        selectedURLs: [URL],
        pluginDirectoryPath: String?,
        policy: AddonPermissionPolicy
    ) -> URL? {
        guard rawPath.hasPrefix("/"), !rawPath.contains("\0") else { return nil }
        let candidate = URL(fileURLWithPath: rawPath).standardizedFileURL
        var st = stat()
        guard lstat(candidate.path, &st) == 0 else { return nil }
        let resolved = candidate.resolvingSymlinksInPath().standardizedFileURL.path

        var allowedDirs: [String] = []
        if let pDir = pluginDirectoryPath, !pDir.isEmpty {
            allowedDirs.append(URL(fileURLWithPath: pDir, isDirectory: true).resolvingSymlinksInPath().standardizedFileURL.path)
        }
        for extra in policy.allowedDirectories where !extra.isEmpty {
            let expanded = (extra as NSString).expandingTildeInPath
            allowedDirs.append(URL(fileURLWithPath: expanded, isDirectory: true).resolvingSymlinksInPath().standardizedFileURL.path)
        }
        if policy.level == .scopedDirectories {
            for sel in selectedURLs {
                let selResolved = sel.resolvingSymlinksInPath().standardizedFileURL.path
                if resolved == selResolved { return candidate }
            }
        } else {
            if let cwd = currentDirectory {
                allowedDirs.append(cwd.resolvingSymlinksInPath().standardizedFileURL.path)
            }
            for sel in selectedURLs {
                let selResolved = sel.resolvingSymlinksInPath().standardizedFileURL.path
                if resolved == selResolved { return candidate }
                allowedDirs.append(sel.deletingLastPathComponent().resolvingSymlinksInPath().standardizedFileURL.path)
            }
        }
        for root in allowedDirs {
            let prefix = root.hasSuffix("/") ? root : (root + "/")
            if resolved == root || resolved.hasPrefix(prefix) {
                return candidate
            }
        }
        return nil
    }
}

/// 独立原生 GUI 插件（非 `openPanel`）的安全反向回调中心：由 Prism 在启动插件时通过 `stdin.callback.token` 签发一次性随机令牌，
/// 校验 `DistributedNotificationCenter` 消息令牌与 `AddonPanelSecurityPolicy.isAllowedRevealPath` 作用域后，安全执行 `refresh` / `toast` / `reveal`。
public enum AddonCallbackCenter {
    public static let notificationName = Notification.Name("com.nickel9740.prism.addonCallback")

    public enum VerifiedAction: Equatable, Sendable {
        case refresh
        case toast(String)
        case reveal(URL)
    }

    public struct VerifiedCallback: Equatable, Sendable {
        public let pluginId: String
        public let pluginName: String
        public let currentDirectory: URL
        public let action: VerifiedAction
    }

    private struct CallbackGrant: Sendable {
        let token: String
        let pluginId: String
        let pluginName: String
        let currentDirectory: URL
        let selectedURLs: [URL]
        let pluginDirectoryPath: String?
        let issuedAt: Date
    }

    private static let lock = NSLock()
    private static var grants: [String: CallbackGrant] = [:]
    private static let tokenTTL: TimeInterval = 4 * 3600
    private static let maxActiveGrants = 64

    private static func generateSecureToken() -> String {
        var bytes = [UInt8](repeating: 0, count: 32)
        let status = SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes)
        if status == errSecSuccess {
            return bytes.map { String(format: "%02x", $0) }.joined()
        }
        return UUID().uuidString.replacingOccurrences(of: "-", with: "") + UUID().uuidString.replacingOccurrences(of: "-", with: "")
    }

    private static func constantTimeEquals(_ a: String, _ b: String) -> Bool {
        let ab = Array(a.utf8)
        let bb = Array(b.utf8)
        guard ab.count == bb.count else { return false }
        var diff: UInt8 = 0
        for i in 0..<ab.count {
            diff |= ab[i] ^ bb[i]
        }
        return diff == 0
    }

    private static func pruneLocked(now: Date) {
        grants = grants.filter { now.timeIntervalSince($0.value.issuedAt) <= tokenTTL }
        if grants.count > maxActiveGrants {
            let sorted = grants.sorted { $0.value.issuedAt < $1.value.issuedAt }
            for item in sorted.prefix(grants.count - maxActiveGrants) {
                grants.removeValue(forKey: item.key)
            }
        }
    }

    /// 为即将执行的 action 插件签发绑定当前目录、选中项与插件权限的会话级短期回调令牌
    public static func issueToken(for plugin: PrismPluginManifest, currentDirectory: URL, selectedURLs: [URL]) -> String {
        let token = generateSecureToken()
        let now = Date()
        let grant = CallbackGrant(
            token: token,
            pluginId: plugin.id,
            pluginName: plugin.localizedName,
            currentDirectory: currentDirectory,
            selectedURLs: selectedURLs,
            pluginDirectoryPath: plugin.directoryPath,
            issuedAt: now
        )
        lock.lock()
        pruneLocked(now: now)
        grants[token] = grant
        lock.unlock()
        return token
    }

    /// 吊销指定插件的全部活跃回调令牌（禁用或卸载插件时立即生效）
    public static func revokeTokens(forPluginID pluginID: String) {
        lock.lock()
        grants = grants.filter { $0.value.pluginId != pluginID }
        lock.unlock()
    }

    /// 校验来自外部原生插件的回调载荷；令牌无效、超时、插件已停用或 `reveal` 路径越出授权作用域时一律返回 `nil`
    public static func validateCallback(
        token: String?,
        action: String?,
        path: String? = nil,
        message: String? = nil,
        policyOverride: AddonPermissionPolicy? = nil
    ) -> VerifiedCallback? {
        guard let rawToken = token?.trimmingCharacters(in: .whitespacesAndNewlines), !rawToken.isEmpty,
              let rawAction = action?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(), !rawAction.isEmpty else {
            return nil
        }
        let now = Date()
        lock.lock()
        pruneLocked(now: now)
        var matchedGrant: CallbackGrant?
        for (storedToken, candidate) in grants {
            if constantTimeEquals(storedToken, rawToken) {
                matchedGrant = candidate
            }
        }
        lock.unlock()
        guard let grant = matchedGrant else { return nil }
        if policyOverride == nil {
            if let livePlugin = PluginManager.shared.plugin(id: grant.pluginId, includeDisabled: true), !livePlugin.isEnabled {
                return nil
            }
        }

        switch rawAction {
        case "refresh":
            return VerifiedCallback(pluginId: grant.pluginId, pluginName: grant.pluginName, currentDirectory: grant.currentDirectory, action: .refresh)
        case "toast":
            guard let rawMsg = message else { return nil }
            let clipped = AddonPanelSecurityPolicy.sanitizeDisplayText(rawMsg, maxLength: 240)
            guard !clipped.isEmpty else { return nil }
            return VerifiedCallback(pluginId: grant.pluginId, pluginName: grant.pluginName, currentDirectory: grant.currentDirectory, action: .toast(clipped))
        case "reveal":
            guard let rawPath = path?.trimmingCharacters(in: .whitespacesAndNewlines), !rawPath.isEmpty else {
                return nil
            }
            let policy = policyOverride ?? PluginManager.shared.permissionPolicy(for: grant.pluginId)
            guard let allowedURL = AddonPanelSecurityPolicy.isAllowedRevealPath(
                rawPath,
                currentDirectory: grant.currentDirectory,
                selectedURLs: grant.selectedURLs,
                pluginDirectoryPath: grant.pluginDirectoryPath,
                policy: policy
            ) else {
                return nil
            }
            return VerifiedCallback(pluginId: grant.pluginId, pluginName: grant.pluginName, currentDirectory: grant.currentDirectory, action: .reveal(allowedURL))
        default:
            return nil
        }
    }
}

public struct PluginExecutionOutput: Codable, Sendable {
    public let ok: Bool
    public let message: String?
    public let refresh: Bool?
    public let openPanel: AddonPanelRequest?

    public init(ok: Bool, message: String?, refresh: Bool?, openPanel: AddonPanelRequest? = nil) {
        self.ok = ok
        self.message = message
        self.refresh = refresh
        self.openPanel = openPanel
    }
}

public enum PluginInstallError: LocalizedError {
    case missingManifest
    case invalidManifest(String)
    case missingExecutable(String)
    case extractionFailed(String)
    case exportFailed(String)

    public var errorDescription: String? {
        switch self {
        case .missingManifest:
            return L("未在所选目录或压缩包中找到 manifest.json。", "manifest.json not found in the selected folder or archive.")
        case .invalidManifest(let detail):
            return L("manifest.json 格式无效：\(detail)", "Invalid manifest.json: \(detail)")
        case .missingExecutable(let exe):
            return L("插件目录中缺少声明的可执行入口文件：\(exe)", "Declared executable entry not found in addon folder: \(exe)")
        case .extractionFailed(let detail):
            return L("解压 Addon 包失败：\(detail)", "Failed to extract addon archive: \(detail)")
        case .exportFailed(let detail):
            return L("打包导出 Addon 失败：\(detail)", "Failed to export addon archive: \(detail)")
        }
    }
}

private struct PluginStateStore: Codable {
    var disabledIDs: [String] = []
    var policies: [String: AddonPermissionPolicy] = [:]
    var savedParameters: [String: [String: String]] = [:]
    var installedDigests: [String: String] = [:]

    init(
        disabledIDs: [String] = [],
        policies: [String: AddonPermissionPolicy] = [:],
        savedParameters: [String: [String: String]] = [:],
        installedDigests: [String: String] = [:]
    ) {
        self.disabledIDs = disabledIDs
        self.policies = policies
        self.savedParameters = savedParameters
        self.installedDigests = installedDigests
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.disabledIDs = try c.decodeIfPresent([String].self, forKey: .disabledIDs) ?? []
        self.policies = try c.decodeIfPresent([String: AddonPermissionPolicy].self, forKey: .policies) ?? [:]
        self.savedParameters = try c.decodeIfPresent([String: [String: String]].self, forKey: .savedParameters) ?? [:]
        self.installedDigests = try c.decodeIfPresent([String: String].self, forKey: .installedDigests) ?? [:]
    }
}

/// 轻量 JSON-over-stdio Addon 插件管理器：
/// - 扫描 ~/Library/Application Support/Prism/Plugins/
/// - 仅在被调用时按需冷启动外部脚本/可执行文件，平时 0 内存/0 CPU 驻留
/// - 支持「直接移动文件夹安装（零双份空间浪费）」、`.prismaddon`/`.zip` 导入导出、逐插件精细权限控制与一键启用/停用
/// - Addon Platform v2：声明式参数表单、NDJSON 流式进度与取消、外部 CLI 依赖体检、安全 `preview` / 批量 `column` 扩展槽
public final class PluginManager: @unchecked Sendable {
    public static let shared = PluginManager()
    public static let didChangeNotification = Notification.Name("PrismPluginManagerDidChange")

    private let lock = NSLock()
    /// 串行化 plugins_state.json 的读-改-写事务，杜绝并发覆盖丢失（不与 `lock` 嵌套，零死锁风险）
    private let stateLock = NSLock()
    /// 记录已检测到损坏的 plugins_state.json 目录，fail-closed 拒绝覆写与提权
    private var corruptStateDirectories: Set<String> = []
    private var loadedPlugins: [PrismPluginManifest] = []
    private var activeCancelTokens: [String: ToolLocator.ProcessCancelToken] = [:]
    private var previewCache: [String: AddonPreviewOutput] = [:]
    private var previewCacheOrder: [String] = []
    private var previewCacheBytes: Int = 0
    private var columnCache: [String: String] = [:]
    private var columnCacheOrder: [String] = []
    /// 预览缓存双上限（条数 ≤24 且总字节 ≤32 MB），并与 MemoryManager.purgeMemory(aggressive: true) 联动清空
    private static let maxPreviewCacheEntries = 24
    private static let maxPreviewCacheBytes = 32 * 1024 * 1024
    private static let maxColumnCacheEntries = 4096

    /// 外部第三方 Addon 子进程最小环境变量白名单（剥离宿主机可能存在的 API Key、Token 与敏感环境变量）
    /// 为受限权限（readOnly / scopedDirectories / standardUser / 禁用网络）生成 macOS Seatbelt 沙盒配置
    public static func buildSandboxProfile(
        policy: AddonPermissionPolicy,
        currentDirectory: URL,
        tempDirectory: URL? = nil,
        pluginDirectory: URL? = nil,
        pluginDataDirectory: URL? = nil
    ) -> String? {
        let needsSensitiveGuard = (policy.level != .unrestricted)
        let needsWriteRestriction = (policy.level == .readOnly || policy.level == .scopedDirectories)
        let needsNetworkDeny = !policy.allowNetwork
        guard needsSensitiveGuard || needsNetworkDeny else { return nil }

        func sbplEscape(_ raw: String) -> String {
            raw.replacingOccurrences(of: "\0", with: "")
                .replacingOccurrences(of: "\\", with: "\\\\")
                .replacingOccurrences(of: "\"", with: "\\\"")
                .replacingOccurrences(of: "\n", with: "\\n")
                .replacingOccurrences(of: "\r", with: "\\r")
        }

        func stripTrailingSlash(_ path: String) -> String {
            var p = path
            while p.count > 1 && p.hasSuffix("/") {
                p.removeLast()
            }
            return p
        }

        func canonicalRealpath(_ path: String) -> String? {
            guard let ptr = Darwin.realpath(path, nil) else { return nil }
            defer { Darwin.free(ptr) }
            return String(cString: ptr)
        }

        func expandAndDedupSubpaths(_ rawPaths: [String]) -> [String] {
            var deduped: [String] = []
            var seen = Set<String>()
            func appendPath(_ rawCandidate: String) {
                let clean = stripTrailingSlash(rawCandidate)
                guard !clean.isEmpty, clean.hasPrefix("/") else { return }
                if seen.insert(clean).inserted {
                    deduped.append("(subpath \"\(sbplEscape(clean))\")")
                }
            }
            for raw in rawPaths {
                let expanded = stripTrailingSlash((raw as NSString).expandingTildeInPath)
                guard !expanded.isEmpty else { continue }
                // 严禁使用 URL.standardizedFileURL（macOS Foundation 会剥离 /private 前缀，导致 Seatbelt 内核规则失配）
                appendPath(expanded)
                if let resolved = canonicalRealpath(expanded) {
                    appendPath(resolved)
                }
                for candidate in [expanded, canonicalRealpath(expanded)].compactMap({ $0 }) {
                    if candidate == "/tmp" || candidate.hasPrefix("/tmp/") || candidate == "/var" || candidate.hasPrefix("/var/") {
                        appendPath("/private" + candidate)
                    } else if candidate == "/private/tmp" || candidate.hasPrefix("/private/tmp/") || candidate == "/private/var" || candidate.hasPrefix("/private/var/") {
                        appendPath(String(candidate.dropFirst("/private".count)))
                    }
                }
            }
            return deduped
        }

        var lines: [String] = [
            "(version 1)",
            "(allow default)"
        ]
        if needsNetworkDeny {
            lines.append("(deny network*)")
            // 允许本机回环 (127.0.0.1 / ::1) 以支持 Addon Platform v2.1 openPanel 本地服务，同时严格阻断一切外网与局域网通信
            lines.append("(allow network-bind (local ip \"localhost:*\"))")
            lines.append("(allow network-inbound (local ip \"localhost:*\"))")
            lines.append("(allow network-outbound (remote ip \"localhost:*\"))")
        }
        if needsSensitiveGuard {
            let sensitiveSubpaths = expandAndDedupSubpaths([
                "~/.ssh",
                "~/.aws",
                "~/.gnupg",
                "~/.kube",
                "~/.docker",
                "~/Library/Keychains",
                "~/Library/Application Support/Prism"
            ])
            // SBPL 采用 last-matching-rule-wins：先放行工作区读取（若受限），再用敏感目录 deny 覆盖（含 standardUser 默认档位），
            // 最后仅对当前执行插件自身目录重新放行只读（不再暴露整个 Plugins/ 目录、主密钥或同级插件数据）。
            if needsWriteRestriction {
                let workspaceReadSubpaths = expandAndDedupSubpaths(
                    [currentDirectory.path] + policy.allowedDirectories
                )
                if !workspaceReadSubpaths.isEmpty {
                    lines.append("(allow file-read* \(workspaceReadSubpaths.joined(separator: " ")))")
                }
            }
            if !sensitiveSubpaths.isEmpty {
                lines.append("(deny file-read* \(sensitiveSubpaths.joined(separator: " ")))")
            }
            var ownReadPaths: [String] = []
            if let pluginDirectory { ownReadPaths.append(pluginDirectory.path) }
            if let pluginDataDirectory { ownReadPaths.append(pluginDataDirectory.path) }
            let pluginReadSubpaths = expandAndDedupSubpaths(ownReadPaths)
            if !pluginReadSubpaths.isEmpty {
                lines.append("(allow file-read* \(pluginReadSubpaths.joined(separator: " ")))")
            }

            if needsWriteRestriction {
                lines.append("(deny file-write*)")
                var writableRawPaths: [String] = []
                if let tempDirectory {
                    writableRawPaths.append(tempDirectory.path)
                }
                if policy.level == .scopedDirectories {
                    let configured = policy.allowedDirectories
                        .map { ($0 as NSString).expandingTildeInPath }
                        .filter { !$0.isEmpty }
                    writableRawPaths.append(contentsOf: configured)
                }
                let writableSubpaths = expandAndDedupSubpaths(writableRawPaths)
                let allowTargets = (["(literal \"/dev/null\")"] + writableSubpaths).joined(separator: " ")
                lines.append("(allow file-write* \(allowTargets))")
            }
            // 写拦截置于最后：即使处于 standardUser 或 scopedDirectories 位于 ~ / ~/Library，也严禁写入敏感目录与 Prism 配置/插件代码目录
            if !sensitiveSubpaths.isEmpty {
                lines.append("(deny file-write* \(sensitiveSubpaths.joined(separator: " ")))")
            }
            // 仅对非 readOnly 插件重新放行其专属 PluginData/<id>/ 读写（严禁写入插件代码目录或其他插件数据目录）
            if policy.level != .readOnly, let pluginDataDirectory {
                let ownDataSubpaths = expandAndDedupSubpaths([pluginDataDirectory.path])
                if !ownDataSubpaths.isEmpty {
                    lines.append("(allow file-write* \(ownDataSubpaths.joined(separator: " ")))")
                }
            }
        }
        return lines.joined(separator: "\n")
    }

    /// 探测当前进程是否允许嵌套应用 macOS Seatbelt 沙盒（Prism.app 宿主为 true；若运行在外部嵌套沙盒 CI/测试容器中则返回 false）
    private static let canApplySeatbelt: Bool = {
        let sandboxExecPath = "/usr/bin/sandbox-exec"
        guard FileManager.default.isExecutableFile(atPath: sandboxExecPath) else { return false }
        let probe = ToolLocator.run(
            executable: sandboxExecPath,
            arguments: ["-p", "(version 1)(allow default)", "--", "/usr/bin/true"],
            timeoutSeconds: 3
        )
        return probe.succeeded
    }()

    /// 仅限自动化测试容器（已处在外层沙盒导致 sandbox_apply EPERM）显式开启；生产默认 false（Fail-Closed）
    public static var allowUnsandboxedFallbackForTesting: Bool = false

    /// 统一受限子进程沙盒执行入口（PluginManager 与 AIAgentOrchestrator 共用；无法启用 Seatbelt 时默认 Fail-Closed 返回 126）
    public static func runSandboxedProcess(
        executable: String,
        arguments: [String] = [],
        policy: AddonPermissionPolicy,
        currentDirectory: URL,
        stdinData: Data?,
        environment: [String: String],
        timeoutSeconds: Double,
        pluginDirectory: URL? = nil,
        pluginDataDirectory: URL? = nil,
        externalTempDirectory: URL? = nil,
        cancelToken: ToolLocator.ProcessCancelToken? = nil,
        onStdoutLine: (@Sendable (String) -> Void)? = nil
    ) -> CommandResult {
        let sandboxExecPath = "/usr/bin/sandbox-exec"
        let needsSandbox = (policy.level != .unrestricted) || !policy.allowNetwork
        if needsSandbox {
            if Self.canApplySeatbelt && FileManager.default.isExecutableFile(atPath: sandboxExecPath) {
                let fm = FileManager.default
                let scratchDir: URL?
                var ownsScratchDir = false
                var childEnv = environment
                if let externalTempDirectory {
                    scratchDir = externalTempDirectory
                    childEnv["TMPDIR"] = externalTempDirectory.path
                    childEnv["PYTHONDONTWRITEBYTECODE"] = "1"
                } else if policy.level == .readOnly || policy.level == .scopedDirectories {
                    let dir = fm.temporaryDirectory.appendingPathComponent("prism-sb-\(UUID().uuidString)", isDirectory: true)
                    if (try? fm.createDirectory(at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])) != nil {
                        scratchDir = dir
                        ownsScratchDir = true
                        childEnv["TMPDIR"] = dir.path
                        childEnv["PYTHONDONTWRITEBYTECODE"] = "1"
                    } else {
                        scratchDir = nil
                    }
                } else {
                    scratchDir = nil
                }
                defer {
                    if ownsScratchDir, let scratchDir {
                        try? fm.removeItem(at: scratchDir)
                    }
                }
                if let profile = buildSandboxProfile(
                    policy: policy,
                    currentDirectory: currentDirectory,
                    tempDirectory: scratchDir,
                    pluginDirectory: pluginDirectory,
                    pluginDataDirectory: pluginDataDirectory
                ) {
                    return ToolLocator.run(
                        executable: sandboxExecPath,
                        arguments: ["-p", profile, "--", executable] + arguments,
                        currentDirectory: currentDirectory,
                        stdinData: stdinData,
                        environment: childEnv,
                        timeoutSeconds: timeoutSeconds,
                        cancelToken: cancelToken,
                        onStdoutLine: onStdoutLine
                    )
                }
            }
            if Self.allowUnsandboxedFallbackForTesting {
                return ToolLocator.run(
                    executable: executable,
                    arguments: arguments,
                    currentDirectory: currentDirectory,
                    stdinData: stdinData,
                    environment: environment,
                    timeoutSeconds: timeoutSeconds,
                    cancelToken: cancelToken,
                    onStdoutLine: onStdoutLine
                )
            }
            return CommandResult(
                exitCode: 126,
                stdout: "",
                stderr: L(
                    "安全拦截：当前环境无法启用 macOS Seatbelt 沙盒，已拒绝以非沙盒模式运行受限插件。",
                    "Security block: macOS Seatbelt sandbox is unavailable; refusing to run restricted plugin unsandboxed."
                ),
                timedOut: false
            )
        }
        return ToolLocator.run(
            executable: executable,
            arguments: arguments,
            currentDirectory: currentDirectory,
            stdinData: stdinData,
            environment: environment,
            timeoutSeconds: timeoutSeconds,
            cancelToken: cancelToken,
            onStdoutLine: onStdoutLine
        )
    }

    private static func runPluginProcess(
        executable: String,
        policy: AddonPermissionPolicy,
        currentDirectory: URL,
        stdinData: Data?,
        environment: [String: String],
        timeoutSeconds: Double,
        pluginDirectory: URL? = nil,
        pluginDataDirectory: URL? = nil,
        externalTempDirectory: URL? = nil,
        cancelToken: ToolLocator.ProcessCancelToken? = nil,
        onStdoutLine: (@Sendable (String) -> Void)? = nil
    ) -> CommandResult {
        Self.runSandboxedProcess(
            executable: executable,
            arguments: [],
            policy: policy,
            currentDirectory: currentDirectory,
            stdinData: stdinData,
            environment: environment,
            timeoutSeconds: timeoutSeconds,
            pluginDirectory: pluginDirectory,
            pluginDataDirectory: pluginDataDirectory,
            externalTempDirectory: externalTempDirectory,
            cancelToken: cancelToken,
            onStdoutLine: onStdoutLine
        )
    }

    public static func sanitizedPluginEnvironment(
        base: [String: String] = ProcessInfo.processInfo.environment,
        pluginID: String? = nil,
        dataDirectory: URL? = nil,
        vaultCredentials: AddonVaultServer.VaultCredentials? = nil
    ) -> [String: String] {
        let allowedKeys: Set<String> = [
            "PATH", "HOME", "USER", "LOGNAME", "TMPDIR",
            "LANG", "LC_ALL", "LC_CTYPE", "SHELL", "TERM", "__CF_USER_TEXT_ENCODING"
        ]
        var out: [String: String] = [:]
        for key in allowedKeys {
            if let val = base[key] {
                out[key] = val
            }
        }
        out["PRISM_ADDON_SANDBOX"] = "1"
        // 全局禁止 Python 在插件代码目录生成 __pycache__/*.pyc（防止本机路径污染代码目录）
        out["PYTHONDONTWRITEBYTECODE"] = "1"
        let lang = LocalizationManager.shared.resolvedLanguageCode()
        out["PRISM_LANGUAGE"] = lang
        out["PRISM_LOCALE"] = lang
        if let pluginID, !pluginID.isEmpty {
            out["PRISM_ADDON_ID"] = pluginID
        }
        if let dataDirectory {
            out["PRISM_ADDON_DATA_DIR"] = dataDirectory.path
        }
        if let vaultCredentials {
            out["PRISM_VAULT_URL"] = vaultCredentials.url
            // Vault Bearer Token 仅通过 stdin JSON `payload["vault"]["token"]` 传递，避免经进程环境变量泄露给 `ps eww` 或子进程
        }
        return out
    }

    public static var pluginsDirectory: URL {
        let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
        let dir = appSupport.appendingPathComponent("Prism/Plugins", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        return dir
    }

    /// 仅限自动化测试覆盖 `PluginData/` 根目录，防止测试污染宿主 `~/Library/Application Support/Prism/PluginData/`
    public static var pluginDataRootOverrideForTesting: URL? = nil

    /// 插件专属运行数据根目录：`~/Library/Application Support/Prism/PluginData/`（与 `Plugins/` 代码目录严格分离）
    public static var pluginDataRootDirectory: URL {
        if let override = pluginDataRootOverrideForTesting {
            try? FileManager.default.createDirectory(at: override, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            return override
        }
        let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
        let dir = appSupport.appendingPathComponent("Prism/PluginData", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        return dir
    }

    /// 为指定插件返回并创建专属隔离数据目录 `PluginData/<safe_plugin_id>/`（0700 权限，严格拦截路径穿越）
    public static func pluginDataDirectory(for pluginID: String, customRoot: URL? = nil) -> URL {
        let root = customRoot ?? Self.pluginDataRootDirectory
        let allowed = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789._-")
        let raw = pluginID.unicodeScalars.map { allowed.contains($0) ? Character($0) : "_" }
        var safe = String(raw).trimmingCharacters(in: CharacterSet(charactersIn: "._"))
        while safe.contains("..") {
            safe = safe.replacingOccurrences(of: "..", with: "_")
        }
        if safe.isEmpty { safe = "unknown_addon" }
        if safe.count > 120 { safe = String(safe.prefix(120)) }
        let dir = root.appendingPathComponent(safe, isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        return dir
    }

    private init() {
        reloadPlugins()
        MemoryManager.shared.registerPurgeHandler { [weak self] aggressive in
            if aggressive {
                self?.clearRuntimeCaches()
            }
        }
    }

    /// 严格校验插件 executable 路径必须落在插件根目录内（阻断绝对路径、`../` 与外指符号链接）
    public static func validatedExecutableURL(in pluginDir: URL, relativeExecutable: String) -> URL? {
        let trimmed = relativeExecutable.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !trimmed.contains("\0") else { return nil }
        let normalized = trimmed.replacingOccurrences(of: "\\", with: "/")
        if normalized.hasPrefix("/") { return nil }
        if normalized.split(separator: "/", omittingEmptySubsequences: false).contains("..") { return nil }
        let resolvedDir = pluginDir.resolvingSymlinksInPath().standardizedFileURL
        let dirPrefix = resolvedDir.path.hasSuffix("/") ? resolvedDir.path : resolvedDir.path + "/"
        let candidate = resolvedDir.appendingPathComponent(normalized).standardizedFileURL
        guard candidate.path.hasPrefix(dirPrefix) else { return nil }
        let resolvedCandidate = candidate.resolvingSymlinksInPath().standardizedFileURL
        guard resolvedCandidate.path.hasPrefix(dirPrefix) else { return nil }
        return candidate
    }

    private func loadStateUnlocked(in root: URL) -> (store: PluginStateStore, isCorrupt: Bool) {
        let stateURL = root.appendingPathComponent("plugins_state.json")
        let rootKey = root.standardizedFileURL.path
        var st = stat()
        if lstat(stateURL.path, &st) != 0 {
            if errno == ENOENT {
                corruptStateDirectories.remove(rootKey)
                return (PluginStateStore(), false)
            }
            corruptStateDirectories.insert(rootKey)
            return (PluginStateStore(), true)
        }
        guard (st.st_mode & S_IFMT) == S_IFREG,
              let data = try? Data(contentsOf: stateURL),
              let store = try? JSONDecoder().decode(PluginStateStore.self, from: data) else {
            corruptStateDirectories.insert(rootKey)
            return (PluginStateStore(), true)
        }
        corruptStateDirectories.remove(rootKey)
        return (store, false)
    }

    private func saveStateUnlocked(_ store: PluginStateStore, in root: URL) {
        let stateURL = root.appendingPathComponent("plugins_state.json")
        let enc = JSONEncoder()
        enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        if let data = try? enc.encode(store) {
            try? PrismAtomicFileWriter.write0600(data, to: stateURL)
        }
    }

    private func readState(in root: URL) -> (store: PluginStateStore, isCorrupt: Bool) {
        stateLock.lock()
        defer { stateLock.unlock() }
        return loadStateUnlocked(in: root)
    }

    private func mutateState(in root: URL, _ transform: (inout PluginStateStore) -> Bool) {
        stateLock.lock()
        defer { stateLock.unlock() }
        let loaded = loadStateUnlocked(in: root)
        // 状态文件损坏时拒绝覆写，防止静默重置禁用列表与权限策略
        guard !loaded.isCorrupt else { return }
        var state = loaded.store
        if transform(&state) {
            saveStateUnlocked(state, in: root)
        }
    }

    /// 已被 Prism 本体原生吸收的旧外部 Addon ID（加载时自动禁用，防止与原生入口重复）
    public static let supersededNativePluginIDs: Set<String> = [
        "com.nickel9740.disk-growth-radar",
        "com.community.app-uninstaller",
        "com.nickel9740.prism-pdf-studio",
        "com.nickel9740.disk-treemap"
    ]

    @discardableResult
    public func reloadPlugins(in customDirectory: URL? = nil) -> [PrismPluginManifest] {
        let root = customDirectory ?? Self.pluginsDirectory
        let fm = FileManager.default
        guard let children = try? fm.contentsOfDirectory(at: root, includingPropertiesForKeys: [.isDirectoryKey]) else {
            return []
        }
        let (state, isCorrupt) = readState(in: root)
        var disabled = Set(state.disabledIDs)
        var newlySupersededIDs: [String] = []

        var found: [PrismPluginManifest] = []
        for dir in children {
            var isDir: ObjCBool = false
            guard fm.fileExists(atPath: dir.path, isDirectory: &isDir), isDir.boolValue else { continue }
            let manifestURL = dir.appendingPathComponent("manifest.json")
            guard fm.fileExists(atPath: manifestURL.path),
                  let data = try? Data(contentsOf: manifestURL),
                  var manifest = try? JSONDecoder().decode(PrismPluginManifest.self, from: data) else {
                continue
            }
            manifest.directoryPath = dir.path
            if isCorrupt {
                // Fail-closed：状态文件损坏时默认禁用所有插件并收紧为只读
                manifest.isEnabled = false
                manifest.permissionPolicy = AddonPermissionPolicy(level: .readOnly, allowedDirectories: [], allowNetwork: false, allowCreateAddons: false)
                found.append(manifest)
                continue
            }
            if Self.supersededNativePluginIDs.contains(manifest.id) {
                if !disabled.contains(manifest.id) {
                    disabled.insert(manifest.id)
                    newlySupersededIDs.append(manifest.id)
                }
                manifest.isEnabled = false
            } else {
                manifest.isEnabled = !disabled.contains(manifest.id)
            }
            if let savedPolicy = state.policies[manifest.id] {
                manifest.permissionPolicy = savedPolicy
            } else if manifest.id == PrismBuiltInAIAddonInstaller.addonID {
                manifest.permissionPolicy = AddonPermissionPolicy(
                    level: .scopedDirectories,
                    allowedDirectories: [],
                    allowNetwork: true,
                    allowCreateAddons: false
                )
            } else {
                manifest.permissionPolicy = AddonPermissionPolicy()
            }
            found.append(manifest)
        }
        if !newlySupersededIDs.isEmpty {
            mutateState(in: root) { s in
                var merged = Set(s.disabledIDs)
                for id in newlySupersededIDs { merged.insert(id) }
                s.disabledIDs = Array(merged).sorted()
                return true
            }
        }
        found.sort { $0.name.localizedStandardCompare($1.name) == .orderedAscending }

        lock.lock()
        loadedPlugins = found
        lock.unlock()
        return found
    }

    public func plugins(of kind: PluginKind? = nil, includeDisabled: Bool = false) -> [PrismPluginManifest] {
        lock.lock()
        let all = loadedPlugins
        lock.unlock()
        return all.filter { plugin in
            if !includeDisabled && !plugin.isEnabled { return false }
            if let kind, !plugin.supports(kind) { return false }
            return true
        }
    }

    public func plugin(id: String, includeDisabled: Bool = true) -> PrismPluginManifest? {
        lock.lock()
        let all = loadedPlugins
        lock.unlock()
        return all.first { $0.id == id && (includeDisabled || $0.isEnabled) }
    }

    public func setPluginEnabled(_ id: String, enabled: Bool, in customDirectory: URL? = nil) {
        let root = customDirectory ?? Self.pluginsDirectory
        mutateState(in: root) { state in
            var disabled = Set(state.disabledIDs)
            if enabled {
                disabled.remove(id)
            } else {
                disabled.insert(id)
            }
            state.disabledIDs = Array(disabled).sorted()
            return true
        }
        if !enabled {
            AddonCallbackCenter.revokeTokens(forPluginID: id)
            AddonVaultServer.shared.revokeTokens(forPluginID: id)
        }
        clearRuntimeCaches(forPluginID: id)
        reloadPlugins(in: customDirectory)
        NotificationCenter.default.post(name: Self.didChangeNotification, object: nil)
    }

    public func permissionPolicy(for id: String, in customDirectory: URL? = nil) -> AddonPermissionPolicy {
        let root = customDirectory ?? Self.pluginsDirectory
        let (state, isCorrupt) = readState(in: root)
        if isCorrupt {
            return AddonPermissionPolicy(level: .readOnly, allowedDirectories: [], allowNetwork: false, allowCreateAddons: false)
        }
        if let saved = state.policies[id] {
            return saved
        }
        if id == PrismBuiltInAIAddonInstaller.addonID {
            return AddonPermissionPolicy(level: .scopedDirectories, allowedDirectories: [], allowNetwork: true, allowCreateAddons: false)
        }
        return AddonPermissionPolicy()
    }

    public func setPermissionPolicy(_ policy: AddonPermissionPolicy, for id: String, in customDirectory: URL? = nil) {
        let root = customDirectory ?? Self.pluginsDirectory
        mutateState(in: root) { state in
            state.policies[id] = policy
            return true
        }
        reloadPlugins(in: customDirectory)
        NotificationCenter.default.post(name: Self.didChangeNotification, object: nil)
    }

    /// 已锁定 SHA-256 与不可变暂存副本的 Addon 安装包，彻底消除预览与安装之间的 TOCTOU 窗口
    public struct StagedAddonPackage: Sendable {
        public let manifest: PrismPluginManifest
        public let stagingRoot: URL
        public let tempRootURL: URL
        public let sha256Hex: String
        public let declaredExecutables: [String]
        public let isFolder: Bool

        public func cleanup() {
            try? FileManager.default.removeItem(at: tempRootURL)
        }
    }

    private static func copyRegularFileNoFollow(from src: URL, to dst: URL, mode: mode_t = 0o600) throws {
        let srcFD = Darwin.open(src.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK)
        guard srcFD >= 0 else {
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno), userInfo: [NSLocalizedDescriptionKey: L("无法安全读取插件安装包", "Failed to securely open addon package")])
        }
        defer { Darwin.close(srcFD) }
        var st = stat()
        guard fstat(srcFD, &st) == 0, (st.st_mode & S_IFMT) == S_IFREG else {
            throw PluginInstallError.extractionFailed(L("不支持从符号链接或特殊设备安装插件包", "Installing addons from symlinks or special files is not allowed"))
        }
        let dstFD = Darwin.open(dst.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, mode)
        guard dstFD >= 0 else {
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno), userInfo: [NSLocalizedDescriptionKey: L("无法创建暂存文件", "Failed to create staged file")])
        }
        var dstClosed = false
        defer { if !dstClosed { Darwin.close(dstFD) } }
        _ = fchmod(dstFD, mode)
        let bufSize = 64 * 1024
        var buffer = [UInt8](repeating: 0, count: bufSize)
        while true {
            let n = buffer.withUnsafeMutableBytes { Darwin.read(srcFD, $0.baseAddress, bufSize) }
            if n < 0 {
                if errno == EINTR { continue }
                throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno), userInfo: [NSLocalizedDescriptionKey: L("读取插件安装包失败", "Failed to read addon package")])
            }
            if n == 0 { break }
            var writtenTotal = 0
            while writtenTotal < n {
                let w = buffer.withUnsafeBytes { Darwin.write(dstFD, $0.baseAddress!.advanced(by: writtenTotal), n - writtenTotal) }
                if w < 0 {
                    if errno == EINTR { continue }
                    throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno), userInfo: [NSLocalizedDescriptionKey: L("写入暂存文件失败", "Failed to write staged file")])
                }
                if w == 0 {
                    throw NSError(domain: NSPOSIXErrorDomain, code: Int(EIO), userInfo: [NSLocalizedDescriptionKey: L("写入暂存文件返回 0 字节", "Short write while staging addon package")])
                }
                writtenTotal += w
            }
        }
        _ = fsync(dstFD)
        Darwin.close(dstFD)
        dstClosed = true
    }

    private static func readRegularFileNoFollow(at url: URL, maxBytes: Int) throws -> Data {
        let fd = Darwin.open(url.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK)
        guard fd >= 0 else {
            throw PluginInstallError.missingManifest
        }
        defer { Darwin.close(fd) }
        var st = stat()
        guard fstat(fd, &st) == 0, (st.st_mode & S_IFMT) == S_IFREG else {
            throw PluginInstallError.invalidManifest(L("manifest.json 必须是常规文件，拒绝符号链接或特殊文件", "manifest.json must be a regular file; symlinks and special files are refused"))
        }
        if st.st_size > Int64(maxBytes) {
            throw PluginInstallError.invalidManifest(L("manifest.json 超过大小上限", "manifest.json exceeds size limit"))
        }
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 16 * 1024)
        while true {
            let n = buffer.withUnsafeMutableBytes { Darwin.read(fd, $0.baseAddress, 16 * 1024) }
            if n < 0 {
                if errno == EINTR { continue }
                throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno), userInfo: [NSLocalizedDescriptionKey: L("读取 manifest.json 失败", "Failed to read manifest.json")])
            }
            if n == 0 { break }
            if data.count + n > maxBytes {
                throw PluginInstallError.invalidManifest(L("manifest.json 超过大小上限", "manifest.json exceeds size limit"))
            }
            data.append(buffer, count: n)
        }
        return data
    }

    /// Addon Platform v2.3：公开插件目录确定性 SHA-256 摘要，用于安装基线与完整性校验
    public static func computeAddonDirectoryDigest(at root: URL) -> String {
        sha256DirectoryContents(at: root)
    }

    private static func sha256DirectoryContents(at root: URL) -> String {
        let fm = FileManager.default
        let resolvedRoot = root.resolvingSymlinksInPath().standardizedFileURL
        let prefix = resolvedRoot.path.hasSuffix("/") ? resolvedRoot.path : resolvedRoot.path + "/"
        var relFiles: [(rel: String, url: URL)] = []
        if let enumerator = fm.enumerator(at: resolvedRoot, includingPropertiesForKeys: nil, options: []) {
            for case let item as URL in enumerator {
                var st = stat()
                guard lstat(item.path, &st) == 0, (st.st_mode & S_IFMT) == S_IFREG else { continue }
                let fullPath = item.resolvingSymlinksInPath().standardizedFileURL.path
                let rel = fullPath.hasPrefix(prefix) ? String(fullPath.dropFirst(prefix.count)) : item.lastPathComponent
                relFiles.append((rel, item))
            }
        }
        relFiles.sort { $0.rel < $1.rel }
        var hasher = SHA256()
        for entry in relFiles {
            if let relData = entry.rel.data(using: .utf8) {
                hasher.update(data: relData)
            }
            hasher.update(data: Data([0]))
            if let fileHash = try? HashEngine.sha256Stream(url: entry.url),
               let hashData = fileHash.data(using: .utf8) {
                hasher.update(data: hashData)
            }
            hasher.update(data: Data([0x0A]))
        }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    /// 前置 CloudGuard + O_NOFOLLOW，一次性拷贝到 0700 私有暂存目录计算 SHA-256 并解压校验
    public func stageAndInspectAddonPackage(at sourceURL: URL) throws -> StagedAddonPackage {
        let fm = FileManager.default
        guard !CloudGuard.containsDatalessItem(at: sourceURL) else {
            throw PluginInstallError.extractionFailed(L("安装包位于云端尚未下载，请先从云盘下载到本地后再安装", "Addon package is cloud-only (dataless). Download it locally before installing."))
        }
        var st = stat()
        guard lstat(sourceURL.path, &st) == 0 else {
            throw PluginInstallError.missingManifest
        }
        let fileType = st.st_mode & S_IFMT
        guard fileType == S_IFREG || fileType == S_IFDIR else {
            throw PluginInstallError.extractionFailed(L("不支持从符号链接或特殊设备安装插件包", "Installing addons from symlinks or special files is not allowed"))
        }
        let isDir = (fileType == S_IFDIR)

        let tempRoot = fm.temporaryDirectory.appendingPathComponent("PrismAddonStage-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: tempRoot, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let stagingRoot: URL
        let sha256Hex: String

        do {
            if isDir {
                let copiedDir = tempRoot.appendingPathComponent("folder", isDirectory: true)
                try fm.copyItem(at: sourceURL, to: copiedDir)
                ArchiveService.stripEscapingSymlinks(in: copiedDir)
                stagingRoot = copiedDir
                sha256Hex = Self.sha256DirectoryContents(at: copiedDir)
            } else {
                let ext = sourceURL.pathExtension.lowercased()
                guard ext == "prismaddon" || ext == "zip" else {
                    throw PluginInstallError.extractionFailed(L("仅支持 Addon 文件夹、.prismaddon 或 .zip 压缩包", "Only Addon folders, .prismaddon, or .zip archives are supported"))
                }
                // 一次性以 O_NOFOLLOW 复制到 0700 私有暂存文件，后续预检/摘要/解压均针对此不可变副本执行
                let immutableCopy = tempRoot.appendingPathComponent("package.\(ext)")
                try Self.copyRegularFileNoFollow(from: sourceURL, to: immutableCopy, mode: 0o600)
                sha256Hex = try HashEngine.sha256Stream(url: immutableCopy)

                let precheck = ArchiveService.validateArchiveEntriesContainNoTraversal(archiveURL: immutableCopy)
                guard precheck.safe else {
                    throw PluginInstallError.extractionFailed(L("安全拦截：Addon 包包含非法路径或符号链接（\(precheck.offendingPath ?? "..")）", "Security block: Addon archive contains an illegal path or symlink (\(precheck.offendingPath ?? ".."))"))
                }
                let extractDir = tempRoot.appendingPathComponent("extracted", isDirectory: true)
                try fm.createDirectory(at: extractDir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
                let res = ToolLocator.run(
                    executable: "/usr/bin/ditto",
                    arguments: ["-x", "-k", "--", immutableCopy.path, extractDir.path],
                    timeoutSeconds: 30.0
                )
                guard res.succeeded else {
                    throw PluginInstallError.extractionFailed(res.stderr.isEmpty ? L("ditto 解压预检失败", "ditto archive pre-check failed") : res.stderr)
                }
                ArchiveService.stripEscapingSymlinks(in: extractDir)
                if fm.fileExists(atPath: extractDir.appendingPathComponent("manifest.json").path) {
                    stagingRoot = extractDir
                } else if let children = try? fm.contentsOfDirectory(at: extractDir, includingPropertiesForKeys: [.isDirectoryKey], options: [.skipsHiddenFiles]),
                          let sub = children.first(where: { fm.fileExists(atPath: $0.appendingPathComponent("manifest.json").path) }) {
                    stagingRoot = sub
                } else {
                    throw PluginInstallError.missingManifest
                }
            }

            let manifestURL = stagingRoot.appendingPathComponent("manifest.json")
            let manifestData = try Self.readRegularFileNoFollow(at: manifestURL, maxBytes: 1_048_576)
            let manifest: PrismPluginManifest
            do {
                manifest = try JSONDecoder().decode(PrismPluginManifest.self, from: manifestData)
            } catch {
                throw PluginInstallError.invalidManifest(error.localizedDescription)
            }
            let declared = Self.allDeclaredExecutables(for: manifest)
            guard !declared.isEmpty else {
                throw PluginInstallError.invalidManifest(L("插件未声明有效的可执行入口", "Addon does not declare a valid executable entry"))
            }
            for relExec in declared {
                guard let execURL = Self.validatedExecutableURL(in: stagingRoot, relativeExecutable: relExec) else {
                    throw PluginInstallError.invalidManifest(L("可执行入口路径不得越出插件目录：\(relExec)", "Executable entry path must stay inside the addon directory: \(relExec)"))
                }
                guard fm.fileExists(atPath: execURL.path) else {
                    throw PluginInstallError.missingExecutable(relExec)
                }
            }
            return StagedAddonPackage(
                manifest: manifest,
                stagingRoot: stagingRoot,
                tempRootURL: tempRoot,
                sha256Hex: sha256Hex,
                declaredExecutables: declared,
                isFolder: isDir
            )
        } catch {
            try? fm.removeItem(at: tempRoot)
            throw error
        }
    }

    /// 直接从不可变暂存包原子安装，彻底杜绝二次读取原路径的 TOCTOU 偷换
    @discardableResult
    public func installStagedAddon(
        _ staged: StagedAddonPackage,
        targetPluginsDir: URL? = nil
    ) throws -> PrismPluginManifest {
        defer { staged.cleanup() }
        return try installAddon(from: staged.stagingRoot, moveIfFolder: false, targetPluginsDir: targetPluginsDir)
    }

    /// 只读预检 Addon 包或文件夹的 manifest.json（不落盘、不修改已安装插件）
    public func inspectAddonPackage(at sourceURL: URL) throws -> PrismPluginManifest {
        let staged = try stageAndInspectAddonPackage(at: sourceURL)
        defer { staged.cleanup() }
        return staged.manifest
    }

    /// 汇总主入口 executable 与复合能力槽 capabilities 中声明的全部可执行相对路径（去重保序）
    public static func allDeclaredExecutables(for manifest: PrismPluginManifest) -> [String] {
        var result: [String] = []
        var seen = Set<String>()
        let candidates: [String?] = [
            manifest.executable,
            manifest.capabilities?.action,
            manifest.capabilities?.preview,
            manifest.capabilities?.column
        ]
        for raw in candidates {
            guard let item = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !item.isEmpty else { continue }
            if seen.insert(item).inserted {
                result.append(item)
            }
        }
        return result
    }

    /// 安装 Addon：
    /// - 若 sourceURL 为文件夹且 moveIfFolder == true，直接整体移动进 Plugins/<id>/（不产生双份副本浪费空间；跨卷时自动搬运并删除源目录）
    /// - 若 sourceURL 为 .prismaddon / .zip 压缩包，自动解压校验后落盘，并自动对入口脚本赋予 +x 权限
    @discardableResult
    public func installAddon(
        from sourceURL: URL,
        moveIfFolder: Bool = true,
        targetPluginsDir: URL? = nil
    ) throws -> PrismPluginManifest {
        let fm = FileManager.default
        let root = targetPluginsDir ?? Self.pluginsDirectory
        try fm.createDirectory(at: root, withIntermediateDirectories: true)

        var isDir: ObjCBool = false
        guard fm.fileExists(atPath: sourceURL.path, isDirectory: &isDir) else {
            throw PluginInstallError.missingManifest
        }

        let stagingRoot: URL
        var tempExtractDir: URL? = nil

        if isDir.boolValue {
            stagingRoot = sourceURL
        } else {
            let ext = sourceURL.pathExtension.lowercased()
            guard ext == "prismaddon" || ext == "zip" else {
                throw PluginInstallError.extractionFailed(L("仅支持 Addon 文件夹、.prismaddon 或 .zip 压缩包", "Only Addon folders, .prismaddon, or .zip archives are supported"))
            }
            let precheck = ArchiveService.validateArchiveEntriesContainNoTraversal(archiveURL: sourceURL)
            guard precheck.safe else {
                throw PluginInstallError.extractionFailed(L("安全拦截：Addon 包包含非法路径或符号链接（\(precheck.offendingPath ?? "..")）", "Security block: Addon archive contains an illegal path or symlink (\(precheck.offendingPath ?? ".."))"))
            }
            let tmp = fm.temporaryDirectory.appendingPathComponent("PrismAddonInstall-\(UUID().uuidString)", isDirectory: true)
            try fm.createDirectory(at: tmp, withIntermediateDirectories: true)
            tempExtractDir = tmp

            let res = ToolLocator.run(
                executable: "/usr/bin/ditto",
                arguments: ["-x", "-k", "--", sourceURL.path, tmp.path],
                timeoutSeconds: 30.0
            )
            guard res.succeeded else {
                try? fm.removeItem(at: tmp)
                throw PluginInstallError.extractionFailed(res.stderr.isEmpty ? L("ditto 解压失败", "ditto extraction failed") : res.stderr)
            }
            ArchiveService.stripEscapingSymlinks(in: tmp)
            if fm.fileExists(atPath: tmp.appendingPathComponent("manifest.json").path) {
                stagingRoot = tmp
            } else if let children = try? fm.contentsOfDirectory(at: tmp, includingPropertiesForKeys: [.isDirectoryKey], options: [.skipsHiddenFiles]),
                      let sub = children.first(where: { fm.fileExists(atPath: $0.appendingPathComponent("manifest.json").path) }) {
                stagingRoot = sub
            } else {
                try? fm.removeItem(at: tmp)
                throw PluginInstallError.missingManifest
            }
        }

        defer {
            if let tmp = tempExtractDir {
                try? fm.removeItem(at: tmp)
            }
        }

        let manifestURL = stagingRoot.appendingPathComponent("manifest.json")
        guard fm.fileExists(atPath: manifestURL.path) else {
            throw PluginInstallError.missingManifest
        }
        let manifestData = try Data(contentsOf: manifestURL)
        let manifest: PrismPluginManifest
        do {
            manifest = try JSONDecoder().decode(PrismPluginManifest.self, from: manifestData)
        } catch {
            throw PluginInstallError.invalidManifest(error.localizedDescription)
        }

        let declaredExecutables = Self.allDeclaredExecutables(for: manifest)
        guard !declaredExecutables.isEmpty else {
            throw PluginInstallError.invalidManifest(L("插件未声明有效的可执行入口", "Addon does not declare a valid executable entry"))
        }
        for relExec in declaredExecutables {
            guard let execStagingURL = Self.validatedExecutableURL(in: stagingRoot, relativeExecutable: relExec) else {
                throw PluginInstallError.invalidManifest(L("可执行入口路径不得越出插件目录：\(relExec)", "Executable entry path must stay inside the addon directory: \(relExec)"))
            }
            guard fm.fileExists(atPath: execStagingURL.path) else {
                throw PluginInstallError.missingExecutable(relExec)
            }
        }

        // 严格校验 manifest.id，防止 "." / ".." 或控制字符导致 destDir 指向 Plugins 根目录并被 removeItem 清空
        let trimmedID = manifest.id.trimmingCharacters(in: .whitespacesAndNewlines)
        let allowedIDPattern = "^[A-Za-z0-9][A-Za-z0-9._-]{0,63}$"
        guard !trimmedID.isEmpty,
              trimmedID != ".",
              trimmedID != "..",
              !trimmedID.contains(".."),
              !trimmedID.contains("/"),
              !trimmedID.contains("\\"),
              trimmedID.range(of: allowedIDPattern, options: .regularExpression) != nil else {
            throw PluginInstallError.invalidManifest(L("非法插件标识符：\(manifest.id)（仅允许字母/数字开头及 . _ -）", "Invalid addon ID: \(manifest.id) (must start with a letter/digit and only use . _ -)"))
        }
        let rootStd = root.standardizedFileURL
        let destDir = rootStd.appendingPathComponent(trimmedID, isDirectory: true).standardizedFileURL
        guard destDir != rootStd,
              destDir.deletingLastPathComponent() == rootStd else {
            throw PluginInstallError.invalidManifest(L("插件目标目录越出 Plugins 根目录：\(manifest.id)", "Addon destination escapes the Plugins root directory: \(manifest.id)"))
        }

        // 原子暂存覆盖升级：先落位同根目录临时目录，再用 replaceItemAt 原子替换，失败绝不销毁原插件
        if stagingRoot.standardizedFileURL != destDir {
            let atomicStageDir = rootStd.appendingPathComponent(".prism_addon_stage_\(UUID().uuidString)", isDirectory: true)
            var movedSourceToStage = false
            do {
                if isDir.boolValue && moveIfFolder {
                    do {
                        try fm.moveItem(at: stagingRoot, to: atomicStageDir)
                        movedSourceToStage = true
                    } catch {
                        try fm.copyItem(at: stagingRoot, to: atomicStageDir)
                    }
                } else {
                    try fm.copyItem(at: stagingRoot, to: atomicStageDir)
                }
                for relExec in declaredExecutables {
                    if let stagedExecURL = Self.validatedExecutableURL(in: atomicStageDir, relativeExecutable: relExec),
                       let attrs = try? fm.attributesOfItem(atPath: stagedExecURL.path),
                       let perm = attrs[.posixPermissions] as? Int {
                        try? fm.setAttributes([.posixPermissions: perm | 0o111], ofItemAtPath: stagedExecURL.path)
                    }
                }
                if fm.fileExists(atPath: destDir.path) {
                    _ = try fm.replaceItemAt(destDir, withItemAt: atomicStageDir)
                } else {
                    try fm.moveItem(at: atomicStageDir, to: destDir)
                }
                if isDir.boolValue && moveIfFolder && !movedSourceToStage {
                    try? fm.removeItem(at: stagingRoot)
                }
            } catch {
                if movedSourceToStage && fm.fileExists(atPath: atomicStageDir.path) {
                    try? fm.moveItem(at: atomicStageDir, to: stagingRoot)
                } else if fm.fileExists(atPath: atomicStageDir.path) {
                    try? fm.removeItem(at: atomicStageDir)
                }
                throw error
            }
        } else {
            for relExec in declaredExecutables {
                if let finalExecURL = Self.validatedExecutableURL(in: destDir, relativeExecutable: relExec),
                   let attrs = try? fm.attributesOfItem(atPath: finalExecURL.path),
                   let perm = attrs[.posixPermissions] as? Int {
                    try? fm.setAttributes([.posixPermissions: perm | 0o111], ofItemAtPath: finalExecURL.path)
                }
            }
        }

        let installedDigest = Self.computeAddonDirectoryDigest(at: destDir)
        mutateState(in: root) { state in
            state.installedDigests[trimmedID] = installedDigest
            return true
        }

        reloadPlugins(in: targetPluginsDir)
        NotificationCenter.default.post(name: Self.didChangeNotification, object: nil)
        var installed = manifest
        installed.directoryPath = destDir.path
        return installed
    }

    /// 将已安装的 Addon 打包导出为可分享的 .prismaddon (标准 ZIP)
    /// 导出时强制剥离的运行缓存、依赖环境、密钥与隐私数据目录名
    public static let exportExcludedDirectoryNames: Set<String> = [
        "__pycache__", ".venv", "venv", ".git", ".hg", ".svn",
        ".pytest_cache", ".mypy_cache", ".ruff_cache", "node_modules",
        "models", "data", "cache", "caches", "tmp", "temp", "vault", "logs", ".build"
    ]

    /// 导出时强制剥离的隐私配置、凭证与运行产物文件名
    public static let exportExcludedFileNames: Set<String> = [
        ".ds_store", ".env", "config.json", "secrets.json",
        "credentials.json", "reference_fingerprints.json", "plugins_state.json"
    ]

    /// 导出时强制剥离的二进制缓存、数据库与密钥文件后缀
    public static let exportExcludedExtensions: Set<String> = [
        "pyc", "pyo", "pyd", "log", "sqlite", "sqlite3", "sqlite-wal", "sqlite-shm",
        "db", "db-wal", "db-shm", "npz", "npy", "prismvault", "key", "pem", "p12", "pfx"
    ]

    /// 生成友好的 `.prismaddon` 导出默认文件名（优先使用插件本地化名称，过滤非法路径字符并保持内部 id 不变）
    public static func suggestedExportFilename(for plugin: PrismPluginManifest) -> String {
        let candidates = [plugin.localizedName, plugin.name, plugin.id]
        var chosen = ""
        for raw in candidates {
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty {
                chosen = trimmed
                break
            }
        }
        let illegal: Set<Character> = ["/", "\\", ":", "\0", "\r", "\n"]
        var sanitized = String(chosen.map { illegal.contains($0) ? "-" : $0 })
            .trimmingCharacters(in: .whitespacesAndNewlines)
        while sanitized.hasPrefix(".") {
            sanitized.removeFirst()
        }
        sanitized = sanitized.trimmingCharacters(in: .whitespacesAndNewlines)
        if sanitized.isEmpty {
            sanitized = plugin.id.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        if sanitized.isEmpty {
            sanitized = "PrismAddon"
        }
        return sanitized.lowercased().hasSuffix(".prismaddon") ? sanitized : "\(sanitized).prismaddon"
    }

    /// 安全脱敏导出 Addon 为 `.prismaddon`：先复制到干净暂存区并强制剔除所有符号链接、运行缓存、数据库、密钥与 `.prismignore` 命中项
    public func exportAddon(_ plugin: PrismPluginManifest, to destinationURL: URL) throws {
        guard let dir = plugin.directoryPath else {
            throw PluginInstallError.exportFailed(L("插件目录不存在", "Addon directory does not exist"))
        }
        let fm = FileManager.default
        let sourceURL = URL(fileURLWithPath: dir, isDirectory: true)
        guard fm.fileExists(atPath: sourceURL.path) else {
            throw PluginInstallError.exportFailed(L("插件目录不存在", "Addon directory does not exist"))
        }

        // 解析插件根目录可选 .prismignore 规则（每行一个文件名或目录名）
        var customIgnores = Set<String>()
        let ignoreURL = sourceURL.appendingPathComponent(".prismignore")
        if let ignoreText = try? String(contentsOf: ignoreURL, encoding: .utf8) {
            for rawLine in ignoreText.components(separatedBy: .newlines) {
                let line = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
                if line.isEmpty || line.hasPrefix("#") { continue }
                let cleaned = line.hasSuffix("/") ? String(line.dropLast()) : line
                if !cleaned.isEmpty { customIgnores.insert(cleaned.lowercased()) }
            }
        }

        let tempParent = fm.temporaryDirectory.appendingPathComponent("prism_export_\(UUID().uuidString)", isDirectory: true)
        let folderName = sourceURL.lastPathComponent.isEmpty ? plugin.id : sourceURL.lastPathComponent
        let stagedRoot = tempParent.appendingPathComponent(folderName, isDirectory: true)
        try fm.createDirectory(at: stagedRoot, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        defer { try? fm.removeItem(at: tempParent) }

        func copySanitized(from srcDir: URL, to dstDir: URL, relativePrefix: String = "") throws {
            let children = try fm.contentsOfDirectory(at: srcDir, includingPropertiesForKeys: nil, options: [])
            for child in children {
                var st = stat()
                guard lstat(child.path, &st) == 0 else { continue }
                let mode = st.st_mode & S_IFMT
                // 严禁打包任何符号链接或硬链接（防止泄露外部个人目录路径或夹带宿主机文件）
                if mode == S_IFLNK { continue }
                if mode == S_IFREG && st.st_nlink > 1 { continue }
                let name = child.lastPathComponent
                let lowerName = name.lowercased()
                let relPath = relativePrefix.isEmpty ? name : "\(relativePrefix)/\(name)"
                if customIgnores.contains(lowerName) || customIgnores.contains(relPath.lowercased()) { continue }

                if mode == S_IFDIR {
                    if Self.exportExcludedDirectoryNames.contains(lowerName) { continue }
                    let subDst = dstDir.appendingPathComponent(name, isDirectory: true)
                    try fm.createDirectory(at: subDst, withIntermediateDirectories: true)
                    try copySanitized(from: child, to: subDst, relativePrefix: relPath)
                } else if mode == S_IFREG {
                    if Self.exportExcludedFileNames.contains(lowerName) { continue }
                    if lowerName.hasPrefix(".env.") { continue }
                    let ext = child.pathExtension.lowercased()
                    if !ext.isEmpty && Self.exportExcludedExtensions.contains(ext) { continue }
                    let fileDst = dstDir.appendingPathComponent(name)
                    try fm.copyItem(at: child, to: fileDst)
                }
            }
        }

        try copySanitized(from: sourceURL, to: stagedRoot)
        guard fm.fileExists(atPath: stagedRoot.appendingPathComponent("manifest.json").path) else {
            throw PluginInstallError.exportFailed(L("导出的插件包缺少 manifest.json", "Exported addon archive is missing manifest.json"))
        }

        // 原子写入目标归档：先打包至同目录隐藏临时文件，成功后再原子替换，避免 ditto 失败破坏已有归档
        let tempArchiveURL = destinationURL.deletingLastPathComponent()
            .appendingPathComponent(".\(destinationURL.lastPathComponent).tmp.\(UUID().uuidString)")
        defer { try? fm.removeItem(at: tempArchiveURL) }
        let res = ToolLocator.run(
            executable: "/usr/bin/ditto",
            arguments: ["-c", "-k", "--sequesterRsrc", "--keepParent", "--", stagedRoot.path, tempArchiveURL.path],
            timeoutSeconds: 30.0
        )
        guard res.succeeded else {
            throw PluginInstallError.exportFailed(res.stderr.isEmpty ? L("ditto 打包失败", "ditto packaging failed") : res.stderr)
        }
        if fm.fileExists(atPath: destinationURL.path) {
            _ = try fm.replaceItemAt(destinationURL, withItemAt: tempArchiveURL)
        } else {
            try fm.moveItem(at: tempArchiveURL, to: destinationURL)
        }
    }

    /// 安全卸载 Addon（移至系统废纸篓，不永久硬删）
    public func uninstallAddon(_ plugin: PrismPluginManifest, in customDirectory: URL? = nil) throws {
        AddonCallbackCenter.revokeTokens(forPluginID: plugin.id)
        AddonVaultServer.shared.revokeTokens(forPluginID: plugin.id)
        guard let dir = plugin.directoryPath else { return }
        let url = URL(fileURLWithPath: dir)
        if FileManager.default.fileExists(atPath: url.path) {
            try FileManager.default.trashItem(at: url, resultingItemURL: nil)
        }
        let root = customDirectory ?? Self.pluginsDirectory
        mutateState(in: root) { state in
            let removedParams = state.savedParameters.removeValue(forKey: plugin.id) != nil
            let removedDigest = state.installedDigests.removeValue(forKey: plugin.id) != nil
            return removedParams || removedDigest
        }
        clearRuntimeCaches(forPluginID: plugin.id)
        reloadPlugins(in: customDirectory)
        NotificationCenter.default.post(name: Self.didChangeNotification, object: nil)
    }

    // MARK: - Addon Platform v2.3: Integrity Verification

    public func recordedDigest(for pluginID: String, in customDirectory: URL? = nil) -> String? {
        let root = customDirectory ?? Self.pluginsDirectory
        let (state, isCorrupt) = readState(in: root)
        if isCorrupt { return nil }
        return state.installedDigests[pluginID]
    }

    public func verifyAddonIntegrity(_ plugin: PrismPluginManifest, in customDirectory: URL? = nil) -> AddonIntegrityStatus {
        let recorded = recordedDigest(for: plugin.id, in: customDirectory)
        return AddonIntegrityVerifier.verify(plugin: plugin, recordedDigest: recorded)
    }

    // MARK: - Addon Platform v2: Saved Parameters & Validation

    public func savedParameters(for pluginID: String, in customDirectory: URL? = nil) -> [String: String] {
        let root = customDirectory ?? Self.pluginsDirectory
        let (state, isCorrupt) = readState(in: root)
        if isCorrupt { return [:] }
        return state.savedParameters[pluginID] ?? [:]
    }

    public func setSavedParameters(_ values: [String: String], for pluginID: String, in customDirectory: URL? = nil) {
        let root = customDirectory ?? Self.pluginsDirectory
        mutateState(in: root) { state in
            if values.isEmpty {
                state.savedParameters.removeValue(forKey: pluginID)
            } else {
                state.savedParameters[pluginID] = values
            }
            return true
        }
    }

    /// 强校验 Addon 参数表单输入：拒绝 NUL 字节与超长字符串、校验 .select 白名单选项、防大数整数溢出
    public static func validateActionParameters(
        _ rawValues: [String: String],
        against specs: [AddonParameterSpec]
    ) -> Result<[String: String], AddonParameterValidationError> {
        var result: [String: String] = [:]
        for spec in specs {
            let raw = (rawValues[spec.key] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            if raw.contains("\0") {
                return .failure(AddonParameterValidationError(L("参数「\(spec.label)」包含非法空字节", "Parameter \"\(spec.label)\" contains an illegal NUL byte")))
            }
            if raw.count > 16_384 {
                return .failure(AddonParameterValidationError(L("参数「\(spec.label)」长度超过 16384 字符上限", "Parameter \"\(spec.label)\" exceeds the 16384-character limit")))
            }
            let value: String
            switch spec.type {
            case .text, .file, .folder:
                value = raw
            case .number:
                if raw.isEmpty {
                    value = ""
                } else if let num = Double(raw), num.isFinite {
                    let clamped = min(max(num, spec.min ?? -1e15), spec.max ?? 1e15)
                    value = formatValidatedNumber(clamped, step: spec.step ?? 1)
                } else {
                    return .failure(AddonParameterValidationError(L("参数「\(spec.label)」必须为有效数字", "Parameter \"\(spec.label)\" must be a valid number")))
                }
            case .slider:
                let fallback = spec.min ?? 0
                let num = Double(raw).flatMap { $0.isFinite ? $0 : nil } ?? fallback
                let clamped = min(max(num, spec.min ?? -1e15), spec.max ?? 1e15)
                value = formatValidatedNumber(clamped, step: spec.step ?? 1)
            case .toggle:
                let lowered = raw.lowercased()
                value = (lowered == "true" || lowered == "1" || lowered == "yes" || lowered == "on") ? "true" : "false"
            case .select:
                if !raw.isEmpty, let opts = spec.options, !opts.isEmpty {
                    let allowedValues = Set(opts)
                    guard allowedValues.contains(raw) else {
                        return .failure(AddonParameterValidationError(L("参数「\(spec.label)」取值不在允许选项内", "Parameter \"\(spec.label)\" value is not among allowed options")))
                    }
                }
                value = raw
            }
            if spec.required == true && value.isEmpty {
                return .failure(AddonParameterValidationError(L("请填写必填参数：「\(spec.label)」", "Please fill in required parameter: \"\(spec.label)\"")))
            }
            result[spec.key] = value
        }
        return .success(result)
    }

    private static func formatValidatedNumber(_ value: Double, step: Double) -> String {
        guard value.isFinite else { return "0" }
        let rounded = value.rounded()
        if step >= 1.0 && abs(rounded - value) < 1e-6 && abs(rounded) < Double(Int.max / 2) {
            return String(Int(rounded))
        }
        return String(format: "%.2f", value).replacingOccurrences(of: #"(\.\d*?[1-9])0+$|\.0+$"#, with: "$1", options: .regularExpression)
    }

    // MARK: - Addon Platform v2: Dependency Healthcheck (`requires`)

    public func checkRequirements(for plugin: PrismPluginManifest) -> [AddonRequirementStatus] {
        guard let reqs = plugin.requires, !reqs.isEmpty else { return [] }
        let fm = FileManager.default
        return reqs.map { req in
            let trimmed = req.tool.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else {
                return AddonRequirementStatus(requirement: req, isAvailable: false, resolvedPath: nil)
            }
            if trimmed.hasPrefix("/") {
                let ok = fm.isExecutableFile(atPath: trimmed)
                return AddonRequirementStatus(requirement: req, isAvailable: ok, resolvedPath: ok ? trimmed : nil)
            }
            if let found = ToolLocator.locate(trimmed) {
                return AddonRequirementStatus(requirement: req, isAvailable: true, resolvedPath: found)
            }
            return AddonRequirementStatus(requirement: req, isAvailable: false, resolvedPath: nil)
        }
    }

    public func missingRequirements(for plugin: PrismPluginManifest) -> [AddonRequirementStatus] {
        checkRequirements(for: plugin).filter { !$0.isAvailable }
    }

    /// 构造安全的 `brew install ...` 命令：仅允许标准 Homebrew formula 或 `tap/repo/formula` 名称，
    /// 严禁以 `.` / `/` / `-` 开头、严禁 `..` 路径段及 `.rb` 本地 Ruby Formula 路径执行。
    public static func brewInstallCommand(for missing: [AddonRequirementStatus]) -> String? {
        let strictFormulaPattern = #"^[A-Za-z0-9][A-Za-z0-9@._+-]*(/[A-Za-z0-9][A-Za-z0-9._+-]*/[A-Za-z0-9][A-Za-z0-9@._+-]*)?$"#
        var formulas: [String] = []
        var seen = Set<String>()
        for item in missing {
            let candidate = (item.requirement.brew ?? item.requirement.tool).trimmingCharacters(in: .whitespacesAndNewlines)
            guard !candidate.isEmpty,
                  !candidate.contains(".."),
                  !candidate.lowercased().hasSuffix(".rb"),
                  candidate.range(of: strictFormulaPattern, options: .regularExpression) != nil,
                  seen.insert(candidate).inserted else {
                continue
            }
            formulas.append(candidate)
        }
        guard !formulas.isEmpty else { return nil }
        return "brew install " + formulas.joined(separator: " ")
    }

    // MARK: - Addon Platform v2: Active Cancel Token Registry

    public func registerActiveCancelToken(_ token: ToolLocator.ProcessCancelToken, forTaskID taskID: String) {
        lock.lock()
        activeCancelTokens[taskID] = token
        lock.unlock()
    }

    public func unregisterActiveCancelToken(forTaskID taskID: String) {
        lock.lock()
        activeCancelTokens.removeValue(forKey: taskID)
        lock.unlock()
    }

    public func cancelActiveTask(id taskID: String) {
        lock.lock()
        let token = activeCancelTokens[taskID]
        lock.unlock()
        token?.cancel()
    }

    private static func previewCacheCost(of output: AddonPreviewOutput) -> Int {
        (output.previewImageData?.count ?? 0) + (output.text?.utf8.count ?? 0) + 1024
    }

    public func clearRuntimeCaches(forPluginID pluginID: String? = nil) {
        lock.lock()
        defer { lock.unlock() }
        if let pluginID {
            let prefix = "\(pluginID)|"
            previewCache = previewCache.filter { !$0.key.hasPrefix(prefix) }
            previewCacheOrder.removeAll { $0.hasPrefix(prefix) }
            previewCacheBytes = previewCache.values.reduce(0) { $0 + Self.previewCacheCost(of: $1) }
            columnCache = columnCache.filter { !$0.key.hasPrefix(prefix) }
            columnCacheOrder.removeAll { $0.hasPrefix(prefix) }
        } else {
            previewCache.removeAll()
            previewCacheOrder.removeAll()
            previewCacheBytes = 0
            columnCache.removeAll()
            columnCacheOrder.removeAll()
        }
    }

    // MARK: - Addon Platform v2: Action Execution (Streaming NDJSON Progress + Cancel)

    public func executeActionPlugin(_ plugin: PrismPluginManifest, selectedURLs: [URL], currentDirectory: URL) -> PluginExecutionOutput {
        executeActionPluginStreaming(
            plugin,
            selectedURLs: selectedURLs,
            currentDirectory: currentDirectory,
            parameters: [:],
            cancelToken: nil,
            onProgress: nil
        )
    }

    public func executeActionPluginStreaming(
        _ plugin: PrismPluginManifest,
        selectedURLs: [URL],
        currentDirectory: URL,
        parameters: [String: String] = [:],
        callbackToken: String? = nil,
        cancelToken: ToolLocator.ProcessCancelToken? = nil,
        onProgress: (@Sendable (PluginProgressEvent) -> Void)? = nil
    ) -> PluginExecutionOutput {
        guard plugin.isEnabled else {
            return PluginExecutionOutput(ok: false, message: L("插件「\(plugin.localizedName)」已停用", "Addon \"\(plugin.localizedName)\" is disabled"), refresh: false)
        }
        guard let dir = plugin.directoryPath else {
            return PluginExecutionOutput(ok: false, message: L("插件路径无效", "Invalid addon path"), refresh: false)
        }
        let policy = plugin.permissionPolicy
        if policy.level == .readOnly {
            return PluginExecutionOutput(
                ok: false,
                message: L("权限拦截：插件「\(plugin.localizedName)」当前处于「工作区只读」策略，已拒绝执行动作脚本。", "Permission blocked: Addon \"\(plugin.localizedName)\" is in Read-Only Workspace mode and cannot run action scripts."),
                refresh: false
            )
        }
        if policy.level == .scopedDirectories {
            // 始终纳入 currentDirectory 校验，并对 .file / .folder 参数展开波浪线 ~
            var pathsToCheck: [String] = [currentDirectory.path]
            pathsToCheck.append(contentsOf: selectedURLs.map(\.path))
            if let paramSpecs = plugin.parameters {
                for spec in paramSpecs where spec.type == .file || spec.type == .folder {
                    let rawPath = (parameters[spec.key] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                    if !rawPath.isEmpty {
                        let expanded = (rawPath as NSString).expandingTildeInPath
                        let resolvedParam = expanded.hasPrefix("/")
                            ? expanded
                            : currentDirectory.appendingPathComponent(expanded).standardizedFileURL.path
                        pathsToCheck.append(resolvedParam)
                    }
                }
            }
            for p in pathsToCheck where !policy.isPathAllowed(p) {
                return PluginExecutionOutput(
                    ok: false,
                    message: L("权限拦截：插件「\(plugin.localizedName)」仅限访问已授权目录，请先在设置 → Addon 插件中心添加授权目录。", "Permission blocked: Addon \"\(plugin.localizedName)\" is restricted to authorized folders. Add one in Settings → Addon Center."),
                    refresh: false
                )
            }
        }

        let pluginDirURL = URL(fileURLWithPath: dir, isDirectory: true)
        guard let actionRelExec = plugin.executable(for: .action),
              let execURL = Self.validatedExecutableURL(in: pluginDirURL, relativeExecutable: actionRelExec) else {
            return PluginExecutionOutput(ok: false, message: L("安全拦截：插件「\(plugin.localizedName)」的可执行入口越出插件目录，已拒绝执行", "Security block: Addon \"\(plugin.localizedName)\" executable escapes its directory"), refresh: false)
        }
        let lang = LocalizationManager.shared.resolvedLanguageCode()
        let dataDir = Self.pluginDataDirectory(for: plugin.id)
        let vaultCreds = AddonVaultServer.shared.issueCredentials(forPluginID: plugin.id, dataDirectory: dataDir)
        let issuedToken = callbackToken ?? AddonCallbackCenter.issueToken(for: plugin, currentDirectory: currentDirectory, selectedURLs: selectedURLs)
        var payload: [String: Any] = [
            "cwd": currentDirectory.path,
            "selected": selectedURLs.map(\.path),
            "parameters": parameters,
            "language": lang,
            "locale": lang,
            "dataDir": dataDir.path,
            "callback": [
                "notificationName": AddonCallbackCenter.notificationName.rawValue,
                "token": issuedToken
            ],
            "permission": [
                "level": policy.level.rawValue,
                "allowedDirectories": policy.allowedDirectories,
                "allowNetwork": policy.allowNetwork,
                "allowCreateAddons": policy.effectiveCanCreateAddons
            ]
        ]
        if let vaultCreds {
            payload["vault"] = [
                "url": vaultCreds.url,
                "token": vaultCreds.token
            ]
        }
        if let locPayload = AddonLocaleInspector.buildRuntimePayload(for: plugin, appLocale: lang) {
            payload["localization"] = locPayload
        }
        let inputData = try? JSONSerialization.data(withJSONObject: payload)
        let lineHandler: (@Sendable (String) -> Void)? = onProgress.map { callback in
            { @Sendable (line: String) in
                guard let evt = Self.parseProgressLine(line) else { return }
                callback(evt)
            }
        }
        let res = Self.runPluginProcess(
            executable: execURL.path,
            policy: policy,
            currentDirectory: currentDirectory,
            stdinData: inputData,
            environment: Self.sanitizedPluginEnvironment(
                pluginID: plugin.id,
                dataDirectory: dataDir,
                vaultCredentials: vaultCreds
            ),
            timeoutSeconds: plugin.effectiveTimeoutSeconds,
            pluginDirectory: pluginDirURL,
            pluginDataDirectory: dataDir,
            cancelToken: cancelToken,
            onStdoutLine: lineHandler
        )

        if cancelToken?.isCancelled == true {
            return PluginExecutionOutput(ok: false, message: L("已取消执行", "Execution cancelled"), refresh: false)
        }
        if res.timedOut {
            return PluginExecutionOutput(
                ok: false,
                message: L("执行超时（已超过 \(Int(plugin.effectiveTimeoutSeconds)) 秒上限）", "Execution timed out (exceeded \(Int(plugin.effectiveTimeoutSeconds))s limit)"),
                refresh: false
            )
        }
        if let parsed = Self.parseFinalActionOutput(from: res.stdout) {
            return parsed
        }
        return PluginExecutionOutput(
            ok: res.succeeded,
            message: res.succeeded ? (res.stdout.isEmpty ? L("插件执行完成", "Addon completed") : res.stdout) : res.stderr,
            refresh: res.succeeded
        )
    }

    /// 解析单行 NDJSON 进度事件（含 `"progress"` 或不含 `"ok"` 的 `"message"` 行）
    public static func parseProgressLine(_ line: String) -> PluginProgressEvent? {
        let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.hasPrefix("{"), trimmed.hasSuffix("}"),
              let data = trimmed.data(using: .utf8),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return nil
        }
        // 最终结果行（含 ok 字段且无 progress）留给收尾解析，不作为中途进度覆盖
        let hasProgress = obj["progress"] != nil
        if obj["ok"] != nil && !hasProgress {
            return nil
        }
        let progressVal: Double? = {
            if let d = obj["progress"] as? Double { return min(max(d, 0.0), 1.0) }
            if let i = obj["progress"] as? Int { return min(max(Double(i), 0.0), 1.0) }
            if let n = obj["progress"] as? NSNumber { return min(max(n.doubleValue, 0.0), 1.0) }
            return nil
        }()
        let msg = obj["message"] as? String
        guard progressVal != nil || (msg != nil && !(msg?.isEmpty ?? true)) else { return nil }
        return PluginProgressEvent(progress: progressVal, message: msg)
    }

    /// 从可能包含多行 NDJSON 进度的 stdout 中提取最终 `PluginExecutionOutput`（自底向上优先匹配含 `ok` 的行）
    public static func parseFinalActionOutput(from stdout: String) -> PluginExecutionOutput? {
        let lines = stdout.components(separatedBy: .newlines)
        for rawLine in lines.reversed() {
            let trimmed = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
            guard trimmed.hasPrefix("{"), trimmed.hasSuffix("}"),
                  let data = trimmed.data(using: .utf8),
                  let parsed = try? JSONDecoder().decode(PluginExecutionOutput.self, from: data) else {
                continue
            }
            return parsed
        }
        if let fullData = stdout.data(using: .utf8),
           let parsed = try? JSONDecoder().decode(PluginExecutionOutput.self, from: fullData) {
            return parsed
        }
        return nil
    }

    // MARK: - Addon Platform v2: Safe `preview` Slot

    public func matchingPreviewPlugin(for fileURL: URL) -> PrismPluginManifest? {
        let ext = fileURL.pathExtension.lowercased()
        guard !ext.isEmpty else { return nil }
        return plugins(of: .preview, includeDisabled: false).first { $0.matchesExtension(ext) }
    }

    /// 执行 `kind == "preview"` 插件（严格云盘零下载守卫 + 只读权限校验 + 8s 上限 + LRU 缓存 + 图像路径目录防逃逸）
    public func executePreviewPlugin(
        _ plugin: PrismPluginManifest,
        fileURL: URL,
        currentDirectory: URL,
        cancelToken: ToolLocator.ProcessCancelToken? = nil
    ) -> AddonPreviewOutput? {
        guard plugin.isEnabled,
              let previewRelExec = plugin.executable(for: .preview),
              let dir = plugin.directoryPath else { return nil }
        // 严格云盘零下载守卫（含符号链接目标）
        if CloudGuard.isDatalessOrSymlinkTargetDataless(fileURL) { return nil }

        let policy = plugin.permissionPolicy
        if policy.level == .scopedDirectories && !policy.isPathAllowed(fileURL.path) {
            return nil
        }

        let cacheKey = Self.fileCacheKey(pluginID: plugin.id, url: fileURL)
        lock.lock()
        if let cached = previewCache[cacheKey] {
            lock.unlock()
            return cached
        }
        lock.unlock()

        let pluginDirURL = URL(fileURLWithPath: dir, isDirectory: true)
        guard let execURL = Self.validatedExecutableURL(in: pluginDirURL, relativeExecutable: previewRelExec) else {
            return nil
        }

        let lang = LocalizationManager.shared.resolvedLanguageCode()
        let dataDir = Self.pluginDataDirectory(for: plugin.id)
        let fm = FileManager.default
        let previewScratchDir = fm.temporaryDirectory.appendingPathComponent("prism-preview-\(UUID().uuidString)", isDirectory: true)
        let createdPreviewScratch = (try? fm.createDirectory(at: previewScratchDir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])) != nil
        defer {
            if createdPreviewScratch {
                try? fm.removeItem(at: previewScratchDir)
            }
        }
        var payload: [String: Any] = [
            "cwd": currentDirectory.path,
            "path": fileURL.path,
            "selected": [fileURL.path],
            "language": lang,
            "locale": lang,
            "dataDir": dataDir.path,
            "permission": [
                "level": policy.level.rawValue,
                "allowedDirectories": policy.allowedDirectories,
                "allowNetwork": policy.allowNetwork
            ]
        ]
        if createdPreviewScratch {
            payload["previewTmpDir"] = previewScratchDir.path
        }
        if let locPayload = AddonLocaleInspector.buildRuntimePayload(for: plugin, appLocale: lang) {
            payload["localization"] = locPayload
        }
        let inputData = try? JSONSerialization.data(withJSONObject: payload)
        var childEnv = Self.sanitizedPluginEnvironment(pluginID: plugin.id, dataDirectory: dataDir)
        if createdPreviewScratch {
            childEnv["PRISM_PREVIEW_TMPDIR"] = previewScratchDir.path
            childEnv["TMPDIR"] = previewScratchDir.path
        }
        let res = Self.runPluginProcess(
            executable: execURL.path,
            policy: policy,
            currentDirectory: currentDirectory,
            stdinData: inputData,
            environment: childEnv,
            timeoutSeconds: min(plugin.effectiveTimeoutSeconds, 8.0),
            pluginDirectory: pluginDirURL,
            pluginDataDirectory: dataDir,
            externalTempDirectory: createdPreviewScratch ? previewScratchDir : nil,
            cancelToken: cancelToken
        )
        guard res.succeeded,
              let data = res.stdout.trimmingCharacters(in: .whitespacesAndNewlines).data(using: .utf8),
              let raw = try? JSONDecoder().decode(AddonPreviewOutput.self, from: data) else {
            return nil
        }

        let safeImagePath = Self.validatedPreviewImagePath(
            raw.imagePath,
            pluginDirURL: pluginDirURL,
            scratchDirURL: createdPreviewScratch ? previewScratchDir : nil,
            dataDirURL: dataDir
        )
        let predecodedImageData = safeImagePath.flatMap { Self.loadSafePreviewImageData(atPath: $0, maxPixelSize: 1600) }
        let sanitized = AddonPreviewOutput(
            title: raw.title?.trimmingCharacters(in: .whitespacesAndNewlines),
            text: raw.text.map { String($0.prefix(8192)) },
            metadata: raw.metadata?.prefix(24).compactMap { pair in
                guard pair.count >= 2 else { return nil }
                return [String(pair[0].prefix(64)), String(pair[1].prefix(256))]
            },
            imagePath: safeImagePath,
            previewImageData: predecodedImageData
        )

        lock.lock()
        let entryCost = Self.previewCacheCost(of: sanitized)
        if let prev = previewCache[cacheKey] {
            previewCacheBytes = max(0, previewCacheBytes - Self.previewCacheCost(of: prev))
        } else {
            previewCacheOrder.append(cacheKey)
        }
        previewCache[cacheKey] = sanitized
        previewCacheBytes += entryCost
        while previewCacheOrder.count > Self.maxPreviewCacheEntries || (previewCacheBytes > Self.maxPreviewCacheBytes && previewCacheOrder.count > 1) {
            let oldest = previewCacheOrder.removeFirst()
            if let evicted = previewCache.removeValue(forKey: oldest) {
                previewCacheBytes = max(0, previewCacheBytes - Self.previewCacheCost(of: evicted))
            }
        }
        lock.unlock()
        return sanitized
    }

    /// 校验预览插件返回的 `imagePath` 必须严格落在插件目录、单次预览沙盒临时目录（`PRISM_PREVIEW_TMPDIR`）、插件数据目录或专属临时子目录内（防止越权读取宿主任意文件）
    public static func validatedPreviewImagePath(
        _ rawPath: String?,
        pluginDirURL: URL,
        scratchDirURL: URL? = nil,
        dataDirURL: URL? = nil
    ) -> String? {
        guard let rawPath = rawPath?.trimmingCharacters(in: .whitespacesAndNewlines), !rawPath.isEmpty else {
            return nil
        }
        let candidateURL: URL
        if rawPath.hasPrefix("/") {
            candidateURL = URL(fileURLWithPath: rawPath)
        } else {
            candidateURL = pluginDirURL.appendingPathComponent(rawPath)
        }
        let resolved = candidateURL.resolvingSymlinksInPath().standardizedFileURL
        guard FileManager.default.fileExists(atPath: resolved.path),
              !CloudGuard.isDatalessOrSymlinkTargetDataless(resolved) else {
            return nil
        }
        let vals = try? resolved.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey])
        guard vals?.isRegularFile == true, (vals?.fileSize ?? 0) <= 32 * 1024 * 1024 else {
            return nil
        }
        // 收窄预览图允许目录：仅允许插件自身目录、本次调用专属 PRISM_PREVIEW_TMPDIR、插件专属 PluginData 或 PrismAddonPreview/<plugin>（禁止读取共享 /private/tmp 他人图片）
        let pluginScopedTemp = FileManager.default.temporaryDirectory
            .appendingPathComponent("PrismAddonPreview", isDirectory: true)
            .appendingPathComponent(pluginDirURL.lastPathComponent, isDirectory: true)
            .resolvingSymlinksInPath().standardizedFileURL.path
        var allowedRoots = [
            pluginDirURL.resolvingSymlinksInPath().standardizedFileURL.path,
            pluginScopedTemp
        ]
        if let scratchDirURL {
            allowedRoots.append(scratchDirURL.resolvingSymlinksInPath().standardizedFileURL.path)
        }
        if let dataDirURL {
            allowedRoots.append(dataDirURL.resolvingSymlinksInPath().standardizedFileURL.path)
        }
        for root in allowedRoots {
            let prefix = root.hasSuffix("/") ? root : root + "/"
            if resolved.path.hasPrefix(prefix) {
                return resolved.path
            }
        }
        return nil
    }

    /// 在后台线程以 `O_RDONLY | O_NOFOLLOW` + `fstat` 原子校验并下采样预览图，
    /// 消除校验后到主线程读取之间的 TOCTOU 窗口，并避免主线程 `NSImage(contentsOfFile:)` 阻塞。
    public static func loadSafePreviewImageData(atPath path: String, maxPixelSize: Int = 1600) -> Data? {
        let fd = open(path, O_RDONLY | O_NOFOLLOW)
        guard fd >= 0 else { return nil }
        defer { close(fd) }

        var st = stat()
        guard fstat(fd, &st) == 0,
              (st.st_mode & S_IFMT) == S_IFREG,
              (st.st_flags & 0x4000_0000) == 0,
              st.st_size > 0,
              st.st_size <= 32 * 1024 * 1024 else {
            return nil
        }
        let totalBytes = Int(st.st_size)
        var rawData = Data(count: totalBytes)
        var offset = 0
        let readOK = rawData.withUnsafeMutableBytes { buf -> Bool in
            guard let base = buf.baseAddress else { return false }
            while offset < totalBytes {
                let n = Darwin.read(fd, base.advanced(by: offset), totalBytes - offset)
                if n > 0 {
                    offset += n
                } else if n == 0 {
                    break
                } else if errno == EINTR {
                    continue
                } else {
                    return false
                }
            }
            return offset > 0
        }
        guard readOK else { return nil }
        if offset < totalBytes {
            rawData.removeSubrange(offset..<totalBytes)
        }
        guard let src = CGImageSourceCreateWithData(rawData as CFData, nil) else { return nil }
        let opts: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixelSize,
            kCGImageSourceShouldCacheImmediately: true
        ]
        guard let cgImg = CGImageSourceCreateThumbnailAtIndex(src, 0, opts as CFDictionary) else { return nil }
        let outData = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(outData as CFMutableData, "public.png" as CFString, 1, nil) else {
            return nil
        }
        CGImageDestinationAddImage(dest, cgImg, nil)
        guard CGImageDestinationFinalize(dest) else { return nil }
        return outData as Data
    }

    // MARK: - Addon Platform v2: Safe Batched `column` Slot

    public func dynamicColumnDefinitions() -> [ColumnDefinition] {
        plugins(of: .column, includeDisabled: false).map { plugin in
            ColumnDefinition(
                id: plugin.columnDefinitionID,
                title: plugin.effectiveColumnTitle,
                category: .addon,
                defaultWidth: plugin.effectiveColumnWidth,
                defaultVisible: false,
                rightAligned: false,
                keywords: ["addon", "plugin", "插件", plugin.name, plugin.id] + (plugin.extensions ?? [])
            )
        }
    }

    public func columnPlugin(forColumnID columnID: String) -> PrismPluginManifest? {
        guard ColumnDefinition.isAddonColumnID(columnID) else { return nil }
        let targetID = String(columnID.dropFirst(ColumnDefinition.addonColumnPrefix.count))
        return plugins(of: .column, includeDisabled: false).first { $0.id == targetID }
    }

    /// 批量执行 `kind == "column"` 插件（严禁逐文件 fork；仅在用户显式勾选该列时调用；带云盘零下载守卫 + LRU 缓存）
    public func executeColumnPluginBatch(
        _ plugin: PrismPluginManifest,
        fileURLs: [URL],
        currentDirectory: URL,
        cancelToken: ToolLocator.ProcessCancelToken? = nil
    ) -> [String: String] {
        guard plugin.isEnabled,
              let columnRelExec = plugin.executable(for: .column),
              let dir = plugin.directoryPath else { return [:] }
        let policy = plugin.permissionPolicy
        let pluginDirURL = URL(fileURLWithPath: dir, isDirectory: true)
        guard let execURL = Self.validatedExecutableURL(in: pluginDirURL, relativeExecutable: columnRelExec) else {
            return [:]
        }

        var results: [String: String] = [:]
        var uncachedURLs: [(url: URL, cacheKey: String)] = []
        var seenUncachedPaths = Set<String>()

        for url in fileURLs {
            if cancelToken?.isCancelled == true { break }
            if policy.level == .scopedDirectories && !policy.isPathAllowed(url.path) { continue }
            if !plugin.matchesExtension(url.pathExtension) { continue }
            if CloudGuard.isDatalessOrSymlinkTargetDataless(url) { continue }

            let key = Self.fileCacheKey(pluginID: plugin.id, url: url)
            lock.lock()
            let cached = columnCache[key]
            lock.unlock()
            if let cached {
                results[url.path] = cached
            } else if seenUncachedPaths.insert(url.path).inserted {
                uncachedURLs.append((url, key))
            }
        }

        guard !uncachedURLs.isEmpty else { return results }

        let chunkSize = 200
        var offset = 0
        while offset < uncachedURLs.count {
            if cancelToken?.isCancelled == true { break }
            let end = min(offset + chunkSize, uncachedURLs.count)
            let chunk = Array(uncachedURLs[offset..<end])
            offset = end

            let lang = LocalizationManager.shared.resolvedLanguageCode()
            let dataDir = Self.pluginDataDirectory(for: plugin.id)
            var payload: [String: Any] = [
                "cwd": currentDirectory.path,
                "paths": chunk.map { $0.url.path },
                "selected": chunk.map { $0.url.path },
                "language": lang,
                "locale": lang,
                "dataDir": dataDir.path,
                "permission": [
                    "level": policy.level.rawValue,
                    "allowedDirectories": policy.allowedDirectories,
                    "allowNetwork": policy.allowNetwork
                ]
            ]
            if let locPayload = AddonLocaleInspector.buildRuntimePayload(for: plugin, appLocale: lang) {
                payload["localization"] = locPayload
            }
            let inputData = try? JSONSerialization.data(withJSONObject: payload)
            let res = Self.runPluginProcess(
                executable: execURL.path,
                policy: policy,
                currentDirectory: currentDirectory,
                stdinData: inputData,
                environment: Self.sanitizedPluginEnvironment(pluginID: plugin.id, dataDirectory: dataDir),
                timeoutSeconds: min(plugin.effectiveTimeoutSeconds, 12.0),
                pluginDirectory: pluginDirURL,
                pluginDataDirectory: dataDir,
                cancelToken: cancelToken
            )
            guard res.succeeded,
                  let data = res.stdout.trimmingCharacters(in: .whitespacesAndNewlines).data(using: .utf8),
                  let batch = try? JSONDecoder().decode(AddonColumnBatchOutput.self, from: data) else {
                continue
            }

            let keyByPath = Dictionary(chunk.map { ($0.url.path, $0.cacheKey) }, uniquingKeysWith: { first, _ in first })
            lock.lock()
            for (path, rawVal) in batch.values {
                guard let cacheKey = keyByPath[path] else { continue }
                let clean = rawVal
                    .replacingOccurrences(of: "\r", with: " ")
                    .replacingOccurrences(of: "\n", with: " ")
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                let capped = String(clean.prefix(120))
                results[path] = capped
                if columnCache[cacheKey] == nil {
                    columnCacheOrder.append(cacheKey)
                    while columnCacheOrder.count > Self.maxColumnCacheEntries {
                        let oldest = columnCacheOrder.removeFirst()
                        columnCache.removeValue(forKey: oldest)
                    }
                }
                columnCache[cacheKey] = capped
            }
            lock.unlock()
        }

        return results
    }

    private static func fileCacheKey(pluginID: String, url: URL) -> String {
        let vals = try? url.resourceValues(forKeys: [.contentModificationDateKey, .fileSizeKey])
        let mtime = Int64((vals?.contentModificationDate?.timeIntervalSince1970 ?? 0) * 1000)
        let size = vals?.fileSize ?? 0
        return "\(pluginID)|\(url.standardizedFileURL.path)|\(mtime)|\(size)"
    }
}

/// 生成供外部 AI Agent（Claude Code / Cursor / Codex / Gemini / OpenClaw 等）直接导入使用的 Prism Addon 开发 Skill
public enum PrismAddonSkillGenerator {
    public static let skillFolderName = "prism-addon-developer"

    public static func generateSkillMarkdown() -> String {
        return """
        ---
        name: prism-addon-developer
        description: Build, test, and package native Addons (Mods) for Prism, a macOS Swift 6 / AppKit file manager. Use whenever the user asks to create, edit, debug, or package a Prism Addon, right-click action, or custom workflow extension.
        ---

        # Prism Addon Developer Skill (Addon Platform v2.3)

        You are building an external **Addon (Plugin / Mod)** for **Prism** (`com.nickel9740.prism`), a native macOS Swift 6 / AppKit file manager.
        Prism runs Addons **strictly on-demand** via a lightweight **JSON-over-stdio** contract—Addons consume **0 MB RAM / 0% CPU** when idle, render native macOS Sequoia UI automatically via manifest declarations or Prism's built-in `openPanel` native window host (zero Swift compilation required), and never require recompiling Prism.

        ## 1. Installation Directory & Packaging
        - **Install location**: `~/Library/Application Support/Prism/Plugins/<addon-id>/`
        - **Shareable package format**: `.prismaddon` (a standard ZIP archive containing the `<addon-id>/` folder with `manifest.json` + executable script/binary).
        - Users can install an Addon in Prism via **设置 → Addon 插件中心 → 安装 Addon** (moves the folder directly with zero duplicate copy, or extracts `.prismaddon` / `.zip`).

        ## 2. Required Directory Structure
        ```text
        <addon-id>/
        ├── manifest.json       # Required metadata, parameters, i18n, localization, requires & entry point
        ├── run.py              # Executable entry point (Python 3, Bash, Swift CLI, or compiled binary)
        ├── locales/            # Optional (v2.3): modular BCP-47 JSON message catalogs (en.json, zh-Hans.json, ...)
        └── README.md           # Optional usage notes
        ```

        ## 3. `manifest.json` Schema (v2.3 — 100% Backward Compatible)
        ```json
        {
          "id": "com.author.webp-converter",
          "name": "转 WebP",
          "icon": "photo.stack",
          "version": "1.0.0",
          "addonPlatformVersion": "2.3",
          "author": "YourName",
          "description": "将所选图片批量无损/高画质转换为 WebP 格式",
          "kind": "action",
          "executable": "run.py",
          "extensions": ["png", "jpg", "jpeg", "heic"],
          "minPrismVersion": "0.7.55",
          "timeoutSeconds": 300,
          "skipParameterSheetByDefault": false,
          "requires": [
            { "tool": "cwebp", "brew": "webp", "note": "用于高速 WebP 编码" }
          ],
          "parameters": [
            { "key": "quality", "label": "画质 (0-100)", "type": "slider", "defaultValue": "85", "min": 10, "max": 100, "step": 5 },
            { "key": "lossless", "label": "无损压缩", "type": "toggle", "defaultValue": "false" },
            { "key": "preset", "label": "场景预设", "type": "select", "defaultValue": "photo", "options": ["default", "photo", "picture", "drawing"] },
            { "key": "outputDir", "label": "输出目录（留空则输出到原目录）", "type": "folder", "placeholder": "默认与源文件同目录" }
          ],
          "i18n": {
            "en": {
              "name": "To WebP",
              "description": "Convert selected images to WebP in batch",
              "columnTitle": "WebP Info",
              "parameters": {
                "quality": "Quality (0-100)",
                "lossless": "Lossless",
                "preset": "Preset",
                "outputDir": "Output Folder"
              },
              "parameterPlaceholders": {
                "outputDir": "Same folder as source by default"
              }
            }
          },
          "localization": {
            "defaultLocale": "en",
            "localesDir": "locales"
          }
        }
        ```
        - `id` (string, required): Unique reverse-DNS or slug identifier.
        - `name` (string, required): Short, concise human-readable title shown in Prism's toolbar, right-click menu, and Addon Center. **Never prefix or repeat `"Prism"` in `name` (or `i18n.*.name`)**—target 2–5 Chinese chars or 1–2 short English words so toolbar labels never truncate.
        - `icon` (string, strongly recommended): Explicit macOS SF Symbol name (e.g. `"doc.richtext"`, `"photo.stack"`, `"waveform"`, `"internaldrive"`, `"note.text"`, `"film"`) so the Addon has an immediately recognizable toolbar/menu icon instead of falling back to the generic puzzle piece.
        - `version` (string, required): SemVer string (`1.0.0`).
        - `addonPlatformVersion` (string, optional, recommended in v2.3): Declare the Prism Addon Platform spec version this Addon was authored against (e.g. `"2.3"`); shown compactly in Addon Center alongside the Addon's own version. Omitted manifests are inferred automatically (`2.3` if `localization` / `locales/*.json` exists, `2.1` if `capabilities`/`parameters`/`requires` exists, else `2.0`).
        - `author` (string, optional): Author name or handle.
        - `description` (string, required): Brief 1-line summary of what the Addon does.
        - `kind` (string, required): One of `"action"`, `"preview"`, `"column"`, `"tool"`, or `"device"`.
        - `executable` (string, required): Relative path inside the Addon directory. **MUST have `+x` permission (`chmod +x`)** and a valid shebang (e.g. `#!/usr/bin/env python3`).
        - `extensions` (array of strings, optional): Lowercase file extensions without leading dots (or `["*"]` / omit for all).
        - `timeoutSeconds` (number, optional): Execution timeout in seconds (default `30`, clamped `5...3600`).
        - `requires` (array, optional): External CLI dependencies auto-checked by Prism's Addon Center (supports either plain strings `["ffmpeg", "exiftool"]` or objects `{"tool": "cwebp", "brew": "webp", "note": "..."}`). Prism displays status badges and a 1-click `brew install ...` copy button when missing.
        - `parameters` (array, optional, for `kind: "action"`): Declarative UI parameter form auto-rendered as a native macOS Sequoia sheet before execution (remembers last-used values per Addon). Supported `type` values: `"text"`, `"number"`, `"slider"`, `"toggle"`, `"select"`, `"file"`, `"folder"`.
        - `skipParameterSheetByDefault` (boolean, optional, for `kind: "action"` with `parameters`): When `true`, normal invocation runs immediately using saved or default parameter values without popping the sheet; users can hold **Option (⌥)** while clicking to open the parameter sheet on demand (or Prism auto-opens it if required parameter validation fails).
        - `columnTitle` / `columnWidth` (optional, for `kind: "column"`): Column header title and default width (`64...420`).
        - `i18n` (object, optional): Lightweight per-language overrides keyed by language code (e.g. `"en"`, `"zh-Hans"`), supporting optional `name`, `description`, `columnTitle`, `parameters` (`{"key": "Localized Label"}`), and `parameterPlaceholders`. Unspecified keys fall back to top-level fields automatically.

        ## 4. Runtime Protocols

        ### A. `kind: "action"` — Parameters + Streaming NDJSON Progress + Cancel
        1. Prism writes a UTF-8 JSON object to **stdin** (including Prism's active `language`/`locale` and a scoped `callback` token for standalone native GUI Addons):
           ```json
           {
             "cwd": "/Users/username/Desktop",
             "selected": ["/Users/username/Desktop/photo1.png", "/Users/username/Desktop/photo2.jpg"],
             "parameters": { "quality": "85", "lossless": "false", "preset": "photo", "outputDir": "" },
             "language": "zh-Hans",
             "locale": "zh-Hans",
             "callback": { "notificationName": "com.nickel9740.prism.addonCallback", "token": "<64-hex-token>" },
             "permission": { "level": "standardUser", "allowedDirectories": [], "allowNetwork": false, "allowCreateAddons": false }
           }
           ```
        2. **(Optional) Streaming progress**: During long-running jobs, print one JSON object per line to **stdout** with `flush=True` to update Prism's native bottom status bar progress pill (which includes a live **Cancel** button sending `SIGTERM` to your process group):
           ```json
           {"progress": 0.5, "message": "正在转换第 1/2 张图片…"}
           ```
        3. **Final result**: Print the final JSON object on stdout:
           ```json
           {"ok": true, "message": "已成功转换 2 张图片", "refresh": true}
           ```
        4. **(Optional) Native GUI Callback (`DistributedNotificationCenter`)**: Standalone native AppKit/Swift Addons (that do not use `openPanel`) can post a `DistributedNotificationCenter` notification to `stdin.callback.notificationName` with `userInfo: {"token": stdin.callback.token, "action": "refresh" | "toast" | "reveal", "message": "...", "path": "/abs/path"}` to refresh Prism's pane, show a status toast, or reveal an exported file (strictly scoped by `token` and `AddonPanelSecurityPolicy`).

        ### B. `kind: "preview"` — Native Right-Pane Custom Preview (Zero WebView)
        Triggered on-demand when the user selects a file whose extension matches `extensions` (strictly skipped for dataless iCloud placeholders, 8s max timeout, LRU cached):
        - **stdin**: `{"cwd": "...", "path": "/abs/file.ext", "selected": ["/abs/file.ext"], "language": "zh-Hans", "locale": "zh-Hans", "dataDir": "...", "previewTmpDir": "...", "permission": {...}}`
        - **stdout**:
          ```json
          {
            "title": "3D 模型检视 (GLB)",
            "metadata": [["顶点数", "24,810"], ["材质数", "4"], ["动画轨", "2"]],
            "text": "包含骨骼权重与 PBR 纹理，无损坏网格。",
            "imagePath": "<PRISM_PREVIEW_TMPDIR>/preview.png"
          }
          ```
          `imagePath` is optional. Write dynamically generated preview images into `os.environ["PRISM_PREVIEW_TMPDIR"]` (a per-invocation Seatbelt-writable temp dir auto-cleaned after Prism decodes the image) or `os.environ["PRISM_ADDON_DATA_DIR"]` (for non-`readOnly` plugins), or reference bundled static assets inside the Addon's own directory; arbitrary `/tmp` or host paths are rejected.

        ### C. `kind: "column"` — Batched Custom List Column
        Registered dynamically in Prism's Column Picker (`插件扩展` category). **Never invoked until the user explicitly enables that column**, and ALWAYS invoked in **batches** (up to 200 non-dataless paths per call, LRU cached):
        - **stdin**: `{"cwd": "...", "paths": ["/abs/a.png", "/abs/b.png"], "selected": [...], "language": "zh-Hans", "locale": "zh-Hans", "permission": {...}}`
        - **stdout**:
          ```json
          {"values": {"/abs/a.png": "512×512 · 12KB", "/abs/b.png": "1024×768 · 48KB"}}
          ```

        ### D. Built-in Native Panel Host Slot (`openPanel`) & `window.prism` JS Bridge
        For rich interactive editors, viewers, or studios (e.g. notebook viewers, 3D inspectors, batch visual tools), any `kind: "action"` Addon can ask Prism itself to open a native macOS Sequoia `NSWindow` + `WKWebView` panel—**no need to compile your own Swift/AppKit wrapper binary** (Edit shortcuts like ⌘C/⌘V/⌘Z work automatically):
        - Return an `"openPanel"` object inside your final stdout JSON:
          ```json
          {
            "ok": true,
            "message": "已打开互动面板",
            "refresh": false,
            "openPanel": {
              "title": "My Studio",
              "url": "<loopback HTTP URL on 127.0.0.1:<port> or localhost:<port>>",
              "width": 1180,
              "height": 780,
              "pid": 12345
            }
          }
          ```
        - **Two supported targets** (strictly sandboxed to local content; remote web URLs are rejected):
          1. **`url`**: Local loopback HTTP address on `127.0.0.1:<port>` or `localhost:<port>`. Spawn your local Python/Node server detached in the background (`start_new_session=True`, `stdout/stderr=DEVNULL`), pass its `pid` in `"openPanel"`, and exit `run.py` immediately so Prism never blocks. When the user closes the panel window, Prism automatically sends `SIGTERM` to `pid` (0 MB idle).
          2. **`htmlPath`**: Relative path to a static HTML file inside your Addon directory (e.g. `"ui/index.html"`). Prism loads it with read access scoped strictly to your Addon directory.
        - **Automatic `window.prism` JS Bridge** (injected at document start):
          - `window.prism.getContext()` → `{ cwd, selected, theme: "dark"|"light", language: "zh-Hans"|"en", locale, pluginId, pluginName }`
          - `window.prism.getAvailableLocales()` → sorted array of BCP-47 locale codes discovered in the Addon's `locales/*.json` directory (v2.3)
          - `window.prism.getLocaleMessages(locale?)` → resolved flat `{ key: message }` dictionary for `locale` (or active `ctx.locale` with fallback to language prefix and `defaultLocale`) (v2.3)
          - `window.prism.onLanguageChange((detail) => ...)` → live callback whenever the user switches Prism's language (`detail = { language, locale }`; also dispatches a `prism-language-change` `CustomEvent` on `window`)
          - `window.prism.refresh()` → immediately refreshes the active Prism file pane after saving/exporting
          - `window.prism.reveal(path)` → reveals a newly created/exported file in Prism or the system file browser
          - `window.prism.toast(message)` → shows a status message in Prism's bottom status bar

        ### E. Composite Addons (`capabilities`) & Extension/Kind Rules
        - **Composite Addons (1 `.prismaddon` → multiple native slots)**: Keep `"kind": "action"` for compatibility and add an optional `"capabilities"` object to expose `preview` and `column` from the same package:
          ```json
          "capabilities": { "action": "run.py", "preview": "preview.py", "column": "column.py" }
          ```
        - **`extensions` & selection rules**: Lowercase without leading dots (e.g. `["one", "pdf"]`). Omit or use `["*"]` to match all files and directories. When triggered on a directory or empty selection, `cwd` is the active folder and `selected` contains the right-clicked folder/files (or `[]` when triggered on blank space).
        - **`kind: "tool"` / `"device"`**: Reserved for CLI tool bridges and external device adapters managed inside Settings → Addon Center; everyday user workflows should use `"action"`, `"preview"`, `"column"`, or a composite `"capabilities"` manifest.
        - **Package installation UX**: `.prismaddon` packages automatically display Prism's native folded-corner plugin icon in Prism and macOS, and users can double-click or right-click → 「安装此 Prism 插件…」 to install or in-place upgrade (preserving saved parameters).

        ## 5. Engineering Rules & Guardrails
        - **Concise Naming & Recognizable Icon (Required)**: Never include `"Prism"` in `name` or `i18n.*.name`; keep names concise (2–5 Chinese chars / 1–2 short English words) and always provide a clear domain-specific macOS SF Symbol in `manifest.json`'s `"icon"` field.
        - **Bilingual (ZH/EN) & Theme Adaptation (Required — Do NOT Build Your Own Language Switcher)**: Prism natively supports live Simplified Chinese (`zh-Hans`) and English (`en`) switching as well as Light/Dark appearance, and automatically passes the active language to every Addon. Therefore, **do NOT build a redundant manual language-switcher button or dropdown inside your Addon**—simply follow Prism's active language:
          1. Provide `i18n` overrides in `manifest.json` (at minimum `"en"` if top-level fields are Chinese, or `"zh-Hans"` if top-level fields are English) covering `name`, `description`, `columnTitle`, and `parameters`.
          2. Read `payload.get("language", "zh-Hans")` in `action` / `preview` / `column` scripts (branching on `lang.startswith("en")` vs Chinese) to localize progress messages, final status messages, preview metadata labels, and column values—never guess from `UserDefaults` or hardcode a single language. When your Addon ships a `locales/` directory (v2.3), Prism automatically injects `payload["localization"] = { "appLocale", "defaultLocale", "availableLocales", "messages" }` into `stdin` so scripts can read pre-resolved strings directly with zero file I/O.
          3. In `openPanel` web UIs, read `window.prism.getContext().language` and `window.prism.getContext().theme` on startup (and `window.prism.getLocaleMessages()` / `window.prism.getAvailableLocales()` when using `locales/*.json`), and subscribe via `window.prism.onLanguageChange(({ language }) => ...)` so all UI labels, tooltips, and Light/Dark colors follow Prism live without any manual switcher.
        - **Modular `locales/` Validation & Integrity Verification (v2.3)**:
          - Keep each `locales/<bcp47>.json` a flat `{ "key": "value" }` UTF-8 JSON object (`<= 512 KB`, no symlinks). Run `python3 scripts/validate_locales.py <addon-dir>` to verify key parity, `{placeholder}` consistency, and BCP-47 filenames before packaging.
          - Upon installation, Prism records a deterministic SHA-256 digest of the Addon directory and verifies either a valid Apple code signature (`SecStaticCodeCheckValidity`) or the installed digest in **Settings → Addon Center** (flagging unexpected on-disk modifications).
        - **Native macOS Panel Layout & UX Craft (Required for `openPanel` & Custom GUIs)**:
          - **Collapsible Sidebars & Inspectors**: Any left sidebar, outline tree, or right inspector panel **must** provide a clear 1-click collapse/expand toggle button (ideally bound to `⌘\\` or `⌥⌘S`), smoothly letting the main canvas expand to fill the freed space and persisting collapsed state in `localStorage`.
          - **Responsive & Compact-Window Safe**: Keep top toolbars clean and single-row, collapse or wrap secondary controls gracefully on narrow windows, and give multi-pane layouts independent scroll containers so toolbars never scroll away.
          - **macOS Native Feel**: Use system typography (`-apple-system, BlinkMacSystemFont, "SF Pro Text", sans-serif`), subtle hairline dividers, comfortable hit targets (`>= 28–32px`), clear loading/empty/error states, and standard shortcuts (`⌘F` search, `⌘S` save, `Esc` dismiss).
        - **Mandatory Code vs. Data Separation (STRICT SECURITY RULE)**:
          - Treat your Addon's install folder (`Plugins/<addon-id>/`) as **strictly read-only code**. **NEVER** write user data, configs, caches, databases, models, `.venv`, or secrets into `Plugins/<addon-id>/`.
          - Store **ALL** persistent data, caches, models, and state inside your isolated per-addon data directory provided by Prism via `os.environ["PRISM_ADDON_DATA_DIR"]` (also passed as `payload["dataDir"]`, pointing to `~/Library/Application Support/Prism/PluginData/<addon-id>/`, `0700` permissions).
          - Prism sets `PYTHONDONTWRITEBYTECODE=1` automatically and enforces Seatbelt isolation so your Addon can only access its own `PluginData/<addon-id>/` (never other Addons' data or Prism's master keys).
          - When exporting an Addon to `.prismaddon`, Prism automatically sanitizes the archive by stripping all symlinks, `__pycache__`, `.venv`, `models`, `*.pyc`, `*.npz`, `*.db`, `*.sqlite*`, `.env*`, `*.key`, `config.json`, `reference_fingerprints.json`, and any patterns listed in an optional `.prismignore` file.
        - **Prism Encrypted Vault API (For Secrets, Tokens & Sensitive Data)**:
          - Never store API keys, OAuth tokens, passwords, or private user secrets in plaintext JSON.
          - Prism exposes a scoped loopback AES-256-GCM Vault server (`PRISMENC2` + per-addon HKDF-SHA256 subkey + per-key AAD, `0600` atomic storage in `PluginData/<addon-id>/vault/`) via `payload["vault"] = {"url", "token"}` (base URL is also injected as `PRISM_VAULT_URL`; the Bearer token is passed strictly via stdin JSON and never via process environment variables):
            - `POST <vault.url>/v1/vault/seal` — `{"name": "api_key", "plaintext": "..."}` (or `"base64": "..."`; `name` must match `^[A-Za-z0-9._-]{1,64}$`, max 1 MiB)
            - `POST <vault.url>/v1/vault/unseal` — `{"name": "api_key"}` → `{"ok": true, "plaintext": "...", "base64": "..."}`
            - `GET <vault.url>/v1/vault/list` → `{"ok": true, "names": [...]}`
            - `POST <vault.url>/v1/vault/delete` — `{"name": "api_key"}`
            - Always send header `Authorization: Bearer <payload["vault"]["token"]>`. Addons never see Prism's master key and cannot decrypt another Addon's secrets.
        - **Trademark-Safe Naming**: Never name a community Addon literally after a third-party trademarked product; use descriptive compatibility titles (e.g. `".one Notebook Viewer"` or `"PDF Studio"`).
        - **Never block on interactive stdin** (`input()`, `read -p`) — use manifest `parameters` instead.
        - **Resolve Homebrew tools explicitly**: Prepend `/opt/homebrew/bin:/usr/local/bin` to `PATH` inside your script.
        - **Non-destructive by default**: Never hard-delete user files (`rm -rf`); write to a new filename or move to Trash.
        - **Pure JSON / NDJSON on stdout**: Print debug logs to `sys.stderr`, never `stdout`.

        ## 6. Starter Python 3 Template (`run.py` with Bilingual Output, Parameters & Streaming Progress)
        ```python
        #!/usr/bin/env python3
        import json
        import os
        import sys

        os.environ["PATH"] = "/opt/homebrew/bin:/usr/local/bin:" + os.environ.get("PATH", "")

        def emit_progress(ratio: float, message: str):
            print(json.dumps({"progress": max(0.0, min(1.0, ratio)), "message": message}, ensure_ascii=False), flush=True)

        def main():
            try:
                payload = json.load(sys.stdin)
                cwd = payload.get("cwd", "")
                selected = payload.get("selected", [])
                params = payload.get("parameters", {})
                is_en = str(payload.get("language", "zh-Hans")).lower().startswith("en")
                if not selected:
                    msg = "No files selected" if is_en else "未选中任何文件"
                    print(json.dumps({"ok": False, "message": msg, "refresh": False}, ensure_ascii=False))
                    return

                total = len(selected)
                for idx, path in enumerate(selected, 1):
                    label = f"Processing ({idx}/{total}): {os.path.basename(path)}" if is_en else f"正在处理 ({idx}/{total}): {os.path.basename(path)}"
                    emit_progress(idx / total, label)
                    # TODO: Implement your custom file logic using `params`

                done_msg = (
                    f"Processed {total} item(s) in {os.path.basename(cwd)}"
                    if is_en else
                    f"已在 {os.path.basename(cwd)} 处理 {total} 个项目"
                )
                print(json.dumps({
                    "ok": True,
                    "message": done_msg,
                    "refresh": True
                }, ensure_ascii=False), flush=True)
            except Exception as e:
                print(json.dumps({"ok": False, "message": str(e), "refresh": False}, ensure_ascii=False), flush=True)
                sys.exit(1)

        if __name__ == "__main__":
            main()
        ```

        ## 7. Local Testing & Packaging Checklist
        Before handing the Addon back to the user:
        1. Run `chmod +x <addon-id>/<executable>` (and every script listed in `capabilities`).
        2. Smoke-test **both Chinese and English** from terminal:
           ```bash
           echo '{"cwd":"/tmp","selected":["/tmp/test.txt"],"parameters":{},"language":"zh-Hans"}' | ./<addon-id>/run.py
           echo '{"cwd":"/tmp","selected":["/tmp/test.txt"],"parameters":{},"language":"en"}' | ./<addon-id>/run.py
           ```
           Verify stdout is valid JSON/NDJSON ending with `"ok"`, `"message"`, and `"refresh"`.
        3. Package for sharing (optional):
           ```bash
           ditto -c -k --sequesterRsrc --keepParent <addon-id> <addon-id>.prismaddon
           ```
        4. If using modular `locales/*.json`, run `python3 scripts/validate_locales.py <addon-id>` and verify exit code `0`.
        5. Tell the user they can install the folder or `.prismaddon` directly in **Prism → 设置 → Addon 插件中心 → 安装 Addon**.
        """
    }

    /// 导出可直接放入任何 AI Agent Skills 目录的 SKILL.md 文件
    public static func exportSkillFile(to url: URL) throws {
        let content = generateSkillMarkdown()
        try content.write(to: url, atomically: true, encoding: .utf8)
    }

    /// 导出完整 `prism-addon-developer/` Skill 文件夹（含 SKILL.md）
    public static func exportSkillDirectory(inside parentDirectory: URL) throws -> URL {
        let dir = parentDirectory.appendingPathComponent(skillFolderName, isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let skillFile = dir.appendingPathComponent("SKILL.md")
        try exportSkillFile(to: skillFile)
        return dir
    }
}
