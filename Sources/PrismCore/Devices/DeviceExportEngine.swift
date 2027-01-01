import Foundation

/// Live Photo 导出模式（支持原生静态原图 + 动态原视频 .MOV 同名配对导出）
public enum LivePhotoExportMode: String, Codable, CaseIterable, Sendable {
    case fullPair = "完整 Live Photo（静态原图 + 动态原视频 .MOV）"
    case stillOnly = "仅导出静态原图（HEIC / JPG）"
    case videoOnly = "仅导出动态视频（.MOV）"

    public var localizedName: String {
        switch self {
        case .fullPair: return L("完整 Live Photo（静态原图 + 动态原视频 .MOV）", "Full Live Photo (Still + .MOV)")
        case .stillOnly: return L("仅导出静态原图（HEIC / JPG）", "Still Image Only (HEIC / JPG)")
        case .videoOnly: return L("仅导出动态视频（.MOV）", "Motion Video Only (.MOV)")
        }
    }
}

/// 移动设备媒体导出命名模板引擎（支持年月日时分秒、子文件夹、序号与防覆盖冲突）
public struct ExportFilenameTemplate: Codable, Equatable, Sendable {
    public var pattern: String
    public var livePhotoMode: LivePhotoExportMode
    public var createDateSubfolder: Bool

    public init(
        pattern: String = "{YYYY}{MM}{DD}_{HH}{mm}{ss}_{name}",
        livePhotoMode: LivePhotoExportMode = .fullPair,
        createDateSubfolder: Bool = false
    ) {
        self.pattern = pattern
        self.livePhotoMode = livePhotoMode
        self.createDateSubfolder = createDateSubfolder
    }

    private enum CodingKeys: String, CodingKey {
        case pattern, livePhotoMode, createDateSubfolder
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.pattern = try c.decodeIfPresent(String.self, forKey: .pattern) ?? "{YYYY}{MM}{DD}_{HH}{mm}{ss}_{name}"
        self.livePhotoMode = try c.decodeIfPresent(LivePhotoExportMode.self, forKey: .livePhotoMode) ?? .fullPair
        self.createDateSubfolder = try c.decodeIfPresent(Bool.self, forKey: .createDateSubfolder) ?? false
    }

    public static var presets: [(title: String, pattern: String)] {
        [
            (L("保持原始文件名", "Keep Original Filename"), "{name}"),
            (L("年月日_时分秒（20261224_003432）", "YYYYMMDD_HHmmss (20261224_003432)"), "{YYYY}{MM}{DD}_{HH}{mm}{ss}"),
            (L("年-月-日_时-分-秒_原名", "YYYY-MM-DD_HH-mm-ss_Original"), "{YYYY}-{MM}-{DD}_{HH}-{mm}-{ss}_{name}"),
            (L("按日期分文件夹 / 时分秒_原名", "Date Folder / HHmmss_Original"), "{YYYY}-{MM}-{DD}/{HH}{mm}{ss}_{name}"),
            (L("设备名_年月日_序号", "Device_YYYYMMDD_Seq"), "{device}_{YYYY}{MM}{DD}_{seq4}")
        ]
    }

    public static var configFileURL: URL {
        ThemeConfig.dataContainerDirectoryURL.appendingPathComponent("device_export_config.json")
    }

    public static func load() -> ExportFilenameTemplate {
        guard let data = try? Data(contentsOf: configFileURL),
              let cfg = try? JSONDecoder().decode(ExportFilenameTemplate.self, from: data) else {
            return ExportFilenameTemplate()
        }
        return cfg
    }

    public func save() {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        if let data = try? encoder.encode(self) {
            try? PrismAtomicFileWriter.write0600(data, to: Self.configFileURL)
        }
    }

