import Foundation

public struct SearchCandidate: Sendable {
    public let url: URL
    public let name: String
    public let lowerName: String
    public let lowerPath: String
    public let isDirectory: Bool
    public let size: Int64
    public let fileExtension: String

    public init(url: URL, isDirectory: Bool, size: Int64) {
        self.url = url
        let n = url.lastPathComponent
        self.name = n
        self.lowerName = n.lowercased()
        self.lowerPath = url.path.lowercased()
        self.isDirectory = isDirectory
        self.size = size
        self.fileExtension = isDirectory ? "" : url.pathExtension.lowercased()
    }
}

public struct SearchHit: Identifiable, Sendable {
    public var id: String { candidate.url.path }
    public let candidate: SearchCandidate
    public let score: Double

    public init(candidate: SearchCandidate, score: Double) {
        self.candidate = candidate
        self.score = score
    }
}

/// 毫秒级模糊搜索与索引引擎：支持操作符 + 序贯加权评分 + O(N log K) 最小堆 Top-K
public final class FastSearchEngine: @unchecked Sendable {
    private let lock = NSLock()
    private var indexedRoot: URL?
    private var candidates: [SearchCandidate] = []

    public init() {}

    public var indexedCount: Int {
        lock.lock(); defer { lock.unlock() }
        return candidates.count
    }

    public func clearIndex() {
        lock.lock()
        candidates.removeAll(keepingCapacity: false)
        indexedRoot = nil
        lock.unlock()
    }

    public func buildIndex(rootURL: URL, maxItems: Int = 60_000) {
        let safeMaxItems = max(1, min(maxItems, 500_000))
        let fm = FileManager.default
        guard let enumerator = fm.enumerator(
            at: rootURL,
            includingPropertiesForKeys: [.isDirectoryKey, .fileSizeKey, .isPackageKey],
            options: [.skipsPackageDescendants]
        ) else { return }

        var list: [SearchCandidate] = []
        list.reserveCapacity(min(safeMaxItems, 8192))

        for case let url as URL in enumerator {
            let name = url.lastPathComponent
            if name == ".git" || name == "node_modules" || name == ".build" || name == "DerivedData" {
                enumerator.skipDescendants()
                continue
            }
            let vals = try? url.resourceValues(forKeys: [.isDirectoryKey, .fileSizeKey, .isPackageKey])
            let isDir = (vals?.isDirectory ?? false) && !(vals?.isPackage ?? false)
            let size = Int64(vals?.fileSize ?? 0)
            list.append(SearchCandidate(url: url, isDirectory: isDir, size: size))
            if list.count >= safeMaxItems { break }
        }

        lock.lock()
        self.indexedRoot = rootURL
        self.candidates = list
        lock.unlock()
    }

    /// 对给定候选集执行 O(N log K) Top-K 检索
    public func search(query: String, in customCandidates: [SearchCandidate]? = nil, limit: Int = 200) -> [SearchHit] {
        // 入口统一钳制 limit 范围，防止负数或 Int.max 在 prefix(limit) / reserveCapacity(limit + 1) 触发崩溃
        let safeLimit = max(1, min(limit, 10_000))
        let source: [SearchCandidate]
        if let customCandidates {
            source = customCandidates
        } else {
            lock.lock()
            source = candidates
            lock.unlock()
        }

        let tokens = query
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .split(whereSeparator: { $0.isWhitespace })
            .map { String($0).lowercased() }

        guard !tokens.isEmpty else {
            return Array(source.prefix(safeLimit)).map { SearchHit(candidate: $0, score: 0) }
        }

        var includeTerms: [String] = []
        var excludeTerms: [String] = []
        var extFilters: Set<String> = []
        var onlyDirs = false
        var onlyFiles = false
        var minBytes: Int64?
        var maxBytes: Int64?

        for tok in tokens {
            if tok.hasPrefix("!") && tok.count > 1 {
                excludeTerms.append(String(tok.dropFirst()))
            } else if tok.hasPrefix("ext:") && tok.count > 4 {
                extFilters.insert(String(tok.dropFirst(4)))
            } else if tok.hasPrefix(".") && tok.count > 1 && !tok.contains("/") {
                extFilters.insert(String(tok.dropFirst()))
            } else if tok == "type:dir" || tok == "is:dir" {
                onlyDirs = true
            } else if tok == "type:file" || tok == "is:file" {
                onlyFiles = true
            } else if tok.hasPrefix(">"), let bytes = parseByteThreshold(String(tok.dropFirst())) {
                minBytes = bytes
            } else if tok.hasPrefix("<"), let bytes = parseByteThreshold(String(tok.dropFirst())) {
                maxBytes = bytes
            } else {
                includeTerms.append(tok)
            }
        }

        let rootPrefixes: [String] = {
            lock.lock()
            let root = indexedRoot
            lock.unlock()
            guard let root else { return [] }
            var prefixes: [String] = []
            for candidate in [root.resolvingSymlinksInPath().standardizedFileURL.path.lowercased(), root.standardizedFileURL.path.lowercased()] {
                guard !candidate.isEmpty else { continue }
                let p = candidate.hasSuffix("/") ? candidate : (candidate + "/")
                if !prefixes.contains(p) { prefixes.append(p) }
            }
            return prefixes
        }()

        // 维护容量为 safeLimit 的最小堆（堆顶是当前 Top-K 里分数最低的项），整体复杂度 O(N log K)
        var heap: [SearchHit] = []
        heap.reserveCapacity(safeLimit + 1)

        for item in source {
            if onlyDirs && !item.isDirectory { continue }
            if onlyFiles && item.isDirectory { continue }
            if !extFilters.isEmpty && !extFilters.contains(item.fileExtension) { continue }
            if let minB = minBytes, item.size < minB { continue }
            if let maxB = maxBytes, item.size > maxB { continue }

            var excluded = false
            for ex in excludeTerms {
                if item.lowerPath.contains(ex) {
                    excluded = true
                    break
                }
            }
            if excluded { continue }

            var totalScore: Double = item.isDirectory ? 10.0 : 0.0
            var matchedAll = true
            for term in includeTerms {
                if let s = Self.fuzzyScore(query: term, target: item.lowerName) {
                    totalScore += s
                } else if let pathScore = Self.fuzzyScore(query: term, target: item.lowerPath) {
                    totalScore += min(800.0, pathScore * 0.25)
                } else {
                    matchedAll = false
                    break
                }
            }
            if !matchedAll { continue }

            // 目录深度加分：当前目录直接子项最优先，越浅越靠前（兼容 /var 与 /private/var 等符号链接路径）
            if let matchedPrefix = rootPrefixes.first(where: { item.lowerPath.hasPrefix($0) }) {
                let rel = item.lowerPath.dropFirst(matchedPrefix.count)
                let slashCount = rel.reduce(0) { $0 + ($1 == "/" ? 1 : 0) }
                totalScore += max(0.0, 500.0 - Double(slashCount) * 80.0)
            } else {
                let slashCount = item.lowerPath.reduce(0) { $0 + ($1 == "/" ? 1 : 0) }
                totalScore += max(0.0, 200.0 - Double(slashCount) * 10.0)
            }

            totalScore -= Double(item.name.count) * 0.5
            let hit = SearchHit(candidate: item, score: totalScore)

            if heap.count < safeLimit {
                heapPush(&heap, hit)
            } else if let minTop = heap.first, hit.score > minTop.score {
                heapReplaceTop(&heap, hit)
            }
        }

        return heap.sorted {
            if abs($0.score - $1.score) > 0.001 { return $0.score > $1.score }
            return $0.candidate.name.localizedStandardCompare($1.candidate.name) == .orderedAscending
        }
    }

