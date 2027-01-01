import Foundation

/// 远程传输任务状态
public enum RemoteTransferStatus: Equatable, Sendable {
    case queued
    case running
    case paused
    case completed
    case cancelled
    case failed(String)

    public var isTerminal: Bool {
        switch self {
        case .completed, .cancelled, .failed: return true
        default: return false
        }
    }
}

public enum RemoteTransferDirection: String, Sendable {
    case upload
    case download
}

public struct RemoteTransferTaskSnapshot: Identifiable, Sendable {
    public let id: UUID
    public let bookmarkID: UUID
    public let direction: RemoteTransferDirection
    public let title: String
    public let remotePath: String
    public let localURL: URL
    public let transferredBytes: Int64
    public let totalBytes: Int64?
    public let retryCount: Int
    public let maxRetries: Int
    public let status: RemoteTransferStatus

    public var progressFraction: Double {
        guard let total = totalBytes, total > 0 else { return status == .completed ? 1.0 : 0.0 }
        return min(1.0, max(0.0, Double(transferredBytes) / Double(total)))
    }
}

/// 并发受控（默认 2 并发）+ 指数退避重试（<= 3 次）+ 暂停/恢复/取消 的远程传输队列
public final class RemoteTransferQueue: @unchecked Sendable {
    public static let shared = RemoteTransferQueue()
    public static let didChangeNotification = Notification.Name("PrismRemoteTransferQueueDidChange")

    private struct Entry {
        var snapshot: RemoteTransferTaskSnapshot
        let provider: any RemoteVFSProvider
        var runningTask: Task<Void, Never>?
    }

    public let maxConcurrentTransfers: Int
    public let maxRetries: Int
    public let baseBackoffSeconds: TimeInterval

    private let lock = NSLock()
    private var entries: [UUID: Entry] = [:]
    private var order: [UUID] = []

    public init(maxConcurrentTransfers: Int = 2, maxRetries: Int = 3, baseBackoffSeconds: TimeInterval = 0.5) {
        self.maxConcurrentTransfers = max(1, maxConcurrentTransfers)
        self.maxRetries = max(0, maxRetries)
        self.baseBackoffSeconds = max(0.01, baseBackoffSeconds)
    }

    public func allSnapshots() -> [RemoteTransferTaskSnapshot] {
        lock.withLock {
            order.compactMap { entries[$0]?.snapshot }
        }
    }

    public func snapshot(for id: UUID) -> RemoteTransferTaskSnapshot? {
        lock.withLock { entries[id]?.snapshot }
    }

    /// 指数退避延迟计算（0.5s, 1.0s, 2.0s ...）
    public func backoffDelay(forAttempt attempt: Int) -> TimeInterval {
        baseBackoffSeconds * pow(2.0, Double(max(0, attempt - 1)))
    }

    @discardableResult
    public func enqueueDownload(
        provider: any RemoteVFSProvider,
        remotePath: String,
        to localURL: URL,
        expectedBytes: Int64? = nil
    ) -> UUID {
        enqueue(direction: .download, provider: provider, remotePath: remotePath, localURL: localURL, totalBytes: expectedBytes)
    }

    @discardableResult
    public func enqueueUpload(
        provider: any RemoteVFSProvider,
        localURL: URL,
        to remotePath: String
    ) -> UUID {
        let size = (try? FileManager.default.attributesOfItem(atPath: localURL.path)[.size] as? NSNumber)?.int64Value
        return enqueue(direction: .upload, provider: provider, remotePath: remotePath, localURL: localURL, totalBytes: size)
    }

    private func enqueue(
        direction: RemoteTransferDirection,
        provider: any RemoteVFSProvider,
        remotePath: String,
        localURL: URL,
        totalBytes: Int64?
    ) -> UUID {
        let id = UUID()
        let name = (remotePath as NSString).lastPathComponent
        let title = direction == .upload
            ? L("上传 \(name)", "Upload \(name)")
            : L("下载 \(name)", "Download \(name)")
        let snap = RemoteTransferTaskSnapshot(
            id: id,
            bookmarkID: provider.bookmark.id,
            direction: direction,
            title: title,
            remotePath: remotePath,
            localURL: localURL,
            transferredBytes: 0,
            totalBytes: totalBytes,
            retryCount: 0,
            maxRetries: maxRetries,
            status: .queued
        )
        lock.withLock {
            entries[id] = Entry(snapshot: snap, provider: provider, runningTask: nil)
            order.append(id)
        }
        notifyChanged()
        scheduleNextIfPossible()
        return id
    }

