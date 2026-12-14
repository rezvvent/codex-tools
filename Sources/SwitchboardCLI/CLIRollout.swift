import Darwin
import Domain
import Foundation
import Storage

/// Observes the private rollout actually opened for writing by this Codex process.
/// Codex CLI 0.174 records terminal turn errors in JSONL before displaying them.
final class CLIRollout {
    private struct Identity: Equatable {
        let device: UInt32
        let inode: UInt64
    }

    private struct Session {
        let path: String
        let identity: Identity
        let id: UUID
        let historyBase: JSON
    }

    private let sessions: String
    private let cwd: String
    private let startedAt = Date(timeIntervalSince1970: floor(Date().timeIntervalSince1970 * 1000) / 1000)
    private var recorded: Session?
    private var recent: (session: Session, size: UInt64)?
    private let timestamp = ISO8601DateFormatter()
    private let fractionalTimestamp: ISO8601DateFormatter = {
        let parser = ISO8601DateFormatter()
        parser.formatOptions.insert(.withFractionalSeconds)
        return parser
    }()

    var sessionID: UUID? { recorded?.id }

    init(home: String, cwd: String) {
        sessions = home + "/sessions"
        self.cwd = cwd
    }

    func quotaReached(pid: pid_t) -> Bool {
        if recorded != nil { return true }
        let candidates = writableRollouts(pid: pid)
        // The TUI can keep multiple threads live. A terminal error can only select
        // a continuation when it identifies one unambiguous user-thread writer.
        let sessions = candidates.compactMap { path, candidate -> (Session, UInt64)? in
            if let cached = recent?.session, cached.path == path, cached.identity == candidate.identity {
                return (cached, candidate.size)
            }
            guard let (file, actual, size) = try? openRollout(path), actual == candidate.identity,
                  let session = try? readSession(file, path: path, identity: actual) else { return nil }
            return (session, size)
        }
        guard sessions.count == 1, let (session, size) = sessions.first,
              recent?.session.identity != session.identity || recent?.size != size,
              let (file, identity, _) = try? openRollout(session.path), identity == session.identity else { return false }
        let offset = size > 1_048_576 ? size - 1_048_576 : 0
        guard (try? file.seek(toOffset: offset)) != nil,
              let tail = try? file.read(upToCount: Int(size - offset)),
              let newline = tail.lastIndex(of: 10) else { return false }
        recent = (session, size)
        var records = tail[..<newline].split(separator: 10)
        if offset > 0, !records.isEmpty { records.removeFirst() }
        for line in records.reversed() {
            guard let row = decode(line), row["type"].string == "event_msg" else { continue }
            let event = row["payload"]
            let kind = event["type"].string
            if kind == "task_started" || kind == "turn_started" { return false }
            guard ["task_complete", "turn_complete", "turn_aborted"].contains(kind ?? "") else { continue }
            guard event["error"]["codex_error_info"].string == "usage_limit_exceeded",
                  let time = row["timestamp"].string,
                  let date = fractionalTimestamp.date(from: time) ?? timestamp.date(from: time),
                  date >= startedAt else { return false }
            recorded = session
            return true
        }
        return false
    }

    func continuation(gitStatus: String? = nil) throws -> (prompt: String, messages: [JSON]) {
        guard let recorded else { throw Failure.unsafeResume }
        var progress: TaskProgress?
        var messages: [JSON] = []
        try replay(recorded) { row in
            if let message = Self.append(row, cwd: cwd, progress: &progress) {
                if messages.last != message { messages.append(message) }
                if messages.count > 16 { messages.remove(at: 1) }
            }
        }
        guard var progress else { throw Failure.unsafeResume }
        progress.setGitStatus(gitStatus)
        // PROMPT is an argument to codex. Leave headroom under Darwin's per-process
        // argv and environment limit even for unusually long CLI conversations.
        return (progress.continuationPrompt().replacingOccurrences(of: "\0", with: ""), messages)
    }

