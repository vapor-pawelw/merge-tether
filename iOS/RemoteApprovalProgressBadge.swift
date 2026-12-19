import SwiftUI
import MergeTetherRemote

struct RemoteApprovalProgressBadge: View {
    let card: RemoteCard
    var model: RemotePhoneModel? = nil
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    @Environment(\.approvalSheet) private var approvalSheet
    @State private var showingPeople = false

    private var progress: RemoteApprovalProgress? { card.approvals }
    private var assignedReviewerCount: Int? { card.presentation?.assignedReviewerCount }
    private var viewer: RemoteApprovalPerson? { model == nil ? nil : card.approvalPeople.viewerApproval }
    private var received: Int { progress?.received ?? progress?.completed ?? 0 }
    private var approvalColor: ApprovalBadgeColor {
        .init(received: received, required: progress?.required, requirementsSatisfied: progress?.requirementsSatisfied)
    }
    private var requiredApprovalPending: Bool {
        guard let progress, progress.required > 0 else { return false }
        return !(progress.requirementsSatisfied ?? (received >= progress.required))
    }
    private var explanation: Text {
        let count = if let progress, progress.required == 0 { Text(.Board.boardApprovalsReceived(received)) }
            else if let progress { Text(.Board.boardApprovalsHelp(received, progress.required)) }
            else { Text(.Board.boardApprovalsUnavailable) }
        let reviewerDetails = assignedReviewerCount.map {
            count + Text(verbatim: " · ") + Text(.Board.boardApprovalsAssignedReviewers($0))
        } ?? count
        let status = requiredApprovalPending
            ? reviewerDetails + Text(verbatim: " · ") + Text(.Board.boardApprovalsRequiredPending)
            : reviewerDetails
        if let viewer {
            return Text(viewer.status == .approved ? .Board.boardApprovalsViewerApproved : .Board.boardApprovalsViewerNoLongerCounts)
                + Text(verbatim: " · ") + status
        }
        return status
    }

    var body: some View {
        if let model {
            if horizontalSizeClass == .compact || card.actions.contains(where: { $0.kind == .editReviewers }) {
                peopleButton { approvalSheet.wrappedValue = RemoteApprovalTarget(card: card, board: model.state.board) }
            } else if dynamicTypeSize.isAccessibilitySize {
                peopleButton { showingPeople = true }
                    .sheet(isPresented: $showingPeople) {
                        RemoteApprovalPeople(card: card, model: model)
                    }
            } else {
                peopleButton { showingPeople = true }
                    .popover(isPresented: $showingPeople) {
                        let people = RemoteApprovalPeople(card: card, model: model, isPopover: true)
                        ViewThatFits(in: .vertical) {
                            people
                            ScrollView { people }
                        }
                        .frame(width: 300)
                        .frame(maxHeight: 380)
                        .fixedSize(horizontal: false, vertical: true)
                        .presentationCompactAdaptation(.popover)
                        .accessibilityIdentifier("remote.approvals.people")
                    }
            }
        } else {
            badgeLabel.accessibilityLabel(explanation)
                .accessibilityIdentifier("remote.approvals.badge")
        }
    }

    private func peopleButton(action: @escaping () -> Void) -> some View {
        Button(action: action) {
            badgeLabel.cardMetadataHitArea()
        }
        .buttonStyle(.plain)
        .accessibilityLabel(explanation)
        .accessibilityIdentifier("remote.approvals.badge")
    }

    private var badgeLabel: some View {
        HStack(spacing: 4) {
            HStack(spacing: 3) {
                Image(systemName: approvalColor.isSatisfied ? "checkmark.seal.fill" : "checkmark.seal")
                if let progress, progress.required == 0 { Text(verbatim: "\(received)") }
                else if let progress { Text(.Board.boardApprovalRatio(received, progress.required)) }
                else { Text(.Board.boardApprovalsUnknownRatio) }
                if let assignedReviewerCount {
                    Text(.Board.boardApprovalsReviewerCountBadge(assignedReviewerCount))
                }
            }
            .font(.caption2).monospacedDigit().foregroundStyle(approvalColor)
            if let viewer {
                Divider().frame(height: 10)
                PersonAvatar(url: viewer.avatarURL, size: 16)
                    .overlay(alignment: .bottomTrailing) {
                        Image(systemName: viewer.status == .approved ? "checkmark.circle.fill" : "arrow.counterclockwise.circle.fill")
                            .font(.system(size: 9, weight: .bold))
                            .foregroundStyle(.white, viewer.status == .approved ? Color.green : .orange)
                            .background(Circle().fill(.background).padding(-1))
                            .offset(x: 3, y: 2)
                    }
                    .padding(.trailing, 2)
            }
        }
        .fixedSize()
        .padding(.horizontal, 6).padding(.vertical, 2)
        .background(.secondary.opacity(0.08), in: RoundedRectangle(cornerRadius: 8))
        .contentShape(Rectangle())
    }
}

