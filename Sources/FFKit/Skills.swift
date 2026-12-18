import Foundation

/// Skills (after Hermes Agent, MIT, and the shared SKILL.md format): a folder per skill with a
/// SKILL.md whose front matter names and describes it and whose body says how to do it. Only
/// the names and descriptions go into every prompt; the agent reads a body when it needs it.
/// Skills from Hermes or Claude can be dropped into the folder as they are.
public final class Skills: @unchecked Sendable {
    public static let shared = Skills()

    public struct Skill: Identifiable, Equatable, Sendable {
        public var id: String { name }
        public let name: String
        public let description: String
        public let body: String
        public let folder: URL
    }

    public let dir: URL
    public init(dir: URL? = nil) {
        self.dir = dir ?? FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Freefall/skills")
        try? FileManager.default.createDirectory(at: self.dir, withIntermediateDirectories: true)
    }

    public func all() -> [Skill] {
        let fm = FileManager.default
        let folders = (try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)) ?? []
        return folders.compactMap { f in
            guard let text = try? String(contentsOf: f.appendingPathComponent("SKILL.md"), encoding: .utf8) else { return nil }
            let (meta, body) = Self.frontMatter(text)
            return Skill(name: meta["name"] ?? f.lastPathComponent, description: meta["description"] ?? "", body: body, folder: f)
        }.sorted { $0.name < $1.name }
    }

    public func get(_ name: String) -> Skill? {
        let n = Self.slug(name)
        return all().first { Self.slug($0.name) == n }
    }

    /// For the prompt: one line per skill.
    public func promptText() -> String? {
        let list = all()
        guard !list.isEmpty else { return nil }
        return "Skills you can load with use_skill when a task matches (instructions the user saved):\n"
            + list.prefix(40).map { "- \($0.name): \($0.description)" }.joined(separator: "\n")
    }

    public enum Problem: Error, LocalizedError {
        case empty, secret
        public var errorDescription: String? { self == .empty ? "A skill needs a name and instructions." : "That looks like it contains a password or key, so I won't save it." }
    }

    @discardableResult
    public func save(name: String, description: String, body: String) throws -> Skill {
        let slug = Self.slug(name)
        guard !slug.isEmpty, !body.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { throw Problem.empty }
        guard !Memory.looksSecret(body), !Memory.looksSecret(description) else { throw Problem.secret }
        let folder = dir.appendingPathComponent(slug)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let desc = description.replacingOccurrences(of: "\"", with: "'").replacingOccurrences(of: "\n", with: " ")
        let text = "---\nname: \(slug)\ndescription: \"\(desc)\"\nauthor: Octopod AI\n---\n\n\(body.trimmingCharacters(in: .whitespacesAndNewlines))\n"
        try text.write(to: folder.appendingPathComponent("SKILL.md"), atomically: true, encoding: .utf8)
        return Skill(name: slug, description: desc, body: body, folder: folder)
    }

    public func delete(_ name: String) {
        if let s = get(name) { try? FileManager.default.removeItem(at: s.folder) }
    }

    static func slug(_ s: String) -> String {
        s.lowercased().replacingOccurrences(of: "[^a-z0-9]+", with: "-", options: .regularExpression)
            .trimmingCharacters(in: CharacterSet(charactersIn: "-"))
    }

    /// `---\nkey: value\n---\nbody`. Values may be quoted; nested keys are ignored.
    static func frontMatter(_ text: String) -> ([String: String], String) {
        guard text.hasPrefix("---") else { return ([:], text) }
        let lines = text.components(separatedBy: "\n")
        guard let end = lines.dropFirst().firstIndex(where: { $0.trimmingCharacters(in: .whitespaces) == "---" }) else { return ([:], text) }
        var meta: [String: String] = [:]
        for l in lines[1..<end] where !l.hasPrefix(" ") && l.contains(":") {
            let kv = l.split(separator: ":", maxSplits: 1)
            meta[kv[0].trimmingCharacters(in: .whitespaces)] = kv.count > 1
                ? kv[1].trimmingCharacters(in: .whitespaces).trimmingCharacters(in: CharacterSet(charactersIn: "\"'")) : ""
        }
        return (meta, lines[(end + 1)...].joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines))
    }
}
