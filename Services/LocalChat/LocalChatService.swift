import Foundation

nonisolated enum LocalChatError: LocalizedError, Equatable {
    case storage, missingSession, retryUnavailable, emptyMessage, promptTooLong, missingModel, incompleteResponse

    var errorDescription: String? {
        switch self {
        case .storage: "Omdo could not read the local chat history."
        case .missingSession: "This conversation is no longer available."
        case .retryUnavailable: "Only the latest reply can be retried."
        case .emptyMessage: "Enter a message before sending."
        case .promptTooLong: "This message is too long for the model's context. Shorten it and try again."
        case .missingModel: "Download a supported local text model before sending."
        case .incompleteResponse: "The local model did not finish its reply."
        }
    }
}

nonisolated enum LocalChatProgress: Sendable {
    case waitingForVoice
    case preparingModel
    case contextLimited
    case reply(String)
}

@MainActor
final class LocalChatService {
    let store: LocalChatStore
    private let runtime: LlamaTextRuntime
    private let coordinator: LocalInferenceCoordinator
    private let modelDownloads: ModelDownloadServiceProtocol
    private let prepareResources: () async throws -> Void
    private var active: (id: UUID, sessionID: UUID, task: Task<LocalChatTurn, Error>)?
    private(set) var selectedModel: RefinementModelDescriptor?
    private var selectedSessionID: UUID?
    private var activeModel: RefinementModelDescriptor?
    private var selectingModel: RefinementModelDescriptor?
    private var selectionVersion = UUID()
    private var deletingModels: Set<RefinementModelDescriptor> = []
    private var deletingSessions: Set<UUID> = []
    private var stopped = false

    var protectedModels: Set<RefinementModelDescriptor> {
        Set([selectedModel, activeModel, selectingModel].compactMap { $0 })
    }

    init(store: LocalChatStore, runtime: LlamaTextRuntime, coordinator: LocalInferenceCoordinator,
         modelDownloads: ModelDownloadServiceProtocol, prepareResources: @escaping () async throws -> Void) {
        self.store = store
        self.runtime = runtime
        self.coordinator = coordinator
        self.modelDownloads = modelDownloads
        self.prepareResources = prepareResources
    }

    func create(preferredModel: RefinementModelDescriptor) async throws -> LocalChatSession {
        let model = isSupported(preferredModel) && modelDownloads.isRefinementModelPrepared(preferredModel)
            ? preferredModel : .qwen35TwoB
        guard isSupported(model) else { throw LocalChatError.missingModel }
        return try await store.create(model: model)
    }

    func select(_ sessionID: UUID?) async throws {
        let version = UUID()
        selectionVersion = version
        guard let sessionID else {
            selectedSessionID = nil
            selectedModel = nil
            return
        }
        guard !deletingSessions.contains(sessionID) else { throw LocalChatError.missingSession }
        guard selectingModel == nil else { throw LocalInferenceError.busy }
        let model = try await store.model(for: sessionID)
        guard selectionVersion == version, !deletingSessions.contains(sessionID) else { throw CancellationError() }
        guard !deletingModels.contains(model) else { throw LocalInferenceError.modelInUse }
        selectedSessionID = sessionID
        selectedModel = model
    }

    func setModel(_ model: RefinementModelDescriptor, for sessionID: UUID) async throws {
        guard active == nil, selectingModel == nil, !deletingModels.contains(model),
              !deletingSessions.contains(sessionID) else {
            throw LocalInferenceError.modelInUse
        }
        guard isSupported(model) else { throw LocalChatError.missingModel }
        selectionVersion = UUID()
        selectingModel = model
        defer { selectingModel = nil }
        try await store.setModel(model, for: sessionID)
        if selectedSessionID == sessionID { selectedModel = model }
    }

    func reserveDeletion(_ models: Set<RefinementModelDescriptor>) throws {
        guard deletingModels.isDisjoint(with: models), models.isDisjoint(with: protectedModels) else {
            throw LocalInferenceError.modelInUse
        }
        deletingModels.formUnion(models)
    }

    func releaseDeletion(_ models: Set<RefinementModelDescriptor>) {
        deletingModels.subtract(models)
    }

    func send(_ text: String, in sessionID: UUID, progress: @escaping @MainActor (LocalChatProgress) -> Void) async throws -> LocalChatTurn {
        let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { throw LocalChatError.emptyMessage }
        guard text.utf8.count <= 128 * 1024 else { throw LocalChatError.promptTooLong }
        return try await run(in: sessionID, message: text, retry: nil, progress: progress)
    }

    func retry(_ turnID: UUID, in sessionID: UUID, progress: @escaping @MainActor (LocalChatProgress) -> Void) async throws -> LocalChatTurn {
        try await run(in: sessionID, message: nil, retry: turnID, progress: progress)
    }

    func stop() {
        active?.task.cancel()
    }

    func delete(_ sessionID: UUID) async throws {
        guard deletingSessions.insert(sessionID).inserted else { throw LocalChatError.missingSession }
        selectionVersion = UUID()
        defer { deletingSessions.remove(sessionID) }
        if let active, active.sessionID == sessionID {
            active.task.cancel()
            _ = await active.task.result
        }
        try await store.delete(sessionID)
        if selectedSessionID == sessionID {
            selectedSessionID = nil
            selectedModel = nil
        }
    }

    func shutdown() async {
        stopped = true
        if let active {
            active.task.cancel()
            _ = await active.task.result
        }
    }

