import MergeTetherRemote
import SwiftUI

struct RemoteAgentContextContent: View {
    let target: RemoteAgentContextTarget
    let model: RemotePhoneModel
    let card: RemoteCard
    var editFromPreview: (() -> Void)?

    @Environment(\.dismiss) private var dismiss
    @State private var initial: MRAgentContextSnapshot?
    @State private var failed = false
    @State private var loadID = UUID()

    private var reference: String {
        guard let number = card.mergeRequestIID else { return card.title }
        return "\(card.project) \(card.service.numberPrefix)\(number)"
    }

    var body: some View {
        Group {
            if let initial {
                if let editFromPreview {
                    MRAgentContextPreview(text: initial.text, edit: editFromPreview)
                } else {
                    MRAgentContextEditor(reference: reference, initial: initial, current: {
                        await model.readAgentContext(target)
                    }) { text, expected, decision in
                        await model.applyAgentContext(text, to: target, expected: expected, decision: decision)
                    }
                }
            } else {
                VStack(spacing: 16) {
                    if failed {
                        Text(.MRAgentContext.agentContextLoadFailed)
                            .multilineTextAlignment(.center)
                        Button(.MRAgentContext.agentContextRetry) { loadID = UUID() }
                    } else {
                        ProgressView { Text(.MRAgentContext.agentContextTitle) }
                    }
                    if editFromPreview == nil {
                        Button(.MRAgentContext.agentContextCancel, role: .cancel) { dismiss() }
                    }
                }
                .padding()
                .frame(width: 280)
            }
        }
        .task(id: loadID) {
            guard initial == nil else { return }
            failed = false
            let snapshot = await model.readAgentContext(target)
            guard !Task.isCancelled else { return }
            initial = snapshot
            failed = snapshot == nil
        }
        .onChange(of: model.state.board?.hostSession) { dismiss() }
        .onChange(of: model.state.board?.account) { dismiss() }
    }
}

struct RemoteAgentContextBadge: View {
    let card: RemoteCard
    let model: RemotePhoneModel
    @Binding var editor: RemoteAgentContextTarget?

    var body: some View {
        BoardBadgePopover {
            MRAgentContextBadgeLabel()
        } popover: {
            if let target = model.agentContextTarget(for: card) {
                RemoteAgentContextContent(target: target, model: model, card: card) {
                    editor = target
                }
            } else {
                Text(.MRAgentContext.agentContextLoadFailed).padding().frame(width: 280)
            }
        }
    }
}
