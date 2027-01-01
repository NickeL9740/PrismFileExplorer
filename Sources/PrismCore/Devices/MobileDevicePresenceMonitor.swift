import Foundation
import IOKit
import IOKit.usb

public enum MobileDeviceKind: String, Sendable, Equatable {
    case iOS
    case android

    public var badgeText: String {
        switch self {
        case .iOS: return "iOS"
        case .android: return "Android"
        }
    }
}

/// 轻量级 USB 移动设备在位描述（纯 IOKit 内核属性读取，不打开任何相机/ADB/MTP 会话）
public struct DetectedMobileDevice: Identifiable, Sendable, Equatable {
    public let id: String          // USB Serial or Registry Entry ID
    public let name: String        // e.g. "iPhone", "Pixel 9 Pro"
    public let vendorName: String  // e.g. "Apple Inc."
    public let vendorID: Int
    public let productID: Int
    public let kind: MobileDeviceKind

    public var symbolName: String {
        switch kind {
        case .iOS:
            if name.localizedCaseInsensitiveContains("iPad") { return "ipad" }
            return "iphone"
        case .android:
            return "smartphone"
        }
    }

    public var displaySubtitle: String {
        switch kind {
        case .iOS: return L("iOS · 原画质与 App 文件", "iOS · Original Media & App Files")
        case .android: return "Android · ADB / MTP"
        }
    }
}

/// 零开销 USB 移动设备在位监听器：
/// - 基于 macOS IOKit 内核事件通知（kIOFirstMatchNotification / kIOTerminatedNotification）
/// - 平时 0% CPU、0 轮询、0 子进程、不打开 ImageCaptureCore/ADB/MTP 会话
/// - 仅负责让侧边栏「磁盘与卷」实时识别并显示已插入的 iPhone / iPad / Android 设备
public final class MobileDevicePresenceMonitor: @unchecked Sendable {
    public static let shared = MobileDevicePresenceMonitor()
    public static let didChangeNotification = Notification.Name("com.nickel9740.prism.mobileDevicesDidChange")

    private let queue = DispatchQueue(label: "com.nickel9740.prism.usb-presence", qos: .utility)
    private let lock = NSLock()
    private var notificationPort: IONotificationPortRef?
    private var addedIterator: io_iterator_t = 0
    private var removedIterator: io_iterator_t = 0
    private var isMonitoring = false
    private var currentDevices: [DetectedMobileDevice] = []

    // 常见 Android 手机厂商 USB VID 列表
    private static let androidVendorIDs: Set<Int> = [
        0x18D1, // Google
        0x04E8, // Samsung
        0x2717, // Xiaomi
        0x12D1, // Huawei
        0x2A70, // OnePlus
        0x22D9, // OPPO / Realme
        0x2D95, // Vivo
        0x054C, // Sony Mobile
        0x22B8, // Motorola
        0x0B05, // ASUS
        0x2970, // Nothing
        0x34E2, // Honor
        0x2A45, // Meizu
        0x19D2, // ZTE / Nubia
        0x17EF, // Lenovo
        0x1004, // LG
        0x0BB4, // HTC
        0x2E04, // Nokia / HMD
        0x2AE5  // Fairphone
    ]

    // 排除非手机类 USB 外设名称关键字（避免把三星 SSD、索尼音频、华硕键鼠等误判为手机）
    private static let excludedPeripheralKeywords: [String] = [
        "keyboard", "mouse", "trackpad", "hub", "dock", "adapter", "dongle",
        "ssd", "flash", "disk", "drive", "storage", "nvme", "card reader",
        "audio", "headset", "headphone", "microphone", "speaker", "dac", "webcam", "camera", "receiver", "bluetooth", "ethernet", "lan", "display", "monitor"
    ]

    private init() {}

    public func connectedDevices() -> [DetectedMobileDevice] {
        lock.lock()
        defer { lock.unlock() }
        return currentDevices
    }

