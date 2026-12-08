import Carbon
import Foundation

enum GlobalHotkeyAction {
    case toggleDictation
    case playAgentResponse
}

@MainActor
protocol HotkeyServiceProtocol: AnyObject {
    func register(
        _ shortcut: GlobalShortcutDescriptor,
        for action: GlobalHotkeyAction,
        handler: @escaping () -> Void
    ) throws
    func unregister(_ action: GlobalHotkeyAction)
}

enum HotkeyServiceError: LocalizedError {
    case unableToInstallHandler
    case invalidShortcut
    case unableToRegisterShortcut(shortcut: GlobalShortcutDescriptor, status: OSStatus)

    var errorDescription: String? {
        switch self {
        case .unableToInstallHandler:
            return "Omdo could not install its global hotkey handler."
        case .invalidShortcut:
            return "Choose a shortcut with at least one modifier and a key."
        case .unableToRegisterShortcut(let shortcut, let status):
            return "Omdo could not register \(shortcut.displayValue) as a global shortcut. It may already be in use. (OSStatus \(status))."
        }
    }
}

@MainActor
final class CarbonHotkeyService: HotkeyServiceProtocol {
    private static let hotKeySignature = fourCharCode("DFHK")

    private struct Registration {
        let id: UInt32
        let reference: EventHotKeyRef
        let handler: () -> Void
    }

    private var registrations: [GlobalHotkeyAction: Registration] = [:]
    private var eventHandlerRef: EventHandlerRef?
    private var nextRegistrationID: UInt32 = 0

    func register(
        _ shortcut: GlobalShortcutDescriptor,
        for action: GlobalHotkeyAction,
        handler: @escaping () -> Void
    ) throws {
        guard shortcut.isValid else {
            throw HotkeyServiceError.invalidShortcut
        }

        unregister(action)
        try installEventHandlerIfNeeded()

        nextRegistrationID &+= 1
        var hotKeyRef: EventHotKeyRef?
        let hotKeyID = EventHotKeyID(signature: Self.hotKeySignature, id: nextRegistrationID)
        let registerStatus = RegisterEventHotKey(
            shortcut.keyCode,
            shortcut.modifierFlags,
            hotKeyID,
            GetApplicationEventTarget(),
            0,
            &hotKeyRef
        )

        guard registerStatus == noErr, let hotKeyRef else {
            removeEventHandlerIfUnused()
            throw HotkeyServiceError.unableToRegisterShortcut(
                shortcut: shortcut,
                status: registerStatus
            )
        }

        registrations[action] = Registration(id: hotKeyID.id, reference: hotKeyRef, handler: handler)
    }

    func unregister(_ action: GlobalHotkeyAction) {
        if let registration = registrations.removeValue(forKey: action) {
            UnregisterEventHotKey(registration.reference)
        }
        removeEventHandlerIfUnused()
    }

    private func installEventHandlerIfNeeded() throws {
        guard eventHandlerRef == nil else { return }

        var eventType = EventTypeSpec(
            eventClass: OSType(kEventClassKeyboard),
            eventKind: UInt32(kEventHotKeyPressed)
        )
        let installStatus = InstallEventHandler(
            GetApplicationEventTarget(),
            { _, eventRef, userData in
                guard let userData, let eventRef else { return OSStatus(eventNotHandledErr) }

                let service = Unmanaged<CarbonHotkeyService>
                    .fromOpaque(userData)
                    .takeUnretainedValue()
                return service.handle(eventRef: eventRef)
            },
            1,
            &eventType,
            UnsafeMutableRawPointer(Unmanaged.passUnretained(self).toOpaque()),
            &eventHandlerRef
        )

        guard installStatus == noErr else {
            throw HotkeyServiceError.unableToInstallHandler
        }
    }

    private func removeEventHandlerIfUnused() {
        if registrations.isEmpty, let eventHandlerRef {
            RemoveEventHandler(eventHandlerRef)
            self.eventHandlerRef = nil
        }
    }

    private func handle(eventRef: EventRef) -> OSStatus {
        var hotKeyID = EventHotKeyID()
        let status = GetEventParameter(
            eventRef,
            EventParamName(kEventParamDirectObject),
            EventParamType(typeEventHotKeyID),
            nil,
            MemoryLayout<EventHotKeyID>.size,
            nil,
            &hotKeyID
        )

        guard status == noErr, hotKeyID.signature == Self.hotKeySignature else {
            return OSStatus(eventNotHandledErr)
        }

        Task { @MainActor [weak self, id = hotKeyID.id] in
            self?.registrations.values.first(where: { $0.id == id })?.handler()
        }
        return noErr
    }
}

private func fourCharCode(_ string: String) -> FourCharCode {
    string.utf8.reduce(0) { partialResult, character in
        (partialResult << 8) + FourCharCode(character)
    }
}
