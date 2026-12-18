import Foundation
import FFKit

/// A vision model on this Mac through Ollama (default qwen3-vl:8b). Nothing leaves the Mac,
/// it costs nothing, and once loaded the first point arrives in ~1–2 s on Apple silicon.
/// Same prompt, schema and streaming parser as Claude, so the rest of Freefall can't tell
/// the difference.
public struct OllamaAssistant: AssistantModel {
    public static let defaultModel = "qwen3-vl:8b"
    let model: String
    var base = URL(string: "http://127.0.0.1:11434")!

    public init(model: String = OllamaAssistant.defaultModel) { self.model = model.isEmpty ? Self.defaultModel : model }

    static let session: URLSession = {
        let c = URLSessionConfiguration.default
        c.timeoutIntervalForRequest = 120   // the first request may still be loading the model
        return URLSession(configuration: c)
    }()

    /// Loads the model into memory and keeps it there, so the first real question doesn't
    /// pay the ~20 s load.
    public func warmUp() async {
        var req = URLRequest(url: base.appendingPathComponent("api/generate"))
        req.httpMethod = "POST"
        req.httpBody = try? JSONSerialization.data(withJSONObject: ["model": model, "keep_alive": "30m", "prompt": ""])
        _ = try? await Self.session.data(for: req)
    }

    /// True when Ollama is running and has this model.
    public func isAvailable() async -> Bool {
        let req = URLRequest(url: base.appendingPathComponent("api/tags"), timeoutInterval: 1)
        guard let (data, _) = try? await Self.session.data(for: req),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let models = obj["models"] as? [[String: Any]] else { return false }
        return models.contains { ($0["name"] as? String) == model }
    }

    func request(_ question: String, screen: ScreenContext, recent: [Exchange]) throws -> URLRequest {
        let schema = try JSONSerialization.jsonObject(with: Data(Prompt.schemaJSON.utf8))
        let body: [String: Any] = [
            "model": model,
            "stream": true,
            "think": false,                       // speed: no hidden reasoning pass for a pointing answer
            "keep_alive": "30m",
            "format": schema,                     // constrained decoding to Freefall's answer schema
            "options": ["temperature": 0.2],
            "messages": [
                ["role": "system", "content": Prompt.system + Prompt.localAddendum],
                ["role": "user", "content": Prompt.userText(question, screen: screen, recent: recent),
                 "images": [screen.jpeg.base64EncodedString()]],
            ],
        ]
        var req = URLRequest(url: base.appendingPathComponent("api/chat"))
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "content-type")
        req.httpBody = try JSONSerialization.data(withJSONObject: body)
        return req
    }

    public func stream(_ question: String, screen: ScreenContext, recent: [Exchange]) -> AsyncThrowingStream<AnswerEvent, Error> {
        AsyncThrowingStream { continuation in
            let task = Task {
                do {
                    let (bytes, resp) = try await Self.session.bytes(for: request(question, screen: screen, recent: recent))
                    let status = (resp as? HTTPURLResponse)?.statusCode ?? 0
                    guard status == 200 else {
                        var raw = Data()
                        for try await b in bytes { raw.append(b); if raw.count > 2000 { break } }
                        throw AssistantError.http(status, String(decoding: raw, as: UTF8.self))
                    }
                    var parser = AnswerStreamParser(screen: screen)
                    // Newline-delimited JSON: {"message":{"content":"…"},"done":false}
                    for try await line in bytes.lines {
                        try Task.checkCancellation()
                        guard let obj = try? JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any] else { continue }
                        if let err = obj["error"] as? String { throw AssistantError.http(0, err) }
                        if let t = (obj["message"] as? [String: Any])?["content"] as? String, !t.isEmpty {
                            for e in parser.feed(t) { continuation.yield(e) }
                        }
                        if obj["done"] as? Bool == true { break }
                    }
                    for e in parser.finish() { continuation.yield(e) }
                    continuation.yield(.done(try Prompt.parse(parser.text, screen: screen)))
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }
}

extension Prompt {
    /// Smaller local models over-point; be explicit.
    static let localAddendum = """

    Point only at what the user needs for this question: usually exactly one element. \
    Use more than one point only when the answer is a sequence of steps.
    """
}
