import SwiftUI
import MergeTetherRemote

struct BusinessDecisionSheet: View {
    let record: BusinessDecisionRecord
    let submit: @MainActor (BusinessDecision.Selection) async throws -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var selection: BusinessDecision.Selection
    @State private var expanded: Bool
    @State private var saving = false
    @State private var error: BusinessDecisionSubmission.Error?

    init(record: BusinessDecisionRecord, selection: BusinessDecision.Selection = .init(), expanded: Bool = false,
         submit: @escaping @MainActor (BusinessDecision.Selection) async throws -> Void) {
        self.record = record
        self.submit = submit
        _selection = State(initialValue: selection)
        _expanded = State(initialValue: expanded || record.question.business?.availableOptions.isEmpty == true)
    }

    var body: some View {
        VStack(spacing: 0) {
            GeometryReader { geometry in
                ScrollView {
                    VStack(alignment: .leading, spacing: 17) {
                        header
                        if let business = record.question.business {
                            comparison(business, wide: geometry.size.width >= 680)
                            nextSteps(business)
                        }
                        evidence
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(22)
                    .disabled(saving)
                }
            }
            Divider()
            footer
        }
        .frame(minWidth: 380, idealWidth: 808, minHeight: 420, idealHeight: 764)
        .interactiveDismissDisabled(saving)
        .onChange(of: selection) { if error != .stale { error = nil } }
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: 11) {
            ViewThatFits(in: .horizontal) {
                HStack { heading; Spacer(); requestLink }
                VStack(alignment: .leading, spacing: 6) { heading; requestLink }
            }
            Text(verbatim: record.question.question)
                .font(.title.weight(.semibold))
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityAddTraits(.isHeader)
            Text(verbatim: record.question.context)
                .textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
            if let change = record.change {
                VStack(alignment: .leading, spacing: 6) {
                    Label { Text(.BusinessDecisions.decisionChanged).font(.headline) } icon: {
                        Image(systemName: "arrow.triangle.2.circlepath")
                    }
                    Text(verbatim: change.reason)
                    fact(.BusinessDecisions.decisionPrevious, [
                        change.previousQuestion != record.question.question ? change.previousQuestion : nil,
                        change.previousRequirement != record.question.business?.requirement ? change.previousRequirement : nil,
                        change.previousSource != record.evidence.excerpt ? change.previousSource : nil,
                        change.previousChoice
                    ].compactMap { $0 }.joined(separator: "\n"))
                }
                .padding(12)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(.orange.opacity(0.09), in: .rect(cornerRadius: 10))
            }
            if !record.isPending, let answer = record.answer {
                fact(.BusinessDecisions.decisionSavedChoice, [answer.option?.title, answer.detail].compactMap { $0 }.joined(separator: "\n"))
            }
        }
    }

    private var heading: some View {
        BusinessDecisionHeading(pending: record.isPending)
    }

    private var requestLink: some View {
        let request = record.evidence.request
        return Link(destination: request.url) {
            Label {
                Text(verbatim: "\(request.url.gitLabProjectPath) \(request.url.requestReference(request.iid))")
                    .lineLimit(1).truncationMode(.middle)
            } icon: { Image(systemName: "arrow.up.right.square") }
        }
        .font(.subheadline)
    }

