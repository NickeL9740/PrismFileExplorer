import Foundation
import AppKit
import ImageIO

public enum FileOperationKind: String, Sendable {
    case copy = "复制"
    case move = "移动"
    case trash = "移至废纸篓"
    case rename = "重命名"
    case createFolder = "新建文件夹"
    case createFile = "新建文件"

    public var localizedName: String {
        switch self {
        case .copy: return L("复制", "Copy")
        case .move: return L("移动", "Move")
        case .trash: return L("移至废纸篓", "Move to Trash")
        case .rename: return L("重命名", "Rename")
        case .createFolder: return L("新建文件夹", "New Folder")
        case .createFile: return L("新建文件", "New File")
        }
    }
}

public struct UndoRecord: Sendable {
    public let kind: FileOperationKind
    public let actionTitle: String
    public let description: String
    public let undoAction: @Sendable () throws -> Void
    public let redoAction: (@Sendable () throws -> Void)?

    public init(
        kind: FileOperationKind,
        actionTitle: String? = nil,
        description: String,
        undoAction: @escaping @Sendable () throws -> Void,
        redoAction: (@Sendable () throws -> Void)? = nil
    ) {
        self.kind = kind
        self.actionTitle = actionTitle ?? description
        self.description = description
        self.undoAction = undoAction
        self.redoAction = redoAction
    }
}

private final class TrashUndoPairState: @unchecked Sendable {
    private let lock = NSLock()
    var currentOriginalURL: URL
    var currentTrashURL: URL
    init(original: URL, trash: URL) {
        self.currentOriginalURL = original
        self.currentTrashURL = trash
    }
    func snapshot() -> (original: URL, trash: URL) {
        lock.lock(); defer { lock.unlock() }
        return (currentOriginalURL, currentTrashURL)
    }
    func updateOriginal(_ url: URL) {
        lock.lock(); currentOriginalURL = url; lock.unlock()
    }
    func updateTrash(_ url: URL) {
        lock.lock(); currentTrashURL = url; lock.unlock()
    }
}

public struct TransferProgress: Sendable {
    public let taskID: UUID
    public let title: String
    public let completedItems: Int
    public let totalItems: Int
    public let isPaused: Bool
    public let isCancelled: Bool

    public init(
        taskID: UUID = UUID(),
        title: String,
        completedItems: Int,
        totalItems: Int,
        isPaused: Bool,
        isCancelled: Bool
    ) {
        self.taskID = taskID
        self.title = title
        self.completedItems = completedItems
        self.totalItems = totalItems
        self.isPaused = isPaused
        self.isCancelled = isCancelled
    }
}

/// 同名文件冲突处理策略
public enum FileConflictResolution: Sendable {
    case replace
    case keepBoth
    case skip
    /// 保留目标现有文件，将重复源文件安全移入废纸篓（支持 ⌘Z 撤销恢复）
    case trashSourceKeepDestination
    case cancel
}

/// 同名文件冲突交互回调（在后台传输线程调用，允许调用方切回主线程弹窗询问用户）
public typealias FileConflictResolver = @Sendable (_ source: URL, _ existing: URL, _ remainingCount: Int) -> (resolution: FileConflictResolution, applyToAll: Bool)

/// 单侧文件快照元数据（用于冲突对比弹窗）
public struct FileConflictSideInfo: Sendable {
    public let url: URL
    public let size: Int64
    public let modificationDate: Date?
    public let isDirectory: Bool
    public let isSymlink: Bool
    public let isCloudDataless: Bool
    public let isRegularFile: Bool
    public let isSpecialFile: Bool
    public let sha256: String?
    public let imageWidth: Int?
    public let imageHeight: Int?
    public let fileExtension: String
    public let creationDate: Date?
    public let posixPermissions: Int?

    public init(
        url: URL,
        size: Int64,
        modificationDate: Date?,
        isDirectory: Bool,
        isSymlink: Bool,
        isCloudDataless: Bool,
        sha256: String?,
        imageWidth: Int? = nil,
        imageHeight: Int? = nil,
        fileExtension: String? = nil,
        isRegularFile: Bool = true,
        isSpecialFile: Bool = false,
        creationDate: Date? = nil,
        posixPermissions: Int? = nil
    ) {
        self.url = url
        self.size = size
        self.modificationDate = modificationDate
        self.isDirectory = isDirectory
        self.isSymlink = isSymlink
        self.isCloudDataless = isCloudDataless
        self.isRegularFile = isRegularFile
        self.isSpecialFile = isSpecialFile
        self.sha256 = sha256
        self.imageWidth = imageWidth
        self.imageHeight = imageHeight
        self.fileExtension = fileExtension ?? url.pathExtension.uppercased()
        self.creationDate = creationDate
        self.posixPermissions = posixPermissions
    }

    public var dimensionsText: String? {
        guard let w = imageWidth, let h = imageHeight, w > 0, h > 0 else { return nil }
        return "\(w) × \(h)"
    }
}

/// 冲突文件逐字节比对结论
public enum FileConflictContentStatus: Equatable, Sendable {
    case identical(sha256: String)
    case sameSizeDifferentContent(sourceSHA256: String, existingSHA256: String)
    case differentSize(sizeDelta: Int64)
    case cloudDataless
    case typeMismatch
    case unreadable(String)
}

/// 单项属性对比的优劣/差异倾向（用于左右分栏对比高亮）
public enum FileConflictRowHighlight: Equatable, Sendable {
    case leftBetter
    case rightBetter
    case neutralDifferent
    case equal
}

/// 左右并排结构化差异行（直接对齐源/目标卡片，支持颜色高亮与优劣徽标）
public struct FileConflictDiffRow: Equatable, Sendable {
    public let attribute: String
    public let leftValue: String
    public let rightValue: String
    public let leftBadge: String?
    public let rightBadge: String?
    public let highlight: FileConflictRowHighlight

    public init(
        attribute: String,
        leftValue: String,
        rightValue: String,
        leftBadge: String? = nil,
        rightBadge: String? = nil,
        highlight: FileConflictRowHighlight
    ) {
        self.attribute = attribute
        self.leftValue = leftValue
        self.rightValue = rightValue
        self.leftBadge = leftBadge
        self.rightBadge = rightBadge
        self.highlight = highlight
    }
}

/// 完整的同名文件冲突比对结果（含 SHA-256、差异清单、左右并排结构化行与小文本行级 Diff）
public struct FileConflictComparison: Sendable {
    public let source: FileConflictSideInfo
    public let existing: FileConflictSideInfo
    public let status: FileConflictContentStatus
    public let differences: [String]
    public let structuredRows: [FileConflictDiffRow]
    public let summaryNotes: [String]
    public let textDiffPreview: String?

    public init(
        source: FileConflictSideInfo,
        existing: FileConflictSideInfo,
        status: FileConflictContentStatus,
        differences: [String],
        structuredRows: [FileConflictDiffRow] = [],
        summaryNotes: [String] = [],
        textDiffPreview: String?
    ) {
        self.source = source
        self.existing = existing
        self.status = status
        self.differences = differences
        self.structuredRows = structuredRows
        self.summaryNotes = summaryNotes
        self.textDiffPreview = textDiffPreview
    }

    public var isIdentical: Bool {
        if case .identical = status { return true }
        return false
    }
}

/// 同名文件冲突与双文件深度校验器：零云盘下载守卫 + 流式 SHA-256 比对 + 图像尺寸/格式比对 + ≤256KB 文本行级差异 + 二进制首处偏移
public enum FileConflictInspector {
    public static let maxTextDiffBytes: Int64 = 256 * 1024
    public static let maxStandaloneHashBytes: Int64 = 256 * 1024 * 1024
    public static let maxBinaryDiffOffsetBytes: Int64 = 64 * 1024 * 1024

    public static func inspect(
        source: URL,
        existing: URL,
        leftLabel: String = L("源文件", "Source"),
        rightLabel: String = L("目标现有文件", "Destination"),
        computeHashEvenIfDifferentSize: Bool = false,
        maxPreviewHunks: Int = 8,
        includeDeepAttributes: Bool = true,
        useFFprobe: Bool = true
    ) -> FileConflictComparison {
        let srcRaw = readSide(source)
        let dstRaw = readSide(existing)

        var srcSHA: String? = nil
        var dstSHA: String? = nil
        let status: FileConflictContentStatus

        if srcRaw.isSpecialFile || dstRaw.isSpecialFile {
            status = .unreadable(L("特殊文件类型（管道/设备/套接字）不支持逐字节内容对比", "Special file type (pipe/device/socket) does not support byte-level comparison"))
        } else if (!srcRaw.isDirectory && !srcRaw.isRegularFile) || (!dstRaw.isDirectory && !dstRaw.isRegularFile) {
            status = .unreadable(L("文件不存在或为悬空符号链接，无法读取内容", "File does not exist or is a broken symlink"))
        } else if srcRaw.isDirectory != dstRaw.isDirectory {
            status = .typeMismatch
        } else if srcRaw.isCloudDataless || dstRaw.isCloudDataless {
            status = .cloudDataless
        } else if srcRaw.isDirectory && dstRaw.isDirectory {
            status = .unreadable(L("目录对比", "Folder Comparison"))
        } else if srcRaw.size != dstRaw.size {
            if computeHashEvenIfDifferentSize,
               srcRaw.size <= maxStandaloneHashBytes,
               dstRaw.size <= maxStandaloneHashBytes {
                let hashSrc = srcRaw.isSymlink ? source.resolvingSymlinksInPath() : source
                let hashDst = dstRaw.isSymlink ? existing.resolvingSymlinksInPath() : existing
                if !CloudGuard.isDatalessOrSymlinkTargetDataless(hashSrc) && !CloudGuard.isDatalessOrSymlinkTargetDataless(hashDst) {
                    srcSHA = try? HashEngine.sha256Stream(url: hashSrc)
                    dstSHA = try? HashEngine.sha256Stream(url: hashDst)
                }
            }
            status = .differentSize(sizeDelta: srcRaw.size - dstRaw.size)
        } else {
            do {
                let hashSrc = srcRaw.isSymlink ? source.resolvingSymlinksInPath() : source
                let hashDst = dstRaw.isSymlink ? existing.resolvingSymlinksInPath() : existing
                guard !CloudGuard.isDatalessOrSymlinkTargetDataless(hashSrc),
                      !CloudGuard.isDatalessOrSymlinkTargetDataless(hashDst) else {
                    throw NSError(domain: "com.nickel9740.prism.hash", code: 423, userInfo: [NSLocalizedDescriptionKey: L("云端占位文件跳过哈希校验", "Cloud-only file skipped for hashing")])
                }
                let h1 = try HashEngine.sha256Stream(url: hashSrc)
                let h2 = try HashEngine.sha256Stream(url: hashDst)
                srcSHA = h1
                dstSHA = h2
                if h1 == h2 {
                    status = .identical(sha256: h1)
                } else {
                    status = .sameSizeDifferentContent(sourceSHA256: h1, existingSHA256: h2)
                }
            } catch {
                status = .unreadable(error.localizedDescription)
            }
        }

        let srcInfo = FileConflictSideInfo(
            url: source,
            size: srcRaw.size,
            modificationDate: srcRaw.modificationDate,
            isDirectory: srcRaw.isDirectory,
            isSymlink: srcRaw.isSymlink,
            isCloudDataless: srcRaw.isCloudDataless,
            sha256: srcSHA,
            imageWidth: srcRaw.imageWidth,
            imageHeight: srcRaw.imageHeight,
            fileExtension: srcRaw.fileExtension,
            isRegularFile: srcRaw.isRegularFile,
            isSpecialFile: srcRaw.isSpecialFile,
            creationDate: srcRaw.creationDate,
            posixPermissions: srcRaw.posixPermissions
        )
        let dstInfo = FileConflictSideInfo(
            url: existing,
            size: dstRaw.size,
            modificationDate: dstRaw.modificationDate,
            isDirectory: dstRaw.isDirectory,
            isSymlink: dstRaw.isSymlink,
            isCloudDataless: dstRaw.isCloudDataless,
            sha256: dstSHA,
            imageWidth: dstRaw.imageWidth,
            imageHeight: dstRaw.imageHeight,
            fileExtension: dstRaw.fileExtension,
            isRegularFile: dstRaw.isRegularFile,
            isSpecialFile: dstRaw.isSpecialFile,
            creationDate: dstRaw.creationDate,
            posixPermissions: dstRaw.posixPermissions
        )

        var diffs: [String] = []
        var rows: [FileConflictDiffRow] = []
        var notes: [String] = []
        var textDiff: String? = nil

        let dateFmt = DateFormatter()
        dateFmt.dateFormat = "yyyy-MM-dd HH:mm:ss"

        switch status {
        case .identical:
            let msg = L("文件内容 100% 完全一致（SHA-256 逐字节相同），保留任意一份即可", "Files are 100% identical (matching SHA-256); either copy can be kept")
            diffs.append(msg)
            notes.append(msg)
        case .sameSizeDifferentContent:
            let msg = L("文件大小相同（\(formatBytes(srcInfo.size))），但 SHA-256 哈希不同，内容存在差异", "Same size (\(formatBytes(srcInfo.size))), but SHA-256 differs; contents are different")
            diffs.append(msg)
            notes.append(msg)
        case .differentSize(let delta):
            let absStr = formatBytes(abs(delta))
            let shortDelta = ByteCountFormatter.string(fromByteCount: abs(delta), countStyle: .file)
            let leftShort = ByteCountFormatter.string(fromByteCount: srcInfo.size, countStyle: .file)
            let rightShort = ByteCountFormatter.string(fromByteCount: dstInfo.size, countStyle: .file)
            if delta > 0 {
                diffs.append(L("体积不同：\(leftLabel)更大（大 \(absStr)）", "Size differs: \(leftLabel) is larger (+\(absStr))"))
                rows.append(FileConflictDiffRow(
                    attribute: L("文件大小", "File Size"),
                    leftValue: leftShort,
                    rightValue: rightShort,
                    leftBadge: "+\(shortDelta)",
                    highlight: .leftBetter
                ))
            } else {
                diffs.append(L("体积不同：\(rightLabel)更大（大 \(absStr)）", "Size differs: \(rightLabel) is larger (+\(absStr))"))
                rows.append(FileConflictDiffRow(
                    attribute: L("文件大小", "File Size"),
                    leftValue: leftShort,
                    rightValue: rightShort,
                    rightBadge: "+\(shortDelta)",
                    highlight: .rightBetter
                ))
            }
        case .cloudDataless:
            let msg = L("至少一方为仅云端占位文件，已跳过内容校验以避免触发隐式下载", "At least one file is cloud-only (dataless); skipped content hash to avoid implicit download")
            diffs.append(msg)
            notes.append(msg)
        case .typeMismatch:
            let msg = L("类型不同：一方是文件，另一方是文件夹", "Type mismatch: one is a file and the other is a folder")
            diffs.append(msg)
            rows.append(FileConflictDiffRow(
                attribute: L("项目类型", "Item Type"),
                leftValue: srcInfo.isDirectory ? L("文件夹", "Folder") : L("文件", "File"),
                rightValue: dstInfo.isDirectory ? L("文件夹", "Folder") : L("文件", "File"),
                highlight: .neutralDifferent
            ))
        case .unreadable(let msg):
            if srcInfo.isDirectory && dstInfo.isDirectory {
                let dirDiff = buildDirectoryComparison(source: source, existing: existing, leftLabel: leftLabel, rightLabel: rightLabel)
                diffs.append(dirDiff.summary)
                notes.append(dirDiff.summary)
                textDiff = dirDiff.preview
            } else {
                let errMsg = L("未能完成哈希校验：\(msg)", "Hash verification failed: \(msg)")
                diffs.append(errMsg)
                notes.append(errMsg)
            }
        }

        // 格式 / 扩展名差异
        if !srcInfo.isDirectory && !dstInfo.isDirectory {
            let extA = srcInfo.fileExtension
            let extB = dstInfo.fileExtension
            if (!extA.isEmpty || !extB.isEmpty) && extA != extB {
                let aText = extA.isEmpty ? L("无扩展名", "No extension") : extA
                let bText = extB.isEmpty ? L("无扩展名", "No extension") : extB
                diffs.append(L("格式不同：\(leftLabel)为 \(aText)，\(rightLabel)为 \(bText)", "Extension differs: \(leftLabel) is \(aText), \(rightLabel) is \(bText)"))
                rows.append(FileConflictDiffRow(
                    attribute: L("扩展名", "Extension"),
                    leftValue: aText,
                    rightValue: bText,
                    highlight: .neutralDifferent
                ))
            }
        }

        // 图像分辨率对比
        if let d1 = srcInfo.dimensionsText, let d2 = dstInfo.dimensionsText {
            if srcInfo.imageWidth == dstInfo.imageWidth && srcInfo.imageHeight == dstInfo.imageHeight {
                diffs.append(L("图像分辨率一致：\(d1)", "Image resolution matches: \(d1)"))
            } else {
                diffs.append(L("图像分辨率不同：\(leftLabel) \(d1) vs \(rightLabel) \(d2)", "Image resolution differs: \(leftLabel) \(d1) vs \(rightLabel) \(d2)"))
                let px1 = (srcInfo.imageWidth ?? 0) * (srcInfo.imageHeight ?? 0)
                let px2 = (dstInfo.imageWidth ?? 0) * (dstInfo.imageHeight ?? 0)
                let hl: FileConflictRowHighlight = px1 > px2 ? .leftBetter : (px2 > px1 ? .rightBetter : .neutralDifferent)
                rows.append(FileConflictDiffRow(
                    attribute: L("图像分辨率", "Image Resolution"),
                    leftValue: d1,
                    rightValue: d2,
                    leftBadge: hl == .leftBetter ? L("更高清", "Higher Res") : nil,
                    rightBadge: hl == .rightBetter ? L("更高清", "Higher Res") : nil,
                    highlight: hl
                ))
            }
        }

        if let m1 = srcInfo.modificationDate, let m2 = dstInfo.modificationDate {
            let dt = m1.timeIntervalSince(m2)
            if abs(dt) < 1.0 {
                diffs.append(L("修改时间一致", "Modification date matches"))
            } else if dt > 0 {
                diffs.append(L("修改时间不同：\(leftLabel)较新（晚 \(formatDuration(dt))）", "Modified date differs: \(leftLabel) is newer (+\(formatDuration(dt)))"))
                rows.append(FileConflictDiffRow(
                    attribute: L("修改时间", "Date Modified"),
                    leftValue: dateFmt.string(from: m1),
                    rightValue: dateFmt.string(from: m2),
                    leftBadge: L("较新", "Newer"),
                    highlight: .leftBetter
                ))
            } else {
                diffs.append(L("修改时间不同：\(rightLabel)较新（晚 \(formatDuration(-dt))）", "Modified date differs: \(rightLabel) is newer (+\(formatDuration(-dt)))"))
                rows.append(FileConflictDiffRow(
                    attribute: L("修改时间", "Date Modified"),
                    leftValue: dateFmt.string(from: m1),
                    rightValue: dateFmt.string(from: m2),
                    rightBadge: L("较新", "Newer"),
                    highlight: .rightBetter
                ))
            }
        }

        // 创建时间差异（较早可能是原始文件，故用中性差异高亮而不武断判定优劣）
        if let c1 = srcInfo.creationDate, let c2 = dstInfo.creationDate {
            let dt = c1.timeIntervalSince(c2)
            if abs(dt) >= 1.0 {
                if dt > 0 {
                    diffs.append(L("创建时间不同：\(leftLabel)较晚（晚 \(formatDuration(dt))）", "Creation date differs: \(leftLabel) is later (+\(formatDuration(dt)))"))
                    rows.append(FileConflictDiffRow(
                        attribute: L("创建时间", "Date Created"),
                        leftValue: dateFmt.string(from: c1),
                        rightValue: dateFmt.string(from: c2),
                        leftBadge: L("较晚", "Later"),
                        rightBadge: L("较早", "Earlier"),
                        highlight: .neutralDifferent
                    ))
                } else {
                    diffs.append(L("创建时间不同：\(rightLabel)较晚（晚 \(formatDuration(-dt))）", "Creation date differs: \(rightLabel) is later (+\(formatDuration(-dt)))"))
                    rows.append(FileConflictDiffRow(
                        attribute: L("创建时间", "Date Created"),
                        leftValue: dateFmt.string(from: c1),
                        rightValue: dateFmt.string(from: c2),
                        leftBadge: L("较早", "Earlier"),
                        rightBadge: L("较晚", "Later"),
                        highlight: .neutralDifferent
                    ))
                }
            }
        }

        // POSIX 文件权限差异
        if let p1 = srcInfo.posixPermissions, let p2 = dstInfo.posixPermissions, p1 != p2 {
            let s1 = String(format: "%03o", p1)
            let s2 = String(format: "%03o", p2)
            diffs.append(L("文件权限不同：\(leftLabel) \(s1) vs \(rightLabel) \(s2)", "Permissions differ: \(leftLabel) \(s1) vs \(rightLabel) \(s2)"))
            rows.append(FileConflictDiffRow(
                attribute: L("文件权限", "Permissions"),
                leftValue: s1,
                rightValue: s2,
                highlight: .neutralDifferent
            ))
        }

        // 深度媒体与扩展属性差异（如 HEVC vs AVC 编码、分辨率、帧率、码率、色深、音轨、EXIF、PDF 页数、来源等）
        if includeDeepAttributes,
           srcInfo.isRegularFile, dstInfo.isRegularFile,
           !srcInfo.isDirectory, !dstInfo.isDirectory,
           !srcInfo.isCloudDataless, !dstInfo.isCloudDataless,
           !( { if case .identical = status { return true }; return false }() ) {
            if let deepLeft = MediaProbeService.inspectDeep(url: source, useFFprobe: useFFprobe),
               let deepRight = MediaProbeService.inspectDeep(url: existing, useFFprobe: useFFprobe) {
                let mediaDiffs = buildDeepMediaDifferences(
                    left: deepLeft,
                    right: deepRight,
                    leftLabel: leftLabel,
                    rightLabel: rightLabel
                )
                diffs.append(contentsOf: mediaDiffs)
                let structuredMedia = buildDeepMediaDiffRows(left: deepLeft, right: deepRight)
                rows.append(contentsOf: structuredMedia.rows)
                notes.append(contentsOf: structuredMedia.notes)
            }
        }

        // 若内容不同且双方均为 ≤256KB 的 UTF-8 文本文件，生成紧凑行级差异预览；否则对 ≤64MB 二进制定位首处差异偏移
        let contentDiffers: Bool
        switch status {
        case .sameSizeDifferentContent, .differentSize: contentDiffers = true
        default: contentDiffers = false
        }
        if contentDiffers,
           !srcInfo.isDirectory, !dstInfo.isDirectory,
           !srcInfo.isCloudDataless, !dstInfo.isCloudDataless {
            if srcInfo.size <= maxTextDiffBytes, dstInfo.size <= maxTextDiffBytes,
               let diffResult = buildCompactTextDiff(source: source, existing: existing, leftLabel: leftLabel, rightLabel: rightLabel, maxPreviewHunks: maxPreviewHunks) {
                diffs.append(diffResult.summary)
                notes.append(diffResult.summary)
                textDiff = diffResult.preview
            } else if srcInfo.size <= maxBinaryDiffOffsetBytes, dstInfo.size <= maxBinaryDiffOffsetBytes,
                      let firstOffset = findFirstDifferingByteOffset(source: source, existing: existing) {
                let hexOffset = String(format: "0x%08llX", firstOffset)
                let msg = L("二进制首处差异位于第 \(firstOffset) 字节（偏移 \(hexOffset)）", "First binary difference at byte \(firstOffset) (offset \(hexOffset))")
                diffs.append(msg)
                notes.append(msg)
            }
        }

        return FileConflictComparison(
            source: srcInfo,
            existing: dstInfo,
            status: status,
            differences: diffs,
            structuredRows: rows,
            summaryNotes: notes,
            textDiffPreview: textDiff
        )
    }

