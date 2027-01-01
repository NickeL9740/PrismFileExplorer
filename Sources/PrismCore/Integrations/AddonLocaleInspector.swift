import Foundation
import Security

/// Optional modular localization configuration declared in an Addon's `manifest.json`.
public struct PluginLocalizationConfig: Codable, Equatable, Sendable {
    public let defaultLocale: String?
    public let localesDir: String?
    public let fallbackLocale: String?

    enum CodingKeys: String, CodingKey {
        case defaultLocale
        case localesDir
        case directory
        case fallbackLocale
    }

    public init(
        defaultLocale: String? = nil,
        localesDir: String? = nil,
        fallbackLocale: String? = nil
    ) {
        self.defaultLocale = defaultLocale
        self.localesDir = localesDir
        self.fallbackLocale = fallbackLocale
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.defaultLocale = try c.decodeIfPresent(String.self, forKey: .defaultLocale)
        let primaryDir = try c.decodeIfPresent(String.self, forKey: .localesDir)
        let legacyAliasDir = try c.decodeIfPresent(String.self, forKey: .directory)
        self.localesDir = (primaryDir?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false)
            ? primaryDir
            : legacyAliasDir
        self.fallbackLocale = try c.decodeIfPresent(String.self, forKey: .fallbackLocale)
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encodeIfPresent(defaultLocale, forKey: .defaultLocale)
        try c.encodeIfPresent(localesDir, forKey: .localesDir)
        try c.encodeIfPresent(fallbackLocale, forKey: .fallbackLocale)
    }
}

public enum AddonLocaleIssueKind: String, Codable, Equatable, Sendable {
    case invalidLocalesDir
    case symlinkRejected
    case datalessRejected
    case fileTooLarge
    case invalidFileName
    case invalidJSON
    case missingDefaultLocale
    case missingKey
    case extraKey
    case placeholderMismatch
}

public struct AddonLocaleIssue: Codable, Equatable, Sendable {
    public let kind: AddonLocaleIssueKind
    public let locale: String
    public let key: String?
    public let detail: String

    public init(kind: AddonLocaleIssueKind, locale: String, key: String? = nil, detail: String) {
        self.kind = kind
        self.locale = locale
        self.key = key
        self.detail = detail
    }
}

public struct AddonLocaleReport: Codable, Equatable, Sendable {
    public let hasLocalesDirectory: Bool
    public let defaultLocale: String?
    public let availableLocales: [String]
    public let keyCounts: [String: Int]
    public let issues: [AddonLocaleIssue]

    public var isHealthy: Bool { issues.isEmpty }

    public init(
        hasLocalesDirectory: Bool,
        defaultLocale: String?,
        availableLocales: [String],
        keyCounts: [String: Int],
        issues: [AddonLocaleIssue]
    ) {
        self.hasLocalesDirectory = hasLocalesDirectory
        self.defaultLocale = defaultLocale
        self.availableLocales = availableLocales
        self.keyCounts = keyCounts
        self.issues = issues
    }
}

public struct AddonLocaleBundle: Equatable, Sendable {
    public let hasLocalesDirectory: Bool
    public let defaultLocale: String?
    public let fallbackLocale: String?
    public let availableLocales: [String]
    public let messagesByLocale: [String: [String: String]]

    public init(
        hasLocalesDirectory: Bool,
        defaultLocale: String?,
        fallbackLocale: String?,
        availableLocales: [String],
        messagesByLocale: [String: [String: String]]
    ) {
        self.hasLocalesDirectory = hasLocalesDirectory
        self.defaultLocale = defaultLocale
        self.fallbackLocale = fallbackLocale
        self.availableLocales = availableLocales
        self.messagesByLocale = messagesByLocale
    }
}

public enum AddonIntegrityStatus: String, Codable, Equatable, Sendable {
    case verifiedSigned
    case verifiedDigest
    case modified
    case unverified
}

