import Foundation
import Vision
import ImageIO
import CoreGraphics
import UniformTypeIdentifiers

// MARK: - Data Models (Codable, Sendable, Portable JSON Schema)

public enum SmartOCRAccuracy: String, Codable, Sendable, CaseIterable {
    case accurate = "高清精准（推荐）"
    case fast = "极速模式"
}

public enum SmartClassifyMode: String, Codable, Sendable, CaseIterable {
    case hybrid = "先 B 后 A（混合推荐）"
    case coreOnly = "纯 A 原生视觉（零下载）"
    case zeroShot = "纯 B 零样本（需 Vision Addon）"
}

public enum SmartClassifyRoute: String, Codable, Sendable {
    case aOCR = "A_OCR"
    case aVision = "A_VISION"
    case aTemporal = "A_TEMPORAL"
    case bGPUFast = "B_GPU_FAST"
    case bProtoRescue = "B_PROTO_RESCUE"
    case bZeroShot = "B_ZEROSHOT"
    case hybridAgree = "HYBRID_AGREE"
    case review = "REVIEW"
}

public struct SmartImageFeature: Codable, Sendable {
    public let filename: String
    public let path: String
    public let width: Int
    public let height: Int
    public let sizeBytes: Int64
    public let mtime: Double
    public let ocrText: String
    public let ocrLines: [String]
    public let ocrLineCount: Int
    public let ocrCharCount: Int
    public let classifyLabels: [String: Double]
    public let meanBrightness: Double
    public let meanSaturation: Double
    public let darkPixelRatio: Double
    public let whitePixelRatio: Double
    public let colorStd: Double
    public let edgeDensity: Double
    public let error: String?

    public init(
        filename: String,
        path: String,
        width: Int,
        height: Int,
        sizeBytes: Int64,
        mtime: Double,
        ocrText: String,
        ocrLines: [String],
        ocrLineCount: Int,
        ocrCharCount: Int,
        classifyLabels: [String: Double],
        meanBrightness: Double,
        meanSaturation: Double,
        darkPixelRatio: Double,
        whitePixelRatio: Double,
        colorStd: Double,
        edgeDensity: Double,
        error: String? = nil
    ) {
        self.filename = filename
        self.path = path
        self.width = width
        self.height = height
        self.sizeBytes = sizeBytes
        self.mtime = mtime
        self.ocrText = ocrText
        self.ocrLines = ocrLines
        self.ocrLineCount = ocrLineCount
        self.ocrCharCount = ocrCharCount
        self.classifyLabels = classifyLabels
        self.meanBrightness = meanBrightness
        self.meanSaturation = meanSaturation
        self.darkPixelRatio = darkPixelRatio
        self.whitePixelRatio = whitePixelRatio
        self.colorStd = colorStd
        self.edgeDensity = edgeDensity
        self.error = error
    }
}

public struct SmartClassifyPatternRule: Codable, Sendable, Equatable {
    public var pattern: String
    public var weight: Double
    public var tag: String
    public var matchFilename: Bool

    public init(pattern: String, weight: Double, tag: String, matchFilename: Bool = false) {
        self.pattern = pattern
        self.weight = weight
        self.tag = tag
        self.matchFilename = matchFilename
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.pattern = try c.decode(String.self, forKey: .pattern)
        self.weight = try c.decodeIfPresent(Double.self, forKey: .weight) ?? 6.0
        self.tag = try c.decodeIfPresent(String.self, forKey: .tag) ?? "rule"
        self.matchFilename = try c.decodeIfPresent(Bool.self, forKey: .matchFilename) ?? false
    }
}

public struct SmartClassifyCategoryRule: Codable, Sendable, Equatable {
    public var categoryPath: String
    public var ocrRules: [SmartClassifyPatternRule]
    public var visionLabels: [String: Double]
    public var visionPrompts: [String]
    public var resolutionHints: [[Int]]

    public init(
        categoryPath: String,
        ocrRules: [SmartClassifyPatternRule] = [],
        visionLabels: [String: Double] = [:],
        visionPrompts: [String] = [],
        resolutionHints: [[Int]] = []
    ) {
        self.categoryPath = categoryPath
        self.ocrRules = ocrRules
        self.visionLabels = visionLabels
        self.visionPrompts = visionPrompts
        self.resolutionHints = resolutionHints
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.categoryPath = try c.decode(String.self, forKey: .categoryPath)
        self.ocrRules = try c.decodeIfPresent([SmartClassifyPatternRule].self, forKey: .ocrRules) ?? []
        self.visionLabels = try c.decodeIfPresent([String: Double].self, forKey: .visionLabels) ?? [:]
        self.visionPrompts = try c.decodeIfPresent([String].self, forKey: .visionPrompts) ?? []
        self.resolutionHints = try c.decodeIfPresent([[Int]].self, forKey: .resolutionHints) ?? []
    }
}

public struct SmartClassifyRuleSet: Codable, Sendable, Equatable {
    public var name: String
    public var version: String
    public var reviewCategory: String
    public var temporalWindowSeconds: Double
    public var categories: [SmartClassifyCategoryRule]

    public init(
        name: String,
        version: String = "1.0",
        reviewCategory: String = "06_系统界面与待复核/02_待人工复核",
        temporalWindowSeconds: Double = 300.0,
        categories: [SmartClassifyCategoryRule]
    ) {
        self.name = name
        self.version = version
        self.reviewCategory = reviewCategory
        self.temporalWindowSeconds = temporalWindowSeconds
        self.categories = categories
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.name = try c.decodeIfPresent(String.self, forKey: .name) ?? "自定义智能视觉规则"
        self.version = try c.decodeIfPresent(String.self, forKey: .version) ?? "1.0"
        self.reviewCategory = try c.decodeIfPresent(String.self, forKey: .reviewCategory) ?? "06_系统界面与待复核/02_待人工复核"
        self.temporalWindowSeconds = try c.decodeIfPresent(Double.self, forKey: .temporalWindowSeconds) ?? 300.0
        self.categories = try c.decode([SmartClassifyCategoryRule].self, forKey: .categories)
    }

