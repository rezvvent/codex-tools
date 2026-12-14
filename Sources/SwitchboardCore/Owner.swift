import CFNetwork
import CodexRuntime
import Darwin
import Domain
import Foundation
import Gateway
import Network
import ProfileService
import QuotaService
import Security
import SessionCoordinator
import Storage

package enum OwnerMode: String, Codable, Sendable { case gui, foregroundCLI, backgroundCLI, loginAgent }

package struct ServiceStatus: Codable, Sendable {
    package let mode: OwnerMode
    package let pid: Int32
    package let accepting: Bool
    package let network: Bool?
    package let gateway: GatewayStatus
}

package struct Diagnostic: Codable, Identifiable, Sendable {
    package enum State: String, Codable, Sendable { case passed, failed, skipped }
    package let id: String
    package let state: State
    package let details: String

    init(_ id: String, _ state: State, _ details: String) {
        self.id = id
        self.state = state
        self.details = details
    }
}

package actor Owner {
    package typealias Notice = @Sendable (QuotaNotice) async -> Void

    private let paths: WorkspacePaths
    private let store: Store
    private let secrets: Secrets
    private let runtimes: RuntimePool
    private let profiles: Profiles
    private let quotas: QuotaMonitor
    private let sessions: Coordinator
    private let gateway: GatewayService
    private let mode: OwnerMode
    private let notify: Notice
    private let pathMonitor = NWPathMonitor()
    private var networkAvailable: Bool?
    private var timer: Task<Void, Never>?
    private var accepting = true
    private var stopped = false
    private var configuring = false
    private var gatewayRevision: UInt64 = 0
    private var pruned = Date.distantPast
    private var trace: LocalTrace?
    package nonisolated let stops: AsyncStream<Void>
    private let stopEvent: AsyncStream<Void>.Continuation

    package init(paths: WorkspacePaths, mode: OwnerMode, notice: @escaping Notice = { _ in },
                 testBinary: RuntimeBinary? = nil) throws {
        self.paths = paths
        self.mode = mode
        notify = notice
        secrets = Secrets(paths: paths)
        store = try Store(paths: paths)
        try store.recoverInterruptedJobs()
        runtimes = RuntimePool(paths: paths, testBinary: testBinary)
        profiles = Profiles(store: store, paths: paths, runtimes: runtimes)
        quotas = QuotaMonitor(store: store, paths: paths, profiles: profiles, runtimes: runtimes)
        sessions = Coordinator(store: store, paths: paths, profiles: profiles, runtimes: runtimes)
        let store = store
        gateway = GatewayService(record: { try? store.record($0) }, recordStart: { try? store.record($0) },
                                 budget: { (try? store.dailyTokens(client: $0, since: $1)) ?? Int.max })
        (stops, stopEvent) = AsyncStream.makeStream(bufferingPolicy: .bufferingNewest(1))
    }

    package func start() async {
        await runtimes.connect(receiver: { [weak self] id, event in
            await self?.receive(id, event)
        }, disconnected: { [weak self] id, generation in
            await self?.disconnected(id, generation)
        })
        await quotas.connect(outcome: { [weak self] snapshot in await self?.sessions.quota(snapshot) }, notice: notify)
        await sessions.connect(changed: { [weak self] profile in await self?.announceSwitch(profile) },
                               quotaNeeded: { [weak self] id in _ = try? await self?.quotas.refresh(id) })
        guard mode != .foregroundCLI else { return }
        await sessions.recoverAutomaticContinuations()
        pathMonitor.pathUpdateHandler = { [weak self] path in
            let reachable = path.status == .satisfied
            Task { await self?.networkChanged(reachable) }
        }
        pathMonitor.start(queue: DispatchQueue(label: "app.codexswitchboard.network"))
        timer = Task { [weak self] in
            while !Task.isCancelled {
                do { try await Task.sleep(for: .seconds(20)) } catch { return }
                await self?.tick()
            }
        }
    }

    private func receive(_ id: UUID, _ event: RuntimeEvent) async {
        if activeTrace(), Self.traceEvents.contains(event.method) {
            trace?.record("appServer", event.method, profileID: id)
        }
        await profiles.handle(id, event: event)
        await sessions.handle(id, event)
        if event.method == "account/rateLimits/updated" || event.method == "turn/completed" {
            await quotas.handle(id, event)
        }
    }

    private static let traceEvents: Set<String> = [
        "account/login/completed", "account/updated", "account/rateLimits/updated",
        "thread/started", "thread/tokenUsage/updated", "turn/started", "turn/completed",
        "item/commandExecution/requestApproval", "item/fileChange/requestApproval", "item/permissions/requestApproval"
    ]

    private func activeTrace() -> Bool {
        guard let trace else { return false }
        if trace.expiresAt <= .now {
            self.trace = nil
            return false
        }
        return true
    }

    private func traceStatus() -> TraceStatus {
        _ = activeTrace()
        return TraceStatus(expiresAt: trace?.expiresAt, events: trace?.entries.count ?? 0)
    }

    private func disconnected(_ id: UUID, _ generation: UUID) async {
        if activeTrace() { trace?.record("appServer", "processStopped", profileID: id) }
        await profiles.disconnected(id, generation: generation)
        await sessions.disconnected(id, generation: generation)
    }

    private func networkChanged(_ reachable: Bool) async {
        let recovered = networkAvailable != true && reachable
        networkAvailable = reachable
        if recovered && accepting { await quotas.tick(force: true) }
    }

    private func tick() async {
        guard accepting, !configuring else { return }
        await profiles.expire()
        if networkAvailable != false { await quotas.tick() }
        var active = await sessions.activeIDs()
        active.formUnion(await profiles.activeIDs())
        active.formUnion(await quotas.activeIDs())
        active.formUnion(await quotas.watchedIDs())
        await runtimes.evictIdle(excluding: active)
        if Date.now.timeIntervalSince(pruned) > 3600 {
            pruned = .now
            if let settings = try? store.settings() { try? store.prune(days: settings.retentionDays) }
        }
    }

    private func announceSwitch(_ profile: Profile) async {
        guard let settings = try? store.settings(), settings.notifications,
              !settings.quietHours.contains(Calendar.current.component(.hour, from: .now)) else { return }
        await notify(QuotaNotice(profile: profile, kind: .switched))
    }

    package func close() async {
        guard !stopped else { return }
        stopped = true
        accepting = false
        timer?.cancel()
        timer = nil
        pathMonitor.cancel()
        try? await gateway.stop()
        await quotas.stop()
        await sessions.stop()
        await profiles.stop()
        await runtimes.stop()
        stopEvent.finish()
    }

    package func execute(_ input: Request) async throws -> JSON {
        guard input.protocolVersion == 1 else { throw Failure.incompatible }
        guard accepting || [.status, .gatewayStatus].contains(input.operation) else { throw Failure.cancelled }
        if configuring, ![.overview, .watchQuotas, .status, .gatewayStatus].contains(input.operation) { throw Failure.busy }
        let values = input.payload
        if ![.overview, .watchQuotas, .status, .chatState, .loginStatus, .traceStatus, .traceExport].contains(input.operation), activeTrace() {
            trace?.record("owner", input.operation.rawValue, profileID: values["id"].string.flatMap(UUID.init(uuidString:)))
        }
        func id(_ field: String = "id") throws -> UUID {
            guard let string = values[field].string, let id = UUID(uuidString: string) else { throw Failure.invalidInput }
            return id
        }
        func optionalID(_ field: String) throws -> UUID? {
            values[field] == .null ? nil : try id(field)
        }
        func string(_ key: String) throws -> String {
            guard let result = values[key].string else { throw Failure.invalidInput }
            return result
        }
        func target() throws -> Target {
            if values["target"] == .null { return .embedded }
            guard let target = Target(rawValue: try string("target")) else { throw Failure.invalidInput }
            return target
        }
        switch input.operation {
        case .overview: return try JSON.encode(store.view())
        case .watchQuotas: return .string(try await store.watchQuotas(after: values["after"].string))
        case .status:
            return try JSON.encode(ServiceStatus(mode: mode, pid: getpid(), accepting: accepting,
                                                 network: networkAvailable, gateway: await gateway.status()))
        case .stop:
            guard mode != .foregroundCLI else { throw Failure.unsupported }
            accepting = false
            stopEvent.yield(())
            return .bool(true)
        case .wake:
            await quotas.tick(force: true)
            return .bool(true)
        case .doctor: return try JSON.encode(await doctor(profileID: optionalID("id")))
        case .settings:
            if values["settings"] != .null {
                let proposed = try values["settings"].decoded(Settings.self)
                if let expected = try? values["expected"].decoded(Settings.self), expected != (try store.settings()) {
                    throw Failure.conflict
                }
                try await changeSettings(proposed)
            }
            return try JSON.encode(store.settings())
        case .profileAdd:
            guard let kind = ProfileKind(rawValue: try string("kind")) else { throw Failure.invalidInput }
            let api = values["api"] == .null ? nil : try values["api"].decoded(APIProfile.self)
            if let api, kind != .chatGPT { _ = try validateAPI(api, kind: kind) }
            else if kind != .chatGPT || api != nil { throw Failure.invalidInput }
            return try JSON.encode(await profiles.add(name: string("name"), kind: kind, expectedEmail: values["email"].string, api: api))
        case .profileEdit:
            let ids = try values["ids"].decoded([UUID].self)
            try await profiles.edit(ids, changes: values["changes"].decoded(ProfileEdit.self))
            await reloadGateway()
            return .bool(true)
        case .profileRemove:
            let profileID = try id()
            let connectedClients = try store.view().clients.filter { $0.profileID == profileID }
            try await profiles.remove(profileID, logout: values["logout"].bool == true)
            for client in connectedClients { try? secrets.delete("client:" + client.id.uuidString) }
            await reloadGateway()
            return .bool(true)
        case .login: return try JSON.encode(await profiles.begin(id(), device: values["device"].bool == true))
        case .loginStatus: return try JSON.encode(await profiles.loginState(id()))
        case .loginConfirm:
            let profile = try await profiles.confirm(id())
            _ = try? await quotas.refresh(profile.id)
            return try JSON.encode(profile)
        case .loginCancel: try await profiles.cancel(id()); return .bool(true)
        case .logout:
            try await profiles.logout(id())
            await reloadGateway()
            return .bool(true)
        case .apiConnect:
            let profile = try store.profile(id())
            guard let api = profile.api else { throw Failure.unsupported }
            let key = try string("key")
            let upstream = try Upstream(profileID: profile.id, profile: api, key: key, kind: profile.kind)
            _ = try await gateway.probe(upstream, network: networkSettings(port: store.settings().port))
            let connected = try await profiles.connectAPI(profile.id, key: key)
            await reloadGateway()
            return try JSON.encode(connected)
        case .apiModels:
            let profile = try store.profile(id())
            guard var settings = profile.api else { throw Failure.unsupported }
            settings.models = try values["models"].decoded([String].self)
            settings.aliases = try values["aliases"].decoded([String: String].self)
            _ = try validateAPI(settings, kind: profile.kind)
            let saved = try await profiles.updateAPIConfiguration(profile.id, api: settings)
            await reloadGateway()
            return try JSON.encode(saved)
        case .apiRouting:
            let profile = try store.profile(id())
            guard var api = profile.api else { throw Failure.unsupported }
            api.routing = try values["routing"].decoded(ModelRouting?.self)
            _ = try validateAPI(api, kind: profile.kind)
            let saved = try await profiles.updateAPIConfiguration(profile.id, api: api)
            await reloadGateway()
            return try JSON.encode(saved)
        case .workspaces: return try JSON.encode(await profiles.workspaces(id()))
        case .switchWorkspace:
            return try JSON.encode(await profiles.switchWorkspace(id(), accountID: string("account"), allowBrowser: values["browser"].bool == true))
        case .select:
            return try JSON.encode(await sessions.choose(id(), target: target(), projectID: optionalID("project"),
                                                         prepareDesktop: values["prepareDesktop"].bool ?? true))
        case .previous: return try JSON.encode(await sessions.previous(target: target(), project: optionalID("project")))
        case .prepareCLI:
            return try JSON.encode(await sessions.prepareCLI(profile: optionalID("id"), project: optionalID("project"),
                                                             cwd: string("cwd"), preflight: values["preflight"].bool == true,
                                                             continuingFrom: optionalID("continuingFrom"),
                                                             history: values["history"].array ?? []))
        case .quota:
            let profile = try store.profile(id())
            if values["cached"].bool == true { return try JSON.encode(store.lastSnapshot(for: profile)) }
            return try JSON.encode(await quotas.refresh(profile.id))
        case .refreshAll:
            let selected = try store.profiles().filter { $0.authorization == .connected && !$0.archived && $0.kind == .chatGPT }
            let ids = (try? values["ids"].decoded([UUID].self)).map(Set.init) ?? Set(selected.map(\.id))
            return try JSON.encode(await refresh(selected.filter { ids.contains($0.id) }))
        case .consumeReset: return .string(try await quotas.consumeReset(id()))
        case .nudge: return .string(try await quotas.nudgeOwner(id(), usageLimit: values["usageLimit"].bool == true))
        case .accountUsage:
            let profileID = try id()
            let lease = try FileLease(paths.activityLock(profileID), shared: true)
            defer { withExtendedLifetime(lease) {} }
            let (profile, server) = try await profiles.ready(profileID, fresh: true)
            guard profile.kind == .chatGPT else { throw Failure.unsupported }
            let result = try await server.request("account/usage/read")
            return Self.numericUsage(result)
        case .project: return try JSON.encode(await sessions.putProject(values.decoded(Project.self)))
        case .worktree: return try JSON.encode(await sessions.worktree(id(), destination: string("path")))
        case .threads: return try JSON.encode(await sessions.threads(project: id(), profile: optionalID("profile")))
        case .models: return try JSON.encode(await sessions.models(id()))
        case .chatStart:
            return try JSON.encode(await sessions.start(project: id("project"), profile: optionalID("profile"),
                                                       resume: optionalID("job"), text: string("text"), model: values["model"].string))
        case .chatContinue: return try JSON.encode(await sessions.continueTask(id(), on: id("profile")))
        case .chatState: return try JSON.encode(await sessions.chat(id()))
        case .chatInspect: return try JSON.encode(await sessions.inspect(id()))
        case .chatReview: return try JSON.encode(await sessions.acknowledge(id()))
        case .chatInterrupt: try await sessions.interrupt(id()); return .bool(true)
        case .approve: try await sessions.answer(id(), accept: values["accept"].bool == true); return .bool(true)
        case .rulesTest:
            if values["demo"].bool == true { return try JSON.encode(Demo.decision()) }
            let view = try store.view()
            let projectID = try id("project")
            let origin = try store.profile(id())
            let selectedTarget = try target()
            guard let project = view.projects.first(where: { $0.id == projectID }),
                  let rule = view.settings.rules.first(where: { $0.projectID == projectID && $0.target == selectedTarget }) else {
                throw Failure.notFound
            }
            return try JSON.encode(await sessions.ruleDecision(rule, origin: origin, project: project, profiles: view.profiles))
        case .gatewayStart:
            guard mode != .foregroundCLI else { throw Failure.unsupported }
            let port = try values["port"].int ?? store.settings().port
            guard (1024...65535).contains(port) else { throw Failure.invalidInput }
            await reloadGateway()
            return try JSON.encode(await gateway.start(networkSettings(port: port)))
        case .gatewayStop: try await gateway.stop(); return .bool(true)
        case .gatewayStatus: return try JSON.encode(await gateway.status())
        case .gatewayFreePort: return .integer(Int64(try await gateway.freePort()))
        case .gatewayProbe:
            let profile = try store.profile(id())
            let upstream = try await upstream(profile)
            return try JSON.encode(await gateway.probe(upstream, network: networkSettings(port: store.settings().port)))
        case .clientAdd:
            let client = try values.decoded(GatewayClient.self)
            let profile = try store.profile(client.profileID)
            let upstream = try await upstream(profile)
            guard !client.label.isEmpty, client.label.utf8.count <= 100,
                  client.label.rangeOfCharacter(from: .controlCharacters) == nil,
                  !(try store.view().clients.contains { $0.id == client.id }) else {
                throw Failure.invalidInput
            }
            let key = try Self.generateKey()
            _ = try GatewayRoute(client: client, upstream: upstream, key: key)
            try secrets.set(key, for: "client:" + client.id.uuidString)
            do { try store.client(client) }
            catch { try? secrets.delete("client:" + client.id.uuidString); throw error }
            await reloadGateway()
            return .string(key)
        case .clientUpdate:
            let client = try values.decoded(GatewayClient.self)
            guard !client.label.isEmpty, client.label.utf8.count <= 100,
                  client.label.rangeOfCharacter(from: .controlCharacters) == nil,
                  try store.view().clients.contains(where: { $0.id == client.id && $0.profileID == client.profileID }) else {
                throw Failure.notFound
            }
            let upstream = try await upstream(store.profile(client.profileID))
            guard let key = try secrets.read("client:" + client.id.uuidString) else { throw Failure.keychain }
            _ = try GatewayRoute(client: client, upstream: upstream, key: key)
            try store.client(client)
            await reloadGateway()
            return .bool(true)
        case .clientRotate:
            let uuid = try id()
            guard (try store.view().clients).contains(where: { $0.id == uuid }) else { throw Failure.notFound }
            let key = try Self.generateKey()
            try secrets.set(key, for: "client:" + uuid.uuidString)
            await reloadGateway()
            return .string(key)
        case .clientRemove:
            let uuid = try id()
            try store.deleteClient(uuid)
            await reloadGateway()
            try secrets.delete("client:" + uuid.uuidString)
            return .bool(true)
        case .backup: return try JSON.encode(store.backup())
        case .restore:
            let backup = try values["archive"].decoded(Backup.self)
            let strategy = BackupConflict(rawValue: values["conflict"].string ?? "") ?? .fail
            if values["dryRun"].bool != true {
                let active = await sessions.activeIDs().union(profiles.activeIDs())
                guard active.isEmpty else { throw Failure.busy }
            }
            let report = try store.restore(backup, conflict: strategy, dryRun: values["dryRun"].bool == true)
            await reloadGateway()
            return try JSON.encode(report)
        case .logs:
            let view = try store.view()
            if values["format"].string == "csv" { return .string(UsageCSV.render(view.samples)) }
            return try JSON.encode(LogReport(usage: view.samples, switches: view.events))
        case .traceStart:
            trace = LocalTrace()
            return try JSON.encode(traceStatus())
        case .traceStop:
            trace = nil
            return .bool(true)
        case .traceStatus:
            return try JSON.encode(traceStatus())
        case .traceExport:
            guard values["confirmed"].bool == true, activeTrace(), let trace else { throw Failure.invalidInput }
            return try JSON.encode(trace.entries)
        case .clearLogs:
            try store.prune(days: store.settings().retentionDays, clearLogs: true)
            return .bool(true)
        }
    }

    private func refresh(_ profiles: [Profile]) async -> [String: String] {
        await withTaskGroup(of: (String, String).self) { group in
            var remaining = profiles.makeIterator()
            let work: @Sendable (Profile) async -> (String, String) = { profile in
                do { return (profile.id.uuidString, try await self.quotas.refresh(profile.id).state().rawValue) }
                catch { return (profile.id.uuidString, (error as? Failure ?? .unavailable).rawValue) }
            }
            for _ in 0..<3 {
                if let next = remaining.next() { group.addTask { await work(next) } }
            }
            var output: [String: String] = [:]
            for await (key, value) in group {
                output[key] = value
                if let next = remaining.next() { group.addTask { await work(next) } }
            }
            return output
        }
    }

    private func changeSettings(_ proposed: Settings) async throws {
        let previous = try store.settings()
        if previous.executable != proposed.executable || previous.experimentalWorkspaces != proposed.experimentalWorkspaces {
            configuring = true
            defer { configuring = false }
            let active = await sessions.activeIDs()
            let signingIn = await profiles.activeIDs()
            let reading = await quotas.activeIDs()
            guard active.isEmpty, signingIn.isEmpty, reading.isEmpty else { throw Failure.busy }
            let all = try store.profiles()
            let leases = try all.map { try FileLease(paths.activityLock($0.id)) }
            defer { withExtendedLifetime(leases) {} }
            if proposed.executable != nil || proposed.experimentalWorkspaces {
                let binary = try await runtimes.binary(settings: proposed)
                _ = try await runtimes.capabilities(for: binary, experimental: proposed.experimentalWorkspaces)
            }
            for profile in all { await runtimes.discard(profile.id) }
            try store.save(proposed)
        } else { try store.save(proposed) }
    }

    private func validateAPI(_ api: APIProfile, kind: ProfileKind) throws -> Upstream {
        try Upstream(profileID: UUID(), profile: api, key: "validate-metadata-only", kind: kind)
    }

    private func upstream(_ profile: Profile) async throws -> Upstream {
        guard profile.kind != .chatGPT, profile.eligibleForWork, let api = profile.api else { throw Failure.authentication }
        let key = try await profiles.apiKey(profile.id)
        return try Upstream(profileID: profile.id, profile: api, key: key, kind: profile.kind)
    }

    private func reloadGateway() async {
        guard let view = try? store.view() else { return }
        gatewayRevision += 1
        let revision = gatewayRevision
        let profiles = Dictionary(uniqueKeysWithValues: view.profiles.map { ($0.id, $0) })
        let routes: [GatewayRoute] = view.clients.compactMap { client in
            guard let profile = profiles[client.profileID], let api = profile.api, profile.eligibleForWork,
                  let key = try? secrets.read("client:" + client.id.uuidString),
                  let upstreamKey = try? secrets.read("api:" + profile.id.uuidString),
                  let upstream = try? Upstream(profileID: profile.id, profile: api, key: upstreamKey, kind: profile.kind)
            else { return nil }
            return try? GatewayRoute(client: client, upstream: upstream, key: key)
        }
        await gateway.configure(routes, revision: revision)
    }

    private func networkSettings(port: Int) -> GatewayNetwork {
        if let configured = try? store.settings(), let host = configured.proxyHost {
            return GatewayNetwork(port: port, corporateProxyHost: host, corporateProxyPort: configured.proxyPort, caFile: configured.proxyCA)
        }
        // Explicit web-proxy settings from macOS. PAC, SOCKS and credential prompts are handled outside this bridge.
        let values = CFNetworkCopySystemProxySettings()?.takeRetainedValue() as? [String: Any]
        let active = values?[kCFNetworkProxiesHTTPSEnable as String] as? Int == 1
        return GatewayNetwork(port: port, corporateProxyHost: active ? values?[kCFNetworkProxiesHTTPSProxy as String] as? String : nil,
                              corporateProxyPort: active ? values?[kCFNetworkProxiesHTTPSPort as String] as? Int : nil,
                              caFile: (try? store.settings())?.proxyCA)
    }

    private static func generateKey() throws -> String {
        var bytes = Data(count: 32)
        let status = bytes.withUnsafeMutableBytes { region -> Int32 in
            guard let address = region.baseAddress else { return errSecAllocate }
            return SecRandomCopyBytes(kSecRandomDefault, region.count, address)
        }
        guard status == errSecSuccess else { throw Failure.keychain }
        return "sb_" + bytes.base64EncodedString().replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
    }

    private static func numericUsage(_ node: JSON, depth: Int = 0) -> JSON {
        guard depth < 8 else { return .null }
        if let fields = node.object {
            return .object(fields.filter { $0.key.utf8.count <= 64 &&
                $0.key.wholeMatch(of: /[A-Za-z0-9_]+/) != nil }.mapValues { numericUsage($0, depth: depth + 1) })
        }
        if let values = node.array { return .array(Array(values.prefix(300)).map { numericUsage($0, depth: depth + 1) }) }
        if node.int != nil || node.double != nil || node.bool != nil { return node }
        return .null
    }

    private func doctor(profileID: UUID?) async -> [Diagnostic] {
        var results: [Diagnostic] = []
        do { try store.check(); results.append(Diagnostic("database", .passed, "SQLite quick_check and foreign keys")) }
        catch { results.append(Diagnostic("database", .failed, Failure.integrity.rawValue)) }
        do { try secrets.check(); results.append(Diagnostic("keychain", .passed, "Temporary entry written, read, and removed")) }
        catch { results.append(Diagnostic("keychain", .failed, Failure.keychain.rawValue)) }
        results.append(Diagnostic("ipc", .passed, "Owner lease and version 1 current-user socket"))
        results.append(Diagnostic("background", mode == .loginAgent || mode == .backgroundCLI ? .passed : .skipped, mode.rawValue))
        do {
            let settings = try store.settings()
            let binary = try await runtimes.binary(settings: settings)
            results.append(Diagnostic("runtime", .passed, binary.version + " · " + binary.architectures.joined(separator: ", ") + " · " + binary.path))
            let contract = try await runtimes.capabilities(for: binary, experimental: settings.experimentalWorkspaces)
            let enabled = contract.methods.filter { $0.hasPrefix("account") }
            results.append(Diagnostic("schema", .passed, enabled.joined(separator: ", ")))
            let directory = paths.root.appendingPathComponent("Doctor-" + UUID().uuidString, isDirectory: true)
            let temporary = try WorkspacePaths(root: directory)
            defer { try? FileManager.default.removeItem(at: directory) }
            let a = try RuntimeSpec(binary: binary, paths: temporary, profileID: UUID())
            let b = try RuntimeSpec(binary: binary, paths: temporary, profileID: UUID())
            let first = AppServer(spec: a, contract: contract)
            let second = AppServer(spec: b, contract: contract)
            do {
                try await first.start()
                try await second.start()
                let account = try await first.request("account/read", ["refreshToken": .bool(false)])
                let other = try await second.request("account/read", ["refreshToken": .bool(false)])
                guard account["account"] == .null, other["account"] == .null, a.home != b.home,
                      a.state != b.state, a.logs != b.logs else { throw Failure.integrity }
                results.append(Diagnostic("isolation", .passed, "Two empty homes, effective config, stdio and keyring mode verified"))
            } catch {
                results.append(Diagnostic("isolation", .failed, (error as? Failure ?? .integrity).rawValue))
            }
            await first.stop()
            await second.stop()
        } catch { results.append(Diagnostic("runtime", .failed, (error as? Failure ?? .incompatible).rawValue)) }
        if let profileID {
            do {
                let configured = try store.profile(profileID)
                let source = try await upstream(configured)
                _ = try await gateway.probe(source, network: networkSettings(port: store.settings().port))
                results.append(Diagnostic("api", .passed, "Authorized model catalog at the configured origin"))
            } catch { results.append(Diagnostic("api", .failed, (error as? Failure ?? .transport).rawValue)) }
        } else { results.append(Diagnostic("api", .skipped, "Supply a connected API profile to test its configured origin")) }
        return results
    }
}

package struct LogReport: Codable, Sendable {
    package let usage: [UsageSample]
    package let switches: [SwitchEvent]
}
