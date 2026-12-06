import Foundation

package enum DemoScenario: String, CaseIterable, Identifiable, Sendable {
    case nearLimit, exhausted, recovered, signIn
    package var id: String { rawValue }
}

package enum Demo {
    package static let personal = UUID(uuid: (0x01, 0, 0, 0, 0, 0, 0x40, 0, 0x80, 0, 0, 0, 0, 0, 0, 1))
    package static let studio = UUID(uuid: (0x01, 0, 0, 0, 0, 0, 0x40, 0, 0x80, 0, 0, 0, 0, 0, 0, 2))
    package static let research = UUID(uuid: (0x01, 0, 0, 0, 0, 0, 0x40, 0, 0x80, 0, 0, 0, 0, 0, 0, 3))
    package static let project = UUID(uuid: (0x02, 0, 0, 0, 0, 0, 0x40, 0, 0x80, 0, 0, 0, 0, 0, 0, 1))

    package static func view(_ scenario: DemoScenario, now: Date, count: Int = 3) -> WorkspaceView {
        var a = Profile(id: personal, name: "Personal", kind: .chatGPT, createdAt: now)
        a.identity = Identity(email: "alex@example.test", userID: "demo-user", accountID: "demo-personal", workspace: "Personal workspace", plan: "Plus")
        a.authorization = scenario == .signIn ? .needsLogin : .connected
        a.pinned = true
        a.tags = ["Personal"]
        a.availability = .ready
        var b = Profile(id: studio, name: "Product Studio", kind: .chatGPT, createdAt: now)
        b.identity = Identity(email: "alex@studio.example.test", userID: "demo-studio-user", accountID: "demo-studio",
                              workspace: "Product Studio", plan: "Business")
        b.authorization = .connected
        b.availability = .ready
        b.color = "teal"
        b.tags = ["Work"]
        b.group = "Studio"
        var c = Profile(id: research, name: "Research Lab", kind: .chatGPT, createdAt: now)
        c.identity = Identity(email: "lab@example.test", userID: "demo-lab-user", accountID: "demo-lab", workspace: "Research Lab", plan: "Pro")
        c.authorization = .connected
        c.availability = .ready
        c.color = "rose"
        c.tags = ["Research"]
        let personalUse: Double = switch scenario {
        case .nearLimit: 86
        case .exhausted: 100
        case .recovered: 12
        case .signIn: 86
        }
        let profiles = [a, b, c] + (3..<max(3, min(count, 100))).map { offset in
            var profile = Profile(name: "Workspace " + String(offset + 1), kind: .chatGPT, createdAt: now)
            profile.identity = Identity(email: "demo\(offset)@example.test", userID: "demo-\(offset)", accountID: "demo-\(offset)",
                                        workspace: "Workspace " + String(offset + 1), plan: offset % 2 == 0 ? "Business" : "Pro")
            profile.authorization = .connected
            profile.availability = .ready
            profile.color = ["indigo", "rose", "teal", "amber", "slate"][offset % 5]
            return profile
        }
        var snapshots: [UUID: QuotaSnapshot] = [:]
        for (index, profile) in profiles.enumerated() {
            if index == 0 && scenario == .signIn { continue }
            let primary = index == 0 ? personalUse : Double((index * 23 + 15) % 87)
            let secondary = [41.0, 18, 30][index % 3]
            var pools = [QuotaPool(id: "codex", name: "Codex", windows: [
                QuotaWindow(.primary, used: primary, minutes: 300, resetsAt: now.addingTimeInterval(Double(2880 + index * 1590))),
                QuotaWindow(.secondary, used: secondary, minutes: 10080, resetsAt: now.addingTimeInterval(Double(130000 + index * 800)))
            ], reached: index == 0 && scenario == .exhausted ? "rate_limit_reached" : nil)]
            if index == 1 {
                pools.append(QuotaPool(id: "review", name: "Code review", windows: [
                    QuotaWindow(.primary, used: 26, minutes: 90, resetsAt: now.addingTimeInterval(4850))
                ]))
            }
            snapshots[profile.id] = QuotaSnapshot(profileID: profile.id, scope: profile.scope ?? "", capturedAt: now,
                                                 source: .demonstration, pools: pools, confirmed: true,
                                                 ordinaryUsageAllowed: index == 0 && scenario == .exhausted ? false : true,
                                                 resetCredits: index == 0 ? 1 : nil)
        }
        var sampleProject = Project(id: project, name: "Studio Website", path: "/Demo/Studio Website")
        sampleProject.pinned = true
        sampleProject.lastOpened = now.addingTimeInterval(-2400)
        let web = Project(name: "API Handbook", path: "/Demo/API Handbook", profileID: b.id)
        let sources = (0..<18).map { offset in
            UsageSample(date: now.addingTimeInterval(-Double(offset * 3600)), source: .appServer,
                        profileID: offset % 2 == 0 ? b.id : a.id, model: "Codex",
                        input: 910 + (offset * 673) % 4200, output: 250 + (offset * 311) % 1400)
        }
        var settings = Settings()
        settings.rules = [Rule(mode: .separateWork, target: .embedded, projectID: project, priority: [b.id, c.id])]
        let event = SwitchEvent(date: now.addingTimeInterval(-900), target: .embedded, previousID: b.id,
                                profileID: a.id, reason: .manual)
        return WorkspaceView(profiles: profiles, projects: [sampleProject, web], snapshots: snapshots,
                             targets: [Target.embedded.rawValue: Selection(profileID: a.id, previousID: b.id),
                                       Target.cli.rawValue: Selection(profileID: b.id)],
                             events: [event], samples: sources, settings: settings)
    }

    package static func decision() -> RuleDecision {
        let data = view(.exhausted, now: .now)
        return RuleDecision.evaluate(data.settings.rules[0], origin: data.profiles[0],
                                     project: data.projects[0], profiles: data.profiles, snapshots: data.snapshots)
    }
}
