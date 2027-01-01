import Foundation

// MARK: - Agent Harness Data Models (Sessions, Collapsible Thinking, Tool Traces, Token Compaction, Custom Skills)

public struct AIToolTraceItem: Codable, Equatable, Sendable {
    public let toolName: String
    public let summary: String
    public let ok: Bool

    public init(toolName: String, summary: String, ok: Bool) {
        self.toolName = toolName
        self.summary = summary
        self.ok = ok
    }
}

public enum AIProposedActionKind: String, Codable, Equatable, Sendable {
    case trashFiles = "trash_files"
}

public struct AIProposedAction: Codable, Identifiable, Equatable, Sendable {
    public let id: UUID
    public var kind: AIProposedActionKind
    public var title: String
    public var reason: String
    public var paths: [String]
    public var totalSizeText: String?
    public var isExecuted: Bool
    public var isDismissed: Bool

    public init(
        id: UUID = UUID(),
        kind: AIProposedActionKind = .trashFiles,
        title: String,
        reason: String,
        paths: [String],
        totalSizeText: String? = nil,
        isExecuted: Bool = false,
        isDismissed: Bool = false
    ) {
        self.id = id
        self.kind = kind
        self.title = title
        self.reason = reason
        self.paths = paths
        self.totalSizeText = totalSizeText
        self.isExecuted = isExecuted
        self.isDismissed = isDismissed
    }
}

public struct AIHarnessMessage: Codable, Identifiable, Equatable, Sendable {
    public let id: UUID
    public var role: String          // "user" | "assistant" | "system"
    public var content: String
    /// 实际发送给 API 的完整文本（如带 `[当前工作区：…]` 头与 `@skill` 注入），用于跨轮回放保持 Prompt Cache 前缀逐字节一致；UI 仍展示干净的 `content`
    public var apiContent: String?
    public var reasoning: String?    // 可折叠思考链内容
    public var toolSteps: [AIToolTraceItem]
    public var proposedActions: [AIProposedAction]
    public var modelName: String?
    public var tokenMeta: String?
    public var timestamp: Date

    public init(
        id: UUID = UUID(),
        role: String,
        content: String,
        apiContent: String? = nil,
        reasoning: String? = nil,
        toolSteps: [AIToolTraceItem] = [],
        proposedActions: [AIProposedAction] = [],
        modelName: String? = nil,
        tokenMeta: String? = nil,
        timestamp: Date = Date()
    ) {
        self.id = id
        self.role = role
        self.content = content
        self.apiContent = apiContent
        self.reasoning = reasoning
        self.toolSteps = toolSteps
        self.proposedActions = proposedActions
        self.modelName = modelName
        self.tokenMeta = tokenMeta
        self.timestamp = timestamp
    }

    private enum CodingKeys: String, CodingKey {
        case id, role, content, apiContent, reasoning, toolSteps, proposedActions, modelName, tokenMeta, timestamp
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.id = try c.decodeIfPresent(UUID.self, forKey: .id) ?? UUID()
        self.role = try c.decode(String.self, forKey: .role)
        self.content = try c.decode(String.self, forKey: .content)
        self.apiContent = try c.decodeIfPresent(String.self, forKey: .apiContent)
        self.reasoning = try c.decodeIfPresent(String.self, forKey: .reasoning)
        self.toolSteps = try c.decodeIfPresent([AIToolTraceItem].self, forKey: .toolSteps) ?? []
        self.proposedActions = try c.decodeIfPresent([AIProposedAction].self, forKey: .proposedActions) ?? []
        self.modelName = try c.decodeIfPresent(String.self, forKey: .modelName)
        self.tokenMeta = try c.decodeIfPresent(String.self, forKey: .tokenMeta)
        self.timestamp = try c.decodeIfPresent(Date.self, forKey: .timestamp) ?? Date()
    }
}

public struct AIHarnessSession: Codable, Identifiable, Equatable, Sendable {
    public let id: UUID
    public var title: String
    public var workspacePath: String
    public var isPinned: Bool
    public var isEphemeral: Bool
    public var enabledSkillIDs: [String]
    public var messages: [AIHarnessMessage]
    public var promptTokens: Int
    public var completionTokens: Int
    public var totalTokens: Int
    public var cachedPromptTokens: Int
    public var estimatedCostUSD: Double?
    public var lastPromptTokens: Int
    public var lastCachedPromptTokens: Int
    public var createdAt: Date
    public var updatedAt: Date