/// Read-only inspector and runtime loader for Addon Platform v2.3 modular `locales/*.json` catalogs.
/// Enforces `lstat` symlink rejection, `CloudGuard` dataless checks, 512 KB per-file cap,
/// BCP 47 filename validation, flat string-map JSON, and key/placeholder parity against default locale.
public enum AddonLocaleInspector {
    public static let maxLocaleFileBytes: Int = 512 * 1024

    private static let bcp47Regex: NSRegularExpression = {
        try! NSRegularExpression(pattern: "^[A-Za-z]{2,3}(-[A-Za-z0-9]{2,8})*$")
    }()

    private static let bracePlaceholderRegex: NSRegularExpression = {
        try! NSRegularExpression(pattern: "\\{[A-Za-z0-9_.-]+\\}")
    }()

    private static let printfPlaceholderRegex: NSRegularExpression = {
        try! NSRegularExpression(
            pattern: "(?<!%)%(?:\\d+\\$)?(?:[+\\- #0])?(?:\\d+)?(?:\\.\\d+)?(?:hh|h|ll|l|q|z|t|j)?[@dDuUxXoOfeEgGcCsSp]"
        )
    }()

    public static func inspect(plugin: PrismPluginManifest) -> AddonLocaleReport {
        guard let dirPath = plugin.directoryPath, !dirPath.isEmpty else {
            return AddonLocaleReport(
                hasLocalesDirectory: false,
                defaultLocale: plugin.localization?.defaultLocale,
                availableLocales: [],
                keyCounts: [:],
                issues: []
            )
        }
        return inspect(pluginDirectory: URL(fileURLWithPath: dirPath), config: plugin.localization)
    }

    public static func inspect(
        pluginDirectory: URL,
        config: PluginLocalizationConfig? = nil
    ) -> AddonLocaleReport {
        let loaded = loadInternal(pluginDirectory: pluginDirectory, config: config)
        return loaded.report
    }

    public static func loadAllLocaleMessages(for plugin: PrismPluginManifest) -> AddonLocaleBundle {
        guard let dirPath = plugin.directoryPath, !dirPath.isEmpty else {
            return AddonLocaleBundle(
                hasLocalesDirectory: false,
                defaultLocale: plugin.localization?.defaultLocale,
                fallbackLocale: plugin.localization?.fallbackLocale,
                availableLocales: [],
                messagesByLocale: [:]
            )
        }
        return loadInternal(pluginDirectory: URL(fileURLWithPath: dirPath), config: plugin.localization).bundle
    }

    /// Resolves merged localization messages for `appLocale` (default locale base + matched locale override).
    public static func resolveMessages(
        bundle: AddonLocaleBundle,
        appLocale: String
    ) -> [String: String] {
        guard !bundle.messagesByLocale.isEmpty else { return [:] }
        var result: [String: String] = [:]

        if let fallback = bundle.fallbackLocale,
           let fallbackKey = matchLocaleKey(fallback, in: bundle.availableLocales),
           let fallbackMessages = bundle.messagesByLocale[fallbackKey] {
            result.merge(fallbackMessages) { _, new in new }
        }

        if let def = bundle.defaultLocale,
           let defKey = matchLocaleKey(def, in: bundle.availableLocales),
           let defMessages = bundle.messagesByLocale[defKey] {
            result.merge(defMessages) { _, new in new }
        }

        if let matchedKey = matchLocaleKey(appLocale, in: bundle.availableLocales),
           let matchedMessages = bundle.messagesByLocale[matchedKey] {
            result.merge(matchedMessages) { _, new in new }
        }

        return result
    }

    /// Builds the stdin JSON `"localization"` dictionary for Addon v2.3 subprocesses.
    /// Returns `nil` when the addon does not provide a `locales/` catalog.
    public static func buildRuntimePayload(
        for plugin: PrismPluginManifest,
        appLocale: String
    ) -> [String: Any]? {
        let bundle = loadAllLocaleMessages(for: plugin)
        guard bundle.hasLocalesDirectory, !bundle.availableLocales.isEmpty else {
            return nil
        }
        let resolved = resolveMessages(bundle: bundle, appLocale: appLocale)
        return [
            "appLocale": appLocale,
            "defaultLocale": bundle.defaultLocale ?? "",
            "availableLocales": bundle.availableLocales,
            "messages": resolved
        ]
    }

