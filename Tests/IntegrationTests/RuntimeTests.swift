import CodexRuntime
import Darwin
import Domain
import Foundation
import Storage
import SwitchboardCore
import Testing

func fixturePath(_ name: String) throws -> URL {
    try #require(Bundle.module.resourceURL?.appendingPathComponent("Fixtures").appendingPathComponent(name))
}

func testWorkspace() throws -> WorkspacePaths {
    try WorkspacePaths(root: FileManager.default.temporaryDirectory.appendingPathComponent("switchboard-" + UUID().uuidString))
}

private func mockBinary() throws -> RuntimeBinary {
    let source = try fixturePath("mock_codex.py")
    #expect(FileManager.default.isExecutableFile(atPath: source.path))
    return RuntimeBinary(path: source.path, version: "codex-cli 0.174.0", architectures: [RuntimeDiscovery.hostArchitecture])
}

func eventually<T: Sendable>(within duration: Duration = .seconds(5),
                             _ operation: () async throws -> T?) async throws -> T {
    let clock = ContinuousClock()
    let end = clock.now.advanced(by: duration)
    while clock.now < end {
        if let result = try await operation() { return result }
        try await Task.sleep(for: .milliseconds(20))
    }
    throw Failure.timeout
}

@Test func stdioTimeoutCancellationSchemaMismatchAndChildExit() async throws {
    let paths = try testWorkspace()
    defer { try? FileManager.default.removeItem(at: paths.root) }
    let binary = try mockBinary()
    let contract = try await RuntimeCatalog().contract(for: binary)
    #expect(Contract.required.allSatisfy(contract.supports))
    #expect(contract.deviceCode)
    let spec = try RuntimeSpec(binary: binary, paths: paths, profileID: UUID())
    let server = AppServer(spec: spec, contract: contract)
    do {
        try await server.start()
        await #expect(throws: Failure.timeout) {
            _ = try await server.request("model/list", ["fixtureDelayMs": .integer(150)], timeout: .milliseconds(30))
        }
        let cancel = Task { try await server.request("model/list", ["fixtureDelayMs": .integer(130)]) }
        try await Task.sleep(for: .milliseconds(20))
        cancel.cancel()
        await #expect(throws: CancellationError.self) { _ = try await cancel.value }
        let model = try await server.request("model/list", ["fixtureLabel": .string("after-timeout")])
        #expect(model["data"].array?.first?["id"].string == "after-timeout")
        await #expect(throws: Failure.incompatible) {
            _ = try await server.request("model/list", ["fixtureInvalid": .bool(true)])
        }
        _ = try await server.request("model/list")
        await #expect(throws: Failure.transport) {
            _ = try await server.request("model/list", ["fixtureCrash": .bool(true)])
        }
        #expect(await !server.alive)
    } catch { await server.stop(); throw error }
    await server.stop()
}

