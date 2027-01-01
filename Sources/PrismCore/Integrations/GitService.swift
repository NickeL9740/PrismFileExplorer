import Foundation

public struct GitChangedFile: Identifiable, Hashable, Sendable {
    public var id: String { relativePath }
    public let relativePath: String
    public let badge: GitFileBadge
    public let staged: Bool
}

public struct GitCommitInfo: Identifiable, Hashable, Sendable {
    public var id: String { hash }
    public let hash: String
    public let author: String
    public let relativeDate: String
    public let message: String
}

public struct GitCommandLogEntry: Identifiable, Sendable {
    public let id = UUID()
    public let timestamp: Date
    public let command: String
    public let succeeded: Bool
    public let output: String
}

public final class GitCommandLogger: @unchecked Sendable {
    public static let shared = GitCommandLogger()
    public static let didUpdateNotification = Notification.Name("PrismGitCommandLogUpdated")

    private let lock = NSLock()
    private var entries: [GitCommandLogEntry] = []

    public func record(command: String, result: CommandResult) {
        let combined = [result.stdout, result.stderr]
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
            .joined(separator: "\n")
        let entry = GitCommandLogEntry(
            timestamp: Date(),
            command: command,
            succeeded: result.succeeded,
            output: combined.isEmpty ? (result.succeeded ? "(OK)" : "(exit \(result.exitCode))") : combined
        )
        lock.lock()
        entries.insert(entry, at: 0)
        if entries.count > 40 {
            entries.removeLast(entries.count - 40)
        }
        lock.unlock()
        DispatchQueue.main.async {
            NotificationCenter.default.post(name: Self.didUpdateNotification, object: nil)
        }
    }

    public func recentEntries() -> [GitCommandLogEntry] {
        lock.lock()
        defer { lock.unlock() }
        return entries
    }

    public func clear() {
        lock.lock()
        entries.removeAll()
        lock.unlock()
        DispatchQueue.main.async {
            NotificationCenter.default.post(name: Self.didUpdateNotification, object: nil)
        }
    }
}

public struct GitRepoSnapshot: Sendable {
    public let repoRoot: URL
    public let currentBranch: String
    public let branches: [String]
    public let changedFiles: [GitChangedFile]
    public let fileStatusMap: [String: GitFileBadge]
    public let recentCommits: [GitCommitInfo]
}

public enum GitService {
    /// 安全执行 Git 命令：强制关闭不可信仓库的 fsmonitor/hooks/ext-diff/filter/merge-driver/attributes/editor/sshCommand/外部协议，并禁止终端交互提示
    public static func runGit(
        arguments: [String],
        currentDirectory: URL? = nil,
        stdinData: Data? = nil,
        timeoutSeconds: TimeInterval = 15.0,
        allowHooks: Bool = false
    ) -> CommandResult {
        guard let git = ToolLocator.gitPath else {
            return CommandResult(exitCode: -1, stdout: "", stderr: L("未找到 git", "git not found"), timedOut: false)
        }
        let subcommand = extractGitSubcommand(from: arguments)
        let isNetworkSubcommand = ["fetch", "pull", "push", "clone", "ls-remote"].contains(subcommand ?? "")
        var safeArgs: [String] = [
            "-c", "core.fsmonitor=false",
            "-c", "core.untrackedCache=false",
            "-c", "core.pager=cat",
            "-c", "diff.external=",
            "-c", "protocol.ext.allow=never",
            "-c", "protocol.fd.allow=never",
            "-c", "protocol.file.allow=never",
            "-c", "core.attributesFile=/dev/null",
            "-c", "core.editor=false",
            "-c", "core.gitProxy=none"
        ]
        if !allowHooks {
            safeArgs.append(contentsOf: ["-c", "core.hooksPath=/dev/null"])
        }
        var env = ProcessInfo.processInfo.environment
        env["GIT_TERMINAL_PROMPT"] = "0"
        env["GIT_ATTR_NOSYSTEM"] = "1"
        if !isNetworkSubcommand {
            safeArgs.append(contentsOf: ["-c", "core.sshCommand=/usr/bin/false", "-c", "credential.helper="])
            env["GIT_SSH_COMMAND"] = "/usr/bin/false"
        }
        // 中和本地 .git/config 中可能潜伏的 filter/merge/diff/remote/sshCommand 等可执行钩子（防零点击 RCE）
        safeArgs.append(contentsOf: untrustedGitConfigOverrides(from: currentDirectory, includeNetworkKeys: !isNetworkSubcommand))
        safeArgs.append(contentsOf: arguments)
        return ToolLocator.run(
            executable: git,
            arguments: safeArgs,
            currentDirectory: currentDirectory,
            stdinData: stdinData,
            environment: env,
            timeoutSeconds: timeoutSeconds
        )
    }

    private static func extractGitSubcommand(from arguments: [String]) -> String? {
        var idx = 0
        while idx < arguments.count {
            let arg = arguments[idx]
            if arg == "--" { return nil }
            if arg == "-c" || arg == "-C" || arg == "--git-dir" || arg == "--work-tree" || arg == "--exec-path" || arg == "--namespace" {
                idx += 2
                continue
            }
            if arg.hasPrefix("-") {
                idx += 1
                continue
            }
            return arg.lowercased()
        }
        return nil
    }

    private static func resolveGitDir(startingAt directory: URL?) -> URL? {
        guard var cursor = directory?.standardizedFileURL else { return nil }
        let fm = FileManager.default
        for _ in 0..<32 {
            let dotGit = cursor.appendingPathComponent(".git")
            var st = stat()
            if lstat(dotGit.path, &st) == 0 {
                let ftype = st.st_mode & S_IFMT
                if ftype == S_IFDIR {
                    return dotGit
                }
                if ftype == S_IFREG, !CloudGuard.isDatalessOrSymlinkTargetDataless(dotGit),
                   let data = readBoundedRegularFile(at: dotGit, maxBytes: 8192),
                   let text = String(data: data, encoding: .utf8) {
                    for line in text.components(separatedBy: .newlines) {
                        let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
                        if trimmed.lowercased().hasPrefix("gitdir:") {
                            let target = trimmed.dropFirst(7).trimmingCharacters(in: .whitespaces)
                            if !target.isEmpty {
                                let resolved = target.hasPrefix("/")
                                    ? URL(fileURLWithPath: target, isDirectory: true)
                                    : cursor.appendingPathComponent(target, isDirectory: true)
                                return resolved.standardizedFileURL
                            }
                        }
                    }
                }
            }
            let parent = cursor.deletingLastPathComponent()
            if parent.path == cursor.path || !fm.fileExists(atPath: parent.path) { break }
            cursor = parent
        }
        return nil
    }

    private static func readBoundedRegularFile(at url: URL, maxBytes: Int) -> Data? {
        guard !CloudGuard.isDatalessOrSymlinkTargetDataless(url) else { return nil }
        let fd = Darwin.open(url.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK)
        guard fd >= 0 else { return nil }
        defer { Darwin.close(fd) }
        var st = stat()
        guard fstat(fd, &st) == 0, (st.st_mode & S_IFMT) == S_IFREG, st.st_size <= Int64(maxBytes) else { return nil }
        var data = Data()
        var buf = [UInt8](repeating: 0, count: 16 * 1024)
        while true {
            let n = buf.withUnsafeMutableBytes { Darwin.read(fd, $0.baseAddress, 16 * 1024) }
            if n < 0 {
                if errno == EINTR { continue }
                return nil
            }
            if n == 0 { break }
            if data.count + n > maxBytes { return nil }
            data.append(buf, count: n)
        }
        return data
    }

    private static func untrustedGitConfigOverrides(from directory: URL?, includeNetworkKeys: Bool) -> [String] {
        guard let gitDir = resolveGitDir(startingAt: directory) else { return [] }
        var overrides: [String] = []
        var overriddenKeys = Set<String>()
        var visitedFiles = Set<String>()
        var filterSubsections = Set<String>()

        func emitOverride(_ key: String, value: String = "") {
            if overriddenKeys.insert("\(key)=\(value)").inserted {
                overrides.append("-c")
                overrides.append("\(key)=\(value)")
            }
        }

        func parseConfigFile(_ fileURL: URL, depth: Int) {
            guard depth <= 4 else { return }
            let stdPath = fileURL.standardizedFileURL.path
            guard visitedFiles.insert(stdPath).inserted else { return }
            guard let data = readBoundedRegularFile(at: fileURL, maxBytes: 1_048_576),
                  let content = String(data: data, encoding: .utf8) else { return }
            let configDir = fileURL.deletingLastPathComponent()
            var currentSection = ""
            var currentSubsection: String? = nil
            for rawLine in content.components(separatedBy: .newlines) {
                let trimmed = rawLine.trimmingCharacters(in: .whitespaces)
                if trimmed.isEmpty || trimmed.hasPrefix("#") || trimmed.hasPrefix(";") { continue }
                if trimmed.hasPrefix("["), let closeIdx = trimmed.firstIndex(of: "]") {
                    let header = String(trimmed[trimmed.index(after: trimmed.startIndex)..<closeIdx]).trimmingCharacters(in: .whitespaces)
                    if let quoteStart = header.firstIndex(of: "\""), let quoteEnd = header.lastIndex(of: "\""), quoteEnd > quoteStart {
                        currentSection = header[..<quoteStart].trimmingCharacters(in: .whitespaces).lowercased()
                        let rawSub = String(header[header.index(after: quoteStart)..<quoteEnd])
                        currentSubsection = rawSub.replacingOccurrences(of: "\\\"", with: "\"").replacingOccurrences(of: "\\\\", with: "\\")
                    } else {
                        currentSection = header.lowercased()
                        currentSubsection = nil
                    }
                    if currentSection == "filter", let sub = currentSubsection, !sub.isEmpty {
                        filterSubsections.insert(sub)
                    }
                    continue
                }
                guard let eqIdx = trimmed.firstIndex(of: "=") else { continue }
                let key = trimmed[..<eqIdx].trimmingCharacters(in: .whitespaces).lowercased()
                let rawVal = trimmed[trimmed.index(after: eqIdx)...].trimmingCharacters(in: .whitespaces)
                let cleanVal = rawVal.trimmingCharacters(in: CharacterSet(charactersIn: "\""))
                switch currentSection {
                case "filter":
                    if let sub = currentSubsection, !sub.isEmpty, ["clean", "smudge", "process"].contains(key) {
                        emitOverride("filter.\(sub).\(key)")
                        filterSubsections.insert(sub)
                    }
                case "merge":
                    if let sub = currentSubsection, !sub.isEmpty, key == "driver" {
                        emitOverride("merge.\(sub).driver")
                    }
                case "diff":
                    if let sub = currentSubsection, !sub.isEmpty, ["command", "textconv"].contains(key) {
                        emitOverride("diff.\(sub).\(key)")
                    }
                case "remote":
                    if includeNetworkKeys, let sub = currentSubsection, !sub.isEmpty, ["uploadpack", "receivepack", "proxy"].contains(key) {
                        emitOverride("remote.\(sub).\(key)")
                    }
                case "core":
                    if key == "sshcommand" {
                        emitOverride("core.sshCommand", value: "/usr/bin/false")
                    }
                case "credential":
                    if key == "helper" {
                        emitOverride("credential.helper")
                    }
                case "include", "includeif":
                    if key == "path", !cleanVal.isEmpty {
                        let expanded = (cleanVal as NSString).expandingTildeInPath
                        let incURL = expanded.hasPrefix("/")
                            ? URL(fileURLWithPath: expanded)
                            : configDir.appendingPathComponent(expanded)
                        parseConfigFile(incURL, depth: depth + 1)
                    }
                default:
                    break
                }
            }
        }

        parseConfigFile(gitDir.appendingPathComponent("config"), depth: 0)
        parseConfigFile(gitDir.appendingPathComponent("config.worktree"), depth: 0)
        for sub in filterSubsections.sorted() {
            emitOverride("filter.\(sub).required", value: "false")
        }
        return overrides
    }