    public init(
        id: UUID = UUID(),
        title: String = L("新对话", "New Chat"),
        workspacePath: String,
        isPinned: Bool = false,
        isEphemeral: Bool = false,
        enabledSkillIDs: [String] = ["file_search", "junk_cleanup", "batch_organize", "addon_builder"],
        messages: [AIHarnessMessage] = [],
        promptTokens: Int = 0,
        completionTokens: Int = 0,
        totalTokens: Int = 0,
        cachedPromptTokens: Int = 0,
        estimatedCostUSD: Double? = nil,
        lastPromptTokens: Int = 0,
        lastCachedPromptTokens: Int = 0,
        createdAt: Date = Date(),
        updatedAt: Date = Date()
    ) {
        self.id = id
        self.title = title
        self.workspacePath = workspacePath
        self.isPinned = isPinned
        self.isEphemeral = isEphemeral
        self.enabledSkillIDs = enabledSkillIDs
        self.messages = messages
        self.promptTokens = promptTokens
        self.completionTokens = completionTokens
        self.totalTokens = totalTokens
        self.cachedPromptTokens = cachedPromptTokens
        self.estimatedCostUSD = estimatedCostUSD
        self.lastPromptTokens = lastPromptTokens
        self.lastCachedPromptTokens = lastCachedPromptTokens
        self.createdAt = createdAt
        self.updatedAt = updatedAt
    }

    private enum CodingKeys: String, CodingKey {
        case id, title, workspacePath, isPinned, isEphemeral, enabledSkillIDs, messages
        case promptTokens, completionTokens, totalTokens, cachedPromptTokens, estimatedCostUSD
        case lastPromptTokens, lastCachedPromptTokens, createdAt, updatedAt
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.id = try c.decodeIfPresent(UUID.self, forKey: .id) ?? UUID()
        self.title = try c.decodeIfPresent(String.self, forKey: .title) ?? L("新对话", "New Chat")
        self.workspacePath = try c.decode(String.self, forKey: .workspacePath)
        self.isPinned = try c.decodeIfPresent(Bool.self, forKey: .isPinned) ?? false
        self.isEphemeral = try c.decodeIfPresent(Bool.self, forKey: .isEphemeral) ?? false
        self.enabledSkillIDs = try c.decodeIfPresent([String].self, forKey: .enabledSkillIDs) ?? ["file_search", "junk_cleanup", "batch_organize", "addon_builder"]
        self.messages = try c.decodeIfPresent([AIHarnessMessage].self, forKey: .messages) ?? []
        self.promptTokens = try c.decodeIfPresent(Int.self, forKey: .promptTokens) ?? 0
        self.completionTokens = try c.decodeIfPresent(Int.self, forKey: .completionTokens) ?? 0
        self.totalTokens = try c.decodeIfPresent(Int.self, forKey: .totalTokens) ?? 0
        self.cachedPromptTokens = try c.decodeIfPresent(Int.self, forKey: .cachedPromptTokens) ?? 0
        self.estimatedCostUSD = try c.decodeIfPresent(Double.self, forKey: .estimatedCostUSD)
        self.lastPromptTokens = try c.decodeIfPresent(Int.self, forKey: .lastPromptTokens) ?? 0
        self.lastCachedPromptTokens = try c.decodeIfPresent(Int.self, forKey: .lastCachedPromptTokens) ?? 0
        self.createdAt = try c.decodeIfPresent(Date.self, forKey: .createdAt) ?? Date()
        self.updatedAt = try c.decodeIfPresent(Date.self, forKey: .updatedAt) ?? Date()
    }

    public var workspaceURL: URL {
        URL(fileURLWithPath: workspacePath, isDirectory: true)
    }

    public var workspaceDisplayName: String {
        let name = workspaceURL.lastPathComponent
        return name.isEmpty ? workspacePath : name
    }

    /// 供 API 发送的上下文消息对（清空 messages 即彻底清零上下文；优先回放 `apiContent` 保持跨轮 Prompt Cache 前缀逐字节一致）
    public var apiHistoryPairs: [(role: String, content: String)] {
        messages.compactMap { msg in
            guard msg.role == "user" || msg.role == "assistant" else { return nil }
            let raw = msg.apiContent ?? msg.content
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { return nil }
            return (role: msg.role, content: trimmed)
        }
    }

    /// 自动根据首条用户消息生成简洁标题
    public mutating func autoTitleIfNeeded() {
        guard title == "新对话" || title == "临时对话" || title == "New Chat" || title == "Temporary Chat" || title.isEmpty else { return }
        if let firstUser = messages.first(where: { $0.role == "user" }) {
            let clean = firstUser.content
                .replacingOccurrences(of: "\n", with: " ")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            if !clean.isEmpty {
                title = clean.count > 22 ? String(clean.prefix(22)) + "…" : clean
            }
        }
    }
}

// MARK: - Persistent Session Store (Multi-Window Sync, Pinning, Batch Delete, Ephemeral Isolation)

