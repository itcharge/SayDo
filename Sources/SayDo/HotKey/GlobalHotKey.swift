import AppKit
import Carbon.HIToolbox
import Foundation
import SayDoCore

/// 全局热键（⌃⌥Space）：Carbon 负责在任意应用下接收点击（并拦截该组合键），
/// NSEvent 全局/本地监听只补语音聆听时的 Esc 取消。不跟踪长按/松开。
@MainActor
final class GlobalHotKey {
    static let shared = GlobalHotKey()

    private static let signature: OSType = 0x5343_4C4B // 'SCLK'
    private static let identifier: UInt32 = 1
    /// 同一次按键的重复/抖动事件在这段时间内忽略。
    private static let clickDebounce: TimeInterval = 0.25

    private var hotKeyRef: EventHotKeyRef?
    private var handlerRef: EventHandlerRef?
    private var globalMonitor: Any?
    private var localMonitor: Any?
    private var lastPressedAt: TimeInterval?

    /// 轻点热键：打开/收起指令框。
    var onPressed: (() -> Void)?
    /// 仅用于语音聆听中取消；是否处理由回调方按当前语音状态判断。
    var onEscape: (() -> Void)?

    private init() {}

    @discardableResult
    func register(keyCode: UInt32, modifiers: UInt32) -> Bool {
        unregister()

        var eventType = EventTypeSpec(
            eventClass: OSType(kEventClassKeyboard),
            eventKind: UInt32(kEventHotKeyPressed)
        )
        let installStatus = InstallEventHandler(
            GetApplicationEventTarget(),
            sayClickHotKeyHandler,
            1,
            &eventType,
            nil,
            &handlerRef
        )
        guard installStatus == noErr else {
            handlerRef = nil
            return false
        }

        let hotKeyID = EventHotKeyID(signature: Self.signature, id: Self.identifier)
        var ref: EventHotKeyRef?
        let status = RegisterEventHotKey(keyCode, modifiers, hotKeyID, GetApplicationEventTarget(), 0, &ref)
        guard status == noErr, let ref else {
            if let handler = handlerRef {
                RemoveEventHandler(handler)
                handlerRef = nil
            }
            return false
        }
        hotKeyRef = ref
        installEventMonitors()
        return true
    }

    func unregister() {
        lastPressedAt = nil
        if let hotKeyRef {
            UnregisterEventHotKey(hotKeyRef)
            self.hotKeyRef = nil
        }
        if let handlerRef {
            RemoveEventHandler(handlerRef)
            self.handlerRef = nil
        }
        if let globalMonitor {
            NSEvent.removeMonitor(globalMonitor)
            self.globalMonitor = nil
        }
        if let localMonitor {
            NSEvent.removeMonitor(localMonitor)
            self.localMonitor = nil
        }
    }

    // MARK: - Carbon key press

    fileprivate func firePressed() {
        let now = ProcessInfo.processInfo.systemUptime
        if let lastPressedAt, now - lastPressedAt < Self.clickDebounce {
            return
        }
        lastPressedAt = now
        onPressed?()
    }

    // MARK: - Escape

    private func installEventMonitors() {
        let mask: NSEvent.EventTypeMask = [.keyDown]

        // 注意：NSEvent 监听回调由 AppKit 直接调用，不能继承 @MainActor 隔离，
        // 否则 Swift 运行时会在回调入口做执行器检查（本机环境会直接崩溃）。
        let globalHandler: @Sendable (NSEvent) -> Void = { [weak self] event in
            guard Self.isUserEscape(event) else { return }
            Task { @MainActor [weak self] in
                self?.onEscape?()
            }
        }
        globalMonitor = NSEvent.addGlobalMonitorForEvents(matching: mask, handler: globalHandler)

        let localHandler: @Sendable (NSEvent) -> NSEvent? = { [weak self] event in
            if Self.isUserEscape(event) {
                Task { @MainActor [weak self] in
                    self?.onEscape?()
                }
            }
            return event
        }
        localMonitor = NSEvent.addLocalMonitorForEvents(matching: mask, handler: localHandler)
    }

    /// 只响应真人按下的 Esc：执行器合成的 Esc（如计划里的「按 Esc」用于关闭弹窗）带有
    /// `syntheticEventMarker`，若也被当成取消，会把 SayDo 自己的任务中途取消掉。
    nonisolated private static func isUserEscape(_ event: NSEvent) -> Bool {
        guard event.keyCode == UInt16(kVK_Escape) else { return false }
        let marker = event.cgEvent?.getIntegerValueField(.eventSourceUserData) ?? 0
        return marker != CGEventExecutor.syntheticEventMarker
    }
}

private func sayClickHotKeyHandler(
    _ nextHandler: EventHandlerCallRef?,
    _ event: EventRef?,
    _ userData: UnsafeMutableRawPointer?
) -> OSStatus {
    guard let event else { return OSStatus(eventNotHandledErr) }
    var hotKeyID = EventHotKeyID()
    let status = GetEventParameter(
        event,
        EventParamName(kEventParamDirectObject),
        EventParamType(typeEventHotKeyID),
        nil,
        MemoryLayout<EventHotKeyID>.size,
        nil,
        &hotKeyID
    )
    guard status == noErr, hotKeyID.signature == 0x5343_4C4B else {
        return OSStatus(eventNotHandledErr)
    }
    Task { @MainActor in
        GlobalHotKey.shared.firePressed()
    }
    return noErr
}