    public func pause(id: UUID) {
        lock.withLock {
            guard var e = entries[id], !e.snapshot.status.isTerminal else { return }
            e.runningTask?.cancel()
            e.runningTask = nil
            e.snapshot = RemoteTransferTaskSnapshot(
                id: e.snapshot.id,
                bookmarkID: e.snapshot.bookmarkID,
                direction: e.snapshot.direction,
                title: e.snapshot.title,
                remotePath: e.snapshot.remotePath,
                localURL: e.snapshot.localURL,
                transferredBytes: e.snapshot.transferredBytes,
                totalBytes: e.snapshot.totalBytes,
                retryCount: e.snapshot.retryCount,
                maxRetries: e.snapshot.maxRetries,
                status: .paused
            )
            entries[id] = e
        }
        notifyChanged()
        scheduleNextIfPossible()
    }

    public func resume(id: UUID) {
        lock.withLock {
            guard var e = entries[id], e.snapshot.status == .paused else { return }
            e.snapshot = RemoteTransferTaskSnapshot(
                id: e.snapshot.id,
                bookmarkID: e.snapshot.bookmarkID,
                direction: e.snapshot.direction,
                title: e.snapshot.title,
                remotePath: e.snapshot.remotePath,
                localURL: e.snapshot.localURL,
                transferredBytes: e.snapshot.transferredBytes,
                totalBytes: e.snapshot.totalBytes,
                retryCount: e.snapshot.retryCount,
                maxRetries: e.snapshot.maxRetries,
                status: .queued
            )
            entries[id] = e
        }
        notifyChanged()
        scheduleNextIfPossible()
    }

    public func cancel(id: UUID) {
        lock.withLock {
            guard var e = entries[id], !e.snapshot.status.isTerminal else { return }
            e.runningTask?.cancel()
            e.runningTask = nil
            e.snapshot = RemoteTransferTaskSnapshot(
                id: e.snapshot.id,
                bookmarkID: e.snapshot.bookmarkID,
                direction: e.snapshot.direction,
                title: e.snapshot.title,
                remotePath: e.snapshot.remotePath,
                localURL: e.snapshot.localURL,
                transferredBytes: e.snapshot.transferredBytes,
                totalBytes: e.snapshot.totalBytes,
                retryCount: e.snapshot.retryCount,
                maxRetries: e.snapshot.maxRetries,
                status: .cancelled
            )
            entries[id] = e
        }
        notifyChanged()
        scheduleNextIfPossible()
    }

    private func scheduleNextIfPossible() {
        var toStart: [(UUID, any RemoteVFSProvider, RemoteTransferTaskSnapshot)] = []
        lock.withLock {
            let activeCount = entries.values.filter { $0.snapshot.status == .running }.count
            var slots = max(0, maxConcurrentTransfers - activeCount)
            guard slots > 0 else { return }
            for id in order where slots > 0 {
                guard var e = entries[id], e.snapshot.status == .queued else { continue }
                e.snapshot = RemoteTransferTaskSnapshot(
                    id: e.snapshot.id,
                    bookmarkID: e.snapshot.bookmarkID,
                    direction: e.snapshot.direction,
                    title: e.snapshot.title,
                    remotePath: e.snapshot.remotePath,
                    localURL: e.snapshot.localURL,
                    transferredBytes: e.snapshot.transferredBytes,
                    totalBytes: e.snapshot.totalBytes,
                    retryCount: e.snapshot.retryCount,
                    maxRetries: e.snapshot.maxRetries,
                    status: .running
                )
                entries[id] = e
                toStart.append((id, e.provider, e.snapshot))
                slots -= 1
            }
        }
        if !toStart.isEmpty { notifyChanged() }
        for (id, provider, snap) in toStart {
            let task = Task<Void, Never>.detached(priority: .utility) { [weak self] in
                guard let self else { return }
                await self.executeTransfer(id: id, provider: provider, initial: snap)
            }
            lock.withLock {
                entries[id]?.runningTask = task
            }
        }
    }

