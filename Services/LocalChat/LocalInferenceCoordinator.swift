import Foundation

@MainActor
final class LocalInferenceCoordinator {
    private(set) var foreground: Set<UUID> = []
    private var voice: UUID?
    private var chat: UUID?
    private var waitingChat: UUID?
    private var maintenance: UUID?
    private(set) var memoryIsCritical = false
    private var stopped = false
    var cancelChat: (() -> Void)?
    var wakeVoice: (() -> Void)?

    func beginDictation() -> UUID {
        let id = UUID()
        foreground.insert(id)
        cancelChat?()
        return id
    }

    func endDictation(_ id: UUID) {
        foreground.remove(id)
        wakeVoice?()
    }

    private var canStartBackgroundWork: Bool {
        !stopped && foreground.isEmpty && chat == nil && waitingChat == nil &&
            voice == nil && maintenance == nil && !memoryIsCritical
    }

    func reserveMaintenance() -> UUID? {
        guard canStartBackgroundWork else { return nil }
        let id = UUID()
        maintenance = id
        return id
    }

    func releaseMaintenance(_ id: UUID) {
        if maintenance == id { maintenance = nil }
        wakeVoice?()
    }

    func reserveVoice() -> UUID? {
        guard canStartBackgroundWork else { return nil }
        let id = UUID()
        voice = id
        return id
    }

    func releaseVoice(_ id: UUID) {
        if voice == id { voice = nil }
    }

    func reserveChat(onWait: () -> Void) async throws -> UUID {
        guard !stopped, foreground.isEmpty, chat == nil, waitingChat == nil, maintenance == nil else { throw LocalInferenceError.busy }
        guard !memoryIsCritical else { throw LocalInferenceError.memoryPressure }
        let id = UUID()
        waitingChat = id
        defer {
            waitingChat = nil
            if chat == nil { wakeVoice?() }
        }
        if voice != nil { onWait() }
        let deadline = ContinuousClock.now.advanced(by: .seconds(2))
        while voice != nil, .now < deadline {
            try await Task.sleep(for: .milliseconds(25))
        }
        try Task.checkCancellation()
        guard !stopped, foreground.isEmpty, voice == nil else { throw LocalInferenceError.busy }
        guard !memoryIsCritical else { throw LocalInferenceError.memoryPressure }
        chat = id
        return id
    }

    func releaseChat(_ id: UUID) {
        if chat == id { chat = nil }
        wakeVoice?()
    }

    func updateMemoryPressure(critical: Bool) {
        memoryIsCritical = critical
        if critical { cancelChat?() }
        else { wakeVoice?() }
    }

    func shutdown() {
        stopped = true
        cancelChat?()
    }
}
