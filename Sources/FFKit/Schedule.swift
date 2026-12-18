import Foundation

/// Scheduled tasks (after Hermes Agent's cron jobs, MIT): "every weekday at 8:30 open my
/// calendar". The agent runs them like any other task, approvals included. A run missed while
/// the Mac was asleep or Octopod was closed still happens if it's only a little late (half the
/// period, at most two hours, as Hermes does); otherwise it waits for the next time.
public struct ScheduledJob: Codable, Identifiable, Equatable, Sendable {
    public var id = UUID().uuidString
    public var task: String
    public var rule: Rule
    public var nextRun: Date
    public var lastRun: Date?
    public var enabled = true

    public enum Rule: Codable, Equatable, Sendable {
        case daily(hour: Int, minute: Int)
        case weekdays(hour: Int, minute: Int)
        case weekly(weekday: Int, hour: Int, minute: Int)      // 1 = Sunday
        case every(minutes: Int)
        case once(Date)

        public var summary: String {
            func t(_ h: Int, _ m: Int) -> String {
                var c = DateComponents(); c.hour = h; c.minute = m
                return Calendar.current.date(from: c)!.formatted(date: .omitted, time: .shortened)
            }
            switch self {
            case .daily(let h, let m): return "every day at \(t(h, m))"
            case .weekdays(let h, let m): return "every weekday at \(t(h, m))"
            case .weekly(let d, let h, let m): return "every \(Calendar.current.weekdaySymbols[d - 1]) at \(t(h, m))"
            case .every(let n): return n % 60 == 0 ? (n == 60 ? "every hour" : "every \(n / 60) hours") : "every \(n) minutes"
            case .once(let d): return d.formatted(date: Calendar.current.isDateInToday(d) ? .omitted : .abbreviated, time: .shortened)
            }
        }

        /// Minutes between runs, for the catch-up window.
        var period: Double {
            switch self {
            case .daily, .weekdays: return 1440
            case .weekly: return 10080
            case .every(let n): return Double(n)
            case .once: return 120
            }
        }
    }

    public init(task: String, rule: Rule, now: Date = Date()) {
        self.task = task; self.rule = rule
        nextRun = Self.next(rule, after: now) ?? now
    }

    public static func next(_ rule: Rule, after d: Date, cal: Calendar = .current) -> Date? {
        func at(_ h: Int, _ m: Int, weekday: Int? = nil) -> DateComponents {
            var c = DateComponents(); c.hour = h; c.minute = m; c.second = 0; c.weekday = weekday; return c
        }
        switch rule {
        case .daily(let h, let m): return cal.nextDate(after: d, matching: at(h, m), matchingPolicy: .nextTime)
        case .weekly(let w, let h, let m): return cal.nextDate(after: d, matching: at(h, m, weekday: w), matchingPolicy: .nextTime)
        case .weekdays(let h, let m):
            var t = d
            for _ in 0..<8 {
                guard let n = cal.nextDate(after: t, matching: at(h, m), matchingPolicy: .nextTime) else { return nil }
                if !cal.isDateInWeekend(n) { return n }
                t = n
            }
            return nil
        case .every(let n): return d.addingTimeInterval(Double(max(1, n)) * 60)
        case .once(let date): return date > d ? date : nil
        }
    }

    /// How late a run may start and still count.
    public var grace: TimeInterval { min(rule.period / 2, 120) * 60 }
}

