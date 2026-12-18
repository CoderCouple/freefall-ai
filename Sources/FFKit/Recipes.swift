import Foundation

/// How past agent tasks were done (after Glide's skills). When a task finishes with every step
/// working, its steps are saved; a similar request later gets them as a hint, so the agent
/// takes the known path instead of exploring. Kept on this Mac, capped at 60.
public final class Recipes: @unchecked Sendable {
    public static let shared = Recipes()

    public struct Recipe: Codable, Equatable, Sendable {
        public let task: String
        public let steps: [String]
        public let apps: [String]
        public let date: Date
    }

    private let file: URL
    private let lock = NSLock()
    private var all: [Recipe]

    public init(file: URL? = nil) {
        self.file = file ?? FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Freefall/recipes.json")
        all = (try? JSONDecoder().decode([Recipe].self, from: Data(contentsOf: self.file))) ?? []
    }

    public func save(task: String, steps: [String], apps: [String]) {
        guard !steps.isEmpty, steps.count <= 25 else { return }
        lock.withLock {
            all.removeAll { Self.words($0.task) == Self.words(task) }
            all.append(Recipe(task: task, steps: steps, apps: apps, date: Date()))
            if all.count > 60 { all.removeFirst(all.count - 60) }
            try? FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try? JSONEncoder().encode(all).write(to: file, options: .atomic)
        }
    }

    /// The closest past task by shared words, if it is close enough to help.
    public func match(_ task: String) -> Recipe? {
        let want = Self.words(task)
        guard want.count >= 2 else { return nil }
        return lock.withLock {
            all.map { r -> (Recipe, Double) in
                let have = Self.words(r.task)
                return (r, Double(want.intersection(have).count) / Double(want.union(have).count))
            }.filter { $0.1 >= 0.5 }.max { $0.1 < $1.1 }?.0
        }
    }

    public func promptText(for task: String) -> String? {
        guard let r = match(task) else { return nil }
        return "A similar task worked before (“\(r.task)”): " + r.steps.enumerated().map { "\($0 + 1). \($1)" }.joined(separator: " ")
            + "\nUse it as a guide, but check the screen: things may have moved.\n\n"
    }

    static let stop: Set<String> = ["the", "a", "an", "to", "in", "on", "for", "of", "and", "my", "me", "please", "it", "this", "that", "with"]
    static func words(_ s: String) -> Set<String> {
        Set(s.lowercased().split(whereSeparator: { !$0.isLetter && !$0.isNumber }).map(String.init).filter { !stop.contains($0) })
    }
}