private extension EnvironmentValues {
    @Entry var approvalSheet: Binding<RemoteApprovalTarget?> = .constant(nil)
}

/// Lazy rows can disappear when text grows. Keep the editor above the list
/// and commit the selected reviewers only when the editor closes.
struct RemoteApprovalSheets: ViewModifier {
    let model: RemotePhoneModel
    var detailApprovals: RemoteApprovalDetails? = nil
    @State private var target: RemoteApprovalTarget?
    @State private var editor = ReviewerEditorState()

    func body(content: Content) -> some View {
        content
            .environment(\.approvalSheet, $target)
            .sheet(item: $target, onDismiss: {
                editor.isEditing = false
                editor.pendingRemoval = nil
                editor.finishAdding()
            }) { target in
                if let card = target.current(in: model.state.board) {
                    RemoteApprovalPeople(card: card, model: model, details: detailApprovals, reviewerEditor: editor,
                        editing: target.editing(model: model))
                        .environment(\.gitLabPersonSourceURL, card.url)
                        .environment(\.gitLabViewerUsername, card.viewer(in: model.state.board?.account ?? ""))
                } else {
                    VStack(spacing: 16) {
                        Text(target.reviewerAction == nil ? .RemoteDetail.remoteDetailUnavailable : .Board.boardReviewersChanged)
                        Button(.Remote.remoteClose) { self.target = nil }
                            .buttonStyle(.bordered).controlSize(.large)
                    }
                    .padding()
                }
            }
            .modifier(ReviewerSaveErrorAlert(state: editor, editorClosed: target == nil))
    }
}