    public func startMonitoring() {
        queue.async { [weak self] in
            guard let self else { return }
            self.lock.lock()
            let already = self.isMonitoring
            if !already { self.isMonitoring = true }
            self.lock.unlock()
            guard !already else { return }

            guard let port = IONotificationPortCreate(kIOMainPortDefault) else { return }
            self.notificationPort = port
            IONotificationPortSetDispatchQueue(port, self.queue)

            let selfPtr = Unmanaged.passUnretained(self).toOpaque()

            if let matchAdd = IOServiceMatching("IOUSBHostDevice") {
                var iter: io_iterator_t = 0
                let kr = IOServiceAddMatchingNotification(
                    port,
                    kIOFirstMatchNotification,
                    matchAdd,
                    { refcon, iterator in
                        MobileDevicePresenceMonitor.drainIterator(iterator)
                        guard let refcon else { return }
                        let monitor = Unmanaged<MobileDevicePresenceMonitor>.fromOpaque(refcon).takeUnretainedValue()
                        monitor.refreshSnapshotOnQueue()
                    },
                    selfPtr,
                    &iter
                )
                if kr == KERN_SUCCESS {
                    self.addedIterator = iter
                    Self.drainIterator(iter)
                }
            }

            if let matchRemove = IOServiceMatching("IOUSBHostDevice") {
                var iter: io_iterator_t = 0
                let kr = IOServiceAddMatchingNotification(
                    port,
                    kIOTerminatedNotification,
                    matchRemove,
                    { refcon, iterator in
                        MobileDevicePresenceMonitor.drainIterator(iterator)
                        guard let refcon else { return }
                        let monitor = Unmanaged<MobileDevicePresenceMonitor>.fromOpaque(refcon).takeUnretainedValue()
                        monitor.refreshSnapshotOnQueue()
                    },
                    selfPtr,
                    &iter
                )
                if kr == KERN_SUCCESS {
                    self.removedIterator = iter
                    Self.drainIterator(iter)
                }
            }

            self.refreshSnapshotOnQueue()
        }
    }

    public func stopMonitoring() {
        queue.async { [weak self] in
            guard let self else { return }
            if self.addedIterator != 0 {
                IOObjectRelease(self.addedIterator)
                self.addedIterator = 0
            }
            if self.removedIterator != 0 {
                IOObjectRelease(self.removedIterator)
                self.removedIterator = 0
            }
            if let port = self.notificationPort {
                IONotificationPortDestroy(port)
                self.notificationPort = nil
            }
            self.lock.lock()
            self.isMonitoring = false
            self.lock.unlock()
        }
    }

    public func refreshNow() {
        queue.async { [weak self] in
            self?.refreshSnapshotOnQueue()
        }
    }

    private func refreshSnapshotOnQueue() {
        let fresh = Self.snapshotConnectedUSBDevices()
        lock.lock()
        let changed = (fresh != currentDevices)
        currentDevices = fresh
        lock.unlock()
        if changed {
            DispatchQueue.main.async {
                NotificationCenter.default.post(name: Self.didChangeNotification, object: fresh)
            }
        }
    }

    private static func drainIterator(_ iterator: io_iterator_t) {
        var obj = IOIteratorNext(iterator)
        while obj != 0 {
            IOObjectRelease(obj)
            obj = IOIteratorNext(iterator)
        }
    }

