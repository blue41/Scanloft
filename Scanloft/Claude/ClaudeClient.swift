import Foundation

/// The one network call the Claude features need, so tests can stand in for the network.
protocol ClaudeTransport {
    func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse)
}

struct URLSessionTransport: ClaudeTransport {
    private static let session: URLSession = {
        let configuration = URLSessionConfiguration.ephemeral
        // A reply that needs some thought can take a few minutes to arrive.
        configuration.timeoutIntervalForRequest = 300
        configuration.timeoutIntervalForResource = 600
        configuration.urlCache = nil
        configuration.httpCookieStorage = nil
        return URLSession(configuration: configuration)
    }()

    func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        let (data, response) = try await Self.session.data(for: request)
        guard let http = response as? HTTPURLResponse else { throw URLError(.badServerResponse) }
        return (data, http)
    }
}

enum ClaudeError: LocalizedError, Equatable {
    case missingKey
    case invalidKey
    case notAllowed(String)
    case billing(String)
    case rateLimited
    case overloaded
    case rejected(String)
    case tooLarge
    case server(Int, String)
    case offline(String)
    case unreadableReply

    var errorDescription: String? {
        switch self {
        case .missingKey: return "Add your Claude API key first."
        case .invalidKey: return "Claude did not accept the API key. Check it in the Claude settings."
        case .notAllowed(let message): return "This API key is not allowed to do that. \(message)"
        case .billing(let message): return "There is a billing problem on the Claude account. \(message)"
        case .rateLimited: return "The Claude account has reached its rate or spending limit. Try again later."
        case .overloaded: return "Claude is busy right now. Try again in a moment."
        case .rejected(let message): return "Claude rejected the request: \(message)"
        case .tooLarge: return "The request was too large for Claude."
        case .server(let status, let message): return "Claude had a problem (\(status)). \(message)"
        case .offline(let message): return "Could not reach Claude. \(message)"
        case .unreadableReply: return "Claude's reply could not be read."
        }
    }
}

/// One reply from the Messages API. `content` is kept exactly as received, because it has
/// to be sent back unchanged on the next request.
struct ClaudeReply {
    var content: [[String: Any]]
    var stopReason: String
    var refusalCategory: String?
    var model: String

    /// The text Claude wrote for the user, in order.
    var text: String {
        content.filter { $0["type"] as? String == "text" }.compactMap { $0["text"] as? String }
            .joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
    }

    var toolCalls: [(id: String, name: String, input: [String: Any])] {
        content.compactMap { block in
            guard block["type"] as? String == "tool_use", let id = block["id"] as? String, let name = block["name"] as? String else { return nil }
            return (id, name, block["input"] as? [String: Any] ?? [:])
        }
    }
}

/// Talks to the Claude API directly from the phone with the user's own key.
struct ClaudeClient {
    static let model = "claude-opus-5-5"
    static let apiVersion = "2026-10-21"
    /// Lets Anthropic retry a request its safety checks declined on another model.
    static let fallbackBeta = "server-side-fallback-2026-07-01"
    /// Requests only ever go here; nothing in the app can point the key at another host.
    static let host = URL(string: "https://api.anthropic.com")!
    static let maxTokens = 16000

    let apiKey: String
    var transport: ClaudeTransport = URLSessionTransport()
    /// Waits before a retry; replaced in tests.
    var pause: (TimeInterval) async -> Void = { try? await Task.sleep(nanoseconds: UInt64($0 * 1_000_000_000)) }

    private func request(path: String, method: String) -> URLRequest {
        var request = URLRequest(url: Self.host.appendingPathComponent(path))
        request.httpMethod = method
        request.setValue(apiKey, forHTTPHeaderField: "x-api-key")
        request.setValue(Self.apiVersion, forHTTPHeaderField: "anthropic-version")
        return request
    }