public final class AIHarnessSessionStore: @unchecked Sendable {
    public static let shared = AIHarnessSessionStore()
    public static let didChangeNotification = Notification.Name("com.nickel9740.prism.aiHarnessSessionsDidChange")

    private let lock = NSLock()
    private let customFileURL: URL?
    private let vault: PrismCryptoVault

    public init(customFileURL: URL? = nil, vault: PrismCryptoVault = .shared) {
        self.customFileURL = customFileURL
        self.vault = vault
    }

    public var storeFileURL: URL {
        if let customFileURL { return customFileURL }
        let dir = ThemeConfig.dataContainerDirectoryURL
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.appendingPathComponent("ai_harness_sessions.json")
    }

    public static let vaultAADContext = "ai_harness_sessions"

    private var _lastStorageError: String?
    public var lastStorageError: String? {
        lock.lock()
        defer { lock.unlock() }
        return _lastStorageError
    }

    /// 严格读取：仅当文件不存在时返回空数组；遇到损坏/解密失败/密钥错误时抛出异常，严禁调用方将空列表覆写回磁盘
    private func readSessionsLockedStrict() throws -> [AIHarnessSession] {
        do {
            let decoded = try vault.readDecryptedJSON(
                [AIHarnessSession].self,
                from: storeFileURL,
                addonID: PrismBuiltInAIAddonInstaller.addonID,
                aadContext: Self.vaultAADContext,
                autoMigratePlaintext: false,
                allowLegacyPlaintext: false,
                allowLegacyV1: true
            )
            _lastStorageError = nil
            return decoded
        } catch PrismCryptoVault.VaultError.fileNotFound {
            _lastStorageError = nil
            return []
        } catch {
            _lastStorageError = error.localizedDescription
            throw error
        }
    }

    public func loadSessions() -> [AIHarnessSession] {
        lock.lock()
        let decoded = (try? readSessionsLockedStrict()) ?? []
        lock.unlock()
        return Self.sorted(decoded.filter { !$0.isEphemeral })
    }

    @discardableResult
    private func writeSessionsLocked(_ sessions: [AIHarnessSession]) -> Bool {
        let persistent = Self.sorted(sessions.filter { !$0.isEphemeral })
        do {
            try vault.writeEncryptedJSON(
                persistent,
                to: storeFileURL,
                addonID: PrismBuiltInAIAddonInstaller.addonID,
                aadContext: Self.vaultAADContext
            )
            _lastStorageError = nil
            return true
        } catch {
            _lastStorageError = error.localizedDescription
            return false
        }
    }

    private static func sorted(_ list: [AIHarnessSession]) -> [AIHarnessSession] {
        list.sorted { a, b in
            if a.isPinned != b.isPinned { return a.isPinned }
            return a.updatedAt > b.updatedAt
        }
    }

    /// 保存或更新会话；若会话标记为 `isEphemeral`，则绝不落盘并从磁盘移除旧记录。
    /// 只读保护：若现有会话文件解密/解码失败，则拒绝覆写磁盘，防止历史会话被清空。
    @discardableResult
    public func saveSession(_ session: AIHarnessSession) -> Bool {
        lock.lock()
        guard var list = try? readSessionsLockedStrict() else {
            lock.unlock()
            return false
        }
        if session.isEphemeral {
            list.removeAll { $0.id == session.id }
        } else {
            if let idx = list.firstIndex(where: { $0.id == session.id }) {
                list[idx] = session
            } else {
                list.append(session)
            }
        }
        let ok = writeSessionsLocked(list)
        lock.unlock()
        if ok {
            NotificationCenter.default.post(name: Self.didChangeNotification, object: nil)
        }
        return ok
    }

    public func session(id: UUID) -> AIHarnessSession? {
        loadSessions().first { $0.id == id }
    }

    public func togglePin(id: UUID) {
        lock.lock()
        guard var list = try? readSessionsLockedStrict() else {
            lock.unlock()
            return
        }
        var ok = false
        if let idx = list.firstIndex(where: { $0.id == id }) {
            list[idx].isPinned.toggle()
            ok = writeSessionsLocked(list)
        }
        lock.unlock()
        if ok {
            NotificationCenter.default.post(name: Self.didChangeNotification, object: nil)
        }
    }

    public func renameSession(id: UUID, newTitle: String) {
        let trimmed = newTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        lock.lock()
        guard var list = try? readSessionsLockedStrict() else {
            lock.unlock()
            return
        }
        var ok = false
        if let idx = list.firstIndex(where: { $0.id == id }) {
            list[idx].title = trimmed
            list[idx].updatedAt = Date()
            ok = writeSessionsLocked(list)
        }
        lock.unlock()
        if ok {
            NotificationCenter.default.post(name: Self.didChangeNotification, object: nil)
        }
    }

