import Domain
import Foundation
import Storage
import Testing

private func workspace() throws -> WorkspacePaths {
    try WorkspacePaths(root: FileManager.default.temporaryDirectory.appendingPathComponent("switchboard-test-" + UUID().uuidString))
}

@Test func shellIntegrationForwardsArgumentsAndPreservesStartupContent() throws {
    let paths = try workspace()
    defer { try? FileManager.default.removeItem(at: paths.root) }
    let startup = paths.root.appendingPathComponent("zsh' startup")
    let helper = paths.root.appendingPathComponent("fixture helper")
    let original = Data("export SWITCHBOARD_FIXTURE=1\nalias codex='print wrong'\n".utf8)
    try SecureFiles.writeAtomically(original, to: startup, permissions: 0o640)
    try SecureFiles.writeAtomically(Data("#!/bin/sh\nprintf '%s\\n' \"$SWITCHBOARD_HOME\" \"$@\"\n".utf8),
                                    to: helper, permissions: 0o700)

    let integration = ShellIntegration(paths: paths, startup: startup)
    try integration.install(helper: helper)
    let first = try Data(contentsOf: startup)
    try integration.install(helper: helper)
    #expect(try integration.isInstalled())
    #expect(try Data(contentsOf: startup) == first)
    let permissions = try FileManager.default.attributesOfItem(atPath: startup.path)[.posixPermissions] as? NSNumber
    #expect(permissions?.intValue == 0o640)

    let shell = Process()
    shell.executableURL = URL(fileURLWithPath: "/bin/zsh")
    shell.arguments = ["-f", "-c", "source \"$1\"; codex exec 'a b' --json", "fixture", startup.path]
    let output = Pipe()
    shell.standardOutput = output
    try shell.run()
    let forwarded = String(decoding: output.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
    shell.waitUntilExit()
    #expect(shell.terminationStatus == 0)
    #expect(forwarded == paths.root.path + "\nrun\n--\nexec\na b\n--json\n")

    try integration.remove()
    #expect(try !integration.isInstalled())
    #expect(try Data(contentsOf: startup) == original)
}

@Test func snapshotPersistenceUsesTheCurrentWorkspaceNamespace() throws {
    let paths = try workspace()
    defer { try? FileManager.default.removeItem(at: paths.root) }
    let store = try Store(paths: paths)
    var profile = Profile(name: "Studio", kind: .chatGPT)
    profile.authorization = .connected
    profile.identity = Identity(userID: "user", accountID: "first")
    try store.save(profile)
    let older = QuotaSnapshot(profileID: profile.id, scope: "account:first", source: .read, pools: [],
                              confirmed: true, ordinaryUsageAllowed: false)
    try store.snapshot(older)
    let notification = QuotaSnapshot(profileID: profile.id, scope: "account:first",
                                     capturedAt: .now.addingTimeInterval(1), source: .notification, pools: [], confirmed: false)
    try store.snapshot(notification)
    #expect(try store.lastSnapshot(for: profile)?.id == notification.id)
    #expect(try store.confirmedSnapshot(for: profile)?.id == older.id)
    profile.identity?.accountID = "second"
    try store.save(profile)
    #expect(try store.lastSnapshot(for: profile) == nil)
    #expect(try store.view().snapshots.isEmpty)
    try store.check()
}

@Test func backupDryRunRollbackAndRestoreContainOnlyPortableData() throws {
    let paths = try workspace()
    defer { try? FileManager.default.removeItem(at: paths.root) }
    let store = try Store(paths: paths)
    var original = Profile(name: "Before", kind: .chatGPT)
    original.authorization = .connected
    original.identity = Identity(email: "synthetic-secret@example.test", accountID: "secret-scope-123")
    try store.save(original)
    let project = Project(name: "Work", path: paths.root.path, profileID: original.id)
    try store.save(project)
    _ = try store.switchSelection(.embedded, to: original.id, expected: 0)

    var settings = Settings()
    settings.executable = "/private/absolute/runtime"
    settings.proxyCA = "/private/absolute/ca"
    try store.save(settings)
    var archive = try store.backup()
    let exported = try Codec.encoder().encode(archive)
    let text = String(decoding: exported, as: UTF8.self)
    #expect(!text.contains("synthetic-secret"))
    #expect(!text.contains("secret-scope"))
    #expect(!text.contains("/private/absolute"))
    #expect(archive.profiles.first?.authorization == .needsLogin)

    archive.profiles[0].name = "After"
    let preview = try store.restore(archive, conflict: .replace, dryRun: true)
    #expect(!preview.applied)
    #expect(!preview.conflicts.isEmpty)
    #expect(try store.profile(original.id).name == "Before")
    let refused = try store.restore(archive, conflict: .fail, dryRun: false)
    #expect(!refused.applied)
    let applied = try store.restore(archive, conflict: .replace, dryRun: false)
    #expect(applied.applied)
    #expect(try store.profile(original.id).name == "After")
    #expect(try store.profile(original.id).identity == original.identity)
    #expect(try store.settings().executable == settings.executable)

    let freshPaths = try workspace()
    defer { try? FileManager.default.removeItem(at: freshPaths.root) }
    let fresh = try Store(paths: freshPaths)
    #expect(try fresh.restore(archive, conflict: .fail, dryRun: false).applied)
    #expect(try fresh.profile(original.id).authorization == .needsLogin)
    #expect(try fresh.profile(original.id).identity == nil)
    #expect(try fresh.selection(.embedded).profileID == original.id)
    #expect(try fresh.projects().first?.profileID == original.id)

    let duplicate = Profile(name: "New entry", kind: .chatGPT)
    archive.profiles += [duplicate, duplicate]
    let invalid = try fresh.restore(archive, conflict: .replace, dryRun: false)
    #expect(!invalid.applied)
    #expect(invalid.errors.contains("duplicateIDsOrPaths"))
    #expect(try fresh.profiles().count == 1)
    try fresh.check()
}

@Test func jobAffinitySurvivesReopeningAndCrashRecovery() throws {
    let paths = try workspace()
    defer { try? FileManager.default.removeItem(at: paths.root) }
    let store = try Store(paths: paths)
    let a = Profile(name: "Account A", kind: .chatGPT)
    let b = Profile(name: "Account B", kind: .chatGPT)
    try store.saveProfiles([a, b])
    let project = Project(name: "Work", path: paths.root.path)
    try store.save(project)
    var active = Job(profileID: a.id, workspace: "workspace-a", projectID: project.id)
    try store.admit(active, shared: false)
    let pending = Job(profileID: b.id, workspace: "workspace-b", projectID: project.id)
    #expect(throws: Failure.busy) { try store.admit(pending, shared: false) }
    try store.admit(pending, shared: true)
    active = try active.transitioning(to: .starting).transitioning(to: .running)
    active.threadID = "thread-a"
    active.turnID = "turn-a"
    try store.save(active)
    var corrupted = active
    corrupted.threadID = "different-thread"
    #expect(throws: Failure.conflict) { try store.save(corrupted) }

    let reopened = try Store(paths: paths)
    try reopened.recoverInterruptedJobs()
    let recovered = try reopened.job(active.id)
    #expect(recovered.profileID == a.id)
    #expect(recovered.workspace == "workspace-a")
    #expect(recovered.threadID == "thread-a")
    #expect(recovered.turnID == "turn-a")
    #expect(recovered.phase == .needsReview)
    #expect(try reopened.job(pending.id).phase == .interrupted)
    #expect(throws: Failure.conflict) { try recovered.transitioning(to: .running) }
    try reopened.check()
}

@Test func concurrentProfileSelectionCommitsOneGenerationAndOneEvent() async throws {
    let paths = try workspace()
    defer { try? FileManager.default.removeItem(at: paths.root) }
    let store = try Store(paths: paths)
    let a = Profile(name: "A", kind: .chatGPT)
    let b = Profile(name: "B", kind: .chatGPT)
    try store.saveProfiles([a, b])
    let wins = await withTaskGroup(of: Bool.self, returning: Int.self) { group in
        for profile in [a, b] {
            group.addTask {
                do {
                    _ = try store.switchSelection(.cli, to: profile.id, expected: 0)
                    return true
                } catch { return false }
            }
        }
        var successes = 0
        for await success in group where success { successes += 1 }
        return successes
    }
    #expect(wins == 1)
    let selection = try store.selection(.cli)
    #expect(selection.generation == 1)
    #expect(try store.view().events.count == 1)
    #expect(try store.view().events.first?.profileID == selection.profileID)
    #expect(try store.selection(.embedded).profileID == nil)
}

@Test func failedAtomicReplacementRemovesStagingFile() throws {
    let paths = try workspace()
    defer { try? FileManager.default.removeItem(at: paths.root) }
    let existing = paths.root.appendingPathComponent("occupied")
    try FileManager.default.createDirectory(at: existing, withIntermediateDirectories: false)
    let contents = Data("private snapshot".utf8)
    #expect(throws: Failure.integrity) { try SecureFiles.writeAtomically(contents, to: existing) }
    #expect(try FileManager.default.contentsOfDirectory(atPath: paths.root.path) == ["occupied"])
    let valid = paths.root.appendingPathComponent("backup.json")
    try SecureFiles.writeAtomically(contents, to: valid)
    #expect(try SecureFiles.read(valid) == contents)
    let mode = try #require(FileManager.default.attributesOfItem(atPath: valid.path)[.posixPermissions] as? NSNumber)
    #expect(mode.intValue == 0o600)
}

@Test func integrationDiffAppliesAtomicallyAndUndoPreservesOtherSettings() throws {
    let path = FileManager.default.temporaryDirectory.appendingPathComponent("config-patch-" + UUID().uuidString)
    let folder = try SecureFiles.directory(path)
    defer { try? FileManager.default.removeItem(at: folder) }
    let file = folder.appendingPathComponent("opencode.json")
    let original = Data("{\n  \"provider\": {\"preserved\":{\"note\":\"local-test-value\"}},\n  \"layout\":\"small\"\n}\n".utf8)
    try SecureFiles.writeAtomically(original, to: file)
    let patch = try ConfigurationPatch(integration: .openCode, path: file, port: 8427, model: "fixture-model")
    #expect(patch.preview.contains("{env:SWITCHBOARD_API_KEY}"))
    #expect(!patch.preview.contains("local-test-value"))
    let externallyChanged = Data(String(decoding: original, as: UTF8.self).replacingOccurrences(of: "small", with: "large").utf8)
    try SecureFiles.writeAtomically(externallyChanged, to: file)
    #expect(throws: Failure.conflict) { try patch.apply() }
    try SecureFiles.writeAtomically(original, to: file)
    try patch.apply()
    let applied = try SecureFiles.read(file)
    let updated = Data(String(decoding: applied, as: UTF8.self).replacingOccurrences(of: "small", with: "large").utf8)
    try SecureFiles.writeAtomically(updated, to: file)
    try patch.receipt.revert()
    #expect(try SecureFiles.read(file) == externallyChanged)
}

@Test func gatewayDailyBudgetSurvivesLogClearingAndDuplicateCompletion() throws {
    let path = FileManager.default.temporaryDirectory.appendingPathComponent("budget-" + UUID().uuidString)
    let paths = try WorkspacePaths(root: path)
    defer { try? FileManager.default.removeItem(at: paths.root) }
    let store = try Store(paths: paths)
    let profile = Profile(name: "Billing fixture", kind: .openAI)
    try store.save(profile)
    let client = GatewayClient(label: "Fixture", profileID: profile.id, models: ["example"])
    try store.client(client)
    var sample = UsageSample(source: .gateway, profileID: profile.id, clientID: client.id, model: "example")
    sample.firstOutputMs = 5
    try store.record(sample)
    let start = Calendar.current.startOfDay(for: sample.date)
    #expect(try store.dailyTokens(client: client.id, since: start) == 0)
    sample.status = 200
    sample.input = 11
    sample.output = 7
    try store.record(sample)
    try store.record(sample)
    #expect(try store.dailyTokens(client: client.id, since: start) == 18)
    try store.prune(days: 30, clearLogs: true)
    #expect(try store.view().samples.isEmpty)
    #expect(try store.dailyTokens(client: client.id, since: start) == 18)
}
