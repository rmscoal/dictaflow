import Darwin
import Foundation
import OSLog

nonisolated enum LocalInferenceError: LocalizedError {
    case unavailable, busy, deadline, rejected, invalidResponse, retirement, modelInUse, memoryPressure

    var errorDescription: String? {
        switch self {
        case .unavailable: "The bundled local text engine is unavailable."
        case .busy: "The local text engine is busy. Try again shortly."
        case .deadline: "The local text model took too long to become ready."
        case .rejected: "The local text engine rejected the request."
        case .invalidResponse: "The local text engine returned an invalid response."
        case .retirement: "The previous local text worker has not stopped."
        case .modelInUse: "The local model is in use. Try again after processing finishes."
        case .memoryPressure: "There is not enough memory to load another local model right now."
        }
    }
}

actor LlamaTextRuntime {
    enum Work: Equatable, Sendable { case prewarm, refinement, chat }

    static let contextSize = 4096
    private struct ModelFile: Equatable {
        let url: URL
        let inode: UInt64?
        let modifiedAt: Date?
        let size: UInt64?

        init(_ url: URL) {
            let attributes = try? FileManager.default.attributesOfItem(atPath: url.path)
            self.url = url
            inode = (attributes?[.systemFileNumber] as? NSNumber)?.uint64Value
            modifiedAt = attributes?[.modificationDate] as? Date
            size = (attributes?[.size] as? NSNumber)?.uint64Value
        }
    }

    private struct Worker {
        let process: Process
        let model: ModelFile
        var modelURL: URL { model.url }
        let endpoint: LlamaEndpoint
        var ready = false
    }

    private struct Operation {
        let id: UUID
        let work: Work
        let modelURL: URL
        let cancel: @Sendable () -> Void
    }

    private let executableURL: URL?
    private let session: URLSession
    private let usesFixtureSession: Bool
    private let idleSleepSeconds: Int
    private let logger = Logger(subsystem: "DictaFlow", category: "LocalInference")
    private var worker: Worker?
    private var active: Operation?
    private var retiring: Task<Bool, Never>?
    private var idleExit: Task<Void, Never>?
    private var deletionURLs: Set<URL> = []
    private var chatUsedWorker = false
    private var memoryIsCritical = false
    private var evictWhenIdle = false
    private var pressureRevision = 0
    private var shuttingDown = false

    init(executableURL: URL? = nil, urlSession: URLSession? = nil, idleSleepSeconds: Int = 300) {
        self.executableURL = executableURL
        self.session = urlSession ?? LlamaEndpoint.makeSession()
        self.usesFixtureSession = urlSession != nil
        self.idleSleepSeconds = idleSleepSeconds
    }

    var isAvailable: Bool { runtimeURL != nil }
    var baseURL: URL? { worker?.endpoint.baseURL }

    func isWorkerSleeping() async throws -> Bool {
        guard let worker else { throw LocalInferenceError.unavailable }
        return try await worker.endpoint.isSleeping()
    }

    func prepare(modelURL: URL, forDictation: Bool = false) async throws {
        do {
            try await withModel(modelURL, for: .prewarm, dictationPrewarm: forDictation) { _ in }
        } catch LocalInferenceError.busy {
            // The actual refinement can request a switch when it needs the model.
        }
    }

    func withModel<Result: Sendable>(
        _ modelURL: URL,
        for work: Work,
        dictationPrewarm: Bool = false,
        perform: @escaping @Sendable (LlamaEndpoint) async throws -> Result
    ) async throws -> Result {
        let modelURL = Self.canonicalURL(modelURL)
        let isDictation = work == .refinement || dictationPrewarm
        let needsChatModelSwap = chatUsedWorker && worker.map { $0.modelURL != modelURL } == true
        let contended = isDictation && (active?.work == .chat || needsChatModelSwap || retiring != nil)
        let displacesPrewarm = work == .chat && active.map { $0.work == .prewarm && $0.modelURL != modelURL } == true
        let admissionDeadline = ContinuousClock.now.advanced(by: .seconds(contended || displacesPrewarm ? 2 : 120))
        while active != nil || retiring != nil {
            try Task.checkCancellation()
            if let active {
                switch (work, active.work) {
                case (.refinement, .chat):
                    active.cancel()
                case (.prewarm, .chat) where dictationPrewarm:
                    active.cancel()
                case (.chat, .prewarm) where active.modelURL != modelURL:
                    active.cancel()
                case (.chat, .refinement), (.chat, .chat), (.prewarm, .chat), (.prewarm, .refinement):
                    throw LocalInferenceError.busy
                default:
                    break
                }
            }
            guard .now < admissionDeadline else { throw LocalInferenceError.busy }
            try await Task.sleep(for: .milliseconds(20))
        }
        try Task.checkCancellation()
        guard !shuttingDown, !deletionURLs.contains(modelURL) else { throw LocalInferenceError.busy }
        if work == .prewarm, !dictationPrewarm, worker.map({ $0.modelURL != modelURL }) == true {
            throw LocalInferenceError.busy
        }

        if needsChatModelSwap, contended {
            _ = startRetirement()
            while retiring != nil, .now < admissionDeadline {
                try await Task.sleep(for: .milliseconds(20))
            }
            guard worker == nil, .now < admissionDeadline else { throw LocalInferenceError.busy }
            // Starting retirement gives the actor a chance to admit another operation.
            guard active == nil, !shuttingDown, !deletionURLs.contains(modelURL) else { throw LocalInferenceError.busy }
        }
        if work == .chat { chatUsedWorker = true }
        if work == .refinement || dictationPrewarm { chatUsedWorker = false }

        let id = UUID()
        let streamState = work == .chat ? LlamaStreamState() : nil
        idleExit?.cancel()
        idleExit = nil
        let task = Task {
            try Task.checkCancellation()
            var endpoint = try await self.prepareWorker(modelURL: modelURL)
            endpoint.streamState = streamState
            try Task.checkCancellation()
            return try await perform(endpoint)
        }
        active = Operation(id: id, work: work, modelURL: modelURL, cancel: { task.cancel() })

        let value: Result
        do {
            value = try await withTaskCancellationHandler {
                try await task.value
            } onCancel: {
                task.cancel()
            }
        } catch {
            let abandonedChat = work == .chat && (error as? LocalChatError) != .promptTooLong
            if task.isCancelled || error is URLError || error is CancellationError || worker?.ready == false || abandonedChat {
                // Before any stream output, an idle slot could belong to a request the server has yet to accept.
                let accepted = await streamState?.accepted == true
                let drained = accepted && task.isCancelled ? await waitForChatSlot() : false
                if !drained { _ = await retireWorker() }
            }
            finish(id)
            throw task.isCancelled ? CancellationError() : error
        }
        finish(id)
        try Task.checkCancellation()
        if task.isCancelled { throw CancellationError() }
        return value
    }

    func stopRefinement() async {
        if let active {
            guard active.work != .chat else { return }
            active.cancel()
            _ = await retireWorker()
            let deadline = ContinuousClock.now.advanced(by: .milliseconds(500))
            while self.active?.id == active.id, .now < deadline, !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(20))
            }
        } else if !chatUsedWorker {
            _ = await retireWorker()
        }
    }

    func retireIdleWorker() async throws {
        guard active == nil else { throw LocalInferenceError.busy }
        guard await retireWorker() else { throw LocalInferenceError.retirement }
    }

    func retireForSpeech(interruptChat: Bool = true) async throws {
        let deadline = ContinuousClock.now.advanced(by: .seconds(2))
        while let active {
            guard .now < deadline else { throw LocalInferenceError.busy }
            if active.work == .prewarm || (interruptChat && active.work == .chat) { active.cancel() }
            try await Task.sleep(for: .milliseconds(20))
        }
        try await retireIdleWorker()
    }

    func reserveDeletion(of urls: [URL]) async throws {
        let urls = Set(urls.map(Self.canonicalURL))
        guard deletionURLs.isDisjoint(with: urls),
              active.map({ !urls.contains($0.modelURL) }) ?? true else { throw LocalInferenceError.modelInUse }
        deletionURLs.formUnion(urls)
        if let worker, urls.contains(worker.modelURL), !(await retireWorker()) {
            deletionURLs.subtract(urls)
            throw LocalInferenceError.retirement
        }
    }

    func releaseDeletion(of urls: [URL]) {
        deletionURLs.subtract(urls.map(Self.canonicalURL))
    }

    func updateMemoryPressure(critical: Bool, evictIdle: Bool, revision: Int) async {
        guard revision > pressureRevision else { return }
        pressureRevision = revision
        memoryIsCritical = critical
        evictWhenIdle = evictIdle
        if critical, active?.work == .chat || active?.work == .prewarm { active?.cancel() }
        if evictIdle, active == nil { _ = await retireWorker() }
    }

    func shutdown() async {
        shuttingDown = true
        idleExit?.cancel()
        active?.cancel()
        if !usesFixtureSession { session.invalidateAndCancel() }
        _ = await retireWorker()
    }

    private var runtimeURL: URL? {
        guard let url = executableURL ?? Bundle.main.url(forAuxiliaryExecutable: "llama-server"),
              FileManager.default.isExecutableFile(atPath: url.path) else { return nil }
        return url
    }

    private func prepareWorker(modelURL: URL) async throws -> LlamaEndpoint {
        let deadline = ContinuousClock.now.advanced(by: .seconds(120))
        let model = ModelFile(modelURL)
        if let worker, worker.model == model, worker.ready, worker.process.isRunning {
            try await wake(worker.endpoint, deadline: deadline)
            return worker.endpoint
        }

        guard !memoryIsCritical else { throw LocalInferenceError.memoryPressure }
        guard await retireWorker() else { throw LocalInferenceError.retirement }
        try Task.checkCancellation()
        guard !shuttingDown, .now < deadline else { throw LocalInferenceError.deadline }
        guard let executable = runtimeURL else { throw LocalInferenceError.unavailable }

        let port = try Self.availableLocalPort()
        let endpoint = LlamaEndpoint(baseURL: URL(string: "http://127.0.0.1:\(port)")!, apiKey: UUID().uuidString, session: session)
        let process = Process()
        process.executableURL = executable
        process.arguments = [
            "--model", modelURL.path, "--host", "127.0.0.1", "--port", String(port),
            "--n-gpu-layers", "all", "--flash-attn", "auto",
            "--threads", String(max(2, ProcessInfo.processInfo.activeProcessorCount - 2)),
            "--threads-batch", String(max(2, ProcessInfo.processInfo.activeProcessorCount - 2)),
            "--ctx-size", String(Self.contextSize), "--batch-size", "512", "--parallel", "1",
            "--sleep-idle-seconds", String(idleSleepSeconds), "--no-context-shift", "--cache-ram", "256",
            "--chat-template-kwargs", "{\"enable_thinking\":false}", "--reasoning-budget", "0",
            "--no-ui", "--no-webui", "--log-disable"
        ]
        var environment = ProcessInfo.processInfo.environment.filter { !$0.key.hasPrefix("LLAMA_") }
        environment["LLAMA_API_KEY"] = endpoint.apiKey
        process.environment = environment
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try process.run()
        worker = Worker(process: process, model: model, endpoint: endpoint)

        while .now < deadline {
            try Task.checkCancellation()
            guard process.isRunning else { throw LocalInferenceError.unavailable }
            if try await endpoint.isReady(deadline: deadline, expectedModel: usesFixtureSession ? nil : modelURL),
               process.isRunning {
                try Task.checkCancellation()
                try await wake(endpoint, deadline: deadline)
                worker?.ready = true
                return endpoint
            }
            try await Task.sleep(for: .milliseconds(250))
        }
        throw LocalInferenceError.deadline
    }

    private func wake(_ endpoint: LlamaEndpoint, deadline: ContinuousClock.Instant) async throws {
        if try await endpoint.isSleeping(deadline: deadline) {
            guard !memoryIsCritical else { throw LocalInferenceError.memoryPressure }
            try await endpoint.wake(deadline: deadline)
        }
    }

    private func finish(_ id: UUID) {
        guard active?.id == id else { return }
        active = nil
        guard worker != nil, retiring == nil, !shuttingDown else { return }
        let delay = evictWhenIdle ? 0 : max(idleSleepSeconds + 60, 120)
        idleExit = Task {
            if delay > 0 {
                do { try await Task.sleep(for: .seconds(delay)) }
                catch { return }
            }
            guard !Task.isCancelled, self.active == nil else { return }
            _ = await self.retireWorker()
        }
    }

    private func waitForChatSlot() async -> Bool {
        guard let worker, worker.ready, worker.process.isRunning else { return false }
        let endpoint = worker.endpoint
        return await Task.detached {
            let deadline = ContinuousClock.now.advanced(by: .milliseconds(350))
            while .now < deadline {
                if (try? await endpoint.isSlotIdle(timeout: 0.1)) == true { return true }
                try? await Task.sleep(for: .milliseconds(25))
            }
            return false
        }.value
    }

    private func retireWorker() async -> Bool {
        guard let task = startRetirement() else { return true }
        return await task.value
    }

    private func startRetirement() -> Task<Bool, Never>? {
        if let retiring { return retiring }
        guard let process = worker?.process else { return nil }
        worker?.ready = false
        let task = Task {
            let exited = await Task.detached {
                guard process.isRunning else { return true }
                process.terminate()
                if await Self.waitForExit(process, within: .milliseconds(750)) { return true }
                if process.isRunning { Darwin.kill(process.processIdentifier, SIGKILL) }
                return await Self.waitForExit(process, within: .milliseconds(500))
            }.value
            if exited {
                if self.worker?.process === process { self.worker = nil }
            } else {
                self.logger.error("Text inference worker exit could not be confirmed.")
            }
            self.retiring = nil
            return exited
        }
        retiring = task
        return task
    }

    private static func waitForExit(_ process: Process, within duration: Duration) async -> Bool {
        let deadline = ContinuousClock.now.advanced(by: duration)
        while process.isRunning, .now < deadline {
            try? await Task.sleep(for: .milliseconds(20))
        }
        return !process.isRunning
    }

    private static func canonicalURL(_ url: URL) -> URL {
        url.standardizedFileURL.resolvingSymlinksInPath()
    }

    nonisolated private static func availableLocalPort() throws -> Int {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { throw LocalInferenceError.unavailable }
        defer { Darwin.close(fd) }
        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_addr = in_addr(s_addr: inet_addr("127.0.0.1"))
        let result = withUnsafePointer(to: &address) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) } }
        guard result == 0 else { throw LocalInferenceError.unavailable }
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        let inspected = withUnsafeMutablePointer(to: &address) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(fd, $0, &length) } }
        guard inspected == 0 else { throw LocalInferenceError.unavailable }
        return Int(UInt16(bigEndian: address.sin_port))
    }
}