    /// Extracts normalized placeholder tokens (`{name}`, `%@`, `%d`, `%1$@`, etc.) from a localized string.
    public static func extractPlaceholders(from text: String) -> [String] {
        let cleaned = text.replacingOccurrences(of: "%%", with: "")
        let ns = cleaned as NSString
        let range = NSRange(location: 0, length: ns.length)
        var tokens: [String] = []

        for match in bracePlaceholderRegex.matches(in: cleaned, range: range) {
            tokens.append(ns.substring(with: match.range))
        }
        for match in printfPlaceholderRegex.matches(in: cleaned, range: range) {
            tokens.append(ns.substring(with: match.range))
        }
        return tokens.sorted()
    }

    public static func isValidBCP47Stem(_ stem: String) -> Bool {
        let ns = stem as NSString
        let range = NSRange(location: 0, length: ns.length)
        return bcp47Regex.firstMatch(in: stem, range: range) != nil
    }

    // MARK: - Private Implementation

    private static func isSymlink(at path: String) -> Bool {
        var st = stat()
        guard lstat(path, &st) == 0 else { return false }
        return (st.st_mode & S_IFMT) == S_IFLNK
    }

    private static func regularFileSize(at path: String) -> Int? {
        var st = stat()
        guard lstat(path, &st) == 0 else { return nil }
        guard (st.st_mode & S_IFMT) == S_IFREG else { return nil }
        return Int(st.st_size)
    }

    private static func matchLocaleKey(_ requested: String, in available: [String]) -> String? {
        let trimmed = requested.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let normalized = trimmed.replacingOccurrences(of: "_", with: "-").lowercased()

        if let exact = available.first(where: { $0.lowercased() == normalized }) {
            return exact
        }
        // Match language + script prefix (e.g. zh-Hans-CN -> zh-Hans)
        let parts = normalized.split(separator: "-").map(String.init)
        if parts.count >= 2 {
            let langScript = "\(parts[0])-\(parts[1])"
            if let match = available.first(where: { $0.lowercased() == langScript }) {
                return match
            }
        }
        if let lang = parts.first {
            if let match = available.first(where: { $0.lowercased() == lang }) {
                return match
            }
            if let match = available.first(where: { $0.lowercased().hasPrefix(lang + "-") }) {
                return match
            }
        }
        return nil
    }

    private static func loadInternal(
        pluginDirectory: URL,
        config: PluginLocalizationConfig?
    ) -> (report: AddonLocaleReport, bundle: AddonLocaleBundle) {
        let rawDir = (config?.localesDir ?? "locales").trimmingCharacters(in: .whitespacesAndNewlines)
        let relativeDir = rawDir.isEmpty ? "locales" : rawDir

        // Reject path traversal or absolute paths
        if relativeDir.hasPrefix("/") || relativeDir.split(separator: "/").contains("..") {
            let issue = AddonLocaleIssue(
                kind: .invalidLocalesDir,
                locale: "",
                detail: "localesDir must be a relative path inside the addon directory"
            )
            return (
                AddonLocaleReport(
                    hasLocalesDirectory: false,
                    defaultLocale: config?.defaultLocale,
                    availableLocales: [],
                    keyCounts: [:],
                    issues: [issue]
                ),
                AddonLocaleBundle(
                    hasLocalesDirectory: false,
                    defaultLocale: config?.defaultLocale,
                    fallbackLocale: config?.fallbackLocale,
                    availableLocales: [],
                    messagesByLocale: [:]
                )
            )
        }

        let canonicalRoot = pluginDirectory.standardizedFileURL.resolvingSymlinksInPath()
        let localesURL = pluginDirectory.appendingPathComponent(relativeDir, isDirectory: true)

        if isSymlink(at: localesURL.path) {
            let issue = AddonLocaleIssue(
                kind: .symlinkRejected,
                locale: "",
                detail: "locales directory must not be a symbolic link"
            )
            return (
                AddonLocaleReport(
                    hasLocalesDirectory: true,
                    defaultLocale: config?.defaultLocale,
                    availableLocales: [],
                    keyCounts: [:],
                    issues: [issue]
                ),
                AddonLocaleBundle(
                    hasLocalesDirectory: true,
                    defaultLocale: config?.defaultLocale,
                    fallbackLocale: config?.fallbackLocale,
                    availableLocales: [],
                    messagesByLocale: [:]
                )
            )
        }

        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: localesURL.path, isDirectory: &isDir), isDir.boolValue else {
            return (
                AddonLocaleReport(
                    hasLocalesDirectory: false,
                    defaultLocale: config?.defaultLocale,
                    availableLocales: [],
                    keyCounts: [:],
                    issues: []
                ),
                AddonLocaleBundle(
                    hasLocalesDirectory: false,
                    defaultLocale: config?.defaultLocale,
                    fallbackLocale: config?.fallbackLocale,
                    availableLocales: [],
                    messagesByLocale: [:]
                )
            )
        }