    @ViewBuilder private func comparison(_ decision: BusinessDecision, wide: Bool) -> some View {
        let options = decision.availableOptions
        VStack(alignment: .leading, spacing: 10) {
            if options.isEmpty {
                Text(.BusinessDecisions.decisionIncomplete).foregroundStyle(.secondary)
            } else {
                Text(.BusinessDecisions.decisionQuestion).font(.headline).accessibilityAddTraits(.isHeader)
                let columns = wide && options.count != 3 ? 2 : 1
                Grid(alignment: .topLeading, horizontalSpacing: 12, verticalSpacing: 10) {
                    ForEach(Array(stride(from: 0, to: options.count, by: columns)), id: \.self) { first in
                        GridRow {
                            ForEach(first..<min(first + columns, options.count), id: \.self) { index in
                                BusinessOptionCard(option: options[index], index: index,
                                    selected: selection.choice == .option(index)) {
                                    selection.choice = .option(index)
                                }
                            }
                        }
                    }
                }
            }
            Button { selection.choice = .custom } label: {
                HStack(spacing: 8) {
                    ChoiceIndicator(selected: selection.choice == .custom)
                    Text(.BusinessDecisions.decisionCustom).fontWeight(.medium)
                    if selection.choice == .custom { selectionLabel }
                }
                .padding(.vertical, 4)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityAddTraits(selection.choice == .custom ? .isSelected : [])
            if selection.choice == .custom {
                answerField(Text(.BusinessDecisions.decisionCustomPrompt), prompt: .BusinessDecisions.decisionCustomPrompt)
            } else if let question = selection.option(in: decision)?.followUpQuestion {
                answerField(Text(verbatim: question), prompt: .BusinessDecisions.decisionInputPrompt)
            }
        }
    }

    private var selectionLabel: some View {
        Text(.BusinessDecisions.decisionSelected).font(.caption.weight(.semibold)).foregroundStyle(.tint)
    }

    private func answerField(_ label: Text, prompt: LocalizedStringResource) -> some View {
        VStack(alignment: .leading, spacing: 7) {
            label.fontWeight(.semibold)
            TextField(text: $selection.text, prompt: Text(prompt), axis: .vertical) { label }
                .labelsHidden().textFieldStyle(.roundedBorder)
                .lineLimit(2...5)
                .accessibilityLabel(label)
            if selection.text.count > BusinessDecision.Selection.maximumLength {
                Text(.BusinessDecisions.decisionLimit(BusinessDecision.Selection.maximumLength))
                    .foregroundStyle(.red)
            }
        }
    }

    private func nextSteps(_ decision: BusinessDecision) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            Text(.BusinessDecisions.decisionNext).font(.headline).accessibilityAddTraits(.isHeader)
            if let option = selection.option(in: decision) {
                Text(verbatim: option.nextStep)
            }
            Text(.BusinessDecisions.decisionVerify)
            Text(.BusinessDecisions.decisionPrivacy).font(.subheadline).foregroundStyle(.secondary)
        }
        .fixedSize(horizontal: false, vertical: true)
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.quaternary.opacity(0.5), in: .rect(cornerRadius: 10))
    }

    private var evidence: some View {
        DisclosureGroup(isExpanded: $expanded) {
            VStack(alignment: .leading, spacing: 10) {
                if let url = record.evidence.request.url.reviewNoteURL(record.noteID) {
                    Link(destination: url) {
                        Label { Text(.BusinessDecisions.decisionSource) } icon: { Image(systemName: "arrow.up.right.square") }
                    }
                }
                Text(verbatim: record.evidence.excerpt)
                fact(.BusinessDecisions.decisionCriterion, record.question.business?.requirement ?? "")
                fact(.BusinessDecisions.decisionFacts, record.question.verifiedFacts)
                fact(.BusinessDecisions.decisionUnknowns, record.question.missingEvidence)
                fact(.BusinessDecisions.decisionImpact, record.question.mergeImpact)
                if let sources = record.question.business?.sources, !sources.isEmpty {
                    Text(.BusinessDecisions.decisionSources).fontWeight(.semibold)
                    ForEach(sources.indices, id: \.self) { index in
                        let source = sources[index]
                        if let url = source.link {
                            Link(destination: url) {
                                Label { Text(verbatim: source.title) } icon: { Image(systemName: "arrow.up.right.square") }
                            }
                        } else { Text(verbatim: source.title) }
                    }
                }
            }
            .textSelection(.enabled)
            .padding(.top, 8)
            .frame(maxWidth: .infinity, alignment: .leading)
        } label: { Text(.BusinessDecisions.decisionEvidence).fontWeight(.medium) }
    }

    @ViewBuilder private func fact(_ label: LocalizedStringResource, _ text: String) -> some View {
        if !text.isEmpty {
            VStack(alignment: .leading, spacing: 3) {
                Text(label).font(.subheadline.weight(.semibold)).foregroundStyle(.secondary)
                Text(verbatim: text).textSelection(.enabled)
            }
        }
    }

    private var footer: some View {
        VStack(alignment: .leading, spacing: 9) {
            if let error {
                Label { errorMessage(error) } icon: { Image(systemName: "exclamationmark.triangle").foregroundStyle(.orange) }
                    .fixedSize(horizontal: false, vertical: true)
            } else if !record.evidence.canVerify {
                Text(.BusinessDecisions.decisionNoBase).foregroundStyle(.secondary)
            }
            if saving {
                HStack {
                    ProgressView().controlSize(.small)
                    Text(.BusinessDecisions.decisionChecking)
                }
            }
            ViewThatFits(in: .horizontal) {
                HStack { Spacer(); buttons }
                VStack(alignment: .trailing) { buttons }.frame(maxWidth: .infinity, alignment: .trailing)
            }
        }
        .padding(.horizontal, 20).padding(.vertical, 14)
    }

    @ViewBuilder private var buttons: some View {
        Button(.BusinessDecisions.decisionDefer, role: .cancel) { dismiss() }
            .keyboardShortcut(.cancelAction).disabled(saving)
        Button(.BusinessDecisions.decisionSubmit) {
            guard !saving, record.newAnswer(for: selection) != nil else { return }
            saving = true
            error = nil
            Task {
                defer { saving = false }
                do {
                    try await submit(selection)
                    dismiss()
                } catch let failure as BusinessDecisionSubmission.Error {
                    error = failure
                } catch is CancellationError {
                    error = .stale
                } catch {
                    self.error = .unavailable
                }
            }
        }
        .buttonStyle(.borderedProminent)
        .disabled(saving || error == .stale || record.newAnswer(for: selection) == nil)
    }

    private func errorMessage(_ issue: BusinessDecisionSubmission.Error) -> Text {
        switch issue {
        case .incomplete: Text(.BusinessDecisions.decisionInvalid)
        case .conflict(let reason): Text(verbatim: reason)
        case .busy: Text(.BusinessDecisions.decisionBusy)
        case .stale: Text(.BusinessDecisions.decisionStale)
        case .unavailable: Text(.BusinessDecisions.decisionUnavailable)
        }
    }
}

