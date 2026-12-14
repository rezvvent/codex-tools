import AppKit
import ArgumentParser
import CodexRuntime
import Darwin
import Domain
import Foundation
import Storage
import SwitchboardCore

@main
struct CLI: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "codex-switchboard",
        abstract: "Manage isolated Codex profiles, quota and local API access.",
        version: "0.2.2",
        subcommands: [ProfilesCommand.self, Login.self, Logout.self, Use.self, Run.self, Quota.self, Status.self,
                      RulesCommand.self, GatewayCommand.self, LogsCommand.self, BackupCommand.self, Doctor.self, ServiceCommand.self]
    )
}

struct OutputOptions: ParsableArguments {
    @Flag(help: "Write machine-readable output.") var json = false
    @Option(help: "Maximum wall-clock time in seconds for the request.") var timeout: Double?

    func limit(_ fallback: Double = 30) throws -> Double {
        let value = timeout ?? fallback
        guard value.isFinite, (1...600).contains(value) else { throw Failure.invalidInput }
        return value
    }

    func write(_ value: JSON, plain: String? = nil) throws {
        if json || plain == nil {
            let bytes = try Codec.encoder(pretty: !json).encode(value)
            FileHandle.standardOutput.write(bytes + Data([10]))
        } else if let plain { print(plain) }
    }
}

func diagnostic(_ message: String) {
    FileHandle.standardError.write(Data((message + "\n").utf8))
}

func execute(_ action: () async throws -> Void) async throws {
    do { try await action() }
    catch let exit as ExitCode { throw exit }
    catch {
        let failure = error as? Failure ?? (error is IPCUnavailable ? .unavailable :
            error is CancellationError ? .cancelled : .integrity)
        diagnostic("codex-switchboard: " + (failure.errorDescription ?? failure.rawValue) + " [\(failure.rawValue)]")
        throw ExitCode(failure.exitCode)
    }
}

func within<T: Sendable>(_ seconds: Double, _ action: @escaping @Sendable () async throws -> T) async throws -> T {
    try await withThrowingTaskGroup(of: T.self) { group in
        group.addTask { try await action() }
        group.addTask {
            try await Task.sleep(for: .seconds(seconds))
            throw Failure.timeout
        }
        defer { group.cancelAll() }
        guard let answer = try await group.next() else { throw Failure.cancelled }
        return answer
    }
}

func withConnection<T: Sendable>(_ action: (Connection) async throws -> T) async throws -> T {
    let paths = try WorkspacePaths()
    let connection = try await Connection.attach(paths: paths, mode: .foregroundCLI)
    do {
        let value = try await action(connection)
        await connection.stopLocal()
        return value
    } catch {
        await connection.stopLocal()
        throw error
    }
}

extension Connection {
    func cli(_ op: SwitchboardCore.Operation, _ fields: [String: JSON] = [:], options: OutputOptions, fallback: Double = 30) async throws -> JSON {
        let timeout = try options.limit(fallback)
        if ownsProcess {
            return try await within(timeout) { try await send(op, .object(fields), timeout: timeout) }
        }
        return try await send(op, .object(fields), timeout: timeout)
    }

    func profileID(_ input: String, options: OutputOptions) async throws -> UUID {
        if let uuid = UUID(uuidString: input) { return uuid }
        let view = try await cli(.overview, options: options).decoded(WorkspaceView.self)
        let matches = view.profiles.filter { $0.name.caseInsensitiveCompare(input) == .orderedSame }
        guard matches.count == 1, let profile = matches.first else { throw matches.isEmpty ? Failure.notFound : Failure.conflict }
        return profile.id
    }
}

private func idField(_ id: UUID) -> JSON { .string(id.uuidString) }

