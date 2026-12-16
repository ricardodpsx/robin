import Foundation

/// Minimal streaming Messages API client (raw HTTP — there is no official Swift SDK).
/// Rebuilds the assistant's content blocks from the stream so the conversation can be
/// replayed unchanged on the next turn (required to keep thinking blocks valid).
@MainActor
final class ClaudeClient {
    enum Event { case text(String), reset }

    struct Reply {
        var content: [[String: Any]]    // assistant blocks, ready to append to `messages`
        var stopReason: String?
        var contextTokens: Int          // input + cache read + cache write for this request
        var cacheReadTokens: Int
    }

    enum Failure: LocalizedError {
        case http(Int, String), api(String)
        var errorDescription: String? {
            switch self {
            case .http(let code, let body): return "HTTP \(code): \(body.prefix(200))"
            case .api(let msg): return msg
            }
        }
    }

    private let config: Config
    /// Fast mode, switchable at runtime (setup window). Only used on models that support it.
    var fast: Bool
    private var useFast: Bool { fast && config.supportsFast }

    init(config: Config) {
        self.config = config
        fast = config.fast
    }

    private func betas(fast: Bool) -> String? {
        let b = (config.supportsFallbacks ? ["server-side-fallback-2026-07-01"] : []) + (fast ? ["fast-mode-2026-02-01"] : [])
        return b.isEmpty ? nil : b.joined(separator: ",")
    }

    /// Fast mode has its own rate limit; on a 429 we retry at standard speed.
    private var fastBackoffUntil = Date.distantPast

    func send(system: [[String: Any]], messages: [[String: Any]], onEvent: (Event) -> Void) async throws -> Reply {
        let fast = useFast && Date() > fastBackoffUntil
        do {
            return try await send(system: system, messages: messages, fast: fast, onEvent: onEvent)
        } catch Failure.http(429, _) where fast {
            fastBackoffUntil = Date().addingTimeInterval(60)
            return try await send(system: system, messages: messages, fast: false, onEvent: onEvent)
        }
    }

    private func send(system: [[String: Any]], messages: [[String: Any]], fast: Bool,
                      onEvent: (Event) -> Void) async throws -> Reply {
        var body: [String: Any] = [
            "model": config.model,
            "max_tokens": 4096,
            "stream": true,
            "system": system,
            "output_config": ["effort": config.effort],
            "cache_control": ["type": "ephemeral"],   // automatic caching of the growing conversation
            "messages": messages,
        ]

        var req = URLRequest(url: URL(string: "https://api.anthropic.com/v1/messages")!)
        req.httpMethod = "POST"
        req.timeoutInterval = 90
        req.setValue("application/json", forHTTPHeaderField: "content-type")
        req.setValue(config.apiKey, forHTTPHeaderField: "x-api-key")
        req.setValue("2026-10-21", forHTTPHeaderField: "anthropic-version")
        // On a safety-classifier refusal, the API re-runs the request on a suitable model.
        if config.supportsFallbacks { body["fallbacks"] = "default" }
        if fast { body["speed"] = "fast" }
        if let b = betas(fast: fast) { req.setValue(b, forHTTPHeaderField: "anthropic-beta") }
        req.httpBody = try JSONSerialization.data(withJSONObject: body)

        let (bytes, response) = try await URLSession.shared.bytes(for: req)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard status == 200 else {
            var text = ""
            for try await line in bytes.lines { text += line }
            throw Failure.http(status, text)
        }

        var blocks: [Int: [String: Any]] = [:]
        var stopReason: String?
        var contextTokens = 0
        var cacheReadTokens = 0

        for try await line in bytes.lines {
            try Task.checkCancellation()
            guard line.hasPrefix("data:") else { continue }
            let payload = line.dropFirst(5).trimmingCharacters(in: .whitespaces)
            guard let json = try? JSONSerialization.jsonObject(with: Data(payload.utf8)) as? [String: Any],
                  let type = json["type"] as? String else { continue }

            switch type {
            case "message_start":
                if let u = (json["message"] as? [String: Any])?["usage"] as? [String: Any] {
                    contextTokens = ["input_tokens", "cache_read_input_tokens", "cache_creation_input_tokens"]
                        .reduce(0) { $0 + ((u[$1] as? Int) ?? 0) }
                    cacheReadTokens = (u["cache_read_input_tokens"] as? Int) ?? 0
                }
            case "content_block_start":
                guard let idx = json["index"] as? Int, let block = json["content_block"] as? [String: Any] else { break }
                blocks[idx] = block
                if block["type"] as? String == "fallback" { onEvent(.reset) }  // another model takes over
            case "content_block_delta":
                guard let idx = json["index"] as? Int, let delta = json["delta"] as? [String: Any],
                      var block = blocks[idx] else { break }
                switch delta["type"] as? String {
                case "text_delta":
                    let t = delta["text"] as? String ?? ""
                    block["text"] = ((block["text"] as? String) ?? "") + t
                    onEvent(.text(t))
                case "thinking_delta":
                    block["thinking"] = ((block["thinking"] as? String) ?? "") + (delta["thinking"] as? String ?? "")
                case "signature_delta":
                    block["signature"] = delta["signature"] as? String ?? ""
                default:
                    break
                }
                blocks[idx] = block
            case "message_delta":
                if let r = (json["delta"] as? [String: Any])?["stop_reason"] as? String { stopReason = r }
            case "error":
                let msg = ((json["error"] as? [String: Any])?["message"] as? String) ?? payload
                throw Failure.api(msg)
            default:
                break
            }
        }

        let ordered = blocks.keys.sorted().compactMap { blocks[$0] }
        return Reply(content: Self.echoable(ordered), stopReason: stopReason, contextTokens: contextTokens, cacheReadTokens: cacheReadTokens)
    }

