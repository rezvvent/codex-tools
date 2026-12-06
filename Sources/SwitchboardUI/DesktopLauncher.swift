import AppKit
import CodexRuntime
import Darwin
import Domain
import Storage

enum DesktopLauncher {
    private static let bundleID = "com.openai.codex"

    static func applicationURL() async throws -> URL {
        guard let app = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID) else {
            throw Failure.notFound
        }
        let requirement = #"=anchor apple generic and identifier "com.openai.codex" and certificate leaf[subject.OU] = "2DC432GLL2""#
        do {
            _ = try await Command.capture("/usr/bin/codesign",
                ["--verify", "--strict", "--test-requirement", requirement, app.path], timeout: 20)
        } catch {
            throw Failure.integrity
        }
        return app
    }

    static func open(_ app: URL, profileID: UUID) async throws {
        let home = try WorkspacePaths().home(profileID)
        let data = try SecureFiles.directory(home.appendingPathComponent("Desktop", isDirectory: true))
        let lease = try FileLease(home.appendingPathComponent("desktop-launch.lock"))
        defer { withExtendedLifetime(lease) {} }
        let argument = "--user-data-dir=" + data.path
        if let running = NSRunningApplication.runningApplications(withBundleIdentifier: bundleID).first(where: {
            hasLaunchArgument(argument, pid: $0.processIdentifier)
        }) {
            guard running.activate(options: [.activateAllWindows]) else { throw Failure.unavailable }
            return
        }

        let config = NSWorkspace.OpenConfiguration()
        config.createsNewApplicationInstance = true
        config.allowsRunningApplicationSubstitution = false
        config.environment = ["CODEX_HOME": home.path, "CODEX_ELECTRON_USER_DATA_PATH": data.path]
        config.arguments = [argument]
        guard let link = URL(string: "codex://threads/new") else { throw Failure.integrity }
        do {
            _ = try await NSWorkspace.shared.open([link], withApplicationAt: app, configuration: config)
        } catch {
            throw Failure.unavailable
        }
    }

    private static func hasLaunchArgument(_ argument: String, pid: pid_t) -> Bool {
        var mib = [CTL_KERN, KERN_PROCARGS2, pid]
        var size = 0
        guard sysctl(&mib, UInt32(mib.count), nil, &size, nil, 0) == 0,
              size > MemoryLayout<Int32>.size else { return false }
        var raw = Data(count: size)
        let result = raw.withUnsafeMutableBytes { bytes in
            sysctl(&mib, UInt32(mib.count), bytes.baseAddress, &size, nil, 0)
        }
        guard result == 0, size > MemoryLayout<Int32>.size else { return false }
        let count = Int(raw.withUnsafeBytes { $0.loadUnaligned(as: Int32.self) })
        guard count > 0 else { return false }
        // The kernel returns argc, the executable path, padding, argv, then the environment.
        let payload = raw.prefix(size).dropFirst(MemoryLayout<Int32>.size)
        guard let pathEnd = payload.firstIndex(of: 0) else { return false }
        let argv = payload[pathEnd...].drop(while: { $0 == 0 })
            .split(separator: 0, maxSplits: count, omittingEmptySubsequences: false)
        return argv.prefix(count).contains { $0.elementsEqual(argument.utf8) }
    }
}
