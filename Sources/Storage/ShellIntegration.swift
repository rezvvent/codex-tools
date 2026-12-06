import Darwin
import Domain
import Foundation

package struct ShellIntegration: Sendable {
    private static let begin = "# >>> Codex Switchboard >>>"
    private static let end = "# <<< Codex Switchboard <<<"
    private let paths: WorkspacePaths
    private let startup: URL

    package init(paths: WorkspacePaths, startup: URL? = nil) {
        let environment = ProcessInfo.processInfo.environment
        let directory = environment["ZDOTDIR"].flatMap { $0.hasPrefix("/") ? $0 : nil } ?? NSHomeDirectory()
        self.startup = startup ?? URL(fileURLWithPath: directory).appendingPathComponent(".zshrc")
        self.paths = paths
    }

    package func isInstalled() throws -> Bool {
        guard let config = try readStartup() else { return false }
        return try range(in: config.text) != nil
    }

    package func install(helper: URL) throws {
        guard FileManager.default.isExecutableFile(atPath: helper.path) else { throw Failure.notFound }
        let lock = try FileLease(paths.root.appendingPathComponent("shell-integration.lock"))
        defer { withExtendedLifetime(lock) {} }
        let config = try readStartup()
        let text = config?.text ?? ""
        let existing = try range(in: text)
        let directory = try SecureFiles.directory(paths.root.appendingPathComponent("Terminal", isDirectory: true))
        let binary = directory.appendingPathComponent("codex-switchboard")
        try SecureFiles.writeAtomically(Data(contentsOf: helper, options: .mappedIfSafe), to: binary, permissions: 0o700)

        let command = Self.quote(binary.path)
        let block = """
            \(Self.begin)
            if [[ -x \(command) ]]; then
                unalias codex 2>/dev/null || true
                function codex {
                    if [[ -x \(command) ]]; then
                        SWITCHBOARD_HOME=\(Self.quote(paths.root.path)) \(command) run -- "$@"
                    else
                        command codex "$@"
                    fi
                }
            fi
            \(Self.end)

            """
        let revised: String
        if let existing { revised = text.replacingCharacters(in: existing, with: block) }
        else { revised = text + (text.isEmpty || text.hasSuffix("\n") ? "" : "\n") + block }
        try SecureFiles.writeAtomically(Data(revised.utf8), to: config?.url ?? startup, replacing: config?.data,
                                        permissions: config?.permissions ?? 0o600, creatingOnly: config == nil)
    }

    package func remove() throws {
        let lock = try FileLease(paths.root.appendingPathComponent("shell-integration.lock"))
        defer { withExtendedLifetime(lock) {} }
        guard let config = try readStartup(), let existing = try range(in: config.text) else { return }
        let revised = config.text.replacingCharacters(in: existing, with: "")
        try SecureFiles.writeAtomically(Data(revised.utf8), to: config.url, replacing: config.data, permissions: config.permissions)
        let binary = paths.root.appendingPathComponent("Terminal/codex-switchboard")
        if FileManager.default.fileExists(atPath: binary.path) { try FileManager.default.removeItem(at: binary) }
    }

    private func readStartup() throws -> (url: URL, data: Data, text: String, permissions: mode_t)? {
        guard let path = SecureFiles.canonicalPath(startup.path, allowMissingLeaf: true) else { throw Failure.notFound }
        let url = URL(fileURLWithPath: path)
        var info = stat()
        if lstat(path, &info) == -1 {
            if errno == ENOENT { return nil }
            throw Failure.integrity
        }
        guard info.st_uid == geteuid(), (info.st_mode & S_IFMT) == S_IFREG else { throw Failure.integrity }
        let data = try SecureFiles.read(url)
        guard let text = String(data: data, encoding: .utf8) else { throw Failure.invalidInput }
        return (url, data, text, info.st_mode & 0o777)
    }

    private func range(in text: String) throws -> Range<String.Index>? {
        let starts = text.ranges(of: Self.begin + "\n")
        let ends = text.ranges(of: Self.end)
        guard !starts.isEmpty || !ends.isEmpty else { return nil }
        guard starts.count == 1, ends.count == 1, let start = starts.first, let end = ends.first,
              start.lowerBound == text.startIndex || text[text.index(before: start.lowerBound)] == "\n",
              start.upperBound < end.lowerBound, text[text.index(before: end.lowerBound)] == "\n",
              end.upperBound == text.endIndex || text[end.upperBound] == "\n" else { throw Failure.conflict }
        let boundary = end.upperBound == text.endIndex ? end.upperBound : text.index(after: end.upperBound)
        return start.lowerBound..<boundary
    }

    private static func quote(_ value: String) -> String {
        "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }
}
