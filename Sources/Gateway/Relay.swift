import AsyncHTTPClient
import Domain
import Foundation
import NIOCore
import NIOHTTP1

struct APIRequest {
    let suffix: String
    let model: String
    let payload: [String: JSON]
    let stream: Bool
    let providerHeaders: HTTPHeaders

    static func parse(path: String, body: Data, headers: HTTPHeaders, route: GatewayRoute) throws -> Self {
        guard var fields = try? Codec.decoder().decode(JSON.self, from: body).object else {
            throw APIError(code: 400, message: "Expected a JSON object")
        }
        let profile = route.upstream.profile
        var suffix: String
        var requested = fields["model"]?.string
        let stream: Bool
        switch (profile.adapter, path) {
        case (.openAI, "/v1/responses"):
            suffix = "/responses"
            stream = fields["stream"]?.bool == true
            guard fields["background"]?.bool != true, fields["conversation"] == nil else {
                throw APIError(code: 400, message: "Background execution and shared hosted conversations are unavailable")
            }
        case (.openAI, "/v1/chat/completions"):
            suffix = "/chat/completions"
            stream = fields["stream"]?.bool == true
        case (.openAI, "/v1/images/generations"):
            suffix = "/images/generations"
            stream = fields["stream"]?.bool == true
        case (.anthropic, "/v1/messages"), (.anthropic, "/v1/messages?beta=true"):
            suffix = String(path.dropFirst("/v1".count))
            stream = fields["stream"]?.bool == true
        case (.anthropic, "/v1/messages/count_tokens"), (.anthropic, "/v1/messages/count_tokens?beta=true"):
            suffix = String(path.dropFirst("/v1".count))
            stream = false
        case (.gemini, _) where path.hasPrefix("/v1beta/models/"):
            let parts = path.dropFirst("/v1beta/models/".count).split(separator: ":", maxSplits: 1)
            guard parts.count == 2, ["generateContent", "streamGenerateContent?alt=sse"].contains(String(parts[1])) else {
                throw APIError(code: 404, message: "Adapter route is unavailable")
            }
            requested = String(parts[0])
            suffix = ":" + String(parts[1])
            stream = parts[1] == "streamGenerateContent?alt=sse"
        default: throw APIError(code: 404, message: "Adapter route is unavailable")
        }
        guard let requested, Upstream.validModel(requested) else { throw APIError(code: 400, message: "A model is required") }
        let resolved: String
        do {
            resolved = try ModelRoute.resolve(requested, profile: profile, clientModels: route.client.models,
                                              requirements: capabilities(path, fields: fields, stream: stream)).model
        } catch Failure.unsupported {
            throw APIError(code: 422, message: "No eligible model satisfies the configured rule and required capabilities")
        } catch {
            throw APIError(code: 403, message: "The model is outside this client's allowed project")
        }
        if profile.adapter == .gemini { suffix = "/models/" + resolved + suffix }
        else { fields["model"] = .string(resolved) }
        let providerHeaders = profile.adapter == .anthropic ? try anthropicHeaders(headers) : HTTPHeaders()
        return Self(suffix: suffix, model: resolved, payload: fields, stream: stream, providerHeaders: providerHeaders)
    }

    private static func anthropicHeaders(_ headers: HTTPHeaders) throws -> HTTPHeaders {
        let versions = headers["anthropic-version"]
        let betas = headers["anthropic-beta"]
        guard versions.count <= 1, versions.allSatisfy({ $0.wholeMatch(of: /[0-9]{4}-[0-9]{2}-[0-9]{2}/) != nil }),
              betas.count <= 16, betas.reduce(0, { $0 + $1.utf8.count }) <= 2048,
              betas.allSatisfy({ $0.wholeMatch(of: /[a-zA-Z0-9_,. \-]+/) != nil }) else {
            throw APIError(code: 400, message: "Invalid Anthropic version or beta header")
        }
        return HTTPHeaders(versions.map { ("anthropic-version", $0) } + betas.map { ("anthropic-beta", $0) })
    }

    private static func capabilities(_ path: String, fields: [String: JSON], stream: Bool) -> Set<ModelCapability> {
        var result: Set<ModelCapability> = stream ? [.streaming] : []
        if path == "/v1/images/generations" { result.insert(.imageGeneration) }
        if fields["tools"] != nil || fields["tool_choice"] != nil || fields["toolConfig"] != nil { result.insert(.tools) }
        if fields["response_format"] != nil || (fields["text"] ?? .null)["format"] != .null ||
            (fields["generationConfig"] ?? .null)["responseSchema"] != .null {
            result.insert(.structuredOutput)
        }
        if fields.values.contains(where: { media($0, depth: 0) }) { result.insert(.multimodal) }
        return result
    }