struct ProfilesCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(commandName: "profiles", abstract: "Inspect and manage profiles.",
        subcommands: [List.self, Add.self, Show.self, Remove.self, Connect.self])

    struct List: AsyncParsableCommand {
        @OptionGroup var output: OutputOptions
        func run() async throws {
            try await execute {
                try await withConnection { client in
                    let view = try await client.cli(.overview, options: output).decoded(WorkspaceView.self)
                    let text = view.profiles.map { profile in
                        let markers = Target.allCases.filter { view.targets[$0.rawValue]?.profileID == profile.id }.map(\.rawValue)
                        return [profile.id.uuidString, profile.name, profile.kind.rawValue, profile.authorization.rawValue,
                                profile.workspace ?? "—", markers.joined(separator: ",")].joined(separator: "\t")
                    }.joined(separator: "\n")
                    try output.write(JSON.encode(view.profiles), plain: text.isEmpty ? "No profiles. Use profiles add." : text)
                }
            }
        }
    }

    struct Add: AsyncParsableCommand {
        @Argument var name: String
        @Option(help: "chatGPT, openAI, or organization.") var kind = "chatGPT"
        @Option(help: "Expected email for a ChatGPT account.") var email: String?
        @Option(help: "OpenAI API project or organization project label.") var project: String?
        @Option(help: "Approved HTTPS origin with API version path.") var endpoint: String?
        @Option(help: "openAI, anthropic, or gemini.") var adapter = "openAI"
        @Option(name: .long, parsing: .singleValue) var model: [String] = []
        @OptionGroup var output: OutputOptions

        func run() async throws {
            try await execute {
                try await withConnection { client in
                    guard let provider = ProfileKind(rawValue: kind), let apiAdapter = Adapter(rawValue: adapter) else { throw Failure.invalidInput }
                    var fields: [String: JSON] = ["name": .string(name), "kind": .string(kind)]
                    if let email { fields["email"] = .string(email) }
                    if provider != .chatGPT {
                        let address = provider == .openAI ? "https://api.openai.com/v1" : endpoint
                        guard let address, let url = URL(string: address) else { throw Failure.invalidInput }
                        fields["api"] = try JSON.encode(APIProfile(endpoint: url, project: project, adapter: apiAdapter, models: model))
                    }
                    let data = try await client.cli(.profileAdd, fields, options: output)
                    try output.write(data, plain: data["id"].string ?? name)
                }
            }
        }
    }

    struct Show: AsyncParsableCommand {
        @Argument var profile: String
        @OptionGroup var output: OutputOptions
        func run() async throws {
            try await execute {
                try await withConnection { client in
                    let id = try await client.profileID(profile, options: output)
                    let view = try await client.cli(.overview, options: output).decoded(WorkspaceView.self)
                    guard let value = view.profiles.first(where: { $0.id == id }) else { throw Failure.notFound }
                    try output.write(JSON.encode(value))
                }
            }
        }
    }

    struct Remove: AsyncParsableCommand {
        @Argument var profile: String
        @Flag(help: "Sign out through Codex before removing metadata.") var logout = false
        @Flag(help: "Confirm removal of profile metadata and associated Switchboard history.") var yes = false
        @OptionGroup var output: OutputOptions
        func run() async throws {
            try await execute {
                try await withConnection { client in
                    let id = try await client.profileID(profile, options: output)
                    let view = try await client.cli(.overview, options: output).decoded(WorkspaceView.self)
                    let jobs = view.jobs.filter { $0.profileID == id }
                    if !yes {
                        diagnostic("Profile history has \(jobs.count) jobs. Review the selection and pass --yes to remove it.")
                        throw Failure.invalidInput
                    }
                    let value = try await client.cli(.profileRemove, ["id": idField(id), "logout": .bool(logout)], options: output)
                    try output.write(value, plain: "Profile removed.")
                }
            }
        }
    }

    struct Connect: AsyncParsableCommand {
        @Argument var profile: String
        @OptionGroup var output: OutputOptions
        func run() async throws {
            try await execute {
                let key = try readSecret()
                try await withConnection { client in
                    let id = try await client.profileID(profile, options: output)
                    let value = try await client.cli(.apiConnect, ["id": idField(id), "key": .string(key)], options: output, fallback: 60)
                    try output.write(value, plain: "API project connected.")
                }
            }
        }

        private func readSecret() throws -> String {
            if isatty(STDIN_FILENO) == 1 {
                var old = termios()
                guard tcgetattr(STDIN_FILENO, &old) == 0 else { throw Failure.transport }
                var hidden = old
                hidden.c_lflag &= ~tcflag_t(ECHO)
                guard tcsetattr(STDIN_FILENO, TCSAFLUSH, &hidden) == 0 else { throw Failure.transport }
                defer {
                    _ = tcsetattr(STDIN_FILENO, TCSAFLUSH, &old)
                    diagnostic("")
                }
                diagnostic("Enter project API key.")
                guard let value = readLine(), !value.isEmpty else { throw Failure.invalidInput }
                return value
            }
            guard let value = readLine(), !value.isEmpty else { throw Failure.invalidInput }
            return value
        }
    }
}