        if CloudGuard.isDatalessOrSymlinkTargetDataless(localesURL) {
            let issue = AddonLocaleIssue(
                kind: .datalessRejected,
                locale: "",
                detail: "locales directory is an unmaterialized cloud item"
            )
            return (
                AddonLocaleReport(
                    hasLocalesDirectory: true,
                    defaultLocale: config?.defaultLocale,
                    availableLocales: [],
                    keyCounts: [:],
                    issues: [issue]
                ),
                AddonLocaleBundle(
                    hasLocalesDirectory: true,
                    defaultLocale: config?.defaultLocale,
                    fallbackLocale: config?.fallbackLocale,
                    availableLocales: [],
                    messagesByLocale: [:]
                )
            )
        }

        let canonicalLocales = localesURL.standardizedFileURL.resolvingSymlinksInPath()
        let rootPrefix = canonicalRoot.path.hasSuffix("/") ? canonicalRoot.path : canonicalRoot.path + "/"
        guard canonicalLocales.path.hasPrefix(rootPrefix) else {
            let issue = AddonLocaleIssue(
                kind: .invalidLocalesDir,
                locale: "",
                detail: "locales directory escapes addon root"
            )
            return (
                AddonLocaleReport(
                    hasLocalesDirectory: true,
                    defaultLocale: config?.defaultLocale,
                    availableLocales: [],
                    keyCounts: [:],
                    issues: [issue]
                ),
                AddonLocaleBundle(
                    hasLocalesDirectory: true,
                    defaultLocale: config?.defaultLocale,
                    fallbackLocale: config?.fallbackLocale,
                    availableLocales: [],
                    messagesByLocale: [:]
                )
            )
        }

        let entries = (try? FileManager.default.contentsOfDirectory(
            at: localesURL,
            includingPropertiesForKeys: nil,
            options: [.skipsHiddenFiles]
        )) ?? []

        let jsonFiles = entries
            .filter { $0.pathExtension.lowercased() == "json" }
            .sorted { $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedAscending }

        var issues: [AddonLocaleIssue] = []
        var messagesByLocale: [String: [String: String]] = [:]
        var keyCounts: [String: Int] = [:]

