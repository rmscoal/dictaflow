import Darwin
import Foundation

/// Private same-user Unix socket; audio and model data never cross this bridge.
public enum VoicePaths {
    public static func socketURL(appID: String) -> URL {
        URL(fileURLWithPath: "/tmp", isDirectory: true).appendingPathComponent("\(appID)-\(getuid())", isDirectory: true)
            .appendingPathComponent("agent-voice.sock")
    }
}

private struct SocketDisconnected: LocalizedError {
    let errorDescription: String?
}

private struct SocketIdentity: Equatable {
    let device: dev_t
    let inode: ino_t
    let createdSeconds: Int
    let createdNanoseconds: Int

    init?(path: String) {
        var info = stat()
        guard stat(path, &info) == 0, info.st_mode & S_IFMT == S_IFSOCK else { return nil }
        device = info.st_dev
        inode = info.st_ino
        createdSeconds = info.st_birthtimespec.tv_sec
        createdNanoseconds = info.st_birthtimespec.tv_nsec
    }
}

private enum SocketIO {
    static let maximumFrame = 128 * 1024

    static func address(_ path: String) throws -> sockaddr_un {
        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        address.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
        let bytes = Array(path.utf8) + [0]
        guard bytes.count <= MemoryLayout.size(ofValue: address.sun_path) else { throw VoiceError.unavailable("Bridge path is too long.") }
        withUnsafeMutableBytes(of: &address.sun_path) { target in target.copyBytes(from: bytes) }
        return address
    }

    static func wait(_ descriptor: Int32, events: Int16, deadline: ContinuousClock.Instant) throws {
        let remaining = ContinuousClock.now.duration(to: deadline)
        guard remaining > .zero else { throw VoiceError.unavailable("Omdo request timed out; its outcome may be unknown.") }
        let milliseconds = remaining.components.seconds * 1000 + remaining.components.attoseconds / 1_000_000_000_000_000
        var item = pollfd(fd: descriptor, events: events, revents: 0)
        let count = poll(&item, 1, Int32(min(milliseconds, 30_000)))
        if count > 0, item.revents & events != 0 { return }
        if count > 0, item.revents & (Int16(POLLHUP) | Int16(POLLERR)) != 0 {
            throw SocketDisconnected(errorDescription: "Omdo bridge disconnected.")
        }
        throw VoiceError.unavailable("Omdo bridge disconnected or timed out.")
    }

    static func write(_ data: Data, to descriptor: Int32, deadline: ContinuousClock.Instant) throws {
        guard data.count < maximumFrame else { throw VoiceError.unavailable("Bridge request is too large.") }
        let framed = data + Data([10])
        try framed.withUnsafeBytes { bytes in
            var offset = 0
            while offset < bytes.count {
                try wait(descriptor, events: Int16(POLLOUT), deadline: deadline)
                let count = Darwin.write(descriptor, bytes.baseAddress!.advanced(by: offset), bytes.count - offset)
                if count < 0, errno == EPIPE || errno == ECONNRESET || errno == ENOTCONN {
                    throw SocketDisconnected(errorDescription: "Could not write to Omdo.")
                }
                guard count > 0 else { throw VoiceError.unavailable("Could not write to Omdo.") }
                offset += count
            }
        }
    }

    static func read(from descriptor: Int32, deadline: ContinuousClock.Instant) throws -> Data {
        // One request at a time per connection. Reading bytes avoids consuming the next frame.
        var data = Data()
        var byte: UInt8 = 0
        while data.count < maximumFrame {
            try wait(descriptor, events: Int16(POLLIN), deadline: deadline)
            let count = Darwin.read(descriptor, &byte, 1)
            if count == 0 || (count < 0 && (errno == ECONNRESET || errno == ENOTCONN)) {
                throw SocketDisconnected(errorDescription: "Omdo bridge closed.")
            }
            guard count == 1 else { throw VoiceError.unavailable("Could not read from Omdo.") }
            if byte == 10 { return data }
            data.append(byte)
        }
        throw VoiceError.unavailable("Bridge frame exceeds the size limit.")
    }

    /// Checks that a socket peer runs as the current user via `getpeereid`.
    static func isSameUser(_ descriptor: Int32) -> Bool {
        var uid: uid_t = 0
        var gid: gid_t = 0
        return getpeereid(descriptor, &uid, &gid) == 0 && uid == getuid()
    }

    static func configure(_ descriptor: Int32) {
        var enabled: Int32 = 1
        setsockopt(descriptor, SOL_SOCKET, SO_NOSIGPIPE, &enabled, socklen_t(MemoryLayout.size(ofValue: enabled)))
        _ = fcntl(descriptor, F_SETFL, O_NONBLOCK)
    }
}

public protocol VoiceBridgeClientProtocol: Sendable {
    func send(_ request: VoiceRequest) async throws -> VoiceReply
}

public struct VoiceBridgeTransportError: Error, LocalizedError, Sendable {
    public enum ConnectionState: Equatable, Sendable {
        case unknown, offline, replaced
    }

    public let requestMayHaveBeenAccepted: Bool
    public let connectionState: ConnectionState
    private let message: String

