import Darwin
import Domain
import Foundation
import Storage

package actor ServiceHost {
    package nonisolated let owner: Owner
    private var lease: FileLease?
    private var server: IPCServer?

    private init(owner: Owner, lease: FileLease, server: IPCServer) {
        self.owner = owner
        self.lease = lease
        self.server = server
    }

    package static func launch(paths: WorkspacePaths, mode: OwnerMode, notice: @escaping Owner.Notice = { _ in }) async throws -> ServiceHost {
        let lease = try FileLease(paths.ownerLock)
        let owner = try Owner(paths: paths, mode: mode, notice: notice)
        await owner.start()
        do {
            let server = try IPCServer(endpoint: UnixEndpoint(paths: paths)) { try await owner.execute($0) }
            return ServiceHost(owner: owner, lease: lease, server: server)
        } catch {
            await owner.close()
            throw error
        }
    }

    package func stop() async {
        guard lease != nil, let server else { return }
        self.server = nil
        server.stop()
        await owner.close()
        lease?.relinquish()
        lease = nil
    }
}

package struct Connection: Sendable {
    package let paths: WorkspacePaths
    private let remote: IPCClient
    private let local: ServiceHost?

    private init(paths: WorkspacePaths, remote: IPCClient, local: ServiceHost?) {
        self.paths = paths
        self.remote = remote
        self.local = local
    }

    package static func attach(paths: WorkspacePaths, mode: OwnerMode, notice: @escaping Owner.Notice = { _ in }) async throws -> Self {
        let client = try IPCClient(paths: paths)
        for attempt in 0..<16 {
            do {
                _ = try await client.send(Request(.status), timeout: 2)
                return Connection(paths: paths, remote: client, local: nil)
            } catch is IPCUnavailable {
                do {
                    let host = try await ServiceHost.launch(paths: paths, mode: mode, notice: notice)
                    return Connection(paths: paths, remote: client, local: host)
                } catch Failure.busy {
                    if attempt < 15 { try await Task.sleep(for: .milliseconds(80)) }
                }
            }
        }
        throw Failure.busy
    }

    package var ownsProcess: Bool { local != nil }

    package func send(_ op: Operation, _ payload: JSON = .object([:]), timeout: TimeInterval = 30) async throws -> JSON {
        let request = Request(op, payload)
        if let local { return try await local.owner.execute(request) }
        return try await remote.send(request, timeout: timeout)
    }

    package func stopLocal() async { await local?.stop() }

    package func waitForStop() async {
        guard let local else { return }
        for await _ in local.owner.stops { return }
    }
}

package enum ServiceLoop {
    package static func serve(paths: WorkspacePaths, mode: OwnerMode, notice: @escaping Owner.Notice = { _ in }) async throws {
        let host = try await ServiceHost.launch(paths: paths, mode: mode, notice: notice)
        let (signals, emit) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
        let sources = [SIGTERM, SIGINT, SIGHUP].map { number in
            signal(number, SIG_IGN)
            let source = DispatchSource.makeSignalSource(signal: number, queue: .global(qos: .utility))
            source.setEventHandler { emit.yield(()) }
            source.activate()
            return source
        }
        await withTaskGroup(of: Void.self) { group in
            group.addTask { for await _ in signals { return } }
            group.addTask { for await _ in host.owner.stops { return } }
            _ = await group.next()
            group.cancelAll()
        }
        for source in sources { source.cancel() }
        emit.finish()
        // The socket delivers the acknowledgment before relinquishing ownership.
        try? await Task.sleep(for: .milliseconds(100))
        await host.stop()
    }
}