struct Login: AsyncParsableCommand {
    @Argument var profile: String
    @Flag(help: "Use the official device-code flow.") var device = false
    @Option(help: "Confirm the login if Codex identifies this email.") var confirmEmail: String?
    @OptionGroup var output: OutputOptions

    func run() async throws {
        try await execute {
            let total = try output.limit(240)
            try await withConnection { client in
                let id = try await client.profileID(profile, options: output)
                let parameters = ["id": idField(id)]
                let result = try await client.cli(.login, ["id": idField(id), "device": .bool(device)], options: output).decoded(LoginStateProxy.self)
                if let url = result.url {
                    _ = await MainActor.run { NSWorkspace.shared.open(url) }
                }
                if let code = result.code {
                    guard isatty(STDERR_FILENO) == 1 else {
                        _ = try? await client.cli(.loginCancel, parameters, options: output)
                        throw Failure.invalidInput
                    }
                    diagnostic("Official device code: " + code)
                }
                let end = ContinuousClock.now.advanced(by: .seconds(total))
                do {
                    while ContinuousClock.now < end {
                        let status = try await client.cli(.loginStatus, parameters, options: output)
                        if let phase = status["phase"].string {
                            switch phase {
                            case "confirmIdentity":
                                let email = status["identity"]["email"].string
                                let workspace = status["identity"]["workspace"].string
                                if let confirmEmail {
                                    guard let email, email.caseInsensitiveCompare(confirmEmail) == .orderedSame else { throw Failure.authentication }
                                } else {
                                    guard isatty(STDIN_FILENO) == 1 else { throw Failure.authentication }
                                    diagnostic("Codex identified " + (email ?? "a ChatGPT account") + " · " + (workspace ?? "workspace unavailable") + ". Confirm? [y/N]")
                                    guard readLine()?.lowercased() == "y" else { throw Failure.cancelled }
                                }
                                let value = try await client.cli(.loginConfirm, parameters, options: output, fallback: 60)
                                try output.write(value, plain: "Profile connected.")
                                return
                            case "mismatch":
                                diagnostic("Codex identified " + (status["identity"]["email"].string ?? "a different account") +
                                           ". Retry login or create a separate profile.")
                                throw Failure.authentication
                            case "failed":
                                throw Failure(rawValue: status["problem"].string ?? "") ?? .authentication
                            default: break
                            }
                        }
                        try await Task.sleep(for: .milliseconds(500))
                    }
                    throw Failure.timeout
                } catch {
                    _ = try? await client.cli(.loginCancel, parameters, options: output)
                    throw error
                }
            }
        }
    }

    struct LoginStateProxy: Decodable { let url: URL?; let code: String? }
}

struct Logout: AsyncParsableCommand {
    @Argument var profile: String
    @OptionGroup var output: OutputOptions
    func run() async throws {
        try await execute {
            try await withConnection { client in
                let id = try await client.profileID(profile, options: output)
                try await output.write(client.cli(.logout, ["id": idField(id)], options: output), plain: "Signed out.")
            }
        }
    }
}

struct Use: AsyncParsableCommand {
    @Argument var profile: String?
    @Option(help: "cli, embedded, or api.") var target = "cli"
    @Option(help: "Restrict the choice to this project UUID.") var project: String?
    @Flag(help: "Restore the immediately previous profile.") var previous = false
    @OptionGroup var output: OutputOptions
    func run() async throws {
        try await execute {
            try await withConnection { client in
                var fields: [String: JSON] = ["target": .string(target)]
                if let project { fields["project"] = .string(project) }
                if let profile { fields["id"] = idField(try await client.profileID(profile, options: output)) }
                else if !previous { throw Failure.invalidInput }
                try await output.write(client.cli(previous ? .previous : .select, fields, options: output), plain: "Default profile updated.")
            }
        }
    }
}

struct Run: AsyncParsableCommand {
    @Option(help: "Profile name or UUID. The CLI default is used when omitted.") var profile: String?
    @Option(help: "Project UUID. Sets the Codex working directory.") var project: String?
    @Option(help: "Preparation timeout in seconds.") var timeout: Double?
    @Argument(parsing: .captureForPassthrough) var arguments: [String] = []

