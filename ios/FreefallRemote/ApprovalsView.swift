import FFBridge
import SwiftUI

struct ApprovalsView: View {
    @Environment(RemoteModel.self) private var model

    var body: some View {
        ZStack {
            FF.obsidian.ignoresSafeArea()
            VStack(alignment: .leading, spacing: 16) {
                Text("Approvals").font(FF.sans(28, .bold)).foregroundStyle(FF.frost)
                if let request = model.approval {
                    ApprovalCard(request: request, approve: model.approve, deny: model.deny)
                } else {
                    Card {
                        Label12(text: "Nothing waiting")
                        Text("When Freefall wants to do something risky on your Mac, it asks here.")
                            .font(FF.sans(15)).foregroundStyle(FF.muted)
                    }
                }
                Spacer()
            }
            .padding(20)
        }
    }
}

struct ApprovalCard: View {
    let request: ApprovalRequest
    let approve: () -> Void
    let deny: () -> Void

    var body: some View {
        TimelineView(.periodic(from: .now, by: 1)) { context in
            let left = max(0, Int(request.expires.timeIntervalSince(context.date).rounded(.up)))
            let expired = left == 0
            Card {
                HStack {
                    Label12(text: "Approval")
                    Spacer()
                    Text(expired ? "EXPIRED" : "\(left)s")
                        .font(FF.mono(13, .bold))
                        .foregroundStyle(expired ? FF.error : (left <= 10 ? FF.warning : FF.muted))
                        .monospacedDigit()
                }
                Text(request.summary).font(FF.sans(20, .semibold)).foregroundStyle(FF.frost)
                if !request.details.isEmpty {
                    Text(request.details)
                        .font(FF.mono(13, .regular))
                        .foregroundStyle(FF.glacier)
                        .padding(12)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(FF.graphite, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                        .textSelection(.enabled)
                }
                HStack(spacing: 12) {
                    Button(action: deny) {
                        Text("Deny").frame(maxWidth: .infinity, minHeight: 52)
                    }
                    .buttonStyle(.plain)
                    .foregroundStyle(FF.frost)
                    .background(FF.elevated, in: RoundedRectangle(cornerRadius: 14, style: .continuous))

                    Button(action: approve) {
                        Text("Approve once").frame(maxWidth: .infinity, minHeight: 52)
                    }
                    .buttonStyle(.plain)
                    .foregroundStyle(FF.obsidian)
                    .background(expired ? FF.slate : FF.periwinkle, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                    .disabled(expired)
                }
                .font(FF.sans(16, .semibold))
                Text("Expired requests count as denied. Broader approvals can only be given on the Mac.")
                    .font(FF.sans(12)).foregroundStyle(FF.slate)
            }
        }
    }
}