        for fileURL in jsonFiles {
            let stem = fileURL.deletingPathExtension().lastPathComponent
            if isSymlink(at: fileURL.path) {
                issues.append(AddonLocaleIssue(
                    kind: .symlinkRejected,
                    locale: stem,
                    detail: "Locale file '\(fileURL.lastPathComponent)' is a symlink and was rejected"
                ))
                continue
            }
            if CloudGuard.isDatalessOrSymlinkTargetDataless(fileURL) {
                issues.append(AddonLocaleIssue(
                    kind: .datalessRejected,
                    locale: stem,
                    detail: "Locale file '\(fileURL.lastPathComponent)' is dataless in cloud storage"
                ))
                continue
            }
            if !isValidBCP47Stem(stem) {
                issues.append(AddonLocaleIssue(
                    kind: .invalidFileName,
                    locale: stem,
                    detail: "Locale filename '\(fileURL.lastPathComponent)' is not a valid BCP 47 tag"
                ))
                continue
            }
            guard let size = regularFileSize(at: fileURL.path) else {
                issues.append(AddonLocaleIssue(
                    kind: .invalidJSON,
                    locale: stem,
                    detail: "Locale entry '\(fileURL.lastPathComponent)' is not a regular file"
                ))
                continue
            }
            if size > maxLocaleFileBytes {
                issues.append(AddonLocaleIssue(
                    kind: .fileTooLarge,
                    locale: stem,
                    detail: "Locale file '\(fileURL.lastPathComponent)' exceeds 512 KB limit (\(size) bytes)"
                ))
                continue
            }
            guard let data = try? Data(contentsOf: fileURL),
                  let rawObj = try? JSONSerialization.jsonObject(with: data, options: []),
                  let dict = rawObj as? [String: Any] else {
                issues.append(AddonLocaleIssue(
                    kind: .invalidJSON,
                    locale: stem,
                    detail: "Locale file '\(fileURL.lastPathComponent)' is not a valid JSON object"
                ))
                continue
            }

            var flatStrings: [String: String] = [:]
            var hasInvalidValue = false
            for (k, v) in dict {
                if k == "_meta", v is [String: Any] {
                    // Optional metadata block (e.g. {"addonVersion": "1.0.0"}) is skipped cleanly
                    continue
                }
                if let strVal = v as? String {
                    flatStrings[k] = strVal
                } else {
                    hasInvalidValue = true
                    issues.append(AddonLocaleIssue(
                        kind: .invalidJSON,
                        locale: stem,
                        key: k,
                        detail: "Value for key '\(k)' in '\(stem).json' must be a string"
                    ))
                }
            }
            if !hasInvalidValue {
                messagesByLocale[stem] = flatStrings
                keyCounts[stem] = flatStrings.count
            }
        }

        let availableLocales = messagesByLocale.keys.sorted()

        let explicitDefault = config?.defaultLocale?.trimmingCharacters(in: .whitespacesAndNewlines)
        let resolvedDefault: String?
        if let explicitDefault, !explicitDefault.isEmpty {
            if let matched = matchLocaleKey(explicitDefault, in: availableLocales) {
                resolvedDefault = matched
            } else {
                resolvedDefault = explicitDefault
                issues.append(AddonLocaleIssue(
                    kind: .missingDefaultLocale,
                    locale: explicitDefault,
                    detail: "Configured defaultLocale '\(explicitDefault)' was not found in \(relativeDir)/"
                ))
            }
        } else if availableLocales.contains("en") {
            resolvedDefault = "en"
        } else if availableLocales.contains("zh-Hans") {
            resolvedDefault = "zh-Hans"
        } else {
            resolvedDefault = availableLocales.first
        }

        // Cross-locale key & placeholder parity against default locale
        if let baseLocale = resolvedDefault, let baseMessages = messagesByLocale[baseLocale] {
            let baseKeys = Set(baseMessages.keys)
            for locale in availableLocales where locale != baseLocale {
                guard let targetMessages = messagesByLocale[locale] else { continue }
                let targetKeys = Set(targetMessages.keys)

                for missing in baseKeys.subtracting(targetKeys).sorted() {
                    issues.append(AddonLocaleIssue(
                        kind: .missingKey,
                        locale: locale,
                        key: missing,
                        detail: "Missing key '\(missing)' compared to default locale '\(baseLocale)'"
                    ))
                }

                for extra in targetKeys.subtracting(baseKeys).sorted() {
                    issues.append(AddonLocaleIssue(
                        kind: .extraKey,
                        locale: locale,
                        key: extra,
                        detail: "Extra key '\(extra)' not present in default locale '\(baseLocale)'"
                    ))
                }

                for commonKey in baseKeys.intersection(targetKeys).sorted() {
                    let basePH = extractPlaceholders(from: baseMessages[commonKey] ?? "")
                    let targetPH = extractPlaceholders(from: targetMessages[commonKey] ?? "")
                    if basePH != targetPH {
                        issues.append(AddonLocaleIssue(
                            kind: .placeholderMismatch,
                            locale: locale,
                            key: commonKey,
                            detail: "Placeholder mismatch for '\(commonKey)': expected \(basePH), got \(targetPH)"
                        ))
                    }
                }
            }
        }

