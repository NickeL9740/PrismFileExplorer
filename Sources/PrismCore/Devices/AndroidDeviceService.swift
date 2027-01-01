import Foundation

public enum AndroidTransportMode: String, CaseIterable, Sendable {
    case adb = "ADB 高速调试模式"
    case mtp = "MTP 媒体传输模式"

    public var localizedName: String {
        switch self {
        case .adb: return L("ADB 高速调试模式", "ADB High-Speed Debug Mode")
        case .mtp: return L("MTP 媒体传输模式", "MTP Media Transfer Mode")
        }
    }
}

public struct AndroidDeviceInfo: Identifiable, Sendable {
    public let id: String // serial (ADB) or "mtp-0" (MTP)
    public let name: String
    public let mode: AndroidTransportMode
    public let status: String
}

public struct AndroidRemoteEntry: Identifiable, Sendable {
    public let id: String        // full path (ADB) or MTP numeric file ID
    public let name: String
    public let fullPath: String
    public let isDirectory: Bool
    public let size: Int64
    public let modificationDate: Date?

    public var formattedSize: String {
        isDirectory ? "--" : ByteCountFormatter.string(fromByteCount: size, countStyle: .file)
    }
}

/// Android 外部设备文件传输服务（ADB + MTP 双模式，100% 按需冷启动，主程序平时 0 驻留开销）
public enum AndroidDeviceService {
    public struct ToolAvailability: Sendable {
        public let adbPath: String?
        public let mtpDetectPath: String?
        public let mtpFilesPath: String?
        public let mtpGetFilePath: String?
        public let mtpSendFilePath: String?

        public var hasADB: Bool { adbPath != nil }
        public var hasMTP: Bool { mtpDetectPath != nil && mtpFilesPath != nil && mtpGetFilePath != nil }
    }

    public static func checkTools() -> ToolAvailability {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        let extraDirs = [
            "/opt/homebrew/bin",
            "/usr/local/bin",
            "\(home)/Library/Android/sdk/platform-tools",
            "/usr/bin"
        ]
        func find(_ name: String) -> String? {
            for d in extraDirs {
                let p = "\(d)/\(name)"
                if FileManager.default.isExecutableFile(atPath: p) { return p }
            }
            return nil
        }
        return ToolAvailability(
            adbPath: find("adb"),
            mtpDetectPath: find("mtp-detect"),
            mtpFilesPath: find("mtp-files"),
            mtpGetFilePath: find("mtp-getfile"),
            mtpSendFilePath: find("mtp-sendfile")
        )
    }

    // MARK: - ADB Mode
    public static func listADBDevices() -> [AndroidDeviceInfo] {
        guard let adb = checkTools().adbPath else { return [] }
        let res = ToolLocator.run(executable: adb, arguments: ["devices", "-l"], timeoutSeconds: 8.0)
        guard res.succeeded else { return [] }
        var devices: [AndroidDeviceInfo] = []
        for line in res.stdout.split(separator: "\n") {
            let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty, !trimmed.hasPrefix("List of devices"), !trimmed.hasPrefix("*") else { continue }
            let tokens = trimmed.split(whereSeparator: \.isWhitespace).map(String.init)
            guard tokens.count >= 2 else { continue }
            let serial = tokens[0]
            let state = tokens[1]
            let modelToken = tokens.first(where: { $0.hasPrefix("model:") })
            let model = modelToken.map { String($0.dropFirst("model:".count)).replacingOccurrences(of: "_", with: " ") } ?? serial
            let statusCN: String
            switch state {
            case "device": statusCN = L("已连接", "Connected")
            case "unauthorized": statusCN = L("待手机授权 USB 调试", "Authorize USB Debugging on Device")
            case "offline": statusCN = L("离线", "Offline")
            default: statusCN = state
            }
            devices.append(AndroidDeviceInfo(id: serial, name: model, mode: .adb, status: statusCN))
        }
        return devices
    }

