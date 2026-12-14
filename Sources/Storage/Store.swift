import Darwin
import Domain
import Foundation
import GRDB

package struct Store: Sendable {
    let queue: DatabaseQueue

    package init(paths: WorkspacePaths) throws {
        let fd = try SecureFiles.privateDescriptor(paths.database, flags: O_RDWR | O_CREAT)
        close(fd)
        var configuration = Configuration()
        configuration.foreignKeysEnabled = true
        configuration.busyMode = .timeout(3)
        queue = try DatabaseQueue(path: paths.database.path, configuration: configuration)
        try Migrations.migrator.migrate(queue)
        if try queue.read({ try Migrations.migrator.hasBeenSuperseded($0) }) { throw Failure.incompatible }
    }

    static func encode<T: Encodable>(_ value: T) throws -> Data { try Codec.encoder().encode(value) }
    static func decode<T: Decodable>(_ type: T.Type, _ data: Data) throws -> T { try Codec.decoder().decode(type, from: data) }

    static func models<T: Decodable>(_ type: T.Type, db: Database, sql: String,
                                     arguments: StatementArguments = []) throws -> [T] {
        try Data.fetchAll(db, sql: sql, arguments: arguments).map { try decode(type, $0) }
    }

    package func profiles() throws -> [Profile] {
        try queue.read { try Self.profiles(in: $0) }
    }

    static func profiles(in db: Database) throws -> [Profile] {
        try models(Profile.self, db: db, sql: "SELECT payload FROM profiles ORDER BY name COLLATE NOCASE, id")
    }

    package func profile(_ id: UUID) throws -> Profile {
        try queue.read {
            guard let data = try Data.fetchOne($0, sql: "SELECT payload FROM profiles WHERE id = ?", arguments: [id.uuidString])
            else { throw Failure.notFound }
            return try Self.decode(Profile.self, data)
        }
    }

    package func save(_ profile: Profile) throws {
        try queue.write { try Self.write(profile, in: $0) }
    }

    static func write(_ value: Profile, in db: Database) throws {
        let name = value.name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty, name.count <= 100, value.group.count <= 100,
              value.tags.count <= 30, value.tags.allSatisfy({ !$0.isEmpty && $0.count <= 50 }),
              value.expectedEmail.map({ $0.count <= 254 }) ?? true else { throw Failure.invalidInput }
        try db.execute(sql: """
            INSERT INTO profiles(id, name, kind, payload) VALUES (?, ?, ?, ?)
            ON CONFLICT(id) DO UPDATE SET name = excluded.name, payload = excluded.payload
            WHERE profiles.kind = excluded.kind
            """, arguments: [value.id.uuidString, name, value.kind.rawValue, try encode(value)])
        guard db.changesCount == 1 else { throw Failure.conflict }
    }

    package func deleteProfile(_ id: UUID) throws {
        try queue.write { db in
            let jobs = try Self.jobs(in: db, profileID: id)
            guard !jobs.contains(where: { $0.phase.holdsProject || $0.phase == .needsReview }) else { throw Failure.busy }
            var settings = try Self.settings(in: db)
            for index in settings.rules.indices { settings.rules[index].priority.removeAll { $0 == id } }
            try Self.setting(settings, key: "preferences", in: db)
            try db.execute(sql: "DELETE FROM profiles WHERE id = ?", arguments: [id.uuidString])
        }
    }

    package func projects() throws -> [Project] {
        try queue.read { try Self.projects(in: $0) }
    }

    static func projects(in db: Database) throws -> [Project] {
        try Row.fetchAll(db, sql: "SELECT profile_id, backup_profile_id, payload FROM project_bindings ORDER BY path").map { row in
            var value = try decode(Project.self, row["payload"])
            value.profileID = (row["profile_id"] as String?).flatMap(UUID.init(uuidString:))
            value.backupProfileID = (row["backup_profile_id"] as String?).flatMap(UUID.init(uuidString:))
            return value
        }
    }

    package func save(_ project: Project) throws {
        try queue.write { try Self.write(project, in: $0) }
    }

    static func write(_ value: Project, in db: Database) throws {
        guard !value.name.isEmpty, value.name.count <= 200, value.path.hasPrefix("/"),
              value.path.utf8.count <= 4096 else { throw Failure.invalidInput }
        let canonical = SecureFiles.canonicalPath(value.path, allowMissingLeaf: true) ??
            URL(fileURLWithPath: value.path).standardizedFileURL.path
        guard value.path == canonical else { throw Failure.invalidInput }
        let existing = try String.fetchOne(db, sql: "SELECT id FROM project_bindings WHERE path = ?", arguments: [value.path])
        guard existing == nil || existing == value.id.uuidString else { throw Failure.conflict }
        try db.execute(sql: """
            INSERT INTO project_bindings(id, path, profile_id, backup_profile_id, payload) VALUES (?, ?, ?, ?, ?)
            ON CONFLICT(id) DO UPDATE SET profile_id = excluded.profile_id,
                backup_profile_id = excluded.backup_profile_id, payload = excluded.payload
            WHERE project_bindings.path = excluded.path
            """, arguments: [value.id.uuidString, value.path, value.profileID?.uuidString,
                              value.backupProfileID?.uuidString, try encode(value)])
        guard db.changesCount == 1 else { throw Failure.conflict }
    }

    package func settings() throws -> Settings { try queue.read { try Self.settings(in: $0) } }

    static func settings(in db: Database) throws -> Settings {
        try setting(Settings.self, key: "preferences", in: db) ?? Settings()
    }

    package func save(_ settings: Settings) throws {
        guard (1024...65535).contains(settings.port), (1...365).contains(settings.retentionDays),
              (1...100).contains(settings.warningPercent), settings.quietHours.allSatisfy({ (0...23).contains($0) }),
              settings.rules.count <= 100, Self.validProxy(settings) else { throw Failure.invalidInput }
        try queue.write { try Self.setting(settings, key: "preferences", in: $0) }
    }

    static func validProxy(_ settings: Settings) -> Bool {
        let trustedPath = settings.proxyCA.map { $0.hasPrefix("/") && $0.utf8.count <= 4096 } ?? true
        guard let host = settings.proxyHost else { return settings.proxyPort == nil && trustedPath }
        return !host.isEmpty && host.utf8.count <= 253 && host.wholeMatch(of: /[A-Za-z0-9.:-]+/) != nil &&
            settings.proxyPort.map { (1...65535).contains($0) } == true && trustedPath
    }

    static func setting<T: Decodable>(_ type: T.Type, key: String, in db: Database) throws -> T? {
        try Data.fetchOne(db, sql: "SELECT payload FROM settings WHERE key = ?", arguments: [key]).map { try decode(type, $0) }
    }

    static func setting<T: Encodable>(_ value: T, key: String, in db: Database) throws {
        try db.execute(sql: "INSERT OR REPLACE INTO settings(key, payload) VALUES (?, ?)", arguments: [key, try encode(value)])
    }

    package func snapshot(_ snapshot: QuotaSnapshot) throws {
        try queue.write {
            try $0.execute(sql: "INSERT OR IGNORE INTO quota_snapshots VALUES (?, ?, ?, ?, ?)",
                           arguments: [snapshot.id.uuidString, snapshot.profileID.uuidString, snapshot.scope,
                                       snapshot.capturedAt.timeIntervalSince1970, try Self.encode(snapshot)])
            try $0.execute(sql: """
                DELETE FROM quota_snapshots WHERE profile_id = ? AND id NOT IN
                    (SELECT id FROM quota_snapshots WHERE profile_id = ? ORDER BY captured_at DESC LIMIT 300)
                """, arguments: [snapshot.profileID.uuidString, snapshot.profileID.uuidString])
        }
    }

    static func snapshots(in db: Database, profiles: [Profile]) throws -> [UUID: QuotaSnapshot] {
        var values: [UUID: QuotaSnapshot] = [:]
        for profile in profiles {
            let query = "SELECT payload FROM quota_snapshots WHERE profile_id = ? AND scope = ? ORDER BY captured_at DESC, rowid DESC LIMIT 1"
            let data = try Data.fetchOne(db, sql: query, arguments: [profile.id.uuidString, profile.scope ?? "unverified"])
            if let data { values[profile.id] = try decode(QuotaSnapshot.self, data) }
        }
        return values
    }

    package func lastSnapshot(for profile: Profile) throws -> QuotaSnapshot? {
        try queue.read { try Self.snapshots(in: $0, profiles: [profile])[profile.id] }
    }

    package func watchQuotas(after revision: String?) async throws -> String {
        let observation = ValueObservation.tracking { db in
            try String.fetchOne(db, sql: "SELECT id FROM quota_snapshots ORDER BY rowid DESC LIMIT 1") ?? "empty"
        }
        return try await withThrowingTaskGroup(of: String?.self) { tasks in
            tasks.addTask {
                for try await current in observation.values(in: queue, scheduling: .async(onQueue: .global(qos: .utility)),
                                                            bufferingPolicy: .bufferingNewest(1)) {
                    if current != revision { return current }
                }
                return nil
            }
            tasks.addTask {
                try await Task.sleep(for: .seconds(12))
                return nil
            }
            defer { tasks.cancelAll() }
            return (try await tasks.next() ?? nil) ?? revision ?? "empty"
        }
    }

    package func selection(_ target: Target, projectID: UUID? = nil) throws -> Selection {
        try queue.read { try Self.selection(target, projectID: projectID, in: $0) }
    }

    private static func selection(_ target: Target, projectID: UUID?, in db: Database) throws -> Selection {
        let row = try Row.fetchOne(db, sql: "SELECT * FROM profile_targets WHERE target = ? AND context = ?",
                                   arguments: [target.rawValue, projectID?.uuidString ?? ""])
        return row.map(Self.selection(from:)) ?? Selection()
    }

    private static func selection(from row: Row) -> Selection {
        Selection(profileID: (row["profile_id"] as String?).flatMap(UUID.init(uuidString:)),
                  previousID: (row["previous_id"] as String?).flatMap(UUID.init(uuidString:)),
                  generation: row["generation"], changedAt: (row["observed_at"] as Double?).map(Date.init(timeIntervalSince1970:)),
                  automated: row["automated"])
    }

    package func switchSelection(_ target: Target, projectID: UUID? = nil, to id: UUID, expected: Int,
                                 globalGeneration: Int? = nil, dedupe: String? = nil, now: Date = .now) throws -> Selection {
        try queue.write { db in
            let previous = try Self.selection(target, projectID: projectID, in: db)
            guard previous.generation == expected else { throw Failure.conflict }
            if let globalGeneration {
                let global = try Self.selection(target, projectID: nil, in: db)
                guard global.generation == globalGeneration else { throw Failure.conflict }
            }
            if dedupe != nil && previous.automated,
               let changed = previous.changedAt, now.timeIntervalSince(changed) < 600 { throw Failure.busy }
            if previous.profileID == id { return previous }
            let event = SwitchEvent(date: now, target: target, projectID: projectID, previousID: previous.profileID,
                                    profileID: id, reason: dedupe == nil ? .manual : .quota)
            guard try Self.event(event, dedupe: dedupe, in: db) else { return previous }
            let next = Selection(profileID: id, previousID: previous.profileID, generation: previous.generation + 1,
                                 changedAt: now, automated: dedupe != nil)
            try Self.write(next, target: target, projectID: projectID, in: db)
            return next
        }
    }

    static func write(_ next: Selection, target: Target, projectID: UUID?, in db: Database) throws {
        try db.execute(sql: """
            INSERT OR REPLACE INTO profile_targets
                (target, context, project_id, profile_id, previous_id, generation, observed_at, automated)
                VALUES (?, ?, ?, ?, ?, ?, ?, ?)
            """, arguments: [target.rawValue, projectID?.uuidString ?? "", projectID?.uuidString,
                              next.profileID?.uuidString, next.previousID?.uuidString, next.generation,
                              next.changedAt?.timeIntervalSince1970, next.automated])
    }

    package func event(_ event: SwitchEvent, dedupe: String? = nil) throws -> Bool {
        try queue.write { try Self.event(event, dedupe: dedupe, in: $0) }
    }

    private static func event(_ event: SwitchEvent, dedupe: String?, in db: Database) throws -> Bool {
        try db.execute(sql: "INSERT OR IGNORE INTO switch_events VALUES (?, ?, ?, ?)",
                       arguments: [event.id.uuidString, event.date.timeIntervalSince1970, dedupe, try encode(event)])
        return db.changesCount == 1
    }

    package func jobs(profileID: UUID? = nil) throws -> [Job] {
        try queue.read { try Self.jobs(in: $0, profileID: profileID) }
    }

    private static func jobs(in db: Database, profileID: UUID? = nil) throws -> [Job] {
        if let profileID {
            return try models(Job.self, db: db, sql: "SELECT payload FROM jobs WHERE profile_id = ? ORDER BY updated_at DESC",
                              arguments: [profileID.uuidString])
        }
        return try models(Job.self, db: db, sql: "SELECT payload FROM jobs ORDER BY updated_at DESC")
    }

    package func job(_ id: UUID) throws -> Job {
        try queue.read {
            guard let data = try Data.fetchOne($0, sql: "SELECT payload FROM jobs WHERE id = ?", arguments: [id.uuidString])
            else { throw Failure.notFound }
            return try Self.decode(Job.self, data)
        }
    }

    package func admit(_ job: Job, shared: Bool, progress: TaskProgress? = nil, continuedFrom: UUID? = nil) throws {
        try queue.write { db in
            let active = try Int.fetchOne(db, sql: """
                SELECT COUNT(*) FROM jobs WHERE project_id = ? AND phase IN ('queued', 'starting', 'running')
                """, arguments: [job.projectID.uuidString]) ?? 0
            guard shared || active == 0 else { throw Failure.busy }
            if let continuedFrom {
                guard progress != nil, try String.fetchOne(db, sql: """
                    SELECT job_id FROM task_progress WHERE continued_from = ?
                    """, arguments: [continuedFrom.uuidString]) == nil else { throw Failure.conflict }
            }
            try Self.write(job, in: db)
            if let progress {
                try db.execute(sql: "INSERT INTO task_progress VALUES (?, ?, ?)",
                               arguments: [job.id.uuidString, continuedFrom?.uuidString, try Self.encode(progress)])
            }
        }
    }

    package func progress(for id: UUID) throws -> TaskProgress? {
        try queue.read { db in
            try Data.fetchOne(db, sql: "SELECT payload FROM task_progress WHERE job_id = ?", arguments: [id.uuidString])
                .map { try Self.decode(TaskProgress.self, $0) }
        }
    }

    package func save(_ progress: TaskProgress, for id: UUID) throws {
        try queue.write { db in
            try db.execute(sql: "UPDATE task_progress SET payload = ? WHERE job_id = ?",
                           arguments: [try Self.encode(progress), id.uuidString])
        }
    }

    package func continuation(of id: UUID) throws -> Job? {
        try queue.read { db in
            let data = try Data.fetchOne(db, sql: """
                SELECT jobs.payload FROM jobs JOIN task_progress ON jobs.id = task_progress.job_id
                WHERE task_progress.continued_from = ?
                """, arguments: [id.uuidString])
            return try data.map { try Self.decode(Job.self, $0) }
        }
    }

    package func save(_ job: Job) throws { try queue.write { try Self.write(job, in: $0) } }

    private static func write(_ value: Job, in db: Database) throws {
        try db.execute(sql: """
            INSERT INTO jobs(id, profile_id, scope, project_id, thread_id, turn_id, phase, updated_at, payload)
                VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?)
            ON CONFLICT(id) DO UPDATE SET thread_id = excluded.thread_id, turn_id = excluded.turn_id,
                phase = excluded.phase, updated_at = excluded.updated_at, payload = excluded.payload
            WHERE jobs.profile_id = excluded.profile_id AND jobs.scope = excluded.scope AND jobs.project_id = excluded.project_id
                AND (jobs.thread_id IS NULL OR jobs.thread_id = excluded.thread_id)
                AND (jobs.turn_id IS NULL OR jobs.turn_id = excluded.turn_id)
            """, arguments: [value.id.uuidString, value.profileID.uuidString, value.workspace, value.projectID.uuidString,
                              value.threadID, value.turnID, value.phase.rawValue, value.updatedAt.timeIntervalSince1970, try encode(value)])
        guard db.changesCount == 1 else { throw Failure.conflict }
        if value.turnID == nil, value.phase == .cancelled || value.phase == .interrupted {
            try db.execute(sql: "UPDATE task_progress SET continued_from = NULL WHERE job_id = ?",
                           arguments: [value.id.uuidString])
        }
    }

    package func recoverInterruptedJobs() throws {
        try queue.write { db in
            for job in try Self.jobs(in: db) where job.phase.holdsProject {
                try Self.write(job.transitioning(to: job.phase.mayHaveEffects ? .needsReview : .interrupted), in: db)
            }
        }
    }

    package func client(_ client: GatewayClient) throws {
        try queue.write {
            try $0.execute(sql: """
                INSERT INTO gateway_clients VALUES (?, ?, ?)
                ON CONFLICT(id) DO UPDATE SET payload = excluded.payload
                WHERE gateway_clients.profile_id = excluded.profile_id
                """, arguments: [client.id.uuidString, client.profileID.uuidString, try Self.encode(client)])
            guard $0.changesCount == 1 else { throw Failure.conflict }
        }
    }

    package func deleteClient(_ id: UUID) throws {
        try queue.write { try $0.execute(sql: "DELETE FROM gateway_clients WHERE id = ?", arguments: [id.uuidString]) }
    }

    package func record(_ sample: UsageSample, counter key: String? = nil) throws {
        try queue.write { db in
            var value = sample
            if let key, let input = sample.input, let output = sample.output {
                let last = try Row.fetchOne(db, sql: "SELECT input, output FROM counters WHERE key = ?", arguments: [key])
                let oldInput = last?["input"] as Int? ?? 0
                let oldOutput = last?["output"] as Int? ?? 0
                let nextInput = min(max(input, 0), 1_000_000_000)
                let nextOutput = min(max(output, 0), 1_000_000_000)
                value.input = max(0, nextInput - oldInput)
                value.output = max(0, nextOutput - oldOutput)
                guard value.input != 0 || value.output != 0 else { return }
                try db.execute(sql: "INSERT OR REPLACE INTO counters VALUES (?, ?, ?, ?)",
                               arguments: [key, max(nextInput, oldInput), max(nextOutput, oldOutput), sample.date.timeIntervalSince1970])
            }
            try db.execute(sql: """
                INSERT INTO usage_samples VALUES (?, ?, ?, ?, ?, ?, ?, ?)
                ON CONFLICT(id) DO UPDATE SET status = excluded.status, payload = excluded.payload
                  WHERE usage_samples.source = 'gateway' AND usage_samples.status IS NULL
                    AND usage_samples.profile_id = excluded.profile_id AND usage_samples.client_id = excluded.client_id
                """,
                           arguments: [value.id.uuidString, value.date.timeIntervalSince1970, value.source.rawValue,
                                       value.profileID.uuidString, value.clientID?.uuidString, value.model, value.status, try Self.encode(value)])
            if db.changesCount == 1 { try Self.countGatewayUsage(value, in: db) }
            try db.execute(sql: """
                DELETE FROM usage_samples WHERE rowid IN (SELECT rowid FROM usage_samples ORDER BY date DESC LIMIT -1 OFFSET 20000)
                """)
        }
    }

    static func countGatewayUsage(_ value: UsageSample, in db: Database) throws {
        guard value.source == .gateway, value.status != nil, let client = value.clientID else { return }
        let count = [value.input, value.output].compactMap { $0 }.reduce(0) { $0 + min(max(0, $1), 1_000_000_000) }
        guard count > 0 else { return }
        let start = Calendar.current.startOfDay(for: value.date).timeIntervalSince1970
        try db.execute(sql: """
            INSERT INTO gateway_daily_totals(client_id, day_start, tokens)
            SELECT ?, ?, ? WHERE EXISTS (SELECT 1 FROM gateway_clients WHERE id = ?)
            ON CONFLICT(client_id, day_start) DO UPDATE SET tokens = gateway_daily_totals.tokens + excluded.tokens
            """, arguments: [client.uuidString, start, count, client.uuidString])
    }

    package func dailyTokens(client: UUID, since: Date) throws -> Int {
        try queue.read { db in
            try Int.fetchOne(db, sql: "SELECT tokens FROM gateway_daily_totals WHERE client_id = ? AND day_start = ?",
                             arguments: [client.uuidString, since.timeIntervalSince1970]) ?? 0
        }
    }

    package func pendingOperationKey(_ name: String) throws -> String? {
        try queue.read { try String.fetchOne($0, sql: "SELECT idempotency_key FROM operations WHERE name = ?", arguments: [name]) }
    }

    package func operationKey(_ name: String) throws -> String {
        try queue.write { db in
            if let key = try String.fetchOne(db, sql: "SELECT idempotency_key FROM operations WHERE name = ?", arguments: [name]) {
                return key
            }
            let key = UUID().uuidString
            try db.execute(sql: "INSERT INTO operations VALUES (?, ?, ?)", arguments: [name, key, Date.now.timeIntervalSince1970])
            return key
        }
    }

    package func finishOperation(_ name: String) throws {
        try queue.write { try $0.execute(sql: "DELETE FROM operations WHERE name = ?", arguments: [name]) }
    }

    package func firstNotice(_ key: String) throws -> Bool {
        try queue.write {
            try $0.execute(sql: "INSERT OR IGNORE INTO notice_keys VALUES (?, ?)", arguments: [key, Date.now.timeIntervalSince1970])
            return $0.changesCount == 1
        }
    }

    package func prune(days: Int, clearLogs: Bool = false) throws {
        let time = Date.now.addingTimeInterval(-Double(days) * 86400).timeIntervalSince1970
        try queue.write { db in
            if clearLogs {
                try db.execute(sql: "DELETE FROM switch_events; DELETE FROM usage_samples;")
            } else {
                try db.execute(sql: "DELETE FROM switch_events WHERE date < ?", arguments: [time])
                try db.execute(sql: "DELETE FROM usage_samples WHERE date < ?", arguments: [time])
            }
            let previousDay = Calendar.current.startOfDay(for: .now).addingTimeInterval(-172800).timeIntervalSince1970
            try db.execute(sql: "DELETE FROM gateway_daily_totals WHERE day_start < ?", arguments: [previousDay])
            try db.execute(sql: "DELETE FROM notice_keys WHERE date < ?", arguments: [time])
            try db.execute(sql: "DELETE FROM quota_snapshots WHERE captured_at < ?", arguments: [time])
        }
    }

    package func view() throws -> WorkspaceView {
        try queue.read { db in
            let profiles = try Self.profiles(in: db)
            let targets = try Row.fetchAll(db, sql: "SELECT * FROM profile_targets").map { row in
                let target: String = row["target"]
                let context: String = row["context"]
                return (context.isEmpty ? target : target + ":" + context, Self.selection(from: row))
            }
            return WorkspaceView(
                profiles: profiles, projects: try Self.projects(in: db), snapshots: try Self.snapshots(in: db, profiles: profiles),
                targets: Dictionary(uniqueKeysWithValues: targets),
                jobs: try Self.models(Job.self, db: db, sql: "SELECT payload FROM jobs ORDER BY updated_at DESC LIMIT 500"),
                events: try Self.models(SwitchEvent.self, db: db, sql: "SELECT payload FROM switch_events ORDER BY date DESC LIMIT 1000"),
                samples: try Self.models(UsageSample.self, db: db, sql: "SELECT payload FROM usage_samples ORDER BY date DESC LIMIT 1000"),
                clients: try Self.models(GatewayClient.self, db: db, sql: "SELECT payload FROM gateway_clients ORDER BY id"),
                settings: try Self.settings(in: db)
            )
        }
    }

    package func check() throws {
        let ok = try queue.read {
            try String.fetchOne($0, sql: "PRAGMA quick_check") == "ok" && Row.fetchAll($0, sql: "PRAGMA foreign_key_check").isEmpty
        }
        guard ok else { throw Failure.integrity }
    }
}

extension Store {
    package func saveProfiles(_ values: [Profile]) throws {
        try queue.write { db in
            for value in values { try Self.write(value, in: db) }
        }
    }

    package func confirmedSnapshot(for profile: Profile) throws -> QuotaSnapshot? {
        try queue.read { db in
            let data = try Self.models(QuotaSnapshot.self, db: db, sql: """
                SELECT payload FROM quota_snapshots WHERE profile_id = ? AND scope = ?
                ORDER BY captured_at DESC, rowid DESC LIMIT 40
                """, arguments: [profile.id.uuidString, profile.scope ?? "unverified"])
            return data.first { $0.confirmed }
        }
    }
}
