import Darwin
import Foundation

/// 压缩包原地编辑支持级别
public enum ArchiveEditSupport: Equatable, Sendable {
    case zipWritable
    case sevenZipWritable(toolPath: String)
    case readOnly(reason: String)

    public var isWritable: Bool {
        switch self {
        case .zipWritable, .sevenZipWritable: return true
        case .readOnly: return false
        }
    }
}

public enum ArchiveMutationError: Error, LocalizedError, Sendable {
    case readOnlyFormat(String)
    case invalidInnerPath(String)
    case commandFailed(String)
    case integrityCheckFailed(String)

    public var errorDescription: String? {
        switch self {
        case .readOnlyFormat(let reason): return reason
        case .invalidInnerPath(let p): return L("非法的压缩包内部路径：\(p)", "Invalid archive inner path: \(p)")
        case .commandFailed(let msg): return msg
        case .integrityCheckFailed(let msg): return L("压缩包完整性校验失败，已自动回滚并保留原文件：\(msg)", "Archive integrity verification failed; rolled back to preserve original archive: \(msg)")
        }
    }
}

/// 压缩包原子原地读写引擎（ZIP 原生支持 + 7Z 安装 7zz 时支持；RAR/tar 诚实只读提示）
/// 任何修改均在临时副本上执行 → `unzip -tqq` / `7zz t` 完整性校验 → 通过后原子替换，失败 100% 自动回滚！
public enum ArchiveMutationService {

    /// 检测目标压缩包是否支持原地编辑
    public static func editSupport(for archiveURL: URL) -> ArchiveEditSupport {
        let ext = archiveURL.pathExtension.lowercased()
        switch ext {
        case "zip", "cbz":
            return .zipWritable
        case "7z":
            if let tool = locateSevenZipBinary() {
                return .sevenZipWritable(toolPath: tool)
            }
            return .readOnly(reason: L("当前未检测到 7zz/7z 工具，.7z 压缩包暂为只读浏览（安装 Homebrew p7zip/sevenzip 后自动支持原地编辑）。", "7zz/7z binary not found; .7z archives are read-only until sevenzip/p7zip is installed."))
        case "rar", "cbr":
            return .readOnly(reason: L("RAR 属于闭源专有格式，macOS 无开源免费写入器，Prism 提供高速只读浏览与解压。", "RAR is a proprietary format with no free open-source writer on macOS; Prism provides fast read-only browsing and extraction."))
        default:
            return .readOnly(reason: L(".\(ext) 格式暂为只读浏览，原地编辑支持 ZIP 与 7Z。", ".\(ext) archives are currently read-only; in-place editing supports ZIP and 7Z."))
        }
    }

    public static func locateSevenZipBinary() -> String? {
        let candidates = [
            "/opt/homebrew/bin/7zz",
            "/opt/homebrew/bin/7z",
            "/usr/local/bin/7zz",
            "/usr/local/bin/7z"
        ]
        for c in candidates where FileManager.default.isExecutableFile(atPath: c) {
            return c
        }
        return nil
    }

    public static func sanitizeInnerPath(_ raw: String) throws -> String {
        let trimmed = raw.trimmingCharacters(in: CharacterSet(charactersIn: "/ "))
        guard !trimmed.isEmpty else {
            throw ArchiveMutationError.invalidInnerPath(raw)
        }
        let comps = trimmed.split(separator: "/")
        guard !comps.contains(".."),
              !comps.contains("."),
              !trimmed.contains("\0"),
              !comps.contains(where: { $0.hasPrefix("-") }) else {
            throw ArchiveMutationError.invalidInnerPath(raw)
        }
        return comps.joined(separator: "/")
    }

    // MARK: - Atomic Mutations

