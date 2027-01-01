import Foundation
import AppKit
import os

/// 轻柔的原生文件操作音效服务（默认开启，可在偏好设置中随时关闭）
public final class PrismSoundService: @unchecked Sendable {
    public static let shared = PrismSoundService()

    public enum Effect: Sendable, Hashable {
        case transferComplete
        case moveToTrash
        case emptyTrash
    }

    private let lock = NSLock()
    private var _isEnabled: Bool = true
    private var lastPlayTime: TimeInterval = 0
    private static let resolvedURLCache = OSAllocatedUnfairLock<[Effect: URL?]>(initialState: [:])

    public var isEnabled: Bool {
        get {
            lock.lock()
            defer { lock.unlock() }
            return _isEnabled
        }
        set {
            lock.lock()
            _isEnabled = newValue
            lock.unlock()
        }
    }

    private init() {}

    public func play(_ effect: Effect) {
        let now = ProcessInfo.processInfo.systemUptime
        lock.lock()
        let enabled = _isEnabled
        // 180ms 节流，避免批量操作连续叠音刺耳
        guard enabled, (now - lastPlayTime) >= 0.18 else {
            lock.unlock()
            return
        }
        lastPlayTime = now
        lock.unlock()

        DispatchQueue.main.async {
            guard let url = Self.resolveSoundURL(for: effect),
                  let sound = NSSound(contentsOf: url, byReference: true) else { return }
            sound.volume = Self.volume(for: effect)
            sound.play()
        }
    }

    private static func volume(for effect: Effect) -> Float {
        switch effect {
        case .transferComplete: return 0.34
        case .moveToTrash: return 0.36
        case .emptyTrash: return 0.32
        }
    }

    public static func resolveSoundURL(for effect: Effect) -> URL? {
        if let cached = resolvedURLCache.withLock({ $0[effect] }) {
            return cached
        }
        let candidates: [String]
        switch effect {
        case .transferComplete:
            candidates = [
                "/System/Library/Components/CoreAudio.component/Contents/SharedSupport/SystemSounds/system/Volume Mount.aif",
                "/System/Library/Sounds/Pop.aiff",
                "/System/Library/Sounds/Tink.aiff"
            ]
        case .moveToTrash:
            candidates = [
                "/System/Library/Components/CoreAudio.component/Contents/SharedSupport/SystemSounds/dock/drag to trash.aif",
                "/System/Library/Sounds/Tink.aiff"
            ]
        case .emptyTrash:
            candidates = [
                "/System/Library/Components/CoreAudio.component/Contents/SharedSupport/SystemSounds/finder/empty trash.aif",
                "/System/Library/Sounds/Blow.aiff"
            ]
        }
        let fm = FileManager.default
        let resolved: URL? = candidates.first(where: { fm.fileExists(atPath: $0) }).map { URL(fileURLWithPath: $0) }
        resolvedURLCache.withLock { $0[effect] = resolved }
        return resolved
    }
}
