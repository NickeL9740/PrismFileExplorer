import Foundation
import Carbon
import PrismCore

/// 基于 Carbon RegisterEventHotKey 的系统级全局快捷键（零辅助功能权限痛点，支持 ⌥Space、⇧⌘V 与 ⌃V）
@MainActor
public final class GlobalHotkeyManager {
    public static let shared = GlobalHotkeyManager()

    public var onQuickSearch: (() -> Void)?
    public var onClipboardHistory: (() -> Void)?

    private var eventHandlerRef: EventHandlerRef?
    private var hotKeyRefs: [EventHotKeyRef?] = []
    private let signature: OSType = 0x5052534D // 'PRSM'
    private var lastConfig: (enable: Bool, preset: GlobalClipboardHotkeyPreset, custom: KeyShortcut?)?
    public private(set) var isSuspended: Bool = false
    public private(set) var lastClipboardRegistrationStatus: OSStatus = noErr
    public private(set) var registeredHotKeyIDs: [UInt32] = []

    private init() {}

    public func registerDefaults(
        enableControlVClipboard: Bool = ThemeConfig.load().enableGlobalClipboardHotkey,
        preset: GlobalClipboardHotkeyPreset = ThemeConfig.load().globalClipboardHotkeyPreset,
        customShortcut: KeyShortcut? = ThemeConfig.load().customGlobalClipboardHotkey
    ) {
        lastConfig = (enableControlVClipboard, preset, customShortcut)
        unregisterAll()
        lastClipboardRegistrationStatus = noErr
        guard !isSuspended else { return }

        var eventType = EventTypeSpec(
            eventClass: OSType(kEventClassKeyboard),
            eventKind: UInt32(kEventHotKeyPressed)
        )

        let selfPtr = Unmanaged.passUnretained(self).toOpaque()
        let status = InstallEventHandler(
            GetApplicationEventTarget(),
            { _, eventRef, userData -> OSStatus in
                guard let userData, let eventRef else { return noErr }
                var hotKeyID = EventHotKeyID()
                let err = GetEventParameter(
                    eventRef,
                    EventParamName(kEventParamDirectObject),
                    EventParamType(typeEventHotKeyID),
                    nil,
                    MemoryLayout<EventHotKeyID>.size,
                    nil,
                    &hotKeyID
                )
                guard err == noErr else { return err }
                let manager = Unmanaged<GlobalHotkeyManager>.fromOpaque(userData).takeUnretainedValue()
                let id = hotKeyID.id
                DispatchQueue.main.async {
                    manager.handleHotKey(id: id)
                }
                return noErr
            },
            1,
            &eventType,
            selfPtr,
            &eventHandlerRef
        )
        guard status == noErr else { return }

        // 1: ⌥Space -> 全局快速模糊搜索 (Command Palette)
        _ = registerHotKey(id: 1, keyCode: UInt32(kVK_Space), modifiers: UInt32(optionKey))
        // 仅当用户开启全局剪贴板开关且选定了有效热键时才注册唯一剪贴板热键（不再无条件强制抢占系统 ⇧⌘V）
        if enableControlVClipboard {
            let activeShortcut: KeyShortcut? = (preset == .custom) ? customShortcut : preset.presetShortcut
            if let shortcut = activeShortcut,
               let keyCode = shortcut.carbonKeyCode,
               shortcut.carbonModifiers != 0 {
                lastClipboardRegistrationStatus = registerHotKey(id: 3, keyCode: keyCode, modifiers: shortcut.carbonModifiers)
            }
        }
    }

    /// 录制快捷键期间临时挂起 Carbon 全局热键，防止按下当前热键时被系统提前拦截
    public func setSuspended(_ suspended: Bool) {
        guard isSuspended != suspended else { return }
        isSuspended = suspended
        if suspended {
            unregisterAll()
        } else if let cfg = lastConfig {
            registerDefaults(enableControlVClipboard: cfg.enable, preset: cfg.preset, customShortcut: cfg.custom)
        }
    }

    @discardableResult
    private func registerHotKey(id: UInt32, keyCode: UInt32, modifiers: UInt32) -> OSStatus {
        var ref: EventHotKeyRef?
        let hkID = EventHotKeyID(signature: signature, id: id)
        let st = RegisterEventHotKey(keyCode, modifiers, hkID, GetApplicationEventTarget(), 0, &ref)
        if st == noErr {
            hotKeyRefs.append(ref)
            registeredHotKeyIDs.append(id)
        }
        return st
    }

    private func handleHotKey(id: UInt32) {
        guard !isSuspended else { return }
        switch id {
        case 1: onQuickSearch?()
        case 2, 3: onClipboardHistory?()
        default: break
        }
    }

    public func unregisterAll() {
        for ref in hotKeyRefs {
            if let ref { UnregisterEventHotKey(ref) }
        }
        hotKeyRefs.removeAll()
        registeredHotKeyIDs.removeAll()
        if let handler = eventHandlerRef {
            RemoveEventHandler(handler)
            eventHandlerRef = nil
        }
    }
}