    public init(requestMayHaveBeenAccepted: Bool, message: String, connectionState: ConnectionState = .unknown) {
        self.requestMayHaveBeenAccepted = requestMayHaveBeenAccepted
        self.message = message
        self.connectionState = connectionState
    }

    public var errorDescription: String? { message }
}

public actor LocalVoiceClient: VoiceBridgeClientProtocol {
    private let url: URL
    private var descriptor: Int32 = -1
    private var connectedSocket: SocketIdentity?

    public init(socketURL: URL) { url = socketURL }
    deinit { if descriptor >= 0 { Darwin.close(descriptor) } }

    public func send(_ request: VoiceRequest) throws -> VoiceReply {
        try Task.checkCancellation()
        var sentCompleteRequest = false
        do {
            if descriptor < 0 {
                let socketBeforeConnect = SocketIdentity(path: url.path)
                descriptor = try connect()
                // If the path changed during connect, we can't attribute this
                // descriptor to either endpoint for restart detection.
                if socketBeforeConnect == SocketIdentity(path: url.path) {
                    connectedSocket = socketBeforeConnect
                }
            }
            try Task.checkCancellation()
            let deadline = ContinuousClock.now.advanced(by: .milliseconds(700))
            try SocketIO.write(JSONEncoder().encode(request), to: descriptor, deadline: deadline)
            sentCompleteRequest = true
            let reply = try JSONDecoder().decode(VoiceReply.self, from: SocketIO.read(from: descriptor, deadline: deadline))
            if reply.code == "disabled" { closeConnection() }
            return reply
        } catch is CancellationError {
            throw CancellationError()
        } catch let error as VoiceBridgeTransportError {
            throw error
        } catch {
            let originalSocket = connectedSocket
            let disconnected = descriptor >= 0 && error is SocketDisconnected
            closeConnection()
            // Check availability without sending or replaying the request.
            let state = disconnected ? stateAfterDisconnect(from: originalSocket) : .unknown
            throw VoiceBridgeTransportError(requestMayHaveBeenAccepted: sentCompleteRequest,
                                            message: error.localizedDescription, connectionState: state)
        }
    }

    private func connect() throws -> Int32 {
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { throw VoiceError.unavailable("Could not create the Omdo connection.") }
        var connected = false
        defer { if !connected { Darwin.close(fd) } }

        SocketIO.configure(fd)
        var connectionError = try connectError(for: fd)
        if connectionError == EINPROGRESS {
            try SocketIO.wait(fd, events: Int16(POLLOUT | POLLERR | POLLHUP),
                              deadline: .now.advanced(by: .milliseconds(100)))
            var length = socklen_t(MemoryLayout<Int32>.size)
            guard getsockopt(fd, SOL_SOCKET, SO_ERROR, &connectionError, &length) == 0 else {
                throw VoiceError.unavailable("Could not check the Omdo connection.")
            }
        }
        if connectionError == ENOENT || (connectionError == ECONNREFUSED && socketHasNoEndpoint()) {
            throw VoiceBridgeTransportError(requestMayHaveBeenAccepted: false,
                                            message: "Open Omdo and enable Agent Voice first.", connectionState: .offline)
        }
        guard connectionError == 0 else {
            throw VoiceError.unavailable("Could not connect to Omdo (errno \(connectionError)).")
        }
        guard SocketIO.isSameUser(fd) else {
            throw VoiceError.unavailable("Could not verify the local Omdo server's identity.")
        }
        connected = true
        return fd
    }

    private func closeConnection() {
        if descriptor >= 0 { Darwin.close(descriptor) }
        descriptor = -1
        connectedSocket = nil
    }

    private func connectError(for fd: Int32) throws -> Int32 {
        var address = try SocketIO.address(url.path)
        let result = withUnsafePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        return result == 0 ? 0 : errno
    }

    private func socketHasNoEndpoint() -> Bool {
        // Darwin checks the socket type before the listen backlog. A datagram
        // probe returns EPROTOTYPE for a live stream, even when its queue is
        // full, without consuming an accept slot.
        let probe = socket(AF_UNIX, SOCK_DGRAM, 0)
        guard probe >= 0 else { return false }
        defer { Darwin.close(probe) }
        guard let error = try? connectError(for: probe) else { return false }
        return error == ENOENT || error == ECONNREFUSED
    }

    private func stateAfterDisconnect(from originalSocket: SocketIdentity?) -> VoiceBridgeTransportError.ConnectionState {
        if socketHasNoEndpoint() { return .offline }
        if let originalSocket, let currentSocket = SocketIdentity(path: url.path), originalSocket != currentSocket {
            return .replaced
        }
        return .unknown
    }
}

/// Blocking descriptor operations run only on dedicated queues, never the app's main actor.
public final class LocalVoiceServer: @unchecked Sendable {
    private let lock = NSLock()
    private var listener: DispatchSourceRead?
    private var clients: Set<Int32> = []
    private let url: URL
    private let handler: @Sendable (VoiceRequest, UUID) async -> VoiceReply
    private let onDisconnect: @Sendable (UUID) async -> Void

