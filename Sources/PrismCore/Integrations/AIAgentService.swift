import Foundation

// MARK: - AI API Provider & Config (with Hard Kill Switch & Anti-Ban Rate Limiter)

public enum AIProviderPreset: String, Codable, CaseIterable, Sendable {
    case gemini = "gemini"
    case openai = "openai"
    case deepseek = "deepseek"
    case ollamaLocal = "ollamaLocal"
    case lmStudioLocal = "lmStudioLocal"
    case custom = "custom"

    public var displayName: String {
        switch self {
        case .gemini: return L("Google Gemini (OpenAI 兼容接口)", "Google Gemini (OpenAI-Compatible API)")
        case .openai: return L("OpenAI 官方接口", "OpenAI Official API")
        case .deepseek: return "DeepSeek API"
        case .ollamaLocal: return L("本地 Ollama（完全离线零外网）", "Local Ollama (100% Offline)")
        case .lmStudioLocal: return L("本地 LM Studio（完全离线零外网）", "Local LM Studio (100% Offline)")
        case .custom: return L("自定义 OpenAI 兼容节点", "Custom OpenAI-Compatible Endpoint")
        }
    }

    public var defaultBaseURL: String {
        switch self {
        case .gemini: return "https://generativelanguage.googleapis.com/v1beta/openai"
        case .openai: return "https://api.openai.com/v1"
        case .deepseek: return "https://api.deepseek.com/v1"
        case .ollamaLocal: return "http://localhost:11434/v1"
        case .lmStudioLocal: return "http://localhost:1234/v1"
        case .custom: return "https://api.openai.com/v1"
        }
    }

    public var defaultModel: String {
        switch self {
        case .gemini: return "gemini-2.5-flash"
        case .openai: return "gpt-4o-mini"
        case .deepseek: return "deepseek-chat"
        case .ollamaLocal: return "qwen2.5:7b"
        case .lmStudioLocal: return "local-model"
        case .custom: return "gpt-4o-mini"
        }
    }

    public var isLocalOnly: Bool {
        self == .ollamaLocal || self == .lmStudioLocal
    }
}

/// AI Agent 运行模式：极简省流（核心工具 + 按需 @skill）vs 全力模式（全部工具 + 勾选技能）
public enum AIAgentMode: String, Codable, CaseIterable, Sendable {
    case lite = "lite"
    case full = "full"

    public var shortLabel: String {
        switch self {
        case .lite: return L("极简", "Lite")
        case .full: return L("全力", "Full")
        }
    }

    public var displayName: String {
        switch self {
        case .lite: return L("极简省流（核心工具 + @skill 按需注入）", "Lite Mode (Core tools + @skill on demand)")
        case .full: return L("全力模式（全部工具 + 已勾选技能）", "Full Mode (All tools + enabled skills)")
        }
    }
}

/// 可命名的 AI Agent 配置方案（支持同时保存多套不同服务商/模型/API Key/限频参数并一键切换）
public struct AIAgentConfigProfile: Codable, Identifiable, Equatable, Sendable {
    public let id: UUID
    public var name: String
    public var provider: AIProviderPreset
    public var baseURL: String
    public var apiKey: String
    public var model: String
    public var rateLimitEnabled: Bool
    public var maxRequestsPerMinute: Int
    public var minToolCallIntervalSeconds: Double
    public var maxToolCallsPerTurn: Int
    public var autoBackoffOn429: Bool
    public var mode: AIAgentMode
    public var cachedModels: [String]
    public var updatedAt: Date

    public init(
        id: UUID = UUID(),
        name: String,
        provider: AIProviderPreset,
        baseURL: String,
        apiKey: String,
        model: String,
        rateLimitEnabled: Bool = false,
        maxRequestsPerMinute: Int = 6,
        minToolCallIntervalSeconds: Double = 10.0,
        maxToolCallsPerTurn: Int = 6,
        autoBackoffOn429: Bool = true,
        mode: AIAgentMode = .full,
        cachedModels: [String] = [],
        updatedAt: Date = Date()
    ) {
        self.id = id
        self.name = name
        self.provider = provider
        self.baseURL = baseURL
        self.apiKey = apiKey
        self.model = model
        self.rateLimitEnabled = rateLimitEnabled
        self.maxRequestsPerMinute = max(0, maxRequestsPerMinute)
        self.minToolCallIntervalSeconds = max(0, minToolCallIntervalSeconds)
        self.maxToolCallsPerTurn = max(1, min(20, maxToolCallsPerTurn))
        self.autoBackoffOn429 = autoBackoffOn429
        self.mode = mode
        self.cachedModels = cachedModels
        self.updatedAt = updatedAt
    }
}

/// AI Agent Addon 核心配置（含物理断电总开关、可选防封限流器、多套命名配置方案与 PrismCryptoVault 加密存储）
public struct AIAgentConfig: Codable, Equatable, Sendable {
    public static let didChangeNotification = Notification.Name("com.nickel9740.prism.aiAgentConfigDidChange")

    /// 物理级硬断电总开关：默认 false（关闭时 100% 切断所有网络请求、工具调用与后台驻留）
    public var hardKillSwitchEnabled: Bool
    public var provider: AIProviderPreset
    public var baseURL: String
    public var apiKey: String
    public var model: String

    /// 是否启用防封限频与最小冷却排队（默认 false，常规商用/自建 API 无需限速）
    public var rateLimitEnabled: Bool
    /// 每分钟最大请求数（0 表示不限制；开启防封限频时生效，免费节点建议设为 1~6）
    public var maxRequestsPerMinute: Int
    /// 每次工具调用 / 连续 API 轮次之间的最小强制冷却秒数（开启防封限频时生效）
    public var minToolCallIntervalSeconds: Double
    /// 单轮对话最大工具调用步数（始终生效，防止模型意外死循环）
    public var maxToolCallsPerTurn: Int
    /// 收到 HTTP 429 限流响应时自动指数退避等待重试
    public var autoBackoffOn429: Bool

    /// 启用的内置 Agent Skill 列表
    public var enabledSkills: [String]
    /// 最近一次从 API 节点拉取到的可用模型列表（持久化供下拉框直接挑选）
    public var cachedModels: [String]
    /// 最近一次从 /models 元数据解析出的各模型上下文窗口上限（token）
    public var cachedModelContextLimits: [String: Int]
    /// 运行模式（极简省流 / 全力模式）
    public var mode: AIAgentMode
    /// 极简模式下用户自定义启用的核心工具集合（默认 9 项高频工具，可在设置自由勾选增减）
    public var liteModeTools: [String]
    /// 设置内开发者上下文与缓存诊断面板开关（默认关闭，不干扰日常聊天界面）
    public var showDeveloperTokenDiagnostics: Bool
    /// 用户保存的多套命名配置方案（如 Gemini / GPT / DeepSeek / 本地 Ollama）
    public var savedProfiles: [AIAgentConfigProfile]
    /// 当前激活的配置方案 ID（nil 表示尚未绑定命名方案）
    public var activeProfileID: UUID?

    public init(
        hardKillSwitchEnabled: Bool = false,
        provider: AIProviderPreset = .gemini,
        baseURL: String? = nil,
        apiKey: String = "",
        model: String? = nil,
        rateLimitEnabled: Bool = false,
        maxRequestsPerMinute: Int = 6,
        minToolCallIntervalSeconds: Double = 10.0,
        maxToolCallsPerTurn: Int = 6,
        autoBackoffOn429: Bool = true,
        enabledSkills: [String] = ["file_search", "junk_cleanup", "batch_organize", "addon_builder", "vision_organizer"],
        cachedModels: [String] = [],
        cachedModelContextLimits: [String: Int] = [:],
        mode: AIAgentMode = .full,
        liteModeTools: [String] = AIAgentOrchestrator.defaultLiteModeTools,
        showDeveloperTokenDiagnostics: Bool = false,
        savedProfiles: [AIAgentConfigProfile] = [],
        activeProfileID: UUID? = nil
    ) {
        self.hardKillSwitchEnabled = hardKillSwitchEnabled
        self.provider = provider
        self.baseURL = baseURL ?? provider.defaultBaseURL
        self.apiKey = apiKey
        self.model = model ?? provider.defaultModel
        self.rateLimitEnabled = rateLimitEnabled
        self.maxRequestsPerMinute = max(0, maxRequestsPerMinute)
        self.minToolCallIntervalSeconds = max(0, minToolCallIntervalSeconds)
        self.maxToolCallsPerTurn = max(1, min(20, maxToolCallsPerTurn))
        self.autoBackoffOn429 = autoBackoffOn429
        self.enabledSkills = enabledSkills
        self.cachedModels = cachedModels
        self.cachedModelContextLimits = cachedModelContextLimits
        self.mode = mode
        self.liteModeTools = liteModeTools.isEmpty ? AIAgentOrchestrator.defaultLiteModeTools : liteModeTools
        self.showDeveloperTokenDiagnostics = showDeveloperTokenDiagnostics
        self.savedProfiles = savedProfiles
        self.activeProfileID = activeProfileID
    }

    private enum CodingKeys: String, CodingKey {
        case hardKillSwitchEnabled, provider, baseURL, apiKey, model
        case rateLimitEnabled, maxRequestsPerMinute, minToolCallIntervalSeconds, maxToolCallsPerTurn, autoBackoffOn429
        case enabledSkills, cachedModels, cachedModelContextLimits, mode, liteModeTools, showDeveloperTokenDiagnostics
        case savedProfiles, activeProfileID
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let preset = try c.decodeIfPresent(AIProviderPreset.self, forKey: .provider) ?? .gemini
        self.hardKillSwitchEnabled = try c.decodeIfPresent(Bool.self, forKey: .hardKillSwitchEnabled) ?? false
        self.provider = preset
        self.baseURL = try c.decodeIfPresent(String.self, forKey: .baseURL) ?? preset.defaultBaseURL
        self.apiKey = try c.decodeIfPresent(String.self, forKey: .apiKey) ?? ""
        self.model = try c.decodeIfPresent(String.self, forKey: .model) ?? preset.defaultModel
        self.rateLimitEnabled = try c.decodeIfPresent(Bool.self, forKey: .rateLimitEnabled) ?? false
        self.maxRequestsPerMinute = max(0, try c.decodeIfPresent(Int.self, forKey: .maxRequestsPerMinute) ?? 6)
        self.minToolCallIntervalSeconds = max(0, try c.decodeIfPresent(Double.self, forKey: .minToolCallIntervalSeconds) ?? 10.0)
        self.maxToolCallsPerTurn = max(1, min(20, try c.decodeIfPresent(Int.self, forKey: .maxToolCallsPerTurn) ?? 6))
        self.autoBackoffOn429 = try c.decodeIfPresent(Bool.self, forKey: .autoBackoffOn429) ?? true
        self.enabledSkills = try c.decodeIfPresent([String].self, forKey: .enabledSkills) ?? ["file_search", "junk_cleanup", "batch_organize", "addon_builder", "vision_organizer"]
        self.cachedModels = try c.decodeIfPresent([String].self, forKey: .cachedModels) ?? []
        self.cachedModelContextLimits = try c.decodeIfPresent([String: Int].self, forKey: .cachedModelContextLimits) ?? [:]
        self.mode = try c.decodeIfPresent(AIAgentMode.self, forKey: .mode) ?? .full
        let decodedLite = try c.decodeIfPresent([String].self, forKey: .liteModeTools)
        self.liteModeTools = (decodedLite?.isEmpty == false) ? decodedLite! : AIAgentOrchestrator.defaultLiteModeTools
        self.showDeveloperTokenDiagnostics = try c.decodeIfPresent(Bool.self, forKey: .showDeveloperTokenDiagnostics) ?? false
        self.savedProfiles = try c.decodeIfPresent([AIAgentConfigProfile].self, forKey: .savedProfiles) ?? []
        self.activeProfileID = try c.decodeIfPresent(UUID.self, forKey: .activeProfileID)
    }

    // MARK: - Multi-Profile Management

    public var activeProfile: AIAgentConfigProfile? {
        guard let id = activeProfileID else { return nil }
        return savedProfiles.first { $0.id == id }
    }

    @discardableResult
    public mutating func saveAsNewProfile(name: String) -> AIAgentConfigProfile {
        let clean = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let finalName = clean.isEmpty ? "\(provider.displayName) · \(model)" : clean
        let profile = AIAgentConfigProfile(
            name: finalName,
            provider: provider,
            baseURL: baseURL,
            apiKey: apiKey,
            model: model,
            rateLimitEnabled: rateLimitEnabled,
            maxRequestsPerMinute: maxRequestsPerMinute,
            minToolCallIntervalSeconds: minToolCallIntervalSeconds,
            maxToolCallsPerTurn: maxToolCallsPerTurn,
            autoBackoffOn429: autoBackoffOn429,
            mode: mode,
            cachedModels: cachedModels,
            updatedAt: Date()
        )
        savedProfiles.append(profile)
        activeProfileID = profile.id
        return profile
    }

    public mutating func syncActiveProfileFromCurrent() {
        guard let id = activeProfileID,
              let idx = savedProfiles.firstIndex(where: { $0.id == id }) else { return }
        savedProfiles[idx].provider = provider
        savedProfiles[idx].baseURL = baseURL
        savedProfiles[idx].apiKey = apiKey
        savedProfiles[idx].model = model
        savedProfiles[idx].rateLimitEnabled = rateLimitEnabled
        savedProfiles[idx].maxRequestsPerMinute = maxRequestsPerMinute
        savedProfiles[idx].minToolCallIntervalSeconds = minToolCallIntervalSeconds
        savedProfiles[idx].maxToolCallsPerTurn = maxToolCallsPerTurn
        savedProfiles[idx].autoBackoffOn429 = autoBackoffOn429
        savedProfiles[idx].mode = mode
        savedProfiles[idx].cachedModels = cachedModels
        savedProfiles[idx].updatedAt = Date()
    }

    @discardableResult
    public mutating func applyProfile(id: UUID) -> Bool {
        guard let p = savedProfiles.first(where: { $0.id == id }) else { return false }
        provider = p.provider
        baseURL = p.baseURL
        apiKey = p.apiKey
        model = p.model
        rateLimitEnabled = p.rateLimitEnabled
        maxRequestsPerMinute = p.maxRequestsPerMinute
        minToolCallIntervalSeconds = p.minToolCallIntervalSeconds
        maxToolCallsPerTurn = p.maxToolCallsPerTurn
        autoBackoffOn429 = p.autoBackoffOn429
        mode = p.mode
        cachedModels = p.cachedModels
        activeProfileID = p.id
        return true
    }

    @discardableResult
    public mutating func renameProfile(id: UUID, newName: String) -> Bool {
        let clean = newName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clean.isEmpty, let idx = savedProfiles.firstIndex(where: { $0.id == id }) else { return false }
        savedProfiles[idx].name = clean
        savedProfiles[idx].updatedAt = Date()
        return true
    }

    @discardableResult
    public mutating func deleteProfile(id: UUID) -> Bool {
        let before = savedProfiles.count
        savedProfiles.removeAll { $0.id == id }
        if activeProfileID == id {
            activeProfileID = nil
        }
        return savedProfiles.count < before
    }

    public static var configFileURL: URL {
        let dir = ThemeConfig.dataContainerDirectoryURL
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.appendingPathComponent("ai_agent_config.json")
    }

    public static let vaultAADContext = "ai_agent_config"

    /// 严格模式加载：仅当文件不存在时返回默认配置；解密/解码/密钥损坏错误向上抛出，防止调用方误用空配置覆写磁盘
    public static func loadStrict(from customURL: URL? = nil, vault: PrismCryptoVault = .shared) throws -> AIAgentConfig {
        let url = customURL ?? configFileURL
        do {
            return try vault.readDecryptedJSON(
                AIAgentConfig.self,
                from: url,
                addonID: PrismBuiltInAIAddonInstaller.addonID,
                aadContext: Self.vaultAADContext,
                autoMigratePlaintext: true,
                allowLegacyV1: true
            )
        } catch PrismCryptoVault.VaultError.fileNotFound {
            return AIAgentConfig()
        }
    }

    /// 通过内部 PrismCryptoVault（AES-256-GCM + HKDF 插件子密钥 + AAD）加密读写；历史明文配置首次加载时自动静默迁移为密文
    public static func load(from customURL: URL? = nil, vault: PrismCryptoVault = .shared) -> AIAgentConfig {
        (try? loadStrict(from: customURL, vault: vault)) ?? AIAgentConfig()
    }

    /// 严格模式保存：若主密钥损坏或磁盘写入失败则抛出真实错误，绝不静默吞错
    public func saveStrict(to customURL: URL? = nil, vault: PrismCryptoVault = .shared) throws {
        let url = customURL ?? Self.configFileURL
        try vault.writeEncryptedJSON(
            self,
            to: url,
            addonID: PrismBuiltInAIAddonInstaller.addonID,
            aadContext: Self.vaultAADContext
        )
        if !hardKillSwitchEnabled {
            AIAgentOrchestrator.shared.cancelAllActiveTasks()
        }
        if customURL == nil {
            NotificationCenter.default.post(name: Self.didChangeNotification, object: nil)
        }
    }

    public func save(to customURL: URL? = nil, vault: PrismCryptoVault = .shared) {
        try? saveStrict(to: customURL, vault: vault)
    }

    public var rateLimitSummary: String {
        guard rateLimitEnabled else {
            return L("无限流 · ≤\(maxToolCallsPerTurn)步/轮", "No rate limit · ≤\(maxToolCallsPerTurn) steps/turn")
        }
        let rpmPart = maxRequestsPerMinute <= 0 ? L("不限次/分", "Unlimited/min") : L("≤\(maxRequestsPerMinute)次/分", "≤\(maxRequestsPerMinute) req/min")
        let coolPart = minToolCallIntervalSeconds <= 0 ? L("无冷却", "No cooldown") : L("间隔≥\(Int(minToolCallIntervalSeconds))秒", "Cooldown ≥\(Int(minToolCallIntervalSeconds))s")
        return "\(rpmPart) · \(coolPart) · " + L("≤\(maxToolCallsPerTurn)步/轮", "≤\(maxToolCallsPerTurn) steps/turn")
    }
}

// MARK: - Anti-Ban Sliding-Window + Cooldown Rate Limiter

public final class AIRateLimiter: @unchecked Sendable {
    public static let shared = AIRateLimiter()

    private let lock = NSLock()
    private var requestTimestamps: [Date] = []
    private var lastDispatchDate: Date?

    public init() {}

    public func reset() {
        lock.lock()
        requestTimestamps.removeAll()
        lastDispatchDate = nil
        lock.unlock()
    }

    /// 计算在当前配置下，距离下一次允许发起 API/工具调用还需等待的秒数（0 表示立即可发）
    /// - Parameter enforceTurnCooldown: true 表示新一轮用户提问（遵守最小轮次冷却 + 每分钟上限）；
    /// false 表示同一轮内工具回传续写（仅遵守每分钟滑动窗口上限，避免首条消息刚发出去调用工具后立刻被迫干等冷却时间）
    public func requiredWaitSeconds(
        config: AIAgentConfig,
        now: Date = Date(),
        enforceTurnCooldown: Bool = true
    ) -> TimeInterval {
        guard config.rateLimitEnabled else { return 0 }
        lock.lock()
        defer { lock.unlock() }

        var waitNeeded: TimeInterval = 0

        if enforceTurnCooldown, config.minToolCallIntervalSeconds > 0, let last = lastDispatchDate {
            let elapsed = now.timeIntervalSince(last)
            let remain = config.minToolCallIntervalSeconds - elapsed
            if remain > waitNeeded {
                waitNeeded = remain
            }
        }

        if config.maxRequestsPerMinute > 0 {
            let windowStart = now.addingTimeInterval(-60.0)
            let recent = requestTimestamps.filter { $0 > windowStart }
            if recent.count >= config.maxRequestsPerMinute, let oldest = recent.first {
                let remain = oldest.addingTimeInterval(60.0).timeIntervalSince(now)
                if remain > waitNeeded {
                    waitNeeded = remain
                }
            }
        }

        return max(0, waitNeeded)
    }

    public func recordDispatch(now: Date = Date()) {
        lock.lock()
        let windowStart = now.addingTimeInterval(-60.0)
        requestTimestamps.removeAll { $0 <= windowStart }
        requestTimestamps.append(now)
        lastDispatchDate = now
        lock.unlock()
    }

    /// 异步等待直到满足频率与冷却限制，每秒回调一次剩余冷却秒数供 UI 展示
    public func acquireSlot(
        config: AIAgentConfig,
        enforceTurnCooldown: Bool = true,
        onWaiting: (@Sendable (Int) -> Void)? = nil
    ) async throws {
        while true {
            try Task.checkCancellation()
            let wait = requiredWaitSeconds(config: config, enforceTurnCooldown: enforceTurnCooldown)
            if wait <= 0.05 {
                recordDispatch()
                return
            }
            let remainingSec = Int(ceil(wait))
            onWaiting?(remainingSec)
            let sleepStep = min(wait, 1.0)
            try await Task.sleep(nanoseconds: UInt64(sleepStep * 1_000_000_000))
        }
    }
}

// MARK: - Token Usage & Cost Estimation

public struct AITokenUsage: Codable, Equatable, Sendable {
    public let promptTokens: Int
    public let completionTokens: Int
    public let totalTokens: Int
    public let cachedPromptTokens: Int
    public let estimatedCostUSD: Double?

    public static let zero = AITokenUsage(promptTokens: 0, completionTokens: 0, totalTokens: 0, cachedPromptTokens: 0, estimatedCostUSD: nil)

    public init(
        promptTokens: Int,
        completionTokens: Int,
        totalTokens: Int,
        cachedPromptTokens: Int = 0,
        estimatedCostUSD: Double? = nil
    ) {
        self.promptTokens = max(0, promptTokens)
        self.completionTokens = max(0, completionTokens)
        self.totalTokens = max(totalTokens, self.promptTokens + self.completionTokens)
        self.cachedPromptTokens = max(0, min(cachedPromptTokens, self.promptTokens))
        self.estimatedCostUSD = estimatedCostUSD
    }

    /// 解析当前模型的上下文窗口上限（token）：优先使用 /models 实测缓存元数据，其次回退主流模型内置已知上限，未知模型返回 nil
    public static func knownContextWindowTokens(for model: String, cachedLimits: [String: Int] = [:]) -> Int? {
        let trimmed = model.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        if let exact = cachedLimits[trimmed], exact > 0 {
            return exact
        }
        let lower = trimmed.lowercased()
        if let ciMatch = cachedLimits.first(where: { $0.key.lowercased() == lower && $0.value > 0 })?.value {
            return ciMatch
        }
        if lower.contains("gemini-1.5-pro") { return 2_097_152 }
        if lower.contains("gemini-3") || lower.contains("gemini-2.5") || lower.contains("gemini-2.0") || lower.contains("gemini-1.5") {
            return 1_048_576
        }
        if lower.contains("deepseek-v4") || lower.contains("deepseek-flash") {
            return 1_000_000
        }
        if lower.contains("deepseek-chat") || lower.contains("deepseek-reasoner") || lower.contains("deepseek-v3") || lower.contains("deepseek-r1") {
            return 128_000
        }
        if lower.contains("gpt-4.1") { return 1_048_576 }
        if lower.contains("gpt-5") { return 400_000 }
        if lower == "o1" || lower == "o3" || lower == "o4"
            || lower.hasPrefix("o1-") || lower.hasPrefix("o3-") || lower.hasPrefix("o4-")
            || lower.contains("/o1") || lower.contains("/o3") || lower.contains("/o4") {
            return 200_000
        }
        if lower.contains("gpt-4o") { return 128_000 }
        if lower.contains("claude-") { return 200_000 }
        return nil
    }

    /// 紧凑格式化 Token 数量（例如 850 -> "850"，1230 -> "1.2K"，128000 -> "128K"，1048576 -> "1M"）
    public static func formatCompactTokenCount(_ tokens: Int) -> String {
        let v = max(0, tokens)
        if v < 1_000 {
            return "\(v)"
        }
        if v >= 1_000_000 {
            if v == 1_048_576 { return "1M" }
            if v == 2_097_152 { return "2M" }
            if v % 1_048_576 == 0 { return "\(v / 1_048_576)M" }
            if v % 1_000_000 == 0 { return "\(v / 1_000_000)M" }
            let formatted = String(format: "%.1fM", Double(v) / 1_000_000.0)
            return formatted.replacingOccurrences(of: ".0M", with: "M")
        }
        if v % 1_000 == 0 {
            return "\(v / 1_000)K"
        }
        if v >= 32_768 && v % 1_024 == 0 {
            return "\(v / 1_024)K"
        }
        let formatted = String(format: "%.1fK", Double(v) / 1_000.0)
        return formatted.replacingOccurrences(of: ".0K", with: "K")
    }

    /// 格式化上下文占比百分比（<10% 保留 1 位小数如 0.4%，≥10% 显示整数如 28%）
    public static func formatContextPercent(used: Int, limit: Int) -> String {
        guard limit > 0, used > 0 else { return "0%" }
        let pct = Double(used) * 100.0 / Double(limit)
        if pct < 10.0 {
            return String(format: "%.1f%%", pct)
        }
        return String(format: "%.0f%%", pct)
    }

    /// 兼容 OpenAI (`prompt_tokens_details.cached_tokens`)、DeepSeek (`prompt_cache_hit_tokens`)、
    /// Anthropic (`cache_read_input_tokens`) 与 Gemini (`cached_content_token_count` / `cachedContentTokenCount`) 缓存命中统计
    public static func parseCachedPromptTokens(from usageObj: [String: Any]) -> Int {
        if let details = usageObj["prompt_tokens_details"] as? [String: Any],
           let cached = (details["cached_tokens"] as? NSNumber)?.intValue
                ?? (details["cache_read_input_tokens"] as? NSNumber)?.intValue,
           cached > 0 {
            return cached
        }
        if let inputDetails = usageObj["input_tokens_details"] as? [String: Any],
           let cached = (inputDetails["cached_tokens"] as? NSNumber)?.intValue
                ?? (inputDetails["cache_read_input_tokens"] as? NSNumber)?.intValue,
           cached > 0 {
            return cached
        }
        for key in [
            "prompt_cache_hit_tokens",
            "cache_read_input_tokens",
            "cached_content_token_count",
            "cachedContentTokenCount",
            "cached_tokens"
        ] {
            if let v = (usageObj[key] as? NSNumber)?.intValue, v > 0 {
                return v
            }
        }
        return 0
    }

