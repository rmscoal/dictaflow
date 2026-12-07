import Foundation
import OSLog

nonisolated protocol TranscriptRefinementServiceProtocol: AnyObject {
    func isRuntimeAvailable(for model: RefinementModelDescriptor) async -> Bool
    func prepare(modelURL: URL) async throws
    func prepare(modelURL: URL, forDictation: Bool) async throws
    func reloadModels() async
    func stop() async
    func refine(transcript: String, whisperTaskMode: WhisperTaskMode, modelURL: URL,
                configuration: RefinementConfiguration, promptTemplate: String) async throws -> TranscriptRefinementResult
}

extension TranscriptRefinementServiceProtocol {
    nonisolated func prepare(modelURL: URL, forDictation: Bool) async throws {
        try await prepare(modelURL: modelURL)
    }
}

nonisolated enum TranscriptRefinementServiceError: LocalizedError {
    case missingRuntime
    case failedToRun(String)
    case timedOut
    case emptyOutput
    case incompleteOutput

    var errorDescription: String? {
        switch self {
        case .missingRuntime: "The local refinement runtime is unavailable. Reinstall Omdo and try again."
        case .failedToRun(let details): "The local model could not clean the transcript. \(details)"
        case .timedOut: "The local refinement model took too long to respond."
        case .emptyOutput: "The local refinement model returned an empty result."
        case .incompleteOutput: "The refinement was incomplete. Your original transcript will be used."
        }
    }
}