    /// 向压缩包内指定目录添加文件或文件夹（原子临时副本 + 完整性校验 + 回滚保护）
    public static func addItems(
        localURLs: [URL],
        toInnerDirectory innerDir: String,
        in archiveURL: URL
    ) throws {
        guard !localURLs.isEmpty else { return }
        let support = editSupport(for: archiveURL)
        guard support.isWritable else {
            if case .readOnly(let reason) = support { throw ArchiveMutationError.readOnlyFormat(reason) }
            return
        }
        for src in localURLs {
            if CloudGuard.isDatalessOrSymlinkTargetDataless(src) {
                throw ArchiveMutationError.commandFailed(L("「\(src.lastPathComponent)」是仅在云端的 iCloud 占位文件，请先下载到本地再添加到压缩包。", "\"\(src.lastPathComponent)\" is a cloud-only iCloud placeholder. Download it locally before adding to an archive."))
            }
            if src.lastPathComponent.hasPrefix("-") {
                throw ArchiveMutationError.invalidInnerPath(src.lastPathComponent)
            }
        }
        let cleanDir = innerDir.trimmingCharacters(in: CharacterSet(charactersIn: "/ "))
        if !cleanDir.isEmpty {
            _ = try sanitizeInnerPath(cleanDir)
        }

        try performAtomicMutation(on: archiveURL, support: support) { tempArchive, stageRoot in
            let payloadRoot = stageRoot.appendingPathComponent("payload", isDirectory: true)
            let targetDir = cleanDir.isEmpty ? payloadRoot : payloadRoot.appendingPathComponent(cleanDir, isDirectory: true)
            try FileManager.default.createDirectory(at: targetDir, withIntermediateDirectories: true)

            var relativeTargets: [String] = []
            for src in localURLs {
                let dst = targetDir.appendingPathComponent(src.lastPathComponent)
                try FileManager.default.copyItem(at: src, to: dst)
                let rel = cleanDir.isEmpty ? src.lastPathComponent : "\(cleanDir)/\(src.lastPathComponent)"
                relativeTargets.append(rel)
            }

            switch support {
            case .zipWritable:
                let (_, stderr, code) = try runProcess(
                    executable: "/usr/bin/zip",
                    arguments: ["-r", "-q", tempArchive.path] + relativeTargets,
                    cwd: payloadRoot
                )
                guard code == 0 else {
                    throw ArchiveMutationError.commandFailed(stderr.isEmpty ? "zip add failed (\(code))" : stderr)
                }
            case .sevenZipWritable(let toolPath):
                let (_, stderr, code) = try runProcess(
                    executable: toolPath,
                    arguments: ["a", "-y", tempArchive.path] + relativeTargets,
                    cwd: payloadRoot
                )
                guard code == 0 else {
                    throw ArchiveMutationError.commandFailed(stderr.isEmpty ? "7z add failed (\(code))" : stderr)
                }
            case .readOnly:
                break
            }
        }
    }

    /// 从压缩包中删除指定内部路径条目（支持目录级递归清理 + 原子临时副本 + 完整性校验 + 回滚保护）
    public static func deleteEntries(innerPaths: [String], in archiveURL: URL) throws {
        guard !innerPaths.isEmpty else { return }
        let support = editSupport(for: archiveURL)
        guard support.isWritable else {
            if case .readOnly(let reason) = support { throw ArchiveMutationError.readOnlyFormat(reason) }
            return
        }
        let sanitized = try innerPaths.map { try sanitizeInnerPath($0) }

        try performAtomicMutation(on: archiveURL, support: support) { tempArchive, _ in
            switch support {
            case .zipWritable:
                var deletePatterns: [String] = []
                for p in sanitized {
                    deletePatterns.append(p)
                    deletePatterns.append("\(p)/")
                    deletePatterns.append("\(p)/*")
                }
                let (_, stderr, code) = try runProcess(
                    executable: "/usr/bin/zip",
                    arguments: ["-d", "-q", tempArchive.path] + deletePatterns,
                    cwd: tempArchive.deletingLastPathComponent()
                )
                // zip -d 返回 0 表示成功，返回 12 表示删空归档或无更多匹配项
                guard code == 0 || code == 12 else {
                    throw ArchiveMutationError.commandFailed(stderr.isEmpty ? "zip delete failed (\(code))" : stderr)
                }
            case .sevenZipWritable(let toolPath):
                let (_, stderr, code) = try runProcess(
                    executable: toolPath,
                    arguments: ["d", "-y", tempArchive.path] + sanitized,
                    cwd: tempArchive.deletingLastPathComponent()
                )
                guard code == 0 else {
                    throw ArchiveMutationError.commandFailed(stderr.isEmpty ? "7z delete failed (\(code))" : stderr)
                }
            case .readOnly:
                break
            }
        }
    }

