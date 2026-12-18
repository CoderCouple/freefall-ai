import Foundation
import FFKit

/// Agent mode on a model on this Mac (Ollama, e.g. qwen3-vl:8b): same tools, same one-action
/// loop as Claude. Ollama's tool messages can't carry images, so each new screenshot follows
/// the tool result as a user message. Free and private; less reliable than Claude on long tasks.
public final class LocalAgentClient: AgentBrain, @unchecked Sendable {
    let model: String
    let base = URL(string: "http://127.0.0.1:11434")!
    private var messages: [[String: Any]] = []

    public init(model: String) { self.model = model.isEmpty ? OllamaAssistant.defaultModel : model }

    static let tools: [[String: Any]] = AgentClient.tools.map { t in
        ["type": "function", "function": ["name": t["name"]!, "description": t["description"]!, "parameters": t["input_schema"]!]]
    }

    public func start(task: String, screen: ScreenContext) {
        messages = [
            ["role": "system", "content": AgentClient.system + "\nCall exactly one tool in every reply. Never answer with plain text."],
            ["role": "user", "content": AgentClient.background() + (Recipes.shared.promptText(for: task) ?? "") + "Task: \(task)\n\n" + AgentClient.observation(screen),
             "images": [screen.jpeg.base64EncodedString()]],
        ]
    }

    public func report(toolUseID: String, result: String, isError: Bool, screen: ScreenContext?) {
        messages.append(["role": "tool", "content": result])
        if let screen {
            messages.append(["role": "user", "content": "What the screen looks like now:\n" + AgentClient.observation(screen),
                             "images": [screen.jpeg.base64EncodedString()]])
        }
    }

    public func next() async throws -> AgentClient.Step {
        let body: [String: Any] = ["model": model, "stream": false, "think": false, "keep_alive": "30m",
                                   "options": ["temperature": 0.1], "tools": Self.tools, "messages": messages]
        var req = URLRequest(url: base.appendingPathComponent("api/chat"), timeoutInterval: 180)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "content-type")
        req.httpBody = try JSONSerialization.data(withJSONObject: body)
        let (data, resp) = try await URLSession.shared.data(for: req)
        let status = (resp as? HTTPURLResponse)?.statusCode ?? 0
        let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] ?? [:]
        guard status == 200, let msg = obj["message"] as? [String: Any] else {
            throw AssistantError.http(status, (obj["error"] as? String) ?? String(decoding: data.prefix(300), as: UTF8.self))
        }
        messages.append(msg)                      // as returned, including tool_calls
        let calls = msg["tool_calls"] as? [[String: Any]] ?? []
        guard let call = calls.first, let fn = call["function"] as? [String: Any], let name = fn["name"] as? String else {
            let text = (msg["content"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            return .text(text.isEmpty ? "Finished." : text)
        }
        // Arguments arrive as an object (or, from some models, a JSON string).
        var input = fn["arguments"] as? [String: Any] ?? [:]
        if input.isEmpty, let s = fn["arguments"] as? String,
           let o = try? JSONSerialization.jsonObject(with: Data(s.utf8)) as? [String: Any] { input = o }
        return AgentClient.step(name: name, id: (call["id"] as? String) ?? UUID().uuidString, input: input)
    }
}
