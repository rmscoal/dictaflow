import Foundation

extension LlamaEndpoint {
    func streamChat(messages: [[String: String]], replyTokens: Int,
                    onDelta: (String) async throws -> Void) async throws -> LocalChatTurn.Status {
        let request = try request("v1/chat/completions", payload: [
            "messages": messages, "max_tokens": replyTokens, "stream": true,
            "chat_template_kwargs": ["enable_thinking": false]
        ])
        let (bytes, response) = try await session.bytes(for: request)
        guard (response as? HTTPURLResponse)?.statusCode == 200 else { throw LocalInferenceError.rejected }

        var parser = LlamaChatEventParser()
        var accepted = false
        for try await byte in bytes {
            try Task.checkCancellation()
            guard let event = try parser.consume(byte) else { continue }
            if !accepted {
                await streamState?.markAccepted()
                accepted = true
            }
            switch event {
            case .text(let delta):
                try await onDelta(delta)
            case .finish(let tail, let status):
                if !tail.isEmpty { try await onDelta(tail) }
                return status
            }
        }
        throw LocalChatError.incompleteResponse
    }
}

nonisolated struct LlamaChatEventParser {
    enum Event: Equatable {
        case text(String)
        case finish(String, LocalChatTurn.Status)
    }

    private struct Chunk: Decodable {
        struct Choice: Decodable {
            struct Delta: Decodable { let content: String? }
            let delta: Delta?
            let finishReason: String?

            enum CodingKeys: String, CodingKey {
                case delta
                case finishReason = "finish_reason"
            }
        }
        let choices: [Choice]
    }

    private static let delimiters = ["<think", "</think", "<|im_", "<|thought"]
    private var line = Data()
    private var eventData: [String] = []
    private var eventByteCount = 0
    private var tail = ""
    private var status: LocalChatTurn.Status?
    private var hasContent = false

    mutating func consume(_ byte: UInt8) throws -> Event? {
        guard byte == 10 else {
            guard line.count < 256 * 1024 else { throw LocalInferenceError.invalidResponse }
            line.append(byte)
            return nil
        }

        if line.last == 13 { line.removeLast() }
        guard let value = String(data: line, encoding: .utf8) else { throw LocalInferenceError.invalidResponse }
        line.removeAll(keepingCapacity: true)

        if value.hasPrefix("data:") {
            let field = value.dropFirst(5)
            let data = field.first == " " ? field.dropFirst() : field
            eventByteCount += data.utf8.count + 1
            guard eventByteCount <= 256 * 1024 else { throw LocalInferenceError.invalidResponse }
            eventData.append(String(data))
            return nil
        }
        guard value.isEmpty, !eventData.isEmpty else { return nil }
        let payload = eventData.joined(separator: "\n")
        eventData.removeAll(keepingCapacity: true)
        eventByteCount = 0
        if payload == "[DONE]" {
            guard let status, hasContent else { throw LocalChatError.incompleteResponse }
            return .finish(tail, status)
        }

        let chunk = try JSONDecoder().decode(Chunk.self, from: Data(payload.utf8))
        guard let choice = chunk.choices.first else { return nil }
        if let reason = choice.finishReason {
            switch reason {
            case "stop": status = .completed
            case "length": status = .limited
            default: throw LocalChatError.incompleteResponse
            }
        }
        guard let content = choice.delta?.content, !content.isEmpty else { return nil }
        hasContent = hasContent || !content.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        let combined = tail + content
        guard !Self.delimiters.contains(where: combined.contains) else { throw LocalInferenceError.invalidResponse }

        // A delimiter can start in one streamed delta and finish in the next.
        let longest = Self.delimiters.map(\.count).max() ?? 0
        let pending = (1...longest).reversed().first { length in
            let ending = combined.suffix(length)
            return ending.count == length && Self.delimiters.contains { $0.hasPrefix(ending) }
        } ?? 0
        tail = String(combined.suffix(pending))
        let safe = String(combined.dropLast(pending))
        return safe.isEmpty ? nil : .text(safe)
    }
}
