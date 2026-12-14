import CryptoKit
import Darwin
import Domain
import Foundation
import Storage

package enum Operation: String, Codable, Sendable {
    case overview, watchQuotas, status, stop, wake, doctor, settings
    case profileAdd, profileEdit, profileRemove, login, loginStatus, loginConfirm, loginCancel, logout, apiConnect, apiModels, apiRouting
    case workspaces, switchWorkspace, select, previous, prepareCLI, quota, refreshAll, consumeReset, nudge, accountUsage
    case project, worktree, threads, models, chatStart, chatContinue, chatState, chatInspect, chatReview, chatInterrupt, approve, rulesTest
    case gatewayStart, gatewayStop, gatewayStatus, gatewayProbe, gatewayFreePort, clientAdd, clientUpdate, clientRotate, clientRemove
    case backup, restore, logs, clearLogs, traceStart, traceStop, traceStatus, traceExport
}

package struct Request: Codable, Sendable {
    package let protocolVersion: Int
    package let operation: Operation
    package let payload: JSON

    package init(_ operation: Operation, _ payload: JSON = .object([:])) {
        protocolVersion = 1
        self.operation = operation
        self.payload = payload
    }
}

private struct Response: Codable, Sendable {
    let protocolVersion: Int
    let value: JSON?
    let failure: Failure?

    init(value: JSON? = nil, failure: Failure? = nil) {
        protocolVersion = 1
        self.value = value
        self.failure = failure
    }
}

package struct UnixEndpoint: Sendable {
    package let path: String

    package init(paths: WorkspacePaths) throws {
        let directory = try SecureFiles.directory(URL(fileURLWithPath: "/private/tmp", isDirectory: true)
            .appendingPathComponent("codex-switchboard-" + String(geteuid()), isDirectory: true))
        let hash = SHA256.hash(data: Data(paths.root.path.utf8)).prefix(20).map { String(format: "%02x", $0) }.joined()
        path = directory.appendingPathComponent(hash + ".sock").path
    }

    private func address() throws -> sockaddr_un {
        var address = sockaddr_un()
        var bytes = Array(path.utf8)
        bytes.append(0)
        let size = MemoryLayout.size(ofValue: address.sun_path)
        guard bytes.count <= size else { throw Failure.integrity }
        address.sun_family = sa_family_t(AF_UNIX)
        address.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
        withUnsafeMutableBytes(of: &address.sun_path) { $0.copyBytes(from: bytes) }
        return address
    }

    fileprivate func connect(timeout: TimeInterval) throws -> Descriptor {
        var info = stat()
        guard lstat(path, &info) == 0 else { throw Failure.unavailable }
        guard info.st_uid == geteuid(), (info.st_mode & S_IFMT) == S_IFSOCK, (info.st_mode & 0o077) == 0 else {
            throw Failure.forbidden
        }
        let connection = try Descriptor.socket()
        var endpoint = try address()
        let result = withUnsafePointer(to: &endpoint) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.connect(connection.fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        if result == -1 {
            guard errno == EINPROGRESS || errno == EAGAIN else { throw Failure.unavailable }
            try connection.wait(Int16(POLLOUT), until: Descriptor.deadline(timeout))
            var problem: Int32 = 0
            var length = socklen_t(MemoryLayout<Int32>.size)
            guard getsockopt(connection.fd, SOL_SOCKET, SO_ERROR, &problem, &length) == 0, problem == 0 else {
                throw Failure.unavailable
            }
        }
        try connection.verifyPeer()
        return connection
    }

    fileprivate func bind() throws -> Descriptor {
        let listener = try Descriptor.socket()
        // The owner lock is held for the lifetime of this listener.
        unlink(path)
        var endpoint = try address()
        let result = withUnsafePointer(to: &endpoint) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.bind(listener.fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard result == 0, chmod(path, 0o600) == 0, listen(listener.fd, 32) == 0 else {
            unlink(path)
            throw Failure.integrity
        }
        return listener
    }
}

private final class Descriptor: Sendable {
    static let maxBytes = 12 * 1024 * 1024
    let fd: Int32

    init(_ fd: Int32) throws {
        guard fd >= 0 else { throw Failure.transport }
        var yes: Int32 = 1
        guard fcntl(fd, F_SETFD, FD_CLOEXEC) == 0, fcntl(fd, F_SETFL, O_NONBLOCK) == 0,
              setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &yes, socklen_t(MemoryLayout<Int32>.size)) == 0 else {
            close(fd)
            throw Failure.transport
        }
        self.fd = fd
    }

    static func socket() throws -> Descriptor { try Descriptor(Darwin.socket(AF_UNIX, SOCK_STREAM, 0)) }

    deinit { close(fd) }

    func verifyPeer() throws {
        var uid: uid_t = 0
        var gid: gid_t = 0
        guard getpeereid(fd, &uid, &gid) == 0, uid == geteuid() else { throw Failure.forbidden }
    }

    static func deadline(_ seconds: TimeInterval) -> DispatchTime {
        .now() + min(max(seconds, 0.1), 600)
    }

    func wait(_ events: Int16, until time: DispatchTime) throws {
        while DispatchTime.now() < time {
            let nanos = time.uptimeNanoseconds - min(time.uptimeNanoseconds, DispatchTime.now().uptimeNanoseconds)
            var slot = pollfd(fd: fd, events: events, revents: 0)
            let result = poll(&slot, 1, Int32(min(nanos / 1_000_000 + 1, UInt64(Int32.max))))
            if result > 0 { return }
            if result < 0 && errno != EINTR { throw Failure.transport }
        }
        throw Failure.timeout
    }

    func readFrame(until time: DispatchTime) throws -> Data {
        let header = try readExactly(4, until: time)
        let length = header.reduce(0) { ($0 << 8) | Int($1) }
        guard (1...Self.maxBytes).contains(length) else { throw Failure.invalidInput }
        return try readExactly(length, until: time)
    }

    private func readExactly(_ count: Int, until time: DispatchTime) throws -> Data {
        var data = Data(count: count)
        try data.withUnsafeMutableBytes { bytes in
            guard let base = bytes.baseAddress else { throw Failure.transport }
            var offset = 0
            while offset < count {
                try wait(Int16(POLLIN), until: time)
                let size = Darwin.read(fd, base.advanced(by: offset), count - offset)
                if size > 0 { offset += size }
                else if size == 0 || (errno != EINTR && errno != EAGAIN) { throw Failure.transport }
            }
        }
        return data
    }

    func writeFrame(_ payload: Data, until time: DispatchTime) throws {
        guard (1...Self.maxBytes).contains(payload.count) else { throw Failure.invalidInput }
        var size = UInt32(payload.count).bigEndian
        var data = withUnsafeBytes(of: &size) { Data($0) }
        data.append(payload)
        try data.withUnsafeBytes { bytes in
            guard let base = bytes.baseAddress else { throw Failure.transport }
            var offset = 0
            while offset < bytes.count {
                try wait(Int16(POLLOUT), until: time)
                let result = Darwin.write(fd, base.advanced(by: offset), bytes.count - offset)
                if result > 0 { offset += result }
                else if result == 0 || (errno != EINTR && errno != EAGAIN) { throw Failure.transport }
            }
        }
    }
}

package struct IPCUnavailable: Error, Sendable {}

package struct IPCClient: Sendable {
    package let endpoint: UnixEndpoint

    package init(paths: WorkspacePaths) throws { endpoint = try UnixEndpoint(paths: paths) }

    package func send(_ request: Request, timeout: TimeInterval = 30) async throws -> JSON {
        try await withCheckedThrowingContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                do {
                    let end = Descriptor.deadline(timeout)
                    let connection: Descriptor
                    do { connection = try endpoint.connect(timeout: min(timeout, 2)) }
                    catch Failure.unavailable { throw IPCUnavailable() }
                    try connection.writeFrame(Codec.encoder().encode(request), until: end)
                    let data = try connection.readFrame(until: end)
                    let response = try Codec.decoder().decode(Response.self, from: data)
                    guard response.protocolVersion == 1 else { throw Failure.incompatible }
                    if let failure = response.failure { throw failure }
                    guard let value = response.value else { throw Failure.transport }
                    continuation.resume(returning: value)
                } catch { continuation.resume(throwing: error) }
            }
        }
    }
}