    func run() async throws {
        if arguments.count == 1, let first = arguments.first, ["--help", "-h"].contains(first),
           !CommandLine.arguments.contains("--") {
            print(CLI.helpMessage(for: Run.self))
            return
        }
        try await execute {
            var options = OutputOptions()
            options.timeout = timeout
            let paths = try WorkspacePaths()
            let cwd = URL(fileURLWithPath: FileManager.default.currentDirectoryPath).resolvingSymlinksInPath().path
            let prepared: Prepared = try await withConnection { client in
                var request: [String: JSON] = ["cwd": .string(cwd)]
                if let profile = self.profile { request["id"] = idField(try await client.profileID(profile, options: options)) }
                if let project { request["project"] = .string(project) }
                let spec = try await client.cli(.prepareCLI, request, options: options).decoded(PreparedSpec.self)
                let working = project != nil ? spec.project?.path ?? cwd : cwd
                let account = try FileLease(paths.activityLock(spec.profile.id), shared: true)
                let directory = try paths.cliProjectLease(cwd: working, project: spec.project)
                _ = try await verify(spec, using: client, options: options)
                return Prepared(spec: spec, directory: working, account: account, workspace: directory)
            }
            let extra = arguments.first == "--" ? Array(arguments.dropFirst()) : arguments
            guard chdir(prepared.directory) == 0 else { throw Failure.notFound }
            let status: Int32
            if TerminalProcess.isInteractive, let project = prepared.spec.project, let backup = project.backupProfileID,
               prepared.spec.profile.id != backup, let flags = Self.continuationFlags(extra) {
                status = try await runWithBackup(prepared, extra: extra, flags: flags, project: project,
                                                 backup: backup, paths: paths, options: options)
            } else {
                status = try withExtendedLifetime((prepared.account, prepared.workspace)) {
                    try prepared.spec.launch(extra).status
                }
            }
            if status != 0 { throw ExitCode(status) }
        }
    }

    private func runWithBackup(_ original: Prepared, extra: [String], flags: [String], project: Project,
                               backup: UUID, paths: WorkspacePaths, options: OutputOptions) async throws -> Int32 {
        defer { withExtendedLifetime((original.account, original.workspace)) {} }
        let rollout = CLIRollout(home: original.spec.runtime.home, cwd: original.directory)
        let specifiedLocalServer = extra.prefix { $0 != "--" }.contains("--no-daemon")
        let initialFlags = specifiedLocalServer ? [] : original.spec.localServerFlags
        let first = try original.spec.launch(initialFlags + extra, quotaCheck: rollout.quotaReached)
        guard first.quotaReached else { return first.status }

        let destination: PreparedSpec
        let activity: FileLease
        let prompt: String
        do {
            let gitStatus = try? await Command.capture("/usr/bin/git", ["--no-optional-locks", "-c", "core.fsmonitor=false",
                                                                       "status", "--short", "--branch", "--", "."],
                                                       cwd: URL(fileURLWithPath: original.directory), timeout: 5)
            let context = try rollout.continuation(gitStatus: gitStatus)
            prompt = context.prompt
            let request = ["id": idField(backup), "project": idField(project.id),
                           "continuingFrom": idField(original.spec.profile.id), "cwd": JSON.string(original.directory),
                           "history": JSON.array(context.messages)]
            (destination, activity) = try await withConnection { client in
                let spec = try await client.cli(.prepareCLI, request, options: options).decoded(PreparedSpec.self)
                guard spec.profile.id == backup else { throw Failure.conflict }
                let lease = try FileLease(paths.activityLock(backup), shared: true)
                let view = try await verify(spec, using: client, options: options)
                guard let current = view.projects.first(where: { $0.id == project.id }),
                      current.path == project.path, current.backupProfileID == backup,
                      SecureFiles.canonicalPath(original.directory) == original.directory else { throw Failure.conflict }
                return (spec, lease)
            }
        } catch {
            let failure = error as? Failure ?? .unavailable
            diagnostic("Codex Switchboard • Automatic continuation stopped. " + (failure.errorDescription ?? failure.rawValue))
            guard TerminalProcess.isInteractive, let id = rollout.sessionID else { throw error }
            return try original.spec.launch(["resume"] + original.spec.localServerFlags + flags + [id.uuidString.lowercased()]).status
        }

        guard TerminalProcess.isInteractive else { throw Failure.cancelled }
        original.account.relinquish()
        diagnostic("Codex Switchboard • Usage limit reached. Continuing this task on " + destination.profile.name + ".")
        let next = if let thread = destination.continuationThreadID {
            ["resume"] + destination.localServerFlags + flags + [thread.uuidString.lowercased(), prompt]
        } else {
            destination.localServerFlags + flags + ["--", prompt]
        }
        return try withExtendedLifetime(activity) {
            try destination.launch(next).status
        }
    }

