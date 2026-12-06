import Foundation

package enum ModelCapability: String, Codable, CaseIterable, Sendable {
    case streaming, tools, structuredOutput, multimodal, imageGeneration
}

package struct ModelPrice: Codable, Equatable, Sendable {
    package let inputUSDPerMillion: Double
    package let outputUSDPerMillion: Double
    package let source: String
    package let date: String

    package init(inputUSDPerMillion: Double, outputUSDPerMillion: Double, source: String, date: String) {
        self.inputUSDPerMillion = inputUSDPerMillion
        self.outputUSDPerMillion = outputUSDPerMillion
        self.source = source
        self.date = date
    }

    var comparisonPrice: Double { inputUSDPerMillion + outputUSDPerMillion }

    var valid: Bool {
        guard [inputUSDPerMillion, outputUSDPerMillion].allSatisfy({ (0...100_000).contains($0) }),
              !source.isEmpty, source.utf8.count <= 200,
              source.rangeOfCharacter(from: .controlCharacters) == nil,
              date.wholeMatch(of: /[0-9]{4}-[0-9]{2}-[0-9]{2}/) != nil else { return false }
        let parser = DateFormatter()
        parser.locale = Locale(identifier: "en_US_POSIX")
        parser.timeZone = TimeZone(secondsFromGMT: 0)
        parser.dateFormat = "yyyy-MM-dd"
        guard let day = parser.date(from: date) else { return false }
        return parser.string(from: day) == date
    }

    package func estimate(input: Int?, output: Int?) -> UsageEstimate? {
        guard let input, let output, input >= 0, output >= 0 else { return nil }
        let amount = (Double(input) * inputUSDPerMillion + Double(output) * outputUSDPerMillion) / 1_000_000
        return UsageEstimate(usd: amount, source: source, date: date)
    }
}

package struct UsageEstimate: Codable, Equatable, Sendable {
    package let usd: Double
    package let source: String
    package let date: String
}

package struct ModelRouteRule: Codable, Equatable, Identifiable, Sendable {
    package enum Mode: String, Codable, CaseIterable, Sendable { case ordered, lowerPrice }
    package let id: UUID
    package var pattern: String
    package var candidates: [String]
    package var mode: Mode

    package init(id: UUID = UUID(), pattern: String, candidates: [String], mode: Mode = .ordered) {
        self.id = id
        self.pattern = pattern
        self.candidates = candidates
        self.mode = mode
    }

    func matches(_ name: String) -> Bool {
        pattern.hasSuffix("*") ? name.hasPrefix(pattern.dropLast()) : name == pattern
    }
}

package struct ModelRouting: Codable, Equatable, Sendable {
    package var rules: [ModelRouteRule]
    package var capabilities: [String: Set<ModelCapability>]
    package var prices: [String: ModelPrice]

    package init(rules: [ModelRouteRule] = [], capabilities: [String: Set<ModelCapability>] = [:],
                 prices: [String: ModelPrice] = [:]) {
        self.rules = rules
        self.capabilities = capabilities
        self.prices = prices
    }

    package func validate(models: [String]) throws {
        let catalog = Set(models)
        guard rules.count <= 50, capabilities.count <= 250, prices.count <= 250,
              Set(rules.map(\.id)).count == rules.count, Set(rules.map(\.pattern)).count == rules.count,
              Set(capabilities.keys).isSubset(of: catalog), Set(prices.keys).isSubset(of: catalog),
              prices.values.allSatisfy(\.valid) else { throw Failure.invalidInput }
        for rule in rules {
            let prefix = rule.pattern.hasSuffix("*") ? String(rule.pattern.dropLast()) : rule.pattern
            guard ModelRoute.validName(prefix),
                  (1...20).contains(rule.candidates.count), Set(rule.candidates).count == rule.candidates.count,
                  Set(rule.candidates).isSubset(of: catalog) else { throw Failure.invalidInput }
        }
        // Every price comparison must have the same unit and complete pricing inputs.
        for rule in rules where rule.mode == .lowerPrice {
            guard rule.candidates.allSatisfy({ prices[$0] != nil }) else { throw Failure.invalidInput }
        }
    }
}

package struct ModelRoute: Equatable, Sendable {
    package enum Source: Equatable, Sendable { case direct, alias, rule(UUID) }
    package let model: String
    package let source: Source

    package static func validName(_ value: String) -> Bool {
        !value.isEmpty && value.utf8.count <= 180 && value.utf8.allSatisfy {
            (48...57).contains($0) || (65...90).contains($0) || (97...122).contains($0) || [45, 46, 58, 95].contains($0)
        }
    }

    package static func resolve(_ requested: String, profile: APIProfile, clientModels: [String],
                                requirements: Set<ModelCapability> = []) throws -> Self {
        guard validName(requested) else { throw Failure.invalidInput }
        let allowed = Set(profile.models).intersection(clientModels)
        if let model = profile.aliases[requested] {
            guard allowed.contains(model) else { throw Failure.forbidden }
            return Self(model: model, source: .alias)
        }
        if let routing = profile.routing, let rule = routing.rules.first(where: { $0.matches(requested) }) {
            let eligible = rule.candidates.filter { model in
                allowed.contains(model) && requirements.isSubset(of: routing.capabilities[model] ?? [])
            }
            guard !eligible.isEmpty else { throw Failure.unsupported }
            let target: String
            if rule.mode == .lowerPrice {
                // Use listed order as the tiebreaker. The comparison is USD per million input plus output tokens.
                guard let low = eligible.enumerated().min(by: { a, b in
                    let first = routing.prices[a.element]?.comparisonPrice ?? .infinity
                    let second = routing.prices[b.element]?.comparisonPrice ?? .infinity
                    return first == second ? a.offset < b.offset : first < second
                }), routing.prices[low.element] != nil else { throw Failure.unsupported }
                target = low.element
            } else {
                target = eligible[0]
            }
            return Self(model: target, source: .rule(rule.id))
        }
        guard allowed.contains(requested) else { throw Failure.forbidden }
        return Self(model: requested, source: .direct)
    }
}