    /// 批量删除指定 ID 列表的会话
    @discardableResult
    public func deleteSessions(ids: Set<UUID>) -> Int {
        guard !ids.isEmpty else { return 0 }
        lock.lock()
        guard var list = try? readSessionsLockedStrict() else {
            lock.unlock()
            return 0
        }
        let before = list.count
        list.removeAll { ids.contains($0.id) }
        let removed = before - list.count
        var ok = false
        if removed > 0 {
            ok = writeSessionsLocked(list)
        }
        lock.unlock()
        if removed > 0 && ok {
            NotificationCenter.default.post(name: Self.didChangeNotification, object: nil)
        }
        return ok ? removed : 0
    }

    /// 一键清空所有未置顶历史会话（置顶会话受保护）
    @discardableResult
    public func deleteAllUnpinned() -> Int {
        lock.lock()
        guard var list = try? readSessionsLockedStrict() else {
            lock.unlock()
            return 0
        }
        let before = list.count
        list.removeAll { !$0.isPinned }
        let removed = before - list.count
        var ok = false
        if removed > 0 {
            ok = writeSessionsLocked(list)
        }
        lock.unlock()
        if removed > 0 && ok {
            NotificationCenter.default.post(name: Self.didChangeNotification, object: nil)
        }
        return ok ? removed : 0
    }
}

// MARK: - Token-Efficient Context Compactor & Reasoning Extractor

public enum AIContextCompactor {
    /// 快速中英混合 Token 估算（CJK 字符按 ~1.35 字/tok，ASCII 按 ~4 字符/tok）
    public static func estimateTokens(_ text: String) -> Int {
        guard !text.isEmpty else { return 0 }
        var asciiCount = 0
        var nonAsciiCount = 0
        for scalar in text.unicodeScalars {
            if scalar.value < 128 {
                asciiCount += 1
            } else {
                nonAsciiCount += 1
            }
        }
        let est = Double(asciiCount) / 4.0 + Double(nonAsciiCount) / 1.35
        return max(1, Int(ceil(est)))
    }

    /// 提取模型思考链：兼容 OpenAI `reasoning_content` / `reasoning` 字段以及正文内 `<think>...</think>` 标签
    public static func extractReasoningAndReply(
        content: String,
        reasoningField: String?
    ) -> (reply: String, reasoning: String?) {
        var collectedReasoning: [String] = []
        if let rf = reasoningField?.trimmingCharacters(in: .whitespacesAndNewlines), !rf.isEmpty {
            collectedReasoning.append(rf)
        }

        var working = content
        let tagPairs: [(String, String)] = [
            ("<think>", "</think>"),
            ("<reasoning>", "</reasoning>")
        ]
        for (openTag, closeTag) in tagPairs {
            while let startRange = working.range(of: openTag, options: .caseInsensitive) {
                if let endRange = working.range(of: closeTag, options: .caseInsensitive, range: startRange.upperBound..<working.endIndex) {
                    let inner = String(working[startRange.upperBound..<endRange.lowerBound])
                        .trimmingCharacters(in: .whitespacesAndNewlines)
                    if !inner.isEmpty {
                        collectedReasoning.append(inner)
                    }
                    working.removeSubrange(startRange.lowerBound..<endRange.upperBound)
                } else {
                    break
                }
            }
        }

        let cleanReply = working.trimmingCharacters(in: .whitespacesAndNewlines)
        let mergedReasoning = collectedReasoning.isEmpty ? nil : collectedReasoning.joined(separator: "\n\n")
        return (reply: cleanReply, reasoning: mergedReasoning)
    }

    /// 压缩过长工具输出，保留头尾关键信息与截断提示，显著降低多步工具调用的 Token 消耗
    public static func compactToolOutput(_ rawJSON: String, maxChars: Int = 6000) -> String {
        guard rawJSON.count > maxChars, maxChars >= 400 else { return rawJSON }
        let headLen = Int(Double(maxChars) * 0.72)
        let tailLen = maxChars - headLen - 80
        let head = String(rawJSON.prefix(headLen))
        let tail = tailLen > 0 ? String(rawJSON.suffix(tailLen)) : ""
        let omitted = rawJSON.count - headLen - max(0, tailLen)
        return "\(head)\n…[\(L("已压缩省略 \(omitted) 字符以节省 Token", "Compacted \(omitted) chars to save tokens"))]…\n\(tail)"
    }