    /// 渲染不含扩展名的相对路径（允许单层或多层 `/` 日期子目录，严格剔除 `..` 路径穿越）
    public func renderRelativeStem(
        originalFilename: String,
        date: Date?,
        sequenceIndex: Int = 1,
        deviceName: String = "Device"
    ) -> String {
        let ns = originalFilename as NSString
        let ext = Self.sanitizeExtension(ns.pathExtension)
        let stem = ns.deletingPathExtension
        let d = date ?? Date()
        let cal = Calendar.current
        let comps = cal.dateComponents([.year, .month, .day, .hour, .minute, .second], from: d)

        let yyyy = String(format: "%04d", comps.year ?? 2026)
        let mm = String(format: "%02d", comps.month ?? 1)
        let dd = String(format: "%02d", comps.day ?? 1)
        let hh = String(format: "%02d", comps.hour ?? 0)
        let min = String(format: "%02d", comps.minute ?? 0)
        let ss = String(format: "%02d", comps.second ?? 0)
        let safeDevice = Self.sanitizeComponent(deviceName.isEmpty ? "Device" : deviceName)
        let safeStem = Self.sanitizeComponent(stem.isEmpty ? "file" : stem)

        let rawPattern = pattern.trimmingCharacters(in: .whitespacesAndNewlines)
        let effective = rawPattern.isEmpty ? "{name}" : rawPattern

        let out = effective
            .replacingOccurrences(of: "{YYYY}", with: yyyy)
            .replacingOccurrences(of: "{MM}", with: mm)
            .replacingOccurrences(of: "{DD}", with: dd)
            .replacingOccurrences(of: "{HH}", with: hh)
            .replacingOccurrences(of: "{mm}", with: min)
            .replacingOccurrences(of: "{ss}", with: ss)
            .replacingOccurrences(of: "{name}", with: safeStem)
            .replacingOccurrences(of: "{ext}", with: ext)
            .replacingOccurrences(of: "{seq4}", with: String(format: "%04d", max(1, sequenceIndex)))
            .replacingOccurrences(of: "{seq}", with: "\(max(1, sequenceIndex))")
            .replacingOccurrences(of: "{device}", with: safeDevice)

        // 逐段清洗路径，先剔除原始 `.` / `..` 段再清洗字符，防止非法字符与 `..` 目录穿越
        let rawSegments: [String] = out
            .split(separator: "/")
            .map { String($0).trimmingCharacters(in: .whitespacesAndNewlines) }
        var segments: [String] = []
        segments.reserveCapacity(rawSegments.count)
        for seg in rawSegments where !seg.isEmpty && seg != "." && seg != ".." {
            let clean = Self.sanitizeComponent(seg)
            if !clean.isEmpty && clean != "." && clean != ".." {
                segments.append(clean)
            }
        }

        if createDateSubfolder && segments.count == 1 {
            segments.insert("\(yyyy)-\(mm)", at: 0)
        }

        return segments.isEmpty ? "file" : segments.joined(separator: "/")
    }

    /// 渲染带扩展名的最终文件名（不含目录前缀，供 UI 实时预览使用）
    public func renderFilename(
        originalFilename: String,
        date: Date?,
        sequenceIndex: Int = 1,
        deviceName: String = "Device"
    ) -> String {
        let ext = Self.sanitizeExtension((originalFilename as NSString).pathExtension)
        let rel = renderRelativeStem(
            originalFilename: originalFilename,
            date: date,
            sequenceIndex: sequenceIndex,
            deviceName: deviceName
        )
        let base = rel.split(separator: "/").last.map(String.init) ?? "file"
        return ext.isEmpty ? base : "\(base).\(ext)"
    }

    private func containedTargetDirectory(baseDirectory: URL, folders: [String], createSubdirectories: Bool) -> URL {
        let resolvedBase = baseDirectory.resolvingSymlinksInPath().standardizedFileURL
        let basePrefix = resolvedBase.path.hasSuffix("/") ? resolvedBase.path : resolvedBase.path + "/"
        var targetDir = resolvedBase
        for rawFolder in folders {
            let clean = Self.sanitizeComponent(rawFolder)
            guard !clean.isEmpty, clean != ".", clean != ".." else { continue }
            let next = targetDir.appendingPathComponent(clean, isDirectory: true).standardizedFileURL
            let nextResolved = next.resolvingSymlinksInPath().standardizedFileURL
            guard (next.path == resolvedBase.path || next.path.hasPrefix(basePrefix)),
                  (nextResolved.path == resolvedBase.path || nextResolved.path.hasPrefix(basePrefix)) else {
                return resolvedBase
            }
            targetDir = next
        }
        if createSubdirectories && targetDir.path != resolvedBase.path {
            try? FileManager.default.createDirectory(at: targetDir, withIntermediateDirectories: true)
        }
        return targetDir
    }

