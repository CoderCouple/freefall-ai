import AppKit
import FreefallCore
import SwiftUI

/// Runs scheduled tasks when they come due, one at a time, after a spoken heads-up.
@MainActor
final class ScheduleRunner {
    static let shared = ScheduleRunner()
    private var queue: [ScheduledJob] = []
    private var timer: Timer?
    var say: ((String) -> Void)?

    func start() {
        timer = Timer.scheduledTimer(withTimeInterval: 30, repeats: true) { _ in MainActor.assumeIsolated { ScheduleRunner.shared.tick() } }
        tick()
    }

    private func tick() {
        queue += Scheduler.shared.takeDue()
        guard !AgentRunner.shared.running, Activity.shared.state == .idle, !queue.isEmpty else { return }
        let job = queue.removeFirst()
        let line = "Scheduled task: \(job.task). Starting now; say stop to cancel."
        say?(line)
        AgentOrb.shared.say(line, for: 5)
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: 4_000_000_000)
            AgentRunner.shared.start(job.task)
        }
    }

    func runNow(_ job: ScheduledJob) { AgentRunner.shared.start(job.task) }
}

/// Scheduled tasks and saved skills, in one place.
enum RoutinesWindow {
    @MainActor private static var window: NSWindow?
    @MainActor static func show() {
        if window == nil {
            let w = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 600, height: 560), styleMask: [.titled, .closable, .resizable, .fullSizeContentView],
                             backing: .buffered, defer: false)
            w.title = "Routines"
            w.titlebarAppearsTransparent = true
            w.backgroundColor = Brand.obsidian
            w.isReleasedWhenClosed = false
            w.contentView = NSHostingView(rootView: RoutinesView())
            window = w
        }
        window?.showInFront()
    }
}

struct RoutinesView: View {
    @State private var jobs = Scheduler.shared.all
    @State private var skills = Skills.shared.all()
    @State private var newSchedule = ""
    @State private var problem: String?
    private let muted = Color(NSColor(hex: 0x9CA3AF))
    private let card = Color(NSColor(hex: 0x13151A))

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                Text("Scheduled tasks").font(.system(size: 20, weight: .semibold)).foregroundColor(Color(Brand.frost)).padding(.top, 18)
                Text("Say “Octo, every weekday at 8:30 open my calendar”, or type it here. They run as agent tasks, so risky steps still ask first.")
                    .font(.system(size: 12)).foregroundColor(muted).fixedSize(horizontal: false, vertical: true)
                HStack {
                    TextField("every day at 9am summarize my unread mail", text: $newSchedule).textFieldStyle(.plain)
                        .font(.system(size: 13)).foregroundColor(Color(Brand.frost)).onSubmit(add)
                    Button("Add", action: add)
                }
                .padding(.horizontal, 12).frame(height: 36).background(RoundedRectangle(cornerRadius: 10).fill(card))
                if let problem { Text(problem).font(.system(size: 11)).foregroundColor(.white) }
                ForEach(jobs) { j in
                    HStack(alignment: .top) {
                        VStack(alignment: .leading, spacing: 3) {
                            Text(j.task).font(.system(size: 13, weight: .medium)).foregroundColor(Color(Brand.frost))
                            Text("\(j.rule.summary) · next \(j.nextRun.formatted(date: .abbreviated, time: .shortened))")
                                .font(.system(size: 11)).foregroundColor(muted)
                        }
                        Spacer()
                        Button("Run now") { ScheduleRunner.shared.runNow(j) }.font(.system(size: 11))
                        Toggle("", isOn: Binding(get: { j.enabled }, set: { Scheduler.shared.setEnabled(j.id, $0); reload() })).toggleStyle(.switch).labelsHidden()
                        Button { Scheduler.shared.remove(j.id); reload() } label: { Image(systemName: "trash") }.buttonStyle(.plain).foregroundColor(muted)
                    }
                    .padding(10).background(RoundedRectangle(cornerRadius: 10).fill(card))
                }
                if jobs.isEmpty { Text("Nothing scheduled.").font(.system(size: 12)).foregroundColor(Color(Brand.slate)) }

                Text("Skills").font(.system(size: 20, weight: .semibold)).foregroundColor(Color(Brand.frost)).padding(.top, 10)
                Text("How-tos the agent loads when a task matches. Ask “remember how to do this as a skill” after a task, or drop SKILL.md folders (Hermes or Claude format) into the skills folder.")
                    .font(.system(size: 12)).foregroundColor(muted).fixedSize(horizontal: false, vertical: true)
                ForEach(skills) { s in
                    HStack(alignment: .top) {
                        VStack(alignment: .leading, spacing: 3) {
                            Text(s.name).font(.system(size: 13, weight: .medium, design: .monospaced)).foregroundColor(Color(Brand.frost))
                            Text(s.description).font(.system(size: 11)).foregroundColor(muted)
                        }
                        Spacer()
                        Button("Edit") { NSWorkspace.shared.open(s.folder.appendingPathComponent("SKILL.md")) }.font(.system(size: 11))
                        Button { Skills.shared.delete(s.name); reload() } label: { Image(systemName: "trash") }.buttonStyle(.plain).foregroundColor(muted)
                    }
                    .padding(10).background(RoundedRectangle(cornerRadius: 10).fill(card))
                }
                if skills.isEmpty { Text("No skills yet.").font(.system(size: 12)).foregroundColor(Color(Brand.slate)) }
                Button("Open skills folder") { NSWorkspace.shared.open(Skills.shared.dir) }.font(.system(size: 12)).padding(.bottom, 16)
            }
            .padding(.horizontal, 22)
        }
        .frame(minWidth: 520, minHeight: 440)
        .background(Color(Brand.obsidian))
        .preferredColorScheme(.dark)
        .onAppear(perform: reload)
    }

    private func add() {
        guard let p = ScheduleParser.parse(newSchedule) else { problem = "Couldn't find a time in that. Try “every weekday at 8:30 …” or “tomorrow at 7pm …”."; return }
        Scheduler.shared.add(ScheduledJob(task: p.task, rule: p.rule))
        newSchedule = ""; problem = nil; reload()
    }

    private func reload() { jobs = Scheduler.shared.all; skills = Skills.shared.all() }
}