@Test func stdioRejectsEffectiveConfigOutsideTheProfileHome() async throws {
    let paths = try testWorkspace()
    defer { try? FileManager.default.removeItem(at: paths.root) }
    let binary = try mockBinary()
    let contract = try await RuntimeCatalog().contract(for: binary)
    let spec = try RuntimeSpec(binary: binary, paths: paths, profileID: UUID())
    try SecureFiles.writeAtomically(Data(#"{"wrongIsolation":true}"#.utf8),
                                    to: URL(fileURLWithPath: spec.home).appendingPathComponent("fixture-scenario.json"))
    let server = AppServer(spec: spec, contract: contract)
    await #expect(throws: Failure.integrity) { try await server.start() }
    #expect(await !server.alive)
    await server.stop()
}

private struct Scenario: Encodable {
    let scope: String
    let email: String
    let workspace: String
    var used: Int
    var blocked = false
    var rateError: Int? = nil
    var failFirstReset = false
    var resetsAt = Int(Date().timeIntervalSince1970) + 3600
    var quotaNotification = false
}

private func set(_ scenario: Scenario, paths: WorkspacePaths, profile: UUID) throws {
    try SecureFiles.writeAtomically(Codec.encoder().encode(scenario),
                                    to: paths.home(profile).appendingPathComponent("fixture-scenario.json"))
}

private func fields(_ id: UUID) -> [String: JSON] { ["id": .string(id.uuidString)] }

private func invoke(_ owner: Owner, _ action: SwitchboardCore.Operation, _ params: [String: JSON] = [:]) async throws -> JSON {
    try await owner.execute(Request(action, .object(params)))
}

private func connect(_ owner: Owner, _ profile: Profile) async throws -> Profile {
    _ = try await invoke(owner, .login, fields(profile.id))
    _ = try await eventually {
        let reply = try await invoke(owner, .loginStatus, fields(profile.id))
        return reply["phase"].string == "confirmIdentity" ? reply : nil
    }
    return try await invoke(owner, .loginConfirm, fields(profile.id)).decoded(Profile.self)
}

private func project(_ name: String, paths: WorkspacePaths, owner: Owner) async throws -> Project {
    let url = try SecureFiles.directory(paths.root.appendingPathComponent(name, isDirectory: true))
    let project = Project(name: name, path: url.path)
    _ = try await owner.execute(Request(.project, JSON.encode(project)))
    return project
}

@Test func twoProfilesHaveIndependentQuotaCliSessionsAndLogout() async throws {
    let paths = try testWorkspace()
    defer { try? FileManager.default.removeItem(at: paths.root) }
    let owner = try Owner(paths: paths, mode: .foregroundCLI, testBinary: mockBinary())
    await owner.start()
    do {
        let personal = try await invoke(owner, .profileAdd, ["name": .string("Personal"), "kind": .string("chatGPT"),
                                                             "email": .string("one@example.test")]).decoded(Profile.self)
        let work = try await invoke(owner, .profileAdd, ["name": .string("Work"), "kind": .string("chatGPT"),
                                                         "email": .string("two@example.test")]).decoded(Profile.self)
        let a = Scenario(scope: "one", email: "one@example.test", workspace: "Personal", used: 21)
        let b = Scenario(scope: "two", email: "two@example.test", workspace: "Studio", used: 52)
        try set(a, paths: paths, profile: personal.id)
        try set(b, paths: paths, profile: work.id)

        let personalLogin = try await connect(owner, personal)
        let workLogin = try await connect(owner, work)
        #expect(personalLogin.scope == "account:one")
        #expect(workLogin.scope == "account:two")
        let view = try await invoke(owner, .overview).decoded(WorkspaceView.self)
        #expect(view.snapshots[personal.id]?.confirmed == true)
        #expect(view.snapshots[personal.id]?.windows.first?.visibleUsed == 21)
        #expect(view.snapshots[work.id]?.confirmed == true)
        #expect(view.snapshots[work.id]?.windows.first?.visibleUsed == 52)
        #expect(view.snapshots[work.id]?.pools.count == 2)

        let folder = try await project("Shared reference", paths: paths, owner: owner)
        _ = try await invoke(owner, .select, fields(personal.id).merging(["target": .string("cli")]) { current, _ in current })
        _ = try await invoke(owner, .select, fields(work.id).merging(["target": .string("embedded")]) { current, _ in current })
        let launch = try await invoke(owner, .prepareCLI, ["cwd": .string(folder.path)])
        #expect(launch["profile"]["id"].string == personal.id.uuidString)
        #expect(launch["runtime"]["home"].string == (try paths.home(personal.id)).path)
        #expect(launch["runtime"]["home"].string != (try paths.home(work.id)).path)

        do {
            let legacyCLI = try FileLease(paths.activityLock(work.id))
            defer { withExtendedLifetime(legacyCLI) {} }
            let selection = try await invoke(owner, .select, ["id": .string(work.id.uuidString), "target": .string("cli")])
                .decoded(Selection.self)
            #expect(selection.profileID == work.id)
            let desktop = try await invoke(owner, .select, ["id": .string(work.id.uuidString), "target": .string("desktop"),
                                                            "prepareDesktop": .bool(false)]).decoded(Selection.self)
            #expect(desktop.profileID == work.id)
            await #expect(throws: Failure.busy) { _ = try await invoke(owner, .prepareCLI, ["cwd": .string(folder.path)]) }
        }
        let switched = try await invoke(owner, .prepareCLI, ["cwd": .string(folder.path)])
        #expect(switched["profile"]["id"].string == work.id.uuidString)
        #expect(switched["runtime"]["home"].string == (try paths.home(work.id)).path)

        do {
            let projectLease = try FileLease(paths.projectLock(folder.path))
            defer { withExtendedLifetime(projectLease) {} }
            await #expect(throws: Failure.busy) {
                _ = try await invoke(owner, .prepareCLI, ["cwd": .string(folder.path), "preflight": .bool(true)])
            }
        }

        let revision = try #require(try await invoke(owner, .watchQuotas).string)
        var update = b
        update.used = 67
        update.quotaNotification = true
        try set(update, paths: paths, profile: work.id)
        async let changed = invoke(owner, .watchQuotas, ["after": .string(revision)])
        _ = try await invoke(owner, .models, fields(work.id))
        let changedRevision = try await changed.string
        #expect(changedRevision != revision)
        let liveQuotas = try await invoke(owner, .overview).decoded(WorkspaceView.self)
        #expect(liveQuotas.snapshots[work.id]?.windows.first?.visibleUsed == 67)
        #expect(liveQuotas.snapshots[work.id]?.confirmed == false)
        #expect(liveQuotas.snapshots[work.id]?.pools.count == 2)
        #expect(liveQuotas.snapshots[work.id]?.pools.first?.windows.map(\.visibleUsed) == [67, 19])
        #expect(liveQuotas.snapshots[personal.id]?.windows.first?.visibleUsed == 21)

        let starting = try await invoke(owner, .chatStart, ["project": .string(folder.id.uuidString), "text": .string("Local fixture prompt.")])
        let jobID = try #require(starting["job"]["id"].string)
        let chat = try await eventually {
            let state = try await invoke(owner, .chatState, ["id": .string(jobID)])
            return state["approvals"].array?.isEmpty == false ? state : nil
        }
        let approval = try #require(chat["approvals"].array?.first?["id"].string)
        _ = try await invoke(owner, .approve, ["id": .string(approval), "accept": .bool(true)])
        let completed = try await eventually {
            let state = try await invoke(owner, .chatState, ["id": .string(jobID)])
            return state["job"]["phase"].string == "completed" ? state : nil
        }
        #expect(completed["job"]["profileID"].string == work.id.uuidString)
        #expect(completed["job"]["workspace"].string == "account:two")
        #expect(completed["text"].string == "A synthetic answer.")
        #expect(completed["sandbox"].string == "workspaceWrite")

        _ = try await invoke(owner, .logout, fields(personal.id))
        let after = try await invoke(owner, .quota, fields(work.id)).decoded(QuotaSnapshot.self)
        #expect(after.confirmed)
        #expect(after.scope == "account:two")
        let final = try await invoke(owner, .overview).decoded(WorkspaceView.self)
        #expect(final.profiles.first(where: { $0.id == personal.id })?.authorization == .needsLogin)
        #expect(final.profiles.first(where: { $0.id == work.id })?.authorization == .connected)
        let backup = try await invoke(owner, .backup)
        let backupBody = String(decoding: try Codec.encoder().encode(backup), as: UTF8.self)
        #expect(!backupBody.contains("account:two"))
        #expect(!backupBody.contains("Local fixture prompt."))
    } catch { await owner.close(); throw error }
    await owner.close()
}

