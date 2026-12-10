// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import Carbon
import Foundation
import VaporMacCore

/// Carbon global hotkey that opens the panel, requiring no Accessibility permission.
/// The binding comes from `PanelShortcutController`; `rebind` swaps it while the app runs.
@MainActor
final class GlobalHotkey {
    private nonisolated static let signature: OSType = 0x5650_524B // 'VPRK'
    private nonisolated static let hotKeyID: UInt32 = 1

    private nonisolated(unsafe) var hotKeyRef: EventHotKeyRef?
    private nonisolated(unsafe) var eventHandlerRef: EventHandlerRef?
    private let onTrigger: @MainActor () -> Void
    /// The binding macOS has registered, or the one to restore after `suspend()`.
    private(set) var binding: ShortcutBinding?
    private var isSuspended = false

    init(onTrigger: @escaping @MainActor () -> Void) {
        self.onTrigger = onTrigger
        installHandler()
    }

    deinit {
        if let hotKeyRef {
            UnregisterEventHotKey(hotKeyRef)
        }
        if let eventHandlerRef {
            RemoveEventHandler(eventHandlerRef)
        }
    }

    /// Registers `newBinding` in place of the current one, or unregisters for `nil`.
    /// The new keys are registered before the old ones are released, so a refused binding
    /// leaves the previous shortcut working.
    func rebind(_ newBinding: ShortcutBinding?) -> ShortcutRegistrationFailure? {
        guard let newBinding else {
            releaseHotKey()
            binding = nil
            return nil
        }
        if isSuspended {
            // Recording: nothing is registered. Take the new binding when recording ends.
            binding = newBinding
            return nil
        }
        guard eventHandlerRef != nil else { return .unavailable }
        var newRef: EventHotKeyRef?
        let status = RegisterEventHotKey(
            newBinding.keyCode,
            newBinding.modifiers.rawValue,
            EventHotKeyID(signature: Self.signature, id: Self.hotKeyID),
            GetApplicationEventTarget(),
            0,
            &newRef
        )
        guard status == noErr, let newRef else {
            return ShortcutRegistrationFailure(status: status == noErr ? Int32(eventHotKeyInvalidErr) : status)
        }
        releaseHotKey()
        hotKeyRef = newRef
        binding = newBinding
        return nil
    }

    /// Releases the keys while the shortcut recorder listens, so pressing the current
    /// shortcut reaches the recorder instead of toggling the panel.
    func suspend() {
        guard !isSuspended else { return }
        releaseHotKey()
        isSuspended = true
    }

    /// Registers the binding again after `suspend()`.
    func resume() -> ShortcutRegistrationFailure? {
        guard isSuspended else { return nil }
        isSuspended = false
        let restored = binding
        binding = nil
        return rebind(restored)
    }

    func unregister() {
        releaseHotKey()
        if let eventHandlerRef {
            RemoveEventHandler(eventHandlerRef)
            self.eventHandlerRef = nil
        }
    }

    private func releaseHotKey() {
        if let hotKeyRef {
            UnregisterEventHotKey(hotKeyRef)
            self.hotKeyRef = nil
        }
    }

    private func installHandler() {
        var eventSpec = EventTypeSpec(
            eventClass: OSType(kEventClassKeyboard),
            eventKind: UInt32(kEventHotKeyPressed)
        )
        let userData = Unmanaged.passUnretained(self).toOpaque()

        let installStatus = InstallEventHandler(
            GetApplicationEventTarget(),
            { _, event, userData in
                guard let event, let userData else {
                    return OSStatus(eventNotHandledErr)
                }
                var hkID = EventHotKeyID()
                let paramStatus = GetEventParameter(
                    event,
                    EventParamName(kEventParamDirectObject),
                    EventParamType(typeEventHotKeyID),
                    nil,
                    MemoryLayout<EventHotKeyID>.size,
                    nil,
                    &hkID
                )
                guard paramStatus == noErr,
                      hkID.signature == GlobalHotkey.signature,
                      hkID.id == GlobalHotkey.hotKeyID else {
                    return OSStatus(eventNotHandledErr)
                }
                let instance = Unmanaged<GlobalHotkey>.fromOpaque(userData).takeUnretainedValue()
                MainActor.assumeIsolated {
                    instance.onTrigger()
                }
                return noErr
            },
            1,
            &eventSpec,
            userData,
            &eventHandlerRef
        )
        if installStatus != noErr {
            eventHandlerRef = nil
        }
    }
}