    /// 按预算压缩多轮历史上下文：采用固定单条上限（不随窗口滑动改写旧消息，确保 Prompt Cache 前缀稳定），超出总预算时仅丢弃最旧轮次
    public static func compactHistory(
        _ history: [(role: String, content: String)],
        maxHistoryTokens: Int = 6000
    ) -> (messages: [(role: String, content: String)], compactedCount: Int, estimatedTokens: Int) {
        guard !history.isEmpty else { return ([], 0, 0) }
        let stableCharCap = 2400

        var processed: [(role: String, content: String)] = []
        var compactedCount = 0

        for item in history {
            if item.content.count > stableCharCap {
                let head = String(item.content.prefix(stableCharCap - 60))
                let compacted = "\(head)…[\(L("已压缩 \(item.content.count - (stableCharCap - 60)) 字", "Compacted \(item.content.count - (stableCharCap - 60)) chars"))]"
                processed.append((role: item.role, content: compacted))
                compactedCount += 1
            } else {
                processed.append(item)
            }
        }

        // 从最新往最旧累加，严格控制在 maxHistoryTokens 以内
        var keptReversed: [(role: String, content: String)] = []
        var usedTokens = 0
        for item in processed.reversed() {
            let cost = estimateTokens(item.content) + 6
            if usedTokens + cost > maxHistoryTokens && !keptReversed.isEmpty {
                compactedCount += 1
                continue
            }
            keptReversed.append(item)
            usedTokens += cost
        }

        let finalList = Array(keptReversed.reversed())
        return (messages: finalList, compactedCount: compactedCount, estimatedTokens: usedTokens)
    }

    /// 一键手动压缩当前会话历史（保留最近 2 轮完整，更早轮次浓缩为要点，释放大量上下文 Token）
    public static func compactSessionMessages(_ messages: [AIHarnessMessage]) -> [AIHarnessMessage] {
        guard messages.count > 4 else { return messages }
        let keepTail = 4
        let older = messages.prefix(messages.count - keepTail)
        let recent = Array(messages.suffix(keepTail))

        var summaryLines: [String] = [L("[已自动压缩前 \(older.count) 条历史对话以节省 Token]", "[Auto-compacted \(older.count) earlier messages to save tokens]")]
        for msg in older {
            let tag = msg.role == "user" ? L("用户", "User") : (msg.role == "assistant" ? L("助手", "Assistant") : L("系统", "System"))
            let flat = msg.content.replacingOccurrences(of: "\n", with: " ").trimmingCharacters(in: .whitespacesAndNewlines)
            let snippet = flat.count > 120 ? String(flat.prefix(120)) + "…" : flat
            if !snippet.isEmpty {
                summaryLines.append("- \(tag)：\(snippet)")
            }
        }
        let digestMsg = AIHarnessMessage(
            role: "assistant",
            content: summaryLines.joined(separator: "\n"),
            modelName: L("上下文压缩器", "Context Compactor")
        )
        return [digestMsg] + recent
    }
}

// MARK: - Installable Custom Skill Store

public struct AICustomSkill: Codable, Identifiable, Equatable, Sendable {
    public let id: String
    public let name: String
    public let description: String
    public let content: String
    public let isBuiltIn: Bool
    public let filePath: String?

    public init(
        id: String,
        name: String,
        description: String,
        content: String,
        isBuiltIn: Bool,
        filePath: String? = nil
    ) {
        self.id = id
        self.name = name
        self.description = description
        self.content = content
        self.isBuiltIn = isBuiltIn
        self.filePath = filePath
    }
}

public final class AICustomSkillStore: @unchecked Sendable {
    public static let shared = AICustomSkillStore()
    public static let didChangeNotification = Notification.Name("com.nickel9740.prism.aiSkillsDidChange")

    private let customDirURL: URL?

    public init(customDirURL: URL? = nil) {
        self.customDirURL = customDirURL
    }