    /// 原地重命名压缩包内单个条目（原子临时副本 + 完整性校验 + 回滚保护）
    public static func renameEntry(from oldInnerPath: String, to newInnerPath: String, in archiveURL: URL) throws {
        let oldClean = try sanitizeInnerPath(oldInnerPath)
        let newClean = try sanitizeInnerPath(newInnerPath)
        guard oldClean != newClean else { return }

        let support = editSupport(for: archiveURL)
        guard support.isWritable else {
            if case .readOnly(let reason) = support { throw ArchiveMutationError.readOnlyFormat(reason) }
            return
        }

        try performAtomicMutation(on: archiveURL, support: support) { tempArchive, stageRoot in
            switch support {
            case .sevenZipWritable(let toolPath):
                let (_, stderr, code) = try runProcess(
                    executable: toolPath,
                    arguments: ["rn", "-y", tempArchive.path, oldClean, newClean],
                    cwd: stageRoot
                )
                guard code == 0 else {
                    throw ArchiveMutationError.commandFailed(stderr.isEmpty ? "7z rename failed (\(code))" : stderr)
                }
            case .zipWritable:
                let extractDir = stageRoot.appendingPathComponent("rn_extract", isDirectory: true)
                let repackDir = stageRoot.appendingPathComponent("rn_repack", isDirectory: true)
                try FileManager.default.createDirectory(at: extractDir, withIntermediateDirectories: true)
                try FileManager.default.createDirectory(at: repackDir, withIntermediateDirectories: true)

                let (_, uErr, uCode) = try runProcess(
                    executable: "/usr/bin/unzip",
                    arguments: ["-qq", tempArchive.path, oldClean, "-d", extractDir.path],
                    cwd: stageRoot
                )
                guard uCode == 0 else {
                    throw ArchiveMutationError.commandFailed(uErr.isEmpty ? "unzip extract failed (\(uCode))" : uErr)
                }
                let extractedItem = extractDir.appendingPathComponent(oldClean)
                let newItem = repackDir.appendingPathComponent(newClean)
                try FileManager.default.createDirectory(at: newItem.deletingLastPathComponent(), withIntermediateDirectories: true)
                try FileManager.default.moveItem(at: extractedItem, to: newItem)

                let (_, aErr, aCode) = try runProcess(
                    executable: "/usr/bin/zip",
                    arguments: ["-r", "-q", tempArchive.path, newClean],
                    cwd: repackDir
                )
                guard aCode == 0 else {
                    throw ArchiveMutationError.commandFailed(aErr.isEmpty ? "zip add renamed item failed (\(aCode))" : aErr)
                }
                let (_, dErr, dCode) = try runProcess(
                    executable: "/usr/bin/zip",
                    arguments: ["-d", "-q", tempArchive.path, oldClean],
                    cwd: stageRoot
                )
                guard dCode == 0 else {
                    throw ArchiveMutationError.commandFailed(dErr.isEmpty ? "zip remove old item failed (\(dCode))" : dErr)
                }
            case .readOnly:
                break
            }
        }
    }

    /// 在压缩包内新建空文件夹（原子临时副本 + 完整性校验 + 回滚保护）
    public static func createFolder(innerPath: String, in archiveURL: URL) throws {
        let cleanPath = try sanitizeInnerPath(innerPath)
        let support = editSupport(for: archiveURL)
        guard support.isWritable else {
            if case .readOnly(let reason) = support { throw ArchiveMutationError.readOnlyFormat(reason) }
            return
        }
        try performAtomicMutation(on: archiveURL, support: support) { tempArchive, stageRoot in
            let payloadRoot = stageRoot.appendingPathComponent("mkdir_payload", isDirectory: true)
            let folderURL = payloadRoot.appendingPathComponent(cleanPath, isDirectory: true)
            try FileManager.default.createDirectory(at: folderURL, withIntermediateDirectories: true)
            switch support {
            case .zipWritable:
                let (_, stderr, code) = try runProcess(
                    executable: "/usr/bin/zip",
                    arguments: ["-r", "-q", tempArchive.path, cleanPath],
                    cwd: payloadRoot
                )
                guard code == 0 else {
                    throw ArchiveMutationError.commandFailed(stderr.isEmpty ? "zip mkdir failed (\(code))" : stderr)
                }
            case .sevenZipWritable(let toolPath):
                let (_, stderr, code) = try runProcess(
                    executable: toolPath,
                    arguments: ["a", "-y", tempArchive.path, cleanPath],
                    cwd: payloadRoot
                )
                guard code == 0 else {
                    throw ArchiveMutationError.commandFailed(stderr.isEmpty ? "7z mkdir failed (\(code))" : stderr)
                }
            case .readOnly:
                break
            }
        }
    }

