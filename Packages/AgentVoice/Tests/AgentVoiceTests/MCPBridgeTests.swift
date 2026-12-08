import AgentVoice
import AgentVoiceMCP
import Darwin
import Foundation
import MCP
import Testing

struct MCPBridgeTests {
    @Test func droppingServerReleasesSocketEvenWithAConnectedClient() async throws {
        let root = URL(fileURLWithPath: "/tmp/df-test-\(UUID().uuidString.prefix(8))")
        let socket = root.appendingPathComponent("voice.sock")
        defer { try? FileManager.default.removeItem(at: root) }
        func makeServer() -> LocalVoiceServer {
            LocalVoiceServer(socketURL: socket, handler: { _, _ in .init(accepted: true, code: "ok") },
                             onDisconnect: { _ in })
        }
        var server: LocalVoiceServer? = makeServer()
        weak let reference = server
        try server?.start()
        let client = LocalVoiceClient(socketURL: socket)
        let session = VoiceSession(installationID: UUID(), host: "fixture", sessionID: "release")
        #expect(try await client.send(.init(session: session, operation: .attach)).accepted)
        server = nil
        let deadline = ContinuousClock.now.advanced(by: .seconds(1))
        while reference != nil, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
        #expect(reference == nil)
        let replacement = makeServer()
        try replacement.start()
        replacement.stop()
    }