    private static let imageExtensions: Set<String> = [
        "PNG", "JPG", "JPEG", "WEBP", "GIF", "HEIC", "HEIF", "TIFF", "TIF", "BMP", "AVIF", "JP2"
    ]

    private static func readSide(_ url: URL) -> FileConflictSideInfo {
        var lst = stat()
        let okL = (lstat(url.path, &lst) == 0)
        let isSymlink = okL && ((lst.st_mode & S_IFMT) == S_IFLNK)
        // 对软链再做 stat 获取真实目标类型与真实字节大小，防止 20B 软链绕过大小上限导致 OOM 或把目录软链误判为普通文件
        var st = lst
        let okTarget = isSymlink ? (stat(url.path, &st) == 0) : okL
        let fmt = okTarget ? (st.st_mode & S_IFMT) : 0
        let isDir = okTarget && (fmt == S_IFDIR)
        let isRegular = okTarget && (fmt == S_IFREG)
        let isSpecial = okTarget && !isDir && !isRegular
        let size: Int64 = okTarget ? Int64(st.st_size) : (okL ? Int64(lst.st_size) : 0)
        let mtimeStat = okTarget ? st : lst
        let mtime: Date? = (okTarget || okL) ? Date(timeIntervalSince1970: TimeInterval(mtimeStat.st_mtimespec.tv_sec) + TimeInterval(mtimeStat.st_mtimespec.tv_nsec) / 1_000_000_000.0) : nil
        let ctime: Date? = (okTarget || okL) && mtimeStat.st_birthtimespec.tv_sec > 0
            ? Date(timeIntervalSince1970: TimeInterval(mtimeStat.st_birthtimespec.tv_sec) + TimeInterval(mtimeStat.st_birthtimespec.tv_nsec) / 1_000_000_000.0)
            : nil
        let posixPerm: Int? = (okTarget || okL) ? Int(mtimeStat.st_mode & 0o7777) : nil
        let dataless = CloudGuard.isDatalessOrSymlinkTargetDataless(url)
        let ext = url.pathExtension.uppercased()
        var imgW: Int? = nil
        var imgH: Int? = nil
        if isRegular && !dataless && imageExtensions.contains(ext),
           let src = CGImageSourceCreateWithURL(url as CFURL, nil),
           let props = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any] {
            imgW = props[kCGImagePropertyPixelWidth] as? Int
            imgH = props[kCGImagePropertyPixelHeight] as? Int
        }
        return FileConflictSideInfo(
            url: url,
            size: size,
            modificationDate: mtime,
            isDirectory: isDir,
            isSymlink: isSymlink,
            isCloudDataless: dataless,
            sha256: nil,
            imageWidth: imgW,
            imageHeight: imgH,
            fileExtension: ext,
            isRegularFile: isRegular,
            isSpecialFile: isSpecial,
            creationDate: ctime,
            posixPermissions: posixPerm
        )
    }

    /// 逐项比对两个文件的深度媒体与扩展属性，列出所有不一致项（如 HEVC vs AVC 编码、分辨率、帧率、码率、色深、音轨、EXIF、PDF 页数、来源等）
    public static func buildDeepMediaDifferences(
        left: DeepMediaInspection,
        right: DeepMediaInspection,
        leftLabel: String = L("源文件", "Source"),
        rightLabel: String = L("目标现有文件", "Existing Target")
    ) -> [String] {
        var out: [String] = []

        func norm(_ s: String?) -> String {
            (s ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        }

        func fmtMediaDuration(_ sec: Double) -> String {
            let total = Int(sec.rounded())
            let h = total / 3600
            let m = (total % 3600) / 60
            let s = total % 60
            if h > 0 { return String(format: "%d:%02d:%02d", h, m, s) }
            return String(format: "%d:%02d", m, s)
        }

        // 1. 容器封装
        let cfA = norm(left.containerFormat)
        let cfB = norm(right.containerFormat)
        if !cfA.isEmpty && !cfB.isEmpty && cfA != cfB {
            out.append(L("容器封装不同：\(leftLabel) \(cfA) vs \(rightLabel) \(cfB)", "Container differs: \(leftLabel) \(cfA) vs \(rightLabel) \(cfB)"))
        }

        // 2. 轨道数量
        if left.videoStreams.count != right.videoStreams.count {
            out.append(L("视频轨数量不同：\(leftLabel) \(left.videoStreams.count) 轨 vs \(rightLabel) \(right.videoStreams.count) 轨", "Video tracks differ: \(leftLabel) \(left.videoStreams.count) vs \(rightLabel) \(right.videoStreams.count)"))
        }
        if left.audioStreams.count != right.audioStreams.count {
            out.append(L("音频轨数量不同：\(leftLabel) \(left.audioStreams.count) 轨 vs \(rightLabel) \(right.audioStreams.count) 轨", "Audio tracks differ: \(leftLabel) \(left.audioStreams.count) vs \(rightLabel) \(right.audioStreams.count)"))
        }
        if left.subtitleStreams.count != right.subtitleStreams.count {
            out.append(L("字幕轨数量不同：\(leftLabel) \(left.subtitleStreams.count) 轨 vs \(rightLabel) \(right.subtitleStreams.count) 轨", "Subtitle tracks differ: \(leftLabel) \(left.subtitleStreams.count) vs \(rightLabel) \(right.subtitleStreams.count)"))
        }

        var codecOrBitrateDiffers = false

        // 3. 主视频流深度属性
        if let vA = left.videoStreams.first, let vB = right.videoStreams.first {
            func videoCodecDesc(_ v: DeepMediaInspection.VideoStream) -> String {
                var parts: [String] = [norm(v.codecName)]
                let tag = norm(v.codecTag)
                if !tag.isEmpty { parts.append("[\(tag)]") }
                let prof = norm(v.profileLevel)
                if !prof.isEmpty { parts.append(prof) }
                return parts.filter { !$0.isEmpty }.joined(separator: " ")
            }
            let vcA = videoCodecDesc(vA)
            let vcB = videoCodecDesc(vB)
            if vcA != vcB {
                codecOrBitrateDiffers = true
                out.append(L("视频编码不同：\(leftLabel) \(vcA) vs \(rightLabel) \(vcB)", "Video codec differs: \(leftLabel) \(vcA) vs \(rightLabel) \(vcB)"))
            }
            if vA.width != vB.width || vA.height != vB.height {
                let arA = norm(vA.aspectRatio).isEmpty ? "" : " (\(vA.aspectRatio))"
                let arB = norm(vB.aspectRatio).isEmpty ? "" : " (\(vB.aspectRatio))"
                out.append(L("视频分辨率不同：\(leftLabel) \(vA.width)×\(vA.height)\(arA) vs \(rightLabel) \(vB.width)×\(vB.height)\(arB)", "Video resolution differs: \(leftLabel) \(vA.width)×\(vA.height)\(arA) vs \(rightLabel) \(vB.width)×\(vB.height)\(arB)"))
            }
            let fpsA = norm(vA.frameRate)
            let fpsB = norm(vB.frameRate)
            if !fpsA.isEmpty && !fpsB.isEmpty && fpsA != fpsB {
                out.append(L("视频帧率不同：\(leftLabel) \(fpsA) vs \(rightLabel) \(fpsB)", "Video frame rate differs: \(leftLabel) \(fpsA) vs \(rightLabel) \(fpsB)"))
            }
            if let brA = vA.bitRateKbps, let brB = vB.bitRateKbps, brA != brB {
                codecOrBitrateDiffers = true
                out.append(L("视频码率不同：\(leftLabel) \(brA) kb/s vs \(rightLabel) \(brB) kb/s", "Video bitrate differs: \(leftLabel) \(brA) kb/s vs \(rightLabel) \(brB) kb/s"))
            }
            func colorDesc(_ v: DeepMediaInspection.VideoStream) -> String {
                var items: [String] = []
                if !norm(v.pixelFormat).isEmpty { items.append(v.pixelFormat) }
                if !norm(v.chromaSubsampling).isEmpty { items.append(v.chromaSubsampling) }
                if v.bitDepth > 0 { items.append("\(v.bitDepth)-bit") }
                if !norm(v.colorPrimaries).isEmpty { items.append(v.colorPrimaries) }
                if !norm(v.colorTransfer).isEmpty && v.colorTransfer != v.colorPrimaries { items.append(v.colorTransfer) }
                if !norm(v.colorRange).isEmpty { items.append(v.colorRange) }
                return items.joined(separator: " / ")
            }
            let colA = colorDesc(vA)
            let colB = colorDesc(vB)
            if !colA.isEmpty && !colB.isEmpty && colA != colB {
                out.append(L("色彩/位深不同：\(leftLabel) \(colA) vs \(rightLabel) \(colB)", "Color/bit depth differs: \(leftLabel) \(colA) vs \(rightLabel) \(colB)"))
            }
        }

        // 4. 总码率与时长（同源重编码核心提示）
        if let obA = left.overallBitRateKbps, let obB = right.overallBitRateKbps, obA != obB {
            codecOrBitrateDiffers = true
            out.append(L("总码率不同：\(leftLabel) \(obA) kb/s vs \(rightLabel) \(obB) kb/s", "Overall bitrate differs: \(leftLabel) \(obA) kb/s vs \(rightLabel) \(obB) kb/s"))
        }
        if let dA = left.durationSeconds, let dB = right.durationSeconds {
            if abs(dA - dB) >= 0.5 {
                out.append(L("时长不同：\(leftLabel) \(fmtMediaDuration(dA)) vs \(rightLabel) \(fmtMediaDuration(dB))", "Duration differs: \(leftLabel) \(fmtMediaDuration(dA)) vs \(rightLabel) \(fmtMediaDuration(dB))"))
            } else if codecOrBitrateDiffers {
                out.append(L("时长一致（\(fmtMediaDuration(dA))），仅编码或码率不同，极可能为同源重编码版本", "Same duration (\(fmtMediaDuration(dA))), differs only in codec/bitrate; likely re-encoded from same source"))
            }
        }

        // 5. 主音频流深度属性
        if let aA = left.audioStreams.first, let aB = right.audioStreams.first {
            let acA = norm(aA.codecName)
            let acB = norm(aB.codecName)
            if acA != acB {
                out.append(L("音频编码不同：\(leftLabel) \(acA) vs \(rightLabel) \(acB)", "Audio codec differs: \(leftLabel) \(acA) vs \(rightLabel) \(acB)"))
            }
            if aA.channels != aB.channels || norm(aA.channelLayout) != norm(aB.channelLayout) {
                let chA = norm(aA.channelLayout).isEmpty ? "\(aA.channels) ch" : "\(aA.channelLayout) (\(aA.channels) ch)"
                let chB = norm(aB.channelLayout).isEmpty ? "\(aB.channels) ch" : "\(aB.channelLayout) (\(aB.channels) ch)"
                out.append(L("音频声道不同：\(leftLabel) \(chA) vs \(rightLabel) \(chB)", "Audio channels differ: \(leftLabel) \(chA) vs \(rightLabel) \(chB)"))
            }
            if aA.sampleRateHz != aB.sampleRateHz, aA.sampleRateHz > 0, aB.sampleRateHz > 0 {
                let srA = String(format: "%.1f kHz", Double(aA.sampleRateHz) / 1000.0)
                let srB = String(format: "%.1f kHz", Double(aB.sampleRateHz) / 1000.0)
                out.append(L("音频采样率不同：\(leftLabel) \(srA) vs \(rightLabel) \(srB)", "Audio sample rate differs: \(leftLabel) \(srA) vs \(rightLabel) \(srB)"))
            }
            if let abrA = aA.bitRateKbps, let abrB = aB.bitRateKbps, abrA != abrB {
                out.append(L("音频码率不同：\(leftLabel) \(abrA) kb/s vs \(rightLabel) \(abrB) kb/s", "Audio bitrate differs: \(leftLabel) \(abrA) kb/s vs \(rightLabel) \(abrB) kb/s"))
            }
        }

        // 6. 图像深度属性（EXIF / 色彩配置 / 位深 / DPI / 透明通道 / 动图帧数）
        if let iA = left.imageDetail, let iB = right.imageDetail {
            if norm(iA.colorModel) != norm(iB.colorModel) || norm(iA.colorProfile) != norm(iB.colorProfile) {
                let cpA = [norm(iA.colorModel), norm(iA.colorProfile)].filter { !$0.isEmpty }.joined(separator: " / ")
                let cpB = [norm(iB.colorModel), norm(iB.colorProfile)].filter { !$0.isEmpty }.joined(separator: " / ")
                if !cpA.isEmpty || !cpB.isEmpty {
                    out.append(L("图像色彩不同：\(leftLabel) \(cpA) vs \(rightLabel) \(cpB)", "Color profile differs: \(leftLabel) \(cpA) vs \(rightLabel) \(cpB)"))
                }
            }
            if let bA = iA.bitDepth, let bB = iB.bitDepth, bA != bB {
                out.append(L("图像位深不同：\(leftLabel) \(bA)-bit vs \(rightLabel) \(bB)-bit", "Bit depth differs: \(leftLabel) \(bA)-bit vs \(rightLabel) \(bB)-bit"))
            }
            if let dpiA = iA.dpi, let dpiB = iB.dpi, dpiA != dpiB {
                out.append(L("图像 DPI 不同：\(leftLabel) \(dpiA) vs \(rightLabel) \(dpiB)", "Image DPI differs: \(leftLabel) \(dpiA) vs \(rightLabel) \(dpiB)"))
            }
            if let alphaA = iA.hasAlpha, let alphaB = iB.hasAlpha, alphaA != alphaB {
                out.append(L("透明通道不同：\(leftLabel) \(alphaA ? "含 Alpha" : "无 Alpha") vs \(rightLabel) \(alphaB ? "含 Alpha" : "无 Alpha")", "Alpha channel differs: \(leftLabel) \(alphaA ? "Alpha" : "No Alpha") vs \(rightLabel) \(alphaB ? "Alpha" : "No Alpha")"))
            }
            if iA.frameCount != iB.frameCount {
                out.append(L("图像帧数不同：\(leftLabel) \(iA.frameCount) 帧 vs \(rightLabel) \(iB.frameCount) 帧", "Frame count differs: \(leftLabel) \(iA.frameCount) vs \(rightLabel) \(iB.frameCount)"))
            }
            let noneStr = L("无", "None")
            if norm(iA.cameraModel) != norm(iB.cameraModel) {
                let cA = norm(iA.cameraModel).isEmpty ? noneStr : norm(iA.cameraModel)
                let cB = norm(iB.cameraModel).isEmpty ? noneStr : norm(iB.cameraModel)
                out.append(L("拍摄设备不同：\(leftLabel) \(cA) vs \(rightLabel) \(cB)", "Camera differs: \(leftLabel) \(cA) vs \(rightLabel) \(cB)"))
            }
            if norm(iA.software) != norm(iB.software) {
                let sA = norm(iA.software).isEmpty ? noneStr : norm(iA.software)
                let sB = norm(iB.software).isEmpty ? noneStr : norm(iB.software)
                out.append(L("处理软件不同：\(leftLabel) \(sA) vs \(rightLabel) \(sB)", "Software differs: \(leftLabel) \(sA) vs \(rightLabel) \(sB)"))
            }
        }

        // 7. PDF 页数 & 来源扩展属性
        if let pA = left.pdfPageCount, let pB = right.pdfPageCount, pA != pB {
            out.append(L("PDF 页数不同：\(leftLabel) \(pA) 页 vs \(rightLabel) \(pB) 页", "PDF page count differs: \(leftLabel) \(pA) vs \(rightLabel) \(pB)"))
        }
        if norm(left.deviceSummary) != norm(right.deviceSummary) {
            let noneStr = L("无", "None")
            let dA = norm(left.deviceSummary)
            let dB = norm(right.deviceSummary)
            if !dA.isEmpty || !dB.isEmpty {
                out.append(L("设备信息不同：\(leftLabel) \(dA.isEmpty ? noneStr : dA) vs \(rightLabel) \(dB.isEmpty ? noneStr : dB)", "Device differs: \(leftLabel) \(dA.isEmpty ? noneStr : dA) vs \(rightLabel) \(dB.isEmpty ? noneStr : dB)"))
            }
        }
        let wfA = left.extendedInfo?.whereFroms.first ?? ""
        let wfB = right.extendedInfo?.whereFroms.first ?? ""
        if wfA != wfB && (!wfA.isEmpty || !wfB.isEmpty) {
            let noneStr = L("无", "None")
            out.append(L("下载来源不同：\(leftLabel) \(wfA.isEmpty ? noneStr : wfA) vs \(rightLabel) \(wfB.isEmpty ? noneStr : wfB)", "Download source differs: \(leftLabel) \(wfA.isEmpty ? noneStr : wfA) vs \(rightLabel) \(wfB.isEmpty ? noneStr : wfB)"))
        }

        return out
    }

    /// 逐项生成左右分栏的深度媒体与扩展属性对比行（支持高画质/高码率/高帧率/高色深自动绿色高亮、编码/封装/设备差异橙色高亮）
    public static func buildDeepMediaDiffRows(
        left: DeepMediaInspection,
        right: DeepMediaInspection
    ) -> (rows: [FileConflictDiffRow], notes: [String]) {
        var rows: [FileConflictDiffRow] = []
        var notes: [String] = []

        func norm(_ s: String?) -> String {
            (s ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        }

        func fmtMediaDuration(_ sec: Double) -> String {
            let total = Int(sec.rounded())
            let h = total / 3600
            let m = (total % 3600) / 60
            let s = total % 60
            if h > 0 { return String(format: "%d:%02d:%02d", h, m, s) }
            return String(format: "%d:%02d", m, s)
        }

        func parseLeadingNumber(_ text: String) -> Double? {
            let cleaned = text.trimmingCharacters(in: .whitespacesAndNewlines)
            var numStr = ""
            var sawDot = false
            for ch in cleaned {
                if ch.isNumber {
                    numStr.append(ch)
                } else if ch == "." && !sawDot {
                    sawDot = true
                    numStr.append(ch)
                } else if !numStr.isEmpty {
                    break
                }
            }
            return Double(numStr)
        }

        // 1. 容器封装
        let cfA = norm(left.containerFormat)
        let cfB = norm(right.containerFormat)
        if !cfA.isEmpty && !cfB.isEmpty && cfA != cfB {
            rows.append(FileConflictDiffRow(
                attribute: L("容器封装", "Container"),
                leftValue: cfA,
                rightValue: cfB,
                highlight: .neutralDifferent
            ))
        }

        // 2. 轨道数量
        if left.videoStreams.count != right.videoStreams.count {
            let hl: FileConflictRowHighlight = left.videoStreams.count > right.videoStreams.count ? .leftBetter : .rightBetter
            let diff = abs(left.videoStreams.count - right.videoStreams.count)
            let trackUnit = L("轨", "tracks")
            rows.append(FileConflictDiffRow(
                attribute: L("视频轨数", "Video Tracks"),
                leftValue: "\(left.videoStreams.count) \(trackUnit)",
                rightValue: "\(right.videoStreams.count) \(trackUnit)",
                leftBadge: hl == .leftBetter ? "+\(diff) \(trackUnit)" : nil,
                rightBadge: hl == .rightBetter ? "+\(diff) \(trackUnit)" : nil,
                highlight: hl
            ))
        }
        if left.audioStreams.count != right.audioStreams.count {
            let hl: FileConflictRowHighlight = left.audioStreams.count > right.audioStreams.count ? .leftBetter : .rightBetter
            let diff = abs(left.audioStreams.count - right.audioStreams.count)
            let trackUnit = L("轨", "tracks")
            rows.append(FileConflictDiffRow(
                attribute: L("音频轨数", "Audio Tracks"),
                leftValue: "\(left.audioStreams.count) \(trackUnit)",
                rightValue: "\(right.audioStreams.count) \(trackUnit)",
                leftBadge: hl == .leftBetter ? "+\(diff) \(trackUnit)" : nil,
                rightBadge: hl == .rightBetter ? "+\(diff) \(trackUnit)" : nil,
                highlight: hl
            ))
        }
        if left.subtitleStreams.count != right.subtitleStreams.count {
            let hl: FileConflictRowHighlight = left.subtitleStreams.count > right.subtitleStreams.count ? .leftBetter : .rightBetter
            let diff = abs(left.subtitleStreams.count - right.subtitleStreams.count)
            rows.append(FileConflictDiffRow(
                attribute: L("字幕轨数", "Subtitle Tracks"),
                leftValue: "\(left.subtitleStreams.count) \(L("轨", "tracks"))",
                rightValue: "\(right.subtitleStreams.count) \(L("轨", "tracks"))",
                leftBadge: hl == .leftBetter ? "+\(diff) \(L("轨", "tracks"))" : nil,
                rightBadge: hl == .rightBetter ? "+\(diff) \(L("轨", "tracks"))" : nil,
                highlight: hl
            ))
        }

        var codecOrBitrateDiffers = false

        // 3. 主视频流深度属性
        if let vA = left.videoStreams.first, let vB = right.videoStreams.first {
            func videoCodecDesc(_ v: DeepMediaInspection.VideoStream) -> String {
                var parts: [String] = [norm(v.codecName)]
                let tag = norm(v.codecTag)
                if !tag.isEmpty { parts.append("[\(tag)]") }
                let prof = norm(v.profileLevel)
                if !prof.isEmpty { parts.append(prof) }
                return parts.filter { !$0.isEmpty }.joined(separator: " ")
            }
            let vcA = videoCodecDesc(vA)
            let vcB = videoCodecDesc(vB)
            if vcA != vcB {
                codecOrBitrateDiffers = true
                rows.append(FileConflictDiffRow(
                    attribute: L("视频编码", "Video Codec"),
                    leftValue: vcA,
                    rightValue: vcB,
                    highlight: .neutralDifferent
                ))
            }
            if vA.width != vB.width || vA.height != vB.height {
                let arA = norm(vA.aspectRatio).isEmpty ? "" : " (\(vA.aspectRatio))"
                let arB = norm(vB.aspectRatio).isEmpty ? "" : " (\(vB.aspectRatio))"
                let pxA = vA.width * vA.height
                let pxB = vB.width * vB.height
                let hl: FileConflictRowHighlight = pxA > pxB ? .leftBetter : (pxB > pxA ? .rightBetter : .neutralDifferent)
                rows.append(FileConflictDiffRow(
                    attribute: L("视频分辨率", "Video Resolution"),
                    leftValue: "\(vA.width)×\(vA.height)\(arA)",
                    rightValue: "\(vB.width)×\(vB.height)\(arB)",
                    leftBadge: hl == .leftBetter ? L("更高清", "Higher Res") : nil,
                    rightBadge: hl == .rightBetter ? L("更高清", "Higher Res") : nil,
                    highlight: hl
                ))
            }
            let fpsA = norm(vA.frameRate)
            let fpsB = norm(vB.frameRate)
            if !fpsA.isEmpty && !fpsB.isEmpty && fpsA != fpsB {
                let nA = parseLeadingNumber(fpsA) ?? 0
                let nB = parseLeadingNumber(fpsB) ?? 0
                let hl: FileConflictRowHighlight = (nA > 0 && nB > 0 && abs(nA - nB) > 0.01) ? (nA > nB ? .leftBetter : .rightBetter) : .neutralDifferent
                rows.append(FileConflictDiffRow(
                    attribute: L("视频帧率", "Frame Rate"),
                    leftValue: fpsA,
                    rightValue: fpsB,
                    leftBadge: hl == .leftBetter ? L("更流畅", "Higher FPS") : nil,
                    rightBadge: hl == .rightBetter ? L("更流畅", "Higher FPS") : nil,
                    highlight: hl
                ))
            }
            if let brA = vA.bitRateKbps, let brB = vB.bitRateKbps, brA != brB {
                codecOrBitrateDiffers = true
                let hl: FileConflictRowHighlight = brA > brB ? .leftBetter : .rightBetter
                let diff = abs(brA - brB)
                rows.append(FileConflictDiffRow(
                    attribute: L("视频码率", "Video Bitrate"),
                    leftValue: "\(brA) kb/s",
                    rightValue: "\(brB) kb/s",
                    leftBadge: hl == .leftBetter ? "+\(diff) kb/s" : nil,
                    rightBadge: hl == .rightBetter ? "+\(diff) kb/s" : nil,
                    highlight: hl
                ))
            }
            func colorDesc(_ v: DeepMediaInspection.VideoStream) -> String {
                var items: [String] = []
                if !norm(v.pixelFormat).isEmpty { items.append(v.pixelFormat) }
                if !norm(v.chromaSubsampling).isEmpty { items.append(v.chromaSubsampling) }
                if v.bitDepth > 0 { items.append("\(v.bitDepth)-bit") }
                if !norm(v.colorPrimaries).isEmpty { items.append(v.colorPrimaries) }
                if !norm(v.colorTransfer).isEmpty && v.colorTransfer != v.colorPrimaries { items.append(v.colorTransfer) }
                if !norm(v.colorRange).isEmpty { items.append(v.colorRange) }
                return items.joined(separator: " / ")
            }
            let colA = colorDesc(vA)
            let colB = colorDesc(vB)
            if !colA.isEmpty && !colB.isEmpty && colA != colB {
                let hl: FileConflictRowHighlight
                if vA.bitDepth > 0 && vB.bitDepth > 0 && vA.bitDepth != vB.bitDepth {
                    hl = vA.bitDepth > vB.bitDepth ? .leftBetter : .rightBetter
                } else {
                    hl = .neutralDifferent
                }
                rows.append(FileConflictDiffRow(
                    attribute: L("色彩 / 位深", "Color / Bit Depth"),
                    leftValue: colA,
                    rightValue: colB,
                    leftBadge: hl == .leftBetter ? L("高色深", "Higher Bit Depth") : nil,
                    rightBadge: hl == .rightBetter ? L("高色深", "Higher Bit Depth") : nil,
                    highlight: hl
                ))
            }
        }

        // 4. 总码率与时长
        if let obA = left.overallBitRateKbps, let obB = right.overallBitRateKbps, obA != obB {
            codecOrBitrateDiffers = true
            let hl: FileConflictRowHighlight = obA > obB ? .leftBetter : .rightBetter
            let diff = abs(obA - obB)
            rows.append(FileConflictDiffRow(
                attribute: L("总码率", "Overall Bitrate"),
                leftValue: "\(obA) kb/s",
                rightValue: "\(obB) kb/s",
                leftBadge: hl == .leftBetter ? "+\(diff) kb/s" : nil,
                rightBadge: hl == .rightBetter ? "+\(diff) kb/s" : nil,
                highlight: hl
            ))
        }
        if let dA = left.durationSeconds, let dB = right.durationSeconds {
            if abs(dA - dB) >= 0.5 {
                let hl: FileConflictRowHighlight = dA > dB ? .leftBetter : .rightBetter
                rows.append(FileConflictDiffRow(
                    attribute: L("视频时长", "Duration"),
                    leftValue: fmtMediaDuration(dA),
                    rightValue: fmtMediaDuration(dB),
                    leftBadge: hl == .leftBetter ? L("更长", "Longer") : nil,
                    rightBadge: hl == .rightBetter ? L("更长", "Longer") : nil,
                    highlight: hl
                ))
            } else if codecOrBitrateDiffers {
                notes.append(L("时长一致（\(fmtMediaDuration(dA))），仅编码或码率不同，极可能为同源重编码版本", "Same duration (\(fmtMediaDuration(dA))), differs only in codec/bitrate; likely re-encoded from same source"))
            }
        }

        // 5. 主音频流深度属性
        if let aA = left.audioStreams.first, let aB = right.audioStreams.first {
            let acA = norm(aA.codecName)
            let acB = norm(aB.codecName)
            if acA != acB {
                rows.append(FileConflictDiffRow(
                    attribute: L("音频编码", "Audio Codec"),
                    leftValue: acA,
                    rightValue: acB,
                    highlight: .neutralDifferent
                ))
            }
            if aA.channels != aB.channels || norm(aA.channelLayout) != norm(aB.channelLayout) {
                let chA = norm(aA.channelLayout).isEmpty ? "\(aA.channels) ch" : "\(aA.channelLayout) (\(aA.channels) ch)"
                let chB = norm(aB.channelLayout).isEmpty ? "\(aB.channels) ch" : "\(aB.channelLayout) (\(aB.channels) ch)"
                let hl: FileConflictRowHighlight = aA.channels > aB.channels ? .leftBetter : (aB.channels > aA.channels ? .rightBetter : .neutralDifferent)
                rows.append(FileConflictDiffRow(
                    attribute: L("音频声道", "Audio Channels"),
                    leftValue: chA,
                    rightValue: chB,
                    leftBadge: hl == .leftBetter ? L("多声道", "More Channels") : nil,
                    rightBadge: hl == .rightBetter ? L("多声道", "More Channels") : nil,
                    highlight: hl
                ))
            }
            if aA.sampleRateHz != aB.sampleRateHz, aA.sampleRateHz > 0, aB.sampleRateHz > 0 {
                let srA = String(format: "%.1f kHz", Double(aA.sampleRateHz) / 1000.0)
                let srB = String(format: "%.1f kHz", Double(aB.sampleRateHz) / 1000.0)
                let hl: FileConflictRowHighlight = aA.sampleRateHz > aB.sampleRateHz ? .leftBetter : .rightBetter
                rows.append(FileConflictDiffRow(
                    attribute: L("音频采样率", "Sample Rate"),
                    leftValue: srA,
                    rightValue: srB,
                    leftBadge: hl == .leftBetter ? L("高采样", "Higher Sample Rate") : nil,
                    rightBadge: hl == .rightBetter ? L("高采样", "Higher Sample Rate") : nil,
                    highlight: hl
                ))
            }
            if let abrA = aA.bitRateKbps, let abrB = aB.bitRateKbps, abrA != abrB {
                let hl: FileConflictRowHighlight = abrA > abrB ? .leftBetter : .rightBetter
                let diff = abs(abrA - abrB)
                rows.append(FileConflictDiffRow(
                    attribute: L("音频码率", "Audio Bitrate"),
                    leftValue: "\(abrA) kb/s",
                    rightValue: "\(abrB) kb/s",
                    leftBadge: hl == .leftBetter ? "+\(diff) kb/s" : nil,
                    rightBadge: hl == .rightBetter ? "+\(diff) kb/s" : nil,
                    highlight: hl
                ))
            }
        }

        // 6. 图像深度属性
        if let iA = left.imageDetail, let iB = right.imageDetail {
            if norm(iA.colorModel) != norm(iB.colorModel) || norm(iA.colorProfile) != norm(iB.colorProfile) {
                let cpA = [norm(iA.colorModel), norm(iA.colorProfile)].filter { !$0.isEmpty }.joined(separator: " / ")
                let cpB = [norm(iB.colorModel), norm(iB.colorProfile)].filter { !$0.isEmpty }.joined(separator: " / ")
                if !cpA.isEmpty || !cpB.isEmpty {
                    rows.append(FileConflictDiffRow(
                        attribute: L("图像色彩", "Color Profile"),
                        leftValue: cpA.isEmpty ? L("无", "None") : cpA,
                        rightValue: cpB.isEmpty ? L("无", "None") : cpB,
                        highlight: .neutralDifferent
                    ))
                }
            }
            if let bA = iA.bitDepth, let bB = iB.bitDepth, bA != bB {
                let hl: FileConflictRowHighlight = bA > bB ? .leftBetter : .rightBetter
                rows.append(FileConflictDiffRow(
                    attribute: L("图像位深", "Bit Depth"),
                    leftValue: "\(bA)-bit",
                    rightValue: "\(bB)-bit",
                    leftBadge: hl == .leftBetter ? L("高色深", "Higher Bit Depth") : nil,
                    rightBadge: hl == .rightBetter ? L("高色深", "Higher Bit Depth") : nil,
                    highlight: hl
                ))
            }
            if let dpiA = iA.dpi, let dpiB = iB.dpi, dpiA != dpiB {
                let hl: FileConflictRowHighlight = dpiA > dpiB ? .leftBetter : .rightBetter
                rows.append(FileConflictDiffRow(
                    attribute: L("图像 DPI", "Image DPI"),
                    leftValue: "\(dpiA)",
                    rightValue: "\(dpiB)",
                    leftBadge: hl == .leftBetter ? L("更高", "Higher") : nil,
                    rightBadge: hl == .rightBetter ? L("更高", "Higher") : nil,
                    highlight: hl
                ))
            }
            if let alphaA = iA.hasAlpha, let alphaB = iB.hasAlpha, alphaA != alphaB {
                let hl: FileConflictRowHighlight = alphaA ? .leftBetter : .rightBetter
                rows.append(FileConflictDiffRow(
                    attribute: L("透明通道", "Alpha Channel"),
                    leftValue: alphaA ? L("含 Alpha", "Alpha") : L("无 Alpha", "No Alpha"),
                    rightValue: alphaB ? L("含 Alpha", "Alpha") : L("无 Alpha", "No Alpha"),
                    leftBadge: alphaA ? L("透明", "Alpha") : nil,
                    rightBadge: alphaB ? L("透明", "Alpha") : nil,
                    highlight: hl
                ))
            }
            if iA.frameCount != iB.frameCount {
                let hl: FileConflictRowHighlight = iA.frameCount > iB.frameCount ? .leftBetter : .rightBetter
                rows.append(FileConflictDiffRow(
                    attribute: L("图像帧数", "Frame Count"),
                    leftValue: "\(iA.frameCount) \(L("帧", "frames"))",
                    rightValue: "\(iB.frameCount) \(L("帧", "frames"))",
                    leftBadge: hl == .leftBetter ? L("更多", "More") : nil,
                    rightBadge: hl == .rightBetter ? L("更多", "More") : nil,
                    highlight: hl
                ))
            }
            if norm(iA.cameraModel) != norm(iB.cameraModel) {
                rows.append(FileConflictDiffRow(
                    attribute: L("拍摄设备", "Camera"),
                    leftValue: norm(iA.cameraModel).isEmpty ? L("无", "None") : norm(iA.cameraModel),
                    rightValue: norm(iB.cameraModel).isEmpty ? L("无", "None") : norm(iB.cameraModel),
                    highlight: .neutralDifferent
                ))
            }
            if norm(iA.software) != norm(iB.software) {
                rows.append(FileConflictDiffRow(
                    attribute: L("处理软件", "Software"),
                    leftValue: norm(iA.software).isEmpty ? L("无", "None") : norm(iA.software),
                    rightValue: norm(iB.software).isEmpty ? L("无", "None") : norm(iB.software),
                    highlight: .neutralDifferent
                ))
            }
        }

        // 7. PDF 页数 & 来源扩展属性
        if let pA = left.pdfPageCount, let pB = right.pdfPageCount, pA != pB {
            let hl: FileConflictRowHighlight = pA > pB ? .leftBetter : .rightBetter
            let diff = abs(pA - pB)
            rows.append(FileConflictDiffRow(
                attribute: L("PDF 页数", "PDF Pages"),
                leftValue: "\(pA) \(L("页", "pages"))",
                rightValue: "\(pB) \(L("页", "pages"))",
                leftBadge: hl == .leftBetter ? "+\(diff) \(L("页", "pages"))" : nil,
                rightBadge: hl == .rightBetter ? "+\(diff) \(L("页", "pages"))" : nil,
                highlight: hl
            ))
        }
        if norm(left.deviceSummary) != norm(right.deviceSummary) {
            let dA = norm(left.deviceSummary)
            let dB = norm(right.deviceSummary)
            if !dA.isEmpty || !dB.isEmpty {
                rows.append(FileConflictDiffRow(
                    attribute: L("设备信息", "Device Info"),
                    leftValue: dA.isEmpty ? L("无", "None") : dA,
                    rightValue: dB.isEmpty ? L("无", "None") : dB,
                    highlight: .neutralDifferent
                ))
            }
        }
        let wfA = left.extendedInfo?.whereFroms.first ?? ""
        let wfB = right.extendedInfo?.whereFroms.first ?? ""
        if wfA != wfB && (!wfA.isEmpty || !wfB.isEmpty) {
            rows.append(FileConflictDiffRow(
                attribute: L("下载来源", "Source URL"),
                leftValue: wfA.isEmpty ? L("无", "None") : wfA,
                rightValue: wfB.isEmpty ? L("无", "None") : wfB,
                highlight: .neutralDifferent
            ))
        }

        return (rows, notes)
    }

    private static func buildDirectoryComparison(source: URL, existing: URL, leftLabel: String, rightLabel: String) -> (summary: String, preview: String?) {
        let fm = FileManager.default
        var errParts: [String] = []
        let namesA: Set<String>
        do {
            namesA = Set(try fm.contentsOfDirectory(atPath: source.path))
        } catch {
            namesA = []
            errParts.append(L("\(leftLabel)无权限读取目录内容（\(error.localizedDescription)）", "\(leftLabel) has no permission to read directory contents (\(error.localizedDescription))"))
        }
        let namesB: Set<String>
        do {
            namesB = Set(try fm.contentsOfDirectory(atPath: existing.path))
        } catch {
            namesB = []
            errParts.append(L("\(rightLabel)无权限读取目录内容（\(error.localizedDescription)）", "\(rightLabel) has no permission to read directory contents (\(error.localizedDescription))"))
        }
        if !errParts.isEmpty {
            return (L("目录对比受限：" + errParts.joined(separator: "；") + "，无法确认内部文件差异", "Folder comparison restricted: " + errParts.joined(separator: "; ")), nil)
        }
        let onlyA = namesA.subtracting(namesB).sorted()
        let onlyB = namesB.subtracting(namesA).sorted()
        let common = namesA.intersection(namesB).count
        let summary = L("目录对比：\(leftLabel) \(namesA.count) 项 vs \(rightLabel) \(namesB.count) 项 · 同名 \(common) 项，仅\(leftLabel)有 \(onlyA.count) 项，仅\(rightLabel)有 \(onlyB.count) 项", "Folder diff: \(leftLabel) \(namesA.count) items vs \(rightLabel) \(namesB.count) items · \(common) shared, \(onlyA.count) only in \(leftLabel), \(onlyB.count) only in \(rightLabel)")
        var lines: [String] = []
        for n in onlyA.prefix(20) { lines.append("+ \(L("仅\(leftLabel)", "Only in \(leftLabel)")): \(n)") }
        if onlyA.count > 20 { lines.append(L("… 其余 \(onlyA.count - 20) 项仅\(leftLabel)独有", "… \(onlyA.count - 20) more items only in \(leftLabel)")) }
        for n in onlyB.prefix(20) { lines.append("- \(L("仅\(rightLabel)", "Only in \(rightLabel)")): \(n)") }
        if onlyB.count > 20 { lines.append(L("… 其余 \(onlyB.count - 20) 项仅\(rightLabel)独有", "… \(onlyB.count - 20) more items only in \(rightLabel)")) }
        return (summary, lines.isEmpty ? nil : lines.joined(separator: "\n"))
    }

    private static func findFirstDifferingByteOffset(source: URL, existing: URL) -> UInt64? {
        guard let fh1 = try? FileHandle(forReadingFrom: source),
              let fh2 = try? FileHandle(forReadingFrom: existing) else { return nil }
        defer { try? fh1.close(); try? fh2.close() }
        var offset: UInt64 = 0
        let chunkSize = 65536
        while true {
            let d1 = (try? fh1.read(upToCount: chunkSize)) ?? Data()
            let d2 = (try? fh2.read(upToCount: chunkSize)) ?? Data()
            if d1.isEmpty && d2.isEmpty { return nil }
            let minLen = min(d1.count, d2.count)
            for i in 0..<minLen {
                if d1[i] != d2[i] {
                    return offset + UInt64(i)
                }
            }
            if d1.count != d2.count {
                return offset + UInt64(minLen)
            }
            offset += UInt64(minLen)
        }
    }

    public static func formatTextReport(_ comparison: FileConflictComparison, leftTitle: String, rightTitle: String) -> String {
        let df = DateFormatter()
        df.dateFormat = "yyyy-MM-dd HH:mm:ss"
        let fmtSide: (String, FileConflictSideInfo) -> String = { title, info in
            var lines = [
                "[\(title)] \(info.url.lastPathComponent)",
                "  \(L("路径", "Path")): \(info.url.path)",
                "  \(L("大小", "Size")): \(info.isDirectory ? L("文件夹", "Folder") : formatBytes(info.size))"
            ]
            if let dim = info.dimensionsText { lines.append("  \(L("分辨率", "Resolution")): \(dim)") }
            if let m = info.modificationDate { lines.append("  \(L("修改时间", "Modified")): \(df.string(from: m))") }
            if let sha = info.sha256 { lines.append("  SHA-256: \(sha)") }
            return lines.joined(separator: "\n")
        }
        var out = [
            L("=== Prism 双文件对比报告 ===", "=== Prism File Comparison Report ==="),
            fmtSide(leftTitle, comparison.source),
            fmtSide(rightTitle, comparison.existing),
            "",
            L("差异结论:", "Difference Summary:"),
            comparison.differences.map { "• \($0)" }.joined(separator: "\n")
        ]
        if let diff = comparison.textDiffPreview {
            out.append("\n\(L("详细差异:", "Detailed Diff:"))\n\(diff)")
        }
        return out.joined(separator: "\n")
    }

    private static func buildCompactTextDiff(
        source: URL,
        existing: URL,
        leftLabel: String = "源文",
        rightLabel: String = "目标",
        maxPreviewHunks: Int = 8
    ) -> (summary: String, preview: String)? {
        let limit = Int(maxTextDiffBytes)
        guard let fh1 = try? FileHandle(forReadingFrom: source),
              let fh2 = try? FileHandle(forReadingFrom: existing) else { return nil }
        defer { try? fh1.close(); try? fh2.close() }
        guard let srcData = try? fh1.read(upToCount: limit + 1),
              let dstData = try? fh2.read(upToCount: limit + 1),
              srcData.count <= limit, dstData.count <= limit else { return nil }
        // 过滤含 NUL 字节的二进制文件
        if srcData.contains(0) || dstData.contains(0) { return nil }
        guard let srcText = String(data: srcData, encoding: .utf8),
              let dstText = String(data: dstData, encoding: .utf8) else { return nil }

        let srcLines = srcText.components(separatedBy: .newlines)
        let dstLines = dstText.components(separatedBy: .newlines)
        let maxCount = max(srcLines.count, dstLines.count)

        var firstDiffLine: Int? = nil
        var diffLineCount = 0
        var previewLines: [String] = []
        var shownHunks = 0

        for idx in 0..<maxCount {
            let sLine = idx < srcLines.count ? srcLines[idx] : nil
            let dLine = idx < dstLines.count ? dstLines[idx] : nil
            if sLine != dLine {
                if firstDiffLine == nil { firstDiffLine = idx + 1 }
                diffLineCount += 1
                if shownHunks < maxPreviewHunks {
                    shownHunks += 1
                    let lineNo = idx + 1
                    if let d = dLine {
                        let trimmed = d.count > 96 ? String(d.prefix(96)) + "…" : d
                        previewLines.append("L\(lineNo) - \(rightLabel): \(trimmed)")
                    }
                    if let s = sLine {
                        let trimmed = s.count > 96 ? String(s.prefix(96)) + "…" : s
                        previewLines.append("L\(lineNo) + \(leftLabel): \(trimmed)")
                    }
                }
            }
        }

        guard let first = firstDiffLine else {
            return (L("文本内容相同，但换行符或末尾字节存在差异", "Text matches except line endings or trailing bytes"), L("仅换行符（LF/CRLF）或文件尾空白存在差异", "Only line endings (LF/CRLF) or trailing whitespace differ"))
        }
        if diffLineCount > maxPreviewHunks {
            previewLines.append(L("… 其余 \(diffLineCount - maxPreviewHunks) 行差异已省略", "… \(diffLineCount - maxPreviewHunks) more diff lines omitted"))
        }
        let summary = L("文本对比：\(leftLabel) \(srcLines.count) 行 vs \(rightLabel) \(dstLines.count) 行 · 共 \(diffLineCount) 行不同（首处差异在第 \(first) 行）", "Text diff: \(leftLabel) \(srcLines.count) lines vs \(rightLabel) \(dstLines.count) lines · \(diffLineCount) lines differ (first at line \(first))")
        return (summary, previewLines.joined(separator: "\n"))
    }

    public static func formatBytes(_ bytes: Int64) -> String {
        let formatted = ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
        if bytes < 1024 { return formatted }
        return "\(formatted) (\(bytes) B)"
    }

    private static func formatDuration(_ seconds: TimeInterval) -> String {
        let total = Int(seconds.rounded())
        if total < 60 { return L("\(max(1, total)) 秒", "\(max(1, total))s") }
        let mins = total / 60
        if mins < 60 { return L("\(mins) 分钟", "\(mins)m") }
        let hours = mins / 60
        if hours < 24 {
            let remMins = mins % 60
            return remMins > 0 ? L("\(hours) 小时 \(remMins) 分钟", "\(hours)h \(remMins)m") : L("\(hours) 小时", "\(hours)h")
        }
        let days = hours / 24
        let remHours = hours % 24
        return remHours > 0 ? L("\(days) 天 \(remHours) 小时", "\(days)d \(remHours)h") : L("\(days) 天", "\(days)d")
    }
}

/// 单次传输任务的独立暂停/恢复/取消控制器，基于 NSCondition 零忙等阻塞，避免并发传输共享全局状态互相覆盖
private final class TransferTaskControl: @unchecked Sendable {
    private let condition = NSCondition()
    private var paused = false
    private var cancelled = false

    func pause() {
        condition.lock()
        paused = true
        condition.unlock()
    }

    func resume() {
        condition.lock()
        paused = false
        condition.broadcast()
        condition.unlock()
    }

    func cancel() {
        condition.lock()
        cancelled = true
        paused = false
        condition.broadcast()
        condition.unlock()
    }

    /// 若已暂停则阻塞等待直到恢复或取消；返回 true 表示任务已取消
    func waitIfPausedAndCheckCancelled() -> Bool {
        condition.lock()
        defer { condition.unlock() }
        while paused && !cancelled {
            condition.wait()
        }
        return cancelled
    }
}

public final class FileOperationQueue: @unchecked Sendable {
    public static let shared = FileOperationQueue()

    private let lock = NSLock()
    private var cutURLs: Set<URL> = []
    private var cutPasteboardChangeCount: Int = -1
    private var undoStack: [UndoRecord] = []
    private var redoStack: [UndoRecord] = []
    /// 记录每次移至废纸篓的原始位置映射（废纸篓内标准路径 -> 原路径），支持在「废纸篓」视图右键「放回原处」
    private var trashOriginalLocations: [String: URL] = [:]
    private var activeTransfers: [UUID: TransferTaskControl] = [:]
    /// 独立并发 GCD 传输队列：避免 transfer 内部的 NSCondition.wait 阻塞 Swift Concurrency 协作线程池
    private let transferDispatchQueue = DispatchQueue(label: "com.nickel9740.prism.fileops.transfer", qos: .userInitiated, attributes: .concurrent)

    private var progressObservers: [UUID: @Sendable (TransferProgress?) -> Void] = [:]
    private var lastProgress: TransferProgress?

    public var onProgress: ((TransferProgress?) -> Void)?

    private init() {}

    @discardableResult
    public func addProgressObserver(_ observer: @escaping @Sendable (TransferProgress?) -> Void) -> UUID {
        let id = UUID()
        lock.lock()
        progressObservers[id] = observer
        let snapshot = lastProgress
        lock.unlock()
        if let snapshot { observer(snapshot) }
        return id
    }

    public func removeProgressObserver(_ id: UUID) {
        lock.lock()
        progressObservers.removeValue(forKey: id)
        lock.unlock()
    }

    private func broadcastProgress(_ progress: TransferProgress?) {
        lock.lock()
        lastProgress = progress
        let observers = Array(progressObservers.values)
        let legacy = onProgress
        lock.unlock()
        legacy?(progress)
        for obs in observers { obs(progress) }
    }

    public func copyToPasteboard(_ urls: [URL]) {
        guard !urls.isEmpty else { return }
        let pb = NSPasteboard.general
        pb.clearContents()
        pb.writeObjects(urls as [NSURL])
        lock.lock()
        cutURLs.removeAll()
        cutPasteboardChangeCount = -1
        lock.unlock()
    }

    public func cutToPasteboard(_ urls: [URL]) {
        guard !urls.isEmpty else { return }
        let pb = NSPasteboard.general
        pb.clearContents()
        pb.writeObjects(urls as [NSURL])
        lock.lock()
        cutURLs = Set(urls.map { $0.standardizedFileURL })
        cutPasteboardChangeCount = pb.changeCount
        lock.unlock()
    }

    public func isMarkedCut(_ url: URL) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        if cutPasteboardChangeCount != NSPasteboard.general.changeCount {
            cutURLs.removeAll()
            cutPasteboardChangeCount = -1
            return false
        }
        return cutURLs.contains(url.standardizedFileURL)
    }

    public func pasteboardFileURLs() -> (urls: [URL], isCut: Bool) {
        let pb = NSPasteboard.general
        let items = (pb.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL]) ?? []
        lock.lock()
        let isCut = !cutURLs.isEmpty && cutPasteboardChangeCount == pb.changeCount
        lock.unlock()
        return (items, isCut)
    }

    public func clearCutState() {
        lock.lock()
        cutURLs.removeAll()
        cutPasteboardChangeCount = -1
        lock.unlock()
    }

    public func pause() {
        lock.lock()
        let controls = Array(activeTransfers.values)
        let updated = lastProgress.map {
            TransferProgress(taskID: $0.taskID, title: $0.title, completedItems: $0.completedItems, totalItems: $0.totalItems, isPaused: true, isCancelled: $0.isCancelled)
        }
        lock.unlock()
        for ctrl in controls { ctrl.pause() }
        if let updated { broadcastProgress(updated) }
    }

    public func pause(taskID: UUID) {
        lock.lock()
        let ctrl = activeTransfers[taskID]
        let updated = (lastProgress?.taskID == taskID) ? lastProgress.map {
            TransferProgress(taskID: $0.taskID, title: $0.title, completedItems: $0.completedItems, totalItems: $0.totalItems, isPaused: true, isCancelled: $0.isCancelled)
        } : nil
        lock.unlock()
        ctrl?.pause()
        if let updated { broadcastProgress(updated) }
    }

    public func resume() {
        lock.lock()
        let controls = Array(activeTransfers.values)
        let updated = lastProgress.map {
            TransferProgress(taskID: $0.taskID, title: $0.title, completedItems: $0.completedItems, totalItems: $0.totalItems, isPaused: false, isCancelled: $0.isCancelled)
        }
        lock.unlock()
        for ctrl in controls { ctrl.resume() }
        if let updated { broadcastProgress(updated) }
    }

    public func resume(taskID: UUID) {
        lock.lock()
        let ctrl = activeTransfers[taskID]
        let updated = (lastProgress?.taskID == taskID) ? lastProgress.map {
            TransferProgress(taskID: $0.taskID, title: $0.title, completedItems: $0.completedItems, totalItems: $0.totalItems, isPaused: false, isCancelled: $0.isCancelled)
        } : nil
        lock.unlock()
        ctrl?.resume()
        if let updated { broadcastProgress(updated) }
    }

    public func cancelCurrent() {
        lock.lock()
        let controls = Array(activeTransfers.values)
        lock.unlock()
        for ctrl in controls { ctrl.cancel() }
        broadcastProgress(nil)
    }

    public func cancel(taskID: UUID) {
        lock.lock()
        let ctrl = activeTransfers[taskID]
        let shouldClear = (lastProgress?.taskID == taskID && activeTransfers.count <= 1)
        lock.unlock()
        ctrl?.cancel()
        if shouldClear { broadcastProgress(nil) }
    }

    /// 异步版本：在独立并发 GCD 队列执行传输，彻底避免 NSCondition.wait 占用 Swift Concurrency 协作线程池
    public func transferAsync(
        urls: [URL],
        to destinationDir: URL,
        move: Bool,
        conflictResolver: FileConflictResolver? = nil
    ) async throws -> (count: Int, conflicts: [(URL, URL)]) {
        try await withCheckedThrowingContinuation { continuation in
            transferDispatchQueue.async {
                do {
                    var conflicts: [(URL, URL)] = []
                    let count = try self.transfer(
                        urls: urls,
                        to: destinationDir,
                        move: move,
                        conflictResolver: conflictResolver
                    ) { src, dst in
                        conflicts.append((src, dst))
                    }
                    continuation.resume(returning: (count, conflicts))
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        }
    }

    public func recordUndo(_ record: UndoRecord) {
        lock.lock()
        undoStack.append(record)
        if undoStack.count > 100 { undoStack.removeFirst() }
        redoStack.removeAll()
        lock.unlock()
    }

    public var canUndo: Bool {
        lock.lock(); defer { lock.unlock() }
        return !undoStack.isEmpty
    }

    public var canRedo: Bool {
        lock.lock(); defer { lock.unlock() }
        return !redoStack.isEmpty
    }

    public var nextUndoActionTitle: String? {
        lock.lock(); defer { lock.unlock() }
        return undoStack.last?.actionTitle
    }

    public var nextRedoActionTitle: String? {
        lock.lock(); defer { lock.unlock() }
        return redoStack.last?.actionTitle
    }

    public func clearHistory() {
        lock.lock()
        undoStack.removeAll()
        redoStack.removeAll()
        lock.unlock()
    }

    public func performUndo() throws -> String? {
        lock.lock()
        guard let record = undoStack.popLast() else {
            lock.unlock()
            return nil
        }
        lock.unlock()
        do {
            try record.undoAction()
        } catch {
            lock.lock()
            undoStack.append(record)
            lock.unlock()
            throw error
        }
        if record.redoAction != nil {
            lock.lock()
            redoStack.append(record)
            if redoStack.count > 100 { redoStack.removeFirst() }
            lock.unlock()
        }
        return record.actionTitle
    }

    public func performRedo() throws -> String? {
        lock.lock()
        guard let record = redoStack.popLast() else {
            lock.unlock()
            return nil
        }
        lock.unlock()
        guard let redoAction = record.redoAction else { return nil }
        do {
            try redoAction()
        } catch {
            lock.lock()
            redoStack.append(record)
            lock.unlock()
            throw error
        }
        lock.lock()
        undoStack.append(record)
        if undoStack.count > 100 { undoStack.removeFirst() }
        lock.unlock()
        return record.actionTitle
    }

    /// 新建文件夹（自动去重命名并记录 ⌘Z 撤销 / ⇧⌘Z 重做栈；严格拦截 `.` / `..` / `/` / `\0` 路径穿越）
    @discardableResult
    public func createFolder(at parentDir: URL, name: String = "新建文件夹") throws -> URL {
        let fm = FileManager.default
        let clean = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let baseName = clean.isEmpty ? "新建文件夹" : clean
        if baseName == "." || baseName == ".." || baseName.contains("/") || baseName.contains("\0") {
            throw NSError(
                domain: "PrismFileOps",
                code: 400,
                userInfo: [NSLocalizedDescriptionKey: L("非法文件夹名称「\(baseName)」（不得包含路径分隔符或 . / ..）", "Invalid folder name \"\(baseName)\" (cannot contain path separators or . / ..)")]
            )
        }
        let parentStd = parentDir.standardizedFileURL
        let candidate = parentStd.appendingPathComponent(baseName).standardizedFileURL
        guard candidate.deletingLastPathComponent().path == parentStd.path else {
            throw NSError(
                domain: "PrismFileOps",
                code: 400,
                userInfo: [NSLocalizedDescriptionKey: L("非法文件夹路径（越出目标父目录）", "Invalid folder path (escapes target parent directory)")]
            )
        }
        let folderURL = FolderMergeEngine.uniqueDestinationURL(for: candidate)
        try fm.createDirectory(at: folderURL, withIntermediateDirectories: false)
        let title = L("新建文件夹「\(folderURL.lastPathComponent)」", "New Folder \"\(folderURL.lastPathComponent)\"")
        recordUndo(UndoRecord(
            kind: .createFolder,
            actionTitle: title,
            description: title,
            undoAction: {
                let undoFM = FileManager.default
                var st = stat()
                guard lstat(folderURL.path, &st) == 0 else { return }
                if let remaining = try? undoFM.contentsOfDirectory(atPath: folderURL.path), remaining.isEmpty {
                    try undoFM.removeItem(at: folderURL)
                    FileLifecycleCoordinator.shared.emit(.permanentlyDeleted([folderURL]))
                } else {
                    var resulting: NSURL?
                    try undoFM.trashItem(at: folderURL, resultingItemURL: &resulting)
                    if let trashed = resulting as URL? {
                        FileLifecycleCoordinator.shared.emit(.moved(from: folderURL, to: trashed))
                    }
                }
            },
            redoAction: {
                try FileManager.default.createDirectory(at: folderURL, withIntermediateDirectories: true)
            }
        ))
        return folderURL
    }

    /// 新建文件（自动去重命名并记录 ⌘Z 撤销 / ⇧⌘Z 重做栈；Undo 先用 lstat 校验大小防大文件 OOM，Redo 冲突不静默覆写）
    @discardableResult
    public func createFile(at parentDir: URL, name: String, contents: Data = Data()) throws -> URL {
        let clean = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clean.isEmpty, clean != ".", clean != "..", !clean.contains("/") else {
            throw NSError(domain: "com.nickel9740.prism", code: 400, userInfo: [NSLocalizedDescriptionKey: L("文件名不能为空、不能为 . 或 ..，且不能包含斜杠 (/)。", "Filename cannot be empty, . or .., or contain slashes (/).")])
        }
        let fileURL = FolderMergeEngine.uniqueDestinationURL(for: parentDir.appendingPathComponent(clean))
        try contents.write(to: fileURL, options: .atomic)
        let title = L("新建文件「\(fileURL.lastPathComponent)」", "New File \"\(fileURL.lastPathComponent)\"")
        let snapshotData = contents
        recordUndo(UndoRecord(
            kind: .createFile,
            actionTitle: title,
            description: title,
            undoAction: {
                let undoFM = FileManager.default
                var st = stat()
                guard lstat(fileURL.path, &st) == 0 else { return }
                let isReg = (st.st_mode & S_IFMT) == S_IFREG
                if isReg && Int64(st.st_size) == Int64(snapshotData.count),
                   let currentData = try? Data(contentsOf: fileURL),
                   currentData == snapshotData {
                    try undoFM.removeItem(at: fileURL)
                } else {
                    try undoFM.trashItem(at: fileURL, resultingItemURL: nil)
                }
            },
            redoAction: {
                var st = stat()
                if lstat(fileURL.path, &st) == 0 {
                    throw NSError(
                        domain: "com.nickel9740.prism",
                        code: 409,
                        userInfo: [NSLocalizedDescriptionKey: L("重做新建文件失败：「\(fileURL.lastPathComponent)」已存在，已跳过以防覆盖现有文件。", "Redo new file failed: \"\(fileURL.lastPathComponent)\" already exists; skipped to avoid overwriting.")]
                    )
                }
                try snapshotData.write(to: fileURL, options: .atomic)
            }
        ))
        return fileURL
    }

    /// 单项原地重命名（自动记录 ⌘Z 撤销 / ⇧⌘Z 重做栈）
    @discardableResult
    public func renameItem(at url: URL, to newName: String) throws -> URL {
        let trimmed = newName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed != ".", trimmed != "..", !trimmed.contains("/") else {
            throw NSError(domain: "com.nickel9740.prism", code: 400, userInfo: [NSLocalizedDescriptionKey: L("文件名不能为空、不能为 . 或 ..，且不能包含斜杠 (/)。", "Filename cannot be empty, . or .., or contain slashes (/).")])
        }
        let dst = url.deletingLastPathComponent().appendingPathComponent(trimmed)
        if url.standardizedFileURL == dst.standardizedFileURL {
            return url
        }
        let fm = FileManager.default
        if Self.pathExistsNoFollow(dst), url.lastPathComponent.lowercased() != trimmed.lowercased() {
            throw NSError(domain: "com.nickel9740.prism", code: 409, userInfo: [NSLocalizedDescriptionKey: L("目标名称「\(trimmed)」已存在。", "Target name \"\(trimmed)\" already exists.")])
        }
        try fm.moveItem(at: url, to: dst)
        FileLifecycleCoordinator.shared.emit(.moved(from: url, to: dst))
        let oldName = url.lastPathComponent
        let title = L("重命名「\(oldName)」→「\(trimmed)」", "Rename \"\(oldName)\" → \"\(trimmed)\"")
        recordUndo(UndoRecord(
            kind: .rename,
            actionTitle: title,
            description: title,
            undoAction: {
                if FileOperationQueue.pathExistsNoFollow(dst) {
                    try FileManager.default.moveItem(at: dst, to: url)
                    FileLifecycleCoordinator.shared.emit(.moved(from: dst, to: url))
                }
            },
            redoAction: {
                if FileOperationQueue.pathExistsNoFollow(url) {
                    try FileManager.default.moveItem(at: url, to: dst)
                    FileLifecycleCoordinator.shared.emit(.moved(from: url, to: dst))
                }
            }
        ))
        return dst
    }

    /// 用所选项目新建文件夹（原子创建文件夹 + 移入所有选中项 + 单步 ⌘Z 撤销 / ⇧⌘Z 重做）
    @discardableResult
    public func newFolderWithSelection(urls: [URL], in parentDir: URL, folderName: String = "新建文件夹") throws -> URL {
        let fm = FileManager.default
        let cleanName = folderName.trimmingCharacters(in: .whitespacesAndNewlines)
        let baseName = cleanName.isEmpty ? "新建文件夹" : cleanName
        // 复用与 createFolder 相同的严格单段文件名校验，拦截路径穿越与非法分隔符
        guard baseName != ".",
              baseName != "..",
              !baseName.contains("/"),
              !baseName.contains("\\"),
              !baseName.contains("\0") else {
            throw NSError(
                domain: "PrismFileOps",
                code: 400,
                userInfo: [NSLocalizedDescriptionKey: L("非法文件夹名称（不允许 .、..、斜杠或空字符）：\(baseName)", "Invalid folder name (., .., slashes, or NUL not allowed): \(baseName)")]
            )
        }
        let parentStd = parentDir.standardizedFileURL
        let candidate = parentStd.appendingPathComponent(baseName, isDirectory: true).standardizedFileURL
        guard candidate.deletingLastPathComponent().standardizedFileURL == parentStd else {
            throw NSError(
                domain: "PrismFileOps",
                code: 400,
                userInfo: [NSLocalizedDescriptionKey: L("目标路径越出当前目录范围：\(baseName)", "Target path escapes current directory: \(baseName)")]
            )
        }
        let folderURL = FolderMergeEngine.uniqueDestinationURL(for: candidate)
        try fm.createDirectory(at: folderURL, withIntermediateDirectories: false)

        var movedPairs: [(src: URL, dst: URL)] = []
        for src in urls {
            guard src.standardizedFileURL != folderURL.standardizedFileURL else { continue }
            let target = FolderMergeEngine.uniqueDestinationURL(for: folderURL.appendingPathComponent(src.lastPathComponent))
            try safeMove(from: src, to: target)
            movedPairs.append((src, target))
        }

        let pairs = movedPairs
        let title = L("用 \(pairs.count) 项新建文件夹「\(folderURL.lastPathComponent)」", "New Folder \"\(folderURL.lastPathComponent)\" with \(pairs.count) items")
        recordUndo(UndoRecord(
            kind: .move,
            actionTitle: title,
            description: title,
            undoAction: {
                let undoFM = FileManager.default
                for pair in pairs.reversed() {
                    if FileOperationQueue.pathExistsNoFollow(pair.dst) {
                        try undoFM.moveItem(at: pair.dst, to: pair.src)
                        FileLifecycleCoordinator.shared.emit(.moved(from: pair.dst, to: pair.src))
                    }
                }
                if FileOperationQueue.pathExistsNoFollow(folderURL) {
                    if let remaining = try? undoFM.contentsOfDirectory(atPath: folderURL.path), remaining.isEmpty {
                        if (try? undoFM.removeItem(at: folderURL)) != nil {
                            FileLifecycleCoordinator.shared.emit(.permanentlyDeleted([folderURL]))
                        }
                    }
                }
            },
            redoAction: {
                let redoFM = FileManager.default
                if !FileOperationQueue.pathExistsNoFollow(folderURL) {
                    try redoFM.createDirectory(at: folderURL, withIntermediateDirectories: false)
                }
                for pair in pairs {
                    if FileOperationQueue.pathExistsNoFollow(pair.src) {
                        try redoFM.moveItem(at: pair.src, to: pair.dst)
                        FileLifecycleCoordinator.shared.emit(.moved(from: pair.src, to: pair.dst))
                    }
                }
            }
        ))
        PrismSoundService.shared.play(.transferComplete)
        return folderURL
    }

    public static func pathExistsNoFollow(_ url: URL) -> Bool {
        var st = stat()
        return lstat(url.path, &st) == 0
    }

    /// 检查单文件或目录内部是否包含尚未下载到本地的 iCloud 云端占位文件 (SF_DATALESS)
    private static func containsDatalessItem(at url: URL) -> URL? {
        if CloudGuard.isDatalessOrSymlinkTargetDataless(url) { return url }
        var st = stat()
        guard lstat(url.path, &st) == 0, (st.st_mode & S_IFMT) == S_IFDIR else { return nil }
        guard let enumerator = FileManager.default.enumerator(
            at: url,
            includingPropertiesForKeys: nil,
            options: [],
            errorHandler: { _, _ in true }
        ) else { return nil }
        for case let child as URL in enumerator {
            if CloudGuard.isDatalessOrSymlinkTargetDataless(child) {
                return child
            }
        }
        return nil
    }

    /// 批量复制或移动；遇到同名目录冲突时通过回调返回给上层触发可视化 FolderMergeSheet；遇到同名文件冲突时支持通过 conflictResolver 弹窗询问（替换/保留两者/跳过/停止）
    public func transfer(
        urls: [URL],
        to destinationDir: URL,
        move: Bool,
        conflictResolver: FileConflictResolver? = nil,
        onFolderConflict: ((URL, URL) -> Void)? = nil
    ) throws -> Int {
        let fm = FileManager.default
        let transferID = UUID()
        let control = TransferTaskControl()
        lock.lock()
        activeTransfers[transferID] = control
        lock.unlock()
        defer {
            lock.lock()
            activeTransfers.removeValue(forKey: transferID)
            let stillActive = !activeTransfers.isEmpty
            lock.unlock()
            if !stillActive { broadcastProgress(nil) }
        }
        var movedPairs: [(src: URL, dst: URL, trashedSrc: URL?, trashedReplaced: URL?)] = []
        var createdCopies: [(src: URL, dst: URL, trashedReplaced: URL?)] = []
        var trashedDuplicateSources: [(original: URL, trashed: URL)] = []
        var applyAllResolution: FileConflictResolution? = nil
        // 确保批量传输中途出错或取消时，已移动/已复制/已清理子集仍完整入栈支持 ⌘Z 一键回滚
        defer {
            if !movedPairs.isEmpty || !createdCopies.isEmpty || !trashedDuplicateSources.isEmpty {
                let pairs = movedPairs
                let copies = createdCopies
                let dupTrashed = trashedDuplicateSources
                let kind: FileOperationKind = !pairs.isEmpty ? .move : (!copies.isEmpty ? .copy : .trash)
                let totalCount = pairs.count + copies.count + dupTrashed.count
                let title: String
                if !pairs.isEmpty && dupTrashed.isEmpty {
                    title = pairs.count == 1 ? L("移动「\(pairs[0].src.lastPathComponent)」", "Move \"\(pairs[0].src.lastPathComponent)\"") : L("移动 \(pairs.count) 项", "Move \(pairs.count) items")
                } else if !copies.isEmpty && dupTrashed.isEmpty {
                    title = copies.count == 1 ? L("复制「\(copies[0].dst.lastPathComponent)」", "Copy \"\(copies[0].dst.lastPathComponent)\"") : L("复制 \(copies.count) 项", "Copy \(copies.count) items")
                } else if pairs.isEmpty && copies.isEmpty {
                    title = dupTrashed.count == 1 ? L("清理重复源文件「\(dupTrashed[0].original.lastPathComponent)」", "Trash Duplicate Source \"\(dupTrashed[0].original.lastPathComponent)\"") : L("清理 \(dupTrashed.count) 项重复源文件", "Trash \(dupTrashed.count) Duplicate Sources")
                } else {
                    title = move ? L("移动并清理 \(totalCount) 项", "Move & Clean \(totalCount) items") : L("复制并清理 \(totalCount) 项", "Copy & Clean \(totalCount) items")
                }
                final class MutableTransferUndoState: @unchecked Sendable {
                    private let lock = NSLock()
                    private var _pairs: [(src: URL, dst: URL, trashedSrc: URL?, trashedReplaced: URL?, didReplace: Bool)]
                    private var _copies: [(src: URL, dst: URL, trashedReplaced: URL?, didReplace: Bool)]
                    private var _dupTrashed: [(original: URL, trashed: URL)]
                    init(
                        pairs: [(src: URL, dst: URL, trashedSrc: URL?, trashedReplaced: URL?)],
                        copies: [(src: URL, dst: URL, trashedReplaced: URL?)],
                        dupTrashed: [(original: URL, trashed: URL)]
                    ) {
                        self._pairs = pairs.map { ($0.src, $0.dst, $0.trashedSrc, $0.trashedReplaced, $0.trashedReplaced != nil) }
                        self._copies = copies.map { ($0.src, $0.dst, $0.trashedReplaced, $0.trashedReplaced != nil) }
                        self._dupTrashed = dupTrashed
                    }
                    var pairs: [(src: URL, dst: URL, trashedSrc: URL?, trashedReplaced: URL?, didReplace: Bool)] {
                        get { lock.lock(); defer { lock.unlock() }; return _pairs }
                        set { lock.lock(); defer { lock.unlock() }; _pairs = newValue }
                    }
                    var copies: [(src: URL, dst: URL, trashedReplaced: URL?, didReplace: Bool)] {
                        get { lock.lock(); defer { lock.unlock() }; return _copies }
                        set { lock.lock(); defer { lock.unlock() }; _copies = newValue }
                    }
                    var dupTrashed: [(original: URL, trashed: URL)] {
                        get { lock.lock(); defer { lock.unlock() }; return _dupTrashed }
                        set { lock.lock(); defer { lock.unlock() }; _dupTrashed = newValue }
                    }
                }
                let undoState = MutableTransferUndoState(pairs: pairs, copies: copies, dupTrashed: dupTrashed)
                recordUndo(UndoRecord(
                    kind: kind,
                    actionTitle: title,
                    description: title,
                    undoAction: {
                        let undoFM = FileManager.default
                        var updatedPairs = undoState.pairs
                        for i in stride(from: updatedPairs.count - 1, through: 0, by: -1) {
                            let pair = updatedPairs[i]
                            if let trashed = pair.trashedSrc, FileOperationQueue.pathExistsNoFollow(trashed) {
                                try undoFM.moveItem(at: trashed, to: pair.src)
                                FileLifecycleCoordinator.shared.emit(.moved(from: trashed, to: pair.src))
                                if FileOperationQueue.pathExistsNoFollow(pair.dst) {
                                    let backed = try FileOperationQueue.safeTrashOrStageForUndo(pair.dst, fm: undoFM)
                                    updatedPairs[i] = (pair.src, pair.dst, nil, pair.trashedReplaced ?? backed, true)
                                }
                            } else if FileOperationQueue.pathExistsNoFollow(pair.dst) {
                                try FileOperationQueue.shared.safeMove(from: pair.dst, to: pair.src)
                            }
                            if let replaced = pair.trashedReplaced, FileOperationQueue.pathExistsNoFollow(replaced), !FileOperationQueue.pathExistsNoFollow(pair.dst) {
                                try undoFM.moveItem(at: replaced, to: pair.dst)
                                FileLifecycleCoordinator.shared.emit(.moved(from: replaced, to: pair.dst))
                                updatedPairs[i].trashedReplaced = nil
                            }
                        }
                        undoState.pairs = updatedPairs
                        var updatedCopies = undoState.copies
                        for i in stride(from: updatedCopies.count - 1, through: 0, by: -1) {
                            let pair = updatedCopies[i]
                            if FileOperationQueue.pathExistsNoFollow(pair.dst) {
                                _ = try FileOperationQueue.safeTrashOrStageForUndo(pair.dst, fm: undoFM)
                            }
                            if let replaced = pair.trashedReplaced, FileOperationQueue.pathExistsNoFollow(replaced), !FileOperationQueue.pathExistsNoFollow(pair.dst) {
                                try undoFM.moveItem(at: replaced, to: pair.dst)
                                FileLifecycleCoordinator.shared.emit(.moved(from: replaced, to: pair.dst))
                                updatedCopies[i].trashedReplaced = nil
                            }
                        }
                        undoState.copies = updatedCopies
                        let dupTrashed = undoState.dupTrashed
                        for i in stride(from: dupTrashed.count - 1, through: 0, by: -1) {
                            let dup = dupTrashed[i]
                            if FileOperationQueue.pathExistsNoFollow(dup.trashed), !FileOperationQueue.pathExistsNoFollow(dup.original) {
                                try undoFM.moveItem(at: dup.trashed, to: dup.original)
                                FileLifecycleCoordinator.shared.emit(.moved(from: dup.trashed, to: dup.original))
                            }
                        }
                    },
                    redoAction: {
                        let redoFM = FileManager.default
                        var updatedPairs = undoState.pairs
                        defer { undoState.pairs = updatedPairs }
                        for i in 0..<updatedPairs.count {
                            let pair = updatedPairs[i]
                            if FileOperationQueue.pathExistsNoFollow(pair.src) {
                                var newReplaced = pair.trashedReplaced
                                var stagedOldTarget: URL? = nil
                                if FileOperationQueue.pathExistsNoFollow(pair.dst), (pair.didReplace || pair.trashedReplaced != nil) {
                                    let staged = try FileOperationQueue.safeTrashOrStageForUndo(pair.dst, fm: redoFM)
                                    stagedOldTarget = staged
                                    newReplaced = staged
                                }
                                do {
                                    try FileOperationQueue.shared.safeMove(from: pair.src, to: pair.dst)
                                } catch {
                                    if let stagedOldTarget,
                                       FileOperationQueue.pathExistsNoFollow(stagedOldTarget),
                                       !FileOperationQueue.pathExistsNoFollow(pair.dst) {
                                        if (try? redoFM.moveItem(at: stagedOldTarget, to: pair.dst)) != nil {
                                            FileLifecycleCoordinator.shared.emit(.moved(from: stagedOldTarget, to: pair.dst))
                                        }
                                    }
                                    throw error
                                }
                                updatedPairs[i] = (pair.src, pair.dst, nil, newReplaced, pair.didReplace || newReplaced != nil)
                            }
                        }
                        var updatedCopies = undoState.copies
                        defer { undoState.copies = updatedCopies }
                        for i in 0..<updatedCopies.count {
                            let pair = updatedCopies[i]
                            if FileOperationQueue.pathExistsNoFollow(pair.src) {
                                var newReplaced = pair.trashedReplaced
                                var stagedOldTarget: URL? = nil
                                if FileOperationQueue.pathExistsNoFollow(pair.dst), (pair.didReplace || pair.trashedReplaced != nil) {
                                    let staged = try FileOperationQueue.safeTrashOrStageForUndo(pair.dst, fm: redoFM)
                                    stagedOldTarget = staged
                                    newReplaced = staged
                                }
                                if !FileOperationQueue.pathExistsNoFollow(pair.dst) {
                                    do {
                                        try FileOperationQueue.copyItemRespectingNetworkVolume(from: pair.src, to: pair.dst)
                                        FileLifecycleCoordinator.shared.emit(.copied(from: pair.src, to: pair.dst))
                                    } catch {
                                        if let stagedOldTarget,
                                           FileOperationQueue.pathExistsNoFollow(stagedOldTarget),
                                           !FileOperationQueue.pathExistsNoFollow(pair.dst) {
                                            if (try? redoFM.moveItem(at: stagedOldTarget, to: pair.dst)) != nil {
                                                FileLifecycleCoordinator.shared.emit(.moved(from: stagedOldTarget, to: pair.dst))
                                            }
                                        }
                                        throw error
                                    }
                                }
                                updatedCopies[i] = (pair.src, pair.dst, newReplaced, pair.didReplace || newReplaced != nil)
                            }
                        }
                        var updatedDup = undoState.dupTrashed
                        defer { undoState.dupTrashed = updatedDup }
                        for i in 0..<updatedDup.count {
                            let dup = updatedDup[i]
                            if FileOperationQueue.pathExistsNoFollow(dup.original) {
                                let newTrashed = try FileOperationQueue.safeTrashOrStageForUndo(dup.original, fm: redoFM)
                                updatedDup[i] = (dup.original, newTrashed)
                            }
                        }
                    }
                ))
            }
        }

        let destIsNetworkVolume = NetworkVolumeGuard.shared.isNetworkVolume(destinationDir)
        for (index, src) in urls.enumerated() {
            if destIsNetworkVolume && NetworkVolumeGuard.isAppleDoubleOrMacJunkName(src.lastPathComponent) {
                continue
            }
            if control.waitIfPausedAndCheckCancelled() {
                break
            }

            var preSrcSt = stat()
            var preDstDirSt = stat()
            let isSameVolumeMove = move
                && lstat(src.path, &preSrcSt) == 0
                && stat(destinationDir.path, &preDstDirSt) == 0
                && preSrcSt.st_dev == preDstDirSt.st_dev
            if !isSameVolumeMove, let datalessURL = Self.containsDatalessItem(at: src) {
                throw NSError(
                    domain: "PrismFileOps",
                    code: 12,
                    userInfo: [NSLocalizedDescriptionKey: L("「\(datalessURL.lastPathComponent)」是尚未下载到本地的 iCloud 云端占位文件，已跳过以防阻塞传输，请先下载到本地后再操作", "\"\(datalessURL.lastPathComponent)\" is a cloud-only iCloud placeholder; skipped to avoid blocking transfer. Download it first.")]
                )
            }

            broadcastProgress(TransferProgress(
                taskID: transferID,
                title: move ? L("正在移动 \(src.lastPathComponent)", "Moving \(src.lastPathComponent)") : L("正在复制 \(src.lastPathComponent)", "Copying \(src.lastPathComponent)"),
                completedItems: index,
                totalItems: urls.count,
                isPaused: false,
                isCancelled: false
            ))

            let target = destinationDir.appendingPathComponent(src.lastPathComponent)
            if src.standardizedFileURL == target.standardizedFileURL {
                if !move {
                    let unique = FolderMergeEngine.uniqueDestinationURL(for: target)
                    try FileOperationQueue.copyItemRespectingNetworkVolume(from: src, to: unique)
                    FileLifecycleCoordinator.shared.emit(.copied(from: src, to: unique))
                    createdCopies.append((src, unique, nil))
                }
                continue
            }

            var srcSt = stat()
            var dstSt = stat()
            let srcExists = (lstat(src.path, &srcSt) == 0)
            let dstExists = (lstat(target.path, &dstSt) == 0)
            let srcIsDir = srcExists && ((srcSt.st_mode & S_IFMT) == S_IFDIR)
            let dstIsDir = dstExists && ((dstSt.st_mode & S_IFMT) == S_IFDIR)
            if srcIsDir {
                let srcCanon = src.resolvingSymlinksInPath().standardizedFileURL.path.lowercased()
                let dstCanon = destinationDir.resolvingSymlinksInPath().standardizedFileURL.path.lowercased()
                let srcPrefix = srcCanon == "/" ? "/" : srcCanon + "/"
                if dstCanon == srcCanon || dstCanon.hasPrefix(srcPrefix) {
                    throw NSError(
                        domain: "PrismFileOps",
                        code: 400,
                        userInfo: [NSLocalizedDescriptionKey: L("不能将文件夹「\(src.lastPathComponent)」复制或移动到其自身子目录中", "Cannot copy or move folder \"\(src.lastPathComponent)\" into itself or its own subfolder")]
                    )
                }
            }
            if dstExists && srcIsDir && dstIsDir {
                onFolderConflict?(src, target)
                continue
            }

            var finalTarget = target
            var trashedReplaced: URL? = nil
            if dstExists {
                let resolution: FileConflictResolution
                if let cached = applyAllResolution {
                    resolution = cached
                } else if let resolver = conflictResolver {
                    let remaining = max(0, urls.count - index - 1)
                    let choice = resolver(src, target, remaining)
                    resolution = choice.resolution
                    if choice.applyToAll && choice.resolution != .cancel {
                        applyAllResolution = choice.resolution
                    }
                } else {
                    resolution = .keepBoth
                }
                if resolution == .cancel {
                    break
                }
                var isReplaceConflict = false
                switch resolution {
                case .cancel:
                    break
                case .skip:
                    continue
                case .trashSourceKeepDestination:
                    let trashedURL = try Self.safeTrashOrStageForUndo(src, fm: fm)
                    trashedDuplicateSources.append((original: src, trashed: trashedURL))
                    continue
                case .keepBoth:
                    finalTarget = FolderMergeEngine.uniqueDestinationURL(for: target)
                case .replace:
                    if srcIsDir != dstIsDir {
                        throw NSError(
                            domain: "PrismFileOps",
                            code: 409,
                            userInfo: [NSLocalizedDescriptionKey: L("目标位置「\(target.lastPathComponent)」类型不同（文件与文件夹冲突），拒绝直接替换", "Type mismatch at \"\(target.lastPathComponent)\" (file vs folder); replacement refused")]
                        )
                    }
                    isReplaceConflict = true
                    finalTarget = target
                }

                if isReplaceConflict {
                    // 两阶段原子替换：
                    // - 同卷移动：rename 到同目录 stagingURL，失败可原子 rename 回 src
                    // - 跨卷移动或拷贝：第一阶段仅 smartCopyItem 到 stagingURL（源原件不动），待旧目标移走且 stagingURL 彻底就位后，跨卷移动再安全回收 src；任一中间步骤失败仅删 stagingURL，源与原目标 100% 完好
                    let stagingURL = finalTarget.deletingLastPathComponent()
                        .appendingPathComponent(".prism_replace_\(UUID().uuidString)_\(finalTarget.lastPathComponent)")
                    let sameVolForMove: Bool = {
                        guard move else { return false }
                        let srcVol = try? src.resourceValues(forKeys: [.volumeIdentifierKey]).volumeIdentifier as? NSObject
                        let dstVol = try? finalTarget.deletingLastPathComponent().resourceValues(forKeys: [.volumeIdentifierKey]).volumeIdentifier as? NSObject
                        if let s = srcVol, let d = dstVol { return s.isEqual(d) }
                        return false
                    }()
                    do {
                        if move && sameVolForMove {
                            try fm.moveItem(at: src, to: stagingURL)
                        } else {
                            try FileOperationQueue.copyItemRespectingNetworkVolume(from: src, to: stagingURL)
                            // 跨卷移动替换前先对 stagingURL 做完整性校验（单文件 SHA-256 / 目录树完整校验），未通过立即清理 staging 并保留源与原目标
                            if move && !sameVolForMove {
                                var verifySt = stat()
                                if lstat(src.path, &verifySt) == 0 {
                                    let fType = verifySt.st_mode & S_IFMT
                                    if fType == S_IFREG {
                                        let h1 = try HashEngine.sha256Stream(url: src)
                                        let h2 = try HashEngine.sha256Stream(url: stagingURL)
                                        guard h1 == h2 else {
                                            throw NSError(domain: "PrismFileOps", code: 10, userInfo: [NSLocalizedDescriptionKey: L("跨盘替换校验失败，已保留源文件与原目标", "Cross-volume replace integrity check failed; source and target preserved")])
                                        }
                                    } else if fType == S_IFDIR {
                                        let ok = try verifyDirectoryTreeIntegrity(srcDir: src, dstDir: stagingURL)
                                        guard ok else {
                                            throw NSError(domain: "PrismFileOps", code: 10, userInfo: [NSLocalizedDescriptionKey: L("跨盘目录替换完整性校验失败，已保留源目录与原目标", "Cross-volume folder replace integrity check failed; source and target preserved")])
                                        }
                                    }
                                }
                            }
                        }
                    } catch {
                        var stTmp = stat()
                        if lstat(stagingURL.path, &stTmp) == 0 {
                            try? fm.removeItem(at: stagingURL)
                        }
                        throw error
                    }

                    let backedUpTarget: URL
                    do {
                        backedUpTarget = try Self.safeTrashOrStageForUndo(finalTarget, fm: fm)
                    } catch {
                        if move && sameVolForMove {
                            try? fm.moveItem(at: stagingURL, to: src)
                        } else {
                            try? fm.removeItem(at: stagingURL)
                        }
                        throw error
                    }

                    do {
                        try fm.moveItem(at: stagingURL, to: finalTarget)
                    } catch {
                        // 最终就位失败：立即恢复原目标，绝不丢失已有数据
                        try? fm.moveItem(at: backedUpTarget, to: finalTarget)
                        if move && sameVolForMove {
                            try? fm.moveItem(at: stagingURL, to: src)
                        } else {
                            try? fm.removeItem(at: stagingURL)
                        }
                        throw error
                    }

                    var stagedTrashedSrc: URL? = nil
                    if move && !sameVolForMove {
                        FileLifecycleCoordinator.shared.emit(.copied(from: src, to: finalTarget))
                        var resultingTrash: NSURL?
                        do {
                            try fm.trashItem(at: src, resultingItemURL: &resultingTrash)
                            if let tURL = resultingTrash as URL? {
                                stagedTrashedSrc = tURL
                                FileLifecycleCoordinator.shared.emit(.moved(from: src, to: tURL))
                            }
                        } catch {
                            // 绝不静默降级为 fm.removeItem 硬删源文件；保留 src 并记录已生成的目标副本（支持撤销恢复旧目标）后抛出非破坏性提示
                            createdCopies.append((src, finalTarget, backedUpTarget))
                            throw NSError(
                                domain: "PrismFileOps",
                                code: 13,
                                userInfo: [NSLocalizedDescriptionKey: L("已安全替换目标「\(finalTarget.lastPathComponent)」，但源卷不支持移入废纸篓，已保留原文件「\(src.lastPathComponent)」以防永久删除（请手动清理源文件）", "Safely replaced \"\(finalTarget.lastPathComponent)\", but source volume does not support Trash; kept \"\(src.lastPathComponent)\" to prevent permanent deletion.")]
                            )
                        }
                    }

                    trashedReplaced = backedUpTarget
                    if move {
                        if sameVolForMove {
                            FileLifecycleCoordinator.shared.emit(.moved(from: src, to: finalTarget))
                        }
                        movedPairs.append((src, finalTarget, stagedTrashedSrc, trashedReplaced))
                    } else {
                        FileLifecycleCoordinator.shared.emit(.copied(from: src, to: finalTarget))
                        createdCopies.append((src, finalTarget, trashedReplaced))
                    }
                    continue
                }
            }

            if move {
                let trashedSrc = try safeMove(from: src, to: finalTarget)
                movedPairs.append((src, finalTarget, trashedSrc, trashedReplaced))
            } else {
                try FileOperationQueue.copyItemRespectingNetworkVolume(from: src, to: finalTarget)
                FileLifecycleCoordinator.shared.emit(.copied(from: src, to: finalTarget))
                createdCopies.append((src, finalTarget, trashedReplaced))
            }
        }

        if move { clearCutState() }
        broadcastProgress(nil)


        let totalDone = movedPairs.count + createdCopies.count + trashedDuplicateSources.count
        if totalDone > 0 {
            PrismSoundService.shared.play(.transferComplete)
        }
        return totalDone
    }

    /// 安全将文件移入废纸篓；当卷/沙盒不支持系统废纸篓（如 NAS/FAT32 或沙盒临时目录）时，回退至临时目录暂存以保障操作成功与 ⌘Z 撤销
    private static func safeTrashOrStageForUndo(_ url: URL, fm: FileManager) throws -> URL {
        var trashedObj: NSURL?
        do {
            try fm.trashItem(at: url, resultingItemURL: &trashedObj)
            if let trashed = trashedObj as URL? {
                FileLifecycleCoordinator.shared.emit(.moved(from: url, to: trashed))
                return trashed
            }
        } catch {
            // fallback below
        }
        let undoDir = fm.temporaryDirectory.appendingPathComponent("PrismReplaceUndo_\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: undoDir, withIntermediateDirectories: true)
        let stagedURL = undoDir.appendingPathComponent(url.lastPathComponent)
        try fm.moveItem(at: url, to: stagedURL)
        FileLifecycleCoordinator.shared.emit(.moved(from: url, to: stagedURL))
        return stagedURL
    }

    /// 跨卷目录完整性校验：递归对比源与目标的普通文件相对路径、体积与 SHA-256，防止跨卷拷贝截断后误删源目录
    private func verifyDirectoryTreeIntegrity(srcDir: URL, dstDir: URL) throws -> Bool {
        let fm = FileManager.default
        let srcRoot = srcDir.resolvingSymlinksInPath().standardizedFileURL.path
        let dstRoot = dstDir.resolvingSymlinksInPath().standardizedFileURL.path
        var enumerationFailed = false
        guard let enumerator = fm.enumerator(
            at: srcDir,
            includingPropertiesForKeys: nil,
            options: [],
            errorHandler: { _, _ in
                enumerationFailed = true
                return false
            }
        ) else { return false }

        var srcRegCount = 0
        for case let srcChild as URL in enumerator {
            var sSt = stat()
            guard lstat(srcChild.path, &sSt) == 0 else { return false }
            let srcPath = srcChild.resolvingSymlinksInPath().standardizedFileURL.path
            let rel: String
            if srcPath.hasPrefix(srcRoot + "/") {
                rel = String(srcPath.dropFirst(srcRoot.count + 1))
            } else {
                let rawRoot = srcDir.standardizedFileURL.path
                let rawPath = srcChild.standardizedFileURL.path
                guard rawPath.hasPrefix(rawRoot + "/") else { return false }
                rel = String(rawPath.dropFirst(rawRoot.count + 1))
            }
            let dstChild = URL(fileURLWithPath: dstRoot).appendingPathComponent(rel)
            var dSt = stat()
            guard lstat(dstChild.path, &dSt) == 0 else { return false }
            let sType = sSt.st_mode & S_IFMT
            let dType = dSt.st_mode & S_IFMT
            guard sType == dType else { return false }
            if sType == S_IFREG {
                srcRegCount += 1
                guard sSt.st_size == dSt.st_size else { return false }
                let h1 = try HashEngine.sha256Stream(url: srcChild)
                let h2 = try HashEngine.sha256Stream(url: dstChild)
                guard h1 == h2 else { return false }
            } else if sType == S_IFLNK {
                // 跨卷移动含软链目录时严格核对软链指向目标一致
                let sDest = try fm.destinationOfSymbolicLink(atPath: srcChild.path)
                let dDest = try fm.destinationOfSymbolicLink(atPath: dstChild.path)
                guard sDest == dDest else { return false }
            }
        }

        var dstRegCount = 0
        var dstEnumerationFailed = false
        guard let dstEnum = fm.enumerator(
            at: dstDir,
            includingPropertiesForKeys: nil,
            options: [],
            errorHandler: { _, _ in
                dstEnumerationFailed = true
                return false
            }
        ) else { return false }
        for case let dstChild as URL in dstEnum {
            var dSt = stat()
            if lstat(dstChild.path, &dSt) == 0 && (dSt.st_mode & S_IFMT) == S_IFREG {
                dstRegCount += 1
            }
        }
        if enumerationFailed || dstEnumerationFailed { return false }
        return srcRegCount == dstRegCount
    }

    @discardableResult
    private func safeMove(from src: URL, to dst: URL) throws -> URL? {
        let fm = FileManager.default
        let srcVol = try? src.resourceValues(forKeys: [.volumeIdentifierKey]).volumeIdentifier as? NSObject
        let dstVol = try? dst.deletingLastPathComponent().resourceValues(forKeys: [.volumeIdentifierKey]).volumeIdentifier as? NSObject
        if let srcVol, let dstVol, srcVol == dstVol {
            try fm.moveItem(at: src, to: dst)
            FileLifecycleCoordinator.shared.emit(.moved(from: src, to: dst))
            return nil
        } else {
            // 跨卷移动：优先 copyfile(3) 完整保留 xattr/标签/星级；目标为网络卷时改走防 Error -36 洁净传输 → 普通文件走流式 SHA-256 校验，目录走递归文件树校验 → 校验通过后移除源文件并同步星级索引
            try FileOperationQueue.copyItemRespectingNetworkVolume(from: src, to: dst)
            var st = stat()
            if lstat(src.path, &st) == 0 {
                let fType = st.st_mode & S_IFMT
                if fType == S_IFREG {
                    let h1 = try HashEngine.sha256Stream(url: src)
                    let h2 = try HashEngine.sha256Stream(url: dst)
                    guard h1 == h2 else {
                        try? fm.removeItem(at: dst)
                        throw NSError(domain: "PrismFileOps", code: 10, userInfo: [NSLocalizedDescriptionKey: L("跨盘移动校验失败，已保留源文件", "Cross-volume move integrity check failed; source preserved")])
                    }
                } else if fType == S_IFDIR {
                    let ok = try verifyDirectoryTreeIntegrity(srcDir: src, dstDir: dst)
                    guard ok else {
                        try? fm.removeItem(at: dst)
                        throw NSError(domain: "PrismFileOps", code: 10, userInfo: [NSLocalizedDescriptionKey: L("跨盘目录移动完整性校验失败，已保留源目录", "Cross-volume folder move integrity check failed; source preserved")])
                    }
                }
            }
            try fm.removeItem(at: src)
            FileLifecycleCoordinator.shared.emit(.moved(from: src, to: dst))
            return nil
        }
    }

    /// 安全移至废纸篓（严格调用系统 FileManager.trashItem，绝不静默永久删除；即使中途某项失败也保证已移入项全部入 ⌘Z 撤销栈）
    @discardableResult
    public func trashItems(_ urls: [URL]) throws -> [URL] {
        let fm = FileManager.default
        var trashed: [(original: URL, trashURL: URL)] = []
        defer {
            recordTrashUndoBatch(trashed)
        }
        for url in urls {
            var resulting: NSURL?
            try fm.trashItem(at: url, resultingItemURL: &resulting)
            if let trashURL = resulting as URL? {
                FileLifecycleCoordinator.shared.emit(.moved(from: url, to: trashURL))
                trashed.append((url, trashURL))
                lock.lock()
                trashOriginalLocations[trashURL.standardizedFileURL.path] = url
                lock.unlock()
            }
        }
        return trashed.map(\.trashURL)
    }

    /// 批量尽力移入废纸篓（单文件失败不中断其余项，已成功移入的条目统一记入 ⌘Z 撤销栈，返回真实成功项与错误列表）
    public func trashItemsBestEffort(_ urls: [URL]) -> (trashedOriginals: [URL], errors: [String]) {
        let fm = FileManager.default
        var trashed: [(original: URL, trashURL: URL)] = []
        var succeededOriginals: [URL] = []
        var errors: [String] = []
        for url in urls {
            var resulting: NSURL?
            do {
                try fm.trashItem(at: url, resultingItemURL: &resulting)
                succeededOriginals.append(url)
                if let trashURL = resulting as URL? {
                    FileLifecycleCoordinator.shared.emit(.moved(from: url, to: trashURL))
                    trashed.append((url, trashURL))
                    lock.lock()
                    trashOriginalLocations[trashURL.standardizedFileURL.path] = url
                    lock.unlock()
                }
            } catch {
                errors.append("\(url.lastPathComponent)：\(error.localizedDescription)")
            }
        }
        recordTrashUndoBatch(trashed)
        return (succeededOriginals, errors)
    }

    private func recordTrashUndoBatch(_ trashed: [(original: URL, trashURL: URL)]) {
        guard !trashed.isEmpty else { return }
        let states = trashed.map { TrashUndoPairState(original: $0.original, trash: $0.trashURL) }
        let title = states.count == 1 ? L("移至废纸篓「\(states[0].snapshot().original.lastPathComponent)」", "Move \"\(states[0].snapshot().original.lastPathComponent)\" to Trash") : L("移至废纸篓 \(states.count) 项", "Move \(states.count) items to Trash")
        recordUndo(UndoRecord(
            kind: .trash,
            actionTitle: title,
            description: title,
            undoAction: {
                for state in states.reversed() {
                    let snap = state.snapshot()
                    var st = stat()
                    if lstat(snap.trash.path, &st) == 0 {
                        let target = FolderMergeEngine.uniqueDestinationURL(for: snap.original)
                        try FileManager.default.moveItem(at: snap.trash, to: target)
                        FileLifecycleCoordinator.shared.emit(.moved(from: snap.trash, to: target))
                        FileOperationQueue.shared.clearRecordedTrashOrigin(for: snap.trash)
                        state.updateOriginal(target)
                    }
                }
            },
            redoAction: {
                let redoFM = FileManager.default
                for state in states {
                    let snap = state.snapshot()
                    var st = stat()
                    if lstat(snap.original.path, &st) == 0 {
                        var resulting: NSURL?
                        try redoFM.trashItem(at: snap.original, resultingItemURL: &resulting)
                        if let newTrash = resulting as URL? {
                            FileLifecycleCoordinator.shared.emit(.moved(from: snap.original, to: newTrash))
                            state.updateTrash(newTrash)
                            FileOperationQueue.shared.recordTrashOrigin(trashURL: newTrash, originalURL: snap.original)
                        }
                    }
                }
            }
        ))
        PrismSoundService.shared.play(.moveToTrash)
    }

    private func recordTrashOrigin(trashURL: URL, originalURL: URL) {
        lock.lock()
        trashOriginalLocations[trashURL.standardizedFileURL.path] = originalURL
        lock.unlock()
    }

    private func clearRecordedTrashOrigin(for trashURL: URL) {
        lock.lock()
        trashOriginalLocations.removeValue(forKey: trashURL.standardizedFileURL.path)
        lock.unlock()
    }

    public func originalURL(forTrashedItem trashURL: URL) -> URL? {
        lock.lock()
        defer { lock.unlock() }
        return trashOriginalLocations[trashURL.standardizedFileURL.path]
    }

    /// 从废纸篓「放回原处」（优先恢复到记录的原目录；若无法得知原目录则提示错误，绝不丢失文件）
    @discardableResult
    public func restoreFromTrash(_ trashURLs: [URL]) throws -> Int {
        let fm = FileManager.default
        var restoredCount = 0
        for trashURL in trashURLs {
            guard Self.pathExistsNoFollow(trashURL) else { continue }
            guard let original = originalURL(forTrashedItem: trashURL) else {
                throw NSError(
                    domain: "PrismFileOps",
                    code: 12,
                    userInfo: [NSLocalizedDescriptionKey: L("未能获取「\(trashURL.lastPathComponent)」的原先位置（可能是本次启动前或其他程序移入的）。你可以直接拖放或剪切粘贴到目标目录。", "Could not determine original location for \"\(trashURL.lastPathComponent)\". Drag or cut-and-paste it to the target folder instead.")]
                )
            }
            let parentDir = original.deletingLastPathComponent()
            if !fm.fileExists(atPath: parentDir.path) {
                try fm.createDirectory(at: parentDir, withIntermediateDirectories: true)
            }
            let target = FolderMergeEngine.uniqueDestinationURL(for: original)
            try fm.moveItem(at: trashURL, to: target)
            FileLifecycleCoordinator.shared.emit(.moved(from: trashURL, to: target))
            clearRecordedTrashOrigin(for: trashURL)
            restoredCount += 1
        }
        if restoredCount > 0 {
            PrismSoundService.shared.play(.transferComplete)
        }
        return restoredCount
    }

    /// 聚合扫描废纸篓的结构化结果（区分「真的为空」与「因 macOS 完全磁盘访问权限受限而无法读取 ~/.Trash」）
    public struct TrashScanResult: Sendable {
        public let items: [FileItem]
        public let permissionDeniedDirs: [URL]

        public init(items: [FileItem], permissionDeniedDirs: [URL]) {
            self.items = items
            self.permissionDeniedDirs = permissionDeniedDirs
        }
    }

    /// 获取本机 ~/.Trash、iCloud 云盘 .Trash 及所有已挂载卷（含外置 SSD / U 盘 / 移动硬盘）的当前用户废纸篓目录
    public static func allTrashDirectoryURLs() -> [URL] {
        let fm = FileManager.default
        var result: [URL] = []
        var seenPaths = Set<String>()

        func appendIfExists(_ candidate: URL) {
            let std = candidate.standardizedFileURL
            let path = std.path
            guard !seenPaths.contains(path) else { return }
            var isDir: ObjCBool = false
            if fm.fileExists(atPath: path, isDirectory: &isDir), isDir.boolValue {
                seenPaths.insert(path)
                result.append(std)
            }
        }

        let homeTrash = fm.urls(for: .trashDirectory, in: .userDomainMask).first
            ?? fm.homeDirectoryForCurrentUser.appendingPathComponent(".Trash", isDirectory: true)
        appendIfExists(homeTrash)

        let iCloudTrash = fm.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Mobile Documents/com~apple~CloudDocs/.Trash", isDirectory: true)
        appendIfExists(iCloudTrash)

        let uid = String(getuid())
        if let volumes = fm.mountedVolumeURLs(includingResourceValuesForKeys: [.volumeNameKey, .volumeIsLocalKey], options: [.skipHiddenVolumes]) {
            for vol in volumes {
                let volPath = vol.standardizedFileURL.path
                if volPath == "/" { continue }
                if let volTrash = try? fm.url(for: .trashDirectory, in: .userDomainMask, appropriateFor: vol, create: false) {
                    appendIfExists(volTrash)
                }
                let directTrashes = vol.appendingPathComponent(".Trashes/\(uid)", isDirectory: true)
                appendIfExists(directTrashes)
            }
        }
        return result
    }

    /// 判断给定路径是否位于本机 ~/.Trash、iCloud .Trash 或任意外置卷 /.Trashes/<uid>/ 内
    public static func isInsideTrash(_ url: URL) -> Bool {
        let path = url.standardizedFileURL.path
        let homeTrashPath = (FileManager.default.urls(for: .trashDirectory, in: .userDomainMask).first
            ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".Trash", isDirectory: true)).standardizedFileURL.path
        if path == homeTrashPath || path.hasPrefix(homeTrashPath + "/") {
            return true
        }
        let iCloudTrashPath = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Mobile Documents/com~apple~CloudDocs/.Trash", isDirectory: true).standardizedFileURL.path
        if path == iCloudTrashPath || path.hasPrefix(iCloudTrashPath + "/") {
            return true
        }
        if path.contains("/.Trashes/") {
            return true
        }
        return false
    }

    /// 返回废纸篓条目的来源卷友好名称（例如「废纸篓」「iCloud 废纸篓」或「ExternalSSD 废纸篓」）
    public static func trashVolumeDisplayName(for url: URL) -> String {
        let path = url.standardizedFileURL.path
        if path.hasPrefix("/Volumes/") {
            let parts = url.standardizedFileURL.pathComponents
            if parts.count >= 3 {
                return L("「\(parts[2])」废纸篓", "\"\(parts[2])\" Trash")
            }
        }
        if path.contains("com~apple~CloudDocs/.Trash") {
            return L("iCloud 废纸篓", "iCloud Trash")
        }
        return L("废纸篓", "Trash")
    }

    /// 聚合读取本机、iCloud 与所有已挂载外置卷的废纸篓内容，并显式报告因 macOS 隐私保护（完全磁盘访问权限）被拒绝读取的目录
    public static func listAllTrashedItemsDetailed() -> TrashScanResult {
        let fm = FileManager.default
        var items: [FileItem] = []
        var denied: [URL] = []
        var seen = Set<String>()

        for dir in allTrashDirectoryURLs() {
            do {
                let entries = try fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil, options: [])
                for entry in entries {
                    let name = entry.lastPathComponent
                    if name == ".DS_Store" { continue }
                    let stdPath = entry.standardizedFileURL.path
                    guard !seen.contains(stdPath) else { continue }
                    seen.insert(stdPath)
                    items.append(FileItem.from(url: entry))
                }
            } catch let error as NSError {
                let isNoPermission: Bool = {
                    if error.domain == NSCocoaErrorDomain && error.code == NSFileReadNoPermissionError { return true }
                    if error.domain == NSPOSIXErrorDomain && (error.code == Int(EPERM) || error.code == Int(EACCES)) { return true }
                    if let underlying = error.userInfo[NSUnderlyingErrorKey] as? NSError,
                       underlying.domain == NSPOSIXErrorDomain,
                       (underlying.code == Int(EPERM) || underlying.code == Int(EACCES)) {
                        return true
                    }
                    return false
                }()
                if isNoPermission {
                    denied.append(dir)
                }
            }
        }
        items.sort { ($0.modificationDate ?? .distantPast) > ($1.modificationDate ?? .distantPast) }
        return TrashScanResult(items: items, permissionDeniedDirs: denied)
    }

    /// 聚合读取本机与所有已挂载外置卷的废纸篓内容，按修改时间倒序排列（刚删除的文件排在最前面）
    public static func listAllTrashedItems() -> [FileItem] {
        listAllTrashedItemsDetailed().items
    }

    /// 跨网络卷复制时自动切换至防 Error -36 洁净传输（跳过 `.DS_Store` / `._*` 污染并关闭 xattr/ACL 拷贝）；本地卷维持完整 copyfile(3) 元数据保真。
    private static func copyItemRespectingNetworkVolume(from src: URL, to dst: URL) throws {
        if NetworkVolumeGuard.shared.isNetworkVolume(dst.deletingLastPathComponent()) {
            try NetworkVolumeGuard.cleanCopyToNetworkVolume(from: src, to: dst)
        } else {
            try CloudGuard.smartCopyItem(from: src, to: dst)
        }
    }

    // MARK: - Native macOS Aliases (⌃⌘A) & User Immutable File Lock (UF_IMMUTABLE)

    /// 生成标准 macOS Finder 替身文件（零依赖 `URL.bookmarkData(.suitableForBookmarkFile)`，自动避让重名并接入 ⌘Z 撤回栈）
    @discardableResult
    public func createFinderAliases(for urls: [URL], in targetDirectory: URL? = nil) throws -> [URL] {
        let fm = FileManager.default
        var createdURLs: [URL] = []
        for url in urls {
            guard fm.fileExists(atPath: url.path), !Self.isInsideTrash(url) else { continue }
            let destDir = targetDirectory ?? url.deletingLastPathComponent()
            guard !Self.isInsideTrash(destDir) else { continue }
            var isDir: ObjCBool = false
            fm.fileExists(atPath: url.path, isDirectory: &isDir)
            let baseName = isDir.boolValue ? url.lastPathComponent : url.deletingPathExtension().lastPathComponent
            let candidate = destDir.appendingPathComponent(L("\(baseName) 替身", "\(baseName) alias"))
            let aliasURL = FolderMergeEngine.uniqueDestinationURL(for: candidate)
            let bookmarkData = try url.bookmarkData(
                options: .suitableForBookmarkFile,
                includingResourceValuesForKeys: nil,
                relativeTo: nil
            )
            try URL.writeBookmarkData(bookmarkData, to: aliasURL)
            createdURLs.append(aliasURL)
        }
        if !createdURLs.isEmpty {
            let snapshot = createdURLs
            recordUndo(UndoRecord(
                kind: .createFile,
                actionTitle: L("制作替身", "Make Alias"),
                description: L("已创建 \(snapshot.count) 个替身", "Created \(snapshot.count) alias(es)"),
                undoAction: {
                    for aliasURL in snapshot where FileManager.default.fileExists(atPath: aliasURL.path) {
                        var trashedURL: NSURL?
                        try FileManager.default.trashItem(at: aliasURL, resultingItemURL: &trashedURL)
                    }
                }
            ))
        }
        return createdURLs
    }

    /// 读取本地文件的系统防误删锁定状态（`URLResourceValues.isUserImmutable` / `UF_IMMUTABLE`）
    public static func isUserImmutable(_ url: URL) -> Bool {
        (try? url.resourceValues(forKeys: [.isUserImmutableKey]).isUserImmutable) ?? false
    }

    /// 批量设置本地文件的系统防误删锁定状态（返回成功数与失败明细，绝不静默吞错）
    @discardableResult
    public static func setUserImmutable(_ locked: Bool, for urls: [URL]) -> (succeeded: Int, failed: [(URL, Error)]) {
        var succeeded = 0
        var failed: [(URL, Error)] = []
        for url in urls {
            var mutableURL = url
            var vals = URLResourceValues()
            vals.isUserImmutable = locked
            do {
                try mutableURL.setResourceValues(vals)
                succeeded += 1
            } catch {
                failed.append((url, error))
            }
        }
        return (succeeded, failed)
    }
}