@Test func resetRetriesUseTheSameProviderIdempotencyKey() async throws {
    let paths = try testWorkspace()
    defer { try? FileManager.default.removeItem(at: paths.root) }
    let owner = try Owner(paths: paths, mode: .foregroundCLI, testBinary: mockBinary())
    await owner.start()
    do {
        let profile = try await invoke(owner, .profileAdd, ["name": .string("Work"), "kind": .string("chatGPT")]).decoded(Profile.self)
        try set(Scenario(scope: "reset-test", email: "reset@example.test", workspace: "Lab", used: 100,
                         blocked: true, failFirstReset: true), paths: paths, profile: profile.id)
        _ = try await connect(owner, profile)
        await #expect(throws: Failure.unavailable) {
            _ = try await invoke(owner, .consumeReset, fields(profile.id))
        }
        #expect(try await invoke(owner, .consumeReset, fields(profile.id)).string == "reset")
        let file = try paths.home(profile.id).appendingPathComponent("reset-ids.txt")
        let keys = try String(contentsOf: file, encoding: .utf8).split(whereSeparator: \.isNewline).map(String.init)
        #expect(keys.count == 2)
        #expect(Set(keys).count == 1)
    } catch { await owner.close(); throw error }
    await owner.close()
}

@Test func providerExhaustionSelectsOnlySeparateProjectAndRecoveryPreservesJobAffinity() async throws {
    let paths = try testWorkspace()
    defer { try? FileManager.default.removeItem(at: paths.root) }
    let owner = try Owner(paths: paths, mode: .foregroundCLI, testBinary: mockBinary())
    await owner.start()
    do {
        let a = try await invoke(owner, .profileAdd, ["name": .string("A"), "kind": .string("chatGPT")]).decoded(Profile.self)
        let b = try await invoke(owner, .profileAdd, ["name": .string("B"), "kind": .string("chatGPT")]).decoded(Profile.self)
        var aState = Scenario(scope: "a", email: "a@example.test", workspace: "A", used: 70)
        try set(aState, paths: paths, profile: a.id)
        try set(Scenario(scope: "b", email: "b@example.test", workspace: "B", used: 30), paths: paths, profile: b.id)
        _ = try await connect(owner, a)
        _ = try await connect(owner, b)
        _ = try await invoke(owner, .select, fields(a.id))
        let original = try await project("Original", paths: paths, owner: owner)
        let separate = try await project("Separate", paths: paths, owner: owner)
        // Establish the original project scope before enabling alternate routing elsewhere.
        let first = try await invoke(owner, .chatStart, ["project": .string(original.id.uuidString), "text": .string("Original fixture.")])
        let originalJob = try #require(first["job"]["id"].string)
        _ = try await invoke(owner, .chatInterrupt, ["id": .string(originalJob)])
        _ = try await eventually {
            let state = try await invoke(owner, .chatState, ["id": .string(originalJob)])
            return state["job"]["phase"].string == "interrupted" ? state : nil
        }

        var settings = try await invoke(owner, .settings).decoded(Settings.self)
        settings.rules = [Rule(mode: .separateWork, target: .embedded, projectID: original.id, priority: [b.id]),
                          Rule(mode: .separateWork, target: .embedded, projectID: separate.id, priority: [b.id])]
        _ = try await invoke(owner, .settings, ["settings": JSON.encode(settings)])
        aState.rateError = 429
        try set(aState, paths: paths, profile: a.id)
        await #expect(throws: Failure.unavailable) { _ = try await invoke(owner, .quota, fields(a.id)) }
        let noSwitch = try await invoke(owner, .overview).decoded(WorkspaceView.self)
        #expect(noSwitch.events.filter { $0.reason == .quota }.isEmpty)

        aState.rateError = nil
        aState.blocked = true
        aState.used = 100
        try set(aState, paths: paths, profile: a.id)
        _ = try await invoke(owner, .quota, fields(a.id))
        _ = try await invoke(owner, .quota, fields(a.id))
        await #expect(throws: Failure.quotaBlocked) {
            _ = try await invoke(owner, .chatStart, ["project": .string(original.id.uuidString), "text": .string("Retry in original.")])
        }
        let exhausted = try await invoke(owner, .overview).decoded(WorkspaceView.self)
        #expect(exhausted.targets["embedded"]?.profileID == a.id)
        #expect(exhausted.targets["embedded:" + original.id.uuidString]?.profileID == nil)
        #expect(exhausted.targets["embedded:" + separate.id.uuidString]?.profileID == b.id)
        #expect(exhausted.events.filter { $0.reason == .quota }.count == 1)
        let blocked = try #require(exhausted.jobs.first { $0.phase == .blockedByQuota })
        #expect(blocked.profileID == a.id)
        #expect(blocked.workspace == "account:a")

        aState.used = 7
        aState.blocked = false
        try set(aState, paths: paths, profile: a.id)
        _ = try await invoke(owner, .quota, fields(a.id))
        let recovered = try await invoke(owner, .overview).decoded(WorkspaceView.self)
        #expect(recovered.jobs.first(where: { $0.id == blocked.id })?.phase == .interrupted)
        #expect(recovered.jobs.first(where: { $0.id == blocked.id })?.profileID == a.id)
        #expect(recovered.targets["embedded:" + separate.id.uuidString]?.profileID == b.id)
    } catch { await owner.close(); throw error }
    await owner.close()
}