    /// 内置通用智能分类预设（无需额外下载即可开箱即用，也可由 AI Agent 或用户自定义 JSON 覆盖）
    public static var genericDefault: SmartClassifyRuleSet {
        SmartClassifyRuleSet(
            name: "通用智能视觉预设",
            version: "1.0",
            reviewCategory: "06_系统界面与待复核/02_待人工复核",
            temporalWindowSeconds: 300.0,
            categories: [
                SmartClassifyCategoryRule(
                    categoryPath: "01_游戏截图/01_游戏实机与画面",
                    ocrRules: [
                        SmartClassifyPatternRule(pattern: #"boss\s*fight|health\s*bar|mini\s*map|scoreboard|matchmaking|inventory|quest\s*log|frame\s*rate|game\s*over"#, weight: 10.0, tag: "game_engine"),
                        SmartClassifyPatternRule(pattern: #"(?<!=)\b\d{2,3}\s*fps\b(?!\s*=)|120hz|任务完成|区域：安全|血量|冷却|关卡|伤害|击杀|出击|演习|指挥官|管理员|干员|快速破解|装弹|蹲伏"#, weight: 5.5, tag: "game_hud")
                    ],
                    visionLabels: ["video_game": 5.5, "gaming": 5.0, "screenshot": 1.0],
                    visionPrompts: ["a video game screenshot with game HUD and 3D graphics"]
                ),
                SmartClassifyCategoryRule(
                    categoryPath: "02_3D建模与创作美术/01_3D建模与渲染",
                    ocrRules: [
                        SmartClassifyPatternRule(pattern: #"viewport|wireframe|shader|rigging|armature|uv\s*map|render\s*engine|scene\s*hierarchy|keyframe"#, weight: 11.0, tag: "3d_tool"),
                        SmartClassifyPatternRule(pattern: #"骨骼|权重|法线|\buv\b|贴图|材质|渲染|形状键|shape\s*key|rigging|armature|shader|mesh|polygon|刚体|穿模"#, weight: 6.5, tag: "3d_term")
                    ],
                    visionLabels: ["computer_graphics": 3.5],
                    visionPrompts: ["3D modeling software viewport with wireframe mesh and scene hierarchy"]
                ),
                SmartClassifyCategoryRule(
                    categoryPath: "02_3D建模与创作美术/02_插画壁纸与设定图",
                    ocrRules: [
                        SmartClassifyPatternRule(pattern: #"立绘|人设|设定图|插画|壁纸|wallpaper|concept\s*art|illustration"#, weight: 9.0, tag: "art_sheet")
                    ],
                    visionLabels: ["illustrations": 5.5, "cartoon": 4.5, "anime": 6.0, "art": 3.5, "drawing": 4.0],
                    visionPrompts: ["anime illustration, character reference sheet, or digital artwork wallpaper"]
                ),
                SmartClassifyCategoryRule(
                    categoryPath: "02_3D建模与创作美术/03_视频播放器截图",
                    ocrRules: [
                        SmartClassifyPatternRule(pattern: #"^(ffplay|mpv|quicktime|vlc|iina)"#, weight: 12.0, tag: "vid_file", matchFilename: true),
                        SmartClassifyPatternRule(pattern: #"vlc\s*media\s*player|iina|quicktime\s+player|potplayer|playback\s+audio\s+video|时间轴|倍速播放"#, weight: 9.5, tag: "vid_ui")
                    ],
                    visionLabels: ["stage": 2.0],
                    visionPrompts: ["a desktop media player window playing a video or music dance clip"]
                ),
                SmartClassifyCategoryRule(
                    categoryPath: "03_文档与学业笔记/01_习题试卷与课件",
                    ocrRules: [
                        SmartClassifyPatternRule(pattern: #"hw\d+|homework|submission|assignment|exam|quiz"#, weight: 11.0, tag: "study_file", matchFilename: true),
                        SmartClassifyPatternRule(pattern: #"your\s+answer\s*is\s*(in)?correct|canvas|blackboard|syllabus|gradebook|submit\s+assignment|points\s+possible|due\s+(date|by)|integral|derivative|theorem|calculus|diffraction|wavelength|electric\s+field|magnetic\s+field|matrix|eigen|微分|积分|定理|习题|作业|试卷"#, weight: 9.5, tag: "study_text")
                    ],
                    visionLabels: ["document": 0.5, "text": 0.4, "diagram": 3.5, "chart": 3.0, "paper": 1.5],
                    visionPrompts: ["a math or physics homework problem, academic document, or course quiz page"]
                ),
                SmartClassifyCategoryRule(
                    categoryPath: "04_系统监控与开发/01_活动监视器与硬件监控",
                    ocrRules: [
                        SmartClassifyPatternRule(pattern: #"activity\s*monitor|all\s*processes|windowserver|physical\s*memory|memory\s*used|swap\s*used|cached\s*files|energy\s*impact|idle\s*wake\s*ups|powermetrics|s\.m\.a\.r\.t\.|smart\s+status|disk\s+smart|disk\s*speed|battery\s*health|活动监视器|内存使用|磁盘读写|功耗"#, weight: 9.5, tag: "sys_monitor")
                    ],
                    visionLabels: ["dashboard": 4.5, "chart": 3.0],
                    visionPrompts: ["macOS Activity Monitor or hardware telemetry dashboard with CPU and memory graphs"]
                ),
                SmartClassifyCategoryRule(
                    categoryPath: "04_系统监控与开发/02_代码终端与开发工具",
                    ocrRules: [
                        SmartClassifyPatternRule(pattern: #"visual\s*studio\s*code|xcode|selection\s+view\s+go\s+run\s+terminal|traceback|syntaxerror|modulenotfounderror|segmentation\s*fault|swiftc|clang|cmake|ffmpeg\b|ffprobe\b|git\s+(status|commit|push|pull|diff|clone)|pip3?\s+install|brew\s+install|uv\s+(run|pip|venv)|docker\s+|localhost:\d+|127\.0\.0\.1|llama-server|ollama\s*serve|zsh\b|bash\b"#, weight: 9.5, tag: "dev_code"),
                        SmartClassifyPatternRule(pattern: #"terminal|console|debugger|workspace|api\s*key|endpoint|http/\d|status\s*code|benchmark|tok/s|latency|控制台|报错|脚本"#, weight: 8.0, tag: "dev_agent")
                    ],
                    visionLabels: ["computer": 2.0],
                    visionPrompts: ["a code editor IDE window or dark terminal console with programming source code"]
                ),
                SmartClassifyCategoryRule(
                    categoryPath: "05_网页社交与AI对话/01_AI聊天与问答",
                    ocrRules: [
                        SmartClassifyPatternRule(pattern: #"chatgpt|claude|anthropic|openai|deepseek|ask\s+gemini|gemini\s*(pro|flash|2\.|3\.|4\.)|doubao|豆包|kimi\b|qwen|通义|智谱|glm|新会话|思考过程|deepthink|system\s+prompt"#, weight: 9.0, tag: "ai_chat")
                    ],
                    visionPrompts: ["an AI chatbot web conversation interface with prompts and assistant responses"]
                ),
                SmartClassifyCategoryRule(
                    categoryPath: "05_网页社交与AI对话/02_网页视频与社交聊天",
                    ocrRules: [
                        SmartClassifyPatternRule(pattern: #"playback|live\s*stream|弹幕|稍后再看|播放量|直播间"#, weight: 9.5, tag: "web_video"),
                        SmartClassifyPatternRule(pattern: #"discord|wechat|微信|\bqq\b(?!\.\.)|telegram|twitter|x\.com|reddit|instagram|gmail|inbox|群聊|私信|消息中心"#, weight: 8.5, tag: "web_social"),
                        SmartClassifyPatternRule(pattern: #"https?://|www\.|\.com/|\.org/|\.edu/|google\s+search"#, weight: 3.5, tag: "web_generic")
                    ],
                    visionLabels: ["webpage": 3.5],
                    visionPrompts: ["a web browser showing a video platform, social media feed, or chat messaging app"]
                ),
                SmartClassifyCategoryRule(
                    categoryPath: "06_系统界面与待复核/01_锁屏桌面与系统界面",
                    ocrRules: [
                        SmartClassifyPatternRule(pattern: #"^lwscreenshot"#, weight: 14.0, tag: "sys_lock_file", matchFilename: true),
                        SmartClassifyPatternRule(pattern: #"touch\s*id\s*or\s*enter\s*password|system\s*settings|macintosh\s*hd|finder\s+file\s+edit\s+view\s+go|系统设置|关于本机|访达|应用程序|存储空间"#, weight: 8.0, tag: "sys_ui")
                    ],
                    visionPrompts: ["macOS desktop wallpaper, lock screen, Finder window, or System Settings dialog"]
                ),
                SmartClassifyCategoryRule(
                    categoryPath: "07_照片与实景/01_照片与人物风景",
                    ocrRules: [],
                    visionLabels: ["outdoor": 5.5, "landscape": 5.5, "nature": 5.0, "sky": 4.0, "mountain": 5.0, "beach": 5.0, "food": 5.5, "animal": 5.5, "cat": 5.5, "dog": 5.5, "people": 4.5, "portrait": 5.0, "architecture": 4.5, "vehicle": 4.5],
                    visionPrompts: ["a real-world photograph of people, pets, food, architecture, or outdoor scenery"]
                )
            ]
        )
    }

    /// 将 AI 规划的规则集与基础规则集安全合并：保留 AI 识别出的新类别，对同名类别增量合并规则，
    /// 并保留未被抽样覆盖的基础类别（防止系统监控/网页视频/AI对话/终端代码等未入样类别被清空）。
    public static func merged(base: SmartClassifyRuleSet, aiGenerated: SmartClassifyRuleSet) -> SmartClassifyRuleSet {
        var baseByPath: [String: SmartClassifyCategoryRule] = [:]
        for cat in base.categories {
            baseByPath[cat.categoryPath] = cat
        }

        var mergedCategories: [SmartClassifyCategoryRule] = []
        var seenPaths = Set<String>()

        for aiCat in aiGenerated.categories {
            let path = aiCat.categoryPath.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !path.isEmpty, !seenPaths.contains(path) else { continue }
            seenPaths.insert(path)

            if let baseCat = baseByPath[path] {
                var ocrRules = aiCat.ocrRules
                var seenPatterns = Set(ocrRules.map { $0.pattern })
                for r in baseCat.ocrRules where !seenPatterns.contains(r.pattern) {
                    seenPatterns.insert(r.pattern)
                    ocrRules.append(r)
                }

                var prompts = aiCat.visionPrompts
                var seenPrompts = Set(prompts.map { $0.lowercased() })
                for p in baseCat.visionPrompts where !seenPrompts.contains(p.lowercased()) {
                    seenPrompts.insert(p.lowercased())
                    prompts.append(p)
                }

                var labels = aiCat.visionLabels
                for (k, v) in baseCat.visionLabels where labels[k] == nil {
                    labels[k] = v
                }

                var hints = aiCat.resolutionHints
                var seenHints = Set(hints.map { $0.map(String.init).joined(separator: "x") })
                for h in baseCat.resolutionHints {
                    let key = h.map(String.init).joined(separator: "x")
                    if !seenHints.contains(key) {
                        seenHints.insert(key)
                        hints.append(h)
                    }
                }

                mergedCategories.append(SmartClassifyCategoryRule(
                    categoryPath: path,
                    ocrRules: ocrRules,
                    visionLabels: labels,
                    visionPrompts: prompts,
                    resolutionHints: hints
                ))
            } else {
                mergedCategories.append(aiCat)
            }
        }

        for baseCat in base.categories where !seenPaths.contains(baseCat.categoryPath) {
            seenPaths.insert(baseCat.categoryPath)
            mergedCategories.append(baseCat)
        }

        let name = aiGenerated.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            ? base.name : aiGenerated.name
        let review = aiGenerated.reviewCategory.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            ? base.reviewCategory : aiGenerated.reviewCategory
        let window = aiGenerated.temporalWindowSeconds > 0
            ? aiGenerated.temporalWindowSeconds : base.temporalWindowSeconds

        return SmartClassifyRuleSet(
            name: name,
            reviewCategory: review,
            temporalWindowSeconds: window,
            categories: mergedCategories
        )
    }
}

public struct SmartClassifyPlanItem: Codable, Sendable, Identifiable {
    public var id: String { sourcePath }
    public let filename: String
    public let sourcePath: String
    public let categoryPath: String
    public let route: SmartClassifyRoute
    public let score: Double
    public let confidence: Double
    public let reason: String
    public let width: Int
    public let height: Int
    public let ocrCharCount: Int

    public init(
        filename: String,
        sourcePath: String,
        categoryPath: String,
        route: SmartClassifyRoute,
        score: Double,
        confidence: Double,
        reason: String,
        width: Int,
        height: Int,
        ocrCharCount: Int
    ) {
        self.filename = filename
        self.sourcePath = sourcePath
        self.categoryPath = categoryPath
        self.route = route
        self.score = score
        self.confidence = confidence
        self.reason = reason
        self.width = width
        self.height = height
        self.ocrCharCount = ocrCharCount
    }
}

public struct SmartClassifyMoveRecord: Codable, Sendable {
    public let src: String
    public let dst: String
    public let category: String
    public let route: String

    public init(src: String, dst: String, category: String, route: String) {
        self.src = src
        self.dst = dst
        self.category = category
        self.route = route
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.src = try c.decode(String.self, forKey: .src)
        self.dst = try c.decode(String.self, forKey: .dst)
        self.category = try c.decodeIfPresent(String.self, forKey: .category) ?? ""
        self.route = try c.decodeIfPresent(String.self, forKey: .route) ?? "legacy"
    }
}

public struct SmartClassifyMoveLog: Codable, Sendable {
    public let createdAt: String
    public let baseDirectory: String
    public let ruleSetName: String
    public let moves: [SmartClassifyMoveRecord]

    enum CodingKeys: String, CodingKey {
        case createdAt, baseDirectory, ruleSetName, moves
        case created_at, base_directory, rule_set_name
    }

    public init(createdAt: String, baseDirectory: String, ruleSetName: String, moves: [SmartClassifyMoveRecord]) {
        self.createdAt = createdAt
        self.baseDirectory = baseDirectory
        self.ruleSetName = ruleSetName
        self.moves = moves
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.createdAt = try c.decodeIfPresent(String.self, forKey: .createdAt)
            ?? c.decodeIfPresent(String.self, forKey: .created_at) ?? ""
        self.baseDirectory = try c.decodeIfPresent(String.self, forKey: .baseDirectory)
            ?? c.decodeIfPresent(String.self, forKey: .base_directory) ?? ""
        self.ruleSetName = try c.decodeIfPresent(String.self, forKey: .ruleSetName)
            ?? c.decodeIfPresent(String.self, forKey: .rule_set_name) ?? ""
        self.moves = try c.decodeIfPresent([SmartClassifyMoveRecord].self, forKey: .moves) ?? []
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(createdAt, forKey: .createdAt)
        try c.encode(baseDirectory, forKey: .baseDirectory)
        try c.encode(ruleSetName, forKey: .ruleSetName)
        try c.encode(moves, forKey: .moves)
    }
}

public struct SmartClassifyExecutionResult: Codable, Sendable {
    public let dryRun: Bool
    public let totalImages: Int
    public let movedCount: Int
    public let reviewCount: Int
    public let categoryCounts: [String: Int]
    public let routeCounts: [String: Int]
    public let reportCSVPath: String?
    public let moveLogPath: String?
    public let elapsedSeconds: Double
}

public struct SmartClassifyUndoResult: Codable, Sendable {
    public let restored: Int
    public let skipped: Int
    public let missing: Int
    public let removedEmptyDirs: Int
}

public struct SmartContactSheetEntry: Codable, Sendable {
    public let index: Int
    public let filename: String
    public let path: String
    public let width: Int
    public let height: Int
    public let topVisionLabels: [String]
    public let ocrPreview: String
}

public struct SmartContactSheetResult: Codable, Sendable {
    public let jpegPath: String
    public let byteSize: Int
    public let totalScannedImages: Int
    public let sampledCount: Int
    public let entries: [SmartContactSheetEntry]
}

public struct SmartFolderVisionSummary: Codable, Sendable {
    public let targetDirectory: String
    public let totalImages: Int
    public let sampledCount: Int
    public let resolutionTop: [[String: Int]]
    public let topVisionLabels: [[String: Int]]
    public let topOCRKeywords: [[String: Int]]
    public let contactSheetPath: String?
    public let contactSheetBytes: Int?
    public let contactSheetEntries: [SmartContactSheetEntry]
    public let visionAddonInstalled: Bool
}

// MARK: - 1. Native In-Process Swift Feature Extractor (Zero Download, Zero Subprocess)

public enum SmartImageFeatureExtractor {
    public static let supportedExtensions: Set<String> = [
        "png", "jpg", "jpeg", "webp", "heic", "heif", "bmp", "tiff", "tif", "gif"
    ]

    /// 列出目标目录顶层所有有效图片文件（先解析符号链接再校验常规文件，避免软链被跳过）
    public static func collectImageURLs(in directory: URL) -> [URL] {
        let fm = FileManager.default
        guard let children = try? fm.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: [.isRegularFileKey, .isSymbolicLinkKey, .contentModificationDateKey],
            options: [.skipsHiddenFiles]
        ) else {
            return []
        }
        var result: [URL] = []
        result.reserveCapacity(children.count)
        for url in children {
            let ext = url.pathExtension.lowercased()
            guard supportedExtensions.contains(ext) else { continue }
            if CloudGuard.isDatalessOrSymlinkTargetDataless(url) { continue }
            let resolved = url.resolvingSymlinksInPath()
            if CloudGuard.isDatalessOrSymlinkTargetDataless(resolved) { continue }
            let vals = try? resolved.resourceValues(forKeys: [.isRegularFileKey])
            if vals?.isRegularFile == true {
                result.append(url)
            }
        }
        return result.sorted { $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedAscending }
    }

    public static func extractSingle(
        url: URL,
        maxPixelSize: Int = 1440,
        ocrAccuracy: SmartOCRAccuracy = .accurate
    ) -> SmartImageFeature {
        autoreleasepool {
            let resolved = url.resolvingSymlinksInPath()
            let attrs = try? FileManager.default.attributesOfItem(atPath: resolved.path)
            let sizeBytes = (attrs?[.size] as? NSNumber)?.int64Value ?? 0
            let mtime = (attrs?[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0

            guard let loaded = loadThumbnail(url: resolved, maxPixel: maxPixelSize) else {
                return SmartImageFeature(
                    filename: url.lastPathComponent,
                    path: url.path,
                    width: 0, height: 0, sizeBytes: sizeBytes, mtime: mtime,
                    ocrText: "", ocrLines: [], ocrLineCount: 0, ocrCharCount: 0,
                    classifyLabels: [:],
                    meanBrightness: 0, meanSaturation: 0, darkPixelRatio: 0, whitePixelRatio: 0, colorStd: 0, edgeDensity: 0,
                    error: "无法解码图片"
                )
            }

            let stats = computePixelStats(cgImage: loaded.cgImage)

            let textReq = VNRecognizeTextRequest()
            textReq.recognitionLevel = (ocrAccuracy == .accurate) ? .accurate : .fast
            textReq.usesLanguageCorrection = false
            textReq.recognitionLanguages = ["zh-Hans", "en-US"]
            textReq.minimumTextHeight = 0.01

            let clsReq = VNClassifyImageRequest()
            let handler = VNImageRequestHandler(cgImage: loaded.cgImage, options: [:])
            var ocrLines: [String] = []
            var labels: [String: Double] = [:]
            var errMsg: String? = nil

            do {
                try handler.perform([textReq, clsReq])
                if let observations = textReq.results {
                    // 按从上到下排序，确保前几行对应窗口标题
                    let sortedObs = observations.sorted { $0.boundingBox.midY > $1.boundingBox.midY }
                    for obs in sortedObs {
                        if let top = obs.topCandidates(1).first {
                            let t = top.string.trimmingCharacters(in: .whitespacesAndNewlines)
                            if !t.isEmpty { ocrLines.append(t) }
                        }
                    }
                }
                if let clsResults = clsReq.results {
                    for obs in clsResults where obs.confidence >= 0.12 {
                        labels[obs.identifier] = Double(obs.confidence)
                        if labels.count >= 12 { break }
                    }
                }
            } catch {
                errMsg = error.localizedDescription
            }

            let joined = ocrLines.joined(separator: "\n")
            return SmartImageFeature(
                filename: url.lastPathComponent,
                path: url.path,
                width: loaded.origW,
                height: loaded.origH,
                sizeBytes: sizeBytes,
                mtime: mtime,
                ocrText: joined,
                ocrLines: ocrLines,
                ocrLineCount: ocrLines.count,
                ocrCharCount: joined.count,
                classifyLabels: labels,
                meanBrightness: stats.bright,
                meanSaturation: stats.sat,
                darkPixelRatio: stats.dark,
                whitePixelRatio: stats.white,
                colorStd: stats.std,
                edgeDensity: stats.edge,
                error: errMsg
            )
        }
    }

    public static func extractBatch(
        urls: [URL],
        maxPixelSize: Int = 1440,
        ocrAccuracy: SmartOCRAccuracy = .accurate,
        concurrency: Int = 4,
        isCancelled: @escaping @Sendable () -> Bool = { false },
        onProgress: (@Sendable (Int, Int, String) -> Void)? = nil,
        onItemCompleted: (@Sendable (SmartImageFeature) -> Void)? = nil
    ) -> [SmartImageFeature] {
        guard !urls.isEmpty else { return [] }
        let total = urls.count
        let slots = max(1, min(concurrency, max(32, ProcessInfo.processInfo.activeProcessorCount * 2)))
        let opQueue = OperationQueue()
        opQueue.name = "com.nickel9740.prism.smartvision.extract"
        opQueue.maxConcurrentOperationCount = slots
        opQueue.qualityOfService = .userInitiated

        final class BatchExtractState: @unchecked Sendable {
            private let lock = NSLock()
            private var output: [SmartImageFeature?]
            private var completed = 0
            init(count: Int) { self.output = Array(repeating: nil, count: count) }
            func store(_ feat: SmartImageFeature, at idx: Int) -> Int {
                lock.lock()
                defer { lock.unlock() }
                output[idx] = feat
                completed += 1
                return completed
            }
            func results() -> [SmartImageFeature] {
                lock.lock()
                defer { lock.unlock() }
                return output.compactMap { $0 }
            }
        }
        let state = BatchExtractState(count: total)

        for (idx, url) in urls.enumerated() {
            if isCancelled() { break }
            opQueue.addOperation {
                if isCancelled() { return }
                let feat = extractSingle(url: url, maxPixelSize: maxPixelSize, ocrAccuracy: ocrAccuracy)
                let doneNow = state.store(feat, at: idx)
                onItemCompleted?(feat)
                onProgress?(doneNow, total, url.lastPathComponent)
            }
        }

        opQueue.waitUntilAllOperationsAreFinished()
        return state.results()
    }

    private static func loadThumbnail(url: URL, maxPixel: Int) -> (cgImage: CGImage, origW: Int, origH: Int)? {
        guard let src = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }
        let props = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any]
        let origW = props?[kCGImagePropertyPixelWidth] as? Int ?? 0
        let origH = props?[kCGImagePropertyPixelHeight] as? Int ?? 0
        let opts: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixel,
            kCGImageSourceShouldCacheImmediately: true
        ]
        guard let img = CGImageSourceCreateThumbnailAtIndex(src, 0, opts as CFDictionary) else {
            return nil
        }
        return (img, origW > 0 ? origW : img.width, origH > 0 ? origH : img.height)
    }

    private static func computePixelStats(cgImage: CGImage) -> (bright: Double, sat: Double, dark: Double, white: Double, std: Double, edge: Double) {
        let w = 96
        let h = 64
        let bytesPerPixel = 4
        let bytesPerRow = w * bytesPerPixel
        var buf = [UInt8](repeating: 0, count: h * bytesPerRow)
        guard let cs = CGColorSpace(name: CGColorSpace.sRGB),
              let ctx = CGContext(
                data: &buf,
                width: w,
                height: h,
                bitsPerComponent: 8,
                bytesPerRow: bytesPerRow,
                space: cs,
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
              ) else {
            return (0, 0, 0, 0, 0, 0)
        }
        ctx.interpolationQuality = .low
        ctx.draw(cgImage, in: CGRect(x: 0, y: 0, width: w, height: h))

        let total = Double(w * h)
        var sumB = 0.0, sumB2 = 0.0, sumS = 0.0
        var darkCount = 0.0, whiteCount = 0.0
        var lum = [Double](repeating: 0, count: w * h)

        for y in 0..<h {
            for x in 0..<w {
                let off = y * bytesPerRow + x * bytesPerPixel
                let r = Double(buf[off]) / 255.0
                let g = Double(buf[off + 1]) / 255.0
                let b = Double(buf[off + 2]) / 255.0
                let l = 0.2126 * r + 0.7152 * g + 0.0722 * b
                let mx = max(r, max(g, b))
                let mn = min(r, min(g, b))
                let s = mx > 0.0001 ? (mx - mn) / mx : 0.0
                lum[y * w + x] = l
                sumB += l
                sumB2 += l * l
                sumS += s
                if l < 0.16 { darkCount += 1 }
                if l > 0.88 && s < 0.12 { whiteCount += 1 }
            }
        }

        var edgeHits = 0.0
        for y in 0..<(h - 1) {
            for x in 0..<(w - 1) {
                let c = lum[y * w + x]
                let gx = abs(lum[y * w + x + 1] - c)
                let gy = abs(lum[(y + 1) * w + x] - c)
                if gx + gy > 0.18 { edgeHits += 1 }
            }
        }
        let meanB = sumB / total
        let variance = max(0, sumB2 / total - meanB * meanB)
        return (
            bright: meanB,
            sat: sumS / total,
            dark: darkCount / total,
            white: whiteCount / total,
            std: sqrt(variance),
            edge: edgeHits / Double((w - 1) * (h - 1))
        )
    }
}

// MARK: - 2. Rule Scorer + Menu-Bar Noise Filter + 300s Temporal Session Smoothing

public enum SmartImageRuleScorer {
    private static let menuNoiseRegex: NSRegularExpression? = try? NSRegularExpression(
        pattern: #"^(file\s+edit\s+view|chrome\s+file\s+edit|bookmarks\s+profiles\s+tab\s+window\s+help|\d+\s*rpm|\d+°c|ac\d+|pwr\s+\d|fri|mon|tue|wed|thu|sat|sun)\b"#,
        options: [.caseInsensitive]
    )

    private struct CompiledCategory {
        let rule: SmartClassifyCategoryRule
        let regexes: [(NSRegularExpression, Double, String, Bool)]
    }

    /// 按顶层 `|` 切分正则分支（尊重 `(...)` 括号嵌套与 `\` 转义）。
    public static func splitTopLevelAlternatives(_ pattern: String) -> [String] {
        var result: [String] = []
        var current = ""
        var parenDepth = 0
        var bracketDepth = 0
        var escaped = false
        for ch in pattern {
            if escaped {
                current.append(ch)
                escaped = false
                continue
            }
            if ch == "\\" {
                current.append(ch)
                escaped = true
                continue
            }
            if ch == "[" && bracketDepth == 0 {
                bracketDepth += 1
                current.append(ch)
                continue
            }
            if ch == "]" && bracketDepth > 0 {
                bracketDepth -= 1
                current.append(ch)
                continue
            }
            if bracketDepth == 0 {
                if ch == "(" {
                    parenDepth += 1
                } else if ch == ")" && parenDepth > 0 {
                    parenDepth -= 1
                } else if ch == "|" && parenDepth == 0 {
                    result.append(current)
                    current = ""
                    continue
                }
            }
            current.append(ch)
        }
        result.append(current)
        return result
    }

    /// 为 1~4 位纯 ASCII 字母/数字/下划线顶层分支（及简单括号分组如 `(UR|SSR)`）自动补齐 `\b...\b` 词边界，
    /// 防止 `UR` 误命中 `your`/`source`/`return`/`current`/`course`/`figure` 等常见英文子串。
    public static func applyShortASCIIWordBoundaries(_ pattern: String) -> String {
        let branches = splitTopLevelAlternatives(pattern)
        let wrapped = branches.map { raw -> String in
            let trimmed = raw.trimmingCharacters(in: .whitespaces)
            guard !trimmed.isEmpty else { return raw }
            if trimmed.hasPrefix("(") && trimmed.hasSuffix(")") && trimmed.count > 2 {
                let inner = String(trimmed.dropFirst().dropLast())
                if !inner.hasPrefix("?") && !inner.contains("(") && !inner.contains(")") {
                    let innerWrapped = applyShortASCIIWordBoundaries(inner)
                    return "(\(innerWrapped))"
                }
            }
            guard trimmed.count <= 4 else { return raw }
            let isPureASCIIWord = trimmed.unicodeScalars.allSatisfy { s in
                (s.value >= 65 && s.value <= 90) ||
                (s.value >= 97 && s.value <= 122) ||
                (s.value >= 48 && s.value <= 57) ||
                s.value == 95
            }
            return isPureASCIIWord ? "\\b\(trimmed)\\b" : raw
        }
        return wrapped.joined(separator: "|")
    }

    /// 防护 ReDoS：线性时间语法扫描拦截超长、反向引用、递归、多段连续通配符与任意嵌套/带分支重复量词组
    public static func isPotentiallyCatastrophicRegex(_ pattern: String) -> Bool {
        if pattern.isEmpty || pattern.count > 4096 { return true }
        // 拦截反向引用、命名反向引用与递归子程序（\1..\9、\k<name>、\g<name>、(?R)、(?0)、(?&name)）
        let dangerousConstructs = #"\\[1-9]|\\k<|\\g<|\(\?(?:R|0|&)"#
        if let re = try? NSRegularExpression(pattern: dangerousConstructs),
           re.firstMatch(in: pattern, range: NSRange(pattern.startIndex..., in: pattern)) != nil {
            return true
        }
        // 拦截 4 段及以上连续贪婪/惰性通配（如 .*.*.*.*X）
        let chainedWildcards = #"(?:\.\*|\.\+)(?:[^|()]*?(?:\.\*|\.\+)){3,}"#
        if let re = try? NSRegularExpression(pattern: chainedWildcards),
           re.firstMatch(in: pattern, range: NSRange(pattern.startIndex..., in: pattern)) != nil {
            return true
        }
        // 平衡括号栈扫描：阻断 ((a+))+$ / (a{1,})+ / (a|a)+$ / (.*)* 等嵌套或分支重复量词，同时放行合法 (?:foo)? 与顶级词表交替
        let chars = Array(pattern)
        struct GroupFrame {
            var hasVariableQuantifier = false
            var hasAlternation = false
        }
        var stack: [GroupFrame] = []
        var inCharClass = false
        var i = 0
        func parseVariableQuantifier(at idx: Int) -> Bool {
            guard idx < chars.count else { return false }
            let c = chars[idx]
            if c == "+" || c == "*" { return true }
            if c == "{" {
                var j = idx + 1
                var hasComma = false
                var digits = ""
                var minVal = ""
                while j < chars.count && chars[j] != "}" {
                    let ch = chars[j]
                    if ch == "," {
                        hasComma = true
                        minVal = digits
                        digits = ""
                    } else if ch.isASCII && ch.isNumber {
                        digits.append(ch)
                    } else {
                        return false
                    }
                    j += 1
                }
                guard j < chars.count && chars[j] == "}" else { return false }
                if hasComma {
                    return digits.isEmpty || digits != minVal
                }
                return (Int(digits) ?? 0) >= 2
            }
            return false
        }
        while i < chars.count {
            let c = chars[i]
            if c == "\\" {
                i += 2
                continue
            }
            if inCharClass {
                if c == "]" { inCharClass = false }
                i += 1
                continue
            }
            if c == "[" {
                inCharClass = true
                i += 1
                continue
            }
            if c == "(" {
                stack.append(GroupFrame())
                i += 1
                continue
            }
            if c == ")" {
                let frame = stack.popLast() ?? GroupFrame()
                let isQuantified = parseVariableQuantifier(at: i + 1)
                if isQuantified && (frame.hasVariableQuantifier || frame.hasAlternation) {
                    return true
                }
                if !stack.isEmpty {
                    if frame.hasVariableQuantifier || isQuantified {
                        stack[stack.count - 1].hasVariableQuantifier = true
                    }
                }
                i += 1
                continue
            }
            if c == "|" && !stack.isEmpty {
                stack[stack.count - 1].hasAlternation = true
            } else if parseVariableQuantifier(at: i) && !stack.isEmpty {
                stack[stack.count - 1].hasVariableQuantifier = true
            }
            i += 1
        }
        return false
    }

    public static func classify(
        features: [SmartImageFeature],
        ruleSet: SmartClassifyRuleSet
    ) -> [SmartClassifyPlanItem] {
        let compiled: [CompiledCategory] = ruleSet.categories.map { cat in
            let regs: [(NSRegularExpression, Double, String, Bool)] = cat.ocrRules.compactMap { r in
                guard !Self.isPotentiallyCatastrophicRegex(r.pattern) else { return nil }
                let effectivePattern = r.matchFilename ? r.pattern : Self.applyShortASCIIWordBoundaries(r.pattern)
                guard effectivePattern.count <= 8192,
                      let re = try? NSRegularExpression(pattern: effectivePattern, options: [.caseInsensitive]) else { return nil }
                return (re, r.weight, r.tag, r.matchFilename)
            }
            return CompiledCategory(rule: cat, regexes: regs)
        }

        var rawItems: [(feature: SmartImageFeature, category: String, route: SmartClassifyRoute, score: Double, confidence: Double, reason: String)] = []
        rawItems.reserveCapacity(features.count)

        for feat in features {
            let scored = scoreSingle(feature: feat, compiled: compiled, reviewCategory: ruleSet.reviewCategory)
            rawItems.append((feat, scored.category, scored.route, scored.score, scored.confidence, scored.reason))
        }

        // 300s 时间会话平滑（救回同分辨率无字/低置信过场截图）
        let window = ruleSet.temporalWindowSeconds
        if window > 0 && rawItems.count > 1 {
            let sortedIndices = rawItems.indices.sorted { rawItems[$0].feature.mtime < rawItems[$1].feature.mtime }
            for pos in 0..<sortedIndices.count {
                let idx = sortedIndices[pos]
                let item = rawItems[idx]
                let needsTemporal = (item.category == ruleSet.reviewCategory) || (item.feature.ocrCharCount < 30 && item.score < 5.0)
                guard needsTemporal, item.feature.mtime > 0, item.feature.width > 0 else { continue }

                var votes: [String: Double] = [:]
                for otherPos in 0..<sortedIndices.count where otherPos != pos {
                    let oIdx = sortedIndices[otherPos]
                    let other = rawItems[oIdx]
                    let dt = abs(other.feature.mtime - item.feature.mtime)
                    if dt > window { continue }
                    guard other.category != ruleSet.reviewCategory,
                          other.score >= 7.0,
                          other.feature.width == item.feature.width,
                          other.feature.height == item.feature.height else { continue }
                    let weight = (1.0 - dt / window) * min(other.score, 14.0)
                    votes[other.category, default: 0] += weight
                }
                if let best = votes.max(by: { $0.value < $1.value }), best.value >= 3.5 {
                    rawItems[idx] = (
                        item.feature,
                        best.key,
                        .aTemporal,
                        max(item.score, 5.2),
                        min(0.82, 0.55 + best.value / 30.0),
                        "时间会话平滑继承（\(Int(window))s 内同分辨率邻居）"
                    )
                }
            }
        }

        return rawItems.map { r in
            SmartClassifyPlanItem(
                filename: r.feature.filename,
                sourcePath: r.feature.path,
                categoryPath: r.category,
                route: r.route,
                score: (r.score * 100).rounded() / 100,
                confidence: (r.confidence * 1000).rounded() / 1000,
                reason: r.reason,
                width: r.feature.width,
                height: r.feature.height,
                ocrCharCount: r.feature.ocrCharCount
            )
        }
    }

    private static func scoreSingle(
        feature: SmartImageFeature,
        compiled: [CompiledCategory],
        reviewCategory: String
    ) -> (category: String, route: SmartClassifyRoute, score: Double, confidence: Double, reason: String) {
        // 1. 剥离 macOS 顶部菜单栏常驻噪点，前 3 行作为窗口标题额外加权
        var cleanLines: [String] = []
        var titleLines: [String] = []
        for (i, line) in feature.ocrLines.enumerated() {
            let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.isEmpty { continue }
            if let noiseRe = menuNoiseRegex {
                let ns = trimmed as NSString
                if noiseRe.firstMatch(in: trimmed, range: NSRange(location: 0, length: ns.length)) != nil {
                    continue
                }
            }
            cleanLines.append(trimmed)
            if i < 3 { titleLines.append(trimmed) }
        }
        let cleanText = cleanLines.joined(separator: "\n")
        let titleText = titleLines.joined(separator: "\n")
        let cleanNS = cleanText as NSString
        let titleNS = titleText as NSString
        let fileNS = feature.filename as NSString

        var bestCat = reviewCategory
        var bestScore = 0.0
        var secondScore = 0.0
        var bestRoute: SmartClassifyRoute = .review
        var bestReasons: [String] = []

        for comp in compiled {
            var ocrScore = 0.0
            var visionScore = 0.0
            var reasons: [String] = []

            for (re, w, tag, matchFile) in comp.regexes {
                if matchFile {
                    if re.firstMatch(in: feature.filename, range: NSRange(location: 0, length: fileNS.length)) != nil {
                        ocrScore += w
                        reasons.append("文件名:\(tag)")
                    }
                } else {
                    if re.firstMatch(in: cleanText, range: NSRange(location: 0, length: cleanNS.length)) != nil {
                        let boosted = (re.firstMatch(in: titleText, range: NSRange(location: 0, length: titleNS.length)) != nil) ? w * 1.35 : w
                        ocrScore += boosted
                        reasons.append("OCR:\(tag)")
                    }
                }
            }

            // 原生 Apple Vision 场景分类标签加权
            for (lbl, w) in comp.rule.visionLabels {
                if let conf = feature.classifyLabels[lbl], conf >= 0.15 {
                    visionScore += w * conf
                    reasons.append("Vision:\(lbl)(\(Int(conf * 100))%)")
                }
            }

            // 分辨率软提示（微弱加分，绝不覆盖强 OCR）
            for res in comp.rule.resolutionHints where res.count == 2 {
                if feature.width == res[0] && feature.height == res[1] {
                    ocrScore += 2.0
                    reasons.append("分辨率提示")
                    break
                }
            }

            let total = ocrScore + visionScore
            if total > bestScore {
                secondScore = bestScore
                bestScore = total
                bestCat = comp.rule.categoryPath
                bestRoute = (ocrScore >= visionScore && ocrScore > 0) ? .aOCR : .aVision
                bestReasons = reasons
            } else if total > secondScore {
                secondScore = total
            }
        }

        if bestScore < 2.8 {
            return (reviewCategory, .review, bestScore, 0.2, "未命中显著文字或场景特征")
        }
        let margin = max(0, bestScore - secondScore)
        let conf = min(0.98, 0.50 + min(bestScore, 14.0) / 35.0 + min(margin, 8.0) / 40.0)
        return (bestCat, bestRoute, bestScore, conf, bestReasons.prefix(3).joined(separator: ", "))
    }
}

// MARK: - 3. Contact Sheet Builder (Strict <= 500 KB Numbered JPEG Grid)

public enum SmartContactSheetBuilder {
    public static func build(
        from imageURLs: [URL],
        sampleCount: Int = 30,
        maxBytes: Int = 500 * 1024,
        outputURL: URL? = nil,
        featuresByPath: [String: SmartImageFeature] = [:]
    ) throws -> SmartContactSheetResult {
        guard !imageURLs.isEmpty else {
            throw NSError(domain: "SmartContactSheetBuilder", code: 1, userInfo: [NSLocalizedDescriptionKey: "目录中未找到可处理的图片文件"])
        }

        // 均匀抽样（若调用方已传入聚类代表图列表，则保留其顺序）
        let targetCount = max(1, min(sampleCount, min(36, imageURLs.count)))
        let sampled: [URL]
        if imageURLs.count <= targetCount {
            sampled = imageURLs
        } else {
            let strideVal = Double(imageURLs.count - 1) / Double(max(1, targetCount - 1))
            var picked: [URL] = []
            picked.reserveCapacity(targetCount)
            for i in 0..<targetCount {
                let idx = min(imageURLs.count - 1, Int((Double(i) * strideVal).rounded()))
                picked.append(imageURLs[idx])
            }
            sampled = picked
        }

        let cols = min(6, max(1, Int(ceil(sqrt(Double(sampled.count))))))
        let rows = Int(ceil(Double(sampled.count) / Double(cols)))

        let destURL = outputURL ?? VisionAddonBridge.newTempContactSheetURL()

        var cellW = 240
        var cellH = 150
        var encodedData = Data()
        var entries: [SmartContactSheetEntry] = []

        // 预先构建元信息条目
        for (idx, url) in sampled.enumerated() {
            let feat = featuresByPath[url.path]
            let topLabels = feat?.classifyLabels.sorted { $0.value > $1.value }.prefix(3).map(\.key) ?? []
            let ocrPrev = String((feat?.ocrText ?? "").replacingOccurrences(of: "\n", with: " ").prefix(80))
            entries.append(SmartContactSheetEntry(
                index: idx + 1,
                filename: url.lastPathComponent,
                path: url.path,
                width: feat?.width ?? 0,
                height: feat?.height ?? 0,
                topVisionLabels: topLabels,
                ocrPreview: ocrPrev
            ))
        }

        // 逐步压缩质量与网格分辨率，严格保证输出 JPEG <= maxBytes (默认 500 KB)
        let scaleSteps: [(Int, Int)] = [(240, 150), (192, 120), (160, 100), (128, 80)]
        let qualitySteps: [CGFloat] = [0.78, 0.65, 0.52, 0.40, 0.30]

        outer: for (cw, ch) in scaleSteps {
            cellW = cw
            cellH = ch
            guard let sheetCG = renderGrid(sampled: sampled, cols: cols, rows: rows, cellW: cellW, cellH: cellH) else { continue }
            for q in qualitySteps {
                if let jpeg = encodeJPEG(cgImage: sheetCG, quality: q) {
                    encodedData = jpeg
                    if jpeg.count <= maxBytes {
                        break outer
                    }
                }
            }
        }

        guard !encodedData.isEmpty else {
            throw NSError(domain: "SmartContactSheetBuilder", code: 2, userInfo: [NSLocalizedDescriptionKey: "生成压缩拼图失败"])
        }
        try encodedData.write(to: destURL, options: .atomic)
        return SmartContactSheetResult(
            jpegPath: destURL.path,
            byteSize: encodedData.count,
            totalScannedImages: imageURLs.count,
            sampledCount: sampled.count,
            entries: entries
        )
    }

    private static func renderGrid(sampled: [URL], cols: Int, rows: Int, cellW: Int, cellH: Int) -> CGImage? {
        let pad = 4
        let canvasW = cols * (cellW + pad) + pad
        let canvasH = rows * (cellH + pad) + pad
        guard let cs = CGColorSpace(name: CGColorSpace.sRGB),
              let ctx = CGContext(
                data: nil,
                width: canvasW,
                height: canvasH,
                bitsPerComponent: 8,
                bytesPerRow: 0,
                space: cs,
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
              ) else { return nil }

        ctx.setFillColor(CGColor(red: 0.08, green: 0.09, blue: 0.11, alpha: 1.0))
        ctx.fill(CGRect(x: 0, y: 0, width: canvasW, height: canvasH))

        for (i, url) in sampled.enumerated() {
            let r = i / cols
            let c = i % cols
            let x = pad + c * (cellW + pad)
            let y = canvasH - pad - (r + 1) * cellH - r * pad
            let rect = CGRect(x: x, y: y, width: cellW, height: cellH)

            ctx.setFillColor(CGColor(red: 0.14, green: 0.15, blue: 0.18, alpha: 1.0))
            ctx.fill(rect)

            autoreleasepool {
                let resolved = url.resolvingSymlinksInPath()
                if let src = CGImageSourceCreateWithURL(resolved as CFURL, nil) {
                    let opts: [CFString: Any] = [
                        kCGImageSourceCreateThumbnailFromImageAlways: true,
                        kCGImageSourceCreateThumbnailWithTransform: true,
                        kCGImageSourceThumbnailMaxPixelSize: max(cellW, cellH)
                    ]
                    if let thumb = CGImageSourceCreateThumbnailAtIndex(src, 0, opts as CFDictionary) {
                        let aspect = CGFloat(thumb.width) / max(1, CGFloat(thumb.height))
                        let boxAspect = CGFloat(cellW) / CGFloat(cellH)
                        var drawRect = rect
                        if aspect > boxAspect {
                            let h = rect.width / aspect
                            drawRect = CGRect(x: rect.minX, y: rect.midY - h / 2, width: rect.width, height: h)
                        } else {
                            let w = rect.height * aspect
                            drawRect = CGRect(x: rect.midX - w / 2, y: rect.minY, width: w, height: rect.height)
                        }
                        ctx.draw(thumb, in: drawRect)
                    }
                }
            }

            // 左上角编号角标背景（简洁高对比度红底标签，便于 AI / 人眼定位序号）
            let badgeRect = CGRect(x: rect.minX + 3, y: rect.maxY - 19, width: 28, height: 16)
            ctx.setFillColor(CGColor(red: 0.85, green: 0.18, blue: 0.18, alpha: 0.90))
            ctx.fill(badgeRect)
            drawIndexNumber(i + 1, in: badgeRect, ctx: ctx)
        }
        return ctx.makeImage()
    }

    private static func drawIndexNumber(_ number: Int, in rect: CGRect, ctx: CGContext) {
        let digits = String(format: "%02d", number)
        let font = CTFontCreateWithName("Helvetica-Bold" as CFString, 10.5, nil)
        let attrs: [CFString: Any] = [
            kCTFontAttributeName: font,
            kCTForegroundColorAttributeName: CGColor(red: 1, green: 1, blue: 1, alpha: 1)
        ]
        guard let attrStr = CFAttributedStringCreate(nil, digits as CFString, attrs as CFDictionary) else { return }
        let line = CTLineCreateWithAttributedString(attrStr)
        let bounds = CTLineGetBoundsWithOptions(line, [])
        ctx.saveGState()
        ctx.textMatrix = .identity
        ctx.textPosition = CGPoint(
            x: rect.midX - bounds.width / 2,
            y: rect.midY - bounds.height / 2 + 1
        )
        CTLineDraw(line, ctx)
        ctx.restoreGState()
    }

    private static func encodeJPEG(cgImage: CGImage, quality: CGFloat) -> Data? {
        let data = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(data, UTType.jpeg.identifier as CFString, 1, nil) else {
            return nil
        }
        let opts: [CFString: Any] = [kCGImageDestinationLossyCompressionQuality: quality]
        CGImageDestinationAddImage(dest, cgImage, opts as CFDictionary)
        guard CGImageDestinationFinalize(dest) else { return nil }
        return data as Data
    }
}

// MARK: - 4. Safe Executor (Dry-Run, Unique Destination, UTF-8-BOM CSV, Move Log & Idempotent Undo)

public enum SmartClassifyExecutor {
    /// 解析路径的真实规范位置（即使叶子尚不存在，也沿最近已存在祖先解析符号链接）
    public static func canonicalResolvedPath(_ url: URL) -> String {
        let fm = FileManager.default
        var current = url.standardizedFileURL
        var tail: [String] = []
        while !fm.fileExists(atPath: current.path) {
            let parent = current.deletingLastPathComponent()
            if parent.path == current.path { break }
            tail.append(current.lastPathComponent)
            current = parent
        }
        var resolved = current.resolvingSymlinksInPath().standardizedFileURL
        for comp in tail.reversed() {
            resolved = resolved.appendingPathComponent(comp)
        }
        return resolved.standardizedFileURL.path
    }

    private static func isSymlink(atPath path: String) -> Bool {
        var st = stat()
        return lstat(path, &st) == 0 && (st.st_mode & S_IFMT) == S_IFLNK
    }

    /// 清洗分类相对路径并确保最终目录（含符号链接解析）严格落在 baseDirectory 内（阻断 `../`、绝对路径及软链目录逃逸）
    public static func sanitizedCategoryURL(baseDirectory: URL, categoryPath: String) -> URL {
        let baseStd = baseDirectory.resolvingSymlinksInPath().standardizedFileURL
        let basePrefix = baseStd.path.hasSuffix("/") ? baseStd.path : baseStd.path + "/"
        let normalized = categoryPath.replacingOccurrences(of: "\\", with: "/")
        let safeSegments = normalized
            .split(separator: "/", omittingEmptySubsequences: true)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty && $0 != "." && $0 != ".." && !$0.contains("\0") }
        let effectiveSegments = safeSegments.isEmpty ? ["未分类"] : safeSegments
        var target = baseStd
        for seg in effectiveSegments {
            target = target.appendingPathComponent(seg, isDirectory: true)
            if isSymlink(atPath: target.path) {
                return baseStd.appendingPathComponent("未分类", isDirectory: true)
            }
        }
        let resolvedTarget = canonicalResolvedPath(target)
        if resolvedTarget == baseStd.path || resolvedTarget.hasPrefix(basePrefix) {
            return URL(fileURLWithPath: resolvedTarget, isDirectory: true)
        }
        return baseStd.appendingPathComponent("未分类", isDirectory: true)
    }

    public static func uniqueDestinationURL(in directory: URL, filename: String) -> URL {
        let fm = FileManager.default
        let candidate = directory.appendingPathComponent(filename)
        if !fm.fileExists(atPath: candidate.path) { return candidate }
        let stem = candidate.deletingPathExtension().lastPathComponent
        let ext = candidate.pathExtension
        var idx = 1
        while true {
            let name = ext.isEmpty ? "\(stem)_\(idx)" : "\(stem)_\(idx).\(ext)"
            let next = directory.appendingPathComponent(name)
            if !fm.fileExists(atPath: next.path) { return next }
            idx += 1
        }
    }

    public static func execute(
        plan: [SmartClassifyPlanItem],
        baseDirectory: URL,
        ruleSet: SmartClassifyRuleSet,
        dryRun: Bool,
        elapsedSeconds: Double = 0
    ) throws -> SmartClassifyExecutionResult {
        let fm = FileManager.default
        var categoryCounts: [String: Int] = [:]
        var routeCounts: [String: Int] = [:]
        var movedCount = 0
        var reviewCount = 0
        var moveRecords: [SmartClassifyMoveRecord] = []
        let journalURL = baseDirectory.appendingPathComponent("move_log.jsonl")
        let lineEncoder = JSONEncoder()

        for item in plan {
            categoryCounts[item.categoryPath, default: 0] += 1
            routeCounts[item.route.rawValue, default: 0] += 1
            if item.categoryPath == ruleSet.reviewCategory || item.route == .review {
                reviewCount += 1
            }

            if !dryRun {
                let srcURL = URL(fileURLWithPath: item.sourcePath).standardizedFileURL
                let baseCanon = Self.canonicalResolvedPath(baseDirectory)
                let basePrefix = baseCanon == "/" ? "/" : baseCanon + "/"
                let srcParentCanon = Self.canonicalResolvedPath(srcURL.deletingLastPathComponent())
                let leafName = srcURL.lastPathComponent
                guard !leafName.isEmpty, leafName != ".", leafName != "..",
                      (srcParentCanon == baseCanon || srcParentCanon.hasPrefix(basePrefix)),
                      fm.fileExists(atPath: srcURL.path),
                      !CloudGuard.isDatalessOrSymlinkTargetDataless(srcURL),
                      !CloudGuard.isDatalessOrSymlinkTargetDataless(srcURL.resolvingSymlinksInPath()) else { continue }
                let targetDir = sanitizedCategoryURL(baseDirectory: baseDirectory, categoryPath: item.categoryPath)
                try fm.createDirectory(at: targetDir, withIntermediateDirectories: true)
                let dstURL = uniqueDestinationURL(in: targetDir, filename: srcURL.lastPathComponent)
                try fm.moveItem(at: srcURL, to: dstURL)
                FileLifecycleCoordinator.shared.emit(.moved(from: srcURL, to: dstURL))
                movedCount += 1
                let rec = SmartClassifyMoveRecord(
                    src: srcURL.path,
                    dst: dstURL.path,
                    category: item.categoryPath,
                    route: item.route.rawValue
                )
                moveRecords.append(rec)
                // 增量追加 WAL 日志（move_log.jsonl）：O_NOFOLLOW + 0o600 阻断软链追写与世界可读泄露
                if var lineData = try? lineEncoder.encode(rec) {
                    lineData.append(0x0A)
                    let fd = Darwin.open(journalURL.path, O_WRONLY | O_CREAT | O_APPEND | O_NOFOLLOW, 0o600)
                    if fd >= 0 {
                        defer { Darwin.close(fd) }
                        var jSt = stat()
                        if fstat(fd, &jSt) == 0 && (jSt.st_mode & S_IFMT) == S_IFREG {
                            _ = fchmod(fd, 0o600)
                            lineData.withUnsafeBytes { rawBuf in
                                guard let base = rawBuf.baseAddress else { return }
                                var written = 0
                                while written < rawBuf.count {
                                    let n = Darwin.write(fd, base.advanced(by: written), rawBuf.count - written)
                                    if n <= 0 { break }
                                    written += n
                                }
                            }
                            _ = fsync(fd)
                        }
                    }
                }
            }
        }

        // 写出 UTF-8-BOM CSV 报告（Excel 双击不乱码）
        let csvName = dryRun ? "classification_preview_report.csv" : "classification_report.csv"
        let csvURL = baseDirectory.appendingPathComponent(csvName)
        var csv = "\u{FEFF}filename,category,route,score,confidence,width,height,ocr_chars,reason\n"
        for item in plan {
            let fields = [
                csvEscape(item.filename),
                csvEscape(item.categoryPath),
                csvEscape(item.route.rawValue),
                String(format: "%.2f", item.score),
                String(format: "%.3f", item.confidence),
                "\(item.width)",
                "\(item.height)",
                "\(item.ocrCharCount)",
                csvEscape(item.reason)
            ]
            csv += fields.joined(separator: ",") + "\n"
        }
        try? csv.write(to: csvURL, atomically: true, encoding: .utf8)

        var logPath: String? = nil
        if !dryRun && !moveRecords.isEmpty {
            let logURL = baseDirectory.appendingPathComponent("move_log.json")
            var combinedMoves = moveRecords
            if let existingData = try? Data(contentsOf: logURL),
               let existingLog = try? JSONDecoder().decode(SmartClassifyMoveLog.self, from: existingData),
               URL(fileURLWithPath: existingLog.baseDirectory).standardizedFileURL == baseDirectory.standardizedFileURL {
                combinedMoves = existingLog.moves + moveRecords
            }
            let log = SmartClassifyMoveLog(
                createdAt: ISO8601DateFormatter().string(from: Date()),
                baseDirectory: baseDirectory.path,
                ruleSetName: ruleSet.name,
                moves: combinedMoves
            )
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            let logData = try encoder.encode(log)
            try logData.write(to: logURL, options: .atomic)
            logPath = logURL.path
        }

        return SmartClassifyExecutionResult(
            dryRun: dryRun,
            totalImages: plan.count,
            movedCount: movedCount,
            reviewCount: reviewCount,
            categoryCounts: categoryCounts,
            routeCounts: routeCounts,
            reportCSVPath: csvURL.path,
            moveLogPath: logPath,
            elapsedSeconds: elapsedSeconds
        )
    }

    /// 幂等一键还原：兼容标准 move_log.json 与崩溃恢复增量日志 move_log.jsonl；严格锚定基准目录，阻断路径逃逸与软链劫持
    public static func undo(logURL: URL, expectedBaseDirectory: URL? = nil) throws -> SmartClassifyUndoResult {
        let fm = FileManager.default
        let data = try Data(contentsOf: logURL)
        let moves: [SmartClassifyMoveRecord]
        if logURL.pathExtension.lowercased() == "jsonl" {
            let decoder = JSONDecoder()
            let text = String(data: data, encoding: .utf8) ?? ""
            moves = text.split(whereSeparator: \.isNewline).compactMap { line in
                guard let lineData = line.data(using: .utf8) else { return nil }
                return try? decoder.decode(SmartClassifyMoveRecord.self, from: lineData)
            }
        } else {
            let log = try JSONDecoder().decode(SmartClassifyMoveLog.self, from: data)
            moves = log.moves
        }
        let anchorDir = expectedBaseDirectory ?? logURL.deletingLastPathComponent()
        let baseURL = anchorDir.resolvingSymlinksInPath().standardizedFileURL
        let basePrefix = baseURL.path.hasSuffix("/") ? baseURL.path : baseURL.path + "/"

        var restored = 0
        var skipped = 0
        var missing = 0
        var touchedDirs = Set<URL>()

        for rec in moves.reversed() {
            let src = URL(fileURLWithPath: rec.src)
            let dst = URL(fileURLWithPath: rec.dst)
            let srcLeaf = src.lastPathComponent
            let dstLeaf = dst.lastPathComponent
            guard !srcLeaf.isEmpty, srcLeaf != ".", srcLeaf != "..",
                  !dstLeaf.isEmpty, dstLeaf != ".", dstLeaf != ".." else {
                skipped += 1
                continue
            }
            // 严格验证父目录解析后的规范路径位于基准目录之内，防止 ../ 或父目录软链逃逸，同时兼容基准目录内的合法图片软链还原
            let resolvedSrcParent = canonicalResolvedPath(src.deletingLastPathComponent())
            let resolvedDstParent = canonicalResolvedPath(dst.deletingLastPathComponent())
            let srcInBase = (resolvedSrcParent == baseURL.path) || resolvedSrcParent.hasPrefix(basePrefix)
            let dstInBase = (resolvedDstParent == baseURL.path) || resolvedDstParent.hasPrefix(basePrefix)
            guard srcInBase, dstInBase else {
                skipped += 1
                continue
            }
            let safeSrc = URL(fileURLWithPath: resolvedSrcParent).appendingPathComponent(srcLeaf)
            let safeDst = URL(fileURLWithPath: resolvedDstParent).appendingPathComponent(dstLeaf)
            var dstStat = stat()
            var srcStat = stat()
            let dstExists = lstat(safeDst.path, &dstStat) == 0
            let srcExists = lstat(safeSrc.path, &srcStat) == 0
            if dstExists {
                try? fm.createDirectory(at: safeSrc.deletingLastPathComponent(), withIntermediateDirectories: true)
                if srcExists {
                    skipped += 1
                    continue
                }
                touchedDirs.insert(safeDst.deletingLastPathComponent().standardizedFileURL)
                try fm.moveItem(at: safeDst, to: safeSrc)
                FileLifecycleCoordinator.shared.emit(.moved(from: safeDst, to: safeSrc))
                restored += 1
            } else if srcExists {
                skipped += 1
            } else {
                missing += 1
            }
        }

        // 收集所有待检查父目录，按路径深度倒序清理空目录（严格限制在 basePrefix 之内）
        var allParents = Set<URL>()
        for d in touchedDirs {
            var cur = d.resolvingSymlinksInPath().standardizedFileURL
            while cur != baseURL && cur.path.hasPrefix(basePrefix) {
                allParents.insert(cur)
                cur = cur.deletingLastPathComponent().standardizedFileURL
            }
        }
        var removedEmptyDirs = 0
        for dir in allParents.sorted(by: { $0.pathComponents.count > $1.pathComponents.count }) {
            guard let entries = try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil) else { continue }
            if !entries.isEmpty && entries.allSatisfy({ $0.lastPathComponent == ".DS_Store" }) {
                for ds in entries { try? fm.removeItem(at: ds) }
            }
            if let remaining = try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil), remaining.isEmpty {
                do {
                    try fm.removeItem(at: dir)
                    removedEmptyDirs += 1
                } catch {}
            }
        }

        return SmartClassifyUndoResult(
            restored: restored,
            skipped: skipped,
            missing: missing,
            removedEmptyDirs: removedEmptyDirs
        )
    }

    /// 供 AI Agent 使用的轻量目录视觉统计（仅抽样 + 文本统计 + <=500 KB 拼图，绝不塞原图）
    public static func summarizeFolder(
        directory: URL,
        sampleCount: Int = 30,
        ocrAccuracy: SmartOCRAccuracy = .fast,
        representativeURLs: [URL]? = nil
    ) -> SmartFolderVisionSummary {
        let allURLs = SmartImageFeatureExtractor.collectImageURLs(in: directory)
        let sampledURLs: [URL]
        if let reps = representativeURLs, !reps.isEmpty {
            sampledURLs = Array(reps.prefix(max(1, min(36, sampleCount))))
        } else {
            let cap = max(1, min(36, min(sampleCount, allURLs.count)))
            if allURLs.count <= cap {
                sampledURLs = allURLs
            } else {
                let step = Double(allURLs.count - 1) / Double(max(1, cap - 1))
                sampledURLs = (0..<cap).map { i in
                    allURLs[min(allURLs.count - 1, Int((Double(i) * step).rounded()))]
                }
            }
        }

        let feats = SmartImageFeatureExtractor.extractBatch(
            urls: sampledURLs,
            maxPixelSize: 1024,
            ocrAccuracy: ocrAccuracy,
            concurrency: 4
        )
        let featMap = Dictionary(uniqueKeysWithValues: feats.map { ($0.path, $0) })

        var resCounts: [String: Int] = [:]
        var labelCounts: [String: Int] = [:]
        var wordCounts: [String: Int] = [:]

        for f in feats {
            if f.width > 0 && f.height > 0 {
                resCounts["\(f.width)x\(f.height)", default: 0] += 1
            }
            for (k, v) in f.classifyLabels where v >= 0.20 {
                labelCounts[k, default: 0] += 1
            }
            let tokens = f.ocrText
                .components(separatedBy: CharacterSet.alphanumerics.inverted)
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { $0.count >= 2 && $0.count <= 24 }
            for tok in Set(tokens) {
                wordCounts[tok, default: 0] += 1
            }
        }

        let topRes = resCounts.sorted { $0.value > $1.value }.prefix(6).map { [$0.key: $0.value] }
        let topLabels = labelCounts.sorted { $0.value > $1.value }.prefix(12).map { [$0.key: $0.value] }
        let topWords = wordCounts.sorted { $0.value > $1.value }.prefix(24).map { [$0.key: $0.value] }

        let sheetResult = try? SmartContactSheetBuilder.build(
            from: sampledURLs,
            sampleCount: sampledURLs.count,
            maxBytes: 500 * 1024,
            featuresByPath: featMap
        )

        return SmartFolderVisionSummary(
            targetDirectory: directory.path,
            totalImages: allURLs.count,
            sampledCount: sampledURLs.count,
            resolutionTop: topRes,
            topVisionLabels: topLabels,
            topOCRKeywords: topWords,
            contactSheetPath: sheetResult?.jpegPath,
            contactSheetBytes: sheetResult?.byteSize,
            contactSheetEntries: sheetResult?.entries ?? [],
            visionAddonInstalled: VisionAddonBridge.status().isModelReady
        )
    }

    private static func csvEscape(_ raw: String) -> String {
        let escaped = raw.replacingOccurrences(of: "\"", with: "\"\"")
        return "\"\(escaped)\""
    }
}
