import SwiftUI

/// The Mac's screen, live while this tab is open. Tap for full screen; pinch to zoom.
struct ScreenView: View {
    @Environment(RemoteModel.self) private var model
    @State private var fullScreen = false

    var body: some View {
        ZStack {
            FF.obsidian.ignoresSafeArea()
            VStack(alignment: .leading, spacing: 16) {
                HStack {
                    Text("Screen").font(FF.sans(28, .bold)).foregroundStyle(FF.frost)
                    Spacer()
                    liveBadge
                }
                Group {
                    if let image = model.thumbnail {
                        Image(uiImage: image).resizable().scaledToFit()
                            .onTapGesture { fullScreen = true }
                    } else {
                        VStack(spacing: 8) {
                            if model.link == .connected { ProgressView().tint(FF.frost) }
                            else { Image(systemName: "display").font(.system(size: 30)).foregroundStyle(FF.slate) }
                            Text(model.link == .connected ? "Connecting to your screen…" : "Not connected to your Mac")
                                .font(FF.sans(15)).foregroundStyle(FF.muted)
                        }
                        .frame(maxWidth: .infinity, minHeight: 220)
                    }
                }
                .background(FF.carbon, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
                .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: 16, style: .continuous).strokeBorder(FF.border))

                Button(action: model.togglePause) {
                    Label(model.paused ? "Resume live view" : "Pause", systemImage: model.paused ? "play.fill" : "pause.fill")
                        .font(FF.sans(16, .semibold))
                        .frame(maxWidth: .infinity, minHeight: 52)
                        .foregroundStyle(FF.obsidian)
                        .background(FF.periwinkle, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                }
                .buttonStyle(.plain)
                .disabled(model.link != .connected)
                .opacity(model.link == .connected ? 1 : 0.4)

                Text("Live only while this tab is open. Frames go straight from your Mac over your Wi-Fi, encrypted, and are never stored.")
                    .font(FF.sans(12)).foregroundStyle(FF.slate)
                Spacer()
            }
            .padding(20)
        }
        .onAppear { model.viewerAppeared() }
        .onDisappear { model.viewerLeft() }
        .fullScreenCover(isPresented: $fullScreen) { FullScreenView(close: { fullScreen = false }) }
    }

    private var liveBadge: some View {
        HStack(spacing: 6) {
            Circle().fill(model.live && model.fps > 0 ? Color.white : FF.slate).frame(width: 7, height: 7)
            Text(model.live ? (model.fps > 0 ? "LIVE · \(model.fps) FPS" : "LIVE") : "PAUSED")
                .font(FF.mono(11)).tracking(1.2).foregroundStyle(model.live ? FF.frost : FF.slate)
        }
    }
}

/// Edge to edge, rotate the phone for a wide screen, pinch to zoom, drag to pan.
private struct FullScreenView: View {
    @Environment(RemoteModel.self) private var model
    let close: () -> Void
    @State private var zoom: CGFloat = 1
    @State private var lastZoom: CGFloat = 1
    @State private var offset: CGSize = .zero
    @State private var lastOffset: CGSize = .zero

    var body: some View {
        ZStack(alignment: .topTrailing) {
            Color.black.ignoresSafeArea()
            if let image = model.thumbnail {
                Image(uiImage: image).resizable().scaledToFit()
                    .scaleEffect(zoom).offset(offset)
                    .gesture(MagnifyGesture()
                        .onChanged { zoom = max(1, min(5, lastZoom * $0.magnification)) }
                        .onEnded { _ in lastZoom = zoom; if zoom == 1 { offset = .zero; lastOffset = .zero } })
                    .simultaneousGesture(DragGesture()
                        .onChanged { g in if zoom > 1 { offset = CGSize(width: lastOffset.width + g.translation.width, height: lastOffset.height + g.translation.height) } }
                        .onEnded { _ in lastOffset = offset })
                    .onTapGesture(count: 2) { withAnimation { zoom = 1; lastZoom = 1; offset = .zero; lastOffset = .zero } }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            Button(action: close) {
                Image(systemName: "xmark").font(.system(size: 15, weight: .bold)).foregroundStyle(.white)
                    .frame(width: 36, height: 36).background(.black.opacity(0.6), in: Circle())
            }
            .padding(16)
        }
        .statusBarHidden()
        .onAppear { model.viewerAppeared() }
        .onDisappear { model.viewerLeft() }
    }
}