    private func writableRollouts(pid: pid_t) -> [String: (identity: Identity, size: UInt64)] {
        let flavor = Int32(PROC_PIDLISTFDS)
        let needed = proc_pidinfo(pid, flavor, 0, nil, 0)
        let fdSize = MemoryLayout<proc_fdinfo>.stride
        guard needed > 0, needed <= 131_072 else { return [:] }
        var descriptors = [proc_fdinfo](repeating: proc_fdinfo(), count: Int(needed) / fdSize + 16)
        let count = descriptors.withUnsafeMutableBytes {
            proc_pidinfo(pid, flavor, 0, $0.baseAddress, Int32($0.count))
        }
        guard count > 0 else { return [:] }
        var result: [String: (identity: Identity, size: UInt64)] = [:]
        for fd in descriptors.prefix(Int(count) / fdSize) where fd.proc_fdtype == PROX_FDTYPE_VNODE {
            var detail = vnode_fdinfowithpath()
            let size = Int32(MemoryLayout<vnode_fdinfowithpath>.size)
            guard proc_pidfdinfo(pid, fd.proc_fd, Int32(PROC_PIDFDVNODEPATHINFO), &detail, size) == size,
                  detail.pfi.fi_openflags & UInt32(FWRITE) != 0 else { continue }
            let path = withUnsafeBytes(of: &detail.pvip.vip_path) { bytes in
                String(decoding: bytes.prefix { $0 != 0 }, as: UTF8.self)
            }
            guard path.hasPrefix(sessions + "/"), fileIDs(path) != nil else { continue }
            let info = detail.pvip.vip_vi.vi_stat
            guard info.vst_size > 0 else { continue }
            result[path] = (Identity(device: info.vst_dev, inode: info.vst_ino), UInt64(info.vst_size))
        }
        return result
    }

    private func fileIDs(_ path: String) -> (thread: UUID, rollout: UUID)? {
        guard path.hasPrefix(sessions + "/") else { return nil }
        let parts = path.dropFirst(sessions.count + 1).split(separator: "/")
        guard parts.count == 4, zip(parts.prefix(3), [4, 2, 2]).allSatisfy({
            $0.0.utf8.count == $0.1 && $0.0.utf8.allSatisfy { (48...57).contains($0) }
        }), let name = parts.last, name.hasPrefix("rollout-"), name.hasSuffix(".jsonl"),
              name.count >= 8 + 20 + 36 + 6 else { return nil }
        let ids = name.dropFirst(28).dropLast(6).split(separator: "_", omittingEmptySubsequences: false)
        guard (1...2).contains(ids.count), let first = ids.first, let last = ids.last,
              let thread = UUID(uuidString: String(first)), let rollout = UUID(uuidString: String(last)) else { return nil }
        return (thread, rollout)
    }

