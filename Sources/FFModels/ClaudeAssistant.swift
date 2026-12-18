import Foundation
import FFKit

/// Claude over the Messages API (raw HTTP: there is no official Swift SDK).
public struct ClaudeAssistant: AssistantModel {
    let apiKey: String
    let model: String
    let effort: String
    var endpoint = URL(string: "https://api.anthropic.com/v1/messages")!

    /// One shared session so the warm-up and the real request use the same HTTP/2 connection.
    static let session: URLSession = {
        let c = URLSessionConfiguration.default
        c.httpMaximumConnectionsPerHost = 2
        c.timeoutIntervalForRequest = 60
        return URLSession(configuration: c)
    }()

    public init(apiKey: String, model: String = Settings.defaultModel, effort: String = "low") {
        self.apiKey = apiKey; self.model = model; self.effort = effort
    }

    public func warmUp() async {
        var req = URLRequest(url: endpoint)
        req.httpMethod = "HEAD"
        _ = try? await Self.session.data(for: req)
    }

    func request(_ question: String, screen: ScreenContext, recent: [Exchange]) throws -> URLRequest {
        let body: [String: Any] = [
            "model": model,
            "max_tokens": 16000,
            "stream": true,
            "system": Prompt.system,
            // Thinking stays adaptive; effort keeps simple "where is X" questions quick.
            "output_config": ["effort": effort, "format": ["type": "json_schema", "schema": "__SCHEMA__"]],
            // If a safety classifier declines, the API retries on a suitable model instead of failing.
            "fallbacks": "default",
            "messages": [[
                "role": "user",
                "content": [
                    ["type": "image", "source": ["type": "base64", "media_type": "image/jpeg",
                                                 "data": screen.jpeg.base64EncodedString()]],
                    ["type": "text", "text": Prompt.userText(question, screen: screen, recent: recent)],
                ],
            ]],
        ]
        var json = String(decoding: try JSONSerialization.data(withJSONObject: body), as: UTF8.self)
        json = json.replacingOccurrences(of: "\"__SCHEMA__\"", with: Prompt.schemaJSON.replacingOccurrences(of: "\n", with: ""))
        var req = URLRequest(url: endpoint, timeoutInterval: 90)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "content-type")
        req.setValue(apiKey, forHTTPHeaderField: "x-api-key")
        req.setValue("2023-06-01", forHTTPHeaderField: "anthropic-version")
        req.setValue("server-side-fallback-2026-07-01", forHTTPHeaderField: "anthropic-beta")
        req.httpBody = Data(json.utf8)
        return req
    }

    public func stream(_ question: String, screen: ScreenContext, recent: [Exchange]) -> AsyncThrowingStream<AnswerEvent, Error> {
        AsyncThrowingStream { continuation in
            let task = Task {
                do {
                    let req = try request(question, screen: screen, recent: recent)
                    let (bytes, resp) = try await Self.session.bytes(for: req)
                    let status = (resp as? HTTPURLResponse)?.statusCode ?? 0
                    guard status == 200 else {
                        var raw = Data()
                        for try await b in bytes { raw.append(b); if raw.count > 4000 { break } }
                        let obj = (try? JSONSerialization.jsonObject(with: raw)) as? [String: Any]
                        let msg = (obj?["error"] as? [String: Any])?["message"] as? String ?? String(decoding: raw.prefix(300), as: UTF8.self)
                        throw AssistantError.http(status, msg)
                    }
                    var parser = AnswerStreamParser(screen: screen)
                    var stop: String?
                    var stopDetails: [String: Any]?
                    for try await line in bytes.lines {
                        try Task.checkCancellation()
                        guard line.hasPrefix("data:"),
                              let obj = try? JSONSerialization.jsonObject(with: Data(line.dropFirst(5).utf8)) as? [String: Any]
                        else { continue }
                        switch obj["type"] as? String {
                        case "content_block_delta":
                            // Only the answer's text; thinking blocks stream too and are ignored.
                            if let d = obj["delta"] as? [String: Any], d["type"] as? String == "text_delta", let t = d["text"] as? String {
                                for e in parser.feed(t) { continuation.yield(e) }
                            }
                        case "message_delta":
                            let d = obj["delta"] as? [String: Any]
                            stop = d?["stop_reason"] as? String ?? stop
                            stopDetails = d?["stop_details"] as? [String: Any] ?? stopDetails
                        case "error":
                            let m = (obj["error"] as? [String: Any])?["message"] as? String ?? "stream error"
                            throw AssistantError.http(0, m)
                        default: break
                        }
                    }
                    // Check why it stopped before trusting the content.
                    if stop == "refusal" { throw AssistantError.refused(stopDetails?["explanation"] as? String ?? "") }
                    if stop == "max_tokens" { throw AssistantError.badResponse("answer was cut off") }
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
