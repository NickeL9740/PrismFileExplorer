import Foundation

/// Time Machine 备份卷检测与只读快照/日期枚举服务：
/// macOS 11+ 的 APFS Time Machine 备份卷在根目录用常规 `contentsOfDirectory` 往往返回空列表或 EPERM，
/// 因为备份以 APFS 快照（`com.apple.TimeMachine.YYYY-MM-DD-HHMMSS.backup`）或 `/Volumes/.timemachine` 动态挂载存在。
/// 本服务通过多策略（目录扫描 + `tmutil listbackups -d` + `diskutil apfs listSnapshots -plist` + `/Volumes/.timemachine` 匹配）
/// 尽可能列出所有备份日期；若因 TCC 权限不足被阻止，则明确返回权限诊断以便引导授予「完全磁盘访问权限」。
public struct TimeMachineVolumeService: Sendable {
    public static let snapshotUTI = "com.nickel9740.prism.timemachine-snapshot"

    public struct InspectionResult: Sendable {
        public let isTimeMachineVolume: Bool
        public let items: [FileItem]
        public let permissionDenied: Bool
        public let diagnosticMessage: String?

        public init(
            isTimeMachineVolume: Bool,
            items: [FileItem],
            permissionDenied: Bool,
            diagnosticMessage: String?
        ) {
            self.isTimeMachineVolume = isTimeMachineVolume
            self.items = items
            self.permissionDenied = permissionDenied
            self.diagnosticMessage = diagnosticMessage
        }
    }

    /// 判断 URL 是否为 `/Volumes/<Name>` 根目录
    public static func isMountedVolumeRoot(_ url: URL) -> Bool {
        let comps = url.standardizedFileURL.pathComponents
        return comps.count == 3 && comps[0] == "/" && comps[1] == "Volumes"
    }

    /// 基于卷名与卷内特征快速判断是否为 Time Machine 备份卷（零子进程开销）
    public static func isLikelyTimeMachineVolumeName(_ volumeName: String) -> Bool {
        let lower = volumeName.lowercased().replacingOccurrences(of: " ", with: "")
        return lower.contains("timemachine") || lower.contains("backupsof")
    }

    /// 从任意快照名或路径中提取 `YYYY-MM-DD-HHMMSS` 时间戳
    public static func extractTimestampToken(from raw: String) -> String? {
        guard let range = raw.range(of: #"\d{4}-\d{2}-\d{2}-\d{6}"#, options: .regularExpression) else {
            return nil
        }
        return String(raw[range])
    }

    private static let timestampParseLock = NSLock()
    private static let timestampParser: DateFormatter = {
        let df = DateFormatter()
        df.locale = Locale(identifier: "en_US_POSIX")
        df.dateFormat = "yyyy-MM-dd-HHmmss"
        return df
    }()

    /// 将 `YYYY-MM-DD-HHMMSS` 转为本地 Date
    public static func parseTimestamp(from raw: String) -> Date? {
        guard let token = extractTimestampToken(from: raw) else { return nil }
        timestampParseLock.lock()
        defer { timestampParseLock.unlock() }
        timestampParser.timeZone = TimeZone.current
        return timestampParser.date(from: token)
    }

    private static func formatLocalDateTime(_ date: Date) -> String {
        var t = time_t(date.timeIntervalSince1970)
        var tmVal = tm()
        localtime_r(&t, &tmVal)
        return String(
            format: "%04d-%02d-%02d %02d:%02d:%02d",
            Int(tmVal.tm_year) + 1900,
            Int(tmVal.tm_mon) + 1,
            Int(tmVal.tm_mday),
            Int(tmVal.tm_hour),
            Int(tmVal.tm_min),
            Int(tmVal.tm_sec)
        )
    }

    /// 将备份时间戳格式化为易读名称，如 `2026-12-24 04:38:12.backup`
    public static func formatBackupDisplayName(token: String, date: Date?) -> String {
        if let date {
            return "\(formatLocalDateTime(date)).backup"
        }
        return "\(token).backup"
    }