    private func openRollout(_ path: String) throws -> (FileHandle, Identity, UInt64) {
        guard SecureFiles.canonicalPath(path) == path else { throw Failure.integrity }
        let descriptor = open(path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard descriptor >= 0 else { throw Failure.notFound }
        let file = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        var info = stat()
        guard fstat(descriptor, &info) == 0, info.st_uid == geteuid(), info.st_nlink == 1,
              info.st_mode & S_IFMT == S_IFREG, info.st_size > 0 else { throw Failure.integrity }
        return (file, Identity(device: UInt32(bitPattern: info.st_dev), inode: info.st_ino), UInt64(info.st_size))
    }

    private func readSession(_ file: FileHandle, path: String, identity: Identity) throws -> Session {
        guard let bytes = try file.read(upToCount: 1_048_576), let end = bytes.firstIndex(of: 10),
              let header = decode(bytes[..<end]), header["type"].string == "session_meta",
              let ids = fileIDs(path) else { throw Failure.unsafeResume }
        let meta = header["payload"]
        guard meta["id"].string.flatMap(UUID.init(uuidString:)) == ids.thread,
              meta["source"].string == "cli", meta["cwd"].string == cwd,
              meta["thread_source"] == .null || meta["thread_source"].string == "user" else { throw Failure.unsafeResume }
        return Session(path: path, identity: identity, id: ids.thread, historyBase: meta["history_base"])
    }

    private func decode(_ line: Data.SubSequence) -> JSON? {
        try? Codec.decoder().decode(JSON.self, from: Data(line))
    }

    private func replay(_ selected: Session, append: (JSON) -> Void) throws {
        var chain: [(session: Session, end: UInt64?)] = [(selected, nil)]
        var seen = Set([selected.path])
        while let base = chain.last?.session.historyBase, base != .null {
            guard chain.count < 64, let id = base["thread_id"].string.flatMap(UUID.init(uuidString:)),
                  let end = base["end_byte_offset"].int, end > 0,
                  let files = FileManager.default.enumerator(at: URL(fileURLWithPath: sessions),
                                                            includingPropertiesForKeys: nil, options: .skipsHiddenFiles)
            else { throw Failure.unsafeResume }
            var candidate: Session?
            for case let url as URL in files where fileIDs(url.path)?.rollout == id {
                guard candidate == nil, !seen.contains(url.path) else { throw Failure.unsafeResume }
                let (file, identity, size) = try openRollout(url.path)
                guard UInt64(end) <= size else { throw Failure.unsafeResume }
                candidate = try readSession(file, path: url.path, identity: identity)
            }
            guard let candidate else { throw Failure.unsafeResume }
            seen.insert(candidate.path)
            chain.append((candidate, UInt64(end)))
        }
        for (session, end) in chain.reversed() {
            let (file, identity, size) = try openRollout(session.path)
            guard identity == session.identity, end.map({ $0 <= size }) != false else { throw Failure.unsafeResume }
            var remaining = end ?? size
            var pending = Data()
            var discardingLargeLine = false
            while remaining > 0 {
                guard let chunk = try file.read(upToCount: Int(min(remaining, 65_536))), !chunk.isEmpty else {
                    throw Failure.integrity
                }
                remaining -= UInt64(chunk.count)
                pending.append(chunk)
                while let newline = pending.firstIndex(of: 10) {
                    if !discardingLargeLine, let row = decode(pending[..<newline]) { append(row) }
                    discardingLargeLine = false
                    pending.removeSubrange(...newline)
                }
                if pending.count > 2_097_152 {
                    discardingLargeLine = true
                    pending.removeAll(keepingCapacity: true)
                }
            }
        }
    }

    private static func append(_ row: JSON, cwd: String, progress: inout TaskProgress?) -> JSON? {
        let item = row["payload"]
        if row["type"].string == "response_item", item["type"].string == "function_call",
           item["name"].string == "update_plan", let arguments = item["arguments"].string,
           let plan = decodePlan(arguments) {
            recordPlan(plan, progress: &progress)
        }
        // Raw response_item messages can contain injected system context. Use the
        // original user and assistant text from their visible completion events.
        guard row["type"].string == "event_msg" else { return nil }
        let completed = item["item"]
        let visible: (role: String, text: String?)? = switch (item["type"].string, completed["type"].string) {
        case ("user_message", _): ("user", item["message"].string)
        case ("agent_message", _): ("assistant", item["message"].string)
        case ("item_completed", "UserMessage"): ("user", messageText(completed))
        case ("item_completed", "AgentMessage"): ("assistant", messageText(completed))
        default: nil
        }
        if let visible, let message = visible.text, !message.isEmpty {
            if visible.role == "user" {
                if progress == nil { progress = TaskProgress(cwd: cwd, objective: message) }
                else { progress?.addUserUpdate(message) }
            } else {
                progress?.recordAgentNote(message)
            }
            let trimmed = message.utf8.count <= 1_500 ? message :
                String(decoding: message.utf8.prefix(1_500), as: UTF8.self) + "\n[Omitted]"
            return .object([
                "type": .string("message"), "role": .string(visible.role),
                "content": .array([.object([
                    "type": .string(visible.role == "user" ? "input_text" : "output_text"),
                    "text": .string(trimmed)
                ])])
            ])
        }
        guard progress != nil else { return nil }
        switch item["type"].string {
        case "plan_update":
            recordPlan(item, progress: &progress)
        case "patch_apply_end":
            recordFiles(item, progress: &progress)
        case "exec_command_end":
            recordCommand(item, progress: &progress)
        case "item_completed":
            switch completed["type"].string {
            case "Plan":
                if let plan = completed["text"].string { progress?.setPlan([plan], next: nil) }
            case "FileChange": recordFiles(completed, progress: &progress)
            case "CommandExecution": recordCommand(completed, progress: &progress)
            default: break
            }
        default: break
        }
        return nil
    }

    private static func decodePlan(_ arguments: String) -> JSON? {
        try? Codec.decoder().decode(JSON.self, from: Data(arguments.utf8))
    }

    private static func recordPlan(_ item: JSON, progress: inout TaskProgress?) {
        guard let entries = item["plan"].array, !entries.isEmpty else { return }
        progress?.setPlan(entries.compactMap { part in
            part["step"].string.map { "[\(part["status"].string ?? "pending")] \($0)" }
        }, next: entries.first { $0["status"].string != "completed" }?["step"].string)
    }

    private static func messageText(_ item: JSON) -> String? {
        let text = (item["content"].array ?? []).compactMap { $0["text"].string }.joined(separator: "\n")
        return text.isEmpty ? nil : text
    }

    private static func recordFiles(_ item: JSON, progress: inout TaskProgress?) {
        guard let changes = item["changes"].object, !changes.isEmpty else { return }
        progress?.record("File changes (\(item["status"].string ?? "outcome unknown"))\n" + changes.keys.sorted().joined(separator: "\n"))
    }

    private static func recordCommand(_ item: JSON, progress: inout TaskProgress?) {
        // Raw commands and output may contain credentials. Retain the executable
        // and outcome so the next agent can verify the relevant change.
        guard let executable = item["command"].array?.first?.string else { return }
        let program = URL(fileURLWithPath: executable).lastPathComponent
        let result = item["exit_code"].int.map { "exit \($0)" } ?? item["status"].string ?? "outcome unknown"
        progress?.record("Command (\(result))\n" + program)
    }
}