    // MARK: - Integrity Verification & Atomic Swap

    public static func verifyIntegrity(of archiveURL: URL, support: ArchiveEditSupport) throws {
        switch support {
        case .zipWritable:
            let (_, stderr, code) = try runProcess(
                executable: "/usr/bin/unzip",
                arguments: ["-tqq", archiveURL.path],
                cwd: archiveURL.deletingLastPathComponent()
            )
            // unzip -tqq 对正常归档返回 0，对空归档返回 1，对损坏归档返回 >= 2
            guard code == 0 || (code == 1 && stderr.lowercased().contains("empty")) else {
                throw ArchiveMutationError.integrityCheckFailed(stderr.isEmpty ? "unzip -tqq exit \(code)" : stderr)
            }
        case .sevenZipWritable(let toolPath):
            let (_, stderr, code) = try runProcess(
                executable: toolPath,
                arguments: ["t", archiveURL.path],
                cwd: archiveURL.deletingLastPathComponent()
            )
            guard code == 0 else {
                throw ArchiveMutationError.integrityCheckFailed(stderr.isEmpty ? "7z t exit \(code)" : stderr)
            }
        case .readOnly(let reason):
            throw ArchiveMutationError.readOnlyFormat(reason)
        }
    }

    private static func performAtomicMutation(
        on archiveURL: URL,
        support: ArchiveEditSupport,
        mutate: (_ tempArchive: URL, _ stageRoot: URL) throws -> Void
    ) throws {
        var st = stat()
        guard lstat(archiveURL.path, &st) == 0 else {
            throw ArchiveMutationError.commandFailed(L("无法访问压缩包文件。", "Cannot access archive file."))
        }
        guard (st.st_mode & S_IFMT) != S_IFLNK else {
            throw ArchiveMutationError.commandFailed(L("出于安全限制，不支持对符号链接指向的压缩包执行原地编辑。", "In-place editing of symlinked archives is blocked for security."))
        }
        guard !CloudGuard.isDatalessOrSymlinkTargetDataless(archiveURL) else {
            throw ArchiveMutationError.commandFailed(L("该压缩包是仅在云端的 iCloud 占位文件，请先下载到本地再编辑。", "This archive is a cloud-only iCloud placeholder. Download it locally before editing."))
        }

        let fm = FileManager.default
        let parentDir = archiveURL.deletingLastPathComponent()
        let stageRoot = fm.temporaryDirectory.appendingPathComponent("prism-archive-edit-\(UUID().uuidString)", isDirectory: true)
        let tempArchive = parentDir.appendingPathComponent(".\(archiveURL.lastPathComponent).prism-tmp-\(UUID().uuidString)")
        try fm.createDirectory(at: stageRoot, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        defer {
            try? fm.removeItem(at: stageRoot)
            if fm.fileExists(atPath: tempArchive.path) {
                try? fm.removeItem(at: tempArchive)
            }
        }

        try fm.copyItem(at: archiveURL, to: tempArchive)
        try mutate(tempArchive, stageRoot)
        try verifyIntegrity(of: tempArchive, support: support)
        _ = try fm.replaceItemAt(archiveURL, withItemAt: tempArchive)
    }

    private static func runProcess(executable: String, arguments: [String], cwd: URL) throws -> (String, String, Int32) {
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: executable)
        proc.arguments = arguments
        proc.currentDirectoryURL = cwd
        let outPipe = Pipe()
        let errPipe = Pipe()
        proc.standardOutput = outPipe
        proc.standardError = errPipe
        try proc.run()
        let outData = outPipe.fileHandleForReading.readDataToEndOfFile()
        let errData = errPipe.fileHandleForReading.readDataToEndOfFile()
        proc.waitUntilExit()
        return (
            String(data: outData, encoding: .utf8) ?? "",
            String(data: errData, encoding: .utf8) ?? "",
            proc.terminationStatus
        )
    }
}