package final class IPCServer: Sendable {
    private let source: any DispatchSourceRead
    private let endpoint: UnixEndpoint

    package init(endpoint: UnixEndpoint, handler: @escaping @Sendable (Request) async throws -> JSON) throws {
        self.endpoint = endpoint
        let listener = try endpoint.bind()
        let queue = DispatchQueue(label: "app.codexswitchboard.ipc.accept", qos: .userInitiated)
        let capacity = DispatchSemaphore(value: 32)
        source = DispatchSource.makeReadSource(fileDescriptor: listener.fd, queue: queue)
        source.setEventHandler {
            while true {
                let fd = accept(listener.fd, nil, nil)
                if fd < 0 {
                    if errno == EINTR { continue }
                    return
                }
                guard let socket = try? Descriptor(fd), (try? socket.verifyPeer()) != nil else { continue }
                guard capacity.wait(timeout: .now()) == .success else { continue }
                Self.process(socket, handler: handler, capacity: capacity)
            }
        }
        source.activate()
    }

    private static func process(_ socket: Descriptor, handler: @escaping @Sendable (Request) async throws -> JSON,
                                capacity: DispatchSemaphore) {
        DispatchQueue.global(qos: .userInitiated).async {
            let request: Request
            do {
                let data = try socket.readFrame(until: Descriptor.deadline(3))
                request = try Codec.decoder().decode(Request.self, from: data)
            } catch {
                send(Response(failure: .invalidInput), to: socket)
                capacity.signal()
                return
            }
            Task {
                let response: Response
                do { response = Response(value: try await handler(request)) }
                catch is CancellationError { response = Response(failure: .cancelled) }
                catch { response = Response(failure: error as? Failure ?? .integrity) }
                DispatchQueue.global(qos: .userInitiated).async {
                    send(response, to: socket)
                    capacity.signal()
                }
            }
        }
    }

    private static func send(_ response: Response, to socket: Descriptor) {
        let data = try? Codec.encoder().encode(response)
        let valid = data.flatMap { $0.count <= Descriptor.maxBytes ? $0 : nil }
        if let payload = valid ?? (try? Codec.encoder().encode(Response(failure: .invalidInput))) {
            try? socket.writeFrame(payload, until: Descriptor.deadline(4))
        }
    }

    package func stop() {
        source.cancel()
        unlink(endpoint.path)
    }
}
