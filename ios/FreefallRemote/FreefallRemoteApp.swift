import FFBridge
import SwiftUI

@main
struct FreefallRemoteApp: App {
    @State private var model = RemoteModel()
    @Environment(\.scenePhase) private var scenePhase

    var body: some Scene {
        WindowGroup {
            RootView()
                .environment(model)
                .preferredColorScheme(.dark)
                .tint(FF.periwinkle)
        }
        .onChange(of: scenePhase) { _, phase in
            model.scenePhaseChanged(active: phase == .active)
        }
    }
}

struct RootView: View {
    @Environment(RemoteModel.self) private var model
    @State private var tab = Tab.remote
    @State private var linkedPayload: PairingPayload?

    enum Tab { case remote, approvals, screen }

    var body: some View {
        Group {
            if model.paired == nil {
                PairView(initialPayload: linkedPayload)
            } else {
                TabView(selection: $tab) {
                    HomeView()
                        .tabItem { Label("Remote", systemImage: "dot.radiowaves.left.and.right") }
                        .tag(Tab.remote)
                    ApprovalsView()
                        .tabItem { Label("Approvals", systemImage: "checkmark.shield") }
                        .badge(model.approval == nil ? 0 : 1)
                        .tag(Tab.approvals)
                    ScreenView()
                        .tabItem { Label("Screen", systemImage: "rectangle.on.rectangle") }
                        .tag(Tab.screen)
                }
                .onChange(of: model.approvalArrivals) { _, _ in tab = .approvals }
            }
        }
        .background(FF.obsidian.ignoresSafeArea())
        // Scanning the Mac's QR with the Camera app opens freefall://pair?… here.
        .onOpenURL { url in
            if let payload = try? PairingPayload(url: url.absoluteString), model.paired == nil {
                linkedPayload = payload
            }
        }
    }
}
