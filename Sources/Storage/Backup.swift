import Domain
import Foundation
import GRDB

extension Store {
    package func backup() throws -> Backup {
        let view = try view()
        var settings = view.settings
        settings.executable = nil
        settings.proxyCA = nil
        settings.notifications = false
        return Backup(profiles: view.profiles, projects: view.projects,
                      targets: view.targets.compactMapValues(\.profileID), settings: settings)
    }

    package func restore(_ archive: Backup, conflict strategy: BackupConflict, dryRun: Bool) throws -> BackupReport {
        try queue.write { db in
            guard archive.format == 1, archive.profiles.count <= 1000, archive.projects.count <= 3000 else {
                throw Failure.incompatible
            }
            let profiles = try Self.profiles(in: db)
            let projects = try Self.projects(in: db)
            let profileByID = Dictionary(uniqueKeysWithValues: profiles.map { ($0.id, $0) })
            let projectByID = Dictionary(uniqueKeysWithValues: projects.map { ($0.id, $0) })
            let projectByPath = Dictionary(uniqueKeysWithValues: projects.map { ($0.path, $0.id) })
            var conflicts: [String] = []
            var errors: [String] = []
            let incomingProfiles = Set(archive.profiles.map(\.id))
            let incomingProjects = Set(archive.projects.map(\.id))
            let possibleProfiles = incomingProfiles.union(profileByID.keys)
            let possibleProjects = incomingProjects.union(projectByID.keys)
            if incomingProfiles.count != archive.profiles.count || incomingProjects.count != archive.projects.count ||
                Set(archive.projects.map(\.path)).count != archive.projects.count {
                errors.append("duplicateIDsOrPaths")
            }
            for item in archive.profiles {
                if let original = profileByID[item.id] {
                    conflicts.append("profile:" + item.id.uuidString)
                    if original.kind != item.kind { errors.append("profileKind:" + item.id.uuidString) }
                }
                if item.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || item.name.count > 100 ||
                    item.tags.count > 30 || item.tags.contains(where: { $0.isEmpty || $0.count > 50 }) || item.group.count > 100 {
                    errors.append("profileMetadata:" + item.id.uuidString)
                }
                if let api = item.api,
                   (item.kind == .chatGPT || api.endpoint.scheme != "https" || api.endpoint.user != nil ||
                    api.endpoint.password != nil || api.endpoint.query != nil || api.endpoint.fragment != nil ||
                    (item.kind == .openAI && api.endpoint.absoluteString != "https://api.openai.com/v1")) {
                    errors.append("apiEndpoint:" + item.id.uuidString)
                }
            }
            for item in archive.projects {
                if projectByID[item.id] != nil { conflicts.append("project:" + item.id.uuidString) }
                if let id = projectByPath[item.path], id != item.id { errors.append("pathInUse:" + item.id.uuidString) }
                if let old = projectByID[item.id], old.path != item.path { errors.append("changedPath:" + item.id.uuidString) }
                if !item.path.hasPrefix("/") || item.path.utf8.count > 4096 || item.name.isEmpty || item.name.count > 200 ||
                    (SecureFiles.canonicalPath(item.path, allowMissingLeaf: true) ??
                     URL(fileURLWithPath: item.path).standardizedFileURL.path) != item.path ||
                    [item.profileID, item.backupProfileID].compactMap({ $0 }).contains(where: { !possibleProfiles.contains($0) }) {
                    errors.append("projectBinding:" + item.id.uuidString)
                }
            }
            for (key, id) in archive.targets {
                if Self.targetParts(key, possible: possibleProjects) == nil || !possibleProfiles.contains(id) {
                    errors.append("target:" + key)
                }
            }
            if !(1...100).contains(archive.settings.warningPercent) || !(1...365).contains(archive.settings.retentionDays) ||
                !(1024...65535).contains(archive.settings.port) ||
                archive.settings.quietHours.contains(where: { !(0...23).contains($0) }) ||
                archive.settings.rules.count > 100 || !Self.validProxy(archive.settings) {
                errors.append("settings")
            }
            for rule in archive.settings.rules where !possibleProjects.contains(rule.projectID) ||
                !Set(rule.priority).isSubset(of: possibleProfiles) || ![.embedded, .cli].contains(rule.target) {
                errors.append("rule:" + rule.id.uuidString)
            }
            var report = BackupReport(profiles: archive.profiles.count, projects: archive.projects.count,
                                      conflicts: conflicts.sorted(), errors: errors.sorted(), applied: false)
            guard !dryRun, errors.isEmpty, strategy != .fail || conflicts.isEmpty else { return report }
            for item in archive.profiles {
                if let old = profileByID[item.id] {
                    guard strategy == .replace else { continue }
                    var metadata = old
                    metadata.name = item.name
                    metadata.group = item.group
                    metadata.color = item.color
                    metadata.tags = item.tags
                    metadata.pinned = item.pinned
                    metadata.monitoring = item.monitoring
                    try Self.write(metadata, in: db)
                } else {
                    try Self.write(item.portable(), in: db)
                }
            }
            for item in archive.projects where projectByID[item.id] == nil || strategy == .replace {
                try Self.write(item, in: db)
            }
            let current = try Self.settings(in: db)
            for (key, id) in archive.targets {
                guard let (target, project) = Self.targetParts(key, possible: possibleProjects) else { continue }
                let context = project?.uuidString ?? ""
                let generation = try Int.fetchOne(db, sql: "SELECT generation FROM profile_targets WHERE target = ? AND context = ?",
                                                  arguments: [target.rawValue, context])
                if generation == nil || strategy == .replace {
                    try Self.write(Selection(profileID: id, generation: (generation ?? 0) + 1, changedAt: .now),
                                   target: target, projectID: project, in: db)
                }
            }
            var preferences = archive.settings
            preferences.executable = current.executable
            preferences.proxyCA = current.proxyCA
            preferences.notifications = current.notifications
            preferences.experimentalWorkspaces = false
            try Self.setting(preferences, key: "preferences", in: db)
            report.applied = true
            return report
        }
    }

    private static func targetParts(_ key: String, possible: Set<UUID>) -> (Target, UUID?)? {
        let parts = key.split(separator: ":", omittingEmptySubsequences: false)
        guard let first = parts.first, let target = Target(rawValue: String(first)) else { return nil }
        if parts.count == 1 { return (target, nil) }
        guard parts.count == 2, let id = UUID(uuidString: String(parts[1])), possible.contains(id) else { return nil }
        return (target, id)
    }
}