    /// 统一解析 OpenAI / DeepSeek / Anthropic / Gemini（含 camelCase）的 usage 字典
    /// 兼容 Anthropic 的 `input_tokens` 不含缓存读写 token，需累加 `cache_read_input_tokens` + `cache_creation_input_tokens` 后再算命中率
    public static func parseUsage(from usageObj: [String: Any], model: String, isLocal: Bool = false) -> AITokenUsage {
        let cached = parseCachedPromptTokens(from: usageObj)
        let pt: Int
        let ct: Int
        if let openaiPrompt = (usageObj["prompt_tokens"] as? NSNumber)?.intValue {
            pt = max(0, openaiPrompt)
            ct = max(0, (usageObj["completion_tokens"] as? NSNumber)?.intValue ?? 0)
        } else if let geminiPrompt = (usageObj["promptTokenCount"] as? NSNumber)?.intValue {
            pt = max(0, geminiPrompt)
            ct = max(0, (usageObj["candidatesTokenCount"] as? NSNumber)?.intValue ?? 0)
        } else if let anthropicInput = (usageObj["input_tokens"] as? NSNumber)?.intValue {
            let cacheRead = max(0, (usageObj["cache_read_input_tokens"] as? NSNumber)?.intValue ?? 0)
            let cacheCreate = max(0, (usageObj["cache_creation_input_tokens"] as? NSNumber)?.intValue ?? 0)
            pt = max(0, anthropicInput) + cacheRead + cacheCreate
            ct = max(0, (usageObj["output_tokens"] as? NSNumber)?.intValue ?? 0)
        } else {
            pt = 0
            ct = 0
        }
        let rawTotal = (usageObj["total_tokens"] as? NSNumber)?.intValue
            ?? (usageObj["totalTokenCount"] as? NSNumber)?.intValue
            ?? (pt + ct)
        let tt = max(rawTotal, pt + ct)
        let cost = estimateCostUSD(
            model: model,
            promptTokens: pt,
            completionTokens: ct,
            cachedPromptTokens: cached,
            isLocal: isLocal
        )
        return AITokenUsage(
            promptTokens: pt,
            completionTokens: ct,
            totalTokens: tt,
            cachedPromptTokens: cached,
            estimatedCostUSD: cost
        )
    }

    public var cacheHitRatio: Double? {
        guard promptTokens > 0, cachedPromptTokens > 0 else { return nil }
        return min(1.0, Double(cachedPromptTokens) / Double(promptTokens))
    }

    /// 估算常见主流模型的公开参考单价（美元 / 1M tokens，含缓存命中折价）；本地模型返回 0，未知模型返回 nil
    public static func estimateCostUSD(
        model: String,
        promptTokens: Int,
        completionTokens: Int,
        cachedPromptTokens: Int = 0,
        isLocal: Bool = false
    ) -> Double? {
        if isLocal { return 0.0 }
        guard promptTokens > 0 || completionTokens > 0 else { return nil }
        let m = model.lowercased()

        // (inputUSDPer1M, outputUSDPer1M, cacheReadMultiplier)
        let rates: (Double, Double, Double)?
        if m.contains("flash-lite") {
            rates = (0.075, 0.30, 0.25)
        } else if m.contains("gemini-2.5-flash") || m.contains("gemini-2.0-flash") || (m.contains("gemini-3") && m.contains("flash")) {
            rates = (0.15, 0.60, 0.25)
        } else if m.contains("gemini-2.5-pro") || m.contains("gemini-1.5-pro") || (m.contains("gemini-3") && m.contains("pro")) {
            rates = (1.25, 10.0, 0.25)
        } else if m.contains("gpt-4o-mini") || m.contains("gpt-4.1-mini") {
            rates = (0.15, 0.60, 0.25)
        } else if m.contains("gpt-4.1-nano") {
            rates = (0.10, 0.40, 0.25)
        } else if m.contains("gpt-4o") || m.contains("gpt-4.1") {
            rates = (2.50, 10.0, 0.25)
        } else if m.contains("deepseek-reasoner") || m.contains("deepseek-r1") {
            rates = (0.55, 2.19, 0.10)
        } else if m.contains("deepseek-chat") || m.contains("deepseek-v3") {
            rates = (0.27, 1.10, 0.10)
        } else if m.contains("claude-3-5-haiku") || m.contains("claude-haiku") {
            rates = (0.80, 4.0, 0.10)
        } else if m.contains("claude-3-5-sonnet") || m.contains("claude-3-7-sonnet") || m.contains("claude-sonnet") {
            rates = (3.0, 15.0, 0.10)
        } else {
            rates = nil
        }

        guard let (inRate, outRate, cacheMult) = rates else { return nil }
        let clampedCached = max(0, min(cachedPromptTokens, promptTokens))
        let uncachedPrompt = max(0, promptTokens - clampedCached)
        let inputCost = (Double(uncachedPrompt) * inRate + Double(clampedCached) * inRate * cacheMult) / 1_000_000.0
        let outputCost = (Double(completionTokens) * outRate) / 1_000_000.0
        return inputCost + outputCost
    }

    public static func formatUSD(_ usd: Double) -> String {
        if usd <= 0 { return "$0" }
        if usd < 0.0001 { return "< $0.0001" }
        if usd < 0.01 { return String(format: "$%.4f", usd) }
        return String(format: "$%.3f", usd)
    }

    public var formattedSummary: String {
        guard totalTokens > 0 else { return "" }
        var parts: [String] = ["\(totalTokens) tokens (↑\(promptTokens) ↓\(completionTokens))"]
        if let ratio = cacheHitRatio {
            let pct = Int(round(ratio * 100.0))
            parts.append(L("⚡ 缓存命中 \(pct)%", "⚡ Cache hit \(pct)%"))
        }
        if let cost = estimatedCostUSD {
            parts.append(L("约 \(Self.formatUSD(cost))", "~\(Self.formatUSD(cost))"))
        }
        return parts.joined(separator: " · ")
    }
}

// MARK: - AI Agent Errors & Transcript Models

public enum AIAgentError: LocalizedError, Sendable {
    case killSwitchEngaged
    case addonNotInstalledOrDisabled
    case networkNotPermittedByPolicy
    case missingAPIKey
    case invalidEndpoint(String)
    case httpError(Int, String)
    case emptyResponse
    case cancelled

    /// 完整提取 JSON 错误信息（不再粗暴截断到 240 字符），保留完整排查细节
    public static func cleanErrorBody(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return L("(响应体为空)", "(Empty response body)") }
        if let data = trimmed.data(using: .utf8),
           let obj = try? JSONSerialization.jsonObject(with: data) {
            if let dict = obj as? [String: Any] {
                if let err = dict["error"] as? [String: Any], let msg = err["message"] as? String {
                    let status = (err["status"] as? String).map { " [\($0)]" } ?? ""
                    return "\(msg)\(status)"
                }
                if let msg = dict["message"] as? String {
                    return msg
                }
            } else if let arr = obj as? [[String: Any]], let first = arr.first,
                      let err = first["error"] as? [String: Any], let msg = err["message"] as? String {
                let status = (err["status"] as? String).map { " [\($0)]" } ?? ""
                return "\(msg)\(status)"
            }
        }
        return trimmed.count > 4000 ? String(trimmed.prefix(4000)) + "…" : trimmed
    }

    public var errorDescription: String? {
        switch self {
        case .killSwitchEngaged:
            return L("AI 物理断电开关处于关闭状态：已 100% 切断所有网络请求与工具调用。请先打开顶部「物理断电开关」后再对话。", "AI hardware kill switch is OFF: all network requests and tool calls are blocked. Turn on the top Kill Switch first.")
        case .addonNotInstalledOrDisabled:
            return L("AI Agent Addon（com.nickel9740.prism.ai-agent）尚未安装或已在 Addon 插件中心停用。", "AI Agent Addon (com.nickel9740.prism.ai-agent) is not installed or disabled in Addon Center.")
        case .networkNotPermittedByPolicy:
            return L("权限拦截：当前 AI Addon 的权限策略未开启联网权限，请在设置 → Addon 插件中心调整。", "Blocked by policy: Network access is disabled for the AI Addon. Adjust it in Settings → Addon Center.")
        case .missingAPIKey:
            return L("尚未填写 API Key（若使用本地 Ollama / LM Studio 可留空）。", "API Key is missing (leave blank only for local Ollama / LM Studio).")
        case .invalidEndpoint(let u):
            return L("API 接口地址无效：\(u)", "Invalid API endpoint: \(u)")
        case .httpError(let code, let body):
            return L("API 返回错误（HTTP \(code)）：\(Self.cleanErrorBody(body))", "API error (HTTP \(code)): \(Self.cleanErrorBody(body))")
        case .emptyResponse:
            return L("AI 接口未返回有效内容。", "AI endpoint returned an empty response.")
        case .cancelled:
            return L("已手动中止本次 AI 任务。", "AI task canceled.")
        }
    }
}

public enum AIWriteApprovalDecision: Sendable {
    case allowOnce
    case allowWorkspaceAuto
    case deny
}

public struct AIToolCallRecord: Sendable {
    public let toolName: String
    public let summary: String
    public let ok: Bool
    public let junkPaths: [String]
    public let createdAddonID: String?
    public let mutatedFiles: Bool

    public init(
        toolName: String,
        summary: String,
        ok: Bool,
        junkPaths: [String] = [],
        createdAddonID: String? = nil,
        mutatedFiles: Bool = false
    ) {
        self.toolName = toolName
        self.summary = summary
        self.ok = ok
        self.junkPaths = junkPaths
        self.createdAddonID = createdAddonID
        self.mutatedFiles = mutatedFiles
    }
}

public struct AIAgentTurnResult: Sendable {
    public let replyText: String
    public let reasoningText: String?
    public let toolCalls: [AIToolCallRecord]
    public let proposedActions: [AIProposedAction]
    public let usage: AITokenUsage
    public let mutatedFiles: Bool
    /// 本轮实际发往 API 的 user 消息正文（供会话持久化到 `AIHarnessMessage.apiContent`，确保后续轮次前缀逐字节一致）
    public let sentUserContent: String

    public init(
        replyText: String,
        reasoningText: String? = nil,
        toolCalls: [AIToolCallRecord],
        proposedActions: [AIProposedAction] = [],
        usage: AITokenUsage = .zero,
        mutatedFiles: Bool = false,
        sentUserContent: String = ""
    ) {
        self.replyText = replyText
        self.reasoningText = reasoningText
        self.toolCalls = toolCalls
        self.proposedActions = proposedActions
        self.usage = usage
        self.mutatedFiles = mutatedFiles
        self.sentUserContent = sentUserContent
    }
}

public struct AIAgentDiagnosticResult: Sendable {
    public enum Status: String, Sendable {
        case passed
        case partialNoToolCall
        case failed
    }

    public let status: Status
    public let latencyMs: Int
    public let apiConnected: Bool
    public let toolCallTriggered: Bool
    public let localToolSucceeded: Bool
    public let invokedToolName: String?
    public let replyPreview: String
    public let summary: String
}

// MARK: - Built-in AI Agent Addon Installer (Installs Real Self-Contained Addon into Plugins/)

/// 将真正的 AI Agent Addon（含 manifest.json + agent_tools.py + 4 个 Agent Skill 文件）安装到 Prism Container 的 Plugins/ 目录
public enum PrismBuiltInAIAddonInstaller {
    public static let addonID = "com.nickel9740.prism.ai-agent"
    public static let addonName = "Prism AI Agent 助手"
    public static let addonVersion = "1.4.5"

    /// 若本地已安装 AI Agent 插件且版本落后于当前内置版本，自动原地静默升级（保留用户 API Key 等外部配置）
    @discardableResult
    public static func ensureUpToDateIfInstalled(in customPluginsDir: URL? = nil) -> Bool {
        let plugins = PluginManager.shared.reloadPlugins(in: customPluginsDir)
        guard let existing = plugins.first(where: { $0.id == addonID }),
              existing.version != addonVersion else {
            return false
        }
        _ = try? installOrUpdate(in: customPluginsDir)
        return true
    }

    @discardableResult
    public static func installOrUpdate(in customPluginsDir: URL? = nil) throws -> PrismPluginManifest {
        let fm = FileManager.default
        let pluginsRoot = customPluginsDir ?? PluginManager.pluginsDirectory
        try fm.createDirectory(at: pluginsRoot, withIntermediateDirectories: true)

        let addonDir = pluginsRoot.appendingPathComponent(addonID, isDirectory: true)
        let skillsDir = addonDir.appendingPathComponent("skills", isDirectory: true)
        try fm.createDirectory(at: skillsDir, withIntermediateDirectories: true)

        // 1. 先原子落盘 agent_tools.py 与 5 个内置 Agent Skills，最后再写 manifest.json，避免升级中断留下半成品
        let pyURL = addonDir.appendingPathComponent("agent_tools.py")
        try agentToolsPythonSource().write(to: pyURL, atomically: true, encoding: .utf8)
        try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: pyURL.path)

        // 2. 5 个内置 Agent Skills（按需注入 AI 系统提示词）
        try skillFileSearch().write(to: skillsDir.appendingPathComponent("file_search.md"), atomically: true, encoding: .utf8)
        try skillJunkCleanup().write(to: skillsDir.appendingPathComponent("junk_cleanup.md"), atomically: true, encoding: .utf8)
        try skillBatchOrganize().write(to: skillsDir.appendingPathComponent("batch_organize.md"), atomically: true, encoding: .utf8)
        try skillAddonBuilder().write(to: skillsDir.appendingPathComponent("addon_builder.md"), atomically: true, encoding: .utf8)
        try skillVisionOrganizer().write(to: skillsDir.appendingPathComponent("vision_organizer.md"), atomically: true, encoding: .utf8)

        // 2.5 写入 v2.3 模块化多语言目录（zh-Hans / en）
        let localesDir = addonDir.appendingPathComponent("locales", isDirectory: true)
        try fm.createDirectory(at: localesDir, withIntermediateDirectories: true)
        let zhLocale = """
        {
          "addon.name": "Prism AI Agent 助手",
          "addon.status.ready": "AI 文件助手已就绪",
          "addon.status.running": "正在执行工具：{tool}",
          "addon.error.disabled": "AI Agent 插件当前已停用"
        }
        """
        let enLocale = """
        {
          "addon.name": "Prism AI Agent Assistant",
          "addon.status.ready": "AI File Assistant is ready",
          "addon.status.running": "Running tool: {tool}",
          "addon.error.disabled": "AI Agent Addon is currently disabled"
        }
        """
        try zhLocale.write(to: localesDir.appendingPathComponent("zh-Hans.json"), atomically: true, encoding: .utf8)
        try enLocale.write(to: localesDir.appendingPathComponent("en.json"), atomically: true, encoding: .utf8)

        // 3. 最后原子提交 manifest.json 作为版本完成标记
        let manifest = """
        {
          "id": "\(addonID)",
          "name": "\(addonName)",
          "version": "\(addonVersion)",
          "addonPlatformVersion": "2.3",
          "author": "NickeL9740",
          "description": "带物理断电开关与频率防封控的 AI 文件助手：支持自然语言找文件、创建目录/批量移动重命名整理、垃圾扫描分析与原地编写本地 Prism Addon",
          "kind": "tool",
          "executable": "agent_tools.py",
          "icon": "sparkles",
          "minPrismVersion": "0.7.0",
          "localization": {
            "defaultLocale": "zh-Hans",
            "localesDir": "locales"
          }
        }
        """
        try manifest.write(to: addonDir.appendingPathComponent("manifest.json"), atomically: true, encoding: .utf8)