    /// 解析 `tmutil listbackups -d <mount>` 的标准输出
    public static func parseTmutilListBackupsOutput(
        _ stdout: String,
        mountURL: URL,
        existingDirectoryCheck: (String) -> Bool = { path in
            var isDir: ObjCBool = false
            return FileManager.default.fileExists(atPath: path, isDirectory: &isDir) && isDir.boolValue
        }
    ) -> [FileItem] {
        var seenTokens = Set<String>()
        var results: [FileItem] = []

        for rawLine in stdout.components(separatedBy: .newlines) {
            let line = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !line.isEmpty else { continue }
            guard let token = extractTimestampToken(from: line) else { continue }
            guard seenTokens.insert(token).inserted else { continue }

            let parsedDate = parseTimestamp(from: token)
            let displayName = formatBackupDisplayName(token: token, date: parsedDate)
            let isRealPath = line.hasPrefix("/") && existingDirectoryCheck(line)
            let targetURL = isRealPath
                ? URL(fileURLWithPath: line)
                : mountURL.appendingPathComponent(displayName)

            let kind = isRealPath ? L("Time Machine 备份", "Time Machine Backup") : L("Time Machine 快照 (只读)", "Time Machine Snapshot (Read-Only)")
            let item = FileItem(
                url: targetURL,
                name: displayName,
                fileExtension: "backup",
                isDirectory: true,
                isPackage: false,
                isHidden: false,
                isSymlink: false,
                size: 0,
                allocatedSize: 0,
                creationDate: parsedDate,
                modificationDate: parsedDate,
                lastAccessDate: parsedDate,
                addedDate: parsedDate,
                kindDescription: kind,
                utiIdentifier: snapshotUTI,
                posixPermissions: 0o555,
                ownerName: "root",
                groupName: "wheel",
                finderComment: line
            )
            results.append(item)
        }

        return results.sorted {
            ($0.modificationDate ?? .distantPast) > ($1.modificationDate ?? .distantPast)
        }
    }

    /// 解析 `diskutil apfs listSnapshots <mount> -plist` 的 XML plist 输出
    public static func parseDiskutilSnapshotsPlist(_ data: Data, mountURL: URL) -> [FileItem] {
        guard !data.isEmpty,
              let root = try? PropertyListSerialization.propertyList(from: data, options: [], format: nil) as? [String: Any],
              let snapshots = root["Snapshots"] as? [[String: Any]] else {
            return []
        }

        var seenTokens = Set<String>()
        var results: [FileItem] = []

        for snap in snapshots {
            let snapName = (snap["SnapshotName"] as? String) ?? ""
            guard !snapName.isEmpty else { continue }
            let lower = snapName.lowercased()
            let isTM = lower.contains("timemachine") || lower.hasSuffix(".backup")
            guard isTM, let token = extractTimestampToken(from: snapName) else { continue }
            guard seenTokens.insert(token).inserted else { continue }

            let parsedDate = parseTimestamp(from: token)
            let displayName = formatBackupDisplayName(token: token, date: parsedDate)
            let uuid = (snap["SnapshotUUID"] as? String) ?? ""
            let targetURL = mountURL.appendingPathComponent(displayName)

            let item = FileItem(
                url: targetURL,
                name: displayName,
                fileExtension: "backup",
                isDirectory: true,
                isPackage: false,
                isHidden: false,
                isSymlink: false,
                size: 0,
                allocatedSize: 0,
                creationDate: parsedDate,
                modificationDate: parsedDate,
                lastAccessDate: parsedDate,
                addedDate: parsedDate,
                kindDescription: L("Time Machine APFS 快照 (只读)", "Time Machine APFS Snapshot (Read-Only)"),
                utiIdentifier: snapshotUTI,
                posixPermissions: 0o555,
                ownerName: "root",
                groupName: "wheel",
                finderComment: uuid.isEmpty ? snapName : "\(snapName) (\(uuid))"
            )
            results.append(item)
        }

        return results.sorted {
            ($0.modificationDate ?? .distantPast) > ($1.modificationDate ?? .distantPast)
        }
    }

