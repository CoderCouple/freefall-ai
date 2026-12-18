import AppKit
import FreefallCore
import SwiftUI

/// Search past conversations; choose how long history is kept; delete it.
enum HistoryWindow {
    @MainActor private static var window: NSWindow?

    @MainActor static func show() {
        if window == nil {
            let w = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 560, height: 560),
                             styleMask: [.titled, .closable, .resizable, .fullSizeContentView], backing: .buffered, defer: false)
            w.title = "History"
            w.titlebarAppearsTransparent = true
            w.backgroundColor = Brand.obsidian
            w.isReleasedWhenClosed = false
            w.contentView = NSHostingView(rootView: HistoryView(model: HistoryModel()))
            window = w
        }
        window?.showInFront()
    }
}

@MainActor
final class HistoryModel: ObservableObject {
    @Published var query = "" { didSet { refresh() } }
    @Published var hits: [TranscriptStore.Hit] = []
    @Published var days = TranscriptStore.retentionDays {
        didSet { TranscriptStore.retentionDays = days; TranscriptStore.shared.prune(); refresh() }
    }
    @Published var total = 0
    init() { refresh() }
    func refresh() {
        hits = TranscriptStore.shared.search(query, limit: 50)
        total = TranscriptStore.shared.count
    }
}

struct HistoryView: View {
    @ObservedObject var model: HistoryModel
    private let muted = Color(NSColor(hex: 0x9CA3AF))

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("History").font(.system(size: 20, weight: .semibold)).foregroundColor(Color(Brand.frost)).padding(.top, 18)
            HStack {
                Image(systemName: "magnifyingglass").foregroundColor(muted)
                TextField("Search what you asked and what Freefall did…", text: $model.query).textFieldStyle(.plain)
                    .font(.system(size: 13)).foregroundColor(Color(Brand.frost))
            }
            .padding(.horizontal, 12).frame(height: 36)
            .background(RoundedRectangle(cornerRadius: 10).fill(Color(NSColor(hex: 0x13151A))).overlay(RoundedRectangle(cornerRadius: 10).stroke(Color(NSColor(hex: 0x30343E)))))

            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    ForEach(model.hits) { h in
                        VStack(alignment: .leading, spacing: 4) {
                            HStack(spacing: 8) {
                                Text(h.mode.uppercased()).font(.system(size: 9, weight: .bold, design: .monospaced))
                                    .foregroundColor(Color(Brand.periwinkle))
                                Text(h.at.formatted(date: .abbreviated, time: .shortened)).font(.system(size: 11)).foregroundColor(Color(Brand.slate))
                            }
                            Text(h.request).font(.system(size: 13, weight: .medium)).foregroundColor(Color(Brand.frost))
                            Text(h.outcome).font(.system(size: 12)).foregroundColor(muted).lineLimit(3)
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(10)
                        .background(RoundedRectangle(cornerRadius: 10).fill(Color(NSColor(hex: 0x13151A))))
                    }
                    if model.hits.isEmpty {
                        Text(model.total == 0 ? "No history yet." : "Nothing matches.").font(.system(size: 12)).foregroundColor(Color(Brand.slate))
                    }
                }
            }

            HStack {
                Picker("Keep history", selection: $model.days) {
                    Text("Off").tag(0); Text("7 days").tag(7); Text("30 days").tag(30); Text("90 days").tag(90)
                }
                .frame(width: 220)
                Spacer()
                Text("\(model.total) saved").font(.system(size: 11)).foregroundColor(Color(Brand.slate))
                Button("Delete all") { TranscriptStore.shared.deleteAll(); model.refresh() }
            }
            .font(.system(size: 12))
            Text("Saved on this Mac: what you asked and what Freefall said or did. Never screenshots; passwords and keys are masked.")
                .font(.system(size: 11)).foregroundColor(Color(Brand.slate)).padding(.bottom, 16)
        }
        .padding(.horizontal, 22)
        .frame(minWidth: 480, minHeight: 440)
        .background(Color(Brand.obsidian))
        .preferredColorScheme(.dark)
    }
}