private let realBinaryPath = ProcessInfo.processInfo.environment["SWITCHBOARD_TEST_CODEX"] ??
    FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".local/bin/codex").path

@Test(.enabled(if: FileManager.default.isExecutableFile(atPath: realBinaryPath),
               "Point SWITCHBOARD_TEST_CODEX at an installed Codex binary"))
func realCodexHandshakeSchemaAndTwoEmptyHomes() async throws {
    let paths = try testWorkspace()
    defer { try? FileManager.default.removeItem(at: paths.root) }
    let binary = try await RuntimeDiscovery.locate(explicit: realBinaryPath)
    let catalog = RuntimeCatalog()
    let contract = try await catalog.contract(for: binary)
    #expect(Contract.required.allSatisfy(contract.supports))
    if binary.version == "codex-cli 0.174.0" {
        let experimental = try await catalog.contract(for: binary, experimental: true)
        #expect(!contract.supports("accountSession/list"))
        #expect(experimental.supports("accountSession/list"))
        #expect(experimental.supports("accountSession/switch"))
    }
    let a = try RuntimeSpec(binary: binary, paths: paths, profileID: UUID())
    let b = try RuntimeSpec(binary: binary, paths: paths, profileID: UUID())
    let first = AppServer(spec: a, contract: contract)
    let second = AppServer(spec: b, contract: contract)
    do {
        async let left: Void = first.start()
        async let right: Void = second.start()
        _ = try await (left, right)
        #expect(a.home != b.home)
        #expect(a.logs != b.logs)
        #expect(a.state != b.state)
        #expect(try await first.request("account/read", ["refreshToken": .bool(false)])["account"] == .null)
        #expect(try await second.request("account/read", ["refreshToken": .bool(false)])["account"] == .null)
        #expect(!FileManager.default.fileExists(atPath: a.home + "/auth.json"))
        #expect(!FileManager.default.fileExists(atPath: b.home + "/auth.json"))

        if contract.supports("config/batchWrite") {
            let config = URL(fileURLWithPath: a.home).appendingPathComponent("config.toml")
            try SecureFiles.writeAtomically(Data("[history]\npersistence = \"none\"\n".utf8), to: config)
            try await first.prepareDesktopConfiguration()
            let saved = try SecureFiles.read(config)
            let text = try #require(String(data: saved, encoding: .utf8))
            #expect(text.contains("cli_auth_credentials_store = \"keyring\""))
            #expect(text.contains("persistence = \"none\""))
            #expect(!FileManager.default.fileExists(atPath: b.home + "/config.toml"))
            try await first.prepareDesktopConfiguration()
            #expect(try SecureFiles.read(config) == saved)
        }
    } catch { await first.stop(); await second.stop(); throw error }
    await first.stop()
    await second.stop()
}