    private static func media(_ field: JSON, depth: Int) -> Bool {
        guard depth < 16 else { return true }
        if let object = field.object {
            if object.keys.contains(where: { ["image_url", "inlineData", "fileData", "input_audio", "file_id"].contains($0) }) { return true }
            if ["image", "input_image", "input_file", "audio", "video", "document"].contains(field["type"].string ?? "") { return true }
            return object.values.contains { media($0, depth: depth + 1) }
        }
        return field.array?.contains { media($0, depth: depth + 1) } ?? false
    }

}

struct ResponseMetrics {
    private var line = Data()
    private var body = Data()
    var input: Int?
    var output: Int?
    var responseID: String?
    var droppedMetadata = false

    mutating func add(_ data: Data, stream: Bool, limit: Int = 1_048_576) {
        if stream {
            line.append(data)
            while let newline = line.firstIndex(of: 10) {
                let previous = line.prefix(upTo: newline)
                line.removeSubrange(...newline)
                if previous.starts(with: Data("data:".utf8)) {
                    parse(Data(previous.dropFirst(5)))
                }
            }
            if line.count > limit { line.removeAll(keepingCapacity: true) }
        } else if body.count + data.count <= limit, !droppedMetadata {
            body.append(data)
        } else {
            body.removeAll(keepingCapacity: false)
            droppedMetadata = true
        }
    }

    mutating func finish(stream: Bool) {
        if !stream, !droppedMetadata { parse(body) }
        body = Data()
        line = Data()
    }

    private mutating func parse(_ data: Data) {
        guard let json = try? Codec.decoder().decode(JSON.self, from: data) else { return }
        let usage = json["response"]["usage"].object ?? json["usage"].object ?? json["usageMetadata"].object ?? [:]
        let inCount = usage["input_tokens"]?.int ?? usage["prompt_tokens"]?.int ?? usage["promptTokenCount"]?.int
        let outCount = usage["output_tokens"]?.int ?? usage["completion_tokens"]?.int ?? usage["candidatesTokenCount"]?.int
        if let inCount { input = min(max(inCount, 0), 1_000_000_000) }
        if let outCount { output = min(max(outCount, 0), 1_000_000_000) }
        if json["type"].string == "response.completed" { responseID = json["response"]["id"].string }
        if json["object"].string == "response", json["status"].string == "completed" { responseID = json["id"].string }
    }
}

struct SecretRedactor {
    private let secrets: [Data]
    private var pending = Data()

    init(_ secrets: [String]) {
        let forms = secrets.filter { !$0.isEmpty }.flatMap { value -> [Data] in
            let raw = Data(value.utf8)
            guard let quoted = try? JSONEncoder().encode(value), quoted.count >= 2 else { return [raw] }
            return [raw, Data(quoted.dropFirst().dropLast())]
        }
        self.secrets = Array(Set(forms))
    }

    mutating func accept(_ chunk: Data, final: Bool = false) -> Data {
        pending.append(chunk)
        var output = Data()
        while let range = secrets.compactMap({ pending.range(of: $0) }).min(by: { $0.lowerBound < $1.lowerBound }) {
            output.append(pending.prefix(upTo: range.lowerBound))
            output.append(Data("[redacted]".utf8))
            pending.removeSubrange(..<range.upperBound)
        }
        var keep = 0
        if !final {
            for secret in secrets {
                let count = min(pending.count, secret.count - 1)
                if count <= keep { continue }
                for length in stride(from: count, through: keep + 1, by: -1) where pending.suffix(length).elementsEqual(secret.prefix(length)) {
                    keep = length
                    break
                }
            }
        }
        output.append(pending.dropLast(keep))
        pending = Data(pending.suffix(keep))
        return output
    }
}

extension Upstream {
    func request(_ suffix: String, body: [String: JSON]? = nil, streaming: Bool = false,
                 providerHeaders: HTTPHeaders = HTTPHeaders()) throws -> HTTPClientRequest {
        let base = profile.endpoint.absoluteString.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        var request = HTTPClientRequest(url: base + suffix)
        request.method = body == nil ? .GET : .POST
        switch profile.adapter {
        case .openAI:
            request.headers.add(name: "authorization", value: "Bearer " + key)
            if let project = profile.project { request.headers.add(name: "openai-project", value: project) }
        case .anthropic:
            request.headers.add(name: "x-api-key", value: key)
            request.headers.add(name: "anthropic-version", value: providerHeaders["anthropic-version"].first ?? "2023-06-01")
            for beta in providerHeaders["anthropic-beta"] { request.headers.add(name: "anthropic-beta", value: beta) }
        case .gemini: request.headers.add(name: "x-goog-api-key", value: key)
        }
        request.headers.add(name: "accept-encoding", value: "identity")
        request.headers.add(name: "accept", value: streaming ? "text/event-stream" : "application/json")
        if let body {
            request.headers.add(name: "content-type", value: "application/json")
            request.body = .bytes(ByteBuffer(bytes: try Codec.encoder().encode(body)))
        }
        return request
    }
}
