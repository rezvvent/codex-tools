import Darwin
import Domain
import Foundation
import Storage

package struct RuntimeBinary: Codable, Equatable, Sendable {
    package let path: String
    package let version: String
    package let architectures: [String]

    package init(path: String, version: String, architectures: [String]) {
        self.path = path
        self.version = version
        self.architectures = architectures
    }
}

package enum RuntimeDiscovery {
    package static var hostArchitecture: String {
        #if arch(arm64)
        "arm64"
        #else
        "x86_64"
        #endif
    }

    package static func locate(explicit path: String? = nil) async throws -> RuntimeBinary {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        let applications = ["/Applications", home + "/Applications"]
        let bundles = applications.flatMap { ["\($0)/Codex.app", "\($0)/ChatGPT.app"] }
        let bundled = bundles.flatMap { bundle -> [String] in
            let resources = bundle + "/Contents/Resources"
            return [resources + "/codex-cli/CodexCLI.app/Contents/MacOS/codex", resources + "/codex"]
        }
        let paths = path.map { [$0] } ?? [
            home + "/.local/bin/codex", "/opt/homebrew/bin/codex", "/usr/local/bin/codex",
            home + "/.cargo/bin/codex"
        ] + bundled
        for item in paths {
            guard item.hasPrefix("/") else { throw Failure.invalidInput }
            let url = URL(fileURLWithPath: item).resolvingSymlinksInPath()
            guard FileManager.default.isExecutableFile(atPath: url.path) else { continue }
            let description = try await Command.capture("/usr/bin/file", ["-b", url.path])
            guard description.contains("Mach-O") else {
                if path != nil { throw Failure.incompatible }
                continue
            }
            let architectures = ["arm64", "x86_64"].filter(description.contains)
            guard architectures.contains(hostArchitecture) else {
                if path != nil { throw Failure.incompatible }
                continue
            }
            let line = try await Command.capture(url.path, ["--version"])
            let version = line.trimmingCharacters(in: .whitespacesAndNewlines)
            guard version.wholeMatch(of: /codex(?:-cli)? [0-9]+\.[0-9]+\.[0-9]+(?:[-+][A-Za-z0-9.-]+)?/) != nil else {
                if path != nil { throw Failure.incompatible }
                continue
            }
            return RuntimeBinary(path: url.path, version: version, architectures: architectures)
        }
        throw Failure.notFound
    }

    package static func environment() -> [String: String] {
        let safeKeys: Set<String> = ["HOME", "USER", "LOGNAME", "SHELL", "PATH", "TMPDIR", "LANG", "TERM",
                                    "COLORTERM", "TERM_PROGRAM", "TERM_PROGRAM_VERSION", "NO_COLOR", "LC_CTYPE",
                                    "LC_ALL", "LC_MESSAGES", "LC_TIME"]
        var result = ProcessInfo.processInfo.environment.filter { safeKeys.contains($0.key) }
        let defaultPath = "/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin"
        let inherited = result["PATH"]?.split(separator: ":").filter { $0.hasPrefix("/") }.map(String.init) ?? []
        result["PATH"] = (inherited + [defaultPath]).joined(separator: ":")
        return result
    }
}

package enum Command {
    package static func capture(_ path: String, _ arguments: [String], cwd: URL? = nil,
                                timeout: TimeInterval = 10) async throws -> String {
        try await withCheckedThrowingContinuation { continuation in
            DispatchQueue.global(qos: .utility).async {
                let process = Process()
                process.executableURL = URL(fileURLWithPath: path)
                process.arguments = arguments
                process.currentDirectoryURL = cwd
                process.environment = RuntimeDiscovery.environment()
                process.standardInput = FileHandle.nullDevice
                let output = Pipe()
                process.standardOutput = output
                process.standardError = FileHandle.nullDevice
                do { try process.run() }
                catch { continuation.resume(throwing: Failure.unavailable); return }
                let reader = output.fileHandleForReading
                let deadline = Date().addingTimeInterval(timeout)
                let fd = reader.fileDescriptor
                _ = fcntl(fd, F_SETFL, O_NONBLOCK)
                var data = Data()
                var buffer = [UInt8](repeating: 0, count: 8192)
                var eof = false
                while Date() < deadline {
                    var socket = pollfd(fd: fd, events: Int16(POLLIN | POLLHUP), revents: 0)
                    if !eof && poll(&socket, 1, 25) > 0 {
                        let count = read(fd, &buffer, buffer.count)
                        if count > 0 { data.append(contentsOf: buffer.prefix(count)) }
                        if count == 0 { eof = true }
                    }
                    if data.count > 1_048_576 { break }
                    if eof && !process.isRunning {
                        guard process.terminationStatus == 0, let result = String(data: data, encoding: .utf8) else {
                            continuation.resume(throwing: Failure.incompatible)
                            return
                        }
                        continuation.resume(returning: result)
                        return
                    }
                    if eof { Thread.sleep(forTimeInterval: 0.01) }
                }
                if process.isRunning { kill(process.processIdentifier, SIGKILL) }
                continuation.resume(throwing: Failure.timeout)
            }
        }
    }
}

