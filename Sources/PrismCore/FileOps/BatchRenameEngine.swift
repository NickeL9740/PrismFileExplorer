import Foundation

public enum RenameCaseMode: String, CaseIterable, Codable, Sendable {
    case keep = "保持原样"
    case lowercase = "全部小写"
    case uppercase = "全部大写"
    case titleCase = "首字母大写"

    public var localizedName: String {
        switch self {
        case .keep: return L("保持原样", "Keep Original")
        case .lowercase: return L("全部小写", "lowercase")
        case .uppercase: return L("全部大写", "UPPERCASE")
        case .titleCase: return L("首字母大写", "Title Case")
        }
    }
}

public struct BatchRenameRule: Sendable {
    public var findPattern: String
    public var replaceWith: String
    public var useRegex: Bool
    public var template: String // 支持 {name} {ext} {n} {date}，留空则仅执行查找替换
    public var startIndex: Int
    public var zeroPadDigits: Int
    public var caseMode: RenameCaseMode

    public init(
        findPattern: String = "",
        replaceWith: String = "",
        useRegex: Bool = false,
        template: String = "",
        startIndex: Int = 1,
        zeroPadDigits: Int = 3,
        caseMode: RenameCaseMode = .keep
    ) {
        self.findPattern = findPattern
        self.replaceWith = replaceWith
        self.useRegex = useRegex
        self.template = template
        self.startIndex = startIndex
        self.zeroPadDigits = zeroPadDigits
        self.caseMode = caseMode
    }
}

public struct RenamePreviewItem: Identifiable, Sendable {
    public let id = UUID()
    public let sourceURL: URL
    public let originalName: String
    public let proposedName: String
    public let hasConflict: Bool
    public let errorMessage: String?

    public var isChanged: Bool { originalName != proposedName }
}