private struct RemoteApprovalPeople: View {
    let card: RemoteCard
    let model: RemotePhoneModel
    var isPopover = false
    var details: RemoteApprovalDetails? = nil
    var reviewerEditor: ReviewerEditorState? = nil
    var editing: ReviewerEditing? = nil
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        if isPopover {
            peopleContent
        } else {
            NavigationStack {
                ScrollView { peopleContent }
                    .navigationTitle(Text(.RemoteDetail.remoteDetailPeople))
                    .navigationBarTitleDisplayMode(.inline)
                    .toolbar {
                        ToolbarItem(placement: .topBarTrailing) {
                            Button(.Remote.remoteClose) { dismiss() }
                        }
                    }
            }
            .accessibilityIdentifier("remote.approvals.people")
        }
    }

    private var peopleContent: some View {
        let details = details ?? card.approvalPeople
        let viewerID = details.viewerApproval?.id
        let peopleAvailable = self.details != nil || card.presentation?.approvalPeople != nil
        return VStack(alignment: .leading, spacing: 12) {
            if isPopover {
                Text(.RemoteDetail.remoteDetailPeople).font(.headline).accessibilityAddTraits(.isHeader)
            }
            if card.presentation?.approvedWithOpenFindings == true { RemoteOpenFindingsApprovalNote() }
            if details.progress == nil || !peopleAvailable {
                Text(.Board.boardApprovalsUnavailable).font(.callout).foregroundStyle(.secondary)
            }
            if peopleAvailable, details.people.isEmpty, details.progress != nil {
                Text(.Board.boardApprovalsNoPeople).font(.callout).foregroundStyle(.secondary)
            }
            ForEach(details.orderedPeople) { person in
                RemoteApprovalPersonRow(person: person, isViewer: person.id == viewerID,
                    reviewerEditor: reviewerEditor)
            }
            if card.presentation?.automaticApprovalOff == true {
                Text(.Board.boardApprovalsAutomationOff).font(.callout).foregroundStyle(.secondary)
            }
            if let personalApproval = card.personalApprovalControl(model: model) {
                Divider()
                personalApproval
            }
            if let reviewerEditor, let editing {
                Divider()
                RemoteReviewerEditorControls(editing: editing, people: details.people, state: reviewerEditor) {
                    dismiss()
                }
                .modifier(ReviewerRemovalConfirmation(state: reviewerEditor, editing: editing))
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(16)
        .fixedSize(horizontal: false, vertical: true)
    }
}

struct RemotePersonalApprovalControl: View {
    let card: RemoteCard
    let action: RemoteAction
    let model: RemotePhoneModel
    var dismissOnApproval = true
    var minimumLabelHeight: CGFloat? = 44
    @Environment(\.dismiss) private var dismiss
    @State private var confirmation: Confirmation?
    @State private var needsRefresh = false

    private struct Confirmation {
        let id: UUID
        let card: RemoteCard
        let action: RemoteAction
        let account: String
    }

    var body: some View {
        let confirmingKind = confirmation?.action.kind ?? action.kind
        RemoteDeadlineTimeline(nextChange: model.state.nextTimeChange(after:)) { now in
            Button(role: action.kind == .removeApproval ? .destructive : nil) {
                guard let board = model.state.board,
                      let latest = board.card(id: card.id, matching: { $0.hasSameActionContext(as: card) && $0.actions.contains(action) }),
                      let id = model.prepareApproval(card: latest, action: action) else { return }
                confirmation = .init(id: id, card: latest, action: action, account: board.account)
            } label: {
                Label(action.kind.title, systemImage: action.kind == .removeApproval ? "minus.circle" : "checkmark.seal")
                    .frame(minHeight: minimumLabelHeight)
            }
            .disabled(!model.state.canAct(now: now))
            .accessibilityIdentifier("remote.approvals.personalAction")
        }
        .alert(Text(confirmingKind == .removeApproval ? .Board.boardApprovalsRemoveWarningTitle : confirmingKind.title), isPresented: Binding(
            get: { confirmation != nil }, set: { if !$0 { confirmation = nil } }
        ), presenting: confirmation) { request in
            Button(role: request.action.kind == .removeApproval ? .destructive : nil) {
                Task {
                    await model.perform(card: request.card, action: request.action, approvalID: request.id,
                        onApprovalConfirmed: { if dismissOnApproval { dismiss() } })
                    if model.expiredApprovalCardID == request.card.id { needsRefresh = true }
                }
            } label: { Text(request.action.kind.title) }
            Button(.Remote.remoteCancel, role: .cancel) { model.cancelApproval() }
        } message: { request in
            Text(request.action.kind == .removeApproval ? .Board.boardApprovalsRemoveHelp : .Board.boardApprovalsApproveHelp)
                + Text(verbatim: "\n" + request.card.project + "\n" + request.card.title + "\n")
                + Text(.RemoteSecurity.remoteSecurityCommit) + Text(verbatim: " " + (request.card.head ?? "") + "\n")
                + Text(.RemoteSecurity.remoteSecurityAccount) + Text(verbatim: " " + request.account)
        }
        if needsRefresh {
            Button(.Remote.remoteRefresh) {
                Task { await model.reloadAfterApprovalExpiry(cardID: card.id); needsRefresh = false }
            }
            .buttonStyle(.bordered)
            .controlSize(.large)
        }
    }
}

private extension RemoteApprovalTarget {
    @MainActor
    func editing(model: RemotePhoneModel) -> ReviewerEditing? {
        guard let action = reviewerAction else { return nil }
        return .init(supportsBatch: model.supportsReviewerBatches, search: { query in
            guard let card = current(in: model.state.board) else { throw RemoteProtocolError.invalid }
            return try await model.searchReviewers(card: card, action: action, query: query)
        }, change: { changes in
            guard let card = current(in: model.state.board) else { return .changed }
            return await model.changeReviewers(changes, card: card, action: action)
        })
    }
}

extension RemoteCard {
    fileprivate var approvalPeople: RemoteApprovalDetails {
        .init(progress: approvals, people: presentation?.approvalPeople ?? [], viewerApprovalID: presentation?.viewerApprovalID)
    }

    @MainActor
    func reviewerEditing(model: RemotePhoneModel?) -> ReviewerEditing? {
        guard let model else { return nil }
        return RemoteApprovalTarget(card: self, board: model.state.board)?.editing(model: model)
    }

    @MainActor
    func personalApprovalControl(model: RemotePhoneModel?) -> RemotePersonalApprovalControl? {
        guard let model, let action = actions.first(where: { $0.kind.isPersonalApproval }) else { return nil }
        return .init(card: self, action: action, model: model)
    }
}

extension View {
    /// The reference and badge rows have at least four points of clearance on either side.
    func cardMetadataHitArea() -> some View {
        frame(minWidth: 44, minHeight: 36, alignment: .leading)
            .contentShape(.interaction, CardControlHitArea())
    }
}

struct CardControlHitArea: Shape {
    func path(in rect: CGRect) -> Path {
        let height = max(44, rect.height)
        let top = rect.midY - height / 2
        return Rectangle().path(in: CGRect(x: rect.minX, y: top, width: rect.width, height: height))
    }
}
