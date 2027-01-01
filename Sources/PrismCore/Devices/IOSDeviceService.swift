import Foundation
import AppKit
import ImageCaptureCore

/// iOS 媒体条目（自动将 Live Photo 的静态原图与动态 .MOV 配对合并为一条逻辑项）
public struct IOSMediaItem: Identifiable, Sendable {
    public let id: String
    public let name: String
    public let fileExtension: String
    public let fileSize: Int64
    public let creationDate: Date?
    public let isVideo: Bool
    public let isLivePhoto: Bool
    public let companionVideoName: String?
    public let companionVideoSize: Int64

    public var totalSize: Int64 {
        fileSize + companionVideoSize
    }

    public var formattedSize: String {
        ByteCountFormatter.string(fromByteCount: totalSize, countStyle: .file)
    }

    public var kindBadge: String {
        if isLivePhoto {
            return "LIVE · \(fileExtension.uppercased()) + MOV"
        }
        return isVideo ? L("视频 · \(fileExtension.uppercased())", "Video · \(fileExtension.uppercased())") : L("照片 · \(fileExtension.uppercased())", "Photo · \(fileExtension.uppercased())")
    }
}

public struct IOSConnectedDeviceInfo: Identifiable, Sendable {
    public let id: String
    public let name: String
    public let transportDescription: String
}

/// iOS 原生设备媒体服务（基于 Apple 公开 ImageCaptureCore）：
/// - 严格按需冷启动：未点开侧边栏移动设备时不初始化、不轮询，0 MB RAM / 0% CPU 驻留
/// - 仅在用户点击侧边栏「磁盘与卷」中的 iPhone / iPad 时建立会话，离开设备视图或关闭窗口后立即断开释放
/// - 支持 USB 本地 + Wi-Fi Bonjour/Remote 自动发现、真实按需缩略图加载、100% 原画质零转码导出与 Live Photo 自动配对
public final class IOSDeviceService: NSObject, @unchecked Sendable, ICDeviceBrowserDelegate, ICCameraDeviceDelegate {
    public static let shared = IOSDeviceService()

    /// 完整设备发现掩码：相机类型 + 本地 USB + Bonjour/Wi-Fi 远程设备
    public static var combinedBrowseMask: ICDeviceTypeMask {
        let raw = ICDeviceTypeMask.camera.rawValue
            | ICDeviceLocationTypeMask.local.rawValue
            | ICDeviceLocationTypeMask.bonjour.rawValue
            | ICDeviceLocationTypeMask.remote.rawValue
        return ICDeviceTypeMask(rawValue: raw) ?? unsafeBitCast(raw, to: ICDeviceTypeMask.self)
    }

    private let lock = NSLock()
    private var browser: ICDeviceBrowser?
    private var cameras: [String: ICCameraDevice] = [:]
    private var activeCameraID: String?
    private var fileLookup: [String: ICCameraFile] = [:]
    private var companionLookup: [String: ICCameraFile] = [:]
    private var itemIDByFileObject: [ObjectIdentifier: String] = [:]
    private var cachedMediaItems: [IOSMediaItem] = []
    private let thumbnailCache: NSCache<NSString, NSImage> = {
        let c = NSCache<NSString, NSImage>()
        c.countLimit = 260
        return c
    }()
    private var inFlightThumbnails = Set<String>()
    private var isActive = false

    public var onDevicesChanged: (([IOSConnectedDeviceInfo]) -> Void)?
    public var onMediaItemsChanged: (([IOSMediaItem]) -> Void)?
    public var onStatusMessage: ((String) -> Void)?
    public var onThumbnailReady: ((String, NSImage) -> Void)?

    private override init() {
        super.init()
    }

    public var isRunning: Bool {
        lock.lock()
        defer { lock.unlock() }
        return isActive
    }

