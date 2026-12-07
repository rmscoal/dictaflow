import Foundation
import XCTest
@testable import DictaFlow_Dev

/// Optional real-weight checks. Place the pinned artifacts in the temporary
/// DictaFlowRefinementFixtures folder before running these tests.
@MainActor
final class RefinementIntegrationTests: XCTestCase {
    private var fixtures: URL {
        URL(fileURLWithPath: ProcessInfo.processInfo.environment["DICTAFLOW_REFINEMENT_FIXTURE_DIRECTORY"]
            ?? "/tmp/DictaFlowRefinementFixtures", isDirectory: true)
    }

    func testQwen35TwoB() async throws { try await checkModel(.qwen35TwoB) }
    func testQwen35FourB() async throws { try await checkModel(.qwen35FourB) }
    func testQwen3FourB2507() async throws { try await checkModel(.qwen3FourB2507) }
    func testQwen3Small() async throws { try await checkModel(.qwen3Small) }
    func testGemma4E2B() async throws { try await checkModel(.gemma4E2B) }
    func testPhi4Mini() async throws { try await checkModel(.phi4Mini) }

    func testQwen3FourBPreservesIndonesianIntent() async throws {
        let model = RefinementModelDescriptor.qwen3FourB2507
        let modelURL = try await verifiedModel(model)
        let service = LlamaCLITranscriptRefinementService(executableURL: try runtimeURL())
        let configuration = RefinementConfiguration(isEnabled: true, model: model, mode: .casualMessaging)
        let cases: [(source: String, required: [String], forbidden: [String], questions: Int)] = [
            (
                "Oke, ya berarti yang harus di exclude itu adalah kaca dan aluminium, cat interior. Kemudian pekerjaan kaca, kusen dan jendela itu kosong karena akan di provide oleh owner. Bongkaran bangunan lama memang kosong karena ini adalah tanah kosong. Sanitire ini akan di provide nanti. Jadi untuk scope dan exclusion pengerjaan harusnya cukup di struktur dan ME atau mechanical electric. Nah kira-kira apa saja pertanyaan yang bisa kita munculkan dari informasi ini?",
                ["kaca", "aluminium", "cat interior", "kusen", "jendela", "owner", "tanah kosong", "struktur", "ME", "pertanyaan"],
                ["siapa yang akan", "apakah sudah"], 1
            ),
            (
                "Oke kita fokus ke scope struktur. Apa yang bisa kita ulik dari RAB untuk membahas struktur? Tolong fokuskan ke hal-hal yang penting saja.",
                ["struktur", "RAB", "fokus", "penting"],
                ["alokasi sumber daya", "pengelolaan risiko", "berikut beberapa"], 1
            ),
            (
                "Siapa yang menyediakan kaca? Apakah cat interior termasuk scope?",
                ["siapa", "kaca", "apakah", "cat interior", "scope"], [], 2
            ),
            (
                "Owner akan menyediakan kaca. Cat interior tidak termasuk scope. Jadwalnya mungkin berubah.",
                ["owner", "kaca", "cat interior", "tidak", "scope", "mungkin"], [], 0
            )
        ]
        do {
            for sample in cases {
                for _ in 0..<3 {
                    let result = try await service.refine(transcript: sample.source, whisperTaskMode: .transcribe,
                        modelURL: modelURL, configuration: configuration,
                        promptTemplate: RefinementPromptTemplate.template(for: .casualMessaging))
                    for term in sample.required {
                        XCTAssertTrue(result.refinedText.localizedCaseInsensitiveContains(term), "Missing source detail: \(term)")
                    }
                    for term in sample.forbidden {
                        XCTAssertFalse(result.refinedText.localizedCaseInsensitiveContains(term), "Invented answer or question: \(term)")
                    }
                    XCTAssertEqual(result.refinedText.filter { $0 == "?" }.count, sample.questions)
                    XCTAssertFalse(result.refinedText.contains("<transcript>"))
                    XCTAssertFalse(result.refinedText.contains("</transcript>"))
                }
            }
        } catch { await service.stop(); throw error }
        await service.stop()
    }