    /// 校验 Git 分支/标签/远端名称，阻断前导 `-`、refspec 注入（`+`/`:`）及非法控制/通配字符
    public static func validateRefName(_ raw: String) -> String? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        let forbiddenChars = CharacterSet(charactersIn: "+:^~?*[]\\")
        guard !trimmed.isEmpty,
              !trimmed.hasPrefix("-"),
              !trimmed.hasPrefix("/"),
              !trimmed.hasSuffix("/"),
              !trimmed.hasPrefix("."),
              !trimmed.hasSuffix("."),
              !trimmed.hasSuffix(".lock"),
              !trimmed.contains(".."),
              !trimmed.contains("//"),
              !trimmed.contains("/.lock"),
              !trimmed.contains(".lock/"),
              !trimmed.contains("@{"),
              trimmed != "@",
              !trimmed.contains("\0"),
              trimmed.rangeOfCharacter(from: forbiddenChars) == nil,
              trimmed.rangeOfCharacter(from: .controlCharacters) == nil,
              trimmed.rangeOfCharacter(from: .whitespaces) == nil else {
            return nil
        }
        return trimmed
    }

    /// 校验 Git commit-ish / 引用（允许 SHA、HEAD~1、origin/main 等，但严禁前导 `-` 与空白/控制符）
    public static func validateCommitish(_ raw: String) -> String? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              !trimmed.hasPrefix("-"),
              !trimmed.contains("\0"),
              trimmed.rangeOfCharacter(from: .controlCharacters) == nil,
              trimmed.rangeOfCharacter(from: .whitespaces) == nil else {
            return nil
        }
        return trimmed
    }

    /// 校验 Git 克隆/远端 URL，阻断前导 `-` 选项注入与 `ext::`/`fd::` 危险协议
    public static func validateCloneURL(_ raw: String) -> String? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              !trimmed.hasPrefix("-"),
              !trimmed.contains("\0"),
              trimmed.rangeOfCharacter(from: .controlCharacters) == nil else {
            return nil
        }
        let lower = trimmed.lowercased()
        if lower.hasPrefix("ext::") || lower.hasPrefix("fd::") {
            return nil
        }
        let allowedSchemes = ["https://", "http://", "ssh://", "git://", "git@", "file://"]
        if allowedSchemes.contains(where: { lower.hasPrefix($0) }) {
            return trimmed
        }
        if !trimmed.contains("://") && !trimmed.contains("::") {
            return trimmed
        }
        return nil
    }

    /// 校验相对路径解析符号链接后仍严格落在 repoRoot 之内；
    /// `allowSymlinkLeaf == true` 仅用于删除/丢弃软链本身（如 `discardChanges`），严禁用于读取文件内容。
    public static func resolvedPathInsideRepo(repoRoot: URL, relativePath: String, allowSymlinkLeaf: Bool = false) -> URL? {
        let trimmed = relativePath.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !trimmed.hasPrefix("/"), !trimmed.contains("\0") else { return nil }
        let rootResolved = repoRoot.resolvingSymlinksInPath().standardizedFileURL
        let rootPrefix = rootResolved.path.hasSuffix("/") ? rootResolved.path : rootResolved.path + "/"
        let candidate = rootResolved.appendingPathComponent(trimmed).standardizedFileURL
        guard candidate.path.hasPrefix(rootPrefix) else { return nil }
        let parentResolved = candidate.deletingLastPathComponent().resolvingSymlinksInPath().standardizedFileURL
        guard parentResolved.path == rootResolved.path || parentResolved.path.hasPrefix(rootPrefix) else { return nil }
        var st = stat()
        if lstat(candidate.path, &st) == 0 && (st.st_mode & S_IFMT) == S_IFLNK {
            return allowSymlinkLeaf ? candidate : nil
        }
        let targetResolved = candidate.resolvingSymlinksInPath().standardizedFileURL
        guard targetResolved.path.hasPrefix(rootPrefix) else { return nil }
        return candidate
    }

    /// 快速判断目录是否位于 Git 仓库中并返回仓库根路径（无外部进程开销的向上查找 .git）
    /// 使用 NSString.deletingLastPathComponent + maxDepth 双保险，彻底避免 URL("/") -> "/.." 死循环
    public static func findRepoRoot(from directory: URL, maxDepth: Int = 64) -> URL? {
        var cur = directory.standardizedFileURL.resolvingSymlinksInPath()
        let fm = FileManager.default
        for _ in 0..<maxDepth {
            let dotGit = cur.appendingPathComponent(".git").path
            if fm.fileExists(atPath: dotGit) {
                return cur
            }
            let path = cur.path
            if path == "/" || path.isEmpty { return nil }
            let parentPath = (path as NSString).deletingLastPathComponent
            if parentPath == path || parentPath.isEmpty { return nil }
            cur = URL(fileURLWithPath: parentPath, isDirectory: true)
        }
        return nil
    }

    /// 初始化 Git 仓库，并按设置自动生成标准 .gitignore
    public static func initRepo(at directory: URL, createGitignore: Bool) -> CommandResult {
        let res = runGit(arguments: ["init"], currentDirectory: directory)
        GitCommandLogger.shared.record(command: "git init (\(directory.lastPathComponent))", result: res)

        if res.succeeded && createGitignore {
            let gitignoreURL = directory.appendingPathComponent(".gitignore")
            if !FileManager.default.fileExists(atPath: gitignoreURL.path) {
                let template = """
                # System & Editor Files
                .DS_Store
                ._*
                .Spotlight-V100
                .Trashes
                Thumbs.db
                *.swp
                *.swo
                .vscode/
                .idea/

                # Build & Dependencies
                .build/
                dist/
                build/
                node_modules/
                __pycache__/
                *.pyc
                .venv/

                # Secrets & Local Config
                .env
                .env.local
                *.log
                """
                do {
                    try template.write(to: gitignoreURL, atomically: true, encoding: .utf8)
                    GitCommandLogger.shared.record(
                        command: "auto-create .gitignore",
                        result: CommandResult(exitCode: 0, stdout: L("已自动生成标准 .gitignore", "Generated standard .gitignore"), stderr: "", timedOut: false)
                    )
                } catch {
                    GitCommandLogger.shared.record(
                        command: "auto-create .gitignore",
                        result: CommandResult(exitCode: -1, stdout: "", stderr: error.localizedDescription, timedOut: false)
                    )
                }
            }
        }
        return res
    }

    /// 解析仓库真实 `.git` 目录（兼容标准 `.git/` 目录与 `git worktree` / submodule 的 `gitdir:` 指针文件；防云端下载、符号链接与超大文件读取）
    public static func resolvedGitDir(for repoRoot: URL) -> URL? {
        let dotGit = repoRoot.appendingPathComponent(".git")
        var st = stat()
        guard lstat(dotGit.path, &st) == 0 else { return nil }
        let ftype = st.st_mode & S_IFMT
        if ftype == S_IFDIR {
            return dotGit
        }
        guard ftype == S_IFREG,
              !CloudGuard.isDatalessOrSymlinkTargetDataless(dotGit),
              let data = readBoundedRegularFile(at: dotGit, maxBytes: 4096),
              let pointer = String(data: data, encoding: .utf8) else {
            return nil
        }
        for line in pointer.components(separatedBy: .newlines) {
            let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.lowercased().hasPrefix("gitdir:") {
                let rel = trimmed.dropFirst("gitdir:".count).trimmingCharacters(in: .whitespaces)
                guard !rel.isEmpty else { continue }
                return rel.hasPrefix("/")
                    ? URL(fileURLWithPath: rel, isDirectory: true).standardizedFileURL
                    : repoRoot.appendingPathComponent(rel, isDirectory: true).standardizedFileURL
            }
        }
        return nil
    }

    /// 零外部进程开销：直接读取子目录 .git/HEAD（支持常规仓库与 git worktree），微秒级识别是否为 Git 项目及其当前分支
    public static func detectChildRepoBranch(at folderURL: URL) -> String? {
        let dotGit = folderURL.appendingPathComponent(".git")
        var st = stat()
        guard lstat(dotGit.path, &st) == 0 else { return nil }
        let ftype = st.st_mode & S_IFMT
        guard ftype == S_IFDIR || ftype == S_IFREG else { return nil }
        guard let gitDir = resolvedGitDir(for: folderURL) else { return "⎇ git" }
        let headURL = gitDir.appendingPathComponent("HEAD")

        guard let headData = readBoundedRegularFile(at: headURL, maxBytes: 1024),
              let headText = String(data: headData, encoding: .utf8)?
            .trimmingCharacters(in: .whitespacesAndNewlines),
              !headText.isEmpty else {
            return "⎇ git"
        }

        if headText.hasPrefix("ref: refs/heads/") {
            let branch = String(headText.dropFirst("ref: refs/heads/".count))
            return "⎇ \(branch)"
        }
        if headText.hasPrefix("ref: ") {
            let refName = String(headText.dropFirst("ref: ".count))
            return "⎇ \((refName as NSString).lastPathComponent)"
        }
        return "⎇ \(String(headText.prefix(7)))"
    }

    /// 轻量检测子 Git 仓库是否存在未提交变更（单次 status --porcelain=v1 -unormal，零 fsmonitor 执行），供父目录外层显示 M 脏标识
    public static func detectChildRepoDirtyStatus(at folderURL: URL) -> GitFileBadge {
        guard detectChildRepoBranch(at: folderURL) != nil,
              ToolLocator.gitPath != nil else {
            return .clean
        }
        let res = runGit(
            arguments: ["-c", "core.quotepath=false", "status", "--porcelain=v1", "-unormal"],
            currentDirectory: folderURL,
            timeoutSeconds: 1.5
        )
        guard res.succeeded else { return .clean }
        var hasConflict = false
        var hasModified = false
        for line in res.stdout.components(separatedBy: .newlines) where line.count >= 3 {
            let x = line[line.startIndex]
            let y = line[line.index(after: line.startIndex)]
            if x == "U" || y == "U" || (x == "A" && y == "A") || (x == "D" && y == "D") {
                hasConflict = true
                break
            }
            hasModified = true
        }
        if hasConflict { return .conflict }
        return hasModified ? .modified : .clean
    }

    /// 目录列表专用轻量查询：单次 git status --porcelain=v1 -uno（超时 2s），并向上汇总到直接子目录，避免遍历未跟踪大目录导致高 CPU
    public static func lightweightStatusMap(for directory: URL) -> [String: GitFileBadge] {
        guard ToolLocator.gitPath != nil,
              let root = findRepoRoot(from: directory) else { return [:] }
        if root.standardizedFileURL == FileManager.default.homeDirectoryForCurrentUser.standardizedFileURL {
            return [:]
        }
        let statusRes = runGit(
            arguments: ["-c", "core.quotepath=false", "status", "--porcelain=v1", "-uno"],
            currentDirectory: root,
            timeoutSeconds: 2.0
        )
        guard statusRes.succeeded else { return [:] }
        let dirStdPath = directory.standardizedFileURL.resolvingSymlinksInPath().path
        var map: [String: GitFileBadge] = [:]
        for line in statusRes.stdout.components(separatedBy: .newlines) where line.count >= 4 {
            let x = line[line.startIndex]
            let y = line[line.index(after: line.startIndex)]
            let rawPath = String(line.dropFirst(3)).trimmingCharacters(in: CharacterSet(charactersIn: "\""))
            let path = rawPath.components(separatedBy: " -> ").last ?? rawPath
            let badge: GitFileBadge
            if x == "U" || y == "U" { badge = .conflict }
            else if x == "A" || y == "A" { badge = .added }
            else if x == "D" || y == "D" { badge = .deleted }
            else if x == "R" || y == "R" { badge = .renamed }
            else { badge = .modified }

            let fullURL = root.appendingPathComponent(path).standardizedFileURL
            let fullPath = fullURL.path
            map[fullPath] = badge

            // 同步冒泡到当前浏览目录下的直接子文件夹（例如 Sources/ 下有改动时，Sources 行显示 M）
            let prefix = dirStdPath == "/" ? "/" : dirStdPath + "/"
            if fullPath.hasPrefix(prefix) {
                let rel = String(fullPath.dropFirst(prefix.count))
                if let firstComp = rel.split(separator: "/").first, rel.contains("/") {
                    let childDirPath = directory.appendingPathComponent(String(firstComp)).standardizedFileURL.path
                    if map[childDirPath] == nil || badge == .conflict {
                        map[childDirPath] = badge
                    }
                }
            }
        }
        return map
    }

    public static func snapshot(for directory: URL) -> GitRepoSnapshot? {
        guard ToolLocator.gitPath != nil,
              let root = findRepoRoot(from: directory) else { return nil }

        let branchRes = runGit(arguments: ["rev-parse", "--abbrev-ref", "HEAD"], currentDirectory: root)
        let currentBranch = branchRes.succeeded ? branchRes.stdout.trimmingCharacters(in: .whitespacesAndNewlines) : "main"

        let branchesRes = runGit(arguments: ["branch", "--format=%(refname:short)"], currentDirectory: root)
        let branches = branchesRes.stdout
            .components(separatedBy: .newlines)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }

        let statusRes = runGit(arguments: ["-c", "core.quotepath=false", "status", "--porcelain=v1", "-uall"], currentDirectory: root)
        var changed: [GitChangedFile] = []
        var statusMap: [String: GitFileBadge] = [:]

        for line in statusRes.stdout.components(separatedBy: .newlines) where line.count >= 4 {
            let x = line[line.startIndex]
            let y = line[line.index(after: line.startIndex)]
            let rawPath = String(line.dropFirst(3)).trimmingCharacters(in: CharacterSet(charactersIn: "\""))
            let path = rawPath.components(separatedBy: " -> ").last ?? rawPath

            let badge: GitFileBadge
            if x == "U" || y == "U" || (x == "A" && y == "A") || (x == "D" && y == "D") {
                badge = .conflict
            } else if x == "?" && y == "?" {
                badge = .untracked
            } else if x == "A" || y == "A" {
                badge = .added
            } else if x == "D" || y == "D" {
                badge = .deleted
            } else if x == "R" || y == "R" {
                badge = .renamed
            } else {
                badge = .modified
            }

            let staged = (x != " " && x != "?")
            changed.append(GitChangedFile(relativePath: path, badge: badge, staged: staged))
            let absPath = root.appendingPathComponent(path).standardizedFileURL.path
            statusMap[absPath] = badge
        }

        let logRes = runGit(
            arguments: ["log", "-n", "15", "--pretty=format:%h|%an|%cr|%s"],
            currentDirectory: root
        )
        let commits: [GitCommitInfo] = logRes.stdout.components(separatedBy: .newlines).compactMap { line in
            let parts = line.split(separator: "|", maxSplits: 3).map(String.init)
            guard parts.count == 4 else { return nil }
            return GitCommitInfo(hash: parts[0], author: parts[1], relativeDate: parts[2], message: parts[3])
        }

        return GitRepoSnapshot(
            repoRoot: root,
            currentBranch: currentBranch.isEmpty ? "main" : currentBranch,
            branches: branches.isEmpty ? [currentBranch.isEmpty ? "main" : currentBranch] : branches,
            changedFiles: changed,
            fileStatusMap: statusMap,
            recentCommits: commits
        )
    }

    public static func diff(repoRoot: URL, relativePath: String) -> String {
        guard ToolLocator.gitPath != nil else { return "" }
        // 严禁通过 ../ 或符号链接越界读取仓库外文件；软链仅展示 readlink 目标，绝不跟随解引用
        guard let safeURL = resolvedPathInsideRepo(repoRoot: repoRoot, relativePath: relativePath, allowSymlinkLeaf: true) else {
            return ""
        }
        var st = stat()
        if lstat(safeURL.path, &st) == 0 && (st.st_mode & S_IFMT) == S_IFLNK {
            if let target = try? FileManager.default.destinationOfSymbolicLink(atPath: safeURL.path) {
                return "+ [symlink -> \(target)]"
            }
            return "+ [symlink]"
        }
        if CloudGuard.isDatalessOrSymlinkTargetDataless(safeURL) {
            return L("(云端占位文件，已跳过预览以防触发下载)", "(Cloud placeholder file, skipped preview to prevent download)")
        }
        let res = runGit(arguments: ["-c", "core.quotepath=false", "diff", "--no-ext-diff", "--no-textconv", "HEAD", "--", relativePath], currentDirectory: repoRoot)
        if !res.stdout.isEmpty {
            let maxDiffBytes = 160 * 1024
        if res.stdout.utf8.count > maxDiffBytes {
            let truncated = String(res.stdout.utf8.prefix(maxDiffBytes)) ?? String(res.stdout.prefix(160_000))
            return truncated + "\n\n" + L("…（Diff 超过 160 KB，已自动截断以防界面卡顿）", "…(Diff exceeds 160 KB; truncated to keep UI responsive)")
        }
        return res.stdout.count > 160_000 ? String(res.stdout.prefix(160_000)) + "\n\n" + L("…（差异过长，已截断前 160 KB）", "…(Diff too long; truncated to first 160 KB)") : res.stdout
        }
        let unstaged = runGit(arguments: ["-c", "core.quotepath=false", "diff", "--no-ext-diff", "--no-textconv", "--", relativePath], currentDirectory: repoRoot)
        if !unstaged.stdout.isEmpty {
            return unstaged.stdout.count > 160_000 ? String(unstaged.stdout.prefix(160_000)) + "\n\n" + L("…（差异过长，已截断前 160 KB）", "…(Diff too long; truncated to first 160 KB)") : unstaged.stdout
        }
        guard (st.st_mode & S_IFMT) == S_IFREG else {
            return L("(非普通文件，已跳过读取)", "(Non-regular file, skipped)")
        }
        // 未追踪文件以 O_RDONLY|O_NOFOLLOW|O_NONBLOCK 仅读取前 64KB，防 FIFO 阻塞与超大文件 OOM
        let fd = open(safeURL.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK)
        if fd >= 0 {
            defer { close(fd) }
            var buf = [UInt8](repeating: 0, count: 65_536)
            let n = Darwin.read(fd, &buf, buf.count)
            if n > 0, let content = String(bytes: buf[0..<n], encoding: .utf8) {
                let lines = content.components(separatedBy: .newlines).prefix(200)
                return lines.map { "+ \($0)" }.joined(separator: "\n")
            }
        }
        return L("(二进制文件或无差异)", "(Binary file or no diff)")
    }

    /// 提交变更：`relativePaths` 非空时仅暂存指定路径；为空且 `stageAll == false` 时仅提交已暂存区（不执行 `git add -A`）；`stageAll == nil` 时若暂存区非空则仅提交已暂存区，否则自动 `git add -A`。
    public static func commit(repoRoot: URL, relativePaths: [String], message: String, stageAll: Bool? = nil) -> CommandResult {
        guard ToolLocator.gitPath != nil else {
            return CommandResult(exitCode: -1, stdout: "", stderr: L("未找到 git", "git not found"), timedOut: false)
        }
        let trimmed = message.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            return CommandResult(exitCode: -1, stdout: "", stderr: L("提交说明不能为空", "Commit message cannot be empty"), timedOut: false)
        }
        if !relativePaths.isEmpty {
            let addArgs = ["add", "--"] + relativePaths
            let addRes = runGit(arguments: addArgs, currentDirectory: repoRoot)
            GitCommandLogger.shared.record(command: "git " + addArgs.joined(separator: " "), result: addRes)
            guard addRes.succeeded else { return addRes }
        } else {
            let shouldStageAll: Bool
            if let explicit = stageAll {
                shouldStageAll = explicit
            } else {
                // 若已有暂存改动（diff --cached --quiet 非 0），尊重用户局部暂存，绝不偷偷 git add -A
                let cachedCheck = runGit(arguments: ["diff", "--cached", "--quiet"], currentDirectory: repoRoot)
                shouldStageAll = cachedCheck.succeeded
            }
            if shouldStageAll {
                let addRes = runGit(arguments: ["add", "-A"], currentDirectory: repoRoot)
                GitCommandLogger.shared.record(command: "git add -A", result: addRes)
                guard addRes.succeeded else { return addRes }
            }
        }
        let commitRes = runGit(arguments: ["commit", "-m", trimmed], currentDirectory: repoRoot)
        GitCommandLogger.shared.record(command: "git commit -m \"\(trimmed)\"", result: commitRes)
        return commitRes
    }

    public static func checkout(repoRoot: URL, branch: String) -> CommandResult {
        guard ToolLocator.gitPath != nil else {
            return CommandResult(exitCode: -1, stdout: "", stderr: L("未找到 git", "git not found"), timedOut: false)
        }
        guard let safeBranch = validateCommitish(branch) else {
            return CommandResult(exitCode: -1, stdout: "", stderr: L("无效的分支或引用名：\(branch)", "Invalid branch or ref name: \(branch)"), timedOut: false)
        }
        let res = runGit(arguments: ["checkout", safeBranch, "--"], currentDirectory: repoRoot)
        GitCommandLogger.shared.record(command: "git checkout \(safeBranch) --", result: res)
        return res
    }

    public static func pull(repoRoot: URL) -> CommandResult {
        guard ToolLocator.gitPath != nil else {
            return CommandResult(exitCode: -1, stdout: "", stderr: L("未找到 git", "git not found"), timedOut: false)
        }
        let res = runGit(arguments: ["pull", "--ff-only"], currentDirectory: repoRoot, timeoutSeconds: 30.0)
        GitCommandLogger.shared.record(command: "git pull --ff-only", result: res)
        return res
    }

    public static func push(repoRoot: URL) -> CommandResult {
        guard ToolLocator.gitPath != nil else {
            return CommandResult(exitCode: -1, stdout: "", stderr: L("未找到 git", "git not found"), timedOut: false)
        }
        let res = runGit(arguments: ["push"], currentDirectory: repoRoot, timeoutSeconds: 30.0)
        GitCommandLogger.shared.record(command: "git push", result: res)
        return res
    }

    // MARK: - Visual Git DAG Graph & Interactive Operations

    /// 获取带父子拓扑关系与分支/标签装饰的完整 DAG 提交图谱
    public static func graphRows(repoRoot: URL, limit: Int = 120, allBranches: Bool = true) -> [GitGraphRow] {
        guard ToolLocator.gitPath != nil else { return [] }
        var args = ["log"]
        if allBranches { args.append("--all") }
        args.append(contentsOf: [
            "--date-order",
            "-n", "\(max(10, min(limit, 500)))",
            "--pretty=format:%H%x1f%h%x1f%P%x1f%an%x1f%cr%x1f%D%x1f%s"
        ])
        let res = runGit(arguments: args, currentDirectory: repoRoot, timeoutSeconds: 8.0)
        guard res.succeeded else { return [] }
        let sep = "\u{1f}"
        let commits: [GitGraphCommit] = res.stdout.components(separatedBy: .newlines).compactMap { line in
            guard !line.isEmpty else { return nil }
            let parts = line.components(separatedBy: sep)
            guard parts.count >= 7 else { return nil }
            let parents = parts[2].split(separator: " ").map(String.init).filter { !$0.isEmpty }
            let refs = GitGraphLayoutEngine.parseDecorations(parts[5])
            return GitGraphCommit(
                fullHash: parts[0],
                shortHash: parts[1],
                parentHashes: parents,
                author: parts[3],
                relativeDate: parts[4],
                refs: refs,
                message: parts[6...].joined(separator: sep)
            )
        }
        return GitGraphLayoutEngine.buildLayout(commits: commits)
    }

    /// 列出某一条历史提交中发生变更的文件清单
    public static func commitChangedFiles(repoRoot: URL, fullHash: String) -> [GitCommitFileChange] {
        guard ToolLocator.gitPath != nil, let safeHash = validateCommitish(fullHash) else { return [] }
        let res = runGit(arguments: ["-c", "core.quotepath=false", "show", "--pretty=format:", "--name-status", "--root", safeHash],
            currentDirectory: repoRoot,
            timeoutSeconds: 6.0
        )
        guard res.succeeded else { return [] }
        return res.stdout.components(separatedBy: .newlines).compactMap { line in
            let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { return nil }
            let cols = trimmed.components(separatedBy: "\t")
            guard cols.count >= 2 else { return nil }
            let status = String(cols[0].prefix(1))
            let path = cols.last ?? cols[1]
            return GitCommitFileChange(status: status, relativePath: path)
        }
    }

    /// 查看某条历史提交的完整或单文件红绿 Diff
    public static func commitFileDiff(repoRoot: URL, fullHash: String, relativePath: String? = nil) -> String {
        guard ToolLocator.gitPath != nil else { return "" }
        guard validateCommitish(fullHash) != nil else { return "" }
        var args = ["show", "--no-ext-diff", "--no-textconv", "--stat=120", "-p", "--root", fullHash, "--"]
        if let relativePath, !relativePath.isEmpty {
            args = ["show", "--no-ext-diff", "--no-textconv", "-p", "--root", fullHash, "--", relativePath]
        }
        let res = runGit(arguments: args, currentDirectory: repoRoot, timeoutSeconds: 8.0)
        if res.stdout.count > 160_000 {
            return String(res.stdout.prefix(160_000)) + L("\n\n…（差异过长，已截断前 160 KB）", "\n\n… (diff truncated to first 160 KB)")
        }
        return res.stdout
    }

    public static func fetch(repoRoot: URL) -> CommandResult {
        guard ToolLocator.gitPath != nil else {
            return CommandResult(exitCode: -1, stdout: "", stderr: L("未找到 git", "git not found"), timedOut: false)
        }
        let res = runGit(arguments: ["fetch", "--all", "--prune"], currentDirectory: repoRoot, timeoutSeconds: 30.0)
        GitCommandLogger.shared.record(command: "git fetch --all --prune", result: res)
        return res
    }

    public static func stageFile(repoRoot: URL, relativePath: String) -> CommandResult {
        guard ToolLocator.gitPath != nil else {
            return CommandResult(exitCode: -1, stdout: "", stderr: L("未找到 git", "git not found"), timedOut: false)
        }
        let res = runGit(arguments: ["add", "--", relativePath], currentDirectory: repoRoot)
        GitCommandLogger.shared.record(command: "git add -- \(relativePath)", result: res)
        return res
    }

    public static func unstageFile(repoRoot: URL, relativePath: String) -> CommandResult {
        guard ToolLocator.gitPath != nil else {
            return CommandResult(exitCode: -1, stdout: "", stderr: L("未找到 git", "git not found"), timedOut: false)
        }
        let res = runGit(arguments: ["reset", "HEAD", "--", relativePath], currentDirectory: repoRoot)
        GitCommandLogger.shared.record(command: "git reset HEAD -- \(relativePath)", result: res)
        return res
    }

    public static func discardChanges(repoRoot: URL, relativePath: String, untracked: Bool) -> CommandResult {
        guard ToolLocator.gitPath != nil else {
            return CommandResult(exitCode: -1, stdout: "", stderr: L("未找到 git", "git not found"), timedOut: false)
        }
        if untracked {
            guard let fileURL = resolvedPathInsideRepo(repoRoot: repoRoot, relativePath: relativePath, allowSymlinkLeaf: true) else {
                return CommandResult(exitCode: -1, stdout: "", stderr: L("拒绝删除仓库外部或越界路径：\(relativePath)", "Refused to delete path outside repository: \(relativePath)"), timedOut: false)
            }
            do {
                var resulting: NSURL?
                try FileManager.default.trashItem(at: fileURL, resultingItemURL: &resulting)
                if let trashedURL = resulting as URL? {
                    FileLifecycleCoordinator.shared.emit(.moved(from: fileURL, to: trashedURL))
                }
                let ok = CommandResult(exitCode: 0, stdout: L("已移入废纸篓：\(relativePath)", "Moved to Trash: \(relativePath)"), stderr: "", timedOut: false)
                GitCommandLogger.shared.record(command: "trash \(relativePath)", result: ok)
                return ok
            } catch {
                let errRes = CommandResult(
                    exitCode: -1,
                    stdout: "",
                    stderr: L("无法移入废纸篓（已取消操作以防永久删除）：\(error.localizedDescription)", "Could not move to Trash (aborted to prevent permanent deletion): \(error.localizedDescription)"),
                    timedOut: false
                )
                GitCommandLogger.shared.record(command: "trash \(relativePath)", result: errRes)
                return errRes
            }
        }
        let res = runGit(arguments: ["checkout", "HEAD", "--", relativePath], currentDirectory: repoRoot)
        GitCommandLogger.shared.record(command: "git checkout HEAD -- \(relativePath)", result: res)
        return res
    }

    public static func createBranch(repoRoot: URL, name: String, startPoint: String? = nil, checkout: Bool = true) -> CommandResult {
        guard ToolLocator.gitPath != nil else {
            return CommandResult(exitCode: -1, stdout: "", stderr: L("未找到 git", "git not found"), timedOut: false)
        }
        guard let trimmed = validateRefName(name) else {
            return CommandResult(exitCode: -1, stdout: "", stderr: L("分支名称无效或包含非法字符", "Invalid branch name"), timedOut: false)
        }
        var args = checkout ? ["checkout", "-b", trimmed] : ["branch", "--", trimmed]
        if let startPoint, !startPoint.isEmpty {
            guard let safeStart = validateCommitish(startPoint) else {
                return CommandResult(exitCode: -1, stdout: "", stderr: L("起点引用无效：\(startPoint)", "Invalid start ref: \(startPoint)"), timedOut: false)
            }
            args.append(safeStart)
        }
        if checkout { args.append("--") }
        let res = runGit(arguments: args, currentDirectory: repoRoot)
        GitCommandLogger.shared.record(command: "git " + args.joined(separator: " "), result: res)
        return res
    }

    public static func deleteBranch(repoRoot: URL, name: String, force: Bool = false) -> CommandResult {
        guard ToolLocator.gitPath != nil else {
            return CommandResult(exitCode: -1, stdout: "", stderr: L("未找到 git", "git not found"), timedOut: false)
        }
        guard let safeName = validateRefName(name) else {
            return CommandResult(exitCode: -1, stdout: "", stderr: L("分支名称无效", "Invalid branch name"), timedOut: false)
        }
        let flag = force ? "-D" : "-d"
        let res = runGit(arguments: ["branch", flag, "--", safeName], currentDirectory: repoRoot)
        GitCommandLogger.shared.record(command: "git branch \(flag) -- \(safeName)", result: res)
        return res
    }

    // merge(repoRoot:sourceRef:squash:noFastForward:) 统一在下方 Full Git Pro Suite 区域提供

    public static func rebase(repoRoot: URL, ontoRef: String) -> CommandResult {
        guard ToolLocator.gitPath != nil else {
            return CommandResult(exitCode: -1, stdout: "", stderr: L("未找到 git", "git not found"), timedOut: false)
        }
        guard let safeRef = validateCommitish(ontoRef) else {
            return CommandResult(exitCode: -1, stdout: "", stderr: L("无效的 rebase 目标引用", "Invalid rebase target ref"), timedOut: false)
        }
        let res = runGit(arguments: ["rebase", "--", safeRef], currentDirectory: repoRoot, timeoutSeconds: 20.0)
        GitCommandLogger.shared.record(command: "git rebase -- \(safeRef)", result: res)
        return res
    }

    public static func cherryPick(repoRoot: URL, commitHash: String) -> CommandResult {
        guard ToolLocator.gitPath != nil else {
            return CommandResult(exitCode: -1, stdout: "", stderr: L("未找到 git", "git not found"), timedOut: false)
        }
        guard let safeHash = validateCommitish(commitHash) else {
            return CommandResult(exitCode: -1, stdout: "", stderr: L("无效的提交引用", "Invalid commit ref"), timedOut: false)
        }
        let res = runGit(arguments: ["cherry-pick", "--", safeHash], currentDirectory: repoRoot, timeoutSeconds: 20.0)
        GitCommandLogger.shared.record(command: "git cherry-pick -- \(safeHash)", result: res)
        return res
    }

    public static func revertCommit(repoRoot: URL, commitHash: String) -> CommandResult {
        guard ToolLocator.gitPath != nil else {
            return CommandResult(exitCode: -1, stdout: "", stderr: L("未找到 git", "git not found"), timedOut: false)
        }
        guard let safeHash = validateCommitish(commitHash) else {
            return CommandResult(exitCode: -1, stdout: "", stderr: L("无效的提交引用", "Invalid commit ref"), timedOut: false)
        }
        let res = runGit(arguments: ["revert", "--no-edit", "--", safeHash], currentDirectory: repoRoot, timeoutSeconds: 20.0)
        GitCommandLogger.shared.record(command: "git revert --no-edit -- \(safeHash)", result: res)
        return res
    }

    public static func reset(repoRoot: URL, commitHash: String, hard: Bool) -> CommandResult {
        guard ToolLocator.gitPath != nil else {
            return CommandResult(exitCode: -1, stdout: "", stderr: L("未找到 git", "git not found"), timedOut: false)
        }
        guard let safeHash = validateCommitish(commitHash) else {
            return CommandResult(exitCode: -1, stdout: "", stderr: L("无效的提交引用", "Invalid commit ref"), timedOut: false)
        }
        let mode = hard ? "--hard" : "--soft"
        let res = runGit(arguments: ["reset", mode, safeHash, "--"], currentDirectory: repoRoot, timeoutSeconds: 15.0)
        GitCommandLogger.shared.record(command: "git reset \(mode) \(safeHash) --", result: res)
        return res
    }

    public static func createTag(repoRoot: URL, name: String, commitHash: String) -> CommandResult {
        guard ToolLocator.gitPath != nil else {
            return CommandResult(exitCode: -1, stdout: "", stderr: L("未找到 git", "git not found"), timedOut: false)
        }
        guard let trimmed = validateRefName(name), let safeHash = validateCommitish(commitHash) else {
            return CommandResult(exitCode: -1, stdout: "", stderr: L("标签名称或提交引用无效", "Invalid tag name or commit ref"), timedOut: false)
        }
        let res = runGit(arguments: ["tag", "--", trimmed, safeHash], currentDirectory: repoRoot)
        GitCommandLogger.shared.record(command: "git tag -- \(trimmed) \(safeHash)", result: res)
        return res
    }

    public static func listTags(repoRoot: URL) -> [String] {
        guard ToolLocator.gitPath != nil else { return [] }
        let res = runGit(arguments: ["tag", "--sort=-creatordate"], currentDirectory: repoRoot)
        guard res.succeeded else { return [] }
        return res.stdout.components(separatedBy: .newlines).map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
    }

    public static func listRemoteBranches(repoRoot: URL) -> [String] {
        guard ToolLocator.gitPath != nil else { return [] }
        let res = runGit(arguments: ["branch", "-r", "--format=%(refname:short)"], currentDirectory: repoRoot)
        guard res.succeeded else { return [] }
        return res.stdout.components(separatedBy: .newlines).map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty && !$0.hasSuffix("/HEAD") }
    }

    public static func listStashes(repoRoot: URL) -> [GitStashEntry] {
        guard ToolLocator.gitPath != nil else { return [] }
        let res = runGit(arguments: ["stash", "list", "--pretty=format:%gd%x1f%gs"], currentDirectory: repoRoot)
        guard res.succeeded else { return [] }
        return res.stdout.components(separatedBy: .newlines).enumerated().compactMap { idx, line in
            guard !line.isEmpty else { return nil }
            let parts = line.components(separatedBy: "\u{1f}")
            let ref = parts.first ?? "stash@{\(idx)}"
            let msg = parts.count > 1 ? parts[1] : ref
            return GitStashEntry(index: idx, refName: ref, message: msg)
        }
    }

    public static func stashPush(repoRoot: URL, message: String? = nil) -> CommandResult {
        guard ToolLocator.gitPath != nil else {
            return CommandResult(exitCode: -1, stdout: "", stderr: L("未找到 git", "git not found"), timedOut: false)
        }
        var args = ["stash", "push", "-u"]
        if let message, !message.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            args.append(contentsOf: ["-m", message.trimmingCharacters(in: .whitespacesAndNewlines)])
        }
        let res = runGit(arguments: args, currentDirectory: repoRoot)
        GitCommandLogger.shared.record(command: "git " + args.joined(separator: " "), result: res)
        return res
    }

    public static func stashPop(repoRoot: URL, index: Int = 0) -> CommandResult {
        guard ToolLocator.gitPath != nil else {
            return CommandResult(exitCode: -1, stdout: "", stderr: L("未找到 git", "git not found"), timedOut: false)
        }
        let ref = "stash@{\(max(0, index))}"
        let res = runGit(arguments: ["stash", "pop", ref], currentDirectory: repoRoot)
        GitCommandLogger.shared.record(command: "git stash pop \(ref)", result: res)
        return res
    }

    public static func stashDrop(repoRoot: URL, index: Int = 0) -> CommandResult {
        guard ToolLocator.gitPath != nil else {
            return CommandResult(exitCode: -1, stdout: "", stderr: L("未找到 git", "git not found"), timedOut: false)
        }
        let ref = "stash@{\(max(0, index))}"
        let res = runGit(arguments: ["stash", "drop", ref], currentDirectory: repoRoot)
        GitCommandLogger.shared.record(command: "git stash drop \(ref)", result: res)
        return res
    }

    // MARK: - Full Git Pro Suite (Remotes, Refspec Push, Orphan/Snapshot Release, Squash, Amend, Reflog, Blame, Conflicts, Submodules, Worktrees, Clone, Hunk Staging)

    public struct GitRemoteInfo: Sendable, Hashable {
        public let name: String
        public let fetchURL: String
        public let pushURL: String

        public init(name: String, fetchURL: String, pushURL: String) {
            self.name = name
            self.fetchURL = fetchURL
            self.pushURL = pushURL
        }
    }

    public struct GitReflogEntry: Sendable, Hashable {
        public let fullHash: String
        public let shortHash: String
        public let selector: String
        public let action: String
        public let relativeDate: String

        public init(fullHash: String, shortHash: String, selector: String, action: String, relativeDate: String) {
            self.fullHash = fullHash
            self.shortHash = shortHash
            self.selector = selector
            self.action = action
            self.relativeDate = relativeDate
        }
    }

    public struct GitSubmoduleInfo: Sendable, Hashable {
        public let path: String
        public let commitHash: String
        public let statusSymbol: String
        public let description: String

        public init(path: String, commitHash: String, statusSymbol: String, description: String) {
            self.path = path
            self.commitHash = commitHash
            self.statusSymbol = statusSymbol
            self.description = description
        }
    }

    public struct GitWorktreeInfo: Sendable, Hashable {
        public let path: String
        public let branch: String
        public let headHash: String
        public let isMain: Bool

        public init(path: String, branch: String, headHash: String, isMain: Bool) {
            self.path = path
            self.branch = branch
            self.headHash = headHash
            self.isMain = isMain
        }
    }

    public struct GitBlameLine: Sendable, Hashable {
        public let lineNumber: Int
        public let shortHash: String
        public let author: String
        public let dateString: String
        public let content: String

        public init(lineNumber: Int, shortHash: String, author: String, dateString: String, content: String) {
            self.lineNumber = lineNumber
            self.shortHash = shortHash
            self.author = author
            self.dateString = dateString
            self.content = content
        }
    }

    public enum GitConflictStrategy: String, Sendable {
        case ours
        case theirs
    }

    public static func listRemotes(repoRoot: URL) -> [GitRemoteInfo] {
        guard ToolLocator.gitPath != nil else { return [] }
        let res = runGit(arguments: ["remote", "-v"], currentDirectory: repoRoot)
        guard res.succeeded else { return [] }
        var fetchMap: [String: String] = [:]
        var pushMap: [String: String] = [:]
        var order: [String] = []
        for raw in res.stdout.components(separatedBy: .newlines) {
            let line = raw.trimmingCharacters(in: .whitespaces)
            guard !line.isEmpty else { continue }
            let tabParts = line.components(separatedBy: "\t")
            guard tabParts.count >= 2 else { continue }
            let name = tabParts[0].trimmingCharacters(in: .whitespaces)
            let rest = tabParts[1].trimmingCharacters(in: .whitespaces)
            if !order.contains(name) { order.append(name) }
            if rest.hasSuffix("(fetch)") {
                fetchMap[name] = rest.replacingOccurrences(of: "(fetch)", with: "").trimmingCharacters(in: .whitespaces)
            } else if rest.hasSuffix("(push)") {
                pushMap[name] = rest.replacingOccurrences(of: "(push)", with: "").trimmingCharacters(in: .whitespaces)
            }
        }
        return order.map { name in
            let f = fetchMap[name] ?? pushMap[name] ?? ""
            let p = pushMap[name] ?? f
            return GitRemoteInfo(name: name, fetchURL: f, pushURL: p)
        }
    }

    public static func addRemote(repoRoot: URL, name: String, url: String) -> CommandResult {
        guard ToolLocator.gitPath != nil else {
            return CommandResult(exitCode: -1, stdout: "", stderr: L("未找到 git", "git not found"), timedOut: false)
        }
        guard let n = validateRefName(name), let u = validateCloneURL(url) else {
            return CommandResult(exitCode: -1, stdout: "", stderr: L("远端名称或地址无效", "Invalid remote name or URL"), timedOut: false)
        }
        let res = runGit(arguments: ["remote", "add", "--", n, u], currentDirectory: repoRoot)
        GitCommandLogger.shared.record(command: "git remote add -- \(n) \(u)", result: res)
        return res
    }

    public static func setRemoteURL(repoRoot: URL, name: String, url: String) -> CommandResult {
        guard ToolLocator.gitPath != nil else {
            return CommandResult(exitCode: -1, stdout: "", stderr: L("未找到 git", "git not found"), timedOut: false)
        }
        guard let n = validateRefName(name), let u = validateCloneURL(url) else {
            return CommandResult(exitCode: -1, stdout: "", stderr: L("远端名称或地址无效", "Invalid remote name or URL"), timedOut: false)
        }
        let res = runGit(arguments: ["remote", "set-url", "--", n, u], currentDirectory: repoRoot)
        GitCommandLogger.shared.record(command: "git remote set-url -- \(n) \(u)", result: res)
        return res
    }

    public static func removeRemote(repoRoot: URL, name: String) -> CommandResult {
        guard ToolLocator.gitPath != nil else {
            return CommandResult(exitCode: -1, stdout: "", stderr: L("未找到 git", "git not found"), timedOut: false)
        }
        guard let n = validateRefName(name) else {
            return CommandResult(exitCode: -1, stdout: "", stderr: L("远端名称无效", "Invalid remote name"), timedOut: false)
        }
        let res = runGit(arguments: ["remote", "remove", "--", n], currentDirectory: repoRoot)
        GitCommandLogger.shared.record(command: "git remote remove -- \(n)", result: res)
        return res
    }

    /// 高级推送：支持指定远端、异名分支映射（例如 public:main）、-u 追踪、--force-with-lease 与推送全部标签
    public static func pushRefspec(
        repoRoot: URL,
        remote: String = "origin",
        localBranch: String,
        remoteBranch: String? = nil,
        setUpstream: Bool = false,
        forceWithLease: Bool = false,
        pushTags: Bool = false
    ) -> CommandResult {
        guard ToolLocator.gitPath != nil else {
            return CommandResult(exitCode: -1, stdout: "", stderr: L("未找到 git", "git not found"), timedOut: false)
        }
        guard let r = validateRefName(remote), let lb = validateRefName(localBranch) else {
            return CommandResult(exitCode: -1, stdout: "", stderr: L("远端名称或本地分支无效", "Invalid remote or local branch name"), timedOut: false)
        }
        let rb: String
        if let rawRb = remoteBranch?.trimmingCharacters(in: .whitespacesAndNewlines), !rawRb.isEmpty {
            guard let safeRb = validateRefName(rawRb) else {
                return CommandResult(exitCode: -1, stdout: "", stderr: L("目标远端分支名无效", "Invalid remote branch name"), timedOut: false)
            }
            rb = safeRb
        } else {
            rb = lb
        }
        var args = ["push"]
        if setUpstream { args.append("-u") }
        if forceWithLease { args.append("--force-with-lease") }
        if pushTags { args.append("--tags") }
        args.append("--")
        args.append(r)
        args.append("refs/heads/\(lb):refs/heads/\(rb)")
        let res = runGit(arguments: args, currentDirectory: repoRoot, timeoutSeconds: 45.0)
        GitCommandLogger.shared.record(command: "git " + args.joined(separator: " "), result: res)
        return res
    }

    public static func pull(repoRoot: URL, rebase: Bool) -> CommandResult {
        let args = rebase ? ["pull", "--rebase"] : ["pull"]
        let res = runGit(arguments: args, currentDirectory: repoRoot, timeoutSeconds: 45.0)
        GitCommandLogger.shared.record(command: "git " + args.joined(separator: " "), result: res)
        return res
    }

    public static func fetch(repoRoot: URL, prune: Bool) -> CommandResult {
        let args = prune ? ["fetch", "--all", "--prune"] : ["fetch", "--all"]
        let res = runGit(arguments: args, currentDirectory: repoRoot, timeoutSeconds: 45.0)
        GitCommandLogger.shared.record(command: "git " + args.joined(separator: " "), result: res)
        return res
    }

    /// 创建无父历史孤儿分支（git checkout --orphan），可选立即创建初始提交
    public static func createOrphanBranch(repoRoot: URL, name: String, initialCommitMessage: String? = nil) -> CommandResult {
        guard let safeName = validateRefName(name) else {
            return CommandResult(exitCode: -1, stdout: "", stderr: L("非法分支名称：\(name)", "Invalid branch name: \(name)"), timedOut: false)
        }
        let res = runGit(arguments: ["checkout", "--orphan", safeName, "--"], currentDirectory: repoRoot)
        GitCommandLogger.shared.record(command: "git checkout --orphan \(safeName) --", result: res)
        guard res.succeeded else { return res }

        if let msg = initialCommitMessage?.trimmingCharacters(in: .whitespacesAndNewlines), !msg.isEmpty {
            let commitRes = runGit(arguments: ["commit", "-m", msg], currentDirectory: repoRoot)
            GitCommandLogger.shared.record(command: "git commit -m \"\(msg)\"", result: commitRes)
            return commitRes
        }
        return res
    }

    /// 一键安全发布干净快照到公开分支（纯底层 tree + commit-tree + update-ref 原子构建，零工作区改动、不执行 checkout/rm/clean，支持 detached HEAD）
    public static func publishCleanSnapshot(
        repoRoot: URL,
        sourceBranch: String,
        targetBranch: String,
        commitMessage: String,
        remote: String? = nil,
        remoteBranch: String? = nil
    ) -> CommandResult {
        guard ToolLocator.gitPath != nil else {
            return CommandResult(exitCode: -1, stdout: "", stderr: L("未找到 git", "git not found"), timedOut: false)
        }
        guard let src = validateRefName(sourceBranch), let dst = validateRefName(targetBranch), src != dst else {
            return CommandResult(exitCode: -1, stdout: "", stderr: L("非法源分支或目标公开分支名称（不能以 - 开头、不能为空且不能同名）", "Invalid source or target branch name"), timedOut: false)
        }
        if let r = remote?.trimmingCharacters(in: .whitespacesAndNewlines), !r.isEmpty, validateRefName(r) == nil {
            return CommandResult(exitCode: -1, stdout: "", stderr: L("非法远程仓库名称：\(r)", "Invalid remote name: \(r)"), timedOut: false)
        }
        if let rb = remoteBranch?.trimmingCharacters(in: .whitespacesAndNewlines), !rb.isEmpty, validateRefName(rb) == nil {
            return CommandResult(exitCode: -1, stdout: "", stderr: L("非法远程分支名称：\(rb)", "Invalid remote branch name: \(rb)"), timedOut: false)
        }
        let msg = commitMessage.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !msg.isEmpty else {
            return CommandResult(exitCode: -1, stdout: "", stderr: L("发布提交说明不能为空", "Release commit message cannot be empty"), timedOut: false)
        }

        // 1. 强校验工作区干净（fail-closed：status 失败直接中止，绝不继续）
        let statusRes = runGit(arguments: ["status", "--porcelain"], currentDirectory: repoRoot)
        guard statusRes.succeeded else {
            return CommandResult(exitCode: statusRes.exitCode == 0 ? -1 : statusRes.exitCode, stdout: "", stderr: statusRes.stderr.isEmpty ? L("无法校验工作区状态，已中止发布", "Failed to verify working tree status; publish aborted") : statusRes.stderr, timedOut: statusRes.timedOut)
        }
        if !statusRes.stdout.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return CommandResult(exitCode: -1, stdout: "", stderr: L("当前工作区有未提交改动，请先提交或暂存（Stash）后再发布公开快照", "Working tree has uncommitted changes; please commit or stash before publishing snapshot"), timedOut: false)
        }

        // 2. 解析源分支的根树对象（完全不切换工作区、不删除任何文件）
        let srcTreeRes = runGit(arguments: ["rev-parse", "--verify", "refs/heads/\(src)^{tree}"], currentDirectory: repoRoot)
        guard srcTreeRes.succeeded else {
            return CommandResult(exitCode: -1, stdout: "", stderr: L("找不到源分支「\(src)」的提交树", "Source branch '\(src)' tree not found"), timedOut: false)
        }
        let srcTreeSHA = srcTreeRes.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !srcTreeSHA.isEmpty else {
            return CommandResult(exitCode: -1, stdout: "", stderr: L("源分支树对象为空", "Source branch tree SHA is empty"), timedOut: false)
        }

        // 3. 检测目标公开分支是否已存在；若存在且树完全一致则跳过提交
        let dstHeadRes = runGit(arguments: ["rev-parse", "--verify", "refs/heads/\(dst)"], currentDirectory: repoRoot)
        let dstExists = dstHeadRes.succeeded
        let dstHeadSHA = dstHeadRes.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
        if dstExists {
            let dstTreeRes = runGit(arguments: ["rev-parse", "--verify", "refs/heads/\(dst)^{tree}"], currentDirectory: repoRoot)
            if dstTreeRes.succeeded && dstTreeRes.stdout.trimmingCharacters(in: .whitespacesAndNewlines) == srcTreeSHA {
                return CommandResult(exitCode: 0, stdout: L("目标公开分支「\(dst)」已与「\(src)」完全一致，无需新增提交", "Target branch '\(dst)' already matches '\(src)'; no new commit needed"), stderr: "", timedOut: false)
            }
        }

        // 4. 使用 git commit-tree 在对象库中原子创建快照提交（不修改 HEAD 与工作区）
        var commitTreeArgs = ["commit-tree", srcTreeSHA]
        if dstExists && !dstHeadSHA.isEmpty {
            commitTreeArgs.append(contentsOf: ["-p", dstHeadSHA])
        }
        commitTreeArgs.append(contentsOf: ["-m", msg])
        let commitTreeRes = runGit(arguments: commitTreeArgs, currentDirectory: repoRoot)
        GitCommandLogger.shared.record(command: "git commit-tree \(srcTreeSHA.prefix(8)) -m \"\(msg)\"", result: commitTreeRes)
        guard commitTreeRes.succeeded else { return commitTreeRes }
        let newCommitSHA = commitTreeRes.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !newCommitSHA.isEmpty else {
            return CommandResult(exitCode: -1, stdout: "", stderr: L("创建快照提交失败", "Failed to create snapshot commit"), timedOut: false)
        }

        // 5. 原子更新目标分支指针 refs/heads/<dst>
        let updateRefRes = runGit(arguments: ["update-ref", "refs/heads/\(dst)", newCommitSHA], currentDirectory: repoRoot)
        GitCommandLogger.shared.record(command: "git update-ref refs/heads/\(dst) \(newCommitSHA.prefix(8))", result: updateRefRes)
        guard updateRefRes.succeeded else { return updateRefRes }

        // 6. 如指定了远端，则自动推送（支持异名映射如 public:main）
        if let r = remote?.trimmingCharacters(in: .whitespacesAndNewlines), !r.isEmpty {
            return pushRefspec(
                repoRoot: repoRoot,
                remote: r,
                localBranch: dst,
                remoteBranch: remoteBranch,
                setUpstream: !dstExists,
                forceWithLease: false,
                pushTags: false
            )
        }

        return CommandResult(exitCode: 0, stdout: newCommitSHA, stderr: "", timedOut: false)
    }

    public static func merge(repoRoot: URL, sourceRef: String, squash: Bool = false, noFastForward: Bool = false) -> CommandResult {
        guard ToolLocator.gitPath != nil else {
            return CommandResult(exitCode: -1, stdout: "", stderr: L("未找到 git", "git not found"), timedOut: false)
        }
        guard let safeRef = validateCommitish(sourceRef) else {
            return CommandResult(exitCode: -1, stdout: "", stderr: L("无效的合并来源引用", "Invalid merge source ref"), timedOut: false)
        }
        var args = ["merge"]
        if squash { args.append("--squash") }
        else if noFastForward { args.append("--no-ff") }
        args.append(contentsOf: ["--", safeRef])
        let res = runGit(arguments: args, currentDirectory: repoRoot, timeoutSeconds: 20.0)
        GitCommandLogger.shared.record(command: "git " + args.joined(separator: " "), result: res)
        return res
    }

    public static func renameBranch(repoRoot: URL, oldName: String, newName: String) -> CommandResult {
        guard ToolLocator.gitPath != nil else {
            return CommandResult(exitCode: -1, stdout: "", stderr: L("未找到 git", "git not found"), timedOut: false)
        }
        guard let oldSafe = validateRefName(oldName), let n = validateRefName(newName) else {
            return CommandResult(exitCode: -1, stdout: "", stderr: L("分支名称无效", "Invalid branch name"), timedOut: false)
        }
        let res = runGit(arguments: ["branch", "-m", "--", oldSafe, n], currentDirectory: repoRoot)
        GitCommandLogger.shared.record(command: "git branch -m -- \(oldSafe) \(n)", result: res)
        return res
    }

    public static func amendLastCommit(repoRoot: URL, message: String?, stageAll: Bool = false) -> CommandResult {
        guard ToolLocator.gitPath != nil else {
            return CommandResult(exitCode: -1, stdout: "", stderr: L("未找到 git", "git not found"), timedOut: false)
        }
        if stageAll {
            _ = runGit(arguments: ["add", "-A"], currentDirectory: repoRoot)
        }
        var args = ["commit", "--amend"]
        if let msg = message?.trimmingCharacters(in: .whitespacesAndNewlines), !msg.isEmpty {
            args.append(contentsOf: ["-m", msg])
        } else {
            args.append("--no-edit")
        }
        let res = runGit(arguments: args, currentDirectory: repoRoot)
        GitCommandLogger.shared.record(command: "git " + args.joined(separator: " "), result: res)
        return res
    }

    public static func stageAll(repoRoot: URL) -> CommandResult {
        guard ToolLocator.gitPath != nil else {
            return CommandResult(exitCode: -1, stdout: "", stderr: L("未找到 git", "git not found"), timedOut: false)
        }
        let res = runGit(arguments: ["add", "-A"], currentDirectory: repoRoot)
        GitCommandLogger.shared.record(command: "git add -A", result: res)
        return res
    }

    public static func unstageAll(repoRoot: URL) -> CommandResult {
        guard ToolLocator.gitPath != nil else {
            return CommandResult(exitCode: -1, stdout: "", stderr: L("未找到 git", "git not found"), timedOut: false)
        }
        let hasHead = runGit(arguments: ["rev-parse", "--verify", "HEAD"], currentDirectory: repoRoot).succeeded
        let args = hasHead ? ["reset", "HEAD"] : ["rm", "--cached", "-r", "--ignore-unmatch", "."]
        let res = runGit(arguments: args, currentDirectory: repoRoot)
        GitCommandLogger.shared.record(command: "git " + args.joined(separator: " "), result: res)
        return res
    }

    public static func discardFileChanges(repoRoot: URL, relativePath: String, isUntracked: Bool) -> CommandResult {
        discardChanges(repoRoot: repoRoot, relativePath: relativePath, untracked: isUntracked)
    }

    /// Hunk 级局部暂存/取消暂存（通过临时补丁文件执行 git apply --cached [--reverse]）
    public static func stageHunk(repoRoot: URL, patchText: String, reverse: Bool = false) -> CommandResult {
        guard ToolLocator.gitPath != nil else {
            return CommandResult(exitCode: -1, stdout: "", stderr: L("未找到 git", "git not found"), timedOut: false)
        }
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("prism_hunk_\(UUID().uuidString).patch")
        defer { try? FileManager.default.removeItem(at: tmp) }
        do {
            try patchText.write(to: tmp, atomically: true, encoding: .utf8)
        } catch {
            return CommandResult(exitCode: -1, stdout: "", stderr: error.localizedDescription, timedOut: false)
        }
        var args = ["apply", "--cached", "--unidiff-zero"]
        if reverse { args.append("--reverse") }
        args.append(tmp.path)
        let res = runGit(arguments: args, currentDirectory: repoRoot)
        GitCommandLogger.shared.record(command: "git apply --cached \(reverse ? "--reverse " : "")<hunk>", result: res)
        return res
    }

    public static func deleteTag(repoRoot: URL, name: String) -> CommandResult {
        guard ToolLocator.gitPath != nil else {
            return CommandResult(exitCode: -1, stdout: "", stderr: L("未找到 git", "git not found"), timedOut: false)
        }
        guard let safeName = validateRefName(name) else {
            return CommandResult(exitCode: -1, stdout: "", stderr: L("标签名称无效", "Invalid tag name"), timedOut: false)
        }
        let res = runGit(arguments: ["tag", "-d", "--", safeName], currentDirectory: repoRoot)
        GitCommandLogger.shared.record(command: "git tag -d -- \(safeName)", result: res)
        return res
    }

    public static func pushTag(repoRoot: URL, remote: String = "origin", name: String) -> CommandResult {
        guard ToolLocator.gitPath != nil else {
            return CommandResult(exitCode: -1, stdout: "", stderr: L("未找到 git", "git not found"), timedOut: false)
        }
        guard let safeRemote = validateRefName(remote), let safeName = validateRefName(name) else {
            return CommandResult(exitCode: -1, stdout: "", stderr: L("远端或标签名称无效", "Invalid remote or tag name"), timedOut: false)
        }
        let res = runGit(arguments: ["push", "--", safeRemote, "refs/tags/\(safeName)"], currentDirectory: repoRoot, timeoutSeconds: 30.0)
        GitCommandLogger.shared.record(command: "git push -- \(safeRemote) refs/tags/\(safeName)", result: res)
        return res
    }

    public static func reflog(repoRoot: URL, limit: Int = 80) -> [GitReflogEntry] {
        guard ToolLocator.gitPath != nil else { return [] }
        let res = runGit(arguments: ["reflog", "-n", "\(max(1, limit))", "--pretty=format:%H%x1f%h%x1f%gd%x1f%gs%x1f%cr"],
            currentDirectory: repoRoot
        )
        guard res.succeeded else { return [] }
        return res.stdout.components(separatedBy: .newlines).compactMap { line in
            guard !line.isEmpty else { return nil }
            let p = line.components(separatedBy: "\u{1f}")
            guard p.count >= 5 else { return nil }
            return GitReflogEntry(fullHash: p[0], shortHash: p[1], selector: p[2], action: p[3], relativeDate: p[4])
        }
    }

    public static func listSubmodules(repoRoot: URL) -> [GitSubmoduleInfo] {
        guard ToolLocator.gitPath != nil else { return [] }
        let res = runGit(arguments: ["-c", "core.quotepath=false", "submodule", "status"], currentDirectory: repoRoot)
        guard res.succeeded else { return [] }
        return res.stdout.components(separatedBy: .newlines).compactMap { raw in
            guard raw.count > 2 else { return nil }
            let sym = String(raw.prefix(1)).trimmingCharacters(in: .whitespaces)
            let rest = String(raw.dropFirst()).trimmingCharacters(in: .whitespaces)
            let parts = rest.split(separator: " ", maxSplits: 2).map(String.init)
            guard parts.count >= 2 else { return nil }
            return GitSubmoduleInfo(
                path: parts[1],
                commitHash: String(parts[0].prefix(8)),
                statusSymbol: sym.isEmpty ? "✓" : sym,
                description: parts.count > 2 ? parts[2] : ""
            )
        }
    }

    public static func updateSubmodules(repoRoot: URL, initRecursive: Bool = true) -> CommandResult {
        guard ToolLocator.gitPath != nil else {
            return CommandResult(exitCode: -1, stdout: "", stderr: L("未找到 git", "git not found"), timedOut: false)
        }
        let args = initRecursive ? ["submodule", "update", "--init", "--recursive"] : ["submodule", "update"]
        let res = runGit(arguments: args, currentDirectory: repoRoot, timeoutSeconds: 60.0)
        GitCommandLogger.shared.record(command: "git " + args.joined(separator: " "), result: res)
        return res
    }

    public static func listWorktrees(repoRoot: URL) -> [GitWorktreeInfo] {
        guard ToolLocator.gitPath != nil else { return [] }
        let res = runGit(arguments: ["-c", "core.quotepath=false", "worktree", "list", "--porcelain"], currentDirectory: repoRoot)
        guard res.succeeded else { return [] }
        var result: [GitWorktreeInfo] = []
        var curPath = ""
        var curHead = ""
        var curBranch = "(detached)"
        func flush() {
            guard !curPath.isEmpty else { return }
            result.append(GitWorktreeInfo(path: curPath, branch: curBranch, headHash: String(curHead.prefix(8)), isMain: result.isEmpty))
            curPath = ""; curHead = ""; curBranch = "(detached)"
        }
        for line in res.stdout.components(separatedBy: .newlines) {
            if line.isEmpty { flush(); continue }
            if line.hasPrefix("worktree ") {
                curPath = String(line.dropFirst("worktree ".count))
            } else if line.hasPrefix("HEAD ") {
                curHead = String(line.dropFirst("HEAD ".count))
            } else if line.hasPrefix("branch ") {
                curBranch = String(line.dropFirst("branch ".count)).replacingOccurrences(of: "refs/heads/", with: "")
            }
        }
        flush()
        return result
    }

    public static func addWorktree(repoRoot: URL, path: String, branch: String, createNewBranch: Bool = false) -> CommandResult {
        guard ToolLocator.gitPath != nil else {
            return CommandResult(exitCode: -1, stdout: "", stderr: L("未找到 git", "git not found"), timedOut: false)
        }
        let cleanPath = path.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanPath.isEmpty, !cleanPath.hasPrefix("-"), let safeBranch = validateRefName(branch) else {
            return CommandResult(exitCode: -1, stdout: "", stderr: L("Worktree 路径或分支名称无效", "Invalid worktree path or branch name"), timedOut: false)
        }
        let args = createNewBranch ? ["worktree", "add", "-b", safeBranch, "--", cleanPath] : ["worktree", "add", "--", cleanPath, safeBranch]
        let res = runGit(arguments: args, currentDirectory: repoRoot, timeoutSeconds: 30.0)
        GitCommandLogger.shared.record(command: "git " + args.joined(separator: " "), result: res)
        return res
    }

    public static func removeWorktree(repoRoot: URL, path: String, force: Bool = false) -> CommandResult {
        guard ToolLocator.gitPath != nil else {
            return CommandResult(exitCode: -1, stdout: "", stderr: L("未找到 git", "git not found"), timedOut: false)
        }
        let cleanPath = path.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanPath.isEmpty, !cleanPath.hasPrefix("-") else {
            return CommandResult(exitCode: -1, stdout: "", stderr: L("Worktree 路径无效", "Invalid worktree path"), timedOut: false)
        }
        let args = force ? ["worktree", "remove", "--force", "--", cleanPath] : ["worktree", "remove", "--", cleanPath]
        let res = runGit(arguments: args, currentDirectory: repoRoot, timeoutSeconds: 20.0)
        GitCommandLogger.shared.record(command: "git " + args.joined(separator: " "), result: res)
        return res
    }

    public static func cloneRepository(url: String, destination: URL, recursive: Bool = false) -> CommandResult {
        guard ToolLocator.gitPath != nil else {
            return CommandResult(exitCode: -1, stdout: "", stderr: L("未找到 git", "git not found"), timedOut: false)
        }
        guard let u = validateCloneURL(url) else {
            return CommandResult(exitCode: -1, stdout: "", stderr: L("仓库地址无效或存在安全风险（禁止前导 - 及 ext::/fd:: 协议）", "Invalid or unsafe repository URL"), timedOut: false)
        }
        var args = ["clone"]
        if recursive { args.append("--recursive") }
        args.append(contentsOf: ["--", u, destination.path])
        let res = runGit(arguments: args, currentDirectory: destination.deletingLastPathComponent(), timeoutSeconds: 120.0)
        GitCommandLogger.shared.record(command: "git " + args.joined(separator: " "), result: res)
        return res
    }

    public static func inProgressOperation(repoRoot: URL) -> String? {
        guard let gitDir = resolvedGitDir(for: repoRoot) else { return nil }
        let fm = FileManager.default
        if fm.fileExists(atPath: gitDir.appendingPathComponent("rebase-merge").path)
            || fm.fileExists(atPath: gitDir.appendingPathComponent("rebase-apply").path) {
            return "REBASE"
        }
        if fm.fileExists(atPath: gitDir.appendingPathComponent("MERGE_HEAD").path) {
            return "MERGE"
        }
        if fm.fileExists(atPath: gitDir.appendingPathComponent("CHERRY_PICK_HEAD").path) {
            return "CHERRY-PICK"
        }
        if fm.fileExists(atPath: gitDir.appendingPathComponent("REVERT_HEAD").path) {
            return "REVERT"
        }
        return nil
    }

    public static func abortInProgressOperation(repoRoot: URL) -> CommandResult {
        guard ToolLocator.gitPath != nil else {
            return CommandResult(exitCode: -1, stdout: "", stderr: L("未找到 git", "git not found"), timedOut: false)
        }
        guard let op = inProgressOperation(repoRoot: repoRoot) else {
            return CommandResult(exitCode: 0, stdout: L("当前没有进行中的合并或变基操作", "No merge or rebase in progress"), stderr: "", timedOut: false)
        }
        let sub: String
        switch op {
        case "REBASE": sub = "rebase"
        case "MERGE": sub = "merge"
        case "CHERRY-PICK": sub = "cherry-pick"
        case "REVERT": sub = "revert"
        default: sub = "merge"
        }
        let res = runGit(arguments: [sub, "--abort"], currentDirectory: repoRoot)
        GitCommandLogger.shared.record(command: "git \(sub) --abort", result: res)
        return res
    }

    public static func continueInProgressOperation(repoRoot: URL) -> CommandResult {
        guard ToolLocator.gitPath != nil else {
            return CommandResult(exitCode: -1, stdout: "", stderr: L("未找到 git", "git not found"), timedOut: false)
        }
        guard let op = inProgressOperation(repoRoot: repoRoot) else {
            return CommandResult(exitCode: 0, stdout: L("当前没有进行中的合并或变基操作", "No merge or rebase in progress"), stderr: "", timedOut: false)
        }
        let sub: String
        switch op {
        case "REBASE": sub = "rebase"
        case "MERGE": sub = "merge"
        case "CHERRY-PICK": sub = "cherry-pick"
        case "REVERT": sub = "revert"
        default: sub = "merge"
        }
        let res = runGit(arguments: [sub, "--continue"], currentDirectory: repoRoot)
        GitCommandLogger.shared.record(command: "git \(sub) --continue", result: res)
        return res
    }

    public static func listConflictFiles(repoRoot: URL) -> [String] {
        guard ToolLocator.gitPath != nil else { return [] }
        let res = runGit(arguments: ["-c", "core.quotepath=false", "diff", "--name-only", "--diff-filter=U"], currentDirectory: repoRoot)
        guard res.succeeded else { return [] }
        return res.stdout.components(separatedBy: .newlines).map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
    }

    public static func resolveConflict(repoRoot: URL, relativePath: String, strategy: GitConflictStrategy) -> CommandResult {
        guard ToolLocator.gitPath != nil else {
            return CommandResult(exitCode: -1, stdout: "", stderr: L("未找到 git", "git not found"), timedOut: false)
        }
        let flag = strategy == .ours ? "--ours" : "--theirs"
        let co = runGit(arguments: ["checkout", flag, "--", relativePath], currentDirectory: repoRoot)
        GitCommandLogger.shared.record(command: "git checkout \(flag) -- \(relativePath)", result: co)
        guard co.succeeded else { return co }
        let add = runGit(arguments: ["add", "--", relativePath], currentDirectory: repoRoot)
        GitCommandLogger.shared.record(command: "git add -- \(relativePath)", result: add)
        return add
    }

    public static func fileBlame(repoRoot: URL, relativePath: String, maxLines: Int = 500) -> [GitBlameLine] {
        guard ToolLocator.gitPath != nil else { return [] }
        let res = runGit(arguments: ["blame", "--line-porcelain", "--", relativePath],
            currentDirectory: repoRoot,
            timeoutSeconds: 15.0
        )
        guard res.succeeded else { return [] }
        var lines: [GitBlameLine] = []
        var curHash = ""
        var curAuthor = ""
        var curDate = ""
        var lineNo = 0
        for raw in res.stdout.components(separatedBy: .newlines) {
            if raw.hasPrefix("\t") {
                lineNo += 1
                let content = String(raw.dropFirst())
                lines.append(GitBlameLine(lineNumber: lineNo, shortHash: curHash, author: curAuthor, dateString: curDate, content: content))
                if lines.count >= maxLines { break }
            } else if raw.hasPrefix("author ") {
                curAuthor = String(raw.dropFirst("author ".count))
            } else if raw.hasPrefix("author-time ") {
                if let ts = TimeInterval(raw.dropFirst("author-time ".count)) {
                    var t = time_t(ts)
                    var tmVal = tm()
                    localtime_r(&t, &tmVal)
                    curDate = String(
                        format: "%04d-%02d-%02d",
                        Int(tmVal.tm_year) + 1900,
                        Int(tmVal.tm_mon) + 1,
                        Int(tmVal.tm_mday)
                    )
                }
            } else if raw.count >= 40 {
                let firstToken = raw.split(separator: " ").first.map(String.init) ?? ""
                if firstToken.count == 40 && firstToken.allSatisfy({ $0.isHexDigit }) {
                    curHash = String(firstToken.prefix(7))
                }
            }
        }
        return lines
    }
}
