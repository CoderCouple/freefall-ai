import AppKit
import SwiftUI

/// What Freefall is doing right now. Everything that shows activity (the island, the menu
/// bar icon) reads from here, so they never disagree.
@MainActor
final class Activity: ObservableObject {
    static let shared = Activity()

    enum State: Equatable {
        case idle, listening, thinking, guiding(step: Int, of: Int), answering, error
        /// Agent mode: doing step n, or waiting for the user to approve something.
        case executing(step: Int), approval

        var label: String {
            switch self {
            case .idle: return ""
            case .listening: return "LISTENING"
            case .thinking: return "THINKING"
            case .guiding(let s, let n): return n > 1 ? "GUIDING \(s)/\(n)" : "GUIDING"
            case .answering: return "ANSWERING"
            case .error: return "NEEDS YOU"
            case .executing(let n): return "EXECUTING \(n)"
            case .approval: return "APPROVAL"
            }
        }
    }

    @Published private(set) var state: State = .idle
    @Published private(set) var text = ""
    @Published var level: CGFloat = 0
    var onChange: ((State) -> Void)?
    private var idleTimer: Task<Void, Never>?

    func set(_ s: State, _ t: String? = nil) {
        idleTimer?.cancel()
        if let t { text = t }
        if s != state { state = s; onChange?(s) }
    }

    /// Return to idle after a short hold, so the last answer stays readable.
    func settle(after seconds: Double) {
        idleTimer?.cancel()
        idleTimer = Task { [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
            guard !Task.isCancelled else { return }
            self?.set(.idle, "")
        }
    }
}

/// The black island that hangs from the notch (or just under the menu bar on Macs without
/// one) whenever Freefall is listening, thinking, guiding or answering. Hidden when idle.
@MainActor
final class Island {
    private let panel: NSPanel
    private let activity = Activity.shared
    private var cancellable: Any?
    static let width: CGFloat = 500

    init() {
        panel = NSPanel(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = false
        panel.ignoresMouseEvents = true
        // Above the menu bar, so it can merge with the notch.
        panel.level = NSWindow.Level(rawValue: Int(CGWindowLevelForKey(.mainMenuWindow)) + 2)
        panel.collectionBehavior = [.canJoinAllSpaces, .stationary, .fullScreenAuxiliary, .ignoresCycle]
        panel.contentView = NSHostingView(rootView: IslandView(activity: activity, notch: Self.hasNotch))
    }

    func start() {
        place()
        NotificationCenter.default.addObserver(forName: NSApplication.didChangeScreenParametersNotification, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in self?.place() }
        }
        panel.orderFrontRegardless()
    }

    static var mainScreen: NSScreen? { NSScreen.screens.first }
    static var hasNotch: Bool { (mainScreen?.safeAreaInsets.top ?? 0) > 0 }

    private func place() {
        guard let s = Self.mainScreen else { return }
        let h: CGFloat = 140   // room to grow; the view draws only what it needs from the top
        let x = s.frame.midX - Self.width / 2
        // Notch: flush with the top edge so the island grows out of it. Otherwise: just under the menu bar.
        let top = Self.hasNotch ? s.frame.maxY : s.visibleFrame.maxY - 6
        panel.setFrame(NSRect(x: x, y: top - h, width: Self.width, height: h), display: true)
    }
}

struct IslandView: View {
    @ObservedObject var activity: Activity
    let notch: Bool

    private var visible: Bool { activity.state != .idle }

    var body: some View {
        VStack(spacing: 0) {
            if visible {
                HStack(spacing: 12) {
                    leading.frame(width: 26)
                    Text(activity.text.isEmpty ? placeholder : activity.text)
                        .font(.system(size: 13, design: .monospaced))
                        .foregroundColor(activity.text.isEmpty ? Color(Brand.slate) : Color(Brand.frost))
                        .lineLimit(1).truncationMode(.head)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    HStack(spacing: 6) {
                        if activity.state == .listening {
                            Circle().fill(Color(NSColor(hex: 0xF87171))).frame(width: 6, height: 6)
                        }
                        Text(activity.state.label)
                            .font(.system(size: 11, weight: .semibold, design: .monospaced))
                            .tracking(1.2)
                            .foregroundColor(activity.state == .error || activity.state == .approval ? Color(NSColor(hex: 0xFBBF24)) : Color(Brand.periwinkle))
                    }
                }
                .padding(.horizontal, 22)
                .padding(.top, notch ? 34 : 0)
                .frame(width: Island.width, height: notch ? 66 : 38)
                .background(
                    UnevenRoundedRectangle(topLeadingRadius: notch ? 0 : 19, bottomLeadingRadius: notch ? 22 : 19,
                                           bottomTrailingRadius: notch ? 22 : 19, topTrailingRadius: notch ? 0 : 19)
                        .fill(Color.black)
                        .shadow(color: .black.opacity(0.45), radius: 14, y: 8)
                )
                .transition(.move(edge: .top).combined(with: .opacity))
            }
            Spacer(minLength: 0)
        }
        .frame(width: Island.width, height: 140)
        .animation(NSWorkspace.shared.accessibilityDisplayShouldReduceMotion ? nil : .spring(response: 0.22, dampingFraction: 0.85), value: visible)
        .animation(.easeOut(duration: 0.12), value: activity.state)
    }

    private var placeholder: String {
        switch activity.state {
        case .listening: return "Listening…"
        case .thinking: return "Looking…"
        default: return ""
        }
    }

    @ViewBuilder private var leading: some View {
        switch activity.state {
        case .listening:
            HStack(spacing: 2) {
                ForEach(0..<5, id: \.self) { i in
                    let k: [CGFloat] = [0.4, 0.75, 1, 0.6, 0.35]
                    Capsule().fill(Color(Brand.periwinkle)).frame(width: 3, height: max(4, 22 * k[i] * max(0.25, activity.level)))
                }
            }
        case .thinking:
            TimelineView(.animation) { t in
                let phase = Int(t.date.timeIntervalSinceReferenceDate * 6) % 3
                MarkSteps(lit: phase).frame(width: 16, height: 18)
            }
        default:
            MarkShape().fill(Color(Brand.periwinkle)).frame(width: 16, height: 18)
        }
    }
}

/// The mark with one chevron lit at a time: the "falling" thinking animation.
struct MarkSteps: View {
    let lit: Int
    var body: some View {
        ZStack {
            ForEach(0..<3, id: \.self) { i in
                ChevronPart(index: i).fill(Color(Brand.periwinkle).opacity(i == lit ? 1 : 0.3))
            }
        }
    }
}

struct ChevronPart: Shape {
    let index: Int
    func path(in r: CGRect) -> Path {
        let all: [[(CGFloat, CGFloat)]] = [
            [(0, 0), (50, 45), (100, 0), (100, 22), (50, 67), (0, 22)],
            [(15, 43.5), (50, 75), (85, 43.5), (85, 61.5), (50, 93), (15, 61.5)],
            [(30, 83), (50, 101), (70, 83), (70, 97), (50, 115), (30, 97)],
        ]
        let s = min(r.width / 100, r.height / 115)
        var p = Path()
        p.addLines(all[index].map { CGPoint(x: r.midX - 50 * s + $0.0 * s, y: r.midY - 57.5 * s + $0.1 * s) })
        p.closeSubpath()
        return p
    }
}