actor LlamaCLITranscriptRefinementService: TranscriptRefinementServiceProtocol {
    private let runtime: LlamaTextRuntime
    private let logger = Logger(subsystem: "DictaFlow", category: "Refinement")

    init(runtime: LlamaTextRuntime) {
        self.runtime = runtime
    }

    init(executableURL: URL? = nil, urlSession: URLSession? = nil, idleSleepSeconds: Int = 300) {
        self.runtime = LlamaTextRuntime(executableURL: executableURL, urlSession: urlSession, idleSleepSeconds: idleSleepSeconds)
    }

    var baseURL: URL? { get async { await runtime.baseURL } }

    func isWorkerSleeping() async throws -> Bool {
        try await runtime.isWorkerSleeping()
    }

    func isRuntimeAvailable(for model: RefinementModelDescriptor) async -> Bool {
        await runtime.isAvailable
    }

    func reloadModels() async {}

    func prepare(modelURL: URL) async throws {
        try await runtime.prepare(modelURL: modelURL)
    }

    func prepare(modelURL: URL, forDictation: Bool) async throws {
        try await runtime.prepare(modelURL: modelURL, forDictation: forDictation)
    }

    func stop() async {
        await runtime.stopRefinement()
    }

    func refine(transcript: String, whisperTaskMode: WhisperTaskMode, modelURL: URL,
                configuration: RefinementConfiguration, promptTemplate: String) async throws -> TranscriptRefinementResult {
        guard RefinementModelDescriptor.allCases.contains(configuration.model) else {
            throw TranscriptRefinementServiceError.failedToRun("This refinement model is no longer supported. Select another model in Dictation > Refinement.")
        }
        let text = transcript.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { throw TranscriptRefinementServiceError.emptyOutput }
        return try await runtime.withModel(modelURL, for: .refinement) { endpoint in
            try await self.refine(text, original: transcript, whisperTaskMode: whisperTaskMode,
                                  configuration: configuration, promptTemplate: promptTemplate, endpoint: endpoint)
        }
    }

    private func refine(_ text: String, original: String, whisperTaskMode: WhisperTaskMode,
                        configuration: RefinementConfiguration, promptTemplate: String,
                        endpoint: LlamaEndpoint) async throws -> TranscriptRefinementResult {
        let started = ContinuousClock.now
        let instructions = RefinementPromptTemplate.renderedInstructions(from: promptTemplate, whisperTaskMode: whisperTaskMode)
        // Measure using the loaded model's tokenizer, including its own chat template.
        let chunks = try await boundedChunks(text, instructions: instructions, endpoint: endpoint)
        // Short dictations retain the original single-request path.
        if chunks.count == 1 {
            let output = try await rewrite(messages: messages(instructions: instructions, text: text),
                                           configuration: configuration, endpoint: endpoint)
            logger.info("llama refinement duration=\(String(describing: started.duration(to: .now)), privacy: .public) sourceChunks=1")
            return try RefinementInference.result(output, original: original, configuration: configuration)
        }

        let rollingInstructions = instructions + """


        This transcript is being edited in parts. The preceding assistant message,
        if present, is earlier output provided only for context. Do not repeat it.
        Rewrite only the transcript inside the latest user message. Its beginning may be an editable
        ending from the previous part. Resolve self-corrections across that ending
        and the new speech. Continue list numbering from the earlier output;
        preserve existing item numbers unless the speaker corrects them.
        Do not summarize. Preserve every distinct request, condition, and corrected
        date, even when the surrounding speech is repetitive.
        """
        var pending = chunks
        var committed = ""
        var editableEnding = ""
        var earlierContext = ""
        while !pending.isEmpty {
            try Task.checkCancellation()
            let chunk = pending.removeFirst()
            let input = editableEnding.isEmpty ? chunk : editableEnding + "\n\n" + chunk
            let requestMessages = messages(instructions: rollingInstructions, text: input, earlierContext: earlierContext)
            // Count the exact multi-turn template, including read-only context.
            let promptTokens = try await promptTokenCount(messages: requestMessages, endpoint: endpoint)
            let inputTokens = try await tokenCount(input, endpoint: endpoint)
            if promptTokens > 2400 || inputTokens > 900 {
                guard let split = RefinementInference.splitNearMiddle(chunk) else {
                    throw TranscriptRefinementServiceError.failedToRun("The system prompt is too long for contextual refinement. Shorten your instructions.")
                }
                pending.insert(contentsOf: [split.0, split.1], at: 0)
                continue
            }
            let output = try await rewrite(messages: requestMessages, configuration: configuration, endpoint: endpoint)
            if pending.isEmpty {
                committed += output
            } else {
                // Delay committing the ending until the next source chunk is seen.
                // Split the generated output itself, so overlapping input is never
                // appended twice and earlier wording can still be corrected.
                var ending = output
                var prefix = ""
                while try await tokenCount(ending, endpoint: endpoint) > 450 {
                    guard let split = RefinementInference.splitNearMiddle(ending) else {
                        throw TranscriptRefinementServiceError.incompleteOutput
                    }
                    prefix += split.0
                    ending = split.1
                }
                if !prefix.isEmpty {
                    committed += prefix.trimmingCharacters(in: .whitespacesAndNewlines) + "\n\n"
                    earlierContext = try await contextSuffix(committed, endpoint: endpoint)
                }
                editableEnding = ending.trimmingCharacters(in: .whitespacesAndNewlines)
            }
        }
        let result = try RefinementInference.result(committed, original: original, configuration: configuration)
        logger.info("llama refinement duration=\(String(describing: started.duration(to: .now)), privacy: .public) sourceChunks=\(chunks.count)")
        return result
    }

    private func rewrite(messages: [[String: String]], configuration: RefinementConfiguration, endpoint: LlamaEndpoint) async throws -> String {
        var payload: [String: Any] = [
            "messages": messages, "max_tokens": 1536,
            "temperature": 0.2, "top_p": 0.9, "top_k": 0, "min_p": 0,
            "stream": false
        ]
        if configuration.model.provider == .qwen || configuration.model.provider == .google {
            payload["chat_template_kwargs"] = ["enable_thinking": false]
        }
        let json = try await endpoint.post(path: "v1/chat/completions", payload: payload)
        guard let choice = (json["choices"] as? [[String: Any]])?.first else {
            throw TranscriptRefinementServiceError.emptyOutput
        }
        guard choice["finish_reason"] as? String == "stop" else {
            throw TranscriptRefinementServiceError.incompleteOutput
        }
        let content = (choice["message"] as? [String: Any])?["content"] as? String ?? ""
        return try RefinementInference.result(content, original: "", configuration: configuration).refinedText
    }

    private func contextSuffix(_ text: String, endpoint: LlamaEndpoint) async throws -> String {
        // Only a small recent context is needed to continue numbering and style.
        var context = String(text.suffix(800))
        while try await tokenCount(context, endpoint: endpoint) > 200 {
            context = String(context.suffix(context.count / 2))
        }
        return context
    }

    private func messages(instructions: String, text: String, earlierContext: String = "") -> [[String: String]] {
        var messages = [["role": "system", "content": instructions]]
        if !earlierContext.isEmpty {
            messages.append(["role": "assistant", "content": earlierContext])
        }
        messages.append(["role": "user", "content": RefinementPromptTemplate.sourceMessage(text)])
        return messages
    }

    private func tokenCount(_ text: String, endpoint: LlamaEndpoint) async throws -> Int {
        let tokenized = try await endpoint.post(path: "tokenize", payload: ["content": text])
        guard let tokens = tokenized["tokens"] as? [Int] else {
            throw TranscriptRefinementServiceError.failedToRun("Could not tokenize the transcript.")
        }
        return tokens.count
    }

    private func promptTokenCount(messages: [[String: String]], endpoint: LlamaEndpoint) async throws -> Int {
        try await endpoint.promptTokenCount(messages: messages)
    }

    private func boundedChunks(_ text: String, instructions: String, endpoint: LlamaEndpoint) async throws -> [String] {
        var pending = [text]
        var chunks: [String] = []
        while let candidate = pending.first {
            pending.removeFirst()
            try Task.checkCancellation()
            let promptTokens = try await promptTokenCount(messages: messages(instructions: instructions, text: candidate), endpoint: endpoint)
            let sourceTokens = try await tokenCount(candidate, endpoint: endpoint)
            // 4096 context minus 1536 output tokens and template/special-token margin.
            if promptTokens <= 2400 && sourceTokens <= 900 {
                chunks.append(candidate)
            } else {
                guard let split = RefinementInference.splitNearMiddle(candidate) else {
                    throw TranscriptRefinementServiceError.failedToRun("The system prompt is too long for the model's context. Shorten your instructions.")
                }
                pending.insert(contentsOf: [split.0, split.1], at: 0)
            }
        }
        return chunks
    }


}