        let report = AddonLocaleReport(
            hasLocalesDirectory: true,
            defaultLocale: resolvedDefault,
            availableLocales: availableLocales,
            keyCounts: keyCounts,
            issues: issues
        )
        let bundle = AddonLocaleBundle(
            hasLocalesDirectory: true,
            defaultLocale: resolvedDefault,
            fallbackLocale: config?.fallbackLocale,
            availableLocales: availableLocales,
            messagesByLocale: messagesByLocale
        )
        return (report, bundle)
    }
}

/// Verifies Addon integrity via macOS Security code signature (for Mach-O / `.app` entries)
/// with SHA-256 directory digest fallback against the recorded install-time digest.
public enum AddonIntegrityVerifier {
    public static func verify(
        plugin: PrismPluginManifest,
        recordedDigest: String?
    ) -> AddonIntegrityStatus {
        guard let dirPath = plugin.directoryPath, !dirPath.isEmpty else {
            return .unverified
        }
        let pluginDir = URL(fileURLWithPath: dirPath)
        guard FileManager.default.fileExists(atPath: pluginDir.path),
              !CloudGuard.isDatalessOrSymlinkTargetDataless(pluginDir) else {
            return .unverified
        }

        // 1. Check code signature if entry points to a signed Mach-O binary or .app bundle
        let trimmedEntry = plugin.executable.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmedEntry.isEmpty,
           !trimmedEntry.hasPrefix("/"),
           !trimmedEntry.split(separator: "/").contains("..") {
            let entryURL = pluginDir.appendingPathComponent(trimmedEntry)
            if hasValidCodeSignature(at: entryURL) {
                return .verifiedSigned
            }
        }

        // 2. Fallback to SHA-256 directory content digest recorded at install time
        if let recorded = recordedDigest, !recorded.isEmpty {
            let current = PluginManager.computeAddonDirectoryDigest(at: pluginDir)
            return current == recorded ? .verifiedDigest : .modified
        }

        return .unverified
    }

    private static func hasValidCodeSignature(at url: URL) -> Bool {
        var st = stat()
        guard lstat(url.path, &st) == 0 else { return false }
        let mode = st.st_mode & S_IFMT
        guard mode != S_IFLNK else { return false }
        guard !CloudGuard.isDatalessOrSymlinkTargetDataless(url) else { return false }

        let isAppBundle = (mode == S_IFDIR && url.pathExtension.lowercased() == "app")
        let isMachO = (mode == S_IFREG && isMachOBinary(at: url))
        guard isAppBundle || isMachO else { return false }

        var staticCode: SecStaticCode?
        guard SecStaticCodeCreateWithPath(url as CFURL, SecCSFlags(), &staticCode) == errSecSuccess,
              let code = staticCode else {
            return false
        }
        return SecStaticCodeCheckValidity(code, SecCSFlags(rawValue: 0), nil) == errSecSuccess
    }

    private static func isMachOBinary(at url: URL) -> Bool {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return false }
        defer { try? handle.close() }
        guard let header = try? handle.read(upToCount: 4), header.count == 4 else { return false }
        let magic = header.withUnsafeBytes { $0.load(as: UInt32.self) }
        // Mach-O 32/64 & Fat magic numbers (big/little endian)
        return magic == 0xfeedface || magic == 0xcefaedfe
            || magic == 0xfeedfacf || magic == 0xcffaedfe
            || magic == 0xcafebabe || magic == 0xbebafeca
    }
}