    public var skillsDirectoryURL: URL {
        if let customDirURL {
            try? FileManager.default.createDirectory(at: customDirURL, withIntermediateDirectories: true)
            return customDirURL
        }
        let dir = ThemeConfig.dataContainerDirectoryURL.appendingPathComponent("AI_Skills", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    /// 列出全部可用 Skill（内置 5 项 + 用户安装的自定义 Skill）
    public func allAvailableSkills(addonDirectory: String? = nil) -> [AICustomSkill] {
        var result: [AICustomSkill] = []
        let builtInMeta: [(id: String, name: String, desc: String)] = [
            ("file_search", L("文件检索", "File Search"), L("列出目录、按关键词/后缀/大小检索与全文 grep", "List directories, search by keyword/extension/size, and grep contents")),
            ("junk_cleanup", L("垃圾扫描", "Junk Scan"), L("安全识别缓存/临时文件并通过废纸篓清理", "Safely detect caches/temp files and move them to Trash")),
            ("batch_organize", L("批量整理", "Batch Organize"), L("新建目录、批量移动/重命名/归档当前工作区", "Create folders and batch move, rename, or archive workspace files")),
            ("addon_builder", L("本地 Addon 开发", "Local Addon Builder"), L("按需原地编写并安装新的 Prism Addon", "Write and install local Prism Addons on demand")),
            ("vision_organizer", L("视觉智能整理", "Vision Organizer"), L("离线抽样视觉分析、试跑分类预览与一键应用/撤销", "Offline visual sampling, dry-run classification preview, and one-click apply/undo"))
        ]

        let resolvedAddonDir: String? = addonDirectory
            ?? PluginManager.shared.plugin(id: PrismBuiltInAIAddonInstaller.addonID, includeDisabled: true)?.directoryPath

        for meta in builtInMeta {
            var body = ""
            if let dir = resolvedAddonDir {
                let p = URL(fileURLWithPath: dir).appendingPathComponent("skills/\(meta.id).md")
                body = (try? String(contentsOf: p, encoding: .utf8)) ?? ""
            }
            result.append(AICustomSkill(
                id: meta.id,
                name: meta.name,
                description: meta.desc,
                content: body,
                isBuiltIn: true,
                filePath: nil
            ))
        }

        // 扫描用户自定义安装的 Skills（支持单 .md 文件或包含 SKILL.md 的子目录）
        let fm = FileManager.default
        let dir = skillsDirectoryURL
        if let entries = try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: [.isDirectoryKey], options: [.skipsHiddenFiles]) {
            let sorted = entries.sorted { $0.lastPathComponent.localizedCaseInsensitiveCompare($1.lastPathComponent) == .orderedAscending }
            for entry in sorted {
                let isDir = (try? entry.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) ?? false
                let mdURL: URL?
                if isDir {
                    let skillMD = entry.appendingPathComponent("SKILL.md")
                    mdURL = fm.fileExists(atPath: skillMD.path) ? skillMD : nil
                } else if entry.pathExtension.lowercased() == "md" {
                    mdURL = entry
                } else {
                    mdURL = nil
                }
                guard let fileURL = mdURL,
                      let raw = try? String(contentsOf: fileURL, encoding: .utf8) else { continue }
                let parsed = Self.parseSkillMarkdown(raw, fallbackID: entry.deletingPathExtension().lastPathComponent)
                result.append(AICustomSkill(
                    id: "custom:\(parsed.id)",
                    name: parsed.name,
                    description: parsed.description,
                    content: parsed.body,
                    isBuiltIn: false,
                    filePath: entry.path
                ))
            }
        }
        return result
    }

    /// 从本地 `.md` 文件或包含 `SKILL.md` 的文件夹安装自定义 Skill
    @discardableResult
    public func installSkill(from sourceURL: URL) throws -> AICustomSkill {
        let fm = FileManager.default
        var isDir: ObjCBool = false
        guard fm.fileExists(atPath: sourceURL.path, isDirectory: &isDir) else {
            throw NSError(domain: "PrismAISkill", code: 1, userInfo: [NSLocalizedDescriptionKey: L("找不到所选文件或文件夹", "Selected file or folder not found")])
        }

        let mdURL: URL
        if isDir.boolValue {
            let candidate = sourceURL.appendingPathComponent("SKILL.md")
            guard fm.fileExists(atPath: candidate.path) else {
                throw NSError(domain: "PrismAISkill", code: 2, userInfo: [NSLocalizedDescriptionKey: L("所选文件夹中未找到 SKILL.md", "SKILL.md not found in the selected folder")])
            }
            mdURL = candidate
        } else {
            guard sourceURL.pathExtension.lowercased() == "md" || sourceURL.pathExtension.lowercased() == "txt" else {
                throw NSError(domain: "PrismAISkill", code: 3, userInfo: [NSLocalizedDescriptionKey: L("仅支持导入 .md / SKILL.md 或包含 SKILL.md 的文件夹", "Only .md / SKILL.md files or folders containing SKILL.md are supported")])
            }
            mdURL = sourceURL
        }

        let raw = try String(contentsOf: mdURL, encoding: .utf8)
        let parsed = Self.parseSkillMarkdown(raw, fallbackID: sourceURL.deletingPathExtension().lastPathComponent)
        // 严格清洗并校验自定义 Skill 目录名，防止 "." / ".." 清空整个 AI_Skills 目录
        let safeFolderName = (parsed.id.isEmpty || parsed.id == "." || parsed.id == "..")
            ? "skill-\(UUID().uuidString.prefix(8))"
            : parsed.id
        let skillsRootStd = skillsDirectoryURL.standardizedFileURL
        let destDir = skillsRootStd.appendingPathComponent(safeFolderName, isDirectory: true).standardizedFileURL
        guard destDir != skillsRootStd,
              destDir.deletingLastPathComponent() == skillsRootStd else {
            throw NSError(domain: "PrismAISkill", code: 4, userInfo: [NSLocalizedDescriptionKey: L("非法技能目录名称：\(parsed.id)", "Invalid skill directory name: \(parsed.id)")])
        }
        if fm.fileExists(atPath: destDir.path) {
            try fm.removeItem(at: destDir)
        }
        if isDir.boolValue {
            try fm.copyItem(at: sourceURL, to: destDir)
        } else {
            try fm.createDirectory(at: destDir, withIntermediateDirectories: true)
            try raw.write(to: destDir.appendingPathComponent("SKILL.md"), atomically: true, encoding: .utf8)
        }

        NotificationCenter.default.post(name: Self.didChangeNotification, object: nil)
        return AICustomSkill(
            id: "custom:\(safeFolderName)",
            name: parsed.name,
            description: parsed.description,
            content: parsed.body,
            isBuiltIn: false,
            filePath: destDir.path
        )
    }

    public func removeCustomSkill(id: String, addonDirectory: String? = nil) {
        let all = allAvailableSkills(addonDirectory: addonDirectory)
        guard let target = all.first(where: { $0.id == id && !$0.isBuiltIn }),
              let path = target.filePath else { return }
        try? FileManager.default.removeItem(atPath: path)
        NotificationCenter.default.post(name: Self.didChangeNotification, object: nil)
    }

    /// 从用户输入中解析一次性 `@skill` 提及（如 `@junk_cleanup`、`@my-skill` 或 `@垃圾扫描`），仅本轮生效且不修改会话默认勾选
    public static func extractOneShotSkillMentions(
        from prompt: String,
        availableSkills: [AICustomSkill]
    ) -> (skillIDs: [String], cleanedPrompt: String) {
        guard (prompt.contains("@") || prompt.contains("＠")), !availableSkills.isEmpty else {
            return ([], prompt)
        }
        // 构造匹配映射：完整 id、去掉 custom: 前缀的短 id、技能显示名（均不区分大小写）
        var lookup: [String: String] = [:]
        for skill in availableSkills {
            lookup[skill.id.lowercased()] = skill.id
            if skill.id.hasPrefix("custom:") {
                let shortID = String(skill.id.dropFirst("custom:".count)).lowercased()
                if !shortID.isEmpty && lookup[shortID] == nil {
                    lookup[shortID] = skill.id
                }
            }
            let lowerName = skill.name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            if !lowerName.isEmpty && lookup[lowerName] == nil {
                lookup[lowerName] = skill.id
            }
        }

        // 支持半角 @ 与全角 ＠、中文直连（如 帮我用@junk_cleanup检查）与括号包裹（如 （@junk_cleanup）），同时避开邮箱地址 test@example.com
        guard let regex = try? NSRegularExpression(pattern: "(?<![A-Za-z0-9._%+-])[@＠]([^\\s,，。！？;；:：()（）\\[\\]【】\"'「」]+)") else {
            return ([], prompt)
        }
        let nsPrompt = prompt as NSString
        let fullRange = NSRange(location: 0, length: nsPrompt.length)
        let matches = regex.matches(in: prompt, range: fullRange)
        guard !matches.isEmpty else { return ([], prompt) }

        var matchedIDs: [String] = []
        var seen = Set<String>()
        var rangesToStrip: [NSRange] = []

        let sortedKeys = lookup.keys.sorted { $0.count > $1.count }
        let asciiTokenFollowSet = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789_.-")

        for m in matches {
            guard m.numberOfRanges >= 2 else { continue }
            let tokenRange = m.range(at: 1)
            guard tokenRange.location >= 0,
                  tokenRange.location + tokenRange.length <= nsPrompt.length else { continue }
            let rawToken = nsPrompt.substring(with: tokenRange).lowercased()
            var resolvedID: String? = lookup[rawToken]
            var matchedLengthUTF16 = tokenRange.length

            // 支持中文直连尾部（如 请用＠junk_cleanup清理一下），同时避免对 İ/ß 等大小写长度膨胀字符产生 UTF-16 越界
            if resolvedID == nil {
                let remainingLen = nsPrompt.length - tokenRange.location
                let searchBounds = NSRange(location: tokenRange.location, length: remainingLen)
                for key in sortedKeys where rawToken.hasPrefix(key) {
                    let suffix = String(rawToken.dropFirst(key.count))
                    if let firstScalar = suffix.unicodeScalars.first, !asciiTokenFollowSet.contains(firstScalar) {
                        let origMatch = nsPrompt.range(of: key, options: [.caseInsensitive, .anchored], range: searchBounds)
                        guard origMatch.location != NSNotFound,
                              origMatch.location + origMatch.length <= nsPrompt.length else { continue }
                        resolvedID = lookup[key]
                        matchedLengthUTF16 = origMatch.length
                        break
                    }
                }
            }

            if let resolvedID {
                if seen.insert(resolvedID).inserted {
                    matchedIDs.append(resolvedID)
                }
                // 剥离完整 @token（含 @/＠ 符号）
                let atLoc = tokenRange.location - 1
                let stripLen = matchedLengthUTF16 + 1
                if atLoc >= 0, atLoc + stripLen <= nsPrompt.length {
                    rangesToStrip.append(NSRange(location: atLoc, length: stripLen))
                }
            }
        }
        guard !matchedIDs.isEmpty else { return ([], prompt) }

        let mutable = NSMutableString(string: prompt)
        let sortedStrip = rangesToStrip.sorted { $0.location > $1.location }
        var lastAppliedLocation = Int.max
        for r in sortedStrip {
            guard r.location >= 0,
                  r.location + r.length <= mutable.length,
                  r.location + r.length <= lastAppliedLocation else { continue }
            mutable.replaceCharacters(in: r, with: "")
            lastAppliedLocation = r.location
        }
        let cleaned = (mutable as String)
            .replacingOccurrences(of: "  ", with: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return (matchedIDs, cleaned.isEmpty ? prompt : cleaned)
    }

    /// 仅拼接当前会话勾选的 Skills 精简正文（每个上限 2400 字），保持系统提示词高 Token 利用率
    public func buildActiveSkillsPrompt(enabledIDs: [String], addonDirectory: String? = nil) -> String {
        let enabledSet = Set(enabledIDs)
        guard !enabledSet.isEmpty else { return "（当前会话未启用额外 Skill）" }
        let active = allAvailableSkills(addonDirectory: addonDirectory).filter { enabledSet.contains($0.id) }
        guard !active.isEmpty else { return "（当前会话未启用额外 Skill）" }
        return active.map { skill in
            let body = skill.content.trimmingCharacters(in: .whitespacesAndNewlines)
            let clipped = body.count > 2400 ? String(body.prefix(2400)) + "\n…[Skill 正文已精简]" : body
            return "### Skill: \(skill.name) (\(skill.id))\n\(clipped.isEmpty ? skill.description : clipped)"
        }.joined(separator: "\n\n")
    }

    public static func sanitizeSkillID(_ raw: String) -> String {
        var s = raw
            .lowercased()
            .replacingOccurrences(of: "/", with: "-")
            .replacingOccurrences(of: "\\", with: "-")
            .replacingOccurrences(of: " ", with: "-")
        while s.contains("..") {
            s = s.replacingOccurrences(of: "..", with: "-")
        }
        s = s.trimmingCharacters(in: CharacterSet(charactersIn: ".- \t\r\n"))
        return s
    }

    public static func parseSkillMarkdown(_ raw: String, fallbackID: String) -> (id: String, name: String, description: String, body: String) {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        var name = fallbackID
        var desc = L("自定义本地 Skill", "Custom Local Skill")
        var body = trimmed

        if trimmed.hasPrefix("---") {
            let lines = trimmed.components(separatedBy: "\n")
            if let endIdx = lines.dropFirst().firstIndex(where: { $0.trimmingCharacters(in: .whitespaces) == "---" }) {
                let fmLines = lines[1..<endIdx]
                for line in fmLines {
                    if let colon = line.firstIndex(of: ":") {
                        let k = line[..<colon].trimmingCharacters(in: .whitespaces).lowercased()
                        let v = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces).trimmingCharacters(in: CharacterSet(charactersIn: "\"'"))
                        if k == "name", !v.isEmpty { name = v }
                        if k == "description", !v.isEmpty { desc = v }
                    }
                }
                body = lines[(endIdx + 1)...].joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
            }
        } else if let firstHeading = trimmed.components(separatedBy: "\n").first(where: { $0.trimmingCharacters(in: .whitespaces).hasPrefix("# ") }) {
            let h = firstHeading.trimmingCharacters(in: .whitespaces).dropFirst(2).trimmingCharacters(in: .whitespaces)
            if !h.isEmpty { name = String(h) }
        }

        let cleanID = sanitizeSkillID(name)
        let safeFallback = sanitizeSkillID(fallbackID)
        let finalID = !cleanID.isEmpty ? cleanID : (!safeFallback.isEmpty ? safeFallback : "skill")
        return (id: finalID, name: name, description: desc, body: body)
    }
}