    private func run(in sessionID: UUID, message: String?, retry: UUID?,
                     progress: @escaping @MainActor (LocalChatProgress) -> Void) async throws -> LocalChatTurn {
        guard !stopped, active == nil, selectingModel == nil, !deletingSessions.contains(sessionID) else { throw LocalInferenceError.busy }
        let id = UUID()
        let task = Task {
            try await self.generate(in: sessionID, message: message, retry: retry) { [weak self] event in
                guard self?.active?.id == id, self?.active?.task.isCancelled == false,
                      self?.deletingSessions.contains(sessionID) == false, !Task.isCancelled else { return }
                progress(event)
            }
        }
        active = (id, sessionID, task)
        defer { active = nil }
        return try await withTaskCancellationHandler {
            try await task.value
        } onCancel: {
            task.cancel()
        }
    }

    private func generate(in sessionID: UUID, message: String?, retry: UUID?,
                          progress: @escaping @MainActor (LocalChatProgress) -> Void) async throws -> LocalChatTurn {
        let claim = try await coordinator.reserveChat { progress(.waitingForVoice) }
        defer { coordinator.releaseChat(claim) }
        let model = try await store.model(for: sessionID)
        guard !deletingModels.contains(model), isSupported(model) else { throw LocalChatError.missingModel }
        activeModel = model
        defer { activeModel = nil }
        progress(.preparingModel)
        guard let url = await modelDownloads.verifiedRefinementModelURL(for: model) else { throw LocalChatError.missingModel }
        try Task.checkCancellation()
        try await prepareResources()
        try Task.checkCancellation()

        let draft = try await store.draft(in: sessionID, message: message, retry: retry)
        return try await runtime.withModel(url, for: .chat) { [store] endpoint in
            let prompt = try await LocalChatPrompt.build(for: draft, store: store, endpoint: endpoint)
            try Task.checkCancellation()
            if prompt.limited { await progress(.contextLimited) }
            try Task.checkCancellation()

            let attempt = try await store.start(draft)
            let output = LocalChatOutput(store: store, attempt: attempt, progress: progress)
            do {
                let status = try await endpoint.streamChat(messages: prompt.messages, replyTokens: LocalChatPrompt.replyTokens) {
                    try await output.append($0)
                }
                return try await output.finish(status)
            } catch {
                let interrupted = Task.isCancelled || error is CancellationError
                _ = try await output.finish(interrupted ? .interrupted : .failed, publish: false)
                throw error
            }
        }
    }

    private func isSupported(_ model: RefinementModelDescriptor) -> Bool {
        RefinementModelDescriptor.allCases.contains(model) &&
            ProcessInfo.processInfo.physicalMemory / 1_073_741_824 >= UInt64(model.minimumMemoryGB)
    }
}

nonisolated private struct LocalChatPrompt {
    static let replyTokens = 768
    let messages: [[String: String]]
    let limited: Bool

    static func build(for draft: LocalChatStore.Draft, store: LocalChatStore, endpoint: LlamaEndpoint) async throws -> Self {
        let instructions = ["role": "system", "content": "You are Omdo's local assistant. Answer clearly and directly."]
        let user = ["role": "user", "content": draft.user]
        let maximum = LlamaTextRuntime.contextSize - replyTokens
        let base = [instructions, user]
        guard try await endpoint.promptTokenCount(messages: base) <= maximum else { throw LocalChatError.promptTooLong }
        var recent: [LocalChatTurn] = []
        var before = draft.sequence
        let batchSize = 8

        func messages(_ turns: [LocalChatTurn]) -> [[String: String]] {
            [instructions] + turns.flatMap {
                [["role": "user", "content": $0.user], ["role": "assistant", "content": $0.assistant]]
            } + [user]
        }

        while true {
            try Task.checkCancellation()
            let older = try await store.turns(in: draft.sessionID, before: before, limit: batchSize, contextOnly: true)
            guard let first = older.first else { return Self(messages: messages(recent), limited: false) }
            var candidate = older + recent
            while try await endpoint.promptTokenCount(messages: messages(candidate)) > maximum {
                candidate.removeFirst()
            }
            if candidate.count < older.count + recent.count {
                return Self(messages: messages(candidate), limited: true)
            }
            recent = candidate
            before = first.sequence
            if older.count < batchSize { return Self(messages: messages(recent), limited: false) }
        }
    }
}

private actor LocalChatOutput {
    private let store: LocalChatStore
    private let attempt: LocalChatStore.Attempt
    private let progress: @MainActor (LocalChatProgress) -> Void
    private var text = ""
    private var nextUpdate = ContinuousClock.now
    private var nextCheckpoint = ContinuousClock.now.advanced(by: .seconds(1))

    init(store: LocalChatStore, attempt: LocalChatStore.Attempt,
         progress: @escaping @MainActor (LocalChatProgress) -> Void) {
        self.store = store
        self.attempt = attempt
        self.progress = progress
    }

    func append(_ delta: String) async throws {
        try Task.checkCancellation()
        text += delta
        if .now >= nextCheckpoint {
            try await store.save(attempt, assistant: text, status: .generating)
            nextCheckpoint = .now.advanced(by: .seconds(1))
        }
        try Task.checkCancellation()
        if .now >= nextUpdate {
            await progress(.reply(text))
            nextUpdate = .now.advanced(by: .milliseconds(45))
        }
    }

    func finish(_ status: LocalChatTurn.Status, publish: Bool = true) async throws -> LocalChatTurn {
        try await store.save(attempt, assistant: text, status: status)
        if publish { await progress(.reply(text)) }
        return LocalChatTurn(id: attempt.turnID, sequence: attempt.sequence, user: attempt.user, assistant: text, status: status)
    }
}