    private func verifiedModel(_ model: RefinementModelDescriptor) async throws -> URL {
        let required = ProcessInfo.processInfo.environment["DICTAFLOW_REQUIRE_REFINEMENT_FIXTURES"] == "1"
        if !required, !FileManager.default.fileExists(atPath: fixtures.appendingPathComponent(model.filename).path) {
            throw XCTSkip("Pinned \(model.displayName) weights are not installed")
        }
        let downloads = WhisperModelDownloadService(modelsDirectoryURL: fixtures)
        let verified = await downloads.verifiedRefinementModelURL(for: model)
        return try XCTUnwrap(verified, "Missing or invalid fixture: \(model.filename)")
    }

    private func runtimeURL() throws -> URL {
        let override = ProcessInfo.processInfo.environment["DICTAFLOW_REFINEMENT_TEST_RUNTIME"]
        let url = try XCTUnwrap(override.map { URL(fileURLWithPath: $0) }
            ?? Bundle.main.url(forAuxiliaryExecutable: "llama-server"))
        _ = try XCTUnwrap(FileManager.default.isExecutableFile(atPath: url.path) ? url : nil,
                          "Invalid executable: \(url.path)")
        print("Refinement test runtime: \(url.path)")
        return url
    }

    private func checkModel(_ model: RefinementModelDescriptor) async throws {
        let url = try await verifiedModel(model)
        let service = LlamaCLITranscriptRefinementService(executableURL: try runtimeURL())
        let clock = ContinuousClock()
        do {
            let coldStart = clock.now
            try await service.prepare(modelURL: url)
            print("Refinement \(model.rawValue) cold: \(coldStart.duration(to: clock.now))")
            for mode in [RefinementMode.smartCleanup, .professionalFormal, .casualMessaging, .technicalEngineering] {
                let configuration = RefinementConfiguration(isEnabled: true, model: model, mode: mode)
                let warmStart = clock.now
                let result = try await service.refine(transcript: "Um please review auth_token and PR 42 by Friday. Jangan ubah API name ya.",
                    whisperTaskMode: .transcribe, modelURL: url, configuration: configuration,
                    promptTemplate: RefinementPromptTemplate.template(for: mode))
                print("Refinement \(model.rawValue) \(mode.rawValue) warm: \(warmStart.duration(to: clock.now))")
                XCTAssertTrue(result.refinedText.contains("42"))
                XCTAssertTrue(result.refinedText.contains("auth_token"))
                for marker in ["<|thought|>", "<|channel>", "<|im_", "<|end|>", "<|assistant|>"] {
                    XCTAssertFalse(result.refinedText.contains(marker), "Unexpected template marker: \(marker)")
                }
            }
        } catch { await service.stop(); throw error }
        await service.stop()
    }

    func testQwen3FourBRefinesTranslatedEnglish() async throws {
        let model = RefinementModelDescriptor.qwen3FourB2507
        let modelURL = try await verifiedModel(model)
        let service = LlamaCLITranscriptRefinementService(executableURL: try runtimeURL())
        let configuration = RefinementConfiguration(isEnabled: true, model: model, mode: .smartCleanup)
        do {
            let result = try await service.refine(transcript: "Um please send the report by Friday. Keep PR 42 open.",
                whisperTaskMode: .translateToEnglish, modelURL: modelURL, configuration: configuration,
                promptTemplate: RefinementPromptTemplate.template(for: .smartCleanup))
            XCTAssertTrue(result.refinedText.localizedCaseInsensitiveContains("Friday"))
            XCTAssertTrue(result.refinedText.localizedCaseInsensitiveContains("report"))
            XCTAssertTrue(result.refinedText.contains("42"))
        } catch { await service.stop(); throw error }
        await service.stop()
    }