    public func startBrowsing() {
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.lock.lock()
            let already = self.isActive
            self.isActive = true
            self.lock.unlock()
            if already {
                self.ingestExistingBrowserDevices()
                self.notifyDevices()
                return
            }
            let b = ICDeviceBrowser()
            b.delegate = self
            b.browsedDeviceTypeMask = Self.combinedBrowseMask
            self.browser = b
            b.start()
            self.ingestExistingBrowserDevices()
            self.lock.lock()
            let hasNoCameras = self.cameras.isEmpty
            self.lock.unlock()
            if hasNoCameras {
                self.onStatusMessage?(L("正在连接已插入的 iPhone / iPad…（若手机锁屏，请解锁并点击「信任此电脑」）", "Connecting to iPhone / iPad… (Unlock and tap 'Trust This Computer' if locked)"))
            }
        }
    }

    private func ingestExistingBrowserDevices() {
        guard let existing = browser?.devices else { return }
        var addedAny = false
        lock.lock()
        for dev in existing {
            guard let cam = dev as? ICCameraDevice else { continue }
            let id = cam.uuidString ?? cam.serialNumberString ?? cam.name ?? UUID().uuidString
            if cameras[id] == nil {
                cameras[id] = cam
                cam.delegate = self
                addedAny = true
            }
        }
        let needsAutoSelect = (activeCameraID == nil)
        lock.unlock()
        if addedAny {
            notifyDevices()
            if needsAutoSelect, let firstID = connectedDevices().first?.id {
                selectDevice(id: firstID)
            }
        }
    }

    public func stopBrowsing() {
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.browser?.stop()
            self.browser?.delegate = nil
            self.browser = nil
            self.lock.lock()
            let cams = Array(self.cameras.values)
            self.cameras.removeAll()
            self.fileLookup.removeAll()
            self.companionLookup.removeAll()
            self.itemIDByFileObject.removeAll()
            self.cachedMediaItems.removeAll()
            self.inFlightThumbnails.removeAll()
            self.thumbnailCache.removeAllObjects()
            self.activeCameraID = nil
            self.isActive = false
            self.lock.unlock()
            for cam in cams {
                if cam.hasOpenSession {
                    cam.requestCloseSession()
                }
                cam.delegate = nil
            }
            DispatchQueue.global(qos: .utility).async {
                IOSAppSharingBridge.unmountAllTrackedMounts()
            }
        }
    }

    public func cachedThumbnail(for itemID: String) -> NSImage? {
        thumbnailCache.object(forKey: itemID as NSString)
    }

    public func requestThumbnail(for itemID: String) {
        if let hit = thumbnailCache.object(forKey: itemID as NSString) {
            DispatchQueue.main.async { [weak self] in
                self?.onThumbnailReady?(itemID, hit)
            }
            return
        }
        lock.lock()
        guard !inFlightThumbnails.contains(itemID), let file = fileLookup[itemID] else {
            lock.unlock()
            return
        }
        inFlightThumbnails.insert(itemID)
        lock.unlock()

        file.requestThumbnail()
    }

    public func selectDevice(id: String) {
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.lock.lock()
            let previousID = self.activeCameraID
            let cam = self.cameras[id]
            if cam != nil { self.activeCameraID = id }
            self.lock.unlock()
            if let previousID, previousID != id {
                DispatchQueue.global(qos: .utility).async {
                    IOSAppSharingBridge.unmountAllTrackedMounts()
                }
            }
            guard let cam else { return }
            cam.delegate = self
            if cam.hasOpenSession {
                self.rebuildMediaItems(from: cam)
            } else {
                self.onStatusMessage?(L("正在连接「\(cam.name ?? L("iOS 设备", "iOS Device"))」，若手机弹窗请点击「信任」并解锁…", "Connecting to \(cam.name ?? "iOS Device") — tap 'Trust' and unlock if prompted…"))
                cam.requestOpenSession()
            }
        }
    }

    public func connectedDevices() -> [IOSConnectedDeviceInfo] {
        lock.lock()
        let cams = Array(cameras.values)
        lock.unlock()
        return cams.map { cam in
            let id = cam.uuidString ?? cam.serialNumberString ?? cam.name ?? UUID().uuidString
            return IOSConnectedDeviceInfo(
                id: id,
                name: cam.name ?? L("iOS 设备", "iOS Device"),
                transportDescription: cam.transportType == ICDeviceTransport.transportTypeUSB.rawValue ? L("USB 直连", "USB Direct") : L("本地设备", "Local Device")
            )
        }.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    public func currentMediaItems() -> [IOSMediaItem] {
        lock.lock()
        defer { lock.unlock() }
        return cachedMediaItems
    }

    /// 应用退出时卸载所有已追踪的 ifuse 挂载点
    public static func unmountAllTrackedMounts() {
        IOSAppSharingBridge.unmountAllTrackedMounts()
    }

    /// 导出所选媒体项（原画质零转码 + 自定义命名模板 + Live Photo 完整/仅图/仅视频模式）
    /// 彻底移除并发队列 DispatchSemaphore.wait()，改用异步 continuation + 超时守卫
    private func lookupFiles(for id: String) -> (ICCameraFile?, ICCameraFile?) {
        lock.lock()
        defer { lock.unlock() }
        return (fileLookup[id], companionLookup[id])
    }

    public func exportItems(
        _ items: [IOSMediaItem],
        to baseDirectory: URL,
        template: ExportFilenameTemplate,
        deviceName: String,
        onProgress: @escaping @Sendable (Int, Int, String) -> Void,
        completion: @escaping @Sendable (Int, [String]) -> Void
    ) {
        guard !items.isEmpty else {
            completion(0, [])
            return
        }
        Task.detached(priority: .userInitiated) { [weak self] in
            guard let self else {
                completion(0, [L("设备服务已关闭", "Device service closed")])
                return
            }
            var exportedCount = 0
            var errors: [String] = []
            let total = items.count

            for (idx, item) in items.enumerated() {
                let seq = idx + 1
                onProgress(seq, total, item.name)

                let (primaryFile, companionFile) = self.lookupFiles(for: item.id)

                guard let primary = primaryFile else {
                    errors.append(L("\(item.name)：未找到设备文件句柄", "\(item.name): Device file handle not found"))
                    continue
                }

                if item.isLivePhoto, let companion = companionFile {
                    let pair = template.resolveLivePhotoPairURLs(
                        baseDirectory: baseDirectory,
                        stillFilename: item.name,
                        videoFilename: item.companionVideoName ?? "\(item.name).MOV",
                        date: item.creationDate,
                        sequenceIndex: seq,
                        deviceName: deviceName
                    )
                    switch template.livePhotoMode {
                    case .fullPair:
                        if let err = await self.downloadAsync(file: primary, toExactURL: pair.stillURL) {
                            errors.append("\(item.name)：\(err)")
                        } else if let err2 = await self.downloadAsync(file: companion, toExactURL: pair.videoURL) {
                            errors.append("\(item.companionVideoName ?? "MOV")：\(err2)")
                        } else {
                            exportedCount += 1
                        }
                    case .stillOnly:
                        if let err = await self.downloadAsync(file: primary, toExactURL: pair.stillURL) {
                            errors.append("\(item.name)：\(err)")
                        } else {
                            exportedCount += 1
                        }
                    case .videoOnly:
                        if let err = await self.downloadAsync(file: companion, toExactURL: pair.videoURL) {
                            errors.append("\(item.companionVideoName ?? "MOV")：\(err)")
                        } else {
                            exportedCount += 1
                        }
                    }
                } else {
                    let destURL = template.resolveDestinationURL(
                        baseDirectory: baseDirectory,
                        originalFilename: item.name,
                        date: item.creationDate,
                        sequenceIndex: seq,
                        deviceName: deviceName
                    )
                    if let err = await self.downloadAsync(file: primary, toExactURL: destURL) {
                        errors.append("\(item.name)：\(err)")
                    } else {
                        exportedCount += 1
                    }
                }
            }
            completion(exportedCount, errors)
        }
    }

    private func downloadAsync(file: ICCameraFile, toExactURL destURL: URL) async -> String? {
        let dir = destURL.deletingLastPathComponent()
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        final class OnceBox: @unchecked Sendable {
            private let lock = NSLock()
            private var resumed = false
            func tryResume(_ cont: CheckedContinuation<String?, Never>, with value: String?) {
                lock.lock()
                let should = !resumed
                resumed = true
                lock.unlock()
                if should { cont.resume(returning: value) }
            }
        }
        let once = OnceBox()
        let options: [ICDownloadOption: Any] = [
            .downloadsDirectoryURL: dir,
            .saveAsFilename: destURL.lastPathComponent,
            .overwrite: false
        ]
        return await withCheckedContinuation { cont in
            let timer = DispatchSource.makeTimerSource(queue: DispatchQueue.global(qos: .utility))
            timer.schedule(deadline: .now() + 120.0)
            timer.setEventHandler {
                timer.cancel()
                once.tryResume(cont, with: L("设备文件下载超时（超过 120 秒）", "Device file download timed out (>120s)"))
            }
            timer.resume()
            file.requestDownload(options: options) { _, error in
                timer.cancel()
                once.tryResume(cont, with: error?.localizedDescription)
            }
        }
    }

    private func notifyDevices() {
        let list = connectedDevices()
        onDevicesChanged?(list)
    }

    private func rebuildMediaItems(from camera: ICCameraDevice) {
        let rawFiles = (camera.mediaFiles ?? []).compactMap { $0 as? ICCameraFile }
        let stillExts: Set<String> = ["heic", "heif", "jpg", "jpeg", "png", "dng", "raw", "tif", "tiff", "gif", "webp"]
        let videoExts: Set<String> = ["mov", "mp4", "m4v"]

        // 1. 收集所有可能的 Live Photo 伴随 .MOV（优先按同目录/同主干名 + 3 秒内创建时间戳自动配对）
        var movByStem: [String: [ICCameraFile]] = [:]
        for f in rawFiles {
            let name = f.name ?? ""
            let ext = (name as NSString).pathExtension.lowercased()
            if ext == "mov" {
                let stem = (name as NSString).deletingPathExtension.uppercased()
                movByStem[stem, default: []].append(f)
            }
        }

        var consumedMovIDs = Set<ObjectIdentifier>()
        var newLookup: [String: ICCameraFile] = [:]
        var newCompanion: [String: ICCameraFile] = [:]
        var newItemIDByFile: [ObjectIdentifier: String] = [:]
        var result: [IOSMediaItem] = []

        // 第一遍：扫描静态照片并匹配同主干 .MOV 成为 Live Photo
        for f in rawFiles {
            let name = f.name ?? ""
            let ext = (name as NSString).pathExtension.lowercased()
            guard stillExts.contains(ext) else { continue }
            let stem = (name as NSString).deletingPathExtension.uppercased()

            var matchedMov: ICCameraFile? = nil
            if let sidecars = f.sidecarFiles {
                for sc in sidecars {
                    if let scFile = sc as? ICCameraFile,
                       let scName = scFile.name,
                       (scName as NSString).pathExtension.lowercased() == "mov" {
                        matchedMov = scFile
                        break
                    }
                }
            }
            if matchedMov == nil, let candidates = movByStem[stem] {
                matchedMov = candidates.first(where: { cand in
                    guard !consumedMovIDs.contains(ObjectIdentifier(cand)) else { return false }
                    if let d1 = f.creationDate, let d2 = cand.creationDate {
                        return abs(d1.timeIntervalSince(d2)) <= 3.0
                    }
                    return true
                })
            }

            let itemID = "\(stem)-\(ObjectIdentifier(f).hashValue)"
            newLookup[itemID] = f
            newItemIDByFile[ObjectIdentifier(f)] = itemID
            if let mov = matchedMov {
                consumedMovIDs.insert(ObjectIdentifier(mov))
                newCompanion[itemID] = mov
            }

            result.append(IOSMediaItem(
                id: itemID,
                name: name,
                fileExtension: ext,
                fileSize: Int64(f.fileSize),
                creationDate: f.creationDate,
                isVideo: false,
                isLivePhoto: matchedMov != nil,
                companionVideoName: matchedMov?.name,
                companionVideoSize: matchedMov.map { Int64($0.fileSize) } ?? 0
            ))
        }

        // 第二遍：加入未被 Live Photo 配对消耗的独立视频
        for f in rawFiles {
            let name = f.name ?? ""
            let ext = (name as NSString).pathExtension.lowercased()
            guard videoExts.contains(ext), !consumedMovIDs.contains(ObjectIdentifier(f)) else { continue }
            let itemID = "vid-\(ObjectIdentifier(f).hashValue)"
            newLookup[itemID] = f
            newItemIDByFile[ObjectIdentifier(f)] = itemID
            result.append(IOSMediaItem(
                id: itemID,
                name: name,
                fileExtension: ext,
                fileSize: Int64(f.fileSize),
                creationDate: f.creationDate,
                isVideo: true,
                isLivePhoto: false,
                companionVideoName: nil,
                companionVideoSize: 0
            ))
        }

        // 按拍摄时间倒序（最新在前）
        result.sort { lhs, rhs in
            let d1 = lhs.creationDate ?? .distantPast
            let d2 = rhs.creationDate ?? .distantPast
            if d1 != d2 { return d1 > d2 }
            return lhs.name.localizedStandardCompare(rhs.name) == .orderedDescending
        }

        lock.lock()
        fileLookup = newLookup
        companionLookup = newCompanion
        itemIDByFileObject = newItemIDByFile
        cachedMediaItems = result
        inFlightThumbnails.removeAll()
        lock.unlock()

        onMediaItemsChanged?(result)
        let liveCount = result.filter(\.isLivePhoto).count
        onStatusMessage?(L("已读取「\(camera.name ?? L("iOS 设备", "iOS Device"))」：共 \(result.count) 项媒体（含 \(liveCount) 张 Live Photo）", "Loaded \(camera.name ?? "iOS Device"): \(result.count) media item(s) (\(liveCount) Live Photos)"))
    }

    // MARK: - ICDeviceBrowserDelegate
    public func deviceBrowser(_ browser: ICDeviceBrowser, didAdd device: ICDevice, moreComing: Bool) {
        guard let cam = device as? ICCameraDevice else { return }
        let id = cam.uuidString ?? cam.serialNumberString ?? cam.name ?? UUID().uuidString
        lock.lock()
        cameras[id] = cam
        let needsAutoSelect = (activeCameraID == nil)
        lock.unlock()
        cam.delegate = self
        if !moreComing {
            notifyDevices()
            if needsAutoSelect {
                selectDevice(id: id)
            }
        }
    }

    public func deviceBrowser(_ browser: ICDeviceBrowser, didRemove device: ICDevice, moreGoing: Bool) {
        guard let cam = device as? ICCameraDevice else { return }
        let id = cam.uuidString ?? cam.serialNumberString ?? cam.name ?? ""
        lock.lock()
        cameras.removeValue(forKey: id)
        let wasActive = (activeCameraID == id)
        if wasActive {
            activeCameraID = nil
            cachedMediaItems.removeAll()
            fileLookup.removeAll()
            companionLookup.removeAll()
            itemIDByFileObject.removeAll()
            inFlightThumbnails.removeAll()
            thumbnailCache.removeAllObjects()
        }
        lock.unlock()
        if wasActive {
            onMediaItemsChanged?([])
        }
        if !moreGoing {
            notifyDevices()
        }
    }

    // MARK: - ICCameraDeviceDelegate
    public func device(_ device: ICDevice, didOpenSessionWithError error: Error?) {
        if let error {
            onStatusMessage?(L("打开设备会话失败：\(error.localizedDescription)（请解锁 iPhone 并点击「信任此电脑」）", "Failed to open device session: \(error.localizedDescription) (Unlock iPhone and tap 'Trust')")) 
            return
        }
        onStatusMessage?(L("会话已建立，正在读取「\(device.name ?? L("iOS 设备", "iOS Device"))」原图目录…", "Session opened; reading original media from \(device.name ?? "iOS Device")…"))
    }

    public func device(_ device: ICDevice, didCloseSessionWithError error: Error?) {}
    public func didRemove(_ device: ICDevice) {}

    public func cameraDevice(_ camera: ICCameraDevice, didAdd items: [ICCameraItem]) {
        if camera.isAccessRestrictedAppleDevice {
            onStatusMessage?(L("设备已锁定，请先在 iPhone 上解锁屏幕并点击「信任」。", "Device is locked. Unlock your iPhone and tap 'Trust'."))
        }
    }

    public func cameraDevice(_ camera: ICCameraDevice, didRemove items: [ICCameraItem]) {
        rebuildMediaItems(from: camera)
    }

    public func cameraDevice(_ camera: ICCameraDevice, didRenameItems items: [ICCameraItem]) {}
    public func cameraDevice(_ camera: ICCameraDevice, didReceiveThumbnail thumbnail: CGImage?, for item: ICCameraItem, error: Error?) {
        let objID = ObjectIdentifier(item)
        lock.lock()
        let itemID = itemIDByFileObject[objID]
        if let itemID {
            inFlightThumbnails.remove(itemID)
        }
        lock.unlock()
        guard let itemID, let cg = thumbnail else { return }
        let img = NSImage(cgImage: cg, size: NSSize(width: cg.width, height: cg.height))
        thumbnailCache.setObject(img, forKey: itemID as NSString)
        DispatchQueue.main.async { [weak self] in
            self?.onThumbnailReady?(itemID, img)
        }
    }
    public func cameraDevice(_ camera: ICCameraDevice, didReceiveMetadata metadata: [AnyHashable: Any]?, for item: ICCameraItem, error: Error?) {}
    public func cameraDevice(_ camera: ICCameraDevice, didReceivePTPEvent eventData: Data) {}
    public func cameraDeviceDidChangeCapability(_ camera: ICCameraDevice) {}
    public func cameraDevice(_ camera: ICCameraDevice, didReceiveAccessRestrictionChange restricted: Bool) {
        if !restricted {
            rebuildMediaItems(from: camera)
        }
    }

    public func deviceDidBecomeReady(withCompleteContentCatalog device: ICCameraDevice) {
        rebuildMediaItems(from: device)
    }

    public func cameraDeviceDidRemoveAccessRestriction(_ device: ICDevice) {
        if let cam = device as? ICCameraDevice {
            rebuildMediaItems(from: cam)
        }
    }

    public func cameraDeviceDidEnableAccessRestriction(_ device: ICDevice) {
        onStatusMessage?(L("设备已锁定，请解锁 iPhone 以继续访问照片与视频。", "Device is locked. Unlock your iPhone to access photos and videos."))
    }
}

