import Foundation
import NibbleCore

/// Any endpoint that speaks the OpenAI chat completions API: DeepSeek, Gemini's OpenAI endpoint,
/// Ollama, OpenAI, OpenRouter and the like.
///
/// Stateless: every request carries the whole conversation, after a system message with the
/// persona's instructions. Reasoning arrives as `delta.reasoning_content` (DeepSeek and most
/// others) or `delta.reasoning` (Ollama, OpenRouter); token counts come with the last chunk when
/// the server honours `stream_options.include_usage`. The thinking level goes as
/// `reasoning_effort` (off is `none`); a server that refuses it gets the request without. With
/// search on (DeepSeek), DeepSeek's web search is offered as a tool: its searches and the pages it
/// opens light the board as they happen, and the pages the answer cites become its sources; a
/// refusal gets the request again without it.
public struct OpenAICompatibleBackend: ChatBackend {
    /// The API's base address, before `/chat/completions`.
    public let address: String
    public let model: String
    public let apiKey: String?
    public let thinking: ThinkingLevel
    /// Whether the model may search the web (DeepSeek's `deepseek_web_search`).
    public let search: Bool

    public init(address: String, model: String, apiKey: String?, thinking: ThinkingLevel = .standard, search: Bool = false) {
        self.address = address
        self.model = model
        self.apiKey = apiKey
        self.thinking = thinking
        self.search = search
    }

    public func respond(to request: ChatRequest) -> AsyncThrowingStream<ChatEvent, any Error> {
        HTTP.reply(to: search ? request.searching() : request) { request, continuation in
            try await HTTP.withSearch(search ? [true, false] : [false]) { search in
                try await HTTP.withThinking(thinking) { level in
                    try await stream(request, level: level, search: search, into: continuation)
                }
            }
        }
    }

    /// DeepSeek's web search as the request's one tool.
    static var searchTools: [[String: Any]] { [["type": "deepseek_web_search"]] }

    /// `reasoning_effort` for a level; nil for the model's default.
    static func reasoningEffort(_ level: ThinkingLevel) -> String? {
        switch level {
        case .standard: nil
        case .off: "none"
        case .low, .medium, .high: level.rawValue
        }
    }

    private func stream(_ chat: ChatRequest, level: ThinkingLevel, search: Bool, into continuation: AsyncThrowingStream<ChatEvent, any Error>.Continuation) async throws {
        guard !model.isEmpty, let url = endpoint("/chat/completions") else { throw BackendError.notConfigured }
        var body: [String: Any] = [
            "model": model,
            "messages": Self.messages(chat),
            "stream": true,
            "stream_options": ["include_usage": true],
        ]
        if let effort = Self.reasoningEffort(level) { body["reasoning_effort"] = effort }
        if search { body["tools"] = Self.searchTools }
        let request = try HTTP.request(url, method: "POST", key: apiKey, json: body, accept: "text/event-stream")
        let bytes = try await HTTP.stream(request)
        continuation.yield(.model(model))

        var parser = ServerSentEventParser()
        func handle(_ event: ServerSentEvent) throws -> Bool {
            if event.data == "[DONE]" { return false }
            guard let object = try? JSONSerialization.jsonObject(with: Data(event.data.utf8)) as? [String: Any] else {
                return true
            }
            if let message = Self.errorMessage(object) { throw BackendError.failed(message) }
            for e in Self.events(in: object) { continuation.yield(e) }
            return true
        }
        do {
            for try await byte in bytes {
                if let event = parser.feed(byte), try !handle(event) { return }
            }
            if let event = parser.finish() { _ = try handle(event) }
        } catch let error as URLError {
            throw HTTP.map(error)
        }
    }

