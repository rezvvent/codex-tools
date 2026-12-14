import Foundation

package struct TaskProgress: Codable, Sendable {
    package let cwd: String
    package let objective: String
    package private(set) var updates: [String] = []
    package private(set) var steps: [String] = []
    package private(set) var agentNotes: [String]?
    package private(set) var plan: String?
    package private(set) var nextStep: String?
    package private(set) var gitStatus: String?

    package init(cwd: String, objective: String) {
        self.cwd = cwd
        self.objective = objective
    }

    package mutating func addUserUpdate(_ text: String) {
        updates.append(Self.bounded(text, bytes: 6_000))
        if updates.count > 30 { updates.remove(at: 1) }
    }

    package mutating func record(_ text: String) {
        let entry = Self.bounded(text, bytes: 2_400)
        guard !entry.isEmpty, steps.last != entry else { return }
        steps.append(entry)
        if steps.count > 24 { steps.removeFirst() }
    }

    package mutating func recordAgentNote(_ text: String) {
        let entry = Self.bounded(text, bytes: 3_000)
        var notes = agentNotes ?? []
        guard !entry.isEmpty, notes.last != entry else { return }
        notes.append(entry)
        if notes.count > 12 { notes.removeFirst() }
        agentNotes = notes
    }

    package mutating func setPlan(_ steps: [String], next: String?) {
        plan = steps.isEmpty ? nil : Self.bounded(steps.joined(separator: "\n"), bytes: 8_000)
        nextStep = next.map { Self.bounded($0, bytes: 2_400) }
    }

    package mutating func setGitStatus(_ text: String?) {
        gitStatus = text.map { Self.bounded($0, bytes: 12_000) }
    }

    package func continuationPrompt() -> String {
        // Keep the request within App Server's size limit even after JSON escaping.
        var sections = [
            """
            Continue the user's existing task in this working directory. \
            Review the current files and saved progress, then resume from the first unfinished step. \
            Check the outcome of any interrupted action before repeating it.
            """,
            "Original request\n" + Self.bounded(objective, bytes: 34_000)
        ]
        if !updates.isEmpty {
            sections.append("Later user instructions\n" + Self.bounded(updates.joined(separator: "\n"), bytes: 14_000))
        }
        if let agentNotes, !agentNotes.isEmpty {
            sections.append("Recent agent findings and decisions\n" + Self.bounded(agentNotes.joined(separator: "\n"), bytes: 8_000))
        }
        if !steps.isEmpty {
            sections.append("Executed commands and file changes\n" + Self.bounded(steps.joined(separator: "\n"), bytes: 6_000))
        }
        if let plan { sections.append("Last known plan\n" + Self.bounded(plan, bytes: 4_000)) }
        if let nextStep { sections.append("Last planned next step\n" + Self.bounded(nextStep, bytes: 1_000)) }
        if let gitStatus { sections.append("Git status at transfer\n" + Self.bounded(gitStatus, bytes: 4_000)) }
        return sections.joined(separator: "\n\n")
    }

    private static func bounded(_ value: String, bytes: Int) -> String {
        guard value.utf8.count > bytes else { return value }
        let head = String(decoding: value.utf8.prefix(bytes / 2), as: UTF8.self)
        let tail = String(decoding: value.utf8.suffix(bytes / 2), as: UTF8.self)
        return head + "\n[Middle omitted]\n" + tail
    }
}