private struct ChoiceIndicator: View {
    let selected: Bool

    var body: some View {
        Image(systemName: selected ? "checkmark.circle.fill" : "circle")
            .font(.title3).foregroundStyle(selected ? Color.accentColor : Color.secondary)
            .accessibilityHidden(true)
    }
}

private struct BusinessOptionCard: View {
    let option: BusinessDecision.Option
    let index: Int
    let selected: Bool
    let choose: () -> Void
    @State private var hovered = false

    var body: some View {
        Button(action: choose) {
            VStack(alignment: .leading, spacing: 10) {
                HStack(alignment: .top, spacing: 8) {
                    ChoiceIndicator(selected: selected)
                    Text(verbatim: "\(String(UnicodeScalar(65 + index)!)). \(option.title)")
                        .font(.headline).fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: 0)
                    Text(.BusinessDecisions.decisionSelected)
                        .font(.caption.weight(.semibold))
                        .fixedSize()
                        .opacity(selected ? 1 : 0)
                        .accessibilityHidden(!selected)
                }
                field(.BusinessDecisions.decisionCustomer, option.outcome)
                field(.BusinessDecisions.decisionTradeOff, option.tradeOff)
                field(.BusinessDecisions.decisionScope, option.scope)
                if let reason = option.recommendation {
                    Divider()
                    Label { Text(.BusinessDecisions.decisionRecommended).fontWeight(.semibold) } icon: {
                        Image(systemName: "lightbulb")
                    }
                    .font(.subheadline)
                    Text(verbatim: reason).fixedSize(horizontal: false, vertical: true)
                }
                if let question = option.followUpQuestion {
                    Divider()
                    Label { Text(.BusinessDecisions.decisionFollowUp).fontWeight(.semibold) } icon: {
                        Image(systemName: "questionmark.circle")
                    }
                    .font(.subheadline)
                    .help(Text(verbatim: question))
                    .accessibilityHint(Text(verbatim: question))
                }
            }
            .padding(14)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            .background(selected ? Color.accentColor.opacity(0.08) : Color(nsColor: .controlBackgroundColor),
                        in: .rect(cornerRadius: 12))
            .overlay {
                RoundedRectangle(cornerRadius: 12).strokeBorder(
                    selected ? Color.accentColor : Color.secondary.opacity(hovered ? 0.8 : 0.36),
                    lineWidth: selected ? 2 : 1)
            }
            .contentShape(.rect(cornerRadius: 12))
        }
        .buttonStyle(.plain)
        .onHover { hovered = $0 }
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    private func field(_ label: LocalizedStringResource, _ text: String) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(label).font(.subheadline.weight(.medium)).foregroundStyle(.primary.opacity(0.7))
            Text(verbatim: text).fixedSize(horizontal: false, vertical: true)
        }
    }
}
