import Foundation
import XCTest
@testable import DictaFlow_Dev

@MainActor
final class LocalChatEngineTests: XCTestCase {
    func testHistoryPersistsTextAndFencesOldAttempts() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = LocalChatStore(directory: directory)
        let session = try await store.create(model: .qwen35TwoB)
        let first = try await store.start(store.draft(in: session.id, message: "Original message", retry: nil))
        try await store.save(first, assistant: "Partial", status: .generating)

        let reopened = LocalChatStore(directory: directory)
        let history = try await reopened.turns(in: session.id)
        XCTAssertEqual(history.first?.status, .interrupted)
        XCTAssertEqual(history.first?.assistant, "Partial")
        let retry = try await reopened.start(reopened.draft(in: session.id, message: nil, retry: first.turnID))
        XCTAssertEqual(retry.user, "Original message")
        XCTAssertEqual(retry.turnID, first.turnID)

        do {
            try await store.save(first, assistant: "Stale", status: .completed)
            XCTFail("An old attempt cannot complete a retried turn.")
        } catch is CancellationError {}
        try await reopened.save(retry, assistant: "Complete", status: .completed)
        let completed = try await reopened.turns(in: session.id, contextOnly: true)
        XCTAssertEqual(completed.map(\.assistant), ["Complete"])

        let second = try await reopened.start(reopened.draft(in: session.id, message: "Follow-up", retry: nil))
        try await reopened.delete(session.id)
        do {
            try await reopened.save(second, assistant: "Late", status: .completed)
            XCTFail("Deleting the conversation must fence pending writes.")
        } catch is CancellationError {}
    }

    func testStreamSeparatesReasoningAndPreservesUnicode() throws {
        var parser = LlamaChatEventParser()
        let events = try parse("""
            data: {"choices":[{"delta":{"reasoning_content":"private"}}]}

            data: {"choices":[{"delta":{"content":"Halo 🌿"}}]}

            data: {"choices":[{"delta":{},"finish_reason":"length"}]}

            data: [DONE]


            """, into: &parser)
        XCTAssertEqual(events, [.text("Halo 🌿"), .finish("", .limited)])
    }

    func testStreamFlushesLiteralAngleBracketAtCompletion() throws {
        var parser = LlamaChatEventParser()
        let events = try parse("""
            data: {"choices":[{"delta":{"content":"Comparison: <"}}]}

            data: {"choices":[{"delta":{},"finish_reason":"stop"}]}

            data: [DONE]


            """, into: &parser)
        XCTAssertEqual(events, [.text("Comparison: "), .finish("<", .completed)])
    }

    func testStreamKeepsAngleBracketWhenNextDeltaIsPlainText() throws {
        var parser = LlamaChatEventParser()
        let events = try parse("""
            data: {"choices":[{"delta":{"content":"3 <"}}]}

            data: {"choices":[{"delta":{"content":" 4"}}]}


            """, into: &parser)
        XCTAssertEqual(events, [.text("3 "), .text("< 4")])
    }

    func testStreamRejectsDelimiterAcrossDeltas() throws {
        var parser = LlamaChatEventParser()
        let events = try parse("data: {\"choices\":[{\"delta\":{\"content\":\"Halo <thi\"}}]}\n\n", into: &parser)
        XCTAssertEqual(events, [.text("Halo ")])
        XCTAssertThrowsError(try parse("data: {\"choices\":[{\"delta\":{\"content\":\"nk>hidden\"}}]}\n\n", into: &parser))
    }

    func testVoiceAdmissionYieldsToChatAndDictation() async throws {
        let coordinator = LocalInferenceCoordinator()
        let voice = try XCTUnwrap(coordinator.reserveVoice())
        var didWait = false
        let chatTask = Task { try await coordinator.reserveChat { didWait = true } }
        await Task.yield()
        coordinator.releaseVoice(voice)
        let chat = try await chatTask.value
        XCTAssertTrue(didWait)
        XCTAssertNil(coordinator.reserveVoice())

        var didCancel = false
        coordinator.cancelChat = { didCancel = true }
        let dictation = coordinator.beginDictation()
        XCTAssertTrue(didCancel)
        coordinator.releaseChat(chat)
        XCTAssertNil(coordinator.reserveVoice())
        coordinator.endDictation(dictation)
        XCTAssertNotNil(coordinator.reserveVoice())
    }

    private func parse(_ text: String, into parser: inout LlamaChatEventParser) throws -> [LlamaChatEventParser.Event] {
        try text.utf8.compactMap { try parser.consume($0) }
    }
}
