import Foundation
import Darwin

public struct MemorySnapshot: Sendable {
    public let physicalFootprintBytes: UInt64
    public let residentBytes: UInt64

    public var physicalFootprintMB: Double {
        Double(physicalFootprintBytes) / (1024.0 * 1024.0)
    }

    public var residentMB: Double {
        Double(residentBytes) / (1024.0 * 1024.0)
    }

    public var formattedString: String {
        String(format: "%.1f MB", physicalFootprintMB)
    }
}

public final class MemoryManager: @unchecked Sendable {
    public static let shared = MemoryManager()

    private let lock = NSLock()
    private var purgeHandlers: [UUID: (Bool) -> Void] = [:]
    private var protectedTempDirScopes: [UUID: String] = [:]

    private init() {}

    /// 注册正在使用中的临时目录（例如活跃的阅读器或媒体预览窗口），避免激进内存清理误删
    @discardableResult
    public func registerActiveTempDir(_ folderName: String) -> UUID {
        let id = UUID()
        lock.lock()
        protectedTempDirScopes[id] = folderName
        lock.unlock()
        return id
    }

    public func unregisterActiveTempDir(_ id: UUID) {
        lock.lock()
        protectedTempDirScopes.removeValue(forKey: id)
        lock.unlock()
    }

    public func currentSnapshot() -> MemorySnapshot {
        var vmInfo = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<natural_t>.size)
        let kr = withUnsafeMutablePointer(to: &vmInfo) { ptr in
            ptr.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { intPtr in
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), intPtr, &count)
            }
        }
        if kr == KERN_SUCCESS {
            return MemorySnapshot(
                physicalFootprintBytes: vmInfo.phys_footprint,
                residentBytes: vmInfo.resident_size
            )
        }
        return MemorySnapshot(physicalFootprintBytes: 0, residentBytes: 0)
    }

    @discardableResult
    public func registerPurgeHandler(_ handler: @escaping (Bool) -> Void) -> UUID {
        let id = UUID()
        lock.lock()
        purgeHandlers[id] = handler
        lock.unlock()
        return id
    }

    public func unregisterPurgeHandler(_ id: UUID) {
        lock.lock()
        purgeHandlers.removeValue(forKey: id)
        lock.unlock()
    }

    private var lastMallocReliefTime: Date = .distantPast
    private var lastSoftPurgeTime: Date = .distantPast
    private var gentleTrimWorkItem: DispatchWorkItem?

    /// 主动释放缓存与闲置堆内存；aggressive = true 用于所有窗口关闭或用户手动点击释放
    @discardableResult
    public func purgeMemory(aggressive: Bool) -> MemorySnapshot {
        lock.lock()
        let handlers = Array(purgeHandlers.values)
        let now = Date()
        let shouldRelief = aggressive || now.timeIntervalSince(lastMallocReliefTime) >= 10.0
        if shouldRelief { lastMallocReliefTime = now }
        lock.unlock()

        for handler in handlers {
            handler(aggressive)
        }

        ThumbnailCacheDB.shared.purgeMemory(aggressive: aggressive)
        PerformanceEngine.shared.purgeGPUMemory()
        URLCache.shared.removeAllCachedResponses()

        if aggressive {
            lock.lock()
            let activeScopes = Set(protectedTempDirScopes.values)
            lock.unlock()
            let tmp = FileManager.default.temporaryDirectory
            for name in ["PrismArchivePreview", "PrismReaderCache", "PrismMediaPreview"] where !activeScopes.contains(name) {
                try? FileManager.default.removeItem(at: tmp.appendingPathComponent(name, isDirectory: true))
            }
        }

        if shouldRelief {
            // 通知 Darwin malloc 归还空闲页给操作系统（软清理节流 10s，硬清理立即执行）
            malloc_zone_pressure_relief(nil, 0)
        }

        return currentSnapshot()
    }

    public func checkSoftLimit(limitMB: Int) {
        let effectiveLimitMB = max(limitMB, ThumbnailCacheDB.shared.recommendedMemorySoftLimitMB())
        let snap = currentSnapshot()
        guard snap.physicalFootprintMB > Double(effectiveLimitMB) else { return }

        lock.lock()
        let now = Date()
        let shouldPurge = now.timeIntervalSince(lastSoftPurgeTime) >= 30.0
        if shouldPurge { lastSoftPurgeTime = now }
        lock.unlock()

        if shouldPurge {
            _ = purgeMemory(aggressive: false)
        }
    }

    /// 关闭大型窗口/阅读器后安排一次防抖轻度回收，释放残余 CoreAnimation / 缩略图脏页
    public func scheduleGentleTrim(delaySeconds: TimeInterval = 5.0) {
        let work = DispatchWorkItem { [weak self] in
            _ = self?.purgeMemory(aggressive: false)
        }
        lock.lock()
        gentleTrimWorkItem?.cancel()
        gentleTrimWorkItem = work
        lock.unlock()
        DispatchQueue.main.asyncAfter(deadline: .now() + max(0.5, delaySeconds), execute: work)
    }
}