    private func verify(_ spec: PreparedSpec, using client: Connection, options: OutputOptions) async throws -> WorkspaceView {
        let view = try await client.cli(.overview, options: options).decoded(WorkspaceView.self)
        guard let current = view.profiles.first(where: { $0.id == spec.profile.id }),
              current.scope == spec.profile.scope, current.eligibleForWork,
              current.multiWorkspaceHome != true else { throw Failure.conflict }
        return view
    }

    private static func continuationFlags(_ arguments: [String]) -> [String]? {
        let standalone = ["--no-alt-screen", "--search", "--approve-for-me",
                          "--dangerously-bypass-approvals-and-sandbox", "--dangerously-bypass-hook-trust"]
        let valued = ["--model", "-m", "--sandbox", "-s", "--ask-for-approval", "-a", "--add-dir"]
        let commands = ["agents", "exec", "e", "review", "login", "logout", "mcp", "plugin", "app-server",
                        "remote-control", "app", "completion", "update", "doctor", "sandbox", "debug", "apply",
                        "a", "queue", "archive", "delete", "migrate-rollouts", "migrate-nfs-db", "unarchive",
                        "cloud", "exec-server", "features", "help"]
        var rest = arguments[...]
        let resuming = rest.first == "resume" || rest.first == "fork"
        if resuming { rest = rest.dropFirst() }
        if let first = rest.first, commands.contains(first) { return nil }
        var flags: [String] = []
        var positionals = 0
        while let argument = rest.popFirst() {
            if argument == "--" { positionals += rest.count; break }
            let option = argument.split(separator: "=", maxSplits: 1).first.map(String.init) ?? argument
            if argument == "--no-daemon" {
                continue
            } else if standalone.contains(argument) {
                flags.append(argument)
            } else if valued.contains(option) {
                flags.append(argument)
                if option == argument {
                    guard let value = rest.popFirst() else { return nil }
                    flags.append(value)
                }
            } else if resuming, ["--last", "--all", "--include-non-interactive"].contains(argument) {
                continue
            } else if argument.hasPrefix("-") {
                return nil
            } else {
                positionals += 1
            }
        }
        return positionals <= (resuming ? 2 : 1) ? flags : nil
    }

    struct PreparedSpec: Decodable, Sendable {
        let runtime: RuntimeSpec
        let profile: Profile
        let project: Project?
        let continuationThreadID: UUID?

        var localServerFlags: [String] {
            // Pinned Codex uses a daemon by default when available. Run the
            // embedded App Server so the terminal child owns the observed file.
            guard let version = runtime.binary.version.split(separator: " ").last else { return [] }
            let numbers = version.split(separator: ".").prefix(2).compactMap { Int($0) }
            guard numbers.count == 2, numbers[0] > 0 || numbers[1] >= 174 else { return [] }
            return ["--no-daemon"]
        }

        func launch(_ extra: [String], quotaCheck: ((pid_t) -> Bool)? = nil) throws -> TerminalProcess.Outcome {
            let argv = try runtime.checkedArguments(extra)
            let label = [profile.name, profile.workspace, profile.kind.rawValue].compactMap { $0 }.joined(separator: " · ")
            diagnostic("Codex Switchboard • " + label)
            var environment = runtime.environment
            environment["CODEX_SWITCHBOARD_PROFILE"] = profile.id.uuidString
            return try TerminalProcess.run(runtime.binary.path, arguments: argv, environment: environment, quotaCheck: quotaCheck)
        }
    }

    struct Prepared: Sendable {
        let spec: PreparedSpec
        let directory: String
        let account: FileLease
        let workspace: FileLease?
    }
}