public enum BatchRenameEngine {
    public static func preview(urls: [URL], rule: BatchRenameRule) -> [RenamePreviewItem] {
        let df = DateFormatter()
        df.dateFormat = "yyyyMMdd"

        var rawNames: [(URL, String, String, String?)] = []
        for (idx, url) in urls.enumerated() {
            let origName = url.lastPathComponent
            let ext = url.pathExtension
            let stem = ext.isEmpty ? origName : url.deletingPathExtension().lastPathComponent
            let mtime = (try? url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? Date()

            var newName: String
            if !rule.template.trimmingCharacters(in: .whitespaces).isEmpty {
                let numStr = String(format: "%0\(max(1, rule.zeroPadDigits))d", rule.startIndex + idx)
                newName = rule.template
                    .replacingOccurrences(of: "{name}", with: stem)
                    .replacingOccurrences(of: "{ext}", with: ext)
                    .replacingOccurrences(of: "{n}", with: numStr)
                    .replacingOccurrences(of: "{date}", with: df.string(from: mtime))
                if !ext.isEmpty && !rule.template.contains("{ext}") && !newName.hasSuffix(".\(ext)") {
                    newName += ".\(ext)"
                }
            } else {
                newName = origName
            }

            var regexError: String? = nil
            if !rule.findPattern.isEmpty {
                if rule.useRegex {
                    if SmartImageRuleScorer.isPotentiallyCatastrophicRegex(rule.findPattern) {
                        regexError = L("正则表达式存在高危回溯风险（ReDoS），已拒绝执行", "Regex pattern rejected due to catastrophic backtracking (ReDoS) risk")
                    } else {
                        do {
                            let regex = try NSRegularExpression(pattern: rule.findPattern)
                            let range = NSRange(newName.startIndex..., in: newName)
                            newName = regex.stringByReplacingMatches(in: newName, range: range, withTemplate: rule.replaceWith)
                        } catch {
                            regexError = L("正则表达式语法无效：\(error.localizedDescription)", "Invalid regex syntax: \(error.localizedDescription)")
                        }
                    }
                } else {
                    newName = newName.replacingOccurrences(of: rule.findPattern, with: rule.replaceWith)
                }
            }

            switch rule.caseMode {
            case .keep: break
            case .lowercase: newName = newName.lowercased()
            case .uppercase: newName = newName.uppercased()
            case .titleCase: newName = newName.capitalized
            }

            rawNames.append((url, origName, newName, regexError))
        }

        // 按 (parentDir, proposedLower) 检测同目录冲突，避免跨目录同名文件误报冲突
        var seenLower: [String: Int] = [:]
        for (url, _, proposed, _) in rawNames {
            let key = url.deletingLastPathComponent().standardizedFileURL.path.lowercased() + "/" + proposed.lowercased()
            seenLower[key, default: 0] += 1
        }

        let sourceSet = Set(urls.map { $0.standardizedFileURL.path.lowercased() })
        return rawNames.map { (url, orig, proposed, regexError) in
            var conflict = false
            var err: String?
            let utf8Bytes = proposed.utf8.count
            if let regexError {
                conflict = true
                err = regexError
            } else if proposed.isEmpty || proposed == "." || proposed == ".." || proposed.contains("/") || proposed.contains(":") {
                conflict = true
                err = L("文件名包含非法字符、保留路径或为空", "Filename is empty, reserved, or contains illegal characters")
            } else if utf8Bytes > 255 {
                conflict = true
                err = L("文件名超过 255 字节系统上限", "Filename exceeds the 255-byte system limit")
            } else if (seenLower[url.deletingLastPathComponent().standardizedFileURL.path.lowercased() + "/" + proposed.lowercased()] ?? 0) > 1 {
                conflict = true
                err = L("批量目标重名冲突", "Duplicate target name conflict in batch")
            } else {
                let dst = url.deletingLastPathComponent().appendingPathComponent(proposed)
                var st = stat()
                let dstExists = lstat(dst.path, &st) == 0
                if orig != proposed,
                   dstExists,
                   !sourceSet.contains(dst.standardizedFileURL.path.lowercased()) {
                    conflict = true
                    err = L("目标文件已存在", "Destination file already exists")
                }
            }
            return RenamePreviewItem(
                sourceURL: url,
                originalName: orig,
                proposedName: proposed,
                hasConflict: conflict,
                errorMessage: err
            )
        }
    }

    /// 两阶段安全重命名，防止大小写互换或循环重命名冲突
    public static func apply(_ items: [RenamePreviewItem]) throws -> Int {
        let actionable = items.filter { $0.isChanged && !$0.hasConflict }
        guard !actionable.isEmpty else { return 0 }
        let fm = FileManager.default

        var stageOne: [(temp: URL, final: URL, original: URL)] = []
        do {
            for item in actionable {
                let dir = item.sourceURL.deletingLastPathComponent()
                let temp = dir.appendingPathComponent(".prism_ren_\(UUID().uuidString)")
                let final = dir.appendingPathComponent(item.proposedName)
                try fm.moveItem(at: item.sourceURL, to: temp)
                stageOne.append((temp, final, item.sourceURL))
            }
        } catch {
            // Phase 1 失败回滚：使用 lstat 判断存在性（兼容悬空符号链接），将已移入临时名的文件全部还原为原名
            for done in stageOne.reversed() {
                if pathExistsNoFollow(done.temp), !pathExistsNoFollow(done.original) {
                    try? fm.moveItem(at: done.temp, to: done.original)
                }
            }
            throw error
        }

        var stageTwoDone: [(temp: URL, final: URL, original: URL)] = []
        do {
            for step in stageOne {
                try fm.moveItem(at: step.temp, to: step.final)
                stageTwoDone.append(step)
            }
        } catch {
            // Phase 2 失败全量回滚：先把已落盘的 final 退回临时名，再把所有临时名还原为原名
            for done in stageTwoDone.reversed() {
                if pathExistsNoFollow(done.final), !pathExistsNoFollow(done.temp) {
                    try? fm.moveItem(at: done.final, to: done.temp)
                }
            }
            for step in stageOne.reversed() {
                if pathExistsNoFollow(step.temp), !pathExistsNoFollow(step.original) {
                    try? fm.moveItem(at: step.temp, to: step.original)
                }
            }
            throw error
        }

        let pairs = stageOne.map { (original: $0.original, final: $0.final) }
        FileLifecycleCoordinator.shared.emit(.batchMoved(pairs.map { (from: $0.original, to: $0.final) }))
        FileOperationQueue.shared.recordUndo(UndoRecord(
            kind: .rename,
            description: L("批量重命名 \(pairs.count) 项", "Batch Rename \(pairs.count) Items"),
            undoAction: {
                try Self.transactionalRenamePairs(pairs.map { (from: $0.final, to: $0.original) }, tempPrefix: ".prism_undo_")
            },
            redoAction: {
                try Self.transactionalRenamePairs(pairs.map { (from: $0.original, to: $0.final) }, tempPrefix: ".prism_redo_")
            }
        ))

        return stageOne.count
    }

    /// 两阶段事务化 Undo/Redo 重命名：前置检查 + Phase-1/Phase-2 失败自动回滚，杜绝残留 `.prism_undo_` 临时名
    private static func transactionalRenamePairs(_ moves: [(from: URL, to: URL)], tempPrefix: String) throws {
        let fm = FileManager.default
        var st = stat()
        let active = moves.filter { lstat($0.from.path, &st) == 0 }
        guard !active.isEmpty else { return }
        let activeFromSet = Set(active.map { $0.from.standardizedFileURL.path.lowercased() })
        for m in active {
            var dstSt = stat()
            if lstat(m.to.path, &dstSt) == 0,
               !activeFromSet.contains(m.to.standardizedFileURL.path.lowercased()) {
                throw NSError(domain: "PrismBatchRename", code: 409, userInfo: [
                    NSLocalizedDescriptionKey: L("目标位置已被占用，无法安全还原：\(m.to.lastPathComponent)", "Destination is occupied and cannot be safely restored: \(m.to.lastPathComponent)")
                ])
            }
        }
        var phase1: [(tmp: URL, from: URL, to: URL)] = []
        do {
            for m in active {
                let tmp = m.from.deletingLastPathComponent().appendingPathComponent("\(tempPrefix)\(UUID().uuidString)")
                try fm.moveItem(at: m.from, to: tmp)
                phase1.append((tmp, m.from, m.to))
            }
        } catch {
            for done in phase1.reversed() {
                try? fm.moveItem(at: done.tmp, to: done.from)
            }
            throw error
        }
        var phase2Done: [(tmp: URL, from: URL, to: URL)] = []
        do {
            for step in phase1 {
                try fm.moveItem(at: step.tmp, to: step.to)
                phase2Done.append(step)
            }
        } catch {
            for done in phase2Done.reversed() {
                try? fm.moveItem(at: done.to, to: done.tmp)
            }
            for step in phase1.reversed() {
                try? fm.moveItem(at: step.tmp, to: step.from)
            }
            throw error
        }
        FileLifecycleCoordinator.shared.emit(.batchMoved(phase2Done.map { (from: $0.from, to: $0.to) }))
    }

    private static func pathExistsNoFollow(_ url: URL) -> Bool {
        var st = stat()
        return lstat(url.path, &st) == 0
    }
}