    /// 严格分层相关性评分：完全匹配 (10000) > 主干完全匹配 (6000) > 前缀匹配 (4000) > 连续子串 (2000) > 非连续模糊 (<=1200)
    public static func fuzzyScore(query: String, target: String) -> Double? {
        if target == query { return 10_000.0 }
        let stem = (target as NSString).deletingPathExtension
        if !stem.isEmpty && stem == query { return 6_000.0 }
        if target.hasPrefix(query) {
            return 4_000.0 - Double(max(0, target.count - query.count)) * 2.0
        }
        if target.contains(query) {
            return 2_000.0 - Double(max(0, target.count - query.count)) * 1.5
        }

        let qChars = Array(query.utf8)
        let tChars = Array(target.utf8)
        guard !qChars.isEmpty, qChars.count <= tChars.count else { return nil }

        var qIdx = 0
        var score: Double = 0
        var prevMatchIdx = -2

        for tIdx in 0..<tChars.count {
            if tChars[tIdx] == qChars[qIdx] {
                score += 10.0
                if tIdx == prevMatchIdx + 1 {
                    score += 12.0 // 连续命中加分
                }
                if tIdx == 0 {
                    score += 24.0
                } else {
                    let prev = tChars[tIdx - 1]
                    if prev == 47 || prev == 45 || prev == 95 || prev == 32 || prev == 46 { // / - _ space .
                        score += 20.0 // 词边界加分
                    }
                }
                score += Double(max(0, 14 - tIdx))
                prevMatchIdx = tIdx
                qIdx += 1
                if qIdx == qChars.count {
                    return min(1_200.0, score)
                }
            }
        }
        return nil
    }

    private func parseByteThreshold(_ str: String) -> Int64? {
        let s = str.lowercased()
        let multipliers: [(String, Int64)] = [
            ("gb", 1024 * 1024 * 1024),
            ("g", 1024 * 1024 * 1024),
            ("mb", 1024 * 1024),
            ("m", 1024 * 1024),
            ("kb", 1024),
            ("k", 1024),
            ("b", 1)
        ]
        for (suffix, mult) in multipliers where s.hasSuffix(suffix) {
            let numPart = String(s.dropLast(suffix.count))
            if let val = Double(numPart), val.isFinite, val >= 0 {
                let scaled = val * Double(mult)
                // 防止 >1e30b / >infb / >nanb 触发 Double -> Int64 运行时 Trap
                guard scaled.isFinite, scaled >= 0, scaled < Double(Int64.max) else { return nil }
                return Int64(scaled)
            }
            return nil
        }
        if let direct = Int64(s), direct >= 0 { return direct }
        return nil
    }

    // Min-heap helpers for O(N log K)
    private func heapPush(_ heap: inout [SearchHit], _ val: SearchHit) {
        heap.append(val)
        var i = heap.count - 1
        while i > 0 {
            let parent = (i - 1) / 2
            if heap[i].score < heap[parent].score {
                heap.swapAt(i, parent)
                i = parent
            } else {
                break
            }
        }
    }

    private func heapReplaceTop(_ heap: inout [SearchHit], _ val: SearchHit) {
        heap[0] = val
        var i = 0
        let count = heap.count
        while true {
            let left = 2 * i + 1
            let right = 2 * i + 2
            var smallest = i
            if left < count && heap[left].score < heap[smallest].score { smallest = left }
            if right < count && heap[right].score < heap[smallest].score { smallest = right }
            if smallest != i {
                heap.swapAt(i, smallest)
                i = smallest
            } else {
                break
            }
        }
    }
}
