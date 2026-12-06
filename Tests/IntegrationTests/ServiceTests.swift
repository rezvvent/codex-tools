import Domain
import Foundation
import Storage
import SwitchboardCore
import Testing

@Test func foregroundOwnerLeaseAndVersionedIpcRemainExclusive() async throws {
    let paths = try testWorkspace()
    defer { try? FileManager.default.removeItem(at: paths.root) }
    let host = try await ServiceHost.launch(paths: paths, mode: .foregroundCLI)
    do {
        let client = try IPCClient(paths: paths)
        let isPrivate = try #require(FileManager.default.attributesOfItem(atPath: client.endpoint.path)[.posixPermissions] as? NSNumber)
        #expect(isPrivate.intValue == 0o600)
        await #expect(throws: Failure.busy) { _ = try await ServiceHost.launch(paths: paths, mode: .foregroundCLI) }
        let status = try await client.send(Request(.status)).decoded(ServiceStatus.self)
        #expect(status.mode == .foregroundCLI)
        #expect(status.gateway.port == nil)

        let incompatible: JSON = .object(["protocolVersion": .integer(999), "operation": .string("status"), "payload": .object([:])])
        let oldPeer = try incompatible.decoded(Request.self)
        await #expect(throws: Failure.incompatible) { _ = try await client.send(oldPeer) }

        let first = Request(.profileAdd, .object(["name": .string("Personal"), "kind": .string("chatGPT")]))
        let second = Request(.profileAdd, .object(["name": .string("Organization"), "kind": .string("chatGPT")]))
        async let a = client.send(first)
        async let b = client.send(second)
        _ = try await (a, b)
        let view = try await client.send(Request(.overview)).decoded(WorkspaceView.self)
        #expect(Set(view.profiles.map(\.name)) == Set(["Personal", "Organization"]))
        #expect(view.snapshots.isEmpty)
    } catch { await host.stop(); throw error }
    await host.stop()
    let client = try IPCClient(paths: paths)
    await #expect(throws: IPCUnavailable.self) { _ = try await client.send(Request(.status)) }
    let restarted = try await ServiceHost.launch(paths: paths, mode: .foregroundCLI)
    do {
        let persisted = try await client.send(Request(.overview)).decoded(WorkspaceView.self)
        #expect(persisted.profiles.count == 2)
    } catch { await restarted.stop(); throw error }
    await restarted.stop()
}

@Test func traceRequiresConfirmationAndExcludesOperationPayloads() async throws {
    let paths = try testWorkspace()
    defer { try? FileManager.default.removeItem(at: paths.root) }
    let host = try await ServiceHost.launch(paths: paths, mode: .foregroundCLI)
    do {
        let client = try IPCClient(paths: paths)
        _ = try await client.send(Request(.traceStart))
        let secretMarker = "fixture-only-field-that-must-not-be-traced"
        _ = try await client.send(Request(.profileAdd, .object(["name": .string("Trace fixture"), "kind": .string("chatGPT"),
                                                               "ignoredField": .string(secretMarker)])))
        await #expect(throws: Failure.invalidInput) { _ = try await client.send(Request(.traceExport)) }
        let trace = try await client.send(Request(.traceExport, .object(["confirmed": .bool(true)])))
        #expect(trace.array?.first?["event"].string == "profileAdd")
        let bytes = try Codec.encoder().encode(trace)
        #expect(!String(decoding: bytes, as: UTF8.self).contains(secretMarker))
        _ = try await client.send(Request(.traceStop))
        let status = try await client.send(Request(.traceStatus))
        #expect(status["expiresAt"] == .null)
    } catch { await host.stop(); throw error }
    await host.stop()
}