    func testQwen3FourBRewritesLongTranscript() async throws {
        let model = RefinementModelDescriptor.qwen3FourB2507
        let modelURL = try await verifiedModel(model)
        let service = LlamaCLITranscriptRefinementService(executableURL: try runtimeURL())
        let configuration = RefinementConfiguration(isEnabled: true, model: model, mode: .smartCleanup)
        let paragraphs = (1...36).map {
            "For checklist item \($0), verify the payment report includes the expected journal number and each receipt total. Save the signed report in the review folder before closing the checklist item."
        }
        let transcript = (["Ask Morgan to inspect the Polaris valve on Thursday."]
            + paragraphs + ["Leave the Zephyr sensor disconnected until next Monday."]).joined(separator: "\n\n")
        do {
            let result = try await service.refine(transcript: transcript, whisperTaskMode: .transcribe,
                modelURL: modelURL, configuration: configuration,
                promptTemplate: RefinementPromptTemplate.template(for: .smartCleanup))
            for detail in ["Polaris", "Thursday", "Zephyr", "Monday"] {
                XCTAssertTrue(result.refinedText.localizedCaseInsensitiveContains(detail), "Missing source detail: \(detail)")
            }
        } catch { await service.stop(); throw error }
        await service.stop()
    }

    func testVerifiedQwenLongTranscriptQualityProbe() async throws {
        guard ProcessInfo.processInfo.environment["DICTAFLOW_RUN_QUALITY_PROBES"] == "1" else {
            throw XCTSkip("Known Qwen 0.6B quality limitation; set DICTAFLOW_RUN_QUALITY_PROBES=1 to run the strict probe")
        }
        let model = RefinementModelDescriptor.qwen3Small
        let url = try await verifiedModel(model)
        let service = LlamaCLITranscriptRefinementService(executableURL: try runtimeURL())
        let opening = (1...30).map { "Module \($0) uses auth_token for its API request. Its review is tracked in PR \($0 + 42)." }.joined(separator: "\n")
        let ending = (31...60).map { "Module \($0) uses auth_token for its API request. Its review is tracked in PR \($0 + 42)." }.joined(separator: "\n")
        let transcript = opening + "\nSend the report Tuesday. Actually Wednesday.\n" + ending
        do {
            let result = try await service.refine(transcript: transcript, whisperTaskMode: .transcribe,
                modelURL: url, configuration: .default,
                promptTemplate: RefinementPromptTemplate.template(for: .smartCleanup))
            XCTAssertTrue(result.refinedText.localizedCaseInsensitiveContains("Wednesday"))
            XCTAssertFalse(result.refinedText.localizedCaseInsensitiveContains("Tuesday"))
            XCTAssertTrue(result.refinedText.contains("auth_token"))
            XCTAssertTrue(result.refinedText.contains("43"))
        } catch { await service.stop(); throw error }
        await service.stop()
    }

    func testVerifiedLlamaInferenceAndWakeAfterIdle() async throws {
        let modelURL = try await verifiedModel(.qwen3Small)
        let service = LlamaCLITranscriptRefinementService(executableURL: try runtimeURL(), idleSleepSeconds: 2)
        let started = ContinuousClock.now
        do {
            try await service.prepare(modelURL: modelURL)
            print("llama cold preparation: \(started.duration(to: .now))")
            for transcript in ["Um please send the report on Friday, Friday please.", "Tolong kirim laporannya besok pagi ya."] {
                let inferenceStart = ContinuousClock.now
                let result = try await service.refine(transcript: transcript, whisperTaskMode: .transcribe,
                    modelURL: modelURL, configuration: .default, promptTemplate: "")
                XCTAssertFalse(result.refinedText.isEmpty)
                print("llama warm refinement: \(inferenceStart.duration(to: .now))")
            }
            let endpoint = await service.baseURL
            let sleepDeadline = ContinuousClock.now.advanced(by: .seconds(10))
            var sleeping = try await service.isWorkerSleeping()
            while !sleeping, ContinuousClock.now < sleepDeadline {
                try await Task.sleep(for: .milliseconds(200))
                sleeping = try await service.isWorkerSleeping()
            }
            XCTAssertTrue(sleeping, "The idle server never reported sleep")
            let wakeStarted = ContinuousClock.now
            try await service.prepare(modelURL: modelURL)
            print("llama preparation after idle: \(wakeStarted.duration(to: .now))")
            let activeEndpoint = await service.baseURL
            let stillSleeping = try await service.isWorkerSleeping()
            XCTAssertEqual(activeEndpoint, endpoint)
            XCTAssertFalse(stillSleeping, "Preparing the same worker must wake it")
            let result = try await service.refine(transcript: "Please send the report tomorrow.", whisperTaskMode: .transcribe,
                modelURL: modelURL, configuration: .default, promptTemplate: "")
            XCTAssertFalse(result.refinedText.isEmpty)
        } catch {
            await service.stop()
            throw error
        }
        await service.stop()
    }