struct Quota: AsyncParsableCommand {
    @Argument var profile: String?
    @Flag(help: "Read the most recent local snapshot.") var cached = false
    @OptionGroup var output: OutputOptions
    func run() async throws {
        try await execute {
            try await withConnection { client in
                if let profile {
                    let id = try await client.profileID(profile, options: output)
                    let result = try await client.cli(.quota, ["id": idField(id), "cached": .bool(cached)], options: output)
                    try output.write(result)
                } else {
                    if !cached { _ = try await client.cli(.refreshAll, options: output, fallback: 120) }
                    let view = try await client.cli(.overview, options: output).decoded(WorkspaceView.self)
                    try output.write(JSON.encode(view.snapshots))
                }
            }
        }
    }
}

struct Status: AsyncParsableCommand {
    @OptionGroup var output: OutputOptions
    func run() async throws {
        try await execute { try await withConnection { try await output.write($0.cli(.status, options: output)) } }
    }
}

struct RulesCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(commandName: "rules", subcommands: [Test.self])
    struct Test: AsyncParsableCommand {
        @Flag(help: "Use isolated built-in sample data.") var demo = false
        @Option var profile: String?
        @Option var project: String?
        @Option var target = "embedded"
        @OptionGroup var output: OutputOptions

        func run() async throws {
            try await execute {
                if demo { try output.write(JSON.encode(Demo.decision())); return }
                guard let profile, let project else { throw Failure.invalidInput }
                try await withConnection { client in
                    let id = try await client.profileID(profile, options: output)
                    try await output.write(client.cli(.rulesTest, ["id": idField(id), "project": .string(project),
                                                                   "target": .string(target)], options: output))
                }
            }
        }
    }
}

struct GatewayCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(commandName: "gateway", subcommands: [Start.self, Stop.self, Status.self])
    struct Start: AsyncParsableCommand {
        @Option var port: Int?
        @OptionGroup var output: OutputOptions
        func run() async throws {
            try await execute {
                let client = try await background(output)
                let fields = port.map { ["port": JSON.integer(Int64($0))] } ?? [:]
                try await output.write(client.send(Request(.gatewayStart, .object(fields)), timeout: output.limit()))
            }
        }
    }

    struct Stop: AsyncParsableCommand {
        @OptionGroup var output: OutputOptions
        func run() async throws {
            try await execute { try await withConnection { try await output.write($0.cli(.gatewayStop, options: output), plain: "Gateway stopped.") } }
        }
    }

    struct Status: AsyncParsableCommand {
        @OptionGroup var output: OutputOptions
        func run() async throws {
            try await execute { try await withConnection { try await output.write($0.cli(.gatewayStatus, options: output)) } }
        }
    }
}

struct LogsCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(commandName: "logs", subcommands: [Export.self])
    struct Export: AsyncParsableCommand {
        @Option(help: "Path for a private, atomically written file.") var file: String?
        @Flag(help: "Export usage in CSV format.") var csv = false
        @OptionGroup var output: OutputOptions
        func run() async throws {
            try await execute {
                try await withConnection { client in
                    let value = try await client.cli(.logs, ["format": .string(csv ? "csv" : "json")], options: output)
                    if let file {
                        let bytes = if let csv = value.string { Data(csv.utf8) } else { try Codec.encoder(pretty: true).encode(value) }
                        try SecureFiles.writeAtomically(bytes, to: URL(fileURLWithPath: file))
                        try output.write(.bool(true), plain: "Diagnostics exported.")
                    } else if let text = value.string, !output.json { FileHandle.standardOutput.write(Data(text.utf8)) }
                    else { try output.write(value) }
                }
            }
        }
    }
}

struct BackupCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(commandName: "backup", subcommands: [Export.self, Import.self])
    struct Export: AsyncParsableCommand {
        @Argument var file: String
        @OptionGroup var output: OutputOptions
        func run() async throws {
            try await execute {
                try await withConnection { client in
                    let value = try await client.cli(.backup, options: output)
                    try SecureFiles.writeAtomically(Codec.encoder(pretty: true).encode(value), to: URL(fileURLWithPath: file))
                    try output.write(.bool(true), plain: "Portable backup written.")
                }
            }
        }
    }
    struct Import: AsyncParsableCommand {
        @Argument var file: String
        @Flag(help: "Apply the import. The default is a dry run.") var apply = false
        @Option(help: "keep, replace, or fail.") var conflict = "fail"
        @OptionGroup var output: OutputOptions
        func run() async throws {
            try await execute {
                guard BackupConflict(rawValue: conflict) != nil else { throw Failure.invalidInput }
                let archive = try Codec.decoder().decode(JSON.self, from: SecureFiles.read(URL(fileURLWithPath: file)))
                try await withConnection { client in
                    let result = try await client.cli(.restore, ["archive": archive, "dryRun": .bool(!apply),
                                                                 "conflict": .string(conflict)], options: output)
                    try output.write(result)
                    if apply && result["applied"].bool != true { throw Failure.conflict }
                }
            }
        }
    }
}