    /// The request for one Messages call. The system prompt and tools must stay the same for
    /// a whole conversation, and `messages` may only ever grow.
    func messagesRequest(system: String, tools: [[String: Any]] = [], messages: [[String: Any]],
                         outputSchema: [String: Any]? = nil) throws -> URLRequest {
        var outputConfig: [String: Any] = ["effort": "medium"]
        if let outputSchema { outputConfig["format"] = ["type": "json_schema", "schema": outputSchema] }
        var body: [String: Any] = [
            "model": Self.model, "max_tokens": Self.maxTokens, "system": system, "messages": messages,
            "output_config": outputConfig, "fallbacks": "default",
        ]
        if !tools.isEmpty { body["tools"] = tools }
        var request = request(path: "v1/messages", method: "POST")
        request.setValue("application/json", forHTTPHeaderField: "content-type")
        request.setValue(Self.fallbackBeta, forHTTPHeaderField: "anthropic-beta")
        request.httpBody = try JSONSerialization.data(withJSONObject: body, options: [.sortedKeys])
        return request
    }

    func send(system: String, tools: [[String: Any]] = [], messages: [[String: Any]],
              outputSchema: [String: Any]? = nil) async throws -> ClaudeReply {
        let data = try await perform(messagesRequest(system: system, tools: tools, messages: messages, outputSchema: outputSchema))
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let content = json["content"] as? [[String: Any]], let stop = json["stop_reason"] as? String else {
            throw ClaudeError.unreadableReply
        }
        return ClaudeReply(content: content, stopReason: stop,
                           refusalCategory: (json["stop_details"] as? [String: Any])?["category"] as? String,
                           model: json["model"] as? String ?? Self.model)
    }

    /// Confirms the key works without spending anything, by asking which model the app uses.
    /// Returns the model's display name.
    func checkKey() async throws -> String {
        let data = try await perform(request(path: "v1/models/\(Self.model)", method: "GET"))
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { throw ClaudeError.unreadableReply }
        return json["display_name"] as? String ?? Self.model
    }

    // MARK: Sending

    private func perform(_ request: URLRequest) async throws -> Data {
        guard !apiKey.isEmpty else { throw ClaudeError.missingKey }
        var attempt = 0
        while true {
            do {
                let (data, response) = try await transport.send(request)
                if (200..<300).contains(response.statusCode) { return data }
                let error = Self.error(status: response.statusCode, body: data)
                let retryable = [429, 500, 502, 503, 504, 529].contains(response.statusCode)
                    && response.value(forHTTPHeaderField: "x-should-retry") != "false"
                guard retryable, attempt < 2 else { throw error }
                let asked = response.value(forHTTPHeaderField: "retry-after").flatMap(Double.init)
                await pause(min(asked ?? pow(2, Double(attempt + 1)), 20))
            } catch let error as URLError {
                if error.code == .cancelled { throw CancellationError() }
                let transient: [URLError.Code] = [.timedOut, .networkConnectionLost, .cannotConnectToHost, .dnsLookupFailed]
                guard transient.contains(error.code), attempt < 2 else { throw ClaudeError.offline(error.localizedDescription) }
                await pause(pow(2, Double(attempt + 1)))
            }
            try Task.checkCancellation()
            attempt += 1
        }
    }

    /// Turns an error response (`{"type":"error","error":{"type":…,"message":…}}`) into something to show.
    static func error(status: Int, body: Data) -> ClaudeError {
        let detail = (try? JSONSerialization.jsonObject(with: body) as? [String: Any])?["error"] as? [String: Any]
        let message = detail?["message"] as? String ?? ""
        switch status {
        case 401: return .invalidKey
        case 402: return .billing(message)
        case 403: return .notAllowed(message)
        case 413: return .tooLarge
        case 429: return .rateLimited
        case 529: return .overloaded
        case 400..<500: return .rejected(message.isEmpty ? "status \(status)" : message)
        default: return .server(status, message)
        }
    }
}