/// iOS App 文件共享桥接（可选调用 Homebrew 的 libimobiledevice / afcclient，未安装时零开销并给出明确安装指引）
public enum IOSAppSharingBridge {
    public struct SharedAppEntry: Identifiable, Sendable {
        public let id: String // bundle ID
        public let displayName: String
    }

    public static func detectTools() -> (ideviceID: String?, ideviceInstaller: String?, ifuse: String?) {
        return (
            findBinary("idevice_id"),
            findBinary("ideviceinstaller"),
            findBinary("ifuse")
        )
    }

    private static func findBinary(_ name: String) -> String? {
        let candidates = ["/opt/homebrew/bin/\(name)", "/usr/local/bin/\(name)", "/usr/bin/\(name)"]
        return candidates.first { FileManager.default.isExecutableFile(atPath: $0) }
    }

    private static let mountLock = NSLock()
    private static var trackedMountPoints: Set<String> = []
    private static let udidRegex = try? NSRegularExpression(pattern: #"^[0-9A-Fa-f-]{8,64}$"#)
    private static let bundleIDRegex = try? NSRegularExpression(pattern: #"^[A-Za-z0-9][A-Za-z0-9._-]{0,254}$"#)

    /// 严格校验 UDID，阻断前导 `-` 与 CLI 参数注入
    public static func isValidUDID(_ udid: String) -> Bool {
        guard !udid.isEmpty, !udid.hasPrefix("-"), let rx = udidRegex else { return false }
        let range = NSRange(udid.startIndex..<udid.endIndex, in: udid)
        return rx.firstMatch(in: udid, options: [], range: range) != nil
    }

    /// 严格校验 Bundle ID，阻断 `../` 路径穿越与前导 `-` 参数注入
    public static func isValidBundleID(_ bundleID: String) -> Bool {
        guard !bundleID.isEmpty, !bundleID.hasPrefix("-"), !bundleID.contains(".."), let rx = bundleIDRegex else { return false }
        let range = NSRange(bundleID.startIndex..<bundleID.endIndex, in: bundleID)
        return rx.firstMatch(in: bundleID, options: [], range: range) != nil
    }

    /// 无 TOCTOU 收紧目录权限为 `0o700`；若目标为符号链接或非常规目录则返回 false
    private static func hardenDirectoryNoFollow(at url: URL, mode: mode_t = 0o700) -> Bool {
        var st = stat()
        guard lstat(url.path, &st) == 0, (st.st_mode & S_IFMT) == S_IFDIR else { return false }
        let fd = Darwin.open(url.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_NONBLOCK)
        guard fd >= 0 else { return false }
        defer { Darwin.close(fd) }
        var fst = stat()
        guard fstat(fd, &fst) == 0, (fst.st_mode & S_IFMT) == S_IFDIR else { return false }
        return fchmod(fd, mode) == 0
    }

    /// 为合法 bundleID 构造受限于 0o700 私有根目录的挂载点
    public static func safeMountPoint(forBundleID bundleID: String) -> URL? {
        guard isValidBundleID(bundleID) else { return nil }
        let baseRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("PrismIOSMounts", isDirectory: true)
            .standardizedFileURL
        try? FileManager.default.createDirectory(at: baseRoot, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        guard hardenDirectoryNoFollow(at: baseRoot, mode: 0o700) else { return nil }
        let candidate = baseRoot.appendingPathComponent(bundleID, isDirectory: true).standardizedFileURL
        let prefix = baseRoot.path.hasSuffix("/") ? baseRoot.path : baseRoot.path + "/"
        guard candidate.path.hasPrefix(prefix) else { return nil }
        return candidate
    }

    /// 自动卸载所有由 Prism 挂载的 iOS ifuse 目录；失败项保留在追踪集合中待下次重试
    public static func unmountAllTrackedMounts() {
        mountLock.lock()
        let mounts = Array(trackedMountPoints)
        mountLock.unlock()
        guard !mounts.isEmpty else { return }
        var unmounted = Set<String>()
        for path in mounts {
            let res = ToolLocator.run(executable: "/sbin/umount", arguments: [path], timeoutSeconds: 4.0)
            if res.succeeded {
                unmounted.insert(path)
            }
        }
        if !unmounted.isEmpty {
            mountLock.lock()
            trackedMountPoints.subtract(unmounted)
            mountLock.unlock()
        }
    }

    public static func connectedUDIDs() -> [String] {
        guard let bin = findBinary("idevice_id") else { return [] }
        let res = ToolLocator.run(executable: bin, arguments: ["-l"], timeoutSeconds: 5.0)
        guard res.succeeded else { return [] }
        return res.stdout
            .split(separator: "\n")
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { isValidUDID($0) }
    }

    public static func listUserApps(udid: String) -> [SharedAppEntry] {
        guard isValidUDID(udid), let bin = findBinary("ideviceinstaller") else { return [] }
        let res = ToolLocator.run(executable: bin, arguments: ["-u", udid, "-l"], timeoutSeconds: 10.0)
        guard res.succeeded else { return [] }
        var apps: [SharedAppEntry] = []
        for line in res.stdout.split(separator: "\n") {
            let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty, !trimmed.hasPrefix("CFBundleIdentifier") else { continue }
            let parts = trimmed.components(separatedBy: ",")
            if parts.count >= 3 {
                let bid = parts[0].trimmingCharacters(in: .whitespaces)
                guard isValidBundleID(bid) else { continue }
                let name = parts[2].trimmingCharacters(in: CharacterSet(charactersIn: " \""))
                apps.append(SharedAppEntry(id: bid, displayName: name.isEmpty ? bid : name))
            }
        }
        return apps.sorted { $0.displayName.localizedStandardCompare($1.displayName) == .orderedAscending }
    }

    /// 将指定 iOS App 的 Documents 目录挂载到 0o700 私有隔离临时目录并用 Prism 直接打开（需要 ifuse）
    public static func mountAppDocuments(udid: String, bundleID: String, mountPoint: URL) -> (ok: Bool, message: String) {
        guard isValidUDID(udid) else {
            return (false, L("非法设备 UDID，已拒绝挂载", "Invalid device UDID; mount refused"))
        }
        guard isValidBundleID(bundleID) else {
            return (false, L("非法 App Bundle ID，已拒绝挂载", "Invalid App Bundle ID; mount refused"))
        }
        guard let safeRoot = safeMountPoint(forBundleID: bundleID)?.deletingLastPathComponent().standardizedFileURL else {
            return (false, L("无法构造安全挂载根目录", "Failed to construct safe mount root"))
        }
        let stdMount = mountPoint.standardizedFileURL
        let rootPrefix = safeRoot.path.hasSuffix("/") ? safeRoot.path : safeRoot.path + "/"
        guard stdMount.path.hasPrefix(rootPrefix) else {
            return (false, L("挂载点越出私有安全目录，已拒绝", "Mount point escapes private sandbox directory; refused"))
        }
        guard let ifuse = findBinary("ifuse") else {
            return (false, L("未检测到 ifuse，请先安装或点击下方在系统原生设备视图中管理。", "ifuse not found. Install it or manage via the native system device view below."))
        }
        try? FileManager.default.createDirectory(at: stdMount, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        guard hardenDirectoryNoFollow(at: stdMount, mode: 0o700) else {
            return (false, L("挂载点不是安全的真实目录（拒绝符号链接），已取消挂载", "Mount point is not a safe real directory (symlinks refused); mount cancelled"))
        }
        let res = ToolLocator.run(
            executable: ifuse,
            arguments: ["--documents", bundleID, "-u", udid, stdMount.path],
            timeoutSeconds: 10.0
        )
        if res.succeeded {
            mountLock.lock()
            trackedMountPoints.insert(stdMount.path)
            mountLock.unlock()
            return (true, L("已挂载至 \(stdMount.path)", "Mounted at \(stdMount.path)"))
        }
        return (false, res.stderr.isEmpty ? L("该 App 未开启 iTunes/文件共享权限", "File Sharing is not enabled for this app") : res.stderr)
    }
}