    /// 完整检测并枚举指定卷上的 Time Machine 备份与 APFS 快照（必须在后台线程调用）
    public static func inspectVolume(at mountURL: URL, directoryReadPermissionDenied: Bool) -> InspectionResult {
        guard isMountedVolumeRoot(mountURL) else {
            return InspectionResult(
                isTimeMachineVolume: false,
                items: [],
                permissionDenied: directoryReadPermissionDenied,
                diagnosticMessage: nil
            )
        }

        let fm = FileManager.default
        let mountPath = mountURL.standardizedFileURL.path
        var isTM = isLikelyTimeMachineVolumeName(mountURL.lastPathComponent)

        // 策略 A：检查包含隐藏文件在内的根目录项，寻找 Backups.backupdb / *.backup / TM 标记
        var directBackupItems: [FileItem] = []
        if let allEntries = try? fm.contentsOfDirectory(
            at: mountURL,
            includingPropertiesForKeys: Array(FileItem.resourceKeys),
            options: []
        ) {
            for entry in allEntries {
                let name = entry.lastPathComponent
                let lower = name.lowercased()
                if lower == "backups.backupdb"
                    || lower == ".com.apple.timemachine.donotpresent"
                    || lower == "backup_manifest.plist"
                    || lower.hasSuffix(".backup")
                    || lower.hasSuffix(".previous")
                    || lower.hasSuffix(".backupbundle") {
                    isTM = true
                }
                if lower == "backups.backupdb"
                    || lower.hasSuffix(".backup")
                    || lower.hasSuffix(".previous")
                    || lower.hasSuffix(".backupbundle") {
                    var item = FileItem.from(url: entry, includePosix: true, includeComment: false)
                    if let token = extractTimestampToken(from: name), let dt = parseTimestamp(from: token) {
                        item = FileItem(
                            url: entry,
                            name: formatBackupDisplayName(token: token, date: dt),
                            fileExtension: entry.pathExtension,
                            isDirectory: true,
                            isPackage: item.isPackage,
                            isHidden: false,
                            isSymlink: item.isSymlink,
                            size: item.size,
                            allocatedSize: item.allocatedSize,
                            creationDate: item.creationDate ?? dt,
                            modificationDate: item.modificationDate ?? dt,
                            lastAccessDate: item.lastAccessDate,
                            addedDate: item.addedDate,
                            kindDescription: L("Time Machine 备份", "Time Machine Backup"),
                            utiIdentifier: snapshotUTI,
                            posixPermissions: item.posixPermissions,
                            ownerName: item.ownerName,
                            groupName: item.groupName
                        )
                    }
                    directBackupItems.append(item)
                }
            }
        }

        if !directBackupItems.isEmpty {
            directBackupItems.sort { ($0.modificationDate ?? .distantPast) > ($1.modificationDate ?? .distantPast) }
            return InspectionResult(isTimeMachineVolume: true, items: directBackupItems, permissionDenied: false, diagnosticMessage: nil)
        }

        // 若卷名不像 Time Machine 且根目录也没有权限受限，先通过轻量 diskutil/tmutil 仅在确认需要时探测
        var toolPermDenied = false

        // 策略 B：`tmutil listbackups -d <mountPath>`
        let tmRun = runTool("/usr/bin/tmutil", arguments: ["listbackups", "-d", mountPath], timeout: 2.5)
        let tmItems = parseTmutilListBackupsOutput(tmRun.stdout, mountURL: mountURL)
        if !tmItems.isEmpty {
            return InspectionResult(
                isTimeMachineVolume: true,
                items: attachMountedBackupPathsIfAvailable(tmItems),
                permissionDenied: false,
                diagnosticMessage: nil
            )
        }
        let tmErrLower = (tmRun.stderr + "\n" + tmRun.stdout).lowercased()
        if tmErrLower.contains("operation not permitted") || tmErrLower.contains("full disk access") || tmErrLower.contains("permission denied") {
            toolPermDenied = true
        }

        // 策略 C：`diskutil apfs listSnapshots <mountPath> -plist`
        let diskRun = runTool("/usr/sbin/diskutil", arguments: ["apfs", "listSnapshots", mountPath, "-plist"], timeout: 2.5)
        if let plistData = diskRun.stdout.data(using: .utf8) {
            let snapItems = parseDiskutilSnapshotsPlist(plistData, mountURL: mountURL)
            if !snapItems.isEmpty {
                return InspectionResult(
                    isTimeMachineVolume: true,
                    items: attachMountedBackupPathsIfAvailable(snapItems),
                    permissionDenied: false,
                    diagnosticMessage: nil
                )
            }
        }

        if isTM {
            let needsFDA = directoryReadPermissionDenied || toolPermDenied
            let note = needsFDA
                ? L("此 Time Machine 备份卷受 macOS 隐私保护限制。请在「系统设置 → 隐私与安全性 → 完全磁盘访问权限」中勾选 Prism 后重新打开，即可列出备份日期。", "This Time Machine volume is protected by macOS privacy controls. Enable Prism under System Settings → Privacy & Security → Full Disk Access and reopen to list backups.")
                : L("未在此 Time Machine 卷上读取到已挂载的备份快照。macOS 的 APFS Time Machine 卷受系统只读保护，部分快照需通过系统时间机器挂载后方可浏览。", "No mounted backup snapshots found on this Time Machine volume. APFS Time Machine volumes are read-only and some snapshots require mounting via macOS Time Machine.")
            return InspectionResult(
                isTimeMachineVolume: true,
                items: [],
                permissionDenied: needsFDA,
                diagnosticMessage: note
            )
        }

        return InspectionResult(
            isTimeMachineVolume: false,
            items: [],
            permissionDenied: directoryReadPermissionDenied,
            diagnosticMessage: nil
        )
    }

