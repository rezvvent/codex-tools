import Foundation

struct LocalTrace: Sendable {
    struct Entry: Codable, Sendable {
        let time: Date
        let source: String
        let event: String
        let profileID: UUID?
    }

    let expiresAt: Date
    private(set) var entries: [Entry] = []

    init(now: Date = .now) { expiresAt = now.addingTimeInterval(600) }

    mutating func record(_ source: String, _ event: String, profileID: UUID? = nil, now: Date = .now) {
        guard now < expiresAt else { return }
        entries.append(Entry(time: now, source: source, event: event, profileID: profileID))
        if entries.count > 240 { entries.removeFirst(entries.count - 240) }
    }
}

package struct TraceStatus: Codable, Sendable {
    package let expiresAt: Date?
    package let events: Int
}
