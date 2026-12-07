import Foundation

nonisolated private final class LocalInferenceSessionDelegate: NSObject, URLSessionTaskDelegate {
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}

actor LlamaStreamState {
    private(set) var accepted = false

    func markAccepted() {
        accepted = true
    }
}

nonisolated struct LlamaEndpoint: Sendable {
    let baseURL: URL
    let apiKey: String
    let session: URLSession
    var streamState: LlamaStreamState? = nil

    static func makeSession() -> URLSession {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.urlCache = nil
        configuration.httpShouldSetCookies = false
        configuration.urlCredentialStorage = nil
        configuration.timeoutIntervalForResource = 120
        configuration.connectionProxyDictionary = [:]
        return URLSession(configuration: configuration, delegate: LocalInferenceSessionDelegate(), delegateQueue: nil)
    }

    func post(path: String, payload: [String: Any], timeout: TimeInterval = 120) async throws -> [String: Any] {
        try await object(for: request(path, payload: payload, timeout: timeout))
    }

    func promptTokenCount(messages: [[String: String]]) async throws -> Int {
        let rendered = try await post(path: "apply-template", payload: [
            "messages": messages, "chat_template_kwargs": ["enable_thinking": false]
        ])
        guard let prompt = rendered["prompt"] as? String else { throw LocalInferenceError.invalidResponse }
        let tokenized = try await post(path: "tokenize", payload: [
            "content": prompt, "add_special": true, "parse_special": true
        ])
        guard let tokens = tokenized["tokens"] as? [Int] else { throw LocalInferenceError.invalidResponse }
        return tokens.count
    }

    func isReady(deadline: ContinuousClock.Instant, expectedModel: URL?) async throws -> Bool {
        do {
            let (_, response) = try await session.data(for: request("health", timeout: try timeout(until: deadline, maximum: 1)))
            guard (response as? HTTPURLResponse)?.statusCode == 200 else { return false }
            guard let expectedModel else { return true }
            let props = try await object(for: request("props", timeout: try timeout(until: deadline, maximum: 1)))
            return props["model_path"] as? String == expectedModel.path
        } catch {
            try Task.checkCancellation()
            return false
        }
    }

    func isSleeping(deadline: ContinuousClock.Instant = .now.advanced(by: .seconds(5))) async throws -> Bool {
        let props = try await object(for: request("props", timeout: try timeout(until: deadline, maximum: 5)))
        guard let sleeping = props["is_sleeping"] as? Bool else { throw LocalInferenceError.invalidResponse }
        return sleeping
    }

    func isSlotIdle(timeout: TimeInterval) async throws -> Bool {
        let (data, response) = try await session.data(for: request("slots", timeout: timeout))
        guard (response as? HTTPURLResponse)?.statusCode == 200,
              let slots = try JSONSerialization.jsonObject(with: data) as? [[String: Any]],
              slots.count == 1 else { return false }
        return slots[0]["is_processing"] as? Bool == false
    }

    func wake(deadline: ContinuousClock.Instant) async throws {
        // Readiness probes do not reload sleeping weights.
        _ = try await post(path: "completion", payload: ["prompt": "", "n_predict": 0], timeout: try timeout(until: deadline))
    }

    func request(_ path: String, payload: [String: Any]? = nil, timeout: TimeInterval = 120) throws -> URLRequest {
        var request = URLRequest(url: baseURL.appendingPathComponent(path))
        request.timeoutInterval = timeout
        request.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
        if let payload {
            request.httpMethod = "POST"
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.httpBody = try JSONSerialization.data(withJSONObject: payload)
        }
        return request
    }

    private func object(for request: URLRequest) async throws -> [String: Any] {
        try Task.checkCancellation()
        let (data, response) = try await session.data(for: request)
        try Task.checkCancellation()
        guard (response as? HTTPURLResponse)?.statusCode == 200 else { throw LocalInferenceError.rejected }
        guard let object = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw LocalInferenceError.invalidResponse
        }
        return object
    }

    private func timeout(until deadline: ContinuousClock.Instant, maximum: TimeInterval = 120) throws -> TimeInterval {
        let duration = ContinuousClock.now.duration(to: deadline)
        guard duration > .zero else { throw LocalInferenceError.deadline }
        let components = duration.components
        return min(maximum, Double(components.seconds) + Double(components.attoseconds) / 1e18)
    }
}