    /// 同步扫描当前 IOKit USB 注册表中的 iOS / Android 移动设备（耗时 < 2ms，零子进程）
    public static func snapshotConnectedUSBDevices() -> [DetectedMobileDevice] {
        guard let matching = IOServiceMatching("IOUSBHostDevice") else { return [] }
        var iterator: io_iterator_t = 0
        guard IOServiceGetMatchingServices(kIOMainPortDefault, matching, &iterator) == KERN_SUCCESS else {
            return []
        }
        defer { IOObjectRelease(iterator) }

        var found: [DetectedMobileDevice] = []
        var seenIDs = Set<String>()

        var service = IOIteratorNext(iterator)
        while service != 0 {
            defer {
                IOObjectRelease(service)
                service = IOIteratorNext(iterator)
            }
            guard let dev = inspectUSBService(service) else { continue }
            if !seenIDs.contains(dev.id) {
                seenIDs.insert(dev.id)
                found.append(dev)
            }
        }
        return found.sorted { a, b in
            if a.kind != b.kind { return a.kind == .iOS }
            return a.name.localizedStandardCompare(b.name) == .orderedAscending
        }
    }

    /// 供单元测试及运行时复用的纯函数设备分类逻辑
    public static func classifyUSBDevice(vendorID: Int, productID: Int, productName: String, vendorName: String) -> MobileDeviceKind? {
        let lowerProd = productName.lowercased()
        let lowerVendor = vendorName.lowercased()

        // 1. Apple iPhone / iPad / iPod
        if vendorID == 0x05AC {
            let isMobilePID = (0x1290...0x12AF).contains(productID)
            let isMobileName = lowerProd.contains("iphone") || lowerProd.contains("ipad") || lowerProd.contains("ipod")
            if isMobilePID || isMobileName {
                return .iOS
            }
            return nil
        }

        // 2. Android 手机 / 平板
        if androidVendorIDs.contains(vendorID) {
            for kw in excludedPeripheralKeywords where lowerProd.contains(kw) {
                return nil
            }
            // 若名称为空或过于通用（如非手机外设）则跳过；但已知手机关键词或有效产品名直接通过
            if !productName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || lowerVendor.contains("google") {
                return .android
            }
        }

        if lowerProd.contains("android") || lowerProd.contains("pixel") || lowerProd.contains("galaxy") {
            for kw in excludedPeripheralKeywords where lowerProd.contains(kw) {
                return nil
            }
            return .android
        }

        return nil
    }

    private static func inspectUSBService(_ service: io_service_t) -> DetectedMobileDevice? {
        guard let vendorID = intProperty(service, key: "idVendor"),
              let productID = intProperty(service, key: "idProduct") else {
            return nil
        }
        let productName = stringProperty(service, key: "USB Product Name")
            ?? stringProperty(service, key: "kUSBProductString")
            ?? ""
        let vendorName = stringProperty(service, key: "USB Vendor Name")
            ?? stringProperty(service, key: "kUSBVendorString")
            ?? ""
        let serial = stringProperty(service, key: "USB Serial Number")
            ?? stringProperty(service, key: "kUSBSerialNumberString")

        guard let kind = classifyUSBDevice(
            vendorID: vendorID,
            productID: productID,
            productName: productName,
            vendorName: vendorName
        ) else {
            return nil
        }

        var entryID: UInt64 = 0
        IORegistryEntryGetRegistryEntryID(service, &entryID)
        let id = (serial?.isEmpty == false) ? serial! : String(format: "%04x:%04x:%llx", vendorID, productID, entryID)
        let displayName: String
        if !productName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            displayName = productName
        } else {
            displayName = (kind == .iOS) ? "iPhone / iPad" : L("Android 设备", "Android Device")
        }

        return DetectedMobileDevice(
            id: id,
            name: displayName,
            vendorName: vendorName,
            vendorID: vendorID,
            productID: productID,
            kind: kind
        )
    }

    private static func stringProperty(_ service: io_service_t, key: String) -> String? {
        guard let prop = IORegistryEntryCreateCFProperty(service, key as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue() else {
            return nil
        }
        return prop as? String
    }

    private static func intProperty(_ service: io_service_t, key: String) -> Int? {
        guard let prop = IORegistryEntryCreateCFProperty(service, key as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue() else {
            return nil
        }
        return (prop as? NSNumber)?.intValue
    }
}