/// Shared limits and output checks keep both backends' insertion behavior consistent.
enum RefinementInference {
    /// Prefer paragraph and sentence boundaries; never overlap chunks or repeat source text.
    nonisolated static func splitNearMiddle(_ text: String) -> (String, String)? {
        guard text.count > 128 else { return nil }
        let chars = Array(text)
        let middle = chars.count / 2
        let radius = chars.count / 4
        var boundary: Int?
        for predicate: (Character) -> Bool in [{ $0 == "\n" }, { ".!?。！？".contains($0) }, { $0.isWhitespace }] {
            for distance in 0...radius {
                for index in [middle - distance, middle + distance] where index > 0 && index < chars.count - 1 {
                    if predicate(chars[index]) { boundary = index + 1; break }
                }
                if boundary != nil { break }
            }
            if boundary != nil { break }
        }
        let split = boundary ?? middle
        return (String(chars[..<split]), String(chars[split...]))
    }

    nonisolated static func result(_ output: String, original: String, configuration: RefinementConfiguration) throws -> TranscriptRefinementResult {
        let text = output.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { throw TranscriptRefinementServiceError.emptyOutput }
        // Reasoning and template delimiters must never be inserted into another app.
        guard !text.contains("<think>"), !text.contains("</think>"), !text.contains("<|im_") else {
            throw TranscriptRefinementServiceError.incompleteOutput
        }
        return TranscriptRefinementResult(originalText: original, refinedText: text, model: configuration.model,
            mode: configuration.mode, completedAt: Date())
    }
}
