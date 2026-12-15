import SwiftUI

struct DraftPublicationNotice: View {
    let result: DraftPublicationResult
    let dismiss: () -> Void

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Image(systemName: result.needsAttention ? "exclamationmark.triangle" : "checkmark.circle")
                .foregroundStyle(result.needsAttention ? Color.orange : Color.green)
                .accessibilityHidden(true)
            Text(verbatim: result.message)
                .fixedSize(horizontal: false, vertical: true)
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
            Button(action: dismiss) { Image(systemName: "xmark") }
                .buttonStyle(.plain)
                .accessibilityLabel(Text(.CommandCenter.commandCenterClose))
        }
        .font(.callout)
        .accessibilityIdentifier("draft-publication-result")
        .task(id: result) {
            guard !result.needsAttention else { return }
            do { try await Task.sleep(for: AutomationToggleNoticeCenter.displayDuration) } catch { return }
            dismiss()
        }
    }
}

struct DraftPublicationWarnings: View {
    let drafts: [GitLabDraftNote]

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            ForEach(drafts.compactMap(DraftPublicationRisk.init)) { risk in
                VStack(alignment: .leading, spacing: 2) {
                    ForEach(Array(risk.messages.enumerated()), id: \.offset) { _, message in
                        Label { Text(message).textSelection(.enabled) } icon: {
                            Image(systemName: "exclamationmark.triangle")
                        }
                    }
                }
                .accessibilityIdentifier("draft-publication-warning-\(risk.id)")
            }
        }
        .font(.caption)
        .foregroundStyle(.orange)
        .fixedSize(horizontal: false, vertical: true)
    }
}

struct DraftPublicationCheckbox: View {
    let draft: GitLabDraftNote
    @Binding var selection: DraftPublicationSelection
    var disabled = false

    var body: some View {
        Toggle(isOn: Binding(get: { selection.isSelected(draft) }, set: {
            selection.setSelected($0, draft: draft)
        })) {
            Text(.DraftPublication.draftPublicationSelect)
        }
        .toggleStyle(.checkbox)
        .labelsHidden()
        .controlSize(.small)
        .disabled(disabled || !DraftPublicationSelection.canSelect(draft))
        .help(Text(.DraftPublication.draftPublicationSelect))
        .accessibilityLabel(Text(.DraftPublication.draftPublicationSelect))
        .accessibilityIdentifier("select-draft-\(draft.id ?? 0)")
    }
}