@Test func cliRunPreservesPseudoTerminalExitStatusAndProfileEnvironment() async throws {
    let paths = try testWorkspace()
    defer { try? FileManager.default.removeItem(at: paths.root) }
    let testBundle = Bundle.main.bundleURL
    let builtCLI = [
        testBundle.deletingLastPathComponent().appendingPathComponent("codex-switchboard"),
        URL(fileURLWithPath: FileManager.default.currentDirectoryPath).appendingPathComponent(".build/debug/codex-switchboard")
    ]
    let cli = try #require(builtCLI.first(where: { FileManager.default.isExecutableFile(atPath: $0.path) }))
    let runtimePath = paths.root.appendingPathComponent("mock-codex-native").path
    var compilerArguments = ["-std=c99", "-o", runtimePath, try fixturePath("mock_codex_cli.c").path]
    if let sdk = ProcessInfo.processInfo.environment["SDKROOT"], sdk.hasPrefix("/") {
        compilerArguments.insert(contentsOf: ["-isysroot", sdk], at: 0)
    }
    _ = try await Command.capture("/usr/bin/cc", compilerArguments, timeout: 20)
    try FileManager.default.copyItem(at: fixturePath("mock_codex.py"), to: paths.root.appendingPathComponent("mock_codex.py"))
    let binary = try await RuntimeDiscovery.locate(explicit: runtimePath)
    let owner = try Owner(paths: paths, mode: .foregroundCLI, testBinary: binary)
    await owner.start()

    let id: UUID
    let work: Project
    do {
        let added = try await invoke(owner, .profileAdd, ["name": .string("Fixture CLI"), "kind": .string("chatGPT")]).decoded(Profile.self)
        id = added.id
        try set(Scenario(scope: "terminal", email: "terminal@example.test", workspace: "Terminal", used: 15),
                paths: paths, profile: id)
        _ = try await connect(owner, added)
        work = try await project("Terminal directory", paths: paths, owner: owner)
        var settings = try await invoke(owner, .settings).decoded(Settings.self)
        settings.executable = runtimePath
        _ = try await invoke(owner, .settings, ["settings": JSON.encode(settings)])
    } catch { await owner.close(); throw error }
    await owner.close()

    var env = RuntimeDiscovery.environment()
    env["SWITCHBOARD_HOME"] = paths.root.path
    env["CODEX_HOME"] = "/wrong-path"
    env["OPENAI_API_KEY"] = "mock-secret-cli-should-strip"
    env["CHATGPT_AUTH_TOKEN"] = "mock-token-cli-should-strip"
    env["CODEX_SQLITE_HOME"] = "/wrong-state"
    let home = FileManager.default.homeDirectoryForCurrentUser.resolvingSymlinksInPath()
    let arguments = ["run", "--profile", id.uuidString]
    let projectArguments = ["--project", work.id.uuidString]

    do {
        let quotaRead = try FileLease(paths.activityLock(id), shared: true)
        let homeLease = try FileLease(paths.projectLock(home.path))
        defer { withExtendedLifetime((quotaRead, homeLease)) {} }
        for options in [projectArguments, []] {
            let child = Process()
            child.executableURL = URL(fileURLWithPath: "/usr/bin/script")
            child.currentDirectoryURL = home
            child.arguments = ["-q", "/dev/null", cli.path] + arguments + options + ["--", "--", "fixture-pass-through"]
            child.environment = env
            child.standardInput = FileHandle.nullDevice
            let combined = Pipe()
            child.standardOutput = combined
            child.standardError = combined
            try child.run()
            defer { if child.isRunning { child.terminate() } }
            _ = try await eventually(within: .seconds(15)) { child.isRunning ? nil : true }
            let raw = try #require(try combined.fileHandleForReading.readToEnd())
            let output = String(decoding: raw, as: UTF8.self)
            #expect(child.terminationStatus == 42, Comment(rawValue: output))
            #expect(output.contains("fixture received PTY and preserved environment isolation"))
            #expect(output.contains("Fixture CLI"))
            #expect(!output.contains("mock-secret-cli-should-strip"))
            #expect(!output.contains("mock-token-cli-should-strip"))
        }
    }

    var master: Int32 = -1
    var slave: Int32 = -1
    var tty = [CChar](repeating: 0, count: Int(PATH_MAX))
    try #require(openpty(&master, &slave, &tty, nil, nil) == 0)
    defer { close(master) }
    let terminal = FileHandle(fileDescriptor: slave, closeOnDealloc: true)
    defer { try? terminal.close() }
    let child = Process()
    child.executableURL = cli
    child.arguments = arguments + projectArguments + ["--", "--", "fixture-disconnect"]
    child.environment = env
    child.standardInput = terminal
    child.standardOutput = terminal
    child.standardError = terminal
    try child.run()
    defer { if child.isRunning { child.terminate() } }

    let ready = try paths.home(id).appendingPathComponent("terminal-ready")
    _ = try await eventually(within: .seconds(15)) { FileManager.default.fileExists(atPath: ready.path) ? true : nil }
    #expect(throws: Failure.busy) { _ = try FileLease(paths.activityLock(id)) }
    #expect(throws: Failure.busy) { _ = try FileLease(paths.projectLock(work.path)) }
    try #require(revoke(tty) == 0)
    _ = try await eventually { child.isRunning ? nil : true }
    #expect(child.terminationStatus == 128 + SIGKILL)
    _ = try FileLease(paths.activityLock(id))
    _ = try FileLease(paths.projectLock(work.path))
}