    @Test func attachThatCommitsAfterTimeoutDoesNotLeaveALease() async throws {
        let root = URL(fileURLWithPath: "/tmp/df-test-\(UUID().uuidString.prefix(8))")
        let socket = root.appendingPathComponent("voice.sock")
        let store = try VoiceStore(url: root.appendingPathComponent("voice.sqlite"))
        let fixture = LostReplyFixture()
        let server = LocalVoiceServer(socketURL: socket, handler: { request, connection in
            if await fixture.record(request, reply: .init(accepted: true, code: "fixture")) {
                try? await Task.sleep(for: .milliseconds(950))
            }
            return (try? await store.handle(request, connectionID: connection)) ?? .init(accepted: false, code: "storage_failed")
        }, onDisconnect: { connection in
            try? await store.disconnect(connectionID: connection)
            await fixture.disconnected()
        })
        try server.start()
        defer { server.stop(); try? FileManager.default.removeItem(at: root) }
        let session = VoiceSession(installationID: UUID(), host: "fixture", sessionID: "late-attach")
        let first = LocalVoiceClient(socketURL: socket)
        await #expect(throws: VoiceBridgeTransportError.self) {
            try await first.send(.init(session: session, operation: .attach))
        }
        let deadline = ContinuousClock.now.advanced(by: .seconds(3))
        while !(await fixture.didDisconnect), ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
        let second = LocalVoiceClient(socketURL: socket)
        #expect(try await second.send(.init(session: session, operation: .attach)).accepted)
    }

    @Test func lostCommittedReplyRetiresAttachmentAndIdenticalRetryReadsReceipt() async throws {
        let root = URL(fileURLWithPath: "/tmp/df-test-\(UUID().uuidString.prefix(8))")
        let socket = root.appendingPathComponent("voice.sock")
        let store = try VoiceStore(url: root.appendingPathComponent("voice.sqlite"))
        let fixture = LostReplyFixture()
        let server = LocalVoiceServer(socketURL: socket, handler: { request, connection in
            let reply = (try? await store.handle(request, connectionID: connection)) ?? VoiceReply(accepted: false, code: "test_storage_failure")
            if request.operation == .prepare {
                let shouldLoseReply = await fixture.record(request, reply: reply)
                if shouldLoseReply { try? await Task.sleep(for: .seconds(1)) }
            }
            return reply
        }, onDisconnect: { connection in
            try? await store.disconnect(connectionID: connection)
            await fixture.disconnected()
        })
        try server.start()
        defer { server.stop(); try? FileManager.default.removeItem(at: root) }
        let adapter = VoiceAdapter(client: LocalVoiceClient(socketURL: socket), installationID: UUID(), host: "fixture")
        let first = try await adapter.call(name: "on_user_prompt_submit", arguments: ["session_id": "session", "turn_id": "old"])
        let oldInput = try #require(first.inputID)
        let arguments: [String: Value] = ["session_id": "session", "input_id": .string(oldInput.uuidString),
                                          "request_id": .string(UUID().uuidString), "text": "A committed response."]
        do {
            _ = try await adapter.call(name: "prepare_spoken_response", arguments: arguments)
            Issue.record("The committed reply must be lost")
        } catch let error as VoiceBridgeTransportError {
            #expect(error.requestMayHaveBeenAccepted)
        }
        let deadline = ContinuousClock.now.advanced(by: .seconds(3))
        while !(await fixture.didDisconnect), ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
        #expect(await fixture.didDisconnect)
        let fresh = try await adapter.call(name: "on_user_prompt_submit", arguments: ["session_id": "session", "turn_id": "fresh"])
        let freshInput = try #require(fresh.inputID)
        #expect(fresh.accepted && freshInput != oldInput)
        let receipt = try await adapter.call(name: "prepare_spoken_response", arguments: arguments)
        let captured = await fixture.captured
        try #require(captured.count == 2)
        #expect(captured[0].0 == captured[1].0)
        #expect(receipt == captured[0].1)
        let oldDrafts = try await store.drafts().filter { $0.inputID == oldInput }
        #expect(oldDrafts.count == 1)
        #expect(oldDrafts.first?.revision == 1)
        #expect(oldDrafts.first?.state == .interrupted)
        // The durable native-turn mapping still resolves the old input, but
        // the store closed it on disconnect, so the observation is rejected
        // instead of reopening or touching the fresh turn.
        let staleStop = try await adapter.call(name: "on_stop", arguments: ["session_id": "session", "turn_id": "old"])
        #expect(!staleStop.accepted)
        #expect(staleStop.code == "input_closed")
        let prepared = try await adapter.call(name: "prepare_spoken_response", arguments: ["session_id": "session", "input_id": .string(freshInput.uuidString), "request_id": .string(UUID().uuidString), "text": "Fresh response."])
        #expect(prepared.accepted)
        let stop = try await adapter.call(name: "on_stop", arguments: ["session_id": "session", "turn_id": "fresh"])
        #expect(stop.code == "auto_admitted")
        #expect(stop.state == .queued)
    }

    @Test func unknownPromptNeverAcceptedThenIdenticalRetryNeedsNewPrompt() async throws {
        let root = URL(fileURLWithPath: "/tmp/df-test-\(UUID().uuidString.prefix(8))")
        let socket = root.appendingPathComponent("voice.sock")
        let store = try VoiceStore(url: root.appendingPathComponent("voice.sqlite"))
        let fixture = DroppedPromptFixture()
        let server = LocalVoiceServer(socketURL: socket, handler: { request, connection in
            if request.operation == .prompt, await fixture.shouldDrop() {
                await fixture.record(request)
                try? await Task.sleep(for: .seconds(1))
                return VoiceReply(accepted: true, code: "input_opened", inputID: UUID())
            }
            if request.operation == .prompt { await fixture.record(request) }
            return (try? await store.handle(request, connectionID: connection)) ?? VoiceReply(accepted: false, code: "test_storage_failure")
        }, onDisconnect: { connection in
            try? await store.disconnect(connectionID: connection)
            await fixture.disconnected()
        })
        try server.start()
        defer { server.stop(); try? FileManager.default.removeItem(at: root) }
        let adapter = VoiceAdapter(client: LocalVoiceClient(socketURL: socket), installationID: UUID(), host: "fixture")
        let firstID = UUID()
        let staleArgs: [String: Value] = ["session_id": "session", "turn_id": "old",
                                          "request_id": .string(firstID.uuidString)]
        do {
            _ = try await adapter.call(name: "on_user_prompt_submit", arguments: staleArgs)
            Issue.record("Dropped prompt must time out.")
        } catch let error as VoiceBridgeTransportError {
            #expect(error.requestMayHaveBeenAccepted)
        }
        let deadline = ContinuousClock.now.advanced(by: .seconds(3))
        while !(await fixture.didDisconnect), ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
        #expect(await fixture.didDisconnect)
        let fresh = try await adapter.call(name: "on_user_prompt_submit", arguments: ["session_id": "session", "turn_id": "fresh"])
        let freshInput = try #require(fresh.inputID)
        #expect(fresh.accepted)
        let retry = try await adapter.call(name: "on_user_prompt_submit", arguments: staleArgs)
        #expect(!retry.accepted)
        #expect(retry.code == "new_prompt_required")
        let captured = await fixture.captured
        try #require(captured.count == 3)
        #expect(captured[0] == captured[2], "Identical retry must reuse the original envelope.")
        #expect(captured[0].requestID == firstID)
        // No duplicate input: the fresh turn stays open and usable.
        let status = try await adapter.call(name: "get_speech_status", arguments: ["session_id": "session",
            "input_id": .string(freshInput.uuidString), "request_id": .string(UUID().uuidString)])
        #expect(status.state == .open)
        let stop = try await adapter.call(name: "on_stop", arguments: ["session_id": "session", "turn_id": "fresh"])
        #expect(stop.state == .awaitingCompletion || stop.state == .skippedMissingDraft)
    }

    @Test func realSocketRestartDeliversTheFirstPromptAndFencesTheOldInput() async throws {
        let root = URL(fileURLWithPath: "/tmp/df-test-\(UUID().uuidString.prefix(8))")
        let socket = root.appendingPathComponent("voice.sock")
        let store = try VoiceStore(url: root.appendingPathComponent("voice.sqlite"))
        let disconnected = DisconnectFixture()
        func makeServer() -> LocalVoiceServer {
            LocalVoiceServer(socketURL: socket, handler: { request, connection in
                (try? await store.handle(request, connectionID: connection)) ?? VoiceReply(accepted: false, code: "test_storage_failure")
            }, onDisconnect: { connection in
                try? await store.disconnect(connectionID: connection)
                await disconnected.mark()
            })
        }
        let firstServer = makeServer()
        try firstServer.start()
        let adapter = VoiceAdapter(client: LocalVoiceClient(socketURL: socket), installationID: UUID(), host: "fixture")
        let first = try await adapter.call(name: "on_user_prompt_submit", arguments: ["session_id": "session", "turn_id": "first"])
        firstServer.stop()
        let deadline = ContinuousClock.now.advanced(by: .seconds(3))
        while !(await disconnected.value), ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
        #expect(await disconnected.value)
        let secondServer = makeServer()
        try secondServer.start()
        defer { secondServer.stop(); try? FileManager.default.removeItem(at: root) }
        let second = try await adapter.call(name: "on_user_prompt_submit", arguments: ["session_id": "session", "turn_id": "second"])
        #expect(second.accepted)
        #expect(second.inputID != first.inputID)
        let previous = try await adapter.call(name: "get_speech_status", arguments: ["session_id": "session", "input_id": .string(first.inputID!.uuidString), "request_id": .string(UUID().uuidString)])
        #expect(previous.state == .interrupted)
    }
    @Test func unavailableAppAndUnresponsiveBridgeHaveBoundedFailure() async throws {
        let root = URL(fileURLWithPath: "/tmp/df-test-\(UUID().uuidString.prefix(8))")
        let socket = root.appendingPathComponent("voice.sock")
        let client = LocalVoiceClient(socketURL: socket)
        let request = VoiceRequest(session: .init(installationID: UUID(), host: "fixture", sessionID: "session"), operation: .attach)
        let missingStart = ContinuousClock.now
        do {
            _ = try await client.send(request)
            Issue.record("Missing app must fail")
        } catch let error as VoiceBridgeTransportError {
            #expect(error.connectionState == .offline)
            #expect(!error.requestMayHaveBeenAccepted)
        }
        #expect(missingStart.duration(to: .now) < .seconds(1))
        let server = LocalVoiceServer(socketURL: socket, handler: { _, _ in
            try? await Task.sleep(for: .seconds(2))
            return VoiceReply(accepted: true, code: "late")
        }, onDisconnect: { _ in })
        try server.start()
        defer { server.stop(); try? FileManager.default.removeItem(at: root) }
        let blockedStart = ContinuousClock.now
        do {
            _ = try await client.send(request)
            Issue.record("Unresponsive app must time out")
        } catch let error as VoiceBridgeTransportError {
            #expect(error.connectionState == .unknown)
            #expect(error.requestMayHaveBeenAccepted)
        }
        #expect(blockedStart.duration(to: .now) < .seconds(1.5))
    }

    @Test func distinguishesFullBacklogFromStaleSocket() async throws {
        let root = URL(fileURLWithPath: "/tmp/df-test-\(UUID().uuidString.prefix(8))")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let socketURL = root.appendingPathComponent("voice.sock")
        let listener = socket(AF_UNIX, SOCK_STREAM, 0)
        try #require(listener >= 0)
        var listenerOpen = true
        defer { if listenerOpen { Darwin.close(listener) } }
        var pending: [Int32] = []
        defer { for descriptor in pending { Darwin.close(descriptor) } }

        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        address.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
        withUnsafeMutableBytes(of: &address.sun_path) { buffer in
            buffer.copyBytes(from: Array(socketURL.path.utf8) + [0])
        }
        let socketLength = socklen_t(MemoryLayout<sockaddr_un>.size)
        let saturated = try withUnsafePointer(to: &address) { pointer in
            try pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { address in
                try #require(bind(listener, address, socketLength) == 0)
                try #require(listen(listener, 8) == 0)
                // Leave the connections queued in the kernel to fill the backlog.
                for _ in 0..<32 {
                    let descriptor = socket(AF_UNIX, SOCK_STREAM, 0)
                    try #require(descriptor >= 0)
                    pending.append(descriptor)
                    try #require(fcntl(descriptor, F_SETFL, O_NONBLOCK) == 0)
                    if Darwin.connect(descriptor, address, socketLength) != 0 {
                        return errno == ECONNREFUSED
                    }
                }
                return false
            }
        }
        try #require(saturated)

        let client = LocalVoiceClient(socketURL: socketURL)
        let request = VoiceRequest(session: .init(installationID: UUID(), host: "fixture", sessionID: "session"),
                                   operation: .attach)
        do {
            _ = try await client.send(request)
            Issue.record("A full backlog must reject the connection.")
        } catch let error as VoiceBridgeTransportError {
            #expect(error.connectionState == .unknown)
            #expect(!error.requestMayHaveBeenAccepted)
        }

        Darwin.close(listener)
        listenerOpen = false
        try #require(FileManager.default.fileExists(atPath: socketURL.path))
        do {
            _ = try await client.send(request)
            Issue.record("A stale socket must reject the connection.")
        } catch let error as VoiceBridgeTransportError {
            #expect(error.connectionState == .offline)
            #expect(!error.requestMayHaveBeenAccepted)
        }
    }

    @Test(arguments: ["on_stop", "on_interrupt"])
    func codexLifecycleHooksSkipOfflineTurnsAndResumeOnTheNextPrompt(completionTool: String) async throws {
        let root = URL(fileURLWithPath: "/tmp/df-test-\(UUID().uuidString.prefix(8))")
        let socket = root.appendingPathComponent("voice.sock")
        let store = try VoiceStore(url: root.appendingPathComponent("voice.sqlite"))
        let disabled = LocalVoiceServer(socketURL: socket, handler: { _, _ in
            VoiceReply(accepted: false, code: "disabled")
        }, onDisconnect: { _ in })
        let enabled = LocalVoiceServer(socketURL: socket, handler: { request, connection in
            (try? await store.handle(request, connectionID: connection)) ?? VoiceReply(accepted: false, code: "storage_failed")
        }, onDisconnect: { connection in try? await store.disconnect(connectionID: connection) })
        defer { disabled.stop(); enabled.stop(); try? FileManager.default.removeItem(at: root) }

        let process = Process()
        let package = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        process.executableURL = package.appendingPathComponent(".build/debug/omdo-mcp")
        process.arguments = ["--app-id", "com.dictaflow.dev", "--installation-id", UUID().uuidString,
                             "--host", "codex", "--socket-path", socket.path]
        let input = Pipe(); let output = Pipe()
        process.standardInput = input; process.standardOutput = output; process.standardError = FileHandle.nullDevice
        try process.run()
        defer { if process.isRunning { process.terminate() } }
        let transport = StdioTransport(input: .init(rawValue: output.fileHandleForReading.fileDescriptor),
                                       output: .init(rawValue: input.fileHandleForWriting.fileDescriptor))
        let client = Client(name: "Codex offline fixture", version: "1")
        _ = try await client.connect(transport: transport)
        let rootHook = Metadata(additionalFields: ["threadId": "root"])
        let offlineTurn: [String: Value] = ["session_id": "root", "turn_id": "offline"]
        let liveTurn: [String: Value] = ["session_id": "root", "turn_id": "live"]
        let emptyContent: [Tool.Content] = [.text(text: "{}", annotations: nil, _meta: nil)]

        for tool in ["on_user_prompt_submit", "on_stop", "on_interrupt"] {
            let result = try await client.callTool(name: tool, arguments: offlineTurn, meta: rootHook)
            #expect(result.isError != true && result.content == emptyContent)
        }
        let rejected = try await client.callTool(name: "on_user_prompt_submit", arguments: offlineTurn)
        #expect(rejected.isError == true)
        let direct = Metadata(additionalFields: ["threadId": "root", "sessionId": "root", "callId": "direct"])
        let offlineStatus = try await client.callTool(name: "get_speech_status", arguments: [
            "session_id": "root", "input_id": .string(UUID().uuidString), "request_id": .string(UUID().uuidString)
        ], meta: direct)
        #expect(offlineStatus.isError == true)

        try disabled.start()
        let disabledPrompt = try await client.callTool(name: "on_user_prompt_submit", arguments: offlineTurn, meta: rootHook)
        #expect(disabledPrompt.isError != true && disabledPrompt.content == emptyContent)
        disabled.stop()

        try enabled.start()
        let livePrompt = try await client.callTool(name: "on_user_prompt_submit", arguments: liveTurn, meta: rootHook)
        #expect(livePrompt.isError != true && livePrompt.content != emptyContent)
        let liveInput = try #require(try await store.interactions().first)
        for tool in ["on_stop", "on_interrupt"] {
            let lateHook = try await client.callTool(name: tool, arguments: offlineTurn, meta: rootHook)
            #expect(lateHook.isError != true && lateHook.content == emptyContent)
        }
        let interactions = try await store.interactions()
        #expect(interactions.map(\.id) == [liveInput.id])
        #expect(interactions.first?.state == .open)

        enabled.stop()
        let disconnected = try await client.callTool(name: completionTool, arguments: liveTurn, meta: rootHook)
        #expect(disconnected.isError != true && disconnected.content == emptyContent)

        // Recreate the listener before the callback sees the closed connection.
        try enabled.start()
        let newHook = Metadata(additionalFields: ["threadId": "restarted"])
        let beforeRestart: [String: Value] = ["session_id": "restarted", "turn_id": "before-restart"]
        let promptBeforeRestart = try await client.callTool(name: "on_user_prompt_submit", arguments: beforeRestart,
                                                           meta: newHook)
        #expect(promptBeforeRestart.isError != true && promptBeforeRestart.content != emptyContent)
        let earlierInput = try #require(try await store.interactions().first { $0.id != liveInput.id })
        enabled.stop()
        try enabled.start()
        let late = try await client.callTool(name: completionTool, arguments: beforeRestart, meta: newHook)
        #expect(late.isError != true && late.content == emptyContent)

        // Wait for the closed server connection to release the old attachment.
        let deadline = ContinuousClock.now.advanced(by: .seconds(2))
        while try await store.interactions().contains(where: { $0.id == earlierInput.id && $0.state == .open }),
              ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        let afterRestart: [String: Value] = ["session_id": "restarted", "turn_id": "after-restart"]
        let nextPrompt = try await client.callTool(name: "on_user_prompt_submit", arguments: afterRestart, meta: newHook)
        #expect(nextPrompt.isError != true && nextPrompt.content != emptyContent)
        await client.disconnect()
    }

    @Test func codexHelperFiltersTransportIdentityAndPreservesParentPlayback() async throws {
        let root = URL(fileURLWithPath: "/tmp/df-test-\(UUID().uuidString.prefix(8))")
        let socket = root.appendingPathComponent("voice.sock")
        let store = try VoiceStore(url: root.appendingPathComponent("voice.sqlite"))
        let server = LocalVoiceServer(socketURL: socket, handler: { request, connection in
            (try? await store.handle(request, connectionID: connection)) ?? VoiceReply(accepted: false, code: "test_storage_failure")
        }, onDisconnect: { connection in try? await store.disconnect(connectionID: connection) })
        try server.start()
        defer { server.stop(); try? FileManager.default.removeItem(at: root) }
        let package = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let process = Process()
        process.executableURL = package.appendingPathComponent(".build/debug/omdo-mcp")
        process.arguments = ["--app-id", "com.dictaflow.dev", "--installation-id", UUID().uuidString,
                             "--host", "codex", "--socket-path", socket.path]
        let input = Pipe(); let output = Pipe()
        process.standardInput = input; process.standardOutput = output; process.standardError = FileHandle.nullDevice
        try process.run()
        defer { if process.isRunning { process.terminate() } }
        let transport = StdioTransport(input: .init(rawValue: output.fileHandleForReading.fileDescriptor),
                                       output: .init(rawValue: input.fileHandleForWriting.fileDescriptor))
        let client = Client(name: "Codex identity fixture", version: "1")
        _ = try await client.connect(transport: transport)
        let rootHook = Metadata(additionalFields: ["threadId": "root"])
        let rootCall = Metadata(additionalFields: ["threadId": "root", "sessionId": "root", "callId": "main-call"])
        let childCall = Metadata(additionalFields: ["threadId": "child", "sessionId": "root", "callId": "child-call"])
        let prompt = try await client.callTool(name: "on_user_prompt_submit",
            arguments: ["session_id": "root", "turn_id": "main-turn"], meta: rootHook)
        #expect(prompt.isError != true)
        let interaction = try #require(try await store.interactions().first)
        let requestID = UUID().uuidString
        let args: [String: Value] = ["session_id": "root", "input_id": .string(interaction.id.uuidString),
                                    "request_id": .string(requestID), "text": "Main response."]
        let prepared = try await client.callTool(name: "prepare_spoken_response", arguments: args, meta: rootCall)
        #expect(prepared.isError != true)
        let stop = try await client.callTool(name: "on_stop",
            arguments: ["session_id": "root", "turn_id": "main-turn"], meta: rootHook)
        #expect(stop.isError != true)
        let before = try await store.drafts()
        #expect(before.first?.state == .queued)

        // Every child operation is rejected on the wire, even with parent IDs,
        // a reused parent receipt, and model arguments claiming a main role.
        for tool in ["on_user_prompt_submit", "prepare_spoken_response", "skip_spoken_response", "on_stop", "on_interrupt", "get_speech_status"] {
            var spoofed = args
            spoofed["agent_id"] = ""
            spoofed["threadId"] = "root"
            spoofed["sessionId"] = "root"
            let denied = try await client.callTool(name: tool, arguments: spoofed, meta: childCall)
            #expect(denied.isError == true)
        }
        let childHook = try await client.callTool(name: "on_user_prompt_submit",
            arguments: ["session_id": "root", "turn_id": "child-turn"],
            meta: Metadata(additionalFields: ["threadId": "child"]))
        #expect(childHook.isError == true)
        let unknown = try await client.callTool(name: "on_interrupt", arguments: ["session_id": "root"])
        #expect(unknown.isError == true)
        #expect(try await store.interactions().count == 1)
        #expect(try await store.drafts() == before, "Child calls must not cancel or replace parent playback.")
        let retry = try await client.callTool(name: "prepare_spoken_response", arguments: args, meta: rootCall)
        func decodeReply(_ content: [Tool.Content]) throws -> VoiceReply {
            let first = try #require(content.first)
            guard case .text(let text, _, _) = first else { throw VoiceError.unavailable("Expected reply text") }
            return try JSONDecoder().decode(VoiceReply.self, from: Data(text.utf8))
        }
        #expect(try decodeReply(retry.content) == decodeReply(prepared.content),
                "Denied children cannot read or reserve the parent's receipt.")
        let interrupted = try await client.callTool(name: "on_interrupt",
            arguments: ["session_id": "root", "turn_id": "main-turn"], meta: rootHook)
        #expect(interrupted.isError != true)
        #expect(try await store.drafts().first?.state == .interrupted)
        await client.disconnect()
    }

    @Test func realHelperRoundTripPreparesThenStopAdmitsAndCorrectionNeedsFreshStop() async throws {
        let root = URL(fileURLWithPath: "/tmp/df-test-\(UUID().uuidString.prefix(8))")
        let socket = root.appendingPathComponent("voice.sock")
        let store = try VoiceStore(url: root.appendingPathComponent("voice.sqlite"))
        let server = LocalVoiceServer(socketURL: socket, handler: { request, connection in
            (try? await store.handle(request, connectionID: connection)) ?? VoiceReply(accepted: false, code: "test_storage_failure")
        }, onDisconnect: { connection in try? await store.disconnect(connectionID: connection) })
        try server.start()
        defer { server.stop(); try? FileManager.default.removeItem(at: root) }
        let process = Process()
        let package = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        process.executableURL = package.appendingPathComponent(".build/debug/omdo-mcp")
        process.arguments = ["--app-id", "com.dictaflow.dev", "--installation-id", UUID().uuidString, "--host", "fixture", "--socket-path", socket.path]
        let input = Pipe(); let output = Pipe()
        process.standardInput = input; process.standardOutput = output; process.standardError = FileHandle.nullDevice
        try process.run()
        defer { if process.isRunning { process.terminate() } }
        let transport = StdioTransport(input: .init(rawValue: output.fileHandleForReading.fileDescriptor), output: .init(rawValue: input.fileHandleForWriting.fileDescriptor))
        let client = Client(name: "DictaFlow fixture", version: "1")
        _ = try await client.connect(transport: transport)
        let tools = try await client.listTools().tools
        #expect(tools.count == 6)
        let prompt = try await client.callTool(name: "on_user_prompt_submit", arguments: ["session_id": "session", "turn_id": "native-turn"])
        let block = try #require(JSONSerialization.jsonObject(with: JSONEncoder().encode(prompt.content[0])) as? [String: Any])
        let text = try #require(block["text"] as? String)
        let json = try #require(JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any])
        let hook = try #require(json["hookSpecificOutput"] as? [String: Any])
        let context = try #require(hook["additionalContext"] as? String)
        #expect(context.contains("Keep the written answer clean"))
        let inputString = try #require(context.components(separatedBy: "input_id: ").last?.prefix(36))
        let inputID = try #require(UUID(uuidString: String(inputString)))
        let requestID = UUID().uuidString
        let arguments: [String: Value] = ["session_id": "session", "input_id": .string(inputID.uuidString), "request_id": .string(requestID), "text": "The fix is ready. The integration test passes, and one manual check remains."]
        let preparation = try await client.callTool(name: "prepare_spoken_response", arguments: arguments)
        #expect(preparation.isError != true)
        let retry = try await client.callTool(name: "prepare_spoken_response", arguments: arguments)
        #expect(preparation.content == retry.content)
        _ = try await client.callTool(name: "on_stop", arguments: ["session_id": "session", "turn_id": "native-turn"])
        #expect(try await store.drafts().first?.state == .queued)
        let current = try #require(try await store.drafts().first)
        let revised = try await client.callTool(name: "prepare_spoken_response", arguments: [
            "session_id": "session", "input_id": .string(inputID.uuidString), "request_id": .string(UUID().uuidString),
            "text": "The tests pass, but deployment still needs a manual approval.",
            "replaces_draft_id": .string(current.id.uuidString), "expected_revision": .int(current.revision)
        ])
        #expect(revised.isError != true)
        #expect(try await store.drafts().first?.revision == 2)
        #expect(try await store.nextJob() == nil, "The corrected revision waits for a fresh Stop.")
        let rejectedStop = try await client.callTool(name: "on_stop", arguments: ["session_id": "session", "turn_id": "unknown", "input_id": .string(UUID().uuidString)])
        #expect(rejectedStop.isError == true)
        _ = try await client.callTool(name: "on_stop", arguments: ["session_id": "session", "turn_id": "native-turn"])
        #expect(try await store.nextJob()?.text == "The tests pass, but deployment still needs a manual approval.")
        let latest = try #require(try await store.renditions(inputID: inputID).last)
        let skipped = try await client.callTool(name: "skip_spoken_response", arguments: [
            "session_id": "session", "input_id": .string(inputID.uuidString), "request_id": .string(UUID().uuidString),
            "replaces_draft_id": .string(latest.id.uuidString), "expected_revision": .int(latest.revision)
        ])
        #expect(skipped.isError != true)
        let skippedBlock = try #require(JSONSerialization.jsonObject(with: JSONEncoder().encode(skipped.content[0])) as? [String: Any])
        let skippedText = try #require(skippedBlock["text"] as? String)
        let reply = try JSONDecoder().decode(VoiceReply.self, from: Data(skippedText.utf8))
        let token = try #require(reply.skipToken)
        #expect(reply.state == .skippedByAgent)
        let skippedStop = try await client.callTool(name: "on_stop", arguments: ["session_id": "session", "turn_id": "native-turn"])
        #expect(skippedStop.isError != true)
        #expect(try await store.nextJob() == nil)
        let resumed = try await client.callTool(name: "prepare_spoken_response", arguments: [
            "session_id": "session", "input_id": .string(inputID.uuidString), "request_id": .string(UUID().uuidString),
            "replaces_draft_id": .string(latest.id.uuidString), "expected_revision": .int(latest.revision),
            "skip_token": .string(token.uuidString), "text": "Important continuation after silence."
        ])
        #expect(resumed.isError != true)
        #expect(try await store.nextJob() == nil)
        _ = try await client.callTool(name: "on_stop", arguments: ["session_id": "session", "turn_id": "native-turn"])
        #expect(try await store.nextJob()?.text == "Important continuation after silence.")
        await client.disconnect()
    }
}

private actor LostReplyFixture {
    var captured: [(VoiceRequest, VoiceReply)] = []
    var didDisconnect = false
    func record(_ request: VoiceRequest, reply: VoiceReply) -> Bool {
        captured.append((request, reply))
        return captured.count == 1
    }
    func disconnected() { didDisconnect = true }
}

private actor DisconnectFixture {
    var value = false
    func mark() { value = true }
}

private actor DroppedPromptFixture {
    var captured: [VoiceRequest] = []
    var didDisconnect = false
    private var dropped = false
    func shouldDrop() -> Bool {
        if dropped { return false }
        dropped = true
        return true
    }
    func record(_ request: VoiceRequest) { captured.append(request) }
    func disconnected() { didDisconnect = true }
}