    /// 若 macOS 当前已在 `/Volumes/.timemachine` 下挂载了对应时间戳的只读备份快照，将其绑定为可直接双击进入的真实路径
    private static func attachMountedBackupPathsIfAvailable(_ items: [FileItem]) -> [FileItem] {
        let fm = FileManager.default
        let hiddenTMRoot = URL(fileURLWithPath: "/Volumes/.timemachine")
        guard let uuidDirs = try? fm.contentsOfDirectory(at: hiddenTMRoot, includingPropertiesForKeys: nil, options: []) else {
            return items
        }

        var mountedByToken: [String: URL] = [:]
        for uuidDir in uuidDirs {
            guard let backupDirs = try? fm.contentsOfDirectory(at: uuidDir, includingPropertiesForKeys: nil, options: []) else {
                continue
            }
            for bDir in backupDirs {
                if let token = extractTimestampToken(from: bDir.lastPathComponent) {
                    // 部分版本下为 `<token>.backup/<token>.backup`，优先指向最深一层实际备份根
                    let nested = bDir.appendingPathComponent(bDir.lastPathComponent)
                    var isDir: ObjCBool = false
                    if fm.fileExists(atPath: nested.path, isDirectory: &isDir), isDir.boolValue {
                        mountedByToken[token] = nested
                    } else {
                        mountedByToken[token] = bDir
                    }
                }
            }
        }

        guard !mountedByToken.isEmpty else { return items }
        return items.map { item in
            let token = extractTimestampToken(from: item.finderComment)
                ?? extractTimestampToken(from: item.url.lastPathComponent)
                ?? extractTimestampToken(from: item.name)
            guard let token, let mountedURL = mountedByToken[token] else {
                return item
            }
            return FileItem(
                url: mountedURL,
                name: item.name,
                fileExtension: item.fileExtension,
                isDirectory: true,
                isPackage: false,
                isHidden: false,
                isSymlink: false,
                size: item.size,
                allocatedSize: item.allocatedSize,
                creationDate: item.creationDate,
                modificationDate: item.modificationDate,
                lastAccessDate: item.lastAccessDate,
                addedDate: item.addedDate,
                kindDescription: L("Time Machine 备份 (已挂载)", "Time Machine Backup (Mounted)"),
                utiIdentifier: snapshotUTI,
                posixPermissions: item.posixPermissions,
                ownerName: item.ownerName,
                groupName: item.groupName,
                finderComment: mountedURL.path
            )
        }
    }

    private static func runTool(_ executable: String, arguments: [String], timeout: TimeInterval) -> (exitCode: Int32, stdout: String, stderr: String) {
        let res = ToolLocator.run(
            executable: executable,
            arguments: arguments,
            timeoutSeconds: timeout
        )
        return (res.exitCode, res.stdout, res.stderr)
    }
}