    public init(socketURL: URL, handler: @escaping @Sendable (VoiceRequest, UUID) async -> VoiceReply,
                onDisconnect: @escaping @Sendable (UUID) async -> Void) {
        url = socketURL; self.handler = handler; self.onDisconnect = onDisconnect
    }

    public func start() throws {
        try lock.withLock { try startListener() }
    }

    /// Binds the bridge socket and serves accepted connections on a dispatch source.
    private func startListener() throws {
        guard listener == nil else { return }
        let directory = url.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        var info = stat()
        guard lstat(directory.path, &info) == 0, info.st_uid == getuid(), info.st_mode & S_IFMT == S_IFDIR else {
            throw VoiceError.unavailable("The local bridge directory has an unexpected owner or type.")
        }
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directory.path)
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { throw VoiceError.unavailable("Could not create the Omdo bridge.") }
        var started = false
        defer { if !started { Darwin.close(fd) } }
        // Never unlink an active app's listener. Dev/release use different paths.
        if FileManager.default.fileExists(atPath: url.path) {
            let probe = socket(AF_UNIX, SOCK_STREAM, 0)
            guard probe >= 0 else { throw VoiceError.unavailable("Could not check the existing Omdo bridge.") }
            defer { Darwin.close(probe) }
            SocketIO.configure(probe)
            var address = try SocketIO.address(url.path)
            let result = withUnsafePointer(to: &address) { pointer in
                pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.connect(probe, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
            }
            let connectionError = errno
            guard result != 0, connectionError == ECONNREFUSED || connectionError == ENOENT else {
                throw VoiceError.unavailable("Another Omdo instance may own Agent Voice.")
            }
            try FileManager.default.removeItem(at: url)
        }
        var address = try SocketIO.address(url.path)
        let bound = withUnsafePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.bind(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
        }
        guard bound == 0, listen(fd, 8) == 0 else { throw VoiceError.unavailable("Could not bind the Omdo bridge.") }
        chmod(url.path, 0o600)
        SocketIO.configure(fd)
        let source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: DispatchQueue(label: "com.dictaflow.voice.accept"))
        source.setEventHandler { [weak self] in self?.acceptConnection(fd) }
        source.setCancelHandler { Darwin.close(fd) }
        listener = source
        started = true
        source.resume()
    }

    public func stop() {
        lock.withLock {
            guard let listener else { return }
            listener.cancel()
            self.listener = nil
            for client in clients { shutdown(client, SHUT_RDWR) }
            try? FileManager.default.removeItem(at: url)
        }
    }
    deinit { stop() }

    /// Admits one same-user connection within the client cap, closing anything else.
    private func acceptConnection(_ fd: Int32) {
        lock.withLock {
            guard let listener, listener.handle == UInt(fd) else { return }
            let client = accept(fd, nil, nil)
            guard client >= 0 else { return }
            guard clients.count < 8, SocketIO.isSameUser(client) else { Darwin.close(client); return }
            clients.insert(client)
            SocketIO.configure(client)
            DispatchQueue(label: "com.dictaflow.voice.connection").async { [weak self, handler, onDisconnect] in
                Self.serve(client, handler: handler, onDisconnect: onDisconnect) {
                    if let self {
                        self.lock.withLock { self.clients.remove(client); Darwin.close(client) }
                    } else {
                        Darwin.close(client)
                    }
                }
            }
        }
    }

    /// Serves bridge requests on one connection until it closes, errors, or a handler times out.
    private static func serve(_ fd: Int32, handler: @escaping @Sendable (VoiceRequest, UUID) async -> VoiceReply,
                              onDisconnect: @escaping @Sendable (UUID) async -> Void, close: () -> Void) {
        let connection = UUID()
        var pending: Task<Void, Never>?
        defer {
            close()
            let pending = pending
            Task {
                // A timed-out attach can still commit. Disconnect only after
                // that handler can no longer create a lease for this socket.
                await pending?.value
                await onDisconnect(connection)
            }
        }
        do {
            while true {
                let data = try SocketIO.read(from: fd, deadline: .now.advanced(by: .seconds(30)))
                let request = try JSONDecoder().decode(VoiceRequest.self, from: data)
                // The queue is private to this connection. A synchronous wait here cannot block UI.
                let semaphore = DispatchSemaphore(value: 0)
                let box = ReplyBox()
                pending = Task { box.set(await handler(request, connection)); semaphore.signal() }
                guard semaphore.wait(timeout: .now() + 0.7) == .success, let reply = box.get() else { return }
                pending = nil
                try SocketIO.write(JSONEncoder().encode(reply), to: fd, deadline: .now.advanced(by: .milliseconds(700)))
            }
        } catch { /* Disconnects are normal; do not log speech or request payloads. */ }
    }
}

private final class ReplyBox: @unchecked Sendable {
    private let lock = NSLock()
    private var reply: VoiceReply?
    func set(_ value: VoiceReply) { lock.withLock { reply = value } }
    func get() -> VoiceReply? { lock.withLock { reply } }
}