    func testChatAndRefinementReuseAuthenticatedWorker() async throws {
        let url = try await verifiedModel(.qwen3FourB2507)
        let runtime = LlamaTextRuntime(executableURL: try runtimeURL())
        let refinement = LlamaCLITranscriptRefinementService(runtime: runtime)
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = LocalChatStore(directory: directory)
        let chat = LocalChatService(store: store, runtime: runtime, coordinator: LocalInferenceCoordinator(),
                                    modelDownloads: WhisperModelDownloadService(modelsDirectoryURL: fixtures)) {}
        do {
            let session = try await chat.create(preferredModel: .qwen3FourB2507)
            let response = try await chat.send("Say hello in English in one word.", in: session.id) { _ in }
            XCTAssertTrue(response.status == .completed || response.status == .limited)
            XCTAssertFalse(response.assistant.isEmpty)
            let saved = try await store.turns(in: session.id)
            XCTAssertEqual(saved.first?.assistant, response.assistant)
            do {
                _ = try await chat.send(String(repeating: "hello ", count: 3_600), in: session.id) { _ in }
                XCTFail("An oversized prompt must be rejected before creating another turn.")
            } catch LocalChatError.promptTooLong {}
            let unchanged = try await store.turns(in: session.id)
            XCTAssertEqual(unchanged.count, 1)
            XCTAssertEqual(unchanged.first?.assistant, response.assistant)
            let before = await runtime.baseURL
            let unauthenticated = try XCTUnwrap(before).appendingPathComponent("slots")
            let (_, reply) = try await URLSession.shared.data(from: unauthenticated)
            XCTAssertEqual((reply as? HTTPURLResponse)?.statusCode, 401)

            let configuration = RefinementConfiguration(isEnabled: true, model: .qwen3FourB2507, mode: .casualMessaging)
            let result = try await refinement.refine(transcript: "Um, please send the report tomorrow.", whisperTaskMode: .transcribe,
                                                     modelURL: url, configuration: configuration, promptTemplate: "")
            XCTAssertFalse(result.refinedText.isEmpty)
            let after = await runtime.baseURL
            XCTAssertEqual(before, after)
        } catch {
            await runtime.shutdown()
            throw error
        }
        await runtime.shutdown()
    }
    func testAcceptedChatCancellationAdmitsRefinement() async throws {
        let url = try await verifiedModel(.qwen3FourB2507)
        let runtime = LlamaTextRuntime(executableURL: try runtimeURL())
        let (firstDelta, signal) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
        let chat = Task {
            defer { signal.finish() }
            return try await runtime.withModel(url, for: .chat) { endpoint in
                try await endpoint.streamChat(messages: [["role": "user", "content": "Say hello once."]],
                                               replyTokens: 32) { _ in
                    signal.yield()
                    try await Task.sleep(for: .seconds(30))
                }
            }
        }
        do {
            var iterator = firstDelta.makeAsyncIterator()
            let received = await iterator.next()
            XCTAssertNotNil(received)
            let before = await runtime.baseURL
            let after = try await runtime.withModel(url, for: .refinement) { $0.baseURL }
            if case .success = await chat.result { XCTFail("Dictation must cancel the accepted Chat request.") }
            XCTAssertEqual(before, after, "A drained Chat slot can be reused for Refinement.")
        } catch {
            chat.cancel()
            await runtime.shutdown()
            throw error
        }
        await runtime.shutdown()
    }
}