    private func executeTransfer(id: UUID, provider: any RemoteVFSProvider, initial: RemoteTransferTaskSnapshot) async {
        var attempt = initial.retryCount
        while !Task.isCancelled {
            do {
                let progressHandler: @Sendable (Int64, Int64?) -> Void = { [weak self] done, total in
                    self?.updateProgress(id: id, transferred: done, total: total)
                }
                switch initial.direction {
                case .download:
                    try await provider.download(remotePath: initial.remotePath, to: initial.localURL, progress: progressHandler)
                case .upload:
                    try await provider.upload(localURL: initial.localURL, to: initial.remotePath, progress: progressHandler)
                }
                markFinished(id: id, status: .completed, retryCount: attempt)
                return
            } catch {
                if Task.isCancelled { return }
                let curStatus = lock.withLock { entries[id]?.snapshot.status }
                if curStatus == .paused || curStatus == .cancelled { return }

                attempt += 1
                if attempt <= maxRetries {
                    updateRetryCount(id: id, retryCount: attempt)
                    let delayNs = UInt64(backoffDelay(forAttempt: attempt) * 1_000_000_000)
                    try? await Task.sleep(nanoseconds: delayNs)
                    continue
                }
                markFinished(id: id, status: .failed(error.localizedDescription), retryCount: attempt - 1)
                return
            }
        }
    }

    private func updateProgress(id: UUID, transferred: Int64, total: Int64?) {
        lock.withLock {
            guard var e = entries[id], e.snapshot.status == .running else { return }
            e.snapshot = RemoteTransferTaskSnapshot(
                id: e.snapshot.id,
                bookmarkID: e.snapshot.bookmarkID,
                direction: e.snapshot.direction,
                title: e.snapshot.title,
                remotePath: e.snapshot.remotePath,
                localURL: e.snapshot.localURL,
                transferredBytes: transferred,
                totalBytes: total ?? e.snapshot.totalBytes,
                retryCount: e.snapshot.retryCount,
                maxRetries: e.snapshot.maxRetries,
                status: .running
            )
            entries[id] = e
        }
        notifyChanged()
    }

    private func updateRetryCount(id: UUID, retryCount: Int) {
        lock.withLock {
            guard var e = entries[id], e.snapshot.status == .running else { return }
            e.snapshot = RemoteTransferTaskSnapshot(
                id: e.snapshot.id,
                bookmarkID: e.snapshot.bookmarkID,
                direction: e.snapshot.direction,
                title: e.snapshot.title,
                remotePath: e.snapshot.remotePath,
                localURL: e.snapshot.localURL,
                transferredBytes: e.snapshot.transferredBytes,
                totalBytes: e.snapshot.totalBytes,
                retryCount: retryCount,
                maxRetries: e.snapshot.maxRetries,
                status: .running
            )
            entries[id] = e
        }
        notifyChanged()
    }

    private func markFinished(id: UUID, status: RemoteTransferStatus, retryCount: Int) {
        let updated: Bool = lock.withLock {
            guard var e = entries[id], e.snapshot.status == .running else { return false }
            e.runningTask = nil
            e.snapshot = RemoteTransferTaskSnapshot(
                id: e.snapshot.id,
                bookmarkID: e.snapshot.bookmarkID,
                direction: e.snapshot.direction,
                title: e.snapshot.title,
                remotePath: e.snapshot.remotePath,
                localURL: e.snapshot.localURL,
                transferredBytes: status == .completed ? (e.snapshot.totalBytes ?? e.snapshot.transferredBytes) : e.snapshot.transferredBytes,
                totalBytes: e.snapshot.totalBytes,
                retryCount: retryCount,
                maxRetries: e.snapshot.maxRetries,
                status: status
            )
            entries[id] = e
            // 仅保留最近 30 条终态记录，防止长期使用后队列字典无限累积
            let terminalIDs = order.filter { entries[$0]?.snapshot.status.isTerminal == true }
            if terminalIDs.count > 30 {
                let toEvict = Set(terminalIDs.prefix(terminalIDs.count - 30))
                for evictID in toEvict {
                    entries.removeValue(forKey: evictID)
                }
                order.removeAll { toEvict.contains($0) }
            }
            return true
        }
        guard updated else { return }
        notifyChanged()
        scheduleNextIfPossible()
    }

    private func notifyChanged() {
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            NotificationCenter.default.post(name: Self.didChangeNotification, object: self)
        }
    }
}
