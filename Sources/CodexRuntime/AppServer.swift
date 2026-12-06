import Darwin
import Domain
import Foundation
import Storage

package struct RuntimeEvent: Sendable {
    package let generation: UUID
    package let method: String
    package let params: JSON
    package let requestID: JSON?
}

package actor AppServer {
    private struct Pending {
        let method: String
        let continuation: CheckedContinuation<JSON, Error>
        let timer: Task<Void, Never>
    }

    package nonisolated let generation = UUID()
    package nonisolated let events: AsyncStream<RuntimeEvent>
    package nonisolated let contract: Contract
    private let emit: AsyncStream<RuntimeEvent>.Continuation
    private let process = Process()
    private let input = Pipe()
    private let output = Pipe()
    private let errors = Pipe()
    private let spec: RuntimeSpec
    private let arguments: [String]
    private var pending: [Int: Pending] = [:]
    private var requestsFromServer: [Data: String] = [:]
    private var reader: Task<Void, Never>?
    private var nextID = 0
    private var ended = false

    package init(spec: RuntimeSpec, contract: Contract, arguments: [String] = ["app-server", "--listen", "stdio://"]) {
        self.spec = spec
        self.contract = contract
        self.arguments = arguments
        (events, emit) = AsyncStream.makeStream(bufferingPolicy: .bufferingOldest(2048))
    }

    package var alive: Bool { !ended && process.isRunning }

    package func start() async throws {
        process.executableURL = URL(fileURLWithPath: spec.binary.path)
        process.currentDirectoryURL = URL(fileURLWithPath: spec.home)
        process.environment = spec.environment
        process.arguments = arguments + spec.options()
        process.standardInput = input
        process.standardOutput = output
        process.standardError = errors
        let (bytes, ingest) = AsyncStream.makeStream(of: Data.self, bufferingPolicy: .bufferingOldest(256))
        output.fileHandleForReading.readabilityHandler = { handle in
            let data = handle.availableData
            if data.isEmpty {
                ingest.finish()
                handle.readabilityHandler = nil
            } else if case .dropped = ingest.yield(data) {
                ingest.finish()
                handle.readabilityHandler = nil
            }
        }
        errors.fileHandleForReading.readabilityHandler = { handle in
            if handle.availableData.isEmpty { handle.readabilityHandler = nil }
        }
        do { try process.run() }
        catch { terminate(.unavailable); throw Failure.unavailable }
        let fd = input.fileHandleForWriting.fileDescriptor
        _ = fcntl(fd, F_SETNOSIGPIPE, 1)
        _ = fcntl(fd, F_SETFL, O_NONBLOCK)
        reader = Task { [weak self] in
            var buffer = Data()
            for await chunk in bytes {
                if Task.isCancelled { return }
                buffer.append(chunk)
                if buffer.count > 8 * 1024 * 1024 { break }
                while let newline = buffer.firstIndex(of: 10) {
                    let line = buffer.prefix(upTo: newline)
                    buffer.removeSubrange(...newline)
                    if !line.isEmpty { await self?.receive(Data(line)) }
                }
            }
            await self?.terminate(.transport)
        }
        do {
            let response = try await request("initialize", [
                "clientInfo": .object(["name": .string("codex-switchboard"), "title": .string("Codex Switchboard"),
                                       "version": .string("0.2.1")]),
                "capabilities": .object(["experimentalApi": .bool(contract.experimental)])
            ])
            guard let home = response["codexHome"].string,
                  SecureFiles.canonicalPath(home) == spec.home else { throw Failure.integrity }
            try send(.object(["method": .string("initialized")]))
            try await checkConfiguration()
        } catch {
            terminate(.transport)
            throw error
        }
    }

    package func checkConfiguration(cwd: String? = nil) async throws {
        var params: [String: JSON] = ["includeLayers": .bool(true)]
        if let cwd { params["cwd"] = .string(cwd) }
        let result = try await request("config/read", params)
        try spec.verifyConfiguration(result)
    }

    package func prepareDesktopConfiguration() async throws {
        let result = try await request("config/read", ["includeLayers": .bool(true)])
        try spec.verifyConfiguration(result)
        let file = spec.home + "/config.toml"
        guard let user = result["layers"].array?.first(where: { $0["name"]["type"].string == "user" }),
              let version = user["version"].string else { throw Failure.incompatible }
        let edits = spec.configurationOverrides.compactMap { key, value -> JSON? in
            let current = key.split(separator: ".").reduce(user["config"]) { $0[String($1)] }
            guard current != value else { return nil }
            return .object(["keyPath": .string(key), "value": value, "mergeStrategy": .string("replace")])
        }
        guard !edits.isEmpty else { return }
        let write = try await request("config/batchWrite", [
            "edits": .array(edits),
            "filePath": .string(file),
            "expectedVersion": .string(version)
        ])
        guard write["filePath"].string.flatMap({ SecureFiles.canonicalPath($0) }) == file else { throw Failure.integrity }
    }

    package func request(_ method: String, _ params: [String: JSON]? = nil,
                         timeout: Duration = .seconds(15)) async throws -> JSON {
        guard alive else { throw Failure.transport }
        guard contract.supports(method) else { throw Failure.unsupported }
        try Task.checkCancellation()
        nextID += 1
        let id = nextID
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                let timer = Task { [weak self] in
                    do { try await Task.sleep(for: timeout) } catch { return }
                    await self?.fail(id, with: Failure.timeout)
                }
                pending[id] = Pending(method: method, continuation: continuation, timer: timer)
                var fields: [String: JSON] = ["id": .integer(Int64(id)), "method": .string(method)]
                if let params { fields["params"] = .object(params) }
                do { try send(.object(fields)) }
                catch {
                    fail(id, with: error)
                    terminate(.transport)
                }
            }
        } onCancel: {
            Task { await self.fail(id, with: CancellationError()) }
        }
    }

    private func send(_ message: JSON) throws {
        var data = try Codec.encoder().encode(message)
        guard data.count < 448 * 1024 else { throw Failure.invalidInput }
        data.append(10)
        let fd = input.fileHandleForWriting.fileDescriptor
        let start = ContinuousClock.now
        try data.withUnsafeBytes { bytes in
            guard let base = bytes.baseAddress else { throw Failure.transport }
            var offset = 0
            while offset < bytes.count {
                let written = write(fd, base.advanced(by: offset), bytes.count - offset)
                if written > 0 { offset += written; continue }
                if written < 0 && errno == EINTR { continue }
                guard written < 0, errno == EAGAIN,
                      start.duration(to: .now) < .milliseconds(200) else { throw Failure.transport }
                var item = pollfd(fd: fd, events: Int16(POLLOUT), revents: 0)
                _ = poll(&item, 1, 20)
            }
        }
    }

    private func receive(_ data: Data) {
        guard !ended else { return }
        guard let message = try? Codec.decoder().decode(JSON.self, from: data), message.object != nil else {
            terminate(.incompatible)
            return
        }
        if let method = message["method"].string {
            let id = message["id"].string != nil || message["id"].int != nil ? message["id"] : nil
            if let id {
                guard requestsFromServer.count < 64, let key = try? Codec.encoder().encode(id) else {
                    terminate(.transport)
                    return
                }
                requestsFromServer[key] = method
            }
            if case .dropped = emit.yield(RuntimeEvent(generation: generation, method: method, params: message["params"], requestID: id)) {
                terminate(.transport)
            }
            return
        }
        guard let id = message["id"].int, let operation = pending.removeValue(forKey: id) else { return }
        operation.timer.cancel()
        let providerError = message["error"]
        if let code = providerError["code"].int {
            let failure: Failure = switch code {
            case -32601: .unsupported
            case -32602: .incompatible
            case 401: .authentication
            case 403: .forbidden
            default: .unavailable
            }
            operation.continuation.resume(throwing: failure)
            return
        }
        let result = message["result"]
        do {
            try contract.validate(result, for: operation.method)
            operation.continuation.resume(returning: result)
        } catch { operation.continuation.resume(throwing: error) }
    }

    package func reply(to id: JSON, result: JSON?) throws {
        let key = try Codec.encoder().encode(id)
        guard alive, requestsFromServer.removeValue(forKey: key) != nil else { throw Failure.notFound }
        if let result { try send(.object(["id": id, "result": result])) }
        else {
            try send(.object(["id": id, "error": .object([
                "code": .integer(-32601), "message": .string("Client request unavailable")
            ])]))
        }
    }

    private func fail(_ id: Int, with error: any Error) {
        guard let operation = pending.removeValue(forKey: id) else { return }
        operation.timer.cancel()
        operation.continuation.resume(throwing: error)
    }

    package func stop() async {
        terminate(.cancelled)
        let deadline = ContinuousClock.now.advanced(by: .milliseconds(1500))
        while process.isRunning, ContinuousClock.now < deadline {
            try? await Task.sleep(for: .milliseconds(20))
        }
    }

    private func terminate(_ failure: Failure) {
        guard !ended else { return }
        ended = true
        reader?.cancel()
        reader = nil
        for id in Array(pending.keys) { fail(id, with: failure) }
        requestsFromServer.removeAll()
        output.fileHandleForReading.readabilityHandler = nil
        errors.fileHandleForReading.readabilityHandler = nil
        try? input.fileHandleForWriting.close()
        if process.isRunning {
            process.terminate()
            let process = process
            DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 1) {
                if process.isRunning { kill(process.processIdentifier, SIGKILL) }
            }
        }
        emit.finish()
    }
}