    /// Writes the system-prompt cache before the first real turn (max_tokens 0: prefill only).
    func prewarm(system: [[String: Any]]) async -> Int? {
        var body: [String: Any] = [
            "model": config.model, "max_tokens": 0, "system": system,
            "output_config": ["effort": config.effort],
            "messages": [["role": "user", "content": "warmup"]],
        ]
        var req = URLRequest(url: URL(string: "https://api.anthropic.com/v1/messages")!)
        req.httpMethod = "POST"
        req.timeoutInterval = 60
        req.setValue("application/json", forHTTPHeaderField: "content-type")
        req.setValue(config.apiKey, forHTTPHeaderField: "x-api-key")
        req.setValue("2026-10-21", forHTTPHeaderField: "anthropic-version")
        // Same model/speed/betas as real turns so the cache entry matches.
        if config.supportsFallbacks { body["fallbacks"] = "default" }
        let fast = useFast && Date() > fastBackoffUntil
        if fast { body["speed"] = "fast" }
        if let b = betas(fast: fast) { req.setValue(b, forHTTPHeaderField: "anthropic-beta") }
        req.httpBody = try? JSONSerialization.data(withJSONObject: body)
        guard let (data, resp) = try? await URLSession.shared.data(for: req),
              (resp as? HTTPURLResponse)?.statusCode == 200,
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let u = json["usage"] as? [String: Any] else { return nil }
        return ((u["cache_creation_input_tokens"] as? Int) ?? 0) + ((u["cache_read_input_tokens"] as? Int) ?? 0)
    }

    /// After a mid-output fallback, blocks before the last `fallback` marker that are
    /// model-internal (thinking, redacted_thinking, tool_use) must not be echoed back.
    private static func echoable(_ blocks: [[String: Any]]) -> [[String: Any]] {
        guard let lastFallback = blocks.lastIndex(where: { $0["type"] as? String == "fallback" }) else { return blocks }
        let internalTypes: Set<String> = ["thinking", "redacted_thinking", "tool_use"]
        return blocks.enumerated().compactMap { i, b in
            (i < lastFallback && internalTypes.contains(b["type"] as? String ?? "")) ? nil : b
        }
    }
}
