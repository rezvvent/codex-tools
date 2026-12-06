#if canImport(Darwin)
import Darwin
#else
import Glibc
#endif
import Dispatch
import Domain
import Foundation
import Gateway

private enum Action: String {
    case serve, check, metrics, changes
}

func report(_ line: String) {
    FileHandle.standardError.write(Data((line + "\n").utf8))
}

@main
struct GatewayMain {
    static func main() async {
        let arguments = Array(CommandLine.arguments.dropFirst())
        if arguments == ["--help"] || arguments == ["-h"] {
            print("Usage: switchboard-gateway <serve|check|metrics|changes> --config /absolute/path.json")
            return
        }
        guard arguments.count == 3, let action = Action(rawValue: arguments[0]), arguments[1] == "--config" else {
            report("Usage: switchboard-gateway <serve|check|metrics|changes> --config /absolute/path.json")
            exit(Failure.invalidInput.exitCode)
        }
        do {
            try await run(action, configurationPath: arguments[2])
        } catch {
            let failure = error as? Failure ?? .invalidInput
            report("switchboard-gateway: \(failure.rawValue): \(failure.errorDescription ?? "Operation failed.")")
            exit(failure.exitCode)
        }
    }

    private static func run(_ action: Action, configurationPath: String) async throws {
        let configuration = try Configuration.read(from: configurationPath)
        let folder = try configuration.stateDirectory.map { try LocalFiles.stateFolder($0, create: action == .serve) }
        let lease = try (action == .serve ? folder.map(LocalFiles.lease) : nil)
        defer { try? lease?.close() }
        let destination = folder?.appendingPathComponent("state.json")
        var state = try HeadlessState.read(destination)
        state.prune(retentionDays: configuration.retentionDays ?? 30)
        if action == .metrics || action == .changes {
            guard destination != nil else { throw Failure.unsupported }
            if action == .metrics { try output(JSON.object(state.summary())) }
            else { try output(state.changes) }
            return
        }

        let resolved = try configuration.resolve(state: state)
        if action == .check {
            try output(JSON.object(resolved.summary))
            return
        }

        let store = HeadlessStore(destination: destination, retentionDays: configuration.retentionDays ?? 30, initial: state)
        let saveClient: GatewayService.SetClient? = destination == nil ? nil : { @Sendable client, digest in
            try await store.change(client, digest: digest)
        }
        let saveRouting: GatewayService.SetRouting? = destination == nil ? nil : { @Sendable profileID, routing in
            try await store.change(profileID, routing: routing)
        }
        let gateway = GatewayService(record: { await store.record($0) }, recordStart: { await store.record($0) },
                                     budget: { await store.budget($0, since: $1) },
                                     saveClient: saveClient, saveRouting: saveRouting, readMetrics: { await store.metrics() })
        await gateway.configure(resolved.routes)

        let (signals, emitter) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
        let sources = [SIGTERM, SIGINT].map { number in
            signal(number, SIG_IGN)
            let source = DispatchSource.makeSignalSource(signal: number, queue: .global(qos: .utility))
            source.setEventHandler { emitter.yield(()) }
            source.activate()
            return source
        }
        defer {
            for source in sources { source.cancel() }
            emitter.finish()
        }

        let status = try await gateway.start(resolved.network)
        report("switchboard-gateway listening on \(resolved.network.host) port \(status.port ?? resolved.network.port)")
        for await _ in signals { break }
        try await gateway.stop()
    }

    private static func output(_ value: some Encodable) throws {
        let data = try Codec.encoder().encode(value)
        FileHandle.standardOutput.write(data + Data([10]))
    }
}
