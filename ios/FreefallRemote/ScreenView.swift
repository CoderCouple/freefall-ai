import SwiftUI

/// The Mac sends a thumbnail only when asked, one at a time.
struct ScreenView: View {
    @Environment(RemoteModel.self) private var model

    var body: some View {
        ZStack {
            FF.obsidian.ignoresSafeArea()
            VStack(alignment: .leading, spacing: 16) {
                Text("Screen").font(FF.sans(28, .bold)).foregroundStyle(FF.frost)
                Group {
                    if let image = model.thumbnail {
                        Image(uiImage: image).resizable().scaledToFit()
                    } else {
                        VStack(spacing: 8) {
                            Image(systemName: "display").font(.system(size: 30)).foregroundStyle(FF.slate)
                            Text("No snapshot yet").font(FF.sans(15)).foregroundStyle(FF.muted)
                        }
                        .frame(maxWidth: .infinity, minHeight: 220)
                    }
                }
                .background(FF.carbon, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
                .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: 16, style: .continuous).strokeBorder(FF.border))

                if let taken = model.thumbnailTakenAt {
                    TimelineView(.periodic(from: .now, by: 1)) { context in
                        Text("TAKEN \(Int(max(0, context.date.timeIntervalSince(taken))))S AGO")
                            .font(FF.mono(11)).tracking(1.2).foregroundStyle(FF.slate)
                    }
                }

                Button(action: model.requestThumbnail) {
                    HStack {
                        if model.awaitingThumbnail { ProgressView().tint(FF.obsidian) }
                        Text(model.thumbnail == nil ? "Show my screen" : "Refresh")
                    }
                    .font(FF.sans(16, .semibold))
                    .frame(maxWidth: .infinity, minHeight: 52)
                    .foregroundStyle(FF.obsidian)
                    .background(FF.periwinkle, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                }
                .buttonStyle(.plain)
                .disabled(model.link != .connected)
                .opacity(model.link == .connected ? 1 : 0.4)

                Text("Your Mac takes one snapshot per request. Nothing is streamed or stored.")
                    .font(FF.sans(12)).foregroundStyle(FF.slate)
                Spacer()
            }
            .padding(20)
        }
    }
}