@Test func wakeRefreshReadsTheOriginalProfileFromPersistentState() async throws {
    let paths = try testWorkspace()
    defer { try? FileManager.default.removeItem(at: paths.root) }
    let binary = try mockBinary()
    let owner = try Owner(paths: paths, mode: .foregroundCLI, testBinary: binary)
    await owner.start()
    let profile: Profile
    var scenario = Scenario(scope: "wake-scope", email: "wake@example.test", workspace: "Wake", used: 14)
    do {
        let value = try await invoke(owner, .profileAdd, ["name": .string("Wake fixture"), "kind": .string("chatGPT")])
        profile = try value.decoded(Profile.self)
        try set(scenario, paths: paths, profile: profile.id)
        _ = try await connect(owner, profile)
        let initial = try await invoke(owner, .quota, fields(profile.id)).decoded(QuotaSnapshot.self)
        #expect(initial.windows.first?.visibleUsed == 14)
    } catch { await owner.close(); throw error }
    await owner.close()

    scenario.used = 31
    try set(scenario, paths: paths, profile: profile.id)
    let resumed = try Owner(paths: paths, mode: .foregroundCLI, testBinary: binary)
    await resumed.start()
    do {
        let cached = try await invoke(resumed, .quota, ["id": .string(profile.id.uuidString), "cached": .bool(true)])
        #expect(try cached.decoded(QuotaSnapshot.self).windows.first?.visibleUsed == 14)
        _ = try await invoke(resumed, .wake)
        let fresh = try await invoke(resumed, .quota, ["id": .string(profile.id.uuidString), "cached": .bool(true)])
        let snapshot = try fresh.decoded(QuotaSnapshot.self)
        #expect(snapshot.confirmed)
        #expect(snapshot.scope == "account:wake-scope")
        #expect(snapshot.windows.first?.visibleUsed == 31)
    } catch { await resumed.close(); throw error }
    await resumed.close()
}
