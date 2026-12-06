import Foundation

package enum UsageCSV {
    package static func render(_ samples: [UsageSample]) -> String {
        let format = ISO8601DateFormatter()
        let header = "request_id,timestamp,source,profile_id,client_id,model,input_tokens,output_tokens,latency_ms,status,first_output_ms,estimated_usd,price_source,price_date,transport_outcome"
        let lines = samples.map { entry in
            let identifiers = [entry.id.uuidString, format.string(from: entry.date), entry.source.rawValue,
                               entry.profileID.uuidString, entry.clientID?.uuidString ?? "", quote(entry.model)]
            let counts = [entry.input, entry.output, entry.latencyMs, entry.status, entry.firstOutputMs].map {
                $0.map(String.init) ?? ""
            }
            let cost = entry.estimatedCost.map { [String($0.usd), quote($0.source), quote($0.date)] } ?? ["", "", ""]
            return (identifiers + counts + cost + [entry.transportOutcome?.rawValue ?? ""]).joined(separator: ",")
        }
        return ([header] + lines).joined(separator: "\n") + "\n"
    }

    private static func quote(_ field: String?) -> String {
        guard var field else { return "" }
        if let first = field.first, "=+-@\t\r".contains(first) { field = "'" + field }
        return "\"" + field.replacingOccurrences(of: "\"", with: "\"\"") + "\""
    }
}