    /// POSIX 单引号安全转义（彻底阻断 `$()`、反引号、双引号与分号注入）
    public static func shellSingleQuote(_ raw: String) -> String {
        return "'" + raw.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    /// 严格校验来自不可信 USB 设备的原始文件名（严禁先做 lastPathComponent，阻断穿越、隐藏点文件、前导短横与控制/BIDI 字符）
    public static func isSafeRemoteFilename(_ rawName: String) -> Bool {
        guard !rawName.isEmpty, rawName != ".", rawName != ".." else { return false }
        guard !rawName.hasPrefix("-"), !rawName.hasPrefix(".") else { return false }
        guard !rawName.contains("/"), !rawName.contains("\\"), !rawName.contains("\0") else { return false }
        for scalar in rawName.unicodeScalars {
            if scalar.value < 0x20 || scalar.value == 0x7F { return false }
            if (0x202A...0x202E).contains(scalar.value) || (0x2066...0x2069).contains(scalar.value) { return false }
        }
        return true
    }

    /// 校验 ADB 设备序列号（禁前导 `-`、空白与控制字符）
    public static func isValidADBSerial(_ serial: String) -> Bool {
        guard !serial.isEmpty, !serial.hasPrefix("-") else { return false }
        return serial.unicodeScalars.allSatisfy { $0.value > 0x20 && $0.value < 0x7F }
    }

    /// 校验目标路径位于 baseDir 内部且不含软链父目录
    private static func safeDestinationURL(baseDir: URL, candidate: URL) -> URL? {
        let stdBase = baseDir.resolvingSymlinksInPath().standardizedFileURL
        let basePrefix = stdBase.path.hasSuffix("/") ? stdBase.path : stdBase.path + "/"
        let stdCand = candidate.standardizedFileURL
        guard stdCand.path.hasPrefix(basePrefix) else { return nil }
        // 逐级检查已有父目录不得为符号链接
        let rel = String(stdCand.path.dropFirst(basePrefix.count))
        var cur = stdBase
        for seg in rel.split(separator: "/") {
            cur.appendPathComponent(String(seg))
            var st = stat()
            if lstat(cur.path, &st) == 0 && (st.st_mode & S_IFMT) == S_IFLNK {
                return nil
            }
        }
        return FolderMergeEngine.uniqueDestinationURL(for: stdCand)
    }

    public static func listADBDirectory(serial: String, path: String) -> [AndroidRemoteEntry] {
        guard isValidADBSerial(serial), let adb = checkTools().adbPath else { return [] }
        let cleanPath = path.isEmpty ? "/sdcard" : path
        let quoted = shellSingleQuote(cleanPath)
        // 使用 toybox/busybox 通用的 ls -la --，阻断以 - 开头的远程目录名被解析为参数
        let res = ToolLocator.run(
            executable: adb,
            arguments: ["-s", serial, "shell", "ls -la -- \(quoted)"],
            timeoutSeconds: 10.0
        )
        guard res.succeeded else { return [] }
        let df = DateFormatter()
        df.dateFormat = "yyyy-MM-dd HH:mm"

        var entries: [AndroidRemoteEntry] = []
        var symlinkIndices: [Int] = []
        for line in res.stdout.split(separator: "\n") {
            let raw = String(line).trimmingCharacters(in: .whitespacesAndNewlines)
            guard !raw.isEmpty, !raw.hasPrefix("total ") else { continue }
            let cols = raw.split(maxSplits: 7, omittingEmptySubsequences: true, whereSeparator: \.isWhitespace).map(String.init)
            guard cols.count >= 8 else { continue }
            let perms = cols[0]
            let isSymlink = perms.hasPrefix("l")
            let isDir = perms.hasPrefix("d")
            let sizeVal = Int64(cols[4]) ?? 0
            let dateStr = "\(cols[5]) \(cols[6])"
            let mdate = df.date(from: dateStr)
            var name = cols[7]
            if isSymlink, let arrowRange = name.range(of: " -> ") {
                name = String(name[..<arrowRange.lowerBound])
            }
            if name == "." || name == ".." { continue }
            let full = cleanPath.hasSuffix("/") ? "\(cleanPath)\(name)" : "\(cleanPath)/\(name)"
            if isSymlink { symlinkIndices.append(entries.count) }
            entries.append(AndroidRemoteEntry(
                id: full,
                name: name,
                fullPath: full,
                isDirectory: isDir,
                size: sizeVal,
                modificationDate: mdate
            ))
        }

        // 区分指向目录 vs 文件的符号链接（单次批量探测，零常规目录开销）
        if !symlinkIndices.isEmpty {
            let checks = symlinkIndices.map { idx -> String in
                let p = shellSingleQuote(entries[idx].fullPath)
                return "[ -d \(p) ] && echo \(idx)"
            }.joined(separator: "; ") + "; true"
            let probe = ToolLocator.run(
                executable: adb,
                arguments: ["-s", serial, "shell", checks],
                timeoutSeconds: 6.0
            )
            if probe.succeeded {
                let dirIndexes = Set(probe.stdout.split(whereSeparator: \.isNewline).compactMap { Int($0.trimmingCharacters(in: .whitespaces)) })
                for idx in dirIndexes where idx >= 0 && idx < entries.count {
                    let old = entries[idx]
                    entries[idx] = AndroidRemoteEntry(
                        id: old.id,
                        name: old.name,
                        fullPath: old.fullPath,
                        isDirectory: true,
                        size: old.size,
                        modificationDate: old.modificationDate
                    )
                }
            }
        }

        entries.sort { a, b in
            if a.isDirectory != b.isDirectory { return a.isDirectory }
            return a.name.localizedStandardCompare(b.name) == .orderedAscending
        }
        return entries
    }

    public static func pullADBEntry(
        serial: String,
        entry: AndroidRemoteEntry,
        toBaseDirectory baseDir: URL,
        template: ExportFilenameTemplate?,
        sequenceIndex: Int = 1,
        deviceName: String = "Android"
    ) -> (ok: Bool, message: String) {
        guard isValidADBSerial(serial) else {
            return (false, L("非法 ADB 设备序列号", "Invalid ADB device serial"))
        }
        guard let adb = checkTools().adbPath else {
            return (false, L("未找到 adb 工具", "adb tool not found"))
        }
        guard isSafeRemoteFilename(entry.name), !entry.fullPath.isEmpty, !entry.fullPath.hasPrefix("-"), !entry.fullPath.contains("\0") else {
            return (false, L("非法远程文件名：\(entry.name)", "Invalid remote filename: \(entry.name)"))
        }
        let rawDest: URL
        if !entry.isDirectory, let template {
            rawDest = template.resolveDestinationURL(
                baseDirectory: baseDir,
                originalFilename: entry.name,
                date: entry.modificationDate,
                sequenceIndex: sequenceIndex,
                deviceName: deviceName
            )
        } else {
            rawDest = baseDir.appendingPathComponent(entry.name)
        }
        guard let destURL = safeDestinationURL(baseDir: baseDir, candidate: rawDest) else {
            return (false, L("目标路径不安全或包含符号链接：\(entry.name)", "Unsafe destination path or symlink detected: \(entry.name)"))
        }
        try? FileManager.default.createDirectory(at: destURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        let res = ToolLocator.run(
            executable: adb,
            arguments: ["-s", serial, "pull", "-a", "--", entry.fullPath, destURL.path],
            timeoutSeconds: 300.0
        )
        if res.succeeded {
            return (true, L("已导出至 \(destURL.lastPathComponent)", "Exported to \(destURL.lastPathComponent)"))
        }
        return (false, res.stderr.isEmpty ? res.stdout : res.stderr)
    }

    public static func pushADBFiles(serial: String, localURLs: [URL], remoteDirectory: String) -> (count: Int, errors: [String]) {
        guard isValidADBSerial(serial) else {
            return (0, [L("非法 ADB 设备序列号", "Invalid ADB device serial")])
        }
        guard let adb = checkTools().adbPath else {
            return (0, [L("未找到 adb 工具", "adb tool not found")])
        }
        var okCount = 0
        var errs: [String] = []
        let dest = remoteDirectory.hasSuffix("/") ? remoteDirectory : "\(remoteDirectory)/"
        for url in localURLs {
            let res = ToolLocator.run(
                executable: adb,
                arguments: ["-s", serial, "push", url.path, dest],
                timeoutSeconds: 300.0
            )
            if res.succeeded {
                okCount += 1
            } else {
                errs.append("\(url.lastPathComponent)：\(res.stderr.isEmpty ? res.stdout : res.stderr)")
            }
        }
        return (okCount, errs)
    }

    public static func makeADBDirectory(serial: String, remotePath: String) -> Bool {
        guard isValidADBSerial(serial), let adb = checkTools().adbPath else { return false }
        let quoted = shellSingleQuote(remotePath)
        return ToolLocator.run(executable: adb, arguments: ["-s", serial, "shell", "mkdir -p -- \(quoted)"], timeoutSeconds: 8.0).succeeded
    }

    // MARK: - MTP Mode (libmtp CLI, strictly on-demand)
    /// 仅在用户主动点击「释放系统 USB 占用」时临时释放 macOS PTPCamera 对 MTP 设备的独占锁
    public static func releasePTPCameraLock() {
        _ = ToolLocator.run(executable: "/usr/bin/killall", arguments: ["PTPCamera"], timeoutSeconds: 3.0)
    }

    public static func listMTPDevices() -> [AndroidDeviceInfo] {
        guard let detect = checkTools().mtpDetectPath else { return [] }
        let res = ToolLocator.run(executable: detect, arguments: [], timeoutSeconds: 12.0)
        guard res.succeeded, !res.timedOut else { return [] }
        let combined = res.stdout + "\n" + res.stderr
        var modelName = L("Android MTP 设备", "Android MTP Device")
        for line in combined.split(separator: "\n") {
            let t = line.trimmingCharacters(in: .whitespaces)
            if t.hasPrefix("Model:") {
                let m = t.dropFirst("Model:".count).trimmingCharacters(in: .whitespaces)
                if !m.isEmpty { modelName = m }
            }
        }
        if combined.contains("No raw devices found") || combined.contains("Unable to open raw device") {
            return []
        }
        return [AndroidDeviceInfo(id: "mtp-0", name: modelName, mode: .mtp, status: L("MTP 已就绪", "MTP Ready"))]
    }

    public static func listMTPFiles() -> [AndroidRemoteEntry] {
        guard let mtpFiles = checkTools().mtpFilesPath else { return [] }
        let res = ToolLocator.run(executable: mtpFiles, arguments: [], timeoutSeconds: 20.0)
        guard res.succeeded else { return [] }
        var entries: [AndroidRemoteEntry] = []
        var curID: String?
        var curName: String?
        var curSize: Int64 = 0

        func flush() {
            if let id = curID, let name = curName, !name.isEmpty {
                entries.append(AndroidRemoteEntry(
                    id: id,
                    name: name,
                    fullPath: "mtp://\(id)/\(name)",
                    isDirectory: false,
                    size: curSize,
                    modificationDate: nil
                ))
            }
            curID = nil; curName = nil; curSize = 0
        }

        for line in res.stdout.split(separator: "\n") {
            let t = line.trimmingCharacters(in: .whitespaces)
            if t.hasPrefix("File ID:") {
                flush()
                curID = t.dropFirst("File ID:".count).trimmingCharacters(in: .whitespaces)
            } else if t.hasPrefix("Filename:") {
                curName = t.dropFirst("Filename:".count).trimmingCharacters(in: .whitespaces)
            } else if t.hasPrefix("File size") {
                let digits = t.split(whereSeparator: { !$0.isNumber }).first.map(String.init) ?? "0"
                curSize = Int64(digits) ?? 0
            }
        }
        flush()
        return entries
    }

    public static func pullMTPEntry(
        entry: AndroidRemoteEntry,
        toBaseDirectory baseDir: URL,
        template: ExportFilenameTemplate?,
        sequenceIndex: Int = 1,
        deviceName: String = "Android"
    ) -> (ok: Bool, message: String) {
        guard let getfile = checkTools().mtpGetFilePath else {
            return (false, L("未找到 mtp-getfile（请先安装 libmtp）", "mtp-getfile not found (please install libmtp)"))
        }
        guard UInt32(entry.id) != nil else {
            return (false, L("非法 MTP 文件编号：\(entry.id)", "Invalid MTP file ID: \(entry.id)"))
        }
        guard isSafeRemoteFilename(entry.name) else {
            return (false, L("非法远程文件名：\(entry.name)", "Invalid remote filename: \(entry.name)"))
        }
        let rawDest: URL
        if let template {
            rawDest = template.resolveDestinationURL(
                baseDirectory: baseDir,
                originalFilename: entry.name,
                date: entry.modificationDate,
                sequenceIndex: sequenceIndex,
                deviceName: deviceName
            )
        } else {
            rawDest = baseDir.appendingPathComponent(entry.name)
        }
        guard let destURL = safeDestinationURL(baseDir: baseDir, candidate: rawDest) else {
            return (false, L("目标路径不安全或包含符号链接：\(entry.name)", "Unsafe destination path or symlink detected: \(entry.name)"))
        }
        try? FileManager.default.createDirectory(at: destURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        let res = ToolLocator.run(executable: getfile, arguments: [entry.id, destURL.path], timeoutSeconds: 180.0)
        if res.succeeded {
            return (true, L("已导出至 \(destURL.lastPathComponent)", "Exported to \(destURL.lastPathComponent)"))
        }
        return (false, res.stderr.isEmpty ? res.stdout : res.stderr)
    }

    public static func pushMTPFile(localURL: URL) -> (ok: Bool, message: String) {
        guard let sendfile = checkTools().mtpSendFilePath else {
            return (false, L("未找到 mtp-sendfile（请先安装 libmtp）", "mtp-sendfile not found (please install libmtp)"))
        }
        let targetName = localURL.lastPathComponent
        guard isSafeRemoteFilename(targetName), !localURL.path.hasPrefix("-") else {
            return (false, L("非法本地文件名：\(targetName)", "Invalid local filename: \(targetName)"))
        }
        let res = ToolLocator.run(executable: sendfile, arguments: [localURL.path, targetName], timeoutSeconds: 180.0)
        if res.succeeded {
            return (true, L("已传输 \(localURL.lastPathComponent) 到设备", "Transferred \(localURL.lastPathComponent) to device"))
        }
        return (false, res.stderr.isEmpty ? res.stdout : res.stderr)
    }
}
