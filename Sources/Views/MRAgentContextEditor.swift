import MergeTetherRemote
import SwiftUI

struct MRAgentContextMenuButton: View {
    let edit: () -> Void

    var body: some View {
        Button(action: edit) {
            Label(.MRAgentContext.agentContextMenu, systemImage: "note.text")
        }
        .accessibilityIdentifier("mr.agent-context.edit")
    }
}

struct MRAgentContextBadgeLabel: View {
    var body: some View {
        Label(.MRAgentContext.agentContextBadge, systemImage: "note.text")
            .font(.caption2.weight(.semibold))
            .foregroundStyle(Color.accentColor)
            .padding(.horizontal, 6).padding(.vertical, 2)
            .background(Color.accentColor.opacity(0.12), in: Capsule())
            .fixedSize()
            #if os(iOS)
            .contentShape(.interaction, CardControlHitArea(anchor: .top))
            #endif
            .accessibilityIdentifier("mr.agent-context.badge")
    }
}

struct MRAgentContextPreview: View {
    let text: String
    let edit: () -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var editRequested = false

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text(.MRAgentContext.agentContextTitle)
                    .font(.headline).accessibilityAddTraits(.isHeader)
                Spacer()
                Button {
                    editRequested = true
                    dismiss()
                } label: {
                    Label(.MRAgentContext.agentContextEdit, systemImage: "pencil")
                }
                .buttonStyle(.bordered)
                .accessibilityIdentifier("mr.agent-context.preview-edit")
            }
            ViewThatFits(in: .vertical) {
                content
                ScrollView { content }.scrollBounceBehavior(.basedOnSize)
            }
            .frame(maxHeight: 280)
        }
        .foregroundStyle(.primary)
        .multilineTextAlignment(.leading)
        .padding(14)
        .frame(width: 300)
        // The card can present the editor once its popover has closed.
        .onDisappear {
            guard editRequested else { return }
            editRequested = false
            edit()
        }
    }

    private var content: some View {
        Text(verbatim: text)
            .font(.body)
            .lineLimit(nil)
            .textSelection(.enabled)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// Keep the unsaved copy local to the sheet. The active task may change while the user is typing.
@MainActor @Observable final class MRAgentContextDraft {
    typealias Read = @MainActor () async -> MRAgentContextSnapshot?
    typealias Apply = @MainActor (String, MRAgentContextSnapshot, MRAgentContextDecision) async -> MRAgentContextResult

    private let initial: MRAgentContextSnapshot
    private let current: Read
    private let apply: Apply
    var text: String
    var confirmation: MRAgentContextSnapshot?
    private(set) var saving = false
    private(set) var result: MRAgentContextResult?

    init(initial: MRAgentContextSnapshot, current: @escaping Read, apply: @escaping Apply) {
        self.initial = initial
        self.current = current
        self.apply = apply
        text = initial.text
    }

    private var trimmed: String { text.trimmingCharacters(in: .whitespacesAndNewlines) }
    var tooLong: Bool { trimmed.utf8.count > MRAgentContextSnapshot.maximumBytes }
    var canApply: Bool {
        !saving && result != .saved && result != .restartFailed && !tooLong && trimmed != initial.text
    }

    func submit(_ decision: MRAgentContextDecision = .apply, confirmed: MRAgentContextSnapshot? = nil) async {
        guard canApply, confirmation == nil || confirmed != nil else { return }
        let value = trimmed
        saving = true
        defer { saving = false }
        result = nil
        let snapshot: MRAgentContextSnapshot? = if let confirmed { confirmed } else { await current() }
        guard let snapshot else {
            result = .failed
            return
        }
        guard snapshot.revision == initial.revision, snapshot.text == initial.text else {
            result = .changed
            return
        }
        if snapshot.activityID != nil && decision == .apply {
            confirmation = snapshot
            return
        }
        result = await apply(value, snapshot, decision)
    }
}

struct MRAgentContextEditor: View {
    let reference: String
    @State private var draft: MRAgentContextDraft
    @Environment(\.dismiss) private var dismiss
    @FocusState private var focused: Bool

    init(reference: String, initial: MRAgentContextSnapshot, current: @escaping MRAgentContextDraft.Read,
         apply: @escaping MRAgentContextDraft.Apply) {
        self.reference = reference
        _draft = State(initialValue: MRAgentContextDraft(initial: initial, current: current, apply: apply))
    }

    var body: some View {
        sheet
            .interactiveDismissDisabled(draft.saving)
            .onAppear { focused = true }
            .alert(Text(.MRAgentContext.agentContextRestartTitle), isPresented: Binding(
                get: { draft.confirmation != nil }, set: { if !$0 { draft.confirmation = nil } }
            ), presenting: draft.confirmation) { snapshot in
                Button(.MRAgentContext.agentContextRestart) { submit(.restart, confirmed: snapshot) }
                Button(.MRAgentContext.agentContextSaveOnly) { submit(.saveOnly, confirmed: snapshot) }
                Button(.MRAgentContext.agentContextCancel, role: .cancel) {}
            } message: { _ in
                Text(.MRAgentContext.agentContextRestartMessage)
            }
    }

    private var sheet: some View {
        #if os(macOS)
        VStack(alignment: .leading, spacing: 16) {
            Text(.MRAgentContext.agentContextTitle)
                .font(.title2.weight(.semibold)).accessibilityAddTraits(.isHeader)
            fields
            HStack {
                Spacer()
                if draft.saving { ProgressView().controlSize(.small) }
                cancel.keyboardShortcut(.cancelAction)
                applyButton.buttonStyle(.borderedProminent).keyboardShortcut(.return, modifiers: .command)
            }
        }
        .controlSize(.regular)
        .padding(20)
        .frame(minWidth: 480, idealWidth: 640, minHeight: 360, idealHeight: 460)
        #else
        NavigationStack {
            GeometryReader { geometry in
                ScrollView {
                    fields
                        .frame(minHeight: max(300, geometry.size.height - 40), alignment: .topLeading)
                        .padding(20)
                }
                .scrollDismissesKeyboard(.interactively)
                .scrollBounceBehavior(.basedOnSize)
            }
            .navigationTitle(Text(.MRAgentContext.agentContextTitle))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { cancel }
                ToolbarItem(placement: .confirmationAction) {
                    if draft.saving { ProgressView() }
                    else { applyButton }
                }
            }
        }
        #endif
    }

    private var fields: some View {
        @Bindable var draft = draft
        return VStack(alignment: .leading, spacing: 12) {
            Text(verbatim: reference)
                .font(.callout.monospaced()).lineLimit(2).truncationMode(.middle)
            Text(.MRAgentContext.agentContextHelp)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            TextEditor(text: $draft.text)
                .font(.body)
                .focused($focused)
                .scrollContentBackground(.hidden)
                .padding(8)
                .frame(minHeight: 150, maxHeight: .infinity)
                .background(.background, in: RoundedRectangle(cornerRadius: 8))
                .overlay {
                    RoundedRectangle(cornerRadius: 8)
                        .strokeBorder(focused ? Color.accentColor : .secondary.opacity(0.4), lineWidth: focused ? 2 : 1)
                        .allowsHitTesting(false)
                }
                .overlay(alignment: .topLeading) {
                    if draft.text.isEmpty {
                        Text(.MRAgentContext.agentContextExample)
                            .foregroundStyle(.tertiary)
                            .padding(14)
                            .allowsHitTesting(false)
                            .accessibilityHidden(true)
                    }
                }
                .disabled(draft.saving || draft.result == .restartFailed)
                .accessibilityLabel(Text(.MRAgentContext.agentContextTitle))
                .accessibilityHint(Text(.MRAgentContext.agentContextExample))
                .accessibilityIdentifier("mr.agent-context.text")
            if let message {
                Label(message, systemImage: "exclamationmark.triangle")
                    .font(.callout).foregroundStyle(.orange)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private var message: LocalizedStringResource? {
        if draft.tooLong { return .MRAgentContext.agentContextTooLong(MRAgentContextSnapshot.maximumBytes / 1024) }
        switch draft.result {
        case .changed: return .MRAgentContext.agentContextChanged
        case .failed: return .MRAgentContext.agentContextFailed
        case .restartFailed: return .MRAgentContext.agentContextRestartFailed
        case .saved, nil: return nil
        }
    }

    private var cancel: some View {
        Button(draft.result == .restartFailed ? .MRAgentContext.agentContextClose : .MRAgentContext.agentContextCancel,
               role: .cancel) { dismiss() }
            .disabled(draft.saving)
    }

    @ViewBuilder private var applyButton: some View {
        if draft.result != .restartFailed {
            Button(.MRAgentContext.agentContextApply) { submit() }
                .disabled(!draft.canApply)
                .accessibilityIdentifier("mr.agent-context.apply")
        }
    }

    private func submit(_ decision: MRAgentContextDecision = .apply, confirmed: MRAgentContextSnapshot? = nil) {
        Task {
            await draft.submit(decision, confirmed: confirmed)
            if draft.result == .saved { dismiss() }
        }
    }
}

#if os(macOS)
struct MRAgentContextPresentation: Identifiable {
    let id = UUID()
    let item: MergeRequestAttentionMonitor.Item
    let initial: MRAgentContextSnapshot

    @MainActor init?(item: MergeRequestAttentionMonitor.Item, monitor: TodoMonitorService) {
        guard let snapshot = monitor.agentContext(for: item) else { return nil }
        self.item = item
        initial = snapshot
    }

    @MainActor func editor(monitor: TodoMonitorService) -> MRAgentContextEditor {
        let reference = "\(item.url.gitLabProjectPath) \(item.url.requestReference(item.id.iid))"
        return MRAgentContextEditor(reference: reference, initial: initial, current: {
            monitor.agentContext(for: item)
        }) { text, expected, decision in
            await monitor.applyAgentContext(text, to: item, expected: expected, decision: decision)
        }
    }
}

struct MRAgentContextBadge: View {
    let item: MergeRequestAttentionMonitor.Item
    let monitor: TodoMonitorService
    @Binding var editor: MRAgentContextPresentation?

    var body: some View {
        if let text = monitor.agentContextText(for: item), !text.isEmpty {
            BoardBadgePopover {
                MRAgentContextBadgeLabel()
            } popover: {
                MRAgentContextPreview(text: text) {
                    editor = .init(item: item, monitor: monitor)
                }
            }
        }
    }
}
#endif

#Preview("Agent context") {
    let context = MRAgentContextSnapshot(text: "", revision: UUID(), activityID: nil)
    MRAgentContextEditor(reference: "example/app !42", initial: context, current: { context }) { _, _, _ in .saved }
}

#Preview("Review in progress") {
    let context = MRAgentContextSnapshot(text: "Check older clients.", revision: UUID(), activityID: "review")
    MRAgentContextEditor(reference: "example/app #42", initial: context, current: { context }) { _, _, _ in .restartFailed }
}