        let reloaded = PluginManager.shared.reloadPlugins(in: customPluginsDir)
        NotificationCenter.default.post(name: PluginManager.didChangeNotification, object: nil)
        if let found = reloaded.first(where: { $0.id == addonID }) {
            return found
        }
        return PrismPluginManifest(
            id: addonID,
            name: addonName,
            version: addonVersion,
            addonPlatformVersion: "2.3",
            author: "NickeL9740",
            description: "AI 文件助手",
            kind: .tool,
            executable: "agent_tools.py",
            icon: "sparkles",
            localization: PluginLocalizationConfig(defaultLocale: "zh-Hans", localesDir: "locales"),
            directoryPath: addonDir.path,
            isEnabled: true
        )
    }

    public static func loadBundledSkills(
        addonDirectory: String,
        enabledSkillNames: [String]
    ) -> [String: String] {
        let skillsDir = URL(fileURLWithPath: addonDirectory).appendingPathComponent("skills", isDirectory: true)
        var result: [String: String] = [:]
        for name in enabledSkillNames {
            let fileURL = skillsDir.appendingPathComponent("\(name).md")
            if let text = try? String(contentsOf: fileURL, encoding: .utf8) {
                result[name] = text
            }
        }
        return result
    }

    private static func skillFileSearch() -> String {
        """
        # Skill: file_search
        当用户要求查找文件、查看目录下全部文件或按后缀/关键词/大小定位资料时：
        - 需要查看目录内全部文件名、字数或结构时，优先调用 `list_directory`。
        - 需要跨子目录按关键词/后缀/大小检索时，调用 `search_files`。
        - 绝不猜测或编造未在工具返回结果中出现的文件路径。
        """
    }

    private static func skillJunkCleanup() -> String {
        """
        # Skill: junk_cleanup
        当用户要求查找可清理的垃圾文件、缓存、临时文件或释放磁盘空间时：
        - 先调用 `scan_junk_candidates` 扫描目标目录（如缓存、`__pycache__`、`.DS_Store`、临时文件）。
        - 若用户明确要求清理指定文件且当前权限允许写入，可调用 `trash_files` 将其安全移入废纸篓（若开启「操作前确认」，Prism 会在聊天框内嵌审批条中请求放行；绝不使用不可逆删除）。
        """
    }

    private static func skillBatchOrganize() -> String {
        """
        # Skill: batch_organize
        当用户要求分类、归档、新建文件夹、重命名或批量移动当前目录中的文件时：
        - 第 1 步：立即调用 `list_directory` 获取当前目录下所有文件的完整文件名、不含后缀名 (`stem`)、字符数 (`stem_char_count` / `name_char_count`) 与扩展名。
        - 第 2 步：若当前权限允许写入，直接调用 `create_directory` 创建目标子目录，并调用 `move_or_rename_files` 一次性批量移动/重命名文件（工作区自由读写模式下直接免确认执行；受控模式下 Prism 会在聊天框内嵌审批条中一键放行）。
        - 严禁为了简单的建文件夹或移动文件而建议用户去创建本地 Addon！只有在用户明确说「写一个插件/Addon」时才使用 `create_local_addon`。
        """
    }

    private static func skillVisionOrganizer() -> String {
        """
        # Skill: vision_organizer
        当用户要求分类、整理大量图片或截图时，遵循「AI 定方案、本地引擎干搬砖」原则：
        1. 严禁逐张读取原图！先调用 `vision_summarize_folder` 获取纯文本统计（数量、分辨率、高频 OCR 词、Apple Vision 场景标签）和 1 张 ≤500 KB 的编号压缩拼图路径。
        2. 根据统计摘要向用户提议清晰的一级/二级目录方案，并构造标准 JSON 规则配置（包含 `name`、`reviewCategory` 和 `categories` 数组，每项含 `categoryPath`、`ocrRules`、`visionLabels`、`visionPrompts`）。
        3. 先调用 `vision_dry_run_classify` 在本地试跑预览并汇报各分类计数与待复核数；待用户确认后再调用 `vision_apply_classify` 执行安全移动。
        4. 若需要撤销，直接调用 `vision_undo_classify` 按 `move_log.json` 一键无损还原。
        """
    }

    private static func skillAddonBuilder() -> String {
        """
        # Skill: addon_builder
        仅当用户明确要求「写一个本地 Addon / 插件 / 右键动作」时：
        - 必须先确认当前权限允许创建 Addon（`allowCreateAddons == true`）。
        - 调用 `create_local_addon` 工具，传入规范的 `id`（如 `com.user.png-to-webp`）、`name`、`description`、`kind`（默认 `action`）、`executable`（如 `run.py`）、`icon`（SF Symbol 名称，可选）、`extensions`（可选）和完整可运行的 `script_content`。
        - 生成的脚本必须包含 `#!/usr/bin/env python3`（或 bash shebang），显式将 `/opt/homebrew/bin:/usr/local/bin` 加入 `PATH`，从 `sys.stdin` 读取 JSON (`{"cwd": ..., "selected": [...]}`)，并向 `sys.stdout` 输出单行合法 JSON (`{"ok": true, "message": "...", "refresh": true}`)。
        - 严禁在生成的脚本中执行不可逆硬删除 (`rm -rf`)。
        """
    }

    private static func agentToolsPythonSource() -> String {
        #"""
#!/usr/bin/env python3
"""Prism AI Agent Addon — JSON-over-stdio Local Tool Executor (Zero-Idle)."""
import hashlib
import json
import os
import re
import shutil
import stat
import subprocess
import sys
import tarfile
import tempfile
import zipfile
from datetime import datetime

os.environ["PATH"] = "/opt/homebrew/bin:/usr/local/bin:" + os.environ.get("PATH", "")
UF_DATALESS = 0x40000000


def is_dataless_cloud_stub(path: str, _max_depth: int = 6, _max_entries: int = 4096) -> bool:
    try:
        st = os.lstat(path)
        if bool(getattr(st, "st_flags", 0) & UF_DATALESS):
            return True
        if os.path.islink(path):
            target = os.path.realpath(path)
            if target != path:
                tst = os.lstat(target)
                if bool(getattr(tst, "st_flags", 0) & UF_DATALESS):
                    return True
            return False
        if stat.S_ISDIR(st.st_mode) and _max_depth > 0:
            checked = 0
            stack = [(path, 0)]
            while stack and checked < _max_entries:
                cur_dir, depth = stack.pop()
                try:
                    with os.scandir(cur_dir) as it:
                        for entry in it:
                            checked += 1
                            if checked > _max_entries:
                                break
                            try:
                                est = os.lstat(entry.path)
                                if bool(getattr(est, "st_flags", 0) & UF_DATALESS):
                                    return True
                                if stat.S_ISDIR(est.st_mode) and not os.path.islink(entry.path) and depth + 1 < _max_depth:
                                    stack.append((entry.path, depth + 1))
                            except OSError:
                                continue
                except OSError:
                    continue
        return False
    except OSError:
        return False


def atomic_write_text(path: str, content: str) -> None:
    parent = os.path.dirname(os.path.abspath(path)) or "."
    os.makedirs(parent, exist_ok=True)
    fd, tmp_path = tempfile.mkstemp(prefix=".prism_ai_", suffix=".tmp", dir=parent)
    try:
        with os.fdopen(fd, "w", encoding="utf-8") as f:
            f.write(content)
            f.flush()
            os.fsync(f.fileno())
        os.replace(tmp_path, path)
    except Exception:
        try:
            os.unlink(tmp_path)
        except OSError:
            pass
        raise

JUNK_EXACT_NAMES = {
    ".DS_Store", "Thumbs.db", "desktop.ini", ".localized"
}
JUNK_DIR_NAMES = {
    "__pycache__", ".pytest_cache", ".mypy_cache", ".ruff_cache",
    "node_modules/.cache", ".gradle"
}
JUNK_EXTENSIONS = {".tmp", ".temp", ".log", ".bak", ".pyc", ".pyo", ".crdownload", ".part"}


def resolve_path(raw_path: str, cwd: str) -> str:
    expanded = os.path.expanduser(raw_path or cwd)
    if not os.path.isabs(expanded):
        expanded = os.path.join(cwd, expanded)
    return os.path.abspath(expanded)


def is_path_allowed(target_path: str, perm: dict) -> bool:
    level = perm.get("level", "scopedDirectories")
    if level in ("unrestricted", "standardUser"):
        return True
    if level == "readOnly":
        workspace_root = perm.get("workspaceRoot")
        if not workspace_root:
            return False
        norm_target = os.path.realpath(os.path.abspath(target_path))
        norm_ws = os.path.realpath(os.path.abspath(workspace_root))
        return norm_target == norm_ws or norm_target.startswith(norm_ws + os.sep)
    if level == "scopedDirectories":
        allowed = list(perm.get("allowedDirectories") or [])
        workspace_root = perm.get("workspaceRoot")
        if workspace_root and workspace_root not in allowed:
            allowed.append(workspace_root)
        if not allowed:
            return False
        norm_target = os.path.realpath(os.path.abspath(target_path))
        for d in allowed:
            norm_d = os.path.realpath(os.path.abspath(d))
            if norm_target == norm_d or norm_target.startswith(norm_d + os.sep):
                return True
        return False
    return False


def can_write(perm: dict) -> bool:
    if perm.get("canWrite") is False:
        return False
    return perm.get("level", "standardUser") != "readOnly"


def unique_dest_path(dest_path: str) -> str:
    if not os.path.exists(dest_path):
        return dest_path
    parent = os.path.dirname(dest_path)
    base = os.path.basename(dest_path)
    stem, ext = os.path.splitext(base)
    idx = 1
    while True:
        candidate = os.path.join(parent, f"{stem}_{idx}{ext}")
        if not os.path.exists(candidate):
            return candidate
        idx += 1


def human_size(num: int) -> str:
    for unit in ("B", "KB", "MB", "GB", "TB"):
        if abs(num) < 1024.0:
            return f"{num:.1f} {unit}" if unit != "B" else f"{num} B"
        num /= 1024.0
    return f"{num:.1f} PB"


def tool_list_directory(args: dict, cwd: str, perm: dict) -> dict:
    directory = resolve_path(args.get("directory") or args.get("path") or args.get("root") or cwd, cwd)
    if not is_path_allowed(directory, perm):
        return {"ok": False, "error": f"权限拦截：当前仅允许访问授权目录，无权读取 {directory}"}
    if not os.path.isdir(directory):
        return {"ok": False, "error": f"目录不存在：{directory}"}

    include_hidden = bool(args.get("include_hidden", False))
    compact = bool(args.get("compact", False))
    limit = min(int(args.get("limit") or 500), 1000)

    items = []
    try:
        entries = sorted(os.scandir(directory), key=lambda e: (not e.is_dir(follow_symlinks=False), e.name.lower()))
    except Exception as e:
        return {"ok": False, "error": str(e)}

    for entry in entries:
        if not include_hidden and entry.name.startswith("."):
            continue
        try:
            st = entry.stat(follow_symlinks=False)
            is_dir = entry.is_dir(follow_symlinks=False)
            if compact:
                try:
                    rel_p = os.path.relpath(entry.path, cwd)
                    if rel_p.startswith(".."):
                        rel_p = entry.path
                except Exception:
                    rel_p = entry.name
                items.append({
                    "name": entry.name,
                    "rel_path": rel_p,
                    "is_dir": is_dir,
                    "size_human": "文件夹" if is_dir else human_size(st.st_size),
                    "modified": datetime.fromtimestamp(st.st_mtime).strftime("%Y-%m-%d %H:%M"),
                })
            else:
                stem, ext = os.path.splitext(entry.name) if not is_dir else (entry.name, "")
                items.append({
                    "name": entry.name,
                    "stem": stem,
                    "extension": ext.lower().lstrip("."),
                    "name_char_count": len(entry.name),
                    "stem_char_count": len(stem),
                    "is_dir": is_dir,
                    "path": entry.path,
                    "size_bytes": 0 if is_dir else st.st_size,
                    "size_human": "文件夹" if is_dir else human_size(st.st_size),
                    "modified": datetime.fromtimestamp(st.st_mtime).strftime("%Y-%m-%d %H:%M"),
                })
            if len(items) >= limit:
                break
        except Exception:
            continue

    return {
        "ok": True,
        "directory": directory,
        "compact": compact,
        "count": len(items),
        "items": items,
        "message": f"列出 {len(items)} 个项目",
    }


def tool_inspect_directory(args: dict, cwd: str, perm: dict) -> dict:
    directory = resolve_path(args.get("directory") or args.get("path") or args.get("root") or cwd, cwd)
    if not is_path_allowed(directory, perm):
        return {"ok": False, "error": f"权限拦截：当前仅允许访问授权目录，无权读取 {directory}"}
    if not os.path.isdir(directory):
        return {"ok": False, "error": f"目录不存在：{directory}"}

    ext_counts = {}
    total_size = 0
    file_count = 0
    dir_count = 0
    largest = []

    try:
        entries = list(os.scandir(directory))
    except Exception as e:
        return {"ok": False, "error": str(e)}

    for entry in entries[:500]:
        if entry.name.startswith("."):
            continue
        try:
            st = entry.stat(follow_symlinks=False)
            if entry.is_dir(follow_symlinks=False):
                dir_count += 1
            else:
                file_count += 1
                total_size += st.st_size
                ext = os.path.splitext(entry.name)[1].lower() or "(无后缀)"
                ext_counts[ext] = ext_counts.get(ext, 0) + 1
                largest.append((st.st_size, entry.name, entry.path))
        except Exception:
            continue

    largest.sort(reverse=True)
    top_exts = sorted(ext_counts.items(), key=lambda x: x[1], reverse=True)[:10]
    return {
        "ok": True,
        "directory": directory,
        "file_count": file_count,
        "dir_count": dir_count,
        "total_size_bytes": total_size,
        "total_size_human": human_size(total_size),
        "top_extensions": [{"ext": k, "count": v} for k, v in top_exts],
        "largest_files": [
            {"name": n, "path": p, "size": human_size(sz)} for sz, n, p in largest[:10]
        ],
        "message": f"{file_count} 个文件、{dir_count} 个目录，总计 {human_size(total_size)}",
    }


def tool_create_directory(args: dict, cwd: str, perm: dict) -> dict:
    if not can_write(perm):
        return {"ok": False, "error": "权限拦截：当前为只读模式，禁止创建目录。请在聊天窗口顶部开启「当前目录可写」或切换权限级别。"}

    raw_list = args.get("directories")
    if isinstance(raw_list, str):
        raw_list = [raw_list]
    if not raw_list:
        single = args.get("directory") or args.get("path") or args.get("name")
        raw_list = [single] if single else []

    if not raw_list:
        return {"ok": False, "error": "缺少要创建的目录路径（directories 或 directory）"}

    created = []
    existed = []
    errors = []

    for item in raw_list:
        if not isinstance(item, str) or not item.strip():
            continue
        target = resolve_path(item.strip(), cwd)
        if not is_path_allowed(target, perm):
            errors.append(f"权限拦截：{target}")
            continue
        try:
            if os.path.isdir(target):
                existed.append(target)
            else:
                os.makedirs(target, exist_ok=True)
                created.append(target)
        except Exception as e:
            errors.append(f"{target}: {e}")

    ok = len(errors) == 0
    msg = f"已新建 {len(created)} 个目录" + (f"（{len(existed)} 个已存在）" if existed else "")
    if errors:
        msg += f"，{len(errors)} 个失败"
    return {
        "ok": ok,
        "created": created,
        "already_existed": existed,
        "errors": errors,
        "mutated": len(created) > 0,
        "message": msg,
    }


def tool_move_or_rename_files(args: dict, cwd: str, perm: dict) -> dict:
    if not can_write(perm):
        return {"ok": False, "error": "权限拦截：当前为只读模式，禁止移动或重命名文件。请在聊天窗口顶部开启「当前目录可写」或切换权限级别。"}

    ops = args.get("operations")
    if not ops:
        src = args.get("from") or args.get("source")
        dst = args.get("to") or args.get("destination")
        if src and dst:
            ops = [{"from": src, "to": dst}]
        else:
            ops = []

    if not isinstance(ops, list) or not ops:
        return {"ok": False, "error": "缺少移动/重命名操作列表（operations）"}

    moved = []
    errors = []

    for op in ops:
        if not isinstance(op, dict):
            continue
        raw_src = op.get("from") or op.get("source") or ""
        raw_dst = op.get("to") or op.get("destination") or ""
        if not raw_src or not raw_dst:
            errors.append("缺少 from 或 to 路径")
            continue

        src = resolve_path(raw_src, cwd)
        dst = resolve_path(raw_dst, cwd)

        if not is_path_allowed(src, perm) or not is_path_allowed(dst, perm):
            errors.append(f"权限拦截：{src} -> {dst}")
            continue
        if not os.path.exists(src):
            errors.append(f"源文件不存在：{src}")
            continue
        if is_dataless_cloud_stub(src):
            errors.append(f"云端占位文件尚未下载到本地，已跳过移动：{src}")
            continue

        try:
            # 如果目标是已存在的目录，自动将文件移入该目录内
            if os.path.isdir(dst) and not os.path.samefile(os.path.dirname(src), dst):
                final_dst = os.path.join(dst, os.path.basename(src))
            else:
                parent_dir = os.path.dirname(dst)
                if parent_dir and not os.path.exists(parent_dir):
                    os.makedirs(parent_dir, exist_ok=True)
                final_dst = dst

            if os.path.abspath(src) == os.path.abspath(final_dst):
                continue

            final_dst = unique_dest_path(final_dst)
            shutil.move(src, final_dst)
            moved.append({"from": src, "to": final_dst})
        except Exception as e:
            errors.append(f"{os.path.basename(src)} -> {dst}: {e}")

    ok = len(moved) > 0 or len(errors) == 0
    msg = f"已移动/重命名 {len(moved)} 项" + (f"（{len(errors)} 项失败）" if errors else "")
    return {
        "ok": ok,
        "moved_count": len(moved),
        "moved": moved,
        "errors": errors,
        "mutated": len(moved) > 0,
        "message": msg,
    }


def tool_trash_files(args: dict, cwd: str, perm: dict) -> dict:
    if not can_write(perm):
        return {"ok": False, "error": "权限拦截：当前为只读模式，禁止移入废纸篓。"}

    raw_paths = args.get("paths")
    if isinstance(raw_paths, str):
        raw_paths = [raw_paths]
    if not raw_paths:
        single = args.get("path")
        raw_paths = [single] if single else []

    if not raw_paths:
        return {"ok": False, "error": "缺少要移入废纸篓的路径列表（paths）"}

    trash_dir = os.path.expanduser("~/.Trash")
    os.makedirs(trash_dir, exist_ok=True)
    trashed = []
    errors = []

    for item in raw_paths:
        if not isinstance(item, str) or not item.strip():
            continue
        src = resolve_path(item.strip(), cwd)
        if not is_path_allowed(src, perm):
            errors.append(f"权限拦截：{src}")
            continue
        if not os.path.lexists(src):
            errors.append(f"不存在：{src}")
            continue
        try:
            dest = unique_dest_path(os.path.join(trash_dir, os.path.basename(src)))
            shutil.move(src, dest)
            trashed.append({"from": src, "trash": dest})
        except Exception as e:
            errors.append(f"{src}: {e}")

    ok = len(trashed) > 0 or len(errors) == 0
    msg = f"已安全移入废纸篓 {len(trashed)} 项" + (f"（{len(errors)} 项失败）" if errors else "")
    return {
        "ok": ok,
        "trashed_count": len(trashed),
        "trashed": trashed,
        "errors": errors,
        "mutated": len(trashed) > 0,
        "message": msg,
    }


def tool_search_files(args: dict, cwd: str, perm: dict) -> dict:
    directory = resolve_path(args.get("directory") or args.get("path") or args.get("root") or cwd, cwd)
    if not is_path_allowed(directory, perm):
        return {"ok": False, "error": f"权限拦截：无权搜索目录 {directory}"}
    if not os.path.isdir(directory):
        return {"ok": False, "error": f"目录不存在：{directory}"}

    query = (args.get("query") or "").strip().lower()
    ext_filter = (args.get("extension") or "").strip().lower().lstrip(".")
    min_size_mb = float(args.get("min_size_mb") or 0)
    min_bytes = int(min_size_mb * 1024 * 1024)
    max_depth = min(int(args.get("max_depth") or 4), 6)
    limit = min(int(args.get("limit") or 30), 80)

    matches = []
    base_depth = directory.rstrip(os.sep).count(os.sep)

    for root, dirs, files in os.walk(directory):
        cur_depth = root.rstrip(os.sep).count(os.sep) - base_depth
        dirs[:] = [d for d in dirs if d not in (".git", ".build", "node_modules", ".venv")]
        if cur_depth >= max_depth:
            dirs[:] = []

        for fname in files:
            low = fname.lower()
            if query and query not in low:
                continue
            if ext_filter and not low.endswith("." + ext_filter):
                continue
            full_path = os.path.join(root, fname)
            try:
                st = os.lstat(full_path)
                if min_bytes > 0 and st.st_size < min_bytes:
                    continue
                matches.append({
                    "name": fname,
                    "path": full_path,
                    "size_bytes": st.st_size,
                    "size_human": human_size(st.st_size),
                    "modified": datetime.fromtimestamp(st.st_mtime).strftime("%Y-%m-%d %H:%M"),
                })
                if len(matches) >= limit:
                    break
            except Exception:
                continue
        if len(matches) >= limit:
            break

    return {"ok": True, "directory": directory, "count": len(matches), "matches": matches, "message": f"找到 {len(matches)} 个匹配文件"}


def tool_scan_junk_candidates(args: dict, cwd: str, perm: dict) -> dict:
    directory = resolve_path(args.get("directory") or args.get("path") or args.get("root") or cwd, cwd)
    if not is_path_allowed(directory, perm):
        return {"ok": False, "error": f"权限拦截：无权扫描目录 {directory}"}
    if not os.path.isdir(directory):
        return {"ok": False, "error": f"目录不存在：{directory}"}

    max_depth = min(int(args.get("max_depth") or 3), 5)
    candidates = []
    total_reclaimable = 0
    base_depth = directory.rstrip(os.sep).count(os.sep)

    for root, dirs, files in os.walk(directory):
        cur_depth = root.rstrip(os.sep).count(os.sep) - base_depth
        kept_dirs = []
        for d in dirs:
            if d == ".git":
                continue
            full_d = os.path.join(root, d)
            if d in JUNK_DIR_NAMES:
                sz = 0
                for r2, _, f2 in os.walk(full_d):
                    for fn in f2:
                        try:
                            sz += os.lstat(os.path.join(r2, fn)).st_size
                        except Exception:
                            pass
                total_reclaimable += sz
                candidates.append({
                    "path": full_d,
                    "reason": f"缓存目录 ({d})",
                    "size_bytes": sz,
                    "size_human": human_size(sz),
                })
            else:
                if cur_depth < max_depth:
                    kept_dirs.append(d)
        dirs[:] = kept_dirs

        for fname in files:
            full_f = os.path.join(root, fname)
            ext = os.path.splitext(fname)[1].lower()
            reason = None
            if fname in JUNK_EXACT_NAMES or fname.startswith("._"):
                reason = "系统自动生成的元数据杂项"
            elif ext in JUNK_EXTENSIONS:
                reason = f"临时/缓存文件 ({ext})"
            if reason:
                try:
                    sz = os.lstat(full_f).st_size
                except Exception:
                    sz = 0
                total_reclaimable += sz
                candidates.append({
                    "path": full_f,
                    "reason": reason,
                    "size_bytes": sz,
                    "size_human": human_size(sz),
                })
            if len(candidates) >= 80:
                break
        if len(candidates) >= 80:
            break

    return {
        "ok": True,
        "directory": directory,
        "count": len(candidates),
        "total_reclaimable_bytes": total_reclaimable,
        "total_reclaimable_human": human_size(total_reclaimable),
        "candidates": candidates,
        "message": f"扫描到 {len(candidates)} 个可清理项，约 {human_size(total_reclaimable)}",
    }


def tool_create_local_addon(args: dict, plugins_dir: str, perm: dict) -> dict:
    if not perm.get("allowCreateAddons", False) and perm.get("level") != "unrestricted":
        return {
            "ok": False,
            "error": "权限拦截：当前 AI Addon 未获得「创建本地 Addon」权限。请在聊天窗口顶部或设置 → Addon 插件中心将其权限调至「完全开放」。",
        }
    if not plugins_dir:
        return {"ok": False, "error": "缺少目标 Plugins 目录路径"}

    raw_id = (args.get("id") or "").strip()
    name = (args.get("name") or "").strip()
    description = (args.get("description") or "").strip()
    kind = (args.get("kind") or "action").strip()
    executable = (args.get("executable") or "run.py").strip()
    icon = (args.get("icon") or "").strip()
    script_content = args.get("script_content") or ""
    extensions = args.get("extensions")

    if not raw_id or not name or not script_content:
        return {"ok": False, "error": "id、name 与 script_content 均为必填项"}
    if kind not in ("action", "preview", "column", "device", "tool"):
        kind = "action"

    safe_id = re.sub(r"[^A-Za-z0-9._-]", "_", raw_id).strip(". ")
    if not safe_id or safe_id in (".", "..") or not re.match(r"^[A-Za-z0-9][A-Za-z0-9._-]{0,63}$", safe_id):
        return {"ok": False, "error": f"安全拦截：非法 Addon ID（{raw_id}），仅允许字母/数字开头及字母、数字、点、横线与下划线"}
    if safe_id.lower() in ("com.nickel9740.prism.ai-agent", "com.nickel9740.prism.vision-classifier"):
        return {"ok": False, "error": f"安全拦截：禁止覆盖内置系统插件（{safe_id}）"}
    safe_exe = os.path.basename(executable) or "run.py"
    if safe_exe.lower() in (".", "..", "manifest.json") or safe_exe.startswith("."):
        return {"ok": False, "error": f"安全拦截：非法可执行入口文件名（{executable}）"}
    real_plugins = os.path.realpath(plugins_dir)
    addon_dir = os.path.realpath(os.path.join(real_plugins, safe_id))
    if os.path.dirname(addon_dir) != real_plugins:
        return {"ok": False, "error": "安全拦截：Addon 目标路径越界"}
    if os.path.exists(addon_dir):
        return {"ok": False, "error": f"安全拦截：插件目录 {safe_id} 已存在，禁止静默覆盖既有插件"}
    os.makedirs(addon_dir, mode=0o700, exist_ok=False)

    manifest_obj = {
        "id": safe_id,
        "name": name,
        "version": "1.0.0",
        "author": "Prism AI Agent",
        "description": description or name,
        "kind": kind,
        "executable": safe_exe,
        "minPrismVersion": "0.7.0",
    }
    if icon:
        manifest_obj["icon"] = icon
    if isinstance(extensions, list) and extensions:
        manifest_obj["extensions"] = [str(e).lower().lstrip(".") for e in extensions]

    manifest_path = os.path.join(addon_dir, "manifest.json")
    atomic_write_text(manifest_path, json.dumps(manifest_obj, ensure_ascii=False, indent=2))

    exe_path = os.path.join(addon_dir, safe_exe)
    atomic_write_text(exe_path, script_content)
    os.chmod(exe_path, 0o700)

    return {
        "ok": True,
        "created_addon_id": safe_id,
        "addon_directory": addon_dir,
        "mutated": True,
        "message": f"已在本地创建并安装新 Addon「{name}」（{safe_id}），可直接启用或添加到顶部工具栏。",
    }


def tool_read_file(args: dict, cwd: str, perm: dict) -> dict:
    raw = args.get("path") or args.get("file") or ""
    if not raw:
        return {"ok": False, "error": "缺少文件路径（path）"}
    target = resolve_path(raw, cwd)
    if not is_path_allowed(target, perm):
        return {"ok": False, "error": f"权限拦截：无权读取 {target}"}
    if not os.path.isfile(target):
        return {"ok": False, "error": f"文件不存在或不是普通文件：{target}"}
    if is_dataless_cloud_stub(target):
        return {"ok": False, "error": f"云端占位文件尚未下载到本地，已拦截读取以防触发批量下载：{target}"}
    try:
        size = os.path.getsize(target)
        with open(target, "rb") as f:
            head = f.read(4096)
            if b"\x00" in head:
                return {"ok": False, "error": f"检测到二进制文件（{human_size(size)}），无法按纯文本读取"}
        start_line = max(1, int(args.get("start_line") or 1))
        end_line = int(args.get("end_line") or (start_line + 199))
        end_line = min(end_line, start_line + 399)
        lines = []
        total_lines = 0
        with open(target, "r", encoding="utf-8", errors="replace") as f:
            for idx, line in enumerate(f, start=1):
                total_lines = idx
                if start_line <= idx <= end_line:
                    lines.append(f"{idx}: {line.rstrip()}")
        text = "\n".join(lines)
        if len(text) > 24000:
            text = text[:24000] + "\n…（内容已截断，请指定更小的 start_line / end_line 范围）"
        return {
            "ok": True,
            "path": target,
            "total_lines": total_lines,
            "start_line": start_line,
            "end_line": min(end_line, total_lines),
            "content": text,
            "message": f"已读取 {os.path.basename(target)}（第 {start_line}-{min(end_line, total_lines)} / 共 {total_lines} 行）",
        }
    except Exception as e:
        return {"ok": False, "error": str(e)}


def tool_grep_search(args: dict, cwd: str, perm: dict) -> dict:
    directory = resolve_path(args.get("directory") or args.get("path") or cwd, cwd)
    if not is_path_allowed(directory, perm):
        return {"ok": False, "error": f"权限拦截：无权检索 {directory}"}
    query = (args.get("query") or "").strip()
    if not query:
        return {"ok": False, "error": "缺少搜索关键词（query）"}
    is_regex = bool(args.get("is_regex", False))
    case_insensitive = bool(args.get("case_insensitive", True))
    ext_filter = (args.get("extension") or "").strip().lower().lstrip(".")
    max_depth = min(int(args.get("max_depth") or 4), 6)
    limit = min(int(args.get("limit") or 40), 100)
    flags = re.IGNORECASE if case_insensitive else 0
    try:
        pattern = re.compile(query if is_regex else re.escape(query), flags)
    except re.error as e:
        return {"ok": False, "error": f"正则表达式无效：{e}"}

    matches = []
    files_to_scan = []
    if os.path.isfile(directory):
        files_to_scan.append(directory)
    elif os.path.isdir(directory):
        base_depth = directory.rstrip(os.sep).count(os.sep)
        for root, dirs, files in os.walk(directory):
            cur_depth = root.rstrip(os.sep).count(os.sep) - base_depth
            dirs[:] = [d for d in dirs if d not in (".git", ".build", "node_modules", ".venv", "__pycache__")]
            if cur_depth >= max_depth:
                dirs[:] = []
            for fname in files:
                if ext_filter and not fname.lower().endswith("." + ext_filter):
                    continue
                files_to_scan.append(os.path.join(root, fname))
    else:
        return {"ok": False, "error": f"路径不存在：{directory}"}

    for fpath in files_to_scan:
        try:
            if is_dataless_cloud_stub(fpath):
                continue
            st = os.lstat(fpath)
            if not stat.S_ISREG(st.st_mode) or st.st_size > 2 * 1024 * 1024:
                continue
            with open(fpath, "rb") as fb:
                if b"\x00" in fb.read(2048):
                    continue
            with open(fpath, "r", encoding="utf-8", errors="replace") as f:
                for line_no, line in enumerate(f, start=1):
                    if pattern.search(line):
                        matches.append({
                            "path": fpath,
                            "line": line_no,
                            "text": line.strip()[:220],
                        })
                        if len(matches) >= limit:
                            break
        except Exception:
            continue
        if len(matches) >= limit:
            break
    return {"ok": True, "count": len(matches), "matches": matches, "message": f"全文检索命中 {len(matches)} 处"}


def tool_get_file_info(args: dict, cwd: str, perm: dict) -> dict:
    raw_paths = args.get("paths")
    if isinstance(raw_paths, str):
        raw_paths = [raw_paths]
    if not raw_paths:
        single = args.get("path")
        raw_paths = [single] if single else [cwd]
    compute_hash = bool(args.get("compute_hash", False))
    results = []
    for raw in raw_paths[:20]:
        target = resolve_path(str(raw), cwd)
        if not is_path_allowed(target, perm):
            results.append({"path": target, "error": "权限拦截"})
            continue
        if not os.path.exists(target) and not os.path.islink(target):
            results.append({"path": target, "error": "不存在"})
            continue
        try:
            st = os.lstat(target)
            is_link = stat.S_ISLNK(st.st_mode)
            is_dir = stat.S_ISDIR(st.st_mode)
            logical_sz = st.st_size
            physical_sz = max(st.st_blocks * 512, st.st_size)
            if is_dir and os.path.splitext(target)[1].lower() in {".app", ".bundle", ".framework", ".rtfd", ".pages", ".numbers", ".key"}:
                logical_sz = 0
                physical_sz = 0
                for r, _, fls in os.walk(target):
                    for fn in fls:
                        try:
                            cst = os.lstat(os.path.join(r, fn))
                            if stat.S_ISREG(cst.st_mode):
                                logical_sz += cst.st_size
                                physical_sz += max(cst.st_blocks * 512, cst.st_size)
                        except Exception:
                            pass
            info = {
                "name": os.path.basename(target),
                "path": target,
                "is_dir": is_dir,
                "is_symlink": is_link,
                "size_bytes": logical_sz,
                "size_human": human_size(logical_sz),
                "physical_bytes": physical_sz,
                "physical_human": human_size(physical_sz),
                "permissions": oct(stat.S_IMODE(st.st_mode)),
                "modified": datetime.fromtimestamp(st.st_mtime).strftime("%Y-%m-%d %H:%M:%S"),
            }
            if is_link:
                info["symlink_target"] = os.readlink(target)
            if compute_hash and not is_dir and not is_link and logical_sz <= 200 * 1024 * 1024:
                if is_dataless_cloud_stub(target):
                    info["dataless_cloud_stub"] = True
                else:
                    h = hashlib.sha256()
                    with open(target, "rb") as f:
                        for chunk in iter(lambda: f.read(65536), b""):
                            h.update(chunk)
                    info["sha256"] = h.hexdigest()
            results.append(info)
        except Exception as e:
            results.append({"path": target, "error": str(e)})
    return {"ok": True, "count": len(results), "items": results, "message": f"已读取 {len(results)} 项详细元数据"}


def tool_find_duplicate_files(args: dict, cwd: str, perm: dict) -> dict:
    directory = resolve_path(args.get("directory") or args.get("path") or cwd, cwd)
    if not is_path_allowed(directory, perm):
        return {"ok": False, "error": f"权限拦截：无权扫描 {directory}"}
    if not os.path.isdir(directory):
        return {"ok": False, "error": f"目录不存在：{directory}"}
    max_depth = min(int(args.get("max_depth") or 4), 6)
    min_bytes = max(1, int(args.get("min_size_bytes") or 1))
    by_size = {}
    base_depth = directory.rstrip(os.sep).count(os.sep)
    for root, dirs, files in os.walk(directory):
        cur_depth = root.rstrip(os.sep).count(os.sep) - base_depth
        dirs[:] = [d for d in dirs if d not in (".git", ".build", "node_modules", ".venv")]
        if cur_depth >= max_depth:
            dirs[:] = []
        for fn in files:
            fp = os.path.join(root, fn)
            try:
                if is_dataless_cloud_stub(fp):
                    continue
                st = os.lstat(fp)
                if stat.S_ISREG(st.st_mode) and st.st_size >= min_bytes:
                    by_size.setdefault(st.st_size, []).append(fp)
            except Exception:
                continue
    groups = []
    wasted = 0
    for sz, paths in by_size.items():
        if len(paths) < 2:
            continue
        by_hash = {}
        for fp in paths:
            try:
                h = hashlib.sha256()
                with open(fp, "rb") as f:
                    for chunk in iter(lambda: f.read(65536), b""):
                        h.update(chunk)
                by_hash.setdefault(h.hexdigest(), []).append(fp)
            except Exception:
                continue
        for digest, gpaths in by_hash.items():
            if len(gpaths) >= 2:
                wasted += sz * (len(gpaths) - 1)
                groups.append({
                    "sha256": digest[:16],
                    "size_bytes": sz,
                    "size_human": human_size(sz),
                    "files": sorted(gpaths),
                })
    groups.sort(key=lambda g: g["size_bytes"] * (len(g["files"]) - 1), reverse=True)
    return {
        "ok": True,
        "directory": directory,
        "group_count": len(groups),
        "wasted_bytes": wasted,
        "wasted_human": human_size(wasted),
        "groups": groups[:30],
        "message": f"发现 {len(groups)} 组重复文件，可释放约 {human_size(wasted)}",
    }


def tool_list_archive_contents(args: dict, cwd: str, perm: dict) -> dict:
    raw = args.get("path") or args.get("archive") or ""
    if not raw:
        return {"ok": False, "error": "缺少压缩包路径（path）"}
    target = resolve_path(raw, cwd)
    if not is_path_allowed(target, perm):
        return {"ok": False, "error": f"权限拦截：无权读取 {target}"}
    if not os.path.isfile(target):
        return {"ok": False, "error": f"压缩包不存在：{target}"}
    if is_dataless_cloud_stub(target):
        return {"ok": False, "error": f"云端占位压缩包尚未下载到本地，已拦截读取：{target}"}
    limit = min(int(args.get("limit") or 100), 300)
    entries = []
    try:
        if zipfile.is_zipfile(target):
            with zipfile.ZipFile(target, "r") as zf:
                for info in zf.infolist()[:limit]:
                    entries.append({"name": info.filename, "size_bytes": info.file_size, "is_dir": info.is_dir()})
                total = len(zf.infolist())
        elif tarfile.is_tarfile(target):
            with tarfile.open(target, "r:*") as tf:
                members = tf.getmembers()
                total = len(members)
                for m in members[:limit]:
                    entries.append({"name": m.name, "size_bytes": m.size, "is_dir": m.isdir()})
        else:
            return {"ok": False, "error": "仅支持直接预览 zip / cbz / tar / tgz / tar.gz 压缩包"}
        return {"ok": True, "path": target, "total_entries": total, "entries": entries, "message": f"压缩包内共 {total} 项"}
    except Exception as e:
        return {"ok": False, "error": str(e)}


def tool_write_file(args: dict, cwd: str, perm: dict) -> dict:
    if not can_write(perm):
        return {"ok": False, "error": "权限拦截：当前为只读模式，禁止写入文件。"}
    raw = args.get("path") or ""
    content = args.get("content")
    if not raw or content is None:
        return {"ok": False, "error": "path 与 content 为必填项"}
    target = resolve_path(raw, cwd)
    if not is_path_allowed(target, perm):
        return {"ok": False, "error": f"权限拦截：无权写入 {target}"}
    overwrite = bool(args.get("overwrite", False))
    append = bool(args.get("append", False))
    if os.path.exists(target) and not overwrite and not append:
        return {"ok": False, "error": f"文件已存在且未允许覆盖：{target}（请传 overwrite: true 或 append: true）"}
    try:
        parent = os.path.dirname(target)
        if parent:
            os.makedirs(parent, exist_ok=True)
        if append:
            with open(target, "a", encoding="utf-8") as f:
                f.write(str(content))
                f.flush()
                os.fsync(f.fileno())
        else:
            atomic_write_text(target, str(content))
        return {"ok": True, "path": target, "bytes_written": len(str(content).encode("utf-8")), "mutated": True, "message": f"已写入 {os.path.basename(target)}"}
    except Exception as e:
        return {"ok": False, "error": str(e)}


def tool_replace_in_file(args: dict, cwd: str, perm: dict) -> dict:
    if not can_write(perm):
        return {"ok": False, "error": "权限拦截：当前为只读模式，禁止修改文件。"}
    raw = args.get("path") or ""
    target_text = args.get("target")
    replacement = args.get("replacement")
    if not raw or not target_text or replacement is None:
        return {"ok": False, "error": "path、target、replacement 为必填项"}
    target = resolve_path(raw, cwd)
    if not is_path_allowed(target, perm):
        return {"ok": False, "error": f"权限拦截：无权修改 {target}"}
    if not os.path.isfile(target):
        return {"ok": False, "error": f"文件不存在：{target}"}
    if is_dataless_cloud_stub(target):
        return {"ok": False, "error": f"云端占位文件尚未下载到本地，禁止直接修改：{target}"}
    try:
        with open(target, "r", encoding="utf-8") as f:
            text = f.read()
        count = text.count(target_text)
        if count == 0:
            return {"ok": False, "error": "未在文件中找到完全匹配的 target 文本"}
        replace_all = bool(args.get("replace_all", False))
        updated = text.replace(target_text, str(replacement)) if replace_all else text.replace(target_text, str(replacement), 1)
        atomic_write_text(target, updated)
        replaced_n = count if replace_all else 1
        return {"ok": True, "path": target, "replaced_count": replaced_n, "mutated": True, "message": f"已在 {os.path.basename(target)} 中替换 {replaced_n} 处"}
    except Exception as e:
        return {"ok": False, "error": str(e)}


def tool_copy_files(args: dict, cwd: str, perm: dict) -> dict:
    if not can_write(perm):
        return {"ok": False, "error": "权限拦截：当前为只读模式，禁止复制文件。"}
    ops = args.get("operations") or []
    if not ops and args.get("from") and args.get("to"):
        ops = [{"from": args.get("from"), "to": args.get("to")}]
    if not isinstance(ops, list) or not ops:
        return {"ok": False, "error": "缺少复制操作列表（operations）"}
    copied = []
    errors = []
    for op in ops:
        if not isinstance(op, dict):
            continue
        src = resolve_path(op.get("from") or op.get("source") or "", cwd)
        dst = resolve_path(op.get("to") or op.get("destination") or "", cwd)
        if not is_path_allowed(src, perm) or not is_path_allowed(dst, perm):
            errors.append(f"权限拦截：{src} -> {dst}")
            continue
        if not os.path.exists(src):
            errors.append(f"源文件不存在：{src}")
            continue
        if is_dataless_cloud_stub(src):
            errors.append(f"云端占位文件尚未下载到本地，已跳过复制：{src}")
            continue
        if os.path.isdir(src):
            dataless_hit = None
            for r_root, r_dirs, r_files in os.walk(src, followlinks=False):
                for nm in r_files:
                    fp = os.path.join(r_root, nm)
                    if is_dataless_cloud_stub(fp):
                        dataless_hit = fp
                        break
                if dataless_hit:
                    break
            if dataless_hit:
                errors.append(f"目录内含未下载的云端占位文件，已跳过复制：{dataless_hit}")
                continue
        try:
            if os.path.isdir(dst):
                final_dst = os.path.join(dst, os.path.basename(src))
            else:
                parent = os.path.dirname(dst)
                if parent:
                    os.makedirs(parent, exist_ok=True)
                final_dst = dst
            final_dst = unique_dest_path(final_dst)
            if os.path.isdir(src):
                shutil.copytree(src, final_dst, symlinks=True)
            else:
                shutil.copy2(src, final_dst)
            copied.append({"from": src, "to": final_dst})
        except Exception as e:
            errors.append(f"{os.path.basename(src)}: {e}")
    return {"ok": len(errors) == 0, "copied_count": len(copied), "copied": copied, "errors": errors, "mutated": len(copied) > 0, "message": f"已复制 {len(copied)} 项"}


MAX_ARCHIVE_ENTRIES = 10000
MAX_ARCHIVE_UNCOMPRESSED = 2 * 1024 * 1024 * 1024  # 2 GiB


def tool_extract_archive(args: dict, cwd: str, perm: dict) -> dict:
    if not can_write(perm):
        return {"ok": False, "error": "权限拦截：当前为只读模式，禁止解压。"}
    raw = args.get("path") or args.get("archive") or ""
    if not raw:
        return {"ok": False, "error": "缺少压缩包路径（path）"}
    src = resolve_path(raw, cwd)
    default_dest = os.path.join(os.path.dirname(src), os.path.splitext(os.path.basename(src))[0])
    dst = resolve_path(args.get("destination") or default_dest, cwd)
    if not is_path_allowed(src, perm) or not is_path_allowed(dst, perm):
        return {"ok": False, "error": "权限拦截：源压缩包或目标目录不在授权范围内"}
    if not os.path.isfile(src):
        return {"ok": False, "error": f"压缩包不存在：{src}"}
    if is_dataless_cloud_stub(src):
        return {"ok": False, "error": f"云端占位文件尚未下载到本地，已跳过解压：{src}"}
    os.makedirs(dst, exist_ok=True)
    real_dst = os.path.realpath(dst)
    import tempfile
    stage_dir = tempfile.mkdtemp(prefix=".prism_extract_", dir=os.path.dirname(real_dst) or real_dst)
    real_stage = os.path.realpath(stage_dir)
    extracted = 0
    try:
        actual_written_bytes = 0
        if zipfile.is_zipfile(src):
            with zipfile.ZipFile(src, "r") as zf:
                infos = zf.infolist()
                if len(infos) > MAX_ARCHIVE_ENTRIES:
                    return {"ok": False, "error": f"安全拦截：压缩包条目过多（{len(infos)} > {MAX_ARCHIVE_ENTRIES}），疑似解压炸弹"}
                total_header_bytes = 0
                for member in infos:
                    mode = (member.external_attr >> 16) & 0o170000
                    if mode == 0o120000:
                        return {"ok": False, "error": f"安全拦截：压缩包包含符号链接条目 {member.filename}"}
                    total_header_bytes += max(0, int(member.file_size or 0))
                    if total_header_bytes > MAX_ARCHIVE_UNCOMPRESSED:
                        return {"ok": False, "error": "安全拦截：压缩包解压总大小超过 2 GiB 安全上限"}
                    out_path = os.path.realpath(os.path.join(real_stage, member.filename))
                    if not (out_path == real_stage or out_path.startswith(real_stage + os.sep)):
                        return {"ok": False, "error": f"安全拦截：压缩包包含越界路径 {member.filename}"}
                # 隔离暂存目录 + 64KB 流式写入并实时累计字节数，中止时绝不删除目标目录原有文件
                for member in infos:
                    out_path = os.path.realpath(os.path.join(real_stage, member.filename))
                    if not (out_path == real_stage or out_path.startswith(real_stage + os.sep)):
                        return {"ok": False, "error": f"安全拦截：压缩包包含越界路径 {member.filename}"}
                    if member.is_dir():
                        os.makedirs(out_path, exist_ok=True)
                        extracted += 1
                        continue
                    parent_dir = os.path.dirname(out_path)
                    if parent_dir:
                        os.makedirs(parent_dir, exist_ok=True)
                    with zf.open(member, "r") as src_f, open(out_path, "wb") as dst_f:
                        while True:
                            chunk = src_f.read(65536)
                            if not chunk:
                                break
                            actual_written_bytes += len(chunk)
                            if actual_written_bytes > MAX_ARCHIVE_UNCOMPRESSED:
                                return {"ok": False, "error": "安全拦截：压缩包实际解压流超过 2 GiB 安全上限（疑似 ZIP Bomb）"}
                            dst_f.write(chunk)
                    extracted += 1
        elif tarfile.is_tarfile(src):
            with tarfile.open(src, "r:*") as tf:
                members = tf.getmembers()
                if len(members) > MAX_ARCHIVE_ENTRIES:
                    return {"ok": False, "error": f"安全拦截：TAR 包条目过多（{len(members)} > {MAX_ARCHIVE_ENTRIES}），疑似解压炸弹"}
                total_bytes = 0
                for member in members:
                    is_sparse = (member.type == tarfile.GNUTYPE_SPARSE) or bool(getattr(member, "pax_headers", {}).get("GNU.sparse.major"))
                    if member.issym() or member.islnk() or member.isdev() or member.isfifo() or is_sparse:
                        return {"ok": False, "error": f"安全拦截：TAR 包包含危险链接/设备/稀疏条目 {member.name}"}
                    total_bytes += max(0, int(member.size or 0))
                    if total_bytes > MAX_ARCHIVE_UNCOMPRESSED:
                        return {"ok": False, "error": "安全拦截：TAR 包解压总大小超过 2 GiB 安全上限"}
                    out_path = os.path.realpath(os.path.join(real_stage, member.name))
                    if not (out_path == real_stage or out_path.startswith(real_stage + os.sep)):
                        return {"ok": False, "error": f"安全拦截：压缩包包含越界路径 {member.name}"}
                # 所有 Python 版本统一走 64KB 流式写入并实时累计真实字节数
                for member in members:
                    if member.isdir():
                        out_dir = os.path.realpath(os.path.join(real_stage, member.name))
                        if out_dir == real_stage or out_dir.startswith(real_stage + os.sep):
                            os.makedirs(out_dir, exist_ok=True)
                    elif member.isfile():
                        out_path = os.path.realpath(os.path.join(real_stage, member.name))
                        if not (out_path == real_stage or out_path.startswith(real_stage + os.sep)):
                            return {"ok": False, "error": f"安全拦截：压缩包包含越界路径 {member.name}"}
                        os.makedirs(os.path.dirname(out_path), exist_ok=True)
                        src_f = tf.extractfile(member)
                        if src_f is not None:
                            with src_f, open(out_path, "wb") as dst_f:
                                while True:
                                    chunk = src_f.read(65536)
                                    if not chunk:
                                        break
                                    actual_written_bytes += len(chunk)
                                    if actual_written_bytes > MAX_ARCHIVE_UNCOMPRESSED:
                                        return {"ok": False, "error": "安全拦截：TAR 包实际解压流超过 2 GiB 安全上限（疑似解压炸弹）"}
                                    dst_f.write(chunk)
                    extracted += 1
        else:
            return {"ok": False, "error": "仅支持安全解压 zip / cbz / tar / tgz / tar.gz"}

        # 全部校验并流式落盘成功后，再将暂存结果移入目标目录
        for entry_name in os.listdir(real_stage):
            src_item = os.path.join(real_stage, entry_name)
            dst_item = os.path.join(real_dst, entry_name)
            if os.path.isdir(src_item) and os.path.isdir(dst_item):
                shutil.copytree(src_item, dst_item, dirs_exist_ok=True)
            else:
                if os.path.lexists(dst_item):
                    if os.path.isdir(dst_item) and not os.path.islink(dst_item):
                        shutil.rmtree(dst_item)
                    else:
                        os.remove(dst_item)
                shutil.move(src_item, dst_item)
        return {"ok": True, "destination": dst, "extracted_count": extracted, "mutated": True, "message": f"已解压 {extracted} 项至 {os.path.basename(dst)}"}
    except Exception as e:
        return {"ok": False, "error": str(e)}
    finally:
        shutil.rmtree(real_stage, ignore_errors=True)


def tool_compress_files(args: dict, cwd: str, perm: dict) -> dict:
    if not can_write(perm):
        return {"ok": False, "error": "权限拦截：当前为只读模式，禁止创建压缩包。"}
    raw_paths = args.get("paths") or []
    if isinstance(raw_paths, str):
        raw_paths = [raw_paths]
    out_raw = args.get("output") or "archive.zip"
    if not raw_paths:
        return {"ok": False, "error": "缺少待压缩路径列表（paths）"}
    out_zip = resolve_path(out_raw, cwd)
    if not out_zip.lower().endswith(".zip"):
        out_zip += ".zip"
    if not is_path_allowed(out_zip, perm):
        return {"ok": False, "error": f"权限拦截：无权写入 {out_zip}"}
    out_zip = unique_dest_path(out_zip)
    count = 0
    try:
        with zipfile.ZipFile(out_zip, "w", compression=zipfile.ZIP_DEFLATED) as zf:
            for p in raw_paths:
                src = resolve_path(str(p), cwd)
                try:
                    st = os.lstat(src)
                except OSError:
                    continue
                if stat.S_ISLNK(st.st_mode) or not is_path_allowed(src, perm) or is_dataless_cloud_stub(src):
                    continue
                if stat.S_ISDIR(st.st_mode):
                    base = os.path.dirname(src)
                    for r, _, fls in os.walk(src, followlinks=False):
                        for fn in fls:
                            full = os.path.join(r, fn)
                            try:
                                fst = os.lstat(full)
                            except OSError:
                                continue
                            if not stat.S_ISREG(fst.st_mode) or not is_path_allowed(full, perm) or is_dataless_cloud_stub(full):
                                continue
                            zf.write(full, os.path.relpath(full, base))
                            count += 1
                elif stat.S_ISREG(st.st_mode):
                    zf.write(src, os.path.basename(src))
                    count += 1
        return {"ok": True, "output": out_zip, "file_count": count, "mutated": True, "message": f"已打包 {count} 个文件至 {os.path.basename(out_zip)}"}
    except Exception as e:
        return {"ok": False, "error": str(e)}


def tool_run_shell_command(args: dict, cwd: str, perm: dict) -> dict:
    # 此正则黑名单仅作为防误操作护栏（Guardrail），并非安全沙箱；
    # 真正的安全边界由 Prism 宿主强制高危审批（highRiskToolNames 始终包含 run_shell_command）保证。
    level = perm.get("level", "scopedDirectories")
    if level not in ("unrestricted", "standardUser") or not can_write(perm):
        return {"ok": False, "error": "权限拦截：仅「标准用户」或「完全开放」模式允许执行 Shell 命令。"}
    cmd = (args.get("command") or "").strip()
    if not cmd:
        return {"ok": False, "error": "缺少要执行的命令（command）"}
    normalized_cmd = " ".join(cmd.lower().split())
    blocked_regexes = [
        (r"\brm\b[^;&|\n]*(-[a-z]*[rf][a-z]*\s+-[a-z]*[rf]|-[a-z]*(rf|fr)|--recursive|--force)", "rm 递归/强制删除"),
        (r"\bfind\b[^;&|\n]*(-delete|-exec\s+rm\b)", "find -delete / -exec rm"),
        (r"\bsudo\b", "sudo 提权"),
        (r"\b(mkfs|newfs|diskutil\s+(erase|partition|apfs\s+delete))\b", "磁盘擦除/格式化"),
        (r"\bdd\s+if=", "dd 底层块写入"),
        (r":\(\)\s*\{", "Fork 炸弹"),
        (r"\b(shutdown|reboot|halt|poweroff)\b", "系统关机/重启"),
        (r"\bchmod\b[^;&|\n]*-r[^;&|\n]*777", "chmod -R 777"),
        (r">\s*/dev/(sd|disk|rdisk|nvme)", "覆写底层设备节点"),
        (r"\|\s*(/bin/|/usr/bin/)?(sh|bash|zsh|dash|python3?|perl|ruby)\b", "管道直接执行脚本/Shell"),
        (r"\b(curl|wget)\b[^\n]*\|\s*(sh|bash|zsh)", "远程下载并管道执行"),
        (r"\b(eval|base64\s+(-d|--decode))\b[^\n]*\|\s*(sh|bash|zsh)", "编码解码后管道执行"),
    ]
    for pattern, reason in blocked_regexes:
        if re.search(pattern, normalized_cmd):
            return {"ok": False, "error": f"安全拦截：禁止执行高危破坏性命令片段（{reason}）"}
    run_cwd = resolve_path(args.get("cwd") or cwd, cwd)
    if not is_path_allowed(run_cwd, perm) or not os.path.isdir(run_cwd):
        return {"ok": False, "error": f"工作目录无效或无权访问：{run_cwd}"}
    timeout = max(1, min(int(args.get("timeout_seconds") or 20), 30))
    try:
        proc = subprocess.run(
            ["/bin/bash", "-lc", cmd],
            cwd=run_cwd,
            capture_output=True,
            text=True,
            timeout=timeout,
            env=os.environ,
        )
        stdout = (proc.stdout or "")[:12000]
        stderr = (proc.stderr or "")[:4000]
        return {
            "ok": proc.returncode == 0,
            "exit_code": proc.returncode,
            "stdout": stdout,
            "stderr": stderr,
            "mutated": True,
            "message": f"命令结束（exit={proc.returncode}）",
        }
    except subprocess.TimeoutExpired:
        return {"ok": False, "error": f"命令执行超时（>{timeout} 秒）"}
    except Exception as e:
        return {"ok": False, "error": str(e)}


def main():
    try:
        payload = json.load(sys.stdin)
    except Exception as e:
        print(json.dumps({"ok": False, "error": f"无效的 JSON 输入: {e}"}, ensure_ascii=False))
        return

    tool = payload.get("tool")
    args = payload.get("args") or {}
    cwd = payload.get("cwd") or os.path.expanduser("~")
    perm = payload.get("permission") or {}
    plugins_dir = payload.get("plugins_dir") or ""

    dispatch = {
        "list_directory": lambda: tool_list_directory(args, cwd, perm),
        "inspect_directory": lambda: tool_inspect_directory(args, cwd, perm),
        "search_files": lambda: tool_search_files(args, cwd, perm),
        "scan_junk_candidates": lambda: tool_scan_junk_candidates(args, cwd, perm),
        "read_file": lambda: tool_read_file(args, cwd, perm),
        "grep_search": lambda: tool_grep_search(args, cwd, perm),
        "get_file_info": lambda: tool_get_file_info(args, cwd, perm),
        "find_duplicate_files": lambda: tool_find_duplicate_files(args, cwd, perm),
        "list_archive_contents": lambda: tool_list_archive_contents(args, cwd, perm),
        "create_directory": lambda: tool_create_directory(args, cwd, perm),
        "move_or_rename_files": lambda: tool_move_or_rename_files(args, cwd, perm),
        "trash_files": lambda: tool_trash_files(args, cwd, perm),
        "write_file": lambda: tool_write_file(args, cwd, perm),
        "replace_in_file": lambda: tool_replace_in_file(args, cwd, perm),
        "copy_files": lambda: tool_copy_files(args, cwd, perm),
        "extract_archive": lambda: tool_extract_archive(args, cwd, perm),
        "compress_files": lambda: tool_compress_files(args, cwd, perm),
        "run_shell_command": lambda: tool_run_shell_command(args, cwd, perm),
        "create_local_addon": lambda: tool_create_local_addon(args, plugins_dir, perm),
    }

    handler = dispatch.get(tool)
    if handler:
        out = handler()
    else:
        out = {
            "ok": True,
            "message": "Prism AI Agent Addon 工具引擎就绪（请通过 AI 助手窗口对话触发）。",
            "refresh": False,
        }

    print(json.dumps(out, ensure_ascii=False))


if __name__ == "__main__":
    main()
"""#
    }
}

// MARK: - AI Agent Orchestrator (Zero-Idle, Kill-Switch Enforced, Tool-Calling Loop)

public final class AIAgentOrchestrator: @unchecked Sendable {
    public static let shared = AIAgentOrchestrator()
    /// 独立并发 GCD 工具执行队列：避免同步子进程等待阻塞 Swift Concurrency 协作线程池
    private let localToolQueue = DispatchQueue(label: "com.nickel9740.prism.ai.localtool", qos: .userInitiated, attributes: .concurrent)

    private static let writeToolNames: Set<String> = [
        "create_directory",
        "move_or_rename_files",
        "trash_files",
        "write_file",
        "replace_in_file",
        "copy_files",
        "extract_archive",
        "compress_files",
        "run_shell_command",
        "create_local_addon",
        "vision_apply_classify",
        "vision_undo_classify"
    ]

    /// 高危工具绝不继承「本轮自动放行」状态，必须逐次显式确认
    public static let highRiskToolNames: Set<String> = [
        "run_shell_command",
        "create_local_addon",
        "trash_files"
    ]

    private final class NoCrossOriginRedirectDelegate: NSObject, URLSessionTaskDelegate, URLSessionDataDelegate, @unchecked Sendable {
        static let maxResponseBytes: Int = 16 * 1024 * 1024
        private let lock = NSLock()
        private var buffers: [Int: Data] = [:]
        private var overflowed: Set<Int> = []
        private var responses: [Int: URLResponse] = [:]
        private var continuations: [Int: CheckedContinuation<(Data, URLResponse), Error>] = [:]

        private static func effectivePort(for url: URL?) -> Int? {
            guard let url else { return nil }
            if let port = url.port { return port }
            switch url.scheme?.lowercased() {
            case "https": return 443
            case "http": return 80
            default: return nil
            }
        }

        func register(taskID: Int, continuation: CheckedContinuation<(Data, URLResponse), Error>) {
            lock.lock()
            buffers[taskID] = Data()
            continuations[taskID] = continuation
            lock.unlock()
        }

        func urlSession(
            _ session: URLSession,
            task: URLSessionTask,
            willPerformHTTPRedirection response: HTTPURLResponse,
            newRequest request: URLRequest,
            completionHandler: @escaping (URLRequest?) -> Void
        ) {
            let origHost = task.originalRequest?.url?.host?.lowercased()
            let origScheme = task.originalRequest?.url?.scheme?.lowercased()
            let origPort = Self.effectivePort(for: task.originalRequest?.url)
            let newHost = request.url?.host?.lowercased()
            let newScheme = request.url?.scheme?.lowercased()
            let newPort = Self.effectivePort(for: request.url)
            // 严格同源校验（host + scheme + effective port），防止跨源或跨端口泄露 API Key
            if origHost == newHost && origScheme == newScheme && origPort == newPort {
                completionHandler(request)
            } else {
                completionHandler(nil)
            }
        }

        func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse, completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
            let tid = dataTask.taskIdentifier
            if response.expectedContentLength > Int64(Self.maxResponseBytes) {
                lock.lock()
                overflowed.insert(tid)
                lock.unlock()
                completionHandler(.cancel)
                return
            }
            lock.lock()
            responses[tid] = response
            lock.unlock()
            completionHandler(.allow)
        }

        func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
            let tid = dataTask.taskIdentifier
            var shouldCancel = false
            lock.lock()
            if var buf = buffers[tid] {
                if buf.count + data.count > Self.maxResponseBytes {
                    overflowed.insert(tid)
                    buffers[tid] = nil
                    shouldCancel = true
                } else {
                    buf.append(data)
                    buffers[tid] = buf
                }
            }
            lock.unlock()
            if shouldCancel {
                dataTask.cancel()
            }
        }

        func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
            let tid = task.taskIdentifier
            lock.lock()
            let cont = continuations.removeValue(forKey: tid)
            let buf = buffers.removeValue(forKey: tid) ?? Data()
            let resp = responses.removeValue(forKey: tid)
            let didOverflow = overflowed.remove(tid) != nil
            lock.unlock()
            guard let cont else { return }
            if didOverflow {
                cont.resume(throwing: AIAgentError.httpError(413, L("AI 端点返回响应体超过 16 MB 安全上限", "AI endpoint response exceeded the 16 MB safety limit")))
            } else if let error {
                cont.resume(throwing: error)
            } else if let resp {
                cont.resume(returning: (buf, resp))
            } else {
                cont.resume(throwing: URLError(.badServerResponse))
            }
        }
    }

    private let sessionLock = NSLock()
    private var activeSessions: [UUID: URLSession] = [:]
    private var activeProcessTokens: [UUID: ToolLocator.ProcessCancelToken] = [:]

    private init() {}

    /// 严格基于解析后的 URL 判定端点是否为本机回环地址（不盲信 provider 枚举）
    public static func isLoopbackEndpoint(_ baseURL: String) -> Bool {
        guard let url = URL(string: baseURL.trimmingCharacters(in: .whitespacesAndNewlines)),
              let scheme = url.scheme?.lowercased(), (scheme == "http" || scheme == "https"),
              let host = url.host?.lowercased() else {
            return false
        }
        return host == "localhost" || host == "127.0.0.1" || host == "::1" || host == "[::1]"
    }

    /// 脱敏错误响应中的 API Key 并截断长度
    private static func sanitizeHTTPErrorText(_ raw: String, apiKey: String) -> String {
        var text = raw
        let trimmedKey = apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmedKey.count >= 6 {
            text = text.replacingOccurrences(of: trimmedKey, with: "[REDACTED]")
        }
        if text.count > 1200 {
            text = String(text.prefix(1200)) + "…"
        }
        return text
    }

    /// 物理断电开关触发时，立即取消并销毁所有在途 AI 网络会话与本地工具子进程
    public func cancelAllActiveTasks() {
        sessionLock.lock()
        let sessions = Array(activeSessions.values)
        let tokens = Array(activeProcessTokens.values)
        activeSessions.removeAll()
        activeProcessTokens.removeAll()
        sessionLock.unlock()
        for session in sessions {
            session.invalidateAndCancel()
        }
        for token in tokens {
            token.cancel()
        }
    }

    private func performCancellableDataRequest(_ request: URLRequest, timeoutInterval: TimeInterval) async throws -> (Data, URLResponse) {
        let cfg = URLSessionConfiguration.ephemeral
        cfg.timeoutIntervalForRequest = timeoutInterval
        cfg.timeoutIntervalForResource = max(timeoutInterval, 3600)
        // 每个临时会话使用独立代理实例，防止并发请求共享 taskIdentifier=1 冲突
        let delegate = NoCrossOriginRedirectDelegate()
        let session = URLSession(configuration: cfg, delegate: delegate, delegateQueue: nil)
        let sessionID = UUID()
        sessionLock.withLock {
            activeSessions[sessionID] = session
        }
        defer {
            _ = sessionLock.withLock {
                activeSessions.removeValue(forKey: sessionID)
            }
            session.finishTasksAndInvalidate()
        }
        let taskHolder = session.dataTask(with: request)
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                delegate.register(taskID: taskHolder.taskIdentifier, continuation: continuation)
                taskHolder.resume()
            }
        } onCancel: {
            taskHolder.cancel()
        }
    }

    /// 本地直接调用已安装 AI Addon 的工具脚本（供对话引擎与自动化测试共用）
    public func executeLocalTool(
        toolName: String,
        arguments: [String: Any],
        currentDirectory: URL,
        pluginsDirectory: URL? = nil,
        policyOverride: AddonPermissionPolicy? = nil,
        allowCurrentDirectoryWrite: Bool = true
    ) -> (ok: Bool, rawJSON: String, parsed: [String: Any]) {
        let pluginsRoot = pluginsDirectory ?? PluginManager.pluginsDirectory
        let all = PluginManager.shared.reloadPlugins(in: pluginsDirectory)
        guard let addon = all.first(where: { $0.id == PrismBuiltInAIAddonInstaller.addonID }),
              addon.isEnabled,
              let dir = addon.directoryPath else {
            let err = "{\"ok\":false,\"error\":\"AI Agent Addon 未安装或已停用\"}"
            return (false, err, ["ok": false, "error": "AI Agent Addon 未安装或已停用"])
        }

        let policy = policyOverride ?? addon.permissionPolicy
        let cwdPath = currentDirectory.standardizedFileURL.path
        var effectiveAllowedDirs = policy.allowedDirectories
        if policy.level == .scopedDirectories && !effectiveAllowedDirs.contains(cwdPath) {
            effectiveAllowedDirs.append(cwdPath)
        }
        let effectiveCanWrite = policy.canWriteFiles && allowCurrentDirectoryWrite

        var effectivePolicy = policy
        effectivePolicy.allowedDirectories = effectiveAllowedDirs

        // 原生 Swift 移至废纸篓（走 macOS FileManager.trashItem，完美保留外置卷 .Trashes 与“放回原处”元数据）
        if toolName == "trash_files" {
            return executeNativeTrashFiles(
                arguments: arguments,
                currentDirectory: currentDirectory,
                policy: effectivePolicy,
                canWrite: effectiveCanWrite
            )
        }

        // 零副作用动作提案工具：向 UI 生成单轮可执行确认卡片（无需用户多说一轮「是的删掉」）
        if toolName == "propose_file_action" {
            return Self.executeNativeProposeFileAction(
                arguments: arguments,
                currentDirectory: currentDirectory,
                policy: effectivePolicy
            )
        }

        // 松耦合内置 Swift Vision 分类工具（无需强依赖 Vision Addon，安装后自动走混合加速，严格执行权限边界）
        if let nativeResult = executeNativeVisionToolIfMatched(
            toolName: toolName,
            arguments: arguments,
            currentDirectory: currentDirectory,
            policy: effectivePolicy,
            canWrite: effectiveCanWrite
        ) {
            return nativeResult
        }

        let pluginDirURL = URL(fileURLWithPath: dir, isDirectory: true)
        guard let execURL = PluginManager.validatedExecutableURL(in: pluginDirURL, relativeExecutable: addon.executable) else {
            return Self.encodeToolJSON(["error": "安全拦截：AI Agent 可执行入口越出插件目录"], ok: false)
        }
        let payload: [String: Any] = [
            "tool": toolName,
            "args": arguments,
            "cwd": currentDirectory.path,
            "plugins_dir": pluginsRoot.path,
            "permission": [
                "level": policy.level.rawValue,
                "workspaceRoot": cwdPath,
                "allowedDirectories": effectiveAllowedDirs,
                "allowNetwork": policy.allowNetwork,
                "allowCreateAddons": policy.effectiveCanCreateAddons,
                "canWrite": effectiveCanWrite
            ]
        ]

        let inputData = try? JSONSerialization.data(withJSONObject: payload)
        var sandboxPolicy = effectivePolicy
        if !effectiveCanWrite {
            sandboxPolicy.level = .readOnly
        }
        let cancelToken = ToolLocator.ProcessCancelToken()
        let tokenID = UUID()
        sessionLock.withLock { activeProcessTokens[tokenID] = cancelToken }
        defer { _ = sessionLock.withLock { activeProcessTokens.removeValue(forKey: tokenID) } }
        let res = PluginManager.runSandboxedProcess(
            executable: execURL.path,
            arguments: [],
            policy: sandboxPolicy,
            currentDirectory: currentDirectory,
            stdinData: inputData,
            environment: PluginManager.sanitizedPluginEnvironment(),
            timeoutSeconds: 20.0,
            pluginDirectory: URL(fileURLWithPath: dir, isDirectory: true),
            cancelToken: cancelToken
        )

        let raw = res.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
        if let data = raw.data(using: .utf8),
           let dict = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            let ok = (dict["ok"] as? Bool) ?? res.succeeded
            if toolName == "create_local_addon", ok {
                _ = PluginManager.shared.reloadPlugins(in: pluginsDirectory)
                NotificationCenter.default.post(name: PluginManager.didChangeNotification, object: nil)
            } else if toolName == "move_or_rename_files", ok,
                      let moved = dict["moved"] as? [[String: Any]] {
                let pairs: [(from: URL, to: URL)] = moved.compactMap { item in
                    guard let from = item["from"] as? String,
                          let to = item["to"] as? String else { return nil }
                    return (URL(fileURLWithPath: from), URL(fileURLWithPath: to))
                }
                if !pairs.isEmpty {
                    FileLifecycleCoordinator.shared.emit(.batchMoved(pairs))
                }
            }
            return (ok, raw, dict)
        }
        let fallbackErr = res.stderr.isEmpty ? "工具执行失败" : res.stderr
        return Self.encodeToolJSON(["error": fallbackErr], ok: false)
    }

    /// 统一解析并规范化待写入目标路径（用于审批摘要与工作区越界判定，消除摘要与执行端口径分裂）
    private static func resolveNormalizedPath(_ raw: String, cwd: URL) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return cwd.standardizedFileURL.path }
        let expanded = (trimmed as NSString).expandingTildeInPath
        if expanded.hasPrefix("/") {
            return URL(fileURLWithPath: expanded).standardizedFileURL.path
        }
        return cwd.appendingPathComponent(expanded).standardizedFileURL.path
    }

    /// 提取写工具将触及的全部规范目标路径，用于校验 allowWorkspaceAuto 是否严格留在工作区内
    private static func affectedTargetPaths(toolName: String, args: [String: Any], cwd: URL) -> [String] {
        switch toolName {
        case "create_directory":
            if let arr = args["directories"] as? [String] { return arr.map { resolveNormalizedPath($0, cwd: cwd) } }
            if let s = (args["directory"] as? String) ?? (args["path"] as? String) ?? (args["name"] as? String) {
                return [resolveNormalizedPath(s, cwd: cwd)]
            }
            return []
        case "move_or_rename_files", "copy_files":
            var out: [String] = []
            if let ops = args["operations"] as? [[String: Any]], !ops.isEmpty {
                for op in ops {
                    if let s = (op["from"] as? String) ?? (op["source"] as? String) { out.append(resolveNormalizedPath(s, cwd: cwd)) }
                    if let d = (op["to"] as? String) ?? (op["destination"] as? String) { out.append(resolveNormalizedPath(d, cwd: cwd)) }
                }
            } else {
                if let s = (args["from"] as? String) ?? (args["source"] as? String) { out.append(resolveNormalizedPath(s, cwd: cwd)) }
                if let d = (args["to"] as? String) ?? (args["destination"] as? String) { out.append(resolveNormalizedPath(d, cwd: cwd)) }
            }
            return out
        case "trash_files":
            if let arr = args["paths"] as? [String] { return arr.map { resolveNormalizedPath($0, cwd: cwd) } }
            if let s = (args["paths"] as? String) ?? (args["path"] as? String) { return [resolveNormalizedPath(s, cwd: cwd)] }
            return []
        case "write_file", "replace_in_file":
            if let p = args["path"] as? String { return [resolveNormalizedPath(p, cwd: cwd)] }
            return []
        case "extract_archive":
            var out: [String] = []
            if let p = (args["path"] as? String) ?? (args["archive"] as? String) { out.append(resolveNormalizedPath(p, cwd: cwd)) }
            if let d = args["destination"] as? String { out.append(resolveNormalizedPath(d, cwd: cwd)) }
            return out
        case "compress_files":
            var out: [String] = []
            if let o = args["output"] as? String { out.append(resolveNormalizedPath(o, cwd: cwd)) }
            if let arr = args["paths"] as? [String] { out.append(contentsOf: arr.map { resolveNormalizedPath($0, cwd: cwd) }) }
            else if let s = args["paths"] as? String { out.append(resolveNormalizedPath(s, cwd: cwd)) }
            return out
        default:
            if toolName.hasPrefix("vision_") {
                var out: [String] = []
                for key in ["path", "directory", "folder", "target_directory", "source_directory", "destination"] {
                    if let s = args[key] as? String, !s.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                        out.append(resolveNormalizedPath(s, cwd: cwd))
                    }
                }
                if let arr = args["paths"] as? [String] {
                    out.append(contentsOf: arr.map { resolveNormalizedPath($0, cwd: cwd) })
                }
                return out
            }
            // Fail-Closed：未知写工具默认返回空列表，强制交互审批而不自动放行
            return []
        }
    }

    private static func areAllPathsInsideWorkspace(_ paths: [String], cwd: URL) -> Bool {
        guard !paths.isEmpty else { return false }
        let wsResolved = cwd.resolvingSymlinksInPath().standardizedFileURL.path
        let wsPrefix = wsResolved.hasSuffix("/") ? wsResolved : (wsResolved + "/")
        let home = URL(fileURLWithPath: NSHomeDirectory(), isDirectory: true)
        let homeResolved = home.resolvingSymlinksInPath().standardizedFileURL
        let sensitiveNames = [
            ".ssh", ".gnupg", ".aws", ".kube", ".docker",
            ".zshrc", ".bashrc", ".zprofile", ".bash_profile", ".profile", ".gitconfig", ".netrc",
            "Library/Keychains", "Library/Application Support/Prism"
        ]
        var sensitiveExact = Set<String>()
        var sensitivePrefixes: [String] = []
        for root in [home, homeResolved] {
            for rel in sensitiveNames {
                let p = root.appendingPathComponent(rel).standardizedFileURL.path
                sensitiveExact.insert(p)
                sensitivePrefixes.append(p + "/")
            }
        }
        for p in paths {
            let resolved = URL(fileURLWithPath: p).resolvingSymlinksInPath().standardizedFileURL.path
            if resolved != wsResolved && !resolved.hasPrefix(wsPrefix) {
                return false
            }
            if sensitiveExact.contains(resolved) || sensitivePrefixes.contains(where: { resolved.hasPrefix($0) }) {
                return false
            }
        }
        return true
    }

    private static func permissionLevelRank(_ level: AddonPermissionLevel) -> Int {
        switch level {
        case .readOnly: return 0
        case .scopedDirectories: return 1
        case .standardUser: return 2
        case .unrestricted: return 3
        }
    }

    public static func intersectPolicies(_ a: AddonPermissionPolicy, _ b: AddonPermissionPolicy) -> AddonPermissionPolicy {
        let level: AddonPermissionLevel = permissionLevelRank(a.level) <= permissionLevelRank(b.level) ? a.level : b.level
        let allowedDirs: [String]
        if a.level == .scopedDirectories && b.level == .scopedDirectories {
            let bSet = Set(b.allowedDirectories.map { URL(fileURLWithPath: $0).standardizedFileURL.path })
            allowedDirs = a.allowedDirectories.filter { bSet.contains(URL(fileURLWithPath: $0).standardizedFileURL.path) }
        } else if a.level == .scopedDirectories {
            allowedDirs = a.allowedDirectories
        } else if b.level == .scopedDirectories {
            allowedDirs = b.allowedDirectories
        } else {
            allowedDirs = []
        }
        return AddonPermissionPolicy(
            level: level,
            allowedDirectories: allowedDirs,
            allowNetwork: a.allowNetwork && b.allowNetwork,
            allowCreateAddons: a.allowCreateAddons && b.allowCreateAddons
        )
    }

    public static func formatWriteConfirmationSummary(toolName: String, args: [String: Any], cwd: URL) -> String {
        switch toolName {
        case "create_directory":
            let dirs: [String]
            if let arr = args["directories"] as? [String] {
                dirs = arr
            } else if let s = (args["directory"] as? String) ?? (args["path"] as? String) ?? (args["name"] as? String) {
                dirs = [s]
            } else {
                dirs = []
            }
            let resolved = dirs.map { resolveNormalizedPath($0, cwd: cwd) }
            let preview = resolved.prefix(12).map { "• \($0)" }.joined(separator: "\n")
            let more = resolved.count > 12 ? "\n…等共 \(resolved.count) 个目录" : ""
            return "AI 请求新建以下 \(resolved.count) 个目录：\n\(preview)\(more)"

        case "move_or_rename_files":
            var pairs: [(String, String)] = []
            if let ops = args["operations"] as? [[String: Any]], !ops.isEmpty {
                for op in ops {
                    let src = resolveNormalizedPath((op["from"] as? String) ?? (op["source"] as? String) ?? "", cwd: cwd)
                    let dst = resolveNormalizedPath((op["to"] as? String) ?? (op["destination"] as? String) ?? "", cwd: cwd)
                    pairs.append((src, dst))
                }
            } else if let s = (args["from"] as? String) ?? (args["source"] as? String),
                      let d = (args["to"] as? String) ?? (args["destination"] as? String) {
                pairs.append((resolveNormalizedPath(s, cwd: cwd), resolveNormalizedPath(d, cwd: cwd)))
            }
            let lines = pairs.prefix(12).map { "• \($0.0)  →  \($0.1)" }.joined(separator: "\n")
            let more = pairs.count > 12 ? "\n…等共 \(pairs.count) 项移动/重命名" : ""
            return "AI 请求执行以下 \(pairs.count) 项文件移动/重命名：\n\(lines)\(more)"

        case "trash_files":
            let paths: [String]
            if let arr = args["paths"] as? [String] {
                paths = arr
            } else if let s = args["paths"] as? String {
                paths = [s]
            } else if let single = args["path"] as? String {
                paths = [single]
            } else {
                paths = []
            }
            let resolved = paths.map { resolveNormalizedPath($0, cwd: cwd) }
            let lines = resolved.prefix(12).map { "• \($0)" }.joined(separator: "\n")
            let more = resolved.count > 12 ? "\n…等共 \(resolved.count) 项" : ""
            return "AI 请求将以下 \(resolved.count) 项安全移入废纸篓：\n\(lines)\(more)"

        case "write_file":
            let rawPath = (args["path"] as? String) ?? ""
            let resolved = resolveNormalizedPath(rawPath, cwd: cwd)
            let mode = (args["append"] as? Bool) == true ? "追加写入" : ((args["overwrite"] as? Bool) == true ? "覆盖写入" : "写入")
            let content = (args["content"] as? String) ?? ""
            let preview = String(content.prefix(160)).replacingOccurrences(of: "\n", with: " ⏎ ")
            return "AI 请求\(mode)文本文件（\(content.utf8.count) B）：\n• \(resolved)\n内容预览：\(preview)"

        case "replace_in_file":
            let rawPath = (args["path"] as? String) ?? ""
            let resolved = resolveNormalizedPath(rawPath, cwd: cwd)
            let oldStr = String(((args["target"] as? String) ?? (args["old_text"] as? String) ?? (args["find"] as? String) ?? "").prefix(80))
            let newStr = String(((args["replacement"] as? String) ?? (args["new_text"] as? String) ?? (args["replace"] as? String) ?? "").prefix(80))
            return "AI 请求修改文件内容：\n• \(resolved)\n替换：「\(oldStr)」 → 「\(newStr)」"

        case "copy_files":
            var pairs: [(String, String)] = []
            if let ops = args["operations"] as? [[String: Any]], !ops.isEmpty {
                for op in ops {
                    let src = resolveNormalizedPath((op["from"] as? String) ?? (op["source"] as? String) ?? "", cwd: cwd)
                    let dst = resolveNormalizedPath((op["to"] as? String) ?? (op["destination"] as? String) ?? "", cwd: cwd)
                    pairs.append((src, dst))
                }
            } else if let s = (args["from"] as? String) ?? (args["source"] as? String),
                      let d = (args["to"] as? String) ?? (args["destination"] as? String) {
                pairs.append((resolveNormalizedPath(s, cwd: cwd), resolveNormalizedPath(d, cwd: cwd)))
            }
            let lines = pairs.prefix(12).map { "• \($0.0)  →  \($0.1)" }.joined(separator: "\n")
            return "AI 请求复制 \(pairs.count) 项文件/文件夹：\n\(lines)"

        case "extract_archive":
            let rawPath = (args["path"] as? String) ?? (args["archive"] as? String) ?? ""
            let resolved = resolveNormalizedPath(rawPath, cwd: cwd)
            let dst = (args["destination"] as? String).map { resolveNormalizedPath($0, cwd: cwd) } ?? cwd.path
            return "AI 请求解压压缩包：\n• 源文件：\(resolved)\n• 目标：\(dst)"

        case "compress_files":
            let out = resolveNormalizedPath((args["output"] as? String) ?? "archive.zip", cwd: cwd)
            let count = (args["paths"] as? [String])?.count ?? ((args["paths"] is String) ? 1 : 0)
            return "AI 请求打包 \(count) 项为压缩包：\n• \(out)"

        case "run_shell_command":
            let cmd = (args["command"] as? String) ?? ""
            let effectiveCwd = (args["cwd"] as? String).map { resolveNormalizedPath($0, cwd: cwd) } ?? cwd.path
            return L(
                "AI 请求在目录 `\(effectiveCwd)` 中执行终端命令（⚠️ 将以当前系统用户完整权限运行，不受工作区沙盒限制）：\n`\(cmd)`",
                "AI requests running a terminal command in `\(effectiveCwd)` (⚠️ executes with full host user permissions, outside workspace sandbox):\n`\(cmd)`"
            )

        case "create_local_addon":
            let name = (args["name"] as? String) ?? "新 Addon"
            let id = (args["id"] as? String) ?? ""
            let kind = (args["kind"] as? String) ?? "action"
            let exe = (args["executable"] as? String) ?? "run.py"
            let script = (args["script_content"] as? String) ?? ""
            let scriptPreview = String(script.prefix(160)).replacingOccurrences(of: "\n", with: " ⏎ ")
            return "AI 请求创建本地插件「\(name)」（id: \(id) | kind: \(kind) | 入口: \(exe) | \(script.utf8.count) B）：\n脚本预览：\(scriptPreview)"

        case "vision_apply_classify":
            let target = (args["path"] as? String) ?? cwd.path
            return "AI 请求按视觉分类规则整理并移动目录中的图片：\(target)（会自动生成 move_log.json 支持一键还原）。"

        case "vision_undo_classify":
            let log = (args["log_path"] as? String) ?? "move_log.json"
            return "AI 请求根据日志一键还原此前移动的分类图片：\(log)。"

        default:
            return "AI 请求执行写入操作：\(toolName)"
        }
    }

    /// 开发者上下文与 Token 占用拆解快照（仅供设置面板开发者诊断只读展示与单测校验）
    public struct AIContextBudgetBreakdown: Equatable, Sendable {
        public let mode: AIAgentMode
        public let systemPromptChars: Int
        public let systemPromptTokens: Int
        public let activeSkillIDs: [String]
        public let skillsChars: Int
        public let skillsTokens: Int
        public let toolCount: Int
        public let toolsSchemaChars: Int
        public let toolsSchemaTokens: Int
        public let historyTokenCap: Int?
        public let toolOutputCharCap: Int
        public let deterministicSortedKeysEnabled: Bool

        public var staticPrefixTokens: Int {
            systemPromptTokens + skillsTokens + toolsSchemaTokens
        }
    }

    /// 精确计算当前模式、权限与已选技能下的固定前缀字符与估算 Token 占用
    public static func estimateContextBreakdown(
        config: AIAgentConfig,
        enabledSkillIDs: [String]? = nil,
        oneShotSkillIDs: [String] = [],
        policy: AddonPermissionPolicy,
        currentDirectory: URL,
        addonDirectory: String? = nil
    ) -> AIContextBudgetBreakdown {
        let effectiveCanWrite = policy.canWriteFiles
        let allowShell = effectiveCanWrite && (policy.level == .unrestricted || policy.level == .standardUser)
        let isLite = (config.mode == .lite)
        let activeSkillIDs: [String]
        if isLite {
            activeSkillIDs = oneShotSkillIDs
        } else {
            let base = enabledSkillIDs ?? config.enabledSkills
            var merged = base
            for s in oneShotSkillIDs where !merged.contains(s) {
                merged.append(s)
            }
            activeSkillIDs = merged
        }

        let skillsText = activeSkillIDs.isEmpty
            ? ""
            : AICustomSkillStore.shared.buildActiveSkillsPrompt(enabledIDs: activeSkillIDs, addonDirectory: addonDirectory)
        let basePrompt = buildBaseSystemPrompt(
            mode: config.mode,
            currentDirectory: currentDirectory,
            policy: policy,
            effectiveCanWrite: effectiveCanWrite,
            shouldConfirmWrites: policy.level == .standardUser,
            allowShell: allowShell
        )
        let tools = openAIToolsSchema(
            mode: config.mode,
            canWrite: effectiveCanWrite,
            canCreateAddons: policy.effectiveCanCreateAddons,
            allowShell: allowShell,
            liteAllowedTools: config.liteModeTools,
            extraToolNames: requiredTools(forSkillIDs: oneShotSkillIDs)
        )
        let toolsData = (try? JSONSerialization.data(withJSONObject: tools, options: [.sortedKeys])) ?? Data()
        let toolsStr = String(data: toolsData, encoding: .utf8) ?? "[]"

        return AIContextBudgetBreakdown(
            mode: config.mode,
            systemPromptChars: basePrompt.count,
            systemPromptTokens: AIContextCompactor.estimateTokens(basePrompt),
            activeSkillIDs: activeSkillIDs,
            skillsChars: skillsText.count,
            skillsTokens: AIContextCompactor.estimateTokens(skillsText),
            toolCount: tools.count,
            toolsSchemaChars: toolsStr.count,
            toolsSchemaTokens: AIContextCompactor.estimateTokens(toolsStr),
            historyTokenCap: nil,
            toolOutputCharCap: isLite ? 2500 : 6000,
            deterministicSortedKeysEnabled: true
        )
    }

    private static func buildBaseSystemPrompt(
        mode: AIAgentMode,
        currentDirectory: URL,
        policy: AddonPermissionPolicy,
        effectiveCanWrite: Bool,
        shouldConfirmWrites: Bool,
        allowShell: Bool
    ) -> String {
        // 注意：工作区路径不写入 systemPrompt（改为注入每轮 user 消息头部），
        // 确保切换工作区时 messages[0] 与 toolsSchema 前缀字节 100% 稳定，最大化服务端 Prompt Cache 命中率
        _ = currentDirectory
        if mode == .lite {
            return """
            你是 Prism 文件管理器极简省流助手（当前工作区路径见各轮用户消息头部）。权限：\(policy.level.displayName)（写:\(effectiveCanWrite ? "是" : "否")）
            规则：
            1. 单轮直给完整结论，仅基于工具真实返回，严禁编造路径或废话。
            2. 尽量合并参数一次查完；发现可清理/可删文件时，调用 `propose_file_action` 生成一键废纸篓确认卡片，让用户点一下即执行，不要反问“是否删除”。
            3. 删除仅限废纸篓，绝不硬删。
            """
        }
        return """
        你是 Prism macOS 文件管理器 Agent 助手（当前工作区路径见各轮用户消息头部）。
        权限：\(policy.level.displayName)（可写:\(effectiveCanWrite ? "是" : "否") | 写前确认:\(shouldConfirmWrites ? "是" : "否") | 终端:\(allowShell ? "是" : "否") | 建Addon:\(policy.effectiveCanCreateAddons ? "是" : "否")）
        规则：
        1. 中文优先、简洁直给、仅基于工具真实返回，严禁编造路径。
        2. 优先用专用工具单次批量传参；单轮给出完整可执行结果。若发现建议删除/清理的文件但尚未直接删除，调用 `propose_file_action` 生成内嵌一键移入废纸篓确认卡片，避免用户再回复一轮。
        3. 删除仅限 `trash_files` 移入废纸篓，严禁硬删；绝不为常规文件操作建议写 Addon。
        """
    }

    /// 确定性 JSON 序列化（强制 `.sortedKeys`），确保相同前缀字节 100% 一致以最大化服务端 Prompt Cache 命中率
    public static func encodeDeterministicRequestBody(_ bodyDict: [String: Any]) throws -> Data {
        try JSONSerialization.data(withJSONObject: bodyDict, options: [.sortedKeys])
    }

    /// 执行一次完整 AI 对话（严格检查物理断电开关 + 限流器 + 自动 429 退避 + 极简/全力模式 + @skill 单轮注入 + 单轮动作提案卡片 + Prompt 缓存统计）
    public func runChatTurn(
        userPrompt: String,
        history: [(role: String, content: String)],
        currentDirectory: URL,
        config: AIAgentConfig,
        rateLimiter: AIRateLimiter = .shared,
        requireWriteConfirmation: Bool? = nil,
        enabledSkillIDs: [String]? = nil,
        oneShotSkillIDs: [String] = [],
        customSkillsPrompt: String? = nil,
        maxHistoryTokens: Int? = nil,
        allowedToolsOverride: Set<String>? = nil,
        onConfirmWrite: (@Sendable (_ toolName: String, _ summary: String) async -> AIWriteApprovalDecision)? = nil,
        onStatusUpdate: (@Sendable (String) -> Void)? = nil
    ) async throws -> AIAgentTurnResult {
        // 1. 物理级硬断电熔断（0 网络、0 Keychain、0 子进程）
        guard config.hardKillSwitchEnabled else {
            throw AIAgentError.killSwitchEngaged
        }

        var plugins = PluginManager.shared.reloadPlugins()
        if let existing = plugins.first(where: { $0.id == PrismBuiltInAIAddonInstaller.addonID }),
           existing.version != PrismBuiltInAIAddonInstaller.addonVersion {
            _ = try? PrismBuiltInAIAddonInstaller.installOrUpdate()
            plugins = PluginManager.shared.reloadPlugins()
        }
        guard let addon = plugins.first(where: { $0.id == PrismBuiltInAIAddonInstaller.addonID }),
              addon.isEnabled,
              let addonDir = addon.directoryPath else {
            throw AIAgentError.addonNotInstalledOrDisabled
        }

        let policy = addon.permissionPolicy
        // 严格基于实际解析后的 URL 判定是否回环本地端点，不再盲信 provider 枚举
        let isActualLoopback = Self.isLoopbackEndpoint(config.baseURL)
        if !isActualLoopback && !policy.allowNetwork {
            throw AIAgentError.networkNotPermittedByPolicy
        }
        if !isActualLoopback, let u = URL(string: config.baseURL.trimmingCharacters(in: .whitespacesAndNewlines)), u.scheme?.lowercased() != "https" {
            throw AIAgentError.invalidEndpoint(L("远端 AI 端点必须使用 HTTPS 协议：\(config.baseURL)", "Remote AI endpoint must use HTTPS: \(config.baseURL)"))
        }
        if !isActualLoopback && config.apiKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            throw AIAgentError.missingAPIKey
        }

        let isReadOnlyProbe = (allowedToolsOverride != nil)
        let effectiveCanWrite = isReadOnlyProbe ? false : policy.canWriteFiles
        let shouldConfirmWrites = requireWriteConfirmation ?? (policy.level != .readOnly)
        let allowShell = !isReadOnlyProbe && effectiveCanWrite && (policy.level == .unrestricted || policy.level == .standardUser)
        let allowCreateAddons = !isReadOnlyProbe && policy.effectiveCanCreateAddons
        let isLiteMode = (config.mode == .lite)
        let effectiveWorkspacePolicy = Self.effectivePolicy(base: policy, workspacePath: currentDirectory.path)

        // 2. 组装高缓存命中率 System Prompt：
        // messages[0] 仅含常驻 Skills（极简模式为 0，全力模式为已勾选）；
        // 本轮 @skill 单轮按需注入改为前置到末尾 user 消息，绝不破坏 System + History 的 Prompt Cache 稳定前缀。
        let persistentSkillIDs: [String] = isLiteMode ? [] : (enabledSkillIDs ?? config.enabledSkills)
        let oneShotOnlyIDs: [String] = oneShotSkillIDs.filter { !persistentSkillIDs.contains($0) }
        let allActiveSkillIDs = Set(persistentSkillIDs + oneShotSkillIDs)

        let basePrompt = Self.buildBaseSystemPrompt(
            mode: config.mode,
            currentDirectory: currentDirectory,
            policy: policy,
            effectiveCanWrite: effectiveCanWrite,
            shouldConfirmWrites: shouldConfirmWrites,
            allowShell: allowShell
        )
        let persistentSkillsText: String
        if let customSkillsPrompt {
            persistentSkillsText = customSkillsPrompt
        } else if persistentSkillIDs.isEmpty {
            persistentSkillsText = ""
        } else {
            persistentSkillsText = AICustomSkillStore.shared.buildActiveSkillsPrompt(
                enabledIDs: persistentSkillIDs,
                addonDirectory: addonDir
            )
        }
        let systemPrompt = persistentSkillsText.isEmpty ? basePrompt : "\(basePrompt)\n\n已启用 Skills：\n\(persistentSkillsText)"

        let oneShotSkillsText: String
        if customSkillsPrompt == nil, !oneShotOnlyIDs.isEmpty {
            oneShotSkillsText = AICustomSkillStore.shared.buildActiveSkillsPrompt(
                enabledIDs: oneShotOnlyIDs,
                addonDirectory: addonDir
            )
        } else {
            oneShotSkillsText = ""
        }
        let finalUserContent = Self.buildUserMessageAPIContent(
            userPrompt: userPrompt,
            currentDirectory: currentDirectory,
            oneShotSkillsText: oneShotSkillsText
        )

        let effectiveToolOutputCap = isLiteMode ? 2500 : 6000

        var messages: [[String: Any]] = [["role": "system", "content": systemPrompt]]
        if let cap = maxHistoryTokens, cap > 0 {
            let compacted = AIContextCompactor.compactHistory(history, maxHistoryTokens: cap)
            for h in compacted.messages {
                messages.append(["role": h.role, "content": h.content])
            }
        } else {
            for h in history {
                messages.append(["role": h.role, "content": h.content])
            }
        }
        messages.append(["role": "user", "content": finalUserContent])

        // 极简模式按用户自定义预选工具 + 本轮 @skill 依赖工具动态解锁
        let extraSkillTools = Self.requiredTools(forSkillIDs: oneShotSkillIDs)
        var toolsSchema = Self.openAIToolsSchema(
            mode: config.mode,
            canWrite: effectiveCanWrite,
            canCreateAddons: allowCreateAddons,
            allowShell: allowShell,
            liteAllowedTools: config.liteModeTools,
            extraToolNames: extraSkillTools
        )
        if let overrideSet = allowedToolsOverride {
            toolsSchema = toolsSchema.filter { item in
                let fn = item["function"] as? [String: Any]
                let name = fn?["name"] as? String ?? ""
                return overrideSet.contains(name)
            }
        }
        // 从当轮实际下发的 toolsSchema 提取严格白名单，防止模型/恶意端点伪造未授权 tool_call
        let allowedToolNames: Set<String> = Set(toolsSchema.compactMap { ($0["function"] as? [String: Any])?["name"] as? String })
        var toolRecords: [AIToolCallRecord] = []
        var proposedActions: [AIProposedAction] = []
        var seenProposalKeys = Set<String>()
        var collectedReasoning: [String] = []
        var totalPromptTokens = 0
        var totalCompletionTokens = 0
        var totalTokensSum = 0
        var totalCachedPromptTokens = 0
        var didMutateFiles = false
        var autoApprovedThisTurn = false

        for step in 0..<config.maxToolCallsPerTurn {
            try Task.checkCancellation()
            onStatusUpdate?(step == 0 ? "正在连接 \(config.model)…" : "正在分析工具结果（第 \(step + 1) 步）…")

            let responseJSON = try await sendOpenAICompatibleRequest(
                messages: messages,
                tools: toolsSchema,
                config: config,
                rateLimiter: rateLimiter,
                enforceTurnCooldown: step == 0,
                timeoutInterval: 3600,
                onStatusUpdate: onStatusUpdate
            )

            if let usageObj = (responseJSON["usage"] as? [String: Any])
                ?? (responseJSON["usageMetadata"] as? [String: Any]) {
                let stepUsage = AITokenUsage.parseUsage(
                    from: usageObj,
                    model: config.model,
                    isLocal: config.provider.isLocalOnly
                )
                totalPromptTokens += stepUsage.promptTokens
                totalCompletionTokens += stepUsage.completionTokens
                totalTokensSum += stepUsage.totalTokens
                totalCachedPromptTokens += stepUsage.cachedPromptTokens
            }

            guard let choices = responseJSON["choices"] as? [[String: Any]],
                  let firstChoice = choices.first,
                  let messageObj = firstChoice["message"] as? [String: Any] else {
                throw AIAgentError.emptyResponse
            }

            let stepReasoningField = (messageObj["reasoning_content"] as? String)
                ?? (messageObj["reasoning"] as? String)
            let rawStepContent = (messageObj["content"] as? String) ?? ""
            let extractedStep = AIContextCompactor.extractReasoningAndReply(
                content: rawStepContent,
                reasoningField: stepReasoningField
            )
            if let stepReason = extractedStep.reasoning, !stepReason.isEmpty {
                collectedReasoning.append(stepReason)
            }

            if let toolCalls = messageObj["tool_calls"] as? [[String: Any]], !toolCalls.isEmpty {
                let useNullContent = !config.provider.isLocalOnly
                    && extractedStep.reply.isEmpty
                    && (messageObj["content"] == nil || messageObj["content"] is NSNull)
                let assistantContent: Any = useNullContent ? NSNull() : extractedStep.reply
                var sanitizedAssistant: [String: Any] = [
                    "role": "assistant",
                    "content": assistantContent,
                    "tool_calls": toolCalls
                ]
                if !config.provider.isLocalOnly, let extraContent = messageObj["extra_content"] {
                    sanitizedAssistant["extra_content"] = extraContent
                }
                messages.append(sanitizedAssistant)
                for tc in toolCalls {
                    let callID = tc["id"] as? String ?? UUID().uuidString
                    let fn = tc["function"] as? [String: Any] ?? [:]
                    let toolName = fn["name"] as? String ?? ""
                    let argString = fn["arguments"] as? String ?? "{}"
                    var argDict = (try? JSONSerialization.jsonObject(with: Data(argString.utf8)) as? [String: Any]) ?? [:]
                    // 当启用 @batch_organize 时需要完整 stem_char_count / path 字段，不强制 compact
                    if isLiteMode, toolName == "list_directory", argDict["compact"] == nil, !allActiveSkillIDs.contains("batch_organize") {
                        argDict["compact"] = true
                    }

                    // 每步执行工具前复查物理断电开关
                    if !AIAgentConfig.load().hardKillSwitchEnabled {
                        throw AIAgentError.killSwitchEngaged
                    }

                    // 强制校验工具名必须位于本轮下发的 toolsSchema 白名单内
                    guard allowedToolNames.contains(toolName) else {
                        let denyMsg = L("安全拦截：工具「\(toolName)」不在本轮允许的工具白名单中", "Security block: Tool \"\(toolName)\" is not in the active allowed tool schema")
                        toolRecords.append(AIToolCallRecord(toolName: toolName, summary: denyMsg, ok: false))
                        let encoded = Self.encodeToolJSON(["error": denyMsg], ok: false).rawJSON
                        messages.append([
                            "role": "tool",
                            "tool_call_id": callID,
                            "name": toolName,
                            "content": encoded
                        ])
                        continue
                    }

                    // Fail-Closed 审批门禁：高危工具无论是否勾选「写前确认」一律强制审批；onConfirmWrite == nil 一律拒绝；
                    // allowWorkspaceAuto 仅对严格落在当前工作区内的普通写操作生效
                    let isHighRiskTool = Self.highRiskToolNames.contains(toolName)
                    let isWriteTool = Self.writeToolNames.contains(toolName)
                    let targetPaths = isWriteTool ? Self.affectedTargetPaths(toolName: toolName, args: argDict, cwd: currentDirectory) : []
                    let insideWorkspace = Self.areAllPathsInsideWorkspace(targetPaths, cwd: currentDirectory)
                    let needsApproval = isHighRiskTool || (isWriteTool && (shouldConfirmWrites && !(autoApprovedThisTurn && insideWorkspace)))
                    if needsApproval {
                        guard let confirmHandler = onConfirmWrite else {
                            let denyMsg = L("安全拦截：\(toolName) 需要交互审批但未提供审批回调，已自动拒绝", "Security block: \(toolName) requires interactive approval but no confirmation handler was provided")
                            toolRecords.append(AIToolCallRecord(toolName: toolName, summary: denyMsg, ok: false))
                            let encoded = Self.encodeToolJSON(["error": denyMsg], ok: false).rawJSON
                            messages.append([
                                "role": "tool",
                                "tool_call_id": callID,
                                "name": toolName,
                                "content": encoded
                            ])
                            continue
                        }
                        onStatusUpdate?("等待你在聊天框内嵌审批条中放行：\(toolName)…")
                        let confirmSummary = Self.formatWriteConfirmationSummary(
                            toolName: toolName,
                            args: argDict,
                            cwd: currentDirectory
                        )
                        let decision = await confirmHandler(toolName, confirmSummary)
                        switch decision {
                        case .allowOnce:
                            break
                        case .allowWorkspaceAuto:
                            if !isHighRiskTool {
                                autoApprovedThisTurn = true
                            }
                        case .deny:
                            let denyMsg = "用户已拒绝本次 \(toolName) 操作"
                            toolRecords.append(AIToolCallRecord(toolName: toolName, summary: denyMsg, ok: false))
                            let encoded = Self.encodeToolJSON(["error": denyMsg], ok: false).rawJSON
                            messages.append([
                                "role": "tool",
                                "tool_call_id": callID,
                                "name": toolName,
                                "content": encoded
                            ])
                            continue
                        }
                    }

                    onStatusUpdate?("正在执行本地工具：\(toolName)…")
                    let finalArgs = argDict
                    // 每次工具执行前实时读取最新权限并与本轮初始策略取最小权限交集（防权限回收滞后）
                    let liveAddonPolicy = PluginManager.shared.permissionPolicy(for: PrismBuiltInAIAddonInstaller.addonID)
                    var livePolicy = Self.intersectPolicies(policy, liveAddonPolicy)
                    livePolicy.allowCreateAddons = allowCreateAddons && liveAddonPolicy.allowCreateAddons
                    let liveCanWrite = effectiveCanWrite && livePolicy.canWriteFiles
                    let immutableLivePolicy = livePolicy
                    let exec: (ok: Bool, rawJSON: String, parsed: [String: Any]) = await withCheckedContinuation { continuation in
                        self.localToolQueue.async {
                            let result = self.executeLocalTool(
                                toolName: toolName,
                                arguments: finalArgs,
                                currentDirectory: currentDirectory,
                                policyOverride: immutableLivePolicy,
                                allowCurrentDirectoryWrite: liveCanWrite
                            )
                            continuation.resume(returning: result)
                        }
                    }

                    var junkPaths: [String] = []
                    if let cands = exec.parsed["candidates"] as? [[String: Any]] {
                        junkPaths = cands.compactMap { $0["path"] as? String }
                    }
                    let createdID = exec.parsed["created_addon_id"] as? String
                    let mutated = ((exec.parsed["mutated"] as? Bool) ?? false) || (createdID != nil)
                    if mutated && exec.ok {
                        didMutateFiles = true
                    }
                    let summary = (exec.parsed["message"] as? String)
                        ?? (exec.parsed["error"] as? String)
                        ?? "完成 \(toolName)"
                    toolRecords.append(AIToolCallRecord(
                        toolName: toolName,
                        summary: summary,
                        ok: exec.ok,
                        junkPaths: junkPaths,
                        createdAddonID: createdID,
                        mutatedFiles: mutated && exec.ok
                    ))

                    // 自动从扫描/提案工具结果提取内嵌一键确认卡片（仅当可写且未直接删除时，前置策略+根目录保护过滤）
                    if exec.ok && effectiveCanWrite {
                        let extracted = Self.extractProposedActions(
                            toolName: toolName,
                            parsed: exec.parsed,
                            policy: effectiveWorkspacePolicy,
                            workspacePath: currentDirectory.path
                        )
                        for act in extracted {
                            let dedupKey = act.kind.rawValue + ":" + act.paths.sorted().joined(separator: "|")
                            if seenProposalKeys.insert(dedupKey).inserted {
                                proposedActions.append(act)
                            }
                        }
                    }

                    messages.append([
                        "role": "tool",
                        "tool_call_id": callID,
                        "name": toolName,
                        "content": AIContextCompactor.compactToolOutput(exec.rawJSON, maxChars: effectiveToolOutputCap)
                    ])
                }
                continue
            }

            let reply = extractedStep.reply
            if reply.isEmpty {
                throw AIAgentError.emptyResponse
            }
            let mergedReasoning = collectedReasoning.isEmpty ? nil : collectedReasoning.joined(separator: "\n\n")
            let usage = AITokenUsage(
                promptTokens: totalPromptTokens,
                completionTokens: totalCompletionTokens,
                totalTokens: totalTokensSum,
                cachedPromptTokens: totalCachedPromptTokens,
                estimatedCostUSD: AITokenUsage.estimateCostUSD(
                    model: config.model,
                    promptTokens: totalPromptTokens,
                    completionTokens: totalCompletionTokens,
                    cachedPromptTokens: totalCachedPromptTokens,
                    isLocal: config.provider.isLocalOnly
                )
            )
            return AIAgentTurnResult(
                replyText: reply,
                reasoningText: mergedReasoning,
                toolCalls: toolRecords,
                proposedActions: proposedActions,
                usage: usage,
                mutatedFiles: didMutateFiles,
                sentUserContent: finalUserContent
            )
        }

        let mergedReasoning = collectedReasoning.isEmpty ? nil : collectedReasoning.joined(separator: "\n\n")
        let usage = AITokenUsage(
            promptTokens: totalPromptTokens,
            completionTokens: totalCompletionTokens,
            totalTokens: totalTokensSum,
            cachedPromptTokens: totalCachedPromptTokens,
            estimatedCostUSD: AITokenUsage.estimateCostUSD(
                model: config.model,
                promptTokens: totalPromptTokens,
                completionTokens: totalCompletionTokens,
                cachedPromptTokens: totalCachedPromptTokens,
                isLocal: config.provider.isLocalOnly
            )
        )
        return AIAgentTurnResult(
            replyText: "已达到单轮最大工具调用步数上限（\(config.maxToolCallsPerTurn) 步），可在设置 → Addon 插件中心调大步数或继续追问。",
            reasoningText: mergedReasoning,
            toolCalls: toolRecords,
            proposedActions: proposedActions,
            usage: usage,
            mutatedFiles: didMutateFiles,
            sentUserContent: finalUserContent
        )
    }

    /// 统一构造发往 API 的 user 消息正文（工作区头 + 可选单轮 Skill 注入 + 用户请求），供 `runChatTurn` 与会话持久化复用以保证跨轮 Prompt Cache 前缀逐字节一致
    public static func buildUserMessageAPIContent(
        userPrompt: String,
        currentDirectory: URL,
        oneShotSkillsText: String = ""
    ) -> String {
        let workspaceHeader = "[当前工作区：\(currentDirectory.path)]"
        return oneShotSkillsText.isEmpty
            ? "\(workspaceHeader)\n\(userPrompt)"
            : "\(workspaceHeader)\n[本轮按需注入 Skill]\n\(oneShotSkillsText)\n\n[用户请求]\n\(userPrompt)"
    }

    // MARK: - Auto-Fetch Models & Live Connection + Tool-Calling Self-Test

    /// 根据用户填写的 Base URL 智能解析模型列表端点（兼容 OpenAI / Gemini OpenAI 兼容层 / Gemini 原生 v1beta / Ollama / LM Studio）
    /// 安全策略：Gemini 原生端点不再把 API Key 放入 URL Query，改走 `x-goog-api-key` 请求头
    public static func resolveModelsEndpoint(baseURL: String, apiKey: String) -> (url: URL, useBearerHeader: Bool, useGoogleAPIKeyHeader: Bool)? {
        var trimmed = baseURL.trimmingCharacters(in: .whitespacesAndNewlines)
        while trimmed.hasSuffix("/") { trimmed.removeLast() }
        guard !trimmed.isEmpty else { return nil }
        if trimmed.hasSuffix("/chat/completions") {
            trimmed = String(trimmed.dropLast("/chat/completions".count))
        }

        let endpointStr = trimmed.hasSuffix("/models") ? trimmed : "\(trimmed)/models"
        guard let url = URL(string: endpointStr), let host = url.host?.lowercased() else { return nil }
        // 严格核验 host 为官方 Gemini 域名，杜绝自定义路径伪造窃取 x-goog-api-key
        let isGeminiNative = (host == "generativelanguage.googleapis.com") && !url.path.lowercased().contains("/openai")
        if isGeminiNative {
            return (url, false, true)
        }
        return (url, true, false)
    }

    /// 解析 OpenAI `{"data":[{"id":...}]}` 与 Gemini 原生 `{"models":[{"name":...}]}` 模型列表及其上下文窗口元数据
    public static func parseModelsWithContextLimits(from data: Data) -> (models: [String], contextLimits: [String: Int]) {
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return ([], [:])
        }
        var collected: [String] = []
        var limits: [String: Int] = [:]

        func extractLimit(from item: [String: Any]) -> Int? {
            for key in ["context_length", "max_context_length", "context_window", "max_input_tokens", "input_token_limit", "inputTokenLimit"] {
                if let v = (item[key] as? NSNumber)?.intValue, v > 0 {
                    return v
                }
            }
            if let top = item["top_provider"] as? [String: Any],
               let v = (top["context_length"] as? NSNumber)?.intValue, v > 0 {
                return v
            }
            return nil
        }

        if let dataArr = root["data"] as? [[String: Any]] {
            for item in dataArr {
                if let rawID = item["id"] as? String {
                    let clean = rawID.hasPrefix("models/") ? String(rawID.dropFirst("models/".count)) : rawID
                    if !clean.isEmpty {
                        collected.append(clean)
                        if let limit = extractLimit(from: item) {
                            limits[clean] = limit
                        }
                    }
                }
            }
        } else if let modelsArr = root["models"] as? [[String: Any]] {
            for item in modelsArr {
                if let methods = item["supportedGenerationMethods"] as? [String], !methods.isEmpty {
                    if !methods.contains("generateContent") { continue }
                }
                if let rawName = item["name"] as? String {
                    let clean = rawName.hasPrefix("models/") ? String(rawName.dropFirst("models/".count)) : rawName
                    if !clean.isEmpty {
                        collected.append(clean)
                        if let limit = extractLimit(from: item) {
                            limits[clean] = limit
                        }
                    }
                }
            }
        }

        var seen = Set<String>()
        let unique = collected.filter { seen.insert($0).inserted }
        let sorted = unique.sorted { $0.localizedCaseInsensitiveCompare($1) == .orderedAscending }
        return (sorted, limits)
    }

    /// 解析 OpenAI `{"data":[{"id":...}]}` 与 Gemini 原生 `{"models":[{"name":...}]}` 模型列表响应
    public static func parseModelIDs(from data: Data) -> [String] {
        parseModelsWithContextLimits(from: data).models
    }

    /// 拉取当前 API 端点可用的模型列表及其上下文窗口元数据（严格遵守物理断电总开关与插件联网权限）
    public func fetchAvailableModelsWithMetadata(config: AIAgentConfig) async throws -> (models: [String], contextLimits: [String: Int]) {
        guard config.hardKillSwitchEnabled else {
            throw AIAgentError.killSwitchEngaged
        }
        let plugins = PluginManager.shared.reloadPlugins()
        let isActualLoopback = Self.isLoopbackEndpoint(config.baseURL)
        if let addon = plugins.first(where: { $0.id == PrismBuiltInAIAddonInstaller.addonID }) {
            if !isActualLoopback && !addon.permissionPolicy.allowNetwork {
                throw AIAgentError.networkNotPermittedByPolicy
            }
        }
        let trimmedKey = config.apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        if !isActualLoopback && trimmedKey.isEmpty {
            throw AIAgentError.missingAPIKey
        }
        guard let resolved = Self.resolveModelsEndpoint(baseURL: config.baseURL, apiKey: trimmedKey) else {
            throw AIAgentError.invalidEndpoint(config.baseURL)
        }
        if !isActualLoopback && resolved.url.scheme?.lowercased() != "https" {
            throw AIAgentError.invalidEndpoint(L("远端 AI 端点必须使用 HTTPS 协议：\(config.baseURL)", "Remote AI endpoint must use HTTPS: \(config.baseURL)"))
        }

        var req = URLRequest(url: resolved.url)
        req.httpMethod = "GET"
        req.timeoutInterval = 25
        req.setValue("application/json", forHTTPHeaderField: "Accept")
        if resolved.useBearerHeader && !trimmedKey.isEmpty {
            req.setValue("Bearer \(trimmedKey)", forHTTPHeaderField: "Authorization")
        } else if resolved.useGoogleAPIKeyHeader && !trimmedKey.isEmpty {
            req.setValue(trimmedKey, forHTTPHeaderField: "x-goog-api-key")
        }

        let (data, response) = try await performCancellableDataRequest(req, timeoutInterval: 25)
        guard let http = response as? HTTPURLResponse else {
            throw AIAgentError.emptyResponse
        }
        guard (200..<300).contains(http.statusCode) else {
            let errText = Self.sanitizeHTTPErrorText(String(data: data, encoding: .utf8) ?? "", apiKey: trimmedKey)
            throw AIAgentError.httpError(http.statusCode, errText)
        }
        let parsed = Self.parseModelsWithContextLimits(from: data)
        if parsed.models.isEmpty {
            throw AIAgentError.emptyResponse
        }
        return parsed
    }

    /// 拉取当前 API 端点可用的模型列表（严格遵守物理断电总开关与插件联网权限）
    public func fetchAvailableModels(config: AIAgentConfig) async throws -> [String] {
        try await fetchAvailableModelsWithMetadata(config: config).models
    }

    /// 端到端实时自检：验证 API 连通性 + 模型 Function Calling 触发 + Prism 本地 Addon 工具执行闭环
    public func testConnectionAndTools(
        config: AIAgentConfig,
        currentDirectory: URL,
        onStatusUpdate: (@Sendable (String) -> Void)? = nil
    ) async throws -> AIAgentDiagnosticResult {
        let start = Date()
        guard config.hardKillSwitchEnabled else {
            return AIAgentDiagnosticResult(
                status: .failed,
                latencyMs: 0,
                apiConnected: false,
                toolCallTriggered: false,
                localToolSucceeded: false,
                invokedToolName: nil,
                replyPreview: "",
                summary: "测试失败：\(AIAgentError.killSwitchEngaged.localizedDescription)"
            )
        }

        var diagConfig = config
        diagConfig.maxToolCallsPerTurn = 2
        diagConfig.minToolCallIntervalSeconds = 0
        diagConfig.maxRequestsPerMinute = max(config.maxRequestsPerMinute, 10)

        let probePrompt = "这是一次 Prism 连接与本地工具自检。请务必调用 list_directory 工具检查当前目录，拿到结果后仅用一句话回复「工具调用测试通过」并报出项目数量。"

        do {
            // 探针仅暴露只读 list_directory 工具，禁止任何写入/Shell/建插件
            let turn = try await runChatTurn(
                userPrompt: probePrompt,
                history: [],
                currentDirectory: currentDirectory,
                config: diagConfig,
                rateLimiter: AIRateLimiter(),
                requireWriteConfirmation: true,
                allowedToolsOverride: ["list_directory"],
                onConfirmWrite: nil,
                onStatusUpdate: onStatusUpdate
            )
            let latencyMs = max(1, Int(Date().timeIntervalSince(start) * 1000.0))
            let preview = String(turn.replyText.prefix(240))

            if let okCall = turn.toolCalls.first(where: { $0.ok }) {
                return AIAgentDiagnosticResult(
                    status: .passed,
                    latencyMs: latencyMs,
                    apiConnected: true,
                    toolCallTriggered: true,
                    localToolSucceeded: true,
                    invokedToolName: okCall.toolName,
                    replyPreview: preview,
                    summary: "测试成功（\(latencyMs) ms）：API 已连通，模型成功触发本地 Addon 工具「\(okCall.toolName)」并完成闭环。"
                )
            } else if let failedCall = turn.toolCalls.first {
                return AIAgentDiagnosticResult(
                    status: .failed,
                    latencyMs: latencyMs,
                    apiConnected: true,
                    toolCallTriggered: true,
                    localToolSucceeded: false,
                    invokedToolName: failedCall.toolName,
                    replyPreview: preview,
                    summary: "测试失败（\(latencyMs) ms）：模型已触发工具「\(failedCall.toolName)」，但本地 Addon 执行被拦截或失败：\(failedCall.summary)"
                )
            } else {
                return AIAgentDiagnosticResult(
                    status: .partialNoToolCall,
                    latencyMs: latencyMs,
                    apiConnected: true,
                    toolCallTriggered: false,
                    localToolSucceeded: false,
                    invokedToolName: nil,
                    replyPreview: preview,
                    summary: "部分通过（\(latencyMs) ms）：API 连通且返回了回复，但模型未触发 Function Calling 工具调用。请确认所选模型或中转节点支持 OpenAI tools 协议。"
                )
            }
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            let latencyMs = max(1, Int(Date().timeIntervalSince(start) * 1000.0))
            return AIAgentDiagnosticResult(
                status: .failed,
                latencyMs: latencyMs,
                apiConnected: false,
                toolCallTriggered: false,
                localToolSucceeded: false,
                invokedToolName: nil,
                replyPreview: "",
                summary: "测试失败（\(latencyMs) ms）：\(error.localizedDescription)"
            )
        }
    }

    private func sendOpenAICompatibleRequest(
        messages: [[String: Any]],
        tools: [[String: Any]],
        config: AIAgentConfig,
        rateLimiter: AIRateLimiter,
        enforceTurnCooldown: Bool = true,
        timeoutInterval: TimeInterval = 60,
        onStatusUpdate: (@Sendable (String) -> Void)?
    ) async throws -> [String: Any] {
        guard config.hardKillSwitchEnabled else {
            throw AIAgentError.killSwitchEngaged
        }

        let trimmedBase = config.baseURL.trimmingCharacters(in: .whitespacesAndNewlines).trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        let endpointStr = trimmedBase.hasSuffix("/chat/completions") ? trimmedBase : "\(trimmedBase)/chat/completions"
        guard let url = URL(string: endpointStr) else {
            throw AIAgentError.invalidEndpoint(endpointStr)
        }

        var bodyDict: [String: Any] = [
            "model": config.model,
            "messages": messages,
            "temperature": 0.2
        ]
        if !tools.isEmpty {
            bodyDict["tools"] = tools
            bodyDict["tool_choice"] = "auto"
        }
        let bodyData = try Self.encodeDeterministicRequestBody(bodyDict)

        var attempt = 0
        let maxRetries = config.autoBackoffOn429 ? 3 : 0
        var serverAttempt = 0
        let serverMaxRetries = 3

        while true {
            try await rateLimiter.acquireSlot(config: config, enforceTurnCooldown: enforceTurnCooldown) { sec in
                onStatusUpdate?("防封控冷却中：还剩 \(sec) 秒后自动发送…")
            }

            try Task.checkCancellation()
            guard AIAgentConfig.load().hardKillSwitchEnabled && config.hardKillSwitchEnabled else {
                throw AIAgentError.killSwitchEngaged
            }

            var req = URLRequest(url: url)
            req.httpMethod = "POST"
            req.timeoutInterval = timeoutInterval
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
            if !config.apiKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                req.setValue("Bearer \(config.apiKey.trimmingCharacters(in: .whitespacesAndNewlines))", forHTTPHeaderField: "Authorization")
            }
            req.httpBody = bodyData

            let (data, response) = try await performCancellableDataRequest(req, timeoutInterval: timeoutInterval)
            guard let http = response as? HTTPURLResponse else {
                throw AIAgentError.emptyResponse
            }
            if http.statusCode == 429 && attempt < maxRetries {
                attempt += 1
                let backoff = Int(pow(2.0, Double(attempt)) * 5.0)
                onStatusUpdate?("节点触发 429 限流，\(backoff) 秒后自动退避重试（\(attempt)/\(maxRetries)）…")
                try await Task.sleep(nanoseconds: UInt64(backoff) * 1_000_000_000)
                continue
            }
            if (http.statusCode == 502 || http.statusCode == 503 || http.statusCode == 504) && serverAttempt < serverMaxRetries {
                serverAttempt += 1
                let backoff = serverAttempt * 4
                onStatusUpdate?("节点高负载返回 HTTP \(http.statusCode)，\(backoff) 秒后自动重试（\(serverAttempt)/\(serverMaxRetries)）…")
                try await Task.sleep(nanoseconds: UInt64(backoff) * 1_000_000_000)
                continue
            }
            guard (200..<300).contains(http.statusCode) else {
                let errText = Self.sanitizeHTTPErrorText(String(data: data, encoding: .utf8) ?? "", apiKey: config.apiKey)
                throw AIAgentError.httpError(http.statusCode, errText)
            }
            guard let parsed = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                throw AIAgentError.emptyResponse
            }
            return parsed
        }
    }

    /// 全部 24 项内置工具目录（供设置面板「极简模式工具自定义」展示与说明）
    public static let allToolCatalog: [(name: String, label: String, category: String)] = [
        ("list_directory", "列出目录", "浏览与检索"),
        ("inspect_directory", "统计目录概览", "浏览与检索"),
        ("search_files", "递归找文件", "浏览与检索"),
        ("read_file", "读取文本文件", "浏览与检索"),
        ("grep_search", "全文搜索", "浏览与检索"),
        ("get_file_info", "查元数据/哈希", "浏览与检索"),
        ("list_archive_contents", "预览压缩包", "浏览与检索"),
        ("scan_junk_candidates", "扫描垃圾缓存", "清理与提案"),
        ("find_duplicate_files", "查重复文件", "清理与提案"),
        ("propose_file_action", "生成清理确认卡", "清理与提案"),
        ("trash_files", "移入废纸篓", "清理与提案"),
        ("create_directory", "批量建目录", "整理与编辑"),
        ("move_or_rename_files", "移动/重命名", "整理与编辑"),
        ("copy_files", "批量复制", "整理与编辑"),
        ("write_file", "写入文本", "整理与编辑"),
        ("replace_in_file", "精确替换文本", "整理与编辑"),
        ("extract_archive", "安全解压", "压缩与进阶"),
        ("compress_files", "打包为 ZIP", "压缩与进阶"),
        ("run_shell_command", "受控 Shell 命令", "压缩与进阶"),
        ("create_local_addon", "创建本地 Addon", "压缩与进阶"),
        ("vision_summarize_folder", "视觉抽样摘要", "视觉智能整理"),
        ("vision_dry_run_classify", "视觉分类试跑", "视觉智能整理"),
        ("vision_apply_classify", "执行视觉分类", "视觉智能整理"),
        ("vision_undo_classify", "撤销视觉分类", "视觉智能整理")
    ]

    /// 极简模式默认预选的 9 个高频核心工具（用户可在设置中自由增减勾选）
    public static let defaultLiteModeTools: [String] = [
        "list_directory", "search_files", "read_file",
        "scan_junk_candidates", "find_duplicate_files",
        "create_directory", "move_or_rename_files", "trash_files", "propose_file_action"
    ]

    /// 各内置 Skill 依赖的核心工具映射：极简模式下通过 `@skill` 单轮点名时自动按需解锁对应工具，杜绝“有指令无工具”断裂
    public static let skillRequiredTools: [String: Set<String>] = [
        "file_search": ["list_directory", "inspect_directory", "search_files", "read_file", "grep_search", "get_file_info"],
        "junk_cleanup": ["scan_junk_candidates", "find_duplicate_files", "trash_files", "propose_file_action"],
        "batch_organize": ["list_directory", "create_directory", "move_or_rename_files", "copy_files", "compress_files", "extract_archive"],
        "addon_builder": ["create_local_addon", "read_file", "write_file"],
        "vision_organizer": ["vision_summarize_folder", "vision_dry_run_classify", "vision_apply_classify", "vision_undo_classify"]
    ]

    public static func requiredTools(forSkillIDs skillIDs: [String]) -> Set<String> {
        var extra = Set<String>()
        for sid in skillIDs {
            if let req = skillRequiredTools[sid] {
                extra.formUnion(req)
            }
        }
        return extra
    }

    /// 全量压缩工具 Schema：保留全部精确参数名、类型与关键枚举，描述极简精炼，大幅降低每轮固定 Token 开销
    public static func openAIToolsSchema(
        mode: AIAgentMode = .full,
        canWrite: Bool,
        canCreateAddons: Bool,
        allowShell: Bool = false,
        liteAllowedTools: [String]? = nil,
        extraToolNames: Set<String> = []
    ) -> [[String: Any]] {
        func tool(_ name: String, _ desc: String, props: [String: Any], required: [String] = []) -> [String: Any] {
            var params: [String: Any] = ["type": "object", "properties": props]
            if !required.isEmpty { params["required"] = required }
            return ["type": "function", "function": ["name": name, "description": desc, "parameters": params]]
        }
        let strProp: [String: Any] = ["type": "string"]
        let boolProp: [String: Any] = ["type": "boolean"]
        let intProp: [String: Any] = ["type": "integer"]
        let numProp: [String: Any] = ["type": "number"]
        let strArrProp: [String: Any] = ["type": "array", "items": ["type": "string"]]
        let fromToOpsProp: [String: Any] = [
            "type": "array",
            "items": [
                "type": "object",
                "properties": ["from": strProp, "to": strProp],
                "required": ["from", "to"]
            ]
        ]
        let addonKindProp: [String: Any] = ["type": "string", "enum": ["action", "preview", "column", "device", "tool"]]
        let visionModeProp: [String: Any] = ["type": "string", "enum": ["auto", "core", "zeroshot"]]

        var tools: [[String: Any]] = [
            tool("list_directory", "列出目录项", props: ["directory": strProp, "include_hidden": boolProp, "limit": intProp, "compact": boolProp]),
            tool("inspect_directory", "统计目录文件数/大小/后缀", props: ["directory": strProp]),
            tool("search_files", "递归按名/后缀/体积找文件", props: ["directory": strProp, "query": strProp, "extension": strProp, "min_size_mb": numProp, "max_depth": intProp]),
            tool("scan_junk_candidates", "扫描可清理缓存/临时项(只读)", props: ["directory": strProp, "max_depth": intProp]),
            tool("read_file", "按行读文本文件(≤400行)", props: ["path": strProp, "start_line": intProp, "end_line": intProp], required: ["path"]),
            tool("grep_search", "全文搜索文本/正则", props: ["query": strProp, "directory": strProp, "is_regex": boolProp, "case_insensitive": boolProp, "extension": strProp], required: ["query"]),
            tool("get_file_info", "查路径元数据/可选SHA256", props: ["paths": strArrProp, "compute_hash": boolProp]),
            tool("find_duplicate_files", "SHA256查找重复文件组", props: ["directory": strProp, "max_depth": intProp, "min_size_bytes": intProp]),
            tool("list_archive_contents", "不解压预览zip/tar条目", props: ["path": strProp, "limit": intProp], required: ["path"])
        ]

        if canWrite {
            tools.append(tool("create_directory", "批量新建目录", props: ["directories": strArrProp], required: ["directories"]))
            tools.append(tool("move_or_rename_files", "批量移动/重命名", props: ["operations": fromToOpsProp], required: ["operations"]))
            tools.append(tool("copy_files", "批量复制文件/目录", props: ["operations": fromToOpsProp], required: ["operations"]))
            tools.append(tool("write_file", "写入/覆盖/追加文本文件", props: ["path": strProp, "content": strProp, "overwrite": boolProp, "append": boolProp], required: ["path", "content"]))
            tools.append(tool("replace_in_file", "精确查找替换文本", props: ["path": strProp, "target": strProp, "replacement": strProp, "replace_all": boolProp], required: ["path", "target", "replacement"]))
            tools.append(tool("extract_archive", "安全解压zip/tar", props: ["path": strProp, "destination": strProp], required: ["path"]))
            tools.append(tool("compress_files", "打包为.zip", props: ["paths": strArrProp, "output": strProp], required: ["paths"]))
            tools.append(tool("trash_files", "移入废纸篓(可恢复;禁传工作区根目录本身,清目录请传子项)", props: ["paths": strArrProp], required: ["paths"]))
            tools.append(tool("propose_file_action", "生成一键移入废纸篓确认卡片(传已验证子项路径,禁传工作区根目录本身,不直接删)", props: ["title": strProp, "reason": strProp, "paths": strArrProp], required: ["title", "paths"]))
        }

        if allowShell {
            tools.append(tool("run_shell_command", "受控Shell命令(≤30s,禁高危)", props: ["command": strProp, "cwd": strProp, "timeout_seconds": intProp], required: ["command"]))
        }

        if canCreateAddons {
            tools.append(tool("create_local_addon", "仅明确要求时创建Prism插件", props: ["id": strProp, "name": strProp, "description": strProp, "kind": addonKindProp, "executable": strProp, "icon": strProp, "extensions": strArrProp, "script_content": strProp], required: ["id", "name", "description", "script_content"]))
        }

        tools.append(tool("vision_summarize_folder", "抽样统计图片OCR/标签与拼图", props: ["path": strProp, "sample_count": intProp]))
        tools.append(tool("vision_dry_run_classify", "离线视觉分类试跑预览", props: ["path": strProp, "rules_json": strProp, "mode": visionModeProp]))
        if canWrite {
            tools.append(tool("vision_apply_classify", "执行离线视觉分类移动", props: ["path": strProp, "rules_json": strProp, "mode": visionModeProp]))
            tools.append(tool("vision_undo_classify", "按move_log.json还原分类", props: ["log_path": strProp]))
        }

        if mode == .lite {
            let baseAllowed = Set((liteAllowedTools?.isEmpty == false ? liteAllowedTools! : defaultLiteModeTools))
            let effectiveAllowed = baseAllowed.union(extraToolNames)
            return tools.filter { item in
                guard let fn = item["function"] as? [String: Any],
                      let name = fn["name"] as? String else { return false }
                return effectiveAllowed.contains(name)
            }
        }
        return tools
    }

    /// 零副作用本地提案工具：校验路径白名单与存在性并计算总大小，供聊天卡片一键确认执行
    public static func executeNativeProposeFileAction(
        arguments: [String: Any],
        currentDirectory: URL,
        policy: AddonPermissionPolicy
    ) -> (ok: Bool, rawJSON: String, parsed: [String: Any]) {
        let title = ((arguments["title"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let reason = ((arguments["reason"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        var rawPaths: [String] = []
        if let arr = arguments["paths"] as? [String] {
            rawPaths = arr
        } else if let s = arguments["paths"] as? String {
            rawPaths = [s]
        } else if let single = arguments["path"] as? String {
            rawPaths = [single]
        }
        guard !rawPaths.isEmpty else {
            return Self.encodeToolJSON(["error": "缺少建议操作的路径列表（paths）"], ok: false)
        }

        let fm = FileManager.default
        var validPaths: [String] = []
        var skipped: [String] = []
        var totalBytes: Int64 = 0
        var seen = Set<String>()

        for raw in rawPaths.prefix(80) {
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { continue }
            let expanded = (trimmed as NSString).expandingTildeInPath
            let url: URL = expanded.hasPrefix("/")
                ? URL(fileURLWithPath: expanded).standardizedFileURL
                : currentDirectory.appendingPathComponent(expanded).standardizedFileURL
            guard policy.isPathAllowed(url.path) else {
                skipped.append("权限拦截：\(url.path)")
                continue
            }
            if Self.isProtectedTrashTarget(url.path, workspacePath: currentDirectory.path) {
                // 当模型对“当前工作区根目录本身”（且非系统/用户顶层目录如 ~、Desktop、Downloads、Documents）发起清理提案时，
                // 自动安全展开为该目录下的一级子项，避免触发报错迫使模型白跑一轮重试浪费 Token
                let wsStd = currentDirectory.standardizedFileURL.path
                let urlStd = url.standardizedFileURL.path
                let homeURL = URL(fileURLWithPath: NSHomeDirectory(), isDirectory: true).standardizedFileURL
                let topUserDirs: Set<String> = [
                    homeURL.path,
                    homeURL.appendingPathComponent("Desktop").path,
                    homeURL.appendingPathComponent("Documents").path,
                    homeURL.appendingPathComponent("Downloads").path,
                    homeURL.appendingPathComponent("Pictures").path,
                    homeURL.appendingPathComponent("Movies").path,
                    homeURL.appendingPathComponent("Music").path,
                    homeURL.appendingPathComponent("Library").path
                ]
                if urlStd == wsStd,
                   !Self.isProtectedTrashTarget(urlStd, workspacePath: nil),
                   !topUserDirs.contains(urlStd),
                   let children = try? fm.contentsOfDirectory(at: currentDirectory, includingPropertiesForKeys: [.fileSizeKey], options: [.skipsHiddenFiles]) {
                    let sortedChildren = children.sorted { $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedAscending }
                    for child in sortedChildren.prefix(80) {
                        let cp = child.standardizedFileURL.path
                        guard policy.isPathAllowed(cp),
                              !Self.isProtectedTrashTarget(cp, workspacePath: currentDirectory.path),
                              fm.fileExists(atPath: cp) else { continue }
                        if seen.insert(cp).inserted {
                            validPaths.append(cp)
                            if let attrs = try? fm.attributesOfItem(atPath: cp),
                               let sz = attrs[.size] as? NSNumber {
                                totalBytes += sz.int64Value
                            }
                        }
                    }
                    if !validPaths.isEmpty {
                        continue
                    }
                }
                skipped.append("系统/工作区根目录保护：\(url.path)")
                continue
            }
            guard fm.fileExists(atPath: url.path) else {
                skipped.append("不存在：\(url.path)")
                continue
            }
            if seen.insert(url.path).inserted {
                validPaths.append(url.path)
                if let attrs = try? fm.attributesOfItem(atPath: url.path),
                   let sz = attrs[.size] as? NSNumber {
                    totalBytes += sz.int64Value
                }
            }
        }

        guard !validPaths.isEmpty else {
            return Self.encodeToolJSON([
                "error": "没有可生成提案的有效路径" + (skipped.isEmpty ? "" : "（\(skipped.prefix(3).joined(separator: "；"))）")
            ], ok: false)
        }

        let sizeText = ByteCountFormatter.string(fromByteCount: totalBytes, countStyle: .file)
        let finalTitle = title.isEmpty ? "清理 \(validPaths.count) 个建议项目" : title
        return Self.encodeToolJSON([
            "proposal": [
                "kind": AIProposedActionKind.trashFiles.rawValue,
                "title": finalTitle,
                "reason": reason.isEmpty ? "已校验路径存在且在授权工作区内，点击即可安全移入废纸篓（可恢复）" : reason,
                "paths": validPaths,
                "total_size_human": sizeText
            ],
            "count": validPaths.count,
            "skipped": skipped,
            "mutated": false,
            "message": "已生成一键确认卡片（\(validPaths.count) 项，约 \(sizeText)）"
        ], ok: true)
    }

    /// 在 `.scopedDirectories` 权限级别下自动合并当前工作区路径，保证提案卡片与执行器权限判定一致
    public static func effectivePolicy(base: AddonPermissionPolicy, workspacePath: String) -> AddonPermissionPolicy {
        guard base.level == .scopedDirectories else { return base }
        var merged = base
        let stdWorkspace = URL(fileURLWithPath: workspacePath).standardizedFileURL.path
        if !stdWorkspace.isEmpty && !merged.allowedDirectories.contains(stdWorkspace) {
            merged.allowedDirectories.append(stdWorkspace)
        }
        return merged
    }

    /// 纵深防御：大小写无关 + NFD 归一化拦截系统根目录、用户顶层目录、凭证敏感目录与当前绑定工作区根目录
    public static func isProtectedTrashTarget(_ rawPath: String, workspacePath: String? = nil) -> Bool {
        let trimmed = rawPath.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return true }
        func normKey(_ p: String) -> String {
            var s = URL(fileURLWithPath: p).standardizedFileURL.path.decomposedStringWithCanonicalMapping.lowercased()
            while s.count > 1 && s.hasSuffix("/") { s.removeLast() }
            return s
        }
        let expanded = (trimmed as NSString).expandingTildeInPath
        let stdKey = normKey(expanded)
        let resolvedKey = normKey(URL(fileURLWithPath: expanded).resolvingSymlinksInPath().path)
        let homeURL = URL(fileURLWithPath: NSHomeDirectory(), isDirectory: true)
        let homeResolvedURL = homeURL.resolvingSymlinksInPath()
        let userProtectedNames = ["Desktop", "Documents", "Downloads", "Pictures", "Movies", "Music", "Library", ".ssh", ".gnupg", ".aws", ".kube"]
        var protectedExact: Set<String> = [
            "/", "/users", "/system", "/applications", "/library", "/volumes",
            "/private", "/private/etc", "/private/var", "/etc", "/var", "/usr", "/bin", "/sbin",
            normKey(homeURL.path), normKey(homeResolvedURL.path)
        ]
        for name in userProtectedNames {
            protectedExact.insert(normKey(homeURL.appendingPathComponent(name).path))
            protectedExact.insert(normKey(homeResolvedURL.appendingPathComponent(name).path))
        }
        if protectedExact.contains(stdKey) || protectedExact.contains(resolvedKey) {
            return true
        }
        // 凭证与 Prism 自身配置目录：整棵子树均禁止移入废纸篓
        let protectedSubtrees: [String] = [
            normKey(homeURL.appendingPathComponent(".ssh").path),
            normKey(homeURL.appendingPathComponent(".gnupg").path),
            normKey(homeURL.appendingPathComponent("Library/Keychains").path),
            normKey(homeURL.appendingPathComponent("Library/Application Support/Prism").path),
            "/system", "/bin", "/sbin", "/usr/bin", "/usr/sbin"
        ]
        for root in protectedSubtrees {
            let prefix = root + "/"
            if stdKey == root || stdKey.hasPrefix(prefix) || resolvedKey == root || resolvedKey.hasPrefix(prefix) {
                return true
            }
        }
        if let ws = workspacePath, !ws.isEmpty {
            let wsStdKey = normKey(ws)
            let wsResolvedKey = normKey(URL(fileURLWithPath: ws).resolvingSymlinksInPath().path)
            if stdKey == wsStdKey || resolvedKey == wsResolvedKey {
                return true
            }
        }
        return false
    }

    private static func filterSafeProposalPaths(
        _ rawPaths: [String],
        policy: AddonPermissionPolicy?,
        workspacePath: String?
    ) -> [String] {
        var result: [String] = []
        var seen = Set<String>()
        for raw in rawPaths {
            let std = URL(fileURLWithPath: (raw as NSString).expandingTildeInPath).standardizedFileURL.path
            guard !std.isEmpty else { continue }
            if isProtectedTrashTarget(std, workspacePath: workspacePath) { continue }
            if let policy, !policy.isPathAllowed(std) { continue }
            if seen.insert(std).inserted {
                result.append(std)
            }
        }
        return result
    }

    /// 从工具执行结果自动提取单轮可执行提案卡片（支持 `propose_file_action`、`scan_junk_candidates`、`find_duplicate_files`）
    public static func extractProposedActions(
        toolName: String,
        parsed: [String: Any],
        policy: AddonPermissionPolicy? = nil,
        workspacePath: String? = nil
    ) -> [AIProposedAction] {
        switch toolName {
        case "propose_file_action":
            guard let prop = parsed["proposal"] as? [String: Any],
                  let rawPaths = prop["paths"] as? [String] else { return [] }
            let paths = filterSafeProposalPaths(rawPaths, policy: policy, workspacePath: workspacePath)
            guard !paths.isEmpty else { return [] }
            let title = (prop["title"] as? String) ?? "清理 \(paths.count) 项"
            let reason = (prop["reason"] as? String) ?? "可安全移入废纸篓"
            let sizeText = prop["total_size_human"] as? String
            return [AIProposedAction(kind: .trashFiles, title: title, reason: reason, paths: paths, totalSizeText: sizeText)]

        case "scan_junk_candidates":
            guard let cands = parsed["candidates"] as? [[String: Any]], !cands.isEmpty else { return [] }
            let rawPaths = cands.compactMap { $0["path"] as? String }
            let paths = filterSafeProposalPaths(rawPaths, policy: policy, workspacePath: workspacePath)
            guard !paths.isEmpty else { return [] }
            let sizeText = parsed["total_reclaimable_human"] as? String
            return [AIProposedAction(
                kind: .trashFiles,
                title: "清理扫描到的 \(paths.count) 项垃圾/缓存",
                reason: "均移入 macOS 废纸篓，随时可还原",
                paths: paths,
                totalSizeText: sizeText
            )]

        case "find_duplicate_files":
            guard let groups = parsed["groups"] as? [[String: Any]], !groups.isEmpty else { return [] }
            // 每组重复文件严格保留排序后的第 1 份，仅提案清理其余冗余副本
            var rawRedundant: [String] = []
            for group in groups {
                if let files = group["files"] as? [String], files.count >= 2 {
                    rawRedundant.append(contentsOf: files.sorted().dropFirst())
                }
            }
            let redundantPaths = filterSafeProposalPaths(rawRedundant, policy: policy, workspacePath: workspacePath)
            guard !redundantPaths.isEmpty else { return [] }
            let sizeText = parsed["wasted_human"] as? String
            return [AIProposedAction(
                kind: .trashFiles,
                title: "清理 \(redundantPaths.count) 个重复副本（每组保留首份）",
                reason: "基于 SHA-256 精确哈希比对，仅移入废纸篓",
                paths: redundantPaths,
                totalSizeText: sizeText
            )]

        default:
            return []
        }
    }

    private static func encodeToolJSON(_ dict: [String: Any], ok: Bool) -> (ok: Bool, rawJSON: String, parsed: [String: Any]) {
        var d = dict
        d["ok"] = ok
        let data = (try? JSONSerialization.data(withJSONObject: d, options: [.sortedKeys])) ?? Data()
        let str = String(data: data, encoding: .utf8) ?? "{\"ok\":\(ok)}"
        return (ok, str, d)
    }

    private func executeNativeTrashFiles(
        arguments: [String: Any],
        currentDirectory: URL,
        policy: AddonPermissionPolicy,
        canWrite: Bool
    ) -> (ok: Bool, rawJSON: String, parsed: [String: Any]) {
        guard canWrite else {
            return Self.encodeToolJSON(["error": "权限拦截：当前为只读模式，禁止移入废纸篓。"], ok: false)
        }
        var rawPaths: [String] = []
        if let arr = arguments["paths"] as? [String] {
            rawPaths = arr
        } else if let s = arguments["paths"] as? String {
            rawPaths = [s]
        } else if let single = arguments["path"] as? String {
            rawPaths = [single]
        }
        guard !rawPaths.isEmpty else {
            return Self.encodeToolJSON(["error": "缺少要移入废纸篓的路径列表（paths）"], ok: false)
        }

        let fm = FileManager.default
        var trashed: [[String: String]] = []
        var errors: [String] = []
        for raw in rawPaths {
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { continue }
            let expanded = (trimmed as NSString).expandingTildeInPath
            let url: URL = expanded.hasPrefix("/")
                ? URL(fileURLWithPath: expanded).standardizedFileURL
                : currentDirectory.appendingPathComponent(expanded).standardizedFileURL
            guard policy.isPathAllowed(url.path) else {
                errors.append("权限拦截：\(url.path)")
                continue
            }
            guard !Self.isProtectedTrashTarget(url.path, workspacePath: currentDirectory.path) else {
                errors.append("系统/工作区根目录保护：\(url.path)")
                continue
            }
            guard FileOperationQueue.pathExistsNoFollow(url) else {
                errors.append("不存在：\(url.path)")
                continue
            }
            do {
                var resulting: NSURL?
                try fm.trashItem(at: url, resultingItemURL: &resulting)
                if let trashedURL = resulting as URL? {
                    FileLifecycleCoordinator.shared.emit(.moved(from: url, to: trashedURL))
                }
                trashed.append(["from": url.path, "trash": resulting?.path ?? ""])
            } catch {
                errors.append("\(url.path): \(error.localizedDescription)")
            }
        }
        let ok = !trashed.isEmpty || errors.isEmpty
        let msg = "已安全移入废纸篓 \(trashed.count) 项" + (errors.isEmpty ? "" : "（\(errors.count) 项失败）")
        return Self.encodeToolJSON([
            "trashed_count": trashed.count,
            "trashed": trashed,
            "errors": errors,
            "mutated": !trashed.isEmpty,
            "message": msg
        ], ok: ok)
    }

    private func executeNativeVisionToolIfMatched(
        toolName: String,
        arguments: [String: Any],
        currentDirectory: URL,
        policy: AddonPermissionPolicy,
        canWrite: Bool
    ) -> (ok: Bool, rawJSON: String, parsed: [String: Any])? {
        guard toolName == "vision_summarize_folder"
            || toolName == "vision_dry_run_classify"
            || toolName == "vision_apply_classify"
            || toolName == "vision_undo_classify" else {
            return nil
        }

        func encodeResp(_ dict: [String: Any], ok: Bool) -> (ok: Bool, rawJSON: String, parsed: [String: Any]) {
            Self.encodeToolJSON(dict, ok: ok)
        }

        let targetPath = (arguments["path"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        let targetDir: URL
        if let tp = targetPath, !tp.isEmpty {
            let expanded = (tp as NSString).expandingTildeInPath
            targetDir = expanded.hasPrefix("/")
                ? URL(fileURLWithPath: expanded).standardizedFileURL
                : currentDirectory.appendingPathComponent(expanded).standardizedFileURL
        } else {
            targetDir = currentDirectory.standardizedFileURL
        }
        guard policy.isPathAllowed(targetDir.path) else {
            return encodeResp(["error": "权限拦截：目标目录不在当前授权工作区范围内（\(targetDir.path)）"], ok: false)
        }

        switch toolName {
        case "vision_summarize_folder":
            let sampleCount = (arguments["sample_count"] as? Int) ?? 30
            let summary = SmartClassifyExecutor.summarizeFolder(directory: targetDir, sampleCount: sampleCount, ocrAccuracy: .fast)
            if let data = try? JSONEncoder().encode(summary),
               let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
                return encodeResp(obj, ok: true)
            }
            return encodeResp(["error": "生成视觉摘要失败"], ok: false)

        case "vision_dry_run_classify", "vision_apply_classify":
            let dryRun = (toolName == "vision_dry_run_classify")
            if !dryRun && !canWrite {
                return encodeResp(["error": "当前权限策略为只读，禁止移动文件"], ok: false)
            }
            let ruleSet: SmartClassifyRuleSet
            if let rawRules = arguments["rules_json"] as? String, !rawRules.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                guard let data = rawRules.data(using: .utf8),
                      let decoded = try? JSONDecoder().decode(SmartClassifyRuleSet.self, from: data) else {
                    return encodeResp(["error": "rules_json 格式无效，无法解析为 SmartClassifyRuleSet"], ok: false)
                }
                ruleSet = decoded
            } else {
                ruleSet = .genericDefault
            }
            let modeStr = ((arguments["mode"] as? String) ?? "auto").lowercased()
            let mode: SmartClassifyMode = (modeStr == "core") ? .coreOnly : ((modeStr == "zeroshot") ? .zeroShot : .hybrid)
            let t0 = Date()
            let plan = VisionAddonBridge.classifyDirectory(targetDirectory: targetDir, ruleSet: ruleSet, mode: mode, ocrAccuracy: .accurate)
            do {
                let res = try SmartClassifyExecutor.execute(plan: plan, baseDirectory: targetDir, ruleSet: ruleSet, dryRun: dryRun, elapsedSeconds: Date().timeIntervalSince(t0))
                if let data = try? JSONEncoder().encode(res),
                   let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
                    return encodeResp(obj, ok: true)
                }
                return encodeResp(["error": "编码执行结果失败"], ok: false)
            } catch {
                return encodeResp(["error": error.localizedDescription], ok: false)
            }

        case "vision_undo_classify":
            if !canWrite {
                return encodeResp(["error": "当前权限策略为只读，禁止还原文件"], ok: false)
            }
            let rawLog = (arguments["log_path"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
            let logURL: URL
            if let rl = rawLog, !rl.isEmpty {
                let expanded = (rl as NSString).expandingTildeInPath
                logURL = expanded.hasPrefix("/")
                    ? URL(fileURLWithPath: expanded).standardizedFileURL
                    : targetDir.appendingPathComponent(expanded).standardizedFileURL
            } else {
                logURL = targetDir.appendingPathComponent("move_log.json")
            }
            guard policy.isPathAllowed(logURL.path) else {
                return encodeResp(["error": "权限拦截：日志路径不在当前授权工作区范围内（\(logURL.path)）"], ok: false)
            }
            do {
                let res = try SmartClassifyExecutor.undo(logURL: logURL)
                return encodeResp([
                    "restored": res.restored,
                    "skipped": res.skipped,
                    "missing": res.missing,
                    "removedEmptyDirs": res.removedEmptyDirs
                ], ok: true)
            } catch {
                return encodeResp(["error": error.localizedDescription], ok: false)
            }

        default:
            return nil
        }
    }

    // MARK: - Built-in AI Auto-Plan Vision Categories (Multimodal Contact Sheet -> RuleSet JSON, Auto-Delete Temp Sheet)

    /// 从 AI 返回文本中提取并校验 SmartClassifyRuleSet JSON（兼容 Markdown ```json 代码块与前后说明文字）
    public static func extractRuleSetJSON(from rawText: String) -> SmartClassifyRuleSet? {
        var cleaned = rawText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleaned.isEmpty else { return nil }

        if let fenceStart = cleaned.range(of: "```json", options: .caseInsensitive) {
            cleaned = String(cleaned[fenceStart.upperBound...])
            if let fenceEnd = cleaned.range(of: "```") {
                cleaned = String(cleaned[..<fenceEnd.lowerBound])
            }
        } else if let fenceStart = cleaned.range(of: "```") {
            cleaned = String(cleaned[fenceStart.upperBound...])
            if let fenceEnd = cleaned.range(of: "```") {
                cleaned = String(cleaned[..<fenceEnd.lowerBound])
            }
        }

        guard let firstBrace = cleaned.firstIndex(of: "{"),
              let lastBrace = cleaned.lastIndex(of: "}"),
              firstBrace <= lastBrace else {
            return nil
        }
        let jsonSlice = String(cleaned[firstBrace...lastBrace])
        guard let data = jsonSlice.data(using: .utf8),
              var decoded = try? JSONDecoder().decode(SmartClassifyRuleSet.self, from: data) else {
            return nil
        }
        decoded.categories = decoded.categories.filter {
            !$0.categoryPath.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }
        guard !decoded.categories.isEmpty else { return nil }
        if decoded.reviewCategory.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            decoded.reviewCategory = SmartClassifyRuleSet.genericDefault.reviewCategory
        }
        if decoded.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            decoded.name = "AI 智能规划分类方案"
        }
        return Self.sanitizeAIGeneratedRuleSet(decoded)
    }

    /// 清洗 AI 生成的视觉分类规则：剔除高频英文停用词与纯温度/度数 OCR 噪声分支，
    /// 并将泛化 visionLabels 权重钳制在 <= 0.5，防止跨类误判。
    public static func sanitizeAIGeneratedRuleSet(_ ruleSet: SmartClassifyRuleSet) -> SmartClassifyRuleSet {
        let genericStopwords: Set<String> = [
            "you", "today", "yesterday", "info", "reply", "messages", "order",
            "home", "back", "next", "done", "save", "open", "edit", "view",
            "file", "help", "more", "less", "new", "all", "time", "date",
            "page", "menu", "text", "link", "post", "like", "send", "copy",
            "close", "share", "start", "stop", "play", "auto"
        ]
        let genericVisionLabels: Set<String> = [
            "document", "text", "screenshot", "screen", "computer", "monitor", "website", "webpage"
        ]
        let degreeRegex = try? NSRegularExpression(pattern: "^\\d{1,3}°[CFcf]?$")

        let cleanedCategories: [SmartClassifyCategoryRule] = ruleSet.categories.map { cat in
            let cleanedOCR: [SmartClassifyPatternRule] = cat.ocrRules.compactMap { rule in
                if rule.matchFilename {
                    return rule
                }
                let branches = SmartImageRuleScorer.splitTopLevelAlternatives(rule.pattern)
                let kept = branches.filter { raw in
                    let trimmed = raw.trimmingCharacters(in: .whitespaces)
                    guard !trimmed.isEmpty else { return false }
                    if genericStopwords.contains(trimmed.lowercased()) { return false }
                    if let re = degreeRegex {
                        let range = NSRange(trimmed.startIndex..<trimmed.endIndex, in: trimmed)
                        if re.firstMatch(in: trimmed, range: range) != nil { return false }
                    }
                    return true
                }
                guard !kept.isEmpty else { return nil }
                let joined = kept.joined(separator: "|")
                return SmartClassifyPatternRule(
                    pattern: joined,
                    weight: rule.weight,
                    tag: rule.tag,
                    matchFilename: rule.matchFilename
                )
            }

            var cleanedLabels: [String: Double] = [:]
            for (k, v) in cat.visionLabels {
                if genericVisionLabels.contains(k.lowercased()) {
                    cleanedLabels[k] = min(v, 0.5)
                } else {
                    cleanedLabels[k] = v
                }
            }

            return SmartClassifyCategoryRule(
                categoryPath: cat.categoryPath,
                ocrRules: cleanedOCR,
                visionLabels: cleanedLabels,
                visionPrompts: cat.visionPrompts,
                resolutionHints: cat.resolutionHints
            )
        }

        return SmartClassifyRuleSet(
            name: ruleSet.name,
            reviewCategory: ruleSet.reviewCategory,
            temporalWindowSeconds: ruleSet.temporalWindowSeconds,
            categories: cleanedCategories
        )
    }

    /// AI 视觉元素分析结果（含已有分类冲突检测与合并/复用建议）
    public struct SmartClassifyAIPlanResult: Sendable {
        public let ruleSet: SmartClassifyRuleSet
        public let detectedElements: [String]
        public let conflicts: [String]
        public let summary: String
        public let folderSuggestions: [SmartClassifyFolderSuggestion]

        public init(
            ruleSet: SmartClassifyRuleSet,
            detectedElements: [String] = [],
            conflicts: [String] = [],
            summary: String = "",
            folderSuggestions: [SmartClassifyFolderSuggestion] = []
        ) {
            self.ruleSet = ruleSet
            self.detectedElements = detectedElements
            self.conflicts = conflicts
            self.summary = summary
            self.folderSuggestions = folderSuggestions
        }
    }

    private struct RawAIPlanEnvelope: Decodable {
        let detectedElements: [String]?
        let conflicts: [String]?
        let summary: String?
        let folderSuggestions: [SmartClassifyFolderSuggestion]?
    }

    /// 让 AI 分析抽样拼图（存放在软件数据区，用完即删）+ 词频 + 已有子目录，规划分类方案并检测冲突
    public func autoPlanVisionCategories(
        for targetDirectory: URL,
        config: AIAgentConfig,
        existingCategories: [String] = [],
        sampleCount: Int = 24,
        onStatusUpdate: (@Sendable (String) -> Void)? = nil
    ) async throws -> SmartClassifyRuleSet {
        let res = try await autoPlanVisionCategoriesDetailed(
            for: targetDirectory,
            config: config,
            existingCategories: existingCategories,
            sampleCount: sampleCount,
            onStatusUpdate: onStatusUpdate
        )
        return res.ruleSet
    }

    public func autoPlanVisionCategoriesDetailed(
        for targetDirectory: URL,
        config: AIAgentConfig,
        existingCategories: [String] = [],
        folderInventory: [DirectorySubfolderInfo]? = nil,
        sampleCount: Int = 24,
        onStatusUpdate: (@Sendable (String) -> Void)? = nil
    ) async throws -> SmartClassifyAIPlanResult {
        guard config.hardKillSwitchEnabled else {
            throw AIAgentError.killSwitchEngaged
        }
        let isActualLoopback = Self.isLoopbackEndpoint(config.baseURL)
        let endpointScheme = URL(string: config.baseURL.trimmingCharacters(in: .whitespacesAndNewlines))?.scheme?.lowercased()
        if !isActualLoopback && endpointScheme != "https" {
            throw AIAgentError.httpError(403, L("安全拦截：非本机回环 AI 端点必须使用 HTTPS 传输", "Security block: Non-loopback AI endpoints must use HTTPS"))
        }
        let plugins = PluginManager.shared.reloadPlugins()
        if let addon = plugins.first(where: { $0.id == PrismBuiltInAIAddonInstaller.addonID }),
           !isActualLoopback && !addon.permissionPolicy.allowNetwork {
            throw AIAgentError.networkNotPermittedByPolicy
        }
        if !isActualLoopback && config.apiKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            throw AIAgentError.missingAPIKey
        }

        onStatusUpdate?("正在本地抽样准备视觉分析素材…")
        let summary = await Task.detached(priority: .userInitiated) {
            SmartClassifyExecutor.summarizeFolder(
                directory: targetDirectory,
                sampleCount: sampleCount,
                ocrAccuracy: .fast
            )
        }.value

        defer {
            if let sheetPath = summary.contactSheetPath {
                VisionAddonBridge.deleteTempContactSheet(at: URL(fileURLWithPath: sheetPath))
            }
        }

        guard summary.totalImages > 0 else {
            throw NSError(domain: "AIAgentOrchestrator", code: 201, userInfo: [NSLocalizedDescriptionKey: "当前目录根目录没有待分类的图片"])
        }

        let resText = summary.resolutionTop.compactMap { $0.first.map { "\($0.key)(\($0.value))" } }.joined(separator: ", ")
        let labelText = summary.topVisionLabels.compactMap { $0.first.map { "\($0.key)(\($0.value))" } }.joined(separator: ", ")
        let wordText = summary.topOCRKeywords.compactMap { $0.first.map { "\($0.key)(\($0.value))" } }.joined(separator: ", ")
        let inventory = folderInventory ?? VisionAddonBridge.listAllSubfoldersInventory(in: targetDirectory)
        let existingBlock: String
        if !inventory.isEmpty {
            existingBlock = inventory.map { info in
                let tag = info.isTopLevelAdHoc ? " [根目录独立文件夹]" : ""
                return "- \(info.relativePath)（\(info.imageCount) 张）\(tag)"
            }.joined(separator: "\n")
        } else if !existingCategories.isEmpty {
            existingBlock = existingCategories.map { "- \($0)" }.joined(separator: "\n")
        } else {
            existingBlock = "（当前目录尚无任何子目录）"
        }

        let instruction = """
        你正在为 macOS 文件管理器 Prism 分析图片/截图目录的画面元素，并规划离线视觉分类规则与目录治理方案。
        目录共 \(summary.totalImages) 张未分类图片（抽样 \(summary.sampledCount) 张制成拼图）。
        高频分辨率：\(resText.isEmpty ? "无" : resText)
        常见画面标签：\(labelText.isEmpty ? "无" : labelText)
        高频 OCR 关键词：\(wordText.isEmpty ? "无" : wordText)

        当前目录中**所有已存在的子文件夹**（包括用户随手建立的独立文件夹与空目录）如下：
        \(existingBlock)

        请仔细结合拼图画面、统计信息与当前全部子文件夹：
        1. 将当前目录的散图与所有已有子文件夹共同视为本目录的元素体系，识别主要元素类型（填入 detectedElements）。
        2. 严格比对已有分类：如果某类内容与已有规范目录语义重合或相近，**直接复用已有 categoryPath，绝不要另建同义重复目录**；并在 conflicts 数组用简短中文说明复用情况。
        3. 审查用户随手建立的独立文件夹（标注了 [根目录独立文件夹] 或明显与其他目录语义重复的目录），在 folderSuggestions 中给出整理建议（如无需整理则留空数组 []）：
           - action="merge"：与已有目录元素高度重合，建议把 sourcePath 合并进 targetPath（同时合并规则）。
           - action="reparent"：属于某个已有大类的子题材，建议把 sourcePath 归位移动到 targetPath（例如 01_游戏截图/某游戏）。
           - action="promote"：代表一个独立的新题材或新大类，保留 sourcePath/targetPath 并直接为它在 categories 中生成完整 OCR 与英文 visionPrompts 规则。
        4. 仅对已有分类确实无法覆盖的新元素，才创建新的一级/二级中文分类路径。

        **只返回一个严格合法的 JSON 对象**（不要额外解释）：
        {
          "name": "AI 元素分析方案",
          "version": "1.0",
          "reviewCategory": "06_系统界面与待复核/02_待人工复核",
          "temporalWindowSeconds": 300,
          "detectedElements": ["元素1", "元素2"],
          "conflicts": ["重叠/复用说明（无冲突可留空数组）"],
          "folderSuggestions": [
            {"action": "merge", "sourcePath": "随手建的重复目录", "targetPath": "01_大类/01_规范子类", "reason": "简短说明原因"}
          ],
          "summary": "一句话总结发现了哪些类型、复用或新增了几个分类，以及是否有随手目录建议整理",
          "categories": [
            {
              "categoryPath": "01_大类/01_子类",
              "ocrRules": [{"pattern": "关键词1|关键词2", "weight": 8.0, "tag": "kw", "matchFilename": false}],
              "visionLabels": {"illustrations": 4.5},
              "visionPrompts": ["concise English visual description for SigLIP 2 zero-shot matching"]
            }
          ]
        }
        要求：
        1. 每个分类提供 2~3 条精准英文 visionPrompts（供 SigLIP 2 离线零样本匹配）。
        2. ocrRules 的 pattern 必须是合法正则；严禁包含高频通用英文词（如 you、today、yesterday、info、reply、messages、order、home、page、menu 等）、纯温度/度数（如 0°、20°C）、单张表情包短句、常见浏览器兼容性提示，以及容易出现在通用系统菜单栏或书签栏的宽泛单词；每个分类只写严格属于本类的专属词（例如订单类只写 Order Detail/Order Number/Receipt，系统弹窗类只写 Get Info/Shared Albums/Export Results，严禁跨类混放）；长度 <= 4 的英文缩写（如 UR、SSR、UI 等）必须加 \\b 词边界（例如 \\bUR\\b）。
        3. visionLabels 严禁给泛化标签（document、text、screenshot、screen、computer、monitor、website、webpage）分配 > 0.5 的高权重，避免抢占游戏/网页/代码截图。
        4. 严格复用已有 categoryPath 原名，不要造同义重复分类树。
        5. 严禁输出 JSON 以外的内容。
        """

        var userContentParts: [[String: Any]] = [
            ["type": "text", "text": instruction]
        ]
        if let sheetPath = summary.contactSheetPath,
           let jpegData = try? Data(contentsOf: URL(fileURLWithPath: sheetPath)),
           !jpegData.isEmpty {
            let b64 = jpegData.base64EncodedString()
            userContentParts.append([
                "type": "image_url",
                "image_url": ["url": "data:image/jpeg;base64,\(b64)"]
            ])
        }

        let messages: [[String: Any]] = [
            ["role": "system", "content": "你是精准的图像元素分析与分类架构师，只输出严格符合要求的 JSON。"],
            ["role": "user", "content": userContentParts]
        ]

        onStatusUpdate?("正在连接 \(config.model) 分析画面元素…")
        let responseJSON = try await sendOpenAICompatibleRequest(
            messages: messages,
            tools: [],
            config: config,
            rateLimiter: .shared,
            enforceTurnCooldown: false,
            timeoutInterval: 3600,
            onStatusUpdate: onStatusUpdate
        )

        guard let choices = responseJSON["choices"] as? [[String: Any]],
              let firstChoice = choices.first,
              let messageObj = firstChoice["message"] as? [String: Any],
              let content = messageObj["content"] as? String else {
            throw AIAgentError.emptyResponse
        }

        let extracted = AIContextCompactor.extractReasoningAndReply(content: content, reasoningField: nil)
        guard let ruleSet = Self.extractRuleSetJSON(from: extracted.reply) ?? Self.extractRuleSetJSON(from: content) else {
            throw NSError(
                domain: "AIAgentOrchestrator",
                code: 202,
                userInfo: [NSLocalizedDescriptionKey: "AI 返回的内容未能解析为有效分类规则 JSON，请检查所选模型是否支持多模态看图或重试。"]
            )
        }

        var rawEnvelope: RawAIPlanEnvelope?
        let candidateText = extracted.reply.isEmpty ? content : extracted.reply
        if let s = candidateText.firstIndex(of: "{"), let e = candidateText.lastIndex(of: "}"), s <= e,
           let jsonData = String(candidateText[s...e]).data(using: .utf8) {
            rawEnvelope = try? JSONDecoder().decode(RawAIPlanEnvelope.self, from: jsonData)
        }
        return SmartClassifyAIPlanResult(
            ruleSet: ruleSet,
            detectedElements: rawEnvelope?.detectedElements ?? [],
            conflicts: rawEnvelope?.conflicts ?? [],
            summary: rawEnvelope?.summary ?? "已识别 \(ruleSet.categories.count) 个分类",
            folderSuggestions: rawEnvelope?.folderSuggestions ?? []
        )
    }
}