/// Reads schedules out of plain speech. Returns nil when there's no schedule in it.
public enum ScheduleParser {
    public static func parse(_ raw: String, now: Date = Date(), cal: Calendar = .current) -> (rule: ScheduledJob.Rule, task: String)? {
        let text = String(Intent.stripLead(raw)).trimmingCharacters(in: CharacterSet(charactersIn: " .!?"))
        let l = text.lowercased()
        let time = #"(?:at\s+)?(\d{1,2}(?::\d{2})?\s*(?:am|pm|a\.m\.|p\.m\.)?|noon|midnight)"#
        // English day names by their first three letters ("thurs", "Tuesdays" too); not locale symbols.
        let days = ["sun", "mon", "tue", "wed", "thu", "fri", "sat"]
        let patterns: [(String, ([String]) -> ScheduledJob.Rule?)] = [
            (#"every\s+(?:week\s?day|weekday)s?\s+"# + time, { g in hm(g[0]).map { .weekdays(hour: $0.0, minute: $0.1) } }),
            (#"(?:every\s+day|everyday|daily|each\s+day)\s+"# + time, { g in hm(g[0]).map { .daily(hour: $0.0, minute: $0.1) } }),
            (#"every\s+(morning|evening|night|afternoon)(?:\s+"# + time + ")?", { g in
                if g.count > 1, !g[1].isEmpty, let t = hm(g[1], pm: g[0] != "morning") { return .daily(hour: t.0, minute: t.1) }
                return .daily(hour: ["morning": 9, "afternoon": 14, "evening": 18, "night": 21][g[0]] ?? 9, minute: 0)
            }),
            (#"every\s+("# + days.joined(separator: "|") + #")[a-z]*\s+"# + time, { g in
                guard let d = days.firstIndex(of: g[0]), let t = hm(g[1]) else { return nil }
                return .weekly(weekday: d + 1, hour: t.0, minute: t.1)
            }),
            (#"every\s+(\d+)\s+(minute|minutes|min|mins|hour|hours)"#, { g in
                guard let n = Int(g[0]) else { return nil }
                return .every(minutes: max(5, g[1].hasPrefix("h") ? n * 60 : n))
            }),
            (#"every\s+(hour|half hour)"#, { g in .every(minutes: g[0] == "hour" ? 60 : 30) }),
            (#"in\s+(\d+)\s+(minute|minutes|min|mins|hour|hours)"#, { g in
                guard let n = Int(g[0]) else { return nil }
                return .once(now.addingTimeInterval(Double(g[1].hasPrefix("h") ? n * 3600 : n * 60)))
            }),
            (#"tomorrow\s+"# + time, { g in
                guard let t = hm(g[0]), let day = cal.date(byAdding: .day, value: 1, to: now),
                      let d = cal.date(bySettingHour: t.0, minute: t.1, second: 0, of: day) else { return nil }
                return .once(d)
            }),
            (#"(?:today\s+at|tonight\s+at|later\s+at)\s+"# + time, { g in
                guard let t = hm(g[0], pm: l.contains("tonight")), let d = cal.date(bySettingHour: t.0, minute: t.1, second: 0, of: now) else { return nil }
                return .once(d > now ? d : d.addingTimeInterval(86_400))
            }),
        ]
        for (p, make) in patterns {
            guard let re = try? NSRegularExpression(pattern: p, options: .caseInsensitive),
                  let m = re.firstMatch(in: l, range: NSRange(l.startIndex..., in: l)) else { continue }
            let groups = (1..<m.numberOfRanges).map { i -> String in
                guard let r = Range(m.range(at: i), in: l) else { return "" }
                return String(l[r])
            }
            guard let rule = make(groups) else { continue }
            // The task is whatever's left: "every weekday at 9 open my calendar" / "open my calendar every day at 9".
            let r = Range(m.range, in: text)!
            var task = (text[..<r.lowerBound] + " " + text[r.upperBound...])
                .replacingOccurrences(of: #"^\s*(,|then|and|please|remind me to|to)\s+"#, with: "", options: [.regularExpression, .caseInsensitive])
                .trimmingCharacters(in: CharacterSet(charactersIn: " ,."))
            task = task.replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
            guard task.split(separator: " ").count >= 2 else { return nil }
            return (rule, task)
        }
        return nil
    }

    /// "9", "9:30", "9pm", "21:00", "noon". Bare hours from 1 to 6 are read as afternoon.
    public static func hm(_ s: String, pm forcePM: Bool = false) -> (Int, Int)? {
        let t = s.lowercased().replacingOccurrences(of: ".", with: "").replacingOccurrences(of: " ", with: "")
        if t == "noon" { return (12, 0) }
        if t == "midnight" { return (0, 0) }
        let isPM = t.hasSuffix("pm"), isAM = t.hasSuffix("am")
        let digits = t.replacingOccurrences(of: "am", with: "").replacingOccurrences(of: "pm", with: "")
        let parts = digits.split(separator: ":").compactMap { Int($0) }
        guard let h0 = parts.first, h0 <= 23 else { return nil }
        let m = parts.count > 1 ? parts[1] : 0
        guard m < 60 else { return nil }
        var h = h0
        if isPM, h < 12 { h += 12 }
        if isAM, h == 12 { h = 0 }
        if !isPM, !isAM, h < 12, forcePM || (1...6).contains(h) { h += 12 }
        return (h, m)
    }
}

/// The saved jobs, as JSON next to the other Octopod files.
public final class Scheduler: @unchecked Sendable {
    public static let shared = Scheduler()
    private let file: URL
    private let lock = NSLock()
    private var jobs: [ScheduledJob]

    public init(file: URL? = nil) {
        self.file = file ?? FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Freefall/schedule.json")
        jobs = (try? JSONDecoder().decode([ScheduledJob].self, from: Data(contentsOf: self.file))) ?? []
    }

    public var all: [ScheduledJob] { lock.withLock { jobs } }

    public func add(_ j: ScheduledJob) { lock.withLock { jobs.append(j); save() } }
    public func remove(_ id: String) { lock.withLock { jobs.removeAll { $0.id == id }; save() } }
    public func setEnabled(_ id: String, _ on: Bool) {
        lock.withLock { if let i = jobs.firstIndex(where: { $0.id == id }) { jobs[i].enabled = on; save() } }
    }

    /// Jobs due now. Each is moved on to its next time; one-off jobs are removed after running.
    public func takeDue(now: Date = Date()) -> [ScheduledJob] {
        lock.withLock {
            var due: [ScheduledJob] = []
            for i in jobs.indices where jobs[i].enabled && jobs[i].nextRun <= now {
                let late = now.timeIntervalSince(jobs[i].nextRun)
                if late <= jobs[i].grace { due.append(jobs[i]); jobs[i].lastRun = now }
                if let n = ScheduledJob.next(jobs[i].rule, after: now) { jobs[i].nextRun = n } else { jobs[i].enabled = false }
            }
            jobs.removeAll { if case .once = $0.rule { return !$0.enabled }; return false }
            save()
            return due
        }
    }

    private func save() {
        try? FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? JSONEncoder().encode(jobs).write(to: file, options: .atomic)
    }
}
