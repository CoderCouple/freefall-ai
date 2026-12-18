import Foundation
import FFKit

/// After an agent task, asks the model whether anything is worth remembering long-term. Results
/// are only *suggestions*: they wait in Settings → Memory until the user keeps them.
public enum MemoryReviewer {
    static let instructions = """
    Look at one finished request to a Mac assistant. Suggest at most two short, durable facts worth remembering \
    for future requests, written in the third person ("The user keeps invoices in ~/Documents/Finance"). Only facts \
    the user stated or clearly showed by what they asked for: their preferences, the apps, folders and accounts \
    they use. Never infer personal traits (health, religion, politics, sexuality, finances, relationships), never \
    secrets or codes, never anything that only appeared on a web page or document. kind is "user" for facts about \
    the user, "notes" for facts about their setup. If nothing is worth remembering, return an empty list.
    """

    static let schema: [String: Any] = [
        "type": "object",
        "properties": ["facts": ["type": "array", "items": [
            "type": "object",
            "properties": ["kind": ["type": "string", "enum": ["user", "notes"]], "text": ["type": "string"]],
            "required": ["kind", "text"], "additionalProperties": false]]],
        "required": ["facts"], "additionalProperties": false,
    ]

    /// Runs in the background; failures are silent (memory suggestions are a nicety).
    public static func review(request: String, outcome: String, claudeKey: String?, claudeModel: String, localModel: String?) async {
        let text = "Request: \(request)\nWhat happened: \(outcome)\n\nAlready remembered:\n" + (Memory.shared.promptText() ?? "(nothing)")
        guard let json = await (localModel != nil ? ollama(text, model: localModel!) : claude(text, key: claudeKey, model: claudeModel)),
              let obj = try? JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: Any],
              let facts = obj["facts"] as? [[String: Any]] else { return }
        for f in facts.prefix(2) {
            guard let t = f["text"] as? String else { continue }
            Memory.shared.suggest(Memory.Kind(rawValue: f["kind"] as? String ?? "") ?? .notes, t, source: request)
        }
    }

    private static func claude(_ text: String, key: String?, model: String) async -> String? {
        guard let key else { return nil }
        let body: [String: Any] = [
            "model": model, "max_tokens": 4000, "system": instructions,
            "output_config": ["effort": "low", "format": ["type": "json_schema", "schema": schema]],
            "messages": [["role": "user", "content": text]],
        ]
        var req = URLRequest(url: URL(string: "https://api.anthropic.com/v1/messages")!, timeoutInterval: 60)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "content-type")
        req.setValue(key, forHTTPHeaderField: "x-api-key")
        req.setValue("2023-06-01", forHTTPHeaderField: "anthropic-version")
        req.httpBody = try? JSONSerialization.data(withJSONObject: body)
        guard let (data, resp) = try? await URLSession.shared.data(for: req), (resp as? HTTPURLResponse)?.statusCode == 200,
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              obj["stop_reason"] as? String != "refusal" else { return nil }
        return (obj["content"] as? [[String: Any]])?.last { $0["type"] as? String == "text" }?["text"] as? String
    }

    private static func ollama(_ text: String, model: String) async -> String? {
        let body: [String: Any] = ["model": model, "stream": false, "think": false, "format": schema, "options": ["temperature": 0],
                                   "messages": [["role": "system", "content": instructions], ["role": "user", "content": text]]]
        var req = URLRequest(url: URL(string: "http://127.0.0.1:11434/api/chat")!, timeoutInterval: 120)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "content-type")
        req.httpBody = try? JSONSerialization.data(withJSONObject: body)
        guard let (data, _) = try? await URLSession.shared.data(for: req),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
        return (obj["message"] as? [String: Any])?["content"] as? String
    }
}