    /// 渲染完整目标文件 URL（自动创建日期子目录并自动去重防覆盖）
    public func resolveDestinationURL(
        baseDirectory: URL,
        originalFilename: String,
        date: Date?,
        sequenceIndex: Int = 1,
        deviceName: String = "Device",
        createSubdirectories: Bool = true
    ) -> URL {
        let ext = Self.sanitizeExtension((originalFilename as NSString).pathExtension)
        let relStem = renderRelativeStem(
            originalFilename: originalFilename,
            date: date,
            sequenceIndex: sequenceIndex,
            deviceName: deviceName
        )
        let parts = relStem.split(separator: "/").map(String.init)
        let targetDir = parts.count > 1
            ? containedTargetDirectory(baseDirectory: baseDirectory, folders: Array(parts.dropLast()), createSubdirectories: createSubdirectories)
            : baseDirectory.resolvingSymlinksInPath().standardizedFileURL
        let rawBase = Self.sanitizeComponent(parts.last ?? "file")
        let fileBase = (rawBase.isEmpty || rawBase == "." || rawBase == "..") ? "file" : rawBase
        let fullName = ext.isEmpty ? fileBase : "\(fileBase).\(ext)"
        return uniqueFileURL(in: targetDir, filename: fullName)
    }

    /// 为 Live Photo 生成同名配对的一组目标路径（静态原图与 .MOV 共享完全一致的基础文件名与冲突后缀）
    public func resolveLivePhotoPairURLs(
        baseDirectory: URL,
        stillFilename: String,
        videoFilename: String,
        date: Date?,
        sequenceIndex: Int = 1,
        deviceName: String = "Device",
        createSubdirectories: Bool = true
    ) -> (stillURL: URL, videoURL: URL) {
        let stillExt = Self.sanitizeExtension((stillFilename as NSString).pathExtension)
        let rawVideoExt = Self.sanitizeExtension((videoFilename as NSString).pathExtension)
        let videoExt = rawVideoExt.isEmpty ? "MOV" : rawVideoExt
        let relStem = renderRelativeStem(
            originalFilename: stillFilename,
            date: date,
            sequenceIndex: sequenceIndex,
            deviceName: deviceName
        )
        let parts = relStem.split(separator: "/").map(String.init)
        let targetDir = parts.count > 1
            ? containedTargetDirectory(baseDirectory: baseDirectory, folders: Array(parts.dropLast()), createSubdirectories: createSubdirectories)
            : baseDirectory.resolvingSymlinksInPath().standardizedFileURL
        let rawBase = Self.sanitizeComponent(parts.last ?? "LIVE")
        let baseStem = (rawBase.isEmpty || rawBase == "." || rawBase == "..") ? "LIVE" : rawBase
        let fm = FileManager.default
        var candidateStem = baseStem
        var counter = 1
        while true {
            let sURL = targetDir.appendingPathComponent(stillExt.isEmpty ? candidateStem : "\(candidateStem).\(stillExt)")
            let vURL = targetDir.appendingPathComponent("\(candidateStem).\(videoExt)")
            if !fm.fileExists(atPath: sURL.path) && !fm.fileExists(atPath: vURL.path) {
                return (sURL, vURL)
            }
            counter += 1
            candidateStem = "\(baseStem)_\(counter)"
        }
    }

    private func uniqueFileURL(in dir: URL, filename: String) -> URL {
        let fm = FileManager.default
        let ns = filename as NSString
        let stem = ns.deletingPathExtension
        let ext = ns.pathExtension
        var candidate = dir.appendingPathComponent(filename)
        var idx = 1
        while fm.fileExists(atPath: candidate.path) {
            idx += 1
            let nextName = ext.isEmpty ? "\(stem)_\(idx)" : "\(stem)_\(idx).\(ext)"
            candidate = dir.appendingPathComponent(nextName)
        }
        return candidate
    }

    public static func sanitizeComponent(_ raw: String) -> String {
        let forbidden: Set<Character> = ["/", "\\", ":", "*", "?", "\"", "<", ">", "|"]
        var out = ""
        out.reserveCapacity(raw.count)
        for scalar in raw.unicodeScalars {
            let v = scalar.value
            if v < 0x20 || v == 0x7F { continue }
            if (0x202A...0x202E).contains(v) || (0x2066...0x2069).contains(v) || v == 0x200E || v == 0x200F { continue }
            let ch = Character(scalar)
            out.append(forbidden.contains(ch) ? "_" : ch)
        }
        let cleaned = out.trimmingCharacters(in: .whitespacesAndNewlines)
        if cleaned == "." || cleaned == ".." {
            return "_"
        }
        return cleaned
    }

    public static func sanitizeExtension(_ raw: String) -> String {
        let cleaned = sanitizeComponent(raw).trimmingCharacters(in: CharacterSet(charactersIn: "."))
        guard !cleaned.isEmpty, cleaned != ".", cleaned != ".." else { return "" }
        return cleaned
    }
}