struct Doctor: AsyncParsableCommand {
    @Option(help: "Test the exact upstream of a connected API profile.") var profile: String?
    @OptionGroup var output: OutputOptions
    func run() async throws {
        try await execute {
            try await withConnection { client in
                let id = if let profile { try await client.profileID(profile, options: output) } else { nil as UUID? }
                let fields = id.map { ["id": idField($0)] } ?? [:]
                let value = try await client.cli(.doctor, fields, options: output, fallback: 90)
                let checks = try value.decoded([Diagnostic].self)
                try output.write(value, plain: checks.map { "\($0.state.rawValue)\t\($0.id)\t\($0.details)" }.joined(separator: "\n"))
                if checks.contains(where: { $0.state == .failed }) { throw ExitCode(Failure.integrity.exitCode) }
            }
        }
    }
}

struct ServiceCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(commandName: "service", subcommands: [Start.self, Serve.self, Stop.self, Status.self])
    struct Start: AsyncParsableCommand {
        @OptionGroup var output: OutputOptions
        func run() async throws {
            try await execute {
                let client = try await background(output)
                try await output.write(client.send(Request(.status), timeout: output.limit()))
            }
        }
    }

    struct Serve: AsyncParsableCommand {
        @Flag(help: "Identify the owner as an explicitly started detached CLI service.") var detached = false
        func run() async throws {
            try await execute {
                try await ServiceLoop.serve(paths: WorkspacePaths(), mode: detached ? .backgroundCLI : .loginAgent)
            }
        }
    }

    struct Stop: AsyncParsableCommand {
        @OptionGroup var output: OutputOptions
        func run() async throws {
            try await execute {
                let paths = try WorkspacePaths()
                let client = try IPCClient(paths: paths)
                let seconds = try output.limit()
                let current = try await client.send(Request(.status), timeout: seconds).decoded(ServiceStatus.self)
                guard current.mode != .gui else { throw Failure.unsupported }
                _ = try await client.send(Request(.stop), timeout: seconds)
                let deadline = ContinuousClock.now.advanced(by: .seconds(seconds))
                while ContinuousClock.now < deadline {
                    do {
                        let lease = try FileLease(paths.ownerLock)
                        lease.relinquish()
                        try output.write(.bool(true), plain: "Owner stopped.")
                        return
                    } catch Failure.busy { try await Task.sleep(for: .milliseconds(100)) }
                }
                throw Failure.timeout
            }
        }
    }

    struct Status: AsyncParsableCommand {
        @OptionGroup var output: OutputOptions
        func run() async throws {
            try await execute {
                let client = try IPCClient(paths: WorkspacePaths())
                do { try await output.write(client.send(Request(.status), timeout: output.limit())) }
                catch is IPCUnavailable { try output.write(.object(["running": .bool(false)]), plain: "No background owner.") }
            }
        }
    }
}

private func background(_ options: OutputOptions) async throws -> IPCClient {
    let paths = try WorkspacePaths()
    let client = try IPCClient(paths: paths)
    do {
        _ = try await client.send(Request(.status), timeout: options.limit(5))
        return client
    } catch is IPCUnavailable { }
    guard let binary = Bundle.main.executableURL ?? URL(string: CommandLine.arguments[0]) else { throw Failure.notFound }
    let process = Process()
    process.executableURL = binary.resolvingSymlinksInPath()
    process.arguments = ["service", "serve", "--detached"]
    var env = RuntimeDiscovery.environment()
    env["SWITCHBOARD_HOME"] = paths.root.path
    process.environment = env
    process.standardInput = FileHandle.nullDevice
    process.standardOutput = FileHandle.nullDevice
    process.standardError = FileHandle.nullDevice
    try process.run()
    let deadline = Date().addingTimeInterval(try options.limit(8))
    while Date() < deadline {
        try await Task.sleep(for: .milliseconds(100))
        do {
            _ = try await client.send(Request(.status), timeout: 1)
            return client
        } catch is IPCUnavailable { continue }
    }
    if process.isRunning { process.terminate() }
    throw Failure.timeout
}
