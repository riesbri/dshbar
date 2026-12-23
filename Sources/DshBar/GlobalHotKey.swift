import Carbon
import DshBarCore
import Foundation

private let dshBarHotKeySignature: OSType = 0x44534842 // 'DSHB'
private let dshBarHotKeyID: UInt32 = 1

private func handleDshBarHotKey(_ callRef: EventHandlerCallRef?, _ event: EventRef?,
                                _ userData: UnsafeMutableRawPointer?) -> OSStatus {
    guard let event, let userData else { return OSStatus(eventNotHandledErr) }
    var identifier = EventHotKeyID()
    let status = GetEventParameter(event, EventParamName(kEventParamDirectObject),
                                   EventParamType(typeEventHotKeyID), nil,
                                   MemoryLayout<EventHotKeyID>.size, nil, &identifier)
    guard status == noErr,
          identifier.signature == dshBarHotKeySignature,
          identifier.id == dshBarHotKeyID else {
        return OSStatus(eventNotHandledErr)
    }
    let controller = Unmanaged<GlobalHotKeyController>.fromOpaque(userData).takeUnretainedValue()
    controller.fire()
    return noErr
}

/// Carbon `RegisterEventHotKey` adapter (no third-party dependency). The hotkey is registered
/// once at launch and unregistered on termination; a conflict or registration error is returned
/// as a message for the preferences/help UI instead of crashing or trapping.
final class GlobalHotKeyController {
    private let onPressed: () -> Void
    private var hotKeyRef: EventHotKeyRef?
    private var eventHandlerRef: EventHandlerRef?

    init(onPressed: @escaping () -> Void) {
        self.onPressed = onPressed
    }

    deinit {
        unregister()
    }

    /// Registers the shortcut. Returns nil on success or a sanitized reason on failure.
    @discardableResult
    func register(_ shortcut: HotKeyShortcut = .default) -> String? {
        unregister()
        var eventType = EventTypeSpec(eventClass: OSType(kEventClassKeyboard),
                                      eventKind: UInt32(kEventHotKeyPressed))
        let installStatus = InstallEventHandler(
            GetApplicationEventTarget(), handleDshBarHotKey, 1, &eventType,
            Unmanaged.passUnretained(self).toOpaque(), &eventHandlerRef)
        guard installStatus == noErr else {
            eventHandlerRef = nil
            return Self.describe(installStatus, shortcut: shortcut)
        }
        let identifier = EventHotKeyID(signature: dshBarHotKeySignature, id: dshBarHotKeyID)
        let registerStatus = RegisterEventHotKey(
            shortcut.keyCode, Self.carbonModifiers(shortcut.modifiers), identifier,
            GetApplicationEventTarget(), 0, &hotKeyRef)
        guard registerStatus == noErr else {
            unregister()
            return Self.describe(registerStatus, shortcut: shortcut)
        }
        return nil
    }

    func unregister() {
        if let hotKeyRef {
            UnregisterEventHotKey(hotKeyRef)
            self.hotKeyRef = nil
        }
        if let eventHandlerRef {
            RemoveEventHandler(eventHandlerRef)
            self.eventHandlerRef = nil
        }
    }

    fileprivate func fire() {
        if Thread.isMainThread {
            onPressed()
        } else {
            DispatchQueue.main.async { [weak self] in self?.onPressed() }
        }
    }

    private static func carbonModifiers(_ modifiers: Set<HotKeyShortcut.Modifier>) -> UInt32 {
        var mask: UInt32 = 0
        if modifiers.contains(.control) { mask |= UInt32(controlKey) }
        if modifiers.contains(.option) { mask |= UInt32(optionKey) }
        if modifiers.contains(.shift) { mask |= UInt32(shiftKey) }
        if modifiers.contains(.command) { mask |= UInt32(cmdKey) }
        return mask
    }

    private static func describe(_ status: OSStatus, shortcut: HotKeyShortcut) -> String {
        if status == eventHotKeyExistsErr {
            return "Global hotkey \(shortcut.displayString) is already in use by another app."
        }
        return "Could not register \(shortcut.displayString) (OSStatus \(status))."
    }
}