package struct RuntimeSpec: Codable, Sendable {
    package let binary: RuntimeBinary
    package let home: String
    package let state: String
    package let logs: String

    package init(binary: RuntimeBinary, paths: WorkspacePaths, profileID: UUID) throws {
        let home = try paths.home(profileID)
        self.binary = binary
        self.home = home.path
        state = try SecureFiles.directory(home.appendingPathComponent("state", isDirectory: true)).path
        logs = try SecureFiles.directory(home.appendingPathComponent("logs", isDirectory: true)).path
        let configuration = home.appendingPathComponent("config.toml")
        var info = stat()
        if lstat(configuration.path, &info) == 0 {
            let fd = try SecureFiles.privateDescriptor(configuration, flags: O_RDONLY)
            close(fd)
        }
    }

    package var environment: [String: String] {
        var result = RuntimeDiscovery.environment()
        result["CODEX_HOME"] = home
        return result
    }

    var configurationOverrides: [(key: String, value: JSON)] {
        [
            ("cli_auth_credentials_store", .string("keyring")),
            ("mcp_oauth_credentials_store", .string("keyring")),
            ("sqlite_home", .string(state)),
            ("log_dir", .string(logs)),
            ("analytics.enabled", .bool(false))
        ]
    }

    package func options() -> [String] {
        configurationOverrides.flatMap { key, value in
            ["-c", key + "=" + (value.string.map(Self.quoted) ?? String(value.bool == true))]
        }
    }

    private static func quoted(_ value: String) -> String {
        let data = try? Codec.encoder().encode(value)
        return data.flatMap { String(data: $0, encoding: .utf8) } ?? "\"\""
    }

    package func verifyConfiguration(_ result: JSON) throws {
        let config = result["config"]
        let layers = result["layers"].array ?? []
        let userFiles = layers.filter { $0["name"]["type"].string == "user" }
            .compactMap { $0["name"]["file"].string.flatMap { SecureFiles.canonicalPath($0, allowMissingLeaf: true) } }
        let expected = home + "/config.toml"
        let chatGPTBase = config["chatgpt_base_url"].string
        let apiBase = config["openai_base_url"].string
        let provider = config["model_provider"].string ?? "openai"
        guard provider == "openai", config["model_providers"]["openai"] == .null,
              chatGPTBase == nil || ["https://chatgpt.com/backend-api", "https://chatgpt.com/backend-api/"].contains(chatGPTBase ?? ""),
              apiBase == nil || ["https://api.openai.com/v1", "https://api.openai.com/v1/"].contains(apiBase ?? ""),
              config["cli_auth_credentials_store"].string == "keyring",
              config["sqlite_home"].string.flatMap({ SecureFiles.canonicalPath($0) }) == state,
              config["log_dir"].string.flatMap({ SecureFiles.canonicalPath($0) }) == logs,
              userFiles == [expected] else { throw Failure.integrity }
    }

    package func checkedArguments(_ extra: [String]) throws -> [String] {
        let forbidden = ["--config", "--profile", "--enable", "--disable", "--startup-sign-out", "--startup-oauth",
                         "--oss", "--local-provider", "--remote", "--cd"]
        let commands = ["login", "logout", "app-server", "completion", "features"]
        let options = extra.prefix { $0 != "--" }
        guard !options.contains(where: { argument in
            commands.contains(argument) || (argument.hasPrefix("-c") && !argument.hasPrefix("--")) ||
                (argument.hasPrefix("-p") && !argument.hasPrefix("--")) || argument.hasPrefix("-C") ||
                forbidden.contains { option in argument == option || argument.hasPrefix(option + "=") }
        }) else { throw Failure.forbidden }
        return self.options() + extra
    }
}