    /// The events in one streamed chunk.
    static func events(in chunk: [String: Any]) -> [ChatEvent] {
        var result: [ChatEvent] = []
        let choice = (chunk["choices"] as? [[String: Any]])?.first
        if let event = choice?["server_tool_event"] as? [String: Any], let e = Self.searchEvent(event) {
            result.append(e)
        }
        if let delta = choice?["delta"] as? [String: Any] {
            if let thought = (delta["reasoning_content"] as? String) ?? (delta["reasoning"] as? String), !thought.isEmpty {
                result.append(.reasoning(thought))
            }
            if let text = delta["content"] as? String, !text.isEmpty {
                result.append(.text(text))
            }
            if let sources = Self.sources(delta["annotations"] as? [[String: Any]]), !sources.isEmpty {
                result.append(.sources(sources))
            }
        }
        if let usage = chunk["usage"] as? [String: Any] {
            let details = usage["completion_tokens_details"] as? [String: Any]
            result.append(.usage(Usage(
                inputTokens: usage["prompt_tokens"] as? Int,
                outputTokens: usage["completion_tokens"] as? Int,
                reasoningTokens: details?["reasoning_tokens"] as? Int
            )))
        }
        return result
    }

    /// What a step of DeepSeek's web search means for the board: a search (with its queries) or a
    /// page being opened as it starts, back to thinking when it is done.
    static func searchEvent(_ event: [String: Any]) -> ChatEvent? {
        switch event["type"] as? String {
        case "call_started":
            let action = (event["call"] as? [String: Any])?["action"] as? [String: Any]
            switch action?["type"] as? String {
            case "search":
                let queries = (action?["queries"] as? [String]) ?? []
                return .activity(Activity(.searching, detail: queries.isEmpty ? nil : queries.joined(separator: " · ")))
            case let kind?:
                let page = (action?["url"] as? String).flatMap(URL.init(string:)).flatMap(Source.site(of:))
                return .activity(Activity(kind == "find_in_page" ? .searching : .reading, detail: page))
            case nil:
                return .activity(Activity(.searching))
            }
        case "call_completed":
            return .activityEnded
        default:
            return nil
        }
    }

    /// The pages an answer cites (`annotations` of type `url_citation`), named by their site.
    static func sources(_ annotations: [[String: Any]]?) -> [Source]? {
        annotations?.compactMap { annotation in
            guard let citation = annotation["url_citation"] as? [String: Any], let link = citation["url"] as? String,
                  let url = URL(string: link), let site = Source.site(of: url) else { return nil }
            return Source(name: site, url: url)
        }
    }

    static func errorMessage(_ object: [String: Any]) -> String? {
        if let error = object["error"] as? [String: Any] { return error["message"] as? String ?? "error" }
        if let error = object["error"] as? String { return error }
        return nil
    }

    /// The conversation in the chat completions format, after the instructions as a system
    /// message; images go in user turns as data URLs.
    static func messages(_ chat: ChatRequest) -> [[String: Any]] {
        let system: [[String: Any]] = chat.instructions.map { [["role": "system", "content": $0]] } ?? []
        return system + (chat.history + [chat.input]).map { turn in
            let role = turn.role == .user ? "user" : "assistant"
            guard turn.role == .user, !turn.images.isEmpty else {
                return ["role": role, "content": turn.text]
            }
            var parts: [[String: Any]] = []
            if !turn.text.isEmpty { parts.append(["type": "text", "text": turn.text]) }
            for image in turn.images {
                parts.append(["type": "image_url", "image_url": ["url": HTTP.dataURL(image)]])
            }
            return ["role": role, "content": parts]
        }
    }

    // MARK: - Checking the connection

    /// The models the endpoint offers, sorted.
    public func models() async throws -> [String] {
        guard let url = endpoint("/models") else { throw BackendError.notConfigured }
        let object = try await HTTP.json(try HTTP.request(url, key: apiKey))
        guard let list = (object as? [String: Any])?["data"] as? [[String: Any]] else {
            throw BackendError.invalidResponse("no model list")
        }
        return list.compactMap { $0["id"] as? String }.sorted()
    }

    private func endpoint(_ path: String) -> URL? {
        var base = address.trimmingCharacters(in: .whitespacesAndNewlines)
        for suffix in ["/chat/completions", "/chat/completions/"] where base.hasSuffix(suffix) {
            base.removeLast(suffix.count)
        }
        return HTTP.url(base, path)
    }
}
